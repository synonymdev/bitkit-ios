@testable import Bitkit
import XCTest

final class PubkyAuthURLSchemeTests: XCTestCase {
    private let grantRequester = "&cid=paykit.test&cpk=5jsjx1o6fzu6aeeo697r3i5rx15zq41kikcye8wtwdqm4nb4tryo"

    /// Savings pay it, and they need no Lightning node.
    @MainActor
    func testAPastedPaymentToSavingsDoesNotWaitForTheNode() {
        for (text, waits) in [
            ("bitcoin:bcrt1qw508d6qejxtdg4y5r3zarvary0c5xw7kygt080?amount=0.001", false),
            ("BITCOIN:BCRT1QW508D6QEJXTDG4Y5R3ZARVARY0C5XW7KYGT080", false), ("lnbc1invoice", false),
            ("https://bitkit.to", false), ("lnurlp:pay.example/me", true), ("", true),
        ] {
            XCTAssertEqual(AppViewModel.requiresLightningNode(pasted: text), waits, text)
        }
    }

    func testAppUsesUniqueBitkitSchemeInsteadOfSharedPubkyAuthScheme() throws {
        let urlTypes = try XCTUnwrap(Bundle.main.object(forInfoDictionaryKey: "CFBundleURLTypes") as? [[String: Any]])
        let schemes = urlTypes.flatMap { $0["CFBundleURLSchemes"] as? [String] ?? [] }

        XCTAssertTrue(schemes.contains("bitkit"))
        XCTAssertFalse(schemes.contains("pubkyauth"))
    }

    @MainActor
    func testAppDefersGatedPubkyAuthURLAndRoutesWatchOnlyConsentExactlyOnce() async throws {
        let hadPreviousPaykitUIValue = UserDefaults.standard.object(forKey: PaykitFeatureFlags.uiEnabledKey) != nil
        let previousPaykitUIValue = UserDefaults.standard.bool(forKey: PaykitFeatureFlags.uiEnabledKey)
        let previousSession = try? Keychain.loadString(key: .paykitSession)
        let previousSecretKey = try? Keychain.loadString(key: .pubkySecretKey)
        try Keychain.delete(key: .paykitSession)
        try Keychain.delete(key: .pubkySecretKey)
        try Keychain.saveString(key: .paykitSession, str: "test-session")
        try Keychain.saveString(key: .pubkySecretKey, str: "test-secret-key")
        UserDefaults.standard.set(true, forKey: PaykitFeatureFlags.uiEnabledKey)
        addTeardownBlock {
            try? Keychain.delete(key: .paykitSession)
            try? Keychain.delete(key: .pubkySecretKey)
            if let previousSession {
                try? Keychain.saveString(key: .paykitSession, str: previousSession)
            }
            if let previousSecretKey {
                try? Keychain.saveString(key: .pubkySecretKey, str: previousSecretKey)
            }
            if hadPreviousPaykitUIValue {
                UserDefaults.standard.set(previousPaykitUIValue, forKey: PaykitFeatureFlags.uiEnabledKey)
            } else {
                UserDefaults.standard.removeObject(forKey: PaykitFeatureFlags.uiEnabledKey)
            }
        }

        let sheets = SheetViewModel()
        let app = AppViewModel(sheetViewModel: sheets, navigationViewModel: NavigationViewModel())
        let url = try XCTUnwrap(URL(string: "bitkit://pubky-auth/setup?caps=\(PubkyAuthClaim.requiredCapabilities)" +
                "&relay=https%3A%2F%2Fhttprelay.pubky.app%2Finbox%2F" +
                "&secret=e3t7e3t7e3t7e3t7e3t7e3t7e3t7e3t7e3t7e3t7e3s\(grantRequester)&x-bitkit-claim=watch-only-account-v1"))
        var routeCount = 0

        app.retainDeepLink(url)
        for gate in ["startup", "restoration", "PIN"] {
            await app.routePendingDeepLinkIfReady(false) { _ in
                XCTFail("The \(gate) gate must retain the URL while main navigation is hidden")
            }
            XCTAssertEqual(app.pendingDeepLinkURL, url)
        }

        await app.routePendingDeepLinkIfReady(true) { routedURL in
            routeCount += 1
            do {
                try await app.handleScannedData(routedURL.absoluteString)
            } catch {
                XCTFail("The retained URL must route through the production scanner: \(error)")
            }
        }
        await app.routePendingDeepLinkIfReady(true) { _ in
            routeCount += 1
        }

        XCTAssertEqual(routeCount, 1)
        XCTAssertNil(app.pendingDeepLinkURL)
        XCTAssertEqual(sheets.activeSheetConfiguration?.id, .pubkyAuthApproval)
        let config = try XCTUnwrap(sheets.activeSheetConfiguration?.data as? PubkyAuthApprovalConfig)
        XCTAssertEqual(config.request.bitkitClaim, .watchOnlyAccountV1)
        XCTAssertTrue(config.request.rawUrl.hasPrefix("pubkyauth://signin_grant?"))

        sheets.hideSheet()
        let markerlessURL = "bitkit://pubky-auth/setup?caps=/pub/locks.app/:rw" +
            "&relay=https%3A%2F%2Fhttprelay.pubky.app%2Finbox%2F" +
            "&secret=e3t7e3t7e3t7e3t7e3t7e3t7e3t7e3t7e3t7e3t7e3s\(grantRequester)"
        try await app.handleScannedData(markerlessURL)

        XCTAssertNil(sheets.activeSheetConfiguration)

        let duplicateRelayURL = "bitkit://pubky-auth/setup?caps=\(PubkyAuthClaim.requiredCapabilities)" +
            "&relay=https%3A%2F%2Fa&relay=https%3A%2F%2Fb" +
            "&secret=e3t7e3t7e3t7e3t7e3t7e3t7e3t7e3t7e3t7e3t7e3s\(grantRequester)&x-bitkit-claim=watch-only-account-v1"
        try await app.handleScannedData(duplicateRelayURL)
        XCTAssertNil(sheets.activeSheetConfiguration)

        let duplicateSecretURL = "bitkit://pubky-auth/setup?caps=\(PubkyAuthClaim.requiredCapabilities)" +
            "&relay=https%3A%2F%2Fhttprelay.pubky.app%2Finbox%2F" +
            "&secret=first&secret=second\(grantRequester)&x-bitkit-claim=watch-only-account-v1"
        try await app.handleScannedData(duplicateSecretURL)
        XCTAssertNil(sheets.activeSheetConfiguration)
    }

    @MainActor
    func testColdStartDuplicateDeliveryOfRoutedURLRoutesOnce() async throws {
        let app = AppViewModel(sheetViewModel: SheetViewModel(), navigationViewModel: NavigationViewModel())
        var now = Date()
        app.currentDate = { now }
        let url = try XCTUnwrap(URL(string: "bitkit://pubky-auth/signin?caps=/pub/locks.app/:rw" +
                "&relay=https%3A%2F%2Fhttprelay.pubky.app%2Finbox%2F" +
                "&secret=e3t7e3t7e3t7e3t7e3t7e3t7e3t7e3t7e3t7e3t7e3s\(grantRequester)"))
        var routeCount = 0

        // onOpenURL delivers the link and the startup gate routes it.
        app.retainDeepLink(url)
        await app.routePendingDeepLinkIfReady(true) { _ in routeCount += 1 }

        // The scene delegate replays the same link 350 ms later.
        now += 0.35
        app.retainDeepLink(url)
        XCTAssertNil(app.pendingDeepLinkURL)
        await app.routePendingDeepLinkIfReady(true) { _ in routeCount += 1 }
        XCTAssertEqual(routeCount, 1)

        // Opening the same link again later still routes it.
        now += AppViewModel.duplicateDeepLinkWindow
        app.retainDeepLink(url)
        await app.routePendingDeepLinkIfReady(true) { _ in routeCount += 1 }
        XCTAssertEqual(routeCount, 2)
    }

    @MainActor
    func testNonNodeDeepLinksReleaseAfterStartupGatesWithoutWaitingForLDK() async throws {
        let app = AppViewModel(sheetViewModel: SheetViewModel(), navigationViewModel: NavigationViewModel())
        let pubkyURL = try XCTUnwrap(URL(string: "bitkit://pubky-auth/setup?caps=\(PubkyAuthClaim.requiredCapabilities)" +
                "&relay=https%3A%2F%2Fhttprelay.pubky.app%2Finbox%2F" +
                "&secret=e3t7e3t7e3t7e3t7e3t7e3t7e3t7e3t7e3t7e3t7e3s\(grantRequester)&x-bitkit-claim=watch-only-account-v1"))
        let lightningPubkyAuthURL = try XCTUnwrap(URL(string: "lightning:pubkyauth://signin"))
        let lightningPubkyRingURL = try XCTUnwrap(URL(string: "lightning:pubkyring://signup"))
        let httpURL = try XCTUnwrap(URL(string: "https://example.com/article"))
        let malformedPubkyURL = try XCTUnwrap(URL(string: "bitkit://pubky-auth/setup"))
        let lightningSamRockURL = try XCTUnwrap(
            URL(string: "lightning:https://btcpay.example/plugins/store123/samrock/protocol?setup=btc-chain&otp=abc123")
        )
        let lnurlSamRockURL = try XCTUnwrap(
            URL(string: "lnurl:https://btcpay.example/plugins/store123/samrock/protocol?setup=btc-chain&otp=abc123")
        )
        let bitcoinURL = try XCTUnwrap(URL(string: "bitcoin:bc1qar0srrr7xfkvy5l643lydnw9re59gtzzwf5mdq?amount=0.001"))
        let bolt11URL = try XCTUnwrap(URL(string: "lightning:lnbc1example"))
        let giftURL = try XCTUnwrap(URL(string: "bitkit://gift-code-1000"))
        let lnurlURL = try XCTUnwrap(URL(string: "lnurl:lnurl1example"))

        app.retainDeepLink(pubkyURL)
        await app.routePendingDeepLinkIfReady(true, nodeIsRunning: false) { routedURL in
            XCTAssertEqual(routedURL, pubkyURL)
        }
        XCTAssertNil(app.pendingDeepLinkURL)

        let signinURL = try XCTUnwrap(URL(string: "bitkit://pubky-auth/signin?caps=/pub/locks.app/:rw" +
                "&relay=https%3A%2F%2Fhttprelay.pubky.app%2Finbox%2F" +
                "&secret=e3t7e3t7e3t7e3t7e3t7e3t7e3t7e3t7e3t7e3t7e3s\(grantRequester)"))
        app.retainDeepLink(signinURL)
        await app.routePendingDeepLinkIfReady(true, nodeIsRunning: false) { routedURL in
            XCTAssertEqual(routedURL, signinURL)
        }
        XCTAssertNil(app.pendingDeepLinkURL)

        app.retainDeepLink(lightningPubkyAuthURL)
        await app.routePendingDeepLinkIfReady(true, nodeIsRunning: false) { routedURL in
            XCTAssertEqual(routedURL, lightningPubkyAuthURL)
        }
        XCTAssertNil(app.pendingDeepLinkURL)

        app.retainDeepLink(lightningPubkyRingURL)
        await app.routePendingDeepLinkIfReady(true, nodeIsRunning: false) { routedURL in
            XCTAssertEqual(routedURL, lightningPubkyRingURL)
        }
        XCTAssertNil(app.pendingDeepLinkURL)

        app.retainDeepLink(httpURL)
        await app.routePendingDeepLinkIfReady(true, nodeIsRunning: false) { routedURL in
            XCTAssertEqual(routedURL, httpURL)
        }
        XCTAssertNil(app.pendingDeepLinkURL)

        app.retainDeepLink(malformedPubkyURL)
        await app.routePendingDeepLinkIfReady(true, nodeIsRunning: false) { routedURL in
            XCTAssertEqual(routedURL, malformedPubkyURL)
        }
        XCTAssertNil(app.pendingDeepLinkURL)

        app.retainDeepLink(lightningSamRockURL)
        await app.routePendingDeepLinkIfReady(true, nodeIsRunning: false) { routedURL in
            XCTAssertEqual(routedURL, lightningSamRockURL)
        }
        XCTAssertNil(app.pendingDeepLinkURL)

        app.retainDeepLink(lnurlSamRockURL)
        await app.routePendingDeepLinkIfReady(true, nodeIsRunning: false) { routedURL in
            XCTAssertEqual(routedURL, lnurlSamRockURL)
        }
        XCTAssertNil(app.pendingDeepLinkURL)

        app.retainDeepLink(bitcoinURL)
        await app.routePendingDeepLinkIfReady(true, nodeIsRunning: false) { routedURL in
            XCTAssertEqual(routedURL, bitcoinURL)
        }
        XCTAssertNil(app.pendingDeepLinkURL)

        let usdtURL =
            try XCTUnwrap(URL(string: "ethereum:\(PaykitUsdt.token)@42161/transfer?address=0x18503bD685aF84E6A7bC289898bAa1C3f5d8527E&uint256=10001"))
        app.retainDeepLink(usdtURL)
        await app.routePendingDeepLinkIfReady(false, nodeIsRunning: false) { _ in
            XCTFail("USDT links must respect wallet startup gates")
        }
        XCTAssertEqual(app.pendingDeepLinkURL, usdtURL)
        await app.routePendingDeepLinkIfReady(true, nodeIsRunning: false) { routedURL in
            XCTAssertEqual(routedURL, usdtURL)
        }
        XCTAssertNil(app.pendingDeepLinkURL)

        app.retainDeepLink(bolt11URL)
        await app.routePendingDeepLinkIfReady(true, nodeIsRunning: false) { routedURL in
            XCTAssertEqual(routedURL, bolt11URL)
        }
        XCTAssertNil(app.pendingDeepLinkURL)

        app.retainDeepLink(giftURL)
        await app.routePendingDeepLinkIfReady(true, nodeIsRunning: false) { routedURL in
            XCTAssertEqual(routedURL, giftURL)
        }
        XCTAssertNil(app.pendingDeepLinkURL)

        app.retainDeepLink(lnurlURL)
        await app.routePendingDeepLinkIfReady(true, nodeIsRunning: false) { _ in
            XCTFail("URLs that need the node must stay pending until LDK is running")
        }
        XCTAssertEqual(app.pendingDeepLinkURL, lnurlURL)

        await app.routePendingDeepLinkIfReady(true, nodeIsRunning: true) { routedURL in
            XCTAssertEqual(routedURL, lnurlURL)
        }
        XCTAssertNil(app.pendingDeepLinkURL)
    }

    @MainActor
    func testPendingSignInLinkRoutesBeforeALaterLinkInEitherOrder() async throws {
        let signinURL = try signinLink()
        let bitcoinURL = try XCTUnwrap(URL(string: "bitcoin:bcrt1qw508d6qejxtdg4y5r3zarvary0c5xw7kygt080?amount=0.0001"))

        for links in [[signinURL, bitcoinURL], [bitcoinURL, signinURL]] {
            let app = AppViewModel(sheetViewModel: SheetViewModel(), navigationViewModel: NavigationViewModel())
            var routed: [URL] = []
            for link in links {
                app.retainDeepLink(link)
            }

            await app.routePendingDeepLinkIfReady(true) { routed.append($0) }
            await app.routePendingDeepLinkIfReady(true) { routed.append($0) }

            XCTAssertEqual(routed, [signinURL, bitcoinURL])
            XCTAssertNil(app.pendingDeepLinkURL)
        }
    }

    @MainActor
    func testLinkWaitsUntilTheOpenPubkyAuthSheetCloses() async throws {
        let sheets = SheetViewModel()
        let app = AppViewModel(sheetViewModel: sheets, navigationViewModel: NavigationViewModel())
        let signinURL = try signinLink()
        let olderURL = try XCTUnwrap(URL(string: "bitcoin:bcrt1qw508d6qejxtdg4y5r3zarvary0c5xw7kygt080?amount=0.0001"))
        let newerURL = try XCTUnwrap(URL(string: "bitcoin:bcrt1qw508d6qejxtdg4y5r3zarvary0c5xw7kygt080?amount=0.0002"))
        var routed: [URL] = []

        app.retainDeepLink(signinURL)
        app.retainDeepLink(olderURL)
        await app.routePendingDeepLinkIfReady(true) { url in
            routed.append(url)
            sheets.showSheet(.pubkyAuthApproval)
        }
        app.retainDeepLink(newerURL)
        await app.routePendingDeepLinkIfReady(true) { routed.append($0) }
        XCTAssertEqual(routed, [signinURL])

        sheets.hideSheet()
        await app.routePendingDeepLinkIfReady(true) { routed.append($0) }
        await app.routePendingDeepLinkIfReady(true) { routed.append($0) }

        XCTAssertEqual(routed, [signinURL, newerURL])
    }

    @MainActor
    func testHeldContactLinkIsPromotedWithoutRoutingSoItsPreparationRuns() async throws {
        let sheets = SheetViewModel()
        let app = AppViewModel(sheetViewModel: sheets, navigationViewModel: NavigationViewModel())
        let contactURL = try XCTUnwrap(URL(string: "bitkit://contact?pubky=pubky\(String(repeating: "y", count: 52))"))
        XCTAssertNotNil(PubkyContactLink.publicKey(from: contactURL))
        let signinURL = try signinLink()
        var routed: [URL] = []

        // A contact link the app is holding while a sign-in link arrives waits behind it.
        app.retainDeepLink(contactURL)
        app.retainDeepLink(signinURL)
        await app.routePendingDeepLinkIfReady(true) { url in
            routed.append(url)
            sheets.showSheet(.pubkyAuthApproval)
        }
        XCTAssertEqual(routed, [signinURL])
        XCTAssertNil(app.pendingDeepLinkURL, "The contact link stays held while the sign-in sheet is open")

        // When the sheet closes, the next call promotes the held contact link without routing it, so the view's
        // restore or deletion preparation sees it before it opens.
        sheets.hideSheet()
        await app.routePendingDeepLinkIfReady(true) { routed.append($0) }
        XCTAssertEqual(routed, [signinURL])
        XCTAssertEqual(app.pendingDeepLinkURL, contactURL)

        await app.routePendingDeepLinkIfReady(true) { routed.append($0) }
        XCTAssertEqual(routed, [signinURL, contactURL])
    }

    @MainActor
    func testNewerSignInLinkReplacesAnOlderPendingOne() async throws {
        let app = AppViewModel(sheetViewModel: SheetViewModel(), navigationViewModel: NavigationViewModel())
        let olderURL = try signinLink(caps: "/pub/older/:rw")
        let newerURL = try signinLink(caps: "/pub/newer/:rw")
        var routed: [URL] = []

        app.retainDeepLink(olderURL)
        app.retainDeepLink(newerURL)
        await app.routePendingDeepLinkIfReady(true) { routed.append($0) }
        await app.routePendingDeepLinkIfReady(true) { routed.append($0) }

        XCTAssertEqual(routed, [newerURL])
    }

    @MainActor
    func testPendingPubkyAuthSheetStaysTrackedWhenAnotherSheetShowsDuringItsReplacement() {
        let sheets = SheetViewModel()
        sheets.showSheet(.send)
        sheets.showSheet(.pubkyAuthApproval)
        XCTAssertTrue(sheets.isPubkyAuthApprovalShownOrPending)

        sheets.showSheet(.receivedTx)

        XCTAssertTrue(sheets.isPubkyAuthApprovalShownOrPending)
    }

    @MainActor
    func testLinksThatCrossedThePinLockRouteWithoutQuickpay() async throws {
        let app = AppViewModel(sheetViewModel: SheetViewModel(), navigationViewModel: NavigationViewModel())
        let signinURL = try signinLink()
        let lockedURL = try XCTUnwrap(URL(string: "lightning:lnbcrt1lockedpayment"))
        let unlockedURL = try XCTUnwrap(URL(string: "lightning:lnbcrt1unlockedpayment"))
        var routedFromLock: [URL: Bool] = [:]

        app.retainDeepLink(lockedURL, whileLocked: true)
        app.retainDeepLink(signinURL, whileLocked: true)
        await app.routePendingDeepLinkIfReady(true) { routedFromLock[$0] = app.isRoutingDeepLinkFromLock }
        await app.routePendingDeepLinkIfReady(true) { routedFromLock[$0] = app.isRoutingDeepLinkFromLock }
        app.retainDeepLink(unlockedURL)
        await app.routePendingDeepLinkIfReady(true) { routedFromLock[$0] = app.isRoutingDeepLinkFromLock }

        XCTAssertEqual(routedFromLock, [signinURL: true, lockedURL: true, unlockedURL: false])
        XCTAssertFalse(app.isRoutingDeepLinkFromLock)
    }

    @MainActor
    func testLockedLinkKeepsTheFromLockFlagWhileAnUnlockedLinkRoutesConcurrently() async throws {
        let app = AppViewModel(sheetViewModel: SheetViewModel(), navigationViewModel: NavigationViewModel())
        let lockedURL = try XCTUnwrap(URL(string: "lightning:lnbcrt1lockedpayment"))
        let unlockedURL = try XCTUnwrap(URL(string: "lightning:lnbcrt1unlockedpayment"))
        var lockedContinuation: CheckedContinuation<Void, Never>?
        var unlockedContinuation: CheckedContinuation<Void, Never>?
        var lockedFlagAfterResume: Bool?
        var unlockedFlagAfterResume: Bool?

        app.retainDeepLink(lockedURL, whileLocked: true)
        let lockedRoute = Task { @MainActor in
            await app.routePendingDeepLinkIfReady(true) { _ in
                XCTAssertTrue(app.isRoutingDeepLinkFromLock, "locked link must start routing from lock")
                await withCheckedContinuation { lockedContinuation = $0 }
                lockedFlagAfterResume = app.isRoutingDeepLinkFromLock
            }
        }
        while lockedContinuation == nil {
            await Task.yield()
        }

        app.retainDeepLink(unlockedURL)
        let unlockedRoute = Task { @MainActor in
            await app.routePendingDeepLinkIfReady(true) { _ in
                await withCheckedContinuation { unlockedContinuation = $0 }
                unlockedFlagAfterResume = app.isRoutingDeepLinkFromLock
            }
        }
        while unlockedContinuation == nil {
            await Task.yield()
        }

        unlockedContinuation?.resume()
        await unlockedRoute.value
        lockedContinuation?.resume()
        await lockedRoute.value

        XCTAssertNotNil(unlockedFlagAfterResume)
        XCTAssertEqual(lockedFlagAfterResume, true, "locked link lost its from-lock flag to a concurrent unlocked route")
        XCTAssertFalse(app.isRoutingDeepLinkFromLock)
    }

    private func signinLink(caps: String = "/pub/locks.app/:rw") throws -> URL {
        try XCTUnwrap(URL(string: "bitkit://pubky-auth/signin?caps=\(caps)" +
                "&relay=https%3A%2F%2Fhttprelay.pubky.app%2Finbox%2F" +
                "&secret=e3t7e3t7e3t7e3t7e3t7e3t7e3t7e3t7e3t7e3t7e3s\(grantRequester)"))
    }
}
