import BitkitCore
import Foundation

/// Service for managing transfer operations
class TransferService {
    /// `TransferStorage.insert` rewrites the whole list, so concurrent creations must not interleave.
    private static let creationLock = NSLock()
    private let storage: TransferStorage
    private let coreService: CoreService
    private let recorder: NodeRemovalRecorder
    private let isRestorePending: () -> Bool

    init(
        storage: TransferStorage = .shared,
        coreService: CoreService = .shared,
        recorder: NodeRemovalRecorder = .shared,
        isRestorePending: @escaping () -> Bool = { BackupService.shared.hasPendingWalletRestore() }
    ) {
        self.storage = storage
        self.coreService = coreService
        self.recorder = recorder
        self.isRestorePending = isRestorePending
    }

    /// Get all active transfers as a publisher
    /// Note: Unlike Android's Flow, iOS returns array directly. Caller should poll or use Combine if reactive updates needed
    func getActiveTransfers() throws -> [Transfer] {
        return try storage.getActiveTransfers()
    }

    /// Create a new transfer
    func createTransfer(
        type: TransferType,
        amountSats: UInt64,
        channelId: String? = nil,
        fundingTxId: String? = nil,
        claimableAtHeight: UInt32? = nil,
        txTotalSats: UInt64? = nil,
        preTransferOnchainSats: UInt64? = nil
    ) async throws -> String {
        let id = UUID().uuidString
        let createdAt = UInt64(Date().timeIntervalSince1970)

        let transfer = Transfer(
            id: id,
            type: type,
            amountSats: amountSats,
            channelId: channelId,
            fundingTxId: fundingTxId,
            isSettled: false,
            createdAt: createdAt,
            settledAt: nil,
            claimableAtHeight: claimableAtHeight,
            txTotalSats: txTotalSats,
            preTransferOnchainSats: preTransferOnchainSats
        )

        try Self.creationLock.withLock { try storage.insert(transfer) }
        Logger.info("Created transfer: id=\(id) type=\(type) channelId=\(channelId ?? "nil")", context: "TransferService")

        return id
    }

    /// Mark a transfer as settled
    func markSettled(id: String) async throws {
        let settledAt = UInt64(Date().timeIntervalSince1970)
        try storage.markSettled(id: id, settledAt: settledAt)
        Logger.info("Settled transfer: \(id)", context: "TransferService")
    }

    /// Settles every transfer that only ldk-node could end: all but a Spark exit, whatever is known of its channel or
    /// order. A backup of an earlier version can bring them at any time. The paid orders without a channel go into the
    /// record for support first, so a failure to write them settles nothing yet.
    ///
    /// Nothing happens while a restore is pending: the activities and orders of the transfers can still be missing. The
    /// restore itself calls this with `duringRestore` once they are back.
    func syncTransferStates(duringRestore: Bool = false) async throws {
        guard duringRestore || !isRestorePending() else { return }
        let transfers = try storage.getAll()
        // The wallet can find a sweep long after its transfer settled
        await coreService.activity.markSweepsAsTransfers(Self.savedSweeps(in: transfers))

        let nodeTransfers = transfers.filter { !$0.isSettled && $0.type != .sparkExit }
        try await recorder.recordOrders(openTransfers: nodeTransfers)
        guard !nodeTransfers.isEmpty else { return }

        for transfer in nodeTransfers {
            if transfer.type.isToSpending() {
                await markFunding(of: transfer)
            }
            try await markSettled(id: transfer.id)
        }
    }

    /// The payment that funded a channel stays a transfer in the activity list, also when its channel is not known.
    private func markFunding(of transfer: Transfer) async {
        guard let fundingTxId = transfer.fundingTxId else { return }
        if let channelId = transfer.channelId {
            await coreService.activity.markOnchainActivityAsTransfer(txId: fundingTxId, channelId: channelId)
        } else {
            await coreService.activity.markOnchainActivityAsTransfer(txId: fundingTxId)
        }
    }

    /// The sweeps of closed channels that ldk-node reported to an earlier version, txid to channel id.
    static func savedSweeps(in transfers: [Transfer]) -> [String: String] {
        var sweeps: [String: String] = [:]
        for transfer in transfers {
            guard let channelId = transfer.channelId, let shares = transfer.sweepShares else { continue }
            for txid in shares.keys {
                sweeps[txid.lowercased()] = channelId
            }
        }
        return sweeps
    }
}
