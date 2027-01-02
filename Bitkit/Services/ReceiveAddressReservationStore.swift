import Combine
import Foundation
import LDKNode
import os

/// An address this wallet gave one contact, as both apps keep it and back it up.
struct PaykitGivenAddress: Codable, Equatable {
    let addressType: String
    let receiveIndex: UInt32
    /// Nil for one 3.2 gave, which kept only the index, until the node has worked it out.
    var address: String?

    func isSameAddress(as other: PaykitGivenAddress) -> Bool {
        receiveIndex == other.receiveIndex && addressType == other.addressType
    }
}

extension PaykitGivenAddress {
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        addressType = try container.decode(String.self, forKey: .addressType)
        receiveIndex = try container.decode(UInt32.self, forKey: .receiveIndex)
        address = try container.decodeIfPresent(String.self, forKey: .address).flatMap { $0.isEmpty ? nil : $0 }
    }
}

/// Receive addresses another person holds, so ordinary Receive must never offer them: those given to contacts in payment
/// lists and requests, and those Paykit v0.1 published as public endpoints, which stay published on homeservers. Those the
/// wallet's own money was sent to are kept with them, by index only. Which contact got which address is kept for good, so a
/// payment to it is still theirs after they were removed or the user signed out; only a wallet wipe clears it. Continues the
/// ledger and legacy list Paykit v0.1 wrote.
actor ReceiveAddressReservationStore {
    static let shared = ReceiveAddressReservationStore()

    private static let walletBackupDataChangedSubject = PassthroughSubject<Void, Never>()

    nonisolated static var walletBackupDataChangedPublisher: AnyPublisher<Void, Never> {
        walletBackupDataChangedSubject.eraseToAnyPublisher()
    }

    /// The receive request a merge of another device's reservations cleared, as it was cached, and the store that cleared it.
    struct ReceiveAddressInvalidation: Sendable {
        let store: ObjectIdentifier
        let address: String?
        let bip21: String?
    }

    private static let receiveAddressInvalidatedSubject = PassthroughSubject<ReceiveAddressInvalidation, Never>()

    /// Sent when another device's reservations make the cached receive address one this device may no longer show.
    nonisolated static var receiveAddressInvalidatedPublisher: AnyPublisher<ReceiveAddressInvalidation, Never> {
        receiveAddressInvalidatedSubject.eraseToAnyPublisher()
    }

    static let defaultsKey = "privatePaykitAddressReservations"
    private static let schemaVersion = 1
    static let legacyPublicAddressesKey = "publicPaykitLegacyAddresses"

    typealias Derive = @Sendable (LDKNode.AddressType, @escaping @Sendable () -> Bool) async throws -> LightningService.AddressDerivationInfo

    struct AddressOperations {
        var resolve: (LDKNode.AddressType, UInt32) async throws -> String
        var reveal: (LDKNode.AddressType, UInt32, @escaping @Sendable () -> Bool) async throws -> Void
        var isUsed: (String) async throws -> Bool = { _ in false }
        var derive: Derive = { _, _ in throw CancellationError() }

        static let live = AddressOperations(
            resolve: { try await LightningService.shared.addressInfoForType($0, atIndex: $1).address },
            reveal: { try await LightningService.shared.revealReceiveAddresses(to: $1, forType: $0, isCurrent: $2) },
            isUsed: { try await CoreService.shared.utility.isAddressUsed(address: $0) },
            derive: { try await LightningService.shared.newAddressInfoForType($0, isCurrent: $1) }
        )
    }

    private let defaults: UserDefaults
    private let operations: AddressOperations
    /// Moves on with each `clear()`, so a reveal or an address the wiped wallet started stops before the next wallet's node.
    private nonisolated let walletEpoch = OSAllocatedUnfairLock(initialState: 0)
    private var ledger: Ledger
    /// The stored ledger has reservations this version can't read, such as one of a newer version. It stays as it is until a
    /// restore or a wipe replaces it.
    private var storedLedgerWasUnreadable = false
    /// Moves on at each clear or restore, so a public address resolved across one is not saved over it.
    private var generation = 0
    private var requestAddressPreparations: [RequestAddressKey: Task<String, Error>] = [:]
    /// By address, the backup made for one of a request that wasn't sent yet: true once it holds the address. One that failed
    /// is not kept.
    private var requestAddressBackups: [String: Task<Bool, Never>] = [:]

    init(defaults: UserDefaults = .standard, operations: AddressOperations = .live) {
        self.defaults = defaults
        self.operations = operations
        if let data = defaults.data(forKey: Self.defaultsKey), let decoded = try? JSONDecoder().decode(Ledger.self, from: data),
           decoded.version == Self.schemaVersion
        {
            ledger = decoded.keepingCurrentAssignmentsAsGiven()
        } else {
            ledger = .empty
            storedLedgerWasUnreadable = defaults.object(forKey: Self.defaultsKey) != nil
        }
    }

    // MARK: - Backup

    /// A wallet backup taken now would carry none of the reservations of a ledger that can't be read.
    func requireReadableForBackup() throws {
        try requireReadableLedger()
    }

    func backupSnapshot() -> [String: UInt32]? {
        let highest = highestReservedReceiveIndexByAddressType()
        return highest.isEmpty ? nil : highest
    }

    func givenAddressesSnapshot() -> [String: [PaykitGivenAddress]]? {
        ledger.contactAssignmentHistory.isEmpty ? nil : ledger.contactAssignmentHistory
    }

    func legacyPublicAddressesSnapshot() -> [String]? {
        let addresses = defaults.stringArray(forKey: Self.legacyPublicAddressesKey) ?? []
        return addresses.isEmpty ? nil : addresses
    }

    /// The address types with an address someone else holds, who can still pay it, or the wallet's own money went to: money
    /// sent there is seen only while the wallet monitors the type.
    func reservedAddressTypes() -> Set<LDKNode.AddressType> {
        Set(highestReservedReceiveIndexByAddressType().keys.compactMap(LDKNode.AddressType.from(string:)))
            .union(Self.addressTypes(of: legacyPublicAddressesSnapshot() ?? []))
    }

    /// The types of public addresses, which are kept without their index.
    private static func addressTypes(of addresses: some Collection<String>) -> Set<LDKNode.AddressType> {
        Set(LDKNode.AddressType.allAddressTypes.filter { type in
            addresses.contains { type.matchesAddressFormat($0, network: Env.network) }
        })
    }

    func restoreBackup(
        _ highestReservedReceiveIndexByAddressType: [String: UInt32]?, givenAddresses: [String: [PaykitGivenAddress]]? = nil,
        legacyPublicAddresses: [String]? = nil
    ) {
        storedLedgerWasUnreadable = false
        generation += 1
        endRequestAddressWork()
        let legacyAddresses = Set(legacyPublicAddressesSnapshot() ?? []).union(legacyPublicAddresses ?? [])
        defaults.set(legacyAddresses.sorted(), forKey: Self.legacyPublicAddressesKey)
        var ceilings = self.highestReservedReceiveIndexByAddressType()
        for (addressType, ceiling) in highestReservedReceiveIndexByAddressType ?? [:] {
            ceilings[addressType] = max(ceilings[addressType] ?? 0, ceiling)
        }
        let given = Self.joined(ledger.contactAssignmentHistory, givenAddresses ?? [:])
        ceilings = Self.ceilings(ceilings, reaching: given)

        // An older backup cannot release addresses that this wallet already exposed, nor forget who got one.
        ledger = Ledger(
            version: Self.schemaVersion,
            reservedReceiveIndexesByAddressType: [:],
            contactAssignments: [:],
            contactAssignmentHistory: given,
            restoredReservedReceiveIndexCeilingsByAddressType: ceilings
        )
        persist()

        if !ceilings.isEmpty || !legacyAddresses.isEmpty {
            defaults.removeObject(forKey: "onchainAddress")
        }
    }

    /// Raises the reserved index ceilings and adds the legacy public addresses and the addresses given to contacts that
    /// another device on this wallet backed up, keeping this device's own reservations and assignments, except for an address
    /// that device reserved or published too and whose list never went out here.
    func mergeBackup(
        _ highestReservedReceiveIndexByAddressType: [String: UInt32], givenAddresses: [String: [PaykitGivenAddress]] = [:],
        legacyPublicAddresses: [String]
    ) {
        guard !storedLedgerWasUnreadable else {
            Logger.warn("Reservations of another device not merged into an unreadable ledger", context: "ReceiveAddressReservationStore")
            return
        }
        let (known, unsent) = (ledger.contactAssignmentHistory, ledger.unsentAddresses)
        giveUpUnsentAddresses(
            reservedIn: Self.ceilings(highestReservedReceiveIndexByAddressType, reaching: givenAddresses), orAmong: legacyPublicAddresses
        )
        ledger.contactAssignmentHistory = Self.joined(ledger.contactAssignmentHistory, givenAddresses)
        let isRecordChanged = ledger.contactAssignmentHistory != known || ledger.unsentAddresses != unsent
        let currentAddresses = Set(legacyPublicAddressesSnapshot() ?? [])
        let addresses = currentAddresses.union(legacyPublicAddresses)
        let raised = raisedCeilings(by: highestReservedReceiveIndexByAddressType, givenAddresses: givenAddresses)
        guard isRecordChanged || addresses != currentAddresses || !raised.isEmpty else { return }
        if addresses != currentAddresses || !raised.isEmpty {
            // As after a restore: the cached receive address may be one the other device reserved or exposed. Removed before
            // the addresses and ceilings are saved, so a stop between the two never leaves it cached.
            let cleared = ReceiveAddressInvalidation(
                store: ObjectIdentifier(self),
                address: defaults.string(forKey: "onchainAddress"),
                bip21: defaults.string(forKey: "bip21")
            )
            defaults.removeObject(forKey: "onchainAddress")
            defaults.removeObject(forKey: "bip21")
            Self.receiveAddressInvalidatedSubject.send(cleared)
        }
        if addresses != currentAddresses {
            defaults.set(addresses.sorted(), forKey: Self.legacyPublicAddressesKey)
        }
        ledger.restoredReservedReceiveIndexCeilingsByAddressType.merge(raised) { max($0, $1) }
        if isRecordChanged || !raised.isEmpty {
            persist()
        }
        Self.walletBackupDataChangedSubject.send()
    }

    /// Whose such an address is only the other device's record says from then on, as no contact here ever learns of it.
    private func giveUpUnsentAddresses(reservedIn ceilings: [String: UInt32], orAmong addresses: [String]) {
        guard let unsent = ledger.unsentAddresses, !unsent.isEmpty else { return }
        let isGivenUp = { (entry: PaykitGivenAddress) in
            guard let address = entry.address, unsent.contains(where: { OnchainAddress.isSame($0, address) }) else { return false }
            return addresses.contains { OnchainAddress.isSame($0, address) } || ceilings[entry.addressType].map { entry.receiveIndex <= $0 } == true
        }
        let history = ledger.contactAssignmentHistory
        let givenUp = history.values.joined().filter(isGivenUp).compactMap(\.address)
        let isKept = { (address: String) in !givenUp.contains { OnchainAddress.isSame($0, address) } }
        ledger.unsentAddresses = unsent.filter(isKept)
        ledger.unsentRequestAddresses = ledger.unsentRequestAddresses?.filter(isKept)
        givenUp.forEach { requestAddressBackups.removeValue(forKey: $0)?.cancel() }
        ledger.contactAssignmentHistory = history.mapValues { $0.filter { !isGivenUp($0) } }.filter { !$0.value.isEmpty }
    }

    /// The address types another device's backup reserves or publishes addresses of that no backup merged or restored here did.
    func newlyReservedAddressTypes(
        in highestReservedReceiveIndexByAddressType: [String: UInt32], givenAddresses: [String: [PaykitGivenAddress]],
        legacyPublicAddresses: [String]
    ) -> Set<LDKNode.AddressType> {
        let raised = raisedCeilings(by: highestReservedReceiveIndexByAddressType, givenAddresses: givenAddresses)
        let published = Set(legacyPublicAddresses).subtracting(legacyPublicAddressesSnapshot() ?? [])
        return Set(raised.keys.compactMap(LDKNode.AddressType.from(string:))).union(Self.addressTypes(of: published))
    }

    /// Compared with the restored ceilings, not this device's own reservations: a ceiling equal to this device's own may still
    /// mean the other device reserved an index below it, which the shown address may be. Indexes start at zero, so a type
    /// with no restored ceiling takes the other device's, zero included.
    private func raisedCeilings(by ceilings: [String: UInt32], givenAddresses: [String: [PaykitGivenAddress]]) -> [String: UInt32] {
        let highest = ledger.restoredReservedReceiveIndexCeilingsByAddressType
        return Self.ceilings(ceilings, reaching: givenAddresses).filter { entry in highest[entry.key].map { entry.value > $0 } ?? true }
    }

    /// An address a contact got is reserved also when the ceilings kept beside the record don't reach it.
    private static func ceilings(_ ceilings: [String: UInt32], reaching given: [String: [PaykitGivenAddress]]) -> [String: UInt32] {
        given.values.joined().reduce(into: ceilings) { $0[$1.addressType] = max($0[$1.addressType] ?? 0, $1.receiveIndex) }
    }

    /// Every address of both records, each once per contact. Nothing is dropped, not even under a key that isn't a
    /// public key this version reads: the address was given, so it is never free again.
    private static func joined(
        _ record: [String: [PaykitGivenAddress]], _ other: [String: [PaykitGivenAddress]]
    ) -> [String: [PaykitGivenAddress]] {
        var joined = record
        for (contact, added) in other {
            let contact = PubkyPublicKeyFormat.normalized(contact) ?? contact
            var given = joined[contact] ?? []
            for entry in added {
                if let known = given.firstIndex(where: { $0.isSameAddress(as: entry) }) {
                    given[known].address = given[known].address ?? entry.address
                } else {
                    given.append(entry)
                }
            }
            joined[contact] = given
        }
        return joined
    }

    func clear() {
        walletEpoch.withLock { $0 += 1 }
        generation += 1
        endRequestAddressWork()
        defaults.removeObject(forKey: Self.legacyPublicAddressesKey)
        storedLedgerWasUnreadable = false
        ledger = .empty
        defaults.removeObject(forKey: Self.defaultsKey)
        Self.walletBackupDataChangedSubject.send()
    }

    // MARK: - Reusable Receive

    /// A fresh address of the selected type for the wallet's own Savings, never one Receive shows, a contact holds or Paykit
    /// published. Reserved for good but recorded as no contact's, so while the money is on its way this device gives it to no
    /// contact, nor does another on this wallet once it merged the backup.
    func nextSavingsAddress() async throws -> String {
        let addressType = LDKNode.AddressType.fromStorage(defaults.string(forKey: "selectedAddressType"))
        let info = try await nextUnshown(addressType: addressType)
        reserve(info.index, addressType: addressType)
        persist()
        Self.walletBackupDataChangedSubject.send()
        return info.address
    }

    /// The same for money that must move whatever the reservations do: takes the address of `fallback`, unreserved, rather
    /// than fail or wait when they give none in time.
    nonisolated func nextSavingsAddress(
        within timeout: Duration = .seconds(3), orElse fallback: () async throws -> String
    ) async throws -> String {
        let address = await withDeadline(timeout) { () -> String? in
            do {
                return try await self.nextSavingsAddress()
            } catch {
                Logger.warn("No Savings address past the reserved ones: \(error)", context: "ReceiveAddressReservationStore")
                return nil
            }
        }
        if let address = address ?? nil {
            return address
        }
        return try await fallback()
    }

    /// Derives the next receive address past every reserved index, legacy public address and used address.
    func nextNonReservedReceiveAddress(
        addressType: LDKNode.AddressType, isCurrent: @escaping @Sendable () -> Bool = { true }, derive: Derive
    ) async throws -> String {
        try await nextNonReserved(addressType: addressType, isCurrent: isCurrent, derive: derive).address
    }

    private func nextNonReserved(
        addressType: LDKNode.AddressType, isCurrent: @escaping @Sendable () -> Bool, derive: Derive
    ) async throws -> LightningService.AddressDerivationInfo {
        let started = generation
        try check(started, isCurrent)
        if let highestReserved = highestReservedReceiveIndexByAddressType()[addressType.stringValue] {
            try await operations.reveal(addressType, highestReserved, isCurrent)
            try check(started, isCurrent)
        }
        await clearReusableOnchainAddressIfReserved(started: started, isCurrent: isCurrent)

        try check(started, isCurrent)
        var info = try await derive(addressType, isCurrent)
        try check(started, isCurrent)
        while true {
            if wasPublic(info.address) {
                reserve(info.index, addressType: addressType)
                persist()
                Self.walletBackupDataChangedSubject.send()
                try await operations.reveal(addressType, info.index, isCurrent)
                try check(started, isCurrent)
            } else {
                // A restore can bring back history at addresses past every reserved index before the wallet's sync
                // reaches them, so a used one is skipped, as for the public address.
                let isUsed = try await operations.isUsed(info.address)
                try check(started, isCurrent)
                guard isUsed else { break }
            }
            let previousIndex = info.index
            info = try await derive(addressType, isCurrent)
            try check(started, isCurrent)
            guard info.index > previousIndex else { throw AppError(message: "Unable to advance reserved payment address", debugMessage: nil) }
        }
        guard !isReserved(receiveIndex: info.index, addressType: addressType) else {
            throw AppError(message: "Unable to allocate reserved payment address", debugMessage: nil)
        }
        return info
    }

    /// The next address past the reserved ones that Receive doesn't show either, for the caller to reserve. None once the
    /// wallet it was asked for is wiped.
    private func nextUnshown(
        addressType: LDKNode.AddressType, isCurrent: @escaping @Sendable () -> Bool = { true }
    ) async throws -> LightningService.AddressDerivationInfo {
        let started = walletEpoch.withLock { $0 }
        let current: @Sendable () -> Bool = { [walletEpoch] in walletEpoch.withLock { $0 } == started && isCurrent() }
        var info = try await nextNonReserved(addressType: addressType, isCurrent: current, derive: operations.derive)
        while OnchainAddress.isSame(info.address, reusableOnchainAddress) {
            let previousIndex = info.index
            info = try await nextNonReserved(addressType: addressType, isCurrent: current, derive: operations.derive)
            guard info.index > previousIndex else { throw AppError(message: "Unable to advance reserved payment address", debugMessage: nil) }
        }
        return info
    }

    /// Reveals the app wallet's reserved addresses while no wipe holds wallet work: once the node runs and once the user
    /// monitors another address type.
    static func revealReservedForWallet() async {
        await shared.revealReserved(isCurrent: shared.walletCheck())
    }

    /// Whether the wallet of this call is still the app's and no wipe holds wallet work, for work that outlives its caller.
    nonisolated func walletCheck() async -> @Sendable () -> Bool {
        let started = walletEpoch.withLock { $0 }
        let wipe = await MainActor.run { WipeCoordinator.shared }
        return { [walletEpoch] in wipe.allowsWalletWork && walletEpoch.withLock { $0 } == started }
    }

    /// Reveals each monitored address type up to its highest reserved index once the node runs, as 3.2.0 did, so a
    /// restored wallet's scan finds a payment to a reserved address of a type Receive does not derive from.
    func revealReserved(isCurrent: @escaping @Sendable () -> Bool = { true }) async {
        let started = walletEpoch.withLock { $0 }
        let current: @Sendable () -> Bool = { [walletEpoch] in !Task.isCancelled && walletEpoch.withLock { $0 } == started && isCurrent() }
        let state = LightningService.addressTypeStateFromUserDefaults(defaults)
        for (addressTypeString, highestReserved) in highestReservedReceiveIndexByAddressType() {
            guard current() else { return }
            guard let addressType = LDKNode.AddressType.from(string: addressTypeString),
                  addressType == state.selectedType || state.monitoredTypes.contains(addressType)
            else { continue }
            do {
                try await operations.reveal(addressType, highestReserved, current)
            } catch {
                guard current(), !(error is CancellationError) else { return }
                Logger.warn("Reserved receive addresses not revealed: \(error)", context: "ReceiveAddressReservationStore")
            }
        }
    }

    // MARK: - Contacts

    /// An address for `contact`'s next payment list or for a request to them, reserved for good and recorded as theirs before
    /// the caller can send it: they keep it, paid or not, so neither Receive nor another list or request ever offers it
    /// again, also after a restore. One `isForList` is told to nobody before `startSending`, one `isForRequest`
    /// before `newRequestAddress` gives it out.
    func newAddress(
        for contact: String, addressType: LDKNode.AddressType? = nil, isForList: Bool = false, isForRequest: Bool = false,
        isCurrent: @escaping @Sendable () -> Bool = { true }
    ) async throws -> String {
        guard let contact = PubkyPublicKeyFormat.normalized(contact) else {
            throw AppError(message: "Unable to reserve an address for an unknown contact", debugMessage: nil)
        }
        try requireReadableLedger()
        let addressType = addressType ?? .fromStorage(defaults.string(forKey: "selectedAddressType"))
        let info = try await nextUnshown(addressType: addressType, isCurrent: isCurrent)
        reserve(info.index, addressType: addressType)
        ledger.contactAssignmentHistory[contact, default: []].append(
            PaykitGivenAddress(addressType: addressType.stringValue, receiveIndex: info.index, address: info.address)
        )
        if isForList || isForRequest {
            ledger.unsentAddresses = (ledger.unsentAddresses ?? []).union([info.address])
        }
        if isForRequest {
            ledger.unsentRequestAddresses = (ledger.unsentRequestAddresses ?? []).union([info.address])
        }
        persist()
        Self.walletBackupDataChangedSubject.send()
        return info.address
    }

    /// Makes the address for the app wallet's next request to `contact` while the user still fills it in, whatever screen
    /// shows meanwhile.
    nonisolated static func prepareRequestAddressForWallet(for contact: String) {
        Task { await shared.prepareRequestAddress(for: contact, isCurrent: shared.walletCheck()) }
    }

    /// Makes the address for the next request to `contact` and starts to back it up, so that sending waits for neither. It
    /// stays for the next request to them while none was sent. When it can't be made, sending makes it.
    func prepareRequestAddress(
        for contact: String, isCurrent: @escaping @Sendable () -> Bool = { true },
        backUp: @escaping () async -> Bool = { await BackupService.shared.backUpWalletBeforeSending(within: .seconds(30)) }
    ) async {
        let started = generation
        do {
            let address = try await unsentRequestAddress(for: contact, isCurrent: isCurrent)
            backUpRequestAddress(address, started: started, by: backUp)
        } catch {
            Logger.debug("No address ahead of a payment request: \(error)", context: "ReceiveAddressReservationStore")
        }
    }

    /// The address for a request to `contact`, never for another one from then on, whatever becomes of the send. Returns once
    /// a backup of the wallet holds it, or can't be made in `timeout`: a wallet restored from an earlier one could give the
    /// address away again, and the payment would count for the wrong request.
    func newRequestAddress(
        for contact: String, within timeout: Duration = .seconds(3),
        backUp: @escaping () async -> Bool = { await BackupService.shared.backUpWalletBeforeSending() }
    ) async throws -> String {
        let epoch = walletEpoch.withLock { $0 }
        let isCurrent: @Sendable () -> Bool = { [walletEpoch] in walletEpoch.withLock { $0 } == epoch }
        while true {
            let started = generation
            let address = try await unsentRequestAddress(for: contact, isCurrent: isCurrent)
            let madeAhead = requestAddressBackups[address]
            _ = await withDeadline(timeout) {
                if await madeAhead?.value != true, !Task.isCancelled {
                    _ = await self.backUpRequestAddress(address, started: started, by: backUp)?.value
                }
            }
            try Task.checkCancellation()
            guard isCurrent() else { throw CancellationError() }
            requestAddressBackups.removeValue(forKey: address)?.cancel()
            // Meanwhile another request can have taken it, or the backup found that another phone has it too.
            if ledger.unsentRequestAddresses?.remove(address) != nil {
                ledger.unsentAddresses?.remove(address)
                persist()
                return address
            }
        }
    }

    /// The address made for a request to `contact` that wasn't sent, of the type selected now and not paid, else a new one.
    /// Calls at the same time wait for one address, and make their own only when that fails.
    private func unsentRequestAddress(for contact: String, isCurrent: @escaping @Sendable () -> Bool) async throws -> String {
        let started = generation
        try check(started, isCurrent)
        let addressType = LDKNode.AddressType.fromStorage(defaults.string(forKey: "selectedAddressType"))
        let key = RequestAddressKey(contact: PubkyPublicKeyFormat.normalized(contact) ?? contact, addressType: addressType.stringValue)
        while true {
            let underWay = requestAddressPreparations[key]
            let preparation = underWay ?? Task {
                defer {
                    if generation == started {
                        requestAddressPreparations[key] = nil
                    }
                }
                return try await makeRequestAddress(for: contact, addressType: addressType, started: started, isCurrent: isCurrent)
            }
            requestAddressPreparations[key] = preparation
            let result = await preparation.result
            try check(started, isCurrent)
            switch result {
            case let .success(address) where ledger.unsentRequestAddresses?.contains(address) == true: return address
            case let .failure(error) where underWay == nil: throw error
            default: continue
            }
        }
    }

    private func makeRequestAddress(
        for contact: String, addressType: LDKNode.AddressType, started: Int, isCurrent: @escaping @Sendable () -> Bool
    ) async throws -> String {
        try check(started, isCurrent)
        let given = PubkyPublicKeyFormat.normalized(contact).flatMap { ledger.contactAssignmentHistory[$0] } ?? []
        for entry in given where entry.addressType == addressType.stringValue {
            guard let address = entry.address, ledger.unsentRequestAddresses?.contains(address) == true else { continue }
            let isUsed = try await operations.isUsed(address)
            try check(started, isCurrent)
            // Meanwhile a request can have taken it, or a merge have given it up.
            guard ledger.unsentRequestAddresses?.contains(address) == true else { continue }
            guard isUsed else { return address }
            // Another phone on this wallet gave it out before the two joined their records.
            giveUpUnsentAddresses(reservedIn: [:], orAmong: [address])
            persist()
            Self.walletBackupDataChangedSubject.send()
        }
        return try await newAddress(for: contact, addressType: addressType, isForRequest: true, isCurrent: isCurrent)
    }

    /// Joins the backup under way or made for `address`, else starts one. None once the address was sent or given up, or the
    /// wallet or its record replaced since `started`.
    @discardableResult
    private func backUpRequestAddress(_ address: String, started: Int, by backUp: @escaping () async -> Bool) -> Task<Bool, Never>? {
        guard generation == started, ledger.unsentRequestAddresses?.contains(address) == true else { return nil }
        if let backup = requestAddressBackups[address] {
            return backup
        }
        let backup = Task {
            let isBackedUp = await backUp()
            // A backup dropped before is cancelled, and the entry may be another one's by now.
            if !isBackedUp, !Task.isCancelled {
                requestAddressBackups[address] = nil
            }
            return isBackedUp
        }
        requestAddressBackups[address] = backup
        return backup
    }

    /// Ends what is under way for addresses of requests that weren't sent, as the wallet or its record is replaced.
    private func endRequestAddressWork() {
        requestAddressPreparations.values.forEach { $0.cancel() }
        requestAddressPreparations = [:]
        requestAddressBackups.values.forEach { $0.cancel() }
        requestAddressBackups = [:]
    }

    /// Whether no other phone on this wallet may have given out `address`, which `contact` was given here. Every address given
    /// here lies past those known until then, so another phone's reservations that reach it later say it may have. Once a
    /// backup holds it, that phone counts it among its own, and only a contact who got it there too tells.
    func isHeld(_ address: String, onlyBy contact: String, isBackedUp: Bool) -> Bool {
        guard let contact = PubkyPublicKeyFormat.normalized(contact),
              let given = ledger.contactAssignmentHistory[contact]?
                  .last(where: { $0.address.map { OnchainAddress.isSame($0, address) } == true }),
              !wasPublic(address)
        else { return false }
        let isAnothersToo = ledger.contactAssignmentHistory.contains { holder, addresses in
            holder != contact && addresses.contains { $0.isSameAddress(as: given) }
        }
        guard !isAnothersToo else { return false }
        return isBackedUp || ledger.restoredReservedReceiveIndexCeilingsByAddressType[given.addressType].map { given.receiveIndex > $0 } ?? true
    }

    /// Whether the list with `address` may go to `contact`, see `isHeld`. From then on the address counts as theirs for good,
    /// as they may have got it whatever becomes of the send.
    func startSending(_ address: String, to contact: String, isBackedUp: Bool) -> Bool {
        guard isHeld(address, onlyBy: contact, isBackedUp: isBackedUp) else { return false }
        if let unsent = ledger.unsentAddresses?.first(where: { OnchainAddress.isSame($0, address) }) {
            ledger.unsentAddresses?.remove(unsent)
            persist()
        }
        return true
    }

    /// `startSending` of many at once, so no join of another phone's records comes between them.
    func startSending(_ sendings: [(address: String, contact: String, isBackedUp: Bool)]) -> [Bool] {
        sendings.map { startSending($0.address, to: $0.contact, isBackedUp: $0.isBackedUp) }
    }

    /// The contact who got these addresses, all paid by one transaction, in a list or a request. Nil when none did, and when
    /// more than one did, as two phones on one wallet can give one address to two contacts before their records join.
    func contact(forAddresses addresses: [String]) async -> String? {
        await fillInAddresses()
        let paid = Set(addresses.map(OnchainAddress.comparable))
        let paidEntries = ledger.contactAssignmentHistory.values.joined().filter { entry in
            entry.address.map { paid.contains(OnchainAddress.comparable($0)) } == true
        }
        let contacts = ledger.contactAssignmentHistory.filter { _, given in
            given.contains { entry in paidEntries.contains { $0.isSameAddress(as: entry) } }
        }
        return contacts.count == 1 ? contacts.keys.first : nil
    }

    /// Works out the addresses 3.2 kept only the index of, once each. One the node can't give now, such as one of a type it
    /// doesn't monitor, stays without and is tried again at the next call.
    private func fillInAddresses() async {
        let started = walletEpoch.withLock { $0 }
        var resolved: [String: [UInt32: String]] = [:]
        for entry in ledger.contactAssignmentHistory.values.joined() where entry.address == nil {
            guard let addressType = LDKNode.AddressType.from(string: entry.addressType) else { continue }
            let address = try? await operations.resolve(addressType, entry.receiveIndex)
            guard walletEpoch.withLock({ $0 }) == started else { return }
            if let address {
                resolved[entry.addressType, default: [:]][entry.receiveIndex] = address
            }
        }
        guard !resolved.isEmpty, walletEpoch.withLock({ $0 }) == started else { return }
        ledger.contactAssignmentHistory = ledger.contactAssignmentHistory.mapValues { given in
            given.map { entry in
                var entry = entry
                entry.address = entry.address ?? resolved[entry.addressType]?[entry.receiveIndex]
                return entry
            }
        }
        persist()
    }

    // MARK: - Public Endpoint

    /// The address published as `publicKey`'s public on-chain endpoint: kept while unused and of a monitored type, else
    /// the next one past every reserved index, reserved for good so ordinary Receive never offers it.
    func publicAddress(
        for publicKey: String,
        addressType: LDKNode.AddressType? = nil,
        isMonitored: ((LDKNode.AddressType) -> Bool)? = nil,
        isCurrent: @escaping @Sendable () -> Bool = { true }
    ) async throws -> String {
        try requireReadableLedger()
        let addressType = addressType ?? .fromStorage(defaults.string(forKey: "selectedAddressType"))
        // The node always monitors the selected type, also when a restore left it out of the monitored list.
        let state = LightningService.addressTypeStateFromUserDefaults(defaults)
        let isMonitored = isMonitored ?? { $0 == state.selectedType || state.monitoredTypes.contains($0) }
        let started = generation
        try check(started, isCurrent)
        if let assignment = ledger.publicAssignments?[publicKey],
           let assignedType = LDKNode.AddressType.from(string: assignment.addressType), isMonitored(assignedType)
        {
            let address = try await operations.resolve(assignedType, assignment.receiveIndex)
            try check(started, isCurrent)
            let isUsed = try await operations.isUsed(address)
            try check(started, isCurrent)
            if !isUsed {
                return address
            }
        }

        if let highestReserved = highestReservedReceiveIndexByAddressType()[addressType.stringValue] {
            try await operations.reveal(addressType, highestReserved, isCurrent)
            try check(started, isCurrent)
        }
        var info = try await operations.derive(addressType, isCurrent)
        try check(started, isCurrent)
        while true {
            if canPublish(info, addressType: addressType) {
                // A restore can bring back history at addresses past every reserved index before the wallet's sync reaches
                // them, so a used one is skipped, as for Receive.
                let isUsed = try await operations.isUsed(info.address)
                try check(started, isCurrent)
                // Another phone's reservations can be merged in during the lookup.
                if !isUsed, canPublish(info, addressType: addressType) {
                    break
                }
            }
            let previousIndex = info.index
            info = try await operations.derive(addressType, isCurrent)
            try check(started, isCurrent)
            guard info.index > previousIndex else { throw AppError(message: "Unable to reserve public payment address", debugMessage: nil) }
        }
        reserve(info.index, addressType: addressType)
        ledger.publicAssignments = (ledger.publicAssignments ?? [:]).merging(
            [publicKey: StoredAssignment(addressType: addressType.stringValue, receiveIndex: info.index)]
        ) { $1 }
        persist()
        Self.walletBackupDataChangedSubject.send()
        return info.address
    }

    private func canPublish(_ info: LightningService.AddressDerivationInfo, addressType: LDKNode.AddressType) -> Bool {
        !OnchainAddress.isSame(info.address, reusableOnchainAddress) && !wasPublic(info.address)
            && !isReserved(receiveIndex: info.index, addressType: addressType)
    }

    /// Whether an earlier version published `address` for everyone.
    private func wasPublic(_ address: String) -> Bool {
        legacyPublicAddressesSnapshot()?.contains { OnchainAddress.isSame($0, address) } == true
    }

    func isUnavailableForReusableReceive(address: String) async -> Bool {
        guard !address.isEmpty else { return false }
        if wasPublic(address) {
            return true
        }

        for addressTypeString in highestReservedReceiveIndexByAddressType().keys {
            guard let addressType = LDKNode.AddressType.from(string: addressTypeString),
                  addressType.matchesAddressFormat(address, network: Env.network)
            else { continue }

            // An address a contact got is kept as text, so it is compared without being worked out again.
            let given = givenAddresses(ofType: addressTypeString)
            if given.values.contains(where: { OnchainAddress.isSame($0, address) }) {
                return true
            }

            // A restored backup keeps only each type's ceiling, and every index up to it stays reserved. The range is walked
            // in place, never collected, and each index is resolved once.
            var explicitIndexes = Array(ledger.reservedReceiveIndexesByAddressType[addressTypeString] ?? [])
            if let restoredCeiling = ledger.restoredReservedReceiveIndexCeilingsByAddressType[addressTypeString] {
                for receiveIndex in 0 ... restoredCeiling where given[receiveIndex] == nil {
                    if await isReserved(address, addressType, receiveIndex) {
                        return true
                    }
                }
                explicitIndexes.removeAll { $0 <= restoredCeiling }
            }
            for receiveIndex in explicitIndexes.sorted() where given[receiveIndex] == nil {
                if await isReserved(address, addressType, receiveIndex) {
                    return true
                }
            }
        }

        return false
    }

    /// The addresses of one type given to contacts, by index, without those still to be worked out.
    private func givenAddresses(ofType addressType: String) -> [UInt32: String] {
        let given = ledger.contactAssignmentHistory.values.joined().filter { $0.addressType == addressType }
        return Dictionary(given.compactMap { entry in entry.address.map { (entry.receiveIndex, $0) } }) { first, _ in first }
    }

    /// Whether `address` is the one at the reserved `receiveIndex`. Every await of the walk is here, so it fails closed:
    /// a caller cancelled at any point, or an index that can't be resolved, never lets the address count as free.
    private func isReserved(_ address: String, _ addressType: LDKNode.AddressType, _ receiveIndex: UInt32) async -> Bool {
        guard !Task.isCancelled, let resolved = try? await operations.resolve(addressType, receiveIndex) else { return true }
        return Task.isCancelled || OnchainAddress.isSame(resolved, address)
    }

    /// A clear or restore since `started`, a cancelled task or a caller no longer current stops the allocation.
    private func check(_ started: Int, _ isCurrent: @Sendable () -> Bool) throws {
        try Task.checkCancellation()
        guard generation == started, isCurrent() else { throw CancellationError() }
    }

    private func highestReservedReceiveIndexByAddressType() -> [String: UInt32] {
        var highest = ledger.reservedReceiveIndexesByAddressType.compactMapValues { $0.max() }
        for (addressType, ceiling) in ledger.restoredReservedReceiveIndexCeilingsByAddressType {
            highest[addressType] = max(highest[addressType] ?? 0, ceiling)
        }
        return highest
    }

    private func isReserved(receiveIndex: UInt32, addressType: LDKNode.AddressType) -> Bool {
        let addressTypeKey = addressType.stringValue
        if ledger.reservedReceiveIndexesByAddressType[addressTypeKey]?.contains(receiveIndex) == true {
            return true
        }
        if let restoredCeiling = ledger.restoredReservedReceiveIndexCeilingsByAddressType[addressTypeKey] {
            return receiveIndex <= restoredCeiling
        }
        return false
    }

    private func reserve(_ index: UInt32, addressType: LDKNode.AddressType) {
        ledger.reservedReceiveIndexesByAddressType[addressType.stringValue, default: []].insert(index)
    }

    private func clearReusableOnchainAddressIfReserved(started: Int, isCurrent: @Sendable () -> Bool) async {
        let reusableAddress = reusableOnchainAddress
        guard !reusableAddress.isEmpty, await isUnavailableForReusableReceive(address: reusableAddress),
              (try? check(started, isCurrent)) != nil, reusableAddress == reusableOnchainAddress
        else { return }

        defaults.set("", forKey: "onchainAddress")
    }

    private var reusableOnchainAddress: String {
        defaults.string(forKey: "onchainAddress") ?? ""
    }

    // MARK: - Persistence

    /// Which addresses someone holds is unknown without the ledger, so no one gets a new one.
    private func requireReadableLedger() throws {
        guard !storedLedgerWasUnreadable else {
            throw AppError(message: "Unable to allocate reserved payment address", debugMessage: "The stored ledger can't be read")
        }
    }

    private func persist() {
        guard !storedLedgerWasUnreadable else {
            Logger.warn("Kept the unreadable reservation ledger instead of replacing it", context: "ReceiveAddressReservationStore")
            return
        }
        do {
            try defaults.set(JSONEncoder().encode(ledger), forKey: Self.defaultsKey)
        } catch {
            Logger.error("Failed to persist receive address reservations: \(error)", context: "ReceiveAddressReservationStore")
        }
    }

    /// The schema Paykit v0.1 wrote. The address each contact had then was in `contactAssignments`: it joins those given, and
    /// nothing is written there any more, as an address given once never goes out again.
    private struct Ledger: Codable {
        static let empty = Ledger(
            version: ReceiveAddressReservationStore.schemaVersion,
            reservedReceiveIndexesByAddressType: [:],
            contactAssignments: [:],
            contactAssignmentHistory: [:],
            restoredReservedReceiveIndexCeilingsByAddressType: [:]
        )

        var version: Int
        var reservedReceiveIndexesByAddressType: [String: Set<UInt32>]
        var contactAssignments: [String: StoredAssignment]
        /// Every address each contact got, by the contact's normalized public key.
        var contactAssignmentHistory: [String: [PaykitGivenAddress]]
        var restoredReservedReceiveIndexCeilingsByAddressType: [String: UInt32]
        var publicAssignments: [String: StoredAssignment]?
        /// Those in the history whose payment list or request never started to go out, so no contact knows them. On this device
        /// only.
        var unsentAddresses: Set<String>?
        /// Those of them made for a request, which the next request to their contact takes.
        var unsentRequestAddresses: Set<String>?

        func keepingCurrentAssignmentsAsGiven() -> Ledger {
            var ledger = self
            for (contact, assignment) in contactAssignments {
                let current = PaykitGivenAddress(addressType: assignment.addressType, receiveIndex: assignment.receiveIndex)
                if contactAssignmentHistory[contact]?.contains(where: { $0.isSameAddress(as: current) }) != true {
                    ledger.contactAssignmentHistory[contact, default: []].append(current)
                }
            }
            ledger.contactAssignments = [:]
            return ledger
        }
    }

    private struct RequestAddressKey: Hashable {
        let contact: String
        let addressType: String
    }

    private struct StoredAssignment: Codable {
        var addressType: String
        var receiveIndex: UInt32
    }
}
