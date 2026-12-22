@testable import Bitkit
import BitkitCore
import Paykit
import XCTest

/// Tests for PubkyAuthRequest capability parsing and permission display.
final class PubkyAuthRequestTests: XCTestCase {
    private let relay = "https%3A%2F%2Fhttprelay.pubky.app%2Finbox%2F"
    private let secret = "e3t7e3t7e3t7e3t7e3t7e3t7e3t7e3t7e3t7e3t7e3s"
    private let publicKey = "5jsjx1o6fzu6aeeo697r3i5rx15zq41kikcye8wtwdqm4nb4tryo"
    private let signer = "8um71us3fyw6h8wbcxb5ar3rwusy1a6u49956ikzojg3gcwd1dty"

    private func grantSigninUrl(_ extraQuery: String = "") -> String {
        "pubkyauth://signin_grant?caps=/pub/example/:rw&relay=\(relay)&secret=\(secret)" +
            "&cid=paykit.test&cpk=\(publicKey)\(extraQuery)"
    }

    func testProtocolUrlRecognizesPubkyAuthSchemeCaseInsensitively() {
        XCTAssertTrue(PubkyAuthRequest.isProtocolURL("pubkyauth://signin?caps=/pub/bitkit.to/:rw"))
        XCTAssertTrue(PubkyAuthRequest.isProtocolURL("PUBKYAUTH://signin?caps=/pub/bitkit.to/:rw"))
        XCTAssertTrue(PubkyAuthRequest.isProtocolURL("  pubkyauth://signin?caps=/pub/bitkit.to/:rw\n"))
        XCTAssertTrue(PubkyAuthRequest.isProtocolURL(ringSignupUrl()))
        XCTAssertTrue(PubkyAuthRequest.isProtocolURL(directSignupUrl(action: "direct_signup")))
        XCTAssertFalse(PubkyAuthRequest.isProtocolURL("lightning:lnbc1example"))
    }

    func testProtocolUrlNormalizesBitkitSpecificSetupHandoff() throws {
        let url = "bitkit://pubky-auth/setup?caps=\(PubkyAuthClaim.requiredCapabilities)" +
            "&relay=\(relay)&secret=\(secret)&cid=paykit.test&cpk=\(publicKey)&x-bitkit-claim=watch-only-account-v1"

        XCTAssertTrue(PubkyAuthRequest.isProtocolURL(url))

        let request = try PubkyAuthRequest.parse(url: url)

        XCTAssertTrue(request.rawUrl.hasPrefix("pubkyauth://signin_grant?"))
        XCTAssertEqual(request.bitkitClaim, .watchOnlyAccountV1)
        XCTAssertEqual(request.capabilities, PubkyAuthClaim.requiredCapabilities)
    }

    func testProtocolUrlNormalizesBitkitSigninHandoffWithoutClaimMarker() throws {
        let query = "caps=/pub/locks.app/:rw&relay=\(relay)&secret=\(secret)&cid=locks.test&cpk=\(publicKey)"
        let url = "bitkit://pubky-auth/signin?\(query)"

        XCTAssertTrue(PubkyAuthRequest.isProtocolURL(url))
        XCTAssertEqual(PubkyAuthRequest.normalizedProtocolURL(url), "pubkyauth://signin_grant?\(query)")

        let request = try PubkyAuthRequest.parse(url: url)

        XCTAssertEqual(request.rawUrl, "pubkyauth://signin_grant?\(query)")
        XCTAssertNil(request.bitkitClaim)
        XCTAssertEqual(request.capabilities, "/pub/locks.app/:rw")
        XCTAssertEqual(request.serviceNames, ["locks.app"])
    }

    func testProtocolUrlValidatesOptionalClaimOnBitkitSigninHandoff() throws {
        let base = "bitkit://pubky-auth/signin?caps=\(PubkyAuthClaim.requiredCapabilities)" +
            "&relay=\(relay)&secret=\(secret)&cid=paykit.test&cpk=\(publicKey)"

        XCTAssertEqual(try PubkyAuthRequest.parse(url: base + "&x-bitkit-claim=watch-only-account-v1").bitkitClaim, .watchOnlyAccountV1)
        XCTAssertThrowsError(try PubkyAuthRequest.parse(url: base + "&x-bitkit-claim=unknown-v1")) {
            XCTAssertEqual($0 as? PubkyAuthRequestError, .unsupportedBitkitClaim("unknown-v1"))
        }
        XCTAssertThrowsError(try PubkyAuthRequest.parse(url: base.replacingOccurrences(of: "secret=", with: "secret=a&secret="))) {
            XCTAssertEqual($0 as? PubkyAuthRequestError, .duplicateSecret)
        }
    }

    func testProtocolUrlRejectsMalformedBitkitSigninHandoff() {
        let query = "caps=/pub/locks.app/:rw&relay=\(relay)&secret=\(secret)"
        let urls = [
            "bitkit://pubky-auth/signin",
            "bitkit://pubky-auth/signin?",
            "bitkit://pubky-auth/signin??\(query)",
            "bitkit://pubky-auth/signin?\(query)#ignored",
            "bitkit://user@pubky-auth/signin?\(query)",
            "bitkit://pubky-auth:123/signin?\(query)",
            "bitkit://pubky-auth/signin/extra?\(query)",
        ]

        for url in urls {
            XCTAssertFalse(PubkyAuthRequest.isProtocolURL(url), url)
            XCTAssertEqual(PubkyAuthRequest.normalizedProtocolURL(url), url)
            XCTAssertThrowsError(try PubkyAuthRequest.parse(url: url), url)
        }
    }

    func testRelayDisplayUrlKeepsThePathAndDropsUserInfoAndFragment() throws {
        let url = "bitkit://pubky-auth/setup?caps=\(PubkyAuthClaim.requiredCapabilities)" +
            "&relay=https%3A%2F%2FRelay.Example%3A8443%2Finbox%2F&secret=\(secret)" +
            "&cid=paykit.test&cpk=\(publicKey)&x-bitkit-claim=watch-only-account-v1"

        let request = try PubkyAuthRequest.parse(url: url)

        XCTAssertEqual(request.relayDisplayUrl, "https://relay.example:8443/inbox/")

        let shown = [
            "https://httprelay.pubky.app/link": "https://httprelay.pubky.app/link",
            "https://httprelay.pubky.app": "https://httprelay.pubky.app/",
            "HTTPS://httprelay.pubky.app/link": "https://httprelay.pubky.app/link",
            "http://localhost:8080/link": "http://localhost:8080/link",
            "https://relay.example:0/link": "https://relay.example:0/link",
            "https://relay.example:80/link": "https://relay.example:80/link",
            "https://evil.example?@relay.example": "https://evil.example/?@relay.example",
            "https://relay.example/?x=@evil.example": "https://relay.example/?x=@evil.example",
            "https://evil.example#@relay.example": "https://evil.example/",
            "https://relay.example/a/.../b/..c/": "https://relay.example/a/.../b/..c/",
            "https://relay.example/inbox?next=../x": "https://relay.example/inbox?next=../x",
            "https://[::1]/link": "https://[::1]/link",
            "http://[::1]:443/": "http://[::1]:443/",
            "https://relay.example:65535/link": "https://relay.example:65535/link",
            "https://[2001:DB8::1]/link": "https://[2001:db8::1]/link",
            "https://[::ffff:102:304]/link": "https://[::ffff:102:304]/link",
            "https://relay.example/a/..;x": "https://relay.example/a/..;x",
            "https://relay.example/a/..%2f": "https://relay.example/a/..%2f",
            "https://[2001:db8:0:1::]/link": "https://[2001:db8:0:1::]/link",
            "http://user@10.0.2.2:15412/link?x=1#y": "http://10.0.2.2:15412/link?x=1",
            "https://trusted.example@relay.example/in%20box/": "https://relay.example/in%20box/",
            "https://relay.example/a|b?c=[e]": "https://relay.example/a|b?c=[e]",
            "https://relay.example/o'neil/inbox/": "https://relay.example/o'neil/inbox/",
            "https://relay.example/a^b/[c]": "https://relay.example/a^b/[c]",
            "https://relay.example/inbox/?x={y}": "https://relay.example/inbox/?x={y}",
            "https://relay.example/inbox/?x=a^b|c": "https://relay.example/inbox/?x=a^b|c",
            "https://relay.example/inbox/?x=a`b": "https://relay.example/inbox/?x=a`b",
            "https://relay.example/inbox/?x=a\\b": "https://relay.example/inbox/?x=a\\b",
            "https://relay.example?x={y}": "https://relay.example/?x={y}",
            "https://us'er:pa{ss}@relay.example/inbox/": "https://relay.example/inbox/",
            "https://relay.example/inbox/#a\"b<c>'\\": "https://relay.example/inbox/",
            "https://relay.example?x=1": "https://relay.example/?x=1",
            "https://relay.example./link": "https://relay.example./link",
            "https://-re_lay~.1abc/link": "https://-re_lay~.1abc/link",
            "https://xn--e1aybc.example/link": "https://xn--e1aybc.example/link",
            "https://[2001:DB8::1]:8443/link": "https://[2001:db8::1]:8443/link",
            "https://127.0.0.1/link": "https://127.0.0.1/link",
            "https://evil.example/@httprelay.pubky.app/link": "https://evil.example/@httprelay.pubky.app/link",
        ]
        for (relay, expected) in shown {
            XCTAssertEqual(PubkyAuthRequest.displayRelay(relay), expected, relay)
        }
    }

    func testRelayWhoseDestinationCannotBeReadWithCertaintyIsNotShownAsAnotherHost() {
        let unreadable = [
            "https://evil.example\\@httprelay.pubky.app/link",
            "https://httprelay.pubky.app\\.evil.example/link",
            "https://реле.example/link",
            "https://%65vil.example/link",
            "https://0x7f.1/link",
            "https://2130706433/link",
            "https://1.2.3/link",
            "https://127.0.0.1./link",
            "https://relay.example /link",
            "https://relay\t.example/link",
            "https://relay.example\n/link",
            "https://relay.example:/link",
            "https://relay.example:443/link",
            "http://relay.example:80/link",
            "https://relay.example:65536/link",
            "https://relay.example:08443/link",
            "https://relay.example/inbox/../../other/",
            "https://relay.example/inbox/./x",
            "https://relay.example/inbox/%2e%2e/other/",
            "https://relay.example/inbox/%2E./other/",
            "https://relay.example/inbox/..",
            "https://relay.example/..?x=1",
            "https://relay.example/a{b}",
            "https://relay.example/a?b='c'",
            "https://relay.example/a\"b",
            "https://relay.example/a}b",
            "https://relay.example/a\\b",
            "https://relay.example/a/\\..\\b",
            "https://user\\@relay.example/inbox/",
            "https://relay.example/inbox/?x=\"y\"",
            "https://relay.example/inbox/?x=<y",
            "https://relay.example/inbox/?x=y>",
            "https://relay.example/inbox/?x='y",
            "https://relay.example/inbox/?x=a b",
            "https://relay.example/a<b",
            "https://relay.example/a>b",
            "https://relay.example/a`b",
            "https://relay.example/inbox/%2e/x",
            "https://relay.example/inbox/.%2E/other/",
            "https://[::1]:443/",
            "https://[2001:db8:0:0:0:0:0:1]/link",
            "https://[2001:0db8::1]/link",
            "https://[1:0:0:2:0:0:0:3]/link",
            "https://[::ffff:1.2.3.4]/link",
            "https://[1::2::3]/link",
            "https://[::12345]/link",
            "https://[1:2:3:4:5:6:7:8:9]/link",
            "https:///inbox/",
            "https:/relay.example/inbox/",
            "https:relay.example/inbox/",
            "ftp://relay.example/inbox/",
            "relay.example/inbox/",
            "not a url",
            "",
        ]
        for relay in unreadable {
            XCTAssertNil(PubkyAuthRequest.displayRelay(relay), relay)
        }
    }

    func testRequestWithARelayThatCannotBeShownIsInvalid() throws {
        // The Ring signup path hands the relay over as written, so it is the one the SDK would parse differently.
        let ringSignup = "pubkyring://signup?hs=\(publicKey)&secret=\(secret)&caps=%2Fpub%2Fexample.app%2F%3Arw&relay="
        let request = try PubkyAuthRequest.parse(url: ringSignup + "https%3A%2F%2Frelay.example%2Finbox%2F")
        XCTAssertEqual(request.relayDisplayUrl, "https://relay.example/inbox/")

        for relay in [
            "https%3A%2F%2Fevil.example%5C%40relay.example%2Finbox%2F",
            "https%3A%2F%2Frel%C3%A4y.example%2Finbox%2F",
            "https%3A%2F%2F0x7f.1%2Finbox%2F",
            "https%3A%2F%2Frelay.example%2Finbox%2F..%2F..%2Fother%2F",
            "https%3A%2F%2Frelay.example%2Finbox%2F%252e%252e%2Fother%2F",
        ] {
            XCTAssertThrowsError(try PubkyAuthRequest.parse(url: ringSignup + relay), relay) {
                XCTAssertEqual($0 as? PubkyAuthRequestError, .invalidUrl, relay)
            }
        }

        let direct = try PubkyAuthRequest.parse(url: directSignupUrl(action: "direct_signup"))
        XCTAssertEqual(direct.relay, "")
        XCTAssertNil(direct.relayDisplayUrl)
    }

    func testProtocolUrlRejectsBitkitSpecificSetupHandoffWithoutClaimMarker() {
        let url = "bitkit://pubky-auth/setup?caps=\(PubkyAuthClaim.requiredCapabilities)" +
            "&relay=\(relay)&secret=\(secret)&cid=paykit.test&cpk=\(publicKey)"

        XCTAssertThrowsError(try PubkyAuthRequest.parse(url: url)) {
            XCTAssertEqual($0 as? PubkyAuthRequestError, .missingBitkitClaim)
        }
    }

    func testProtocolUrlRejectsGenericBitkitSetupHandoffWithoutClaimMarker() {
        let url = "bitkit://pubky-auth/setup?caps=/pub/locks.app/:rw&relay=\(relay)&secret=\(secret)" +
            "&cid=paykit.test&cpk=\(publicKey)"

        XCTAssertThrowsError(try PubkyAuthRequest.parse(url: url)) {
            XCTAssertEqual($0 as? PubkyAuthRequestError, .missingBitkitClaim)
        }
    }

    func testProtocolUrlDoesNotTreatPubkyRingCallbackAsSetupHandoff() {
        let url = "bitkit://pubky-auth/success?nonce=123"

        XCTAssertFalse(PubkyAuthRequest.isProtocolURL(url))
        XCTAssertEqual(PubkyAuthRequest.normalizedProtocolURL(url), url)
    }

    func testProtocolUrlRejectsSetupHandoffWithUserInfoOrPort() {
        let query = "caps=<approve>&relay=https%3A%2F%2Fx&secret=first"
        let urls = [
            "bitkit://user@pubky-auth/setup?\(query)",
            "bitkit://pubky-auth:123/setup?\(query)",
        ]

        for url in urls {
            XCTAssertFalse(PubkyAuthRequest.isProtocolURL(url))
            XCTAssertEqual(PubkyAuthRequest.normalizedProtocolURL(url), url)
        }
    }

    func testProtocolUrlRejectsFragment() {
        let query = "caps=a%2Fb&relay=https%3A%2F%2Fx&secret=first&secret=second"
        let url = "bitkit://pubky-auth/setup?\(query)#ignored"

        XCTAssertFalse(PubkyAuthRequest.isProtocolURL(url))
        XCTAssertEqual(PubkyAuthRequest.normalizedProtocolURL(url), url)
        XCTAssertThrowsError(try PubkyAuthRequest.parse(url: url))
    }

    func testProtocolUrlDoesNotReserializeRawOrEncodedQueryBytes() {
        let query = "caps=<approve>%23encoded&relay=https%3A%2F%2Fx&secret=first&secret=second"

        XCTAssertEqual(
            PubkyAuthRequest.normalizedProtocolURL("bitkit://pubky-auth/setup?\(query)"),
            "pubkyauth://signin_grant?\(query)"
        )
    }

    func testProtocolUrlRejectsBitkitSetupHandoffWithoutQuery() {
        let url = "bitkit://pubky-auth/setup"

        XCTAssertFalse(PubkyAuthRequest.isProtocolURL(url))
        XCTAssertEqual(PubkyAuthRequest.normalizedProtocolURL(url), url)
        XCTAssertThrowsError(try PubkyAuthRequest.parse(url: url))
    }

    func testProtocolUrlRejectsEmptyOrDuplicateQueryDelimiter() {
        let urls = [
            "bitkit://pubky-auth/setup?",
            "bitkit://pubky-auth/setup??secret=first",
        ]

        for url in urls {
            XCTAssertFalse(PubkyAuthRequest.isProtocolURL(url))
            XCTAssertEqual(PubkyAuthRequest.normalizedProtocolURL(url), url)
            XCTAssertThrowsError(try PubkyAuthRequest.parse(url: url))
        }
    }

    func testProtocolUrlDoesNotTreatFragmentQuestionMarkAsQuery() {
        let url = "bitkit://pubky-auth/setup#ignored?caps=<approve>"

        XCTAssertFalse(PubkyAuthRequest.isProtocolURL(url))
        XCTAssertEqual(PubkyAuthRequest.normalizedProtocolURL(url), url)
        XCTAssertThrowsError(try PubkyAuthRequest.parse(url: url))
    }

    func testParseAuthorizedSignup() throws {
        for scheme in ["pubkyring", "pubkyauth"] {
            let request = try PubkyAuthRequest.parse(url: ringSignupUrl(signupToken: "invite code", scheme: scheme))

            XCTAssertTrue(request.isSignup)
            XCTAssertEqual(request.kind, .signup)
            XCTAssertEqual(request.homeserverPublicKey, publicKey)
            XCTAssertEqual(request.signupToken, "invite code")
            XCTAssertEqual(request.relay, "https://relay.example/inbox/")
            XCTAssertEqual(request.capabilities, "/pub/example.app/:rw")
            XCTAssertEqual(
                request.authorizationUrl,
                "pubkyauth:///?relay=https%3A%2F%2Frelay.example%2Finbox%2F" +
                    "&secret=\(secret)&caps=%2Fpub%2Fexample.app%2F%3Arw"
            )
        }
    }

    func testParseDirectSignupAcceptsCanonicalAndLegacyFormats() throws {
        for action in ["direct_signup", "signup"] {
            let request = try PubkyAuthRequest.parse(url: directSignupUrl(action: action, signupToken: "invite code"))

            XCTAssertTrue(request.isSignup)
            XCTAssertEqual(request.kind, .signup)
            XCTAssertEqual(request.homeserverPublicKey, publicKey)
            XCTAssertEqual(request.signupToken, "invite code")
            XCTAssertEqual(request.relay, "")
            XCTAssertEqual(request.capabilities, "")
            XCTAssertNil(request.authorizationUrl)
        }
    }

    func testGrantSignupPreservesRegistrationAndAppAuthorization() throws {
        let url = "pubkyauth://signup_grant?caps=/pub/pubky.app/:rw&relay=\(relay)&secret=\(secret)" +
            "&hs=\(publicKey)&st=invite%20code&cid=shop.pubky.app&cpk=\(publicKey)"
        let request = try PubkyAuthRequest.parse(url: url)

        XCTAssertTrue(request.isSignup)
        XCTAssertTrue(request.isGrantSignup)
        XCTAssertEqual(request.kind, .signup)
        XCTAssertTrue(request.requiresIdentityCreation(hasIdentity: false))
        XCTAssertFalse(request.requiresIdentityCreation(hasIdentity: true))
        XCTAssertEqual(request.homeserverPublicKey, publicKey)
        XCTAssertEqual(request.signupToken, "invite code")
        XCTAssertEqual(request.clientID, "shop.pubky.app")
        XCTAssertEqual(request.authorizationUrl, url)
        XCTAssertEqual(request.permissions.first?.path, "/pub/pubky.app/")
        XCTAssertEqual(request.permissions.first?.accessLevel, "rw")
    }

    func testGrantSignupRejectsInvalidOrAmbiguousRegistrationDetails() {
        let prefix = "pubkyauth://signup_grant?caps=/pub/pubky.app/:rw&relay=\(relay)&secret=\(secret)" +
            "&cid=shop.pubky.app&cpk=\(publicKey)"
        for registration in ["", "&hs=invalid", "&hs=\(publicKey)&hs=\(publicKey)", "&hs=\(publicKey)&st=one&st=two"] {
            XCTAssertThrowsError(try PubkyAuthRequest.parse(url: prefix + registration))
        }
    }

    func testParseRingSignupRejectsMissingOrDuplicateRequiredValues() {
        let invalidUrls = [
            ringSignupUrl().replacingOccurrences(of: "&secret=\(secret)", with: ""),
            "\(ringSignupUrl())&hs=other",
            directSignupUrl(action: "signup") + "&relay=https%3A%2F%2Frelay.example",
        ]

        for url in invalidUrls {
            XCTAssertThrowsError(try PubkyAuthRequest.parse(url: url))
        }
    }

    func testParseUrlPreservesRequestedCapabilities() throws {
        let capabilities = "/pub/bitkit.to/:rw"
        let url = authUrl(capabilities: capabilities)

        let request = try PubkyAuthRequest.parse(url: url)

        XCTAssertFalse(request.isSignup)
        XCTAssertEqual(request.clientID, "paykit.test")
        XCTAssertEqual(request.capabilities, capabilities)
        XCTAssertEqual(request.permissions.count, 1)
        XCTAssertEqual(request.permissions[0].path, "/pub/bitkit.to/")
    }

    func testParseUrlDeduplicatesServiceNameAcrossPublicAndPrivateCapabilities() throws {
        let capabilities = "/pub/locks.app/:rw,/priv/locks.app/:rw"

        let request = try PubkyAuthRequest.parse(url: authUrl(capabilities: capabilities))

        XCTAssertEqual(request.permissions.map(\.path), ["/pub/locks.app/", "/priv/locks.app/"])
        XCTAssertEqual(request.serviceNames, ["locks.app"])
    }

    func testParseUrlDeduplicatesServiceNamesAcrossMultiplePathsInFirstSeenOrder() throws {
        let capabilities = "/pub/locks.app/posts/:r,/pub/example.app/:r,/priv/locks.app/settings/:w,/priv/example.app/cache/:r"

        let request = try PubkyAuthRequest.parse(url: authUrl(capabilities: capabilities))

        XCTAssertEqual(request.permissions.count, 4)
        XCTAssertEqual(request.serviceNames, ["locks.app", "example.app"])
    }

    func testParseUrlRecognizesWatchOnlyAccountClaim() throws {
        let capabilities = PubkyAuthClaim.requiredCapabilities
        let url = authUrl(capabilities: capabilities, claimValues: [PubkyAuthClaim.watchOnlyAccountV1.rawValue])

        let request = try PubkyAuthRequest.parse(url: url)

        XCTAssertEqual(request.bitkitClaim, .watchOnlyAccountV1)
    }

    func testParseUrlRejectsInvalidClaimItems() {
        for value in [
            "", ".", "paykit-access-v1.", ".watch-only-account-v1",
            "paykit-access-v1..watch-only-account-v1",
            "paykit-access-v1.paykit-access-v1",
            "watch-only-account-v1.watch-only-account-v1",
            "paykit-access-v1.unknown-v1",
            // The removed v0.1 claim, alone or combined.
            "paykit-access-v1",
            "paykit-access-v1.watch-only-account-v1",
            "watch-only-account-v1.paykit-access-v1",
            // The removed USDT address claim, alone or combined.
            "usdt-address-v1",
            "watch-only-account-v1.usdt-address-v1",
            "paykit-access-v1.watch-only-account-v1.usdt-address-v1",
        ] {
            XCTAssertThrowsError(try PubkyAuthRequest.parse(url: authUrl(
                capabilities: PubkyAuthClaim.requiredCapabilities,
                claimValues: [value]
            )), value)
        }
    }

    func testWatchOnlyCapabilityMatcherAllowsRepeatedRequiredCapability() {
        let capabilities = "\(PubkyAuthClaim.requiredCapabilities), \(PubkyAuthClaim.requiredCapabilities)"

        XCTAssertTrue(PubkyAuthClaim.matchesRequiredCapabilities(capabilities))
    }

    func testWatchOnlyCapabilityMatcherAllowsWhitespace() {
        let capabilities = " \(PubkyAuthClaim.requiredCapabilities) "

        XCTAssertTrue(PubkyAuthClaim.matchesRequiredCapabilities(capabilities))
    }

    func testParseUrlWithoutBitkitClaimPreservesNormalAuth() throws {
        let request = try PubkyAuthRequest.parse(url: authUrl(capabilities: "/pub/bitkit.to/:rw"))

        XCTAssertNil(request.bitkitClaim)
    }

    func testParseUrlAllowsPaykitSessionWithoutCompanionClaim() throws {
        let url = authUrl(capabilities: PubkyAuthClaim.requiredCapabilities)

        XCTAssertNil(try PubkyAuthRequest.parse(url: url).bitkitClaim)
    }

    func testGrantSigninReadsThePubkyItMustBeApprovedWith() throws {
        XCTAssertEqual(signer.count, 52)
        XCTAssertNil(try PubkyAuthRequest.parse(url: grantSigninUrl()).expectedSigner)
        XCTAssertEqual(try PubkyAuthRequest.parse(url: grantSigninUrl("&spk=\(signer)")).expectedSigner, signer)
        XCTAssertEqual(try PubkyAuthRequest.parseExpectedSigner(url: grantSigninUrl("&%73pk=\(signer)#spk=x")), signer)

        let handoff = grantSigninUrl("&spk=\(signer)")
            .replacingOccurrences(of: "pubkyauth://signin_grant", with: "bitkit://pubky-auth/signin")
        XCTAssertEqual(try PubkyAuthRequest.parse(url: handoff).expectedSigner, signer)
    }

    func testGrantSigninWithRepeatedOrMalformedExpectedSignerIsInvalid() {
        let invalidQueries = [
            "&spk",
            "&spk=",
            "&spk=not-a-public-key",
            "&spk=pubky\(signer)",
            "&spk=pk:\(signer)",
            "&spk=https://\(signer)/",
            "&spk=\(signer.uppercased())",
            "&spk=%20\(signer)",
            "&spk=\(signer)%20",
            "&spk=\(signer)%0A",
            "&spk=\(signer)/",
            "&spk=\(signer.dropLast())",
            "&spk=\(signer.dropLast())b",
            "&spk=\(signer)&spk=\(signer)",
            "&spk=\(signer)&spk=\(publicKey)",
            "&spk=\(signer)&%73pk=\(signer)",
            "&spk=\(signer)&spk=",
        ]

        for query in invalidQueries {
            XCTAssertThrowsError(try PubkyAuthRequest.parseExpectedSigner(url: grantSigninUrl(query)), query) {
                XCTAssertEqual($0 as? PubkyAuthRequestError, .invalidUrl, query)
            }
            XCTAssertThrowsError(try PubkyAuthRequest.parse(url: grantSigninUrl(query)), query) {
                XCTAssertEqual($0 as? PubkyAuthRequestError, .invalidUrl, query)
            }
        }
    }

    func testSigninReadDifferentlyFromTheSdkIsStillHeldToItsExpectedSigner() throws {
        for prefix in ["pubkyauth://user@signin_grant:80", "pubkyauth://signin_grant/", "pubkyauth://signin"] {
            XCTAssertEqual(try PubkyAuthRequest.parseExpectedSigner(url: "\(prefix)?spk=\(signer)"), signer, prefix)
            XCTAssertThrowsError(try PubkyAuthRequest.parseExpectedSigner(url: "\(prefix)?spk=\(signer)&spk=\(signer)"), prefix) {
                XCTAssertEqual($0 as? PubkyAuthRequestError, .invalidUrl, prefix)
            }
        }
        let split = "\(signer.prefix(26))\t\(signer.suffix(26))"
        XCTAssertThrowsError(try PubkyAuthRequest.parseExpectedSigner(url: grantSigninUrl("&spk=\(split)"))) {
            XCTAssertEqual($0 as? PubkyAuthRequestError, .invalidUrl)
        }
    }

    func testControlCharactersCannotHideTheExpectedSigner() {
        for hidden in ["&s\tpk=\(signer)", "&sp\nk=\(signer)", "&spk\r=\(signer)", "&spk=\(signer)\u{7F}", "\t&spk=\(signer)"] {
            XCTAssertThrowsError(try PubkyAuthRequest.parseExpectedSigner(url: grantSigninUrl(hidden)), hidden) {
                XCTAssertEqual($0 as? PubkyAuthRequestError, .invalidUrl, hidden)
            }
            XCTAssertThrowsError(try PubkyAuthRequest.parse(url: grantSigninUrl(hidden)), hidden) {
                XCTAssertEqual($0 as? PubkyAuthRequestError, .invalidUrl, hidden)
            }
        }
    }

    func testExpectedSignerThatIsNotAPublicKeyIsInvalid() throws {
        let alphabet = "ybndrfg8ejkmcpqxot1uwisza345h769"
        let notAKey = try XCTUnwrap(
            alphabet.lazy.map { "\($0)\(self.signer.dropFirst())" }
                .first { (try? BitkitCore.normalizePubkyPublicKey(value: $0)) == nil },
            "expected a canonical z-base-32 value that is not an Ed25519 point"
        )

        XCTAssertThrowsError(try PubkyAuthRequest.parseExpectedSigner(url: grantSigninUrl("&spk=\(notAKey)"))) {
            XCTAssertEqual($0 as? PubkyAuthRequestError, .invalidUrl)
        }
    }

    func testSignupRequestsIgnoreTheExpectedSigner() throws {
        for prefix in ["pubkyauth://signup_grant", "pubkyauth://signup", "pubkyauth://direct_signup", "pubkyring://signup"] {
            let url = "\(prefix)?caps=/pub/example/:rw&hs=homeserver&spk=not-a-public-key&spk=other"

            XCTAssertNil(try PubkyAuthRequest.parseExpectedSigner(url: url), prefix)
        }
    }

    func testExpectedSignerMatchesOnlyThisPubkyWithOrWithoutItsPrefix() {
        let bareKeyStartingWithPrefix = "pubky" + signer.dropFirst(5)

        XCTAssertTrue(PubkyAuthRequest.isExpectedSigner(nil, publicKey: signer))
        XCTAssertTrue(PubkyAuthRequest.isExpectedSigner(signer, publicKey: signer))
        XCTAssertTrue(PubkyAuthRequest.isExpectedSigner(signer, publicKey: "pubky\(signer)"))
        XCTAssertTrue(PubkyAuthRequest.isExpectedSigner(bareKeyStartingWithPrefix, publicKey: bareKeyStartingWithPrefix))
        XCTAssertFalse(PubkyAuthRequest.isExpectedSigner(publicKey, publicKey: signer))
        XCTAssertFalse(PubkyAuthRequest.isExpectedSigner(publicKey, publicKey: "pubky\(signer)"))
        XCTAssertFalse(PubkyAuthRequest.isExpectedSigner(String(signer.dropFirst(5)), publicKey: bareKeyStartingWithPrefix))
        XCTAssertFalse(PubkyAuthRequest.isExpectedSigner(signer, publicKey: ""))
    }

    func testParseUrlRejectsDuplicateBitkitClaim() {
        let url = authUrl(
            capabilities: PubkyAuthClaim.requiredCapabilities,
            claimValues: [PubkyAuthClaim.watchOnlyAccountV1.rawValue, PubkyAuthClaim.watchOnlyAccountV1.rawValue]
        )

        XCTAssertThrowsError(try PubkyAuthRequest.parse(url: url)) {
            XCTAssertEqual($0 as? PubkyAuthRequestError, .duplicateBitkitClaim)
        }
    }

    func testParseUrlRejectsDuplicateRelay() {
        let url = "pubkyauth://signin?caps=/pub/example/:rw&relay=https://a&relay=https://b&secret=\(secret)"

        XCTAssertThrowsError(try PubkyAuthRequest.parse(url: url)) {
            XCTAssertEqual($0 as? PubkyAuthRequestError, .duplicateRelay)
        }
    }

    func testParseUrlRejectsDuplicateSecret() {
        let url = "pubkyauth://signin?caps=/pub/example/:rw&relay=https://a&secret=first&secret=second"

        XCTAssertThrowsError(try PubkyAuthRequest.parse(url: url)) {
            XCTAssertEqual($0 as? PubkyAuthRequestError, .duplicateSecret)
        }
    }

    func testParseUrlRejectsUnknownBitkitClaim() {
        let url = authUrl(capabilities: PubkyAuthClaim.requiredCapabilities, claimValues: ["unknown-v1"])

        XCTAssertThrowsError(try PubkyAuthRequest.parse(url: url)) {
            XCTAssertEqual($0 as? PubkyAuthRequestError, .unsupportedBitkitClaim("unknown-v1"))
        }
    }

    func testParseUrlRejectsWatchOnlyClaimWithOtherCapabilities() {
        let url = authUrl(capabilities: "/pub/paykit/v0/:rw", claimValues: [PubkyAuthClaim.watchOnlyAccountV1.rawValue])

        XCTAssertThrowsError(try PubkyAuthRequest.parse(url: url)) {
            XCTAssertEqual($0 as? PubkyAuthRequestError, .invalidBitkitClaimCapabilities)
        }
    }

    func testParseUrlRejectsWatchOnlyClaimWithoutWriteCapability() {
        let capabilities = "/pub/paykit/:r"
        let url = authUrl(capabilities: capabilities, claimValues: [PubkyAuthClaim.watchOnlyAccountV1.rawValue])

        XCTAssertThrowsError(try PubkyAuthRequest.parse(url: url)) {
            XCTAssertEqual($0 as? PubkyAuthRequestError, .invalidBitkitClaimCapabilities)
        }
    }

    func testWatchOnlyCapabilityMatcherRejectsEmptyCapability() {
        for capabilities in ["", " ", "\(PubkyAuthClaim.requiredCapabilities),"] {
            XCTAssertFalse(PubkyAuthClaim.matchesRequiredCapabilities(capabilities))
        }
    }

    // MARK: - App requests

    func testSigninWithAnUnreadableAppRequestIsRefused() {
        for parameter in [
            "x-pubky-dispatch-request=e30",
            "x-pubky-dispatch-request",
            "x-pubky-dispatch-claim=pubky-dispatch.v1.approval",
            "x-pubky-dispatch-origin=https%3A%2F%2Fdispatch.example",
            "%78-pubky-dispatch-request=e30",
        ] {
            XCTAssertThrowsError(try PubkyAuthRequest.parse(url: grantSigninUrl("&\(parameter)")), parameter) {
                XCTAssertEqual($0 as? PubkyAuthRequestError, .unsupportedAppRequest, parameter)
            }
        }
    }

    func testShopRequestIsReadFromTheSigninLink() throws {
        let link = grantSigninUrl("&\(appRequest)")
        for url in [link, link.replacingOccurrences(of: "pubkyauth://signin_grant", with: "bitkit://pubky-auth/signin")] {
            for scopes in [shopScopes, shopScopes.reversed()] {
                let request = try PubkyAuthRequest.parse(url: url) { read in
                    let components = URLComponents(string: read)
                    XCTAssertEqual(components?.host, "signin_grant")
                    XCTAssertEqual(components?.queryItems?.first { $0.name == "x-pubky-dispatch-request" }?.value, "e30")
                    return self.appRequestView(scopes)
                }

                XCTAssertEqual(request.shop?.appId, Data(repeating: 7, count: 16))
                XCTAssertEqual(request.shop?.label, "shop-1")
                XCTAssertNil(request.bitkitClaim)
            }
        }
    }

    func testOnlyExactlyTheRightsOfAShopAreAccepted() {
        let refused: [[AppScope]] = [
            [],
            [.settlements, .contacts],
            [.requestLabel(label: "shop-1"), .contacts],
            [.requestLabel(label: "shop-1"), .settlements],
            [.request, .settlements, .contacts],
            [.requestLabel(label: "shop-1"), .requestLabel(label: "shop-2"), .settlements],
            [.requestLabel(label: "shop-1"), .settlements, .settlements],
            [.requestLabel(label: "shop-1"), .contacts, .contacts],
            [.requestLabel(label: "shop-1"), .settlements, .manageContacts],
            shopScopes + [.requestLabel(label: "shop-1")],
            shopScopes + [.requestLabel(label: "shop-2")],
            shopScopes + [.contacts],
            shopScopes + [.pay],
            shopScopes + [.request],
            shopScopes + [.recovery],
            shopScopes + [.allowance],
            shopScopes + [.allowanceExecute],
            shopScopes + [.manageContacts],
            shopScopes + [.extension(prefix: "x")],
            shopScopes + [.swap],
            shopScopes + [.swapProvide],
            shopScopes + [.other(name: "unknown")],
        ]
        for scopes in refused {
            XCTAssertThrowsError(try parseAppRequest(scopes: scopes), "\(scopes)") {
                XCTAssertEqual($0 as? PubkyAuthRequestError, .unsupportedAppRequest, "\(scopes)")
            }
        }
    }

    func testShopRequestKeepsTheOtherRefusals() throws {
        let refused: [(String, PubkyAuthRequestError)] = [
            ("&spk=not-a-public-key", .invalidUrl),
            ("&spk=\(signer)&spk=\(signer)", .invalidUrl),
            ("&relay=\(relay)", .duplicateRelay),
            ("&secret=\(secret)", .duplicateSecret),
            ("&x-bitkit-claim=unknown-v1", .unsupportedBitkitClaim("unknown-v1")),
            ("&x-bitkit-claim=usdt-address-v1", .unsupportedBitkitClaim("usdt-address-v1")),
            ("&x-bitkit-claim=watch-only-account-v1", .invalidBitkitClaimCapabilities),
        ]
        for (query, error) in refused {
            XCTAssertThrowsError(try parseAppRequest(scopes: shopScopes, query: query), query) {
                XCTAssertEqual($0 as? PubkyAuthRequestError, error, query)
            }
        }
        XCTAssertEqual(try parseAppRequest(scopes: shopScopes, query: "&spk=\(signer)").expectedSigner, signer)
    }

    func testOrdinarySigninIsNotReadAsAnAppRequest() throws {
        let request = try PubkyAuthRequest.parse(url: grantSigninUrl()) { _ in
            XCTFail("An ordinary sign-in holds no app request")
            return self.appRequestView([])
        }

        XCTAssertNil(request.shop)
    }

    private let appRequest = "x-pubky-dispatch-claim=pubky-dispatch.v1.approval&x-pubky-dispatch-request=e30"
    private let shopScopes: [AppScope] = [.requestLabel(label: "shop-1"), .settlements, .contacts]

    private func parseAppRequest(scopes: [AppScope], query: String = "") throws -> PubkyAuthRequest {
        try PubkyAuthRequest.parse(url: grantSigninUrl("&\(appRequest)\(query)")) { _ in self.appRequestView(scopes) }
    }

    private func appRequestView(_ scopes: [AppScope]) -> AppRequestView {
        AppRequestView(
            appId: Data(repeating: 7, count: 16), clientId: "paykit.test", scopes: scopes, expectedSigner: nil,
            requestHash: Data(repeating: 8, count: 32)
        )
    }

    // MARK: - parseCapabilities

    func testParseCapabilitiesSingleEntry() {
        let permissions = PubkyAuthRequest.parseCapabilities("/pub/pubky.app/:rw")

        XCTAssertEqual(permissions.count, 1)
        XCTAssertEqual(permissions[0].path, "/pub/pubky.app/")
        XCTAssertEqual(permissions[0].accessLevel, "rw")
    }

    func testParseCapabilitiesMultipleEntries() {
        let permissions = PubkyAuthRequest.parseCapabilities("/pub/pubky.app/:rw,/pub/paykit/v0/:r")

        XCTAssertEqual(permissions.count, 2)
        XCTAssertEqual(permissions[0].path, "/pub/pubky.app/")
        XCTAssertEqual(permissions[0].accessLevel, "rw")
        XCTAssertEqual(permissions[1].path, "/pub/paykit/v0/")
        XCTAssertEqual(permissions[1].accessLevel, "r")
    }

    func testParseCapabilitiesEmptyString() {
        let permissions = PubkyAuthRequest.parseCapabilities("")

        XCTAssertTrue(permissions.isEmpty)
    }

    func testParseCapabilitiesMalformedNoColon() {
        // No colon separator → should be filtered out
        let permissions = PubkyAuthRequest.parseCapabilities("/pub/pubky.app/rw")

        XCTAssertTrue(permissions.isEmpty)
    }

    func testParseCapabilitiesWhitespace() {
        let permissions = PubkyAuthRequest.parseCapabilities(" /pub/pubky.app/:rw , /pub/paykit/v0/:r ")

        XCTAssertEqual(permissions.count, 2)
        XCTAssertEqual(permissions[0].path, "/pub/pubky.app/")
        XCTAssertEqual(permissions[1].path, "/pub/paykit/v0/")
    }

    func testParseCapabilitiesEmptyPath() {
        // Colon at start → empty path should be filtered
        let permissions = PubkyAuthRequest.parseCapabilities(":rw")

        XCTAssertTrue(permissions.isEmpty)
    }

    func testParseCapabilitiesEmptyAccess() {
        // Trailing colon → empty access should be filtered
        let permissions = PubkyAuthRequest.parseCapabilities("/pub/pubky.app/:")

        XCTAssertTrue(permissions.isEmpty)
    }

    func testParseCapabilitiesMultipleColons() {
        // Path contains a colon — lastIndex should split at the final one
        let permissions = PubkyAuthRequest.parseCapabilities("/pub/some:thing/:rw")

        XCTAssertEqual(permissions.count, 1)
        XCTAssertEqual(permissions[0].path, "/pub/some:thing/")
        XCTAssertEqual(permissions[0].accessLevel, "rw")
    }

    // MARK: - extractServiceName

    func testExtractServiceNameStandard() {
        XCTAssertEqual(PubkyAuthRequest.extractServiceName("/pub/pubky.app/"), "pubky.app")
    }

    func testExtractServiceNameDeepPath() {
        // Should take the component at index 1, ignoring deeper segments
        XCTAssertEqual(PubkyAuthRequest.extractServiceName("/pub/paykit/v0/"), "paykit")
    }

    func testExtractServiceNameSingleComponent() {
        // Only "pub" after trimming — fewer than 2 components
        XCTAssertNil(PubkyAuthRequest.extractServiceName("/pub/"))
    }

    func testExtractServiceNameEmpty() {
        XCTAssertNil(PubkyAuthRequest.extractServiceName(""))
    }

    func testExtractServiceNameRootSlash() {
        XCTAssertNil(PubkyAuthRequest.extractServiceName("/"))
    }

    func testExtractServiceNameNoLeadingSlash() {
        // Trim handles missing leading slash
        XCTAssertEqual(PubkyAuthRequest.extractServiceName("pub/pubky.app/"), "pubky.app")
    }

    // MARK: - PubkyAuthPermission display

    func testDisplayPathRemovesCapabilitySeparator() {
        let permission = PubkyAuthPermission(path: "/pub/paykit/", accessLevel: "rw")
        XCTAssertEqual(permission.displayPath, "/pub/paykit")
    }

    func testDisplayPathPreservesRoot() {
        let permission = PubkyAuthPermission(path: "/", accessLevel: "r")
        XCTAssertEqual(permission.displayPath, "/")
    }

    func testDisplayAccessReadWrite() {
        let permission = PubkyAuthPermission(path: "/test", accessLevel: "rw")
        XCTAssertEqual(permission.displayAccess, "READ, WRITE")
    }

    func testDisplayAccessReadOnly() {
        let permission = PubkyAuthPermission(path: "/test", accessLevel: "r")
        XCTAssertEqual(permission.displayAccess, "READ")
    }

    func testDisplayAccessWriteOnly() {
        let permission = PubkyAuthPermission(path: "/test", accessLevel: "w")
        XCTAssertEqual(permission.displayAccess, "WRITE")
    }

    func testDisplayAccessUnknownFlags() {
        let permission = PubkyAuthPermission(path: "/test", accessLevel: "x")
        XCTAssertEqual(permission.displayAccess, "")
    }

    func testDisplayAccessEmpty() {
        let permission = PubkyAuthPermission(path: "/test", accessLevel: "")
        XCTAssertEqual(permission.displayAccess, "")
    }

    private func authUrl(capabilities: String, claimValues: [String] = []) -> String {
        let claims = claimValues
            .map { "&\(PubkyAuthClaim.queryParameter)=\($0)" }
            .joined()
        return "pubkyauth://signin_grant?caps=\(capabilities)&relay=\(relay)&secret=\(secret)" +
            "&cid=paykit.test&cpk=\(publicKey)\(claims)"
    }

    private func ringSignupUrl(signupToken: String? = nil, scheme: String = "pubkyring") -> String {
        let token = signupToken.map {
            "&st=\($0.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? $0)"
        } ?? ""
        return "\(scheme)://signup?hs=\(publicKey)" +
            "&relay=https%3A%2F%2Frelay.example%2Finbox%2F" +
            "&secret=\(secret)&caps=%2Fpub%2Fexample.app%2F%3Arw\(token)"
    }

    private func directSignupUrl(action: String, signupToken: String? = nil) -> String {
        let token = signupToken.map {
            "&st=\($0.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? $0)"
        } ?? ""
        return "pubkyauth://\(action)?hs=\(publicKey)\(token)"
    }
}
