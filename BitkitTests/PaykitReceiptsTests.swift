@testable import Bitkit
import LDKNode
import XCTest

final class PaykitReceiptsTests: XCTestCase {
    private var suite = ""
    private var defaults: UserDefaults!

    override func setUpWithError() throws {
        try super.setUpWithError()
        suite = "PaykitReceiptsTests-\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    private func order(
        invoice: String? = nil, address: String? = nil, status: PaykitSentRequest.Status = .paid, receipt: PaykitSentReceipt.State? = nil,
        payments: [String]? = nil, usdtUnits: UInt64? = nil
    ) -> PaykitSentRequest {
        var order = PaykitSentRequest(
            id: UUID(), payer: "pubkypayer", sats: usdtUnits == nil ? 1500 : 0, note: "", createdAt: Date(), expiresAt: nil, invoice: invoice,
            address: address, status: status, usdtUnits: usdtUnits
        )
        order.receipt = receipt.map { PaykitSentReceipt(msgId: "m", state: $0, payments: payments) }
        return order
    }

    @MainActor
    func testAReceiptShowsWithTheCreditedPaymentAloneAndOnlyOnceCredited() {
        let invoice = ChannelFreeRailTests.invoice

        XCTAssertEqual(
            PaykitReceipts.states(of: [order(invoice: invoice, address: "bcrt1qA", receipt: .failed, payments: ["AA", "bb"])]),
            ["aa": .failed, "bb": .failed],
            "A payment of its invoice, or another one to its address, wasn't credited"
        )
        XCTAssertEqual(PaykitReceipts.states(of: [order(invoice: invoice, address: "bcrt1qA")]), [:])
        XCTAssertEqual(PaykitReceipts.states(of: [order(invoice: invoice, receipt: .unknown, payments: ["aa"])]), [:])
        XCTAssertEqual(PaykitReceipts.states(of: [order(status: .proofReceived, receipt: .sending, payments: ["aa"])]), [:])
    }

    @MainActor
    func testSentReceiptsComeBackWithABackupAndNeverReplaceThisWalletsOwn() async throws {
        let before = PaykitRestoredReceipts(
            defaults: defaults,
            orders: PaykitMemorySentRequests([order(receipt: .sent, payments: ["sent"]), order(receipt: .sending, payments: ["waiting"])])
        )
        let backup = try before.all(with: before.orders.load())
        XCTAssertEqual(backup, ["sent"], "Paykit withdraws a receipt still on its way at a restore")

        // What a backup says was sent stays so, whatever this wallet's own receipt says.
        // A receipt that failed or is still on its way can also name a payment that was sent before.
        let here = PaykitMemorySentRequests([
            order(receipt: .failed, payments: ["here"]), order(receipt: .unknown, payments: ["other"]),
            order(receipt: .sending, payments: ["sent", "later"]), order(receipt: .failed, payments: ["sent", "stopped"]),
        ])
        let after = PaykitRestoredReceipts(defaults: defaults, orders: here)
        after.restore(backup + ["here"])
        after.restore(["other"])
        var isOn = true
        let receipts = PaykitReceipts(restored: after, isUIEnabled: { isOn })
        await receipts.load()

        XCTAssertEqual(receipts.state("SENT"), .sent)
        XCTAssertEqual(receipts.state("other"), .sent)
        XCTAssertEqual(receipts.state("here"), .sent)
        XCTAssertEqual(receipts.state("stopped"), .failed)
        isOn = false
        XCTAssertNil(receipts.state("other"), "Switched off, no payment shows its receipt")
        XCTAssertEqual(try after.all(with: here.load()), ["here", "other", "sent"], "The next backup carries the restored ones on")
    }

    // MARK: When the money arrived

    private func received(_ sats: Int64, confirmedAt: UInt64?) -> PaykitReceivedPayments {
        let status: ConfirmationStatus = confirmedAt.map { .confirmed(blockHash: "b", height: 1, timestamp: $0) } ?? .unconfirmed
        let payment = PaymentDetails(
            id: "p", kind: .onchain(txid: "aa", status: status), amountMsat: nil, feePaidMsat: nil, direction: .inbound, status: .succeeded,
            latestUpdateTimestamp: 1
        )
        let output = TxOutput(scriptpubkey: "", scriptpubkeyType: "v0_p2wpkh", scriptpubkeyAddress: "bcrt1qrequest", value: sats, n: 0)
        return PaykitReceivedPayments(rails: PaykitLivePaymentRails(
            onchainReads: PaykitOnchainReads(payments: { [payment] }, outputs: { _ in [output] })
        ))
    }

    func testARequestIsPaidOnceItsFullAmountIsConfirmedAtItsAddress() async throws {
        let request = order(address: "bcrt1qrequest", status: .requested)

        let paid = try await received(1500, confirmedAt: 100).payment(request)
        let short = try await received(1499, confirmedAt: 100).payment(request)
        let unconfirmed = try await received(1500, confirmedAt: nil).payment(request)

        XCTAssertEqual(paid?.paidAtMs, 100_000)
        XCTAssertEqual(paid?.rail, .onchain)
        XCTAssertNil(short)
        XCTAssertNil(unconfirmed)
    }

    func testARequestWithoutABitcoinPriceIsNeverTakenForPaid() async throws {
        let request = order(address: "bcrt1qrequest", status: .requested, usdtUnits: 5_000_000)

        let paid = try await received(1500, confirmedAt: 100).payment(request)

        XCTAssertNil(paid)
    }

    func testBitcoinThatCameADayAfterADollarRequestsExpiryDoesntPayIt() async throws {
        let day: UInt64 = 24 * 60 * 60
        func paidAt(confirmedAt: UInt64, usdCents: UInt64?) async throws -> UInt64? {
            let request = PaykitSentRequest(
                id: UUID(), payer: "pubkypayer", sats: 1500, note: "", createdAt: Date(timeIntervalSince1970: 50),
                expiresAt: Date(timeIntervalSince1970: 100), invoice: nil, address: "bcrt1qrequest", status: .requested, usdCents: usdCents
            )
            return try await received(1500, confirmedAt: confirmedAt).payment(request)?.paidAtMs
        }

        let inTime = try await paidAt(confirmedAt: 100 + day, usdCents: 150)
        let late = try await paidAt(confirmedAt: 101 + day, usdCents: 150)
        let bitcoin = try await paidAt(confirmedAt: 101 + day, usdCents: nil)

        XCTAssertEqual(inTime, (100 + day) * 1000)
        XCTAssertNil(late)
        XCTAssertEqual(bitcoin, (101 + day) * 1000)
    }

    @MainActor
    func testALightningReadThatFailsDoesntHideAnOnchainPaymentAndIsNoAnswerWithoutOne() async throws {
        // No node runs in a unit test, so Lightning can't answer.
        let request = order(invoice: ChannelFreeRailTests.invoice, address: "bcrt1qrequest", status: .requested)

        let paid = try await received(1500, confirmedAt: 100).payment(request)
        XCTAssertEqual(paid?.paidAtMs, 100_000)
        XCTAssertEqual(paid?.rail, .onchain)
        do {
            _ = try await received(1, confirmedAt: 100).payment(request)
            XCTFail("What can't be read is not a payment that isn't there")
        } catch is PaykitRailUnavailable {}
    }

    @MainActor
    func testALateOnchainPaymentDoesntHideALightningReadThatFailed() async throws {
        let request = PaykitSentRequest(
            id: UUID(), payer: "pubkypayer", sats: 1500, note: "", createdAt: Date(timeIntervalSince1970: 50),
            expiresAt: Date(timeIntervalSince1970: 100), invoice: ChannelFreeRailTests.invoice, address: "bcrt1qrequest", status: .requested,
            usdCents: 150
        )
        do {
            _ = try await received(1500, confirmedAt: 101 + 24 * 60 * 60).payment(request)
            XCTFail("The invoice may have been paid in time")
        } catch is PaykitRailUnavailable {}
    }
}
