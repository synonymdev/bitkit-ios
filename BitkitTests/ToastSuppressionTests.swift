@testable import Bitkit
import XCTest

final class ToastSuppressionTests: XCTestCase {
    func testToastsDisabledOnlyWhenDevModeAndToggleAreOn() throws {
        let defaults = try makeIsolatedDefaults()
        let key = ToastWindowManager.disableAllToastsKey

        defaults.set(true, forKey: "showDevSettings")
        XCTAssertFalse(ToastWindowManager.areToastsDisabled(defaults: defaults))

        defaults.set(true, forKey: key)
        XCTAssertTrue(ToastWindowManager.areToastsDisabled(defaults: defaults))

        defaults.set(false, forKey: "showDevSettings")
        XCTAssertFalse(ToastWindowManager.areToastsDisabled(defaults: defaults))
    }

    @MainActor
    func testOnlyTheNamedToastIsHidden() {
        let toasts = ToastWindowManager.shared
        defer { toasts.currentToast = nil }
        toasts.currentToast = Bitkit.Toast(type: .success, title: "wiped", accessibilityIdentifier: "Other")
        toasts.hideToast(identifier: "AddressTypeApplyingToast")
        XCTAssertEqual(toasts.currentToast?.title, "wiped")

        toasts.currentToast = Bitkit.Toast(type: .info, title: "applying", autoHide: false, accessibilityIdentifier: "AddressTypeApplyingToast")
        toasts.hideToast(identifier: "AddressTypeApplyingToast")
        XCTAssertNil(toasts.currentToast)
    }
}
