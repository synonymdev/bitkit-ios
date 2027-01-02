@testable import Bitkit
import XCTest

@MainActor
final class PubkyPublicKeyFormatTests: XCTestCase {
    private let key = "pubky3rsduhcxpw74snwyct86m38c63j3pq8x4ycqikxg64roik8yw5xy"

    func testOnlyAWholeKeyIsTaken() {
        // Without its last five characters, a prefixed key is as long as one without the prefix.
        for input in ["\(key)x", "\(key) bitcoin:bc1example", String(repeating: "b", count: 58), String(key.dropLast(5))] {
            XCTAssertNil(PubkyPublicKeyFormat.normalizedInput(input), input)
            XCTAssertFalse(PubkyPublicKeyFormat.matches(input, key), input)
        }
        XCTAssertEqual(PubkyPublicKeyFormat.normalizedInput("  \(key.uppercased())\n"), key)
        XCTAssertEqual(PubkyPublicKeyFormat.normalizedInput(String(key.dropFirst(5))), key)
    }

    /// Pubky Ring and the sessions name a key without the prefix.
    func testAHeldBareKeyThatStartsWithThePrefixIsReadByItsLengthAndATypedOneRefused() {
        let bare = "pubky" + String(repeating: "b", count: 46) + "y"
        let key = "pubky\(bare)"

        XCTAssertEqual(PubkyPublicKeyFormat.normalized(bare), key)
        XCTAssertEqual(PubkyPublicKeyFormat.normalized(key), key)
        XCTAssertTrue(PubkyPublicKeyFormat.matches(bare, key))
        XCTAssertEqual(PubkyPublicKeyFormat.displayTruncated(bare), PubkyPublicKeyFormat.displayTruncated(key))

        XCTAssertEqual(resolveAddContactValidation(input: bare, ownPublicKey: nil), .invalidKey)
        XCTAssertNil(resolvePubkyRoute(input: bare, ownPublicKey: nil, contacts: [], isEnabled: true))
        XCTAssertNil(URL(string: "bitkit://contact?pubky=\(bare)").flatMap(PubkyContactLink.publicKey))
        XCTAssertNil(AppViewModel.pubkyManualEntryResult(bare))
        XCTAssertEqual(resolveAddContactValidation(input: key, ownPublicKey: nil), .valid(normalizedKey: key))
    }

    /// The input fields bound what is pasted or typed before it is checked.
    func testAnInputFieldNeverTurnsLongerTextIntoAKey() {
        for input in ["\(key)x", "\(key) bitcoin:bc1example", "\(key)\n\(key)"] {
            let field = PubkyPublicKeyFormat.bounded(input)

            XCTAssertEqual(resolveAddContactValidation(input: field, ownPublicKey: nil), .invalidKey, input)
            XCTAssertEqual(PubkyPublicKeyFormat.bounded(field), field, "The field bounds its own text again")
        }
        let field = PubkyPublicKeyFormat.bounded(" \(key.uppercased())\n")
        XCTAssertEqual(resolveAddContactValidation(input: field, ownPublicKey: nil), .valid(normalizedKey: key))
    }

    func testAnInputFieldKeepsTheSpaceTypedAfterAKeyCutShort() {
        let cut = String(key.dropLast(5))
        XCTAssertNotNil(PubkyPublicKeyFormat.normalized("\(cut)today"), "Joined, they read as a key")

        let field = "\(cut) today".reduce(into: "") { $0 = PubkyPublicKeyFormat.bounded("\($0)\($1)") }

        XCTAssertEqual(resolveAddContactValidation(input: field, ownPublicKey: nil), .invalidKey, field)
    }

    func testKeysThatDifferOnlyInUnusedBitsMatch() {
        let keys = ["y", "g", "x", "o", "9"].map { String(key.dropLast()) + $0 }

        // y, g and x start with a 0 bit, which is the key's last, and o and 9 with a 1.
        XCTAssertEqual(keys.map { PubkyPublicKeyFormat.matches($0, key) }, [true, true, true, false, false])
        XCTAssertTrue(PubkyPublicKeyFormat.matches(keys[3], keys[4]))
    }
}
