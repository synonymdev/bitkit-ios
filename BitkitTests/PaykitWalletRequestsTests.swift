@testable import Bitkit
import BitkitCore
import Foundation
import LDKNode
import os
import Paykit
import UserNotifications
import XCTest

final class PaykitWalletRequestsTests: XCTestCase {
    private struct SendFailed: Error {}

    private actor FakeWallet: PaykitRequestsWallet {
        struct PayCall {
            let id: RequestId
            let options: PaymentOptions
            let stagedPlan: PaykitPaymentPlan?
        }

        private let plans: PaykitPaymentPlans
        private let orders: PaykitMemorySentRequests
        var oneTimeRequests: [OneTimeRequest] = []
        var recurring: [RecurringRequest] = []
        var acceptError: Error?
        private(set) var accepted: [RequestId] = []
        private(set) var periodCalls: [(id: RequestId, period: BillingPeriod, acceptedFirst: Bool)] = []
        private(set) var periodPublic: [Bool] = []
        private(set) var periodPlans: [PaykitPaymentPlan?] = []
        private(set) var acceptOptions: [AcceptOptions?] = []
        private(set) var periodConfirmed: [Int] = []
        var periodResults: [PaymentResult] = []
        var periodError: Error?
        var payResult = PaymentResult(decision: .outcome(outcome: .pending(attemptId: "a1")), publicFailures: [])
        var sendResult: Result<SentRequest, Error> = .failure(SendFailed())
        var activity: [[PayeeRequest]] = []
        var paymentList: [PaymentEntry] = []
        var outcomes: [PaymentOutcome] = []
        private(set) var payCalls: [PayCall] = []
        private(set) var cancelledRequests: [RequestId] = []
        private(set) var drafts: [(peer: Data, draft: RequestDraft, ordersAtSend: [PaykitSentRequest])] = []
        private(set) var cancelledRecords: [Data] = []
        private(set) var confirmedRecords: [Data] = []
        /// Stands in for the payee method's verification inside `confirmPayment`, and names the receipt it issued.
        var confirming: @Sendable (Data) -> String? = { _ in nil }
        var confirmErrors: [Error] = []
        private(set) var confirmDetails: [ReceiptDetails?] = []
        private(set) var paymentsReads = 0
        /// How long each read of the payments takes, so a test can chain outcome batches while one runs.
        var paymentsDelay: Duration?
        private(set) var acknowledged: [PaymentOutcome] = []
        private var failsAcknowledgement = false
        private(set) var resumes = 0

        init(plans: PaykitPaymentPlans, orders: PaykitMemorySentRequests) {
            self.plans = plans
            self.orders = orders
        }

        func set(paymentsDelay: Duration) {
            self.paymentsDelay = paymentsDelay
        }

        func set(requests: [OneTimeRequest]) {
            oneTimeRequests = requests
        }

        func set(payResult: PaymentResult) {
            self.payResult = payResult
        }

        /// Runs while the request is being sent, as a feed read that lands meanwhile would.
        private var duringSend: (@Sendable () -> Void)?

        func set(duringSend: @escaping @Sendable () -> Void) {
            self.duringSend = duringSend
        }

        func set(sendResult: Result<SentRequest, Error>) {
            self.sendResult = sendResult
        }

        func set(activity: [[PayeeRequest]]) {
            self.activity = activity
        }

        func set(confirming: @escaping @Sendable (Data) -> String?, deliveries: [String: MessageDelivery]) {
            self.confirming = confirming
            self.deliveries = deliveries
        }

        func failConfirm(with errors: [Error]) {
            confirmErrors = errors
        }

        func set(payments: [PaymentEntry], outcomes: [PaymentOutcome]) {
            paymentList = payments
            self.outcomes = outcomes
        }

        func requests() async throws -> [OneTimeRequest] {
            oneTimeRequests
        }

        func set(recurring: [RecurringRequest], acceptError: Error? = nil) {
            self.recurring = recurring
            self.acceptError = acceptError
        }

        func recurringRequests() async throws -> [RecurringRequest] {
            recurring
        }

        func acceptSubscription(id: RequestId, options: AcceptOptions?) async throws -> SentMessage {
            accepted.append(id)
            acceptOptions.append(options)
            if let acceptError {
                throw acceptError
            }
            return SentMessage(msgId: "m", delivery: .kept(batchId: Data([1])))
        }

        func payPeriod(id: RequestId, period: BillingPeriod, options: PaymentOptions) async throws -> PaymentResult {
            periodCalls.append((id, period, accepted.contains(id)))
            periodPublic.append(options.publicEndpointsConfirmed)
            periodPlans.append(plans.current)
            periodConfirmed.append(options.confirmedRefusals.count)
            if let periodError {
                throw periodError
            }
            return periodResults.isEmpty ? payResult : periodResults.removeFirst()
        }

        func set(periodResults: [PaymentResult]) {
            self.periodResults = periodResults
        }

        func set(periodError: Error?) {
            self.periodError = periodError
        }

        func payRequest(id: RequestId, options: PaymentOptions) async throws -> PaymentResult {
            payCalls.append(PayCall(id: id, options: options, stagedPlan: plans.current))
            if let sendDelay {
                try await Task.sleep(for: sendDelay)
            }
            return payResult
        }

        func cancelRequest(id: RequestId, reason _: String?) async throws -> String {
            cancelledRequests.append(id)
            return "msg"
        }

        var sendDelay: Duration?

        func set(sendDelay: Duration) {
            self.sendDelay = sendDelay
        }

        func sendRequest(to: Data, draft: RequestDraft) async throws -> SentRequest {
            drafts.append((to, draft, orders.saved))
            if let sendDelay {
                try await Task.sleep(for: sendDelay)
            }
            duringSend?()
            return try sendResult.get()
        }

        func payeeActivity() async throws -> [PayeeRequest] {
            activity.count > 1 ? activity.removeFirst() : activity.first ?? []
        }

        var deliveries: [String: MessageDelivery] = [:]

        func set(delivery: MessageDelivery, for msgId: String) {
            deliveries[msgId] = delivery
        }

        func messageDelivery(msgId: String) async throws -> MessageDelivery? {
            deliveries[msgId]
        }

        func cancelSentRequest(record: Data, reason _: String?) async throws -> String {
            cancelledRecords.append(record)
            return "msg"
        }

        func confirmPayment(record: Data, details: ReceiptDetails?) async throws -> String? {
            confirmDetails.append(details)
            if !confirmErrors.isEmpty {
                throw confirmErrors.removeFirst()
            }
            confirmedRecords.append(record)
            return confirming(record)
        }

        func payments() async throws -> [PaymentEntry] {
            paymentsReads += 1
            if let paymentsDelay {
                try await Task.sleep(for: paymentsDelay)
            }
            return paymentList
        }

        func paymentOutcomes() async throws -> [PaymentOutcome] {
            outcomes
        }

        func acknowledgePaymentOutcome(outcome: PaymentOutcome) async throws {
            acknowledged.append(outcome)
            if failsAcknowledgement {
                throw SendFailed()
            }
        }

        func set(failsAcknowledgement: Bool) {
            self.failsAcknowledgement = failsAcknowledgement
        }

        func resumePayments() async throws -> [PaymentOutcome] {
            resumes += 1
            return outcomes
        }

        func catchUp() async throws {}
    }

    private actor FakeEffects: PaykitOutcomeEffects {
        struct Applied: Equatable {
            let outcome: PaymentOutcome
            let paymentAttemptId: String?
            let attempt: PaykitMethodAttempt?
        }

        private(set) var applied: [Applied] = []

        func apply(_ outcome: PaymentOutcome, payment: PaymentEntry?, attempt: PaykitMethodAttempt?) async throws {
            applied.append(Applied(outcome: outcome, paymentAttemptId: payment?.attemptId, attempt: attempt))
        }
    }

    private struct Key {
        let publicKey: String
        let bytes: Data
    }

    /// Real keys, derived from secrets, since not every 32 bytes are a valid Pubky public key.
    private func key(_ seed: UInt8) throws -> Key {
        let raw = try BitkitCore.pubkyPublicKeyFromSecret(secretKeyHex: String(repeating: String(format: "%02x", seed), count: 32))
        let publicKey = try BitkitCore.normalizePubkyPublicKey(value: raw)
        return try Key(publicKey: publicKey, bytes: BitkitCore.pubkyPublicKeyToBytes(value: publicKey))
    }

    private var plans: PaykitPaymentPlans!
    private var orders: PaykitMemorySentRequests!
    private var journalStore: PaykitMemoryJournalStore!
    private var ledger: PaykitMemoryLedger!
    private var wallet: FakeWallet!
    private var effects: FakeEffects!

    override func setUp() {
        super.setUp()
        plans = PaykitPaymentPlans()
        orders = PaykitMemorySentRequests()
        journalStore = PaykitMemoryJournalStore()
        ledger = PaykitMemoryLedger()
        wallet = FakeWallet(plans: plans, orders: orders)
        effects = FakeEffects()
    }

    private func host(
        walletAvailable: Bool = true,
        receipts: PaykitReceiptTracking? = nil,
        verified: PaykitVerifiedPayment = .init(),
        creditAsking: PaykitCreditAsking? = nil
    ) -> PaykitWalletRequests {
        let wallet = wallet
        let effects = effects
        let scheduled = scheduled
        return PaykitWalletRequests(
            wallet: { walletAvailable ? wallet : nil },
            orders: orders,
            journal: PaykitMethodJournal(store: journalStore),
            ledger: ledger,
            plans: plans,
            effects: { effects },
            usdtAddress: { throw PaykitRequestsError.walletUnavailable },
            reminders: { requests in
                guard let read = await requests() else { return }
                scheduled.withLock { $0.append(read.map(\.id)) }
            },
            receipts: receipts ?? PaykitReceiptTracking(issued: { _, _, _ in }, refresh: { _ in }),
            verified: verified,
            creditAsking: creditAsking ?? PaykitCreditAsking(details: { _ in nil }, ask: { _, _ in })
        )
    }

    /// Each reminder refresh, with the requests it scheduled from.
    private let scheduled = OSAllocatedUnfairLock<[[RequestId]]>(initialState: [])

    private let requestId = RequestId(payee: Data(repeating: 7, count: 32), requestHash: Data(repeating: 1, count: 32))
    private let lightningPlan = PaykitPaymentPlan(rail: .lightning, amountSats: 1500)

    private func refusing(_ refusal: PaymentRefusal, code: String = "payment_refused") -> PaymentResult {
        PaymentResult(decision: .error(error: .NeedsUser(failure: PaykitFakeFailure(code: code, refusal: refusal))), publicFailures: [])
    }

    private func doubt(otherAppFailed: Int = 0, pendingAtMethod: Int = 0, unknown: Int = 0, unverifiedHistory: Bool = false) -> PriorPaymentDoubt {
        PriorPaymentDoubt(
            obligation: Data([9]), step: nil, restored: [], unknown: (0 ..< unknown).map { "u\($0)" }, orphaned: [],
            nextPossiblyDuplicate: true, pendingAtMethod: (0 ..< pendingAtMethod).map { "p\($0)" },
            otherAppFailed: (0 ..< otherAppFailed).map { "o\($0)" }, divergent: false, afterDistrust: false, earlyPin: false,
            beforeLoss: nil, unverifiedHistory: unverifiedHistory
        )
    }

    private func confirmation(_ result: PaykitPayResult) -> PaykitPaymentConfirmation? {
        if case let .needsConfirmation(question) = result {
            return question
        }
        return nil
    }

    private func oneTime(
        payee: Data,
        value: String = "0.000015",
        status: OneTimeRequestStatus = .open,
        receipt: Receipt? = nil
    ) -> OneTimeRequest {
        OneTimeRequest(
            id: RequestId(payee: payee, requestHash: Data(repeating: 2, count: 32)), record: Data([3]),
            amount: Amount(asset: PaykitBitcoin.asset, value: value), paymentReference: "Coffee", label: nil,
            proposalExpiresAtMs: 1_800_000_000_000, status: status, held: nil, manualOnly: true, divergent: false, receipt: receipt
        )
    }

    private func payee(_ record: UInt8, hash: Data?, status: PayeeStatus, recurring: Bool = false) -> PayeeRequest {
        PayeeRequest(
            record: Data([record]), payer: Data(repeating: 4, count: 32), requestHash: hash, amount: nil, label: nil, attemptId: nil,
            status: status, divergent: false, recurring: recurring, periods: []
        )
    }

    private func paymentEntry(_ attemptId: String, stage: PaymentStage = .finished) -> PaymentEntry {
        PaymentEntry(
            attemptId: attemptId, attempt: PaykitFakeDoubtfulAttempt(attemptId), obligation: Data([1]), payee: Data([2]), requestHash: nil,
            period: nil, amount: PaykitBitcoin.amount(sats: 1500), endpoint: PaykitBitcoin.lightningBolt11, stage: stage,
            restored: false, paidByMethod: true, recordHeld: false, paid: nil, rate: nil, receipt: nil
        )
    }

    // MARK: Incoming requests

    func testIncomingRequestsCarryPayeeAmountNoteAndExpiry() async throws {
        let contact = try key(1)
        await wallet.set(requests: [oneTime(payee: contact.bytes), oneTime(payee: Data([1, 2, 3]))])

        let requests = try await host().incomingRequests()

        XCTAssertEqual(requests.count, 1, "a request from a payee whose key doesn't read is left out")
        let request = try XCTUnwrap(requests.first)
        XCTAssertEqual(request.payee, contact.publicKey)
        XCTAssertEqual(request.sats, 1500)
        XCTAssertEqual(request.note, "Coffee")
        XCTAssertEqual(request.expiresAt, Date(timeIntervalSince1970: 1_800_000_000))
        XCTAssertTrue(request.manualOnly)
        XCTAssertEqual(request.status, .payable)
        XCTAssertTrue(request.isPayable)
    }

    func testRequestStatusMapsWhatTheUserCanDo() {
        let cases: [(OneTimeRequestStatus, PaykitIncomingRequest.Status)] = [
            (.open, .payable),
            (.beingPaidHere, .beingPaid),
            (.beingHandledByOtherWallet, .handledElsewhere),
            (.mayBePaid, .mayBePaid),
            (.paid, .paid),
            (.rejected, .declined),
            (.cancelled, .cancelled),
            (.expired, .expired),
            (.held, .held),
            (.divergent, .held),
            (.blocked, .blocked),
            (.other, .unavailable),
        ]
        for (status, expected) in cases {
            XCTAssertEqual(PaykitIncomingRequest.status(status, receipted: false), expected, "\(expected)")
            XCTAssertEqual(PaykitIncomingRequest.status(status, receipted: true), .paid, "a receipt means paid")
        }
    }

    func testOnlyAnUnpaidDoubtfulHeldOrBlockedRequestCanBePaid() throws {
        let contact = try key(1)
        let payable: [OneTimeRequestStatus] = [.open, .mayBePaid, .held, .divergent, .blocked]
        let notPayable: [OneTimeRequestStatus] = [.beingPaidHere, .beingHandledByOtherWallet, .paid, .rejected, .cancelled, .expired, .other]
        for status in payable {
            XCTAssertTrue(PaykitIncomingRequest(oneTime(payee: contact.bytes, status: status), payee: contact.publicKey).isPayable)
        }
        for status in notPayable {
            XCTAssertFalse(PaykitIncomingRequest(oneTime(payee: contact.bytes, status: status), payee: contact.publicKey).isPayable)
        }
        let receipt = Receipt(
            record: Data([1]), payee: contact.bytes, requestHash: nil, period: nil, attemptId: "a1", messageId: "m1", acceptedAtMs: nil,
            paymentReference: nil, metadataJson: nil
        )
        let receipted = PaykitIncomingRequest(oneTime(payee: contact.bytes, receipt: receipt), payee: contact.publicKey)
        XCTAssertEqual(receipted.status, .paid)
        XCTAssertFalse(receipted.isPayable)
    }

    func testAFractionOfASatHasNoWholeSats() throws {
        let contact = try key(1)
        let request = PaykitIncomingRequest(oneTime(payee: contact.bytes, value: "0.00001500001"), payee: contact.publicKey)
        XCTAssertNil(request.sats)
    }

    // MARK: Paying

    func testPayStagesThePlanOnlyWhilePaykitPaysAndActsOnTheOutcome() async throws {
        let outcome = PaymentOutcome.paid(attemptId: "a1", proofMessageId: nil)
        await wallet.set(payResult: PaymentResult(decision: .outcome(outcome: outcome), publicFailures: []))
        await wallet.set(payments: [paymentEntry("a0"), paymentEntry("a1")], outcomes: [])
        let attempt = PaykitMethodAttempt(
            attemptId: "a1", endpoint: PaykitBitcoin.lightningBolt11, payload: "lnbcrt1", amountValue: "0.000015", rail: .lightning,
            createdAtMs: 1
        )
        journalStore = PaykitMemoryJournalStore([attempt])

        let result = try await host().pay(requestId, plan: lightningPlan, confirmed: [])

        XCTAssertEqual(result, .outcome(outcome))
        let calls = await wallet.payCalls
        let call = try XCTUnwrap(calls.first)
        XCTAssertEqual(call.id, requestId)
        var reviewed = lightningPlan
        reviewed.isRequestReview = true
        XCTAssertEqual(call.stagedPlan, reviewed, "The plan is the request's review")
        XCTAssertNil(plans.current, "the plan is cleared once Paykit answers")
        let applied = await effects.applied
        XCTAssertEqual(applied, [FakeEffects.Applied(outcome: outcome, paymentAttemptId: "a1", attempt: attempt)])
        let acknowledged = await wallet.acknowledged
        XCTAssertEqual(acknowledged, [outcome])
        XCTAssertEqual(ledger.saved, ["a1": .paid])
    }

    func testASecondPaymentWaitsForTheFirstsPlanToEnd() async throws {
        let first = PaykitPaymentPlan.spending(sats: 100, onchainFeeCapSats: nil)
        let second = PaykitPaymentPlan(rail: .onchain, amountSats: 200, satsPerVbyte: 5)
        let plans = try XCTUnwrap(plans)
        let (started, firstStarted) = AsyncStream.makeStream(of: Void.self)
        let (release, releaseFirst) = AsyncStream.makeStream(of: Void.self)

        let paying = Task {
            try await plans.during(first) {
                firstStarted.yield()
                for await _ in release {
                    break
                }
            }
        }
        for await _ in started {
            break
        }
        let secondSaw = Task { try await plans.during(second) { plans.current } }
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(plans.current, first, "The second payment never stages its plan over the first's")

        releaseFirst.yield()
        try await paying.value
        let seen = try await secondSaw.value
        XCTAssertEqual(seen, second)
        XCTAssertNil(plans.current)
    }

    func testAPaymentCancelledWhileWaitingItsTurnPaysNothing() async throws {
        let first = PaykitPaymentPlan.spending(sats: 100, onchainFeeCapSats: nil)
        let second = PaykitPaymentPlan(rail: .onchain, amountSats: 200, satsPerVbyte: 5)
        let plans = try XCTUnwrap(plans)
        let (started, firstStarted) = AsyncStream.makeStream(of: Void.self)
        let (release, releaseFirst) = AsyncStream.makeStream(of: Void.self)
        let paying = Task {
            try await plans.during(first) {
                firstStarted.yield()
                for await _ in release {
                    break
                }
            }
        }
        for await _ in started {
            break
        }
        let paid = OSAllocatedUnfairLock(initialState: false)
        let waiting = Task { try await plans.during(second) { paid.withLock { $0 = true } } }
        try? await Task.sleep(for: .milliseconds(50))
        waiting.cancel()

        releaseFirst.yield()
        try await paying.value
        do {
            try await waiting.value
            XCTFail("A cancelled payment ends with a cancellation")
        } catch is CancellationError {}
        XCTAssertFalse(paid.withLock { $0 })
        XCTAssertNil(plans.current)
    }

    func testConfirmedRefusalsGoBackToPaykitAsTheSameRefusals() async throws {
        let refusal = PaykitFakeRefusal(.mayBePaid(doubt: doubt(unknown: 1)))

        _ = try await host().pay(requestId, plan: lightningPlan, confirmed: [refusal])

        let calls = await wallet.payCalls
        let call = try XCTUnwrap(calls.first)
        XCTAssertEqual(call.options.confirmedRefusals.count, 1)
        XCTAssertTrue(call.options.confirmedRefusals.first === refusal)
    }

    func testAMaybePaidRefusalAsksTheUserWithItsDoubt() async throws {
        let refusal = PaykitFakeRefusal(.mayBePaid(doubt: doubt(otherAppFailed: 2, pendingAtMethod: 1, unknown: 3)))
        await wallet.set(payResult: refusing(refusal, code: "may_be_paid"))

        let questionResult = try await host().pay(requestId, plan: lightningPlan, confirmed: [])
        let question = try XCTUnwrap(confirmation(questionResult))

        XCTAssertEqual(question.reason, .mayBePaid(otherAppFailed: 2, pendingAtMethod: 1, unknown: 3))
        XCTAssertTrue(question.refusal === refusal)
    }

    func testAMaybePaidRefusalOverUnverifiedHistorySaysSoInTheQuestion() async throws {
        await wallet.set(payResult: refusing(PaykitFakeRefusal(.mayBePaid(doubt: doubt(unknown: 1, unverifiedHistory: true))), code: "may_be_paid"))

        let result = try await host().pay(requestId, plan: lightningPlan, confirmed: [])
        let question = try XCTUnwrap(confirmation(result))

        XCTAssertEqual(question.reason, .mayBePaid(otherAppFailed: 0, pendingAtMethod: 0, unknown: 1, unverifiedHistory: true))
        XCTAssertEqual(
            PaymentRequestConfirmationCopy.messageKeys(question.reason),
            ["wallet__payment_request_may_be_paid", "wallet__payment_request_unverified_history"]
        )
    }

    func testAMaybePaidRefusalWithoutItsEvidenceIsRefused() async throws {
        await wallet.set(payResult: refusing(PaykitFakeRefusal(.mayBePaid(doubt: nil)), code: "may_be_paid"))

        let result = try await host().pay(requestId, plan: lightningPlan, confirmed: [])

        XCTAssertEqual(result, .refused(code: "may_be_paid"))
    }

    func testBlockedAndHeldAfterRestoreAskTheUser() async throws {
        let blocked = PaykitFakeRefusal(.blocked(payee: Data([7]), request: requestId, period: nil, amount: PaykitBitcoin.amount(sats: 1500)))
        let held = PaykitFakeRefusal(.heldAfterRestore(record: Data([3])))

        await wallet.set(payResult: refusing(blocked, code: "blocked"))
        let blockedQuestionResult = try await host().pay(requestId, plan: lightningPlan, confirmed: [])
        let blockedQuestion = try XCTUnwrap(confirmation(blockedQuestionResult))
        await wallet.set(payResult: refusing(held, code: "held_after_restore"))
        let heldQuestionResult = try await host().pay(requestId, plan: lightningPlan, confirmed: [])
        let heldQuestion = try XCTUnwrap(confirmation(heldQuestionResult))

        XCTAssertEqual(blockedQuestion.reason, .blocked)
        XCTAssertTrue(blockedQuestion.refusal === blocked)
        XCTAssertEqual(heldQuestion.reason, .heldAfterRestore)
        XCTAssertTrue(heldQuestion.refusal === held)
    }

    func testAFailedAttemptAsksAboutTheRefusalBehindIt() async throws {
        let underlying = PaykitFakeRefusal(.mayBePaid(doubt: doubt(otherAppFailed: 1)))
        await wallet.set(payResult: refusing(PaykitFakeRefusal(.attemptFailed, underlying: underlying), code: "attempt_failed"))

        let questionResult = try await host().pay(requestId, plan: lightningPlan, confirmed: [])
        let question = try XCTUnwrap(confirmation(questionResult))

        XCTAssertEqual(question.reason, .mayBePaid(otherAppFailed: 1, pendingAtMethod: 0, unknown: 0))
        XCTAssertTrue(question.refusal === underlying, "the user confirms the refusal behind the failed attempt")

        await wallet.set(payResult: refusing(PaykitFakeRefusal(.attemptFailed), code: "attempt_failed"))
        let bare = try await host().pay(requestId, plan: lightningPlan, confirmed: [])
        XCTAssertEqual(bare, .refused(code: "attempt_failed"))
    }

    func testAPaymentPaykitCantTellTheOutcomeOfIsNeverRefused() async throws {
        let failure = PaykitFakeFailure(code: "outcome_unknown")
        await wallet.set(payResult: PaymentResult(decision: .error(error: .OutcomeUnknown(failure: failure)), publicFailures: []))

        let result = try await host().pay(requestId, plan: lightningPlan, confirmed: [])

        XCTAssertEqual(result, .unknown)
    }

    func testARefusalTheUserCantConfirmIsRefusedWithItsCode() async throws {
        await wallet.set(payResult: refusing(PaykitFakeRefusal(.notFound), code: "not_found"))

        let result = try await host().pay(requestId, plan: lightningPlan, confirmed: [])

        XCTAssertEqual(result, .refused(code: "not_found"))
        let applied = await effects.applied
        XCTAssertTrue(applied.isEmpty)
    }

    func testPayingWithoutAnOpenWalletThrows() async {
        do {
            _ = try await host(walletAvailable: false).pay(requestId, plan: lightningPlan, confirmed: [])
            XCTFail("Nothing is paid without a wallet")
        } catch {
            XCTAssertEqual(error as? PaykitRequestsError, .walletUnavailable)
        }
        XCTAssertNil(plans.current)
    }

    func testDeclineCancelsTheRequest() async throws {
        try await host().decline(requestId)

        let cancelled = await wallet.cancelledRequests
        XCTAssertEqual(cancelled, [requestId])
    }

    // MARK: Record read owed

    func testARecordReadOwedEditIsRetriedAfterAReceiveUpToThreeTimes() async throws {
        let owed = WalletError.RetryLater(failure: PaykitFakeFailure(code: "record_read_owed"))
        var calls = 0
        var receives = 0
        do {
            _ = try await PaykitRecordReadOwed.retrying(receive: { receives += 1 }) { () async throws -> Int in
                calls += 1
                throw owed
            }
            XCTFail("The last refusal is thrown")
        } catch {
            XCTAssertTrue(PaykitRecordReadOwed.isRecordReadOwed(error))
        }
        XCTAssertEqual(calls, 3)
        XCTAssertEqual(receives, 2)

        calls = 0
        receives = 0
        let value = try await PaykitRecordReadOwed.retrying(receive: { receives += 1 }) { () async throws -> Int in
            calls += 1
            if calls == 1 {
                throw WalletError.NeedsUser(failure: PaykitFakeFailure(code: "record_read_owed"))
            }
            return 7
        }
        XCTAssertEqual(value, 7)
        XCTAssertEqual(calls, 2)
        XCTAssertEqual(receives, 1)
    }

    func testOnlyARecordReadOwedRefusalIsRetried() async {
        let errors: [Error] = [
            WalletError.Permanent(failure: PaykitFakeFailure(code: "record_read_owed")),
            WalletError.RetryLater(failure: PaykitFakeFailure(code: "quota_exceeded")),
            WalletError.Closed,
            SendFailed(),
        ]
        for error in errors {
            var calls = 0
            var receives = 0
            do {
                _ = try await PaykitRecordReadOwed.retrying(receive: { receives += 1 }) { () async throws -> Int in
                    calls += 1
                    throw error
                }
            } catch {}
            XCTAssertEqual(calls, 1)
            XCTAssertEqual(receives, 0)
        }
        XCTAssertTrue(PaykitRecordReadOwed.isRecordReadOwed(WalletError.NotSent(failure: PaykitFakeFailure(code: "record_read_owed"))))
    }

    // MARK: Sending requests

    func testSendRequestKeepsTheOrderBeforeSendingAndRecordsItsHash() async throws {
        let payer = try key(2)
        let hash = Data(repeating: 5, count: 32)
        await wallet.set(sendResult: .success(SentRequest(
            msgId: "m1", delivery: .accepted(acceptedAtMs: 1), request: RequestId(payee: Data(repeating: 7, count: 32), requestHash: hash)
        )))
        let address = "bcrt1q6rhpng9evdsfnn833a4f4vej0asu6dk5srld6x"
        let endpoints = [
            ListEndpoint(identifier: PaykitBitcoin.lightningLnurl, payload: "lnurl1"),
            ListEndpoint(identifier: PaykitBitcoin.lightningBolt11, payload: "lnbcrt1"),
            ListEndpoint(identifier: PaykitBitcoin.onchainIdentifiers()[0], payload: address),
        ]
        let expiry = Date(timeIntervalSince1970: 1_800_000_000)

        let order = try await host().sendRequest(to: payer.publicKey, sats: 1500, note: "Lunch", expiresAt: expiry, endpoints: endpoints)

        let drafts = await wallet.drafts
        let sent = try XCTUnwrap(drafts.first)
        XCTAssertEqual(sent.peer, payer.bytes)
        XCTAssertEqual(sent.ordersAtSend.map(\.id), [order.id], "the order is kept before the request goes out")
        XCTAssertEqual(sent.ordersAtSend.first?.status, .sending)
        XCTAssertEqual(sent.draft.amount, PaykitBitcoin.amount(sats: 1500))
        XCTAssertEqual(sent.draft.destination, .endpoints(endpoints: endpoints))
        XCTAssertEqual(sent.draft.paymentReference, "Lunch")
        XCTAssertEqual(sent.draft.proposalExpiresAtMs, 1_800_000_000_000)
        XCTAssertNil(sent.draft.recurrence)
        XCTAssertEqual(order.status, .requested)
        XCTAssertEqual(order.requestHash, hash)
        XCTAssertEqual(order.invoice, "lnbcrt1")
        XCTAssertEqual(order.address, address)
        XCTAssertEqual(orders.saved, [order])
    }

    func testAQueuedRequestShowsRequestedOnlyOnceThePayersInboxAcceptsIt() async throws {
        let payer = try key(2)
        let hash = Data(repeating: 5, count: 32)
        await wallet.set(sendResult: .success(SentRequest(
            msgId: "m1", delivery: .kept(batchId: Data([1])), request: RequestId(payee: Data(repeating: 7, count: 32), requestHash: hash)
        )))
        let endpoints = [ListEndpoint(identifier: PaykitBitcoin.lightningBolt11, payload: "lnbcrt1")]

        let order = try await host().sendRequest(to: payer.publicKey, sats: 1500, note: "Lunch", expiresAt: nil, endpoints: endpoints)
        XCTAssertEqual(order.status, .sending, "A kept batch hasn't reached the payer yet")
        XCTAssertEqual(order.msgId, "m1")

        // The payee's own record reads requested before delivery.
        await wallet.set(activity: [[payee(1, hash: hash, status: .requested)]])
        await wallet.set(delivery: .queued(tries: 1, lastError: nil), for: "m1")
        try await host().followOrders(wallet)
        XCTAssertEqual(orders.saved.first?.status, .sending)

        await wallet.set(delivery: .accepted(acceptedAtMs: 2), for: "m1")
        try await host().followOrders(wallet)
        XCTAssertEqual(orders.saved.first?.status, .requested)
        XCTAssertEqual(orders.saved.first?.record, Data([1]))
    }

    func testTheFeedLeavesARequestWhoseSendIsUnderWaySending() async throws {
        let payer = try key(2)
        let hash = Data(repeating: 5, count: 32)
        await wallet.set(sendResult: .success(SentRequest(
            msgId: "m1", delivery: .queued(tries: 1, lastError: nil), request: RequestId(payee: Data(repeating: 7, count: 32), requestHash: hash)
        )))
        await wallet.set(sendDelay: .milliseconds(100))
        // The payee's own record, which reads requested before the payer's inbox has the request.
        await wallet.set(activity: [[PayeeRequest(
            record: Data([1]), payer: payer.bytes, requestHash: hash, amount: PaykitBitcoin.amount(sats: 1500), label: nil, attemptId: nil,
            status: .requested, divergent: false, recurring: false, periods: []
        )]])
        let host = host()
        let endpoints = [ListEndpoint(identifier: PaykitBitcoin.lightningBolt11, payload: "lnbcrt1")]
        let sending = Task { try await host.sendRequest(to: payer.publicKey, sats: 1500, note: "", expiresAt: nil, endpoints: endpoints) }
        try await Task.sleep(for: .milliseconds(20))

        try await host.followOrders(wallet)
        let order = try await sending.value

        XCTAssertEqual(order.status, .sending, "Only the send's delivery says the payer has it")
        XCTAssertEqual(orders.saved.first?.msgId, "m1")
    }

    func testARequestWhoseDeliveryEndedShowsFailed() async throws {
        let payer = try key(2)
        await wallet.set(sendResult: .success(SentRequest(msgId: "m1", delivery: .queued(tries: 1, lastError: nil), request: nil)))
        let endpoints = [ListEndpoint(identifier: PaykitBitcoin.lightningBolt11, payload: "lnbcrt1")]
        _ = try await host().sendRequest(to: payer.publicKey, sats: 1500, note: "", expiresAt: nil, endpoints: endpoints)

        await wallet.set(delivery: .failed(reason: "expired", failedAtMs: 3), for: "m1")
        try await host().followOrders(wallet)

        XCTAssertEqual(orders.saved.first?.status, .failed)
    }

    func testAFailedDeliveryStaysFailedThoughThePayeesOwnRecordReadsRequested() async throws {
        let payer = try key(2)
        let hash = Data(repeating: 5, count: 32)
        await wallet.set(sendResult: .success(SentRequest(
            msgId: "m1", delivery: .queued(tries: 1, lastError: nil), request: RequestId(payee: Data(repeating: 7, count: 32), requestHash: hash)
        )))
        let endpoints = [ListEndpoint(identifier: PaykitBitcoin.lightningBolt11, payload: "lnbcrt1")]
        _ = try await host().sendRequest(to: payer.publicKey, sats: 1500, note: "", expiresAt: nil, endpoints: endpoints)
        await wallet.set(activity: [[payee(1, hash: hash, status: .requested)]])
        await wallet.set(delivery: .failed(reason: "expired", failedAtMs: 3), for: "m1")

        try await host().followOrders(wallet)
        XCTAssertEqual(orders.saved.first?.status, .failed)
        try await host().followOrders(wallet)

        XCTAssertEqual(orders.saved.first?.status, .failed, "A later read of the same record never undoes the failure")
    }

    func testAClosingWalletWaitsForARequestSendUnderWay() async throws {
        let payer = try key(2)
        await wallet.set(sendResult: .success(SentRequest(msgId: "m1", delivery: .accepted(acceptedAtMs: 1), request: nil)))
        await wallet.set(sendDelay: .milliseconds(100))
        let host = host()
        let endpoints = [ListEndpoint(identifier: PaykitBitcoin.lightningBolt11, payload: "lnbcrt1")]
        let sending = Task { try await host.sendRequest(to: payer.publicKey, sats: 1500, note: "", expiresAt: nil, endpoints: endpoints) }
        try await Task.sleep(for: .milliseconds(20))

        await host.ordersSettled()

        XCTAssertEqual(orders.saved.first?.status, .requested, "The send wrote its order before the close went on")
        _ = try await sending.value
    }

    func testAClosingWalletWaitsForAPaymentUnderWay() async throws {
        let outcome = PaymentOutcome.paid(attemptId: "a1", proofMessageId: nil)
        await wallet.set(payResult: PaymentResult(decision: .outcome(outcome: outcome), publicFailures: []))
        await wallet.set(payments: [paymentEntry("a1")], outcomes: [])
        await wallet.set(sendDelay: .milliseconds(100))
        let host = host()
        let paying = Task { try await host.pay(requestId, plan: lightningPlan, confirmed: []) }
        try await Task.sleep(for: .milliseconds(20))

        await host.ordersSettled()

        let applied = await effects.applied
        XCTAssertFalse(applied.isEmpty, "The payment acted on its outcome before the close went on")
        _ = try await paying.value
    }

    func testASendKeepsWhatTheFeedMatchedToTheOrderWhileItRan() async throws {
        let payer = try key(2)
        let hash = Data(repeating: 5, count: 32)
        await wallet.set(sendResult: .success(SentRequest(
            msgId: "m1", delivery: .kept(batchId: Data([1])), request: RequestId(payee: Data(repeating: 7, count: 32), requestHash: hash)
        )))
        let orders = try XCTUnwrap(orders)
        await wallet.set(duringSend: {
            var matched = orders.saved
            matched[0].record = Data([3])
            matched[0].status = .accepted
            try? orders.save(matched)
        })

        let endpoints = [ListEndpoint(identifier: PaykitBitcoin.lightningBolt11, payload: "lnbcrt1")]
        let order = try await host().sendRequest(to: payer.publicKey, sats: 1500, note: "Lunch", expiresAt: nil, endpoints: endpoints)

        XCTAssertEqual(orders.saved.first?.record, Data([3]), "The record the feed matched stays")
        XCTAssertEqual(orders.saved.first?.status, .accepted, "The status the feed moved on stays")
        XCTAssertEqual(orders.saved.first?.requestHash, hash)
        XCTAssertEqual(order.status, .accepted)
    }

    func testARequestWithoutANoteCarriesAReferenceBothAppsReadAsNoNote() async throws {
        let payer = try key(2)
        await wallet.set(sendResult: .success(SentRequest(
            msgId: "m1", delivery: .kept(batchId: Data([1])),
            request: RequestId(payee: Data(repeating: 7, count: 32), requestHash: Data(repeating: 5, count: 32))
        )))

        let order = try await host().sendRequest(to: payer.publicKey, sats: 1500, note: "", expiresAt: nil, endpoints: [])

        let drafts = await wallet.drafts
        let reference = try XCTUnwrap(drafts.first).draft.paymentReference
        let hex = order.id.uuidString.lowercased().replacingOccurrences(of: "-", with: "")
        XCTAssertEqual(reference, "bitkit-\(hex.prefix(8))")
        XCTAssertEqual(PaykitPaymentReference.note(reference), "")
        XCTAssertEqual(PaykitPaymentReference.note("bitkit-0a1b2c3d"), "", "Android's generated reference reads as no note too")
        XCTAssertEqual(PaykitPaymentReference.note("bitkit-lunch"), "bitkit-lunch")
        XCTAssertEqual(PaykitPaymentReference.note("Lunch"), "Lunch")
    }

    func testARequestPaykitDidntSendRemovesItsOrder() async throws {
        let payer = try key(2)
        await wallet.set(sendResult: .failure(WalletError.NotSent(failure: PaykitFakeFailure(code: "not_sent"))))

        do {
            _ = try await host().sendRequest(to: payer.publicKey, sats: 1500, note: "", expiresAt: nil, endpoints: [])
            XCTFail("The send error reaches the caller")
        } catch is WalletError {}

        let drafts = await wallet.drafts
        XCTAssertEqual(drafts.first?.ordersAtSend.count, 1)
        XCTAssertEqual(orders.saved, [])
    }

    func testAnUnansweredSendKeepsItsOrder() async throws {
        let payer = try key(2)

        do {
            _ = try await host().sendRequest(to: payer.publicKey, sats: 1500, note: "", expiresAt: nil, endpoints: [])
            XCTFail("The send error reaches the caller")
        } catch is SendFailed {}

        XCTAssertEqual(orders.saved.map(\.status), [.sending], "A send that may have landed is matched by the feed later")
    }

    func testARequestToAKeyThatDoesntReadIsNeverSent() async {
        do {
            _ = try await host().sendRequest(to: "not-a-key", sats: 1500, note: "", expiresAt: nil, endpoints: [])
            XCTFail("An invalid key is refused")
        } catch {
            XCTAssertEqual(error as? PaykitRequestsError, .invalidPublicKey)
        }
        let drafts = await wallet.drafts
        XCTAssertTrue(drafts.isEmpty)
        XCTAssertEqual(orders.saved, [])
    }

    func testSentRequestsAreNewestFirst() async throws {
        let older = PaykitSentRequest(
            id: UUID(), payer: "a", sats: 1, note: "", createdAt: Date(timeIntervalSince1970: 1), expiresAt: nil, invoice: nil, address: nil
        )
        let newer = PaykitSentRequest(
            id: UUID(), payer: "b", sats: 2, note: "", createdAt: Date(timeIntervalSince1970: 2), expiresAt: nil, invoice: nil, address: nil
        )
        orders = PaykitMemorySentRequests([older, newer])

        let listed = try await host().sentRequests()

        XCTAssertEqual(listed.map(\.id), [newer.id, older.id])
    }

    func testCancellingASentRequestCancelsItsRecordAndMarksTheOrder() async throws {
        var recorded = PaykitSentRequest(
            id: UUID(), payer: "a", sats: 1, note: "", createdAt: Date(), expiresAt: nil, invoice: nil, address: nil
        )
        recorded.record = Data([8])
        let unrecorded = PaykitSentRequest(
            id: UUID(), payer: "b", sats: 1, note: "", createdAt: Date(), expiresAt: nil, invoice: nil, address: nil
        )
        orders = PaykitMemorySentRequests([recorded, unrecorded])

        try await host().cancelSentRequest(recorded.id)
        do {
            try await host().cancelSentRequest(unrecorded.id)
            XCTFail("A request whose record isn't known can't be cancelled at the payer")
        } catch {
            XCTAssertEqual(error as? PaykitRequestsError, .unknownRequest)
        }

        let cancelled = await wallet.cancelledRecords
        XCTAssertEqual(cancelled, [Data([8])])
        XCTAssertEqual(orders.saved.map(\.status), [.cancelled, .sending])
        do {
            try await host().cancelSentRequest(UUID())
            XCTFail("An unknown order can't be cancelled")
        } catch {
            XCTAssertEqual(error as? PaykitRequestsError, .unknownRequest)
        }
    }

    // MARK: Feed

    func testAfterReceiveConfirmsOnlyOneTimeRequestsWithAProof() async {
        let hash = Data(repeating: 5, count: 32)
        var order = PaykitSentRequest(
            id: UUID(), payer: "a", sats: 1500, note: "", createdAt: Date(), expiresAt: nil, invoice: nil, address: nil
        )
        order.requestHash = hash
        order.status = .requested
        orders = PaykitMemorySentRequests([order])
        wallet = FakeWallet(plans: plans, orders: orders)
        await wallet.set(activity: [
            [
                payee(1, hash: hash, status: .proofReceived),
                payee(2, hash: Data(repeating: 6, count: 32), status: .proofReceived, recurring: true),
                payee(3, hash: nil, status: .proofReceived),
                payee(4, hash: Data(repeating: 7, count: 32), status: .requested),
            ],
            [payee(1, hash: hash, status: .receipted)],
        ])

        await host().afterReceive(wallet)

        let confirmed = await wallet.confirmedRecords
        XCTAssertEqual(confirmed, [Data([1])])
        XCTAssertEqual(orders.saved.first?.status, .paid)
        XCTAssertEqual(orders.saved.first?.record, Data([1]))
    }

    func testTwoUnansweredOrdersToOnePayerForOneAmountStayUnlinked() throws {
        let payer = try key(2)
        func order(_ sats: UInt64) -> PaykitSentRequest {
            PaykitSentRequest(
                id: UUID(), payer: payer.publicKey, sats: sats, note: "", createdAt: Date(), expiresAt: nil, invoice: nil, address: nil
            )
        }
        func record(_ id: UInt8) -> PayeeRequest {
            PayeeRequest(
                record: Data([id]), payer: payer.bytes, requestHash: Data(repeating: id, count: 32),
                amount: PaykitBitcoin.amount(sats: 1500), label: nil, attemptId: nil, status: .requested, divergent: false,
                recurring: false, periods: []
            )
        }
        let first = order(1500)
        let second = order(1500)

        // Only one record has landed: it may be either order's, so neither takes it and neither can cancel the other's.
        XCTAssertNil(PaykitWalletRequests.unlinkedRecord(of: first, in: [record(7)], orders: [first, second]))
        XCTAssertNil(PaykitWalletRequests.unlinkedRecord(of: second, in: [record(7), record(8)], orders: [first, second]))
        XCTAssertEqual(
            PaykitWalletRequests.unlinkedRecord(of: first, in: [record(7)], orders: [first, order(2100)]),
            Data(repeating: 7, count: 32),
            "An order alone with its payer and amount still takes the one record"
        )
    }

    @MainActor
    func testALongNoteTheInvoiceCouldntCarryShowsOnTheLightningPaymentReceivedAndSent() throws {
        let invoice = ChannelFreeRailTests.invoice
        let hash = try String(Bolt11Invoice.fromStr(invoiceStr: invoice).paymentHash())
        let note = String(repeating: "a", count: PaymentRequestEndpoints.maxInvoiceDescriptionBytes + 1)
        let order = PaykitSentRequest(
            id: UUID(), payer: "a", sats: 20, note: note, createdAt: Date(), expiresAt: nil, invoice: invoice, address: nil
        )
        let message = { (description: String, direction: LDKNode.PaymentDirection) in
            ActivityService.requestMessage(
                description, paymentHash: hash, direction: direction,
                sentRequestNote: { PaykitSentRequest.note(forPaymentHash: $0, in: [order]) },
                paidRequestNote: { _ in nil }
            )
        }

        XCTAssertEqual(message("", .inbound), note)
        XCTAssertEqual(message(String(repeating: "0", count: 64), .inbound), note, "A description hash is no note")
        XCTAssertEqual(message("Coffee", .inbound), "Coffee", "The invoice's own description stays")
        XCTAssertEqual(message("", .outbound), "", "A sent payment shows no note of a request this wallet sent")
        XCTAssertEqual(
            ActivityService.requestMessage(
                "", paymentHash: "other", direction: .inbound, sentRequestNote: { PaykitSentRequest.note(forPaymentHash: $0, in: [order]) },
                paidRequestNote: { _ in nil }
            ),
            "",
            "Only the request sent with that invoice gives its note"
        )
    }

    func testASentRequestExpiresOnlyWhileThePayerHasntAcceptedIt() {
        let expiry = Date(timeIntervalSince1970: 1000)
        func order(_ status: PaykitSentRequest.Status, expiresAt: Date? = expiry) -> PaykitSentRequest {
            var order = PaykitSentRequest(
                id: UUID(), payer: "a", sats: 1, note: "", createdAt: Date(timeIntervalSince1970: 0), expiresAt: expiresAt,
                invoice: nil, address: nil
            )
            order.status = status
            return order
        }
        let before = Date(timeIntervalSince1970: 999)
        let after = Date(timeIntervalSince1970: 1001)

        XCTAssertEqual(order(.requested).shownStatus(at: before), .requested)
        XCTAssertEqual(order(.requested).shownStatus(at: after), .expired)
        XCTAssertEqual(order(.sending).shownStatus(at: after), .expired)
        XCTAssertEqual(order(.requested, expiresAt: nil).shownStatus(at: after), .requested)
        for kept in [PaykitSentRequest.Status.accepted, .proofReceived, .paid, .declined, .cancelled, .failed] {
            XCTAssertEqual(order(kept).shownStatus(at: after), kept, "An accepted or ended request keeps its status")
        }
        XCTAssertFalse(PaymentRequestDisplay.isActive(PaykitSentRequest.Status.expired))
        XCTAssertEqual(PaymentRequestDisplay.statusKey(PaykitSentRequest.Status.expired), "wallet__payment_request_status_expired")
    }

    @MainActor
    func testAReceiptShowsOnThePaymentItConfirmsUntilItsDeliveryIsKnown() async throws {
        let suite = "PaykitReceipts-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let receipts = PaykitReceipts(defaults: defaults)
        let verified = PaykitVerifiedPayment()
        await wallet.set(activity: [[payee(1, hash: Data(repeating: 5, count: 32), status: .proofReceived)], []])
        await wallet.set(confirming: { _ in
            verified.record("ABCD")
            return "msg-1"
        }, deliveries: ["msg-1": .queued(tries: 1, lastError: nil)])
        let tracking = PaykitReceiptTracking(
            issued: { paymentId, messageId, _ in await receipts.issued(paymentId: paymentId, messageId: messageId) },
            refresh: { delivery in await receipts.refresh(delivery: delivery) }
        )

        await host(receipts: tracking, verified: verified).afterReceive(wallet)
        XCTAssertEqual(receipts.statuses, ["abcd": .sending], "Keyed by the payment the activity row shows")

        await wallet.set(confirming: { _ in nil }, deliveries: ["msg-1": .accepted(acceptedAtMs: 1)])
        await receipts.refresh { try await self.wallet.messageDelivery(msgId: $0) }
        XCTAssertEqual(receipts.statuses, ["abcd": .sent])

        // Once Paykit keeps no delivery for it, a new launch shows no line.
        let relaunched = PaykitReceipts(defaults: defaults)
        await wallet.set(confirming: { _ in nil }, deliveries: [:])
        await relaunched.refresh { try await self.wallet.messageDelivery(msgId: $0) }
        XCTAssertEqual(relaunched.statuses, [:])
        XCTAssertNil(defaults.dictionary(forKey: PaykitReceipts.storeKey)?["abcd"])
    }

    @MainActor
    func testACreditThatOutlastsASignOutShowsNoReceipt() async throws {
        let suite = "PaykitReceipts-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let receipts = PaykitReceipts(defaults: defaults)
        let verified = PaykitVerifiedPayment()
        let requests = OSAllocatedUnfairLock<PaykitWalletRequests?>(initialState: nil)
        await wallet.set(activity: [[payee(1, hash: Data(repeating: 5, count: 32), status: .proofReceived)], []])
        await wallet.set(confirming: { _ in
            verified.record("ABCD")
            // The sign-out forgets the identity while Paykit confirms.
            requests.withLock { $0 }?.forgetAcceptances()
            return "msg-1"
        }, deliveries: [:])
        let host = host(receipts: PaykitReceiptTracking(
            issued: { paymentId, messageId, _ in await receipts.issued(paymentId: paymentId, messageId: messageId) },
            refresh: { _ in }
        ), verified: verified)
        requests.withLock { $0 = host }

        await host.afterReceive(wallet)

        XCTAssertEqual(receipts.statuses, [:])
    }

    @MainActor
    func testACreditShowsNothingWhenASignOutLandsAsItsReceiptOrQuestionIsShown() async {
        let requests = OSAllocatedUnfairLock<PaykitWalletRequests?>(initialState: nil)
        let shown = OSAllocatedUnfairLock<[String]>(initialState: [])
        let verified = PaykitVerifiedPayment()
        await wallet.set(activity: [[payee(1, hash: Data(repeating: 5, count: 32), status: .proofReceived)], []])
        await wallet.set(confirming: { _ in
            verified.record("ABCD")
            return "msg-1"
        }, deliveries: [:])
        // The sign-out forgets the identity after the credit's own check, just before the receipt is shown.
        let host = host(receipts: PaykitReceiptTracking(issued: { _, _, isCurrent in
            requests.withLock { $0 }?.forgetAcceptances()
            if isCurrent() {
                shown.withLock { $0.append("receipt") }
            }
        }, refresh: { _ in }), verified: verified)
        requests.withLock { $0 = host }

        await host.afterReceive(wallet)

        XCTAssertEqual(shown.withLock { $0 }, [])
    }

    @MainActor
    func testADeliveryReadAcrossASignOutWritesNothingBack() async throws {
        let suite = "PaykitReceipts-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let receipts = PaykitReceipts(defaults: defaults)
        receipts.issued(paymentId: "abcd", messageId: "msg")

        await receipts.refresh { _ in
            await MainActor.run { receipts.forget() }
            return .accepted(acceptedAtMs: 1)
        }

        XCTAssertEqual(receipts.statuses, [:])
    }

    @MainActor
    func testADeliveryReadStopsAtAClosedWallet() async throws {
        let suite = "PaykitReceipts-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let receipts = PaykitReceipts(defaults: defaults)
        receipts.issued(paymentId: "abcd", messageId: "msg1")
        receipts.issued(paymentId: "ef01", messageId: "msg2")
        let reads = OSAllocatedUnfairLock(initialState: 0)

        await receipts.refresh { _ in
            reads.withLock { $0 += 1 }
            throw WalletError.Closed
        }

        XCTAssertEqual(reads.withLock { $0 }, 1, "The wallet closed as the app went to the background: no more reads")
    }

    @MainActor
    func testACreditRefusedForItsRiskIsAskedAndMadeAgainWithEveryRiskTheUserAccepted() async {
        let questions = PaykitCreditQuestions()
        let asking = PaykitCreditAsking(details: { await questions.details(for: $0) }, ask: { question, _ in await questions.ask(question) })
        let record = Data([1])
        await wallet.set(activity: [[payee(1, hash: Data(repeating: 5, count: 32), status: .proofReceived)], []])
        await wallet.failConfirm(with: [
            WalletError.NeedsUser(failure: PaykitFakeFailure(code: "settlement_bucket_full")),
            WalletError.NeedsUser(failure: PaykitFakeFailure(code: "maybe_credited")),
        ])
        let host = host(creditAsking: asking)

        await host.afterReceive(wallet)
        XCTAssertEqual(questions.question, PaykitCreditQuestion(record: record, risk: .unmarkedCredit))
        XCTAssertEqual(questions.accept(), record)
        await host.creditAccepted(record, wallet: wallet)
        XCTAssertEqual(questions.question, PaykitCreditQuestion(record: record, risk: .maybeCredited), "The second risk is asked too")
        XCTAssertEqual(questions.accept(), record)
        await host.creditAccepted(record, wallet: wallet)

        let details = await wallet.confirmDetails
        XCTAssertEqual(details.map { $0?.unmarkedCreditConfirmed }, [nil, true, true])
        XCTAssertEqual(details.map { $0?.maybeCreditedConfirmed }, [nil, false, true], "A later call keeps every accepted risk")
        let confirmed = await wallet.confirmedRecords
        XCTAssertEqual(confirmed, [record])
    }

    @MainActor
    func testACreditTheUserAcceptedShowsOnItsSentRequestAtOnce() async throws {
        let hash = Data(repeating: 5, count: 32)
        var order = PaykitSentRequest(
            id: UUID(), payer: "a", sats: 1500, note: "", createdAt: Date(), expiresAt: nil, invoice: nil, address: nil
        )
        order.requestHash = hash
        order.status = .requested
        orders = PaykitMemorySentRequests([order])
        wallet = FakeWallet(plans: plans, orders: orders)
        let questions = PaykitCreditQuestions()
        let asking = PaykitCreditAsking(details: { await questions.details(for: $0) }, ask: { question, _ in await questions.ask(question) })
        await wallet.set(activity: [[payee(1, hash: hash, status: .proofReceived)], [payee(1, hash: hash, status: .receipted)]])
        await wallet.failConfirm(with: [WalletError.NeedsUser(failure: PaykitFakeFailure(code: "maybe_credited"))])
        let host = host(creditAsking: asking)
        await host.afterReceive(wallet)
        XCTAssertEqual(orders.saved.first?.status, .proofReceived)

        let record = try XCTUnwrap(questions.accept())
        await host.creditAccepted(record, wallet: wallet)

        XCTAssertEqual(orders.saved.first?.status, .paid)
    }

    func testACreditTheUserAcceptedReadsItsReceiptsDeliveryAtOnce() async {
        let refreshes = OSAllocatedUnfairLock(initialState: 0)
        let host = host(receipts: PaykitReceiptTracking(issued: { _, _, _ in }, refresh: { _ in refreshes.withLock { $0 += 1 } }))

        await host.creditAccepted(Data([1]), wallet: wallet)

        XCTAssertEqual(refreshes.withLock { $0 }, 1, "Not only at the next receive, up to a minute later")
    }

    func testPayeeStatusMapsOntoTheOrder() {
        let cases: [(PayeeStatus, PaykitSentRequest.Status, PaykitSentRequest.Status)] = [
            (.requested, .requested, .requested),
            (.requested, .cancelled, .cancelled),
            (.requested, .failed, .failed),
            (.accepted, .requested, .accepted),
            (.rejected, .requested, .declined),
            (.cancelled, .requested, .cancelled),
            (.proofReceived, .requested, .proofReceived),
            (.receipted, .proofReceived, .paid),
            (.other, .accepted, .accepted),
        ]
        for (status, current, expected) in cases {
            XCTAssertEqual(PaykitWalletRequests.status(status, current: current), expected)
        }
    }

    func testAfterReceiveActsOnARestoredOutcomeOnceAndAcknowledgesEachTime() async {
        let outcome = PaymentOutcome.paid(attemptId: "a1", proofMessageId: nil)
        await wallet.set(payments: [paymentEntry("a1")], outcomes: [outcome])

        await host().afterReceive(wallet)
        await host().afterReceive(wallet)

        let applied = await effects.applied
        XCTAssertEqual(applied.map(\.outcome), [outcome])
        XCTAssertEqual(applied.first?.paymentAttemptId, "a1")
        let acknowledged = await wallet.acknowledged
        XCTAssertEqual(acknowledged, [outcome, outcome])
    }

    func testARestoredOutcomeLedgerIsWhatTheNextBackupCarries() async throws {
        try await host().restoreOutcomeLedger(["a1": .paid, "a2": .needsCheck])

        let carried = try await host().outcomeLedger()
        XCTAssertEqual(carried, ["a1": .paid, "a2": .needsCheck])
    }

    func testAnOutcomeWhoseAcknowledgementFailsMarksTheBackupOnlyWhenFirstActedOn() async {
        let outcome = PaymentOutcome.paid(attemptId: "a1", proofMessageId: nil)
        await wallet.set(payments: [paymentEntry("a1")], outcomes: [outcome])
        await wallet.set(failsAcknowledgement: true)
        let first = expectation(forNotification: PaykitWalletService.backupChangedNotification, object: nil)
        await host().afterReceive(wallet)
        await fulfillment(of: [first], timeout: 1)

        let again = expectation(forNotification: PaykitWalletService.backupChangedNotification, object: nil)
        again.isInverted = true
        await host().afterReceive(wallet)

        await fulfillment(of: [again], timeout: 0.2)
        let acknowledged = await wallet.acknowledged
        XCTAssertEqual(acknowledged.count, 2, "The outcome comes back while its acknowledgement fails")
    }

    func testAQuietReceiveMarksNoBackupAndReloadsNoScreen() async {
        let backup = expectation(forNotification: PaykitWalletService.backupChangedNotification, object: nil)
        backup.isInverted = true
        let reload = expectation(forNotification: PaykitWalletRequests.changedNotification, object: nil)
        reload.isInverted = true

        await host().afterReceive(wallet)

        await fulfillment(of: [backup, reload], timeout: 0.2)
    }

    func testAnOpenPaymentIsResumedAfterAReceive() async {
        await wallet.set(payments: [paymentEntry("a1", stage: .paying)], outcomes: [])
        await host().afterReceive(wallet)
        await wallet.set(payments: [paymentEntry("a1")], outcomes: [])
        await host().afterReceive(wallet)

        let resumes = await wallet.resumes
        XCTAssertEqual(resumes, 1, "Only an open payment needs a resume")
    }

    func testPayingAContactWithoutARequestWaitsForTheBinding() async throws {
        let payee = try key(3)
        do {
            _ = try await host().payContact(
                payee.publicKey, plan: PaykitPaymentPlan(rail: .lightning, amountSats: 1500), publicEndpoint: nil, confirmed: []
            )
            XCTFail("Paying without a request is off until a Paykit release has it")
        } catch {
            XCTAssertEqual(error as? PaykitRequestsError, .walletUnavailable)
        }
        let payCalls = await wallet.payCalls
        XCTAssertTrue(payCalls.isEmpty)
    }

    func testWaitingForTheOutcomesAlsoWaitsForABatchChainedMeanwhile() async throws {
        await wallet.set(paymentsDelay: .milliseconds(100))
        let host = host()
        let wallet = try XCTUnwrap(wallet)
        let first = Task { try await host.handleOutcomes([.failed(attemptId: "a1", reason: "no route")], wallet: wallet) }
        try await Task.sleep(for: .milliseconds(20))
        let drained = Task { await host.outcomesHandled() }
        try await Task.sleep(for: .milliseconds(20))
        let second = Task { try await host.handleOutcomes([.failed(attemptId: "a2", reason: "no route")], wallet: wallet) }

        await drained.value
        let acknowledged = await wallet.acknowledged

        XCTAssertEqual(acknowledged.count, 2, "The batch chained while the wait ran is handled before it returns")
        _ = try await (first.value, second.value)
    }

    func testNoOutcomesReadNoPayments() async throws {
        try await host().handleOutcomes([], wallet: wallet)

        let reads = await wallet.paymentsReads
        XCTAssertEqual(reads, 0)
    }

    @MainActor func testACallTheClosingWalletEndedReportsNothingAndOtherFailuresStillDo() {
        XCTAssertTrue(PaykitRequestsError.isQuietEnd(CancellationError(), isShown: true))
        XCTAssertTrue(PaykitRequestsError.isQuietEnd(WalletError.Closed, isShown: true), "A wallet shut down under the call")
        XCTAssertTrue(PaykitRequestsError.isQuietEnd(PaykitRequestsError.unknownRequest, isShown: false), "The screen is gone")
        XCTAssertFalse(PaykitRequestsError.isQuietEnd(PaykitRequestsError.unknownRequest, isShown: true))
        XCTAssertFalse(
            PaykitRequestsError.isQuietEnd(PaykitRequestsError.walletUnavailable, isShown: true),
            "With no wipe under way, an unavailable wallet is still reported"
        )
    }

    // MARK: Subscriptions

    private let dayMs: UInt64 = 86_400_000
    private let startMs: UInt64 = 1_800_000_000_000

    private func recurring(status: RecurringRequestStatus, paidPeriods: [BillingPeriod] = [], anchor: UInt64? = nil) -> RecurringRequest {
        RecurringRequest(
            id: requestId, record: Data([3]), amount: PaykitBitcoin.amount(sats: 1500), paymentReference: "Gym", label: nil,
            proposalExpiresAtMs: nil, status: status, held: nil, manualOnly: true, divergent: false, receipt: nil,
            recurrence: Recurrence(every: 1, unit: .day, anchor: anchor ?? startMs, startsAt: startMs, endsAt: nil),
            periods: paidPeriods.map { PeriodView(record: Data([8]), billingPeriod: $0, details: [], paid: true, credited: false, receipt: nil) }
        )
    }

    private func date(_ ms: UInt64) -> Date {
        Date(timeIntervalSince1970: TimeInterval(ms) / 1000)
    }

    func testARecurringRequestIsPayableForItsCurrentPeriodUntilThatPeriodIsPaid() throws {
        let payee = try key(3).publicKey
        let now = date(startMs + dayMs + dayMs / 2)

        let open = try XCTUnwrap(PaykitIncomingRequest(recurring(status: .open), payee: payee, now: now))
        XCTAssertEqual(open.status, .payable)
        XCTAssertFalse(open.isSubscribed)
        XCTAssertEqual(open.period, BillingPeriod(startsAt: startMs + dayMs, endsAt: startMs + 2 * dayMs))

        let paid = try XCTUnwrap(PaykitIncomingRequest(
            recurring(status: .subscribed, paidPeriods: [BillingPeriod(startsAt: startMs + dayMs, endsAt: startMs + 2 * dayMs)]),
            payee: payee, now: now
        ))
        XCTAssertEqual(paid.status, .paid)
        XCTAssertTrue(paid.isSubscribed)
        XCTAssertNil(paid.period)

        let early = try XCTUnwrap(PaykitIncomingRequest(recurring(status: .open), payee: payee, now: date(startMs - dayMs)))
        XCTAssertEqual(early.period?.startsAt, startMs, "Before it starts, accepting pays the first period")
        XCTAssertEqual(PaykitIncomingRequest(recurring(status: .ended), payee: payee, now: now)?.status, .cancelled)
        let paidPeriod = BillingPeriod(startsAt: startMs + dayMs, endsAt: startMs + 2 * dayMs)
        for status in [RecurringRequestStatus.held, .blocked] {
            let paidHeld = PaykitIncomingRequest(recurring(status: status, paidPeriods: [paidPeriod]), payee: payee, now: now)
            XCTAssertEqual(paidHeld?.status, .paid, "\(status) with its current period paid has nothing to pay")
            XCTAssertEqual(paidHeld?.isPayable, false)
        }
    }

    func testPayingAPeriodAcceptsTheSubscriptionFirstAndPaysThatPeriodByHand() async throws {
        let payee = try key(3).publicKey
        let now = date(startMs + dayMs / 2)
        let period = BillingPeriod(startsAt: startMs, endsAt: startMs + dayMs)

        let open = try XCTUnwrap(PaykitIncomingRequest(recurring(status: .open), payee: payee, now: now))
        _ = try await host().payPeriod(of: open, plan: lightningPlan, confirmed: [])
        var calls = await wallet.periodCalls
        XCTAssertEqual(calls.map(\.period), [period])
        XCTAssertEqual(calls.map(\.acceptedFirst), [true])

        await wallet.set(recurring: [], acceptError: WalletError.Permanent(failure: PaykitFakeFailure(code: "subscribed")))
        _ = try await host().payPeriod(of: open, plan: lightningPlan, confirmed: [])
        calls = await wallet.periodCalls
        XCTAssertEqual(calls.count, 2, "A subscription accepted earlier still pays its period")

        let subscribed = try XCTUnwrap(PaykitIncomingRequest(recurring(status: .subscribed), payee: payee, now: now))
        _ = try await host().payPeriod(of: subscribed, plan: lightningPlan, confirmed: [])
        let accepted = await wallet.accepted
        XCTAssertEqual(accepted.count, 2, "A subscribed request isn't accepted again")

        await wallet.set(recurring: [recurring(status: .subscribed)])
        _ = try await host().payPeriod(of: subscribed, plan: lightningPlan, confirmed: [])
        let plans = await wallet.periodPlans
        XCTAssertEqual(plans.last??.reviewedReference, "Gym", "A period's payment at another amount than reviewed sends nothing")
        XCTAssertEqual(plans.last??.isRequestReview, true, "Also when its request carries no reference")
    }

    func testASubscriptionHeldAfterARestoreIsAcceptedOnlyOnTheUsersYesToThatHold() async throws {
        let payee = try key(3).publicKey
        let open = try XCTUnwrap(PaykitIncomingRequest(recurring(status: .open), payee: payee, now: date(startMs + dayMs / 2)))
        let hold = PaykitFakeRefusal(.heldAfterRestore(record: Data([7])))
        await wallet.set(recurring: [], acceptError: WalletError.NeedsUser(failure: PaykitFakeFailure(code: "held_after_restore", refusal: hold)))

        let asked = try await host().payPeriod(of: open, plan: lightningPlan, confirmed: [])

        let question = try XCTUnwrap(confirmation(asked))
        XCTAssertEqual(question.reason, .heldAfterRestore)
        let unpaid = await wallet.periodCalls
        XCTAssertTrue(unpaid.isEmpty, "Nothing is paid before the user answers")

        await wallet.set(recurring: [], acceptError: nil)
        _ = try await host().payPeriod(of: open, plan: lightningPlan, confirmed: [hold])

        let options = await wallet.acceptOptions
        XCTAssertNil(options.first ?? nil)
        XCTAssertTrue(options.last??.possiblyCancelledConfirmed === hold)
        let confirmedForPeriod = await wallet.periodConfirmed
        XCTAssertEqual(confirmedForPeriod, [0], "The hold the acceptance took isn't the payment's")
    }

    func testARetriedPayLeavesOutTheHoldAnEarlierPayAcceptedWith() async throws {
        let payee = try key(3).publicKey
        let open = try XCTUnwrap(PaykitIncomingRequest(recurring(status: .open), payee: payee, now: date(startMs + dayMs / 2)))
        let hold = PaykitFakeRefusal(.heldAfterRestore(record: Data([7])))
        let payHold = PaykitFakeRefusal(.heldAfterRestore(record: Data([8])))
        let requests = host()
        // The payment asks about its own hold, so the user's next Pay answers it.
        await wallet.set(periodResults: [refusing(payHold)])
        _ = try await requests.payPeriod(of: open, plan: lightningPlan, confirmed: [hold])

        await wallet.set(recurring: [], acceptError: WalletError.NeedsUser(failure: PaykitFakeFailure(code: "subscribed")))
        _ = try await requests.payPeriod(of: open, plan: lightningPlan, confirmed: [hold, payHold])

        let confirmedForPeriod = await wallet.periodConfirmed
        XCTAssertEqual(confirmedForPeriod, [0, 1], "Only the payment's own hold reaches it")

        _ = try await requests.payPeriod(of: open, plan: lightningPlan, confirmed: [hold])
        let afterOutcome = await wallet.periodConfirmed
        XCTAssertEqual(afterOutcome.last, 1, "Once the period is decided, the acceptance's holds are no longer left out")
    }

    func testAPeriodOfASubscriptionAcceptedEarlierKeepsTheHoldsTheUserConfirmed() async throws {
        let payee = try key(3).publicKey
        let now = date(startMs + dayMs / 2)
        let hold = PaykitFakeRefusal(.heldAfterRestore(record: Data([7])))
        let subscribed = try XCTUnwrap(PaykitIncomingRequest(recurring(status: .subscribed), payee: payee, now: now))
        _ = try await host().payPeriod(of: subscribed, plan: lightningPlan, confirmed: [hold])

        let open = try XCTUnwrap(PaykitIncomingRequest(recurring(status: .open), payee: payee, now: now))
        await wallet.set(recurring: [], acceptError: WalletError.NeedsUser(failure: PaykitFakeFailure(code: "subscribed")))
        _ = try await host().payPeriod(of: open, plan: lightningPlan, confirmed: [hold])

        let confirmedForPeriod = await wallet.periodConfirmed
        XCTAssertEqual(confirmedForPeriod, [1, 1], "A hold no acceptance here took is the payment's")
    }

    func testAPeriodWaitingForAPaymentListIsPaidToThePayeesPublicEndpoints() async throws {
        let payee = try key(3).publicKey
        let subscribed = try XCTUnwrap(PaykitIncomingRequest(recurring(status: .subscribed), payee: payee, now: date(startMs + dayMs / 2)))
        let codes = ["waiting_for_list", "waiting_for_list_clock_behind", "no_destination"]
        for code in codes {
            let waiting = PaymentResult(decision: .error(error: .RetryLater(failure: PaykitFakeFailure(code: code))), publicFailures: [])
            await wallet.set(periodResults: [waiting])

            let result = try await host().payPeriod(of: subscribed, plan: lightningPlan, confirmed: [])

            guard case .outcome = result else { return XCTFail("The public endpoints pay the period on \(code): \(result)") }
        }
        let publicEndpoints = await wallet.periodPublic
        XCTAssertEqual(publicEndpoints, Array(repeating: [false, true], count: codes.count).flatMap(\.self), "Only a refused period goes public")
    }

    func testAnAcceptedSubscriptionReloadsTheScreensAndRemindersEvenWhenItsPaymentThrows() async throws {
        let payee = try key(3).publicKey
        let open = try XCTUnwrap(PaykitIncomingRequest(recurring(status: .open), payee: payee, now: date(startMs + dayMs / 2)))
        await wallet.set(periodError: SendFailed())
        let changed = expectation(forNotification: PaykitWalletRequests.changedNotification, object: nil)

        do {
            _ = try await host().payPeriod(of: open, plan: lightningPlan, confirmed: [])
            XCTFail("The payment failed")
        } catch is SendFailed {}

        await fulfillment(of: [changed], timeout: 1)
        let accepted = await wallet.accepted
        XCTAssertEqual(accepted, [requestId])
        XCTAssertEqual(scheduled.withLock { $0.count }, 1, "The reminders follow the accepted subscription")
    }

    func testCancellingASubscriptionTheUserPaysCancelsItsRecurringRequest() async throws {
        let payee = try key(3).publicKey
        let now = date(startMs + dayMs / 2)
        let subscribed = try XCTUnwrap(PaykitIncomingRequest(recurring(status: .subscribed), payee: payee, now: now))

        try await host().decline(subscribed.id)

        let cancelled = await wallet.cancelledRequests
        XCTAssertEqual(cancelled, [requestId], "The payer's cancellation goes on the recurring request itself")
        XCTAssertEqual(scheduled.withLock { $0.count }, 1, "The cancelled subscription's reminder goes at once")
        let after = try XCTUnwrap(PaykitIncomingRequest(recurring(status: .cancelled), payee: payee, now: now))
        XCTAssertEqual(after.status, .cancelled)
        XCTAssertFalse(after.isPayable, "No later period is offered once cancelled")
    }

    func testASubscriptionStaysSubscribedThroughItsPaymentsAndHolds() throws {
        let payee = try key(3).publicKey
        let now = date(startMs + dayMs / 2)
        let paidPeriod = BillingPeriod(startsAt: startMs, endsAt: startMs + dayMs)
        for status: RecurringRequestStatus in [.subscribed, .beingPaidHere, .beingHandledByOtherWallet, .mayBePaid, .paid] {
            let request = try XCTUnwrap(PaykitIncomingRequest(recurring(status: status), payee: payee, now: now))
            XCTAssertTrue(request.isSubscribed, "\(status)")
        }
        let heldOpen = try XCTUnwrap(PaykitIncomingRequest(recurring(status: .held), payee: payee, now: now))
        XCTAssertFalse(heldOpen.isSubscribed, "A held proposal with no period paid isn't a subscription yet")
        let heldRunning = try XCTUnwrap(PaykitIncomingRequest(recurring(status: .held, paidPeriods: [paidPeriod]), payee: payee, now: now))
        XCTAssertTrue(heldRunning.isSubscribed)

        let doubtfulPaid = try XCTUnwrap(PaykitIncomingRequest(recurring(status: .mayBePaid, paidPeriods: [paidPeriod]), payee: payee, now: now))
        XCTAssertNil(doubtfulPaid.period)
        XCTAssertFalse(doubtfulPaid.isPayable, "With its period paid, nothing is offered to pay")
    }

    func testNoReminderFallsForAPeriodAlreadyPaid() throws {
        let payee = try key(3).publicKey
        let now = date(startMs - dayMs)
        let first = BillingPeriod(startsAt: startMs, endsAt: startMs + dayMs)
        let request = try XCTUnwrap(PaykitIncomingRequest(recurring(status: .subscribed, paidPeriods: [first]), payee: payee, now: now))

        let reminders = PaykitSubscriptionReminders.reminders([request], now: now)

        XCTAssertEqual(reminders.map(\.date), [date(startMs + dayMs)], "The first period was paid on acceptance; the second is due")
    }

    func testAnUnansweredSubscriptionOrderLinksOnlyToARecurringRecord() throws {
        let payer = try key(2)
        var order = PaykitSentRequest(
            id: UUID(), payer: payer.publicKey, sats: 1500, note: "", createdAt: Date(), expiresAt: nil, invoice: nil, address: nil
        )
        func record(_ hash: UInt8, recurring: Bool) -> PayeeRequest {
            PayeeRequest(
                record: Data([hash]), payer: payer.bytes, requestHash: Data(repeating: hash, count: 32), amount: PaykitBitcoin.amount(sats: 1500),
                label: nil, attemptId: nil, status: .requested, divergent: false, recurring: recurring, periods: []
            )
        }
        let records = [record(1, recurring: false), record(2, recurring: true)]

        XCTAssertEqual(PaykitWalletRequests.unlinkedRecord(of: order, in: records, orders: [order]), Data(repeating: 1, count: 32))
        order.frequency = .monthly
        XCTAssertEqual(PaykitWalletRequests.unlinkedRecord(of: order, in: records, orders: [order]), Data(repeating: 2, count: 32))
    }

    func testIncomingRequestsIncludeRecurringOnes() async throws {
        let payee = try key(3)
        await wallet.set(recurring: [RecurringRequest(
            id: RequestId(payee: payee.bytes, requestHash: Data(repeating: 1, count: 32)), record: Data([3]),
            amount: PaykitBitcoin.amount(sats: 1500), paymentReference: "Gym", label: nil, proposalExpiresAtMs: nil, status: .open,
            held: nil, manualOnly: true, divergent: false, receipt: nil,
            recurrence: Recurrence(every: 1, unit: .month, anchor: 0, startsAt: 0, endsAt: nil), periods: []
        )])

        let requests = try await host().incomingRequests()

        XCTAssertEqual(requests.map(\.recurrence?.unit), [.month])
        XCTAssertEqual(requests.first?.status, .payable)
    }

    func testASubscriptionIsProposedForThePublicEndpointsAndKeepsItsFrequency() async throws {
        let payer = try key(2)
        await wallet.set(sendResult: .success(SentRequest(
            msgId: "m1", delivery: .kept(batchId: Data([1])), request: RequestId(payee: Data(repeating: 7, count: 32), requestHash: Data([5]))
        )))

        let order = try await host().sendSubscription(to: payer.publicKey, sats: 1500, note: "Gym", frequency: .monthly)

        XCTAssertEqual(order.frequency, .monthly)
        let drafts = await wallet.drafts
        let draft = try XCTUnwrap(drafts.first?.draft)
        XCTAssertEqual(draft.recurrence?.unit, .month)
        XCTAssertEqual(draft.recurrence?.every, 1)
        guard case .any = draft.destination else { return XCTFail("A subscription is paid to the public endpoints") }
    }

    func testAfterReceiveCreditsEachPaidRecurringPeriodByItsOwnRecord() async {
        var request = payee(2, hash: Data(repeating: 6, count: 32), status: .accepted, recurring: true)
        request.periods = [
            PeriodView(
                record: Data([20]),
                billingPeriod: BillingPeriod(startsAt: 0, endsAt: 1),
                details: [],
                paid: true,
                credited: false,
                receipt: nil
            ),
            PeriodView(
                record: Data([21]),
                billingPeriod: BillingPeriod(startsAt: 1, endsAt: 2),
                details: [],
                paid: true,
                credited: true,
                receipt: nil
            ),
            PeriodView(
                record: Data([22]),
                billingPeriod: BillingPeriod(startsAt: 2, endsAt: 3),
                details: [],
                paid: false,
                credited: false,
                receipt: nil
            ),
        ]
        await wallet.set(activity: [[request], [request]])

        await host().afterReceive(wallet)

        let confirmed = await wallet.confirmedRecords
        XCTAssertEqual(confirmed, [Data([20])])
    }

    func testAFirstPeriodThatStartedAtItsAnchorBeforeTheRecurrenceGetsNoReminderInThePast() throws {
        let payee = try key(3).publicKey
        // The first period runs from the anchor, half a day before the recurrence starts; now lies between the two.
        let anchor = startMs - dayMs / 2
        let now = date(startMs - dayMs / 4)
        let request = try XCTUnwrap(PaykitIncomingRequest(recurring(status: .subscribed, anchor: anchor), payee: payee, now: now))

        let reminders = PaykitSubscriptionReminders.reminders([request], now: now)

        XCTAssertEqual(reminders.map(\.date), [date(anchor + dayMs)], "The next period, at the anchor's next boundary")
    }

    func testASubscriptionReminderFallsWhenTheNextPeriodStarts() throws {
        let payee = try key(3).publicKey
        let now = date(startMs + dayMs / 2)
        let subscribed = try XCTUnwrap(PaykitIncomingRequest(recurring(status: .subscribed), payee: payee, now: now))
        let open = try XCTUnwrap(PaykitIncomingRequest(recurring(status: .open), payee: payee, now: now))

        let reminders = PaykitSubscriptionReminders.reminders([subscribed, open], now: now)

        XCTAssertEqual(reminders, [.init(id: PaykitSubscriptionReminders.idPrefix + requestId.requestHash.hex, date: date(startMs + dayMs))])
    }

    func testAReminderFiresAtItsBoundaryOnTheUtcWallClock() throws {
        let boundary = date(startMs + dayMs)

        let trigger = PaykitSubscriptionReminders.trigger(at: boundary)

        XCTAssertFalse(trigger.repeats)
        XCTAssertEqual(trigger.dateComponents.timeZone, TimeZone(identifier: "UTC"), "A wall-clock time, not a delay a clock change can't move")
        let fires = try XCTUnwrap(trigger.dateComponents.calendar?.date(from: trigger.dateComponents))
        XCTAssertEqual(fires, boundary)
    }

    func testAReminderAtABoundaryWithMillisecondsFiresAtTheNextWholeSecond() throws {
        let boundary = date(startMs + dayMs + 250)

        let trigger = PaykitSubscriptionReminders.trigger(at: boundary)

        let fires = try XCTUnwrap(trigger.dateComponents.calendar?.date(from: trigger.dateComponents))
        XCTAssertEqual(fires, date(startMs + dayMs + 1000), "Never before the boundary")
    }

    @MainActor
    func testTheScreensRemindersStepsRunInTheOrderAsked() async {
        let order = OSAllocatedUnfairLock<[String]>(initialState: [])
        let (gate, open) = AsyncStream<Void>.makeStream()

        PaykitSubscriptionReminders.inOrder {
            for await _ in gate {}
            order.withLock { $0.append("off") }
        }
        let on = PaykitSubscriptionReminders.inOrder { order.withLock { $0.append("on") } }
        open.finish()
        await on.value

        XCTAssertEqual(order.withLock { $0 }, ["off", "on"], "A slow removal never lands after the refresh asked later")
    }

    func testARemovalDuringAReminderRefreshLeavesItsScheduleStale() async throws {
        let generation = PaykitSubscriptionReminders.Generation()
        let handed = OSAllocatedUnfairLock<Int?>(initialState: nil)
        await PaykitSubscriptionReminders.refresh(in: generation, from: { [] }, schedule: { _, started in handed.withLock { $0 = started } })
        let fresh = try await PaykitSubscriptionReminders.isCurrent(XCTUnwrap(handed.withLock { $0 }), in: generation)
        XCTAssertTrue(fresh)
        handed.withLock { $0 = nil }

        let readEnded = OSAllocatedUnfairLock(initialState: false)
        let removedAfterRead = OSAllocatedUnfairLock<Bool?>(initialState: nil)
        let removal = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)
        await PaykitSubscriptionReminders.refresh(in: generation, from: {
            // A sign-out while the requests were read.
            let before = await generation.value
            removal.withLock {
                $0 = Task { await PaykitSubscriptionReminders.removeAll(in: generation, removePending: {
                    removedAfterRead.withLock { $0 = readEnded.withLock { $0 } }
                }) }
            }
            while await generation.value == before {
                await Task.yield()
            }
            readEnded.withLock { $0 = true }
            return []
        }, schedule: { _, started in handed.withLock { $0 = started } })
        await removal.withLock { $0 }?.value

        XCTAssertNil(handed.withLock { $0 }, "A refresh whose read a removal overtook schedules nothing")
        XCTAssertEqual(removedAfterRead.withLock { $0 }, true, "The removal waits for the refresh it overtook to end")
    }

    func testOnlyTheNewestOfOverlappingReminderRefreshesSchedules() async {
        let generation = PaykitSubscriptionReminders.Generation()
        let scheduled = OSAllocatedUnfairLock<[String]>(initialState: [])
        let reading = OSAllocatedUnfairLock(initialState: false)
        let (gate, open) = AsyncStream<Void>.makeStream()
        let older = Task {
            await PaykitSubscriptionReminders.refresh(in: generation, from: {
                reading.withLock { $0 = true }
                for await _ in gate {}
                return []
            }, schedule: { _, _ in scheduled.withLock { $0.append("older") } })
        }
        while !reading.withLock({ $0 }) {
            await Task.yield()
        }

        let newer = Task {
            await PaykitSubscriptionReminders.refresh(in: generation, from: { [] }, schedule: { _, _ in
                scheduled.withLock { $0.append("newer") }
            })
        }
        while await generation.value < 2 {
            await Task.yield()
        }
        XCTAssertEqual(scheduled.withLock { $0 }, [], "The newer refresh waits for the older one to end")
        open.finish()
        await older.value
        await newer.value

        XCTAssertEqual(scheduled.withLock { $0 }, ["newer"])
    }

    func testARemovalOvertakenByARefreshThatReadsNothingStillRemoves() async {
        let generation = PaykitSubscriptionReminders.Generation()
        let steps = OSAllocatedUnfairLock<[String]>(initialState: [])
        let reading = OSAllocatedUnfairLock(initialState: false)
        let (gate, open) = AsyncStream<Void>.makeStream()
        let older = Task {
            await PaykitSubscriptionReminders.refresh(in: generation, from: {
                reading.withLock { $0 = true }
                for await _ in gate {}
                return []
            }, schedule: { _, _ in steps.withLock { $0.append("older") } })
        }
        while !reading.withLock({ $0 }) {
            await Task.yield()
        }

        let removal = Task { await PaykitSubscriptionReminders.removeAll(in: generation, removePending: { steps.withLock { $0.append("removed") } }) }
        while await generation.value < 2 {
            await Task.yield()
        }
        let newer = Task {
            await PaykitSubscriptionReminders.refresh(in: generation, from: { nil }, schedule: { _, _ in steps.withLock { $0.append("newer") } })
        }
        while await generation.value < 3 {
            await Task.yield()
        }
        open.finish()
        await older.value
        await removal.value
        await newer.value

        XCTAssertEqual(steps.withLock { $0 }, ["removed"], "A closed wallet's refresh schedules nothing, so the removal must act")
    }

    func testRequestErrorsSayWhatWentWrong() {
        for error in [PaykitRequestsError.walletUnavailable, .invalidPublicKey, .unknownRequest] {
            XCTAssertFalse(error.errorDescription?.isEmpty ?? true)
        }
    }
}
