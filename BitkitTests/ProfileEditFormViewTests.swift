@testable import Bitkit
import SwiftUI
import XCTest

@MainActor
final class ProfileEditFormViewTests: XCTestCase {
    /// As with the Tab key of a hardware keyboard, which reaches the bio also under a spinner.
    func testTheBioIsEditedOnlyWhileTheFormIsEnabled() throws {
        for isEnabled in [true, false] {
            let window = try show(isEnabled: isEnabled)
            defer {
                window.isHidden = true
                window.rootViewController = nil
            }
            let bio = try XCTUnwrap(textView(in: window))

            bio.becomeFirstResponder()

            XCTAssertEqual(bio.isFirstResponder, isEnabled)
        }
    }

    private func show(isEnabled: Bool) throws -> UIWindow {
        let form = ProfileEditFormView(
            navigationTitle: "", name: .constant("Alice"), bio: .constant("Bio"), links: .constant([]), tags: .constant([]),
            publicKey: "", publicKeyLabel: "", bioPlaceholder: "", isSaving: false, footerNote: nil, deleteLabel: nil,
            deleteActionStyle: .textOnly, onSave: {}, onCancel: {}, onDelete: nil
        ) {
            EmptyView()
        }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 1400)
        window.rootViewController = UIHostingController(
            rootView: form.disabled(!isEnabled).environmentObject(NavigationViewModel()).environment(KeyboardManager())
        )
        window.isHidden = false
        window.layoutIfNeeded()
        return window
    }

    private func textView(in view: UIView) -> UITextView? {
        view as? UITextView ?? view.subviews.lazy.compactMap { self.textView(in: $0) }.first
    }
}
