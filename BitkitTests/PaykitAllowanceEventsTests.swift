@testable import Bitkit
import Combine
import SwiftUI
import XCTest

/// What a screen receives while it updates: a payment changes the balance in the moment it is told.
@MainActor
final class PaykitAllowanceEventsTests: XCTestCase {
    private let events: [PaykitAllowanceEvent] = [
        .offersAccepted(counterparties: ["a"]), .paidAutomatically(counterparty: "b", sats: 4200), .limitReached(counterparty: "c", sats: 15000),
    ]

    func testEveryEventToldWhileTheScreenUpdatesReachesIt() async {
        let received = await received(from: PaykitWalletAllowances.eventPublisher) {
            self.events.map { event in { PaykitWalletAllowances.tell(event) } }
        }
        XCTAssertEqual(received, events)
    }

    func testAnEventToldFromAnotherThreadReachesTheScreenOnce() async {
        let scene = Scene<PaykitAllowanceEvent>()
        let window = show(SceneView(scene: scene, publisher: { PaykitWalletAllowances.eventPublisher }))
        defer { window.isHidden = true }

        await Task.detached { [events] in events.forEach(PaykitWalletAllowances.tell) }.value
        await settle()

        XCTAssertEqual(scene.received, events)
    }

    /// The next one isn't to read whom it paid, or how much.
    func testAnEventStillOnItsWayIsDroppedOnceItsIdentityLeft() async {
        let scene = Scene<PaykitAllowanceEvent>()
        let window = show(SceneView(scene: scene, publisher: { PaykitWalletAllowances.eventPublisher }))
        defer { window.isHidden = true }

        events.forEach(PaykitWalletAllowances.tell)
        ToastWindowManager.shared.removePaymentToasts()
        PaykitWalletAllowances.tell(events[0])
        await settle()

        XCTAssertEqual(scene.received, [events[0]])
    }

    func testARequestHandedBackWhileTheScreenUpdatesMayOpen() async {
        let received: [Void] = await received(from: PaykitAutomaticPayments.handBackPublisher) {
            [{ PaykitAutomaticPayments.handBacks.send() }]
        }
        XCTAssertEqual(received.count, 1)
    }

    func testAnAllowanceThatChangesWhileTheScreenUpdatesIsReadAgain() async {
        let received: [Void] = await received(from: PaykitWalletAllowances.changedPublisher) {
            [{ NotificationCenter.default.post(name: PaykitWalletAllowances.changedNotification, object: nil) }]
        }
        XCTAssertEqual(received.count, 1)
    }

    func testWhatScreensReadAgainReachesThemWhileTheyUpdate() async {
        let publishers: [(Notification.Name, () -> AnyPublisher<Void, Never>)] = [
            (PaykitWalletService.walletOpenedNotification, { PaykitWalletService.walletOpenedPublisher }),
            (PaykitWalletService.feedReadNotification, { PaykitWalletService.feedReadPublisher }),
            (PaykitWalletRequests.changedNotification, { PaykitWalletRequests.changedPublisher }),
        ]
        for (name, publisher) in publishers {
            let received: [Void] = await received(from: publisher()) {
                [{ NotificationCenter.default.post(name: name, object: nil) }]
            }
            XCTAssertEqual(received.count, 1, name.rawValue)
        }
    }

    /// What a view gets of the values `sends` send, each followed at once by an update of the view.
    private func received<P: Combine.Publisher>(
        from publisher: @escaping @autoclosure () -> P, sends: () -> [() -> Void]
    ) async -> [P.Output] where P.Failure == Never {
        let scene = Scene<P.Output>()
        let window = show(SceneView(scene: scene, publisher: publisher))
        defer { window.isHidden = true }
        for send in sends() {
            let before = scene.updates
            send()
            scene.balance += 1
            window.rootViewController?.view.setNeedsLayout()
            window.layoutIfNeeded()
            XCTAssertGreaterThan(scene.updates, before, "The view updates before the main queue goes on")
        }
        await settle()
        return scene.received
    }

    private func show(_ view: some View) -> UIWindow {
        let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = UIHostingController(rootView: view)
        window.makeKeyAndVisible()
        window.layoutIfNeeded()
        return window
    }

    private func settle() async {
        try? await Task.sleep(for: .milliseconds(200))
    }

    @Observable
    fileprivate final class Scene<Value> {
        var balance = 0
        @ObservationIgnored var updates = 0
        @ObservationIgnored var received: [Value] = []
    }

    /// Names the publisher in `body`, as `AppScene` does.
    private struct SceneView<P: Combine.Publisher>: View where P.Failure == Never {
        let scene: Scene<P.Output>
        let publisher: () -> P

        var body: some View {
            let _ = scene.updates += 1
            Text(verbatim: "\(scene.balance)")
                .onReceive(publisher()) { scene.received.append($0) }
        }
    }
}
