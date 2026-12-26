import BitkitCore
import Foundation
import LDKNode

/// ldk-node's side of `OnchainReader`: every number is the one `LightningService` caches or records already.
struct LdkOnchainReader: OnchainReader, @unchecked Sendable {
    let lightning: LightningService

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
