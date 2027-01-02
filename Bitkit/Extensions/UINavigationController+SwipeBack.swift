import UIKit

/// Shared state for swipe-back gesture. Views can set this via the `.allowSwipeBack(_:)` modifier
/// to disable the gesture on screens that don't show a back button (e.g. SheetHeader without back).
enum SwipeBackState {
    /// The screens shown now, each with its own setting, since a screen disappears only after the next one has appeared.
    static let shownScreens = NSHashTable<SwipeBackScreen>.weakObjects()
    /// Send confirm screens a running swipe holds; kept apart so other screens' own setting stays theirs.
    static var confirmSwipeHolds = 0
    /// The stack the user swiped back in last.
    fileprivate(set) weak static var swipedStack: UINavigationController?

    /// Returns once no swipe back is under way. A screen pushed while the finger is still down gets lost, as the end of the swipe sets
    /// the path anew.
    @MainActor
    static func swipeEnded() async {
        while !Task.isCancelled, swipedStack?.transitionCoordinator != nil {
            try? await Task.sleep(for: .milliseconds(20))
        }
    }
}

/// One screen's `.allowSwipeBack(_:)`. While false, the interactive pop gesture is disabled.
final class SwipeBackScreen {
    var allowsSwipeBack = true
}

/// Re-enables the interactive swipe-back gesture when the navigation bar is hidden
/// (e.g. when using a custom NavigationBar with `.navigationBarHidden(true)`).
/// Without this, the system disables the gesture when the bar is hidden.
/// Use `.allowSwipeBack(false)` on views that don't show a back button to disable the gesture there.
extension UINavigationController: @retroactive UIGestureRecognizerDelegate {
    override open func viewDidLoad() {
        super.viewDidLoad()
        interactivePopGestureRecognizer?.delegate = self
    }

    public func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        // Only allow swipe-back when not at root — avoids iOS 17+ freeze when re-pushing after swiping to root
        guard viewControllers.count > 1, SwipeBackState.shownScreens.allObjects.allSatisfy(\.allowsSwipeBack),
              SwipeBackState.confirmSwipeHolds == 0 else { return false }
        SwipeBackState.swipedStack = self
        return true
    }
}
