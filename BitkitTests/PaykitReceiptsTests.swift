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
        usdtUnits: UInt64? = nil
    ) -> PaykitSentRequest {
        var order = PaykitSentRequest(
            id: UUID(), payer: "pubkypayer", sats: usdtUnits == nil ? 1500 : 0, note: "", createdAt: Date(), expiresAt: nil, invoice: invoice,
            address: address, status: status, usdtUnits: usdtUnits
        )
        order.receipt = receipt.map { PaykitSentReceipt(msgId: "m", state: $0) }
        return order
    }

    @MainActor
    func testAPaymentShowsItsReceiptByHashOrAddressAndOnlyOnceCredited() throws {
        let invoice = ChannelFreeRailTests.invoice
        let hash = try String(Bolt11Invoice.fromStr(invoiceStr: invoice).paymentHash()).lowercased()

        XCTAssertEqual(PaykitReceipts.states(of: [order(invoice: invoice, receipt: .sending)]), [hash: .sending])
        XCTAssertEqual(PaykitReceipts.states(of: [order(address: "bcrt1qA", receipt: .failed)]), ["bcrt1qa": .failed])
        XCTAssertEqual(PaykitReceipts.states(of: [order(address: "bcrt1qA")]), ["bcrt1qa": .sent])
        XCTAssertEqual(PaykitReceipts.states(of: [order(address: "bcrt1qA", status: .proofReceived)]), [:])
    }

    @MainActor
    func testSentReceiptsComeBackWithABackupAndNeverReplaceThisWalletsOwn() async throws {
        let before = PaykitRestoredReceipts(
            defaults: defaults,
            orders: PaykitMemorySentRequests([order(address: "sent", receipt: .sent), order(address: "waiting", receipt: .sending)])
        )
        let backup = try before.all()
        XCTAssertEqual(backup, ["sent"], "Paykit withdraws a receipt still on its way at a restore")

        let here = PaykitMemorySentRequests([order(address: "here", receipt: .failed)])
        let after = PaykitRestoredReceipts(defaults: defaults, orders: here)
        after.restore(backup + ["here"])
        after.restore(["other"])
        let receipts = PaykitReceipts(restored: after)
        await receipts.load()

        XCTAssertEqual(receipts.state("SENT"), .sent)
        XCTAssertEqual(receipts.state("other"), .sent)
        XCTAssertEqual(receipts.state("here"), .failed)
        XCTAssertEqual(try after.all(), ["here", "other", "sent"], "The next backup carries the restored ones on")
    }

    @MainActor
    func testAUsdtTransfersReceiptShowsByItsActivityIdAlsoAfterARestore() async throws {
        var paid = order(receipt: .sent, usdtUnits: 5_000_000)
        XCTAssertEqual(PaykitReceipts.states(of: [paid]), [:])
        paid.usdtPayment = PaykitSentRequest.UsdtPayment(transfer: "0xab:7", units: 5_000_000, receivedAtMs: 1)
        let backup = try PaykitRestoredReceipts(defaults: defaults, orders: PaykitMemorySentRequests([paid])).all()
        XCTAssertEqual(backup, ["0xab:7"])

        let after = PaykitRestoredReceipts(defaults: defaults, orders: PaykitMemorySentRequests())
        after.restore(backup)
        let receipts = PaykitReceipts(restored: after)
        await receipts.load()

        XCTAssertEqual(receipts.state("0xab:7"), .sent)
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

        let paid = try await received(1500, confirmedAt: 100).paidAt(request)
        let short = try await received(1499, confirmedAt: 100).paidAt(request)
        let unconfirmed = try await received(1500, confirmedAt: nil).paidAt(request)

        XCTAssertEqual(paid, 100_000)
        XCTAssertNil(short)
        XCTAssertNil(unconfirmed)
    }

    func testARequestWithoutABitcoinPriceIsNeverTakenForPaid() async throws {
        let request = order(address: "bcrt1qrequest", status: .requested, usdtUnits: 5_000_000)

        let paid = try await received(1500, confirmedAt: 100).paidAt(request)

        XCTAssertNil(paid)
    }

    @MainActor
    func testALightningReadThatFailsDoesntHideAnOnchainPaymentAndIsNoAnswerWithoutOne() async throws {
        // No node runs in a unit test, so Lightning can't answer.
        let request = order(invoice: ChannelFreeRailTests.invoice, address: "bcrt1qrequest", status: .requested)

        let paid = try await received(1500, confirmedAt: 100).paidAt(request)
        XCTAssertEqual(paid, 100_000)
        do {
            _ = try await received(1, confirmedAt: 100).paidAt(request)
            XCTFail("What can't be read is not a payment that isn't there")
        } catch is PaykitRailUnavailable {}
    }
}
