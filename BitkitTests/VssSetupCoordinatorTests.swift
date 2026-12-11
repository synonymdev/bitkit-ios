@testable import Bitkit
import XCTest

final class VssSetupCoordinatorTests: XCTestCase {
    private struct SetupFailed: Error {}

    private actor Counter {
        private(set) var value = 0

        func increment() {
            value += 1
        }
    }

    /// A setup held in flight until `release()`. A reset cancels it: it then fails with a cancellation, as the timeout
    /// around the client setup does, unless it `finishesWhenCancelled` like a library call that cannot be stopped.
    private struct HeldSetup {
        let entered: AsyncStream<Void>
        let release: () -> Void
        let action: @Sendable () async throws -> Void
        /// How many times the action ended because its task was cancelled.
        let cancellations = Counter()

        init(counter: Counter, finishesWhenCancelled: Bool = false, failure: Error? = nil) {
            let (entered, enter) = AsyncStream<Void>.makeStream()
            let (released, release) = AsyncStream<Void>.makeStream()
            self.entered = entered
            self.release = { release.yield() }
            action = { [cancellations] in
                await counter.increment()
                enter.yield()
                if finishesWhenCancelled {
                    await Task {
                        for await _ in released {
                            break
                        }
                    }.value
                } else {
                    for await _ in released {
                        break
                    }
                    if Task.isCancelled {
                        await cancellations.increment()
                        throw CancellationError()
                    }
                }
                if let failure {
                    throw failure
                }
            }
        }
    }

    /// The task's result, or nil with a failure recorded when it has none within ten seconds.
    private func boundedResult(
        of task: Task<Void, Error>,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async -> Result<Void, Error>? {
        let finished = expectation(description: "The call returned")
        Task {
            _ = await task.result
            finished.fulfill()
        }
        guard await XCTWaiter().fulfillment(of: [finished], timeout: 10) == .completed else {
            XCTFail("The call did not return within ten seconds", file: file, line: line)
            return nil
        }
        return await task.result
    }

    /// Waits for the stream's first value, for at most ten seconds.
    private func waitForFirstValue(of stream: AsyncStream<Void>, file: StaticString = #filePath, line: UInt = #line) async {
        let arrived = await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                for await _ in stream {
                    return true
                }
                return false
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: 10_000_000_000)
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
        XCTAssertTrue(arrived, "The setup did not start within ten seconds", file: file, line: line)
    }

    func testACompletedSetupIsNotRunAgain() async throws {
        let coordinator = VssSetupCoordinator()
        let setups = Counter()

        try await coordinator.awaitSetup { await setups.increment() }
        try await coordinator.awaitSetup { await setups.increment() }

        let count = await setups.value
        XCTAssertEqual(count, 1)
    }

    func testASetupThatFinishesAfterAResetIsNotMarkedCompleted() async throws {
        let coordinator = VssSetupCoordinator()
        let setups = Counter()
        let held = HeldSetup(counter: setups, finishesWhenCancelled: true)

        // The wiped wallet's setup is still running when the client is reset.
        let staleSetup = Task { try await coordinator.awaitSetup(setupAction: held.action) }
        await waitForFirstValue(of: held.entered)
        await coordinator.reset()
        held.release()

        do {
            try await staleSetup.value
            XCTFail("A call that waited on the superseded setup must not go on to use its client")
        } catch {
            XCTAssertTrue(error is VssSetupSupersededError)
        }
        // The next call sets the client up again, for the wallet in use now.
        try await coordinator.awaitSetup { await setups.increment() }
        let count = await setups.value
        XCTAssertEqual(count, 2)
    }

    func testASetupCancelledByAResetFailsAsSupersededForItsOwnerAndItsWaiter() async throws {
        let coordinator = VssSetupCoordinator()
        let setups = Counter()
        let held = HeldSetup(counter: setups)

        let owner = Task { try await coordinator.awaitSetup(setupAction: held.action) }
        await waitForFirstValue(of: held.entered)
        let waiter = Task { try await coordinator.awaitSetup { await setups.increment() } }
        // Bounded: the waiter has reached the setup in progress once the actor is free again.
        for _ in 0 ..< 1000 {
            await Task.yield()
        }
        // The reset cancels the held setup, which ends with a CancellationError without being released.
        await coordinator.reset()

        let ownerResultInTime = await boundedResult(of: owner)
        // Only so that a setup the reset failed to cancel ends too, and the test fails below instead of hanging.
        held.release()
        guard let ownerResult = ownerResultInTime, let waiterResult = await boundedResult(of: waiter) else { return }
        let cancellations = await held.cancellations.value
        XCTAssertEqual(cancellations, 1, "The reset must cancel the setup in flight")
        XCTAssertThrowsError(try ownerResult.get()) { XCTAssertTrue($0 is VssSetupSupersededError, "\($0)") }
        let count = await setups.value
        // A waiter that arrived only after the reset ran its own setup instead.
        if count == 1 {
            XCTAssertThrowsError(try waiterResult.get()) { XCTAssertTrue($0 is VssSetupSupersededError, "\($0)") }
        } else {
            XCTAssertNoThrow(try waiterResult.get())
        }
    }

    func testASetupThatFailsWithNoResetFailsWithItsOwnErrorForItsOwnerAndItsWaiter() async throws {
        let coordinator = VssSetupCoordinator()
        let setups = Counter()
        let held = HeldSetup(counter: setups, failure: SetupFailed())

        let owner = Task { try await coordinator.awaitSetup(setupAction: held.action) }
        await waitForFirstValue(of: held.entered)
        let waiter = Task { try await coordinator.awaitSetup { await setups.increment() } }
        // Bounded: the waiter has reached the setup in progress once the actor is free again.
        for _ in 0 ..< 1000 {
            await Task.yield()
        }
        held.release()

        guard let ownerResult = await boundedResult(of: owner), let waiterResult = await boundedResult(of: waiter) else { return }
        // A failure that is not from a reset keeps its error: reported as superseded it would be retried for ever.
        XCTAssertThrowsError(try ownerResult.get()) { XCTAssertTrue($0 is SetupFailed, "\($0)") }
        let countAfterFailure = await setups.value
        // A waiter that arrived only after the failure ran its own setup instead.
        if countAfterFailure == 1 {
            XCTAssertThrowsError(try waiterResult.get()) { XCTAssertTrue($0 is SetupFailed, "\($0)") }
            // The failed setup is not kept: the next call sets up again.
            try await coordinator.awaitSetup { await setups.increment() }
            let count = await setups.value
            XCTAssertEqual(count, 2)
        } else {
            XCTAssertNoThrow(try waiterResult.get())
        }
    }

    func testACancelledCallWithNoResetIsNotReportedAsSuperseded() async throws {
        let coordinator = VssSetupCoordinator()
        let setups = Counter()
        let held = HeldSetup(counter: setups)

        let owner = Task { try await coordinator.awaitSetup(setupAction: held.action) }
        await waitForFirstValue(of: held.entered)
        // Cancelling the caller does not cancel the setup, which other callers share.
        owner.cancel()
        held.release()

        guard let ownerResult = await boundedResult(of: owner) else { return }
        XCTAssertNoThrow(try ownerResult.get())
        let cancellations = await held.cancellations.value
        XCTAssertEqual(cancellations, 0)
        // The setup completed, so it is not run again.
        try await coordinator.awaitSetup { await setups.increment() }
        let count = await setups.value
        XCTAssertEqual(count, 1)
    }

    func testACallWaitingOnASetupThatAResetSupersedesFails() async throws {
        let coordinator = VssSetupCoordinator()
        let setups = Counter()
        let held = HeldSetup(counter: setups)

        let first = Task { try await coordinator.awaitSetup(setupAction: held.action) }
        await waitForFirstValue(of: held.entered)
        let waiter = Task { try await coordinator.awaitSetup { await setups.increment() } }
        // Let the waiter reach the setup in progress.
        for _ in 0 ..< 100 {
            await Task.yield()
        }
        await coordinator.reset()
        held.release()

        let firstResult = await first.result
        let waiterResult = await waiter.result
        XCTAssertThrowsError(try firstResult.get())
        // Either it waited on the superseded setup and failed, or it arrived after the reset and ran its own.
        let count = await setups.value
        if count == 1 {
            XCTAssertThrowsError(try waiterResult.get()) { XCTAssertTrue($0 is VssSetupSupersededError) }
        } else {
            XCTAssertNoThrow(try waiterResult.get())
        }
    }

    func testAFailedSetupThatAResetSupersededDoesNotUndoTheNextSetup() async throws {
        let coordinator = VssSetupCoordinator()
        let setups = Counter()
        let (entered, enter) = AsyncStream<Void>.makeStream()
        let (released, release) = AsyncStream<Void>.makeStream()

        let failing = Task {
            try await coordinator.awaitSetup {
                enter.yield()
                // Held in a task of its own: the reset cancels the setup's task, and the failure has to land after
                // the newer setup completed.
                await Task {
                    for await _ in released {
                        break
                    }
                }.value
                throw SetupFailed()
            }
        }
        await waitForFirstValue(of: entered)
        await coordinator.reset()
        try await coordinator.awaitSetup { await setups.increment() }
        release.yield()
        let failingResult = await failing.result
        // Its own failure is reported as superseded, which the caller retries.
        XCTAssertThrowsError(try failingResult.get()) { XCTAssertTrue($0 is VssSetupSupersededError, "\($0)") }

        // The newer setup is still the completed one.
        try await coordinator.awaitSetup { await setups.increment() }
        let count = await setups.value
        XCTAssertEqual(count, 1)
    }

    func testAResetLetsTheNextCallSetUpAgain() async throws {
        let coordinator = VssSetupCoordinator()
        let setups = Counter()
        try await coordinator.awaitSetup { await setups.increment() }

        await coordinator.reset()
        try await coordinator.awaitSetup { await setups.increment() }

        let count = await setups.value
        let generation = await coordinator.generation
        XCTAssertEqual(count, 2)
        XCTAssertEqual(generation, 1)
    }
}
