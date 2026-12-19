@testable import Bitkit
import Foundation
import os
import XCTest

final class PaykitWakeTests: XCTestCase {
    private let relayAlert: [AnyHashable: Any] = [
        "aps": ["alert": ["title": "New notification", "body": "Open the app to view."], "mutable-content": 1],
    ]

    func testTheRelaysAlertAndSilentPushAreWakes() {
        XCTAssertTrue(PaykitWakePush.isWake(identifier: PaykitWakePush.collapseId, userInfo: [:]), "By its collapse ID")
        XCTAssertTrue(PaykitWakePush.isWake(identifier: "other", userInfo: relayAlert), "The relay's alert carries aps alone")
        XCTAssertTrue(PaykitWakePush.isWake(identifier: nil, userInfo: ["aps": ["content-available": 1]]), "The silent opt-in")
    }

    func testBitkitsOwnPushesAreNoPaykitWakes() {
        XCTAssertFalse(PaykitWakePush.isWake(identifier: "x", userInfo: ["aps": ["content-available": 1], "wake": "abc"]))
        XCTAssertFalse(PaykitWakePush.isWake(identifier: "x", userInfo: ["aps": ["mutable-content": 1], "bitkit_action": "spark_exit"]))
        XCTAssertFalse(PaykitWakePush.isWake(identifier: "x", userInfo: ["aps": ["alert": ["payload": "abc"], "mutable-content": 1]]))
        XCTAssertFalse(PaykitWakePush.isWake(identifier: "x", userInfo: ["aps": ["alert": "Hello"]]), "A plain alert")
        XCTAssertFalse(PaykitWakePush.isWake(identifier: "x", userInfo: [:]))
    }

    func testTheOpenAppReadsTheFeedOnAWakeAndNeverOnALocalNotification() async throws {
        let nudge = PaykitFeedNudge()

        XCTAssertFalse(PaykitWakePush.routeInApp(identifier: PaykitWakePush.collapseId, userInfo: [:], isRemote: false, nudge: nudge))
        XCTAssertTrue(PaykitWakePush.routeInApp(identifier: nil, userInfo: relayAlert, isRemote: true, nudge: nudge))

        try await nudge.wait(upTo: .seconds(60))
    }

    func testTheAppShowsNoGenericAlertForAWake() {
        // The routing nudges the app's own feed; the next test finds it clear.
        defer { PaykitFeedNudge.shared.clear() }
        XCTAssertEqual(AppDelegate.foregroundPresentationOptions(for: relayAlert, identifier: PaykitWakePush.collapseId, isRemote: true), [])
        XCTAssertEqual(AppDelegate.foregroundPresentationOptions(for: relayAlert, identifier: "local", isRemote: false), [.banner, .badge, .sound])
    }

    func testANudgeAlsoEndsTheFeedsWaitForNewEvents() {
        let wakes = OSAllocatedUnfairLock(initialState: 0)
        let nudge = PaykitFeedNudge(wakeFeed: { wakes.withLock { $0 += 1 } })

        nudge.nudge()

        XCTAssertEqual(wakes.withLock { $0 }, 1)
    }

    func testANudgeEndsAWaitUnderWayOrTheNextOne() async throws {
        let nudge = PaykitFeedNudge()
        let waiting = Task { try await nudge.wait(upTo: .seconds(60)) }
        // A nudge before the wait registered is kept for it, so either order ends it.
        nudge.nudge()
        try await waiting.value

        nudge.nudge()
        try await nudge.wait(upTo: .seconds(60))
    }

    func testAReceiveClearsANudgeItReadsAndTheWaitRunsItsTime() async throws {
        let nudge = PaykitFeedNudge()
        let slept = OSAllocatedUnfairLock(initialState: false)
        nudge.nudge()
        nudge.clear()

        try await nudge.wait(upTo: .seconds(30)) { _ in slept.withLock { $0 = true } }

        XCTAssertTrue(slept.withLock { $0 })
    }

    func testACancelledWaitThrows() async {
        let nudge = PaykitFeedNudge()
        let waiting = Task { try await nudge.wait(upTo: .seconds(60)) }
        waiting.cancel()

        do {
            try await waiting.value
            XCTFail("A cancelled wait ends as a sleep does")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
    }
}
