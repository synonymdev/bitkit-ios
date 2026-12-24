@testable import Bitkit
import Paykit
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

        XCTAssertEqual(shown.afterFailedLoad(WalletError.Closed, keepsList: true), shown)
        XCTAssertEqual(shown.afterFailedLoad(WalletError.Closed, keepsList: false), .failed)
        XCTAssertEqual(AuthorizedAppsView.Content.loading.afterFailedLoad(WalletError.Closed, keepsList: true), .failed)
        XCTAssertEqual(shown.afterFailedLoad(WalletError.NotSigner, keepsList: true), .otherSigner)
        XCTAssertEqual(shown.afterFailedLoad(WalletError.UpdateRequired, keepsList: true), .updateRequired)
    }

    func testProfileLinksToTheAppsOnlyWhilePaykitCanListThem() {
        XCTAssertTrue(ProfileView.showsAuthorizedApps(isPaykitEnabled: true, hasPaykitKey: true))
        XCTAssertFalse(ProfileView.showsAuthorizedApps(isPaykitEnabled: false, hasPaykitKey: true))
        XCTAssertFalse(ProfileView.showsAuthorizedApps(isPaykitEnabled: true, hasPaykitKey: false))
    }
}
