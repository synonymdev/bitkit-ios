@testable import Bitkit
import XCTest

final class PubkyContactLinkTests: XCTestCase {
    private let key = "pubky3rsduhcxpw74snwyct86m38c63j3pq8x4ycqikxg64roik8yw5xg"

    func testAcceptsRawPrefixedAndEncodedKeys() throws {
        for value in [String(key.dropFirst(5)), key, key.uppercased(), key.replacingOccurrences(of: "pubky", with: "%70ubky")] {
            let url = try XCTUnwrap(URL(string: "bitkit://contact?pubky=\(value)"))
            XCTAssertEqual(PubkyContactLink.publicKey(from: url), key)
        }
    }

    func testMatchesOnlyBitkitContactLinks() throws {
        XCTAssertTrue(try PubkyContactLink.matches(XCTUnwrap(URL(string: "BITKIT://Contact?pubky=\(key)"))))
        XCTAssertFalse(try PubkyContactLink.matches(XCTUnwrap(URL(string: "bitkit://send?pubky=\(key)"))))
        XCTAssertFalse(try PubkyContactLink.matches(XCTUnwrap(URL(string: "pubky://contact"))))
    }

    func testRejectsMalformedLinksAndNonKeyPayloads() throws {
        for link in [
            "https://contact?pubky=\(key)",
            "bitkit://other?pubky=\(key)",
            "bitkit://user@contact?pubky=\(key)",
            "bitkit://contact:123?pubky=\(key)",
            "bitkit://contact/path?pubky=\(key)",
            "bitkit://contact?pubky=\(key)#fragment",
            "bitkit://contact",
            "bitkit://contact?pubky=",
            "bitkit://contact?pubky=\(key)&pubky=\(key)",
            "bitkit://contact?pubky=\(key)&other=value",
            "bitkit://contact?pubky=\(key)extra",
            "bitkit://contact?pubky=invalid",
            "bitkit://contact?pubky=bitcoin%3Abc1example",
            "bitkit://contact?pubky=pubkyauth%3A%2F%2Fsignin_grant",
        ] {
            XCTAssertNil(try PubkyContactLink.publicKey(from: XCTUnwrap(URL(string: link))), link)
        }
    }
}
