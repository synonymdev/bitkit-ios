@testable import Bitkit
import os
import XCTest

final class PaykitSendPassesTests: XCTestCase {
    private let flushes = OSAllocatedUnfairLock(initialState: 0)

    private var flushCount: Int {
        flushes.withLock { $0 }
    }

    private func waitUntil(_ condition: () -> Bool, line: UInt = #line) async throws {
        for _ in 0 ..< 300 where !condition() {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(condition(), line: line)
    }

    func testAPassRunsOnlyWhenAskedForAndOnceMoreForAllThatAskDuringIt() async throws {
        let passes = PaykitSendPasses(screenReads: PaykitScreenReads())
        let holds = AsyncStream<Void>.makeStream()
        passes.ask()
        let asks = passes.start()
        let running = Task { [flushes] in
            await passes.run(asks) {
                let count = flushes.withLock { count in
                    count += 1
                    return count
                }
                if count == 1 {
                    for await _ in holds.stream {}
                }
            }
        }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(flushCount, 0, "Asked for by an earlier wallet")

        passes.ask()
        try await waitUntil { flushCount == 1 }
        for _ in 0 ..< 3 {
            passes.ask()
        }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(flushCount, 1, "One at a time")

        holds.continuation.finish()
        try await waitUntil { flushCount == 2 }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(flushCount, 2)

        running.cancel()
        await running.value
        passes.ask()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(flushCount, 2, "The wallet closed")
    }

    /// A list on the screen reads first what changed, as a flush holds the wallet. One that never ends its read holds up nothing.
    func testAPassWaitsForAListThatReadsWhatChangedButNotForLong() async throws {
        let screens = PaykitScreenReads(limit: .milliseconds(500))
        let passes = PaykitSendPasses(screenReads: screens)
        let asks = passes.start()
        let running = Task { [flushes] in await passes.run(asks) { flushes.withLock { $0 += 1 } } }
        func tell() {
            NotificationCenter.default.post(name: PaykitWalletRequests.changedNotification, object: nil)
        }
        func flushed(_ count: Int, line: UInt = #line) async throws {
            for _ in 0 ..< 300 where flushCount < count {
                try await Task.sleep(for: .milliseconds(5))
            }
            XCTAssertEqual(flushCount, count, line: line)
        }

        tell()
        passes.ask()
        try await flushed(1)

        screens.start()
        let earlier = screens.change
        tell()
        passes.ask()
        screens.readEnded(earlier)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(flushCount, 1, "That read began before the change")
        screens.readEnded(screens.change)
        try await flushed(2)

        tell()
        let start = ContinuousClock.now
        passes.ask()
        try await flushed(3)
        XCTAssertGreaterThan(ContinuousClock.now - start, .milliseconds(400))

        tell()
        passes.ask()
        screens.stop()
        try await flushed(4)
        running.cancel()
        await running.value
    }
}
