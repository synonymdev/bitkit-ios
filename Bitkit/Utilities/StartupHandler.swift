import LDKNode
import SwiftUI

class StartupHandler {
    private init() {}

    /// Waits until nothing of the wiped wallet runs, then opens the session of the wallet that is about to exist. The wipe told
    /// that work to stop, so it is normally over long before; the caller shows its loading state meanwhile.
    static func waitForPreviousWallet(sessions: WalletSessions = .shared) async throws {
        try await sessions.waitUntilOver()
        sessions.open()
    }

    /// Creates a new mnemonic and saves it to the keychain
    /// - Parameters:
    ///  - bip39Passphrase: optional bip39 passphrase
    ///  - walletIndex: wallet index, defaults to zero for first entry
    ///  - Returns: The generated mnemonic
    static func createNewWallet(bip39Passphrase: String?, walletIndex: Int = 0) async throws -> String {
        try await waitForPreviousWallet()

        let mnemonic = generateEntropyMnemonic(wordCount: .words12)

        try Keychain.saveString(key: .bip39Mnemonic(index: walletIndex), str: mnemonic)

        // Normalize empty strings to nil - empty passphrase should be treated as no passphrase
        if let bip39Passphrase, !bip39Passphrase.isEmpty {
            try Keychain.saveString(key: .bip39Passphrase(index: walletIndex), str: bip39Passphrase)
        }

        // Set default address type settings for new wallets
        UserDefaults.standard.set("nativeSegwit", forKey: "selectedAddressType")
        UserDefaults.standard.set("nativeSegwit", forKey: "addressTypesToMonitor")

        // A wallet created here has no stored routing data, so its first start skips the one-time cleanup.
        UserDefaults.standard.set(true, forKey: WalletViewModel.routingDataCleanupDoneKey(walletIndex: walletIndex))

        // A read between the two saves above cached the id of the mnemonic without its passphrase, and a client set up
        // from it is signed in to that store.
        VssStoreIdProvider.shared.clearCache()
        await VssBackupClient.shared.reset()

        return mnemonic
    }

    /// Restores a wallet from a mnemonic and saves it to the keychain
    /// - Parameters:
    ///   - mnemonic: 12 or 24 word mnemonic
    ///   - bip39Passphrase: optional bip39 passphrase
    ///   - walletIndex: wallet index, defaults to zero for first
    static func restoreWallet(mnemonic: String, bip39Passphrase: String?, walletIndex: Int = 0) async throws {
        let words = mnemonic.split(separator: " ")
        guard words.count == 12 || words.count == 24 else {
            throw AppError(message: "Mnemonic must be either 12 or 24 words", debugMessage: nil)
        }

        try await waitForPreviousWallet()

        try Keychain.saveString(key: .bip39Mnemonic(index: walletIndex), str: mnemonic)

        // Normalize empty strings to nil - empty passphrase should be treated as no passphrase
        if let bip39Passphrase, !bip39Passphrase.isEmpty {
            try Keychain.saveString(key: .bip39Passphrase(index: walletIndex), str: bip39Passphrase)
        }

        // A read between the two saves above cached the id of the mnemonic without its passphrase, and a client set up
        // from it is signed in to that store.
        VssStoreIdProvider.shared.clearCache()
        await VssBackupClient.shared.reset()
    }
}
