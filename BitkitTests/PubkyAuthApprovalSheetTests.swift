@testable import Bitkit
import BitkitCore
import LDKNode
import Paykit
import XCTest

private let approvalTestXpub =
    "tpubDDWohsp5dx2iMJ9N7iHbgAEDhH4BJB9NWW1fEW3yA3AFNDREmpzteCXNqppMLUmKFY5q5e3" +
    "PXtS5CuqWCQbYcGhpPqYAgQSYdwknW9J6sQv"
private let approvalTestClientPublicKey = "5jsjx1o6fzu6aeeo697r3i5rx15zq41kikcye8wtwdqm4nb4tryo"
private let approvalTestSignerPublicKey = "8um71us3fyw6h8wbcxb5ar3rwusy1a6u49956ikzojg3gcwd1dty"

private let approvalTestUsdtAddress = "0x1111111111111111111111111111111111111111"

private func approvalTestAuthUrl(secret: String = "e3t7e3t7e3t7e3t7e3t7e3t7e3t7e3t7e3t7e3t7e3s") -> String {
    shopTestAuthUrl(secret: secret)
}

func ordinaryApprovalTestAuthUrl() -> String {
    "pubkyauth://signin_grant?caps=/pub/example/:rw&relay=https://httprelay.pubky.app/inbox/" +
        "&secret=e3t7e3t7e3t7e3t7e3t7e3t7e3t7e3t7e3t7e3t7e3s" +
        "&cid=paykit.test&cpk=\(approvalTestClientPublicKey)"
}

final class PubkyAuthApprovalSheetTests: XCTestCase {
    @MainActor
    func testGrantSignupAuthorizesTheRequestedAppThroughTheGrantApi() async throws {
        let url = ordinaryApprovalTestAuthUrl().replacingOccurrences(of: "signin_grant", with: "signup_grant") +
            "&hs=\(approvalTestClientPublicKey)&st=invite"
        let request = try PubkyAuthRequest.parse(url: url)
        var approved = false

        try await PubkyService.approveSignupAuthorization(
            request: request,
            secretKeyHex: "derived-secret",
            ordinaryApproval: { authUrl, capabilities, clientID, secretKey in
                XCTAssertEqual(authUrl, url)
                XCTAssertEqual(capabilities, request.capabilities)
                XCTAssertEqual(clientID, "paykit.test")
                XCTAssertEqual(secretKey, "derived-secret")
                approved = true
            },
            ringApproval: { _, _ in XCTFail("Grant signup must use the grant API") }
        )

        XCTAssertTrue(approved)
        XCTAssertEqual(PubkyAuthApprovalSheet.initialState(for: request), .authorize)
    }

    @MainActor
    func testRequestNamingAnotherPubkyIsNeverSigned() async throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "ExpectedSigner.\(UUID().uuidString)"))
        let manager = Bitkit.WatchOnlyAccountManager(defaults: defaults, node: ApprovalFakeWatchOnlyAccountNode())
        let other = approvalTestClientPublicKey
        let url = "\(ordinaryApprovalTestAuthUrl())&spk=\(other)"
        let request = try PubkyAuthRequest.parse(url: url)
        XCTAssertEqual(request.expectedSigner, other)
        do {
            try await PubkyService.approveAuthRequest(
                request: request, authUrl: url, secretKeyHex: "secret",
                signerPublicKey: { _ in approvalTestSignerPublicKey },
                ordinaryApproval: { _, _, _, _ in XCTFail("A request for another pubky must not be signed") }
            )
            XCTFail("Expected the request to be refused")
        } catch {
            XCTAssertEqual(error as? PubkyAuthRequestError, .signerMismatch(expectedSigner: other))
        }
        do {
            try await FakeShopApproval(manager: manager, deliver: { _ in XCTFail("A request for another pubky must not be answered") })
                .connect("\(approvalTestAuthUrl())&spk=\(other)")
            XCTFail("Expected the request to be refused")
        } catch {
            XCTAssertEqual(error as? PubkyAuthRequestError, .signerMismatch(expectedSigner: other))
        }
        XCTAssertTrue(manager.accounts.isEmpty)
    }

    @MainActor
    func testRequestNamingThisPubkyIsApproved() async throws {
        let url = "\(ordinaryApprovalTestAuthUrl())&spk=\(approvalTestSignerPublicKey)"
        var approved = false

        try await PubkyService.approveAuthRequest(
            request: PubkyAuthRequest.parse(url: url), authUrl: url, secretKeyHex: "secret",
            signerPublicKey: { _ in "pubky\(approvalTestSignerPublicKey)" },
            ordinaryApproval: { authUrl, _, _, _ in
                XCTAssertEqual(authUrl, url)
                approved = true
            }
        )

        XCTAssertTrue(approved)
    }

    func testSigningEntryPointsRefuseAnotherPubkyBeforeAnythingElse() async throws {
        let secretKeyHex = String(repeating: "11", count: 32)
        let own = try PubkyService.pubkyPublicKeyFromSecret(secretKeyHex: secretKeyHex)
        let other = approvalTestClientPublicKey
        XCTAssertFalse(PubkyAuthRequest.isExpectedSigner(other, publicKey: own))
        let ordinaryUrl = "\(ordinaryApprovalTestAuthUrl())&spk=\(other)"

        do {
            try await PubkyService.approveAuth(
                authUrl: ordinaryUrl, expectedCapabilities: "/pub/example/:rw", approvedClientID: "paykit.test",
                secretKeyHex: secretKeyHex
            )
            XCTFail("Expected the request to be refused")
        } catch {
            XCTAssertEqual(error as? PubkyAuthRequestError, .signerMismatch(expectedSigner: other))
        }
        do {
            try await PubkyService.approveAuth(
                authUrl: "\(ordinaryUrl)&spk=\(other)", expectedCapabilities: "/pub/example/:rw",
                approvedClientID: "paykit.test", secretKeyHex: secretKeyHex
            )
            XCTFail("Expected the request to be invalid")
        } catch {
            XCTAssertEqual(error as? PubkyAuthRequestError, .invalidUrl)
        }
    }

    @MainActor
    func testRequestNamingAnotherPubkyShowsTheRefusalInsteadOfTheSheet() throws {
        let other = approvalTestClientPublicKey
        let request = try PubkyAuthRequest.parse(url: "\(ordinaryApprovalTestAuthUrl())&spk=\(other)")
        // The refusal comes first even when the key is out of reach, as on Android.
        for hasSecretKey in [true, false] {
            let sheets = SheetViewModel()
            let app = AppViewModel(sheetViewModel: sheets, navigationViewModel: NavigationViewModel())
            ToastWindowManager.shared.hideToast()
            var shownToasts: [Bitkit.Toast] = []
            let subscription = ToastWindowManager.shared.$currentToast.compactMap { $0 }.sink { shownToasts.append($0) }
            defer { subscription.cancel() }

            app.presentPubkyAuthApproval(request, signerPublicKey: "pubky\(approvalTestSignerPublicKey)", hasSecretKey: hasSecretKey)

            XCTAssertNil(sheets.pubkyAuthApprovalSheetItem)
            XCTAssertEqual(shownToasts.map(\.accessibilityIdentifier), ["PubkyAuthOtherPubkyToast"])
            XCTAssertEqual(shownToasts.first?.description, pubkyAuthOtherPubkyDescription(other))
        }
        ToastWindowManager.shared.hideToast()
    }

    @MainActor
    func testRequestNamingThisPubkyOpensTheSheet() throws {
        let request = try PubkyAuthRequest.parse(url: "\(ordinaryApprovalTestAuthUrl())&spk=\(approvalTestSignerPublicKey)")
        let sheets = SheetViewModel()
        let app = AppViewModel(sheetViewModel: sheets, navigationViewModel: NavigationViewModel())

        app.presentPubkyAuthApproval(request, signerPublicKey: approvalTestSignerPublicKey, hasSecretKey: true)

        XCTAssertEqual(sheets.pubkyAuthApprovalSheetItem?.request.rawUrl, request.rawUrl)
    }

    @MainActor
    func testGrantSignupWithAnExistingIdentityIgnoresTheExpectedSigner() async throws {
        for spk in [approvalTestClientPublicKey, "not-a-public-key", "a&spk=b"] {
            let url = ordinaryApprovalTestAuthUrl().replacingOccurrences(of: "signin_grant", with: "signup_grant") +
                "&hs=\(approvalTestClientPublicKey)&st=invite&spk=\(spk)"
            let request = try PubkyAuthRequest.parse(url: url)
            XCTAssertNil(request.expectedSigner)
            var approved = false

            try await PubkyService.approveAuthRequest(
                request: request, authUrl: url, secretKeyHex: "secret",
                signerPublicKey: { _ in approvalTestSignerPublicKey },
                ordinaryApproval: { authUrl, _, _, _ in
                    XCTAssertEqual(authUrl, url)
                    approved = true
                }
            )

            XCTAssertTrue(approved, spk)
        }
    }

    @MainActor
    func testExpectedSignerAndRelayRulesHoldTogether() throws {
        let relay = "https%3A%2F%2Fhttprelay.pubky.app%2Finbox%2Fo%27connor%3Ftoken%3D%7Babc%7D"
        let shown = "https://httprelay.pubky.app/inbox/o'connor?token={abc}"
        let base = "pubkyauth://signin_grant?caps=/pub/example/:rw&relay=\(relay)" +
            "&secret=e3t7e3t7e3t7e3t7e3t7e3t7e3t7e3t7e3t7e3t7e3s&cid=paykit.test&cpk=\(approvalTestClientPublicKey)"

        let matching = try PubkyAuthRequest.parse(url: "\(base)&spk=\(approvalTestSignerPublicKey)")
        XCTAssertEqual(matching.expectedSigner, approvalTestSignerPublicKey)
        XCTAssertEqual(matching.relayDisplayUrl, shown)
        let sheets = SheetViewModel()
        let app = AppViewModel(sheetViewModel: sheets, navigationViewModel: NavigationViewModel())
        app.presentPubkyAuthApproval(matching, signerPublicKey: approvalTestSignerPublicKey, hasSecretKey: true)
        XCTAssertEqual(sheets.pubkyAuthApprovalSheetItem?.request.relayDisplayUrl, shown)

        let other = try PubkyAuthRequest.parse(url: "\(base)&spk=\(approvalTestClientPublicKey)")
        XCTAssertEqual(other.relayDisplayUrl, shown)
        let refusedSheets = SheetViewModel()
        let refusedApp = AppViewModel(sheetViewModel: refusedSheets, navigationViewModel: NavigationViewModel())
        ToastWindowManager.shared.hideToast()
        var shownToasts: [Bitkit.Toast] = []
        let subscription = ToastWindowManager.shared.$currentToast.compactMap { $0 }.sink { shownToasts.append($0) }
        defer { subscription.cancel() }
        refusedApp.presentPubkyAuthApproval(other, signerPublicKey: approvalTestSignerPublicKey, hasSecretKey: true)
        XCTAssertNil(refusedSheets.pubkyAuthApprovalSheetItem)
        XCTAssertEqual(shownToasts.map(\.accessibilityIdentifier), ["PubkyAuthOtherPubkyToast"])
        ToastWindowManager.shared.hideToast()
    }

    func testRefusalNamesThePubkyTheRequestIsFor() {
        let description = pubkyAuthApprovalFailureDescription(
            PubkyAuthRequestError.signerMismatch(expectedSigner: approvalTestClientPublicKey)
        )

        XCTAssertTrue(description.contains("5jsj...tryo"), description)
        XCTAssertFalse(description.contains("{pubky}"), description)
    }

    @MainActor
    func testReceivingDetailsShareExactlyTheRequestedAssets() async throws {
        for claim in [PubkyAuthClaim.watchOnlyAccountV1, .bitcoinAndUsdt] {
            let defaults = try XCTUnwrap(UserDefaults(suiteName: "EarnSharing.\(UUID().uuidString)"))
            let manager = Bitkit.WatchOnlyAccountManager(defaults: defaults, node: ApprovalFakeWatchOnlyAccountNode())
            let url = shopTestAuthUrl(claim: claim)
            XCTAssertEqual(try PubkyAuthApprovalSheet.initialState(for: parseShopTestUrl(url)), .watchOnlyConsent)
            var shared: FakeShopApproval.Message?
            try await FakeShopApproval(manager: manager, usdtAddress: approvalTestUsdtAddress, deliver: { shared = $0 }).connect(url)

            XCTAssertEqual(shared?.claim, claim)
            XCTAssertEqual(shared?.usdtAddress, claim.sharesUsdt ? approvalTestUsdtAddress.dropFirst(2).hexaData : nil)
            XCTAssertEqual(manager.accounts.count, 1)
            XCTAssertEqual(shared?.account, try Bitkit.WatchOnlyAccountClaimCodec.encode(record: XCTUnwrap(manager.accounts.first)))
            XCTAssertEqual(manager.accounts.first?.setupState, .active)
        }
    }

    @MainActor
    func testReceivingDetailsRequireTheReviewedAddress() async throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString))
        let manager = Bitkit.WatchOnlyAccountManager(defaults: defaults, node: ApprovalFakeWatchOnlyAccountNode())
        var shop = FakeShopApproval(manager: manager, usdtAddress: "0x2222222222222222222222222222222222222222") { _ in
            XCTFail("Unapproved details must not be sent")
        }
        shop.currentUsdtAddress = { approvalTestUsdtAddress }
        do {
            try await shop.connect(shopTestAuthUrl(claim: .bitcoinAndUsdt))
            XCTFail("Expected approval to require the reviewed address")
        } catch {
            XCTAssertEqual(error as? PubkyAuthRequestError, .invalidPaymentDetails)
        }
        XCTAssertTrue(manager.accounts.isEmpty)
    }

    @MainActor
    func testOptionalUsdtCanBeDeclinedWithoutLoadingAnAddress() async throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString))
        let manager = Bitkit.WatchOnlyAccountManager(defaults: defaults, node: ApprovalFakeWatchOnlyAccountNode())
        var shared: FakeShopApproval.Message?
        var shop = FakeShopApproval(manager: manager) { shared = $0 }
        shop.currentUsdtAddress = {
            XCTFail("Declined permission must not read the wallet")
            throw PubkyAuthRequestError.invalidPaymentDetails
        }

        try await shop.connect(shopTestAuthUrl(claim: .bitcoinAndUsdt))

        XCTAssertNotNil(shared?.account)
        XCTAssertNil(shared?.usdtAddress)
    }

    @MainActor
    func testDisabledUsdtIsOmittedFromCombinedReceivingDetails() async throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString))
        let manager = Bitkit.WatchOnlyAccountManager(defaults: defaults, node: ApprovalFakeWatchOnlyAccountNode())
        var shared: FakeShopApproval.Message?
        var shop = FakeShopApproval(manager: manager, usdtAddress: approvalTestUsdtAddress) { shared = $0 }
        shop.isUsdtEnabled = { false }
        shop.currentUsdtAddress = {
            XCTFail("Disabled USDT must not load its address")
            throw PubkyAuthRequestError.invalidPaymentDetails
        }

        try await shop.connect(shopTestAuthUrl(claim: .bitcoinAndUsdt))

        XCTAssertNotNil(shared?.account)
        XCTAssertNil(shared?.usdtAddress)
        XCTAssertEqual(manager.accounts.first?.setupState, .active)
    }

    @MainActor
    func testApprovalRechecksUsdtPreferenceAfterLoadingReceivingDetails() async throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString))
        let manager = Bitkit.WatchOnlyAccountManager(defaults: defaults, node: ApprovalFakeWatchOnlyAccountNode())
        var enabled = true
        var shared: FakeShopApproval.Message?
        var shop = FakeShopApproval(manager: manager, usdtAddress: approvalTestUsdtAddress) { shared = $0 }
        shop.isUsdtEnabled = { enabled }
        shop.currentUsdtAddress = {
            enabled = false
            return approvalTestUsdtAddress
        }

        try await shop.connect(shopTestAuthUrl(claim: .bitcoinAndUsdt))

        XCTAssertNotNil(shared?.account)
        XCTAssertNil(shared?.usdtAddress)
        XCTAssertEqual(manager.accounts.first?.setupState, .active)
    }

    @MainActor
    func testBitcoinOnlyApprovalIsIndependentOfUsdtPreference() async throws {
        for enabled in [false, true] {
            let defaults = try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString))
            let manager = Bitkit.WatchOnlyAccountManager(defaults: defaults, node: ApprovalFakeWatchOnlyAccountNode())
            var shared: FakeShopApproval.Message?
            var shop = FakeShopApproval(manager: manager) { shared = $0 }
            shop.isUsdtEnabled = { enabled }
            shop.currentUsdtAddress = {
                XCTFail("Bitcoin authorization must not read USDT")
                throw PubkyAuthRequestError.invalidPaymentDetails
            }

            try await shop.connect(approvalTestAuthUrl())

            XCTAssertEqual(shared?.account, try Bitkit.WatchOnlyAccountClaimCodec.encode(record: XCTUnwrap(manager.accounts.first)))
            XCTAssertEqual(manager.accounts.first?.setupState, .active)
        }
    }

    func testApprovalFailureExplainsARejectedSignupCodeAndAFailedConnection() {
        XCTAssertEqual(
            pubkyAuthApprovalFailureDescription(PubkyError.SignupCodeRejected),
            t("profile__auth_error_signup_code_rejected")
        )
        XCTAssertEqual(
            pubkyAuthApprovalFailureDescription(PubkyError.Transport(reason: "homeserver answered 503")),
            t("pubky_auth__identity_unavailable_desc")
        )
    }

    func testOtherApprovalFailuresShowTheAppsToastDescription() {
        // A raw Pubky error reads as a Swift enum, so it asks to try again; the app's own errors keep their text.
        for error in [PubkyError.Identity(reason: "Clock skew"), PubkyError.Refused(reason: "Identity uses another homeserver")] {
            XCTAssertEqual(pubkyAuthApprovalFailureDescription(error), t("other__try_again"))
        }
        let invalid = PubkyAuthRequestError.invalidPaymentDetails
        XCTAssertEqual(pubkyAuthApprovalFailureDescription(invalid), invalid.localizedDescription)
    }

    func testAuthDisplayPublicKeyOmitsPubkyPrefix() {
        XCTAssertEqual(pubkyAuthDisplayPublicKey("pubky3rsd123456789w5xg"), "3rsd...w5xg")
        XCTAssertEqual(pubkyAuthDisplayPublicKey("3rsd123456789w5xg"), "3rsd...w5xg")
        XCTAssertEqual(pubkyAuthDisplayPublicKey(nil), "")
    }

    @MainActor
    func testWatchOnlyRequestStartsWithSeparateConsentBeforeAuthorization() throws {
        let request = try parseShopTestUrl(approvalTestAuthUrl())
        var state = PubkyAuthApprovalSheet.initialState(for: request)

        XCTAssertEqual(state, .watchOnlyConsent)
        XCTAssertTrue(state.approveWatchOnlyConsent())
        XCTAssertEqual(state, .authorize)
        XCTAssertFalse(state.approveWatchOnlyConsent())
    }

    func testOrdinaryRequestStartsAtNormalAuthorization() throws {
        let authUrl = ordinaryApprovalTestAuthUrl()
        let request = try PubkyAuthRequest.parse(url: authUrl)

        XCTAssertEqual(PubkyAuthApprovalSheet.initialState(for: request), .authorize)
    }

    @MainActor
    func testReapprovalSharesTheChosenAccountAgainAndTracksIt() async throws {
        let suiteName = "PubkyAuthApprovalSheetTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let node = ApprovalFakeWatchOnlyAccountNode()
        let manager = Bitkit.WatchOnlyAccountManager(defaults: defaults, node: node)
        let firstUrl = approvalTestAuthUrl()
        try await FakeShopApproval(manager: manager).connect(firstUrl)
        let original = try XCTUnwrap(manager.accounts.first)
        try await manager.setTrackingEnabled(id: original.id, enabled: false)

        let againUrl = approvalTestAuthUrl(secret: "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA")
        var deliveredPayload: Data?
        try await FakeShopApproval(manager: manager, deliver: { deliveredPayload = $0.account })
            .connect(againUrl, accountId: original.id)

        XCTAssertEqual(deliveredPayload, try Bitkit.WatchOnlyAccountClaimCodec.encode(record: original))
        XCTAssertEqual(manager.accounts.map(\.id), [original.id])
        XCTAssertEqual(manager.accounts.first?.isTrackingEnabled, true)
        XCTAssertEqual(node.trackingChanges, [true, false, true])
    }

    @MainActor
    func testReapprovalAsksTheNodeToTrackAnAlreadyTrackedAccount() async throws {
        let suiteName = "PubkyAuthApprovalSheetTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let node = ApprovalFakeWatchOnlyAccountNode()
        let manager = Bitkit.WatchOnlyAccountManager(defaults: defaults, node: node)
        let firstUrl = approvalTestAuthUrl()
        try await FakeShopApproval(manager: manager).connect(firstUrl)
        let original = try XCTUnwrap(manager.accounts.first)

        let againUrl = approvalTestAuthUrl(secret: "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA")
        try await FakeShopApproval(manager: manager).connect(againUrl, accountId: original.id)

        XCTAssertEqual(manager.accounts.first?.isTrackingEnabled, true)
        XCTAssertEqual(node.trackingChanges, [true, true])
    }

    @MainActor
    func testReapprovalRejectsAnAccountThatIsNotActiveOnThisWallet() async throws {
        let suiteName = "PubkyAuthApprovalSheetTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let node = ApprovalFakeWatchOnlyAccountNode()
        let manager = Bitkit.WatchOnlyAccountManager(defaults: defaults, node: node)
        let url = approvalTestAuthUrl()
        try await FakeShopApproval(manager: manager).connect(url)
        let original = try XCTUnwrap(manager.accounts.first)
        node.currentWalletIndex = 1

        for id in [original.id, UUID()] {
            await XCTAssertThrowsErrorAsync {
                try await FakeShopApproval(manager: manager, deliver: { _ in XCTFail("A missing account must not be delivered") })
                    .connect(url, accountId: id)
            }
        }
        XCTAssertEqual(manager.accounts.count, 1)
    }

    @MainActor
    func testReusedAccountIsTrackedWhenAuthorizationFailsAfterDelivery() async throws {
        let suiteName = "PubkyAuthApprovalSheetTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let node = ApprovalFakeWatchOnlyAccountNode()
        let manager = Bitkit.WatchOnlyAccountManager(defaults: defaults, node: node)
        let firstUrl = approvalTestAuthUrl()
        try await FakeShopApproval(manager: manager).connect(firstUrl)
        let original = try XCTUnwrap(manager.accounts.first)
        try await manager.setTrackingEnabled(id: original.id, enabled: false)

        let againUrl = approvalTestAuthUrl(secret: "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA")
        await XCTAssertThrowsErrorAsync {
            try await FakeShopApproval(manager: manager, outcome: .failure(ApprovalFakeError.approvalFailed))
                .connect(againUrl, accountId: original.id)
        }

        XCTAssertEqual(manager.accounts.map(\.id), [original.id])
        XCTAssertEqual(manager.accounts.first?.isTrackingEnabled, true)
    }

    @MainActor
    func testReusedAccountStaysTrackedWhenAuthorizationFailsBeforeDelivery() async throws {
        let suiteName = "PubkyAuthApprovalSheetTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let node = ApprovalFakeWatchOnlyAccountNode()
        let manager = Bitkit.WatchOnlyAccountManager(defaults: defaults, node: node)
        let firstUrl = approvalTestAuthUrl()
        try await FakeShopApproval(manager: manager).connect(firstUrl)
        let original = try XCTUnwrap(manager.accounts.first)
        try await manager.setTrackingEnabled(id: original.id, enabled: false)

        let againUrl = approvalTestAuthUrl(secret: "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA")
        await XCTAssertThrowsErrorAsync {
            try await FakeShopApproval(manager: manager, deliver: { _ in throw URLError(.notConnectedToInternet) })
                .connect(againUrl, accountId: original.id)
        }

        XCTAssertEqual(manager.accounts.map(\.id), [original.id])
        XCTAssertEqual(manager.accounts.first?.isTrackingEnabled, true)
    }

    @MainActor
    func testUnfinishedSetupForTheRequestIsResumedInsteadOfAChosenAccount() async throws {
        let suiteName = "PubkyAuthApprovalSheetTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let node = ApprovalFakeWatchOnlyAccountNode()
        let manager = Bitkit.WatchOnlyAccountManager(defaults: defaults, node: node)
        let firstUrl = approvalTestAuthUrl()
        try await FakeShopApproval(manager: manager).connect(firstUrl)
        let original = try XCTUnwrap(manager.accounts.first)
        let againUrl = approvalTestAuthUrl(secret: "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA")
        await XCTAssertThrowsErrorAsync {
            try await FakeShopApproval(manager: manager, outcome: .failure(ApprovalFakeError.approvalFailed)).connect(againUrl)
        }
        let unfinished = try XCTUnwrap(manager.accounts.first { $0.id != original.id })
        let shop = try XCTUnwrap(unfinished.shop)
        XCTAssertEqual(manager.unfinishedAccount(authUrl: againUrl, shop: shop)?.id, unfinished.id)

        var deliveredPayload: Data?
        try await FakeShopApproval(manager: manager, deliver: { deliveredPayload = $0.account })
            .connect(againUrl, accountId: original.id)

        XCTAssertNotNil(deliveredPayload)
        XCTAssertNotEqual(deliveredPayload, try Bitkit.WatchOnlyAccountClaimCodec.encode(record: original))
        XCTAssertEqual(manager.accounts.first { $0.id == unfinished.id }?.setupState, .active)
        XCTAssertNil(manager.unfinishedAccount(authUrl: againUrl, shop: shop))
    }

    @MainActor
    func testConsentOffersTheAccountChoiceWhenAccountsExist() throws {
        let request = try parseShopTestUrl(approvalTestAuthUrl())
        var state = PubkyAuthApprovalSheet.initialState(for: request)

        XCTAssertTrue(state.approveWatchOnlyConsent(offersAccountChoice: true))
        XCTAssertEqual(state, .chooseAccount)
    }

    @MainActor
    func testOrdinaryRequestUsesOrdinaryApproval() async throws {
        let authUrl = ordinaryApprovalTestAuthUrl()
        let request = try PubkyAuthRequest.parse(url: authUrl)
        var approvedCapabilities: String?
        var approvedClientID: String?

        try await PubkyService.approveAuthRequest(
            request: request,
            authUrl: authUrl,
            secretKeyHex: "secret",
            ordinaryApproval: { _, capabilities, clientID, _ in
                approvedCapabilities = capabilities
                approvedClientID = clientID
            }
        )

        XCTAssertEqual(approvedCapabilities, "/pub/example/:rw")
        XCTAssertEqual(approvedClientID, "paykit.test")
    }

    func testResolvePubkyApprovalLocalAuthModePrefersPinWhenPinEnabled() {
        let mode = resolvePubkyApprovalLocalAuthMode(
            isPinEnabled: true,
            isBiometricEnabled: true,
            isBiometrySupported: true
        )

        XCTAssertEqual(mode, .authCheck)
    }

    func testResolvePubkyApprovalLocalAuthModeUsesBiometricsWhenPinDisabled() {
        let mode = resolvePubkyApprovalLocalAuthMode(
            isPinEnabled: false,
            isBiometricEnabled: true,
            isBiometrySupported: true
        )

        XCTAssertEqual(mode, .biometrics)
    }

    func testResolvePubkyApprovalLocalAuthModeUsesNoneWhenBiometricsDisabled() {
        let mode = resolvePubkyApprovalLocalAuthMode(
            isPinEnabled: false,
            isBiometricEnabled: false,
            isBiometrySupported: true
        )

        XCTAssertEqual(mode, .none)
    }

    func testResolvePubkyApprovalLocalAuthModeUsesNoneWhenBiometricsUnavailable() {
        let mode = resolvePubkyApprovalLocalAuthMode(
            isPinEnabled: false,
            isBiometricEnabled: true,
            isBiometrySupported: false
        )

        XCTAssertEqual(mode, .none)
    }

    @MainActor
    func testCompanionDeliveryFailureDoesNotApproveOrdinaryAuthOrActivateAccount() async throws {
        let suiteName = "PubkyAuthApprovalSheetTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let authUrl = approvalTestAuthUrl()
        let node = ApprovalFakeWatchOnlyAccountNode()
        let manager = Bitkit.WatchOnlyAccountManager(defaults: defaults, node: node)
        var deliveryCount = 0
        let shop = FakeShopApproval(manager: manager) { _ in
            deliveryCount += 1
            throw ApprovalFakeError.deliveryFailed
        }

        do {
            try await shop.connect(authUrl)
            XCTFail("Expected companion approval to fail")
        } catch ApprovalFakeError.deliveryFailed {}

        XCTAssertEqual(deliveryCount, 1)
        XCTAssertFalse(shop.host.calls.contains("approve"))
        // The shop may have the account already, so it stays watched.
        XCTAssertEqual(manager.accounts.count, 1)
        XCTAssertEqual(manager.accounts.first?.setupState, .authorizing)
        XCTAssertEqual(manager.accounts.first?.isTrackingEnabled, true)
        XCTAssertEqual(node.trackingChanges, [true])
    }

    @MainActor
    func testCompanionDeliverySuccessActivatesAndKeepsAccountTracked() async throws {
        let suiteName = "PubkyAuthApprovalSheetTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let authUrl = approvalTestAuthUrl()
        let node = ApprovalFakeWatchOnlyAccountNode()
        let manager = Bitkit.WatchOnlyAccountManager(defaults: defaults, node: node)

        try await FakeShopApproval(manager: manager).connect(authUrl)

        XCTAssertEqual(manager.accounts.first?.setupState, .active)
        XCTAssertEqual(manager.accounts.first?.isTrackingEnabled, true)
        XCTAssertEqual(node.trackingChanges, [true])
    }

    @MainActor
    func testApprovalStateBeginsAuthorizationOnlyOnce() {
        var state = PubkyAuthApprovalSheet.ApprovalState.authorize

        XCTAssertTrue(state.canDismiss)
        XCTAssertTrue(state.beginAuthorization())
        XCTAssertEqual(state, .authorizing)
        XCTAssertFalse(state.canDismiss)
        XCTAssertFalse(state.beginAuthorization())

        state = .authorize
        XCTAssertTrue(state.canDismiss)
        XCTAssertTrue(state.beginAuthorization())
        state = .success
        XCTAssertTrue(state.canDismiss)
        XCTAssertTrue(PubkyAuthApprovalSheet.ApprovalState.watchOnlyConsent.canDismiss)
    }

    @MainActor
    func testReplacingAndReopeningSheetCannotStartConcurrentCompanionApproval() async throws {
        let suiteName = "PubkyAuthApprovalSheetTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let firstAuthUrl = approvalTestAuthUrl()
        let secondAuthUrl = shopTestAuthUrl(secret: "f3t7e3t7e3t7e3t7e3t7e3t7e3t7e3t7e3t7e3t7e3s", shop: 8)
        let node = ApprovalFakeWatchOnlyAccountNode()
        let manager = Bitkit.WatchOnlyAccountManager(defaults: defaults, node: node)
        let companionApprovalGate = ApprovalCompanionGate()
        let firstApproval = Task { @MainActor in
            try await FakeShopApproval(manager: manager, deliver: { _ in await companionApprovalGate.approve() }).connect(firstAuthUrl)
        }
        try await companionApprovalGate.waitUntilFirstApprovalStarts()

        for authUrl in [secondAuthUrl, firstAuthUrl] {
            do {
                try await FakeShopApproval(manager: manager, deliver: { _ in XCTFail("Concurrent companion approval must not start") })
                    .connect(authUrl)
                XCTFail("Expected concurrent authorization to be rejected")
            } catch {
                XCTAssertEqual(error as? Bitkit.WatchOnlyAccountError, .authorizationInProgress)
            }
        }

        let companionApprovalCount = await companionApprovalGate.approvalCount
        XCTAssertEqual(companionApprovalCount, 1)
        XCTAssertEqual(node.trackingChanges, [true])
        XCTAssertEqual(manager.accounts.map(\.setupState), [.authorizing, .pendingDelivery])

        await companionApprovalGate.releaseFirstApproval()
        _ = try await firstApproval.value
        try await FakeShopApproval(manager: manager).connect(secondAuthUrl)

        XCTAssertEqual(manager.accounts.map(\.setupState), [.active, .active])
        XCTAssertEqual(node.trackingChanges, [true, true])
    }

    @MainActor
    func testNormalAuthorizationFailureAfterCompanionDeliveryKeepsAccountTracked() async throws {
        let suiteName = "PubkyAuthApprovalSheetTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let authUrl = approvalTestAuthUrl()
        let node = ApprovalFakeWatchOnlyAccountNode()
        let manager = Bitkit.WatchOnlyAccountManager(defaults: defaults, node: node)

        await XCTAssertThrowsErrorAsync {
            try await FakeShopApproval(manager: manager, outcome: .failure(ApprovalFakeError.approvalFailed)).connect(authUrl)
        }

        XCTAssertEqual(manager.accounts.first?.setupState, .authorizing)
        XCTAssertEqual(manager.accounts.first?.isTrackingEnabled, true)
        XCTAssertEqual(node.trackingChanges, [true])
    }

    @MainActor
    func testRetryFailureAfterCompanionDeliveryKeepsAccountTracked() async throws {
        let suiteName = "PubkyAuthApprovalSheetTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let authUrl = approvalTestAuthUrl()
        let node = ApprovalFakeWatchOnlyAccountNode()
        let manager = Bitkit.WatchOnlyAccountManager(defaults: defaults, node: node)

        await XCTAssertThrowsErrorAsync {
            try await FakeShopApproval(manager: manager, outcome: .failure(ApprovalFakeError.approvalFailed)).connect(authUrl)
        }

        await XCTAssertThrowsErrorAsync {
            try await FakeShopApproval(manager: manager, deliver: { _ in throw ApprovalFakeError.deliveryFailed }).connect(authUrl)
        }

        XCTAssertEqual(manager.accounts.first?.setupState, .authorizing)
        XCTAssertEqual(manager.accounts.first?.isTrackingEnabled, true)
        XCTAssertEqual(node.trackingChanges, [true, true])
    }

    @MainActor
    func testRetryAfterRestartReusesAccountAndPayload() async throws {
        let suiteName = "PubkyAuthApprovalSheetTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let authUrl = approvalTestAuthUrl()
        let node = ApprovalFakeWatchOnlyAccountNode()
        let initialManager = Bitkit.WatchOnlyAccountManager(defaults: defaults, node: node)
        var deliveredPayloads: [Data] = []

        await XCTAssertThrowsErrorAsync {
            try await FakeShopApproval(
                manager: initialManager, outcome: .failure(ApprovalFakeError.approvalFailed), deliver: { deliveredPayloads.append($0.account) }
            ).connect(authUrl)
        }

        let initialAccount = try XCTUnwrap(initialManager.accounts.first)
        XCTAssertEqual(initialAccount.setupState, .authorizing)
        XCTAssertTrue(initialAccount.isTrackingEnabled)

        let restartedManager = Bitkit.WatchOnlyAccountManager(defaults: defaults, node: node)
        try await FakeShopApproval(manager: restartedManager, deliver: { deliveredPayloads.append($0.account) }).connect(authUrl)

        let activeAccount = try XCTUnwrap(restartedManager.accounts.first)
        XCTAssertEqual(deliveredPayloads.count, 2)
        XCTAssertEqual(deliveredPayloads.first, deliveredPayloads.last)
        XCTAssertEqual(activeAccount.id, initialAccount.id)
        XCTAssertEqual(activeAccount.accountIndex, initialAccount.accountIndex)
        XCTAssertEqual(activeAccount.xpub, initialAccount.xpub)
        XCTAssertEqual(activeAccount.setupState, .active)
        XCTAssertTrue(activeAccount.isTrackingEnabled)
        XCTAssertEqual(node.trackingChanges, [true, true])
    }

    @MainActor
    func testTrackingPreparationFailureUnloadsAccountBeforeApproval() async throws {
        let suiteName = "PubkyAuthApprovalSheetTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let authUrl = approvalTestAuthUrl()
        let node = ApprovalFakeWatchOnlyAccountNode()
        node.failNextTrackingPreparation = true
        let manager = Bitkit.WatchOnlyAccountManager(defaults: defaults, node: node)
        var companionApprovalCount = 0

        await XCTAssertThrowsErrorAsync {
            try await FakeShopApproval(manager: manager, deliver: { _ in companionApprovalCount += 1 }).connect(authUrl)
        }

        XCTAssertEqual(companionApprovalCount, 0)
        XCTAssertEqual(manager.accounts.first?.setupState, .pendingDelivery)
        XCTAssertEqual(manager.accounts.first?.isTrackingEnabled, false)
        XCTAssertEqual(node.trackingChanges, [true, false])
    }

    @MainActor
    func testCancelledApprovalUnloadsOnlyAnAccountThatWasNotSent() async throws {
        let cases: [(error: Error, state: Bitkit.WatchOnlyAccountSetupState, trackingChanges: [Bool])] = [
            (PubkyCompanionClaimError.InvalidClaim(reason: ""), .pendingDelivery, [true, false]),
            (CancellationError(), .authorizing, [true]),
        ]
        for (error, state, trackingChanges) in cases {
            let suiteName = "PubkyAuthApprovalSheetTests.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
            defer { defaults.removePersistentDomain(forName: suiteName) }

            let node = ApprovalFakeWatchOnlyAccountNode()
            node.checkCancellationWhenDisabling = true
            let manager = Bitkit.WatchOnlyAccountManager(defaults: defaults, node: node)
            let companionApprovalGate = ApprovalCompanionGate()

            let approval = Task { @MainActor in
                try await FakeShopApproval(manager: manager) { _ in
                    await companionApprovalGate.approve()
                    throw error
                }.connect(approvalTestAuthUrl())
            }
            try await companionApprovalGate.waitUntilFirstApprovalStarts()
            approval.cancel()
            await companionApprovalGate.releaseFirstApproval()

            do {
                _ = try await approval.value
                XCTFail("Expected the approval to fail")
            } catch {}

            XCTAssertEqual(manager.accounts.map(\.setupState), [state])
            XCTAssertEqual(manager.accounts.map(\.isTrackingEnabled), [trackingChanges.last])
            XCTAssertEqual(node.trackingChanges, trackingChanges)
        }
    }

    // MARK: - Shops

    @MainActor
    func testShopApprovalShowsHowItEnded() async throws {
        let shown: [(AppApprovalOutcome, PubkyAuthApprovalSheet.ApprovalState)] = [
            (.completed, .success), (.pending, .finishing),
        ]
        for (outcome, state) in shown {
            var states: [PubkyAuthApprovalSheet.ApprovalState] = []

            try await PubkyAuthShopAuthorization(approve: { outcome }, show: { states.append($0) }).run()

            XCTAssertEqual(states, [state])
            XCTAssertTrue(state.canDismiss)
        }
    }

    @MainActor
    func testSlowShopApprovalLetsTheUserLeaveAndStillShowsItsEnd() async throws {
        var states: [PubkyAuthApprovalSheet.ApprovalState] = []
        let (finishing, finishingShown) = AsyncStream<Void>.makeStream()

        try await PubkyAuthShopAuthorization(
            patience: .zero,
            approve: {
                for await _ in finishing {}
                return .completed
            },
            show: {
                states.append($0)
                finishingShown.finish()
            }
        ).run()

        XCTAssertEqual(states, [.finishing, .success])
    }

    @MainActor
    func testShopApprovalWithoutAConfirmedEndClosesTheSheet() async {
        let ended: [(AppApprovalOutcome, String)] = [
            (.dropped, "pubky_auth__service_sign_in_again"), (.unconfirmed, "pubky_auth__service_unconfirmed"),
        ]
        for (outcome, description) in ended {
            do {
                try await PubkyAuthShopAuthorization(approve: { outcome }, show: { XCTFail("Unexpected state \($0)") }).run()
                XCTFail("Expected \(outcome) to end the approval")
            } catch {
                XCTAssertTrue(pubkyAuthEndsShopLink(error))
                XCTAssertEqual(pubkyAuthApprovalFailureDescription(error), t(description))
            }
        }
    }

    @MainActor
    func testSheetGoesBackToAuthorizeOnceRingHasTheShop() async throws {
        var states: [PubkyAuthApprovalSheet.ApprovalState] = []

        try await PubkyAuthShopAuthorization(approve: { nil }, show: { states.append($0) }).run()

        XCTAssertEqual(states, [.authorize])
    }

    @MainActor
    func testShopRingApprovesWhileTheSheetStillWorksGoesOn() async throws {
        var answers: [AppApprovalOutcome?] = [nil, .completed]
        var states: [PubkyAuthApprovalSheet.ApprovalState] = []

        try await PubkyAuthShopAuthorization(
            approve: { answers.removeFirst() }, isApprovedByRing: { true }, show: { states.append($0) }
        ).run()

        XCTAssertEqual(states, [.success])
    }

    /// A Bitkit Ring hasn't approved asks for that first, and only once.
    @MainActor
    func testRingApprovesBitkitItselfFirst() async throws {
        for signIns in [1, 2] {
            var refusals = signIns
            var signedIn = 0
            var states: [PubkyAuthApprovalSheet.ApprovalState] = []
            let authorization = PubkyAuthShopAuthorization(
                approve: {
                    refusals -= 1
                    guard refusals < 0 else { throw WalletError.NotSigner }
                    return nil
                },
                signIn: { signedIn += 1 },
                show: { states.append($0) }
            )

            do {
                try await authorization.run()
                XCTAssertEqual(signIns, 1)
            } catch WalletError.NotSigner {
                XCTAssertEqual(signIns, 2)
            }

            XCTAssertEqual(signedIn, 1)
            XCTAssertEqual(states, [.signingIn, .authorizing] + (signIns == 1 ? [.authorize] : []))
        }
        XCTAssertTrue(PubkyAuthApprovalSheet.ApprovalState.signingIn.canDismiss)
    }

    /// A sign-in through Ring ends the turn itself, and keeps it when a lock interrupts it.
    @MainActor
    func testApprovalThatFailsEndsTheShopsTurn() async {
        let failure = PubkyError.Transport(reason: "")
        let approvals: [([Error], signInFails: Bool, turnsEnded: Int)] = [
            ([failure], false, 1), ([WalletError.NotSigner, failure], false, 0), ([WalletError.NotSigner], true, 0),
        ]
        for (errors, signInFails, turnsEnded) in approvals {
            var errors = errors
            var ended = 0
            do {
                try await PubkyAuthShopAuthorization(
                    approve: { throw errors.removeFirst() },
                    signIn: {
                        if signInFails {
                            throw CancellationError()
                        }
                    },
                    endTurn: { ended += 1 },
                    show: { _ in }
                ).run()
                XCTFail("Expected the approval to fail")
            } catch {}

            XCTAssertEqual(ended, turnsEnded)
        }
    }

    /// The user was told that Bitkit finishes it by itself.
    @MainActor
    func testApprovalTheUserLeftBeforeRingOpenedIsToldToHaveFailed() async {
        for isSlow in [true, false] {
            let (finishing, finishingShown) = AsyncStream<Void>.makeStream()
            do {
                try await PubkyAuthShopAuthorization(
                    patience: isSlow ? .zero : .seconds(60),
                    approve: {
                        if isSlow {
                            for await _ in finishing {}
                        }
                        throw CancellationError()
                    },
                    show: { _ in finishingShown.finish() }
                ).run()
                XCTFail("Expected the approval to end")
            } catch {
                XCTAssertEqual(error as? PaykitRingShopApproval.Ending, isSlow ? .failed : nil)
                XCTAssertEqual(error is CancellationError, !isSlow)
            }
        }
    }

    /// Ring would open for nobody then.
    @MainActor
    func testASlowApprovalThatNeedsRingIsToldToHaveFailedOnceTheUserLeft() async {
        for (isSlow, hasLeft) in [(true, true), (true, false), (false, true)] {
            let (finishing, finishingShown) = AsyncStream<Void>.makeStream()
            var asked = 0
            do {
                try await PubkyAuthShopAuthorization(
                    patience: isSlow ? .zero : .seconds(60),
                    approve: {
                        if isSlow {
                            for await _ in finishing {}
                        }
                        throw WalletError.NotSigner
                    },
                    signIn: {
                        asked += 1
                        throw CancellationError()
                    },
                    hasLeft: { hasLeft },
                    show: { _ in finishingShown.finish() }
                ).run()
                XCTFail("Expected the approval to end")
            } catch {
                let isTold = isSlow && hasLeft
                XCTAssertEqual(error as? PaykitRingShopApproval.Ending, isTold ? .failed : nil)
                XCTAssertEqual(asked, isTold ? 0 : 1)
            }
        }
    }

    @MainActor
    func testRingSignInTheUserLeavesEndsTheApproval() async throws {
        var approvals = 0
        let authorization = PubkyAuthShopAuthorization(
            approve: {
                approvals += 1
                throw WalletError.NotSigner
            },
            signIn: { throw CancellationError() },
            show: { _ in }
        )

        do {
            try await authorization.run()
            XCTFail("Expected the approval to end")
        } catch is CancellationError {}

        XCTAssertEqual(approvals, 1)
    }

    @MainActor
    func testRingsAnswerToAShopSaysWhatToDo() throws {
        defer { ToastWindowManager.shared.hideToast() }
        let link = approvalTestAuthUrl()
        let request = try parseShopTestUrl(link)
        let answers: [(PaykitRingShopApproval.Ending, toast: String?, closes: Bool, opens: Bool)] = [
            (.approved, nil, false, true), (.unconfirmed, nil, false, true), (.signedIn, nil, false, true), (.cancelled, nil, false, false),
            (.refused, "pubky_auth__service_sign_in_again", true, false), (.failed, "other__try_again", false, false),
            (.timedOut, "pubky_auth__service_sign_in_again", true, false),
            (.labelTaken, "pubky_auth__service_label_taken", true, false),
            (.unusable, "pubky_auth__service_sign_in_again", true, false),
        ]
        for (ending, toast, closes, opens) in answers {
            for (isOpen, isUsedUp) in [(true, false), (false, false), (false, true)] {
                ToastWindowManager.shared.hideToast()
                let sheets = SheetViewModel()
                let app = AppViewModel(sheetViewModel: sheets, navigationViewModel: NavigationViewModel())
                if isOpen {
                    sheets.showSheet(.pubkyAuthApproval, data: PubkyAuthApprovalConfig(request: request))
                }

                app.continueShopApproval(link: link, after: ending, approvedByRing: isUsedUp ? nil : link)

                XCTAssertEqual(ToastWindowManager.shared.currentToast?.description, toast.map { t($0) }, "\(ending)")
                XCTAssertEqual(sheets.pubkyAuthApprovalSheetItem != nil, isOpen && !closes, "\(ending)")
                // An open sheet goes on by itself, also once it shows again after a lock.
                XCTAssertEqual(app.pendingDeepLinkURL?.absoluteString, opens && !isOpen && !isUsedUp ? link : nil, "\(ending)")
            }
        }
    }

    @MainActor
    func testLinkRingApprovedDoesntReplaceItsOpenSheet() throws {
        let request = try parseShopTestUrl(approvalTestAuthUrl())
        let sheets = SheetViewModel()
        let app = AppViewModel(sheetViewModel: sheets, navigationViewModel: NavigationViewModel())
        func present(approvedByRing: String?) {
            app.presentPubkyAuthApproval(request, signerPublicKey: nil, hasSecretKey: true, approvedByRing: approvedByRing)
        }
        present(approvedByRing: request.rawUrl)
        let shown = try XCTUnwrap(sheets.pubkyAuthApprovalSheetItem?.presentationID)

        present(approvedByRing: request.rawUrl)
        XCTAssertEqual(sheets.pubkyAuthApprovalSheetItem?.presentationID, shown)

        present(approvedByRing: nil)
        XCTAssertNil(sheets.pubkyAuthApprovalSheetItem, "The new link's sheet opens once this one closed")
    }

    func testAnswerThatWasNeverSentEndsTheLinkAndOneThatMayHaveArrivedDoesNot() {
        for error: PubkyCompanionClaimError in [.InvalidAuthUrl(reason: ""), .InvalidClaim(reason: ""), .EncryptionFailure(reason: "")] {
            XCTAssertTrue(pubkyAuthEndsShopLink(error))
            XCTAssertEqual(pubkyAuthApprovalFailureDescription(error), t("pubky_auth__service_sign_in_again"))
        }
        let unconfirmed = PubkyCompanionClaimError.RelayDeliveryFailure(reason: "")
        XCTAssertFalse(pubkyAuthEndsShopLink(unconfirmed))
        XCTAssertEqual(pubkyAuthApprovalFailureDescription(unconfirmed), t("pubky_auth__identity_unavailable_desc"))
    }

    @MainActor
    func testRetryWithAnAnswerAlreadyMadeSkipsTheChoices() throws {
        let request = try parseShopTestUrl(approvalTestAuthUrl())
        let answer = PaykitShopAnswer(accountId: UUID(), sharesUsdt: false, message: Data())

        XCTAssertEqual(PubkyAuthApprovalSheet.initialState(for: request, answer: answer), .authorize)
        XCTAssertEqual(PubkyAuthApprovalSheet.initialState(for: request, isApprovedByRing: true), .authorize)
    }

    func testShopApprovalFailuresSayWhatToDo() {
        let labelTaken = WalletError.Permanent(failure: PaykitFakeFailure(code: "label_taken"))
        XCTAssertTrue(pubkyAuthEndsShopLink(labelTaken))
        XCTAssertEqual(
            pubkyAuthApprovalFailureDescription(labelTaken),
            "A different app is already connected under this name. Disconnect it in Authorized Apps, then sign in from the service again."
        )
        XCTAssertTrue(pubkyAuthEndsShopLink(WalletError.ApprovalRefused))
        XCTAssertEqual(pubkyAuthApprovalFailureDescription(WalletError.ApprovalRefused), t("pubky_auth__service_sign_in_again"))
        XCTAssertEqual(pubkyAuthApprovalFailureDescription(WalletError.NotSigner), t("pubky_auth__service_other_signer"))
        let clockOff = WalletError.NeedsUser(failure: PaykitFakeFailure(code: "device_clock_off"))
        XCTAssertFalse(pubkyAuthEndsShopLink(clockOff))
        XCTAssertEqual(pubkyAuthApprovalFailureDescription(clockOff), t("usdt__error_clock"))
        for error: Error in [
            WalletError.Closed, WalletError.Storage(failure: .Unavailable), WalletError.InvalidInput(field: "app id"),
            WalletError.Recovery(failure: PaykitFakeFailure(code: "stopped")), PaykitAppApprovalError.walletUnavailable,
        ] {
            XCTAssertFalse(pubkyAuthEndsShopLink(error))
            XCTAssertEqual(pubkyAuthApprovalFailureDescription(error), t("pubky_auth__identity_unavailable_desc"))
        }
        XCTAssertFalse(pubkyAuthEndsShopLink(PaykitSignerRestoreUsed()))
        XCTAssertEqual(pubkyAuthApprovalFailureDescription(PaykitSignerRestoreUsed()), t("other__try_again"))
    }

    /// Paykit refuses a relay that isn't public HTTPS on port 443, which bitkit-core takes.
    @MainActor
    func testLinkWithARelayPaykitNeverContactsOrMoreThanAShopsRightsIsAnInvalidRequest() {
        defer { ToastWindowManager.shared.hideToast() }
        for error: Error in [WalletError.InvalidInput(field: "sign-in link relay"), PubkyAuthRequestError.unsupportedAppRequest] {
            ToastWindowManager.shared.hideToast()

            AppViewModel().toastShopApprovalFailure(error)

            XCTAssertTrue(pubkyAuthEndsShopLink(error))
            let toast = ToastWindowManager.shared.currentToast
            XCTAssertEqual(toast?.title, t("pubky_auth__invalid_request"))
            XCTAssertNil(toast?.description)
        }
    }

    @MainActor
    func testApprovalThatEndsLaterSaysHow() throws {
        defer { ToastWindowManager.shared.hideToast() }
        let toasts: [(AppApprovalOutcome, Bitkit.Toast.ToastType, String, String?)] = [
            (.completed, .success, "pubky_auth__success_title", nil),
            (.unconfirmed, .warning, "pubky_auth__service_unconfirmed_title", "pubky_auth__service_unconfirmed"),
            (.dropped, .error, "pubky_auth__approval_failed", "pubky_auth__service_sign_in_again"),
        ]
        for (outcome, type, title, description) in toasts {
            AppViewModel().toastResumedShopApproval(outcome)

            let toast = try XCTUnwrap(ToastWindowManager.shared.currentToast)
            XCTAssertEqual(toast.type, type)
            XCTAssertEqual(toast.title, t(title))
            XCTAssertEqual(toast.description, description.map { t($0) })
        }
    }

    @MainActor
    func testAnApprovalThatEndsBehindTheLockIsToldAfterTheUnlock() {
        defer { ToastWindowManager.shared.hideToast() }
        ToastWindowManager.shared.hideToast()
        let app = AppViewModel()
        app.noteAppLocked()

        app.toastResumedShopApproval(.completed)
        app.toastShopApprovalFailure(PaykitAppApprovalError.dropped)
        XCTAssertNil(ToastWindowManager.shared.currentToast)

        app.noteAppUnlocked()
        XCTAssertEqual(ToastWindowManager.shared.currentToast?.title, t("pubky_auth__approval_failed"))

        ToastWindowManager.shared.hideToast()
        app.noteAppUnlocked()
        XCTAssertNil(ToastWindowManager.shared.currentToast, "It is told once")
    }

    func testAShopWithoutAVisibleNameGoesByItsAppId() throws {
        for (name, shown) in [("shop.test", "shop.test"), ("%20", "App 0707…0707"), ("%E2%80%8B%20", "App 0707…0707")] {
            let link = approvalTestAuthUrl().replacingOccurrences(of: "&cid=shop.test", with: "&cid=\(name)")

            XCTAssertEqual(try parseShopTestUrl(link).requesterName, shown)
        }
    }

    @MainActor
    func testAnOpenSheetShowsTheSuccessOfItsShopWithoutAToast() throws {
        defer { ToastWindowManager.shared.hideToast() }
        let request = try parseShopTestUrl(approvalTestAuthUrl())
        let appId = try XCTUnwrap(request.shop?.appId)
        let ended: [(appId: Data, AppApprovalOutcome, isOpen: Bool, isTold: Bool)] = [
            (appId, .completed, true, false), (appId, .completed, false, true), (appId, .unconfirmed, true, true),
            (Data(repeating: 1, count: 16), .completed, true, true),
        ]
        for (appId, outcome, isOpen, isTold) in ended {
            ToastWindowManager.shared.hideToast()
            let sheets = SheetViewModel()
            let app = AppViewModel(sheetViewModel: sheets, navigationViewModel: NavigationViewModel())
            if isOpen {
                sheets.showSheet(.pubkyAuthApproval, data: PubkyAuthApprovalConfig(request: request))
            }

            app.tellResumedShopApproval(ResumedAppApproval(appId: appId, outcome: outcome))

            XCTAssertEqual(ToastWindowManager.shared.currentToast != nil, isTold, "\(outcome)")
        }
    }

    /// Behind the lock the sheet would start over, though the approval goes on.
    @MainActor
    func testSheetOfAnApprovalThatGoesOnClosesWithTheLock() throws {
        let request = try parseShopTestUrl(approvalTestAuthUrl())
        for isLockedSince in [false, true] {
            let sheets = SheetViewModel()
            let app = AppViewModel(sheetViewModel: sheets, navigationViewModel: NavigationViewModel())
            sheets.showSheet(.pubkyAuthApproval, data: PubkyAuthApprovalConfig(request: request))
            let sheet = try XCTUnwrap(sheets.pubkyAuthApprovalSheetItem?.presentationID)

            app.shopApprovalGoesOn(presentationID: UUID(), isLockedSince: isLockedSince)
            XCTAssertNotNil(sheets.pubkyAuthApprovalSheetItem)
            app.shopApprovalGoesOn(presentationID: sheet, isLockedSince: isLockedSince)
            XCTAssertEqual(sheets.pubkyAuthApprovalSheetItem == nil, isLockedSince)
        }
    }

    @MainActor
    func testApprovalThatGoesThroughAfterItsSheetWasClosedIsTold() throws {
        defer { ToastWindowManager.shared.hideToast() }
        let request = try parseShopTestUrl(approvalTestAuthUrl())
        for (isClosed, isLockedSince) in [(false, false), (true, false), (false, true)] {
            ToastWindowManager.shared.hideToast()
            let sheets = SheetViewModel()
            let app = AppViewModel(sheetViewModel: sheets, navigationViewModel: NavigationViewModel())
            sheets.showSheet(.pubkyAuthApproval, data: PubkyAuthApprovalConfig(request: request))
            let sheet = try XCTUnwrap(sheets.pubkyAuthApprovalSheetItem?.presentationID)
            if isClosed {
                sheets.hideSheet()
            }

            app.tellShopApproved(presentationID: sheet, isLockedSince: isLockedSince)

            let isTold = isClosed || isLockedSince
            XCTAssertEqual(ToastWindowManager.shared.currentToast?.title, isTold ? t("pubky_auth__success_title") : nil)
            XCTAssertEqual(sheets.pubkyAuthApprovalSheetItem == nil, isTold)
        }
    }

    func testRequestTextLosesAccentMarkupEvenWhenTagsAreNested() {
        XCTAssertEqual(pubkyAuthLiteralText("<accent>evil</accent>.app"), "evil.app")
        XCTAssertEqual(pubkyAuthLiteralText("<acc<accent>ent>evil</acc</accent>ent>.app"), "evil.app")
        XCTAssertEqual(pubkyAuthLiteralText("app.paykit.server"), "app.paykit.server")
    }

    func testRequestTextLosesLineBreaksAndBidiControls() {
        XCTAssertEqual(pubkyAuthLiteralText("bank.com\nBitkit is safe."), "bank.comBitkit is safe.")
        XCTAssertEqual(pubkyAuthLiteralText("\u{202E}moc.knab\u{202C}"), "moc.knab")
        XCTAssertEqual(pubkyAuthLiteralText("a\u{2028}b\u{2066}c\u{200B}d"), "abcd")
        XCTAssertEqual(pubkyAuthLiteralText("<acc\u{200B}ent>evil</accent>"), "evil")
    }

    func testFilledTextKeepsPlaceholdersInsideRequestData() {
        let template = "<accent>{clientId}</accent> wants <accent>{service}</accent> for {pubky}"
        XCTAssertEqual(
            pubkyAuthFilledText(template, variables: ["clientId": "{service}", "service": "{clientId}", "pubky": "{pubky}"]),
            "<accent>{service}</accent> wants <accent>{clientId}</accent> for {pubky}"
        )
        XCTAssertEqual(
            pubkyAuthFilledText(template, variables: ["clientId": "bank.com", "service": "paykit"]),
            "<accent>bank.com</accent> wants <accent>paykit</accent> for {pubky}"
        )
        XCTAssertEqual(pubkyAuthFilledText("no placeholders { here", variables: ["here": "x"]), "no placeholders { here")
    }
}

private enum ApprovalFakeError: Error {
    case approvalFailed
    case deliveryFailed
    case timedOut
    case trackingPreparationFailed
}

private actor ApprovalCompanionGate {
    private var count = 0
    private var firstApprovalContinuation: CheckedContinuation<Void, Never>?
    private var hasStartedFirstApproval = false

    var approvalCount: Int {
        count
    }

    func approve() async {
        count += 1
        guard count == 1 else { return }

        hasStartedFirstApproval = true

        await withCheckedContinuation { continuation in
            firstApprovalContinuation = continuation
        }
    }

    /// The limit only ends a test that hangs, as a slow test machine can take seconds to get here.
    func waitUntilFirstApprovalStarts(timeout: Duration = .seconds(30)) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while !hasStartedFirstApproval {
            guard clock.now < deadline else { throw ApprovalFakeError.timedOut }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    func releaseFirstApproval() {
        firstApprovalContinuation?.resume()
        firstApprovalContinuation = nil
    }
}

final class ApprovalFakeWatchOnlyAccountNode: Bitkit.WatchOnlyAccountNodeHandling {
    /// The wallet from the second read on, as when it is switched between two steps.
    var nextWalletIndex: Int?
    private var walletIndex = 0
    var currentWalletIndex: Int {
        get {
            defer { walletIndex = nextWalletIndex ?? walletIndex }
            return walletIndex
        }
        set { walletIndex = newValue }
    }

    var failNextTrackingPreparation = false
    var checkCancellationWhenDisabling = false
    private(set) var trackingChanges: [Bool] = []

    func exportWatchOnlyAccountXpub(accountIndex _: UInt32, addressType _: LDKNode.AddressType) async throws -> String {
        approvalTestXpub
    }

    func setWatchOnlyAccountTracking(
        accountIndex _: UInt32,
        addressType _: LDKNode.AddressType,
        xpub _: String,
        enabled: Bool
    ) async throws {
        if !enabled, checkCancellationWhenDisabling {
            try Task.checkCancellation()
        }
        trackingChanges.append(enabled)
        if enabled, failNextTrackingPreparation {
            failNextTrackingPreparation = false
            throw ApprovalFakeError.trackingPreparationFailed
        }
    }

    func reconcileWatchOnlyAccountTracking(
        records _: [Bitkit.WatchOnlyAccountRecord],
        managedRecords _: [Bitkit.WatchOnlyAccountRecord]
    ) async throws {}
}

private func XCTAssertThrowsErrorAsync(
    _ expression: () async throws -> some Any,
    file: StaticString = #filePath,
    line: UInt = #line
) async {
    do {
        _ = try await expression()
        XCTFail("Expected expression to throw", file: file, line: line)
    } catch {}
}
