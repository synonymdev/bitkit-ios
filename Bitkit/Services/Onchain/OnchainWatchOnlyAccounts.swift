import Foundation

// This file must stay out of the notification extension target, see `OnchainWalletService`.

/// The calls of `OnchainWalletService` that load watch-only accounts, so that a test can stand in for it.
protocol OnchainWatchOnlyWallet: Sendable {
    var openWalletIndex: Int? { get async }
    func accounts() async throws -> [OnchainAccount]
    func addAccount(_ account: OnchainAccount, xpub: String, revealToIndex: UInt32?) async throws
    func removeAccount(_ account: OnchainAccount) async throws
}

extension OnchainWalletService: OnchainWatchOnlyWallet {}

/// Loads the tracked watch-only accounts into the bitkit-core wallet. Not in use yet: `WatchOnlyAccountManager` loads
/// them into ldk-node until the app switches.
final class OnchainWatchOnlyAccounts: WatchOnlyAccountTracker {
    private static let context = "OnchainWatchOnlyAccounts"

    private let wallet: any OnchainWatchOnlyWallet
    /// A new account hands out no address before its scan.
    private let onAdded: @MainActor @Sendable () -> Void

    init(wallet: any OnchainWatchOnlyWallet, onAdded: @escaping @MainActor @Sendable () -> Void = {}) {
        self.wallet = wallet
        self.onAdded = onAdded
    }

    /// Without an open wallet only the caller's record changes: an open loads the accounts from the records, and
    /// `reconcileWatchOnlyAccountTracking` after it finds the ones that were saved meanwhile.
    func setWatchOnlyAccountTracking(accountIndex: UInt32, addressType: AddressType, xpub: String, enabled: Bool) async throws {
        guard await wallet.openWalletIndex != nil else {
            Logger.info("Watch-only account \(accountIndex) stored without a wallet; it loads when the wallet opens", context: Self.context)
            return
        }
        let account = OnchainAccount(addressType: addressType, accountIndex: accountIndex)
        let isLoaded = try await wallet.accounts().contains(account)
        if enabled, !isLoaded {
            try await add(account, xpub: xpub)
            await onAdded()
        } else if !enabled, isLoaded {
            try await wallet.removeAccount(account)
        }
    }

    /// Unloads the managed accounts nobody tracks any more and loads the missing ones. One that fails does not keep the
    /// others out; the first failure is thrown at the end, and the next call tries again.
    func reconcileWatchOnlyAccountTracking(records: [WatchOnlyAccountRecord], managedRecords: [WatchOnlyAccountRecord]) async throws {
        guard let walletIndex = await wallet.openWalletIndex else { throw OnchainWalletNotOpen() }
        let wanted = records.filter {
            $0.walletIndex == walletIndex && ($0.setupState == .active || $0.setupState == .authorizing) && $0.isTrackingEnabled
        }
        let wantedAccounts = Set(wanted.compactMap(Self.account))
        let managed = Set(managedRecords.filter { $0.walletIndex == walletIndex }.compactMap(Self.account))

        var failure: Error?
        let loaded = try await wallet.accounts()
        for account in loaded where managed.contains(account) && !wantedAccounts.contains(account) {
            do {
                try await wallet.removeAccount(account)
            } catch {
                Logger.error(
                    "Failed to unload watch-only account \(account.accountIndex): \(OnchainWalletService.redacted(error))", context: Self.context
                )
                failure = failure ?? error
            }
        }

        var didAdd = false
        for record in wanted {
            guard let account = Self.account(record) else {
                failure = failure ?? WatchOnlyAccountError.invalidExtendedPublicKey
                continue
            }
            guard !loaded.contains(account) else { continue }
            do {
                try await add(account, xpub: record.xpub)
                didAdd = true
            } catch {
                Logger.error(
                    "Failed to load watch-only account \(record.accountIndex): \(OnchainWalletService.redacted(error))", context: Self.context
                )
                failure = failure ?? error
            }
        }
        if didAdd {
            await onAdded()
        }
        if let failure {
            throw failure
        }
    }

    /// Whoever got the account's xpub hands out its first addresses without asking, so they are revealed with it. A load
    /// that fails halfway leaves no account behind.
    private func add(_ account: OnchainAccount, xpub: String) async throws {
        do {
            try await wallet.addAccount(account, xpub: xpub, revealToIndex: OnchainWalletService.watchOnlyPreReveal)
        } catch {
            if await (try? wallet.accounts())?.contains(account) == true {
                try? await wallet.removeAccount(account)
            }
            throw error
        }
    }

    private static func account(_ record: WatchOnlyAccountRecord) -> OnchainAccount? {
        AddressType.from(string: record.addressType).map { OnchainAccount(addressType: $0, accountIndex: record.accountIndex) }
    }
}
