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

    /// A contact who can't be reached holds up the end of a pass, but not the list another contact waits for.
    func testAPassThatTakesLongHoldsUpNoOther() async throws {
        let passes = PaykitSendPasses(screenReads: PaykitScreenReads(), patience: .milliseconds(100))
        let holds = AsyncStream<Void>.makeStream()
        let ended = OSAllocatedUnfairLock(initialState: 0)
        let asks = passes.start()
        let running = Task { [flushes] in
            await passes.run(asks) {
                let isFirst = flushes.withLock { count in
                    count += 1
                    return count == 1
                }
                if isFirst {
                    // Like a Paykit call, this goes on when its task is cancelled.
                    await Task { for await _ in holds.stream {} }.value
                }
                ended.withLock { $0 += 1 }
            }
        }

        passes.ask()
        try await waitUntil { flushCount == 1 }
        passes.ask()
        try await waitUntil { flushCount == 2 && ended.withLock { $0 } == 1 }

        running.cancel()
        let closed: Void? = await withDeadline(.seconds(3)) { await running.value }
        XCTAssertNotNil(closed, "The close of the wallet waits for no contact")
        XCTAssertEqual(ended.withLock { $0 }, 1)
        XCTAssertEqual(flushCount, 2)
        holds.continuation.finish()
    }

    /// While contacts can't be reached, each pass takes long, and one is asked for again and again.
    func testAPassIsGivenUpAfterItsLimitSoThatPassesDontPileUp() async throws {
        let passes = PaykitSendPasses(screenReads: PaykitScreenReads(), patience: .milliseconds(20), limit: .milliseconds(300))
        let holds = AsyncStream<Void>.makeStream()
        let givenUp = OSAllocatedUnfairLock(initialState: 0)
        let asks = passes.start()
        let running = Task { [flushes] in
            await passes.run(asks) {
                flushes.withLock { $0 += 1 }
                await withTaskCancellationHandler {
                    // Like a Paykit call, this goes on when its task is cancelled.
                    await Task { for await _ in holds.stream {} }.value
                } onCancel: {
                    givenUp.withLock { $0 += 1 }
                }
            }
        }

        for count in 1 ... 3 {
            passes.ask()
            try await waitUntil { flushCount == count }
        }
        try await waitUntil { givenUp.withLock { $0 } == 3 }

        passes.ask()
        try await waitUntil { flushCount == 4 }
        holds.continuation.finish()
        running.cancel()
        await running.value
    }

    func testOnlyAReadWithNewsOrOneThatIsWaitedForStartsAPass() async throws {
        let passes = PaykitSendPasses(screenReads: PaykitScreenReads())
        let asks = passes.start()
        let running = Task { [flushes] in await passes.run(asks) { flushes.withLock { $0 += 1 } } }
        func read(_ generation: UInt64, _ sequence: UInt64, passes count: Int, line: UInt = #line) async throws {
            passes.feedWasRead(to: .init(generation: generation, sequence: sequence))
            try await waitUntil({ flushCount == count }, line: line)
            try await Task.sleep(for: .milliseconds(50))
            XCTAssertEqual(flushCount, count, line: line)
        }

        try await read(1, 5, passes: 1)
        try await read(1, 5, passes: 1)
        try await read(1, 6, passes: 2)
        try await read(2, 6, passes: 3)
        passes.askAfterRead()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(flushCount, 3, "The read comes first")
        try await read(2, 6, passes: 4)
        try await read(2, 6, passes: 4)
        running.cancel()
        await running.value

        // The next wallet's feed.
        let next = passes.start()
        let runningNext = Task { [flushes] in await passes.run(next) { flushes.withLock { $0 += 1 } } }
        try await read(2, 6, passes: 5)
        runningNext.cancel()
        await runningNext.value
    }

    /// What one pass leaves, such as for a contact who couldn't be reached, the next tries again.
    func testThePausesGrowAndStartOverOnceAPassIsAskedFor() async throws {
        let pauses = OSAllocatedUnfairLock(initialState: [Duration]())
        let end = OSAllocatedUnfairLock<AsyncStream<Void>.Continuation?>(initialState: nil)
        let passes = PaykitSendPasses(screenReads: PaykitScreenReads(), sleep: { pause in
            let (ends, continuation) = AsyncStream<Void>.makeStream()
            end.withLock { $0 = continuation }
            pauses.withLock { $0.append(pause) }
            for await _ in ends {
                return
            }
            try Task.checkCancellation()
        })
        let asks = passes.start()
        let running = Task { [flushes] in await passes.run(asks) { flushes.withLock { $0 += 1 } } }
        let minutes = [1, 2, 4, 5, 5].map { Duration.seconds($0 * 60) }

        passes.ask()
        for count in 1 ... 5 {
            try await waitUntil { pauses.withLock { $0.count } == count }
            XCTAssertEqual(flushCount, count)
            if count < 5 {
                end.withLock { $0 }?.yield()
            }
        }
        XCTAssertEqual(pauses.withLock { $0 }, minutes)

        passes.ask()
        try await waitUntil { pauses.withLock { $0.count } == 6 }
        XCTAssertEqual(flushCount, 6)
        XCTAssertEqual(pauses.withLock { $0 }, minutes + [.seconds(60)])
        running.cancel()
        await running.value
    }

    /// A contact who can't be reached holds up the end of a pass, but not what shows of the messages to the others.
    func testWhatAPassSentIsFollowedWhileItWaitsForTheRest() async throws {
        let follows = OSAllocatedUnfairLock(initialState: 0)
        let holds = AsyncStream<Void>.makeStream()
        let pass = Task { [flushes] in
            try await PaykitSendPasses.sendAll(every: .milliseconds(20), partSent: { follows.withLock { $0 += 1 } }) {
                flushes.withLock { $0 += 1 }
                for await _ in holds.stream {}
            }
        }

        try await waitUntil { follows.withLock { $0 } >= 3 }
        XCTAssertEqual(flushCount, 1)
        holds.continuation.finish()
        try await pass.value

        let ended = follows.withLock { $0 }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(follows.withLock { $0 }, ended, "Nothing goes on after the pass")
        XCTAssertEqual(flushCount, 1)
    }

    func testAPassEndsWithAFailureOrOnceTheWalletCloses() async {
        for closes in [false, true] {
            let follows = OSAllocatedUnfairLock(initialState: 0)
            let pass = Task {
                try await PaykitSendPasses.sendAll(every: .milliseconds(20), partSent: { follows.withLock { $0 += 1 } }) {
                    guard closes else { throw URLError(.notConnectedToInternet) }
                    try await Task.sleep(for: .seconds(60))
                }
            }
            if closes {
                pass.cancel()
            }

            let result = await pass.result

            XCTAssertThrowsError(try result.get()) { XCTAssertEqual($0 is CancellationError, closes) }
            let ended = follows.withLock { $0 }
            try? await Task.sleep(for: .milliseconds(100))
            XCTAssertEqual(follows.withLock { $0 }, ended)
        }
    }

    func testTheFeedWaitsForTheListsOfAWalletButNotForThoseThatStillShowIt() async throws {
        let screens = PaykitScreenReads(limit: .seconds(30))
        screens.start()
        func areShown() -> OSAllocatedUnfairLock<Bool> {
            let isOver = OSAllocatedUnfairLock(initialState: false)
            Task {
                await screens.areShown()
                isOver.withLock { $0 = true }
            }
            return isOver
        }
        screens.readEnded(screens.change, hasLists: true)
        NotificationCenter.default.post(name: PaykitWalletRequests.changedNotification, object: nil)
        let shown = areShown()
        await eventually("they show what they had") { shown.withLock { $0 } }

        let earlier = screens.change
        screens.identityLeaves()
        NotificationCenter.default.post(name: PaykitWalletRequests.changedNotification, object: nil)
        screens.readEnded(earlier, hasLists: true)
        let next = areShown()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(next.withLock { $0 }, "That was another identity's")
        screens.readEnded(screens.change)
        await eventually("they were read") { next.withLock { $0 } }
    }

    /// A list on the screen reads first what changed. One that never ends its read holds up nothing.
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
