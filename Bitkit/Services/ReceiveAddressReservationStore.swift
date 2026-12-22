import Combine
import Foundation
import LDKNode
import os

/// Receive addresses another person holds, so ordinary Receive must never offer them: each payment request's own, and those
/// Paykit v0.1 handed to contacts or published as public endpoints, which stay published on homeservers. Continues the
/// ledger and legacy list Paykit v0.1 wrote.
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

        static let live = AddressOperations(
            resolve: { try await LightningService.shared.addressInfoForType($0, atIndex: $1).address },
            reveal: { try await LightningService.shared.revealReceiveAddresses(to: $1, forType: $0, isCurrent: $2) }
        )
    }

    private let defaults: UserDefaults
    private let operations: AddressOperations
    /// Moves on with each `clear()`, so a reveal the wiped wallet started stops before the next wallet's node.
    private nonisolated let revealEpoch = OSAllocatedUnfairLock(initialState: 0)
    private var ledger: Ledger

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

    /// A payment request's own address, reserved for good: its payer keeps it, paid or not, so neither Receive nor another
    /// request ever offers it again, also after a restore.
    func requestAddress(
        addressType: LDKNode.AddressType? = nil,
        isCurrent: @escaping @Sendable () -> Bool = { true },
        derive: Derive = { try await LightningService.shared.newAddressInfoForType($0, isCurrent: $1) }
    ) async throws -> String {
        let addressType = addressType ?? .fromStorage(defaults.string(forKey: "selectedAddressType"))
        var info = try await nextNonReserved(addressType: addressType, isCurrent: isCurrent, derive: derive)
        while info.address == reusableOnchainAddress {
            let previousIndex = info.index
            info = try await nextNonReserved(addressType: addressType, isCurrent: isCurrent, derive: derive)
            guard info.index > previousIndex else { throw AppError(message: "Unable to reserve payment request address", debugMessage: nil) }
        }
        reserve(info.index, addressType: addressType)
        ledger.requestReceiveIndexesByAddressType = (ledger.requestReceiveIndexesByAddressType ?? [:])
            .merging([addressType.stringValue: [info.index]]) { $0.union($1) }
        persist()
        Self.walletBackupDataChangedSubject.send()
        return info.address
    }

    /// Derives the next receive address past every reserved index and legacy public address.
    func nextNonReservedReceiveAddress(
        addressType: LDKNode.AddressType, isCurrent: @escaping @Sendable () -> Bool = { true }, derive: Derive
    ) async throws -> String {
        try await nextNonReserved(addressType: addressType, isCurrent: isCurrent, derive: derive).address
    }

    private func nextNonReserved(
        addressType: LDKNode.AddressType, isCurrent: @escaping @Sendable () -> Bool, derive: Derive
    ) async throws -> LightningService.AddressDerivationInfo {
        try checkAddressAllocation(isCurrent: isCurrent)
        if let highestReserved = highestReservedReceiveIndexByAddressType()[addressType.stringValue] {
            try await operations.reveal(addressType, highestReserved, isCurrent)
        }
        await clearReusableOnchainAddressIfReserved(isCurrent: isCurrent)

        try checkAddressAllocation(isCurrent: isCurrent)
        var info = try await derive(addressType, isCurrent)
        try checkAddressAllocation(isCurrent: isCurrent)
        while legacyPublicAddressesSnapshot()?.contains(info.address) == true {
            reserve(info.index, addressType: addressType)
            persist()
            Self.walletBackupDataChangedSubject.send()
            try await operations.reveal(addressType, info.index, isCurrent)
            let previousIndex = info.index
            try checkAddressAllocation(isCurrent: isCurrent)
            info = try await derive(addressType, isCurrent)
            try checkAddressAllocation(isCurrent: isCurrent)
            guard info.index > previousIndex else { throw AppError(message: "Unable to advance reserved payment address", debugMessage: nil) }
        }
        guard !isReserved(receiveIndex: info.index, addressType: addressType) else {
            throw AppError(message: "Unable to allocate reserved payment address", debugMessage: nil)
        }
        return info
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
    /// address. A payment request's address doesn't count: it takes that request's payment only. An index known only from a
    /// restored backup's ceiling doesn't count, as on Android: below it lie ordinary receive addresses too. A derivation
    /// that fails throws rather than reading as never handed out.
    func isPaykitAddress(_ address: String) async throws -> Bool {
        guard !address.isEmpty else { return false }
        if legacyPublicAddressesSnapshot()?.contains(address) == true {
            return true
        }
        for (addressTypeString, indexes) in ledger.reservedReceiveIndexesByAddressType {
            guard let addressType = LDKNode.AddressType.from(string: addressTypeString),
                  addressType.matchesAddressFormat(address, network: Env.network)
            else { continue }
            let requestIndexes = ledger.requestReceiveIndexesByAddressType?[addressTypeString] ?? []
            for receiveIndex in indexes.subtracting(requestIndexes).sorted() {
                try Task.checkCancellation()
                if try await operations.resolve(addressType, receiveIndex) == address {
                    return true
                }
            }
        }
        return false
    }

    private func checkAddressAllocation(isCurrent: @Sendable () -> Bool) throws {
        try Task.checkCancellation()
        guard isCurrent() else { throw CancellationError() }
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

    private func clearReusableOnchainAddressIfReserved(isCurrent: @Sendable () -> Bool) async {
        let reusableAddress = reusableOnchainAddress
        guard !reusableAddress.isEmpty, await isUnavailableForReusableReceive(address: reusableAddress),
              !Task.isCancelled, isCurrent(), reusableAddress == reusableOnchainAddress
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

    /// The schema Paykit v0.1 wrote; contact and public assignments are kept only so a write does not drop them.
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
        /// The reserved indexes that payment requests hold.
        var requestReceiveIndexesByAddressType: [String: Set<UInt32>]?
    }

    private struct StoredAssignment: Codable {
        var addressType: String
        var receiveIndex: UInt32
    }
}
