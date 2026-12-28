@testable import Bitkit
import Foundation
import os
import XCTest

/// How often a test wallet was asked to stop waiting for the user's Dispatch.
final class PaykitStopCounter: Sendable {
    private let stops = OSAllocatedUnfairLock(initialState: 0)

    var count: Int {
        stops.withLock { $0 }
    }

    func stop() {
        stops.withLock { $0 += 1 }
    }
}

final class PaykitDispatchWaitTests: XCTestCase {
    /// The pauses after which `stop` was called, of a call answered after `pauses` of them.
    private func stopsMade(
        pauses: Int,
        pays: @escaping @Sendable (_ pause: Int) -> (isRunning: Bool, changes: Int) = { _ in (false, 0) },
        screenGoneAfter: Int = .max
    ) async -> [Int] {
        let state = OSAllocatedUnfairLock(initialState: (pause: 0, stops: [Int]()))
        let wait = PaykitDispatchWait(pause: {
            let isAnswered = state.withLock { state -> Bool in
                state.pause += 1
                return state.pause > pauses
            }
            guard !isAnswered else { throw CancellationError() }
        })
        await PaykitDispatchWait.$isShown.withValue({ state.withLock { $0.pause <= screenGoneAfter } }) {
            await wait.run(
                pays: { pays(state.withLock { $0.pause }) },
                stop: { state.withLock { $0.stops.append($0.pause) } }
            )
        }
        return state.withLock { $0.stops }
    }

    func testItStopsAfterEachPauseFromTheFifthOn() async {
        let stops = await stopsMade(pauses: 8)

        XCTAssertEqual(stops, [5, 6, 7, 8])
    }

    func testItCountsAnewOnceTheAppsOwnPayReturned() async {
        let stops = await stopsMade(pauses: 16) { pause in
            switch pause {
            case ..<3: (false, 0)
            case 3 ..< 10: (true, 1)
            default: (false, 2)
            }
        }

        XCTAssertEqual(stops, [15, 16])
    }

    func testItCountsAnewAfterAPayThatRanBetweenTwoPauses() async {
        let stops = await stopsMade(pauses: 10) { pause in (false, pause < 4 ? 0 : 2) }

        XCTAssertEqual(stops, [9, 10])
    }

    func testAPayThatReturnedBeforeItIsNoReasonToWaitLonger() async {
        let stops = await stopsMade(pauses: 6) { _ in (false, 2) }

        XCTAssertEqual(stops, [5, 6])
    }

    func testItStopsNoMoreOnceTheScreenIsGone() async {
        let stops = await stopsMade(pauses: 20, screenGoneAfter: 6)

        XCTAssertEqual(stops, [5, 6])
    }
}
