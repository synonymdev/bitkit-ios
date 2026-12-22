@testable import Bitkit
import XCTest

final class PaykitRingLinkTests: XCTestCase {
    private static let pubky = "pubky" + String(repeating: "y", count: 52)

    private func query(_ url: URL, _ name: String) -> String? {
        URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == name }?.value
    }

    /// What Ring opens to return, with what it adds to an error.
    private func returnLink(_ request: URL, _ name: String, code: String? = nil) throws -> URL {
        var link = try XCTUnwrap(query(request, name))
        if let code {
            link += "&errorCode=\(code.replacingOccurrences(of: "/", with: "%2F"))&errorMessage=Something+went+wrong"
        }
        return try XCTUnwrap(URL(string: link))
    }

    func testTheRequestNamesThePubkyAndAllThreeReturnLinks() throws {
        let url = try XCTUnwrap(PaykitRingLink.request(authUrl: "pubkyauth://signin_grant?secret=a", pubky: Self.pubky, nonce: "n1"))

        XCTAssertEqual(url.scheme, "pubkyring")
        XCTAssertEqual(query(url, "secret"), "a")
        XCTAssertEqual(query(url, "spk"), String(Self.pubky.dropFirst(5)))
        for name in ["x-success", "x-cancel", "x-error"] {
            let link = try returnLink(url, name)
            XCTAssertTrue(PaykitRingLink.isReturn(link), name)
            XCTAssertNotNil(PaykitRingReturn(link, nonce: "n1"), name)
            XCTAssertNil(PaykitRingReturn(link, nonce: "n2"), name)
        }
        XCTAssertNil(PaykitRingLink.request(authUrl: "https://example.com?secret=a", pubky: Self.pubky, nonce: "n1"))
        XCTAssertNil(PaykitRingLink.request(authUrl: "pubkyauth://signin_grant?spk=b", pubky: Self.pubky, nonce: "n1"))
        XCTAssertNil(PaykitRingLink.request(authUrl: "pubkyauth://signin_grant?secret=a", pubky: "not a pubky", nonce: "n1"))
    }

    func testEachErrorCodeHasOneMeaning() throws {
        let url = try XCTUnwrap(PaykitRingLink.request(authUrl: "pubkyauth://signin_grant?secret=a", pubky: Self.pubky, nonce: "n1"))
        let refused = [
            "other-pubky", "managed-by-app", "first-account-present", "request", "link", "signature", "origin", "no-dispatch",
            "outside-paths", "encryption", "other-signer", "label-taken", "unknown",
        ]
        var expected = Dictionary(uniqueKeysWithValues: refused.map { ("dispatch-refused/\($0)", PaykitRingReturn.refused) })
        for code in ["retry", "clock", "unconfirmed", "unknown"] {
            expected["dispatch-pending/\(code)"] = .pending
        }
        for code in ["dispatch-refused/first-enrollment-held", "AUTH_FAILED", "AUTH_ERROR", "UNKNOWN", ""] {
            expected[code] = .failed
        }

        for (code, meaning) in expected {
            XCTAssertEqual(try PaykitRingReturn(returnLink(url, "x-error", code: code), nonce: "n1"), meaning, code)
        }
        XCTAssertEqual(try PaykitRingReturn(returnLink(url, "x-error"), nonce: "n1"), .failed)
    }
}
