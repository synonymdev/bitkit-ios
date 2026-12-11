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

        init(counter: Counter, finishesWhenCancelled: Bool = false) {
            let (entered, enter) = AsyncStream<Void>.makeStream()
            let (released, release) = AsyncStream<Void>.makeStream()
            self.entered = entered
            self.release = { release.yield() }
            action = {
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
                    try Task.checkCancellation()
                }
            }
        }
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

        let ownerResult = await owner.result
        let waiterResult = await waiter.result
        XCTAssertThrowsError(try ownerResult.get()) { XCTAssertTrue($0 is VssSetupSupersededError, "\($0)") }
        let count = await setups.value
        // A waiter that arrived only after the reset ran its own setup instead.
        if count == 1 {
            XCTAssertThrowsError(try waiterResult.get()) { XCTAssertTrue($0 is VssSetupSupersededError, "\($0)") }
        } else {
            XCTAssertNoThrow(try waiterResult.get())
        }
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
