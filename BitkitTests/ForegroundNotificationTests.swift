@testable import Bitkit
import UserNotifications
import XCTest

final class ForegroundNotificationTests: XCTestCase {
    func testSystemPermissionDoesNotOverrideTheNotificationSwitchWithTheRelay() {
        XCTAssertFalse(PushNotificationManager.shouldRegister(authorized: true, enabled: false, relayEnabled: true))
        XCTAssertFalse(PushNotificationManager.shouldRegister(authorized: false, enabled: true, relayEnabled: true))
        XCTAssertTrue(PushNotificationManager.shouldRegister(authorized: true, enabled: true, relayEnabled: true))
    }

    func testWithoutTheRelayExistingWalletsKeepTheirAPNsRegistrationEvenWithTheDefaultSwitch() {
        for enabled in [false, true] {
            XCTAssertTrue(PushNotificationManager.shouldRegister(authorized: true, enabled: enabled, relayEnabled: false))
            XCTAssertFalse(PushNotificationManager.shouldRegister(authorized: false, enabled: enabled, relayEnabled: false))
        }
    }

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
    func testAMessageStillOnItsWayIsNotShownOnceItsIdentityLeft() async {
        for leaves in [false, true] {
            var isShown = false
            let (settings, answer) = AsyncStream<UNAuthorizationStatus>.makeStream()
            let posted = PaykitAllowanceNotifier.post(
                title: "Paid", body: "Alex", authorization: { await settings.first { _ in true } ?? .denied }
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
    func testANotificationSentAsItsIdentityLeavesIsWithdrawn() async {
        for leaves in [false, true] {
            var (added, withdrawn) = ([String](), [String]())
            var isShown = false
            let posted = PaykitAllowanceNotifier.post(
                title: "Paid", body: "Alex", authorization: { .authorized },
                add: { request in
                    added.append(request.identifier)
                    if leaves {
                        ToastWindowManager.shared.removePaymentToasts()
                    }
                },
                withdraw: { withdrawn.append($0) }
            ) { isShown = true }

            await posted?.value
            XCTAssertEqual(added.count, 1)
            XCTAssertEqual(withdrawn, leaves ? added : [])
            XCTAssertFalse(isShown)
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
