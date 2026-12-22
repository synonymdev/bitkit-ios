@testable import Bitkit
import BitkitCore
import Paykit
import XCTest

final class PaykitAuthorizedAppsTests: XCTestCase {
    private let ownAppId = Data(repeating: 1, count: 16)
    private let shopAppId = Data(repeating: 2, count: 16)
    private let otherAppId = Data(repeating: 3, count: 16)
    private let shopScopes: [AppScope] = [.requestLabel(label: "shop"), .settlements, .contacts]
    private let suiteName = "PaykitAuthorizedAppsTests"
    private var defaults: UserDefaults!

    override func setUpWithError() throws {
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
    }

    /// The paths whose grants ended, and the errors that ending them answers first.
    private final class Grants {
        var ended: [String] = []
        var errors: [Error] = []
    }

    private func summary(
        _ appId: Data, _ standing: AppStandingView = .listed, scopes: [AppScope]? = nil, expiresAtMs: UInt64? = nil
    ) -> AppSummaryView {
        AppSummaryView(
            appId: appId, standing: standing, scopes: scopes, expiresAtMs: expiresAtMs, appRecordPath: path(of: appId)
        )
    }

    private func path(of appId: Data) -> String {
        "/pub/pubky-dispatch/v1/apps/\(appId.hex).json"
    }

    private func authorizedApps(_ host: FakeAppHost, _ grants: Grants = Grants()) -> PaykitAuthorizedApps {
        PaykitAuthorizedApps(
            approval: host.approval(secretKeyHex: String(repeating: "11", count: 32)),
            records: PaykitAppRecords(defaults: defaults),
            ownAppId: { self.ownAppId },
            endGrants: { _, path in
                host.record("grants")
                if !grants.errors.isEmpty {
                    throw grants.errors.removeFirst()
                }
                grants.ended.append(path)
            }
        )
    }

    // MARK: - List

    func testListShowsThisPhoneFirstAndEachAppWithItsState() async throws {
        let now = Date(timeIntervalSince1970: 1000)
        let host = FakeAppHost()
        host.apps = [
            summary(shopAppId, scopes: shopScopes, expiresAtMs: 1_001_000),
            summary(otherAppId, expiresAtMs: 1_000_000),
            summary(Data([4]), .revoking(atDispatch: false)),
            summary(Data([5]), .removed),
            summary(Data([6]), .unknown),
            summary(ownAppId, expiresAtMs: 1),
        ]
        let apps = authorizedApps(host)
        apps.records.setName("shop.test", of: shopAppId)

        let list = try await apps.load(now: now)

        XCTAssertEqual(list.map(\.appId), [ownAppId, shopAppId, otherAppId, Data([4]), Data([5]), Data([6])])
        XCTAssertEqual(list.map(\.status), [.thisDevice, .connected, .expired, .disconnected, .disconnected, .connected])
        XCTAssertEqual(list.map(\.name), [PubkySessionService.clientID, "shop.test", nil, nil, nil, nil])
        XCTAssertEqual(list[1].scopes, shopScopes)
        XCTAssertEqual(list[1].expiresAt, Date(timeIntervalSince1970: 1001))
    }

    func testFailedLoadIsNotAnEmptyList() async {
        let host = FakeAppHost()
        host.appsErrors = [WalletError.NotSigner]
        do {
            _ = try await authorizedApps(host).load()
            XCTFail("Expected the failure")
        } catch {
            XCTAssertNotNil(error as? WalletError)
        }

        host.isOpen = false
        host.opensWith = false
        do {
            _ = try await authorizedApps(host).load()
            XCTFail("Expected the failure")
        } catch {
            XCTAssertEqual(error as? PaykitAppApprovalError, .walletUnavailable)
        }
    }

    // MARK: - Disconnect

    func testDisconnectRemovesTheAppAndThenEndsItsGrants() async throws {
        let host = FakeAppHost()
        host.apps = [summary(ownAppId), summary(shopAppId)]
        let grants = Grants()
        let apps = authorizedApps(host, grants)

        try await apps.disconnect(shopAppId)

        XCTAssertEqual(host.calls, ["revoke", "grants"])
        XCTAssertEqual(grants.ended, [path(of: shopAppId)])
        let list = try await apps.load()
        XCTAssertEqual(list.map(\.appId), [ownAppId])
        await apps.finishDisconnects()
        XCTAssertEqual(host.calls, ["revoke", "grants"])
    }

    func testDisconnectThatSavedNothingLeavesTheAppConnected() async throws {
        let host = FakeAppHost()
        host.apps = [summary(shopAppId)]
        host.standingAfterRevoke = nil
        host.revokeErrors = [WalletError.Closed]
        let apps = authorizedApps(host)

        do {
            try await apps.disconnect(shopAppId)
            XCTFail("Expected the failure")
        } catch WalletError.Closed {}

        XCTAssertEqual(host.calls, ["revoke"])
        let list = try await apps.load()
        XCTAssertEqual(list.map(\.status), [.connected])
        await apps.finishDisconnects()
        XCTAssertEqual(host.calls, ["revoke"])
    }

    func testGrantsThatDidNotEndAreEndedTheNextTime() async throws {
        let host = FakeAppHost()
        host.apps = [summary(shopAppId)]
        let grants = Grants()
        grants.errors = [PubkyError.Transport(reason: ""), PubkyError.Transport(reason: "")]
        let apps = authorizedApps(host, grants)

        try await apps.disconnect(shopAppId)
        var list = try await apps.load()
        XCTAssertEqual(list.map(\.status), [.disconnected])

        await apps.finishDisconnects()
        XCTAssertEqual(grants.ended, [])

        await apps.finishDisconnects()
        XCTAssertEqual(grants.ended, [path(of: shopAppId)])
        list = try await apps.load()
        XCTAssertEqual(list, [])
    }

    /// Paykit keeps a revocation it could not finish, and the app can write at the homeserver until its grants end.
    func testGrantsEndAlsoWhileTheRemovalIsNotFinished() async throws {
        let cases: [(standing: AppStandingView, errors: [Error])] = [
            (.revoking(atDispatch: false), []),
            (.revoking(atDispatch: true), [WalletError.Closed]),
            (.removed, [WalletError.Closed]),
        ]
        for (standing, errors) in cases {
            let host = FakeAppHost()
            host.apps = [summary(shopAppId)]
            host.standingAfterRevoke = standing
            host.revokeErrors = errors
            let grants = Grants()
            let apps = authorizedApps(host, grants)

            try await apps.disconnect(shopAppId)

            XCTAssertEqual(grants.ended, [path(of: shopAppId)], "\(standing)")
            var list = try await apps.load()
            XCTAssertEqual(list.map(\.status), [.disconnected], "\(standing)")

            host.standingAfterRevoke = .removed
            await apps.finishDisconnects()
            list = try await apps.load()
            XCTAssertEqual(list, [], "\(standing)")
            defaults.removePersistentDomain(forName: suiteName)
        }
    }

    func testFinishingDisconnectsTouchesOnlyWhatTheUserDisconnected() async {
        let host = FakeAppHost()
        host.apps = [summary(ownAppId), summary(shopAppId, expiresAtMs: 1), summary(otherAppId, .unknown, expiresAtMs: 1)]
        let grants = Grants()

        await authorizedApps(host, grants).finishDisconnects()

        XCTAssertEqual(host.calls, [])
        XCTAssertEqual(grants.ended, [])
    }

    func testFinishingDisconnectsDoesNotOpenThePaykitWallet() async {
        let host = FakeAppHost()
        host.apps = [summary(shopAppId, .removed)]
        let apps = authorizedApps(host)
        host.isOpen = false

        await apps.finishDisconnects()

        XCTAssertEqual(host.calls, [])
    }
}
