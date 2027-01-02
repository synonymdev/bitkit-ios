@testable import Bitkit
import BitkitCore
import enum BreezSdkSpark.SdkError
import Combine
import CryptoKit
import Foundation
import LDKNode
import struct LDKNode.OutPoint
import os
import Paykit
import XCTest

final class PaykitWalletPaymentMethodTests: XCTestCase {
    private final class FakeRails: PaykitPaymentRails, @unchecked Sendable {
        struct LightningSend {
            let bolt11: String
            let amountMsats: UInt64
            let maxFeeMsats: UInt64?
            let attemptId: String
            let tags: [String]
            let journaled: PaykitMethodAttempt?
            let sparkOnly: Bool
            /// The attempt as saved once the rail admitted its send; nil for one never admitted.
            var admitted: PaykitMethodAttempt?
        }

        struct OnchainSend {
            let address: String
            let sats: UInt64
            let satsPerVbyte: UInt32
            let viaSpending: Bool
            let swapProvider: String?
            let maxFeeSats: UInt64?
            let attemptId: String
            let savings: PaykitSavingsChoice
            let tags: [String]
            let journaled: PaykitMethodAttempt?
        }

        private let lock = NSLock()
        private let journal: PaykitMethodJournal
        private var _balances: (lightning: UInt64, onchain: UInt64) = (0, 0)
        private var _plan: PaykitPaymentPlan? = PaykitPaymentPlan(rail: .lightning, amountSats: 1500)
        private var _hashes: [String: String] = [:]
        private var _invoiceRefusals: [String: PaykitPaymentRefusal] = [:]
        private var _invoiceMsats: [String: UInt64] = [:]
        private var _lightningSendError: Error?
        private var _storedLightningPayment: PaykitRailPayment?
        private var _end: (payment: PaykitRailPayment, news: String?, openLooks: Int)?
        /// Read by each look at the payment, under `lock`: with `_end` set, its news goes out, and the look after the last open one
        /// finds that end.
        private var _lightningPayment: PaykitRailPayment? {
            get {
                let found = _storedLightningPayment
                if var end = _end {
                    end.openLooks -= 1
                    if end.openLooks == 0 {
                        _end = nil
                        _storedLightningPayment = end.payment
                    } else {
                        _end = end
                    }
                    end.news.map { ends.send($0) }
                }
                return found
            }
            set { _storedLightningPayment = newValue }
        }

        let ends = PassthroughSubject<String, Never>()

        var paymentEnds: AnyPublisher<String, Never> {
            ends.eraseToAnyPublisher()
        }

        /// The next `openLooks` looks still find the payment open and each comes with `news` of that hash; from then on it ended as
        /// `payment`.
        func end(_ payment: PaykitRailPayment, afterALookWithNewsOf news: String?, openLooks: Int = 1) {
            locked { _end = (payment, news, openLooks) }
        }

        private var _lightningFailureReason: PaymentFailureReason?
        private var _sentOn = PaykitLightningRail.ldk
        private var _nodeRecordMs: UInt64? = 0
        private var _sparkAttempts: Int? = 0
        private var _onchainResult: Result<String, Error> = .success("")
        private var _paidAddresses: Result<Set<String>, Error> = .success([])
        private var _onchainLookup: PaykitRailOnchainStatus = .pending
        private var _onchainGate: (@Sendable () async -> Void)?
        private var _lightningGate: (@Sendable () async -> Void)?
        private var _sparkAttemptsGate: (@Sendable () async -> Void)?
        private var _beforeAdmission: (@Sendable () -> Void)?
        private var _onchainLookupGate: (@Sendable () async -> Void)?
        private var _receivedLightning: [String: (at: UInt64, msats: UInt64)] = [:]
        private var _receivedOnchain: (address: String, paidSats: UInt64, at: UInt64)?
        private var _lookedFor: [String] = []
        private var _onchainLookupError: Error?
        private var _lightningLookupError: Error?
        private var _lightningSends: [LightningSend] = []
        private var _onchainSends: [OnchainSend] = []
        private var _signedSends: [PaykitSignedTransaction] = []
        private var _nodeRuns = true

        init(journal: PaykitMethodJournal) {
            self.journal = journal
        }

        private func locked<T>(_ body: () -> T) -> T {
            lock.withLock(body)
        }

        /// Whether the node runs; off, the rails still answer as set, so a test sees that nothing asks them.
        var nodeRuns: Bool {
            get { locked { _nodeRuns } }
            set { locked { _nodeRuns = newValue } }
        }

        func isNodeRunning() -> Bool {
            nodeRuns
        }

        var balances: (lightning: UInt64, onchain: UInt64) {
            get { locked { _balances } }
            set { locked { _balances = newValue } }
        }

        var plan: PaykitPaymentPlan? {
            get { locked { _plan } }
            set { locked { _plan = newValue } }
        }

        /// Why each BOLT11 invoice can't be paid.
        var invoiceRefusals: [String: PaykitPaymentRefusal] {
            get { locked { _invoiceRefusals } }
            set { locked { _invoiceRefusals = newValue } }
        }

        /// The amounts of the invoices that ask for one of their own.
        var invoiceMsats: [String: UInt64] {
            get { locked { _invoiceMsats } }
            set { locked { _invoiceMsats = newValue } }
        }

        func invoiceRefusal(bolt11: String, amountMsats: UInt64?) -> PaykitPaymentRefusal? {
            if let amountMsats, let asked = invoiceMsats[bolt11], asked != amountMsats {
                return .invoiceAmountDiffers
            }
            return invoiceRefusals[bolt11]
        }

        var lightningSendError: Error? {
            get { locked { _lightningSendError } }
            set { locked { _lightningSendError = newValue } }
        }

        /// The rail a Lightning send goes out on.
        var sentOn: PaykitLightningRail {
            get { locked { _sentOn } }
            set { locked { _sentOn = newValue } }
        }

        /// When the node last changed its record of any invoice; 0 without one, nil when it can't be read.
        var nodeRecordMs: UInt64? {
            get { locked { _nodeRecordMs } }
            set { locked { _nodeRecordMs = newValue } }
        }

        /// How many attempts of any invoice Spark lists; nil when it can't be read.
        var sparkAttemptCount: Int? {
            get { locked { _sparkAttempts } }
            set { locked { _sparkAttempts = newValue } }
        }

        var lightningPaymentStatus: PaykitRailPayment? {
            get { locked { _lightningPayment } }
            set { locked { _lightningPayment = newValue } }
        }

        var lightningFailureReason: PaymentFailureReason? {
            get { locked { _lightningFailureReason } }
            set { locked { _lightningFailureReason = newValue } }
        }

        var onchainResult: Result<String, Error> {
            get { locked { _onchainResult } }
            set { locked { _onchainResult = newValue } }
        }

        /// The addresses the wallet's own history shows a payment to.
        var paidAddresses: Result<Set<String>, Error> {
            get { locked { _paidAddresses } }
            set { locked { _paidAddresses = newValue } }
        }

        func hasPaid(address: String) async throws -> Bool {
            try paidAddresses.get().contains(address)
        }

        /// Runs inside `sparkAttempts`, before the pay records its send.
        var sparkAttemptsGate: (@Sendable () async -> Void)? {
            get { locked { _sparkAttemptsGate } }
            set { locked { _sparkAttemptsGate = newValue } }
        }

        /// Runs inside `payLightning` right before the send is admitted.
        var beforeAdmission: (@Sendable () -> Void)? {
            get { locked { _beforeAdmission } }
            set { locked { _beforeAdmission = newValue } }
        }

        /// Runs inside `payLightning` once the send is admitted, before it answers.
        var lightningGate: (@Sendable () async -> Void)? {
            get { locked { _lightningGate } }
            set { locked { _lightningGate = newValue } }
        }

        /// Runs inside `sendOnchain` before it answers, so a test can hold a send in flight.
        var onchainGate: (@Sendable () async -> Void)? {
            get { locked { _onchainGate } }
            set { locked { _onchainGate = newValue } }
        }

        /// Runs inside `onchainSend(attemptId:)` before it answers, so a test can hold a lookup in flight.
        var onchainLookupGate: (@Sendable () async -> Void)? {
            get { locked { _onchainLookupGate } }
            set { locked { _onchainLookupGate = newValue } }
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

        var signedSends: [PaykitSignedTransaction] {
            locked { _signedSends }
        }

        func setHash(_ hash: String, for bolt11: String) {
            locked { _hashes[bolt11] = hash }
        }

        func setReceivedLightning(_ hash: String, at: UInt64, msats: UInt64 = 1_500_000) {
            locked { _receivedLightning[hash] = (at, msats) }
        }

        func failLightningLookups(with error: Error?) {
            locked { _lightningLookupError = error }
        }

        func failOnchainLookups(with error: Error?) {
            locked { _onchainLookupError = error }
        }

        func setReceivedOnchain(address: String, paidSats: UInt64, at: UInt64) {
            locked { _receivedOnchain = (address, paidSats, at) }
        }

        /// The address and attempt of each payment the wallet was asked to look for.
        var lookedFor: [String] {
            locked { _lookedFor }
        }

        func spendableSats() -> (lightning: UInt64, onchain: UInt64) {
            balances
        }

        /// Runs as the method reads the staged plan, before it saves an attempt.
        var whilePlanIsRead: (() -> Void)?

        func stagedPlan() -> PaykitPaymentPlan? {
            whilePlanIsRead?()
            return plan
        }

        func stagedPlan(for _: MethodPayment) -> PaykitPaymentPlan? {
            stagedPlan()
        }

        private var _begun: [String] = []

        /// The attempts named as paying the staged plan.
        var begun: [String] {
            locked { _begun }
        }

        /// Whether another attempt began to pay the plan since it was read.
        var isPlanTaken = false

        func began(_: PaykitPaymentPlan, attemptId: String) -> Bool {
            guard !isPlanTaken else { return false }
            locked { _begun.append(attemptId) }
            return true
        }

        private var _preview: PaykitPreview?
        private var _estimate: UInt64?

        var previewed: PaykitPreview? {
            get { locked { _preview } }
            set { locked { _preview = newValue } }
        }

        /// What any amount in another currency is in sats.
        var estimate: UInt64? {
            get { locked { _estimate } }
            set { locked { _estimate = newValue } }
        }

        func preview() -> PaykitPreview? {
            previewed
        }

        func estimatedSats(_: Amount) -> UInt64? {
            estimate
        }

        func paymentHash(bolt11: String) -> String? {
            locked { _hashes[bolt11] }
        }

        func payLightning(
            bolt11: String,
            amountMsats: UInt64,
            maxFeeMsats: UInt64?,
            attemptId: String,
            tags: [String],
            sparkOnly: Bool,
            onAdmitted: @escaping @Sendable (PaykitLightningRail) throws -> Void
        ) async throws {
            let journaled = try? journal.attempt(attemptId)
            let error = locked {
                _lightningSends.append(LightningSend(
                    bolt11: bolt11, amountMsats: amountMsats, maxFeeMsats: maxFeeMsats, attemptId: attemptId, tags: tags,
                    journaled: journaled, sparkOnly: sparkOnly
                ))
                return _lightningSendError
            }
            // A send that ends as not sent was never admitted.
            if !(error is PaykitRailError) {
                beforeAdmission?()
                do {
                    try onAdmitted(sentOn)
                } catch {
                    throw PaykitRailError.notSent("not admitted")
                }
                let admitted = try? journal.attempt(attemptId)
                locked { _lightningSends[_lightningSends.count - 1].admitted = admitted }
            }
            if let gate = lightningGate {
                await gate()
            }
            if let error {
                throw error
            }
        }

        func sparkAttempts(paymentHash _: String) async -> Int? {
            if let gate = sparkAttemptsGate {
                await gate()
            }
            return sparkAttemptCount
        }

        func nodeRecordMs(paymentHash _: String) -> UInt64? {
            nodeRecordMs
        }

        func isLightningSendOver(_ attempt: PaykitMethodAttempt) async -> Bool {
            locked {
                switch attempt.lightningSentOn {
                case .ldk: _lightningPayment.map { payment in
                        payment.status == .failed && attempt.nodeRecordMsBefore.map { payment.timestampMs != $0 } == true
                    } == true
                case .spark: attempt.sparkAttemptsBefore.flatMap { before in _sparkAttempts.map { $0 > before } } == true
                case nil: false
                }
            }
        }

        func lightningFailureReason(paymentHash _: String) async -> PaymentFailureReason? {
            locked { _lightningFailureReason }
        }

        func lightningPayment(paymentHash _: String) async throws -> PaykitRailPayment? {
            locked {
                _nodeLookups += 1
                return _lightningPayment
            }
        }

        private var _sparkAlone: Set<String> = []
        private var _sparkPayment: PaykitRailPayment?
        private var _nodeLookups = 0

        /// The invoices Spark alone pays.
        var sparkAlone: Set<String> {
            get { locked { _sparkAlone } }
            set { locked { _sparkAlone = newValue } }
        }

        /// What Spark lists of any invoice.
        var sparkPaymentStatus: PaykitRailPayment? {
            get { locked { _sparkPayment } }
            set { locked { _sparkPayment = newValue } }
        }

        /// How often the node's payments were asked for.
        var nodeLookups: Int {
            locked { _nodeLookups }
        }

        func sparkAlonePays(bolt11: String, amountSats _: UInt64) -> Bool {
            sparkAlone.contains(bolt11)
        }

        func sparkPayment(paymentHash _: String) async throws -> PaykitRailPayment? {
            sparkPaymentStatus
        }

        func sendOnchain(
            address: String,
            sats: UInt64,
            satsPerVbyte: UInt32,
            viaSpending: Bool,
            swapProvider: String?,
            maxFeeSats: UInt64?,
            attemptId: String,
            savings: PaykitSavingsChoice,
            tags: [String]
        ) async throws -> String {
            let journaled = try? journal.attempt(attemptId)
            if let gate = onchainGate {
                await gate()
            }
            let result: Result<String, Error> = locked {
                _onchainSends.append(OnchainSend(
                    address: address, sats: sats, satsPerVbyte: satsPerVbyte, viaSpending: viaSpending, swapProvider: swapProvider,
                    maxFeeSats: maxFeeSats, attemptId: attemptId, savings: savings, tags: tags, journaled: journaled
                ))
                return _onchainResult
            }
            return try result.get()
        }

        func sendSigned(_ transaction: PaykitSignedTransaction, address _: String, sats _: UInt64, attemptId _: String) async throws -> String {
            locked { _signedSends.append(transaction) }
            return transaction.txid
        }

        func onchainSend(attemptId _: String) async throws -> PaykitRailOnchainStatus {
            if let gate = onchainLookupGate {
                await gate()
            }
            return onchainLookup
        }

        func receivedLightning(paymentHash: String, msats: UInt64) async throws -> UInt64? {
            if let error = locked({ _lightningLookupError }) {
                throw error
            }
            return locked { _receivedLightning[paymentHash].flatMap { msats <= $0.msats ? $0.at : nil } }
        }

        func receivedOnchain(address: String, sats: UInt64) async throws -> PaykitOnchainReceived? {
            if let error = locked({ _onchainLookupError }) {
                throw error
            }
            return locked {
                guard let received = _receivedOnchain, address == received.address, sats <= received.paidSats else { return nil }
                return PaykitOnchainReceived(confirmedAtMs: received.at, txids: ["aa"])
            }
        }

        func lookForOnchain(address: String, attemptId: String, isWalletOpen: @escaping @Sendable () -> Bool) {
            locked { _lookedFor.append("\(address) \(attemptId)\(isWalletOpen() ? "" : " closed")") }
        }
    }

    private struct Unanswered: Error {}

    private final class FakeUsdt: PaykitUsdtRail, @unchecked Sendable {
        private let lock = NSLock()
        private var _maximumFee: UInt64 = 20
        private var _sent: [String] = []
        private var _verifyError: Error?
        private var _sendGate: (@Sendable () async -> Void)?
        private var _quoteGate: (@Sendable () async -> Void)?
        private var _quoteError: Error?
        private var _transferGate: (@Sendable () async -> Void)?
        private var _storedTransfer: UsdtTransfer??
        private var _paymentProof: UsdtPaymentProof?
        private var _verifiedPayment: UsdtVerifiedPayment?

        /// When set, `transfer(id:)` answers it: `.some(nil)` as a transfer the wallet never stored.
        var storedTransfer: UsdtTransfer?? {
            get { lock.withLock { _storedTransfer } }
            set { lock.withLock { _storedTransfer = newValue } }
        }

        /// Answered by `proof`.
        var paymentProof: UsdtPaymentProof? {
            get { lock.withLock { _paymentProof } }
            set { lock.withLock { _paymentProof = newValue } }
        }

        /// Answered by `verify`.
        var verifiedPayment: UsdtVerifiedPayment? {
            get { lock.withLock { _verifiedPayment } }
            set { lock.withLock { _verifiedPayment = newValue } }
        }

        /// Thrown by `quote` when set.
        var quoteError: Error? {
            get { lock.withLock { _quoteError } }
            set { lock.withLock { _quoteError = newValue } }
        }

        /// The quotes `quoted` knows.
        var quotes: [String: UsdtQuote] {
            get { lock.withLock { _quotes } }
            set { lock.withLock { _quotes = newValue } }
        }

        private var _quotes: [String: UsdtQuote] = [:]
        private var _quoteRequests = 0

        var quoteRequests: Int {
            lock.withLock { _quoteRequests }
        }

        func quoted(_ id: String) async -> UsdtQuote? {
            quotes[id]
        }

        private var _quotedUnits: UInt64?

        /// Quoted instead of the units asked for when set.
        var quotedUnits: UInt64? {
            get { lock.withLock { _quotedUnits } }
            set { lock.withLock { _quotedUnits = newValue } }
        }

        /// Runs inside `quote` before it returns, so a test can hold a pay before it saves its quote.
        var quoteGate: (@Sendable () async -> Void)? {
            get { lock.withLock { _quoteGate } }
            set { lock.withLock { _quoteGate = newValue } }
        }

        /// Runs inside `send` before it returns, so a test can hold a send in flight.
        var sendGate: (@Sendable () async -> Void)? {
            get { lock.withLock { _sendGate } }
            set { lock.withLock { _sendGate = newValue } }
        }

        /// When set, `transfer(id:)` runs it and then finds no transfer, as before core has stored the send.
        var transferGate: (@Sendable () async -> Void)? {
            get { lock.withLock { _transferGate } }
            set { lock.withLock { _transferGate = newValue } }
        }

        func failVerifies(with error: Error?) {
            lock.withLock { _verifyError = error }
        }

        var maximumFee: UInt64 {
            get { lock.withLock { _maximumFee } }
            set { lock.withLock { _maximumFee = newValue } }
        }

        var sent: [String] {
            lock.withLock { _sent }
        }

        private var _isTurnedOn = true

        var turnedOn: Bool {
            get { lock.withLock { _isTurnedOn } }
            set { lock.withLock { _isTurnedOn = newValue } }
        }

        func isTurnedOn() -> Bool {
            turnedOn
        }

        private var _spendable: UInt64? = 10_000_000

        var spendable: UInt64? {
            get { lock.withLock { _spendable } }
            set { lock.withLock { _spendable = newValue } }
        }

        func spendableUnits() -> UInt64? {
            spendable
        }

        func ownAddress() async throws -> String {
            "0x0000000000000000000000000000000000000001"
        }

        func quote(recipient: String, units: UInt64) async throws -> UsdtQuote {
            lock.withLock { _quoteRequests += 1 }
            if let gate = quoteGate {
                await gate()
            }
            if let quoteError {
                throw quoteError
            }
            let quoted = quotedUnits ?? units
            return UsdtQuote(
                bridgeProvider: nil, id: "quote", recipient: recipient, destination: .arbitrum,
                amount: quoted, receivedAmount: quoted, maximumFee: maximumFee, expiresAt: UInt64.max
            )
        }

        func send(_ quote: UsdtQuote) async throws {
            if let gate = sendGate {
                await gate()
            }
            lock.withLock { _sent.append(quote.id) }
        }

        private var _lookupGate: (@Sendable () async -> Void)?

        /// Runs inside `transfer(id:)` before it answers `storedTransfer`, as while the servers don't answer.
        var lookupGate: (@Sendable () async -> Void)? {
            get { lock.withLock { _lookupGate } }
            set { lock.withLock { _lookupGate = newValue } }
        }

        func transfer(id _: String) async throws -> UsdtTransfer? {
            if let storedTransfer {
                await lookupGate?()
                return storedTransfer
            }
            guard let gate = transferGate else { throw Unanswered() }
            await gate()
            return nil
        }

        /// Signs for the payer and the payee of the fixtures only.
        func proof(transferId _: String, binding: UsdtPaymentProofBinding) async throws -> UsdtPaymentProof? {
            binding.payer == PaykitTestIdentity.payerId && binding.payee == PaykitTestIdentity.payeeId ? paymentProof : nil
        }

        /// The proof is signed for the payer and the payee of the fixtures, so for others it is wrong.
        func verify(binding: UsdtPaymentProofBinding, proof _: UsdtPaymentProof) async throws -> UsdtVerifiedPayment? {
            if let error = lock.withLock({ _verifyError }) {
                throw error
            }
            guard binding.payer == PaykitTestIdentity.payerId, binding.payee == PaykitTestIdentity.payeeId else {
                throw UsdtError.InvalidPaymentProof
            }
            return verifiedPayment
        }
    }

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
        setUpJournal()
    }

    private func setUpJournal() {
        store = PaykitMemoryJournalStore()
        journal = PaykitMethodJournal(store: store)
        rails = FakeRails(journal: journal)
    }

    private func method() -> PaykitWalletPaymentMethod {
        PaykitWalletPaymentMethod(rails: rails, usdt: PaykitUsdtLiveRail(manager: { nil }), journal: journal, now: { 1000 })
    }

    /// An on-chain endpoint carries a regtest address of its kind; any other a placeholder.
    private func candidate(_ id: UInt32, _ identifier: String) -> EndpointCandidate {
        let addresses = [
            address, "bcrt1pqypqxpq9qcrsszg2pvxq6rs0zqg3yyc5z5tpwxqergd3c8g7rusq58nmtx", "2MsFFCK16VhsCcvPXruztdzzcTZEQCbNKjJ",
            "mipcBbFg9gMiCh81Kj8tqqdgoZub1ZJRfn",
        ]
        let payload = PaykitBitcoin.onchainIdentifiers().firstIndex(of: identifier).map { addresses[$0] } ?? "payload-\(id)"
        return EndpointCandidate(id: id, identifier: identifier, payload: payload)
    }

    func testAnOnchainEndpointWhosePayloadIsNotABitcoinAddressOfItsKindIsNeitherOfferedNorSent() async throws {
        // A Spark address, an invoice, an address of another kind, and one of another network.
        let payloads = [
            "sprt1pgss9qdvrtyqlhxlcd5wtsz0gvtc8yr5dnkhf3l4s0h9scf2gmpf0rqrt8zsjh", "lnbcrt1pjqxyz", "mipcBbFg9gMiCh81Kj8tqqdgoZub1ZJRfn",
            "bc1q6rhpng9evdsfnn833a4f4vej0asu6dk5cvanku",
        ]
        rails.balances = (lightning: 1800, onchain: 1800)
        rails.plan = PaykitPaymentPlan(rail: .onchain, amountSats: 1500, satsPerVbyte: 7, viaSpending: true, spendingFeeCapSats: 300)
        rails.onchainResult = .success(txid)

        let selected = try method().selectEndpoints(
            candidates: payloads.enumerated().map { EndpointCandidate(id: UInt32($0.offset), identifier: p2wpkh, payload: $0.element) },
            requestedAmount: PaykitBitcoin.amount(sats: 1500)
        )
        var outcomes: [MethodOutcome] = []
        for (index, payload) in payloads.enumerated() {
            try await outcomes.append(method().pay(payment: payment(p2wpkh, payload: payload, attemptId: "attempt-\(index)")))
        }

        let valid = try method().selectEndpoints(candidates: [candidate(9, p2wpkh)], requestedAmount: PaykitBitcoin.amount(sats: 1500))
        XCTAssertEqual(selected.payable, [], "None is offered")
        XCTAssertEqual(valid.payable, [9], "A regtest address of its kind is")
        XCTAssertEqual(outcomes, [.failed, .failed, .failed, .failed])
        XCTAssertEqual(rails.onchainSends.map(\.address), [], "None reaches a rail")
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
        rails.plan = .spending(sats: 1000, onchainFeeCapSats: 300)
        rails.balances = (1_000_000, 1_000_000)
        let onchain = PaykitBitcoin.onchainIdentifiers()
        let candidates = [
            candidate(1, onchain[3]), candidate(2, PaykitBitcoin.lightningLnurl), candidate(3, onchain[1]),
            candidate(4, PaykitBitcoin.lightningBolt11), candidate(5, onchain[0]), candidate(6, onchain[2]),
        ]

        let selected = try method().selectEndpoints(candidates: candidates, requestedAmount: PaykitBitcoin.amount(sats: 1000))

        XCTAssertEqual(selected.payable, [4, 2, 5, 3, 6, 1])
        XCTAssertTrue(selected.undecided.isEmpty)
    }

    func testSelectionOffersOnlyTheRailThePlanChose() throws {
        rails.balances = (1_000_000, 1_000_000)
        let candidates = [candidate(1, PaykitBitcoin.lightningBolt11), candidate(2, p2wpkh)]

        rails.plan = PaykitPaymentPlan(rail: .onchain, amountSats: 1000, satsPerVbyte: 2, savingsFeeCapSats: 500)
        var selected = try method().selectEndpoints(candidates: candidates, requestedAmount: PaykitBitcoin.amount(sats: 1000))
        XCTAssertEqual(selected.payable, [2])
        XCTAssertEqual(selected.undecided, [], "The user chose another way, so waiting changes nothing")

        rails.plan = PaykitPaymentPlan(rail: .lightning, amountSats: 1000)
        selected = try method().selectEndpoints(candidates: candidates, requestedAmount: PaykitBitcoin.amount(sats: 1000))
        XCTAssertEqual(selected.payable, [1])
        XCTAssertEqual(selected.undecided, [])
    }

    func testSelectionFailsWhatTheBalanceCantCoverRoundingUpToWholeSats() throws {
        rails.plan = .spending(sats: 1000, onchainFeeCapSats: 300)
        rails.balances = (999, 5000)
        let candidates = [candidate(1, PaykitBitcoin.lightningBolt11), candidate(2, p2wpkh)]
        let amount = Amount(asset: PaykitBitcoin.asset, value: "0.00000999001")

        var selected = try method().selectEndpoints(candidates: candidates, requestedAmount: amount)
        XCTAssertEqual(selected.payable, [2])
        XCTAssertEqual(selected.undecided, [UndecidedEndpoint(id: 1, error: .NotSubmitted(reason: "balance too low"))])

        rails.balances = (1000, 5000)
        selected = try method().selectEndpoints(candidates: candidates, requestedAmount: amount)
        XCTAssertEqual(selected.payable, [1, 2])
        XCTAssertEqual(selected.undecided, [])
        XCTAssertNoThrow(try method().transfer(endpoint: p2wpkh, payload: address, amount: amount))
    }

    func testOnchainFromSpendingIsHeldToNeitherTheLightningLimitNorSavings() throws {
        rails.balances = (1000, 0)
        let candidates = [candidate(1, p2wpkh)]

        rails.plan = PaykitPaymentPlan(rail: .onchain, amountSats: 1500, satsPerVbyte: 2, viaSpending: true, spendingFeeCapSats: 300)
        XCTAssertEqual(try method().selectEndpoints(candidates: candidates, requestedAmount: PaykitBitcoin.amount(sats: 1500)).payable, [1])

        rails.plan = PaykitPaymentPlan(rail: .onchain, amountSats: 1500, satsPerVbyte: 2, savingsFeeCapSats: 500)
        let fromSavings = try method().selectEndpoints(candidates: candidates, requestedAmount: PaykitBitcoin.amount(sats: 1500))
        XCTAssertEqual(fromSavings.payable, [])
        XCTAssertEqual(fromSavings.undecided, [UndecidedEndpoint(id: 1, error: .NotSubmitted(reason: "balance too low"))])
    }

    func testOnchainFromSavingsNeedsTheAmountAndItsFeeCap() throws {
        rails.balances = (0, 1800)
        let candidates = [candidate(1, p2wpkh)]

        rails.plan = PaykitPaymentPlan(rail: .onchain, amountSats: 1500, satsPerVbyte: 2, savingsFeeCapSats: 300)
        XCTAssertEqual(try method().selectEndpoints(candidates: candidates, requestedAmount: PaykitBitcoin.amount(sats: 1500)).payable, [1])

        rails.plan = PaykitPaymentPlan(rail: .onchain, amountSats: 1500, satsPerVbyte: 2, savingsFeeCapSats: 301)
        let short = try method().selectEndpoints(candidates: candidates, requestedAmount: PaykitBitcoin.amount(sats: 1500))
        XCTAssertEqual(short.undecided, [UndecidedEndpoint(id: 1, error: .NotSubmitted(reason: "balance too low"))])
    }

    func testNothingIsOfferedWithoutAPlan() throws {
        rails.plan = nil
        rails.balances = (1_000_000, 1_000_000)

        let selected = try method().selectEndpoints(
            candidates: [candidate(1, PaykitBitcoin.lightningBolt11), candidate(2, p2wpkh)], requestedAmount: PaykitBitcoin.amount(sats: 1000)
        )

        let refused = MethodError.NotSubmitted(reason: "needs the user")
        XCTAssertEqual(selected.payable, [])
        XCTAssertEqual(selected.undecided, [UndecidedEndpoint(id: 1, error: refused), UndecidedEndpoint(id: 2, error: refused)])
    }

    /// Paykit takes a failure as "not now" and asks the payee for nothing newer. What it finds in neither list isn't paid by
    /// this wallet, or not by what the user approved.
    func testTheFinalStepFailsOnlyWhatMayChangeWithoutThePayee() throws {
        let bolt11 = PaykitBitcoin.lightningBolt11
        let sats = PaykitBitcoin.amount(sats: 1500)
        let units = PaykitUsdt.amount(units: 1_000_000)
        let savings = PaykitPaymentPlan(rail: .onchain, amountSats: 1500, satsPerVbyte: 2, savingsFeeCapSats: 300)
        let lightning = PaykitPaymentPlan(rail: .lightning, amountSats: 1500)
        let signed = PaykitPaymentPlan(
            rail: .onchain, amountSats: 1500, signedTransaction: .paying([("bcrt1qg7ns03apr9xn4w7r29l8dczgqrwmg27w8sq9fn", 1500)])
        )
        let usdt = PaykitPaymentPlan.usdt(units: 1_000_000, feeCap: 20)
        let short = MethodError.NotSubmitted(reason: "balance too low")
        rails.invoiceRefusals = ["expired": .invoiceExpired]
        struct Case {
            let reason: String
            var plan: PaykitPaymentPlan?
            let endpoint: String
            var payload: String?
            let amount: Amount
            var usdtBalance: UInt64? = 10_000_000
            var isUsdtOn = true
            var balances: (UInt64, UInt64) = (1_000_000, 1_000_000)
            var failure: MethodError?
        }
        let cases = [
            Case(reason: "unsupported", plan: lightning, endpoint: "btc-lightning-bolt12", amount: sats),
            Case(reason: "another asset", plan: lightning, endpoint: bolt11, amount: units),
            Case(reason: "expired invoice", plan: lightning, endpoint: bolt11, payload: "expired", amount: sats),
            Case(reason: "invalid address", plan: savings, endpoint: p2wpkh, payload: "no address", amount: sats),
            Case(reason: "invalid usdt address", plan: usdt, endpoint: PaykitUsdt.identifier, payload: "no address", amount: units),
            Case(reason: "on-chain chosen", plan: savings, endpoint: bolt11, amount: sats),
            Case(reason: "lightning chosen", plan: lightning, endpoint: p2wpkh, amount: sats),
            Case(reason: "usdt not chosen", plan: savings, endpoint: PaykitUsdt.identifier, amount: units),
            Case(reason: "signed for another payment", plan: signed, endpoint: p2wpkh, amount: sats),
            Case(reason: "usdt off", plan: usdt, endpoint: PaykitUsdt.identifier, amount: units, isUsdtOn: false),
            Case(reason: "no plan", endpoint: bolt11, amount: sats, failure: .NotSubmitted(reason: "needs the user")),
            Case(reason: "no plan, usdt", endpoint: PaykitUsdt.identifier, amount: units, failure: .NotSubmitted(reason: "needs the user")),
            Case(reason: "spending too low", plan: lightning, endpoint: bolt11, amount: sats, balances: (1499, 1_000_000), failure: short),
            Case(reason: "savings too low", plan: savings, endpoint: p2wpkh, amount: sats, balances: (1_000_000, 1799), failure: short),
            Case(reason: "usdt too low", plan: usdt, endpoint: PaykitUsdt.identifier, amount: units, usdtBalance: 1_000_019, failure: short),
            Case(reason: "usdt balance unread", plan: usdt, endpoint: PaykitUsdt.identifier, amount: units, usdtBalance: nil, failure: short),
        ]
        for test in cases {
            let rail = FakeUsdt()
            rail.turnedOn = test.isUsdtOn
            rail.spendable = test.usdtBalance
            rails.plan = test.plan
            rails.balances = test.balances
            let subject = PaykitWalletPaymentMethod(rails: rails, usdt: rail, journal: journal, now: { 1000 })
            let payload = test.payload ?? (test.endpoint == PaykitUsdt.identifier ? usdtAddress : candidate(1, test.endpoint).payload)

            let selected = try subject.selectEndpoints(
                candidates: [EndpointCandidate(id: 1, identifier: test.endpoint, payload: payload)], requestedAmount: test.amount
            )

            XCTAssertEqual(selected.payable, [], test.reason)
            XCTAssertEqual(selected.undecided, test.failure.map { [UndecidedEndpoint(id: 1, error: $0)] } ?? [], test.reason)
        }
    }

    /// Paykit names the amount asked for, and works out what the endpoint gets for it after this step.
    func testAPriceInAnotherCurrencyIsPaidTheWayAndForTheAmountTheUserApproved() throws {
        let euros = Amount(asset: "eur", value: "1")
        let usdt = FakeUsdt()
        let subject = PaykitWalletPaymentMethod(rails: rails, usdt: usdt, journal: journal, now: { 1000 })
        let candidates = [
            candidate(1, PaykitBitcoin.lightningBolt11), candidate(2, p2wpkh),
            EndpointCandidate(id: 3, identifier: PaykitUsdt.identifier, payload: usdtAddress),
        ]
        let ways: [(plan: PaykitPaymentPlan, id: UInt32)] = [
            (PaykitPaymentPlan(rail: .lightning, amountSats: 1500), 1), (PaykitPaymentPlan(rail: .onchain, amountSats: 1500), 2),
            (.usdt(units: 1_100_000, feeCap: 20), 3),
        ]
        for (plan, id) in ways {
            rails.plan = plan
            rails.balances = (1500, 1500)
            usdt.spendable = 1_100_020
            let covered = try subject.selectEndpoints(candidates: candidates, requestedAmount: euros)
            XCTAssertEqual(covered.payable, [id])
            XCTAssertEqual(covered.undecided, [])

            rails.balances = (1499, 1499)
            usdt.spendable = 1_100_019
            let short = try subject.selectEndpoints(candidates: candidates, requestedAmount: euros)
            XCTAssertEqual(short.payable, [])
            XCTAssertEqual(short.undecided, [UndecidedEndpoint(id: id, error: .NotSubmitted(reason: "balance too low"))])
        }
    }

    private let usdtAddress = "0x5aaeb6053f3e94c9b9a09f33669435e7ef1beaed"

    func testAPublicEndpointPaysNoRequestAndNoPeriod() throws {
        rails.balances = (1500, 0)
        let ways: [(name: String, plan: PaykitPaymentPlan?, preview: PaykitPreview?, nodeRuns: Bool)] = [
            ("preview", nil, PaykitPreview(), true), ("payment", PaykitPaymentPlan(rail: .lightning, amountSats: 1500), nil, true),
            ("node off", nil, nil, false),
        ]
        for (name, plan, preview, nodeRuns) in ways {
            (rails.plan, rails.previewed, rails.nodeRuns) = (plan, preview, nodeRuns)
            for (paidFor, sources) in [
                (.request, [.request]), (.billingPeriod, [.periodDetails, .privatePaymentList]), (.unrequested, [.privatePaymentList, .public]),
            ] as [(PaidFor, [EndpointSource])] {
                let offered: [EndpointSource] = [.request, .periodDetails, .privatePaymentList, .public].filter {
                    $0 == .public || sources.contains($0)
                }
                let selected = try method().selectEndpoints(
                    candidates: offered.enumerated().map {
                        EndpointCandidate(
                            id: UInt32($0.offset), identifier: PaykitBitcoin.lightningBolt11, payload: "lnbcrt1", source: $0.element,
                            paidFor: paidFor
                        )
                    },
                    requestedAmount: PaykitBitcoin.amount(sats: 1500)
                )

                let ids = selected.payable + selected.undecided.map(\.id)
                XCTAssertEqual(ids.map { offered[Int($0)] }, sources, "\(name), \(paidFor)")
            }
        }
    }

    /// Only a USDT payment names its payer, so its payee can credit the request.
    func testOfThePublicEndpointsOnlyUsdtPaysARequestOrAPeriod() throws {
        rails.balances = (1500, 5000)
        let usdt = FakeUsdt()
        usdt.spendable = 10_000_000
        let subject = PaykitWalletPaymentMethod(rails: rails, usdt: usdt, journal: journal, now: { 1000 })
        let (sats, units) = (PaykitBitcoin.amount(sats: 1500), PaykitUsdt.amount(units: 1_000_000))
        let lightning = PaykitPaymentPlan(rail: .lightning, amountSats: 1500)
        let savings = PaykitPaymentPlan(rail: .onchain, amountSats: 1500, satsPerVbyte: 2, savingsFeeCapSats: 300)
        let cases: [(identifier: String, payload: String, amount: Amount, plan: PaykitPaymentPlan, paysRequests: Bool)] = [
            (PaykitBitcoin.lightningBolt11, candidate(1, PaykitBitcoin.lightningBolt11).payload, sats, lightning, false),
            (PaykitBitcoin.lightningLnurl, candidate(1, PaykitBitcoin.lightningLnurl).payload, sats, lightning, false),
            (p2wpkh, address, sats, savings, false),
            (PaykitUsdt.identifier, usdtAddress, units, .usdt(units: 1_000_000, feeCap: 20), true),
        ]
        for (identifier, payload, amount, plan, paysRequests) in cases {
            for isPreview in [false, true] {
                (rails.plan, rails.previewed) = isPreview ? (nil, PaykitPreview()) : (plan, nil)
                for paidFor in [PaidFor.request, .billingPeriod, .unrequested] {
                    let selected = try subject.selectEndpoints(
                        candidates: [EndpointCandidate(id: 1, identifier: identifier, payload: payload, source: .public, paidFor: paidFor)],
                        requestedAmount: amount
                    )

                    let name = "\(identifier), \(paidFor), preview: \(isPreview)"
                    XCTAssertEqual(selected.payable, paysRequests || paidFor == .unrequested ? [1] : [], name)
                    XCTAssertEqual(selected.undecided, [], name)
                }
            }
        }
    }

    func testAPreviewOffersEveryEndpointThisWalletPaysAlsoWithoutTheBalance() throws {
        rails.plan = nil
        rails.previewed = PaykitPreview()
        let candidates = [
            candidate(0, p2wpkh), candidate(1, PaykitBitcoin.lightningLnurl), candidate(2, PaykitBitcoin.lightningBolt11),
            candidate(3, "eur-sepa-iban"), EndpointCandidate(id: 4, identifier: p2wpkh, payload: "no address"),
            EndpointCandidate(id: 5, identifier: PaykitUsdt.identifier, payload: usdtAddress),
        ]
        let subject = PaykitWalletPaymentMethod(rails: rails, usdt: FakeUsdt(), journal: journal, now: { 1000 })

        rails.balances = (1000, 0)
        var offered = try subject.selectEndpoints(candidates: candidates, requestedAmount: PaykitBitcoin.amount(sats: 1000))
        XCTAssertEqual(offered.payable, [2, 1, 0])
        XCTAssertEqual(offered.undecided, [], "A failure keeps Paykit from asking the payee for endpoints this wallet pays")

        rails.balances = (999, 0)
        offered = try subject.selectEndpoints(candidates: candidates, requestedAmount: PaykitBitcoin.amount(sats: 1000))
        XCTAssertEqual(offered.payable, [0, 2, 1], "A hardware wallet may still pay it")

        let fraction = try subject.selectEndpoints(
            candidates: candidates,
            requestedAmount: Amount(asset: PaykitBitcoin.asset, value: "0.00000999001")
        )
        XCTAssertEqual(fraction.payable, [0, 2, 1], "Each is paid the sats it rounds up to")
    }

    func testAPreviewPutsUsdtFirstWhenThePriceIsInItOrInDollarsAndItsBalanceCoversIt() throws {
        rails.plan = nil
        rails.previewed = PaykitPreview()
        rails.balances = (5000, 0)
        rails.estimate = 5000
        let usdt = FakeUsdt()
        let subject = PaykitWalletPaymentMethod(rails: rails, usdt: usdt, journal: journal, now: { 1000 })
        let candidates = [
            candidate(0, p2wpkh), candidate(1, PaykitBitcoin.lightningBolt11),
            EndpointCandidate(id: 2, identifier: PaykitUsdt.identifier, payload: usdtAddress),
            EndpointCandidate(id: 3, identifier: PaykitUsdt.identifier, payload: "no address"),
        ]
        func offered(_ asset: String, _ value: String = "5.00") throws -> [UInt32] {
            try subject.selectEndpoints(candidates: candidates, requestedAmount: Amount(asset: asset, value: value)).payable
        }

        usdt.spendable = 5_000_000
        XCTAssertEqual(try offered("usd"), [2, 1, 0])
        XCTAssertEqual(try offered(PaykitUsdt.asset, "5"), [2])

        usdt.spendable = 4_999_999
        XCTAssertEqual(try offered("usd"), [1, 0, 2])
        XCTAssertEqual(try offered(PaykitUsdt.asset, "5"), [2])

        rails.estimate = nil
        XCTAssertEqual(try offered("eur"), [0, 1, 2], "Without a rate of its own the wallet can't tell whether spending covers it")
        for id in [0, 1, 2] {
            XCTAssertThrowsError(
                try subject.transfer(
                    endpoint: candidates[id].identifier,
                    payload: candidates[id].payload,
                    amount: Amount(asset: "usd", value: "5.00")
                ),
                "Without a rate its request agreed, no endpoint takes the payment"
            )
        }

        usdt.turnedOn = false
        XCTAssertEqual(try offered("usd"), [0, 1])
    }

    func testAPreviewOffersUsdtTurnedOffWhenARequestTakesNothingElse() throws {
        rails.previewed = PaykitPreview()
        let usdt = FakeUsdt()
        usdt.turnedOn = false
        let subject = PaykitWalletPaymentMethod(rails: rails, usdt: usdt, journal: journal, now: { 1000 })
        let endpoint = EndpointCandidate(id: 1, identifier: PaykitUsdt.identifier, payload: usdtAddress)

        for (candidates, asset) in [([endpoint], PaykitUsdt.asset), ([endpoint, candidate(0, p2wpkh)], PaykitUsdt.asset), ([endpoint], "usd")] {
            let offered = try subject.selectEndpoints(candidates: candidates, requestedAmount: Amount(asset: asset, value: "5.00"))
            XCTAssertEqual(offered.payable, [1], "Its review then asks to turn USDT on")
        }
    }

    /// Paykit names the sats the request asks for, and works out the USDT by its rate after this step.
    func testARequestInBitcoinIsPaidInUsdtOnlyByARateItAgreed() throws {
        let price = PaykitBitcoin.amount(sats: 1500)
        let usdt = FakeUsdt()
        usdt.spendable = 1_500_020
        rails.balances = (1500, 1500)
        let subject = PaykitWalletPaymentMethod(rails: rails, usdt: usdt, journal: journal, now: { 1000 })
        let candidates = [
            EndpointCandidate(id: 0, identifier: PaykitUsdt.identifier, payload: usdtAddress),
            candidate(1, p2wpkh), candidate(2, PaykitBitcoin.lightningBolt11),
        ]
        func offered(_ candidates: [EndpointCandidate], _ amount: Amount) throws -> [UInt32] {
            try subject.selectEndpoints(candidates: candidates, requestedAmount: amount).payable
        }

        rails.plan = nil
        rails.previewed = PaykitPreview()
        XCTAssertEqual(try offered(candidates, price), [2, 1])
        XCTAssertEqual(try offered([candidates[0]], price), [])

        rails.previewed = PaykitPreview(hasRates: true)
        XCTAssertEqual(try offered(candidates, price), [2, 1, 0], "Bitcoin comes first, as the request is priced in it")
        XCTAssertEqual(try offered([candidates[0]], price), [0])
        XCTAssertEqual(try offered(candidates, PaykitBitcoin.amount(sats: 0)), [])
        XCTAssertThrowsError(
            try subject.transfer(endpoint: PaykitUsdt.identifier, payload: usdtAddress, amount: price),
            "Rates without one for USDT pay nothing in it"
        )

        rails.previewed = nil
        rails.plan = .usdt(units: 1_500_000, feeCap: 20)
        let covered = try subject.selectEndpoints(candidates: candidates, requestedAmount: price)
        XCTAssertEqual(covered.payable, [0])
        XCTAssertEqual(covered.undecided, [])

        usdt.spendable = 1_500_019
        let short = try subject.selectEndpoints(candidates: candidates, requestedAmount: price)
        XCTAssertEqual(short.payable, [])
        XCTAssertEqual(short.undecided, [UndecidedEndpoint(id: 0, error: .NotSubmitted(reason: "balance too low"))])

        usdt.spendable = 1_500_020
        rails.plan = PaykitPaymentPlan(rail: .onchain, amountSats: 1500)
        XCTAssertEqual(try offered(candidates, price), [1])
        rails.plan = nil
        XCTAssertEqual(
            try subject.selectEndpoints(candidates: [candidates[0]], requestedAmount: price).undecided, [], "Nobody approved an amount in USDT"
        )
    }

    func testUsdtTakesNoPaymentOfZeroWhateverAssetItIsIn() throws {
        let usdt = FakeUsdt()
        usdt.spendable = 5_000_000
        let subject = PaykitWalletPaymentMethod(rails: rails, usdt: usdt, journal: journal, now: { 1000 })
        let endpoint = EndpointCandidate(id: 1, identifier: PaykitUsdt.identifier, payload: usdtAddress)
        for (plan, preview) in [(nil, PaykitPreview()), (PaykitPaymentPlan.usdt(units: 1, feeCap: 20), nil)] {
            rails.plan = plan
            rails.previewed = preview
            for (asset, value) in [(PaykitUsdt.asset, "0"), ("usd", "0"), ("eur", "0.00")] {
                let selected = try subject.selectEndpoints(candidates: [endpoint], requestedAmount: Amount(asset: asset, value: value))
                XCTAssertEqual(selected.payable, [], "\(value) \(asset)")
                XCTAssertEqual(selected.undecided, [], "\(value) \(asset)")
            }
            for (asset, value) in [(PaykitUsdt.asset, "0.000001"), ("usd", "0.01")] {
                let selected = try subject.selectEndpoints(candidates: [endpoint], requestedAmount: Amount(asset: asset, value: value))
                XCTAssertEqual(selected.payable, [1], "\(value) \(asset)")
            }
        }
    }

    func testABitcoinRequestOfZeroIsOfferedNoEndpoint() throws {
        let candidates = [
            candidate(0, p2wpkh), candidate(1, PaykitBitcoin.lightningBolt11), candidate(2, PaykitBitcoin.lightningLnurl),
        ]
        for (plan, preview) in [(nil, PaykitPreview()), (PaykitPaymentPlan(rail: .lightning, amountSats: 0), nil)] {
            rails.plan = plan
            rails.previewed = preview
            for amount in [PaykitBitcoin.amount(sats: 0), Amount(asset: PaykitBitcoin.asset, value: "0.000"), Amount(asset: "usd", value: "0.00")] {
                let selected = try method().selectEndpoints(candidates: candidates, requestedAmount: amount)
                XCTAssertEqual(selected.payable, [], "\(amount.value) \(amount.asset)")
                XCTAssertEqual(selected.undecided, [], "\(amount.value) \(amount.asset)")
            }
        }
    }

    func testAUsdtPaymentKeepsWhatItPaysForOnlyWhereThePlanIsItsOwn() async throws {
        let subject = PaykitWalletPaymentMethod(rails: rails, usdt: FakeUsdt(), journal: journal, now: { 1000 })
        var plan = PaykitPaymentPlan.usdt(units: 1_000_000, feeCap: 20)
        plan.paysFor = "request"
        rails.plan = plan

        for (attemptId, units, outcome) in [("own", 1_000_000, MethodOutcome.pending), ("another", 2_000_000, .failed)] {
            let paid = try await subject.pay(payment: MethodPayment(
                endpoint: PaykitUsdt.identifier, payload: usdtAddress, amount: PaykitUsdt.amount(units: UInt64(units)), attemptId: attemptId,
                paymentReference: nil
            ))
            XCTAssertEqual(paid, outcome, attemptId)
        }

        XCTAssertEqual(try journal.attempt("own")?.paysFor, "request")
        XCTAssertNil(try XCTUnwrap(journal.attempt("another")).paysFor)
    }

    func testARunningPreviewPaysNothing() async throws {
        rails.plan = nil
        rails.previewed = PaykitPreview()
        rails.balances = (1_000_000, 1_000_000)
        rails.setHash(preimageHash, for: "lnbcrt1")
        rails.onchainResult = .success(txid)
        let usdt = FakeUsdt()
        let subject = PaykitWalletPaymentMethod(rails: rails, usdt: usdt, journal: journal, now: { 1000 })

        for payment in [
            payment(PaykitBitcoin.lightningBolt11, payload: "lnbcrt1", attemptId: "bolt11"),
            payment(p2wpkh, payload: address, attemptId: "onchain"),
            MethodPayment(
                endpoint: PaykitUsdt.identifier, payload: usdtAddress, amount: PaykitUsdt.amount(units: 1_000_000), attemptId: "usdt",
                paymentReference: nil
            ),
        ] {
            let outcome = try await subject.pay(payment: payment)
            XCTAssertEqual(outcome, .failed, payment.attemptId)
        }

        XCTAssertTrue(rails.lightningSends.isEmpty)
        XCTAssertTrue(rails.onchainSends.isEmpty)
        XCTAssertTrue(usdt.sent.isEmpty)
    }

    func testAPreviewOffersAnOnchainEndpointOnlyWithAnAddressOfItsKindAndNetwork() throws {
        rails.previewed = PaykitPreview()
        let endpoint = "btc-regtest-p2wpkh"
        let candidates = [
            EndpointCandidate(id: 1, identifier: endpoint, payload: "bcrt1qqqqsyqcyq5rqwzqfpg9scrgwpugpzysnzs23v9ccrydpk8qarc0scjhmyt"),
            EndpointCandidate(id: 2, identifier: endpoint, payload: "bcrt1q6rhpng9evdsfnn833a4f4vej0asu6dk5srld6x"),
            EndpointCandidate(id: 3, identifier: endpoint, payload: "tb1q6rhpng9evdsfnn833a4f4vej0asu6dk5j2xqd0"),
        ]

        let selection = try method().selectEndpoints(candidates: candidates, requestedAmount: PaykitBitcoin.amount(sats: 1500))

        XCTAssertEqual(selection.payable, [2], "None is offered only to fail after the review")
    }

    func testSelectionLeavesOutUnknownEndpointsAndAmountsItCantRead() throws {
        rails.balances = (1_000_000, 1_000_000)
        let wrongNetwork = try method().selectEndpoints(
            candidates: [candidate(1, "btc-bitcoin-p2wpkh"), candidate(2, "btc-lightning-bolt12")],
            requestedAmount: PaykitBitcoin.amount(sats: 1000)
        )
        XCTAssertEqual(wrongNetwork.payable, [])
        XCTAssertEqual(wrongNetwork.undecided, [])

        for amount in [Amount(asset: PaykitBitcoin.asset, value: "1e-5"), PaykitUsdt.amount(units: 1_000_000)] {
            let selected = try method().selectEndpoints(candidates: [candidate(1, PaykitBitcoin.lightningBolt11)], requestedAmount: amount)
            XCTAssertEqual(selected.payable, [])
            XCTAssertEqual(selected.undecided, [])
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

    // MARK: What the user picked

    private let coins = [OutPoint(txid: String(repeating: "cd", count: 32), vout: 1), OutPoint(txid: String(repeating: "ef", count: 32), vout: 0)]

    private func savingsPlan(_ change: (inout PaykitPaymentPlan) -> Void) -> PaykitPaymentPlan {
        var plan = PaykitPaymentPlan(rail: .onchain, amountSats: 1500, satsPerVbyte: 7, savingsFeeCapSats: 300)
        change(&plan)
        return plan
    }

    func testThePickedCoinsTagsAndWholeBalanceReachTheSendAndAreSavedWithTheAttempt() async throws {
        rails.onchainResult = .success(txid)
        rails.plan = savingsPlan {
            $0.coins = coins
            $0.sendMax = true
            $0.tags = ["Rent"]
        }

        _ = try await method().pay(payment: payment(p2wpkh, payload: address))

        let inputs = coins.map { OnchainSendInput(txid: $0.txid, vout: $0.vout) }
        let send = try XCTUnwrap(rails.onchainSends.first)
        XCTAssertEqual(send.savings, PaykitSavingsChoice(coins: inputs, sendMax: true))
        XCTAssertEqual(send.tags, ["Rent"])
        XCTAssertEqual(send.journaled?.coins, inputs, "Saved before the send")
        XCTAssertEqual(send.journaled?.sendMax, true)
        XCTAssertEqual(send.journaled?.tags, ["Rent"])
    }

    func testEverythingInSavingsIsNeverSentForARequest() async throws {
        rails.plan = savingsPlan {
            $0.sendMax = true
            $0.paysFor = "request-1"
        }

        do {
            _ = try await method().pay(payment: payment(p2wpkh, payload: address))
            XCTFail("A request's amount is fixed")
        } catch {
            XCTAssertEqual(error as? MethodError, .NotSubmitted(reason: "a request's amount is fixed"))
        }
        XCTAssertTrue(rails.onchainSends.isEmpty)
        XCTAssertTrue(store.saved.isEmpty)
    }

    func testWhatOnlySavingsCanHonorIsNeverPaidFromSpending() async throws {
        rails.setHash(preimageHash, for: "lnbcrt1")
        let signed = PaykitSignedTransaction.paying([(address, 1500)])
        let choices: [(String, (inout PaykitPaymentPlan) -> Void)] = [
            ("coins", { [coins] in $0.coins = coins }), ("sendMax", { $0.sendMax = true }), ("signed", { $0.signedTransaction = signed }),
        ]
        for (name, choose) in choices {
            var plan = PaykitPaymentPlan.spending(sats: 1500, onchainFeeCapSats: 300)
            choose(&plan)
            rails.plan = plan
            for (endpoint, payload) in [(PaykitBitcoin.lightningBolt11, "lnbcrt1"), (p2wpkh, address)] {
                do {
                    _ = try await method().pay(payment: payment(endpoint, payload: payload, attemptId: "\(name)-\(endpoint)"))
                    XCTFail("\(name) was paid to \(endpoint)")
                } catch {
                    XCTAssertEqual(error as? MethodError, .NotSubmitted(reason: "not a savings payment"), name)
                }
            }
        }
        XCTAssertTrue(rails.lightningSends.isEmpty)
        XCTAssertTrue(rails.onchainSends.isEmpty)
        XCTAssertTrue(rails.signedSends.isEmpty)
    }

    func testAnAddressPaidForARequestOrPeriodIsNeverPaidForAnother() async throws {
        let ends: [(String, Result<String, Error>)] = [("paid", .success(txid)), ("in doubt", .failure(PaykitRailInDoubt()))]
        for (name, result) in ends {
            setUpJournal()
            rails.onchainResult = result
            rails.plan = savingsPlan { $0.paysFor = "request-1/period-1" }
            _ = try? await method().pay(payment: payment(p2wpkh, payload: address))
            XCTAssertEqual(rails.onchainSends.count, 1)

            for paysFor in ["request-1/period-2", "request-2"] {
                rails.plan = savingsPlan { $0.paysFor = paysFor }
                let outcome = try await method().pay(payment: payment(p2wpkh, payload: address, attemptId: paysFor))
                XCTAssertEqual(outcome, .failed, "\(name), then \(paysFor): its payee could not credit it")
                XCTAssertEqual(try journal.attempt(paysFor)?.failureReason, PaykitPaymentRefusal.addressAlreadyPaid.rawValue)
            }
            XCTAssertEqual(rails.onchainSends.count, 1, name)
        }
    }

    func testAnAddressTheHistoryShowsPaidIsNotPaidForARequest() async throws {
        // As after a restore, when the journal knows nothing of the earlier payment.
        rails.paidAddresses = .success([address])
        rails.onchainResult = .success(txid)
        rails.plan = savingsPlan { $0.paysFor = "request-1" }
        let paidBefore = try await method().pay(payment: payment(p2wpkh, payload: address))
        XCTAssertEqual(paidBefore, .failed)
        XCTAssertEqual(try journal.attempt("attempt-1")?.refusal, .addressAlreadyPaid)

        rails.paidAddresses = .failure(PaykitRailUnavailable())
        let unreadable = try await method().pay(payment: payment(p2wpkh, payload: address, attemptId: "attempt-2"))
        XCTAssertEqual(unreadable, .failed, "Nobody can tell whether it was paid")
        XCTAssertTrue(rails.onchainSends.isEmpty)

        rails.paidAddresses = .success([address])
        rails.plan = savingsPlan { _ in }
        let contact = try await method().pay(payment: payment(p2wpkh, payload: address, attemptId: "attempt-3"))
        XCTAssertNotEqual(contact, .failed, "A contact is paid at one address as often as the user wants")
        XCTAssertEqual(rails.onchainSends.count, 1)
    }

    func testARequestIsTriedAgainAtItsAddressAfterAnAttemptThatSentNothing() async throws {
        rails.plan = savingsPlan { $0.paysFor = "request-1" }
        rails.onchainResult = .failure(PaykitRailError.notSent("no route"))
        let first = try await method().pay(payment: payment(p2wpkh, payload: address))
        XCTAssertEqual(first, .failed)

        rails.onchainResult = .success(txid)
        let second = try await method().pay(payment: payment(p2wpkh, payload: address, attemptId: "attempt-2"))

        XCTAssertNotEqual(second, .failed)
        XCTAssertEqual(rails.onchainSends.count, 2)
    }

    func testAContactIsPaidAgainAtOneAddressWithoutARequest() async throws {
        rails.onchainResult = .success(txid)
        rails.plan = savingsPlan { _ in }

        for attemptId in ["attempt-1", "attempt-2"] {
            let outcome = try await method().pay(payment: payment(p2wpkh, payload: address, attemptId: attemptId))
            XCTAssertNotEqual(outcome, .failed)
        }

        XCTAssertEqual(rails.onchainSends.count, 2)
    }

    func testNoCoinsPickedSendsNothing() async throws {
        rails.plan = savingsPlan { $0.coins = [] }

        let outcome = try await method().pay(payment: payment(p2wpkh, payload: address))

        XCTAssertEqual(outcome, .failed)
        XCTAssertTrue(rails.onchainSends.isEmpty)
    }

    func testASignedTransactionIsOfferedAndBroadcastOnlyForTheAddressAndAmountItPays() async throws {
        let signed = PaykitSignedTransaction.paying([(address, UInt64(1500)), ("bcrt1qg7ns03apr9xn4w7r29l8dczgqrwmg27w8sq9fn", UInt64(700))])
        let anotherId = PaykitSignedTransaction(txid: txid, bytes: signed.bytes, feeSats: signed.feeSats, walletId: signed.walletId)
        let refused: [(String, PaykitSignedTransaction, UInt64)] = [
            ("too little", .paying([(address, UInt64(1499))]), 1500), ("too much", .paying([(address, UInt64(1501))]), 1500),
            ("split over the amount", .paying([(address, UInt64(1500)), (address, UInt64(1))]), 1500),
            ("another address", .paying([("bcrt1qg7ns03apr9xn4w7r29l8dczgqrwmg27w8sq9fn", UInt64(1500))]), 1500),
            ("another ID", anotherId, 1500), (
                "no transaction",
                PaykitSignedTransaction(txid: txid, bytes: "00", feeSats: 1, walletId: "trezor:1"),
                1500
            ),
        ]
        rails.balances = (0, 0)

        for (name, transaction, sats) in refused {
            rails.plan = PaykitPaymentPlan(rail: .onchain, amountSats: sats, signedTransaction: transaction)
            let selected = try method().selectEndpoints(candidates: [candidate(1, p2wpkh)], requestedAmount: PaykitBitcoin.amount(sats: sats))
            XCTAssertEqual(selected.payable, [], name)
            let outcome = try await method().pay(payment: payment(p2wpkh, payload: address, attemptId: name))
            XCTAssertEqual(outcome, .failed, name)
        }
        XCTAssertTrue(rails.signedSends.isEmpty)

        rails.plan = PaykitPaymentPlan(rail: .onchain, amountSats: 1500, signedTransaction: signed)
        let selected = try method().selectEndpoints(candidates: [candidate(1, p2wpkh)], requestedAmount: PaykitBitcoin.amount(sats: 1500))
        XCTAssertEqual(selected.payable, [1], "The hardware wallet's coins pay, whatever this wallet holds")
        let outcome = try await method().pay(payment: payment(p2wpkh, payload: address))
        XCTAssertNotEqual(outcome, .failed)
        XCTAssertEqual(rails.signedSends, [signed])
        XCTAssertTrue(rails.onchainSends.isEmpty, "It is only broadcast, never paid from savings too")
        XCTAssertEqual(store.saved.last?.txid, signed.txid)
        XCTAssertEqual(store.saved.last?.signedTransaction, signed)
    }

    // MARK: Lightning

    @available(iOS 18, *)
    func testAClosingWalletEndsALightningPaymentsWaitAsPending() {
        rails.setHash(preimageHash, for: "lnbcrt1")
        rails.lightningPaymentStatus = PaykitRailPayment(status: .pending, preimage: nil, timestampMs: nil)
        PaykitPaymentWaits.setClosing(true)
        defer { PaykitPaymentWaits.setClosing(false) }

        let outcome = outcomeWithoutAPause(of: payment(PaykitBitcoin.lightningBolt11, payload: "lnbcrt1"))

        XCTAssertEqual(outcome, .pending, "In doubt, never failed: the outcome is read once the wallet opens again")
        XCTAssertEqual(rails.lightningSends.count, 1)
        XCTAssertEqual(rails.nodeLookups, 0, "The close isn't held for the wait, which begins with a look")
    }

    func testLightningPaymentIsJournaledBeforeItIsSubmitted() async throws {
        rails.setHash(preimageHash, for: "lnbcrt1")
        rails.lightningPaymentStatus = lightningPaid()

        let outcome = try await method().pay(payment: payment(PaykitBitcoin.lightningBolt11, payload: "lnbcrt1"))

        XCTAssertEqual(outcome, .paid(proofJson: PaykitBitcoin.Proof.lightning(preimage: preimage).json, paidAtMs: 42))
        let send = try XCTUnwrap(rails.lightningSends.first)
        XCTAssertEqual(rails.lightningSends.count, 1)
        XCTAssertEqual(send.amountMsats, 1_500_000)
        XCTAssertEqual(send.attemptId, "attempt-1")
        XCTAssertEqual(send.journaled?.state, .submitting)
        XCTAssertEqual(send.journaled?.paymentHash, preimageHash)
        XCTAssertEqual(send.journaled?.bolt11, "lnbcrt1")
        let saved = try XCTUnwrap(store.saved.first)
        XCTAssertEqual(saved.state, .paid)
        XCTAssertEqual(saved.preimage, preimage)
        XCTAssertEqual(saved.paidAtMs, 42)
    }

    func testARepeatedAttemptIdNeverPaysTwice() async throws {
        rails.setHash(preimageHash, for: "lnbcrt1")
        rails.lightningPaymentStatus = lightningPaid()
        let first = try await method().pay(payment: payment(PaykitBitcoin.lightningBolt11, payload: "lnbcrt1"))
        let second = try await method().pay(payment: payment(PaykitBitcoin.lightningBolt11, payload: "lnbcrt1"))
        XCTAssertEqual(second, first)
        XCTAssertEqual(rails.lightningSends.count, 1)

        rails.plan = PaykitPaymentPlan(rail: .onchain, amountSats: 1500, satsPerVbyte: 3, savingsFeeCapSats: 500)
        rails.onchainResult = .success(txid)
        _ = try await method().pay(payment: payment(p2wpkh, payload: address, attemptId: "attempt-2"))
        let again = try await method().pay(payment: payment(p2wpkh, payload: address, attemptId: "attempt-2"))
        XCTAssertEqual(again, .paid(proofJson: onchainProof(txid: txid), paidAtMs: nil))
        XCTAssertEqual(rails.onchainSends.count, 1)
    }

    func testARepeatOfAnOpenAttemptAnswersPendingWithoutSending() async throws {
        store = PaykitMemoryJournalStore([PaykitMethodAttempt(
            attemptId: "attempt-1", endpoint: PaykitBitcoin.lightningBolt11, payload: "lnbcrt1", amountValue: "0.000015",
            rail: .lightning, createdAtMs: 1, paymentHash: preimageHash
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

    func testAnLnurlIsPaidByTheInvoiceOfItsPlan() async throws {
        rails.plan = PaykitPaymentPlan(rail: .lightning, amountSats: 1500, lnurlInvoice: "lnbcrt-from-lnurl")
        rails.setHash(preimageHash, for: "lnbcrt-from-lnurl")
        rails.lightningPaymentStatus = lightningPaid()

        let outcome = try await method().pay(payment: payment(PaykitBitcoin.lightningLnurl, payload: "lnurl1xyz"))

        XCTAssertEqual(outcome, .paid(proofJson: PaykitBitcoin.Proof.lightning(preimage: preimage).json, paidAtMs: 42))
        XCTAssertEqual(rails.lightningSends.map(\.bolt11), ["lnbcrt-from-lnurl"])
        XCTAssertEqual(store.saved.first?.bolt11, "lnbcrt-from-lnurl")
    }

    func testAPaymentWhoseQuoteWasCancelledFailsTheAttemptWithAMethodError() async throws {
        // A wallet wipe stops a quote with CancellationError while the paying task itself runs on.
        let usdt = FakeUsdt()
        usdt.quoteError = CancellationError()
        rails.plan = .usdt(units: 1_000_000, feeCap: 20)
        let paykit = PaykitWalletPaymentMethod(rails: rails, usdt: usdt, journal: journal, now: { 1000 })
        do {
            _ = try await paykit.pay(payment: MethodPayment(
                endpoint: PaykitUsdt.identifier, payload: "0x5aaeb6053f3e94c9b9a09f33669435e7ef1beaed",
                amount: PaykitUsdt.amount(units: 1_000_000), attemptId: "attempt-2", paymentReference: nil
            ))
            XCTFail("A cancelled payment must not read as an outcome")
        } catch {
            XCTAssertEqual(error as? MethodError, .NotSubmitted(reason: "cancelled"))
        }
        XCTAssertTrue(usdt.sent.isEmpty)
        XCTAssertEqual(try journal.attempt("attempt-2")?.state, .failed)
    }

    func testAnEndpointThatCantTakeThePaymentIsRefusedBeforeItIsChosen() throws {
        let lnurl = PaykitBitcoin.lightningLnurl
        let bolt11 = PaykitBitcoin.lightningBolt11
        rails.invoiceRefusals = ["old": .invoiceExpired, "other-chain": .invoiceInvalid]
        func transfer(_ endpoint: String, _ payload: String) -> MethodError? {
            do {
                _ = try method().transfer(endpoint: endpoint, payload: payload, amount: PaykitBitcoin.amount(sats: 1500))
                return nil
            } catch {
                return error as? MethodError
            }
        }

        XCTAssertEqual(transfer(bolt11, "old"), .NotSubmitted(reason: "invoice expired"))
        XCTAssertEqual(transfer(bolt11, "other-chain"), .NotSubmitted(reason: "invalid invoice"))
        XCTAssertNil(transfer(bolt11, "good"))
        XCTAssertNil(transfer(lnurl, "lnurl1xyz"), "Its limits are checked as its invoice is asked for")

        rails.plan = nil
        rails.previewed = PaykitPreview()
        let offered = try method().selectEndpoints(
            candidates: [
                EndpointCandidate(id: 0, identifier: bolt11, payload: "old"), candidate(1, p2wpkh),
                EndpointCandidate(id: 2, identifier: lnurl, payload: "lnurl1xyz"),
            ],
            requestedAmount: PaykitBitcoin.amount(sats: 1500)
        )
        XCTAssertEqual(offered.payable, [1, 2], "The review shows the next endpoint instead")
    }

    /// The contact can still list it, as while its phone is off.
    func testAnInvoiceAnotherPaymentPaidIsNotOffered() throws {
        for (paidFor, paysFor) in [("other", "this"), (nil, "this"), ("other", nil), (nil, nil)] as [(String?, String?)] {
            let invoice = EndpointCandidate(id: 0, identifier: PaykitBitcoin.lightningBolt11, payload: "lnbcrt1")

            XCTAssertEqual(try offered([invoice, candidate(1, p2wpkh)], paysFor: paysFor, after: .paid, of: paidFor), [1])
            XCTAssertEqual(try offered([invoice], paysFor: paysFor, after: .paid, of: paidFor), [], "Then the contact can't be paid now")
        }
    }

    func testAnInvoiceAnotherPaymentMayStillPayIsNotOfferedForAPaymentWithoutARequest() throws {
        let invoice = EndpointCandidate(id: 0, identifier: PaykitBitcoin.lightningBolt11, payload: "lnbcrt1")
        for paidFor in ["other", nil] {
            XCTAssertEqual(try offered([invoice, candidate(1, p2wpkh)], paysFor: nil, after: .submitting, of: paidFor), [1])
            XCTAssertEqual(try offered([invoice], paysFor: nil, after: .submitting, of: paidFor), [])
            XCTAssertEqual(try offered([invoice, candidate(1, p2wpkh)], paysFor: nil, after: .submitting, of: paidFor, hash: "hash-2"), [0, 1])
            XCTAssertEqual(try offered([invoice, candidate(1, p2wpkh)], paysFor: nil, after: .failed, of: paidFor), [0, 1])
        }
    }

    func testAnInvoiceIsOfferedUnlessAnotherPaymentPaidIt() throws {
        let candidates = [EndpointCandidate(id: 0, identifier: PaykitBitcoin.lightningBolt11, payload: "lnbcrt1"), candidate(1, p2wpkh)]

        XCTAssertEqual(try offered(candidates, paysFor: "this", after: .paid, of: "this"), [0, 1], "Its payment says it is paid")
        for state in [PaykitMethodAttempt.State.submitting, .failed] {
            XCTAssertEqual(try offered(candidates, paysFor: "this", after: state, of: "other"), [0, 1])
        }
        XCTAssertEqual(try offered(candidates, paysFor: "this", after: .paid, of: "other", hash: "hash-2"), [0, 1])
    }

    /// What the review of a payment for `paysFor` offers once an attempt for `other` at an invoice ended as `state`.
    private func offered(
        _ candidates: [EndpointCandidate], paysFor: String?, after state: PaykitMethodAttempt.State, of other: String?, hash: String? = nil
    ) throws -> [UInt32] {
        store = PaykitMemoryJournalStore([PaykitMethodAttempt(
            attemptId: "attempt-1", endpoint: PaykitBitcoin.lightningBolt11, payload: "lnbcrt1", amountValue: "0.000015",
            rail: .lightning, createdAtMs: 1, state: state, paysFor: other, paymentHash: (hash ?? preimageHash).uppercased()
        )])
        journal = PaykitMethodJournal(store: store)
        rails = FakeRails(journal: journal)
        rails.setHash(preimageHash, for: "lnbcrt1")
        rails.balances = (1500, 1500)
        rails.previewed = PaykitPreview(paysFor: paysFor)
        return try method().selectEndpoints(candidates: candidates, requestedAmount: PaykitBitcoin.amount(sats: 1500)).payable
    }

    func testBeforeTheAmountIsEnteredNoEndpointIsLeftOutForTheAmountsItTakes() throws {
        let bolt11 = PaykitBitcoin.lightningBolt11
        rails.balances = (1500, 1500)
        rails.plan = nil
        rails.invoiceMsats = ["own-amount": 1_500_000]
        rails.invoiceRefusals = ["old": .invoiceExpired]
        let candidates = [
            EndpointCandidate(id: 0, identifier: bolt11, payload: "own-amount"), EndpointCandidate(id: 1, identifier: bolt11, payload: "old"),
            candidate(2, p2wpkh),
        ]
        let sat = PaykitBitcoin.amount(sats: 1)

        rails.previewed = PaykitPreview(judgesAmount: false)
        XCTAssertEqual(try method().selectEndpoints(candidates: candidates, requestedAmount: sat).payable, [0, 2])
        XCTAssertNoThrow(try method().transfer(endpoint: bolt11, payload: "own-amount", amount: sat))
        XCTAssertThrowsError(try method().transfer(endpoint: bolt11, payload: "old", amount: sat))

        rails.previewed = PaykitPreview()
        XCTAssertEqual(try method().selectEndpoints(candidates: candidates, requestedAmount: sat).payable, [2], "The entered amount counts")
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

    func testAPaymentSendsNothingOnceAnotherOneTookItsPlan() async throws {
        let usdt = FakeUsdt()
        let subject = PaykitWalletPaymentMethod(rails: rails, usdt: usdt, journal: journal, now: { 1000 })
        rails.setHash(preimageHash, for: "lnbcrt1")
        rails.isPlanTaken = true
        let cases: [(PaykitPaymentPlan, MethodPayment)] = [
            (PaykitPaymentPlan(rail: .lightning, amountSats: 1500), payment(PaykitBitcoin.lightningBolt11, payload: "lnbcrt1", attemptId: "a1")),
            (
                PaykitPaymentPlan(rail: .onchain, amountSats: 1500, satsPerVbyte: 2, savingsFeeCapSats: 300),
                payment(p2wpkh, payload: address, attemptId: "a2")
            ),
            (.usdt(units: 1_000_000, feeCap: 20), MethodPayment(
                endpoint: PaykitUsdt.identifier, payload: usdtAddress, amount: PaykitUsdt.amount(units: 1_000_000), attemptId: "a3",
                paymentReference: nil
            )),
        ]

        for (plan, payment) in cases {
            rails.plan = plan
            let outcome = try await subject.pay(payment: payment)
            XCTAssertEqual(outcome, .failed, payment.endpoint)
        }

        XCTAssertEqual([rails.lightningSends.count, rails.onchainSends.count, usdt.sent.count], [0, 0, 0])
    }

    func testTheJournalNamesWhoPaysAndWhoIsPaidFromEveryBalance() async throws {
        let subject = PaykitWalletPaymentMethod(rails: rails, usdt: FakeUsdt(), journal: journal, now: { 1000 })
        rails.setHash(preimageHash, for: "lnbcrt1")
        // Another payment took each plan, so nothing goes out.
        rails.isPlanTaken = true
        let usdt = MethodPayment(
            endpoint: PaykitUsdt.identifier, payload: usdtAddress, amount: PaykitUsdt.amount(units: 1_000_000), attemptId: "a3",
            paymentReference: nil
        )
        let cases: [(PaykitPaymentPlan, MethodPayment)] = [
            (PaykitPaymentPlan(rail: .lightning, amountSats: 1500), payment(PaykitBitcoin.lightningBolt11, payload: "lnbcrt1", attemptId: "a1")),
            (
                PaykitPaymentPlan(rail: .onchain, amountSats: 1500, satsPerVbyte: 2, savingsFeeCapSats: 300),
                payment(p2wpkh, payload: address, attemptId: "a2")
            ),
            (.usdt(units: 1_000_000, feeCap: 20), usdt),
        ]

        for (plan, payment) in cases {
            rails.plan = plan
            _ = try await subject.pay(payment: payment)
        }

        XCTAssertEqual(store.saved.map(\.payee), Array(repeating: PaykitTestIdentity.payee, count: 3))
        XCTAssertEqual(store.saved.map(\.payer), Array(repeating: PaykitTestIdentity.payer, count: 3))
    }

    func testTheReviewedRequestsPaymentAtAnotherAmountSendsNothing() async throws {
        rails.setHash(preimageHash, for: "lnbcrt1")
        rails.plan = PaykitPaymentPlan(rail: .lightning, amountSats: 1500, reviewedReference: "Lunch", paysFor: "request-1")
        let changed = MethodPayment(
            endpoint: PaykitBitcoin.lightningBolt11, payload: "lnbcrt1", amount: PaykitBitcoin.amount(sats: 2000),
            attemptId: "attempt-1", paymentReference: "Lunch"
        )

        do {
            _ = try await method().pay(payment: changed)
            XCTFail("A payment of changed terms is never sent unseen")
        } catch let MethodError.NotSubmitted(reason) {
            XCTAssertEqual(reason, "amount differs from the review")
        }
        XCTAssertTrue(rails.lightningSends.isEmpty)
        XCTAssertNil(try journal.attempt("attempt-1"))
    }

    func testAReviewedRequestWithoutAReferenceStillSendsNothingAtAnotherAmount() async throws {
        rails.setHash(preimageHash, for: "lnbcrt1")
        rails.plan = PaykitPaymentPlan(rail: .lightning, amountSats: 1500, paysFor: "request-1")
        let changed = MethodPayment(
            endpoint: PaykitBitcoin.lightningBolt11, payload: "lnbcrt1", amount: PaykitBitcoin.amount(sats: 2000),
            attemptId: "attempt-1", paymentReference: nil
        )

        do {
            _ = try await method().pay(payment: changed)
            XCTFail("Changed terms of a request with no reference are never sent unseen")
        } catch let MethodError.NotSubmitted(reason) {
            XCTAssertEqual(reason, "amount differs from the review")
        }
        XCTAssertTrue(rails.lightningSends.isEmpty)
    }

    func testThePaymentsAllowanceIsSavedWithItsAttempt() async throws {
        rails.setHash(preimageHash, for: "lnbcrt1")
        rails.plan = allowancePlan(payload: "lnbcrt1")

        _ = try await method().pay(payment: payment(PaykitBitcoin.lightningBolt11, payload: "lnbcrt1"))

        XCTAssertEqual(try journal.attempt("attempt-1")?.allowance, "a1")
    }

    func testDetailsChangedSinceTheyWereLookedUpGetNothingUnderAnAllowance() async throws {
        rails.setHash(preimageHash, for: "lnbcrt2")
        let plans = [allowancePlan(payload: "lnbcrt1"), PaykitPaymentPlan(rail: .lightning, amountSats: 1500, allowance: "a1")]
        for plan in plans {
            rails.plan = plan
            do {
                _ = try await method().pay(payment: payment(PaykitBitcoin.lightningBolt11, payload: "lnbcrt2"))
                XCTFail("Nobody saw where this one goes")
            } catch let MethodError.NotSubmitted(reason) {
                XCTAssertEqual(reason, "the payee's details changed")
            }
        }
        XCTAssertTrue(rails.lightningSends.isEmpty)
        XCTAssertNil(try journal.attempt("attempt-1"))
    }

    private func allowancePlan(payload: String) -> PaykitPaymentPlan {
        let destination = PaykitDestination(
            appId: Data([1]), endpoint: PaykitBitcoin.lightningBolt11, payload: payload, payloadHash: Data([2]),
            amount: PaykitBitcoin.amount(sats: 1500)
        )
        return PaykitPaymentPlan(rail: .lightning, amountSats: 1500, destination: destination, allowance: "a1")
    }

    func testAnotherRequestsPaymentWhileAPlanIsHeldIsNotMade() async throws {
        rails.setHash("hash-2", for: "lnbcrt2")
        rails.plan = PaykitPaymentPlan(rail: .lightning, amountSats: 1500, reviewedReference: "Lunch", paysFor: "request-1")
        let another = MethodPayment(
            endpoint: PaykitBitcoin.lightningBolt11, payload: "lnbcrt2", amount: PaykitBitcoin.amount(sats: 2000),
            attemptId: "attempt-2", paymentReference: "Gym"
        )

        let outcome = try await method().pay(payment: another)

        XCTAssertEqual(outcome, .failed, "The plan held is another payment's")
        XCTAssertTrue(rails.lightningSends.isEmpty)
        XCTAssertEqual(rails.begun, [], "It isn't the one the user approved")
    }

    func testNothingIsPaidWithoutAPlan() async throws {
        rails.plan = nil
        rails.balances = (1_000_000, 1_000_000)
        rails.setHash(preimageHash, for: "lnbcrt1")
        rails.onchainResult = .success(txid)
        let usdt = FakeUsdt()
        let subject = PaykitWalletPaymentMethod(rails: rails, usdt: usdt, journal: journal, now: { 1000 })
        let payments = [
            payment(PaykitBitcoin.lightningBolt11, payload: "lnbcrt1", attemptId: "bolt11"),
            payment(PaykitBitcoin.lightningLnurl, payload: "lnurl1xyz", attemptId: "lnurl"),
            payment(p2wpkh, payload: address, attemptId: "onchain"),
            MethodPayment(
                endpoint: PaykitUsdt.identifier, payload: "0x5aaeb6053f3e94c9b9a09f33669435e7ef1beaed",
                amount: PaykitUsdt.amount(units: 1_000_000), attemptId: "usdt", paymentReference: nil
            ),
        ]

        for payment in payments {
            let outcome = try await subject.pay(payment: payment)
            XCTAssertEqual(outcome, .failed, payment.attemptId)
            XCTAssertEqual(try journal.attempt(payment.attemptId)?.failureReason, "needs the user", payment.attemptId)
        }

        XCTAssertTrue(rails.lightningSends.isEmpty)
        XCTAssertTrue(rails.onchainSends.isEmpty)
        XCTAssertTrue(usdt.sent.isEmpty)
    }

    func testThePaymentsTagsReachItsActivity() async throws {
        rails.setHash(preimageHash, for: "lnbcrt-from-lnurl")
        rails.lightningPaymentStatus = lightningPaid()
        rails.plan = PaykitPaymentPlan(rail: .lightning, amountSats: 1500, tags: ["Rent"], lnurlInvoice: "lnbcrt-from-lnurl")

        _ = try await method().pay(payment: payment(PaykitBitcoin.lightningLnurl, payload: "lnurl1xyz"))

        XCTAssertEqual(rails.lightningSends.map(\.tags), [["Rent"]])
    }

    func testTheLightningFeeLimitReachesTheSendAndIsSavedWithTheAttempt() async throws {
        rails.setHash(preimageHash, for: "lnbcrt1")
        rails.lightningSendError = PaykitRailError.notSent("no route")
        for (attemptId, limit) in [("limited", UInt64(15000)), ("unlimited", nil)] {
            rails.plan = PaykitPaymentPlan(rail: .lightning, amountSats: 1500, lightningFeeCapMsats: limit)
            _ = try await method().pay(payment: payment(PaykitBitcoin.lightningBolt11, payload: "lnbcrt1", attemptId: attemptId))
        }

        XCTAssertEqual(rails.lightningSends.map(\.maxFeeMsats), [15000, nil])
        XCTAssertEqual(rails.lightningSends.map { $0.journaled?.lightningFeeCapMsats }, [15000, nil])
    }

    func testTheAttemptThatPaysThePlanIsNamed() async throws {
        rails.setHash("hash-1", for: "lnbcrt1")
        rails.lightningSendError = PaykitRailError.notSent("no route")
        rails.plan = PaykitPaymentPlan(rail: .lightning, amountSats: 1500, reviewedReference: "Lunch", paysFor: "request-1")

        _ = try await method().pay(payment: MethodPayment(
            endpoint: PaykitBitcoin.lightningBolt11, payload: "lnbcrt1", amount: PaykitBitcoin.amount(sats: 1500),
            attemptId: "attempt-1", paymentReference: "Lunch"
        ))

        XCTAssertEqual(rails.begun, ["attempt-1"])
    }

    func testAPaidRequestsNoteIsFoundByTheInvoiceItSent() async throws {
        rails.setHash(preimageHash, for: "lnbcrt1")
        rails.lightningSendError = PaykitRailError.notSent("no route")
        let note = String(repeating: "é", count: 256)
        rails.plan = PaykitPaymentPlan(rail: .lightning, amountSats: 1500, note: note)
        _ = try await method().pay(payment: payment(PaykitBitcoin.lightningBolt11, payload: "lnbcrt1", attemptId: "attempt-1"))

        XCTAssertEqual(journal.note(forPaymentHash: preimageHash), note, "A note too long for the invoice still shows on the payment sent")
        XCTAssertNil(journal.note(forPaymentHash: "hash-2"))
        XCTAssertEqual(journal.note(forPaymentHash: preimageHash.uppercased()), note, "A hash matches in either case")
    }

    /// An invoice whose payment failed can be paid again for something else.
    func testAPaidRequestsNoteIsThatOfTheLatestAttemptToSendItsInvoice() async throws {
        rails.setHash(preimageHash, for: "lnbcrt1")
        rails.balances = (1_000_000, 0)
        func pay(_ note: String, attemptId: String) async throws -> MethodOutcome {
            rails.plan = PaykitPaymentPlan(rail: .lightning, amountSats: 1500, note: note)
            return try await method().pay(payment: payment(PaykitBitcoin.lightningBolt11, payload: "lnbcrt1", attemptId: attemptId))
        }
        rails.lightningSendError = PaykitRailError.notSent("no route")
        _ = try await pay("First", attemptId: "attempt-1")
        _ = try await pay("Second", attemptId: "attempt-2")
        XCTAssertEqual(journal.note(forPaymentHash: preimageHash), "Second", "Both failed")

        rails.lightningSendError = nil
        rails.lightningGate = { [rails = rails!, paid = lightningPaid()] in rails.lightningPaymentStatus = paid }
        let third = try await pay("Third", attemptId: "attempt-3")
        XCTAssertEqual(third, .paid(proofJson: PaykitBitcoin.Proof.lightning(preimage: preimage).json, paidAtMs: 42))
        XCTAssertEqual(journal.note(forPaymentHash: preimageHash), "Third")

        let fourth = try await pay("Fourth", attemptId: "attempt-4")
        XCTAssertEqual(fourth, .failed)
        XCTAssertEqual(journal.note(forPaymentHash: preimageHash), "Third", "The invoice was paid, so nothing was sent")
    }

    /// Runs a task on one queue, so the task has ended or waits for something once `untilItWaits` returns.
    @available(iOS 18, *)
    private final class OneQueue: TaskExecutor {
        private let queue = DispatchQueue(label: "PaykitWalletPaymentMethodTests")

        func enqueue(_ job: consuming ExecutorJob) {
            let job = UnownedJob(job)
            queue.async { [self] in job.runSynchronously(on: asUnownedTaskExecutor()) }
        }

        func untilItWaits() {
            queue.sync {}
        }
    }

    /// How a payment ended without a pause between two looks at it, nil for one that pauses. Nothing else in it waits here.
    @available(iOS 18, *)
    private func outcomeWithoutAPause(of payment: MethodPayment) -> MethodOutcome? {
        let queue = OneQueue()
        let outcome = OSAllocatedUnfairLock<MethodOutcome?>(initialState: nil)
        let pay = Task(executorPreference: queue) { [method = method()] in
            let ended = try await method.pay(payment: payment)
            outcome.withLock { $0 = ended }
        }
        defer { pay.cancel() }
        queue.untilItWaits()
        return outcome.withLock { $0 }
    }

    /// An invoice whose payment is open at the first `openLooks` looks, which come with news of `hash`, and ended as `end` at the
    /// one after.
    private func invoice(endingAs end: PaykitRailPayment, firstLookWithNewsOf hash: String?, openLooks: Int = 1) -> MethodPayment {
        rails.setHash(preimageHash, for: "lnbcrt1")
        rails.lightningPaymentStatus = PaykitRailPayment(status: .pending, preimage: nil, timestampMs: 42)
        rails.end(end, afterALookWithNewsOf: hash, openLooks: openLooks)
        return payment(PaykitBitcoin.lightningBolt11, payload: "lnbcrt1")
    }

    private var paidOutcome: MethodOutcome {
        .paid(proofJson: PaykitBitcoin.Proof.lightning(preimage: preimage).json, paidAtMs: 42)
    }

    @available(iOS 18, *)
    func testNewsOfTheEndEndsTheWaitAtOnce() {
        let outcome = outcomeWithoutAPause(of: invoice(endingAs: lightningPaid(), firstLookWithNewsOf: preimageHash, openLooks: 2))

        XCTAssertEqual(outcome, paidOutcome)
    }

    @available(iOS 18, *)
    func testNewsThatCameDuringTheSendIsNotLost() {
        rails.lightningGate = { [rails = rails!, hash = preimageHash] in rails.ends.send(hash) }

        let outcome = outcomeWithoutAPause(of: invoice(endingAs: lightningPaid(), firstLookWithNewsOf: nil))

        XCTAssertEqual(outcome, paidOutcome)
    }

    @available(iOS 18, *)
    func testNewsOfAFailedPaymentEndsTheWaitToo() {
        let failed = PaykitRailPayment(status: .failed, preimage: nil, timestampMs: 42)

        let outcome = outcomeWithoutAPause(of: invoice(endingAs: failed, firstLookWithNewsOf: preimageHash, openLooks: 2))

        XCTAssertEqual(outcome, .failed)
    }

    func testWithoutNewsOfThePaymentTheNextLookComesAfterTheSecond() async throws {
        for (number, hash) in [String?.none, String(repeating: "ab", count: 32)].enumerated() {
            setUpJournal()
            let start = ContinuousClock.now

            let outcome = try await method().pay(payment: invoice(endingAs: lightningPaid(), firstLookWithNewsOf: hash))

            XCTAssertEqual(outcome, paidOutcome, "\(number)")
            XCTAssertGreaterThanOrEqual(ContinuousClock.now - start, PaykitWalletPaymentMethod.lightningPoll, "\(number)")
        }
    }

    /// A pause that doesn't end by itself while a test runs.
    private static let day: Duration = .seconds(24 * 60 * 60)

    /// How a wait already pausing for a day ended once `interrupt` ran, nil when it didn't.
    @available(iOS 18, *)
    private func interruptedPause(
        _ interrupt: (PassthroughSubject<String, Never>, Task<Void, Error>) -> Void
    ) async -> Result<Void, Error>? {
        let ends = PassthroughSubject<String, Never>()
        let news = PaykitPaymentNewsWait(ends.eraseToAnyPublisher(), paymentHash: preimageHash)
        let queue = OneQueue()
        let isOver = OSAllocatedUnfairLock(initialState: false)
        let pause = Task(executorPreference: queue) {
            defer { isOver.withLock { $0 = true } }
            try await news.next(orAfter: Self.day)
        }
        // A pause that one of the two doesn't end is ended by the other.
        defer {
            pause.cancel()
            ends.send(preimageHash)
        }
        queue.untilItWaits()
        XCTAssertFalse(isOver.withLock { $0 }, "It pauses until something ends it")

        interrupt(ends, pause)
        return await withDeadline(.seconds(60)) { await pause.result }
    }

    func testNewsBeforeAPauseEndsIt() async {
        let ends = PassthroughSubject<String, Never>()
        let news = PaykitPaymentNewsWait(ends.eraseToAnyPublisher(), paymentHash: preimageHash)
        ends.send(preimageHash)

        let ended = await withDeadline(.seconds(60)) { await (try? news.next(orAfter: Self.day)) != nil }

        XCTAssertEqual(ended, true)
    }

    @available(iOS 18, *)
    func testNewsDuringAPauseEndsIt() async {
        let ended = await interruptedPause { ends, _ in ends.send(preimageHash) }

        XCTAssertNoThrow(try XCTUnwrap(ended).get())
    }

    @available(iOS 18, *)
    func testCancellingDuringAPauseEndsIt() async {
        let ended = await interruptedPause { _, pause in pause.cancel() }

        XCTAssertThrowsError(try XCTUnwrap(ended).get()) { XCTAssertTrue($0 is CancellationError, "\($0)") }
    }

    func testAPaymentTheRailReportsIsNews() throws {
        let service = Bitkit.LightningService.shared
        // What the app itself keeps about its sends over the rail, which the report here must leave as it is.
        let keys = [
            "channelFreeRailAttemptedPaymentHashes", "channelFreeRailAttemptedPaymentHashesExpiries",
            "channelFreeRailUncertainSendFailedAt",
        ]
        guardAppDefaults(keys[0], keys[1], keys[2])
        let attempts = service.railAttemptsStore
        service.railAttemptsStore = try makeIsolatedDefaults()
        defer { service.railAttemptsStore = attempts }
        let hash = String(repeating: "ab", count: 32)
        let heard = OSAllocatedUnfairLock(initialState: [String]())
        let listening = service.paymentEnds.sink { hash in heard.withLock { $0.append(hash) } }
        // Without the app's own callback while the report is made, so it doesn't reach the app.
        let earlier = service.storedEventCallback
        service.clearEventCallback()
        defer {
            listening.cancel()
            // Cleared again, so setting the callback back doesn't hand it the report that waits.
            service.clearEventCallback()
            if let earlier {
                service.setEventCallback(earlier)
            }
        }

        service.emitChannelFreeRailEvent(
            .paymentSuccessful(paymentId: hash, paymentHash: hash, paymentPreimage: nil, feePaidMsat: 0)
        )
        service.forgetRailAttempts()

        XCTAssertEqual(heard.withLock { $0 }, [hash])
    }

    func testManualLightningShortfallKeepsOrdinaryRefusal() async throws {
        rails.setHash(preimageHash, for: "lnbcrt1")
        rails.lightningSendError = PaykitRailError.notSent(PaykitWalletPaymentMethod.balanceTooLow)
        let outcome = try await method().pay(payment: payment(PaykitBitcoin.lightningBolt11, payload: "lnbcrt1"))
        XCTAssertEqual(outcome, .failed)
        XCTAssertEqual(try journal.attempt("attempt-1")?.failureReason, "lightning send refused")
    }

    func testALightningSendNothingLeftFailsTheAttempt() async throws {
        rails.setHash(preimageHash, for: "lnbcrt1")
        rails.lightningSendError = PaykitRailError.notSent("no route")

        let outcome = try await method().pay(payment: payment(PaykitBitcoin.lightningBolt11, payload: "lnbcrt1"))
        let lookup = try await method().payment(attemptId: "attempt-1")

        XCTAssertEqual(outcome, .failed)
        XCTAssertEqual(lookup, .failed)
    }

    func testAnInvoiceIsOfferedAndPaidAgainAfterAnAttemptThatFailed() async throws {
        rails.setHash(preimageHash, for: "lnbcrt1")
        rails.balances = (1_000_000, 0)
        rails.plan = PaykitPaymentPlan(rail: .lightning, amountSats: 1500)
        rails.lightningSendError = PaykitRailError.notSent("no route")
        let first = try await method().pay(payment: payment(PaykitBitcoin.lightningBolt11, payload: "lnbcrt1"))
        XCTAssertEqual(first, .failed)
        rails.lightningSendError = nil
        rails.lightningGate = { [rails = rails!, paid = lightningPaid()] in rails.lightningPaymentStatus = paid }

        let offered = try method().selectEndpoints(
            candidates: [EndpointCandidate(id: 1, identifier: PaykitBitcoin.lightningBolt11, payload: "lnbcrt1")],
            requestedAmount: PaykitBitcoin.amount(sats: 1500)
        )
        let second = try await method().pay(payment: payment(PaykitBitcoin.lightningBolt11, payload: "lnbcrt1", attemptId: "attempt-2"))

        XCTAssertEqual(offered.payable, [1])
        XCTAssertEqual(second, .paid(proofJson: PaykitBitcoin.Proof.lightning(preimage: preimage).json, paidAtMs: 42))
        let earlier = try await method().payment(attemptId: "attempt-1")
        XCTAssertEqual(earlier, .failed, "It stays failed")
    }

    func testALightningPaymentCancelledBeforeItsSendFailsTheAttemptWithAMethodError() async throws {
        rails.setHash(preimageHash, for: "lnbcrt1")
        // The paying task is cancelled while it reads Spark's attempts, before anything is sent.
        rails.sparkAttemptsGate = { withUnsafeCurrentTask { $0?.cancel() } }
        let paykit = method()
        let request = payment(PaykitBitcoin.lightningBolt11, payload: "lnbcrt1")
        let paying = Task { try await paykit.pay(payment: request) }

        do {
            _ = try await paying.value
            XCTFail("A cancelled payment must not read as an outcome")
        } catch {
            XCTAssertEqual(error as? MethodError, .NotSubmitted(reason: "cancelled"))
        }
        XCTAssertTrue(rails.lightningSends.isEmpty)
        XCTAssertEqual(store.saved.first?.state, .failed)
    }

    func testARequestThatEndsWhileItsPaymentIsPreparedIsNotPaidAndSaysWhy() async throws {
        let now = OSAllocatedUnfairLock(initialState: UInt64(1000))
        let expiring = PaykitReviewedRequest(expiresAtMs: 2000, now: { now.withLock { $0 } })
        let cancelled = PaykitReviewedRequest(expiresAtMs: nil)
        let cases: [(PaykitReviewedRequest, PaykitPaymentRefusal, @Sendable () -> Void)] = [
            (expiring, .requestExpired, { now.withLock { $0 = 2001 } }), (cancelled, .requestClosed, { cancelled.close() }),
        ]

        for (request, refusal, end) in cases {
            setUpJournal()
            rails.setHash(preimageHash, for: "lnbcrt1")
            rails.plan = PaykitPaymentPlan(rail: .lightning, amountSats: 1500, paysFor: "request-1", request: request)
            rails.sparkAttemptsGate = { end() }
            do {
                _ = try await method().pay(payment: payment(PaykitBitcoin.lightningBolt11, payload: "lnbcrt1"))
                XCTFail("\(refusal): must not read as an outcome")
            } catch {
                XCTAssertEqual(error as? MethodError, .NotSubmitted(reason: refusal.rawValue))
            }
            XCTAssertTrue(rails.lightningSends.isEmpty, refusal.rawValue)
            XCTAssertEqual(store.saved.first?.state, .failed)
            XCTAssertEqual(store.saved.first?.failureReason, refusal.rawValue)
        }
    }

    func testARequestThatEndsWhileItsUsdtIsQuotedIsNotPaid() async throws {
        let request = PaykitReviewedRequest(expiresAtMs: nil)
        let usdt = FakeUsdt()
        usdt.quoteGate = { request.close() }
        var plan = PaykitPaymentPlan.usdt(units: 1_000_000, feeCap: 20)
        plan.request = request
        rails.plan = plan
        let subject = PaykitWalletPaymentMethod(rails: rails, usdt: usdt, journal: journal, now: { 1000 })

        do {
            _ = try await subject.pay(payment: MethodPayment(
                endpoint: PaykitUsdt.identifier, payload: "0x5aaeb6053f3e94c9b9a09f33669435e7ef1beaed",
                amount: PaykitUsdt.amount(units: 1_000_000), attemptId: "attempt-1", paymentReference: nil
            ))
            XCTFail("A payment of a cancelled request must not read as an outcome")
        } catch {
            XCTAssertEqual(error as? MethodError, .NotSubmitted(reason: PaykitPaymentRefusal.requestClosed.rawValue))
        }

        XCTAssertTrue(usdt.sent.isEmpty)
        XCTAssertEqual(store.saved.first?.state, .failed)
    }

    func testAPaymentIsHandedOverOnlyWhileItsWalletIsOpenAndFollowedOnceItWas() async throws {
        let isOpen = OSAllocatedUnfairLock(initialState: true)
        let close: @Sendable () -> Void = { isOpen.withLock { $0 = false } }
        let usdt = FakeUsdt()
        func pay(_ payment: MethodPayment) async throws -> MethodOutcome {
            isOpen.withLock { $0 = true }
            return try await PaykitWalletPaymentMethod(
                rails: rails, usdt: usdt, journal: journal, now: { 1000 }, isWalletOpen: { isOpen.withLock { $0 } }
            ).pay(payment: payment)
        }
        func assertNotHandedOver(_ payment: MethodPayment) async {
            do {
                _ = try await pay(payment)
                XCTFail("\(payment.endpoint): must not read as an outcome")
            } catch {
                XCTAssertEqual(error as? MethodError, .NotSubmitted(reason: "cancelled"), payment.endpoint)
            }
            XCTAssertEqual(store.saved.first?.state, .failed, payment.endpoint)
        }

        rails.setHash(preimageHash, for: "lnbcrt1")
        rails.sparkAttemptsGate = close
        await assertNotHandedOver(payment(PaykitBitcoin.lightningBolt11, payload: "lnbcrt1"))
        XCTAssertTrue(rails.lightningSends.isEmpty)

        setUpJournal()
        rails.plan = .usdt(units: 1_000_000, feeCap: 20)
        usdt.quoteGate = close
        await assertNotHandedOver(MethodPayment(
            endpoint: PaykitUsdt.identifier, payload: "0x5aaeb6053f3e94c9b9a09f33669435e7ef1beaed",
            amount: PaykitUsdt.amount(units: 1_000_000), attemptId: "attempt-1", paymentReference: nil
        ))
        XCTAssertTrue(usdt.sent.isEmpty)

        setUpJournal()
        rails.setHash(preimageHash, for: "lnbcrt1")
        rails.lightningGate = { [rails = rails!, paid = lightningPaid()] in
            close()
            rails.lightningPaymentStatus = paid
        }
        let outcome = try await pay(payment(PaykitBitcoin.lightningBolt11, payload: "lnbcrt1"))
        XCTAssertEqual(outcome, .paid(proofJson: PaykitBitcoin.Proof.lightning(preimage: preimage).json, paidAtMs: 42))
    }

    /// By then the journal can be the next wallet's.
    func testAPaymentWhoseWalletClosedBeforeItBeganIsNeitherSavedNorTakenAsBegun() async {
        let usdt = FakeUsdt()
        rails.setHash(preimageHash, for: "lnbcrt1")
        rails.onchainResult = .success(txid)
        let bitcoin = PaykitBitcoin.amount(sats: 1500)
        let payments: [(plan: PaykitPaymentPlan, endpoint: String, payload: String, amount: Amount)] = [
            (PaykitPaymentPlan(rail: .lightning, amountSats: 1500), PaykitBitcoin.lightningBolt11, "lnbcrt1", bitcoin),
            (PaykitPaymentPlan(rail: .onchain, amountSats: 1500, satsPerVbyte: 3, savingsFeeCapSats: 500), p2wpkh, address, bitcoin),
            (.usdt(units: 1_000_000, feeCap: 20), PaykitUsdt.identifier, usdtAddress, PaykitUsdt.amount(units: 1_000_000)),
        ]
        for (plan, endpoint, payload, amount) in payments {
            rails.plan = plan
            let subject = PaykitWalletPaymentMethod(rails: rails, usdt: usdt, journal: journal, now: { 1000 }, isWalletOpen: { false })

            let refusal = await methodError {
                try await subject.pay(payment: MethodPayment(
                    endpoint: endpoint, payload: payload, amount: amount, attemptId: "attempt-1", paymentReference: nil
                ))
            }

            XCTAssertEqual(refusal, .NotSubmitted(reason: "cancelled"), endpoint)
            XCTAssertEqual(store.history, [], endpoint)
            XCTAssertEqual(rails.begun, [], "\(endpoint): it can't have gone out, so it doesn't read as pending")
        }
        XCTAssertEqual(rails.lightningSends.count + rails.onchainSends.count + usdt.sent.count, 0)
    }

    func testAnUnansweredLightningSendIsUnknownAndStaysOpenUntilItSettles() async throws {
        rails.setHash(preimageHash, for: "lnbcrt1")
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

    func testAPreimageOfAnotherHashIsNeitherKeptNorSentAndThePaymentStaysOpen() async throws {
        rails.setHash(preimageHash, for: "lnbcrt1")
        rails.lightningSendError = Unanswered()
        _ = try? await method().pay(payment: payment(PaykitBitcoin.lightningBolt11, payload: "lnbcrt1"))

        for wrong in [String(repeating: "22", count: 32), "", "11", "not hex"] {
            rails.lightningPaymentStatus = PaykitRailPayment(status: .succeeded, preimage: wrong, timestampMs: 42)
            let lookup = try await method().payment(attemptId: "attempt-1")
            XCTAssertEqual(lookup, .pending, "'\(wrong)'")
            XCTAssertEqual(store.saved.first?.state, .submitting)
            XCTAssertNil(store.saved.first?.preimage)
        }

        rails.lightningPaymentStatus = lightningPaid()
        let paid = try await method().payment(attemptId: "attempt-1")
        XCTAssertEqual(paid, .paid(proofJson: PaykitBitcoin.Proof.lightning(preimage: preimage).json, paidAtMs: 42))
    }

    func testALightningPaymentTheRailFailedFailsTheAttempt() async throws {
        rails.setHash(preimageHash, for: "lnbcrt1")
        rails.lightningPaymentStatus = PaykitRailPayment(status: .failed, preimage: nil, timestampMs: nil)

        let outcome = try await method().pay(payment: payment(PaykitBitcoin.lightningBolt11, payload: "lnbcrt1"))

        XCTAssertEqual(outcome, .failed)
        XCTAssertEqual(store.saved.first?.state, .failed)
    }

    func testAFailedLightningPaymentKeepsTheReasonTheNodeGave() async throws {
        let reasons: [(PaymentFailureReason?, PaykitPaymentRefusal?, String)] = [
            (.routeNotFound, .routeNotFound, "wallet__payment_route_not_found"),
            (.retriesExhausted, .retriesExhausted, "wallet__payment_retries_exhausted"),
            (.recipientRejected, .recipientRejected, "wallet__payment_recipient_rejected"),
            (.paymentExpired, .paymentExpired, "wallet__payment_expired"),
            (.userAbandoned, .abandoned, "wallet__payment_abandoned"),
            (.unknownRequiredFeatures, .unknownRequiredFeatures, "wallet__payment_unknown_required_features"),
            (.unexpectedError, nil, ""), (nil, nil, ""),
        ]
        for (reason, refusal, message) in reasons {
            setUpJournal()
            rails.setHash(preimageHash, for: "lnbcrt1")
            rails.lightningPaymentStatus = PaykitRailPayment(status: .failed, preimage: nil, timestampMs: nil)
            rails.lightningFailureReason = reason

            let outcome = try await method().pay(payment: payment(PaykitBitcoin.lightningBolt11, payload: "lnbcrt1"))

            XCTAssertEqual(outcome, .failed)
            let saved = try XCTUnwrap(journal.attempt("attempt-1"))
            XCTAssertEqual(saved.refusal, refusal)
            XCTAssertEqual(saved.refusal?.nodeReason, refusal == nil ? nil : reason)
            if let refusal {
                XCTAssertEqual(refusal.messageKey, message)
            }
        }
    }

    @MainActor
    func testThePendingScreenLearnsAnEndThatCameBeforeItOpened() async {
        addTeardownBlock { await self.hideToasts() }
        let success = SendSheetPendingResolution(paymentHash: "aa", success: true)
        let failure = SendSheetPendingResolution(paymentHash: "aa", success: false, failureReason: .routeNotFound)
        rails.lightningFailureReason = .routeNotFound
        rails.sparkAttemptCount = 1
        // An on-chain attempt is a swap's, whose hold invoice this is.
        let cases: [(PaykitRailPayment.Status?, PaykitMethodAttempt, SendSheetPendingResolution?)] = [
            (.succeeded, openAttempt(.lightning), success), (.succeeded, openAttempt(.onchain), success),
            (.failed, openAttempt(.lightning), failure), (.failed, openAttempt(.onchain), failure),
            // Spark lists only an earlier attempt's failure yet.
            (.failed, openAttempt(.lightning, sparkAttemptsBefore: 1), nil), (.pending, openAttempt(.lightning), nil),
            // Spark lists none, as once the invoice expired.
            (nil, openAttempt(.lightning), failure), (nil, openAttempt(.lightning, sparkAttemptsBefore: 1), nil),
            (nil, openAttempt(.onchain), nil),
        ]

        for (status, attempt, end) in cases {
            rails.lightningPaymentStatus = status.map { PaykitRailPayment(status: $0, preimage: nil, timestampMs: nil) }
            let app = AppViewModel()

            await PaykitSend(context: ContactPaymentContext(publicKey: "contact", destinations: []), rails: rails).follow(
                PaykitPayment(result: .outcome(.pending(attemptId: "attempt-1")), attempt: attempt),
                to: .pending(paymentHash: "aa", retryRoute: .confirm, paymentRequest: nil), in: app
            )

            XCTAssertEqual(app.sendSheetPendingResolutions["aa"], end, "\(status.map { "\($0)" } ?? "unlisted"), \(attempt.rail)")
        }
    }

    private func openAttempt(_ rail: PaykitMethodAttempt.Rail, sparkAttemptsBefore: Int = 0) -> PaykitMethodAttempt {
        var attempt = PaykitMethodAttempt(attemptId: "attempt-1", endpoint: "", payload: "", amountValue: "", rail: rail, createdAtMs: 1)
        if rail == .lightning {
            attempt.lightningSentOn = .spark
            attempt.sparkAttemptsBefore = sparkAttemptsBefore
        }
        return attempt
    }

    func testAFastFailureOfARetryIsTheRetrysWhateverTheRailsClocksSay() async throws {
        rails.setHash(preimageHash, for: "lnbcrt1")
        // The earlier attempt sent the invoice and its send returned; then the retry sends it again and fails at once.
        store = PaykitMemoryJournalStore([PaykitMethodAttempt(
            attemptId: "attempt-0", endpoint: PaykitBitcoin.lightningBolt11, payload: "lnbcrt1", amountValue: "0.000015",
            rail: .lightning, createdAtMs: 19000, paymentHash: preimageHash, lightningSendOrder: 0, nodeRecordMsBefore: 0,
            lightningSentOn: .ldk
        )])
        journal = PaykitMethodJournal(store: store)
        rails = FakeRails(journal: journal)
        rails.setHash(preimageHash, for: "lnbcrt1")
        rails.lightningPaymentStatus = PaykitRailPayment(status: .failed, preimage: nil, timestampMs: 19500)
        let subject = PaykitWalletPaymentMethod(rails: rails, usdt: PaykitUsdtLiveRail(manager: { nil }), journal: journal, now: { 20000 })

        let retry = try await subject.pay(payment: payment(PaykitBitcoin.lightningBolt11, payload: "lnbcrt1"))
        let earlier = try await subject.payment(attemptId: "attempt-0")

        XCTAssertEqual(retry, .failed, "The retry sent last and its send returned, so the invoice's failure is its own")
        XCTAssertEqual(rails.lightningSends.first?.journaled?.lightningSendOrder, 1, "Ordered after the earlier send before sending")
        XCTAssertEqual(earlier, .failed, "Its own failure is read before the retry goes out")
    }

    func testASparkRetryIsFailedOnlyOnceSparkListsItsOwnAttempt() async throws {
        rails.setHash(preimageHash, for: "lnbcrt1")
        rails.sentOn = .spark
        // An earlier attempt of the invoice failed, and is the only one Spark lists when the retry's send returns.
        rails.sparkAttemptCount = 1
        rails.lightningPaymentStatus = PaykitRailPayment(status: .failed, preimage: nil, timestampMs: 19500)
        let subject = PaykitWalletPaymentMethod(rails: rails, usdt: PaykitUsdtLiveRail(manager: { nil }), journal: journal, now: { 20000 })

        let paying = Task { try await subject.pay(payment: payment(PaykitBitcoin.lightningBolt11, payload: "lnbcrt1")) }
        while store.saved.first?.lightningSentOn == nil {
            try await Task.sleep(for: .milliseconds(5))
        }
        paying.cancel()
        let answered = try await paying.value
        // Asked once no pay runs, so the lookup reaches Spark's attempt count.
        let earlierOnly = try await subject.payment(attemptId: "attempt-1")
        XCTAssertEqual(earlierOnly, .pending, "The failure Spark lists is the earlier attempt's, so the retry stays open")
        XCTAssertEqual(answered, .pending)
        XCTAssertEqual(store.saved.first?.sparkAttemptsBefore, 1)
        XCTAssertEqual(store.saved.first?.sparkNumberBefore, -1)
        XCTAssertEqual(store.saved.first?.lightningSentOn, .spark)

        rails.sparkAttemptCount = 2
        let own = try await subject.payment(attemptId: "attempt-1")
        XCTAssertEqual(own, .failed, "Spark now lists the retry's own attempt, and it failed")

        rails.sparkAttemptCount = nil
        try journal.update("attempt-1") { $0.state = .submitting }
        try journal.update("attempt-1") { $0.sparkAttemptsBefore = nil }
        let unread = try await subject.payment(attemptId: "attempt-1")
        XCTAssertEqual(unread, .pending, "Without the count from before the send, a Spark failure is never attributed")
    }

    func testARefusedRetryLeavesTheEarlierSendersFailureItsOwn() async throws {
        store = PaykitMemoryJournalStore([PaykitMethodAttempt(
            attemptId: "attempt-0", endpoint: PaykitBitcoin.lightningBolt11, payload: "lnbcrt1", amountValue: "0.000015",
            rail: .lightning, createdAtMs: 19000, paymentHash: preimageHash, lightningSendOrder: 0, nodeRecordMsBefore: 0,
            lightningSentOn: .ldk
        )])
        journal = PaykitMethodJournal(store: store)
        rails = FakeRails(journal: journal)
        rails.setHash(preimageHash, for: "lnbcrt1")
        rails.lightningSendError = PaykitRailError.notSent("refused")

        let refused = try await method().pay(payment: payment(PaykitBitcoin.lightningBolt11, payload: "lnbcrt1"))
        rails.lightningPaymentStatus = PaykitRailPayment(status: .failed, preimage: nil, timestampMs: 19500)
        let earlier = try await method().payment(attemptId: "attempt-0")

        XCTAssertEqual(refused, .failed)
        XCTAssertNil(store.saved.first { $0.attemptId == "attempt-1" }?.lightningSendOrder, "A refused send gives up its place")
        let halfway = store.history.contains { saved in
            saved.contains { $0.attemptId == "attempt-1" && $0.state == .submitting && $0.paymentHash != nil && $0.lightningSendOrder == nil }
        }
        XCTAssertFalse(halfway, "It gives up its place in the save that fails it, so no crash leaves it open without one")
        XCTAssertEqual(earlier, .failed, "The earlier send is the latest that went out, so the failure is its own")
    }

    func testAnAppEndedDuringItsSendLearnsHowThatEnded() async throws {
        let ends: [(PaykitRailPayment, MethodOutcome)] = [
            (PaykitRailPayment(status: .failed, preimage: nil, timestampMs: 2000), .failed),
            (lightningPaid(), .paid(proofJson: PaykitBitcoin.Proof.lightning(preimage: preimage).json, paidAtMs: 42)),
        ]
        for (end, outcome) in ends {
            setUpJournal()
            rails.setHash(preimageHash, for: "lnbcrt1")
            // The app ends once the send is admitted, so nothing after that is saved.
            rails.lightningSendError = Unanswered()
            _ = try? await method().pay(payment: payment(PaykitBitcoin.lightningBolt11, payload: "lnbcrt1"))

            let unknown = try await method().payment(attemptId: "attempt-1")
            rails.lightningPaymentStatus = PaykitRailPayment(status: .pending, preimage: nil, timestampMs: 1000)
            let underWay = try await method().payment(attemptId: "attempt-1")
            rails.lightningPaymentStatus = end
            let ended = try await method().payment(attemptId: "attempt-1")

            XCTAssertEqual(unknown, .pending, "The payment may have gone out before the node could record it")
            XCTAssertEqual(underWay, .pending)
            XCTAssertEqual(ended, outcome)
        }
    }

    func testAnEarlierFailureNeverEndsASendTheAppWasEndedDuring() async throws {
        let earlier = PaykitRailPayment(status: .failed, preimage: nil, timestampMs: 19000)
        for (before, own) in [(19000, MethodOutcome.failed), (nil, .pending)] as [(UInt64?, MethodOutcome)] {
            store = PaykitMemoryJournalStore([sender("attempt-0", order: 0, state: .failed)])
            journal = PaykitMethodJournal(store: store)
            rails = FakeRails(journal: journal)
            rails.setHash(preimageHash, for: "lnbcrt1")
            rails.nodeRecordMs = before
            rails.lightningPaymentStatus = earlier
            rails.lightningSendError = Unanswered()
            _ = try? await method().pay(payment: payment(PaykitBitcoin.lightningBolt11, payload: "lnbcrt1"))

            let unrecorded = try await method().payment(attemptId: "attempt-1")
            rails.lightningPaymentStatus = PaykitRailPayment(status: .failed, preimage: nil, timestampMs: 25000)
            let recorded = try await method().payment(attemptId: "attempt-1")

            XCTAssertEqual(unrecorded, .pending, "The node still shows the earlier send, so this one may be under way")
            XCTAssertEqual(recorded, own, "Read before the send: \(before.map(String.init) ?? "nothing")")
        }
    }

    func testAFailureOfAnotherSendRecordedRightBeforeThisOneGoesOutNeverEndsIt() async throws {
        rails.setHash(preimageHash, for: "lnbcrt1")
        rails.nodeRecordMs = 19000
        rails.lightningPaymentStatus = PaykitRailPayment(status: .pending, preimage: nil, timestampMs: 19000)
        rails.beforeAdmission = { [rails] in
            rails?.nodeRecordMs = 25000
            rails?.lightningPaymentStatus = PaykitRailPayment(status: .failed, preimage: nil, timestampMs: 25000)
        }
        rails.lightningSendError = Unanswered()
        _ = try? await method().pay(payment: payment(PaykitBitcoin.lightningBolt11, payload: "lnbcrt1"))

        let underWay = try await method().payment(attemptId: "attempt-1")
        rails.lightningPaymentStatus = PaykitRailPayment(status: .failed, preimage: nil, timestampMs: 30000)
        let ended = try await method().payment(attemptId: "attempt-1")

        XCTAssertEqual(underWay, .pending, "The node shows the other send's failure, while this one may be under way")
        XCTAssertEqual(ended, .failed)
    }

    func testTheRailsAdmissionIsSavedBeforeTheSendGoesOut() async throws {
        rails.setHash(preimageHash, for: "lnbcrt1")
        rails.lightningSendError = Unanswered()

        _ = try? await method().pay(payment: payment(PaykitBitcoin.lightningBolt11, payload: "lnbcrt1"))

        let send = try XCTUnwrap(rails.lightningSends.first)
        XCTAssertEqual(send.journaled?.awaitsLightningAdmission, true)
        XCTAssertNotNil(send.admitted)
        XCTAssertNil(send.admitted?.awaitsLightningAdmission)
        XCTAssertEqual(send.admitted?.lightningSentOn, .ldk)
    }

    func testAnAttemptClosedBeforeTheRailAdmitsItSendsNothing() throws {
        store = PaykitMemoryJournalStore([sender("attempt-0", order: 0, state: .failed)])
        journal = PaykitMethodJournal(store: store)

        XCTAssertThrowsError(try journal.admitLightningSend("attempt-0", on: .ldk, nodeRecordMsBefore: 0), "A lookup closed it as never sent")
        XCTAssertThrowsError(try journal.admitLightningSend("attempt-1", on: .ldk, nodeRecordMsBefore: 0), "A reset removed it")
        XCTAssertEqual(store.saved.first?.state, .failed)
    }

    func testAnAppEndedBeforeTheRailAdmittedTheSendNeverSentItWhateverTheInvoicesPaymentSays() async throws {
        var ended = sender("attempt-1", order: 0)
        ended.awaitsLightningAdmission = true
        store = PaykitMemoryJournalStore([ended])
        journal = PaykitMethodJournal(store: store)
        rails = FakeRails(journal: journal)
        rails.lightningPaymentStatus = lightningPaid()

        let outcome = try await method().payment(attemptId: "attempt-1")

        XCTAssertEqual(outcome, .failed, "The invoice was paid by another payment, as this one never reached a rail")
        XCTAssertNil(store.saved.first?.lightningSendOrder, "It gives up its place among the invoice's senders")
        XCTAssertNil(store.saved.first?.preimage)
    }

    func testAnInvoiceAnotherAttemptPaidOrStillMayIsNeverSentAgain() async throws {
        rails.setHash(preimageHash, for: "lnbcrt1")
        rails.lightningSendError = Unanswered()
        _ = try? await method().pay(payment: payment(PaykitBitcoin.lightningBolt11, payload: "lnbcrt1"))
        rails.lightningSendError = nil

        let whilePending = try await method().pay(payment: payment(PaykitBitcoin.lightningBolt11, payload: "lnbcrt1", attemptId: "attempt-2"))
        rails.lightningPaymentStatus = lightningPaid()
        let first = try await method().payment(attemptId: "attempt-1")
        let oncePaid = try await method().pay(payment: payment(PaykitBitcoin.lightningBolt11, payload: "lnbcrt1", attemptId: "attempt-3"))

        XCTAssertEqual(whilePending, .failed)
        XCTAssertEqual(first, .paid(proofJson: PaykitBitcoin.Proof.lightning(preimage: preimage).json, paidAtMs: 42))
        XCTAssertEqual(oncePaid, .failed)
        XCTAssertEqual(rails.lightningSends.count, 1, "The attempt that sent the invoice keeps it")
        XCTAssertEqual(store.saved.last?.failureReason, PaykitPaymentRefusal.invoiceAlreadyPaid.rawValue)
    }

    func testAnInvoiceIsPaidAgainOnceSparkFailedTheSendItNeverAnswered() async throws {
        rails.setHash(preimageHash, for: "lnbcrt1")
        rails.sentOn = .spark
        rails.sparkAttemptCount = 0
        rails.lightningSendError = Unanswered()
        _ = try? await method().pay(payment: payment(PaykitBitcoin.lightningBolt11, payload: "lnbcrt1"))
        rails.lightningSendError = nil
        // Spark now lists the send it never answered, and it failed.
        rails.sparkAttemptCount = 1
        rails.lightningPaymentStatus = PaykitRailPayment(status: .failed, preimage: nil, timestampMs: 2000)
        rails.lightningGate = { [rails = rails!, paid = lightningPaid()] in rails.lightningPaymentStatus = paid }

        let retry = try await method().pay(payment: payment(PaykitBitcoin.lightningBolt11, payload: "lnbcrt1", attemptId: "attempt-2"))

        XCTAssertEqual(store.saved.first?.state, .failed, "The first attempt can't pay any more, so it lets go of the invoice")
        XCTAssertNotEqual(store.saved.last?.failureReason, "invoice being paid by another attempt")
        XCTAssertEqual(retry, .paid(proofJson: PaykitBitcoin.Proof.lightning(preimage: preimage).json, paidAtMs: 42))
        XCTAssertEqual(rails.lightningSends.count, 2)
    }

    func testAnInvoiceStaysWithASendWhoseOutcomeSparkDoesNotShow() async throws {
        rails.setHash(preimageHash, for: "lnbcrt1")
        rails.sentOn = .spark
        for (before, after) in [(1, 1), (0, nil), (nil, 1)] as [(Int?, Int?)] {
            store = PaykitMemoryJournalStore()
            journal = PaykitMethodJournal(store: store)
            rails.sparkAttemptCount = before
            rails.lightningSendError = Unanswered()
            _ = try? await method().pay(payment: payment(PaykitBitcoin.lightningBolt11, payload: "lnbcrt1"))
            rails.lightningSendError = nil
            rails.sparkAttemptCount = after
            rails.lightningPaymentStatus = PaykitRailPayment(status: .failed, preimage: nil, timestampMs: 2000)
            let sends = rails.lightningSends.count

            let other = try await method().pay(payment: payment(PaykitBitcoin.lightningBolt11, payload: "lnbcrt1", attemptId: "attempt-2"))

            let name = "\(String(describing: before)) before, \(String(describing: after)) now"
            XCTAssertEqual(other, .failed, name)
            XCTAssertEqual(store.saved.first?.state, .submitting, "\(name): the failure may be an earlier send's")
            XCTAssertEqual(rails.lightningSends.count, sends, name)
        }
    }

    func testAPaidInvoiceIsOneAttemptsPaymentOnly() async throws {
        store = PaykitMemoryJournalStore([sender("attempt-0", order: 0), sender("attempt-1", order: 1)])
        journal = PaykitMethodJournal(store: store)
        rails = FakeRails(journal: journal)
        rails.lightningPaymentStatus = lightningPaid()

        let undecided = try await method().payment(attemptId: "attempt-0")
        let latest = try await method().payment(attemptId: "attempt-1")
        let earlier = try await method().payment(attemptId: "attempt-0")

        XCTAssertEqual(undecided, .pending, "The later sender isn't settled yet")
        XCTAssertEqual(latest, .paid(proofJson: PaykitBitcoin.Proof.lightning(preimage: preimage).json, paidAtMs: 42))
        XCTAssertEqual(earlier, .failed, "One payment settles one attempt")
        XCTAssertEqual(store.saved.first?.failureReason, PaykitPaymentRefusal.invoiceAlreadyPaid.rawValue)
        XCTAssertNil(store.saved.first?.preimage)
    }

    func testAPaidInvoiceIsTheEarlierSendersWhenTheLaterOneSentNothing() async throws {
        store = PaykitMemoryJournalStore([sender("attempt-0", order: 0), sender("attempt-1", order: nil, state: .failed)])
        journal = PaykitMethodJournal(store: store)
        rails = FakeRails(journal: journal)
        rails.lightningPaymentStatus = lightningPaid()

        let outcome = try await method().payment(attemptId: "attempt-0")

        XCTAssertEqual(outcome, .paid(proofJson: PaykitBitcoin.Proof.lightning(preimage: preimage).json, paidAtMs: 42))
    }

    /// An attempt a rail admitted as a sender of the invoice `lnbcrt1`.
    private func sender(_ attemptId: String, order: UInt64?, state: PaykitMethodAttempt.State = .submitting) -> PaykitMethodAttempt {
        PaykitMethodAttempt(
            attemptId: attemptId, endpoint: PaykitBitcoin.lightningBolt11, payload: "lnbcrt1", amountValue: "0.000015",
            rail: .lightning, createdAtMs: 1, state: state, paymentHash: preimageHash, lightningSendOrder: order,
            nodeRecordMsBefore: 0, lightningSentOn: .ldk
        )
    }

    func testAFailureOnOneRailIsFinalOnlyWhenTheOtherCantStillPay() throws {
        let failed = PaykitLivePaymentRails.LookedUp.found(PaykitRailPayment(status: .failed, preimage: nil, timestampMs: 2000))
        let pending = PaykitLivePaymentRails.LookedUp.found(PaykitRailPayment(status: .pending, preimage: nil, timestampMs: 1000))

        XCTAssertEqual(try PaykitLivePaymentRails.combined(ldk: failed, rail: pending, latestAttempt: .ldk), pending)
        XCTAssertThrowsError(try PaykitLivePaymentRails.combined(ldk: failed, rail: .unavailable, latestAttempt: .ldk))
        XCTAssertEqual(try PaykitLivePaymentRails.combined(ldk: failed, rail: .unknown, latestAttempt: .ldk), failed)
        XCTAssertEqual(try PaykitLivePaymentRails.combined(ldk: .unknown, rail: .unknown, latestAttempt: nil), .unknown)
    }

    func testASwapEndsOnceItsHoldPaymentFailed() async throws {
        var drops = 0
        func status(
            holdHash: String? = "hold",
            claim: @escaping () async throws -> String? = { nil },
            hold: PaykitRailPayment.Status? = nil
        ) async throws -> PaykitRailOnchainStatus {
            try await PaykitLivePaymentRails.swapStatus(
                holdHash: holdHash,
                claimTxid: claim,
                hold: { hash in
                    XCTAssertEqual(hash, "hold")
                    return hold.map { PaykitRailPayment(status: $0, preimage: nil, timestampMs: 1) }
                },
                onHoldFailed: { drops += 1 }
            )
        }

        let inFlight = try await status(hold: .pending)
        XCTAssertEqual(inFlight, .pending)
        let paid = try await status(hold: .succeeded)
        XCTAssertEqual(paid, .pending, "A paid hold waits for the claim")
        let unknown = try await status(hold: nil)
        XCTAssertEqual(unknown, .pending)
        let unlistable = try await PaykitLivePaymentRails.swapStatus(
            holdHash: "hold",
            claimTxid: { nil },
            hold: { _ in throw PaykitRailUnavailable() },
            onHoldFailed: { drops += 1 }
        )
        XCTAssertEqual(unlistable, .pending, "A rail that can't list waits")
        let noHold = try await status(holdHash: nil, hold: .failed)
        XCTAssertEqual(noHold, .pending)
        let claimed = try await status(claim: { "txid" }, hold: .failed)
        XCTAssertEqual(claimed, .sent(txid: "txid"), "A claim with a txid wins over a failed hold")
        let swapFailed = try await status(claim: { throw PubkySwapClaimError.failed("refunded") }, hold: .pending)
        XCTAssertEqual(swapFailed, .failed)
        do {
            _ = try await status(claim: { throw URLError(.notConnectedToInternet) }, hold: .failed)
            XCTFail("A claim that can't be read must not end the swap")
        } catch {}
        XCTAssertEqual(drops, 0, "Only a failed hold stops the background claim")

        let failed = try await status(hold: .failed)
        XCTAssertEqual(failed, .failed)
        XCTAssertEqual(drops, 1, "A failed hold stops the background claim")
    }

    func testADroppedSwapIsRemembered() {
        let swapId = UUID().uuidString
        XCTAssertFalse(PubkySwapsRouteService.isDropped(swapId: swapId))
        PubkySwapsRouteService.dropFailedSwap(swapId: swapId)
        XCTAssertTrue(PubkySwapsRouteService.isDropped(swapId: swapId))
    }

    func testWholeSatsRoundUpWithoutOverflowing() {
        XCTAssertEqual(PaykitBitcoin.satsRoundedUp(msats: 0), 0)
        XCTAssertEqual(PaykitBitcoin.satsRoundedUp(msats: 1000), 1)
        XCTAssertEqual(PaykitBitcoin.satsRoundedUp(msats: 1001), 2)
        XCTAssertEqual(PaykitBitcoin.satsRoundedUp(msats: .max), UInt64.max / 1000 + 1)
    }

    func testOnlyTheSendsOwnRefusalProvesAnOnchainAttemptNeverWentOut() async throws {
        let suite = "PaykitRailOnchainSendsTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let sends = PaykitRailOnchainSends(defaults: defaults)
        let rails = PaykitLivePaymentRails(sends: sends)
        let missing = try await rails.onchainSend(attemptId: "attempt-1")
        XCTAssertEqual(missing, .pending, "No record proves nothing: it may have been lost with a reinstall or a reset")

        // A send record saved, then a crash between the broadcast and its txid: still in doubt.
        try sends.save("attempt-1", PaykitRailOnchainSend(route: .spark, address: address, sats: 1500, startedAt: 100, withdrawalKey: "key-1"))
        try rails.beginSparkSend("attempt-1")
        let inDoubt = try await rails.onchainSend(attemptId: "attempt-1")
        XCTAssertEqual(inDoubt, .pending)

        sends.update("attempt-1") { $0.notSent = true }
        let refused = try await rails.onchainSend(attemptId: "attempt-1")
        XCTAssertEqual(refused, .unsent, "The rail refused it before broadcasting, as its own record shows")

        defaults.set(Data("not json".utf8), forKey: PaykitRailOnchainSends.key)
        let unreadable = try await rails.onchainSend(attemptId: "attempt-2")
        XCTAssertEqual(unreadable, .pending, "An unreadable store proves nothing went out")
        XCTAssertThrowsError(
            try sends.save("attempt-3", PaykitRailOnchainSend(route: .spark, address: address, sats: 1500, startedAt: 100)),
            "A save never writes over records it can't read"
        )
        XCTAssertEqual(defaults.data(forKey: PaykitRailOnchainSends.key), Data("not json".utf8))
    }

    func testASavingsSendTheAppEndedBeforeItsTransactionWasPreparedReadsAsNeverSent() async throws {
        let suite = "PaykitRailOnchainSendsTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let sends = PaykitRailOnchainSends(defaults: defaults)
        let rails = PaykitLivePaymentRails(sends: sends, isNodeOn: { true })
        let attemptId = "attempt-\(UUID().uuidString)"

        // Saved before coin selection; the savings journal never held it, and no candidate was kept before a broadcast.
        try sends.save(attemptId, PaykitRailOnchainSend(route: .savings, address: address, sats: 1500, startedAt: 100))
        let unprepared = try await rails.onchainSend(attemptId: attemptId)
        XCTAssertEqual(unprepared, .unsent)

        let method = PaykitWalletPaymentMethod(rails: rails, usdt: FakeUsdt(), journal: journal, now: { 1000 })
        _ = try journal.begin(PaykitMethodAttempt(
            attemptId: attemptId, endpoint: p2wpkh, payload: address, amountValue: "0.000015", rail: .onchain, createdAtMs: 500
        ))
        let outcome = try await method.payment(attemptId: attemptId)
        XCTAssertEqual(outcome, .failed, "The live lookup fails the attempt as never sent, so it can be paid again")
    }

    func testASparkSendTheAppEndedWhilePreparingReadsAsNeverSent() async throws {
        let suite = "PaykitRailOnchainSendsTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let sends = PaykitRailOnchainSends(defaults: defaults)
        let rails = PaykitLivePaymentRails(sends: sends, isNodeOn: { true })
        let attemptId = "attempt-\(UUID().uuidString)"
        try sends.save(attemptId, PaykitRailOnchainSend(route: .spark, address: address, sats: 1500, startedAt: 100, withdrawalKey: "key-1"))

        let method = PaykitWalletPaymentMethod(rails: rails, usdt: FakeUsdt(), journal: journal, now: { 1000 })
        _ = try journal.begin(PaykitMethodAttempt(
            attemptId: attemptId, endpoint: p2wpkh, payload: address, amountValue: "0.000015", rail: .onchain, createdAtMs: 500
        ))
        let outcome = try await method.payment(attemptId: attemptId)
        XCTAssertEqual(outcome, .failed, "It ends as never sent, so it can be paid again")

        XCTAssertThrowsError(try rails.beginSparkSend("without a record"), "Nothing goes out that would read as never sent")
    }

    func testASavingsSendWhoseInputsWereReleasedEndsOnceAnotherSpendOfThemConfirms() async {
        func payment(_ txid: String, confirmed: Bool) -> LDKNode.PaymentDetails {
            LDKNode.PaymentDetails(
                id: txid, kind: .onchain(
                    txid: txid, status: confirmed ? .confirmed(blockHash: "00", height: 1, timestamp: 1234) : .unconfirmed
                ),
                amountMsat: 0, feePaidMsat: 0, direction: .outbound, status: confirmed ? .succeeded : .pending, latestUpdateTimestamp: 1234
            )
        }
        let release = String(repeating: "b", count: 64)
        var send = PaykitRailOnchainSend(route: .savings, address: address, sats: 1500, startedAt: 100)
        send.candidateTxid = txid
        let coins = [OnchainSendInput(txid: "coin", vout: 0), OnchainSendInput(txid: "coin", vout: 1)]
        let spends = ["other": [coins[1]], "unrelated": [OnchainSendInput(txid: "coin", vout: 2)]]
        func assertEnded(_ expected: Bool, _ payments: LDKNode.PaymentDetails..., message: String, line: UInt = #line) async {
            let isEnded = await PaykitLivePaymentRails.releaseEnded(send, payments: payments) { spends[$0] }
            XCTAssertEqual(isEnded, expected, message, line: line)
        }
        await assertEnded(false, payment(release, confirmed: true), message: "It was not canceled")

        send.released = true
        send.releaseTxid = release
        send.releasedInputs = coins
        await assertEnded(false, payment(release, confirmed: false), message: "Its release can still drop out")
        await assertEnded(true, payment(release, confirmed: true), message: "Its release confirmed")
        await assertEnded(true, payment("other", confirmed: true), message: "Another transaction took a coin before the release did")

        send.releaseTxid = nil
        await assertEnded(false, message: "Nothing rules it out")
        await assertEnded(false, payment("other", confirmed: false), message: "The other spend can still drop out")
        await assertEnded(false, payment("unrelated", confirmed: true), message: "It spent none of its coins")
        await assertEnded(true, payment("other", confirmed: true), message: "The other spend confirmed")
    }

    func testAReleaseIsRecordedOnlyOnTheSavingsSendOfItsRequest() throws {
        let suite = "PaykitRailOnchainSendsTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let sends = PaykitRailOnchainSends(defaults: defaults)
        try sends.save("mine", PaykitRailOnchainSend(route: .savings, address: address, sats: 1500, startedAt: 100))
        try sends.save("other", PaykitRailOnchainSend(route: .savings, address: address, sats: 1500, startedAt: 100))

        sends.released(requestId: PaykitLivePaymentRails.requestId("mine"), releaseTxid: "release", inputs: nil)

        XCTAssertEqual(sends.send("mine")?.released, true)
        XCTAssertEqual(sends.send("mine")?.releaseTxid, "release")
        XCTAssertNil(sends.send("other")?.released)
    }

    func testASparkCloseSettlesOnlyTheSendWhoseWithdrawalItNames() async throws {
        let suite = "PaykitRailOnchainSendsTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let sends = PaykitRailOnchainSends(defaults: defaults)
        try sends.save("old", PaykitRailOnchainSend(route: .spark, address: address, sats: 1500, startedAt: 100, withdrawalKey: "key-old"))
        try sends.save("new", PaykitRailOnchainSend(route: .spark, address: address, sats: 1500, startedAt: 200, withdrawalKey: "key-new"))
        let attempt = SparkWithdrawalAttempt(address: address, amountSats: 1500)

        sends.settle(SparkContactWithdrawalResolution(attempt: attempt, txId: nil, resolvedAt: 300))
        XCTAssertNil(sends.send("old")?.notSent, "A close naming no withdrawal settles nothing, whatever its address and amount")
        XCTAssertNil(sends.send("new")?.notSent)

        sends.settle(SparkContactWithdrawalResolution(attempt: attempt, txId: nil, withdrawalKey: "key-new", resolvedAt: 300))
        XCTAssertNil(sends.send("old")?.notSent, "The same address and amount never settles another send")
        XCTAssertEqual(sends.send("new")?.notSent, true, "Closed unsent, never failed")
        let rails = PaykitLivePaymentRails(sends: sends)
        let closedUnsent = try await rails.onchainSend(attemptId: "new")
        XCTAssertEqual(closedUnsent, .unsent, "A swap fallback of the same attempt reads it as never sent, which a running pay holds")

        sends.settle(SparkContactWithdrawalResolution(attempt: attempt, txId: txid, withdrawalKey: "key-old", resolvedAt: 50))
        XCTAssertEqual(sends.send("old")?.txid, txid)
    }

    // MARK: USDT

    func testAUsdtPaymentSendsOnlyWithinTheReviewedFeeCapAndOnce() async throws {
        let usdt = FakeUsdt()
        let subject = PaykitWalletPaymentMethod(rails: rails, usdt: usdt, journal: journal, now: { 1000 })
        let payee = "0x5aaeb6053f3e94c9b9a09f33669435e7ef1beaed"
        func usdtPayment(_ attemptId: String) -> MethodPayment {
            MethodPayment(
                endpoint: PaykitUsdt.identifier, payload: payee, amount: PaykitUsdt.amount(units: 1_000_000), attemptId: attemptId,
                paymentReference: nil
            )
        }
        rails.plan = .usdt(units: 1_000_000, feeCap: 20)

        usdt.maximumFee = 21
        let aboveCap = try await subject.pay(payment: usdtPayment("attempt-1"))
        XCTAssertEqual(aboveCap, .failed, "A fee above the reviewed cap is never paid")
        XCTAssertTrue(usdt.sent.isEmpty)
        XCTAssertEqual(rails.begun, ["attempt-1"])

        usdt.maximumFee = 20
        _ = try? await subject.pay(payment: usdtPayment("attempt-2"))
        _ = try? await subject.pay(payment: usdtPayment("attempt-2"))
        XCTAssertEqual(usdt.sent, ["quote"], "One attempt sends once")
    }

    func testAUsdtPaymentSendsExactlyTheReviewedQuoteOrNothing() async throws {
        let payee = "0x5aaeb6053f3e94c9b9a09f33669435e7ef1beaed"
        func quote(_ id: String, to recipient: String = payee, units: UInt64 = 1_000_000, fee: UInt64 = 20, expiresAt: UInt64 = 100) -> UsdtQuote {
            UsdtQuote(
                bridgeProvider: nil, id: id, recipient: recipient, destination: .arbitrum, amount: units, receivedAmount: units,
                maximumFee: fee, expiresAt: expiresAt
            )
        }
        let usdt = FakeUsdt()
        usdt.quotes = Dictionary(uniqueKeysWithValues: [
            quote("expired", expiresAt: 1), quote("another amount", units: 1_000_001), quote("above the cap", fee: 21),
            quote("another payee", to: "0x0000000000000000000000000000000000000002"), quote("reviewed"),
        ].map { ($0.id, $0) })
        let subject = PaykitWalletPaymentMethod(rails: rails, usdt: usdt, journal: journal, now: { 1000 })
        func pay(_ quoteId: String) async throws -> MethodOutcome {
            var plan = PaykitPaymentPlan.usdt(units: 1_000_000, feeCap: 20)
            plan.usdtQuoteId = quoteId
            rails.plan = plan
            return try await subject.pay(payment: MethodPayment(
                endpoint: PaykitUsdt.identifier, payload: payee, amount: PaykitUsdt.amount(units: 1_000_000), attemptId: "attempt-\(quoteId)",
                paymentReference: nil
            ))
        }

        for quoteId in ["unknown", "expired", "another amount", "above the cap", "another payee"] {
            let outcome = try await pay(quoteId)
            XCTAssertEqual(outcome, .failed, quoteId)
        }
        XCTAssertTrue(usdt.sent.isEmpty)

        _ = try? await pay("reviewed")
        XCTAssertEqual(usdt.sent, ["reviewed"])
        XCTAssertEqual(usdt.quoteRequests, 0, "No other quote takes its place")
        XCTAssertEqual(store.saved.last?.reviewedUsdtQuoteId, "reviewed")
    }

    func testAUsdtPaymentTransfersExactlyTheAmountItReports() async throws {
        let usdt = FakeUsdt()
        let subject = PaykitWalletPaymentMethod(rails: rails, usdt: usdt, journal: journal, now: { 1000 })
        rails.plan = .usdt(units: 1_000_000, feeCap: 20)

        for (index, units) in [UInt64(999_999), 1_000_001].enumerated() {
            usdt.quotedUnits = units
            let outcome = try await subject.pay(payment: MethodPayment(
                endpoint: PaykitUsdt.identifier, payload: "0x5aaeb6053f3e94c9b9a09f33669435e7ef1beaed",
                amount: PaykitUsdt.amount(units: 1_000_000), attemptId: "attempt-\(index)", paymentReference: nil
            ))
            XCTAssertEqual(outcome, .failed, "\(units) isn't the amount Paykit tells the payee")
        }
        XCTAssertTrue(usdt.sent.isEmpty)
        XCTAssertThrowsError(
            try subject.transfer(endpoint: PaykitUsdt.identifier, payload: "x", amount: Amount(asset: PaykitUsdt.asset, value: "1.0000001")),
            "A fraction of a unit can't be transferred, so it is never reported"
        )
    }

    /// Only the payee's rate says what a price in another asset is worth, and without one the payee can't credit a payment.
    func testAnAmountInDollarsIsNeitherTransferredNorPaidInAnotherAsset() async throws {
        let usdt = FakeUsdt()
        let subject = PaykitWalletPaymentMethod(rails: rails, usdt: usdt, journal: journal, now: { 1000 })
        let dollars = Amount(asset: "usd", value: "1")
        let endpoints: [(EndpointCandidate, PaykitPaymentPlan)] = [
            (
                EndpointCandidate(id: 1, identifier: PaykitUsdt.identifier, payload: "0x5aaeb6053f3e94c9b9a09f33669435e7ef1beaed"),
                .usdt(units: 1_000_000, feeCap: 20)
            ),
            (candidate(2, PaykitBitcoin.lightningBolt11), PaykitPaymentPlan(rail: .lightning, amountSats: 1500)),
            (candidate(3, p2wpkh), PaykitPaymentPlan(rail: .onchain, amountSats: 1500, satsPerVbyte: 2, savingsFeeCapSats: 300)),
        ]
        rails.balances = (1_000_000, 1_000_000)

        for (endpoint, plan) in endpoints {
            rails.plan = plan
            XCTAssertThrowsError(try subject.transfer(endpoint: endpoint.identifier, payload: endpoint.payload, amount: dollars), endpoint.identifier)
            do {
                _ = try await subject.pay(payment: MethodPayment(
                    endpoint: endpoint.identifier, payload: endpoint.payload, amount: dollars, attemptId: "attempt-\(endpoint.id)",
                    paymentReference: nil
                ))
                XCTFail("\(endpoint.identifier) was paid")
            } catch {
                guard case .NotSubmitted = error as? MethodError else { return XCTFail("\(endpoint.identifier): \(error)") }
            }
        }
        XCTAssertTrue(usdt.sent.isEmpty)
        XCTAssertTrue(rails.lightningSends.isEmpty)
        XCTAssertTrue(rails.onchainSends.isEmpty)
        XCTAssertTrue(store.saved.isEmpty)
    }

    func testAUsdtPaymentCancelledWhileQuotingFailsTheAttemptWithAMethodError() async throws {
        let usdt = FakeUsdt()
        // The paying task is cancelled while the quote is fetched, before anything is sent.
        usdt.quoteGate = { withUnsafeCurrentTask { $0?.cancel() } }
        let paykit = PaykitWalletPaymentMethod(rails: rails, usdt: usdt, journal: journal, now: { 1000 })
        let request = MethodPayment(
            endpoint: PaykitUsdt.identifier, payload: "0x5aaeb6053f3e94c9b9a09f33669435e7ef1beaed",
            amount: PaykitUsdt.amount(units: 1_000_000), attemptId: "attempt-1", paymentReference: nil
        )
        rails.plan = .usdt(units: 1_000_000, feeCap: 20)
        let paying = Task { try await paykit.pay(payment: request) }

        do {
            _ = try await paying.value
            XCTFail("A cancelled payment must not read as an outcome")
        } catch {
            XCTAssertEqual(error as? MethodError, .NotSubmitted(reason: "cancelled"))
        }
        XCTAssertTrue(usdt.sent.isEmpty)
        XCTAssertEqual(try journal.attempt("attempt-1")?.state, .failed)
    }

    func testAUsdtPaymentWithUsdtTurnedOffIsRefusedBeforeAnythingIsSaved() async throws {
        let usdt = FakeUsdt()
        let subject = PaykitWalletPaymentMethod(rails: rails, usdt: usdt, journal: journal, now: { 1000 })
        let payee = "0x5aaeb6053f3e94c9b9a09f33669435e7ef1beaed"
        let amount = PaykitUsdt.amount(units: 1_000_000)
        rails.plan = .usdt(units: 1_000_000, feeCap: 20)
        usdt.turnedOn = false

        let candidate = EndpointCandidate(id: 1, identifier: PaykitUsdt.identifier, payload: payee)
        let selected = try subject.selectEndpoints(candidates: [candidate], requestedAmount: amount)
        XCTAssertEqual(selected.payable, [])
        XCTAssertEqual(selected.undecided, [])

        let payment = MethodPayment(endpoint: PaykitUsdt.identifier, payload: payee, amount: amount, attemptId: "attempt-off", paymentReference: nil)
        do {
            _ = try await subject.pay(payment: payment)
            XCTFail("A USDT payment with USDT off is refused")
        } catch let MethodError.NotSubmitted(reason) {
            XCTAssertEqual(reason, "usdt is off")
        }
        XCTAssertTrue(usdt.sent.isEmpty)
        XCTAssertNil(try journal.attempt("attempt-off"), "Nothing is saved for a payment refused before it starts")

        // An attempt sent while USDT was on is answered from its record on a retry, never refused as unsent.
        let sentWhileOn = MethodPayment(
            endpoint: PaykitUsdt.identifier,
            payload: payee,
            amount: amount,
            attemptId: "attempt-on",
            paymentReference: nil
        )
        usdt.turnedOn = true
        _ = try? await subject.pay(payment: sentWhileOn)
        usdt.turnedOn = false
        let retried = try await subject.pay(payment: sentWhileOn)
        let lookedUp = try await subject.payment(attemptId: "attempt-on")
        XCTAssertEqual(retried, lookedUp)
        XCTAssertEqual(usdt.sent, ["quote"])
    }

    func testAUsdtLookupWhileThePayRunsAnswersPendingWithoutAskingTheRail() async throws {
        let usdt = FakeUsdt()
        let subject = PaykitWalletPaymentMethod(rails: rails, usdt: usdt, journal: journal, now: { 1000 })
        rails.plan = .usdt(units: 1_000_000, feeCap: 20)
        let (sending, sendingSink) = AsyncStream<Void>.makeStream()
        let (sendRelease, sendReleaseSink) = AsyncStream<Void>.makeStream()
        usdt.sendGate = {
            sendingSink.yield()
            for await _ in sendRelease {
                return
            }
        }
        let asked = OSAllocatedUnfairLock(initialState: 0)
        usdt.transferGate = { asked.withLock { $0 += 1 } }
        let original = Task {
            try await subject.pay(payment: MethodPayment(
                endpoint: PaykitUsdt.identifier, payload: "0x5aaeb6053f3e94c9b9a09f33669435e7ef1beaed",
                amount: PaykitUsdt.amount(units: 1_000_000), attemptId: "attempt-1", paymentReference: nil
            ))
        }
        for await _ in sending {
            break
        }

        let outcome = try await subject.payment(attemptId: "attempt-1")
        sendReleaseSink.yield()
        _ = try? await original.value

        XCTAssertEqual(outcome, .pending, "The pay is still sending")
        XCTAssertEqual(asked.withLock { $0 }, 0, "While a pay runs, a lookup reads no transfer")
        XCTAssertEqual(usdt.sent, ["quote"])
        XCTAssertNotEqual(try journal.attempt("attempt-1")?.state, .failed)
    }

    func testALookupThatReadTheAttemptBeforeThePaySavedAndSentItStaysPending() async throws {
        let usdt = FakeUsdt()
        rails.plan = .usdt(units: 1_000_000, feeCap: 20)
        let (quoting, quotingSink) = AsyncStream<Void>.makeStream()
        let (quoteRelease, quoteReleaseSink) = AsyncStream<Void>.makeStream()
        usdt.quoteGate = {
            quotingSink.yield()
            for await _ in quoteRelease {
                return
            }
        }
        let paid = DoneSignal()
        let subject = PaykitWalletPaymentMethod(rails: rails, usdt: usdt, journal: journal, now: { 1000 }, afterLookupRead: {
            // Between the lookup's journal read and anything after it, the pay saves its quote, sends and ends.
            quoteReleaseSink.yield()
            await paid.wait()
        })
        let original = Task {
            // Signalled whether the pay ends or throws, so a regression fails the test instead of hanging it.
            do {
                let outcome = try await subject.pay(payment: MethodPayment(
                    endpoint: PaykitUsdt.identifier, payload: "0x5aaeb6053f3e94c9b9a09f33669435e7ef1beaed",
                    amount: PaykitUsdt.amount(units: 1_000_000), attemptId: "attempt-1", paymentReference: nil
                ))
                await paid.done()
                return outcome
            } catch {
                await paid.done()
                throw error
            }
        }
        for await _ in quoting {
            break
        }

        let outcome = try await subject.payment(attemptId: "attempt-1")
        _ = try? await original.value

        XCTAssertEqual(usdt.sent, ["quote"])
        XCTAssertEqual(outcome, .pending, "Its copy has no quote, but the pay that saved one ran after the lookup began")
        XCTAssertNotEqual(try journal.attempt("attempt-1")?.state, .failed)
    }

    func testARouteAnswerForASendReplacedOrRemovedSinceSettlesNothing() throws {
        let suite = "PaykitRailOnchainSendsTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let sends = PaykitRailOnchainSends(defaults: defaults)
        let rails = PaykitLivePaymentRails(sends: sends)
        let spark = PaykitRailOnchainSend(route: .spark, address: address, sats: 1500, startedAt: 100, withdrawalKey: "key-1")
        let swap = PaykitRailOnchainSend(route: .swap, address: address, sats: 1500, startedAt: 200)
        try sends.save("replaced", swap)

        XCTAssertEqual(rails.settle(.sent(txid: txid), readFrom: spark, attemptId: "replaced"), .pending, "A swap replaced it")
        XCTAssertNil(sends.send("replaced")?.txid, "The answer is never written to the send that replaced it")
        XCTAssertEqual(rails.settle(.failed, readFrom: spark, attemptId: "removed"), .pending, "Its record is gone")

        XCTAssertEqual(rails.settle(.failed, readFrom: swap, attemptId: "replaced"), .failed)
        XCTAssertEqual(sends.send("replaced"), swap, "A status read answers a failure but never writes one")

        try sends.save("same", spark)
        XCTAssertEqual(rails.settle(.sent(txid: txid), readFrom: spark, attemptId: "same"), .sent(txid: txid))
        XCTAssertEqual(sends.send("same")?.txid, txid)
    }

    func testAUsdtAttemptClosedWhileItsQuoteArrivesKeepsNoQuoteAndSendsNothing() async throws {
        let usdt = FakeUsdt()
        rails.plan = .usdt(units: 1_000_000, feeCap: 20)
        let journal = try XCTUnwrap(journal)
        // A lookup closes the attempt while the pay waits for its quote.
        usdt.quoteGate = { _ = try? journal.update("attempt-1") { $0.state = .failed } }
        let subject = PaykitWalletPaymentMethod(rails: rails, usdt: usdt, journal: journal, now: { 1000 })

        let outcome = try await subject.pay(payment: MethodPayment(
            endpoint: PaykitUsdt.identifier, payload: "0x5aaeb6053f3e94c9b9a09f33669435e7ef1beaed",
            amount: PaykitUsdt.amount(units: 1_000_000), attemptId: "attempt-1", paymentReference: nil
        ))

        XCTAssertEqual(outcome, .failed)
        XCTAssertTrue(usdt.sent.isEmpty, "A closed attempt sends nothing")
        XCTAssertNil(try journal.attempt("attempt-1")?.usdtQuoteId, "A closed attempt keeps no quote")
    }

    func testAUsdtAttemptACrashLeftUnsentFailsWhenPaidAgain() async throws {
        let usdt = FakeUsdt()
        let subject = PaykitWalletPaymentMethod(rails: rails, usdt: usdt, journal: journal, now: { 1000 })
        let payee = "0x5aaeb6053f3e94c9b9a09f33669435e7ef1beaed"
        let amount = PaykitUsdt.amount(units: 1_000_000)
        _ = try journal.begin(PaykitMethodAttempt(
            attemptId: "attempt-1", endpoint: PaykitUsdt.identifier, payload: payee, amountValue: amount.value, rail: .usdt,
            createdAtMs: 500, usdtFeeCap: 20
        ))

        let outcome = try await subject.pay(payment: MethodPayment(
            endpoint: PaykitUsdt.identifier, payload: payee, amount: amount, attemptId: "attempt-1", paymentReference: nil
        ))

        XCTAssertEqual(outcome, .failed, "Only this call's own mark was open, and it sends nothing")
        XCTAssertTrue(usdt.sent.isEmpty)
    }

    func testAUsdtLookupFollowsItsTransfersState() async throws {
        let usdt = FakeUsdt()
        let subject = PaykitWalletPaymentMethod(rails: rails, usdt: usdt, journal: journal, now: { 1000 })
        let payee = "0x5aaeb6053f3e94c9b9a09f33669435e7ef1beaed"
        func sentAttempt(_ attemptId: String) throws {
            _ = try journal.begin(PaykitMethodAttempt(
                attemptId: attemptId, endpoint: PaykitUsdt.identifier, payload: payee,
                amountValue: PaykitUsdt.amount(units: 1_000_000).value, rail: .usdt, createdAtMs: 500, usdtFeeCap: 20,
                usdtPayer: PaykitTestIdentity.payerId, usdtPayee: PaykitTestIdentity.payeeId
            ))
            try journal.update(attemptId) { $0.usdtQuoteId = "quote" }
        }
        func transfer(_ status: UsdtTransferStatus) -> UsdtTransfer {
            UsdtTransfer(
                sender: nil, id: "quote", txHash: nil, userOperationHash: nil, bridgeGuid: nil, orchestra: nil, recipient: payee,
                destination: .arbitrum, amount: 1_000_000, receivedAmount: 1_000_000, fee: 20, isIncoming: false, status: status,
                timestamp: 1700
            )
        }

        for (index, status) in [UsdtTransferStatus.pending, .bridging, .bridgeNeedsAttention, .bridgeFailed].enumerated() {
            try sentAttempt("open-\(index)")
            usdt.storedTransfer = .some(transfer(status))
            let outcome = try await subject.payment(attemptId: "open-\(index)")
            XCTAssertEqual(outcome, .pending, "A transfer still \(status) is pending")
            XCTAssertEqual(try journal.attempt("open-\(index)")?.state, .submitting)
        }

        for (index, status) in [UsdtTransferStatus.failed, .replaced, .bridgeRefunded].enumerated() {
            try sentAttempt("closed-\(index)")
            usdt.storedTransfer = .some(transfer(status))
            let outcome = try await subject.payment(attemptId: "closed-\(index)")
            XCTAssertEqual(outcome, .failed, "A transfer that ended \(status) fails the attempt")
            XCTAssertEqual(try journal.attempt("closed-\(index)")?.state, .failed)
        }

        try sentAttempt("unstored")
        usdt.storedTransfer = .some(nil)
        let unstored = try await subject.payment(attemptId: "unstored")
        XCTAssertEqual(unstored, .failed, "A quote the wallet never stored was never sent")

        try sentAttempt("unread")
        usdt.storedTransfer = nil
        let unread = try await subject.payment(attemptId: "unread")
        XCTAssertEqual(unread, .pending, "A transfer that can't be read stays pending")

        try sentAttempt("confirmed")
        usdt.storedTransfer = .some(transfer(.confirmed))
        let unproven = try await subject.payment(attemptId: "confirmed")
        XCTAssertEqual(unproven, .pending, "A confirmed transfer is paid only with its proof")
        XCTAssertEqual(try journal.attempt("confirmed")?.state, .submitting)

        let proof = PaykitUsdt.Proof.fake(hash: txid)
        usdt.paymentProof = proof.core
        let paid = try await subject.payment(attemptId: "confirmed")
        XCTAssertEqual(paid, .paid(proofJson: proof.json, paidAtMs: 1_700_000))
        XCTAssertEqual(try journal.attempt("confirmed")?.state, .paid)
        XCTAssertEqual(try journal.attempt("confirmed")?.usdtProof, proof)
    }

    func testEveryUsdtTransferVerifiedForAnAttemptIsReportedWhateverPaykitIsAnswered() async throws {
        let usdt = FakeUsdt()
        let received = OSAllocatedUnfairLock<[String]>(initialState: [])
        let subject = PaykitWalletPaymentMethod(
            rails: rails, usdt: usdt, journal: journal, now: { 1000 },
            onUsdtReceived: { attemptId, proof, payment in
                XCTAssertEqual(proof.payer, PaykitTestIdentity.payer)
                XCTAssertEqual(proof.payee, PaykitTestIdentity.payee)
                received.withLock { $0.append("\(attemptId ?? "none") \(payment.transfer) \(payment.units) \(payment.receivedAtMs)") }
            }
        )
        let own = try await usdt.ownAddress()
        let proof = MethodProof(
            endpoint: PaykitUsdt.identifier, payload: nil, amount: PaykitUsdt.amount(units: 1_000_000), attemptId: "a",
            proofJson: PaykitUsdt.Proof.fake(hash: txid).json
        )
        func answer(recipient: String, units: UInt64) async throws -> UInt64? {
            usdt.verifiedPayment = UsdtVerifiedPayment(
                paymentId: "payment", transferId: "0xAB:17", sender: "0xpayer", recipient: recipient, amount: units, timestamp: 1700
            )
            return try await subject.verify(proof: proof)
        }

        let short = try await answer(recipient: own, units: 999_999)
        XCTAssertNil(short)
        XCTAssertEqual(received.withLock { $0 }, ["a 0xab:17 999999 1700000"], "The user sees an underpaid transfer too")

        let elsewhere = try await answer(recipient: "0x5aaeb6053f3e94c9b9a09f33669435e7ef1beaed", units: 1_000_000)
        XCTAssertNil(elsewhere)
        XCTAssertEqual(received.withLock { $0.count }, 1, "One to another address isn't ours")

        let full = try await answer(recipient: own, units: 1_000_000)
        XCTAssertEqual(full, 1_700_000)
        XCTAssertEqual(received.withLock { $0.last }, "a 0xab:17 1000000 1700000")
    }

    func testUsdtWithoutARequestTellsOnlyWhoPaid() async throws {
        let usdt = FakeUsdt()
        let told = OSAllocatedUnfairLock<[String]>(initialState: [])
        let subject = PaykitWalletPaymentMethod(
            rails: rails, usdt: usdt, journal: journal, now: { 1000 },
            onUsdtReceived: { attemptId, proof, payment in
                XCTAssertEqual(proof.payer, PaykitTestIdentity.payer)
                XCTAssertEqual(proof.payee, PaykitTestIdentity.payee)
                told.withLock { $0.append("\(attemptId ?? "none") \(payment.transfer)") }
            },
            onVerified: { attemptId, payments in told.withLock { $0.append("verified \(attemptId) \(payments[0])") } }
        )
        usdt.verifiedPayment = try await UsdtVerifiedPayment(
            paymentId: "payment", transferId: "0xAB:17", sender: "0xpayer", recipient: usdt.ownAddress(), amount: 1_000_000, timestamp: 1700
        )
        for (paidFor, expected) in [
            (PaidFor.unrequested, ["none 0xab:17"]), (.request, ["a 0xab:17", "verified a 0xab:17"]),
            (.billingPeriod, ["a 0xab:17", "verified a 0xab:17"]),
        ] {
            told.withLock { $0 = [] }
            var proof = MethodProof(
                endpoint: PaykitUsdt.identifier, payload: nil, amount: PaykitUsdt.amount(units: 1_000_000), attemptId: "a",
                proofJson: PaykitUsdt.Proof.fake(hash: txid).json
            )
            proof.paidFor = paidFor
            let paidAt = try await subject.verify(proof: proof)
            XCTAssertEqual(paidAt, 1_700_000)
            XCTAssertEqual(told.withLock { $0 }, expected, "\(paidFor)")
        }
    }

    /// The check of a payment can end after its wallet closed.
    func testTheContactOfAReceivedUsdtPaymentIsKeptOnlyWhileTheProfilePaidIsOnThisPhone() async throws {
        let usdt = FakeUsdt()
        usdt.verifiedPayment = try await UsdtVerifiedPayment(
            paymentId: "payment", transferId: "0xAB:17", sender: "0xpayer", recipient: usdt.ownAddress(), amount: 1_000_000, timestamp: 1700
        )
        var proof = MethodProof(
            endpoint: PaykitUsdt.identifier, payload: nil, amount: PaykitUsdt.amount(units: 1_000_000), attemptId: "a",
            proofJson: PaykitUsdt.Proof.fake(hash: txid).json
        )
        proof.paidFor = .unrequested
        let payer = try PaykitWalletContacts.publicKey(PaykitTestIdentity.payer)
        let kept = [PaykitTestIdentity.payee.hex: ["0xab:17": payer]]

        for (enrolled, expected) in [(PaykitTestIdentity.payee, kept), (Data(repeating: 4, count: 32), [:]), (nil, [:])] {
            let suite = "PaykitUsdtContactsTests-\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let contacts = PaykitUsdtContacts(defaults: defaults, identity: { enrolled })

            let method = PaykitWalletService.paymentMethod(usdt: usdt, usdtContacts: contacts, usdtRecordedBefore: { [] }, isWalletOpen: { false })
            let paidAt = try await method.verify(proof: proof)

            XCTAssertEqual(paidAt, 1_700_000)
            XCTAssertEqual(contacts.all(), expected, "\(enrolled?.hex ?? "wiped")")
        }
    }

    func testAUsdtTransferRecordedBeforeV02PaysNothingAgainAndAnyOtherPaysItsRequestEachTime() async throws {
        let usdt = FakeUsdt()
        usdt.verifiedPayment = try await UsdtVerifiedPayment(
            paymentId: "payment", transferId: "0xAB:17", sender: "0xpayer", recipient: usdt.ownAddress(), amount: 1_000_000, timestamp: 1700
        )
        let verified = OSAllocatedUnfairLock<[String]>(initialState: [])
        let told = OSAllocatedUnfairLock<[String?]>(initialState: [])
        // Nil while it can't be read.
        let recorded = OSAllocatedUnfairLock<Set<String>?>(initialState: ["42161:0x\(txid):3"])
        let subject = PaykitWalletPaymentMethod(
            rails: rails, usdt: usdt, journal: journal, now: { 1000 },
            onUsdtReceived: { attemptId, _, _ in told.withLock { $0.append(attemptId) } },
            onVerified: { attemptId, _ in verified.withLock { $0.append(attemptId) } },
            usdtRecordedBefore: {
                guard let transfers = recorded.withLock({ $0 }) else { throw CocoaError(.fileReadCorruptFile) }
                return transfers
            }
        )
        var proof = MethodProof(
            endpoint: PaykitUsdt.identifier, payload: nil, amount: PaykitUsdt.amount(units: 1_000_000), attemptId: "a",
            proofJson: PaykitUsdt.Proof.fake(hash: txid).json
        )

        for paidFor in [PaidFor.unrequested, .request] {
            proof.paidFor = paidFor
            let paidAt = try await subject.verify(proof: proof)
            XCTAssertNil(paidAt, "\(paidFor)")
        }
        XCTAssertEqual(verified.withLock { $0 }, [])

        recorded.withLock { $0 = nil }
        do {
            _ = try await subject.verify(proof: proof)
            XCTFail("Answered while nobody knows what was recorded")
        } catch MethodError.Unknown {}
        XCTAssertEqual(told.withLock { $0 }, [], "It would show with the new request")

        // Another transfer of the same transaction.
        recorded.withLock { $0 = ["42161:0x\(txid):2"] }
        for _ in 0 ..< 2 {
            let paidAt = try await subject.verify(proof: proof)
            XCTAssertEqual(paidAt, 1_700_000)
        }
        XCTAssertEqual(verified.withLock { $0 }, ["a", "a"])
        XCTAssertEqual(told.withLock { $0 }, ["a", "a"])
    }

    func testWhatWasRecordedBeforeV02IsAskedOfTheRecordsOnThisDeviceWhileTheBackupWasNotRead() async throws {
        let usdt = FakeUsdt()
        usdt.verifiedPayment = try await UsdtVerifiedPayment(
            paymentId: "payment", transferId: "0xAB:17", sender: "0xpayer", recipient: usdt.ownAddress(), amount: 1_000_000, timestamp: 1700
        )
        let suite = "PaykitUsdtRecordedBeforeTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let legacy = MemoryLegacyStorage()
        let isRestorePending = OSAllocatedUnfairLock(initialState: true)
        let method = PaykitWalletService.paymentMethod(
            usdt: usdt, usdtContacts: PaykitUsdtContacts(defaults: defaults, identity: { nil }),
            usdtRecordedBefore: {
                try LegacyPaykitWalletBackup.recordedUsdtTransfers(
                    storage: legacy.storage, isRestorePending: { isRestorePending.withLock { $0 } }
                )
            },
            isWalletOpen: { false }
        )
        var proof = MethodProof(
            endpoint: PaykitUsdt.identifier, payload: nil, amount: PaykitUsdt.amount(units: 1_000_000), attemptId: "a",
            proofJson: PaykitUsdt.Proof.fake(hash: txid).json
        )
        proof.paidFor = .unrequested

        do {
            _ = try await method.verify(proof: proof)
            XCTFail("Answered before the restore was finished")
        } catch MethodError.Unknown {}

        isRestorePending.withLock { $0 = false }
        func receipts(logIndex: Int) -> Data {
            Data(#"{"receipts":[{"paymentId":"42161:0x\#(txid):\#(logIndex)"}]}"#.utf8)
        }
        for local in [nil, receipts(logIndex: 2)] {
            legacy.usdtPayments = local
            let paidAt = try await method.verify(proof: proof)
            XCTAssertEqual(paidAt, 1_700_000)
        }

        legacy.usdtPayments = receipts(logIndex: 3)
        let paidAgainAt = try await method.verify(proof: proof)
        XCTAssertNil(paidAgainAt)
    }

    func testVerifyTellsWhatThePaymentItConfirmsIsKnownByAndNothingWhileItConfirmsNone() async throws {
        let usdt = FakeUsdt()
        let verified = OSAllocatedUnfairLock<[String: [String]]>(initialState: [:])
        let subject = PaykitWalletPaymentMethod(
            rails: rails, usdt: usdt, journal: journal, now: { 1000 },
            onVerified: { attemptId, payments in verified.withLock { $0[attemptId] = payments } }
        )
        let address = "bcrt1qw508d6qejxtdg4y5r3zarvary0c5xw7kygt080"
        let script = try XCTUnwrap(PaykitBitcoin.script(ofAddress: address))
        let lightning = PaykitBitcoin.Proof.lightning(preimage: String(repeating: "07", count: 32))
        let hash = try XCTUnwrap(lightning.settlementId?.hex)
        rails.setHash(hash, for: "lnbcrt-mine")
        let proofs = [
            MethodProof(
                endpoint: PaykitBitcoin.lightningBolt11, payload: "lnbcrt-mine", amount: PaykitBitcoin.amount(sats: 1500), attemptId: "lightning",
                proofJson: lightning.json
            ),
            MethodProof(
                endpoint: p2wpkh, payload: address, amount: PaykitBitcoin.amount(sats: 1500), attemptId: "onchain",
                proofJson: PaykitBitcoin.Proof.onchain(script: script, txid: nil).json
            ),
            MethodProof(
                endpoint: PaykitUsdt.identifier, payload: nil, amount: PaykitUsdt.amount(units: 1_000_000), attemptId: "usdt",
                proofJson: PaykitUsdt.Proof.fake(hash: txid).json
            ),
        ]
        func pay(units: UInt64) async throws {
            usdt.verifiedPayment = try await UsdtVerifiedPayment(
                paymentId: "payment", transferId: "0xAB:17", sender: "0xpayer", recipient: usdt.ownAddress(), amount: units, timestamp: 1700
            )
        }

        try await pay(units: 999_999)
        for proof in proofs {
            let answer = try await subject.verify(proof: proof)
            XCTAssertNil(answer)
        }
        XCTAssertEqual(verified.withLock { $0 }, [:])

        rails.setReceivedLightning(hash, at: 1)
        rails.setReceivedOnchain(address: address, paidSats: 1500, at: 1)
        try await pay(units: 1_000_000)
        for proof in proofs {
            let answer = try await subject.verify(proof: proof)
            XCTAssertNotNil(answer)
        }
        XCTAssertEqual(verified.withLock { $0 }, ["lightning": [hash], "onchain": ["aa"], "usdt": ["0xab:17"]])

        // No receipt is sent for a payment without a request.
        verified.withLock { $0 = [:] }
        for var proof in proofs {
            proof.paidFor = .unrequested
            let answer = try await subject.verify(proof: proof)
            XCTAssertNotNil(answer)
        }
        XCTAssertEqual(verified.withLock { $0 }, [:])
    }

    func testAUsdtProofVerifiesOnlyAPaymentToThisWalletOfTheFullAmount() async throws {
        let usdt = FakeUsdt()
        let subject = PaykitWalletPaymentMethod(rails: rails, usdt: usdt, journal: journal, now: { 1000 })
        let own = try await usdt.ownAddress()
        func proof(payload: String? = nil, json: Data? = nil) -> MethodProof {
            MethodProof(
                endpoint: PaykitUsdt.identifier, payload: payload, amount: PaykitUsdt.amount(units: 1_000_000), attemptId: "a",
                proofJson: json ?? PaykitUsdt.Proof.fake(hash: txid).json
            )
        }
        func verified(recipient: String, amount: UInt64) -> UsdtVerifiedPayment {
            UsdtVerifiedPayment(
                paymentId: "payment",
                transferId: "transfer",
                sender: "0xpayer",
                recipient: recipient,
                amount: amount,
                timestamp: 1700
            )
        }

        let unverified = try await subject.verify(proof: proof())
        XCTAssertNil(unverified, "A proof the wallet can't verify is refused")

        usdt.verifiedPayment = verified(recipient: own.uppercased(), amount: 1_000_000)
        let accepted = try await subject.verify(proof: proof())
        XCTAssertEqual(accepted, 1_700_000, "The recipient matches in any case")

        let toAnotherEndpoint = try await subject.verify(proof: proof(payload: "0x5aaeb6053f3e94c9b9a09f33669435e7ef1beaed"))
        XCTAssertNil(toAnotherEndpoint, "A proof for an endpoint that isn't this wallet's is refused")

        let malformed = try await subject.verify(proof: proof(json: Data("{}".utf8)))
        XCTAssertNil(malformed)

        var fromAnother = proof()
        fromAnother.payer = PaykitTestIdentity.payee
        var toAnother = proof()
        toAnother.payee = PaykitTestIdentity.payer
        for foreign in [fromAnother, toAnother] {
            let answer = try await subject.verify(proof: foreign)
            XCTAssertNil(answer, "A proof signed for another payer or payee is refused")
        }

        usdt.verifiedPayment = verified(recipient: own, amount: 999_999)
        let short = try await subject.verify(proof: proof())
        XCTAssertNil(short, "A payment below the proof's amount is refused")

        usdt.verifiedPayment = verified(recipient: "0x5aaeb6053f3e94c9b9a09f33669435e7ef1beaed", amount: 1_000_000)
        let elsewhere = try await subject.verify(proof: proof())
        XCTAssertNil(elsewhere, "A payment to another address is refused")

        usdt.verifiedPayment = verified(recipient: own, amount: 1_000_000)
        usdt.failVerifies(with: UsdtError.InvalidPaymentProof)
        let wrong = try await subject.verify(proof: proof())
        XCTAssertNil(wrong, "A wrong proof is no payment")

        usdt.failVerifies(with: Unanswered())
        do {
            _ = try await subject.verify(proof: proof())
            XCTFail("A chain out of reach doesn't say that nothing arrived")
        } catch MethodError.Unknown {}

        usdt.failVerifies(with: CancellationError())
        do {
            _ = try await subject.verify(proof: proof())
            XCTFail("A cancelled verification is rethrown")
        } catch is CancellationError {}
    }

    func testAUsdtPaymentIsSignedForThePayerAndThePayeeSavedBeforeItIsSent() async throws {
        let usdt = FakeUsdt()
        rails.plan = .usdt(units: 1_000_000, feeCap: 20)
        let journal = try XCTUnwrap(journal)
        let savedAtSend = OSAllocatedUnfairLock<PaykitMethodAttempt?>(initialState: nil)
        usdt.sendGate = {
            let saved = try? journal.attempt("attempt-1")
            savedAtSend.withLock { $0 = saved }
        }
        let subject = PaykitWalletPaymentMethod(rails: rails, usdt: usdt, journal: journal, now: { 1000 })
        let recipient = "0x5aaeb6053f3e94c9b9a09f33669435e7ef1beaed"
        let payment = MethodPayment(
            endpoint: PaykitUsdt.identifier, payload: recipient, amount: PaykitUsdt.amount(units: 1_000_000), attemptId: "attempt-1",
            paymentReference: nil
        )

        let sent = try await subject.pay(payment: payment)
        XCTAssertEqual(sent, .pending)
        XCTAssertEqual(savedAtSend.withLock { $0?.usdtPayer }, PaykitTestIdentity.payerId)
        XCTAssertEqual(savedAtSend.withLock { $0?.usdtPayee }, PaykitTestIdentity.payeeId)

        let proof = PaykitUsdt.Proof.fake(hash: txid)
        usdt.paymentProof = proof.core
        usdt.storedTransfer = .some(UsdtTransfer(
            sender: nil, id: "quote", txHash: nil, userOperationHash: nil, bridgeGuid: nil, orchestra: nil, recipient: recipient,
            destination: .arbitrum, amount: 1_000_000, receivedAmount: 1_000_000, fee: 20, isIncoming: false, status: .confirmed,
            timestamp: 1700
        ))
        let paid = try await subject.payment(attemptId: "attempt-1")
        XCTAssertEqual(paid, .paid(proofJson: proof.json, paidAtMs: 1_700_000), "Only a proof signed for these two is given")
    }

    func testARequestOrAPeriodMayBePaidMoreInUsdtButAPaymentWithoutARequestIsExactlyItsAmount() async throws {
        let usdt = FakeUsdt()
        let subject = PaykitWalletPaymentMethod(rails: rails, usdt: usdt, journal: journal, now: { 1000 })
        let own = try await usdt.ownAddress()
        func answer(_ paidFor: PaidFor, paying units: UInt64) async throws -> UInt64? {
            usdt.verifiedPayment = UsdtVerifiedPayment(
                paymentId: "payment", transferId: "transfer", sender: "0xpayer", recipient: own, amount: units, timestamp: 1700
            )
            var proof = MethodProof(
                endpoint: PaykitUsdt.identifier, payload: nil, amount: PaykitUsdt.amount(units: 1_000_000), attemptId: "a",
                proofJson: PaykitUsdt.Proof.fake(hash: txid).json
            )
            proof.paidFor = paidFor
            return try await subject.verify(proof: proof)
        }

        for (paidFor, takesMore) in [(PaidFor.request, true), (.billingPeriod, true), (.unrequested, false)] {
            let (less, exact, more) = try await (
                answer(paidFor, paying: 999_999), answer(paidFor, paying: 1_000_000), answer(paidFor, paying: 1_000_001)
            )
            XCTAssertNil(less, "\(paidFor)")
            XCTAssertNotNil(exact, "\(paidFor)")
            XCTAssertEqual(more != nil, takesMore, "\(paidFor)")
        }
    }

    func testVerifyConfirmsNoUsdtPaymentOfZero() async throws {
        let usdt = FakeUsdt()
        let subject = PaykitWalletPaymentMethod(rails: rails, usdt: usdt, journal: journal, now: { 1000 })
        let own = try await usdt.ownAddress()
        for paidFor in [PaidFor.request, .billingPeriod, .unrequested] {
            for units: UInt64 in [0, 1_000_000] {
                usdt.verifiedPayment = UsdtVerifiedPayment(
                    paymentId: "payment", transferId: "transfer", sender: "0xpayer", recipient: own, amount: units, timestamp: 1700
                )
                var proof = MethodProof(
                    endpoint: PaykitUsdt.identifier, payload: nil, amount: PaykitUsdt.amount(units: 0), attemptId: "a",
                    proofJson: PaykitUsdt.Proof.fake(hash: txid).json
                )
                proof.paidFor = paidFor
                let answer = try await subject.verify(proof: proof)
                XCTAssertNil(answer, "\(paidFor), a transfer of \(units)")
            }
        }
    }

    func testOnlyUsdtSaysWhoPaidAndThatIsWhoSignedTheProof() async throws {
        let subject = PaykitWalletPaymentMethod(rails: rails, usdt: FakeUsdt(), journal: journal, now: { 1000 })
        let stating = PaykitWakePaymentMethod.endpoints(includesUsdt: true).filter(\.statesPayer).map(\.identifier)
        let usdt = MethodProof(
            endpoint: PaykitUsdt.identifier, payload: nil, amount: PaykitUsdt.amount(units: 1_000_000), attemptId: "a",
            proofJson: PaykitUsdt.Proof.fake(hash: txid).json
        )
        let onchain = MethodProof(
            endpoint: p2wpkh, payload: address, amount: PaykitBitcoin.amount(sats: 1500), attemptId: "a", proofJson: onchainProof()
        )

        let bySender = try await subject.paidBy(proof: usdt, sender: PaykitTestIdentity.payer)
        let byAnother = try await subject.paidBy(proof: usdt, sender: PaykitTestIdentity.payee)

        XCTAssertEqual(stating, [PaykitUsdt.identifier])
        XCTAssertTrue(bySender)
        XCTAssertFalse(byAnother)
        do {
            _ = try await subject.paidBy(proof: onchain, sender: PaykitTestIdentity.payer)
            XCTFail("A no drops a proof for good, so an endpoint that doesn't show who paid gives no answer")
        } catch MethodError.Unknown {}
    }

    // MARK: On-chain

    func testASwapHoldPaymentShowsTheDeliveredAmountTheSwapFeeAndTheNote() async throws {
        for (written, note) in [("Lunch", "Lunch"), ("", nil), (nil, nil)] {
            rails.plan = PaykitPaymentPlan(rail: .onchain, amountSats: 1500, note: written)
            let attemptId = "attempt-\(written ?? "without a request")"
            _ = try await method().pay(payment: payment(p2wpkh, payload: address, attemptId: attemptId))
            let attempt = try XCTUnwrap(store.saved.first { $0.attemptId == attemptId })
            XCTAssertEqual(attempt.note, note)
        }

        let suite = "PaykitRailOnchainSendsTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let sends = PaykitRailOnchainSends(defaults: defaults)
        try sends.save("swap", PaykitRailOnchainSend(
            route: .swap, address: address, sats: 20000, startedAt: 1, swapId: "s1", holdHash: "abcd"
        ))
        XCTAssertEqual(sends.swap(holdHash: "ABCD")?.attemptId, "swap")
        XCTAssertNil(sends.swap(holdHash: "ef01"))

        let hold = LightningActivity(
            walletId: WalletScope.default, id: "abcd", txType: .sent, status: .succeeded, value: 20986, fee: 2,
            invoice: "lnbcrt1", message: "pubky-swap reverse 1", timestamp: 1, preimage: nil, contact: nil, createdAt: 1,
            updatedAt: 1, seenAt: nil
        )
        let shown = PaykitSwapHold(deliveredSats: 20000, note: "Lunch").shown(hold)
        XCTAssertEqual(shown.value, 20000)
        XCTAssertEqual(shown.fee, 988, "The swap's cost joins the routing fee")
        XCTAssertEqual(shown.message, "Lunch")
        let overpaid = PaykitSwapHold(deliveredSats: 30000, note: "").shown(hold)
        XCTAssertEqual(overpaid.value, 20986, "A hold payment never shows more delivered than it paid")
        XCTAssertEqual(overpaid.fee, 2)
    }

    func testAnOnchainPaymentWithoutAReviewedFeeRateIsNeverSent() async throws {
        rails.plan = PaykitPaymentPlan(rail: .onchain, amountSats: 1500)

        let outcome = try await method().pay(payment: payment(p2wpkh, payload: address))

        XCTAssertEqual(outcome, .failed)
        XCTAssertTrue(rails.onchainSends.isEmpty)
        XCTAssertEqual(store.saved.first?.state, .failed)
    }

    func testASpendingPaymentWithoutAReviewedFeeCapIsNeverSent() async throws {
        rails.plan = PaykitPaymentPlan(rail: .onchain, amountSats: 1500, satsPerVbyte: 2, viaSpending: true)
        rails.onchainResult = .success(txid)

        let outcome = try await method().pay(payment: payment(p2wpkh, payload: address))

        XCTAssertEqual(outcome, .failed, "A fee rate alone caps nothing a Spark or swap send pays")
        XCTAssertTrue(rails.onchainSends.isEmpty)
    }

    func testASavingsPaymentWithoutAReviewedFeeIsNeverSentAndOneWithItSendsUnderIt() async throws {
        rails.plan = PaykitPaymentPlan(rail: .onchain, amountSats: 1500, satsPerVbyte: 2)
        let unreviewed = try await method().pay(payment: payment(p2wpkh, payload: address))
        XCTAssertEqual(unreviewed, .failed, "A fee rate alone shows no fee the payment keeps to")
        XCTAssertTrue(rails.onchainSends.isEmpty)

        rails.plan = PaykitPaymentPlan(rail: .onchain, amountSats: 1500, satsPerVbyte: 2, savingsFeeCapSats: 444)
        rails.onchainResult = .success(txid)
        _ = try await method().pay(payment: payment(p2wpkh, payload: address, attemptId: "attempt-2"))
        XCTAssertEqual(rails.onchainSends.map(\.maxFeeSats), [444])
        XCTAssertEqual(rails.onchainSends.map(\.viaSpending), [false])
    }

    func testAnOnchainPaymentOfAFractionOfASatSendsTheRoundedUpSatsTheReviewShowedOrNothing() async throws {
        let signed = PaykitSignedTransaction.paying([(address, UInt64(1501))])
        rails.onchainResult = .success(txid)
        func pay(_ plan: PaykitPaymentPlan, attemptId: String) async throws -> MethodOutcome {
            rails.plan = plan
            return try await method().pay(payment: MethodPayment(
                endpoint: p2wpkh, payload: address, amount: Amount(asset: PaykitBitcoin.asset, value: "0.00001500001"),
                attemptId: attemptId, paymentReference: nil
            ))
        }

        do {
            _ = try await pay(
                PaykitPaymentPlan(rail: .onchain, amountSats: 1500, satsPerVbyte: 2, savingsFeeCapSats: 500, paysFor: "request-1"),
                attemptId: "attempt-1"
            )
            XCTFail("A sat the review didn't show is never sent")
        } catch let MethodError.NotSubmitted(reason) {
            XCTAssertEqual(reason, "amount differs from the review")
        }
        XCTAssertTrue(rails.onchainSends.isEmpty)

        let sent = try await pay(
            PaykitPaymentPlan(rail: .onchain, amountSats: 1501, satsPerVbyte: 2, savingsFeeCapSats: 500, paysFor: "request-1"),
            attemptId: "attempt-2"
        )
        XCTAssertEqual(sent, .paid(proofJson: onchainProof(txid: txid), paidAtMs: nil))
        XCTAssertEqual(rails.onchainSends.map(\.sats), [1501])

        _ = try await pay(PaykitPaymentPlan(rail: .onchain, amountSats: 1501, signedTransaction: signed), attemptId: "attempt-3")
        XCTAssertEqual(rails.signedSends, [signed], "A hardware wallet signed for the same sats")
    }

    func testAnOnchainPaymentCancelledBeforeItSendsFailsTheAttemptWithAMethodError() async throws {
        rails.plan = PaykitPaymentPlan(rail: .onchain, amountSats: 1500, satsPerVbyte: 7, viaSpending: true, spendingFeeCapSats: 300)
        rails.onchainResult = .success(txid)
        let paykit = method()
        let request = payment(p2wpkh, payload: address)
        // Cancelled before the rail is reached: nothing is handed to it.
        let paying = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await paykit.pay(payment: request)
        }
        do {
            _ = try await paying.value
            XCTFail("A cancelled payment must not read as an outcome")
        } catch {
            XCTAssertEqual(error as? MethodError, .NotSubmitted(reason: "cancelled"))
        }
        XCTAssertTrue(rails.onchainSends.isEmpty)
        XCTAssertEqual(try journal.attempt("attempt-1")?.state, .failed)

        // The swap route stopped by a wallet wipe sent nothing and says it was cancelled, while the task runs on.
        rails.onchainResult = .failure(PaykitRailError.notSent("cancelled"))
        do {
            _ = try await paykit.pay(payment: payment(p2wpkh, payload: address, attemptId: "attempt-2"))
            XCTFail("A cancelled payment must not read as an outcome")
        } catch {
            XCTAssertEqual(error as? MethodError, .NotSubmitted(reason: "cancelled"))
        }
        XCTAssertEqual(try journal.attempt("attempt-2")?.state, .failed)
    }

    func testAnOnchainPaymentSendsTheReviewedPlanAndProvesItsTxid() async throws {
        rails.plan = PaykitPaymentPlan(rail: .onchain, amountSats: 1500, satsPerVbyte: 7, viaSpending: true, spendingFeeCapSats: 300)
        rails.onchainResult = .success(txid)

        let outcome = try await method().pay(payment: payment(p2wpkh, payload: address))

        XCTAssertEqual(outcome, .paid(proofJson: onchainProof(txid: txid), paidAtMs: nil))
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

    func testASwapReachesTheRailWithTheReviewedProvider() async throws {
        rails.plan = PaykitPaymentPlan(
            rail: .onchain, amountSats: 1500, viaSpending: true, spendingFeeCapSats: 300, swapProvider: "provider"
        )
        rails.onchainResult = .success(txid)

        _ = try await method().pay(payment: payment(p2wpkh, payload: address))

        let send = try XCTUnwrap(rails.onchainSends.first)
        XCTAssertEqual(send.swapProvider, "provider")
        XCTAssertEqual(send.maxFeeSats, 300)
        XCTAssertEqual(send.journaled?.swapProvider, "provider", "A payment picked up after a restart keeps to it too")
    }

    func testAnOnchainSendNothingLeftFailsAndAnUnansweredOneIsLookedUpByItsKeyOnly() async throws {
        rails.plan = PaykitPaymentPlan(rail: .onchain, amountSats: 1500, satsPerVbyte: 2, savingsFeeCapSats: 500)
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
        XCTAssertEqual(found, .paid(proofJson: onchainProof(txid: txid), paidAtMs: nil))
        XCTAssertEqual(rails.onchainSends.count, 2)
    }

    /// Its rail has no record of such a send, which alone proves nothing.
    func testAnOnchainPaymentTheAppEndedInBeforeItsRailWasAskedNeverSent() async throws {
        rails.plan = savingsPlan { _ in }
        rails.onchainResult = .failure(Unanswered())
        _ = try? await method().pay(payment: payment(p2wpkh, payload: address))
        let begun = try XCTUnwrap(store.history.first)
        let asked = try [XCTUnwrap(rails.onchainSends.first?.journaled)]
        var older = begun
        older[0].isOnchainSendAsked = nil

        for (attempts, outcome, name) in [
            (begun, MethodOutcome.failed, "ended before"), (asked, .pending, "ended while it was asked"),
            (older, .pending, "begun by an older version"),
        ] {
            let journal = PaykitMethodJournal(store: PaykitMemoryJournalStore(attempts))
            let relaunched = PaykitWalletPaymentMethod(rails: rails, usdt: FakeUsdt(), journal: journal, now: { 1000 })
            let found = try await relaunched.payment(attemptId: "attempt-1")
            XCTAssertEqual(found, outcome, name)
        }
        XCTAssertEqual(rails.onchainSends.count, 1)
    }

    func testAnOnchainPayWhoseAttemptCantBeSavedBeforeTheSendSendsNothing() async {
        let signed = PaykitSignedTransaction.paying([(address, 1500)])
        for change in [PaykitMemoryJournalStore.LaterLoads.fail, .empty] {
            for plan in [savingsPlan { _ in }, savingsPlan { $0.signedTransaction = signed }] {
                store = PaykitMemoryJournalStore()
                journal = PaykitMethodJournal(store: store)
                rails.plan = plan
                rails.onchainResult = .success(txid)
                // The pay begins the attempt; then a full disk, or a reset, comes before the send is recorded.
                store.makeLoads(change, after: 1)

                let outcome = try? await method().pay(payment: payment(p2wpkh, payload: address))

                XCTAssertEqual(outcome, change == .empty ? .failed : nil)
            }
        }
        XCTAssertTrue(rails.onchainSends.isEmpty && rails.signedSends.isEmpty)
    }

    func testAnOnchainSendUnderWayIsPending() async throws {
        rails.plan = PaykitPaymentPlan(rail: .onchain, amountSats: 1500, satsPerVbyte: 2, savingsFeeCapSats: 500)
        rails.onchainResult = .failure(PaykitRailInDoubt())

        let outcome = try await method().pay(payment: payment(p2wpkh, payload: address))

        XCTAssertEqual(outcome, .pending, "A swap's paid hold invoice or a Spark withdrawal without its txid yet is on its way")
        XCTAssertNotEqual(try journal.attempt("attempt-1")?.state, .failed)
    }

    func testAnAttemptACrashLeftBeforeItsHashOrSendFailsAsNeverSent() async throws {
        _ = try journal.begin(PaykitMethodAttempt(
            attemptId: "attempt-1", endpoint: PaykitBitcoin.lightningBolt11, payload: "lnbcrt1", amountValue: "0.000015",
            rail: .lightning, createdAtMs: 500
        ))
        _ = try journal.begin(PaykitMethodAttempt(
            attemptId: "attempt-2", endpoint: p2wpkh, payload: address, amountValue: "0.000015", rail: .onchain, createdAtMs: 500,
            satsPerVbyte: 2
        ))
        rails.onchainLookup = .unsent

        let lightning = try await method().payment(attemptId: "attempt-1")
        let onchain = try await method().payment(attemptId: "attempt-2")

        XCTAssertEqual(lightning, .failed)
        XCTAssertEqual(onchain, .failed)
        XCTAssertTrue(rails.lightningSends.isEmpty)
        XCTAssertTrue(rails.onchainSends.isEmpty)
    }

    func testARepeatWhileTheOriginalStillSendsLeavesItOpen() async throws {
        rails.plan = PaykitPaymentPlan(rail: .onchain, amountSats: 1500, satsPerVbyte: 2, savingsFeeCapSats: 500)
        rails.onchainResult = .success(txid)
        rails.onchainLookup = .unsent
        let (started, startedSink) = AsyncStream<Void>.makeStream()
        let (release, releaseSink) = AsyncStream<Void>.makeStream()
        rails.onchainGate = {
            startedSink.yield()
            for await _ in release {
                return
            }
        }
        let subject = method()
        let original = Task { try await subject.pay(payment: payment(p2wpkh, payload: address)) }
        for await _ in started {
            break
        }

        let repeated = try await subject.pay(payment: payment(p2wpkh, payload: address))
        let lookup = try await subject.payment(attemptId: "attempt-1")
        XCTAssertEqual(repeated, .pending, "The original may still send")
        XCTAssertEqual(lookup, .pending, "The repeat's own mark ended without clearing the original's")

        releaseSink.yield()
        let paid = try await original.value
        XCTAssertEqual(paid, .paid(proofJson: onchainProof(txid: txid), paidAtMs: nil))
        XCTAssertEqual(rails.onchainSends.count, 1)
    }

    func testAnOnchainLookupWhileThePayRunsAnswersPendingWithoutAskingTheRail() async throws {
        rails.plan = PaykitPaymentPlan(rail: .onchain, amountSats: 1500, satsPerVbyte: 2, savingsFeeCapSats: 500)
        rails.onchainResult = .failure(PaykitRailInDoubt())
        rails.onchainLookup = .failed
        let (started, startedSink) = AsyncStream<Void>.makeStream()
        let (release, releaseSink) = AsyncStream<Void>.makeStream()
        rails.onchainGate = {
            startedSink.yield()
            for await _ in release {
                return
            }
        }
        let asked = OSAllocatedUnfairLock(initialState: 0)
        rails.onchainLookupGate = { asked.withLock { $0 += 1 } }
        let subject = method()
        let original = Task { try await subject.pay(payment: payment(p2wpkh, payload: address)) }
        for await _ in started {
            break
        }

        let lookup = try await subject.payment(attemptId: "attempt-1")
        releaseSink.yield()
        _ = try? await original.value

        XCTAssertEqual(lookup, .pending, "A Spark withdrawal may still be preparing, so the lookup reads nothing yet")
        XCTAssertEqual(asked.withLock { $0 }, 0, "While a pay runs, a lookup asks no route")
        XCTAssertNotEqual(try journal.attempt("attempt-1")?.state, .failed)
    }

    func testALightningPayThatCannotSaveOrReadTheJournalAfterItsSendAnswersPending() async throws {
        for later in [PaykitMemoryJournalStore.LaterLoads.fail, .empty] {
            setUpJournal()
            rails.setHash(preimageHash, for: "lnbcrt1")
            rails.lightningPaymentStatus = PaykitRailPayment(status: .failed, preimage: nil, timestampMs: nil)
            let store = try XCTUnwrap(store)
            // Once the send went out, the journal fails or loses the attempt, and the pay is cancelled during its first wait.
            rails.lightningGate = {
                store.makeLoads(later, after: 0)
                withUnsafeCurrentTask { $0?.cancel() }
            }
            let subject = method()

            let lightningPayment = payment(PaykitBitcoin.lightningBolt11, payload: "lnbcrt1")
            let outcome = try await Task { try await subject.pay(payment: lightningPayment) }.value

            XCTAssertEqual(outcome, .pending, "\(later): the send went out, so the journal after it leaves it pending, not an error")
            XCTAssertEqual(rails.lightningSends.count, 1)
        }
    }

    func testARepeatPayWhoseJournalReadFailsOrFindsNothingAnswersPending() async throws {
        for later in [PaykitMemoryJournalStore.LaterLoads.fail, .empty] {
            setUpJournal()
            rails.plan = PaykitPaymentPlan(rail: .onchain, amountSats: 1500, satsPerVbyte: 2, savingsFeeCapSats: 500)
            rails.onchainResult = .failure(PaykitRailInDoubt())
            let subject = method()
            _ = try? await subject.pay(payment: payment(p2wpkh, payload: address))
            let store = try XCTUnwrap(store)
            rails.onchainLookup = .sent(txid: txid)
            let asked = OSAllocatedUnfairLock(initialState: 0)
            rails.onchainLookupGate = { asked.withLock { $0 += 1 } }
            // The repeat finds the attempt as it begins; its lookup's read then fails or finds nothing.
            store.makeLoads(later, after: 1)

            let repeated = try await subject.pay(payment: payment(p2wpkh, payload: address))

            XCTAssertEqual(repeated, .pending, "\(later)")
            XCTAssertEqual(asked.withLock { $0 }, 0, "\(later): the rail is never asked without the attempt's journal copy")
            XCTAssertEqual(rails.onchainSends.count, 1)
        }
    }

    func testAnOnchainPayWhoseJournalFailsAfterTheBroadcastAnswersPending() async throws {
        rails.plan = PaykitPaymentPlan(rail: .onchain, amountSats: 1500, satsPerVbyte: 2, savingsFeeCapSats: 500)
        rails.onchainResult = .success(txid)
        let store = try XCTUnwrap(store)
        rails.onchainGate = { store.makeLoads(.fail, after: 0) }

        let outcome = try await method().pay(payment: payment(p2wpkh, payload: address))

        XCTAssertEqual(outcome, .pending, "The transaction went out, so a journal that can't record it leaves it pending")
        XCTAssertEqual(rails.onchainSends.count, 1)
    }

    func testALightningPayWhoseAttemptIsGoneBeforeTheSendSendsNothing() async throws {
        rails.setHash(preimageHash, for: "lnbcrt1")
        let store = try XCTUnwrap(store)
        // The pay begins the attempt; a reset then removes it before the send is recorded.
        store.makeLoads(.empty, after: 1)

        let outcome = try await method().pay(payment: payment(PaykitBitcoin.lightningBolt11, payload: "lnbcrt1"))

        XCTAssertEqual(outcome, .failed)
        XCTAssertTrue(rails.lightningSends.isEmpty, "Nothing is sent for an attempt the journal no longer holds")
    }

    func testALightningAttemptClosedBeforeItsSendTakesNoPlaceAmongTheInvoicesSenders() async throws {
        store = PaykitMemoryJournalStore([PaykitMethodAttempt(
            attemptId: "attempt-0", endpoint: PaykitBitcoin.lightningBolt11, payload: "lnbcrt1", amountValue: "0.000015",
            rail: .lightning, createdAtMs: 500, paymentHash: preimageHash, lightningSendOrder: 0, nodeRecordMsBefore: 0,
            lightningSentOn: .ldk
        )])
        journal = PaykitMethodJournal(store: store)
        rails = FakeRails(journal: journal)
        rails.setHash(preimageHash, for: "lnbcrt1")
        let journal = try XCTUnwrap(journal)
        // A lookup closes the new attempt while its pay reads Spark's count, before the send is recorded.
        rails.sparkAttemptsGate = { _ = try? journal.update("attempt-1") { $0.state = .failed } }

        let outcome = try await method().pay(payment: payment(PaykitBitcoin.lightningBolt11, payload: "lnbcrt1"))

        XCTAssertEqual(outcome, .failed)
        XCTAssertTrue(rails.lightningSends.isEmpty, "A closed attempt sends nothing")
        let closed = try XCTUnwrap(journal.attempt("attempt-1"))
        XCTAssertNil(closed.paymentHash)
        XCTAssertNil(closed.lightningSendOrder, "It takes no place among the invoice's senders")
        let earlier = try XCTUnwrap(journal.attempt("attempt-0"))
        XCTAssertTrue(try journal.isLatestLightningSender(earlier), "The earlier sender keeps the invoice's last place")
    }

    func testAPayThatBeganAfterTheLookupsJournalReadStopsItsRailQuery() async throws {
        rails.plan = PaykitPaymentPlan(rail: .onchain, amountSats: 1500, satsPerVbyte: 2, savingsFeeCapSats: 500)
        rails.onchainResult = .failure(PaykitRailInDoubt())
        _ = try? await method().pay(payment: payment(p2wpkh, payload: address))
        rails.onchainLookup = .pending
        let asked = OSAllocatedUnfairLock(initialState: 0)
        rails.onchainLookupGate = { asked.withLock { $0 += 1 } }
        let repeatPayment = payment(p2wpkh, payload: address)
        let subjectBox = OSAllocatedUnfairLock<PaykitWalletPaymentMethod?>(initialState: nil)
        let subject = PaykitWalletPaymentMethod(
            rails: rails, usdt: PaykitUsdtLiveRail(manager: { nil }), journal: journal, now: { 1000 },
            afterLookupRead: {
                // A repeat pay runs between this lookup's journal read and its rail query.
                guard let subject = subjectBox.withLock({ $0 }) else { return }
                subjectBox.withLock { $0 = nil }
                _ = try? await subject.pay(payment: repeatPayment)
            }
        )
        subjectBox.withLock { $0 = subject }

        let outcome = try await subject.payment(attemptId: "attempt-1")

        XCTAssertEqual(outcome, .pending)
        XCTAssertEqual(asked.withLock { $0 }, 1, "Only the repeat's own lookup asked the rail; the earlier lookup's mark changed")
    }

    func testAPaidAttemptIsNotFailedByALookupThatAnswersLate() async throws {
        let paid = MethodOutcome.paid(proofJson: onchainProof(txid: txid), paidAtMs: nil)
        for late in [PaykitRailOnchainStatus.failed, .unsent] {
            setUpJournal()
            rails.plan = PaykitPaymentPlan(rail: .onchain, amountSats: 1500, satsPerVbyte: 2, savingsFeeCapSats: 500)
            rails.onchainResult = .failure(PaykitRailInDoubt())
            _ = try await method().pay(payment: payment(p2wpkh, payload: address))
            let (journal, txid) = try (XCTUnwrap(journal), txid)
            // Another lookup saves the payment as paid while this one's rail answers.
            rails.onchainLookupGate = {
                _ = try? journal.update("attempt-1") {
                    $0.txid = txid
                    $0.state = .paid
                }
            }
            rails.onchainLookup = late

            let outcome = try await method().payment(attemptId: "attempt-1")

            XCTAssertEqual(outcome, paid, "\(late)")
            let attempt = try XCTUnwrap(journal.attempt("attempt-1"))
            XCTAssertEqual(attempt.state, .paid, "\(late)")
            XCTAssertNil(attempt.failureReason, "\(late)")
        }
    }

    func testARouteAnswerCountsOnlyForTheRecordItWasReadFrom() {
        let spark = PaykitRailOnchainSend(route: .spark, address: address, sats: 1500, startedAt: 100, withdrawalKey: "key-1")
        let swap = PaykitRailOnchainSend(route: .swap, address: address, sats: 1500, startedAt: 200)

        var settled = spark
        settled.notSent = true
        XCTAssertEqual(PaykitLivePaymentRails.answer(.unsent, readFrom: spark, now: .found(settled)), .unsent, "The same send, settled since")
        XCTAssertEqual(PaykitLivePaymentRails.answer(.unsent, readFrom: spark, now: .found(swap)), .pending, "A swap fallback replaced it")
        XCTAssertEqual(PaykitLivePaymentRails.answer(.sent(txid: txid), readFrom: spark, now: .unreadable), .pending)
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

    func testSpendingPaysAnOnchainEndpointWithinTheReviewedFee() async throws {
        rails.balances = (lightning: 1800, onchain: 0)
        rails.plan = .spending(sats: 1500, onchainFeeCapSats: 300)
        let selected = try method().selectEndpoints(candidates: [candidate(1, p2wpkh)], requestedAmount: PaykitBitcoin.amount(sats: 1500))
        XCTAssertEqual(selected.payable, [1])
        rails.onchainResult = .success(txid)
        let outcome = try await method().pay(payment: payment(p2wpkh, payload: address))

        XCTAssertEqual(outcome, .paid(proofJson: onchainProof(txid: txid), paidAtMs: nil))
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

    /// Paykit takes nil for an attempt it never handed over, and may have it paid again.
    func testAnAttemptReadsAsPendingFromTheMomentItsPayStarts() async {
        let subject = PaykitWalletPaymentMethod(rails: rails, usdt: FakeUsdt(), journal: journal, now: { 1000 })
        let payments = [
            payment(PaykitBitcoin.lightningBolt11, payload: "lnbcrt1", attemptId: "lightning"),
            payment(p2wpkh, payload: address, attemptId: "savings"),
            MethodPayment(
                endpoint: PaykitUsdt.identifier, payload: "0x5aaeb6053f3e94c9b9a09f33669435e7ef1beaed",
                amount: PaykitUsdt.amount(units: 1_000_000), attemptId: "usdt", paymentReference: nil
            ),
        ]
        for payment in payments {
            let outcome = OSAllocatedUnfairLock<MethodOutcome?>(initialState: nil)
            let isSaved = OSAllocatedUnfairLock(initialState: true)
            rails.whilePlanIsRead = { [store] in
                isSaved.withLock { $0 = store?.saved.contains { $0.attemptId == payment.attemptId } == true }
                let answered = DispatchSemaphore(value: 0)
                Task.detached {
                    let answer = try? await subject.payment(attemptId: payment.attemptId)
                    outcome.withLock { $0 = answer }
                    answered.signal()
                }
                XCTAssertEqual(answered.wait(timeout: .now() + 10), .success, payment.attemptId)
            }

            _ = try? await subject.pay(payment: payment)

            XCTAssertFalse(isSaved.withLock { $0 }, "\(payment.attemptId): asked too late")
            XCTAssertEqual(outcome.withLock { $0 }, .pending, payment.attemptId)
        }
    }

    func testAnAttemptWhosePayRanSinceTheLookupBeganReadsAsPending() async throws {
        rails.plan = PaykitPaymentPlan(rail: .onchain, amountSats: 1500, satsPerVbyte: 2, savingsFeeCapSats: 500)
        rails.onchainResult = .failure(PaykitRailInDoubt())
        let payment = payment(p2wpkh, payload: address)
        let subjectBox = OSAllocatedUnfairLock<PaykitWalletPaymentMethod?>(initialState: nil)
        let subject = PaykitWalletPaymentMethod(
            rails: rails, usdt: PaykitUsdtLiveRail(manager: { nil }), journal: journal, now: { 1000 },
            afterLookupRead: {
                guard let subject = subjectBox.withLock({ $0 }) else { return }
                subjectBox.withLock { $0 = nil }
                _ = try? await subject.pay(payment: payment)
            }
        )
        subjectBox.withLock { $0 = subject }

        let outcome = try await subject.payment(attemptId: payment.attemptId)

        XCTAssertEqual(outcome, .pending)
    }

    /// Paykit asks only once it is told that the payment ended.
    func testTheMethodLearnsHowAnOpenPaymentEndedWithoutBeingAsked() async throws {
        let told = OSAllocatedUnfairLock(initialState: [PaykitMethodAttempt.State]())
        store = PaykitMemoryJournalStore([PaykitMethodAttempt(
            attemptId: "attempt-1", endpoint: PaykitBitcoin.lightningBolt11, payload: "lnbcrt1", amountValue: "0.000015",
            rail: .lightning, createdAtMs: 1, paymentHash: preimageHash
        )])
        journal = PaykitMethodJournal(store: store) { attempt in told.withLock { $0.append(attempt.state) } }
        rails = FakeRails(journal: journal)
        rails.lightningPaymentStatus = PaykitRailPayment(status: .pending, preimage: nil, timestampMs: nil)
        let subject = method()

        let lookups = PaykitAttemptLookups()
        let following = Task { await subject.followOpenAttempts(lookups) }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(told.withLock { $0 }, [])
        rails.lightningPaymentStatus = lightningPaid()
        lookups.attemptMayHaveChanged()
        for _ in 0 ..< 300 where told.withLock({ $0.isEmpty }) {
            try await Task.sleep(for: .milliseconds(10))
        }
        following.cancel()
        await following.value

        XCTAssertEqual(told.withLock { $0 }, [.paid])
    }

    func testAUsdtLookupWithoutAnAnswerHoldsUpNoOtherPayment() async {
        let bitcoin = PaykitMethodAttempt(
            attemptId: "bitcoin", endpoint: PaykitBitcoin.lightningBolt11, payload: "lnbcrt1", amountValue: "0.000015",
            rail: .lightning, createdAtMs: 1, paymentHash: preimageHash
        )
        let dollars = PaykitMethodAttempt(
            attemptId: "usdt", endpoint: PaykitUsdt.identifier, payload: usdtAddress, amountValue: "1", rail: .usdt, createdAtMs: 1,
            usdtQuoteId: "quote"
        )
        for attempts in [[bitcoin, dollars], [dollars, bitcoin]] {
            let told = OSAllocatedUnfairLock(initialState: [String]())
            store = PaykitMemoryJournalStore(attempts)
            journal = PaykitMethodJournal(store: store) { attempt in told.withLock { $0.append("\(attempt.attemptId) \(attempt.state)") } }
            rails = FakeRails(journal: journal)
            rails.lightningPaymentStatus = PaykitRailPayment(status: .pending, preimage: nil, timestampMs: nil)
            let usdt = FakeUsdt()
            usdt.storedTransfer = .some(UsdtTransfer(
                sender: nil, id: "quote", txHash: nil, userOperationHash: nil, bridgeGuid: nil, orchestra: nil, recipient: usdtAddress,
                destination: .arbitrum, amount: 1_000_000, receivedAmount: 1_000_000, fee: nil, isIncoming: false, status: .pending, timestamp: 1
            ))
            let asked = OSAllocatedUnfairLock(initialState: 0)
            usdt.lookupGate = {
                let isFirst = asked.withLock {
                    $0 += 1
                    return $0 == 1
                }
                if !isFirst {
                    try? await Task.sleep(for: .seconds(60))
                }
            }
            let subject = PaykitWalletPaymentMethod(rails: rails, usdt: usdt, journal: journal, now: { 1000 })
            let isTwoSecondsLater = OSAllocatedUnfairLock(initialState: false)
            let lookups = PaykitAttemptLookups { pause in
                while pause != .seconds(2) || !isTwoSecondsLater.withLock({ $0 }) {
                    try await Task.sleep(for: .milliseconds(10))
                }
            }
            let following = Task { await subject.followOpenAttempts(lookups) }
            await eventually("all were looked up") { asked.withLock { $0 } == 1 }
            isTwoSecondsLater.withLock { $0 = true }
            await eventually("the payment just made is looked up again") { asked.withLock { $0 } == 2 }

            rails.lightningPaymentStatus = lightningPaid()
            lookups.attemptMayHaveChanged()
            await eventually("the other payment is looked up at once") { told.withLock { $0 } == ["bitcoin paid"] }

            following.cancel()
            await following.value
        }
    }

    func testAJournalThatCantBeReadOnceLeavesAUsdtPaymentJustMadeLookedUp() async {
        store = PaykitMemoryJournalStore([PaykitMethodAttempt(
            attemptId: "usdt", endpoint: PaykitUsdt.identifier, payload: usdtAddress, amountValue: "1", rail: .usdt, createdAtMs: 1,
            usdtQuoteId: "quote"
        )])
        journal = PaykitMethodJournal(store: store)
        rails = FakeRails(journal: journal)
        let usdt = FakeUsdt()
        usdt.storedTransfer = .some(UsdtTransfer(
            sender: nil, id: "quote", txHash: nil, userOperationHash: nil, bridgeGuid: nil, orchestra: nil, recipient: usdtAddress,
            destination: .arbitrum, amount: 1_000_000, receivedAmount: 1_000_000, fee: nil, isIncoming: false, status: .pending, timestamp: 1
        ))
        let asked = OSAllocatedUnfairLock(initialState: 0)
        usdt.lookupGate = { asked.withLock { $0 += 1 } }
        let subject = PaykitWalletPaymentMethod(rails: rails, usdt: usdt, journal: journal, now: { 1000 })
        let begun = OSAllocatedUnfairLock(initialState: 0)
        let ended = OSAllocatedUnfairLock(initialState: 0)
        let lookups = PaykitAttemptLookups { pause in
            // The lookup of all open payments isn't repeated here.
            guard pause == .seconds(2) else { return try await Task.sleep(for: .seconds(60)) }
            let number = begun.withLock {
                $0 += 1
                return $0
            }
            while ended.withLock({ $0 }) < number {
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        let following = Task { await subject.followOpenAttempts(lookups) }
        await eventually("all were looked up, and the first pause began") { asked.withLock { $0 } == 1 && begun.withLock { $0 } == 1 }

        store.breakStore()
        ended.withLock { $0 = 1 }
        await eventually("the journal is read again after another pause") { begun.withLock { $0 } == 2 }
        store.repairStore()
        ended.withLock { $0 = 3 }
        await eventually("the payment is looked up again") { asked.withLock { $0 } == 2 }

        following.cancel()
        await following.value
    }

    func testAPaidAttemptIsReadBackAfterARestart() async throws {
        rails.setHash(preimageHash, for: "lnbcrt1")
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
        rails.setHash(preimageHash, for: "lnbcrt1")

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
        XCTAssertEqual(rails.begun, [])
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

    func testVerifyConfirmsNoLightningPaymentWithoutItsInvoiceAndNoneToAnLnurl() async throws {
        rails.setHash(preimageHash, for: "lnbcrt-mine")
        rails.setReceivedLightning(preimageHash, at: 900)
        let refused = [
            (PaykitBitcoin.lightningBolt11, nil), (PaykitBitcoin.lightningLnurl, nil), (PaykitBitcoin.lightningLnurl, "lnurl1xyz"),
            (PaykitBitcoin.lightningLnurl, "lnbcrt-mine"),
        ]
        for (endpoint, payload) in refused {
            let answer = try await method().verify(proof: MethodProof(
                endpoint: endpoint, payload: payload, amount: PaykitBitcoin.amount(sats: 1500), attemptId: "a",
                proofJson: PaykitBitcoin.Proof.lightning(preimage: preimage).json
            ))
            XCTAssertNil(answer, "\(endpoint) \(payload ?? "without a payload"): nothing shows that this payer was given the invoice")
        }
    }

    func testVerifyRejectsALightningPaymentBelowTheProofsAmount() async throws {
        rails.setHash(preimageHash, for: "lnbcrt-mine")
        rails.setReceivedLightning(preimageHash, at: 900, msats: 1_499_000)
        func proof(sats: UInt64) -> MethodProof {
            MethodProof(
                endpoint: PaykitBitcoin.lightningBolt11, payload: "lnbcrt-mine", amount: PaykitBitcoin.amount(sats: sats),
                attemptId: "a", proofJson: PaykitBitcoin.Proof.lightning(preimage: preimage).json
            )
        }

        let underpaid = try await method().verify(proof: proof(sats: 1500))
        let covered = try await method().verify(proof: proof(sats: 1499))

        XCTAssertNil(underpaid, "A preimage proves the hash was paid, not that it was paid in full")
        XCTAssertEqual(covered, 900)
    }

    func testVerifyConfirmsNoLightningPaymentOfZero() async throws {
        rails.setHash(preimageHash, for: "lnbcrt-mine")
        rails.setReceivedLightning(preimageHash, at: 900)
        let answer = try await method().verify(proof: MethodProof(
            endpoint: PaykitBitcoin.lightningBolt11, payload: "lnbcrt-mine", amount: PaykitBitcoin.amount(sats: 0), attemptId: "a",
            proofJson: PaykitBitcoin.Proof.lightning(preimage: preimage).json
        ))
        XCTAssertNil(answer, "Any payment of the invoice would cover 0")
    }

    func testVerifyConfirmsNoOnchainPaymentOfZero() async throws {
        for paidSats: UInt64 in [0, 1500] {
            rails.setReceivedOnchain(address: address, paidSats: paidSats, at: 1234)
            let answer = try await method().verify(proof: MethodProof(
                endpoint: p2wpkh, payload: address, amount: PaykitBitcoin.amount(sats: 0), attemptId: "a", proofJson: onchainProof()
            ))
            XCTAssertNil(answer, "\(paidSats) sats received")
        }
    }

    /// The proof of a payment to this suite's address.
    private func onchainProof(address: String? = nil, txid: String? = nil) -> Data {
        PaykitBitcoin.Proof.onchain(script: PaykitBitcoin.script(ofAddress: address ?? self.address) ?? "", txid: txid).json
    }

    func testVerifyHasTheWalletLookForARequestsPaymentThatHasntArrivedAndProvesNothingByIt() async throws {
        func verify(proofJson: Data, paidFor: PaidFor = .request) async throws -> UInt64? {
            var proof = MethodProof(
                endpoint: p2wpkh, payload: address, amount: PaykitBitcoin.amount(sats: 1500), attemptId: "a", proofJson: proofJson
            )
            proof.paidFor = paidFor
            return try await method().verify(proof: proof)
        }

        let ofAnother = try await verify(proofJson: onchainProof(address: "bc1qw508d6qejxtdg4y5r3zarvary0c5xw7kv8f3t4"))
        let unrequested = try await verify(proofJson: onchainProof(), paidFor: .unrequested)
        XCTAssertNil(ofAnother)
        XCTAssertNil(unrequested)
        XCTAssertEqual(rails.lookedFor, [], "Only the payment of a request is looked for")

        let missing = try await verify(proofJson: onchainProof())
        XCTAssertNil(missing)
        XCTAssertEqual(rails.lookedFor, ["\(address) a"])

        let closed = PaykitWalletPaymentMethod(rails: rails, usdt: PaykitUsdtLiveRail(manager: { nil }), journal: journal, isWalletOpen: { false })
        let afterClose = try await closed.verify(proof: MethodProof(
            endpoint: p2wpkh, payload: address, amount: PaykitBitcoin.amount(sats: 1500), attemptId: "b", proofJson: onchainProof()
        ))
        XCTAssertNil(afterClose)
        XCTAssertEqual(rails.lookedFor.last, "\(address) b closed", "It can tell that its wallet closed")

        rails.setReceivedOnchain(address: address, paidSats: 1500, at: 1234)
        let arrived = try await verify(proofJson: onchainProof())
        XCTAssertEqual(arrived, 1234)
        XCTAssertEqual(rails.lookedFor.count, 2, "It has arrived")
    }

    func testVerifyAcceptsThePaidAddressAndRejectsAnother() async throws {
        rails.setReceivedOnchain(address: address, paidSats: 1500, at: 1234)
        func proof(_ json: Data, sats: UInt64 = 1500) -> MethodProof {
            MethodProof(endpoint: p2wpkh, payload: address, amount: PaykitBitcoin.amount(sats: sats), attemptId: "a", proofJson: json)
        }

        let paid = try await method().verify(proof: proof(onchainProof()))
        let bumped = try await method().verify(proof: proof(onchainProof(txid: String(repeating: "cd", count: 32))))
        let otherAddress = try await method().verify(proof: proof(onchainProof(address: "bc1qw508d6qejxtdg4y5r3zarvary0c5xw7kv8f3t4")))
        let tooMuch = try await method().verify(proof: proof(onchainProof(), sats: 1501))
        let wrongKind = try await method().verify(proof: proof(PaykitBitcoin.Proof.lightning(preimage: preimage).json))

        XCTAssertEqual(paid, 1234)
        XCTAssertEqual(bumped, 1234, "The transaction is only a hint")
        XCTAssertNil(otherAddress)
        XCTAssertNil(tooMuch)
        XCTAssertNil(wrongKind)
    }

    func testVerifyConfirmsAnOnchainPaymentOnlyForTheKindOfAddressItsEndpointNames() async throws {
        let taproot = "bcrt1p0xlxvlhemja6c4dqv22uapctqupfhlxm9h8z3k2e72q4k9hcz7vqc8gma6"
        rails.setReceivedOnchain(address: taproot, paidSats: 1500, at: 1234)
        let answers: [(endpoint: String, confirmedAt: UInt64?)] = [("btc-regtest-p2tr", 1234), (p2wpkh, nil)]
        for (endpoint, confirmedAt) in answers {
            let answer = try await method().verify(proof: MethodProof(
                endpoint: endpoint, payload: taproot, amount: PaykitBitcoin.amount(sats: 1500), attemptId: "a",
                proofJson: onchainProof(address: taproot)
            ))
            XCTAssertEqual(answer, confirmedAt, endpoint)
        }
    }

    func testAPaymentToOneOfOurAddressesCreditsNoRequestThatNamesNoAddress() async throws {
        // A contact names a payment someone else made to our public address.
        rails.setReceivedOnchain(address: address, paidSats: 1500, at: 1234)
        let proof = MethodProof(
            endpoint: p2wpkh, payload: nil, amount: PaykitBitcoin.amount(sats: 1500), attemptId: "a", proofJson: onchainProof(txid: txid)
        )

        let credited = try await method().verify(proof: proof)

        XCTAssertNil(credited)
    }

    /// The node's payments of one wallet, each confirmed at its block, with what it paid to each address.
    private func onchainRails(
        _ transactions: [(txid: String, height: UInt32?, outputs: [(address: String, sats: Int64)]?)],
        direction: LDKNode.PaymentDirection = .inbound,
        hasSentElsewhere: @escaping @Sendable (String) async throws -> Bool = { _ in false }
    ) -> PaykitLivePaymentRails {
        let payments = transactions.map { transaction in
            LDKNode.PaymentDetails(
                id: transaction.txid,
                kind: .onchain(txid: transaction.txid, status: transaction.height.map {
                    .confirmed(blockHash: "00", height: $0, timestamp: UInt64($0) * 10)
                } ?? .unconfirmed),
                amountMsat: 9_000_000, feePaidMsat: 0, direction: direction, status: .succeeded, latestUpdateTimestamp: 1
            )
        }
        let outputs = Dictionary(uniqueKeysWithValues: transactions.map { transaction in
            (transaction.txid, transaction.outputs?.map {
                LDKNode.TxOutput(scriptpubkey: "", scriptpubkeyType: "v0_p2wpkh", scriptpubkeyAddress: $0.address, value: $0.sats, n: 0)
            })
        })
        return PaykitLivePaymentRails(onchainReads: PaykitOnchainReads(
            payments: { payments }, outputs: { outputs[$0] ?? nil }, hasSentElsewhere: hasSentElsewhere
        ))
    }

    func testTheHistoryShowsWhichAddressesTheWalletPaid() async throws {
        let sent = onchainRails([("aa", nil, [("bcrt1qpaid", 1500), ("bcrt1qchange", 900)]), ("bb", nil, nil)], direction: .outbound)
        let isPaid = try await sent.hasPaid(address: "bcrt1qpaid")
        XCTAssertTrue(isPaid, "Also while it is unconfirmed")
        let isOther = try await sent.hasPaid(address: "bcrt1qother")
        XCTAssertFalse(isOther, "A transaction the node dropped paid nothing")

        let isReceived = try await onchainRails([("aa", 123, [("bcrt1qpaid", 1500)])]).hasPaid(address: "bcrt1qpaid")
        XCTAssertFalse(isReceived)
        let isPaidElsewhere = try await onchainRails([], hasSentElsewhere: { $0 == "bcrt1qpaid" }).hasPaid(address: "bcrt1qpaid")
        XCTAssertTrue(isPaidElsewhere, "From spending or a hardware wallet")

        do {
            _ = try await PaykitLivePaymentRails(onchainReads: PaykitOnchainReads(payments: { nil }, outputs: { _ in nil }))
                .hasPaid(address: "bcrt1qpaid")
            XCTFail("A node that can't be asked proves nothing")
        } catch is PaykitRailUnavailable {}
    }

    func testASparkOutOfReachHoldsAPaymentBackOnlyUntilARestoredWalletReadItsList() throws {
        for answer in [nil, false] {
            XCTAssertThrowsError(try PaykitOnchainReads.hasWithdrawn(answer, isSparkUnread: true), "It may have paid before the restore") {
                XCTAssertTrue($0 is PaykitRailUnavailable)
            }
            XCTAssertFalse(try PaykitOnchainReads.hasWithdrawn(answer, isSparkUnread: false), "A payment from savings doesn't wait for Spark")
        }
        XCTAssertTrue(try PaykitOnchainReads.hasWithdrawn(true, isSparkUnread: true))
        XCTAssertTrue(try PaykitOnchainReads.hasWithdrawn(true, isSparkUnread: false))
    }

    func testAPaymentFoundForARequestSaysWhichWayItCame() async throws {
        let order = PaykitSentRequest(
            id: UUID(), payer: "a", sats: 1500, note: "", createdAt: Date(), expiresAt: nil, invoice: ChannelFreeRailTests.invoice,
            address: "bcrt1qrequest"
        )
        let received = PaykitReceivedPayments(rails: rails)
        let unpaid = try await received.payment(order)
        XCTAssertNil(unpaid)

        rails.setReceivedOnchain(address: "bcrt1qrequest", paidSats: 1500, at: 2000)
        let onchain = try await received.payment(order)
        XCTAssertEqual(onchain?.rail, .onchain)
        XCTAssertEqual(onchain?.paidAtMs, 2000)

        try rails.setReceivedLightning(XCTUnwrap(order.paymentHash), at: 1000)
        let lightning = try await received.payment(order)
        XCTAssertEqual(lightning?.rail, .lightning)
        XCTAssertEqual(lightning?.paidAtMs, 1000)
    }

    func testAnAddressCountsOnlyWhatPaidIt() async throws {
        func received(_ sats: Int64) async throws -> UInt64? {
            try await onchainRails([("aa", 123, [("bcrt1qrequest", sats), ("bcrt1qother", 7500)])])
                .receivedOnchain(address: "bcrt1qrequest", sats: 1500)?.confirmedAtMs
        }

        let paid = try await received(1500)
        let short = try await received(1499)

        XCTAssertEqual(paid, 1_230_000)
        XCTAssertNil(short, "The wallet's inbound amount, change included, never counts")
    }

    func testAPaymentTheWalletSentToTheAddressIsNotReceived() async throws {
        let sent = try await onchainRails([("aa", 123, [("bcrt1qrequest", 1500)])], direction: .outbound)
            .receivedOnchain(address: "bcrt1qrequest", sats: 1500)

        XCTAssertNil(sent)
    }

    func testPartPaymentsAddUpAndTheOneThatReachesTheAmountDatesThem() async throws {
        let address = "bcrt1qrequest"
        let parts = onchainRails([
            ("cc", 300, [(address, 5000)]), ("bb", 200, [(address, 500)]), ("aa", 100, [(address, 1000)]), ("dd", nil, [(address, 9000)]),
        ])

        let both = try await parts.receivedOnchain(address: address, sats: 1500)
        let first = try await parts.receivedOnchain(address: address, sats: 1000)
        let onlyUnconfirmed = try await parts.receivedOnchain(address: address, sats: 6501)

        XCTAssertEqual(both?.confirmedAtMs, 2_000_000, "Neither the later payment nor the order the node lists them in changes the time")
        XCTAssertEqual(both?.txids, ["aa", "bb"])
        XCTAssertEqual(first, PaykitOnchainReceived(confirmedAtMs: 1_000_000, txids: ["aa"]), "A later payment there paid nothing")
        XCTAssertNil(onlyUnconfirmed, "Too little is confirmed so far")
    }

    func testAPaymentThatCoversTheAmountPaidItAlone() async throws {
        let address = "bcrt1qrequest"
        let (part, whole): (Int64, Int64) = (2222, 10000)
        // The node lists a block's transactions in any order, and a part may be of an earlier block too.
        for (partId, wholeId, partHeight) in [("aa", "bb", 200), ("bb", "aa", 200), ("aa", "bb", 100)] as [(String, String, UInt32)] {
            let rails = onchainRails([(partId, partHeight, [(address, part)]), (wholeId, 200, [(address, whole)])])

            let received = try await rails.receivedOnchain(address: address, sats: 10000)
            let split = try await rails.receivedOnchain(address: address, sats: 12222)

            XCTAssertEqual(received, PaykitOnchainReceived(confirmedAtMs: 2_000_000, txids: [wholeId]))
            XCTAssertEqual(split?.txids.sorted(), ["aa", "bb"], "Only together do they pay this much")
        }
    }

    func testOnlyThePaymentsTheAmountNeedsPaidIt() async throws {
        let address = "bcrt1qrequest"
        let cases: [(payments: [(txid: String, height: UInt32, sats: Int64)], paidBy: [String], why: String)] = [
            ([("aa", 200, 1000), ("bb", 200, 4000), ("cc", 200, 6000)], ["cc", "bb"], "The largest of a block first"),
            ([("aa", 200, 2222), ("bb", 200, 4000), ("cc", 100, 6000)], ["cc", "bb"], "The smallest that covers the rest"),
            ([("aa", 200, 12222), ("bb", 200, 10000)], ["bb"], "The smallest that covers it all"),
            ([("bb", 200, 10000), ("aa", 200, 10000)], ["aa"], "The lowest ID of equal ones"),
            ([("aa", 100, 1000), ("bb", 100, 6000), ("cc", 200, 4000)], ["bb", "cc"], "Nor an earlier one it doesn't need"),
        ]
        for (payments, paidBy, why) in cases {
            for listed in [payments, payments.reversed()] {
                let received = try await onchainRails(listed.map { ($0.txid, $0.height, [(address, $0.sats)]) })
                    .receivedOnchain(address: address, sats: 10000)

                XCTAssertEqual(received, PaykitOnchainReceived(confirmedAtMs: 2_000_000, txids: paidBy), why)
            }
        }
    }

    func testAPaymentSpentSinceStillCounts() async throws {
        // The spend is listed too and pays someone else: what the address holds now never counts, only what it received.
        let rails = onchainRails([("aa", 100, [("bcrt1qrequest", 1500)]), ("bb", 200, [("bcrt1qsomeone", 1400)])])

        let received = try await rails.receivedOnchain(address: "bcrt1qrequest", sats: 1500)

        XCTAssertEqual(received?.confirmedAtMs, 1_000_000)
    }

    func testATransactionTheNodeCannotReadIsNoAnswerUnlessTheOthersReachTheAmount() async throws {
        let rails = onchainRails([("aa", 100, nil), ("bb", 200, [("bcrt1qrequest", 1500)])])

        let reached = try await rails.receivedOnchain(address: "bcrt1qrequest", sats: 1500)
        XCTAssertEqual(reached?.confirmedAtMs, 2_000_000)
        do {
            _ = try await rails.receivedOnchain(address: "bcrt1qrequest", sats: 1501)
            XCTFail("What can't be read is not a payment that isn't there")
        } catch is PaykitRailUnavailable {}
    }

    func testALookupThatFailsIsThrownAndCancellationIsPassedOn() async throws {
        let usdt = FakeUsdt()
        let subject = PaykitWalletPaymentMethod(rails: rails, usdt: usdt, journal: journal, now: { 1000 })
        rails.setHash(preimageHash, for: "lnbcrt-mine")
        let lightning = MethodProof(
            endpoint: PaykitBitcoin.lightningBolt11, payload: "lnbcrt-mine", amount: PaykitBitcoin.amount(sats: 1500), attemptId: "a",
            proofJson: PaykitBitcoin.Proof.lightning(preimage: preimage).json
        )
        let onchain = MethodProof(
            endpoint: p2wpkh, payload: address, amount: PaykitBitcoin.amount(sats: 1500), attemptId: "a", proofJson: onchainProof()
        )
        let usdtProof = MethodProof(
            endpoint: PaykitUsdt.identifier, payload: nil, amount: PaykitUsdt.amount(units: 1_000_000), attemptId: "a",
            proofJson: PaykitUsdt.Proof.fake(hash: txid).json
        )

        rails.failLightningLookups(with: PaykitRailUnavailable())
        rails.failOnchainLookups(with: PaykitRailUnavailable())
        usdt.failVerifies(with: URLError(.notConnectedToInternet))
        for proof in [lightning, onchain, usdtProof] {
            do {
                _ = try await subject.verify(proof: proof)
                XCTFail("A read that failed is not a payment that isn't there")
            } catch MethodError.Unknown {}
        }

        rails.failLightningLookups(with: CancellationError())
        rails.failOnchainLookups(with: CancellationError())
        usdt.failVerifies(with: CancellationError())
        for proof in [lightning, onchain, usdtProof] {
            do {
                _ = try await subject.verify(proof: proof)
                XCTFail("A cancelled check is not an answer")
            } catch {
                XCTAssertTrue(error is CancellationError)
            }
        }
    }

    // MARK: The node off

    /// What the last run left open, each as the rails would end it if they were asked: a Lightning send never admitted and
    /// one that failed, an on-chain send that never went out, and a USDT transfer that failed.
    private func openAttemptsOfTheLastRun() -> [PaykitMethodAttempt] {
        var unadmitted = sender("unadmitted", order: 0)
        unadmitted.awaitsLightningAdmission = true
        let onchain = PaykitMethodAttempt(
            attemptId: "onchain", endpoint: p2wpkh, payload: address, amountValue: "0.000015", rail: .onchain, createdAtMs: 1
        )
        var usdt = PaykitMethodAttempt(
            attemptId: "usdt", endpoint: PaykitUsdt.identifier, payload: "0x5aaeb6053f3e94c9b9a09f33669435e7ef1beaed", amountValue: "1",
            rail: .usdt, createdAtMs: 1
        )
        usdt.usdtQuoteId = "quote"
        return [unadmitted, sender("lightning", order: 1), onchain, usdt]
    }

    /// A cold start over `openAttemptsOfTheLastRun`.
    private func coldStart(nodeRuns: Bool) -> (method: PaykitWalletPaymentMethod, usdt: FakeUsdt) {
        store = PaykitMemoryJournalStore(openAttemptsOfTheLastRun())
        journal = PaykitMethodJournal(store: store)
        rails = FakeRails(journal: journal)
        rails.nodeRuns = nodeRuns
        rails.lightningPaymentStatus = PaykitRailPayment(status: .failed, preimage: nil, timestampMs: 2)
        rails.onchainLookup = .unsent
        let usdt = FakeUsdt()
        usdt.storedTransfer = .some(nil)
        return (PaykitWalletPaymentMethod(rails: rails, usdt: usdt, journal: journal, now: { 1000 }), usdt)
    }

    /// What Paykit is told, by `ask`, where the method answers with an error.
    private func methodError(_ ask: () async throws -> some Any) async -> MethodError? {
        do {
            _ = try await ask()
            return nil
        } catch {
            return error as? MethodError
        }
    }

    private func isUnknown(_ error: MethodError?) -> Bool {
        if case .Unknown = error {
            return true
        }
        return false
    }

    private func isNotSubmitted(_ error: MethodError?) -> Bool {
        if case .NotSubmitted = error {
            return true
        }
        return false
    }

    func testWhileTheNodeNeverStartsNoAttemptOfTheLastRunEndsNorIsPaidAgain() async {
        let (subject, usdt) = coldStart(nodeRuns: false)
        let open = store.saved

        for attempt in open {
            let lookup = await methodError { try await subject.payment(attemptId: attempt.attemptId) }
            XCTAssertTrue(isUnknown(lookup), "\(attempt.attemptId) looked up")
            let handedOver = MethodPayment(
                endpoint: attempt.endpoint, payload: attempt.payload,
                amount: attempt.rail == .usdt ? PaykitUsdt.amount(units: 1_000_000) : PaykitBitcoin.amount(sats: 1500),
                attemptId: attempt.attemptId, paymentReference: nil
            )
            let paidAgain = await methodError { try await subject.pay(payment: handedOver) }
            XCTAssertTrue(isUnknown(paidAgain), "\(attempt.attemptId) handed over again may have gone out")
        }
        let missing = await methodError { try await subject.payment(attemptId: "a restored attempt") }
        XCTAssertTrue(isUnknown(missing), "No attempt reads as not found, which would let Paykit pay it anew")

        XCTAssertEqual(store.saved, open)
        XCTAssertEqual(store.history, [], "The journal isn't written")
        XCTAssertEqual(rails.lightningSends.count + rails.onchainSends.count + usdt.sent.count, 0)
    }

    func testANewPaymentIsRefusedBeforeAnythingIsSavedWhileTheNodeIsOff() async throws {
        let usdt = FakeUsdt()
        let subject = PaykitWalletPaymentMethod(rails: rails, usdt: usdt, journal: journal, now: { 1000 })
        rails.nodeRuns = false
        rails.balances = (lightning: 9000, onchain: 9000)
        rails.setHash(preimageHash, for: "lnbcrt1")
        rails.onchainResult = .success(txid)
        let payee = "0x5aaeb6053f3e94c9b9a09f33669435e7ef1beaed"
        let dollars = PaykitUsdt.amount(units: 1_000_000)
        let bitcoin = PaykitBitcoin.amount(sats: 1500)
        let payments: [(plan: PaykitPaymentPlan, endpoint: String, payload: String, amount: Amount)] = [
            (PaykitPaymentPlan(rail: .lightning, amountSats: 1500), PaykitBitcoin.lightningBolt11, "lnbcrt1", bitcoin),
            (PaykitPaymentPlan(rail: .onchain, amountSats: 1500, satsPerVbyte: 3, savingsFeeCapSats: 500), p2wpkh, address, bitcoin),
            (.usdt(units: 1_000_000, feeCap: 20), PaykitUsdt.identifier, payee, dollars),
        ]

        for (plan, endpoint, payload, amount) in payments {
            rails.plan = plan
            let selected = try subject.selectEndpoints(
                candidates: [EndpointCandidate(id: 1, identifier: endpoint, payload: payload)], requestedAmount: amount
            )
            XCTAssertEqual(selected.payable, [], endpoint)
            XCTAssertTrue(selected.undecided.allSatisfy { isNotSubmitted($0.error) } && selected.undecided.count == 1, endpoint)
            let payment = MethodPayment(endpoint: endpoint, payload: payload, amount: amount, attemptId: "new", paymentReference: nil)
            let refusal = await methodError { try await subject.pay(payment: payment) }
            XCTAssertTrue(isNotSubmitted(refusal), "\(endpoint) sent nothing")
        }

        XCTAssertEqual(store.history, [], "Nothing is saved")
        XCTAssertEqual(rails.begun, [], "The plan isn't taken, so the user can pay once the node runs")
        XCTAssertEqual(rails.lightningSends.count + rails.onchainSends.count + usdt.sent.count, 0)
    }

    // MARK: Spark alone, without the node

    /// The node is off and Spark alone pays `lnbcrt1`, which it then lists as `status`.
    private func sparkAlone(_ status: PaykitRailPayment?) {
        rails.nodeRuns = false
        rails.sparkAlone = ["lnbcrt1"]
        rails.plan = PaykitPaymentPlan(rail: .lightning, amountSats: 1500, paysFor: "request-1")
        rails.sentOn = .spark
        rails.sparkPaymentStatus = status
        rails.setHash(preimageHash, for: "lnbcrt1")
    }

    private var sparkProof: MethodOutcome {
        .paid(proofJson: PaykitBitcoin.Proof.lightning(preimage: preimage).json, paidAtMs: 42)
    }

    func testAnInvoiceSparkAlonePaysIsOfferedAndPaidOnceWithoutTheNode() async throws {
        sparkAlone(lightningPaid())
        let subject = method()
        let candidates = [candidate(1, PaykitBitcoin.lightningBolt11), candidate(2, p2wpkh)].map {
            $0.id == 1 ? EndpointCandidate(id: 1, identifier: $0.identifier, payload: "lnbcrt1") : $0
        }

        let selected = try subject.selectEndpoints(candidates: candidates, requestedAmount: PaykitBitcoin.amount(sats: 1500))
        let sent = payment(PaykitBitcoin.lightningBolt11, payload: "lnbcrt1")
        let outcome = try await subject.pay(payment: sent)
        let again = await methodError { try await subject.pay(payment: sent) }
        let lookup = try await subject.payment(attemptId: "attempt-1")

        XCTAssertEqual(selected.payable, [1])
        XCTAssertEqual(selected.undecided.map(\.id), [2], "Anything else waits for the node")
        XCTAssertEqual(outcome, sparkProof)
        XCTAssertTrue(isUnknown(again), "One the journal has isn't paid again")
        XCTAssertEqual(lookup, sparkProof, "What ended is answered without the node")
        XCTAssertEqual(rails.lightningSends.map(\.sparkOnly), [true])
        XCTAssertEqual(rails.nodeLookups, 0)
    }

    func testANodeThatStartsAroundTheHandOverDoesNotSendAgain() async throws {
        for moment in ["before", "during"] {
            setUpJournal()
            sparkAlone(lightningPaid())
            rails.lightningPaymentStatus = lightningPaid()
            let rails = try XCTUnwrap(rails)
            if moment == "before" {
                rails.beforeAdmission = { rails.nodeRuns = true }
            } else {
                rails.lightningGate = { rails.nodeRuns = true }
            }
            let subject = method()

            let outcome = try await subject.pay(payment: payment(PaykitBitcoin.lightningBolt11, payload: "lnbcrt1"))
            let lookup = try await subject.payment(attemptId: "attempt-1")

            XCTAssertEqual(outcome, sparkProof, moment)
            XCTAssertEqual(lookup, sparkProof, moment)
            XCTAssertEqual(rails.lightningSends.map(\.sparkOnly), [true], moment)
        }
    }

    func testAfterARestartWithoutTheNodeASparkAttemptEndsOnlyAsPaid() async throws {
        sparkAlone(PaykitRailPayment(status: .pending, preimage: nil, timestampMs: 2))
        // The last to send the invoice, so that Spark's success can be its own.
        var onSpark = sender("spark", order: 4)
        onSpark.lightningSentOn = .spark
        var unadmitted = sender("unadmitted", order: 1)
        unadmitted.lightningSentOn = nil
        unadmitted.awaitsLightningAdmission = true
        var failed = sender("failed", order: 2, state: .failed)
        failed.lightningSentOn = .ldk
        store = PaykitMemoryJournalStore([onSpark, unadmitted, sender("node", order: 3), failed])
        journal = PaykitMethodJournal(store: store)
        rails = FakeRails(journal: journal)
        sparkAlone(PaykitRailPayment(status: .pending, preimage: nil, timestampMs: 2))
        let subject = method()

        for status in [PaykitRailPayment(status: .pending, preimage: nil, timestampMs: 2), nil,
                       PaykitRailPayment(status: .failed, preimage: nil, timestampMs: 2)]
        {
            rails.sparkPaymentStatus = status
            let open = await methodError { try await subject.payment(attemptId: "spark") }
            XCTAssertTrue(isUnknown(open), "Only paid is judged without the node")
        }
        for id in ["unadmitted", "node", "missing"] {
            let answer = await methodError { try await subject.payment(attemptId: id) }
            XCTAssertTrue(isUnknown(answer), id)
        }
        let ended = try await subject.payment(attemptId: "failed")
        XCTAssertEqual(ended, .failed)
        XCTAssertEqual(store.saved.map(\.state), [.submitting, .submitting, .submitting, .failed], "None is ended")

        rails.sparkPaymentStatus = lightningPaid()
        let paid = try await subject.payment(attemptId: "spark")
        XCTAssertEqual(paid, sparkProof)
        XCTAssertEqual(rails.lightningSends.count, 0)
        XCTAssertEqual(rails.nodeLookups, 0)

        store.makeLoads(.fail, after: 0)
        let unreadable = await methodError { try await subject.payment(attemptId: "failed") }
        XCTAssertTrue(isUnknown(unreadable))
    }

    /// A first attempt for a request failed on the node: the invoice goes out again over Spark, through the wallet's own
    /// check for that node payment.
    func testARequestWhoseFirstAttemptFailedOnTheNodeIsPaidAgainOverSparkOnce() async throws {
        store = PaykitMemoryJournalStore([sender("first", order: 0, state: .failed)])
        journal = PaykitMethodJournal(store: store)
        rails = FakeRails(journal: journal)
        sparkAlone(lightningPaid())
        let subject = method()

        let outcome = try await subject.pay(payment: payment(PaykitBitcoin.lightningBolt11, payload: "lnbcrt1", attemptId: "second"))

        XCTAssertEqual(outcome, sparkProof)
        XCTAssertEqual(rails.lightningSends.map(\.sparkOnly), [true])
    }

    func testAnAllowancePaysAPeriodBySparkOnceWithoutTheNode() async throws {
        sparkAlone(lightningPaid())
        var plan = allowancePlan(payload: "lnbcrt1")
        plan.paysFor = "request-1@period"
        rails.plan = plan
        let subject = method()

        let outcome = try await subject.pay(payment: payment(PaykitBitcoin.lightningBolt11, payload: "lnbcrt1"))
        let again = try await subject.pay(payment: payment(PaykitBitcoin.lightningBolt11, payload: "lnbcrt1", attemptId: "attempt-2"))

        XCTAssertEqual(outcome, sparkProof)
        XCTAssertEqual(again, .failed, "The invoice is paid once")
        XCTAssertEqual(rails.lightningSends.count, 1)
        XCTAssertEqual(store.saved.first?.allowance, "a1")
        XCTAssertEqual(store.saved.first?.paysFor, "request-1@period")
    }

    func testWithoutTheNodeOnlyAPlanOverLightningIsPaidBySpark() async {
        let plans: [PaykitPaymentPlan] = [
            PaykitPaymentPlan(rail: .onchain, amountSats: 1500, satsPerVbyte: 3, savingsFeeCapSats: 500),
            .usdt(units: 1_000_000, feeCap: 20),
            // A contact without a request.
            PaykitPaymentPlan(rail: .lightning, amountSats: 1500),
        ]
        for plan in plans {
            sparkAlone(lightningPaid())
            rails.plan = plan
            let refusal = await methodError { try await method().pay(payment: payment(PaykitBitcoin.lightningBolt11, payload: "lnbcrt1")) }
            XCTAssertTrue(isNotSubmitted(refusal))
        }
        XCTAssertEqual(store.history, [])
    }

    func testAPaymentHandedOverWithTheNodeOffAndAnUnreadableJournalIsUnknown() async {
        rails.nodeRuns = false
        store.makeLoads(.fail, after: 0)

        let answer = await methodError { try await method().pay(payment: payment(PaykitBitcoin.lightningBolt11, payload: "lnbcrt1")) }

        XCTAssertTrue(isUnknown(answer), "It may be one of the last run")
    }

    func testARequestIsStillPreviewedWhileTheNodeIsOff() throws {
        rails.nodeRuns = false
        rails.previewed = PaykitPreview()

        let selected = try method().selectEndpoints(
            candidates: [candidate(1, PaykitBitcoin.lightningBolt11), candidate(2, p2wpkh)], requestedAmount: PaykitBitcoin.amount(sats: 1500)
        )

        XCTAssertEqual(Set(selected.payable), [1, 2])
        XCTAssertEqual(selected.undecided.count, 0)
    }

    func testANodeThatStartsLateSettlesTheOpenAttemptsInTheSameWallet() async throws {
        let (subject, usdt) = coldStart(nodeRuns: false)
        for attempt in store.saved {
            let early = await methodError { try await subject.payment(attemptId: attempt.attemptId) }
            XCTAssertTrue(isUnknown(early))
        }
        XCTAssertEqual(store.history, [])

        rails.nodeRuns = true

        for attempt in store.saved {
            let outcome = try await subject.payment(attemptId: attempt.attemptId)
            XCTAssertEqual(outcome, .failed, "\(attempt.attemptId): the rails can tell now")
        }
        XCTAssertEqual(rails.lightningSends.count + rails.onchainSends.count + usdt.sent.count, 0, "None is sent again")
    }

    func testANodeThatStopsWhileALookupReadsItsRailEndsNoAttempt() async throws {
        let (subject, _) = coldStart(nodeRuns: true)
        let rails = try XCTUnwrap(rails)
        rails.onchainLookupGate = { rails.nodeRuns = false }

        let outcome = try await subject.payment(attemptId: "onchain")

        XCTAssertEqual(outcome, .pending, "The rail said unsent, but may have read a node that was stopping")
        XCTAssertEqual(store.history, [])
    }

    func testANodeThatStopsInTheMiddleOfAPaymentLeavesItOpenAndSendsItOnce() async throws {
        rails.setHash(preimageHash, for: "lnbcrt1")
        rails.lightningPaymentStatus = PaykitRailPayment(status: .failed, preimage: nil, timestampMs: 2)
        let rails = try XCTUnwrap(rails)
        rails.lightningGate = { rails.nodeRuns = false }
        let subject = method()
        let sent = payment(PaykitBitcoin.lightningBolt11, payload: "lnbcrt1")

        let paying = Task { try await subject.pay(payment: sent) }
        while rails.nodeRuns {
            try await Task.sleep(for: .milliseconds(5))
        }
        try await Task.sleep(for: .milliseconds(100))
        paying.cancel()
        let outcome = try await paying.value
        let again = await methodError { try await subject.pay(payment: sent) }
        let lookup = await methodError { try await subject.payment(attemptId: "attempt-1") }

        XCTAssertEqual(outcome, .pending)
        XCTAssertTrue(isUnknown(again))
        XCTAssertTrue(isUnknown(lookup))
        XCTAssertEqual(store.saved.first?.state, .submitting)
        XCTAssertEqual(rails.lightningSends.count, 1)

        rails.nodeRuns = true
        rails.lightningPaymentStatus = lightningPaid()
        let settled = try await subject.payment(attemptId: "attempt-1")
        XCTAssertEqual(settled, .paid(proofJson: PaykitBitcoin.Proof.lightning(preimage: preimage).json, paidAtMs: 42))
    }

    func testANodeWhosePaymentsCantBeReadEndsNoAttempt() async throws {
        let sent = sender("lightning", order: 0)
        store = PaykitMemoryJournalStore([sent])
        journal = PaykitMethodJournal(store: store)
        let live = PaykitLivePaymentRails(isNodeOn: { true })
        let subject = PaykitWalletPaymentMethod(rails: live, usdt: FakeUsdt(), journal: journal, now: { 1000 })

        let outcome = try await subject.payment(attemptId: "lightning")

        XCTAssertEqual(outcome, .pending, "The live rails have no node to list the payments of")
        XCTAssertEqual(store.saved, [sent])
    }

    func testSettlementIdNamesTheProofsSettlement() throws {
        let subject = method()
        let lightningProof = PaykitBitcoin.Proof.lightning(preimage: preimage).json
        let lightning = try subject.settlementId(endpoint: PaykitBitcoin.lightningBolt11, proofJson: lightningProof)
        let onchain = try subject.settlementId(endpoint: p2wpkh, proofJson: onchainProof(txid: txid))

        XCTAssertEqual(lightning.map(PaykitTestHex.string), preimageHash)
        XCTAssertEqual(onchain.map(PaykitTestHex.string), "01" + (PaykitBitcoin.script(ofAddress: address) ?? ""))
        XCTAssertNil(try subject.settlementId(endpoint: p2wpkh, proofJson: Data("{}".utf8)))
        let usdt = PaykitUsdt.Proof.fake(hash: txid)
        XCTAssertEqual(try subject.settlementId(endpoint: PaykitUsdt.identifier, proofJson: usdt.json), usdt.settlementId)
        XCTAssertNil(try subject.settlementId(endpoint: p2wpkh, proofJson: usdt.json), "A proof counts only for its own endpoint")
    }

    /// The identifiers and proofs of Paykit's bitcoin proof fixtures, and a proof of each kind for the other's endpoint.
    func testABitcoinProofNamesASettlementOnlyForAnEndpointOfItsForm() throws {
        let p2wpkhScript = "0014751e76e8199196d454941c45d1b3a323f1433bd6"
        let preimage = "000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f"
        let hash = "630dcd2966c4336691125448bbb25b4ff412a49c732db2c8abc1b8581bd710dd"
        let scripts: [(endpoint: String, script: String, isNamed: Bool)] = [
            ("btc-bitcoin-p2wpkh", p2wpkhScript, true),
            ("btc-bitcoin-p2tr", "512079be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798", true),
            ("btc-bitcoin-p2sh", "a914bcfeb728b584253d5f3f70bcb780e9ef218a68f487", true),
            ("btc-bitcoin-p2pkh", "76a914751e76e8199196d454941c45d1b3a323f1433bd688ac", true),
            ("btc-testnet-p2wpkh", p2wpkhScript, true),
            ("btc-bitcoin-p2pkh", p2wpkhScript, false),
            ("btc-bitcoin-p2wpkh", "0020" + String(repeating: "ab", count: 32), false),
            ("btc-lightning-bolt11", p2wpkhScript, false),
            ("btc-liquid-p2wpkh", p2wpkhScript, false),
        ]
        let preimages: [(endpoint: String, isNamed: Bool)] = [
            ("btc-lightning-bolt11", true), ("btc-lightning-lnurl", true), ("btc-lightning-bolt12", false), ("btc-bitcoin-p2wpkh", false),
        ]
        let subject = method()

        for (endpoint, script, isNamed) in scripts {
            let id = try subject.settlementId(endpoint: endpoint, proofJson: PaykitBitcoin.Proof.onchain(script: script, txid: nil).json)
            XCTAssertEqual(id.map(PaykitTestHex.string), isNamed ? "01" + script : nil, "\(endpoint) \(script)")
        }
        for (endpoint, isNamed) in preimages {
            let id = try subject.settlementId(endpoint: endpoint, proofJson: PaykitBitcoin.Proof.lightning(preimage: preimage).json)
            XCTAssertEqual(id.map(PaykitTestHex.string), isNamed ? hash : nil, endpoint)
        }
    }

    func testOnlyAuthoritativeInsufficientFundsRefusalsMapToBalanceTooLow() {
        XCTAssertTrue(
            PaykitLivePaymentRails.isInsufficientFundsRefusal(
                Bitkit.ChannelFreeRailSendRefused(reason: "Not enough funds", quotedFeeSats: 5)
            )
        )
        XCTAssertTrue(
            PaykitLivePaymentRails.isInsufficientFundsRefusal(
                Bitkit.ChannelFreeRailSendRefused(
                    reason: "Failed",
                    underlying: SdkError.InsufficientFunds(tokenIdentifier: nil)
                )
            )
        )
        XCTAssertTrue(PaykitLivePaymentRails.isInsufficientFundsRefusal(SdkError.InsufficientFunds(tokenIdentifier: nil)))

        XCTAssertFalse(
            PaykitLivePaymentRails.isInsufficientFundsRefusal(
                Bitkit.ChannelFreeRailSendRefused(reason: "Fee over limit", quotedFeeSats: nil)
            )
        )
        XCTAssertFalse(
            PaykitLivePaymentRails.isInsufficientFundsRefusal(
                Bitkit.ChannelFreeRailSendRefused.restoredInvoiceUnverified()
            )
        )
        XCTAssertFalse(PaykitLivePaymentRails.isInsufficientFundsRefusal(NodeError.PaymentSendingFailed(message: "failed")))
        XCTAssertFalse(PaykitLivePaymentRails.isInsufficientFundsRefusal(NodeError.RouteNotFound(message: "no route")))
        XCTAssertFalse(PaykitLivePaymentRails.isInsufficientFundsRefusal(Bitkit.ChannelFreeRailUnavailable()))
    }
}

/// Lets one task wait until another says it is done.
private actor DoneSignal {
    private var isDone = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        guard !isDone else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func done() {
        isDone = true
        waiters.forEach { $0.resume() }
        waiters = []
    }
}
