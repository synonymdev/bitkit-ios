@testable import Bitkit
import CryptoKit
import Foundation
import Paykit
import XCTest

final class PaykitWalletPaymentMethodTests: XCTestCase {
    private final class FakeRails: PaykitPaymentRails, @unchecked Sendable {
        struct LightningSend {
            let bolt11: String
            let amountMsats: UInt64
            let attemptId: String
            let journaled: PaykitMethodAttempt?
        }

        struct OnchainSend {
            let address: String
            let sats: UInt64
            let satsPerVbyte: UInt32
            let viaSpending: Bool
            let maxFeeSats: UInt64?
            let attemptId: String
            let journaled: PaykitMethodAttempt?
        }

        private let lock = NSLock()
        private let journal: PaykitMethodJournal
        private var _balances: (lightning: UInt64, onchain: UInt64) = (0, 0)
        private var _plan: PaykitPaymentPlan?
        private var _hashes: [String: String] = [:]
        private var _lnurlInvoice: String?
        private var _lightningSendError: Error?
        private var _lightningPayment: PaykitRailPayment?
        private var _onchainResult: Result<String, Error> = .success("")
        private var _onchainLookup: PaykitRailOnchainStatus = .pending
        private var _receivedLightning: [String: UInt64] = [:]
        private var _receivedOnchain: (txid: String, address: String, paidSats: UInt64, at: UInt64)?
        private var _lightningSends: [LightningSend] = []
        private var _onchainSends: [OnchainSend] = []
        private var _invoiceRequests: [(lnurl: String, msats: UInt64)] = []

        init(journal: PaykitMethodJournal) {
            self.journal = journal
        }

        private func locked<T>(_ body: () -> T) -> T {
            lock.withLock(body)
        }

        var balances: (lightning: UInt64, onchain: UInt64) {
            get { locked { _balances } }
            set { locked { _balances = newValue } }
        }

        var plan: PaykitPaymentPlan? {
            get { locked { _plan } }
            set { locked { _plan = newValue } }
        }

        var lnurlInvoice: String? {
            get { locked { _lnurlInvoice } }
            set { locked { _lnurlInvoice = newValue } }
        }

        var lightningSendError: Error? {
            get { locked { _lightningSendError } }
            set { locked { _lightningSendError = newValue } }
        }

        var lightningPaymentStatus: PaykitRailPayment? {
            get { locked { _lightningPayment } }
            set { locked { _lightningPayment = newValue } }
        }

        var onchainResult: Result<String, Error> {
            get { locked { _onchainResult } }
            set { locked { _onchainResult = newValue } }
        }

        var onchainLookup: PaykitRailOnchainStatus {
            get { locked { _onchainLookup } }
            set { locked { _onchainLookup = newValue } }
        }

        var lightningSends: [LightningSend] {
            locked { _lightningSends }
        }

        var onchainSends: [OnchainSend] {
            locked { _onchainSends }
        }

        var invoiceRequests: [(lnurl: String, msats: UInt64)] {
            locked { _invoiceRequests }
        }

        func setHash(_ hash: String, for bolt11: String) {
            locked { _hashes[bolt11] = hash }
        }

        func setReceivedLightning(_ hash: String, at: UInt64) {
            locked { _receivedLightning[hash] = at }
        }

        func setReceivedOnchain(txid: String, address: String, paidSats: UInt64, at: UInt64) {
            locked { _receivedOnchain = (txid, address, paidSats, at) }
        }

        func spendableSats() -> (lightning: UInt64, onchain: UInt64) {
            balances
        }

        func stagedPlan() -> PaykitPaymentPlan? {
            plan
        }

        func paymentHash(bolt11: String) -> String? {
            locked { _hashes[bolt11] }
        }

        func invoice(lnurl: String, amountMsats: UInt64) async throws -> String {
            let invoice: String? = locked {
                _invoiceRequests.append((lnurl, amountMsats))
                return _lnurlInvoice
            }
            guard let invoice else { throw URLError(.badServerResponse) }
            return invoice
        }

        func payLightning(bolt11: String, amountMsats: UInt64, attemptId: String) async throws {
            let journaled = try? journal.attempt(attemptId)
            let error: Error? = locked {
                _lightningSends.append(LightningSend(bolt11: bolt11, amountMsats: amountMsats, attemptId: attemptId, journaled: journaled))
                return _lightningSendError
            }
            if let error {
                throw error
            }
        }

        func lightningPayment(paymentHash _: String) async throws -> PaykitRailPayment? {
            lightningPaymentStatus
        }

        func sendOnchain(
            address: String,
            sats: UInt64,
            satsPerVbyte: UInt32,
            viaSpending: Bool,
            maxFeeSats: UInt64?,
            attemptId: String
        ) async throws -> String {
            let journaled = try? journal.attempt(attemptId)
            let result: Result<String, Error> = locked {
                _onchainSends.append(OnchainSend(
                    address: address, sats: sats, satsPerVbyte: satsPerVbyte, viaSpending: viaSpending, maxFeeSats: maxFeeSats,
                    attemptId: attemptId, journaled: journaled
                ))
                return _onchainResult
            }
            return try result.get()
        }

        func onchainSend(attemptId _: String) async throws -> PaykitRailOnchainStatus {
            onchainLookup
        }

        func receivedLightning(paymentHash: String) async throws -> UInt64? {
            locked { _receivedLightning[paymentHash] }
        }

        func receivedOnchain(txid: String, address: String, sats: UInt64) async throws -> UInt64? {
            locked {
                guard let received = _receivedOnchain, received.txid == txid, received.address == address, sats <= received.paidSats else {
                    return nil
                }
                return received.at
            }
        }
    }

    private struct Unanswered: Error {}

    private let address = "bcrt1q6rhpng9evdsfnn833a4f4vej0asu6dk5srld6x"
    private let preimage = String(repeating: "11", count: 32)
    private let txid = String(repeating: "ab", count: 32)
    private var p2wpkh: String {
        PaykitBitcoin.onchainIdentifiers()[0]
    }

    private var store: PaykitMemoryJournalStore!
    private var journal: PaykitMethodJournal!
    private var rails: FakeRails!

    override func setUp() {
        super.setUp()
        store = PaykitMemoryJournalStore()
        journal = PaykitMethodJournal(store: store)
        rails = FakeRails(journal: journal)
    }

    private func method() -> PaykitWalletPaymentMethod {
        PaykitWalletPaymentMethod(rails: rails, usdt: PaykitUsdtLiveRail(manager: { nil }), journal: journal, now: { 1000 })
    }

    private func candidate(_ id: UInt32, _ identifier: String) -> EndpointCandidate {
        EndpointCandidate(id: id, identifier: identifier, payload: "payload-\(id)")
    }

    private func payment(_ endpoint: String, payload: String, sats: UInt64 = 1500, attemptId: String = "attempt-1") -> MethodPayment {
        MethodPayment(endpoint: endpoint, payload: payload, amount: PaykitBitcoin.amount(sats: sats), attemptId: attemptId, paymentReference: nil)
    }

    private func lightningPaid(at timestamp: UInt64 = 42) -> PaykitRailPayment {
        PaykitRailPayment(status: .succeeded, preimage: preimage, timestampMs: timestamp)
    }

    private var preimageHash: String {
        PaykitTestHex.string(Data(SHA256.hash(data: Data(repeating: 0x11, count: 32))))
    }

    // MARK: Selection

    func testSelectionRanksLightningFirstThenOnchainInTheWalletsOrder() throws {
        rails.balances = (1_000_000, 1_000_000)
        let onchain = PaykitBitcoin.onchainIdentifiers()
        let candidates = [
            candidate(1, onchain[3]), candidate(2, PaykitBitcoin.lightningLnurl), candidate(3, onchain[1]),
            candidate(4, PaykitBitcoin.lightningBolt11), candidate(5, onchain[0]), candidate(6, onchain[2]),
        ]

        let selected = try method().selectEndpoints(candidates: candidates, amount: PaykitBitcoin.amount(sats: 1000))

        XCTAssertEqual(selected.payable, [4, 2, 5, 3, 6, 1])
        XCTAssertTrue(selected.failures.isEmpty)
    }

    func testSelectionOffersOnlyTheRailThePlanChose() throws {
        rails.balances = (1_000_000, 1_000_000)
        let candidates = [candidate(1, PaykitBitcoin.lightningBolt11), candidate(2, p2wpkh)]
        let notChosen = MethodError.NotSubmitted(reason: "not the rail chosen")

        rails.plan = PaykitPaymentPlan(rail: .onchain, amountSats: 1000, satsPerVbyte: 2)
        var selected = try method().selectEndpoints(candidates: candidates, amount: PaykitBitcoin.amount(sats: 1000))
        XCTAssertEqual(selected.payable, [2])
        XCTAssertEqual(selected.failures, [EndpointFailure(id: 1, error: notChosen)])

        rails.plan = PaykitPaymentPlan(rail: .lightning, amountSats: 1000)
        selected = try method().selectEndpoints(candidates: candidates, amount: PaykitBitcoin.amount(sats: 1000))
        XCTAssertEqual(selected.payable, [1])
        XCTAssertEqual(selected.failures, [EndpointFailure(id: 2, error: notChosen)])
    }

    func testSelectionFailsWhatTheBalanceCantCoverRoundingUpToWholeSats() throws {
        rails.balances = (999, 5000)
        let candidates = [candidate(1, PaykitBitcoin.lightningBolt11), candidate(2, p2wpkh)]
        let amount = Amount(asset: PaykitBitcoin.asset, value: "0.00000999001")

        let selected = try method().selectEndpoints(candidates: candidates, amount: amount)

        XCTAssertEqual(selected.payable, [2])
        XCTAssertEqual(selected.failures, [EndpointFailure(id: 1, error: .NotSubmitted(reason: "balance too low"))])
    }

    func testOnchainFromSpendingIsWeighedAgainstTheSpendingBalance() throws {
        rails.balances = (2000, 0)
        let candidates = [candidate(1, p2wpkh)]

        rails.plan = PaykitPaymentPlan(rail: .onchain, amountSats: 1500, satsPerVbyte: 2, viaSpending: true)
        XCTAssertEqual(try method().selectEndpoints(candidates: candidates, amount: PaykitBitcoin.amount(sats: 1500)).payable, [1])

        rails.plan = PaykitPaymentPlan(rail: .onchain, amountSats: 1500, satsPerVbyte: 2)
        let fromSavings = try method().selectEndpoints(candidates: candidates, amount: PaykitBitcoin.amount(sats: 1500))
        XCTAssertEqual(fromSavings.payable, [])
        XCTAssertEqual(fromSavings.failures, [EndpointFailure(id: 1, error: .NotSubmitted(reason: "balance too low"))])
    }

    func testSelectionFailsUnknownEndpointsAndAmountsItCantRead() throws {
        rails.balances = (1_000_000, 1_000_000)
        let unsupported = MethodError.NotSubmitted(reason: "unsupported endpoint")
        let wrongNetwork = try method().selectEndpoints(
            candidates: [candidate(1, "btc-bitcoin-p2wpkh"), candidate(2, "btc-lightning-bolt12")],
            amount: PaykitBitcoin.amount(sats: 1000)
        )
        XCTAssertEqual(wrongNetwork.payable, [])
        XCTAssertEqual(wrongNetwork.failures, [EndpointFailure(id: 1, error: unsupported), EndpointFailure(id: 2, error: unsupported)])

        for amount in [nil, Amount(asset: "usd", value: "1")] {
            let selected = try method().selectEndpoints(candidates: [candidate(1, PaykitBitcoin.lightningBolt11)], amount: amount)
            XCTAssertEqual(selected.payable, [])
            XCTAssertEqual(selected.failures, [EndpointFailure(id: 1, error: unsupported)])
        }
    }

    func testTransferRefusesEndpointsAndAmountsTheMethodDoesntPay() {
        let refused = MethodError.NotSubmitted(reason: "unsupported amount")
        XCTAssertThrowsError(try method().transfer(endpoint: "btc-lightning-bolt12", payload: "x", amount: PaykitBitcoin.amount(sats: 1))) {
            XCTAssertEqual($0 as? MethodError, refused)
        }
        XCTAssertThrowsError(try method().transfer(endpoint: PaykitBitcoin.lightningBolt11, payload: "x", amount: Amount(asset: "usd", value: "1"))) {
            XCTAssertEqual($0 as? MethodError, refused)
        }
    }

    // MARK: Lightning

    func testLightningPaymentIsJournaledBeforeItIsSubmitted() async throws {
        rails.setHash("hash-1", for: "lnbcrt1")
        rails.lightningPaymentStatus = lightningPaid()

        let outcome = try await method().pay(payment: payment(PaykitBitcoin.lightningBolt11, payload: "lnbcrt1"))

        XCTAssertEqual(outcome, .paid(proofJson: PaykitBitcoin.Proof.lightning(preimage: preimage).json, paidAtMs: 42))
        let send = try XCTUnwrap(rails.lightningSends.first)
        XCTAssertEqual(rails.lightningSends.count, 1)
        XCTAssertEqual(send.amountMsats, 1_500_000)
        XCTAssertEqual(send.attemptId, "attempt-1")
        XCTAssertEqual(send.journaled?.state, .submitting)
        XCTAssertEqual(send.journaled?.paymentHash, "hash-1")
        XCTAssertEqual(send.journaled?.bolt11, "lnbcrt1")
        let saved = try XCTUnwrap(store.saved.first)
        XCTAssertEqual(saved.state, .paid)
        XCTAssertEqual(saved.preimage, preimage)
        XCTAssertEqual(saved.paidAtMs, 42)
    }

    func testARepeatedAttemptIdNeverPaysTwice() async throws {
        rails.setHash("hash-1", for: "lnbcrt1")
        rails.lightningPaymentStatus = lightningPaid()
        let first = try await method().pay(payment: payment(PaykitBitcoin.lightningBolt11, payload: "lnbcrt1"))
        let second = try await method().pay(payment: payment(PaykitBitcoin.lightningBolt11, payload: "lnbcrt1"))
        XCTAssertEqual(second, first)
        XCTAssertEqual(rails.lightningSends.count, 1)

        rails.plan = PaykitPaymentPlan(rail: .onchain, amountSats: 1500, satsPerVbyte: 3)
        rails.onchainResult = .success(txid)
        _ = try await method().pay(payment: payment(p2wpkh, payload: address, attemptId: "attempt-2"))
        let again = try await method().pay(payment: payment(p2wpkh, payload: address, attemptId: "attempt-2"))
        XCTAssertEqual(again, .paid(proofJson: PaykitBitcoin.Proof.onchain(txid: txid).json, paidAtMs: nil))
        XCTAssertEqual(rails.onchainSends.count, 1)
    }

    func testARepeatOfAnOpenAttemptAnswersPendingWithoutSending() async throws {
        store = PaykitMemoryJournalStore([PaykitMethodAttempt(
            attemptId: "attempt-1", endpoint: PaykitBitcoin.lightningBolt11, payload: "lnbcrt1", amountValue: "0.000015",
            rail: .lightning, createdAtMs: 1, paymentHash: "hash-1"
        )])
        journal = PaykitMethodJournal(store: store)
        rails = FakeRails(journal: journal)
        rails.lightningPaymentStatus = PaykitRailPayment(status: .pending, preimage: nil, timestampMs: nil)

        let outcome = try await method().pay(payment: payment(PaykitBitcoin.lightningBolt11, payload: "lnbcrt1"))
        let lookup = try await method().payment(attemptId: "attempt-1")

        XCTAssertEqual(outcome, .pending)
        XCTAssertEqual(lookup, .pending)
        XCTAssertTrue(rails.lightningSends.isEmpty)
    }

    func testLnurlPaysTheInvoiceItGivesForTheExactAmount() async throws {
        rails.lnurlInvoice = "lnbcrt-from-lnurl"
        rails.setHash("hash-2", for: "lnbcrt-from-lnurl")
        rails.lightningPaymentStatus = lightningPaid()

        let outcome = try await method().pay(payment: payment(PaykitBitcoin.lightningLnurl, payload: "lnurl1xyz"))

        XCTAssertEqual(outcome, .paid(proofJson: PaykitBitcoin.Proof.lightning(preimage: preimage).json, paidAtMs: 42))
        XCTAssertEqual(rails.invoiceRequests.map(\.lnurl), ["lnurl1xyz"])
        XCTAssertEqual(rails.invoiceRequests.map(\.msats), [1_500_000])
        XCTAssertEqual(rails.lightningSends.map(\.bolt11), ["lnbcrt-from-lnurl"])
        XCTAssertEqual(store.saved.first?.bolt11, "lnbcrt-from-lnurl")
    }

    func testAnLnurlWithoutAnInvoiceFailsWithoutSending() async throws {
        let outcome = try await method().pay(payment: payment(PaykitBitcoin.lightningLnurl, payload: "lnurl1xyz"))

        XCTAssertEqual(outcome, .failed)
        XCTAssertTrue(rails.lightningSends.isEmpty)
        XCTAssertEqual(store.saved.first?.state, .failed)
    }

    func testAnInvoiceWithoutAPaymentHashFailsWithoutSending() async throws {
        let outcome = try await method().pay(payment: payment(PaykitBitcoin.lightningBolt11, payload: "garbage"))

        XCTAssertEqual(outcome, .failed)
        XCTAssertTrue(rails.lightningSends.isEmpty)
    }

    func testALightningSendNothingLeftFailsTheAttempt() async throws {
        rails.setHash("hash-1", for: "lnbcrt1")
        rails.lightningSendError = PaykitRailError.notSent("no route")

        let outcome = try await method().pay(payment: payment(PaykitBitcoin.lightningBolt11, payload: "lnbcrt1"))
        let lookup = try await method().payment(attemptId: "attempt-1")

        XCTAssertEqual(outcome, .failed)
        XCTAssertEqual(lookup, .failed)
    }

    func testAnUnansweredLightningSendIsUnknownAndStaysOpenUntilItSettles() async throws {
        rails.setHash("hash-1", for: "lnbcrt1")
        rails.lightningSendError = Unanswered()

        do {
            _ = try await method().pay(payment: payment(PaykitBitcoin.lightningBolt11, payload: "lnbcrt1"))
            XCTFail("An unanswered send must not read as an outcome")
        } catch {
            XCTAssertEqual(error as? MethodError, .Unknown(reason: "lightning send unanswered"))
        }
        XCTAssertEqual(store.saved.first?.state, .submitting)

        rails.lightningPaymentStatus = lightningPaid(at: 77)
        let lookup = try await method().payment(attemptId: "attempt-1")
        XCTAssertEqual(lookup, .paid(proofJson: PaykitBitcoin.Proof.lightning(preimage: preimage).json, paidAtMs: 77))
        XCTAssertEqual(rails.lightningSends.count, 1)
    }

    func testALightningPaymentTheRailFailedFailsTheAttempt() async throws {
        rails.setHash("hash-1", for: "lnbcrt1")
        rails.lightningPaymentStatus = PaykitRailPayment(status: .failed, preimage: nil, timestampMs: nil)

        let outcome = try await method().pay(payment: payment(PaykitBitcoin.lightningBolt11, payload: "lnbcrt1"))

        XCTAssertEqual(outcome, .failed)
        XCTAssertEqual(store.saved.first?.state, .failed)
    }

    // MARK: On-chain

    func testAnOnchainPaymentWithoutAReviewedFeeRateIsNeverSent() async throws {
        rails.plan = PaykitPaymentPlan(rail: .onchain, amountSats: 1500)

        let outcome = try await method().pay(payment: payment(p2wpkh, payload: address))

        XCTAssertEqual(outcome, .failed)
        XCTAssertTrue(rails.onchainSends.isEmpty)
        XCTAssertEqual(store.saved.first?.state, .failed)
    }

    func testAnOnchainPaymentOfAFractionOfASatIsNeverSent() async throws {
        rails.plan = PaykitPaymentPlan(rail: .onchain, amountSats: 1500, satsPerVbyte: 2)
        let fractional = MethodPayment(
            endpoint: p2wpkh, payload: address, amount: Amount(asset: PaykitBitcoin.asset, value: "0.00001500001"),
            attemptId: "attempt-1", paymentReference: nil
        )

        let outcome = try await method().pay(payment: fractional)

        XCTAssertEqual(outcome, .failed)
        XCTAssertTrue(rails.onchainSends.isEmpty)
    }

    func testAnOnchainPaymentSendsTheReviewedPlanAndProvesItsTxid() async throws {
        rails.plan = PaykitPaymentPlan(rail: .onchain, amountSats: 1500, satsPerVbyte: 7, viaSpending: true)
        rails.onchainResult = .success(txid)

        let outcome = try await method().pay(payment: payment(p2wpkh, payload: address))

        XCTAssertEqual(outcome, .paid(proofJson: PaykitBitcoin.Proof.onchain(txid: txid).json, paidAtMs: nil))
        let send = try XCTUnwrap(rails.onchainSends.first)
        XCTAssertEqual(send.address, address)
        XCTAssertEqual(send.sats, 1500)
        XCTAssertEqual(send.satsPerVbyte, 7)
        XCTAssertTrue(send.viaSpending)
        XCTAssertEqual(send.attemptId, "attempt-1")
        XCTAssertEqual(send.journaled?.state, .submitting)
        XCTAssertEqual(send.journaled?.satsPerVbyte, 7)
        XCTAssertEqual(store.saved.first?.txid, txid)
    }

    func testAnOnchainSendNothingLeftFailsAndAnUnansweredOneIsLookedUpByItsKeyOnly() async throws {
        rails.plan = PaykitPaymentPlan(rail: .onchain, amountSats: 1500, satsPerVbyte: 2)
        rails.onchainResult = .failure(PaykitRailError.notSent("insufficient funds"))
        let refused = try await method().pay(payment: payment(p2wpkh, payload: address))
        XCTAssertEqual(refused, .failed)

        rails.onchainResult = .failure(Unanswered())
        do {
            _ = try await method().pay(payment: payment(p2wpkh, payload: address, attemptId: "attempt-2"))
            XCTFail("An unanswered send must not read as an outcome")
        } catch {
            XCTAssertEqual(error as? MethodError, .Unknown(reason: "on-chain send unanswered"))
        }
        let open = try await method().payment(attemptId: "attempt-2")
        XCTAssertEqual(open, .pending)

        rails.onchainLookup = .sent(txid: txid)
        let found = try await method().payment(attemptId: "attempt-2")
        XCTAssertEqual(found, .paid(proofJson: PaykitBitcoin.Proof.onchain(txid: txid).json, paidAtMs: nil))
        XCTAssertEqual(rails.onchainSends.count, 2)
    }

    func testASpendingSendThatEndedUnsentFailsTheAttempt() async throws {
        rails.balances = (lightning: 5000, onchain: 0)
        rails.plan = .spending(sats: 1500, onchainFeeCapSats: 300)
        rails.onchainResult = .failure(Unanswered())
        _ = try? await method().pay(payment: payment(p2wpkh, payload: address))
        let open = try await method().payment(attemptId: "attempt-1")
        XCTAssertEqual(open, .pending)

        rails.onchainLookup = .failed
        let failed = try await method().payment(attemptId: "attempt-1")
        XCTAssertEqual(failed, .failed)
        XCTAssertEqual(store.saved.first?.state, .failed)
    }

    func testSpendingReviewsSparksFeeElseTheSwapsOwn() async {
        let spark = await PaykitPaymentChoice.spendingOnchainFeeSats(sparkFee: { 210 }, swapFee: { 900 })
        XCTAssertEqual(spark, 210)
        let swap = await PaykitPaymentChoice.spendingOnchainFeeSats(sparkFee: { nil }, swapFee: { 900 })
        XCTAssertEqual(swap, 900, "Spark can't quote or cover it, so the Lightning-funded swap's fee is reviewed")
        let none = await PaykitPaymentChoice.spendingOnchainFeeSats(sparkFee: { nil }, swapFee: { nil })
        XCTAssertNil(none, "Without a quote, Spending pays Lightning endpoints only")
    }

    func testSpendingPaysAnOnchainEndpointWithinTheReviewedFee() async throws {
        rails.balances = (lightning: 1700, onchain: 0)
        rails.plan = .spending(sats: 1500, onchainFeeCapSats: 300)
        let candidates = [candidate(1, p2wpkh)]
        let tooLow = try method().selectEndpoints(candidates: candidates, amount: PaykitBitcoin.amount(sats: 1500))
        XCTAssertTrue(tooLow.payable.isEmpty, "the fee cap doesn't fit the spending balance")

        rails.balances = (lightning: 1800, onchain: 0)
        XCTAssertEqual(try method().selectEndpoints(candidates: candidates, amount: PaykitBitcoin.amount(sats: 1500)).payable, [1])
        rails.onchainResult = .success(txid)
        let outcome = try await method().pay(payment: payment(p2wpkh, payload: address))

        XCTAssertEqual(outcome, .paid(proofJson: PaykitBitcoin.Proof.onchain(txid: txid).json, paidAtMs: nil))
        let send = try XCTUnwrap(rails.onchainSends.first)
        XCTAssertTrue(send.viaSpending)
        XCTAssertEqual(send.maxFeeSats, 300)
    }

    // MARK: Lookup

    func testLookupIsNilOnlyForAnAttemptTheJournalNeverSaw() async throws {
        let unknown = try await method().payment(attemptId: "never")
        XCTAssertNil(unknown)

        rails.plan = PaykitPaymentPlan(rail: .onchain, amountSats: 1500)
        _ = try await method().pay(payment: payment(p2wpkh, payload: address))
        let failed = try await method().payment(attemptId: "attempt-1")
        XCTAssertEqual(failed, .failed)
    }

    func testAPaidAttemptIsReadBackAfterARestart() async throws {
        rails.setHash("hash-1", for: "lnbcrt1")
        rails.lightningPaymentStatus = lightningPaid()
        _ = try await method().pay(payment: payment(PaykitBitcoin.lightningBolt11, payload: "lnbcrt1"))

        let relaunched = FakeRails(journal: PaykitMethodJournal(store: store))
        let restarted = PaykitWalletPaymentMethod(
            rails: relaunched, usdt: PaykitUsdtLiveRail(manager: { nil }), journal: PaykitMethodJournal(store: store)
        )
        let lookup = try await restarted.payment(attemptId: "attempt-1")

        XCTAssertEqual(lookup, .paid(proofJson: PaykitBitcoin.Proof.lightning(preimage: preimage).json, paidAtMs: 42))
    }

    func testAnUnreadableJournalSendsNothing() async throws {
        store.breakStore()
        rails.setHash("hash-1", for: "lnbcrt1")

        do {
            _ = try await method().pay(payment: payment(PaykitBitcoin.lightningBolt11, payload: "lnbcrt1"))
            XCTFail("Nothing is paid without a journal")
        } catch {
            XCTAssertEqual(error as? MethodError, .NotSubmitted(reason: "journal unavailable"))
        }
        do {
            _ = try await method().payment(attemptId: "attempt-1")
            XCTFail("An unreadable journal can't answer a lookup")
        } catch {
            XCTAssertEqual(error as? MethodError, .Unknown(reason: "journal unavailable"))
        }
        XCTAssertTrue(rails.lightningSends.isEmpty)
    }

    func testJournalFileRoundTripsItsAttempts() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = PaykitMethodJournalFile(url: directory.appendingPathComponent("method-journal.json"))
        XCTAssertEqual(try file.load(), [])

        let journal = PaykitMethodJournal(store: file)
        let attempt = PaykitMethodAttempt(
            attemptId: "a", endpoint: p2wpkh, payload: address, amountValue: "0.000015", rail: .onchain, createdAtMs: 1, satsPerVbyte: 4
        )
        XCTAssertTrue(try journal.begin(attempt).isNew)
        XCTAssertFalse(try journal.begin(attempt).isNew)
        try journal.update("a") { $0.txid = self.txid }

        XCTAssertEqual(try PaykitMethodJournal(store: file).attempts().map(\.txid), [txid])
    }

    // MARK: Payee side

    func testVerifyAcceptsAPreimageOfTheInvoiceThatArrived() async throws {
        rails.setHash(preimageHash, for: "lnbcrt-mine")
        rails.setReceivedLightning(preimageHash, at: 900)
        let proof = MethodProof(
            endpoint: PaykitBitcoin.lightningBolt11, payload: "lnbcrt-mine", amount: PaykitBitcoin.amount(sats: 1500),
            attemptId: "a", proofJson: PaykitBitcoin.Proof.lightning(preimage: preimage).json
        )

        let verified = try await method().verify(proof: proof)

        XCTAssertEqual(verified, 900)
    }

    func testVerifyRejectsAPreimageOfAnotherInvoiceOrOneThatNeverArrived() async throws {
        rails.setHash("other-hash", for: "lnbcrt-mine")
        rails.setReceivedLightning(preimageHash, at: 900)
        let proof = MethodProof(
            endpoint: PaykitBitcoin.lightningBolt11, payload: "lnbcrt-mine", amount: PaykitBitcoin.amount(sats: 1500),
            attemptId: "a", proofJson: PaykitBitcoin.Proof.lightning(preimage: preimage).json
        )
        let mismatched = try await method().verify(proof: proof)
        XCTAssertNil(mismatched)

        let otherPreimage = Data(repeating: 0x22, count: 32)
        rails.setHash(PaykitTestHex.string(Data(SHA256.hash(data: otherPreimage))), for: "lnbcrt-mine")
        let unreceived = MethodProof(
            endpoint: PaykitBitcoin.lightningBolt11, payload: "lnbcrt-mine", amount: PaykitBitcoin.amount(sats: 1500),
            attemptId: "a", proofJson: PaykitBitcoin.Proof.lightning(preimage: PaykitTestHex.string(otherPreimage)).json
        )
        let notArrived = try await method().verify(proof: unreceived)
        XCTAssertNil(notArrived)
    }

    func testVerifyAcceptsATxidPayingTheAddressAndRejectsAnother() async throws {
        rails.setReceivedOnchain(txid: txid, address: address, paidSats: 1500, at: 1234)
        func proof(_ txid: String, sats: UInt64 = 1500, type: PaykitBitcoin.Proof? = nil) -> MethodProof {
            MethodProof(
                endpoint: p2wpkh, payload: address, amount: PaykitBitcoin.amount(sats: sats), attemptId: "a",
                proofJson: (type ?? PaykitBitcoin.Proof.onchain(txid: txid)).json
            )
        }

        let paid = try await method().verify(proof: proof(txid))
        let otherTx = try await method().verify(proof: proof(String(repeating: "cd", count: 32)))
        let tooMuch = try await method().verify(proof: proof(txid, sats: 1501))
        let wrongKind = try await method().verify(proof: proof(txid, type: .lightning(preimage: preimage)))

        XCTAssertEqual(paid, 1234)
        XCTAssertNil(otherTx)
        XCTAssertNil(tooMuch)
        XCTAssertNil(wrongKind)
    }

    func testSettlementIdNamesTheProofsSettlement() throws {
        let subject = method()
        let lightningProof = PaykitBitcoin.Proof.lightning(preimage: preimage).json
        let lightning = try subject.settlementId(endpoint: PaykitBitcoin.lightningBolt11, proofJson: lightningProof)
        let onchain = try subject.settlementId(endpoint: p2wpkh, proofJson: PaykitBitcoin.Proof.onchain(txid: txid).json)

        XCTAssertEqual(lightning.map(PaykitTestHex.string), preimageHash)
        XCTAssertEqual(onchain, Data([0x01]) + Data(repeating: 0xAB, count: 32))
        XCTAssertNil(try subject.settlementId(endpoint: p2wpkh, proofJson: Data("{}".utf8)))
    }
}
