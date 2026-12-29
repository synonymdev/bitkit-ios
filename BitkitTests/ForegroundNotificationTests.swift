@testable import Bitkit
import UserNotifications
import XCTest

final class ForegroundNotificationTests: XCTestCase {
    func testDueSubscriptionPaymentShowsNoBannerInTheForeground() {
        let options = AppDelegate.foregroundPresentationOptions(for: ["bitkit_action": "paykit_subscription_due"])

        XCTAssertEqual(options, [], "The in-app due sheet already shows the payment")
    }

    func testOtherNotificationsShowABannerInTheForeground() {
        XCTAssertEqual(AppDelegate.foregroundPresentationOptions(for: [:]), [.banner, .badge, .sound])
        XCTAssertEqual(
            AppDelegate.foregroundPresentationOptions(for: ["bitkit_action": "paykit_allowance"]),
            [.banner, .badge, .sound]
        )
    }

    func testLimitReachedPostsNothingWhileTheAppIsActive() {
        XCTAssertFalse(
            PaykitAllowanceNotifier.shouldPost(skipsWhileActive: true, isAppActive: true),
            "The Payment Request sheet already shows the request"
        )
    }

    func testLimitReachedIsPostedInTheBackground() {
        XCTAssertTrue(PaykitAllowanceNotifier.shouldPost(skipsWhileActive: true, isAppActive: false))
    }

    func testOutcomesTheAppDoesNotShowArePostedWhileTheAppIsActive() {
        XCTAssertTrue(
            PaykitAllowanceNotifier.shouldPost(skipsWhileActive: false, isAppActive: true),
            "Other allowance outcomes, and Limit Reached behind the PIN screen, are posted"
        )
    }

    @MainActor
    func testAnOutcomeIsANotificationOnlyWhileIOSAndBitkitAllowThem() async {
        for (isEnabled, status) in [(true, .authorized), (true, .denied), (false, .authorized)] as [(Bool, UNAuthorizationStatus)] {
            let center = NoticeCenter()
            var isToast = false
            await PaykitAllowanceNotifier.post(
                title: "Paid", body: "Alex", isEnabled: isEnabled, authorization: { status }, center: center
            ) { isToast = true }?.value

            let isNotice = isEnabled && status == .authorized
            XCTAssertEqual(center.shown.count, isNotice ? 1 : 0)
            XCTAssertEqual(isToast, !isNotice)
        }
    }

    @MainActor
    func testAMessageStillOnItsWayIsNotShownOnceItsIdentityLeft() async {
        for leaves in [false, true] {
            var isShown = false
            let (settings, answer) = AsyncStream<UNAuthorizationStatus>.makeStream()
            let posted = PaykitAllowanceNotifier.post(
                title: "Paid", body: "Alex", isEnabled: true, authorization: { await settings.first { _ in true } ?? .denied }
            ) { isShown = true }

            if leaves {
                ToastWindowManager.shared.removePaymentToasts()
            }
            answer.yield(.denied)

            await posted?.value
            XCTAssertEqual(isShown, !leaves)
        }
    }

    @MainActor
    func testTheNotificationsOfAnAllowanceGoWithTheIdentityTheyAreFor() async {
        func post(to center: NoticeCenter) async {
            await PaykitAllowanceNotifier.post(
                title: "Paid", body: "Alex", isEnabled: true, authorization: { .authorized }, center: center
            ) { XCTFail("It is a notification") }?.value
        }
        let center = NoticeCenter()
        center.shown = ["spark-exit-1"]
        await post(to: center)
        XCTAssertEqual(center.shown.count, 2)
        var removal: Task<Void, Never>?
        ToastWindowManager.shared.removePaymentToasts { removal = PaykitAllowanceNotifier.removeAll(from: center) }
        await removal?.value
        XCTAssertEqual(center.shown, ["spark-exit-1"])

        // One that iOS takes only while the identity leaves.
        center.whileAdding = { ToastWindowManager.shared.removePaymentToasts {} }
        await post(to: center)
        XCTAssertEqual(center.shown, ["spark-exit-1"])
    }

    private final class NoticeCenter: PaykitNoticeCenter {
        var shown = [String]()
        /// Runs before a notification shows.
        var whileAdding: @MainActor () -> Void = {}

        func add(_ request: UNNotificationRequest) async throws {
            await whileAdding()
            shown.append(request.identifier)
        }

        func deliveredIds() async -> [String] {
            shown
        }

        func removeDeliveredNotifications(withIdentifiers identifiers: [String]) {
            shown.removeAll(where: identifiers.contains)
        }
    }

    func testOnlyPaykitV01NotificationsAreRemovedAfterTheUpdate() {
        let ids = [
            "paykit-subscription-pubkyme|pubkythem|request-1|2026-12-01T00:00:00.000Z",
            "paykit-allowance-3F2504E0",
            "paykit-subscription-9f86d081884c7d65",
            "spark-exit-1",
        ]

        XCTAssertEqual(
            AppDelegate.legacyPaykitNotificationIds(ids),
            ["paykit-subscription-pubkyme|pubkythem|request-1|2026-12-01T00:00:00.000Z", "paykit-allowance-3F2504E0"],
            "A Paykit v0.2 reminder shares the prefix and stays"
        )
    }
}
