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
        let passes = PaykitSendPasses()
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
}
