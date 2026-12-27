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

    /// For a wipe, which is asked for before: a create, restore or import that runs looks for that between its steps and
    /// ends without a seed. Throws `OnchainTurnGate.TimedOut` when it did not within `limit`, and `work` does not run.
    func withTurn<T>(within limit: Duration, _ work: () async throws -> T) async throws -> T {
        try await gate.withTurn(within: limit, work)
    }
}

enum WalletSeedError: Error, Equatable {
    /// This phone has a wallet. Nothing was stopped, deleted or saved.
    case walletExists
    /// A wipe is asked for or access is blocked.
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
    var allowsWork: @MainActor @Sendable () -> Bool = { WipeCoordinator.shared.allowsWalletWork }
    /// Throws when the keychain cannot be read.
    var hasSeed: @Sendable (_ walletIndex: Int) throws -> Bool = { try Keychain.exists(key: .bip39Mnemonic(index: $0)) }
    var stopOnchainWallet: @Sendable () async throws -> Void = { try await OnchainWalletService.shared.stop() }
    var replaceOnchainWallet: @Sendable (_ walletIndex: Int) async throws -> Void = {
        try await OnchainWalletService.shared.wipeForUsedSeed(walletIndex: $0)
    }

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
    /// The mark that lets a created wallet open without a scan (`OnchainCreatedMark`) is not written here yet: a
    /// wallet made before the app uses the bitkit-core wallet is used by ldk-node, and owes the scan and the import.
    func create(
        walletIndex: Int, mnemonic: String, passphrase: String?, prepare: () -> Void = {}, whenSaved: () async -> Void
    ) async throws {
        try await turn.withTurn {
            try await refuseUnlessFree(walletIndex)
            try await stopOnchainWallet()
            // A wipe asked for meanwhile waits for this turn, and there is nothing to wait for
            guard await allowsWork() else { throw WalletSeedError.refused }
            prepare()
            try save(walletIndex, mnemonic, passphrase)
            await whenSaved()
        }
    }

    /// For a seed that was used before: what is left of an earlier wallet here must not pass for its own.
    func restore(
        walletIndex: Int, mnemonic: String, passphrase: String?, prepare: () -> Void = {}, whenSaved: () async -> Void
    ) async throws {
        try await turn.withTurn {
            try await refuseUnlessFree(walletIndex)
            try await replaceOnchainWallet(walletIndex)
            // A wipe asked for meanwhile waits for this turn, and there is nothing to wait for
            guard await allowsWork() else { throw WalletSeedError.refused }
            prepare()
            try save(walletIndex, mnemonic, passphrase)
            await whenSaved()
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
        defaults.set("", forKey: "bip21")
        OnchainShownAddresses(defaults: defaults).clear()
    }
}
