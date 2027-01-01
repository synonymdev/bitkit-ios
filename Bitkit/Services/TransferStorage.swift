import Combine
import Foundation

/// Handles persistence of Transfer objects using UserDefaults
class TransferStorage {
    static let shared = TransferStorage()

    private let defaults: UserDefaults
    private let transfersKey = "transfers"

    /// Serializes each read-modify-write of the stored list, so concurrent writers don't drop each other's changes.
    private let lock = NSRecursiveLock()

    private let transfersChangedSubject = PassthroughSubject<Void, Never>()

    var transfersChangedPublisher: AnyPublisher<Void, Never> {
        transfersChangedSubject.eraseToAnyPublisher()
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// Insert a new transfer
    func insert(_ transfer: Transfer) throws {
        lock.lock()
        defer { lock.unlock() }
        var transfers = try getAll()
        transfers.append(transfer)
        try save(transfers)
        Logger.info("Inserted transfer: id=\(transfer.id) type=\(transfer.type)", context: "TransferStorage")
        transfersChangedSubject.send()
    }

    /// Update an existing transfer
    func update(_ transfer: Transfer) throws {
        lock.lock()
        defer { lock.unlock() }
        var transfers = try getAll()
        if let index = transfers.firstIndex(where: { $0.id == transfer.id }) {
            transfers[index] = transfer
            try save(transfers)
            Logger.info("Updated transfer: id=\(transfer.id)", context: "TransferStorage")
            transfersChangedSubject.send()
        }
    }

    /// Inserts the transfers whose id isn't stored yet, and settles a stored pending one that a transfer comes settled
    /// for, keeping the stored one's details; every other stored transfer stays as it is.
    /// A transfer on a channel in `claimedChannelIds`, which this node still holds a balance for, stays pending: the other
    /// device's node may not hold the channel and settles it early. With `nil` (this node's balances are unknown), every
    /// transfer on a channel stays pending.
    func insertMissingOrSettled(_ transfers: [Transfer], claimedChannelIds: Set<String>? = []) throws {
        lock.lock()
        defer { lock.unlock() }
        var allTransfers = try getAll()
        var changed = 0
        for transfer in transfers {
            if let index = allTransfers.firstIndex(where: { $0.id == transfer.id }) {
                let own = allTransfers[index]
                let heldHere = own.channelId.map { claimedChannelIds?.contains($0) ?? true } ?? false
                guard transfer.isSettled, !own.isSettled, !heldHere else { continue }
                allTransfers[index] = Transfer(
                    id: own.id,
                    type: own.type,
                    amountSats: own.amountSats,
                    channelId: own.channelId,
                    fundingTxId: own.fundingTxId,
                    lspOrderId: own.lspOrderId,
                    isSettled: true,
                    createdAt: own.createdAt,
                    settledAt: transfer.settledAt ?? own.settledAt,
                    claimableAtHeight: own.claimableAtHeight,
                    txTotalSats: own.txTotalSats,
                    preTransferOnchainSats: own.preTransferOnchainSats,
                    sweepShares: own.sweepShares
                )
            } else {
                allTransfers.append(transfer)
            }
            changed += 1
        }
        guard changed > 0 else { return }
        try save(allTransfers)
        Logger.info("Inserted or settled \(changed) transfers", context: "TransferStorage")
        transfersChangedSubject.send()
    }

    /// Upsert a list of transfers (insert or update)
    func upsertList(_ transfers: [Transfer]) throws {
        lock.lock()
        defer { lock.unlock() }
        var allTransfers = try getAll()
        var hasChanges = false

        for transfer in transfers {
            if let index = allTransfers.firstIndex(where: { $0.id == transfer.id }) {
                // Update existing
                allTransfers[index] = transfer
                hasChanges = true
            } else {
                // Insert new
                allTransfers.append(transfer)
                hasChanges = true
            }
        }

        if hasChanges {
            try save(allTransfers)
            Logger.info("Upserted \(transfers.count) transfers", context: "TransferStorage")
            transfersChangedSubject.send()
        }
    }

    /// Get all active (unsettled) transfers
    func getActiveTransfers() throws -> [Transfer] {
        let transfers = try getAll()
        return transfers.filter { !$0.isSettled }
    }

    /// Get a transfer by ID
    func getById(_ id: String) throws -> Transfer? {
        let transfers = try getAll()
        return transfers.first { $0.id == id }
    }

    /// Mark a transfer as settled
    func markSettled(id: String, settledAt: UInt64) throws {
        lock.lock()
        defer { lock.unlock() }
        var transfers = try getAll()
        if let index = transfers.firstIndex(where: { $0.id == id }) {
            let transfer = transfers[index]
            transfers[index] = Transfer(
                id: transfer.id,
                type: transfer.type,
                amountSats: transfer.amountSats,
                channelId: transfer.channelId,
                fundingTxId: transfer.fundingTxId,
                lspOrderId: transfer.lspOrderId,
                isSettled: true,
                createdAt: transfer.createdAt,
                settledAt: settledAt,
                claimableAtHeight: transfer.claimableAtHeight,
                txTotalSats: transfer.txTotalSats,
                preTransferOnchainSats: transfer.preTransferOnchainSats,
                sweepShares: transfer.sweepShares
            )
            try save(transfers)
            Logger.info("Marked transfer as settled: id=\(id)", context: "TransferStorage")
            transfersChangedSubject.send()
        }
    }

    /// Moves a transfer's countdown target, as a Spark exit learns when its timelocks mature.
    func updateClaimableAtHeight(id: String, claimableAtHeight: UInt32?) throws {
        lock.lock()
        defer { lock.unlock() }
        var transfers = try getAll()
        guard let index = transfers.firstIndex(where: { $0.id == id }), transfers[index].claimableAtHeight != claimableAtHeight else { return }
        let transfer = transfers[index]
        transfers[index] = Transfer(
            id: transfer.id,
            type: transfer.type,
            amountSats: transfer.amountSats,
            channelId: transfer.channelId,
            fundingTxId: transfer.fundingTxId,
            lspOrderId: transfer.lspOrderId,
            isSettled: transfer.isSettled,
            createdAt: transfer.createdAt,
            settledAt: transfer.settledAt,
            claimableAtHeight: claimableAtHeight,
            txTotalSats: transfer.txTotalSats,
            preTransferOnchainSats: transfer.preTransferOnchainSats,
            sweepShares: transfer.sweepShares
        )
        try save(transfers)
        transfersChangedSubject.send()
    }

    /// Adds the sweeps LDK reported for a close transfer's channel, keeping the ones recorded before.
    func addSweepShares(id: String, shares: [String: SweepShare]) throws {
        lock.lock()
        defer { lock.unlock() }
        var transfers = try getAll()
        guard let index = transfers.firstIndex(where: { $0.id == id }) else { return }
        let transfer = transfers[index]
        let recorded = transfer.sweepShares ?? [:]
        let merged = recorded.merging(shares.map { ($0.key.lowercased(), $0.value) }) { _, latest in latest }
        guard merged != recorded else { return }
        transfers[index] = Transfer(
            id: transfer.id,
            type: transfer.type,
            amountSats: transfer.amountSats,
            channelId: transfer.channelId,
            fundingTxId: transfer.fundingTxId,
            lspOrderId: transfer.lspOrderId,
            isSettled: transfer.isSettled,
            createdAt: transfer.createdAt,
            settledAt: transfer.settledAt,
            claimableAtHeight: transfer.claimableAtHeight,
            txTotalSats: transfer.txTotalSats,
            preTransferOnchainSats: transfer.preTransferOnchainSats,
            sweepShares: merged
        )
        try save(transfers)
        transfersChangedSubject.send()
    }

    /// Delete old settled transfers
    func deleteOldSettled(expirationTimestamp: UInt64) throws {
        lock.lock()
        defer { lock.unlock() }
        var transfers = try getAll()
        let originalCount = transfers.count
        transfers.removeAll { transfer in
            transfer.isSettled && (transfer.settledAt ?? 0) < expirationTimestamp
        }

        if transfers.count != originalCount {
            try save(transfers)
            Logger.info("Deleted \(originalCount - transfers.count) old settled transfers", context: "TransferStorage")
            transfersChangedSubject.send()
        }
    }

    func getAll() throws -> [Transfer] {
        lock.lock()
        defer { lock.unlock() }
        guard let data = defaults.data(forKey: transfersKey) else {
            return []
        }

        let decoder = JSONDecoder()
        return try decoder.decode([Transfer].self, from: data)
    }

    // MARK: - Private Helpers

    private func save(_ transfers: [Transfer]) throws {
        try WalletSession.requireCallerActive()
        let encoder = JSONEncoder()
        let data = try encoder.encode(transfers)
        defaults.set(data, forKey: transfersKey)
    }
}
