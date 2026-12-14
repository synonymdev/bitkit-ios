@testable import Bitkit
import UserNotifications
import XCTest

final class ForegroundNotificationTests: XCTestCase {
    func testNotificationsShowABannerInTheForeground() {
        XCTAssertEqual(AppDelegate.foregroundPresentationOptions(for: [:]), [.banner, .badge, .sound])
    }
}
