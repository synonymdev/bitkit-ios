@testable import Bitkit
import SwiftUI
import XCTest

/// Whether swipe back begins, as the navigation controller of a shown stack answers it.
@MainActor
final class SwipeBackTests: XCTestCase {
    enum Screen: Hashable {
        case withBack, withoutBack, alsoWithoutBack
    }

    @Observable
    final class Flow {
        var path: [Screen] = []
        var left: [Screen] = []
        var visit = 0
    }

    private struct Stack: View {
        @Bindable var flow: Flow

        var body: some View {
            NavigationStack(path: $flow.path) {
                Text("Root")
                    .navigationBarHidden(true)
                    .navigationDestination(for: Screen.self) { screen in
                        content(of: screen)
                            .navigationBarHidden(true)
                            .onDisappear { flow.left.append(screen) }
                            .id(screen == .withoutBack ? flow.visit : 0)
                    }
            }
        }

        @ViewBuilder
        private func content(of screen: Screen) -> some View {
            if screen == .withBack {
                Text("With Back")
            } else {
                Text(verbatim: "\(screen)").allowSwipeBack(false)
            }
        }
    }

    func testAScreenWithoutBackKeepsSwipeBackOffAfterAnotherOne() async throws {
        let flow = Flow()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.windowScene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        window.rootViewController = UIHostingController(rootView: Stack(flow: flow))
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }

        try await show([.withBack], in: flow, window)
        XCTAssertTrue(try beginsSwipeBack(window), "A screen with Back")

        try await show([.withBack, .withoutBack], in: flow, window, leaving: .withBack)
        XCTAssertFalse(try beginsSwipeBack(window), "A screen without Back")
        try await show([.withBack, .withoutBack, .alsoWithoutBack], in: flow, window, leaving: .withoutBack)
        XCTAssertFalse(try beginsSwipeBack(window), "Another screen without Back")
        flow.visit += 1
        try await show([.withoutBack], in: flow, window, leaving: .alsoWithoutBack)
        XCTAssertFalse(try beginsSwipeBack(window), "A screen without Back opened again")

        try await show([.withoutBack, .withBack], in: flow, window, leaving: .withoutBack)
        XCTAssertTrue(try beginsSwipeBack(window), "A screen with Back after one without")
    }

    /// One pushed while the user still swipes gets lost.
    func testAScreenThatWaitsForTheSwipeToEndShowsAfterIt() async throws {
        let flow = Flow()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.windowScene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        window.rootViewController = UIHostingController(rootView: Stack(flow: flow))
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        try await show([.withBack], in: flow, window)
        await SwipeBackState.swipeEnded()
        XCTAssertEqual(flow.path, [.withBack], "Nothing to wait for")

        XCTAssertTrue(try beginsSwipeBack(window))
        let stack = try XCTUnwrap(navigationController(in: window))
        stack.popViewController(animated: true)
        XCTAssertNotNil(stack.transitionCoordinator)
        await SwipeBackState.swipeEnded()

        XCTAssertNil(stack.transitionCoordinator)
        try await show(flow.path + [.withoutBack], in: flow, window)
        XCTAssertEqual(flow.path, [.withoutBack])
    }

    /// Returns once `path` is shown and `leaving`, the screen it replaces, has disappeared.
    private func show(_ path: [Screen], in flow: Flow, _ window: UIWindow, leaving: Screen? = nil) async throws {
        flow.left = []
        flow.path = path
        let deadline = ContinuousClock.now + .seconds(20)
        while ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
            let stack = navigationController(in: window)
            if stack?.viewControllers.count == path.count + 1, stack?.transitionCoordinator == nil,
               leaving.map(flow.left.contains) ?? true
            {
                return
            }
        }
        XCTFail("\(path) did not replace \(String(describing: leaving))")
    }

    private func beginsSwipeBack(_ window: UIWindow) throws -> Bool {
        let gesture = try XCTUnwrap(navigationController(in: window)?.interactivePopGestureRecognizer)
        return try XCTUnwrap(gesture.delegate?.gestureRecognizerShouldBegin?(gesture))
    }

    private func navigationController(in window: UIWindow) -> UINavigationController? {
        func find(_ controller: UIViewController?) -> UINavigationController? {
            guard let controller else { return nil }
            return controller as? UINavigationController ?? controller.children.lazy.compactMap(find).first
        }
        return find(window.rootViewController)
    }
}
