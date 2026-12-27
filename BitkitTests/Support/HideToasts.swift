@testable import Bitkit
import XCTest

@MainActor
extension XCTestCase {
    /// Hides the toast on screen and each one that waits behind it, and answers them in the order they showed. All tests share
    /// them, so one that lets the app tell the end of a payment calls this before it ends.
    @discardableResult
    func hideToasts() async -> [Bitkit.Toast] {
        let toasts = ToastWindowManager.shared
        var hidden: [Bitkit.Toast] = []
        repeat {
            if let toast = toasts.currentToast {
                hidden.append(toast)
                toasts.hideToast()
            }
            await eventually("the toast that waits shows, or none does") { toasts.currentToast != nil || toasts.canShowNow }
        } while toasts.currentToast != nil
        return hidden
    }
}
