@testable import Bitkit
import XCTest

@MainActor
final class PaykitAwaitedPaymentsTests: XCTestCase {
    /// Whether a list that asked now was let through.
    private final class Asked {
        var isThrough = false
    }

    private func ask(_ awaited: PaykitAwaitedPayments) -> Asked {
        let asked = Asked()
        Task {
            await awaited.areMade()
            asked.isThrough = true
        }
        return asked
    }

    /// Long enough for a list that doesn't wait.
    private func pause() async throws {
        try await Task.sleep(for: .milliseconds(100))
    }

    func testAListWaitsUntilThePassAfterARequestCameHasEnded() async throws {
        let awaited = PaykitAwaitedPayments(limit: .seconds(60))
        await awaited.during {}
        let before = ask(awaited)
        await eventually { before.isThrough }

        XCTAssertFalse(awaited.isAnyAwaited)
        awaited.expect()
        XCTAssertTrue(awaited.isAnyAwaited)
        let list = ask(awaited)
        // This one can have asked for the requests before the second one came.
        await awaited.during { awaited.expect() }
        try await pause()
        XCTAssertFalse(list.isThrough)

        await awaited.during {}
        await eventually { list.isThrough }
        let after = ask(awaited)
        await eventually { after.isThrough }
    }

    func testAListWaitsWhileAPassHasSomethingToPay() async throws {
        let awaited = PaykitAwaitedPayments(limit: .seconds(60))
        let (paid, end) = AsyncStream<Void>.makeStream()
        let pass = Task {
            await awaited.during {
                awaited.pays(true)
                for await _ in paid {}
            }
        }
        try await pause()
        let list = ask(awaited)
        try await pause()
        XCTAssertFalse(list.isThrough)

        end.finish()
        await pass.value
        await eventually { list.isThrough }
    }

    func testAListWaitsOnlyForAWhileAlsoWhenMoreRequestsCome() async throws {
        let awaited = PaykitAwaitedPayments(limit: .milliseconds(500))
        awaited.expect()
        let list = ask(awaited)
        try await pause()
        XCTAssertFalse(list.isThrough)
        await eventually { list.isThrough }

        // No pass has ended since.
        awaited.expect()
        let next = ask(awaited)
        await eventually(timeout: .milliseconds(300)) { next.isThrough }
    }

    func testNoListWaitsOnceNothingIsAwaitedAnyMoreThoughThePassGoesOn() async {
        let awaited = PaykitAwaitedPayments(limit: .seconds(60))
        awaited.expect()
        let list = ask(awaited)
        await awaited.during {
            awaited.expect()
            awaited.pays(true)
            awaited.end()
        }

        await eventually { list.isThrough }
        let next = ask(awaited)
        await eventually { next.isThrough }
    }

    func testAllWhoAskForAReadThatWaitsGetOne() async throws {
        let (made, end) = AsyncStream<Void>.makeStream()
        let read = PaykitReadAfterPayments { for await _ in made {} }
        var reads = 0
        for _ in 0 ..< 3 {
            read.run { reads += 1 }
        }
        try await pause()
        XCTAssertEqual(reads, 0)

        end.finish()
        await eventually { reads > 0 }
        XCTAssertEqual(reads, 1)

        read.run { reads += 1 }
        await eventually { reads == 2 }
    }
}
