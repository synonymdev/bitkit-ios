@testable import Bitkit
import BitkitCore
import XCTest

final class OnchainEffectsRouterTests: XCTestCase {
    private let log = RouterLog()
    private let clock = RouterClock()

    private func makeRouter() -> OnchainEffectsRouter {
        let log = log, clock = clock
        return OnchainEffectsRouter(
            actions: OnchainEffectsRouter.Actions(
                settle: { await log.run("settle", $0) },
                refreshBalance: { await log.run("balance") },
                refreshReceiveAddress: { await log.run("receive", $0) },
                replacePaidContactAddresses: { await log.run("paid", $0) },
                replaceUsedContactAddresses: { await log.run("used") },
                reconcilePaykit: { await log.run("reconcile") },
                notice: { await log.run("notice \($0)") }
            ),
            now: { clock.now },
            sleep: { await clock.sleep($0) }
        )
    }

    func testAThousandEventsAskOnceForEverything() async {
        let router = makeRouter()
        for index in 0 ..< 1000 {
            router.effects.listed("\(index)", true, false, ["address \(index)"])
        }
        await clock.advance(0.25)
        XCTAssertEqual(log.sorted, ["balance", "paid", "receive", "reconcile", "settle"])
        XCTAssertEqual(log.values("settle").first?.count, 1000)
        XCTAssertEqual(log.values("paid").first?.count, 1000)
    }

    func testTheCollectedWorkWaitsForAQuietMomentAndTwoSecondsAtMost() async {
        let router = makeRouter()
        router.effects.unlisted("a")
        await clock.advance(0.2)
        router.effects.unlisted("b")
        await clock.advance(0.2)
        XCTAssertEqual(log.calls, [])
        await clock.advance(0.05)
        XCTAssertEqual(log.count("balance"), 1)

        for _ in 0 ..< 19 {
            router.effects.unlisted("c")
            await clock.advance(0.1)
        }
        XCTAssertEqual(log.count("balance"), 1)
        router.effects.unlisted("c")
        await clock.advance(0.1)
        XCTAssertEqual(log.count("balance"), 2)
    }

    func testHistoryAsksForUsedContactAddressesOnceAndReconcilesNothing() async {
        let router = makeRouter()
        router.effects.listed("a", true, true, ["address a"])
        router.effects.listed("b", true, true, ["address b"])
        await clock.advance(0.25)
        XCTAssertEqual(log.sorted, ["balance", "receive", "settle", "used"])
        XCTAssertEqual(log.values("receive"), [["address a", "address b"]])
    }

    func testAnUnlistedTransactionAlwaysAsksForTheBalance() async {
        let router = makeRouter()
        router.effects.unlisted("a")
        await clock.advance(0.25)
        XCTAssertEqual(log.sorted, ["balance", "reconcile", "settle", "used"])
    }

    func testASyncWithoutEventsSettlesAndReadsTheBalance() async {
        let router = makeRouter()
        router.requestSettle()
        await clock.advance(0.25)
        XCTAssertEqual(log.sorted, ["balance", "settle"])
    }

    func testASettleThatWaitsHoldsBackNothingAndRunsOnceMoreAfterwards() async {
        let hold = Hold()
        log.holds["settle"] = hold
        let router = makeRouter()
        router.effects.listed("a", false, false, [])
        await clock.advance(0.25)
        await hold.waitUntilReached()
        for txid in ["b", "c"] {
            router.effects.listed(txid, false, false, [])
            router.effects.notice(.received(txid: txid, sats: 1))
            await clock.advance(0.25)
        }
        XCTAssertEqual(log.count("balance"), 3)
        XCTAssertEqual(log.calls.filter { $0.hasPrefix("notice") }.count, 2)
        XCTAssertEqual(log.values("settle"), [["a"]])
        log.holds = [:]
        hold.release()
        await clock.settle()
        XCTAssertEqual(log.values("settle"), [["a"], ["b", "c"]])
    }

    func testNoticesKeepTheirOrderAndDoNotWaitForTheQuietMoment() async {
        let router = makeRouter()
        let notices = (0 ..< 20).map { OnchainEventNotice.received(txid: "\($0)", sats: 1) }
        for notice in notices {
            router.effects.notice(notice)
        }
        await clock.settle()
        XCTAssertEqual(log.calls, notices.map { "notice \($0)" })
    }

    // MARK: - With the pump

    func testADrainEndsWhileASettleWaitsForABroadcast() async throws {
        let hold = Hold()
        log.holds["settle"] = hold
        let router = makeRouter()
        let activities = FakeActivityStore(now: Date(timeIntervalSince1970: 1_800_000_000))
        let wallet = FakeOnchainWallet(name: "wallet", log: CallLog())
        let pump = OnchainEventPump(environment: activities.environment)
        await pump.setEffects(router.effects)

        wallet.addEvents([OnchainEventPumpTests.received(1)])
        try await pump.drain(wallet, walletIndex: 0)
        await clock.advance(0.25)
        await hold.waitUntilReached()
        wallet.addEvents([OnchainEventPumpTests.received(2)])
        let result = try await pump.drain(wallet, walletIndex: 0)
        XCTAssertEqual(result.applied, 1)
        XCTAssertTrue(wallet.pendingEvents.isEmpty)
        await clock.advance(0.25)
        XCTAssertEqual(log.values("settle"), [[OnchainEventPumpTests.txid(1)]])
        XCTAssertEqual(log.calls.filter { $0.hasPrefix("notice") }.count, 2)
        hold.release()
    }

    /// Repeated, replaced, evicted and listed again, in any order and across restarts of the app.
    func testNoSequenceOfEventsTellsAPaymentTwice() async throws {
        for seed in 0 ..< 60 {
            var generator = EventGenerator(seed: UInt64(seed))
            let log = RouterLog()
            let activities = FakeActivityStore(now: Date(timeIntervalSince1970: 1_800_000_000))
            let wallet = FakeOnchainWallet(name: "wallet", log: CallLog())
            var pump = OnchainEventPump(environment: activities.environment)
            let effects = OnchainEventEffects(notice: { notice in
                if case let .received(txid, _) = notice {
                    log.add(txid)
                }
            })
            for _ in 0 ..< 25 {
                let number = Int.random(in: 1 ... 4, using: &generator)
                let event: OnchainWalletEvent = switch Int.random(in: 0 ..< 6, using: &generator) {
                case 0, 1: OnchainEventPumpTests.received(number, history: Bool.random(using: &generator))
                case 2: OnchainEventPumpTests.confirmed(number)
                case 3: OnchainEventPumpTests.reorged(number)
                case 4: OnchainEventPumpTests.evicted(number)
                default: OnchainEventPumpTests.replaced(number, by: [number % 4 + 1])
                }
                wallet.addEvents([event])
                if Int.random(in: 0 ..< 4, using: &generator) == 0 {
                    pump = OnchainEventPump(environment: activities.environment)
                }
                if Bool.random(using: &generator) {
                    await pump.setEffects(effects)
                    _ = try await pump.drain(wallet, walletIndex: 0)
                }
            }
            XCTAssertEqual(log.calls.count, Set(log.calls).count, "seed \(seed)")
        }
    }

    // MARK: - Contacts

    func testAContactIsSetBeforeTheNoticeAndAStuckOneIsWaitedForOnce() async {
        let attribution = await OnchainContactAttribution(limit: .milliseconds(200))
        await attribution.run { [log] in await log.run("contact") }
        XCTAssertEqual(log.count("contact"), 1)

        let hold = Hold()
        let began = Date()
        for _ in 0 ..< 20 {
            await attribution.run { await hold.wait() }
        }
        XCTAssertLessThan(Date().timeIntervalSince(began), 2)
        hold.release()
    }
}

final class RouterLog: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [(call: String, value: Set<String>)] = []
    private var held: [String: Hold] = [:]

    var holds: [String: Hold] {
        get { lock.withLock { held } }
        set { lock.withLock { held = newValue } }
    }

    var calls: [String] {
        lock.withLock { entries.map(\.call) }
    }

    var sorted: [String] {
        calls.sorted()
    }

    func count(_ call: String) -> Int {
        calls.filter { $0 == call }.count
    }

    func values(_ call: String) -> [Set<String>] {
        lock.withLock { entries.filter { $0.call == call }.map(\.value) }
    }

    func add(_ call: String) {
        lock.withLock { entries.append((call, [])) }
    }

    func run(_ call: String, _ value: Set<String> = []) async {
        lock.withLock { entries.append((call, value)) }
        await holds[call]?.wait()
    }
}

/// Time that moves only when a test moves it, for work that runs off the main actor.
final class RouterClock: @unchecked Sendable {
    private let lock = NSLock()
    private var time = Date(timeIntervalSince1970: 1_700_000_000)
    private var sleepers: [(deadline: Date, continuation: CheckedContinuation<Void, Never>)] = []

    var now: Date {
        lock.withLock { time }
    }

    func sleep(_ seconds: TimeInterval) async {
        await withCheckedContinuation { continuation in
            lock.withLock { sleepers.append((time.addingTimeInterval(seconds), continuation)) }
        }
    }

    /// Long enough for work of a few hops to come to rest on other threads.
    func settle() async {
        try? await Task.sleep(for: .milliseconds(60))
    }

    func advance(_ seconds: TimeInterval) async {
        await settle()
        let due = lock.withLock {
            time = time.addingTimeInterval(seconds + 0.000_001)
            let due = sleepers.filter { $0.deadline <= time }
            sleepers.removeAll { $0.deadline <= time }
            return due
        }
        for sleeper in due {
            sleeper.continuation.resume()
        }
        await settle()
    }
}

/// The same events for the same seed.
struct EventGenerator: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) {
        state = seed &* 0x9E37_79B9_7F4A_7C15 &+ 1
    }

    mutating func next() -> UInt64 {
        state ^= state << 13
        state ^= state >> 7
        state ^= state << 17
        return state
    }
}
