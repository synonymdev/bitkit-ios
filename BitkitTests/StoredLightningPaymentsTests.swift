@testable import Bitkit
import BitkitCore
import XCTest

final class StoredLightningPaymentsTests: XCTestCase {
    private let suite = "StoredLightningPaymentsTests"
    private let invoiceHash = String(repeating: "ab", count: 32)
    private let now = 1000
    private var store: UserDefaults!

    override func setUp() {
        super.setUp()
        store = UserDefaults(suiteName: suite)
        store.removePersistentDomain(forName: suite)
    }

    override func tearDown() {
        store.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    static func row(id: String, status: BitkitCore.PaymentState, txType: PaymentType = .sent, fee: UInt64? = 3) -> LightningActivity {
        LightningActivity(
            walletId: WalletScope.default, id: id, txType: txType, status: status, value: 1000, fee: fee, invoice: "No invoice",
            message: "", timestamp: 1, preimage: nil, contact: nil, createdAt: nil, updatedAt: nil, seenAt: nil
        )
    }

    private func payments(_ row: LightningActivity?) -> Bitkit.StoredLightningPayments {
        Bitkit.StoredLightningPayments(store: store) { [invoiceHash] id in
            id == invoiceHash ? row.map { .lightning($0) } : nil
        }
    }

    private struct Unreadable: Error {}

    private var unreadableRows: Bitkit.StoredLightningPayments {
        Bitkit.StoredLightningPayments(store: store) { _ in throw Unreadable() }
    }

    private func status(_ payments: Bitkit.StoredLightningPayments) async -> String {
        switch await payments.status(paymentHash: invoiceHash.uppercased()) {
        case .paid: "paid"
        case .pending: "pending"
        case .failed: "failed"
        case .notKnown: "not known"
        }
    }

    private func check(_ payments: Bitkit.StoredLightningPayments, expiresAt: Int? = 2000) async -> String {
        switch await payments.sendCheck(paymentHash: invoiceHash.uppercased(), expiresAt: expiresAt, now: now) {
        case .paid: "paid"
        case .pending: "pending"
        case .pendingRow: "pending row"
        case .clear: "clear"
        }
    }

    private func keepNodeSend() {
        store.set([invoiceHash], forKey: Bitkit.StoredLightningPayments.nodeSendsKey)
    }

    func testARowDecidesWithoutAKeptNodeSend() async {
        for (row, expected) in [(.succeeded, "paid"), (.pending, "pending"), (.failed, "failed")] as [(BitkitCore.PaymentState, String)] {
            let answer = await status(payments(Self.row(id: invoiceHash, status: row)))
            XCTAssertEqual(answer, expected)
        }
        let none = await status(payments(nil))
        XCTAssertEqual(none, "not known")
    }

    func testAKeptNodeSendIsPendingUnlessItsRowIsPaid() async {
        keepNodeSend()
        for row in [nil, Self.row(id: invoiceHash, status: .pending), Self.row(id: invoiceHash, status: .failed)] {
            let answer = await status(payments(row))
            let send = await check(payments(row))
            XCTAssertEqual(answer, "pending", "\(String(describing: row?.status))")
            XCTAssertEqual(send, "pending", "\(String(describing: row?.status))")
        }
        let paid = await check(payments(Self.row(id: invoiceHash, status: .succeeded)))
        XCTAssertEqual(paid, "paid")
    }

    func testASendRespectsAPendingRowAndIgnoresAFailedOne() async {
        let pending = await check(payments(Self.row(id: invoiceHash, status: .pending)))
        let failed = await check(payments(Self.row(id: invoiceHash, status: .failed)))
        let none = await check(payments(nil))
        XCTAssertEqual(pending, "pending row")
        XCTAssertEqual(failed, "clear")
        XCTAssertEqual(none, "clear")
    }

    func testAPendingPaymentHoldsAnInvoiceOnlyUntilItExpires() async {
        // The kept entry has no expiry of its own; the invoice's counts.
        keepNodeSend()
        let row = Self.row(id: invoiceHash, status: .pending)
        let valid = await check(payments(row), expiresAt: now + 1)
        let expired = await check(payments(row), expiresAt: now)
        let unknown = await check(payments(row), expiresAt: nil)
        XCTAssertEqual(valid, "pending")
        XCTAssertEqual(expired, "clear")
        XCTAssertEqual(unknown, "pending", "an unknown expiry never ends the hold")
        // Its status doesn't end with the invoice, as it can still settle.
        let answer = await status(payments(row))
        XCTAssertEqual(answer, "pending")
        let paid = await check(payments(Self.row(id: invoiceHash, status: .succeeded)), expiresAt: now)
        XCTAssertEqual(paid, "paid")
    }

    func testWhatCannotBeReadCountsAsPending() async {
        let rows = await check(unreadableRows)
        let rowsStatus = await status(unreadableRows)
        XCTAssertEqual(rows, "pending")
        XCTAssertEqual(rowsStatus, "pending")

        store.set("not a list", forKey: Bitkit.StoredLightningPayments.nodeSendsKey)
        let list = await check(payments(nil))
        XCTAssertEqual(list, "pending")
    }

    func testAReceivedPaymentIsNoSend() async {
        let answer = await status(payments(Self.row(id: invoiceHash, status: .succeeded, txType: .received)))
        XCTAssertEqual(answer, "not known")
    }

    // MARK: - Own invoices

    func testAnOwnInvoiceIsKnownAcrossLaunchesUntilItExpires() {
        Bitkit.SparkOwnInvoices(store: store).add(paymentHash: invoiceHash.uppercased(), expiresAt: 2000, now: now)

        let relaunched = Bitkit.SparkOwnInvoices(store: store)
        XCTAssertEqual(relaunched.contains(paymentHash: invoiceHash, now: 1999), true)
        XCTAssertEqual(relaunched.contains(paymentHash: invoiceHash, now: 2000), false)
        XCTAssertEqual(relaunched.contains(paymentHash: "other", now: now), false)

        relaunched.clear()
        XCTAssertEqual(relaunched.contains(paymentHash: invoiceHash, now: now), false)
    }

    func testTheOwnInvoiceListKeepsTheOnesThatExpireLastPastItsLimit() {
        let limit = Bitkit.SparkOwnInvoices.limit
        store.set(
            Dictionary(uniqueKeysWithValues: (1 ... limit).map { ("hash\($0)", now + $0) } + [("expired", now)]),
            forKey: Bitkit.SparkOwnInvoices.key
        )
        let invoices = Bitkit.SparkOwnInvoices(store: store)

        invoices.add(paymentHash: invoiceHash, expiresAt: now + limit + 1, now: now)

        XCTAssertEqual(store.dictionary(forKey: Bitkit.SparkOwnInvoices.key)?.count, limit)
        XCTAssertEqual(invoices.contains(paymentHash: invoiceHash, now: now), true)
        XCTAssertEqual(invoices.contains(paymentHash: "hash1", now: now), false, "the one that expires first goes")
        XCTAssertEqual(invoices.contains(paymentHash: "hash2", now: now), true)
    }

    func testAnUnreadableOwnInvoiceListSaysSo() {
        store.set("not a list", forKey: Bitkit.SparkOwnInvoices.key)
        XCTAssertNil(Bitkit.SparkOwnInvoices(store: store).contains(paymentHash: invoiceHash, now: now))
    }
}
