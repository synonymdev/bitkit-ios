@testable import Bitkit
import os
import Paykit
import SwiftUI
import Vision
import XCTest

final class AuthorizedAppsViewTests: XCTestCase {
    private let serviceScopes: [AppScope] = [.requestLabel(label: "shop"), .settlements, .contacts]
    private let appId = Data([0x3F, 0x2A] + Array(repeating: 0, count: 12) + [0x9C, 0x1D])

    private func app(
        name: String? = "shop.test", scopes: [AppScope]? = nil, status: PaykitAuthorizedApp.Status = .connected
    ) -> PaykitAuthorizedApp {
        PaykitAuthorizedApp(appId: appId, name: name, scopes: scopes, expiresAt: nil, status: status)
    }

    func testRowNamesTheAppAndItsShortId() {
        XCTAssertEqual(app().title, "shop.test")
        XCTAssertEqual(app().subtitle, t("authorized_apps__app_id_short", variables: ["id": "3f2a…9c1d"]))
        XCTAssertEqual(app(name: nil).title, t("authorized_apps__unnamed", variables: ["id": "3f2a…9c1d"]))
        XCTAssertNil(app(name: nil).subtitle)
        XCTAssertEqual(app(name: "shop\u{202E}\n.test").title, "shop.test")
        for blank in ["", "  ", "\u{202E}\n", "<accent></accent>"] {
            XCTAssertNil(app(name: blank).displayName)
            XCTAssertEqual(app(name: blank).title, app(name: nil).title)
            XCTAssertNil(app(name: blank).subtitle)
        }
    }

    func testThisPhonesRowIsBitkitAndItsDetailsShowTheRealClientId() {
        let own = app(name: PubkySessionService.clientID, status: .thisDevice)

        XCTAssertEqual(own.title, "Bitkit")
        XCTAssertNotNil(own.subtitle)
        XCTAssertEqual(own.displayName, PubkySessionService.clientID)
    }

    func testOnlyAConnectedAppCanBeDisconnected() {
        let states: [(status: PaykitAuthorizedApp.Status, text: String?, canDisconnect: Bool)] = [
            (.thisDevice, t("authorized_apps__this_device"), false),
            (.connected, nil, true),
            (.expired, t("authorized_apps__expired"), true),
            (.disconnected, t("authorized_apps__disconnected"), false),
        ]
        for state in states {
            XCTAssertEqual(app(status: state.status).statusText, state.text, "\(state.status)")
            XCTAssertEqual(app(status: state.status).canDisconnect, state.canDisconnect, "\(state.status)")
        }
    }

    /// Only an app with exactly a service's rights is told to be unable to spend.
    func testRightsSayWhatKindOfAppItIs() {
        XCTAssertEqual(app(scopes: serviceScopes).kind, .service)
        XCTAssertEqual(app(scopes: [.pay, .request, .manageContacts, .contacts, .recovery]).kind, .wallet)
        for part: [AppScope] in [[.pay], [.pay, .request], [.request, .manageContacts], serviceScopes + [.pay]] {
            XCTAssertEqual(app(scopes: part).kind, .unknown)
        }
        XCTAssertEqual(app(scopes: serviceScopes + [.other(name: "new")]).kind, .unknown)
        XCTAssertEqual(app(scopes: []).kind, .unknown)
        XCTAssertEqual(app(scopes: nil).kind, .unknown)
    }

    func testConfirmationSaysWhatTheAppLoses() {
        XCTAssertEqual(
            app(scopes: serviceScopes).disconnectDescription, t("authorized_apps__disconnect_service", variables: ["name": "shop.test"])
        )
        XCTAssertEqual(
            app(name: "", scopes: serviceScopes).disconnectDescription,
            t("authorized_apps__disconnect_service", variables: ["name": app(name: nil).title])
        )
        XCTAssertEqual(
            app(scopes: [.pay, .request, .manageContacts]).disconnectDescription, t("authorized_apps__disconnect_wallet")
        )
        XCTAssertEqual(app(scopes: nil).disconnectDescription, t("authorized_apps__disconnect_wallet"))
    }

    func testAnotherSignerIsNotAFailedLoad() {
        XCTAssertEqual(AuthorizedAppsView.Content(WalletError.NotSigner), .otherSigner)
        XCTAssertEqual(AuthorizedAppsView.Content(WalletError.Closed), .failed)
        XCTAssertEqual(AuthorizedAppsView.Content(PaykitAppApprovalError.walletUnavailable), .failed)
    }

    func testAShownListStaysAfterAFailedLoadUntilNothingOfItCanBeDisconnectedHere() {
        let shown = AuthorizedAppsView.Content.apps([app(scopes: serviceScopes)])

        XCTAssertEqual(shown.afterFailedLoad(WalletError.Closed, keepsShown: true), shown)
        XCTAssertEqual(shown.afterFailedLoad(WalletError.Closed, keepsShown: false), .failed)
        XCTAssertEqual(AuthorizedAppsView.Content.loading.afterFailedLoad(WalletError.Closed, keepsShown: true), .failed)
        XCTAssertEqual(shown.afterFailedLoad(WalletError.NotSigner, keepsShown: true), .otherSigner)
        XCTAssertEqual(shown.afterFailedLoad(WalletError.UpdateRequired, keepsShown: true), .updateRequired)
    }

    func testWhoManagesThePubkyStaysAfterAFailedLoad() {
        let shown = AuthorizedAppsView.Content.otherSigner

        XCTAssertEqual(shown.afterFailedLoad(WalletError.Closed, keepsShown: true), .otherSigner)
        XCTAssertEqual(shown.afterFailedLoad(WalletError.Closed, keepsShown: false), .failed)
        XCTAssertEqual(shown.afterFailedLoad(WalletError.UpdateRequired, keepsShown: true), .updateRequired)
        XCTAssertEqual(AuthorizedAppsView.Content.updateRequired.afterFailedLoad(WalletError.Closed, keepsShown: true), .failed)
    }

    func testProfileLinksToTheAppsOnlyWhilePaykitCanListThem() {
        XCTAssertTrue(ProfileView.showsAuthorizedApps(isPaykitEnabled: true, hasPaykitKey: true))
        XCTAssertFalse(ProfileView.showsAuthorizedApps(isPaykitEnabled: false, hasPaykitKey: true))
        XCTAssertFalse(ProfileView.showsAuthorizedApps(isPaykitEnabled: true, hasPaykitKey: false))
    }

    /// A tap meanwhile would start a second takeover.
    @MainActor
    func testTheButtonStaysBusyUntilTheAppsAreReadAfterATakeover() async throws {
        let answer = AsyncStream.makeStream(of: Void.self)
        var managing = PaykitManageHere()
        managing.secretKeyHex = { String(repeating: "11", count: 32) }
        managing.mayStart = { _ in true }
        managing.endRingSignIn = { for await _ in answer.stream {} }
        managing.takeSession = { _, _ in throw WalletError.NotSigner }
        let takeover = PaykitManageHere.start(managing)
        let list = AsyncStream.makeStream(of: Void.self)
        let isReading = expectation(description: "The apps are read")
        // The screen stays a while after the test, and reads again when a later one brings the app back to the front
        isReading.assertForOverFulfill = false
        let apps = PaykitAuthorizedApps(
            approval: FakeAppHost().approval(secretKeyHex: String(repeating: "11", count: 32)),
            ownAppId: {
                isReading.fulfill()
                for await _ in list.stream {}
                throw CancellationError()
            }
        )
        let window = try show(AuthorizedAppsView(authorizedApps: apps))
        defer {
            list.continuation.finish()
            window.isHidden = true
            window.rootViewController = nil
        }

        answer.continuation.finish()
        _ = await takeover.result
        await fulfillment(of: [isReading], timeout: 5)

        let shown = try texts(of: window)
        XCTAssertTrue(shown.contains("another app or device"), shown)
        XCTAssertFalse(shown.contains("in bitkit"), shown)
    }

    @MainActor
    func testWhoManagesThePubkyStaysShownAsTheUserComesBackAndNothingLoads() async throws {
        try isolateKeychain(.pubkySecretKey)
        try Keychain.upsert(key: .pubkySecretKey, data: Data(String(repeating: "11", count: 32).utf8))
        let isRefused = expectation(description: "Another app manages the pubky")
        let isFailed = expectation(description: "The apps can't be read again")
        isFailed.assertForOverFulfill = false
        let isFirst = OSAllocatedUnfairLock(initialState: true)
        let apps = PaykitAuthorizedApps(
            approval: FakeAppHost().approval(secretKeyHex: String(repeating: "11", count: 32)),
            ownAppId: {
                let wasFirst = isFirst.withLock { isFirst in
                    defer { isFirst = false }
                    return isFirst
                }
                (wasFirst ? isRefused : isFailed).fulfill()
                throw wasFirst ? WalletError.NotSigner : WalletError.Closed
            }
        )
        let window = try show(AuthorizedAppsView(authorizedApps: apps))
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        await fulfillment(of: [isRefused], timeout: 5)
        for _ in 0 ..< 20 where try !texts(of: window).contains("another app or device") {
            try await Task.sleep(for: .milliseconds(50))
        }

        NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        await fulfillment(of: [isFailed], timeout: 5)
        // Long enough for the screen to change.
        try await Task.sleep(for: .milliseconds(200))

        let shown = try texts(of: window)
        XCTAssertTrue(shown.contains("another app or device"), shown)
        XCTAssertTrue(shown.contains("manage this pubky in bitkit"), shown)
    }

    @MainActor
    private func show(_ view: AuthorizedAppsView) throws -> UIWindow {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.rootViewController = UIHostingController(
            rootView: view
                .environmentObject(AppViewModel())
                .environmentObject(NavigationViewModel())
                .environmentObject(SettingsViewModel.shared)
                .preferredColorScheme(.dark)
        )
        window.isHidden = false
        window.layoutIfNeeded()
        return window
    }

    @MainActor
    private func texts(of window: UIWindow) throws -> String {
        let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        let request = VNRecognizeTextRequest()
        try VNImageRequestHandler(cgImage: XCTUnwrap(image.cgImage)).perform([request])
        return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string.lowercased() }.joined(separator: " ")
    }
}
