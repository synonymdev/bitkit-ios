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
