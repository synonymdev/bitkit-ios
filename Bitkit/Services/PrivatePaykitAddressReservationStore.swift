import Combine
import Foundation
import os

actor PrivatePaykitAddressReservationStore {
    static let shared = PrivatePaykitAddressReservationStore()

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

    struct AddressOperations {
        var next: (AddressType, @escaping @Sendable () -> Bool) async throws -> OnchainAddress
        var resolve: (AddressType, UInt32) async throws -> String
        var reveal: (AddressType, UInt32, @escaping @Sendable () -> Bool) async throws -> Void
        var isUsed: (String) async throws -> Bool
        /// As `next`, for an address a contact gets. `nil` asks `next`.
        var nextForContact: ((AddressType, @escaping @Sendable () -> Bool) async throws -> OnchainAddress)?

        static let live = AddressOperations(
            next: { try await OnchainWallets.sending.newAddress(account: OnchainAccount(addressType: $0), isCurrent: $1) },
            resolve: {
                try await OnchainWallets.sending.addressAt(account: OnchainAccount(addressType: $0), keychain: .receive, index: $1).address
            },
            reveal: {
                try await OnchainWallets.sending.revealReceiveAddresses(account: OnchainAccount(addressType: $0), toIndex: $1, isCurrent: $2)
            },
            isUsed: { try await CoreService.shared.utility.isAddressUsed(address: $0) },
            nextForContact: {
                try await OnchainWallets.sending.newContactAddress(account: OnchainAccount(addressType: $0), isCurrent: $1)
            }
        )
    }

    private let defaults: UserDefaults
    private let operations: AddressOperations
    private nonisolated let publicAssignmentRevision = OSAllocatedUnfairLock(initialState: UUID())
    private(set) var attributionRevision: UInt64 = 0
    private var storedLedgerWasUnreadable = false
    private var ledger: Ledger {
        didSet {
            attributionRevision &+= 1
            if ledger.publicAssignments != oldValue.publicAssignments {
                publicAssignmentRevision.withLock { $0 = UUID() }
            }
        }
    }

    struct PublicAddressSnapshot: Sendable {
        let address: String
        let publicKey: String
        private let revision: UUID
        private let revisionState: OSAllocatedUnfairLock<UUID>

        init(address: String, publicKey: String, revision: UUID, revisionState: OSAllocatedUnfairLock<UUID>) {
            self.address = address
            self.publicKey = publicKey
            self.revision = revision
            self.revisionState = revisionState
        }

        func withCurrentReservation(_ acknowledge: (Bool) -> Void) {
            revisionState.withLock { acknowledge($0 == revision) }
        }
    }

    // MARK: - Initialization

    init(defaults: UserDefaults = .standard, operations: AddressOperations = .live) {
        self.defaults = defaults
        self.operations = operations

        if let data = defaults.data(forKey: Self.defaultsKey),
           let decoded = Self.decodeStoredLedger(data), decoded.version == Self.schemaVersion
        {
            ledger = decoded
        } else {
            ledger = .empty
            storedLedgerWasUnreadable = defaults.object(forKey: Self.defaultsKey) != nil
        }
    }

    // MARK: - Backup

    func backupSnapshot() -> [String: UInt32]? {
        let highestReservedReceiveIndexByAddressType = highestReservedReceiveIndexByAddressType()
        guard !highestReservedReceiveIndexByAddressType.isEmpty else {
            return nil
        }

        return highestReservedReceiveIndexByAddressType
    }

    func legacyPublicAddressesSnapshot() -> [String]? {
        let addresses = defaults.stringArray(forKey: Self.legacyPublicAddressesKey) ?? []
        return addresses.isEmpty ? nil : addresses
    }

    func restoreBackup(_ highestReservedReceiveIndexByAddressType: [String: UInt32]?, legacyPublicAddresses: [String]? = nil) {
        storedLedgerWasUnreadable = false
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

    /// Raises the reserved index ceilings and adds the legacy public addresses another device on this wallet backed up,
    /// keeping this device's own reservations and assignments.
    func mergeBackup(_ highestReservedReceiveIndexByAddressType: [String: UInt32], legacyPublicAddresses: [String]) {
        guard !storedLedgerWasUnreadable else {
            Logger.warn("Skipped merging reserved index ceilings into an unreadable reservation ledger", context: "PrivatePaykit")
            return
        }
        let currentAddresses = Set(legacyPublicAddressesSnapshot() ?? [])
        let addresses = currentAddresses.union(legacyPublicAddresses)
        let highest = ledger.restoredReservedReceiveIndexCeilingsByAddressType
        // Compared with the restored ceilings, not this device's own reservations: a ceiling equal to this device's own may
        // still mean the other device reserved an index below it, which the shown address may be. Indexes start at zero,
        // so a type with no restored ceiling takes the other device's, zero included.
        let raised = highestReservedReceiveIndexByAddressType.filter { entry in highest[entry.key].map { entry.value > $0 } ?? true }
        guard addresses != currentAddresses || !raised.isEmpty else { return }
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
        if addresses != currentAddresses {
            defaults.set(addresses.sorted(), forKey: Self.legacyPublicAddressesKey)
        }
        if !raised.isEmpty {
            ledger.restoredReservedReceiveIndexCeilingsByAddressType.merge(raised) { max($0, $1) }
            persist()
        }
        markWalletBackupDataChanged()
    }

    private static func decodeStoredLedger(_ data: Data) -> Ledger? {
        try? JSONDecoder().decode(Ledger.self, from: data)
    }

    // MARK: - Contact Assignments

    func contactPublicKey(forReservedAddress address: String) async -> String? {
        try? await contactPublicKeyForAttribution(forReservedAddress: address)
    }

    func contactPublicKeyForAttribution(forReservedAddress address: String) async throws -> String? {
        return try await ProfileOperationAdmission.shared.withOperation(access: .local) {
            try await contactPublicKey(for: address, assignments: contactAssignmentsForAttribution())
        }
    }

    func contactsForReceipt(
        _ contacts: PaykitReceivedPaymentContacts,
        outputAddresses: [String],
        expectedRevision: UInt64
    ) async throws -> PaykitReceivedPaymentContacts {
        try ProfileOperationAdmission.shared.checkReceiptAttribution()
        guard attributionRevision == expectedRevision else { throw ProfileRemovalStore.StoreError.changed }
        // Keep all outputs on the same snapshot, including when profile cleanup runs during derivation.
        let assignments = contactAssignmentsForAttribution()
        // Pending cleanup may have erased a reservation that conflicts with a retained request.
        if !contacts.isEmpty, assignments.isEmpty {
            _ = try ProfileOperationAdmission.shared.snapshot()
        }
        let result = try await contacts.includingReservations(for: outputAddresses) { address in
            try await self.contactPublicKey(for: address, assignments: assignments)
        }
        try ProfileOperationAdmission.shared.checkReceiptAttribution()
        return result
    }

    private func contactPublicKey(for address: String, assignments: [(publicKey: String, assignment: StoredAssignment)]) async throws -> String? {
        guard !address.isEmpty else { return nil }
        for (publicKey, assignment) in assignments {
            guard let addressType = AddressType.from(string: assignment.addressType),
                  addressType.matchesAddressFormat(address, network: Env.network)
            else { continue }
            if try await self.address(for: addressType, receiveIndex: assignment.receiveIndex) == address {
                return publicKey
            }
        }
        return nil
    }

    func currentContactPublicKey(forReservedAddress address: String) async -> String? {
        guard !address.isEmpty else { return nil }

        for (assignmentKey, assignment) in ledger.contactAssignments {
            guard let addressType = AddressType.from(string: assignment.addressType),
                  addressType.matchesAddressFormat(address, network: Env.network),
                  let reservedAddress = try? await self.address(for: addressType, receiveIndex: assignment.receiveIndex),
                  reservedAddress == address
            else { continue }

            return assignmentKey
        }

        return nil
    }

    func currentOrRotatedAddress(for publicKey: String) async throws -> String {
        return try await ProfileOperationAdmission.shared.withOperation {
            let assignmentKey = try Self.normalizedPublicKey(publicKey)
            if let existing = try await reservedAddressDetails(forAssignmentKey: assignmentKey) {
                guard isAddressTypeMonitored(existing.addressType) else {
                    clearCurrentContactAssignment(assignmentKey: assignmentKey)
                    return try await allocateAddress(forAssignmentKey: assignmentKey)
                }

                do {
                    let isUsed = try await operations.isUsed(existing.address)
                    if !isUsed {
                        return existing.address
                    }
                } catch {
                    Logger.warn(
                        "Unable to verify private Paykit address usage; skipping private address publication: \(error)",
                        context: "PrivatePaykit"
                    )
                    throw error
                }
            }

            return try await allocateAddress(forAssignmentKey: assignmentKey)
        }
    }

    func currentOrRotatedPublicAddress(for publicKey: String) async throws -> String {
        try await currentOrRotatedPublicAddressSnapshot(for: publicKey).address
    }

    func currentOrRotatedPublicAddressSnapshot(for publicKey: String) async throws -> PublicAddressSnapshot {
        try await ProfileOperationAdmission.shared.withOperation {
            // Its reserved indexes are unknown, so a new reservation could reuse one.
            try requireReadableLedger()
            let key = try Self.normalizedPublicKey(publicKey)
            let revision = publicAssignmentRevision.withLock { $0 }
            if let assignment = ledger.publicAssignments?[key],
               let addressType = AddressType.from(string: assignment.addressType),
               isAddressTypeMonitored(addressType)
            {
                let address = try await address(for: addressType, receiveIndex: assignment.receiveIndex)
                if try await !operations.isUsed(address) {
                    return PublicAddressSnapshot(address: address, publicKey: key, revision: revision, revisionState: publicAssignmentRevision)
                }
            }

            let addressType = AddressType.fromStorage(defaults.string(forKey: "selectedAddressType"))
            let receiveAddress = reusableOnchainAddress
            try await prepareReusableReceive(addressType: addressType)
            var info = try await nextAvailableAddressInfo(addressType: addressType, isForContact: true)
            if info.address == receiveAddress || info.address == reusableOnchainAddress {
                try await reconcileAddressTypeWithLdk(addressType, highestReserved: info.index)
                let previousIndex = info.index
                info = try await nextAvailableAddressInfo(addressType: addressType, isForContact: true)
                guard info.index > previousIndex, info.address != receiveAddress, info.address != reusableOnchainAddress else {
                    throw AppError(message: "Unable to reserve public payment address", debugMessage: nil)
                }
            }
            reserve(info.index, addressType: addressType)
            // Keep a revealed index excluded even when removal revoked its publication owner.
            persist()
            markWalletBackupDataChanged()
            try ProfileOperationAdmission.shared.checkCurrent()
            var assignments = ledger.publicAssignments ?? [:]
            assignments[key] = StoredAssignment(addressType: addressType.stringValue, receiveIndex: info.index)
            ledger.publicAssignments = assignments
            persist()
            markWalletBackupDataChanged()
            return PublicAddressSnapshot(
                address: info.address, publicKey: key,
                revision: publicAssignmentRevision.withLock { $0 }, revisionState: publicAssignmentRevision
            )
        }
    }

    func needsPublicAddressRotation(for publicKey: String) async throws -> Bool {
        let key = try Self.normalizedPublicKey(publicKey)
        guard let assignment = ledger.publicAssignments?[key],
              let addressType = AddressType.from(string: assignment.addressType)
        else { return false }
        guard isAddressTypeMonitored(addressType) else { return true }
        let address = try await address(for: addressType, receiveIndex: assignment.receiveIndex)
        return try await operations.isUsed(address)
    }

    private func reservedAddressDetails(forAssignmentKey assignmentKey: String) async throws -> (address: String, addressType: AddressType)? {
        guard let assignment = ledger.contactAssignments[assignmentKey],
              let addressType = AddressType.from(string: assignment.addressType)
        else { return nil }

        let address = try await address(for: addressType, receiveIndex: assignment.receiveIndex)
        return (address: address, addressType: addressType)
    }

    /// The highest reserved index of each address type as stored, for the on-chain wallet. Not through the actor, which
    /// waits for that wallet while it reserves. An index the ledger does not hold yet comes from the wallet itself.
    /// Throws when there is a ledger that cannot be read.
    nonisolated static func storedReservedIndexes(defaults: UserDefaults = .standard) throws -> [AddressType: UInt32] {
        guard defaults.object(forKey: defaultsKey) != nil else { return [:] }
        guard let data = defaults.data(forKey: defaultsKey), let ledger = decodeStoredLedger(data), ledger.version == schemaVersion else {
            throw ProfileRemovalStore.StoreError.unavailable
        }
        return highestReservedIndexes(ledger).reduce(into: [:]) { result, entry in
            if let addressType = AddressType.from(string: entry.key) {
                result[addressType] = entry.value
            }
        }
    }

    private func highestReservedReceiveIndexByAddressType() -> [String: UInt32] {
        Self.highestReservedIndexes(ledger)
    }

    private static func highestReservedIndexes(_ ledger: Ledger) -> [String: UInt32] {
        var highest = ledger.reservedReceiveIndexesByAddressType.compactMapValues { $0.max() }
        for (addressType, ceiling) in ledger.restoredReservedReceiveIndexCeilingsByAddressType {
            highest[addressType] = max(highest[addressType] ?? 0, ceiling)
        }
        return highest
    }

    private func contactAssignmentsForAttribution() -> [(publicKey: String, assignment: StoredAssignment)] {
        var seenAssignmentKeys = Set<String>()
        var assignments: [(publicKey: String, assignment: StoredAssignment)] = []

        for (assignmentKey, assignment) in ledger.contactAssignments {
            let key = Self.assignmentKey(assignment)
            guard seenAssignmentKeys.insert(key).inserted else { continue }
            assignments.append((publicKey: assignmentKey, assignment: assignment))
        }

        for (assignmentKey, history) in ledger.contactAssignmentHistory {
            for assignment in history {
                let key = Self.assignmentKey(assignment)
                guard seenAssignmentKeys.insert(key).inserted else { continue }
                assignments.append((publicKey: assignmentKey, assignment: assignment))
            }
        }

        return assignments
    }

    // MARK: - Rotation Detection

    func contactsWithUsedReservedAddresses() async -> [String] {
        var publicKeys: [String] = []

        for (assignmentKey, assignment) in ledger.contactAssignments {
            guard let addressType = AddressType.from(string: assignment.addressType),
                  let address = try? await address(for: addressType, receiveIndex: assignment.receiveIndex)
            else { continue }

            do {
                if try await operations.isUsed(address) {
                    publicKeys.append(assignmentKey)
                }
            } catch {
                Logger.warn(
                    "Unable to check private Paykit reserved address usage for \(PubkyPublicKeyFormat.redacted(assignmentKey)): \(error)",
                    context: "PrivatePaykit"
                )
            }
        }

        return Array(Set(publicKeys)).sorted()
    }

    // MARK: - Reusable Receive Protection

    func reconcileReservedIndexesWithLdk() async {
        for (addressTypeString, highestReserved) in highestReservedReceiveIndexByAddressType() {
            guard let addressType = AddressType.from(string: addressTypeString), isAddressTypeMonitored(addressType) else { continue }

            do {
                try await reconcileAddressTypeWithLdk(addressType, highestReserved: highestReserved)
            } catch {
                Logger.warn("Failed to reconcile private Paykit address reservations: \(error)", context: "PrivatePaykit")
            }
        }

        await clearReusableOnchainAddressIfReserved()
    }

    func nextNonReservedReceiveAddress(
        addressType: AddressType, isCurrent: @escaping @Sendable () -> Bool = { true }
    ) async throws -> String {
        try await prepareReusableReceive(addressType: addressType, isCurrent: isCurrent)
        let addressInfo = try await nextAvailableAddressInfo(addressType: addressType, isCurrent: isCurrent)
        return addressInfo.address
    }

    func isUnavailableForReusableReceive(address: String, addressType: AddressType) async -> Bool {
        if legacyPublicAddressesSnapshot()?.contains(address) == true {
            return true
        }
        guard !address.isEmpty,
              addressType.matchesAddressFormat(address, network: Env.network)
        else { return false }

        let addressTypeKey = addressType.stringValue
        for receiveIndex in ledger.reservedReceiveIndexesByAddressType[addressTypeKey] ?? [] {
            guard let reservedAddress = try? await self.address(for: addressType, receiveIndex: receiveIndex),
                  reservedAddress == address
            else { continue }

            return true
        }

        return false
    }

    func isUnavailableForReusableReceive(address: String) async -> Bool {
        guard !address.isEmpty else { return false }
        if legacyPublicAddressesSnapshot()?.contains(address) == true {
            return true
        }

        for addressTypeString in highestReservedReceiveIndexByAddressType().keys {
            guard let addressType = AddressType.from(string: addressTypeString),
                  await isUnavailableForReusableReceive(address: address, addressType: addressType)
            else { continue }

            return true
        }

        return false
    }

    private func prepareReusableReceive(
        addressType: AddressType, isCurrent: @escaping @Sendable () -> Bool = { true }
    ) async throws {
        try checkAddressAllocation(isCurrent: isCurrent)
        if let highestReserved = highestReservedReceiveIndexByAddressType()[addressType.stringValue] {
            try await reconcileAddressTypeWithLdk(addressType, highestReserved: highestReserved, isCurrent: isCurrent)
        }

        await clearReusableOnchainAddressIfReserved(isCurrent: isCurrent)
    }

    private func checkAddressAllocation(isCurrent: @Sendable () -> Bool) throws {
        try Task.checkCancellation()
        guard isCurrent() else { throw CancellationError() }
    }

    private func isUnavailableForReusableReceive(receiveIndex: UInt32, addressType: AddressType) -> Bool {
        let addressTypeKey = addressType.stringValue
        let reservedIndexes = ledger.reservedReceiveIndexesByAddressType[addressTypeKey] ?? []
        if reservedIndexes.contains(receiveIndex) {
            return true
        }

        if let restoredCeiling = ledger.restoredReservedReceiveIndexCeilingsByAddressType[addressTypeKey],
           receiveIndex <= restoredCeiling
        {
            return true
        }

        return false
    }

    // MARK: - Cleanup

    func clear() {
        storedLedgerWasUnreadable = false
        defaults.removeObject(forKey: Self.legacyPublicAddressesKey)
        ledger = .empty
        defaults.removeObject(forKey: Self.defaultsKey)
        markWalletBackupDataChanged()
    }

    func validateWipedState() throws {
        guard ledger == .empty, defaults.object(forKey: Self.defaultsKey) == nil else { throw ProfileRemovalStore.StoreError.changed }
    }

    func clearContactAssignments() {
        guard !ledger.contactAssignments.isEmpty || !ledger.contactAssignmentHistory.isEmpty else { return }
        ledger.contactAssignments = [:]
        ledger.contactAssignmentHistory = [:]
        persist()
    }

    @discardableResult
    func clearContactAssignmentsForRemoval() throws -> Data {
        guard !storedLedgerWasUnreadable else { throw ProfileRemovalStore.StoreError.unavailable }
        if let stored = defaults.object(forKey: Self.defaultsKey) {
            guard let data = stored as? Data, let decoded = Self.decodeStoredLedger(data), decoded == ledger else {
                throw ProfileRemovalStore.StoreError.unavailable
            }
        } else if ledger != .empty {
            throw ProfileRemovalStore.StoreError.unavailable
        }
        var cleared = ledger
        cleared.contactAssignments = [:]
        cleared.contactAssignmentHistory = [:]
        let encoded = try JSONEncoder().encode(cleared)
        defaults.set(encoded, forKey: Self.defaultsKey)
        ledger = cleared
        markWalletBackupDataChanged()
        return encoded
    }

    func validateRemovalState(_ encoded: Data) throws {
        #if DEBUG
            try ProfileRemovalTestFault.check("reservations:acknowledge")
        #endif
        guard Self.decodeStoredLedger(encoded) == ledger, defaults.data(forKey: Self.defaultsKey) == encoded else {
            throw ProfileRemovalStore.StoreError.changed
        }
    }

    func clearContactAssignment(publicKey: String) {
        clearContactAssignments(publicKeys: [publicKey])
    }

    func clearContactAssignments(publicKeys: [String]) {
        let normalizedKeys = Set(publicKeys.compactMap(PubkyPublicKeyFormat.normalized))

        let previousCount = ledger.contactAssignments.count
        let previousHistoryCount = ledger.contactAssignmentHistory.count
        ledger.contactAssignments = ledger.contactAssignments.filter { !normalizedKeys.contains($0.key) }
        ledger.contactAssignmentHistory = ledger.contactAssignmentHistory.filter { !normalizedKeys.contains($0.key) }
        let removedCurrent = ledger.contactAssignments.count != previousCount
        let removedHistory = ledger.contactAssignmentHistory.count != previousHistoryCount
        guard removedCurrent || removedHistory else { return }

        persist()
    }

    func clearContactAssignments(excludingPublicKeys publicKeys: [String]) {
        let normalizedKeys = Set(publicKeys.compactMap(PubkyPublicKeyFormat.normalized))
        let previousCount = ledger.contactAssignments.count
        let previousHistoryCount = ledger.contactAssignmentHistory.count
        ledger.contactAssignments = ledger.contactAssignments.filter { normalizedKeys.contains($0.key) }
        ledger.contactAssignmentHistory = ledger.contactAssignmentHistory
            .filter { normalizedKeys.contains($0.key) }
        guard ledger.contactAssignments.count != previousCount || ledger.contactAssignmentHistory.count != previousHistoryCount else { return }

        persist()
    }

    private func clearCurrentContactAssignment(assignmentKey: String) {
        guard ledger.contactAssignments.removeValue(forKey: assignmentKey) != nil else { return }

        persist()
    }

    // MARK: - Private Address Allocation

    private func allocateAddress(forAssignmentKey assignmentKey: String) async throws -> String {
        try requireReadableLedger()
        let addressType = AddressType.fromStorage(defaults.string(forKey: "selectedAddressType"))
        let addressTypeKey = addressType.stringValue

        try await prepareReusableReceive(addressType: addressType)

        let addressInfo = try await nextAvailableAddressInfo(addressType: addressType, isForContact: true)

        reserve(addressInfo.index, addressType: addressType)

        // Keep the already-revealed index excluded even if profile ownership ended during LDK allocation.
        persist()
        markWalletBackupDataChanged()
        try ProfileOperationAdmission.shared.checkCurrent()
        let assignment = StoredAssignment(
            addressType: addressTypeKey,
            receiveIndex: addressInfo.index
        )
        ledger.contactAssignments[assignmentKey] = assignment
        rememberContactAssignmentForAttribution(assignmentKey: assignmentKey, assignment: assignment)
        persist()
        markWalletBackupDataChanged()
        await ensureReusableOnchainAddress(afterReserving: addressInfo.address, addressType: addressType)

        return addressInfo.address
    }

    private func reserve(_ index: UInt32, addressType: AddressType) {
        ledger.reservedReceiveIndexesByAddressType[addressType.stringValue, default: []].insert(index)
    }

    private func nextAvailableAddressInfo(
        addressType: AddressType, isForContact: Bool = false, isCurrent: @escaping @Sendable () -> Bool = { true }
    ) async throws -> OnchainAddress {
        let next = isForContact ? operations.nextForContact ?? operations.next : operations.next
        try checkAddressAllocation(isCurrent: isCurrent)
        var info = try await next(addressType, isCurrent)
        try checkAddressAllocation(isCurrent: isCurrent)
        while legacyPublicAddressesSnapshot()?.contains(info.address) == true {
            reserve(info.index, addressType: addressType)
            persist()
            markWalletBackupDataChanged()
            try await reconcileAddressTypeWithLdk(addressType, highestReserved: info.index, isCurrent: isCurrent)
            let previousIndex = info.index
            try checkAddressAllocation(isCurrent: isCurrent)
            info = try await next(addressType, isCurrent)
            try checkAddressAllocation(isCurrent: isCurrent)
            guard info.index > previousIndex else { throw AppError(message: "Unable to advance reserved payment address", debugMessage: nil) }
        }
        guard !isUnavailableForReusableReceive(receiveIndex: info.index, addressType: addressType) else {
            throw AppError(message: "Unable to allocate reserved payment address", debugMessage: nil)
        }
        return info
    }

    private func rememberContactAssignmentForAttribution(assignmentKey: String, assignment: StoredAssignment) {
        var history = ledger.contactAssignmentHistory[assignmentKey] ?? []
        guard !history.contains(assignment) else { return }

        history.append(assignment)
        ledger.contactAssignmentHistory[assignmentKey] = history
    }

    // MARK: - LDK Address Index APIs

    private func reconcileAddressTypeWithLdk(
        _ addressType: AddressType, highestReserved: UInt32, isCurrent: @escaping @Sendable () -> Bool = { true }
    ) async throws {
        try await operations.reveal(addressType, highestReserved, isCurrent)
    }

    private func address(for addressType: AddressType, receiveIndex: UInt32) async throws -> String {
        try await operations.resolve(addressType, receiveIndex)
    }

    private static func assignmentKey(_ assignment: StoredAssignment) -> String {
        "\(assignment.addressType):\(assignment.receiveIndex)"
    }

    private static func normalizedPublicKey(_ publicKey: String) throws -> String {
        guard let normalizedKey = PubkyPublicKeyFormat.normalized(publicKey) else {
            throw PrivatePaykitError.privateUnavailable
        }
        return normalizedKey
    }

    // MARK: - Cached Receive Address

    private var reusableOnchainAddress: String {
        defaults.string(forKey: "onchainAddress") ?? ""
    }

    private func ensureReusableOnchainAddress(afterReserving reservedAddress: String, addressType: AddressType) async {
        let currentAddress = reusableOnchainAddress
        let currentIsUnavailable = await isUnavailableForReusableReceive(address: currentAddress)
        if !currentAddress.isEmpty, currentAddress != reservedAddress, !currentIsUnavailable {
            return
        }

        do {
            let replacement = try await nextNonReservedReceiveAddress(addressType: addressType)
            defaults.set(replacement, forKey: "onchainAddress")
        } catch {
            defaults.set("", forKey: "onchainAddress")
            Logger.warn("Failed to refresh reusable receive address after private Paykit reservation: \(error)", context: "PrivatePaykit")
        }
    }

    private func clearReusableOnchainAddressIfReserved(isCurrent: @Sendable () -> Bool = { true }) async {
        let reusableAddress = reusableOnchainAddress
        guard !reusableAddress.isEmpty, await isUnavailableForReusableReceive(address: reusableAddress),
              !Task.isCancelled, isCurrent(), reusableAddress == reusableOnchainAddress
        else { return }

        defaults.set("", forKey: "onchainAddress")
    }

    // MARK: - Address Type Monitoring

    private func isAddressTypeMonitored(_ addressType: AddressType) -> Bool {
        let state = LightningService.addressTypeStateFromUserDefaults(defaults)
        return addressType == state.selectedType || state.monitoredTypes.contains(addressType)
    }

    // MARK: - Persistence

    private func persist() {
        // A stored ledger this version cannot read keeps its reservations: only a restore or a wipe may replace it.
        guard !storedLedgerWasUnreadable else {
            Logger.warn("Kept the unreadable private Paykit reservation ledger instead of replacing it", context: "PrivatePaykit")
            return
        }
        Self.persist(ledger: ledger, defaults: defaults)
    }

    /// A wallet backup taken now would carry none of the unreadable ledger's reserved index ceilings.
    func requireReadableForBackup() throws {
        try requireReadableLedger()
    }

    private func requireReadableLedger() throws {
        guard !storedLedgerWasUnreadable else { throw ProfileRemovalStore.StoreError.unavailable }
    }

    private static func persist(ledger: Ledger, defaults: UserDefaults) {
        do {
            let encoded = try JSONEncoder().encode(ledger)
            defaults.set(encoded, forKey: Self.defaultsKey)
        } catch {
            Logger.error("Failed to persist private Paykit reservation ledger: \(error)", context: "PrivatePaykit")
        }
    }

    private func markWalletBackupDataChanged() {
        Self.walletBackupDataChangedSubject.send()
    }

    // MARK: - Models

    private struct Ledger: Codable, Equatable {
        static let empty = Ledger(
            version: PrivatePaykitAddressReservationStore.schemaVersion,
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

    private struct StoredAssignment: Codable, Equatable {
        var addressType: String
        var receiveIndex: UInt32
    }
}
