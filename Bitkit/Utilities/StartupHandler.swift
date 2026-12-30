import BitkitCore
import SwiftUI

class StartupHandler {
    private init() {}

    /// Creates a new mnemonic and saves it to the keychain. Throws `WalletSeedError.walletExists` when there is one.
    /// - Parameters:
    ///  - bip39Passphrase: optional bip39 passphrase
    ///  - walletIndex: wallet index, defaults to zero for first entry
    ///  - Returns: The generated mnemonic
    static func createNewWallet(
        bip39Passphrase: String?, walletIndex: Int = 0, writer: WalletSeedWriter = WalletSeedWriter()
    ) async throws -> String {
        let mnemonic = try generateMnemonic(wordCount: .words12)

        try await writer.create(walletIndex: walletIndex, mnemonic: mnemonic, passphrase: bip39Passphrase, prepare: {
            SavedOnchainDisplay.clear()
            OnchainOpenPayments.shared.clear()
            // A restore the app did not live to end left them, and a new wallet has no invoices of another phone
            LightningService.shared.clearSparkRestore()

            // Set default address type settings for new wallets
            UserDefaults.standard.set("nativeSegwit", forKey: "selectedAddressType")
            UserDefaults.standard.set("nativeSegwit", forKey: "addressTypesToMonitor")
        }, whenSaved: {
            // A wallet created here has no stored routing data, so its first start skips the one-time cleanup.
            UserDefaults.standard.set(true, forKey: WalletViewModel.routingDataCleanupDoneKey(walletIndex: walletIndex))

            await forgetVssClient()
            // Loaded at launch, before the kept ones were cleared above
            await SparkManager.shared.forgetDeposits()
        })

        return mnemonic
    }

    /// Restores a wallet from a mnemonic and saves it to the keychain. Throws `WalletSeedError.walletExists` when there
    /// is one.
    /// - Parameters:
    ///   - mnemonic: 12 or 24 word mnemonic
    ///   - bip39Passphrase: optional bip39 passphrase
    ///   - isImport: the seed comes from the React Native app on this phone and not from the user
    ///   - walletIndex: wallet index, defaults to zero for first
    ///   - beforeSave: runs when nothing but the save is left
    static func restoreWallet(
        mnemonic: String, bip39Passphrase: String?, isImport: Bool, walletIndex: Int = 0,
        writer: WalletSeedWriter = WalletSeedWriter(), beforeSave: () -> Void = {}
    ) async throws {
        let words = mnemonic.split(separator: " ")
        guard words.count == 12 || words.count == 24 else {
            throw AppError(message: "Mnemonic must be either 12 or 24 words", debugMessage: nil)
        }

        try await writer.restore(walletIndex: walletIndex, mnemonic: mnemonic, passphrase: bip39Passphrase, isImport: isImport, prepare: {
            SavedOnchainDisplay.clear()
            OnchainOpenPayments.shared.clear()
            // The seed can have been paid at any address type, so all of them are monitored
            let types = AddressScriptType.allAddressTypes.map(\.stringValue).joined(separator: ",")
            UserDefaults.standard.set(types, forKey: "addressTypesToMonitor")
            if isImport {
                // The ones without money are switched off again. After a restore, Get Started asks for that
                UserDefaults.standard.set(true, forKey: "pendingRestoreAddressTypePrune")
            }
            beforeSave()
        }, whenSaved: {
            await forgetVssClient()
            // Loaded at launch, before the kept ones were cleared above
            await SparkManager.shared.forgetDeposits()
        })
    }

    /// A read between the two saves cached the id of one of them alone, and a client set up from it is signed in to that
    /// store.
    private static func forgetVssClient() async {
        VssStoreIdProvider.shared.clearCache()
        await VssBackupClient.shared.reset()
    }
}
