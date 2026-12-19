import Combine
import Foundation
import LDKNode
import os

/// Receive addresses that Paykit v0.1 handed to contacts or published as public endpoints, which stay published on
/// homeservers, so ordinary Receive must never offer them. Reads the ledger and legacy list Paykit v0.1 wrote.
actor ReceiveAddressReservationStore {
    static let shared = ReceiveAddressReservationStore()

    private static let walletBackupDataChangedSubject = PassthroughSubject<Void, Never>()

    nonisolated static var walletBackupDataChangedPublisher: AnyPublisher<Void, Never> {
        walletBackupDataChangedSubject.eraseToAnyPublisher()
    }

    private static let defaultsKey = "privatePaykitAddressReservations"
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
    /// Moves on with each `clear()`, so a reveal the wiped wallet started stops before the next wallet's node.
    private nonisolated let revealEpoch = OSAllocatedUnfairLock(initialState: 0)
    private var ledger: Ledger
    /// Moves on at each clear or restore, so a public address resolved across one is not saved over it.
    private var generation = 0

    init(defaults: UserDefaults = .standard, operations: AddressOperations = .live) {
        self.defaults = defaults
        self.operations = operations
        if let data = defaults.data(forKey: Self.defaultsKey), let decoded = try? JSONDecoder().decode(Ledger.self, from: data) {
            ledger = decoded
        } else {
            ledger = .empty
        }
    }

    // MARK: - Backup

    func backupSnapshot() -> [String: UInt32]? {
        let highest = highestReservedReceiveIndexByAddressType()
        return highest.isEmpty ? nil : highest
    }

    func legacyPublicAddressesSnapshot() -> [String]? {
        let addresses = defaults.stringArray(forKey: Self.legacyPublicAddressesKey) ?? []
        return addresses.isEmpty ? nil : addresses
    }

    func restoreBackup(_ highestReservedReceiveIndexByAddressType: [String: UInt32]?, legacyPublicAddresses: [String]? = nil) {
        generation += 1
        let legacyAddresses = Set(legacyPublicAddressesSnapshot() ?? []).union(legacyPublicAddresses ?? [])
        defaults.set(legacyAddresses.sorted(), forKey: Self.legacyPublicAddressesKey)
        var ceilings = self.highestReservedReceiveIndexByAddressType()
        for (addressType, ceiling) in highestReservedReceiveIndexByAddressType ?? [:] {
            ceilings[addressType] = max(ceilings[addressType] ?? 0, ceiling)
        }

        // An older backup cannot release addresses that this wallet already exposed.
        ledger = Ledger(
            version: Self.schemaVersion,
            reservedReceiveIndexesByAddressType: [:],
            contactAssignments: [:],
            contactAssignmentHistory: [:],
            restoredReservedReceiveIndexCeilingsByAddressType: ceilings
        )
        persist()

        if !ceilings.isEmpty || !legacyAddresses.isEmpty {
            defaults.removeObject(forKey: "onchainAddress")
        }
    }

    func clear() {
        revealEpoch.withLock { $0 += 1 }
        generation += 1
        defaults.removeObject(forKey: Self.legacyPublicAddressesKey)
        ledger = .empty
        defaults.removeObject(forKey: Self.defaultsKey)
        Self.walletBackupDataChangedSubject.send()
    }

    // MARK: - Reusable Receive

    /// A fresh address of the selected type for the wallet's own Savings, never one a contact holds or Paykit published.
    func nextSavingsAddress() async throws -> String {
        let addressType = LDKNode.AddressType.fromStorage(defaults.string(forKey: "selectedAddressType"))
        return try await nextNonReservedReceiveAddress(addressType: addressType) {
            try await LightningService.shared.newAddressInfoForType($0, isCurrent: $1)
        }
    }

    /// Derives the next receive address past every reserved index, legacy public address and used address.
    func nextNonReservedReceiveAddress(
        addressType: LDKNode.AddressType, isCurrent: @escaping @Sendable () -> Bool = { true }, derive: Derive
    ) async throws -> String {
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
            if legacyPublicAddressesSnapshot()?.contains(info.address) == true {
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
        return info.address
    }

    /// Reveals the app wallet's reserved addresses while no wipe holds wallet work: once the node runs, and once the user
    /// monitors another address type.
    static func revealReservedForWallet() async {
        let wipe = await MainActor.run { WipeCoordinator.shared }
        await shared.revealReserved(isCurrent: { wipe.allowsWalletWork })
    }

    /// Reveals each monitored address type up to its highest reserved index once the node runs, as 3.2.0 did, so a
    /// restored wallet's scan finds a payment to a reserved address of a type Receive does not derive from.
    func revealReserved(isCurrent: @escaping @Sendable () -> Bool = { true }) async {
        let started = revealEpoch.withLock { $0 }
        let current: @Sendable () -> Bool = { [revealEpoch] in !Task.isCancelled && revealEpoch.withLock { $0 } == started && isCurrent() }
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

    // MARK: - Public Endpoint

    /// The address published as `publicKey`'s public on-chain endpoint: kept while unused and of a monitored type, else
    /// the next one past every reserved index, reserved for good so ordinary Receive never offers it.
    func publicAddress(
        for publicKey: String,
        addressType: LDKNode.AddressType? = nil,
        isMonitored: ((LDKNode.AddressType) -> Bool)? = nil,
        isCurrent: @escaping @Sendable () -> Bool = { true }
    ) async throws -> String {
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
            if info.address != reusableOnchainAddress, legacyPublicAddressesSnapshot()?.contains(info.address) != true,
               !isReserved(receiveIndex: info.index, addressType: addressType)
            {
                // A restore can bring back history at addresses past every reserved index before the wallet's sync reaches
                // them, so a used one is skipped, as for Receive.
                let isUsed = try await operations.isUsed(info.address)
                try check(started, isCurrent)
                if !isUsed {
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

    func isUnavailableForReusableReceive(address: String) async -> Bool {
        guard !address.isEmpty else { return false }
        if legacyPublicAddressesSnapshot()?.contains(address) == true {
            return true
        }

        for addressTypeString in highestReservedReceiveIndexByAddressType().keys {
            guard let addressType = LDKNode.AddressType.from(string: addressTypeString),
                  addressType.matchesAddressFormat(address, network: Env.network)
            else { continue }

            // A restored backup keeps only each type's ceiling, and every index up to it stays reserved. The range is walked
            // in place, never collected, and each index is resolved once.
            var explicitIndexes = Array(ledger.reservedReceiveIndexesByAddressType[addressTypeString] ?? [])
            if let restoredCeiling = ledger.restoredReservedReceiveIndexCeilingsByAddressType[addressTypeString] {
                for receiveIndex in 0 ... restoredCeiling {
                    if await isReserved(address, addressType, receiveIndex) {
                        return true
                    }
                }
                explicitIndexes.removeAll { $0 <= restoredCeiling }
            }
            for receiveIndex in explicitIndexes.sorted() {
                if await isReserved(address, addressType, receiveIndex) {
                    return true
                }
            }
        }

        return false
    }

    /// Whether `address` is the one at the reserved `receiveIndex`. Every await of the walk is here, so it fails closed:
    /// a caller cancelled at any point, or an index that can't be resolved, never lets the address count as free.
    private func isReserved(_ address: String, _ addressType: LDKNode.AddressType, _ receiveIndex: UInt32) async -> Bool {
        guard !Task.isCancelled, let resolved = try? await operations.resolve(addressType, receiveIndex) else { return true }
        return Task.isCancelled || resolved == address
    }

    /// Whether `address` was handed out as a Paykit endpoint: a receive index this install reserved, or a legacy public
    /// address. An index known only from a restored backup's ceiling doesn't count, as on Android: below it lie ordinary
    /// receive addresses too. A derivation that fails throws rather than reading as never handed out.
    func isPaykitAddress(_ address: String) async throws -> Bool {
        guard !address.isEmpty else { return false }
        if legacyPublicAddressesSnapshot()?.contains(address) == true {
            return true
        }
        for (addressTypeString, indexes) in ledger.reservedReceiveIndexesByAddressType {
            guard let addressType = LDKNode.AddressType.from(string: addressTypeString),
                  addressType.matchesAddressFormat(address, network: Env.network)
            else { continue }
            for receiveIndex in indexes.sorted() {
                try Task.checkCancellation()
                if try await operations.resolve(addressType, receiveIndex) == address {
                    return true
                }
            }
        }
        return false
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

    private func persist() {
        do {
            try defaults.set(JSONEncoder().encode(ledger), forKey: Self.defaultsKey)
        } catch {
            Logger.error("Failed to persist receive address reservations: \(error)", context: "ReceiveAddressReservationStore")
        }
    }

    /// The schema Paykit v0.1 wrote; contact assignments are kept only so a write does not drop them.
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
        var contactAssignmentHistory: [String: [StoredAssignment]]
        var restoredReservedReceiveIndexCeilingsByAddressType: [String: UInt32]
        var publicAssignments: [String: StoredAssignment]?
    }

    private struct StoredAssignment: Codable {
        var addressType: String
        var receiveIndex: UInt32
    }
}
