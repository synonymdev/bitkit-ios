@testable import Bitkit
import BitkitCore
import XCTest

final class StartupHandlerTests: XCTestCase {
    func testANewWalletSavesTwelveValidWords() async throws {
        let walletIndex = 97
        let key = KeychainEntryType.bip39Mnemonic(index: walletIndex)
        addTeardownBlock { try? Keychain.delete(key: key) }
        snapshotAppDefaultsDomain()
        try? Keychain.delete(key: key)

        let mnemonic = try await StartupHandler.createNewWallet(bip39Passphrase: nil, walletIndex: walletIndex)

        XCTAssertEqual(mnemonic.split(separator: " ").count, 12)
        XCTAssertNoThrow(try validateMnemonic(mnemonicPhrase: mnemonic))
        XCTAssertEqual(try Keychain.loadString(key: key), mnemonic)
    }
}
