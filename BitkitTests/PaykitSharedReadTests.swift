@testable import Bitkit
import os
import XCTest

final class PaykitSharedReadTests: XCTestCase {
    private final class Wallet {}

    private struct ReadFailed: Error {}

    private let reads = OSAllocatedUnfairLock(initialState: 0)

    private var readCount: Int {
        reads.withLock { $0 }
    }

    /// The number of this read.
    private func next() -> Int {
        reads.withLock { count in
            count += 1
            return count
        }
    }

    func testAnAnswerIsKeptForAllUntilItExpires() async throws {
        let (shared, wallet) = (PaykitSharedRead<Int>(), Wallet())
        let ends = AsyncStream<Void>.makeStream()
        let read: @Sendable () async -> Int = { [self] in
            let count = next()
            for await _ in ends.stream {}
            return count
        }
        async let list = shared.value(of: wallet, read)
        async let bell = shared.value(of: wallet, read)
        try await Task.sleep(for: .milliseconds(100))
        ends.continuation.finish()

        let together = try await [list, bell]
        XCTAssertEqual(together, [1, 1])
        let later = try await shared.value(of: wallet, read)
        XCTAssertEqual(later, 1)

        shared.expire()
        let afterwards = try await shared.value(of: wallet, read)
        XCTAssertEqual(afterwards, 2)
        XCTAssertEqual(readCount, 2)
    }

    func testAReadThatBeganBeforeAChangeAnswersOnlyThoseWhoWaitForIt() async throws {
        let (shared, wallet) = (PaykitSharedRead<Int>(), Wallet())
        let ends = AsyncStream<Void>.makeStream()
        let waiting = Task {
            try await shared.value(of: wallet) { [self] in
                let count = next()
                for await _ in ends.stream {}
                return count
            }
        }
        while readCount == 0 {
            await Task.yield()
        }

        shared.expire()
        let afterwards = try await shared.value(of: wallet) { [self] in next() }
        XCTAssertEqual(afterwards, 2)

        ends.continuation.finish()
        let before = try await waiting.value
        XCTAssertEqual(before, 1)
        let kept = try await shared.value(of: wallet) { [self] in next() }
        XCTAssertEqual(kept, 2, "The older answer came last and isn't kept")
    }

    func testAnErrorOrAnAnswerThatLeavesSomethingOutIsNotKept() async throws {
        let (shared, wallet) = (PaykitSharedRead<Int> { $0 > 1 }, Wallet())
        do {
            _ = try await shared.value(of: wallet) { throw ReadFailed() }
            XCTFail("The error is told")
        } catch is ReadFailed {}

        for expected in [1, 2, 2] {
            let answer = try await shared.value(of: wallet) { [self] in next() }
            XCTAssertEqual(answer, expected)
        }
    }

    /// Nothing tells how long before that it began.
    func testAnAnswerFromBeforeTheClockWasSetBackSaysNothingOfALaterDeadline() async throws {
        let (shared, wallet) = (PaykitSharedRead<Int>(), Wallet())
        func asked(at seconds: TimeInterval, since deadline: TimeInterval? = nil) async throws -> (value: Int, began: Date) {
            try await shared.timed(
                of: wallet, since: deadline.map(Date.init(timeIntervalSince1970:)), now: Date(timeIntervalSince1970: seconds)
            ) { [self] in next() }
        }
        _ = try await asked(at: 1000)
        for seconds in [500, 700, 1100] as [TimeInterval] {
            let kept = try await asked(at: seconds)
            XCTAssertEqual(kept.value, 1)
            XCTAssertLessThan(kept.began, Date(timeIntervalSince1970: 500), "Asked at \(seconds)")
        }

        let new = try await asked(at: 1200, since: 400)
        XCTAssertEqual(new.value, 2)
        XCTAssertEqual(new.began, Date(timeIntervalSince1970: 1200))
    }

    func testAnAnswerWhoseReadTheClockWasSetBackDuringSaysNothingOfALaterDeadline() async throws {
        let (shared, wallet) = (PaykitSharedRead<Int>(), Wallet())
        let clock = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 1000))
        for (end, began) in [(500, .distantPast), (600, Date(timeIntervalSince1970: 500))] as [(TimeInterval, Date)] {
            let answer = try await shared.timed(of: wallet, now: clock.withLock { $0 }) { [self] in
                clock.withLock { $0 = Date(timeIntervalSince1970: end) }
                return next()
            }
            XCTAssertEqual(answer.began, began, "Ended at \(end)")
            let later = try await shared.timed(of: wallet, now: Date(timeIntervalSince1970: 2000)) { [self] in next() }
            XCTAssertEqual(later.value, answer.value)
            XCTAssertEqual(later.began, began, "Ended at \(end), and asked for once the clock is past its beginning")
            shared.expire()
        }
    }

    func testAnotherWalletNeverGetsAKeptAnswer() async throws {
        let shared = PaykitSharedRead<Int>()
        var wallet = Wallet()
        for expected in 1 ... 20 {
            let answer = try await shared.value(of: wallet) { [self] in next() }
            XCTAssertEqual(answer, expected)
            // Can be at the address of the one before.
            wallet = Wallet()
        }
    }
}
