import BitkitCore
import Foundation

// This file must stay out of the notification extension target, see `OnchainWalletService`.

/// The calls of `OnchainWalletService` that load watch-only accounts, so that a test can stand in for it.
protocol OnchainWatchOnlyWallet: Sendable {
    var openWalletIndex: Int? { get async }
    /// Changes with each wallet that opens or closes.
    var openCount: Int { get async }
    func accounts() async throws -> [OnchainAccount]
    func addAccount(_ account: OnchainAccount, xpub: String, revealToIndex: UInt32?) async throws
    func removeAccount(_ account: OnchainAccount) async throws
}

extension OnchainWalletService: OnchainWatchOnlyWallet {}

/// Loads the tracked watch-only accounts into the bitkit-core wallet. ldk-node gets none.
final class OnchainWatchOnlyAccounts: WatchOnlyAccountTracker {
    private static let context = "OnchainWatchOnlyAccounts"

    private let wallet: any OnchainWatchOnlyWallet
    /// A new account hands out no address before its scan.
    private let onAdded: @MainActor @Sendable () -> Void
    /// The accounts the wallet with this `openCount` refused for good. They are not tried again before the next open.
    private var refused: (openCount: Int, accounts: Set<Refused>) = (0, [])

    private struct Refused: Hashable {
        let account: OnchainAccount
        let xpub: String
    }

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
    /// others out. A failure is thrown at the end, one that another call can mend ahead of one that stays, see `canRetry`.
    /// An account that is not this seed's is tried once per open.
    func reconcileWatchOnlyAccountTracking(records: [WatchOnlyAccountRecord], managedRecords: [WatchOnlyAccountRecord]) async throws {
        guard let walletIndex = await wallet.openWalletIndex else { throw OnchainWalletNotOpen() }
        let wanted = records.filter {
            $0.walletIndex == walletIndex && ($0.setupState == .active || $0.setupState == .authorizing) && $0.isTrackingEnabled
        }
        let wantedAccounts = Set(wanted.compactMap(Self.account))
        let openCount = await wallet.openCount
        if refused.openCount != openCount {
            refused = (openCount, [])
        }
        let managed = Set(managedRecords.filter { $0.walletIndex == walletIndex }.compactMap(Self.account))

        var failure: Error?
        func note(_ error: Error) {
            if failure.map({ !Self.canRetry($0) && Self.canRetry(error) }) ?? true {
                failure = error
            }
        }
        let loaded = try await wallet.accounts()
        for account in loaded where managed.contains(account) && !wantedAccounts.contains(account) {
            do {
                try await wallet.removeAccount(account)
            } catch {
                Logger.error(
                    "Failed to unload watch-only account \(account.accountIndex): \(OnchainWalletService.redacted(error))", context: Self.context
                )
                note(error)
            }
        }

        var didAdd = false
        for record in wanted {
            guard let account = Self.account(record) else {
                note(WatchOnlyAccountError.invalidExtendedPublicKey)
                continue
            }
            let attempt = Refused(account: account, xpub: record.xpub)
            guard !loaded.contains(account), !refused.accounts.contains(attempt) else { continue }
            do {
                try await add(account, xpub: record.xpub)
                didAdd = true
            } catch {
                Logger.error(
                    "Failed to load watch-only account \(record.accountIndex): \(OnchainWalletService.redacted(error))", context: Self.context
                )
                if !Self.canRetry(error) {
                    refused.accounts.insert(attempt)
                }
                note(error)
            }
        }
        if didAdd {
            await onAdded()
        }
        if let failure {
            throw failure
        }
    }

    /// False for an account that is not this seed's or that this version does not know: another try does not change that.
    static func canRetry(_ error: Error) -> Bool {
        if case OnchainWalletError.AccountXpubMismatch = error {
            return false
        }
        return error as? WatchOnlyAccountError != .invalidExtendedPublicKey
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
