import BitkitCore
import Foundation
import LDKNode

/// ldk-node's side of `OnchainReader`. The balance, the sync time and the heights are the ones `LightningService` keeps;
/// the wallet's transactions, their details and the coins are read from the node at each call.
struct LdkOnchainReader: OnchainReader, @unchecked Sendable {
    let lightning: LightningService
    /// The node's payment list; tests replace it, as they run without a node.
    let listPayments: () async -> [PaymentDetails]?

    init(lightning: LightningService, listPayments: (() async -> [PaymentDetails]?)? = nil) {
        self.lightning = lightning
        self.listPayments = listPayments ?? { await lightning.listPayments() }
    }

    @MainActor var lastBalance: OnchainBalance? {
        lightning.balances.map(OnchainBalance.init(ldk:))
    }

    @MainActor var lastSyncTime: UInt64? {
        lightning.status?.latestOnchainWalletSyncTimestamp
    }

    /// ldk-node syncs the accounts beside its own wallet, such as Paykit Server accounts, in a pass of their own.
    var allAccountsSyncedHeight: UInt32? {
        lightning.allOnchainWalletsSyncedHeight
    }

    var ownAccountsSyncedHeight: UInt32? {
        lightning.walletOnchainSyncedHeight
    }

    func balanceReading() async -> OnchainBalanceReading? {
        await MainActor.run { lightning.balances }.map { OnchainBalanceReading(node: $0, onchain: OnchainBalance(ldk: $0)) }
    }

    func balanceReadingWithOutputs() async -> OnchainBalanceReading? {
        await lightning.balancesAndOutputs().map {
            OnchainBalanceReading(node: $0.balances, onchain: OnchainBalance(ldk: $0.balances), outputs: $0.outputs.map(OnchainUtxo.init(ldk:)))
        }
    }

    func walletTxids() async -> Set<String>? {
        await onchainPayments().map { Set($0.map { $0.txid.lowercased() }) }
    }

    func confirmationHeights(txids: [String]) async -> [String: UInt32]? {
        guard let payments = await onchainPayments() else { return nil }
        let asked = Dictionary(grouping: txids) { $0.lowercased() }
        var heights: [String: UInt32] = [:]
        for payment in payments {
            for txid in asked[payment.txid.lowercased()] ?? [] {
                heights[txid] = if case let .confirmed(_, height, _) = payment.status {
                    height
                } else {
                    0
                }
            }
        }
        return heights
    }

    private func onchainPayments() async -> [(txid: String, status: ConfirmationStatus)]? {
        await listPayments()?.compactMap { payment in
            guard case let .onchain(txid, status) = payment.kind else { return nil }
            return (txid, status)
        }
    }

    func transactionDetails(txid: String, walletIndex: Int) async -> BitkitCore.TransactionDetails? {
        await lightning.getTransactionDetails(txid: txid, walletIndex: walletIndex).map {
            ActivityService.coreTransactionDetails(txid: txid, $0)
        }
    }
}

extension OnchainBalance {
    /// The on-chain part of ldk-node's balances.
    init(ldk balances: BalanceDetails) {
        self.init(totalSats: balances.totalOnchainBalanceSats, spendableSats: balances.spendableOnchainBalanceSats)
    }
}
