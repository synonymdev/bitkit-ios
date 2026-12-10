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

    /// A setup held in flight until `release()`; the stream also ends when the setup's task is cancelled.
    private struct HeldSetup {
        let entered: AsyncStream<Void>
        let release: () -> Void
        let action: @Sendable () async throws -> Void

        init(counter: Counter) {
            let (entered, enter) = AsyncStream<Void>.makeStream()
            let (released, release) = AsyncStream<Void>.makeStream()
            self.entered = entered
            self.release = { release.yield() }
            action = {
                await counter.increment()
                enter.yield()
                for await _ in released {
                    break
                }
            }
        }

        func waitUntilEntered() async {
            for await _ in entered {
                break
            }
        }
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
        let held = HeldSetup(counter: setups)

        // The wiped wallet's setup is still running when the client is reset.
        let staleSetup = Task { try await coordinator.awaitSetup(setupAction: held.action) }
        await held.waitUntilEntered()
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

    func testACallWaitingOnASetupThatAResetSupersedesFails() async throws {
        let coordinator = VssSetupCoordinator()
        let setups = Counter()
        let held = HeldSetup(counter: setups)

        let first = Task { try await coordinator.awaitSetup(setupAction: held.action) }
        await held.waitUntilEntered()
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
                for await _ in released {
                    break
                }
                throw SetupFailed()
            }
        }
        for await _ in entered {
            break
        }
        await coordinator.reset()
        try await coordinator.awaitSetup { await setups.increment() }
        release.yield()
        _ = await failing.result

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
