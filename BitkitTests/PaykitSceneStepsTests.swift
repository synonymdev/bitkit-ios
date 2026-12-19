@testable import Bitkit
import Foundation
import os
import Paykit
import XCTest

final class PaykitSceneStepsTests: XCTestCase {
    private final class Events: Sendable {
        private let list = OSAllocatedUnfairLock<[String]>(initialState: [])

        func record(_ event: String) {
            list.withLock { $0.append(event) }
        }

        var all: [String] {
            list.withLock { $0 }
        }
    }

    /// Held shut until `open`, ignoring cancellation, as a Paykit call does.
    private final class Gate: Sendable {
        private let state = OSAllocatedUnfairLock<(isOpen: Bool, waiting: [CheckedContinuation<Void, Never>])>(
            initialState: (false, [])
        )

        func wait() async {
            await withCheckedContinuation { continuation in
                let resumeNow = state.withLock { state in
                    if state.isOpen {
                        return true
                    }
                    state.waiting.append(continuation)
                    return false
                }
                if resumeNow {
                    continuation.resume()
                }
            }
        }

        func open() {
            let waiting = state.withLock { state in
                state.isOpen = true
                defer { state.waiting = [] }
                return state.waiting
            }
            waiting.forEach { $0.resume() }
        }
    }

    private func steps(
        _ events: Events,
        start: @escaping @Sendable () async -> Void = {},
        shutdown: @escaping @Sendable () async -> Void = {},
        isNodeRunning: @escaping @Sendable () async -> Bool = { true }
    ) -> PaykitSceneSteps {
        PaykitSceneSteps(
            start: {
                events.record("start")
                await start()
            },
            shutdown: {
                events.record("shutdown")
                await shutdown()
            },
            isNodeRunning: isNodeRunning,
            backgroundTime: { body in
                events.record("background time")
                await body()
                events.record("background time ended")
            }
        )
    }

    func testAStartALaterSceneChangeOvertookOpensNothing() async {
        let events = Events()
        let node = Gate()
        let steps = steps(events, isNodeRunning: {
            await node.wait()
            return true
        })

        steps.changed(isActive: true)
        steps.changed(isActive: false)
        let last = steps.changed(isActive: true)
        node.open()
        await last.value

        XCTAssertEqual(events.all, ["background time", "shutdown", "shutdown", "background time ended", "start"], "Only the last return opens")
    }

    func testTheBackgroundStopsAnOpenAtOnceAndClosesItOnceItEnds() async {
        let events = Events()
        let opening = expectation(description: "opening")
        let shutDown = expectation(description: "shut down while opening")
        let open = Gate()
        let shutdowns = OSAllocatedUnfairLock(initialState: 0)
        let steps = steps(events, start: {
            opening.fulfill()
            await open.wait()
            events.record("start ended")
        }, shutdown: {
            if shutdowns.withLock({ $0 += 1; return $0 }) == 1 {
                shutDown.fulfill()
            }
        })

        steps.changed(isActive: true)
        await fulfillment(of: [opening], timeout: 5)
        let release = steps.changed(isActive: false)
        await fulfillment(of: [shutDown], timeout: 5)
        open.open()
        await release.value

        XCTAssertEqual(events.all, ["start", "background time", "shutdown", "start ended", "shutdown", "background time ended"])
    }

    func testAReturnOpensOnlyWhileTheNodeRunsAndStillCountsAsActive() async {
        let events = Events()
        let isRunning = OSAllocatedUnfairLock(initialState: false)
        let steps = steps(events, isNodeRunning: { isRunning.withLock { $0 } })

        await steps.changed(isActive: false).value
        await steps.changed(isActive: true).value
        XCTAssertEqual(events.all.filter { $0 == "start" }, [], "The node is stopped")

        // A start asked for in the foreground, such as a sign-in's, still opens: the scene is active.
        await steps.startInForeground()?.value
        XCTAssertEqual(events.all.filter { $0 == "start" }, ["start"])

        isRunning.withLock { $0 = true }
        await steps.changed(isActive: true).value
        XCTAssertEqual(events.all.filter { $0 == "start" }, ["start", "start"])
    }

    func testAStartAskedForInTheBackgroundWaitsForTheReturn() async {
        let events = Events()
        let steps = steps(events)

        await steps.changed(isActive: false).value

        XCTAssertNil(steps.startInForeground())
        XCTAssertFalse(events.all.contains("start"))
    }

    // MARK: Single runs

    private enum Loaded: Equatable {
        case body(String), close(String)
    }

    private func loadOnce(
        attempt: PaykitOpenAttempt = PaykitOpenAttempt(),
        open: @escaping (PaykitOpenAttempt) async throws -> String?
    ) async -> (PaykitWalletService.OnceResult, [Loaded]) {
        let loaded = OSAllocatedUnfairLock<[Loaded]>(initialState: [])
        let result = await PaykitWalletService.loadOnce(
            { wallet in loaded.withLock { $0.append(.body(wallet)) } },
            attempt: attempt,
            open: open,
            close: { wallet in loaded.withLock { $0.append(.close(wallet)) } }
        )
        return (result, loaded.withLock { $0 })
    }

    func testASingleRunLoadsTheWalletRunsAndClosesIt() async {
        let (result, loaded) = await loadOnce { _ in "w" }

        XCTAssertEqual(result, .done)
        XCTAssertEqual(loaded, [.body("w"), .close("w")])
    }

    func testASingleRunReportsAStoreAnotherProcessHolds() async {
        let (result, loaded) = await loadOnce { _ in throw WalletError.Storage(failure: .InUse) }

        XCTAssertEqual(result, .inUse)
        XCTAssertEqual(loaded, [])
    }

    func testASingleRunWithNothingEnrolledOrAFailedLoadOpensNothing() async {
        let (nothing, _) = await loadOnce { _ in nil }
        let (failed, _) = await loadOnce { _ in throw WalletError.Storage(failure: .Corrupt) }

        XCTAssertEqual(nothing, .notOpened)
        XCTAssertEqual(failed, .notOpened)
    }

    func testASingleRunThatAShutdownOrWipeEndedClosesWhatItLoadedAndRunsNothing() async {
        let attempt = PaykitOpenAttempt()

        let (result, loaded) = await loadOnce(attempt: attempt) { _ in
            // The sign-out or wipe ends the lifecycle's attempt while the store loads.
            attempt.end()
            return "w"
        }

        XCTAssertEqual(result, .notOpened)
        XCTAssertEqual(loaded, [.close("w")])
    }
}
