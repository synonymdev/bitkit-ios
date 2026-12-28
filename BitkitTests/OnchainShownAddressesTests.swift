@testable import Bitkit
import XCTest

/// User defaults that stay in memory.
final class MemoryDefaults: UserDefaults {
    private let lock = NSLock()
    private var values: [String: Any] = [:]

    override func object(forKey key: String) -> Any? {
        lock.withLock { values[key] }
    }

    override func set(_ value: Any?, forKey key: String) {
        lock.withLock { values[key] = value }
    }

    override func set(_ value: Int, forKey key: String) {
        lock.withLock { values[key] = value }
    }

    override func removeObject(forKey key: String) {
        lock.withLock { values[key] = nil }
    }

    override func string(forKey key: String) -> String? {
        object(forKey: key) as? String
    }

    override func data(forKey key: String) -> Data? {
        object(forKey: key) as? Data
    }
}

final class OnchainShownAddressesTests: XCTestCase {
    private var defaults: MemoryDefaults!
    private var shown: OnchainShownAddresses!

    override func setUpWithError() throws {
        defaults = MemoryDefaults()
        shown = OnchainShownAddresses(defaults: defaults)
    }

    func testNothingIsShownAtFirstAndAnEmptyAddressCountsAsNone() {
        XCTAssertEqual(shown.shown(), OnchainShown())
        defaults.set("", forKey: "onchainAddress")
        XCTAssertEqual(shown.shown().addresses, [])
    }

    private func paid(_ txid: String, _ sats: UInt64, isSeen: Bool = false) -> OnchainPaidActivity {
        OnchainPaidActivity(txid: txid, sats: sats, isSeen: isSeen)
    }

    private func take(at address: String = "a", _ txid: String, _ sats: UInt64, isSeen: Bool = false) -> UInt64 {
        shown.takeTold([address: paid(txid, sats, isSeen: isSeen)])
    }

    func testTheSavedTheLastShownAndTheToldAddressesCount() {
        defaults.set("saved", forKey: "onchainAddress")
        shown.setLastShown("last")
        XCTAssertEqual(shown.tell(address: "told", sats: 5, listed: []), 5)
        XCTAssertEqual(shown.tell(address: "told2", sats: 5, listed: []), 5)
        XCTAssertEqual(shown.shown().addresses, ["saved", "last", "told", "told2"])
        // As a new start of the app
        XCTAssertEqual(OnchainShownAddresses(defaults: defaults).shown(), shown.shown())
    }

    func testAnAddressIsToldOnceMoneyAtItWasToldAlsoAfterARestart() {
        shown.setLastShown("a")
        XCTAssertFalse(shown.isTold("a"))
        XCTAssertEqual(shown.tell(address: "a", sats: 5, listed: []), 5)
        shown = OnchainShownAddresses(defaults: defaults)
        XCTAssertTrue(shown.isTold("a"))
        XCTAssertFalse(shown.isTold("b"))
        // The wallet lists the payment
        XCTAssertEqual(take("1", 5), 5)
        XCTAssertTrue(shown.isTold("a"))
        shown.clear()
        XCTAssertFalse(shown.isTold("a"))
    }

    func testEachTransactionTakesItsPartOnceAndNoneMoreThanWasLeft() {
        XCTAssertEqual(shown.tell(address: "a", sats: 1000, listed: []), 1000)
        XCTAssertEqual(take("1", 700), 700)
        XCTAssertEqual(take("2", 700), 300)
        XCTAssertEqual(take("3", 700), 0)
        // Read again, also after a restart and once it was announced
        shown = OnchainShownAddresses(defaults: defaults)
        XCTAssertEqual(take("1", 700, isSeen: true), 700)
        XCTAssertEqual(take("2", 700), 300)
    }

    func testAPaymentAnnouncedWithoutTheScreenLeavesWhatTheScreenTold() {
        XCTAssertEqual(shown.tell(address: "a", sats: 300, listed: []), 300)
        XCTAssertEqual(take("1", 700, isSeen: true), 0)
        XCTAssertEqual(take("2", 300), 300)
    }

    func testAnotherAddressTakesNothing() {
        XCTAssertEqual(take("1", 700), 0)
        XCTAssertEqual(shown.tell(address: "a", sats: 1000, listed: []), 1000)
        XCTAssertEqual(take(at: "b", "1", 700), 0)
        XCTAssertEqual(shown.shown().told, [OnchainToldReceipt(address: "a", sats: 1000)])
    }

    func testOnlyWhatNoPaymentOnRecordPaidAndWasNotToldIsNew() {
        // The wallet listed all of it already
        XCTAssertEqual(shown.tell(address: "a", sats: 700, listed: [paid("1", 700, isSeen: true)]), 0)
        XCTAssertEqual(shown.shown().told, [])
        XCTAssertEqual(shown.tell(address: "a", sats: 1000, listed: [paid("1", 700, isSeen: true)]), 300)
        XCTAssertEqual(shown.tell(address: "a", sats: 1000, listed: [paid("1", 700, isSeen: true)]), 0)
        // Less at the address tells nothing and forgets nothing
        XCTAssertEqual(shown.tell(address: "a", sats: 10, listed: []), 0)
        XCTAssertEqual(shown.tell(address: "a", sats: 1500, listed: [paid("1", 700, isSeen: true)]), 500)
        // The announced one takes nothing of it, the next one all
        XCTAssertEqual(take("1", 700, isSeen: true), 0)
        XCTAssertEqual(take("2", 800), 800)
    }

    func testWhatWasToldIsKeptPerAddressUntilItsPaymentIsListed() {
        XCTAssertEqual(shown.tell(address: "a", sats: 1000, listed: []), 1000)
        XCTAssertEqual(shown.tell(address: "b", sats: 5, listed: []), 5)
        XCTAssertEqual(shown.takeTold(["a": paid("1", 600), "b": paid("1", 5)]), 605)
        XCTAssertEqual(take("2", 700), 400)
        for number in 0 ..< OnchainShownAddresses.maxReceipts {
            XCTAssertEqual(shown.tell(address: "more \(number)", sats: 1, listed: []), 1)
        }
        XCTAssertEqual(shown.shown().told.count, OnchainShownAddresses.maxReceipts)
        XCTAssertFalse(shown.shown().addresses.contains("a"))
    }
}
