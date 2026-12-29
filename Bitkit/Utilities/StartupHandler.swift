import LDKNode
import SwiftUI

class StartupHandler {
    private init() {}

    /// Creates a new mnemonic and saves it to the keychain
    /// - Parameters:
    ///  - bip39Passphrase: optional bip39 passphrase
    ///  - walletIndex: wallet index, defaults to zero for first entry
    ///  - Returns: The generated mnemonic
    static func createNewWallet(bip39Passphrase: String?, walletIndex: Int = 0) async throws -> String {
        let mnemonic = generateEntropyMnemonic(wordCount: .words12)

        try await deleteEarlierSparkStorage(walletIndex: walletIndex)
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

    /// An earlier wallet's Spark database may be left, as when an older version was reset after the move out of the App
    /// Group.
    private static func deleteEarlierSparkStorage(walletIndex: Int) async throws {
        guard try !Keychain.exists(key: .bip39Mnemonic(index: walletIndex)) else { return }
        try await SparkStorage(walletIndex: walletIndex).delete()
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

        try await deleteEarlierSparkStorage(walletIndex: walletIndex)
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
