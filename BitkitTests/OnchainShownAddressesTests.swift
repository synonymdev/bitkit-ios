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

    func testTheSavedTheLastShownAndTheToldAddressCount() {
        defaults.set("saved", forKey: "onchainAddress")
        shown.setLastShown("last")
        shown.setTold(address: "told", sats: 5)
        XCTAssertEqual(shown.shown().addresses, ["saved", "last", "told"])
        // As a new start of the app
        XCTAssertEqual(OnchainShownAddresses(defaults: defaults).shown(), shown.shown())
    }

    func testEachTransactionTakesItsPartOnceAndNoneMoreThanWasLeft() {
        shown.setTold(address: "a", sats: 1000)
        XCTAssertEqual(shown.takeTold(address: "a", txid: "1", paidSats: 700), 700)
        XCTAssertEqual(shown.takeTold(address: "a", txid: "2", paidSats: 700), 300)
        XCTAssertEqual(shown.takeTold(address: "a", txid: "3", paidSats: 700), 0)
        // Read again, also after a restart
        let restarted = OnchainShownAddresses(defaults: defaults)
        XCTAssertEqual(restarted.takeTold(address: "a", txid: "1", paidSats: 700), 700)
        XCTAssertEqual(restarted.takeTold(address: "a", txid: "2", paidSats: 700), 300)
    }

    func testAnotherAddressTakesNothing() {
        XCTAssertEqual(shown.takeTold(address: "a", txid: "1", paidSats: 700), 0)
        shown.setTold(address: "a", sats: 1000)
        XCTAssertEqual(shown.takeTold(address: "b", txid: "1", paidSats: 700), 0)
        XCTAssertEqual(shown.shown().told, OnchainToldReceipt(address: "a", sats: 1000))
    }

    func testWhatWasToldNeverGetsLessAndKeepsWhatWasTaken() {
        shown.setTold(address: "a", sats: 1000)
        XCTAssertEqual(shown.takeTold(address: "a", txid: "1", paidSats: 1000), 1000)
        // The payment left the address again
        shown.setTold(address: "a", sats: 10)
        XCTAssertEqual(shown.shown().told, OnchainToldReceipt(address: "a", sats: 1000, taken: ["1": 1000]))
        shown.setTold(address: "a", sats: 1500)
        XCTAssertEqual(shown.takeTold(address: "a", txid: "2", paidSats: 800), 500)
        // Another address starts anew
        shown.setTold(address: "b", sats: 5)
        XCTAssertEqual(shown.shown().told, OnchainToldReceipt(address: "b", sats: 5))
    }
}
