import Foundation

// This file must stay out of the notification extension target, see `OnchainWalletService`.

/// Create, restore, the import from React Native and a wipe change which wallet this phone has, one at a time. The
/// first three hold the turn from the look for a stored seed until the new seed is saved, a wipe until it ended.
/// Not reentrant.
final class WalletIdentityTurn: Sendable {
    static let shared = WalletIdentityTurn()

    private let gate = OnchainTurnGate()

    func withTurn<T>(_ work: () async throws -> T) async rethrows -> T {
        try await gate.withTurn(work)
    }

    /// Throws `OnchainTurnGate.TimedOut` when the turn did not come within `limit`, and `work` does not run. A create, restore
    /// or import that runs while a wipe is asked for looks for that between its steps and ends without a seed.
    func withTurn<T>(within limit: Duration?, _ work: () async throws -> T) async throws -> T {
        try await gate.withTurn(within: limit, work)
    }
}

enum WalletSeedError: Error, Equatable {
    /// This phone has a wallet. Nothing was stopped, deleted or saved.
    case walletExists
    /// A wipe is asked for, access is blocked, or something else kept the wallet for too long. Nothing was deleted or saved.
    case refused
}

extension WalletSeedError: LocalizedError {
    var errorDescription: String? {
        switch self {
        case .walletExists: t("onboarding__error_wallet_exists")
        case .refused: t("onboarding__error_wallet_locked")
        }
    }
}

/// Puts a seed into the keychain. A stored seed is what makes a wallet exist, so it is saved last: an app that dies
/// before that has no wallet, and each flow can be started again. Whatever fails ends the flow there.
///
/// Of the files only those of the bitkit-core wallet are touched: never ldk-node's directory, anything on the VSS
/// server or a file of the React Native app.
struct WalletSeedWriter: Sendable {
    var turn = WalletIdentityTurn.shared
    /// How long create and restore wait for each turn somebody else has. Only waits that come before anything is deleted or
    /// written have an end, and the import from React Native, which nobody could start again, has none.
    var waitLimit: Duration = AppReset.waitTimeout
    var allowsWork: @MainActor @Sendable () -> Bool = { WipeCoordinator.shared.allowsWalletWork }
    /// Throws when the keychain cannot be read.
    var hasSeed: @Sendable (_ walletIndex: Int) throws -> Bool = { try Keychain.exists(key: .bip39Mnemonic(index: $0)) }
    var stopOnchainWallet: @Sendable (_ limit: Duration) async throws -> Void = {
        try await OnchainWalletService.shared.stop(within: $0)
        await OnchainWalletStarter.shared.reset()
    }

    var replaceOnchainWallet: @Sendable (_ walletIndex: Int, _ limit: Duration?) async throws -> Void = {
        try await OnchainWalletService.shared.wipeForUsedSeed(walletIndex: $0, within: $1)
        await OnchainWalletStarter.shared.reset()
    }

    /// See `OnchainCreatedMark`.
    var markCreated: @Sendable (_ walletIndex: Int, _ mnemonic: String, _ passphrase: String?) throws -> Void = {
        try OnchainCreatedMark().write(walletIndex: $0, mnemonic: $1, passphrase: $2)
    }

    var forgetRecord: @Sendable (_ walletIndex: Int, _ limit: Duration?) async throws -> Void = {
        try await OnchainWalletService.shared.forgetRecord(walletIndex: $0, within: $1)
    }

    var openOnchainWallet: @Sendable (_ walletIndex: Int) async -> Void = {
        await OnchainWalletStarter.shared.ensureOpen(walletIndex: $0)
    }

    /// See `WalletBackupRestoreGate.markPending`.
    var markRestore: @Sendable () throws -> Void = { try WalletBackupRestoreGate.keychain.markPending() }
    var forgetRestore: @Sendable () throws -> Void = { try WalletBackupRestoreGate.keychain.forget() }

    var deletePassphrase: @Sendable (_ walletIndex: Int) throws -> Void = { try Keychain.delete(key: .bip39Passphrase(index: $0)) }
    var savePassphrase: @Sendable (_ walletIndex: Int, _ passphrase: String) throws -> Void = {
        try Keychain.saveString(key: .bip39Passphrase(index: $0), str: $1)
    }

    var saveSeed: @Sendable (_ walletIndex: Int, _ mnemonic: String) throws -> Void = {
        try Keychain.saveString(key: .bip39Mnemonic(index: $0), str: $1)
    }

    /// Runs `prepare` before anything is saved and `whenSaved` after it, in the same turn. What the new wallet depends on
    /// belongs into `prepare`: an app that dies after the seed was saved does not run the flow again.
    ///
    /// Only here the mark is written that lets a wallet open without a scan. It is there before the seed, and without it
    /// the wallet does one scan too many. The wallet opens after the turn, so that a wipe does not wait for that. An open that
    /// takes longer than `waitLimit` goes on by itself.
    func create(
        walletIndex: Int, mnemonic: String, passphrase: String?, prepare: () -> Void = {}, whenSaved: () async -> Void
    ) async throws {
        try await inTurn(within: waitLimit) {
            try await refuseUnlessFree(walletIndex)
            try await stopOnchainWallet(waitLimit)
            // A wipe asked for meanwhile waits for this turn, and there is nothing to wait for
            guard await allowsWork() else { throw WalletSeedError.refused }
            forgetRestoreIfPossible()
            prepare()
            do {
                try markCreated(walletIndex, mnemonic, passphrase)
            } catch {
                Logger.warn("Failed to mark the wallet as created: \(error)", context: "WalletSeedWriter")
                do {
                    try await forgetRecord(walletIndex, waitLimit)
                } catch {
                    Logger.warn("Failed to forget the record of an earlier restore: \(error)", context: "WalletSeedWriter")
                }
            }
            try save(walletIndex, mnemonic, passphrase)
            await whenSaved()
        }
        let open = Task { [openOnchainWallet] in await openOnchainWallet(walletIndex) }
        _ = await withDeadline(waitLimit) { await open.value }
    }

    /// For a seed that was used before: what is left of an earlier wallet here must not pass for its own.
    /// The backup is owed before the seed is there: the first uploads of a wallet that starts without it would replace it.
    /// `isImport`: the seed is the one of the React Native app on this phone. Its waits have no limit, and it owes no backup.
    func restore(
        walletIndex: Int, mnemonic: String, passphrase: String?, isImport: Bool, prepare: () -> Void = {}, whenSaved: () async -> Void
    ) async throws {
        let limit = isImport ? nil : waitLimit
        try await inTurn(within: limit) {
            try await refuseUnlessFree(walletIndex)
            try await replaceOnchainWallet(walletIndex, limit)
            // A wipe asked for meanwhile waits for this turn, and there is nothing to wait for
            guard await allowsWork() else { throw WalletSeedError.refused }
            if isImport {
                // The import brings the data of the other app itself
                forgetRestoreIfPossible()
            } else {
                try markRestore()
            }
            prepare()
            try save(walletIndex, mnemonic, passphrase)
            await whenSaved()
        }
    }

    /// With the mark left, the wallet looks for a backup, finds none and starts.
    private func forgetRestoreIfPossible() {
        do {
            try forgetRestore()
        } catch {
            Logger.warn("Failed to forget the pending restore of an earlier wallet: \(error)", context: "WalletSeedWriter")
        }
    }

    private func inTurn(within limit: Duration?, _ work: () async throws -> Void) async throws {
        do {
            try await turn.withTurn(within: limit, work)
        } catch is OnchainTurnGate.TimedOut {
            Logger.warn("Gave up waiting to set up a wallet", context: "WalletSeedWriter")
            throw WalletSeedError.refused
        }
    }

    /// Before anything is stopped or deleted: a second tap would otherwise take the passphrase of the wallet the
    /// first one made.
    private func refuseUnlessFree(_ walletIndex: Int) async throws {
        guard await allowsWork() else { throw WalletSeedError.refused }
        guard try !hasSeed(walletIndex) else { throw WalletSeedError.walletExists }
    }

    private func save(_ walletIndex: Int, _ mnemonic: String, _ passphrase: String?) throws {
        // Nobody asks for a passphrase that has no seed. A leftover one would become part of a wallet whose user never
        // set it, and the words alone would not bring that wallet back
        try deletePassphrase(walletIndex)
        // An empty passphrase is none
        if let passphrase, !passphrase.isEmpty {
            try savePassphrase(walletIndex, passphrase)
        }
        try saveSeed(walletIndex, mnemonic)
    }
}

/// The numbers and addresses the app keeps to show at once. On a phone set up from a backup they are of another wallet.
enum SavedOnchainDisplay {
    static func clear(defaults: UserDefaults = .standard) {
        defaults.set(0, forKey: "totalOnchainSats")
        defaults.set(0, forKey: "spendableOnchainBalanceSats")
        // Shown until Spark answered once
        defaults.set(0, forKey: "totalLightningSats")
        defaults.set(0, forKey: "totalBalanceSats")
        CoreOnchainReader.clearSyncTime(defaults: defaults)
        BalanceManager.clearInTransfer(defaults: defaults)
        NodeRemovalRecorder(defaults: defaults).clear()
        SparkSentDeposits(defaults: defaults).clear()
        defaults.set("", forKey: "bip21")
        defaults.set("", forKey: "spentReceiveAddress")
        OnchainShownAddresses(defaults: defaults).clear()
    }
}
