import Foundation

// This file must stay out of the notification extension target, see `OnchainWalletService`.

/// The calls of `OnchainWalletService` the reader makes, so that a test can stand in for it.
protocol OnchainReadableWallet: Sendable {
    func facts() async throws -> OnchainWalletFacts
    func balance() async throws -> OnchainBalance
    func listedTransactions() async throws -> [String: UInt32]
}

extension OnchainWalletService: OnchainReadableWallet {}

/// The bitkit-core wallet's side of `OnchainReader`.
///
/// Before the wallet's first sync its own answers say nothing: an empty list there does not mean that a transaction is
/// unknown, and a balance of 0 is not the user's. They count as missing then, as while the wallet is closed.
struct CoreOnchainReader: OnchainReader, @unchecked Sendable {
    private static let lastSyncKey = "onchainLastSyncTime"

    let wallet: any OnchainReadableWallet
    let defaults: UserDefaults

    init(wallet: any OnchainReadableWallet = OnchainWalletService.shared, defaults: UserDefaults = .standard) {
        self.wallet = wallet
        self.defaults = defaults
    }

    /// The numbers the app shows, which it keeps across restarts.
    @MainActor var lastBalance: OnchainBalance? {
        guard let total = defaults.object(forKey: "totalOnchainSats") as? Int else { return nil }
        return OnchainBalance(
            totalSats: UInt64(max(0, total)), spendableSats: UInt64(max(0, defaults.integer(forKey: "spendableOnchainBalanceSats")))
        )
    }

    static func clearSyncTime(defaults: UserDefaults) {
        defaults.removeObject(forKey: lastSyncKey)
    }

    @MainActor static func saveSyncTime(_ date: Date, defaults: UserDefaults = .standard) {
        defaults.set(Int(date.timeIntervalSince1970), forKey: lastSyncKey)
    }

    func balance() async -> OnchainBalance? {
        guard await hasSynced() else { return nil }
        return try? await wallet.balance()
    }

    func confirmationHeights(txids: [String]) async -> [String: UInt32]? {
        guard let listed = await listed() else { return nil }
        return txids.reduce(into: [:]) { heights, txid in
            heights[txid] = listed[txid.lowercased()]
        }
    }

    private func listed() async -> [String: UInt32]? {
        guard await hasSynced() else { return nil }
        return try? await wallet.listedTransactions()
    }

    private func hasSynced() async -> Bool {
        await (try? wallet.facts())?.syncedOnce == true
    }
}
