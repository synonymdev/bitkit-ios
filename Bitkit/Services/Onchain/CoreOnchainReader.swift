import BitkitCore
import Foundation
import LDKNode

// This file must stay out of the notification extension target, see `OnchainWalletService`.

/// The calls of `OnchainWalletService` the reader makes, so that a test can stand in for it.
protocol OnchainReadableWallet: Sendable {
    func facts() async throws -> OnchainWalletFacts
    func balance() async throws -> OnchainBalance
    func spendableOutputs() async throws -> [OnchainUtxo]
    func listedTransactions() async throws -> [String: UInt32]
}

extension OnchainWalletService: OnchainReadableWallet {}

/// The bitkit-core wallet's side of `OnchainReader`. ldk-node only adds the balances of its channels and their sweeps.
///
/// Before the wallet's first sync its own answers say nothing: an empty list there does not mean that a transaction is
/// unknown, and a balance of 0 is not the user's. They count as missing then, as while the wallet is closed.
struct CoreOnchainReader: OnchainReader, @unchecked Sendable {
    private static let lastSyncKey = "onchainLastSyncTime"

    let wallet: any OnchainReadableWallet
    let lightning: LightningService
    let defaults: UserDefaults

    init(wallet: any OnchainReadableWallet = OnchainWalletService.shared, lightning: LightningService = .shared, defaults: UserDefaults = .standard) {
        self.wallet = wallet
        self.lightning = lightning
        self.defaults = defaults
    }

    /// The numbers the app shows, which it keeps across restarts.
    @MainActor var lastBalance: OnchainBalance? {
        guard let total = defaults.object(forKey: "totalOnchainSats") as? Int else { return nil }
        return OnchainBalance(
            totalSats: UInt64(max(0, total)), spendableSats: UInt64(max(0, defaults.integer(forKey: "spendableOnchainBalanceSats")))
        )
    }

    @MainActor var lastSyncTime: UInt64? {
        (defaults.object(forKey: Self.lastSyncKey) as? Int).map { UInt64(max(0, $0)) }
    }

    static func clearSyncTime(defaults: UserDefaults) {
        defaults.removeObject(forKey: lastSyncKey)
    }

    @MainActor static func saveSyncTime(_ date: Date, defaults: UserDefaults = .standard) {
        defaults.set(Int(date.timeIntervalSince1970), forKey: lastSyncKey)
    }

    func balanceReading() async -> OnchainBalanceReading? {
        await OnchainBalanceReading(node: nodeBalances(), onchain: hasSynced() ? try? wallet.balance() : nil)
    }

    /// The coins are read between two equal balances: a sync can end between the calls.
    func balanceReadingWithOutputs() async -> OnchainBalanceReading? {
        guard await hasSynced(), var balance = try? await wallet.balance() else { return nil }
        for _ in 0 ..< 3 {
            guard let outputs = try? await wallet.spendableOutputs(), let after = try? await wallet.balance() else { return nil }
            if after == balance {
                return await OnchainBalanceReading(node: nodeBalances(), onchain: balance, outputs: outputs)
            }
            balance = after
        }
        return nil
    }

    func walletTxids() async -> Set<String>? {
        await listed().map { Set($0.keys) }
    }

    func confirmationHeights(txids: [String]) async -> [String: UInt32]? {
        guard let listed = await listed() else { return nil }
        return txids.reduce(into: [:]) { heights, txid in
            heights[txid] = listed[txid.lowercased()]
        }
    }

    /// The inputs and outputs of a transaction are stored with its activity.
    func transactionDetails(txid _: String, walletIndex _: Int) async -> BitkitCore.TransactionDetails? {
        nil
    }

    private func listed() async -> [String: UInt32]? {
        guard await hasSynced() else { return nil }
        return try? await wallet.listedTransactions()
    }

    private func hasSynced() async -> Bool {
        await (try? wallet.facts())?.syncedOnce == true
    }

    private func nodeBalances() async -> BalanceDetails? {
        await MainActor.run { lightning.balances }
    }
}
