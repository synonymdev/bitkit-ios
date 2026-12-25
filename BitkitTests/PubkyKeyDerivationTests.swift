@testable import Bitkit
import XCTest

final class PubkyKeyDerivationTests: XCTestCase {
    /// Produced by Paykit v0.1's own derivation (paykit-rs e933f9cb), as pinned in bitkit-core's identity tests: a change
    /// here changes every user's Pubky identity.
    func testMnemonicGivesThePaykitV01Identity() throws {
        let vectors = [
            (
                "abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about",
                "aihfhgdfshrj8nz9ofo7khayc1mgcqa4wrrdjahs5tmgo4pna3iy"
            ),
            (
                "legal winner thank year wave sausage worth useful legal winner thank yellow",
                "a53kaica1hg81a3znuj6szbw469h84jpwsg8gifuxgmpujfx8k3y"
            ),
        ]
        for (mnemonic, publicKey) in vectors {
            let secret = try PubkyService.derivePubkySecretKey(mnemonic: mnemonic)
            let derived = try PubkyService.pubkyPublicKeyFromSecret(secretKeyHex: secret)
            XCTAssertTrue(PubkyPublicKeyFormat.matches(derived, publicKey), "\(derived) for \(mnemonic)")
        }
    }

    /// The App ID of the Dispatch spec's vectors.
    func testAnAppsRecordIsNamedAsTheDispatchNamesIt() {
        XCTAssertEqual(
            PubkySessionService.recordCapabilities(of: "94ebee99fe3e6ba1737c59820a288a33".hexaData),
            "/pub/pubky-dispatch/v1/apps/1ui67gx683i4nh5hmgbywkrkgc.json:rw"
        )
    }
}
