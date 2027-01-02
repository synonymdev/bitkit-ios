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

    /// As a shop's link for a seller it knows already.
    func testALinkThatNamesThePubkyAlreadyNamesItOnce() throws {
        let key = String(Self.pubky.dropFirst(5))
        let authUrl = "pubkyauth://signin_grant?secret=a&spk=\(key)&x-bitkit-claim=watch-only-account-v1"

        let url = try XCTUnwrap(PaykitRingLink.request(authUrl: authUrl, pubky: Self.pubky, nonce: "n1"))

        XCTAssertTrue(url.absoluteString.hasPrefix("pubkyring://\(authUrl)&x-source=Bitkit&"))
        XCTAssertEqual(url.absoluteString.components(separatedBy: "spk=").count, 2)
        for link in ["\(authUrl)&spk=\(key)", "pubkyauth://signin_grant?SPK=\(key)", "\(authUrl)&x-success=https://shop.test"] {
            XCTAssertNil(PaykitRingLink.request(authUrl: link, pubky: Self.pubky, nonce: "n1"), link)
        }
    }

    /// Ring would return somewhere else, or read nothing of what Bitkit adds.
    func testALinkRingWouldntReturnToBitkitFromIsRefused() {
        let authUrl = "pubkyauth://signin_grant?secret=a"
        let names = ["x-source", "x-success", "x-cancel", "x-error", "X-Success", "x%2Dsuccess", "%78-cancel"]
        for link in names.map({ "\(authUrl)&\($0)=https%3A%2F%2Fshop.test" }) + ["\(authUrl)#", "\(authUrl)#shop"] {
            XCTAssertNil(PaykitRingLink.request(authUrl: link, pubky: Self.pubky, nonce: "n1"), link)
        }
        XCTAssertNotNil(PaykitRingLink.request(authUrl: "\(authUrl)&callback=x-success", pubky: Self.pubky, nonce: "n1"))
    }

    func testEachErrorCodeHasOneMeaning() throws {
        let url = try XCTUnwrap(PaykitRingLink.request(authUrl: "pubkyauth://signin_grant?secret=a", pubky: Self.pubky, nonce: "n1"))
        let refused = [
            "other-pubky", "managed-by-app", "first-account-present", "request", "link", "signature", "origin", "no-dispatch",
            "outside-paths", "encryption", "other-signer", "unknown",
        ]
        var expected = Dictionary(uniqueKeysWithValues: refused.map { ("dispatch-refused/\($0)", PaykitRingReturn.refused) })
        for code in ["retry", "clock", "unknown"] {
            expected["dispatch-pending/\(code)"] = .pending
        }
        expected["dispatch-pending/unconfirmed"] = .unconfirmed
        expected["dispatch-refused/label-taken"] = .labelTaken
        for code in ["dispatch-refused/first-enrollment-held", "AUTH_FAILED", "AUTH_ERROR", "UNKNOWN", ""] {
            expected[code] = .failed
        }

        for (code, meaning) in expected {
            XCTAssertEqual(try PaykitRingReturn(returnLink(url, "x-error", code: code), nonce: "n1"), meaning, code)
        }
        XCTAssertEqual(try PaykitRingReturn(returnLink(url, "x-error"), nonce: "n1"), .failed)
    }
}
