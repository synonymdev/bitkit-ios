import UIKit
import XCTest

@MainActor
extension XCTestCase {
    /// Does what a tap on the button does: the alert closes, then its action runs.
    func press(_ title: String, in alert: UIAlertController) throws {
        let action = try XCTUnwrap(alert.actions.first { $0.title == title })
        let handler = try XCTUnwrap(action.value(forKey: "handler"))
        let run = unsafeBitCast(handler as AnyObject, to: (@convention(block) (UIAlertAction) -> Void).self)
        alert.dismiss(animated: false) { run(action) }
    }
}
