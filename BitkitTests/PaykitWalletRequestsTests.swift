@testable import Bitkit
import BitkitCore
import Combine
import Foundation
import LDKNode
import os
import Paykit
import UserNotifications
import XCTest

private extension PaykitWalletRequests {
    /// A read that ends as Paykit answers it.
    func reading(_ wallet: PaykitRequestsWallet, _ read: () async throws -> WalletReceiveReport) async rethrows -> WalletReceiveReport {
        try await reading(wallet) { onAnswer in
            let report = try await read()
            onAnswer(report)
            return report
        }
    }

    /// Sends a request for `sats` that takes bitcoin only.
    func sendRequest(to payer: String, sats: UInt64, note: String, expiresAt: Date?, endpoints: [ListEndpoint]) async throws -> PaykitSentRequest {
        let offer = PaykitRequestOffer(price: PaykitAmount(asset: .btc, atomic: sats), sats: sats, endpoints: endpoints, rates: [])
        return try await sendRequest(to: payer, offer: offer, note: note, expiresAt: expiresAt)
    }
}

final class PaykitWalletRequestsTests: XCTestCase {
    /// An invoice for 20 sats.
    private static let invoice = ChannelFreeRailTests.invoice

    private struct SendFailed: Error {}

    private actor FakeWallet: PaykitRequestsWallet, PaykitFakeRequestReading, PaykitListsWallet, PaykitAutomaticPaymentsWallet {
        struct PayCall {
            let id: RequestId
            let options: PaymentOptions
            let stagedPlan: PaykitPaymentPlan?
        }

        private let plans: PaykitPaymentPlans
        private let orders: PaykitMemorySentRequests
        var oneTimeRequests: [OneTimeRequest] = []
        var payResult = PaymentResult(decision: .outcome(outcome: .pending(attemptId: "a1")), publicFailures: [])
        var sendResult: Result<SentRequest, Error> = .failure(SendFailed())
        var activity: [[PayeeRequest]] = []
        var paymentList: [PaymentEntry] = []
        var outcomes: [PaymentOutcome] = []
        private(set) var payCalls: [PayCall] = []
        private(set) var cancelledRequests: [RequestId] = []
        private(set) var drafts: [(peer: Data, draft: RequestDraft, ordersAtSend: [PaykitSentRequest])] = []
        private(set) var cancelledRecords: [Data] = []
        private(set) var cancelReasons: [String?] = []
        private(set) var confirmedRecords: [Data] = []
        private(set) var paymentsReads = 0
        /// How long each read of the payments takes, so a test can chain outcome batches while one runs.
        var paymentsDelay: Duration?
        private(set) var acknowledged: [PaymentOutcome] = []
        private(set) var resumes = 0

        init(plans: PaykitPaymentPlans, orders: PaykitMemorySentRequests) {
            self.plans = plans
            self.orders = orders
        }

        func set(paymentsDelay: Duration) {
            self.paymentsDelay = paymentsDelay
        }

        /// As for all that the wallet lists, a read of the feed brought it.
        func set(requests: [OneTimeRequest]) {
            oneTimeRequests = requests
            PaykitWalletReads.shared.expire()
        }

        /// What the answers kept for the screens don't know yet.
        func changesUntold(requests: [OneTimeRequest], blocked: Set<Data> = [], leftOut: UInt64? = nil) {
            oneTimeRequests = requests
            self.blocked = blocked
            requestsLeftOut = leftOut ?? requestsLeftOut
        }

        func set(payResult: PaymentResult) {
            self.payResult = payResult
        }

        /// What `payRequest` throws instead of answering.
        private var payError: Error?

        func set(payError: Error?) {
            self.payError = payError
        }

        /// Runs while the request is being sent, as a feed read that lands meanwhile would.
        private var duringSend: (@Sendable () -> Void)?

        func set(duringSend: @escaping @Sendable () -> Void) {
            self.duringSend = duringSend
        }

        /// What Paykit's answer to a send waits for.
        private var beforeAnswer: (@Sendable () async -> Void)?

        func set(beforeAnswer: @escaping @Sendable () async -> Void) {
            self.beforeAnswer = beforeAnswer
        }

        func set(sendResult: Result<SentRequest, Error>) {
            self.sendResult = sendResult
        }

        func set(activity: [[PayeeRequest]]) {
            self.activity = activity
        }

        func set(payments: [PaymentEntry], outcomes: [PaymentOutcome]) {
            paymentList = payments
            self.outcomes = outcomes
            PaykitWalletReads.shared.expire()
        }

        private var holdsPay = false
        private(set) var isPaying = false
        private var untilPaid: [CheckedContinuation<Void, Never>] = []

        /// The next payment runs until `endPay`, and as in the SDK no read answers meanwhile.
        func holdPay() {
            holdsPay = true
        }

        func endPay() {
            holdsPay = false
            isPaying = false
            untilPaid.forEach { $0.resume() }
            untilPaid = []
        }

        private func waitForPay() async {
            await withCheckedContinuation { untilPaid.append($0) }
        }

        /// Whether it listed all it holds, which it hasn't after a restore until it first read all from its server.
        private var isComplete = true
        private(set) var tellsOfOneWhileIncomplete = false

        func set(isComplete: Bool, tellsOfOne: Bool = false) {
            self.isComplete = isComplete
            tellsOfOneWhileIncomplete = tellsOfOne
            PaykitWalletReads.shared.expire()
        }

        /// How often the whole list was asked for, and how often that or one request alone was.
        private(set) var requestReads = 0
        private(set) var requestAnswers = 0

        private var duringRequests: (@Sendable () async -> Void)?

        func set(duringRequests: @escaping @Sendable () async -> Void) {
            self.duringRequests = duringRequests
        }

        private(set) var requestError: Error?

        func set(requestError: Error?) {
            self.requestError = requestError
        }

        private var requestsError: Error?

        func set(requestsError: Error) {
            self.requestsError = requestsError
        }

        func requests() async throws -> OneTimeRequestList {
            requestReads += 1
            return try await answerRequests()
        }

        func answerRequests() async throws -> OneTimeRequestList {
            requestAnswers += 1
            if let requestsError {
                throw requestsError
            }
            if isPaying {
                await waitForPay()
            }
            await duringRequests?()
            return OneTimeRequestList(
                entries: oneTimeRequests, leftOut: requestsLeftOut, notLoaded: notLoaded.requests, complete: isComplete
            )
        }

        private var blocked: Set<Data> = []

        func set(blocked: Set<Data>) {
            self.blocked = blocked
            PaykitWalletReads.shared.expire()
        }

        private(set) var blockedReads = 0

        private var blockedError: Error?

        func set(blockedError: Error) {
            self.blockedError = blockedError
        }

        func blockedCounterparties() async throws -> [Data] {
            blockedReads += 1
            if let blockedError {
                throw blockedError
            }
            return Array(blocked)
        }

        private var ownIdentity: Data?
        private(set) var identityReads = 0

        func set(identity: Data) {
            ownIdentity = identity
        }

        func identity() async throws -> Data {
            identityReads += 1
            return try ownIdentity
                ?? PaykitWalletContacts.peer(PubkyProfileManager.publicKeyFromSecretKey(String(repeating: "09", count: 32)))
        }

        private var begins: String?

        /// The payment method begins `attemptId` for the next payments.
        func set(begins attemptId: String?) {
            begins = attemptId
        }

        /// Runs before the payment method is asked. The payment goes on when its caller is cancelled, as in Paykit.
        private var beforePaying: (@Sendable () async -> Void)?

        func set(beforePaying: @escaping @Sendable () async -> Void) {
            self.beforePaying = beforePaying
        }

        func payRequest(id: RequestId, options: PaymentOptions) async throws -> PaymentResult {
            await beforePaying?()
            payCalls.append(PayCall(id: id, options: options, stagedPlan: plans.current))
            replied.insert(id.payee)
            return try await pay()
        }

        private(set) var periodCalls: [(period: BillingPeriod, call: PayCall)] = []

        func payPeriod(id: RequestId, period: BillingPeriod, options: PaymentOptions) async throws -> PaymentResult {
            await beforePaying?()
            periodCalls.append((period, PayCall(id: id, options: options, stagedPlan: plans.current)))
            return try await pay()
        }

        private(set) var allowancePayCalls: [(id: RequestId, allowance: Data, endpoint: String?, stagedPlan: PaykitPaymentPlan?)] = []

        func payUnderAllowance(id: RequestId, allowance: Data, endpoint: String?) async throws -> PaymentResult {
            await beforePaying?()
            allowancePayCalls.append((id, allowance, endpoint, plans.current))
            return try await pay()
        }

        private func pay() async throws -> PaymentResult {
            calls.append("pay")
            if let begins {
                plans.began(attemptId: begins)
            }
            if holdsPay {
                isPaying = true
                await waitForPay()
            }
            if let sendDelay {
                try await Task.sleep(for: sendDelay)
            }
            if let payError {
                throw payError
            }
            return payResult
        }

        private var recurring: [RecurringRequest] = []
        /// How many records each of the payer's two lists leaves out.
        private var requestsLeftOut: UInt64 = 0

        func set(requestsLeftOut: UInt64) {
            self.requestsLeftOut = requestsLeftOut
            PaykitWalletReads.shared.expire()
        }

        func set(recurring: [RecurringRequest]) {
            self.recurring = recurring
            PaykitWalletReads.shared.expire()
        }

        /// As `changesUntold(requests:)`, for a subscription.
        func changesUntold(recurring: [RecurringRequest], leftOut: UInt64? = nil) {
            self.recurring = recurring
            requestsLeftOut = leftOut ?? requestsLeftOut
        }

        private var heldRecurring: [CheckedContinuation<Void, Never>]?

        /// The recurring requests read from now on wait until `releaseRecurring`.
        func holdRecurring() {
            heldRecurring = []
        }

        func releaseRecurring() {
            heldRecurring?.forEach { $0.resume() }
            heldRecurring = nil
        }

        private(set) var recurringReads = 0
        private var recurringError: Error?

        func set(recurringError: Error) {
            self.recurringError = recurringError
        }

        func recurringRequests() async throws -> RecurringRequestList {
            recurringReads += 1
            if let recurringError {
                throw recurringError
            }
            if heldRecurring != nil {
                await withCheckedContinuation { heldRecurring?.append($0) }
            }
            return RecurringRequestList(entries: recurring, leftOut: requestsLeftOut, notLoaded: notLoaded.requests, complete: isComplete)
        }

        private(set) var accepted: [(id: RequestId, options: AcceptOptions?)] = []
        private var acceptError: Error?

        private var acceptDelivery = MessageDelivery.accepted(acceptedAtMs: 1)

        func set(acceptDelivery: MessageDelivery) {
            self.acceptDelivery = acceptDelivery
        }

        func set(acceptError: Error?) {
            self.acceptError = acceptError
        }

        func acceptSubscription(id: RequestId, options: AcceptOptions?) async throws -> SentMessage {
            accepted.append((id, options))
            if let acceptError {
                throw acceptError
            }
            return SentMessage(msgId: "m", delivery: acceptDelivery)
        }

        private var allowanceViews: [AllowanceView] = []

        func set(allowances: [AllowanceView]) {
            allowanceViews = allowances
        }

        func appId() async throws -> Data {
            Data([7])
        }

        func allowances() async throws -> AllowanceList {
            AllowanceList(entries: allowanceViews, leftOut: 0, neverOpen: 0, complete: isComplete)
        }

        /// Everyone is a contact until they are set.
        private var kept: Set<Data>?
        private var replied: Set<Data> = []

        func set(kept: Set<Data>) {
            self.kept = kept
        }

        func keptPeer(peer: Data) async throws -> KeptPeer {
            guard let kept else { return .kept }
            guard !blocked.contains(peer) else { return .blocked }
            return kept.contains(peer) ? .kept : .notKept
        }

        func hasUnjudgedMessageFrom(counterparty _: Data) async throws -> Bool {
            false
        }

        private var cancelError: WalletError?

        func set(cancelError: WalletError?) {
            self.cancelError = cancelError
        }

        /// Answers each cancel with its message, given the hash of the request the user pays or the record of the one they sent.
        private var onCancel: (@Sendable (Data) async throws -> String)?

        func set(onCancel: (@Sendable (Data) async throws -> String)?) {
            self.onCancel = onCancel
        }

        /// Its server recorded that the user canceled the subscription.
        func recordCancel(of requestHash: Data) {
            for index in recurring.indices where recurring[index].id.requestHash == requestHash {
                (recurring[index].status, recurring[index].stoppedBy) = (.cancelled, .payer)
            }
        }

        func cancelRequest(id: RequestId, reason _: String?) async throws -> String {
            if let cancelError {
                throw cancelError
            }
            cancelledRequests.append(id)
            return try await onCancel?(id.requestHash) ?? "msg"
        }

        private(set) var rejectedRequests: [RequestId] = []
        private var rejectError: WalletError?

        func set(rejectError: WalletError?) {
            self.rejectError = rejectError
        }

        /// Marks the request rejected, as its record then says on every device. As in Paykit, an accepted subscription is not.
        func rejectRequest(id: RequestId, reason _: String?) async throws -> String {
            if let rejectError {
                throw rejectError
            }
            if recurring.contains(where: { $0.id == id && $0.status == .subscribed }) {
                throw WalletError.NotSent(failure: PaykitFakeFailure(code: "subscribed"))
            }
            rejectedRequests.append(id)
            replied.insert(id.payee)
            for index in oneTimeRequests.indices where oneTimeRequests[index].id == id {
                oneTimeRequests[index].status = .rejected
            }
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
            await beforeAnswer?()
            return try sendResult.get()
        }

        /// Each time it was asked to stop waiting for a first try.
        nonisolated let firstTryStops = AsyncStream<Void>.makeStream()
        nonisolated let firstTryStopTimes = OSAllocatedUnfairLock(initialState: [ContinuousClock.Instant]())

        nonisolated func stopWaitingForFirstTry() {
            firstTryStopTimes.withLock { $0.append(.now) }
            firstTryStops.continuation.yield()
        }

        nonisolated let dispatchStops = PaykitStopCounter()

        nonisolated func stopWaitingForDispatch() {
            dispatchStops.stop()
        }

        /// What the feed holds of the last request sent, though its send had no answer.
        private var recordsOfSent: (@Sendable ((peer: Data, draft: RequestDraft)) -> [PayeeRequest])?

        func set(recordsOfSent: @escaping @Sendable ((peer: Data, draft: RequestDraft)) -> [PayeeRequest]) {
            self.recordsOfSent = recordsOfSent
        }

        /// Runs before each read of the activity, which fails as this does.
        private var beforeActivity: (@Sendable () async throws -> Void)?

        func set(beforeActivity: @escaping @Sendable () async throws -> Void) {
            self.beforeActivity = beforeActivity
        }

        func payeeActivity() async throws -> PayeeActivityList {
            try await beforeActivity?()
            if let recordsOfSent {
                return PayeeActivityList(
                    entries: drafts.last.map { recordsOfSent(($0.peer, $0.draft)) } ?? [], leftOut: leftOut, notLoaded: notLoaded.activity,
                    complete: isComplete
                )
            }
            return PayeeActivityList(
                entries: activity.count > 1 ? activity.removeFirst() : activity.first ?? [], leftOut: leftOut, notLoaded: notLoaded.activity,
                complete: isComplete
            )
        }

        private var leftOut: UInt64 = 0

        private var notLoaded: (requests: UInt64, activity: UInt64) = (0, 0)

        /// How many older payments the wallet has still to load, of those received and of those sent.
        func set(notLoaded requests: UInt64 = 0, activity: UInt64 = 0) {
            notLoaded = (requests, activity)
        }

        /// How many records `payeeActivity` leaves out, as this wallet can't open them.
        func set(leftOut: UInt64) {
            self.leftOut = leftOut
        }

        var deliveries: [String: MessageDelivery] = [:]

        func set(delivery: MessageDelivery?, for msgId: String) {
            deliveries[msgId] = delivery
        }

        private(set) var deliveryReads = 0
        private var deliveryDelay = Duration.zero
        private var closesAfterDeliveryReads: Int?

        func set(deliveryDelay: Duration, closesAfterDeliveryReads: Int? = nil) {
            self.deliveryDelay = deliveryDelay
            self.closesAfterDeliveryReads = closesAfterDeliveryReads
            deliveryReads = 0
        }

        /// Like a Paykit call, this ignores cancellation.
        func messageDelivery(msgId: String) async throws -> MessageDelivery? {
            deliveryReads += 1
            if let closesAfterDeliveryReads, deliveryReads > closesAfterDeliveryReads {
                throw WalletError.Closed
            }
            await Task { [deliveryDelay] in try? await Task.sleep(for: deliveryDelay) }.value
            return deliveries[msgId]
        }

        private(set) var tries = 0
        private var isTryUnderWay = false

        func set(isTryUnderWay: Bool) {
            self.isTryUnderWay = isTryUnderWay
        }

        func messageDeliveryAfterTry(msgId: String) async throws -> MessageDelivery? {
            tries += 1
            while isTryUnderWay {
                await Task { try? await Task.sleep(for: .milliseconds(5)) }.value
            }
            return deliveries[msgId]
        }

        private var cancelSentError: WalletError?

        func set(cancelSentError: WalletError?) {
            self.cancelSentError = cancelSentError
        }

        func cancelSentRequest(record: Data, reason: String?) async throws -> String {
            if let cancelSentError {
                throw cancelSentError
            }
            cancelledRecords.append(record)
            cancelReasons.append(reason)
            return try await onCancel?(record) ?? "msg"
        }

        private var receiptMsgId: String?

        /// Runs while Paykit credits a payment, as its check of the proof would.
        private var duringConfirm: (@Sendable () throws -> Void)?

        func set(receiptMsgId: String?, duringConfirm: (@Sendable () throws -> Void)? = nil) {
            self.receiptMsgId = receiptMsgId
            self.duringConfirm = duringConfirm
        }

        private var receiptMsgIdOfRecord: (@Sendable (Data) throws -> String?)?

        /// What checking the payment of each record finds.
        func set(receiptMsgIdOfRecord: @escaping @Sendable (Data) throws -> String?) {
            self.receiptMsgIdOfRecord = receiptMsgIdOfRecord
        }

        func confirmPayment(record: Data, details _: ReceiptDetails?) async throws -> String? {
            confirmedRecords.append(record)
            if let receiptMsgIdOfRecord {
                return try receiptMsgIdOfRecord(record)
            }
            try duringConfirm?()
            return receiptMsgId
        }

        private var standing: [WalletNotice] = []

        func set(notices: [WalletNotice]) {
            standing = notices
        }

        func notices() async throws -> [WalletNotice] {
            standing
        }

        private var paymentsError: WalletError?

        func set(paymentsError: WalletError) {
            self.paymentsError = paymentsError
            PaykitWalletReads.shared.expire()
        }

        private var heldPayments: [CheckedContinuation<Void, Never>]?

        /// The payments read from now on wait until `releasePayments`, as behind a call the wallet still runs.
        func holdPayments() {
            heldPayments = []
        }

        func releasePayments() {
            heldPayments?.forEach { $0.resume() }
            heldPayments = nil
        }

        func payments() async throws -> [PaymentEntry] {
            paymentsReads += 1
            if heldPayments != nil {
                await withCheckedContinuation { heldPayments?.append($0) }
            }
            if let paymentsError {
                throw paymentsError
            }
            if let paymentsDelay {
                try await Task.sleep(for: paymentsDelay)
            }
            return paymentList
        }

        /// Runs once Paykit is asked how payments ended, before it answers.
        private var duringOutcomes: (@Sendable () async -> Void)?

        func set(duringOutcomes: @escaping @Sendable () async -> Void) {
            self.duringOutcomes = duringOutcomes
        }

        func paymentOutcomes() async throws -> [PaymentOutcome] {
            await duringOutcomes?()
            return outcomes
        }

        /// The attempt whose outcome can't be acknowledged.
        private var refusedAttempt: String?

        func set(refusedAttempt: String?) {
            self.refusedAttempt = refusedAttempt
        }

        func acknowledgePaymentOutcome(outcome: PaymentOutcome) async throws {
            guard PaykitOutcomeRank.attemptId(outcome) != refusedAttempt else {
                throw WalletError.Storage(failure: .Unavailable)
            }
            acknowledged.append(outcome)
        }

        private var resumeError: WalletError?
        private var onResume: (payments: [PaymentEntry], outcomes: [PaymentOutcome])?
        private var changesDuringResume = false

        func set(resumeError: WalletError?) {
            self.resumeError = resumeError
        }

        /// What the next resume finds.
        func set(onResume: (payments: [PaymentEntry], outcomes: [PaymentOutcome])) {
            self.onResume = onResume
        }

        /// The next resume answers without an outcome, but another call changed the payments before it.
        func set(changedDuringResume payments: [PaymentEntry]) {
            onResume = (payments, [])
            changesDuringResume = true
        }

        private(set) var reconciles = 0
        private var reconciled: [PaymentOutcome]?

        /// What the next reconciliations resolve; they fail with nil.
        func set(reconciled: [PaymentOutcome]?) {
            self.reconciled = reconciled
        }

        func reconcile() async throws -> WalletReconciliation {
            reconciles += 1
            await duringOutcomes?()
            guard let reconciled else { throw WalletError.RetryLater(failure: PaykitFakeFailure(code: "transport")) }
            outcomes = reconciled
            return WalletReconciliation(resolved: reconciled, doubtful: [], payerSkipped: false)
        }

        func resumePayments() async throws -> [PaymentOutcome] {
            resumes += 1
            await duringOutcomes?()
            if let resumeError {
                throw resumeError
            }
            if let onResume {
                (paymentList, outcomes) = onResume
            }
            if changesDuringResume {
                PaykitWalletReads.shared.expire()
            }
            return outcomes
        }

        /// The feed reads and payments, in the order they came.
        private(set) var calls: [String] = []
        private var catchUpError: Error?

        func set(catchUpError: Error?) {
            self.catchUpError = catchUpError
        }

        /// Where the feed reads end, in turn; the last one repeats.
        private var readEnds: [PaykitFeedReadEnd] = [.complete]

        func set(readEnds: [PaykitFeedReadEnd]) {
            self.readEnds = readEnds
        }

        /// Runs while a send's outcome is looked up, as a feed read that lands meanwhile would.
        private var duringCatchUp: (@Sendable () async -> Void)?

        func set(duringCatchUp: @escaping @Sendable () async -> Void) {
            self.duringCatchUp = duringCatchUp
        }

        func catchUp() async throws -> PaykitFeedReadEnd {
            calls.append("receive")
            await duringCatchUp?()
            if let catchUpError {
                throw catchUpError
            }
            let end = readEnds.count > 1 ? readEnds.removeFirst() : readEnds[0]
            noteEnd.withLock { $0 }.forEach { $0(self, end) }
            return end
        }

        /// Told where each of its reads ends, as by Paykit's wallet.
        nonisolated let noteEnd = OSAllocatedUnfairLock(initialState: [@Sendable (FakeWallet, PaykitFeedReadEnd) -> Void]())

        private var pause: WalletPause?

        func set(pause: WalletPause?) {
            self.pause = pause
        }

        func paused() async throws -> WalletPause? {
            pause
        }

        func allowList() async throws -> AllowList {
            let kept = kept ?? []
            let reply = ReplyGrant(origin: .app(appId: Data([7])), atMs: 1, lastUsedMs: nil)
            return AllowList(
                peers: kept.union(replied).map {
                    AllowedPeer(pubky: $0, kept: kept.contains($0), reply: replied.contains($0) ? reply : nil)
                },
                deny: Array(blocked), flagged: [], inviteCodes: []
            )
        }

        func keepPeer(peer: Data) async throws {
            kept?.insert(peer)
        }

        private var removalError: WalletError?

        /// What the removal of a contact throws.
        func set(removalError: WalletError?) {
            self.removalError = removalError
        }

        func removeKeptPeer(peer: Data) async throws {
            if let removalError {
                throw removalError
            }
            kept?.remove(peer)
        }

        func removeReply(peer: Data) async throws {
            replied.remove(peer)
        }

        func block(peer: Data) async throws {
            blocked.insert(peer)
        }

        func unblock(peer: Data) async throws {
            blocked.remove(peer)
        }

        func withdrawListFrom(recipient _: Data) async throws {}

        func publishListTo(recipient _: Data, endpoints _: [PrivateListEndpoint]) async throws {}

        func queueLists(calls _: [ListCall]) async throws -> [ListAnswer] {
            []
        }

        func listsWaitingForEndpoints() async throws -> [ListWaitingForEndpoints] {
            []
        }

        func flush() async throws {}
    }

    private actor FakeEffects: PaykitOutcomeEffects {
        struct Applied: Equatable {
            let outcome: PaymentOutcome
            let paymentAttemptId: String?
            let attempt: PaykitMethodAttempt?
            var isShown = false
        }

        private(set) var applied: [Applied] = []
        /// The payment whose outcomes can't be handled.
        private var failingAttemptId: String?

        func set(failingAttemptId: String?) {
            self.failingAttemptId = failingAttemptId
        }

        func apply(
            _ outcome: PaymentOutcome, payment: PaymentEntry?, attempt: PaykitMethodAttempt?, isShown: Bool, removals _: Int
        ) async throws {
            if let failingAttemptId, payment?.attemptId == failingAttemptId {
                throw URLError(.cannotWriteToFile)
            }
            applied.append(Applied(outcome: outcome, paymentAttemptId: payment?.attemptId, attempt: attempt, isShown: isShown))
        }

        private(set) var unanswered: [PaykitIncomingRequest.ID?] = []
        private var canWriteWarnings = true
        private(set) var failedWarnings = 0

        func set(canWriteWarnings: Bool) {
            self.canWriteWarnings = canWriteWarnings
        }

        func keepUnanswered(_: PaykitMethodAttempt, for id: PaykitIncomingRequest.ID?) async throws {
            guard canWriteWarnings else {
                failedWarnings += 1
                throw URLError(.cannotWriteToFile)
            }
            unanswered.append(id)
        }

        nonisolated func tellPaid(_: PaykitMethodAttempt, to _: Data, removals _: Int) {}

        private(set) var shownOpen: [String] = []

        func showOpen(_ attempt: PaykitMethodAttempt) async throws {
            shownOpen.append(attempt.attemptId)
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

    /// Whose wallet is open. An open one always has an identity.
    private static let owner = try? PubkyProfileManager.publicKeyFromSecretKey(String(repeating: "09", count: 32))

    private var plans: PaykitPaymentPlans!
    private var orders: PaykitMemorySentRequests!
    private var journalStore: PaykitMemoryJournalStore!
    private var ledger: PaykitMemoryLedger!
    private var wallet: FakeWallet!
    private var effects: FakeEffects!
    private let automaticFile = PaykitStateFile<PaykitAutomaticPaymentState>(
        url: FileManager.default.temporaryDirectory.appendingPathComponent("automatic-\(UUID().uuidString).json")
    )
    private let reconciledFile = PaykitStateFile<PaykitAccountLoss.Reconciled>(
        url: FileManager.default.temporaryDirectory.appendingPathComponent("reconciled-\(UUID().uuidString).json")
    )
    private let savedBackup = OSAllocatedUnfairLock<Data?>(initialState: nil)
    /// What the app keeps for the wallet backup, across launches.
    private var walletBackup: PaykitWalletBackupStore {
        PaykitWalletBackupStore(
            load: { [savedBackup] in savedBackup.withLock { $0 } }, save: { [savedBackup] data in savedBackup.withLock { $0 = data } }
        )
    }

    /// Each reminder refresh, with the subscriptions it scheduled from.
    private let scheduled = OSAllocatedUnfairLock<[[PaykitSubscription.ID]]>(initialState: [])
    /// How often a backup of the store was asked for.
    private let storeChanges = OSAllocatedUnfairLock(initialState: 0)
    /// Whether each call that failed is one the feed repeats after its next read.
    private let failedCalls = OSAllocatedUnfairLock(initialState: [Bool]())
    private let keptRequests = OSAllocatedUnfairLock(initialState: 0)

    override func tearDown() {
        try? FileManager.default.removeItem(at: automaticFile.url)
        try? FileManager.default.removeItem(at: reconciledFile.url)
        super.tearDown()
    }

    override func setUpWithError() throws {
        try super.setUpWithError()
        snapshotAppDefaults("pubky_profile_deletion")
        UserDefaults.standard.removeObject(forKey: "pubky_profile_deletion")
        try isolatePaykitStorage()
        plans = PaykitPaymentPlans()
        orders = PaykitMemorySentRequests()
        journalStore = PaykitMemoryJournalStore()
        ledger = PaykitMemoryLedger()
        wallet = FakeWallet(plans: plans, orders: orders)
        effects = FakeEffects()
    }

    private func host(
        walletAvailable: Bool = true,
        received: PaykitReceivedPayments = PaykitReceivedPayments { _ in nil },
        locksReaders: PaykitLocksReaders = .shared,
        resumes: PaykitPaymentResumes = PaykitPaymentResumes(),
        accountLoss: PaykitAccountLoss? = nil,
        keptWasRefused: @escaping @Sendable () async -> Void = {},
        wholeReadEnded: @escaping @Sendable (ContinuousClock.Instant) async -> Void = { _ in },
        namePayers: @escaping @Sendable () async -> Bool = { true },
        lastStoreWrite: @escaping @Sendable () -> ContinuousClock.Instant? = { nil },
        answerWait: Duration = .seconds(9),
        dispatchWait: PaykitDispatchWait = PaykitDispatchWait(),
        readWait: Duration = .seconds(60),
        warningPause: @escaping @Sendable () async -> Void = { try? await Task.sleep(for: .milliseconds(5)) },
        destinations: PaykitDestinationWallet? = nil,
        canPayWithoutRequest: Bool = false,
        contacts: Set<String> = [],
        beforeContacts: @escaping @Sendable () async -> Void = {},
        lnurl: PaykitLnurlPay = .fake(limits: nil),
        effects appEffects: PaykitOutcomeEffects? = nil,
        openIdentity: String? = PaykitWalletRequestsTests.owner,
        shown: PaykitShownRequests = PaykitShownRequests(load: { _ in [] }, save: { _, _ in }),
        awaitsFirstRead: @escaping @Sendable () throws -> Bool = { false },
        feedWasRead: @escaping @Sendable (PaykitRequestsWallet) async throws -> Void = { _ in },
        uploadIcon: @escaping @Sendable (Data, String) async throws -> String = { _, _ in throw PaykitRequestsError.walletUnavailable },
        automaticPayments: PaykitAutomaticPayments? = nil,
        noticesStand: @escaping @Sendable ([WalletNotice]) -> Void = { _ in },
        openWallet: (@Sendable () async -> PaykitRequestsWallet?)? = nil,
        journal: PaykitMethodJournal? = nil,
        now: @escaping @Sendable () -> Date = { Date() }
    ) -> PaykitWalletRequests {
        let wallet = wallet
        let scheduled = scheduled
        let effects = appEffects ?? effects
        let automaticPayments = automaticPayments ?? PaykitAutomaticPayments(wallet: { nil }, file: automaticFile)
        let host = PaykitWalletRequests(
            wallet: openWallet ?? { walletAvailable ? wallet : nil },
            orders: orders,
            journal: journal ?? PaykitMethodJournal(store: journalStore),
            ledger: ledger,
            plans: plans,
            effects: { effects },
            uploadIcon: uploadIcon,
            automaticPayments: { automaticPayments },
            reminders: { subscriptions in
                guard let read = await subscriptions() else { return }
                scheduled.withLock { $0.append(read.map(\.id)) }
            },
            destinationWallet: { destinations },
            canPayWithoutRequest: { canPayWithoutRequest },
            isSavedContact: {
                await beforeContacts()
                return contacts.contains($0)
            },
            lnurl: lnurl,
            received: received,
            walletBackup: walletBackup,
            openIdentity: { openIdentity },
            shown: shown,
            awaitsFirstRead: awaitsFirstRead,
            feedWasRead: feedWasRead,
            storeChanged: { [storeChanges] in storeChanges.withLock { $0 += 1 } },
            callFailed: { [failedCalls] _, isRepeated in failedCalls.withLock { $0.append(isRepeated) } },
            requestKept: { [keptRequests] in keptRequests.withLock { $0 += 1 } },
            noticesStand: noticesStand,
            locksReaders: { locksReaders },
            resumes: resumes,
            accountLoss: accountLoss ?? reconciledSinceLoss(),
            keptWasRefused: keptWasRefused,
            wholeReadEnded: wholeReadEnded,
            namePayers: namePayers,
            answerWait: PaykitAnswerWait(limit: answerWait, lastStoreWrite: lastStoreWrite),
            dispatchWait: dispatchWait,
            readWait: readWait,
            warningPause: warningPause,
            now: now
        )
        wallet?.noteEnd.withLock { $0.append { [weak host] in host?.noteRead($0, end: $1) } }
        return host
    }

    /// The account as it is once everything from before its loss is reconciled.
    private func reconciledSinceLoss(at generation: UInt64 = 2) -> PaykitAccountLoss {
        let accountLoss = PaykitAccountLoss(reconciledFile: reconciledFile, appId: { Data([4]) })
        accountLoss.accountWasReconciled(at: generation)
        return accountLoss
    }

    private let requestId = RequestId(payee: Data(repeating: 7, count: 32), requestHash: Data(repeating: 1, count: 32))
    private let lightningPlan = PaykitPaymentPlan(rail: .lightning, amountSats: 1500, destination: PaykitDestination(
        appId: Data([4]), endpoint: PaykitBitcoin.lightningBolt11, payload: "lnbcrt1", payloadHash: Data([6]),
        amount: PaykitBitcoin.amount(sats: 1500)
    ))

    /// `plan` as a review stages it, with where the payment goes.
    private func named(_ plan: PaykitPaymentPlan) -> PaykitPaymentPlan {
        var plan = plan
        plan.destination = destination(plan.rail == .onchain ? "btc-regtest-p2wpkh" : PaykitBitcoin.lightningBolt11)
        return plan
    }

    private func refusing(_ refusal: PaymentRefusal, code: String = "payment_refused") -> PaymentResult {
        PaymentResult(decision: .error(error: .NeedsUser(failure: PaykitFakeFailure(code: code, refusal: refusal))), publicFailures: [])
    }

    private func doubt(otherAppFailed: Int = 0, pendingAtMethod: Int = 0, unknown: Int = 0) -> PriorPaymentDoubt {
        PriorPaymentDoubt(
            obligation: Data([9]), step: nil, restored: [], unknown: (0 ..< unknown).map { "u\($0)" }, orphaned: [],
            nextPossiblyDuplicate: true, pendingAtMethod: (0 ..< pendingAtMethod).map { "p\($0)" },
            otherAppFailed: (0 ..< otherAppFailed).map { "o\($0)" }, divergent: false, afterDistrust: false, earlyPin: false,
            beforeLoss: nil, unverifiedHistory: false, mayBeMoved: false, claimDeletedByAge: false
        )
    }

    /// When a sample request expires, by the real clock and by the one of a test that has its own.
    private lazy var expiresAtMs = max(Date().paykitMs, startMs) + dayMs

    private func oneTime(
        payee: Data,
        value: String = "0.000015",
        status: OneTimeRequestStatus = .open,
        stoppedBy: StoppedBy? = nil,
        held: PaymentRefusal? = nil,
        receipt: Receipt? = nil
    ) -> OneTimeRequest {
        OneTimeRequest(
            id: RequestId(payee: payee, requestHash: Data(repeating: 2, count: 32)), record: Data([3]),
            amount: Amount(asset: PaykitBitcoin.asset, value: value), paymentReference: "Coffee", label: nil,
            proposalExpiresAtMs: expiresAtMs, status: status, stoppedBy: stoppedBy, held: held, manualOnly: true, divergent: false,
            receipt: receipt
        )
    }

    private func payee(
        _ record: UInt8, hash: Data?, status: PayeeStatus, stoppedBy: StoppedBy? = nil, recurring: Bool = false, attemptId: String? = nil
    ) -> PayeeRequest {
        PayeeRequest(
            record: Data([record]), payer: Data(repeating: 4, count: 32), requestHash: hash, amount: nil, label: nil, attemptId: attemptId,
            status: status, stoppedBy: stoppedBy, divergent: false, recurring: recurring, periods: []
        )
    }

    private static let ownEndpoints = [
        ListEndpoint(identifier: PaykitBitcoin.lightningBolt11, payload: "lnbcrt1own"),
        ListEndpoint(identifier: "btc-regtest-p2wpkh", payload: "bcrt1qown"),
    ]

    /// The payee's record of a request sent as `sent`, or of one that differs from it.
    private static func record(
        of sent: (peer: Data, draft: RequestDraft), hash: Data, payer: Data? = nil, reference: String? = nil, amount: Amount? = nil,
        endpoints: [ListEndpoint]? = nil, label: String? = nil, status: PayeeStatus = .requested, attemptId: String? = nil
    ) -> PayeeRequest {
        var record = PayeeRequest(
            record: hash, payer: payer ?? sent.peer, requestHash: hash, paymentReference: reference ?? sent.draft.paymentReference,
            destination: endpoints.map { .endpoints(endpoints: $0) } ?? sent.draft.destination, amount: amount ?? sent.draft.amount, label: label,
            attemptId: attemptId, status: status, divergent: false, recurring: false, periods: []
        )
        record.proposalExpiresAtMs = sent.draft.proposalExpiresAtMs
        return record
    }

    private func paymentEntry(
        _ attemptId: String, stage: PaymentStage = .finished, of request: RequestId? = nil, period: BillingPeriod? = nil,
        endpoint: String = PaykitBitcoin.lightningBolt11, paidByMethod: Bool = true, allowance: Data? = nil
    ) -> PaymentEntry {
        PaymentEntry(
            attemptId: attemptId, attempt: PaykitFakeDoubtfulAttempt(attemptId), obligation: Data([1]),
            payee: request?.payee ?? Data([2]), requestHash: request?.requestHash,
            period: period, allowance: allowance, amount: PaykitBitcoin.amount(sats: 1500), endpoint: endpoint, stage: stage,
            commitPending: false, restored: false, paidByMethod: paidByMethod, proofJson: nil, recordHeld: false, paid: nil, rate: nil, receipt: nil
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
        XCTAssertEqual(request.expiresAt, Date(paykitMs: expiresAtMs))
        XCTAssertTrue(request.manualOnly)
        XCTAssertEqual(request.status, .payable)
        XCTAssertTrue(request.isPayable)
    }

    /// A request as a shop makes it, with its own identifier as the payment reference.
    private func shopRequest(
        payee: Data, reference: String = "0123456789abcdef0123456789abcdef", label: String? = "shop", metadata: String?
    ) -> OneTimeRequest {
        OneTimeRequest(
            id: RequestId(payee: payee, requestHash: Data(repeating: 2, count: 32)), record: Data([3]),
            amount: PaykitBitcoin.amount(sats: 1500), paymentReference: reference, label: label, proposalExpiresAtMs: nil,
            metadataJson: metadata.map { Data($0.utf8) }, status: .open, held: nil, manualOnly: true, divergent: false, receipt: nil
        )
    }

    func testARequestsNoteIsTheOneInItsMetadataOnOneLineAndNoLongerThanAReference() throws {
        let seller = try key(5)
        let notes = [
            #"{"note":"Pubky Shop order 1a2b3c4d"}"#: "Pubky Shop order 1a2b3c4d",
            #"{"note":"  Two\nlines\u0007 ","subscription":{}}"#: "Two lines",
            #"{"note":"\#(String(repeating: "é", count: 300))"}"#: String(repeating: "é", count: 256),
        ]
        for (metadata, note) in notes {
            for label in ["shop", nil] {
                let request = shopRequest(payee: seller.bytes, label: label, metadata: metadata)
                XCTAssertEqual(PaykitIncomingRequest(request, payee: seller.publicKey).note, note, label ?? "without a label")
            }
        }
    }

    func testARequestWithoutANoteInItsMetadataShowsItsReferenceUnlessAShopSentIt() throws {
        let seller = try key(5)
        for metadata in [nil, "note", "[]", "{}", #"{"note":7}"#, #"{"note":null}"#, #"{"note":["Lunch"]}"#, #"{"note":" \n "}"#] {
            for (label, reference, note) in [("shop", "Lunch", ""), (nil, "Lunch", "Lunch"), (nil, "bitkit-0a1b2c3d", "")] {
                let request = shopRequest(payee: seller.bytes, reference: reference, label: label, metadata: metadata)
                XCTAssertEqual(
                    PaykitIncomingRequest(request, payee: seller.publicKey).note, note,
                    "\(metadata ?? "no metadata"), \(reference) from \(label ?? "a contact")"
                )
            }
        }
    }

    func testThePaymentOfARequestKeepsTheNoteTheRequestShows() async throws {
        let wallet = try XCTUnwrap(wallet)
        let seller = try key(5)
        let journal = try PaykitMethodJournal(store: XCTUnwrap(journalStore))
        let rails = try PaykitLivePaymentRails(plans: XCTUnwrap(plans), isNodeOn: { true })
        let method = PaykitWalletPaymentMethod(rails: rails, journal: journal)
        for (attemptId, metadata, note) in [("order", #"{"note":"Pubky Shop order 1a2b3c4d"}"#, "Pubky Shop order 1a2b3c4d"), ("none", nil, nil)] {
            let request = shopRequest(payee: seller.bytes, metadata: metadata)
            await wallet.set(requests: [request])
            await wallet.set(beforePaying: {
                _ = try? await method.pay(payment: MethodPayment(
                    payee: seller.bytes, endpoint: PaykitBitcoin.lightningBolt11, payload: "lnbcrt1", amount: request.amount,
                    attemptId: attemptId, paymentReference: request.paymentReference
                ))
            })

            _ = try await host().pay(PaykitIncomingRequest(request, payee: seller.publicKey), plan: lightningPlan)

            let attempt = try XCTUnwrap(journal.attempt(attemptId))
            XCTAssertEqual(attempt.note, note)
        }
    }

    func testAPlanIsTakenByOnePaymentOnly() async throws {
        let (plans, plan) = try (XCTUnwrap(plans), lightningPlan)

        let isTaken = try await plans.during(plan) { ["first", "second"].map { plans.began(plan, attemptId: $0) } }

        XCTAssertEqual(isTaken, [true, false])
    }

    func testAPaymentTheMethodGetsOnlyAfterItsCallEndedNeverTakesTheNextOnesPlace() async throws {
        let wallet = try XCTUnwrap(wallet)
        let seller = try key(5)
        let journal = try PaykitMethodJournal(store: XCTUnwrap(journalStore))
        let rails = try PaykitLivePaymentRails(plans: XCTUnwrap(plans), isNodeOn: { true })
        let method = PaykitWalletPaymentMethod(rails: rails, journal: journal)
        func payment(_ attemptId: String, for request: OneTimeRequest) -> MethodPayment {
            MethodPayment(
                payee: seller.bytes, endpoint: PaykitBitcoin.lightningBolt11, payload: "lnbcrt1", amount: request.amount,
                attemptId: attemptId, paymentReference: request.paymentReference
            )
        }
        let unanswered = WalletError.OutcomeUnknown(failure: PaykitFakeFailure(code: "transport_no_answer"))

        // Either the first call names its attempt, or only the references tell the two requests apart.
        for (reference, isNamed) in [("Dinner", true), ("Lunch", false)] {
            let host = host()
            let (late, next) = ("late \(reference)", "next \(reference)")
            let first = shopRequest(payee: seller.bytes, reference: reference, metadata: nil)
            var second = shopRequest(payee: seller.bytes, reference: "Dinner", metadata: nil)
            second.id = RequestId(payee: seller.bytes, requestHash: Data(repeating: 3, count: 32))
            await wallet.set(requests: [first, second])
            await wallet.set(beforePaying: {})
            await wallet.set(payResult: PaymentResult(
                decision: isNamed ? .outcome(outcome: .pending(attemptId: late)) : .error(error: unanswered), publicFailures: []
            ))
            _ = try await host.pay(PaykitIncomingRequest(first, payee: seller.publicKey), plan: lightningPlan)

            let payments = [payment(late, for: first), payment(next, for: second)]
            await wallet.set(beforePaying: {
                for payment in payments {
                    _ = try? await method.pay(payment: payment)
                }
            })
            await wallet.set(payResult: PaymentResult(decision: .outcome(outcome: .pending(attemptId: next)), publicFailures: []))
            _ = try await host.pay(PaykitIncomingRequest(second, payee: seller.publicKey), plan: lightningPlan)

            XCTAssertNil(try journal.attempt(late)?.paysFor, reference)
            XCTAssertEqual(try journal.attempt(next)?.paysFor, PaykitIncomingRequest.ID(request: second.id).journalKey, reference)
        }
    }

    func testARequestOrPeriodGetsItsPaymentWhateverItsReferenceSaysAndNoOtherOne() async throws {
        let (wallet, plans) = try (XCTUnwrap(wallet), XCTUnwrap(plans))
        let seller = try key(5)
        let generated = PaykitPaymentReference.make(note: "", orderId: UUID())
        let references = [
            generated, PaykitPaymentReference.make(note: generated, orderId: UUID()), "  Lunch  with\u{A0}Ana ",
            String(repeating: "\u{1F35C} e\u{301} ", count: 51) + "!", String(repeating: "x", count: 256),
        ]
        let isPaid = OSAllocatedUnfairLock(initialState: [Bool]())
        func payment(_ reference: String) -> MethodPayment {
            MethodPayment(
                payee: seller.bytes, endpoint: PaykitBitcoin.lightningBolt11, payload: "lnbcrt1", amount: PaykitBitcoin.amount(sats: 1500),
                attemptId: "attempt", paymentReference: reference
            )
        }

        for reference in references {
            var subscription = recurring(status: .subscribed, payee: seller.bytes, startsAt: Date().paykitMs - dayMs / 2)
            subscription.paymentReference = reference
            await wallet.set(requests: [shopRequest(payee: seller.bytes, reference: reference, metadata: nil)])
            await wallet.set(recurring: [subscription])
            let requests = try await host().incomingRequests()
            XCTAssertEqual(requests.count, 2)
            let (itsOwn, another) = (payment(reference), payment("Another"))
            await wallet.set(beforePaying: {
                isPaid.withLock { $0 = [itsOwn, another].map { plans.plan(for: $0) != nil } }
            })

            for isListed in [true, false] {
                if !isListed {
                    await wallet.set(requests: [])
                    await wallet.set(recurring: [])
                }
                for request in requests {
                    isPaid.withLock { $0 = [] }
                    _ = try await host().pay(request, plan: lightningPlan)
                    XCTAssertEqual(isPaid.withLock { $0 }, [true, false], "\(reference), listed: \(isListed), period: \(request.period != nil)")
                }
            }
        }
    }

    func testRequestsFromAndToABlockedContactAreHiddenUntilItIsUnblocked() async throws {
        let wallet = try XCTUnwrap(wallet)
        let (blocked, other) = try (key(1), key(2))
        try orders.save([sentOrder(to: blocked.publicKey), sentOrder(to: other.publicKey)])
        let host = host()
        // Paykit marks a blocked payee's open request itself; one that ended, or that another wallet handles, keeps its status.
        await wallet.set(requests: [
            oneTime(payee: blocked.bytes, status: .blocked), oneTime(payee: blocked.bytes, status: .cancelled),
            oneTime(payee: blocked.bytes, status: .beingHandledByOtherWallet), oneTime(payee: other.bytes),
            oneTime(payee: other.bytes, status: .beingHandledByOtherWallet),
        ])
        await wallet.set(blocked: [blocked.bytes])
        await host.afterReceive(wallet)

        let incoming = try await host.incomingRequests()
        let sent = try await host.sentRequests()
        XCTAssertEqual(incoming.map(\.payee), [other.publicKey, other.publicKey])
        XCTAssertEqual(sent.map(\.payer), [other.publicKey])
        let listed = try await host.listedRequests()
        XCTAssertEqual(listed?.filter { $0.payee == blocked.bytes }.count, 1, "Still the wallet's, so it doesn't open again as new")

        await wallet.set(requests: [
            oneTime(payee: blocked.bytes), oneTime(payee: blocked.bytes, status: .cancelled), oneTime(payee: other.bytes),
        ])
        await wallet.set(blocked: [])
        await host.afterReceive(wallet)
        let allIncoming = try await host.incomingRequests()
        let allSent = try await host.sentRequests()
        XCTAssertEqual(allIncoming.map(\.payee), [blocked.publicKey, blocked.publicKey, other.publicKey])
        XCTAssertEqual(allSent.count, 2)
    }

    func testWhatIsShownStaysWhilePaykitCantReadIt() async throws {
        let wallet = try XCTUnwrap(wallet)
        let (contact, other) = try (key(1), key(2))
        let host = host(now: { [startMs] in Date(paykitMs: startMs + 1000) })
        await wallet.set(requests: [oneTime(payee: contact.bytes), oneTime(payee: other.bytes)])
        await wallet.set(recurring: [recurring(status: .subscribed, payee: contact.bytes, acceptedAt: startMs)])
        let shown = try await host.incomingRequests()
        XCTAssertEqual(shown.map(\.status), [.payable, .payable, .payable])

        await wallet.set(requests: [oneTime(payee: other.bytes, status: .rejected, stoppedBy: .payer)])
        await wallet.set(recurring: [])
        await wallet.set(requestsLeftOut: 1)

        for _ in 0 ..< 2 {
            let requests = try await host.incomingRequests()
            XCTAssertEqual(requests.filter { $0.payee == contact.publicKey }.map(\.status), [.payable, .payable])
            XCTAssertEqual(requests.filter { $0.payee == other.publicKey }.map(\.status), [.declined], "What it can read is up to date")
            let subscriptions = try await host.subscriptions()
            XCTAssertEqual(subscriptions.count, 1)
            let ends = try await host.activeSubscriptionEnds(with: contact.publicKey)
            XCTAssertEqual(ends.count, 1)
            let listed = try await host.listedRequests()
            XCTAssertNil(listed, "Not all it has")
        }

        await wallet.set(requestsLeftOut: 0)
        let requests = try await host.incomingRequests()
        XCTAssertEqual(requests.map(\.payee), [other.publicKey])
        let subscriptions = try await host.subscriptions()
        XCTAssertTrue(subscriptions.isEmpty)
    }

    /// As after a restore: what the backup brought shows at once, and is as it was then.
    func testARestoredWalletShowsWhatItHasAndDecidesNothingUntilItHasReadAll() async throws {
        let wallet = try XCTUnwrap(wallet)
        let (contact, other, stranger) = try (key(1), key(2), key(3))
        let start = Date().paykitMs - dayMs - dayMs / 2
        let paid = BillingPeriod(startsAt: start, endsAt: start + dayMs)
        let due = BillingPeriod(startsAt: start + dayMs, endsAt: start + 2 * dayMs)
        await wallet.set(requests: [oneTime(payee: contact.bytes), oneTime(payee: other.bytes, status: .expired)])
        await wallet.set(recurring: [
            recurring(status: .subscribed, payee: contact.bytes, startsAt: start, acceptedAt: start, paidPeriods: [paid]),
            recurring(status: .open, payee: stranger.bytes, startsAt: start),
        ])
        await wallet.set(isComplete: false)
        let host = try host(openIdentity: key(9).publicKey)

        let shown = try await host.shownRequests { XCTAssertEqual($1.entries.map(\.status), [.payable, .payable]) }
        XCTAssertEqual(shown.entries.map(\.status), [.paid, .payable, .payable], "Nothing says that one expired")
        XCTAssertEqual(shown.entries.map(\.period), [paid, nil, nil], "The one due may be paid by now")
        let subscriptions = try await host.shownSubscriptions()
        XCTAssertEqual(subscriptions.entries.count, 2)
        for (name, decide) in Self.decisions(host) {
            do {
                try await decide()
                XCTFail(name)
            } catch {
                XCTAssertEqual(error as? PaykitRequestsError, .recordsNotListed, name)
            }
        }

        await wallet.set(isComplete: true)
        let all = try await host.shownRequests { _, _ in }
        XCTAssertEqual(all.entries.map(\.status), [.paid, .payable, .payable, .expired])
        XCTAssertEqual(all.entries.map(\.period), [paid, due, nil, nil])
        XCTAssertNil(all.refusal)
        let listed = try await host.listedRequests()
        XCTAssertEqual(listed?.count, 4)
        let proposal = try await host.proposalForPresentation()
        XCTAssertEqual(proposal?.counterparty, stranger.publicKey)
    }

    /// What goes by the requests the wallet lists.
    private static func decisions(_ host: PaykitWalletRequests) -> [(name: String, decide: () async throws -> Void)] {
        [
            ("The sheets shown that are forgotten", { _ = try await host.listedRequests() }),
            ("The payment that opens by itself", { _ = try await host.incomingRequests() }),
            ("The review that opens by itself", { _ = try await host.proposalForPresentation() }),
            ("The reminders", { _ = try await host.subscriptions() }),
            ("The subscriptions that keep the profile", { _ = try await host.runningSubscriptions() }),
            ("Whether an empty list has more to load", { _ = try await host.isHistoryLoading() }),
        ]
    }

    /// As for a moment after the wallet's certificate was renewed.
    func testWhatIsShownStaysWhileTheWalletReadsAllAgain() async throws {
        let wallet = try XCTUnwrap(wallet)
        let contact = try key(1)
        let start = Date().paykitMs - dayMs / 2
        await wallet.set(requests: [oneTime(payee: contact.bytes)])
        await wallet.set(recurring: [recurring(status: .subscribed, payee: contact.bytes, startsAt: start, acceptedAt: start)])
        let host = host()
        _ = try await (host.incomingRequests(), host.subscriptions())

        await wallet.set(requests: [])
        await wallet.set(recurring: [])
        await wallet.set(isComplete: false)
        for _ in 0 ..< 2 {
            let shown = try await host.shownRequests { _, _ in }
            XCTAssertEqual(shown.entries.map(\.status), [.payable])
            let subscriptions = try await host.shownSubscriptions()
            XCTAssertEqual(subscriptions.entries.map(\.lifecycleState), [.activeRecurring])
        }

        await wallet.set(isComplete: true)
        let shown = try await host.shownRequests { _, _ in }
        XCTAssertTrue(shown.entries.isEmpty, "The wallet has none of them any more")
        let subscriptions = try await host.shownSubscriptions()
        XCTAssertTrue(subscriptions.entries.isEmpty)
    }

    func testThePaymentsOfTheSubscriptionsShowWhileTheOneTimeRequestsCantBeRead() async throws {
        let wallet = try XCTUnwrap(wallet)
        let (contact, blocked) = try (key(1), key(2))
        let start = Date().paykitMs - dayMs / 2
        await wallet.set(requests: [oneTime(payee: contact.bytes)])
        let paid = BillingPeriod(startsAt: start, endsAt: start + dayMs)
        await wallet.set(recurring: [
            recurring(status: .subscribed, payee: contact.bytes, startsAt: start, acceptedAt: start),
            recurring(status: .subscribed, payee: blocked.bytes, startsAt: start, acceptedAt: start, paidPeriods: [paid]),
        ])
        await wallet.set(blocked: [blocked.bytes])
        await wallet.set(requestsError: SendFailed())
        var shown: [PaykitIncomingRequest] = []

        do {
            _ = try await host().shownRequests { part, list in
                XCTAssertEqual(part, .periods)
                shown = list.entries
            }
            XCTFail("The one-time requests are missing")
        } catch {
            XCTAssertTrue(error is SendFailed)
        }
        XCTAssertEqual(shown.map(\.requestId.payee), [contact.bytes])
        XCTAssertEqual(shown.map(\.status), [.payable])
    }

    func testTheListsEndTheirLoadingWithoutTheSentRequestsOnceTheirFileIsDamaged() async throws {
        let wallet = try XCTUnwrap(wallet)
        let contact = try key(1)
        let start = Date().paykitMs - dayMs / 2
        await wallet.set(requests: [oneTime(payee: contact.bytes)])
        await wallet.set(recurring: [recurring(status: .subscribed, payee: contact.bytes, startsAt: start, acceptedAt: start)])
        orders.set(loadError: Swift.DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "damaged")))
        let host = host()

        let payments = await PaymentRequestsModel(host: host, checks: noChecks)
        await payments.load()
        let listed = await payments.active + payments.history
        XCTAssertEqual(listed.count, 2, "The request and the payment of the subscription don't need the file")
        let hasLoaded = await payments.hasLoaded
        XCTAssertTrue(hasLoaded)

        let subscriptions = await SubscriptionsModel(host: host, underWay: PaykitActionsUnderWay())
        await subscriptions.load()
        let paid = await subscriptions.subscriptions
        XCTAssertEqual(paid.map(\.counterparty), [contact.publicKey])
        let haveLoaded = await subscriptions.hasLoaded
        XCTAssertTrue(haveLoaded)
        XCTAssertTrue(orders.saves.isEmpty, "The file stays as it is")

        await wallet.set(requestsError: SendFailed())
        let failing = await PaymentRequestsModel(host: host, checks: noChecks)
        PaykitWalletReads.shared.expire()
        await failing.load()
        let isLoaded = await failing.hasLoaded
        XCTAssertFalse(isLoaded, "The received requests can still be read later")
    }

    /// As when the app goes to the background after the received requests couldn't be read.
    func testNothingSentIsListedOnceTheWalletIsClosed() async throws {
        let contact = try key(1)
        try orders.save([PaykitSentRequest(
            id: UUID(), payer: contact.publicKey, sats: 1500, note: "", createdAt: Date(), expiresAt: nil, invoice: nil, address: nil
        )])
        await wallet.set(blocked: [contact.bytes])
        let sent = try await host().sentRequests()
        XCTAssertEqual(sent.count, 0)

        do {
            let sent = try await host(walletAvailable: false).sentRequests()
            XCTFail("Only the open wallet knows whom the user blocked, so nobody would be left out: \(sent.count)")
        } catch {
            XCTAssertEqual(error as? PaykitRequestsError, .walletUnavailable)
        }
    }

    func testAnAcceptedSubscriptionIsNoErrorWhileTheFileOfTheSentRequestsIsDamaged() async throws {
        let payee = try key(3).bytes
        await wallet.set(recurring: [recurring(status: .open, payee: payee, startsAt: Date().paykitMs + dayMs)])
        orders.set(loadError: Swift.DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "damaged")))
        let model = await SubscriptionsModel(host: host(), underWay: PaykitActionsUnderWay())
        await model.load()
        let listed = await model.subscriptions
        let proposal = try XCTUnwrap(listed.first)

        await wallet.set(recurring: [recurring(status: .subscribed, payee: payee, startsAt: Date().paykitMs + dayMs)])
        guard case .sent(nil) = try await model.accept(proposal) else { return XCTFail("It runs, and nothing is due yet") }
        let accepted = await wallet.accepted.map(\.id)
        XCTAssertEqual(accepted, [proposal.incomingRequest])
        // It is reminded of all the same, in a task that nobody waits for.
        try await waitUntil { self.scheduled.withLock { $0.last } == [proposal.id] }
    }

    func testAProposalExpiresOnlyByACompleteListReadSinceItsDeadline() async throws {
        let wallet = try XCTUnwrap(wallet)
        let deadline = Date(paykitMs: startMs + 1000)
        let clock = OSAllocatedUnfairLock(initialState: Date(paykitMs: startMs))
        let after = deadline.addingTimeInterval(1)
        var received = try recurring(status: .open, payee: key(1).bytes)
        received.proposalExpiresAtMs = deadline.paykitMs
        var sent = try PaykitSentRequest(
            id: UUID(), payer: key(2).publicKey, sats: 1500, note: "", createdAt: Date(paykitMs: startMs), expiresAt: deadline, invoice: nil,
            address: nil
        )
        (sent.frequency, sent.status, sent.requestHash) = (.monthly, .requested, Data(repeating: 5, count: 32))
        try orders.save([sent])
        await wallet.set(recurring: [received])
        let host = host(now: { clock.withLock { $0 } })
        func assertShown(_ isShown: Bool, isActionable: Bool = false, _ message: String) async throws {
            let shown = try await host.shownSubscriptions().entries
            let date = clock.withLock { $0 }
            XCTAssertEqual(shown.map { $0.isProposalVisible(at: date) }, [isShown, isShown], message)
            XCTAssertEqual(shown.map { $0.isExpired(at: date) }, [!isShown, !isShown], message)
            let actionable = shown.map { $0.isPayer ? $0.isProposalActionable(at: date) : $0.canCancel(at: date) }
            XCTAssertEqual(actionable, [isActionable, isActionable], message)
        }

        try await assertShown(true, isActionable: true, "Before the deadline")
        let kept = try await host.shownSubscriptions().entries
        XCTAssertEqual(kept.map { $0.isExpired(at: after) }, [false, false], "Kept past the deadline")
        XCTAssertEqual(kept.map { $0.isProposalActionable(at: after) || $0.canCancel(at: after) }, [false, false])

        clock.withLock { $0 = after }
        received.status = .expired
        await wallet.set(recurring: [received])
        await wallet.set(isComplete: false)
        PaykitWalletReads.shared.expire()
        try await assertShown(true, "A record still to come may say that it was accepted")

        await wallet.set(isComplete: true)
        PaykitWalletReads.shared.expire()
        try await assertShown(false, "Complete")

        await wallet.set(isComplete: false)
        PaykitWalletReads.shared.expire()
        try await assertShown(false, "It doesn't come back")
    }

    func testAProposalWhoseRecordCantBeReadAsItExpiresStaysUntilItIs() async throws {
        let wallet = try XCTUnwrap(wallet)
        let clock = OSAllocatedUnfairLock(initialState: Date(paykitMs: startMs))
        var received = try recurring(status: .open, payee: key(1).bytes)
        received.proposalExpiresAtMs = startMs + 1000
        let host = host(now: { clock.withLock { $0 } })
        func shown(_ requests: [RecurringRequest], leftOut: UInt64) async throws -> [Bool] {
            await wallet.set(requestsLeftOut: leftOut)
            await wallet.set(recurring: requests)
            let date = clock.withLock { $0 }
            return try await host.shownSubscriptions().entries.map { $0.isProposalVisible(at: date) && !$0.isExpired(at: date) }
        }
        let first = try await shown([received], leftOut: 0)
        XCTAssertEqual(first, [true])

        clock.withLock { $0 = Date(paykitMs: startMs + 2000) }
        let lacked = try await shown([], leftOut: 1)
        XCTAssertEqual(lacked, [true], "Its record may say that it was accepted")

        received.status = .expired
        let read = try await shown([received], leftOut: 1)
        XCTAssertEqual(read, [false])
        let lackedAgain = try await shown([], leftOut: 1)
        XCTAssertEqual(lackedAgain, [false], "It doesn't come back")
    }

    func testATappedAlertGetsTheSubscriptionsListedNowAndNoneOfAnEarlierList() async throws {
        let wallet = try XCTUnwrap(wallet)
        let (first, second) = try (recurring(status: .open, payee: key(1).bytes), recurring(status: .open, payee: key(2).bytes))
        await wallet.set(recurring: [first])
        let host = host()
        func now() async throws -> (ids: [RequestId?], blocked: Set<RequestId>, isWhole: Bool) {
            let (list, blocked) = try await host.incomingSubscriptionsNow()
            return (list.entries.map(\.incomingRequest), blocked, list.isWhole)
        }
        var read = try await now()
        XCTAssertEqual(read.ids, [first.id])
        XCTAssertTrue(read.isWhole)
        _ = try await host.shownIncomingSubscriptions()

        await wallet.changesUntold(recurring: [second], leftOut: 1)
        read = try await now()
        XCTAssertEqual(read.ids, [second.id])
        XCTAssertFalse(read.isWhole)
        let shown = try await host.shownIncomingSubscriptions()
        XCTAssertEqual(shown.entries.map(\.incomingRequest), [first.id], "The screens keep theirs")

        await wallet.changesUntold(recurring: [first, second], leftOut: 0)
        try await wallet.set(blocked: [key(2).bytes])
        read = try await now()
        XCTAssertEqual(read.ids, [first.id])
        XCTAssertEqual(read.blocked, [second.id])
        XCTAssertTrue(read.isWhole)

        var listedAsBlocked = second
        listedAsBlocked.status = .blocked
        await wallet.changesUntold(recurring: [first, listedAsBlocked], leftOut: 0)
        await wallet.set(blocked: [])
        read = try await now()
        XCTAssertEqual(read.ids, [first.id])
        XCTAssertEqual(read.blocked, [second.id], "Unblocked since the list was read")

        await wallet.set(isComplete: false)
        read = try await now()
        XCTAssertFalse(read.isWhole)
    }

    func testATappedAlertGetsASubscriptionWhoseDeclineTheServerRefused() async throws {
        let wallet = try XCTUnwrap(wallet)
        let proposal = try recurring(status: .open, payee: key(4).bytes)
        await wallet.set(recurring: [proposal])
        await wallet.set(rejectError: .OutcomeUnknown(failure: PaykitFakeFailure(code: "outcome_unknown", keptBatch: Data([1]))))
        let host = host()
        try await host.decline(proposal.id)
        var now = try await host.incomingSubscriptionsNow().list
        XCTAssertEqual(now.entries.map(\.incomingRequest), [proposal.id])
        XCTAssertEqual(now.entries.map(\.lifecycleState), [.rejected], "Paykit still has to send it")

        _ = await host.reading(wallet) { report() }
        now = try await host.incomingSubscriptionsNow().list
        XCTAssertEqual(now.entries.map(\.incomingRequest), [proposal.id])
        XCTAssertEqual(now.entries.map(\.lifecycleState), [.proposed], "As its record says")
    }

    /// Whether the payer accepted it only its own record says, whatever the received ones do.
    func testASentProposalWhoseRecordCantBeReadAsItExpiresStaysUntilItIs() async throws {
        let wallet = try XCTUnwrap(wallet)
        // One whose delivery failed may have reached the payer.
        for status in [.requested, .failed] as [PaykitSentRequest.Status] {
            let clock = OSAllocatedUnfairLock(initialState: Date(paykitMs: startMs))
            var sent = sentOrder(status: status, expiresAt: Date(paykitMs: startMs + 1000))
            sent.frequency = .monthly
            // The record it was linked to before that could no longer be read.
            sent.record = Data([1])
            try orders.save([sent])
            let record = payee(1, hash: sent.requestHash, status: .requested, recurring: true)
            let accepted = payee(1, hash: sent.requestHash, status: .accepted, recurring: true)
            let host = host(now: { clock.withLock { $0 } })
            func shown(_ records: [PayeeRequest], leftOut: UInt64) async throws -> (isOpen: Bool, canDelete: Bool) {
                await wallet.set(leftOut: leftOut)
                await wallet.set(activity: [records])
                PaykitWalletReads.shared.expire()
                let date = clock.withLock { $0 }
                let proposals = try await host.subscriptions()
                let proposal = try XCTUnwrap(proposals.first)
                return (proposal.isProposalVisible(at: date) && !proposal.isExpired(at: date), proposal.canCancel(at: date))
            }
            let first = try await shown([], leftOut: 1)
            XCTAssertTrue(first == (true, true), "\(status)")

            clock.withLock { $0 = Date(paykitMs: startMs + 2000) }
            let lacked = try await shown([], leftOut: 1)
            XCTAssertTrue(lacked == (true, false), "Its record may say that it was accepted: \(status), \(lacked)")

            for leftOut in [1, 1, 0] as [UInt64] {
                let read = try await shown(leftOut == 1 ? [record] : [], leftOut: leftOut)
                XCTAssertTrue(read == (false, false), "\(status), left out: \(leftOut), \(read)")
            }
            let lackedAgain = try await shown([], leftOut: 1)
            XCTAssertTrue(lackedAgain == (false, false), "It doesn't come back: \(status), \(lackedAgain)")

            let answered = try await shown([accepted], leftOut: 0)
            XCTAssertTrue(answered == (true, false), "The order follows its record only later: \(status), \(answered)")
            let answerLacked = try await shown([], leftOut: 1)
            XCTAssertTrue(answerLacked == (true, false), "It was accepted: \(status), \(answerLacked)")
        }
    }

    /// Nothing tells that a deadline passed, so the wallet's answers from before it are still kept.
    func testAProposalDoesntExpireByAnAnswerFromBeforeItsDeadline() async throws {
        let wallet = try XCTUnwrap(wallet)
        let clock = OSAllocatedUnfairLock(initialState: Date(paykitMs: startMs))
        var received = try recurring(status: .open, payee: key(1).bytes)
        received.proposalExpiresAtMs = startMs + 1000
        var sent = sentOrder(expiresAt: Date(paykitMs: startMs + 1000))
        sent.frequency = .monthly
        try orders.save([sent])
        let activityReads = OSAllocatedUnfairLock(initialState: 0)
        await wallet.set(beforeActivity: { activityReads.withLock { $0 += 1 } })
        await wallet.set(activity: [[payee(1, hash: sent.requestHash, status: .requested, recurring: true)]])
        await wallet.set(recurring: [received])
        let host = host(now: { clock.withLock { $0 } })
        _ = try await PaykitWalletReads.shared.activity(of: wallet)
        let before = try await host.subscriptions()
        XCTAssertEqual(before.map(\.lifecycleState), [.proposed, .proposed])

        clock.withLock { $0 = Date(paykitMs: startMs + 2000) }
        try await wallet.changesUntold(recurring: [recurring(status: .subscribed, payee: key(1).bytes, acceptedAt: startMs)])
        for _ in 0 ..< 2 {
            let after = try await host.subscriptions()
            XCTAssertEqual(after.map(\.lifecycleState), [.activeRecurring, .proposed])
            XCTAssertEqual(after.map { $0.isExpired(at: Date(paykitMs: startMs + 2000)) }, [false, true])
            let reads = await wallet.recurringReads
            XCTAssertEqual(reads, 2, "Both are read once more")
            XCTAssertEqual(activityReads.withLock { $0 }, 2, "Both are read once more")
        }
    }

    /// As once the phone's clock was set back.
    func testAProposalDoesntExpireByAnAnswerDatedLaterThanNow() async throws {
        let wallet = try XCTUnwrap(wallet)
        let clock = OSAllocatedUnfairLock(initialState: Date(paykitMs: startMs + dayMs))
        var received = try recurring(status: .open, payee: key(1).bytes)
        received.proposalExpiresAtMs = startMs + 1000
        await wallet.set(recurring: [received])
        var sent = sentOrder(expiresAt: Date(paykitMs: startMs + 1000))
        sent.frequency = .monthly
        try orders.save([sent])
        await wallet.set(activity: [[payee(1, hash: sent.requestHash, status: .requested, recurring: true)]])
        let host = host(now: { clock.withLock { $0 } })
        let ahead = try await host.subscriptions()
        XCTAssertEqual(ahead.map { $0.isExpired(at: Date(paykitMs: startMs + dayMs)) }, [true, true])

        try await wallet.changesUntold(recurring: [recurring(status: .subscribed, payee: key(1).bytes, acceptedAt: startMs)])
        await wallet.set(activity: [[payee(1, hash: sent.requestHash, status: .accepted, recurring: true)]])
        for (time, state) in [(startMs, .proposed), (startMs + 2000, .activeRecurring)] as [(UInt64, PaykitSubscriptionState)] {
            clock.withLock { $0 = Date(paykitMs: time) }
            let shown = try await host.subscriptions()
            XCTAssertEqual(shown.map(\.lifecycleState), [state, .proposed])
            XCTAssertEqual(shown.map { $0.isExpired(at: Date(paykitMs: time)) }, [false, false])
        }
    }

    /// The clock was ahead at a read and was put right since, so its deadline hasn't passed by what that read gave.
    func testAProposalReadWithTheClockAheadDoesntStayExpired() async throws {
        let wallet = try XCTUnwrap(wallet)
        var received = try recurring(status: .open, payee: key(1).bytes)
        received.proposalExpiresAtMs = startMs + 60000
        for wasAhead in [true, false] {
            let clock = OSAllocatedUnfairLock(initialState: Date(paykitMs: startMs))
            let host = host(now: { clock.withLock { $0 } })
            func isExpired(at time: UInt64, listed: Bool) async throws -> [Bool] {
                clock.withLock { $0 = Date(paykitMs: time) }
                await wallet.set(requestsLeftOut: listed ? 0 : 1)
                await wallet.set(recurring: listed ? [received] : [])
                PaykitWalletReads.shared.expire()
                return try await host.shownSubscriptions().entries.map { $0.isExpired(at: Date(paykitMs: time)) }
            }
            let first = try await isExpired(at: wasAhead ? startMs + dayMs : startMs + 120_000, listed: true)
            XCTAssertEqual(first, [true])

            let second = try await isExpired(at: wasAhead ? startMs : startMs + 150_000, listed: false)
            XCTAssertEqual(second, [!wasAhead], "Ahead: \(wasAhead)")
            let third = try await isExpired(at: startMs + 180_000, listed: false)
            XCTAssertEqual(third, [!wasAhead], "Ahead: \(wasAhead)")
        }
    }

    func testAProposalDoesntExpireByAClockPutRightWhileItIsRead() async throws {
        let wallet = try XCTUnwrap(wallet)
        let deadline = Date(paykitMs: startMs + 60000)
        var received = try recurring(status: .open, payee: key(1).bytes)
        received.proposalExpiresAtMs = deadline.paykitMs
        var sent = sentOrder(expiresAt: deadline)
        sent.frequency = .monthly
        try orders.save([sent])
        await wallet.set(activity: [[payee(1, hash: sent.requestHash, status: .requested, recurring: true)]])
        for isReceivedRead in [true, false] {
            let clock = OSAllocatedUnfairLock(initialState: Date(paykitMs: startMs + dayMs))
            let host = host(now: { clock.withLock { $0 } })
            let putRight: @Sendable () -> Void = { [startMs] in clock.withLock { $0 = Date(paykitMs: startMs) } }
            await wallet.set(recurring: [received])
            let reads = await wallet.recurringReads
            if isReceivedRead {
                await wallet.holdRecurring()
            } else {
                await wallet.set(beforeActivity: putRight)
            }
            let list = Task { try await host.shownSubscriptions().entries }
            if isReceivedRead {
                while await wallet.recurringReads == reads {
                    await Task.yield()
                }
                putRight()
                await wallet.releaseRecurring()
            }

            let shown = try await list.value
            XCTAssertEqual(shown.map { $0.isExpired(at: deadline) }, [false, false], "While the received ones are read: \(isReceivedRead)")
        }
    }

    /// As once the same identity was restored: the wallet that knew it is gone.
    func testAProposalThatExpiredInOneWalletCanBeOpenInTheNext() async throws {
        let first = try XCTUnwrap(wallet)
        let next = FakeWallet(plans: plans, orders: orders)
        let open = OSAllocatedUnfairLock(initialState: first)
        var received = try recurring(status: .expired, payee: key(1).bytes)
        received.proposalExpiresAtMs = startMs
        for wallet in [first, next] {
            await wallet.set(recurring: [received])
        }
        await next.set(isComplete: false)
        let host = host(openWallet: { open.withLock { $0 } }, now: { [startMs] in Date(paykitMs: startMs + 1000) })
        let date = Date(paykitMs: startMs + 1000)
        var shown = try await host.shownSubscriptions().entries
        XCTAssertEqual(shown.map { $0.isExpired(at: date) }, [true])

        open.withLock { $0 = next }
        shown = try await host.shownSubscriptions().entries
        XCTAssertEqual(shown.map { $0.isExpired(at: date) }, [false], "It has still to list all")
    }

    /// Its record may say that it was paid.
    func testARequestWhoseRecordCantBeReadAsItExpiresStaysUntilItIs() async throws {
        let wallet = try XCTUnwrap(wallet)
        var request = try oneTime(payee: key(1).bytes)
        request.proposalExpiresAtMs = startMs + 60000
        var subscription = try recurring(status: .subscribed, payee: key(2).bytes)
        subscription.periodDeadlineS = 60
        await wallet.set(requests: [request])
        await wallet.set(recurring: [subscription])
        let host = host(now: { [startMs] in Date(paykitMs: startMs + 1000) })
        func shownLater() async throws -> [PaykitIncomingRequest.Status] {
            try await host.incomingRequests().map { $0.shown(beingPaid: [], at: Date(paykitMs: startMs + dayMs)).status }
        }
        let listed = try await shownLater()
        XCTAssertEqual(listed, [.expired, .expired])

        await wallet.set(requestsLeftOut: 1)
        await wallet.set(requests: [])
        await wallet.set(recurring: [])
        let lacked = try await shownLater()
        XCTAssertEqual(lacked, [.payable, .payable])

        request.status = .expired
        await wallet.set(requests: [request])
        await wallet.set(recurring: [subscription])
        let read = try await shownLater()
        XCTAssertEqual(read, [.expired, .expired])
    }

    /// Nothing that is over comes back while the wallet can't read its record.
    func testWhatHadExpiredWhenItsRecordWasLastReadStaysSo() async throws {
        let wallet = try XCTUnwrap(wallet)
        var request = try oneTime(payee: key(1).bytes)
        request.proposalExpiresAtMs = startMs + dayMs
        var subscription = try recurring(status: .subscribed, payee: key(2).bytes)
        subscription.periodDeadlineS = 60
        await wallet.set(requests: [request])
        await wallet.set(recurring: [subscription])
        let clock = OSAllocatedUnfairLock(initialState: Date(paykitMs: startMs + dayMs + 60000))
        let host = host(now: { clock.withLock { $0 } })
        _ = try await host.incomingRequests()

        await wallet.set(requestsLeftOut: 1)
        await wallet.set(requests: [])
        await wallet.set(recurring: [])
        for day in 1 ... 3 as ClosedRange<UInt64> {
            let date = Date(paykitMs: startMs + day * dayMs + 60000)
            clock.withLock { $0 = date }
            let shown = try await host.incomingRequests().map { $0.shown(beingPaid: [], at: date).status }
            XCTAssertEqual(shown, [.expired, .expired] + Array(repeating: .payable, count: Int(day) - 1) + [.expired], "Day \(day)")
        }
    }

    /// By then the deadline has passed, and nothing was read since it did.
    func testWhatWasReadWithTheClockAheadIsOpenWhileItsRecordCantBeRead() async throws {
        let wallet = try XCTUnwrap(wallet)
        var request = try oneTime(payee: key(1).bytes)
        request.proposalExpiresAtMs = startMs + 60000
        var subscription = try recurring(status: .subscribed, payee: key(2).bytes)
        subscription.periodDeadlineS = 60
        let (ahead, now) = (startMs + 7_200_000, startMs + 150_000)
        let cases: [(name: String, first: UInt64, next: UInt64, expected: PaykitIncomingRequest.Status)] = [
            ("put right before the next read", ahead, now, .payable),
            ("put right during the next read", ahead, ahead, .payable),
            ("never ahead", startMs + 120_000, now, .expired),
        ]
        for (name, first, next, expected) in cases {
            let clock = OSAllocatedUnfairLock(initialState: Date(paykitMs: first))
            let host = host(now: { clock.withLock { $0 } })
            await wallet.set(duringRequests: {})
            await wallet.set(requestsLeftOut: 0)
            await wallet.set(requests: [request])
            await wallet.set(recurring: [subscription])
            let listed = try await host.incomingRequests()
            XCTAssertEqual(listed.map(\.status), [.expired, .expired], name)

            await wallet.set(requestsLeftOut: 1)
            await wallet.set(requests: [])
            await wallet.set(recurring: [])
            clock.withLock { $0 = Date(paykitMs: next) }
            let reads = await wallet.recurringReads
            await wallet.holdRecurring()
            await wallet.set(duringRequests: { [weak wallet] in
                while await wallet?.recurringReads == reads {
                    await Task.yield()
                }
                clock.withLock { $0 = Date(paykitMs: now) }
                await wallet?.releaseRecurring()
            })
            let lacked = try await host.incomingRequests()
            XCTAssertEqual(lacked.map(\.status), [expected, expected], name)
        }
    }

    /// Paykit isn't asked again for a list that nothing changed, so that says nothing of what came since.
    func testWhatExpiredSinceItsRecordWasReadIsOpenWhileThatCantBe() async throws {
        let wallet = try XCTUnwrap(wallet)
        let clock = OSAllocatedUnfairLock(initialState: Date(paykitMs: startMs + 1000))
        var request = try oneTime(payee: key(1).bytes)
        request.proposalExpiresAtMs = startMs + 60000
        var subscription = try recurring(status: .subscribed, payee: key(2).bytes)
        subscription.periodDeadlineS = 60
        await wallet.set(requests: [request])
        await wallet.set(recurring: [subscription])
        let host = host(now: { clock.withLock { $0 } })
        func shown() async throws -> [PaymentRequestEntry] {
            let date = clock.withLock { $0 }
            return try await host.incomingRequests().map { .incoming($0.shown(beingPaid: [], at: date), needsCheck: false) }
        }
        let first = try await shown()
        XCTAssertEqual(first.map(\.canPay), [true, true])

        clock.withLock { $0 = Date(paykitMs: startMs + 120_000) }
        let kept = try await shown()
        XCTAssertEqual(kept.map { $0.actionable == nil }, [true, true])
        let reads = await (wallet.requestReads, wallet.recurringReads)
        XCTAssertTrue(reads == (1, 1), "The list is the one from before the deadline")

        await wallet.set(requestsLeftOut: 1)
        await wallet.set(requests: [])
        await wallet.set(recurring: [])
        let lacked = try await shown()
        XCTAssertEqual(lacked.map { $0.actionable == nil }, [false, false], "Their records may say that they were paid")
        XCTAssertEqual(lacked.map(\.canPay), [false, false])

        await wallet.set(requestsLeftOut: 0)
        await wallet.set(requests: [request])
        await wallet.set(recurring: [subscription])
        let read = try await shown()
        XCTAssertEqual(read.map { $0.actionable == nil }, [true, true])
    }

    func testNothingARestoreHoldsForABlockedContactIsListed() async throws {
        let wallet = try XCTUnwrap(wallet)
        let contact = try key(1)
        // Paykit keeps the status of what a restore holds, whoever the payee is.
        await wallet.set(requests: [oneTime(payee: contact.bytes, status: .held)])
        await wallet.set(recurring: [recurring(status: .held, payee: contact.bytes, acceptedAt: startMs)])
        let host = host(now: { [startMs] in Date(paykitMs: startMs + 1000) })
        let held = try await host.incomingRequests()
        XCTAssertEqual(held.map(\.status), [.held, .held])

        await wallet.set(blocked: [contact.bytes])

        let requests = try await host.incomingRequests()
        XCTAssertTrue(requests.isEmpty)
    }

    /// Its payment may still confirm, so it stays visible, but nothing more goes to a blocked contact.
    func testAPaymentInDoubtStaysListedButIsNoLongerAskedForOnceItsPayeeIsBlocked() async throws {
        let wallet = try XCTUnwrap(wallet)
        let contact = try key(1)
        await wallet.set(requests: [oneTime(payee: contact.bytes, status: .mayBePaid)])
        // A subscription a restore holds keeps its status, and so asks for its periods.
        await wallet.set(recurring: [recurring(status: .held, payee: contact.bytes, acceptedAt: startMs, unpaidPeriods: [day(0)])])
        let host = host(now: { [startMs] in Date(paykitMs: startMs + 1000) })

        for (blocked, isAskedFor) in [([], true), ([contact.bytes], false), ([], true)] {
            await wallet.set(blocked: Set(blocked))
            let requests = try await host.incomingRequests()
            XCTAssertEqual(requests.map { $0.period != nil }, [true, false])
            XCTAssertEqual(requests.map(\.status), [.mayBePaid, .mayBePaid])
            XCTAssertEqual(requests.map(\.isAskedFor), [isAskedFor, isAskedFor], "Blocked: \(!isAskedFor)")
        }
    }

    func testNoSubscriptionWithABlockedContactIsListed() async throws {
        let wallet = try XCTUnwrap(wallet)
        let contact = try key(1)
        await wallet.set(blocked: [contact.bytes])
        // Paykit marks only a running one as blocked: a canceled one, and one a restore holds, keep their own status.
        for status: RecurringRequestStatus in [.blocked, .cancelled, .held] {
            await wallet.set(recurring: [recurring(status: status, payee: contact.bytes, acceptedAt: startMs, paidPeriods: [day(0)])])

            let subscriptions = try await host().subscriptions()
            let listed = try await host().listedRequests()

            XCTAssertTrue(subscriptions.isEmpty, "\(status)")
            XCTAssertEqual(listed?.map(\.payee), [contact.bytes], "Still the wallet's, so its payments don't open again as new")
        }
    }

    func testSavingABlockedContactShowsItsRequestsAgain() async throws {
        let wallet = try XCTUnwrap(wallet)
        let contact = try key(1)
        try orders.save([sentOrder(to: contact.publicKey)])
        await wallet.set(requests: [oneTime(payee: contact.bytes, status: .cancelled)])
        await wallet.set(blocked: [contact.bytes])
        let host = host()
        await host.afterReceive(wallet)
        var incoming = try await host.incomingRequests()
        var sent = try await host.sentRequests()
        XCTAssertTrue(incoming.isEmpty && sent.isEmpty)

        let told = expectation(forNotification: PaykitWalletRequests.changedNotification, object: nil)
        let contacts = PaykitWalletContacts(wallet: { wallet })
        try await contacts.saveContact(publicKey: contact.publicKey)
        await fulfillment(of: [told], timeout: 1)

        incoming = try await host.incomingRequests()
        sent = try await host.sentRequests()
        XCTAssertEqual(incoming.count, 1)
        XCTAssertEqual(sent.count, 1)
    }

    func testPaymentsOf32AreThisIdentitysAndABlockedContactsAreHidden() async throws {
        let wallet = try XCTUnwrap(wallet)
        let (contact, blocked, identity, other) = try (key(1), key(2), key(3), key(4))
        func payment(_ id: String, _ contact: String) -> LegacyPaykitPayment {
            LegacyPaykitPayment(id: id, contact: contact, amount: Amount(asset: "usd", value: "1"), at: 1, kind: .paid)
        }
        try walletBackup.update {
            $0.addLegacyPayments([payment("shown", contact.publicKey), payment("blocked", blocked.publicKey)], of: identity.bytes)
            $0.addLegacyPayments([payment("other", contact.publicKey)], of: other.bytes)
        }
        let host = host(openIdentity: identity.publicKey)
        await wallet.set(blocked: [blocked.bytes])

        var shown = try await host.legacyPayments()
        XCTAssertEqual(shown?.map(\.id), ["shown"])

        await wallet.set(blocked: [])
        shown = try await host.legacyPayments()
        XCTAssertEqual(shown.map { Set($0.map(\.id)) }, ["shown", "blocked"], "Unblocked, they show again")

        for host in [self.host(walletAvailable: false, openIdentity: identity.publicKey), self.host(openIdentity: nil)] {
            do {
                shown = try await host.legacyPayments()
                XCTFail("Without an open wallet they can't be read")
            } catch PaykitRequestsError.walletUnavailable {}
        }

        savedBackup.withLock { $0 = Data("damaged".utf8) }
        shown = try await host.legacyPayments()
        XCTAssertEqual(shown, [], "Damaged, they are never read")
    }

    func testANewAppListsNothingThatIsOverUntilItKnowsWhomTheUserBlocked() async throws {
        let wallet = try XCTUnwrap(wallet)
        let (contact, other, identity) = try (key(1), key(2), key(3))
        try orders.save([sentOrder(to: contact.publicKey)])
        await wallet.set(requests: [oneTime(payee: contact.bytes, status: .paid), oneTime(payee: other.bytes)])
        try walletBackup.update {
            $0.addLegacyPayments(
                [LegacyPaykitPayment(id: "old", contact: contact.publicKey, amount: Amount(asset: "usd", value: "1"), at: 1, kind: .paid)],
                of: identity.bytes
            )
        }
        let awaitsFirstRead = OSAllocatedUnfairLock(initialState: true)
        let host = host(openIdentity: identity.publicKey, awaitsFirstRead: { awaitsFirstRead.withLock { $0 } })

        var (incoming, sent, legacy) = try await (host.incomingRequests(), host.sentRequests(), host.legacyPayments())
        XCTAssertEqual(incoming.map(\.status), [.payable], "What can be paid shows at once")
        XCTAssertTrue(sent.isEmpty)
        XCTAssertNil(legacy, "There are some")
        var isHidden = await host.hidesWhatWasDone()
        XCTAssertTrue(isHidden)

        awaitsFirstRead.withLock { $0 = false }
        isHidden = await host.hidesWhatWasDone()
        XCTAssertFalse(isHidden)
        (incoming, sent, legacy) = try await (host.incomingRequests(), host.sentRequests(), host.legacyPayments())
        XCTAssertEqual([incoming.count, sent.count, legacy?.count], [2, 1, 1])
    }

    func testABlockMadeInAnotherAppHidesTheContactAfterTheNextReceive() async throws {
        let wallet = try XCTUnwrap(wallet)
        let contact = try key(1)
        await wallet.set(requests: [oneTime(payee: contact.bytes, status: .paid)])
        let host = host()
        await host.afterReceive(wallet)
        var incoming = try await host.incomingRequests()
        XCTAssertEqual(incoming.count, 1)

        await wallet.set(blocked: [contact.bytes])
        await host.afterReceive(wallet)

        incoming = try await host.incomingRequests()
        XCTAssertTrue(incoming.isEmpty)
    }

    func testTheDenyListBelongsToTheWalletItWasReadFrom() async throws {
        let first = try XCTUnwrap(wallet)
        let second = try FakeWallet(plans: XCTUnwrap(plans), orders: XCTUnwrap(orders))
        let blocked = try key(1)
        try orders.save([sentOrder(to: blocked.publicKey)])
        await first.set(requests: [oneTime(payee: blocked.bytes, status: .cancelled)])
        await first.set(blocked: [blocked.bytes])
        await second.set(requests: [oneTime(payee: blocked.bytes, status: .cancelled)])
        let open = OSAllocatedUnfairLock(initialState: first)
        let host = PaykitWalletRequests(
            wallet: { open.withLock { $0 } },
            orders: orders,
            journal: PaykitMethodJournal(store: journalStore),
            ledger: ledger,
            plans: plans
        )
        await host.afterReceive(first)
        var incoming = try await host.incomingRequests()
        XCTAssertTrue(incoming.isEmpty)

        // Another identity's wallet opens.
        open.withLock { $0 = second }
        incoming = try await host.incomingRequests()
        let sent = try await host.sentRequests()

        XCTAssertEqual(incoming.count, 1)
        XCTAssertEqual(sent.count, 1)
    }

    private func sentOrder(to payer: String) -> PaykitSentRequest {
        PaykitSentRequest(
            id: UUID(), payer: payer, sats: 1000, note: "", createdAt: Date(), expiresAt: nil, invoice: nil, address: nil, status: .requested
        )
    }

    func testAPaidRequestShowsTheSpendingBalanceThatPaidIt() async throws {
        let option = try await paymentOption(ofAPaidRequestPaidTo: PaykitBitcoin.lightningBolt11)
        XCTAssertEqual(option, .spending)
    }

    func testAPaidRequestShowsTheSavingsBalanceThatPaidIt() async throws {
        let option = try await paymentOption(ofAPaidRequestPaidTo: XCTUnwrap(PaykitBitcoin.onchainIdentifiers().first))
        XCTAssertEqual(option, .savings)
    }

    func testAnOnchainPaymentFromSpendingShowsTheSpendingBalanceAlsoAfterARestart() async throws {
        let endpoint = try XCTUnwrap(PaykitBitcoin.onchainIdentifiers().first)
        for (viaSpending, expected) in [(true, PaykitPaymentOption.spending), (false, .savings)] {
            // The host knows the attempt from the journal alone, as after a restart.
            journalStore = PaykitMemoryJournalStore([PaykitMethodAttempt(
                attemptId: "paid", endpoint: endpoint, payload: "address", amountValue: "0.000015", rail: .onchain, createdAtMs: 1,
                state: .paid, viaSpending: viaSpending
            )])
            let option = try await paymentOption(ofAPaidRequestPaidTo: endpoint)
            XCTAssertEqual(option, expected)
        }
    }

    func testAnUnreadableJournalLeavesTheBalanceTheEndpointNames() async throws {
        journalStore = PaykitMemoryJournalStore()
        journalStore.makeLoads(.fail, after: 0)
        let option = try await paymentOption(ofAPaidRequestPaidTo: PaykitBitcoin.lightningBolt11)
        XCTAssertEqual(option, .spending)
    }

    func testAPaymentListThatCannotBeReadOnlyLeavesTheBalanceUnnamed() async throws {
        let contact = try key(1)
        await wallet.set(requests: [oneTime(payee: contact.bytes, status: .paid)])
        await wallet.set(paymentsError: .Closed)

        let requests = try await host().incomingRequests()

        XCTAssertEqual(requests.map(\.status), [.paid])
        try XCTAssertNil(PaymentRequestEntry.incoming(XCTUnwrap(requests.first), needsCheck: false).paymentOption)
    }

    func testThePaymentsAreReadOnlyWhileAListedRequestIsPaid() async throws {
        let contact = try key(1)
        await wallet.set(requests: [oneTime(payee: contact.bytes), oneTime(payee: contact.bytes, status: .cancelled)])

        _ = try await host().incomingRequests()

        let reads = await wallet.paymentsReads
        XCTAssertEqual(reads, 0)
    }

    func testTheOneTimeRequestsAreHandedOverWhileTheSubscriptionsAreStillRead() async throws {
        let wallet = try XCTUnwrap(wallet)
        let paid = try oneTime(payee: key(1).bytes, status: .paid)
        await wallet.set(requests: [paid])
        await wallet.set(payments: [paymentEntry("paid", of: paid.id)], outcomes: [])
        let host = host()
        let before = try await host.incomingRequests()
        let endpoint = try XCTUnwrap(before.first?.paidEndpoint)
        await wallet.holdRecurring()
        let handedOver = expectation(description: "handed over")

        let load = Task {
            try await host.shownRequests { part, oneTime in
                XCTAssertEqual(part, .oneTime)
                XCTAssertEqual(oneTime.entries.map(\.status), [.paid])
                XCTAssertEqual(oneTime.entries.map(\.paidEndpoint), [endpoint], "By the payments last read, so its icon stays")
                handedOver.fulfill()
            }
        }

        await fulfillment(of: [handedOver], timeout: 5)
        await wallet.releaseRecurring()
        let whole = try await load.value.listed()
        XCTAssertEqual(whole.map(\.paidEndpoint), [endpoint])
    }

    /// What a paid request shows after a payment of it to `endpoint`, listed after one of another payee's request.
    private func paymentOption(ofAPaidRequestPaidTo endpoint: String) async throws -> PaykitPaymentOption? {
        let contact = try key(1)
        let paid = oneTime(payee: contact.bytes, status: .paid)
        let other = RequestId(payee: Data([9]), requestHash: paid.id.requestHash)
        let otherEndpoint = PaykitBitcoin.isLightning(endpoint) ? PaykitBitcoin.onchainIdentifiers()[0] : PaykitBitcoin.lightningBolt11
        await wallet.set(requests: [paid])
        await wallet.set(
            payments: [paymentEntry("paid", of: paid.id, endpoint: endpoint), paymentEntry("other", of: other, endpoint: otherEndpoint)],
            outcomes: []
        )
        let requests = try await host().incomingRequests()
        return try PaymentRequestEntry.incoming(XCTUnwrap(requests.first), needsCheck: false).paymentOption
    }

    func testRequestStatusMapsWhatTheUserCanDo() {
        let receipt = Receipt(
            record: Data([1]), payee: Data([7]), requestHash: nil, period: nil, attemptId: "a1", messageId: "m1", acceptedAtMs: nil,
            paymentReference: nil, metadataJson: nil
        )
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
            (.divergent, .unavailable),
            (.blocked, .blocked),
            (.other, .unavailable),
        ]
        for (status, expected) in cases {
            XCTAssertEqual(PaykitIncomingRequest(oneTime(payee: Data([7]), status: status), payee: "a").status, expected, "\(expected)")
            let receipted = PaykitIncomingRequest(oneTime(payee: Data([7]), status: status, receipt: receipt), payee: "a")
            XCTAssertEqual(receipted.status, .paid, "a receipt means paid")
        }
    }

    func testOnlyAnOpenOrHeldRequestCanBePaid() throws {
        let contact = try key(1)
        let payable: [OneTimeRequestStatus] = [.open, .held]
        let notPayable: [OneTimeRequestStatus] = [
            .mayBePaid, .divergent, .blocked, .beingPaidHere, .beingHandledByOtherWallet, .paid, .rejected, .cancelled, .expired, .other,
        ]
        for status in payable {
            let request = PaykitIncomingRequest(oneTime(payee: contact.bytes, status: status), payee: contact.publicKey)
            XCTAssertTrue(request.isPayable, "\(status)")
            XCTAssertTrue(request.isDeclinable, "\(status)")
        }
        for status in notPayable {
            let request = PaykitIncomingRequest(oneTime(payee: contact.bytes, status: status), payee: contact.publicKey)
            XCTAssertFalse(request.isPayable, "\(status)")
            XCTAssertEqual(request.isDeclinable, status == .blocked, "\(status)")
        }
        let receipt = Receipt(
            record: Data([1]), payee: contact.bytes, requestHash: nil, period: nil, attemptId: "a1", messageId: "m1", acceptedAtMs: nil,
            paymentReference: nil, metadataJson: nil
        )
        let receipted = PaykitIncomingRequest(oneTime(payee: contact.bytes, receipt: receipt), payee: contact.publicKey)
        XCTAssertEqual(receipted.status, .paid)
        XCTAssertFalse(receipted.isPayable)
    }

    func testARequestThatCantBePaidSaysWhy() {
        XCTAssertEqual(PaymentRequestDisplay.statusKey(PaykitIncomingRequest.Status.mayBePaid), "wallet__payment_request_needs_check")
        XCTAssertEqual(PaymentRequestDisplay.statusKey(PaykitIncomingRequest.Status.blocked), "wallet__payment_request_status_unavailable")
        XCTAssertEqual(PaymentRequestDisplay.statusKey(PaykitIncomingRequest.Status.unavailable), "wallet__payment_request_status_unavailable")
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

        let host = host()
        let result = try await host.pay(requestId, plan: lightningPlan).result
        await host.outcomesHandled()

        XCTAssertEqual(result, .outcome(outcome))
        let calls = await wallet.payCalls
        let call = try XCTUnwrap(calls.first)
        XCTAssertEqual(call.id, requestId)
        var reviewed = lightningPlan
        reviewed.paysFor = requestId.requestHash.hex
        reviewed.payee = requestId.payee
        XCTAssertNotNil(call.stagedPlan?.request)
        reviewed.request = call.stagedPlan?.request
        XCTAssertEqual(call.stagedPlan, reviewed, "The plan is the request's review")
        XCTAssertNil(plans.current, "the plan is cleared once Paykit answers")
        let applied = await effects.applied
        XCTAssertEqual(applied, [FakeEffects.Applied(outcome: outcome, paymentAttemptId: "a1", attempt: attempt, isShown: true)])
        let acknowledged = await wallet.acknowledged
        XCTAssertEqual(acknowledged, [outcome])
        XCTAssertEqual(ledger.saved, ["a1": .paid])
    }

    func testAPaymentTakesWhatItsRequestSaysFromTheListLastRead() async throws {
        var request = try oneTime(payee: key(1).bytes)
        request.paymentDeadlineMs = expiresAtMs - 1000
        await wallet.set(requests: [request])
        for isListed in [true, false] {
            let host = host()
            if isListed {
                _ = try await host.incomingRequests()
            }
            let before = await (lists: wallet.requestReads, answers: wallet.requestAnswers)

            _ = try await host.pay(PaykitIncomingRequest(request, payee: key(1).publicKey), plan: lightningPlan)

            let after = await (lists: wallet.requestReads, answers: wallet.requestAnswers)
            XCTAssertEqual(after.answers - before.answers, isListed ? 0 : 1, "Each one can wait for a call the wallet still runs")
            XCTAssertEqual(after.lists, before.lists, "One request doesn't need the others")
            let staged = await wallet.payCalls.last?.stagedPlan
            XCTAssertEqual(staged?.reviewedReference, request.paymentReference)
            XCTAssertEqual(staged?.request?.expiresAt, Date(paykitMs: expiresAtMs - 1000))
            XCTAssertEqual(staged?.note, "Coffee")
        }
        let calls = await wallet.calls
        XCTAssertEqual(calls, ["receive", "pay", "receive", "pay"], "The feed is still read before each")
    }

    /// However Paykit reads it. What the app makes of a request comes after, by the same rules for both.
    func testARequestReadAloneIsTheOneTheWalletLists() async throws {
        let wallet = try XCTUnwrap(wallet)
        let statuses: [OneTimeRequestStatus] = [
            .open, .beingPaidHere, .beingHandledByOtherWallet, .mayBePaid, .paid, .rejected, .cancelled, .expired, .held, .unrecorded,
            .blocked, .divergent, .other,
        ]
        let other = try oneTime(payee: key(2).bytes)
        for status in statuses {
            for (expiresAtMs, isManualOnly) in [(1, true), (1, false), (nil, true), (nil, false)] as [(UInt64?, Bool)] {
                var request = try oneTime(payee: key(1).bytes, status: status)
                request.proposalExpiresAtMs = expiresAtMs
                request.manualOnly = isManualOnly
                await wallet.set(requests: [other, request])
                let listed = try await wallet.requests().listed().entries.last
                let lists = await wallet.requestReads

                let alone = try await wallet.requestNow(request.id)

                XCTAssertNotNil(alone)
                XCTAssertEqual(String(describing: alone), String(describing: listed))
                let after = await wallet.requestReads
                XCTAssertEqual(after, lists)
            }
        }
        await wallet.set(requests: [other])
        let gone = try await wallet.requestNow(oneTime(payee: key(1).bytes).id)
        XCTAssertNil(gone)
    }

    func testARequestReadAloneFailsAsTheListWhileRecordsCanBeMissing() async throws {
        let wallet = try XCTUnwrap(wallet)
        defer { PaykitWalletPause.shared.set(false) }
        let request = try oneTime(payee: key(1).bytes)
        await wallet.set(requests: [request])
        for (isComplete, isPaused) in [(false, false), (false, true), (true, true), (true, false)] {
            await wallet.set(isComplete: isComplete)
            PaykitWalletPause.shared.set(isPaused)
            let expected: PaykitRequestsError? = isComplete ? nil : isPaused ? .walletPaused : .recordsNotListed
            let reads: [(name: String, read: () async throws -> OneTimeRequest?)] = [
                ("listed", { try await wallet.requests().listed().entries.first }),
                ("alone", { try await wallet.requestNow(request.id) }),
            ]
            for (name, read) in reads {
                do {
                    let read = try await read()
                    XCTAssertEqual(read?.id, request.id, name)
                    XCTAssertNil(expected, "\(name), paused: \(isPaused)")
                } catch let error as PaykitRequestsError {
                    XCTAssertEqual(error, expected, "\(name), paused: \(isPaused)")
                }
            }
        }

        // While this phone waits for the keys to what its new certificate reads, the list isn't complete either.
        await wallet.set(requestError: WalletError.RetryLater(failure: PaykitFakeFailure(code: "scope_keys_awaited")))
        do {
            _ = try await wallet.requestNow(request.id)
            XCTFail("The records aren't listed")
        } catch PaykitRequestsError.recordsNotListed {}
        await wallet.set(requestError: SendFailed())
        do {
            _ = try await wallet.requestNow(request.id)
            XCTFail("The request couldn't be read")
        } catch is SendFailed {}
    }

    func testNothingIsPaidByHandWhileTheRecordOfTheRequestCanBeMissing() async throws {
        defer { PaykitWalletPause.shared.set(false) }
        let request = try PaykitIncomingRequest(oneTime(payee: key(1).bytes), payee: key(1).publicKey)
        await wallet.set(isComplete: false)
        for (isPaused, expected) in [(false, PaykitRequestsError.recordsNotListed), (true, .walletPaused)] {
            PaykitWalletPause.shared.set(isPaused)
            do {
                _ = try await host().pay(request, plan: lightningPlan)
                XCTFail("Expected \(expected)")
            } catch {
                XCTAssertEqual(error as? PaykitRequestsError, expected)
            }
        }
        let calls = await wallet.payCalls
        XCTAssertTrue(calls.isEmpty)
    }

    /// Paykit still tells of what the wallet held, and refuses to pay it.
    func testNothingIsPaidByHandInAPausedWalletThoughTheRequestReadsAsOpen() async throws {
        defer { PaykitWalletPause.shared.set(false) }
        let request = try oneTime(payee: key(1).bytes)
        await wallet.set(requests: [request])
        await wallet.set(isComplete: false, tellsOfOne: true)
        await wallet.set(payError: WalletError.Recovery(failure: PaykitFakeFailure(code: "paused")))
        PaykitWalletPause.shared.set(true)
        let host = host()

        let payment = try await host.pay(PaykitIncomingRequest(request, payee: key(1).publicKey), plan: lightningPlan)

        XCTAssertEqual(payment.result, .refused(code: "paused"))
        XCTAssertNil(payment.attempt)
        XCTAssertFalse(payment.result.mayHaveGoneOut)
    }

    func testAPaymentThatPaidDoesntWaitForTheWalletToRecordIt() async throws {
        try await payWhileItsRecordWaits(.paid(attemptId: "a1", proofMessageId: nil)) { host, isTold in
            try await waitUntil { isTold() }
            let requests = try await host.incomingRequests()
            XCTAssertEqual(requests.map(\.status), [.beingPaid], "Never offered again while its record is still to come")
        }
    }

    func testAPaymentThatMayHavePaidWaitsForItsRecord() async throws {
        try await payWhileItsRecordWaits(.uncertain(attemptId: "a1")) { _, isTold in
            try await Task.sleep(for: .milliseconds(50))
            XCTAssertFalse(isTold())
        }
    }

    /// Pays a request with `outcome` and runs `check` while the wallet doesn't answer what recording the outcome asks it.
    private func payWhileItsRecordWaits(
        _ outcome: PaymentOutcome, _ check: (_ host: PaykitWalletRequests, _ isTold: () -> Bool) async throws -> Void
    ) async throws {
        let wallet = try XCTUnwrap(wallet)
        let request = try oneTime(payee: key(1).bytes)
        await wallet.set(requests: [request])
        await wallet.set(payResult: PaymentResult(decision: .outcome(outcome: outcome), publicFailures: []))
        await wallet.set(payments: [paymentEntry("a1", of: request.id)], outcomes: [])
        await wallet.holdPayments()
        let host = host()
        let isTold = OSAllocatedUnfairLock(initialState: false)
        let payment = Task { [lightningPlan] in
            let result = try await host.pay(request.id, plan: lightningPlan).result
            isTold.withLock { $0 = true }
            return result
        }
        while await wallet.paymentsReads == 0 {
            await Task.yield()
        }

        try await check(host) { isTold.withLock { $0 } }

        let early = await effects.applied
        XCTAssertEqual(early, [])
        await wallet.releasePayments()
        let result = try await payment.value
        XCTAssertEqual(result, .outcome(outcome))
        await host.outcomesHandled()
        let applied = await effects.applied
        XCTAssertEqual(applied.map(\.outcome), [outcome])
        XCTAssertEqual(applied.map(\.isShown), [true])
        let acknowledged = await wallet.acknowledged
        XCTAssertEqual(acknowledged, [outcome])
    }

    /// Paykit keeps how a payment ended before the payment has its answer, so a read of the feed can bring it first.
    @MainActor
    func testTheFeedLeavesAPaymentOnItsScreenToThatScreen() async throws {
        let paid = PaymentOutcome.paid(attemptId: "a1", proofMessageId: nil)
        let earlier = PaymentOutcome.paid(attemptId: "a0", proofMessageId: nil)
        await wallet.set(payResult: PaymentResult(decision: .outcome(outcome: paid), publicFailures: []))
        await wallet.set(payments: [paymentEntry("a0"), paymentEntry("a1")], outcomes: [earlier, paid])
        let host = host()

        await wallet.holdPay()
        let payment = Task { try await host.pay(self.requestId, plan: self.lightningPlan) }
        while await !wallet.isPaying {
            await Task.yield()
        }
        try await host.handleOutcomes(fromFeed: [earlier, paid], wallet: wallet)
        await wallet.endPay()
        _ = try await payment.value
        await host.afterReceive(wallet)

        let applied = await effects.applied
        XCTAssertEqual(applied.map(\.outcome), [paid, earlier])
        XCTAssertEqual(applied.map(\.isShown), [true, false])
    }

    @MainActor
    func testTheFeedTellsHowAnotherPaymentEndedWhileOneWaitsOnItsScreen() async throws {
        let paid = PaymentOutcome.paid(attemptId: "a1", proofMessageId: nil)
        let other = PaymentOutcome.failed(attemptId: "a0", reason: "expired")
        await wallet.set(payResult: PaymentResult(decision: .outcome(outcome: paid), publicFailures: []))
        await wallet.set(payments: [paymentEntry("a0"), paymentEntry("a1")], outcomes: [other, paid])
        await wallet.set(begins: "a1")
        let host = host()

        await wallet.holdPay()
        let payment = Task { try await host.pay(self.requestId, plan: self.lightningPlan) }
        await eventually("Paykit pays") { await self.wallet.isPaying }
        try await host.handleOutcomes(fromFeed: [other, paid], wallet: wallet)
        let told = await effects.applied
        XCTAssertEqual(told.map(\.outcome), [other])
        await wallet.endPay()
        _ = try await payment.value
        await host.afterReceive(wallet)

        let applied = await effects.applied
        XCTAssertEqual(applied.map(\.outcome), [other, paid])
        XCTAssertEqual(applied.map(\.isShown), [false, true])
    }

    /// How many payments wait for their turn, which the plans keep to themselves. Read under their own lock.
    private func paymentsWaiting(in plans: PaykitPaymentPlans) -> Int? {
        let mirror = Mirror(reflecting: plans)
        return (mirror.descendant("lock") as? NSLock)?.withLock {
            (mirror.descendant("turns") as? [AnyHashable: [CheckedContinuation<Void, Never>]])?.values.reduce(0) { $0 + $1.count }
        }
    }

    @MainActor
    func testTheFeedTellsHowAnotherPaymentEndedWhileOneWaitsForItsTurn() async throws {
        let plans = try XCTUnwrap(plans)
        let contact = try key(1)
        let request = request(from: contact.bytes)
        await wallet.set(requests: [request])
        await wallet.set(payments: [paymentEntry("a0")], outcomes: [])
        let destinations = FakeDestinations([destination("btc-regtest-p2wpkh")], plans: plans)
        await destinations.set(begins: "a2")
        await destinations.set(answer: .success(
            PaymentResult(decision: .outcome(outcome: .pending(attemptId: "a2")), publicFailures: [])
        ))
        let (unanswered, answer) = AsyncStream<Void>.makeStream()
        await destinations.set(beforeFirstAnswer: { for await _ in unanswered {} })
        let host = host(destinations: destinations, canPayWithoutRequest: true)
        let plan = try await reviewedPlan(contact, host)
        let paying = Task { try await host.payContact(contact.publicKey, plan: plan) }
        await eventually("Paykit is asked for the first payment") { await destinations.paid.count == 1 }
        XCTAssertEqual(paymentsWaiting(in: plans), 0)
        let payingNext = Task { try await host.pay(request.id, plan: self.lightningPlan) }
        await eventually("the next payment waits for its turn") { self.paymentsWaiting(in: plans) == 1 }

        let other = PaymentOutcome.failed(attemptId: "a0", reason: "expired")
        try await host.handleOutcomes(fromFeed: [other], wallet: wallet)

        let (told, payCalls) = await (effects.applied, wallet.payCalls)
        XCTAssertEqual(told.map(\.outcome), [other])
        XCTAssertTrue(payCalls.isEmpty, "The next payment waits for the first one's answer")
        answer.finish()
        let ended = try await (paying.value.result, payingNext.value.result)
        XCTAssertEqual(ended.0, .outcome(.pending(attemptId: "a2")))
        XCTAssertEqual(ended.1, .outcome(.pending(attemptId: "a1")))
    }

    private let quickDispatchWait = PaykitDispatchWait(pause: { try await Task.sleep(for: .milliseconds(5)) })

    func testAPaymentThatIsNotAnsweredIsStoppedAndItsAnswerSaysHowItEnded() async throws {
        let ended = WalletError.RetryLater(failure: PaykitFakeFailure(code: "wait_ended"))
        await wallet.set(payResult: PaymentResult(decision: .error(error: ended), publicFailures: []))
        await wallet.holdPay()
        let host = host(dispatchWait: quickDispatchWait)

        let payment = Task { try await host.pay(self.requestId, plan: self.lightningPlan) }
        await eventually("the wait is stopped") { self.wallet.dispatchStops.count >= 1 }
        await wallet.endPay()

        let result = try await payment.value.result
        XCTAssertEqual(result, .refused(code: "wait_ended"))
        XCTAssertEqual(host.paymentsNeverMade, [PaykitIncomingRequest.ID(request: requestId)], "Paid again without a read")
        try await Task.sleep(for: .milliseconds(20))
        let stops = wallet.dispatchStops.count
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(wallet.dispatchStops.count, stops, "Answered")
    }

    func testAPaymentIsNotStoppedWhileItsOwnPayRuns() async throws {
        let journal = PaykitMethodJournal(store: journalStore)
        journal.payStarted("a1")
        await wallet.set(begins: "a1")
        await wallet.holdPay()
        let host = host(dispatchWait: quickDispatchWait, journal: journal)

        let payment = Task { try await host.pay(self.requestId, plan: self.lightningPlan) }
        await eventually("Paykit pays") { await self.wallet.isPaying }
        // A stop can have come before Paykit asked the method.
        try await Task.sleep(for: .milliseconds(20))
        let before = wallet.dispatchStops.count
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(wallet.dispatchStops.count, before)

        journal.payEnded("a1")
        await eventually("the wait is stopped once the pay returned") { self.wallet.dispatchStops.count > before }
        await wallet.endPay()
        _ = try await payment.value
    }

    /// The first one's screen is gone and the second one is not yet with Paykit, so only the second one's screen stops the wait.
    @MainActor
    func testAPaymentThatWaitsBehindAnotherContactsPaymentIsStopped() async throws {
        let plans = try XCTUnwrap(plans)
        let (contact, other) = try (key(1), key(2))
        let request = request(from: other.bytes)
        await wallet.set(requests: [request])
        let destinations = FakeDestinations([destination("btc-regtest-p2wpkh")], plans: plans)
        await destinations.set(answer: .success(
            PaymentResult(decision: .outcome(outcome: .pending(attemptId: "a2")), publicFailures: [])
        ))
        let (unanswered, answer) = AsyncStream<Void>.makeStream()
        await destinations.set(beforeFirstAnswer: { for await _ in unanswered {} })
        let host = host(dispatchWait: quickDispatchWait, destinations: destinations, canPayWithoutRequest: true)
        let plan = try await reviewedPlan(contact, host)
        let first = Task {
            try await PaykitDispatchWait.$isShown.withValue({ false }) { try await host.payContact(contact.publicKey, plan: plan) }
        }
        await eventually("Paykit is asked for the first payment") { await destinations.paid.count == 1 }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(wallet.dispatchStops.count, 0, "Its screen is gone")

        let second = Task { try await host.pay(request.id, plan: self.lightningPlan) }
        await eventually("the next payment waits for its turn") { self.paymentsWaiting(in: plans) == 1 }

        await eventually("the wait is stopped") { self.wallet.dispatchStops.count >= 1 }
        answer.finish()
        let ended = try await (first.value.result, second.value.result)
        XCTAssertEqual(ended.1, .outcome(.pending(attemptId: "a1")))
        let paidSecond = await wallet.payCalls.count
        XCTAssertEqual(paidSecond, 1, "It goes out")
    }

    /// The wallet records that one first, and tells where the contact can be paid after it.
    @MainActor
    func testTheRecordOfAnEarlierPaymentIsPutOffWhileTheUserWaitsForAnotherContact() async throws {
        let contact = try key(1)
        let journal = PaykitMethodJournal(store: journalStore)
        let destinations = try FakeDestinations([destination("btc-regtest-p2wpkh")], plans: XCTUnwrap(plans))
        let (unanswered, answer) = AsyncStream<Void>.makeStream()
        await destinations.set(beforeContact: { for await _ in unanswered {} })
        let host = host(
            dispatchWait: quickDispatchWait, destinations: destinations, canPayWithoutRequest: true, contacts: [contact.publicKey],
            journal: journal
        )
        let isShown = OSAllocatedUnfairLock(initialState: true)
        journal.payStarted("a9")

        let opening = Task {
            try await PaykitDispatchWait.$isShown.withValue({ isShown.withLock { $0 } }) {
                try await PaykitContactPayment.resolve(contact.publicKey, includesUsdt: false, host: host)
            }
        }
        await eventually("the contact is asked for") { await destinations.contactAsks == 1 }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(wallet.dispatchStops.count, 0, "The payment method still pays")
        journal.payEnded("a9")
        await eventually("the wait is stopped") { self.wallet.dispatchStops.count >= 1 }

        isShown.withLock { $0 = false }
        try await Task.sleep(for: .milliseconds(50))
        let stops = wallet.dispatchStops.count
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(wallet.dispatchStops.count, stops, "The user left")

        answer.finish()
        guard case .open = try await opening.value else { return XCTFail("The contact can be paid") }
    }

    @MainActor
    func testNothingIsStoppedOnceAContactsDetailsAreThere() async throws {
        let contact = try key(1)
        let destinations = try FakeDestinations([destination("btc-regtest-p2wpkh")], plans: XCTUnwrap(plans))
        let host = host(dispatchWait: quickDispatchWait, destinations: destinations, canPayWithoutRequest: true)

        let payment = try await PaykitContactPayment.resolve(contact.publicKey, includesUsdt: false, host: host)

        guard case .open = payment else { return XCTFail("The contact can be paid") }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(wallet.dispatchStops.count, 0)
    }

    func testTheFeedIsReadableOnceARecentOrNewReadWorked() async throws {
        let host = host(answerWait: .milliseconds(50))
        for error in [WalletError.OutcomeUnknown(failure: PaykitFakeFailure(code: "transport_no_answer")), URLError(.timedOut)] as [Error] {
            await wallet.set(catchUpError: error)
            let isReadable = try await host.isFeedReadable()
            XCTAssertFalse(isReadable, "\(error)")
        }
        await wallet.set(catchUpError: nil)
        for end in [PaykitFeedReadEnd.stopped, .accountGone] {
            await wallet.set(readEnds: [end])
            let isReadable = try await host.isFeedReadable()
            XCTAssertFalse(isReadable, "\(end)")
        }
        await wallet.set(readEnds: [.complete])
        let isAnswered = await holdReads()
        var isReadable = try await host.isFeedReadable()
        XCTAssertFalse(isReadable, "No sign of an answer")
        isAnswered.withLock { $0 = true }

        await eventually("the read ends") { await (try? host.isFeedReadable()) == true }
        await wallet.set(catchUpError: URLError(.timedOut))
        isReadable = try await host.isFeedReadable()
        XCTAssertTrue(isReadable, "It was read just now")
    }

    /// Handling an outcome asks the wallet, which can be busy with a read for long. Nothing that shows changes for an open one.
    @MainActor
    func testAPaymentStillOpenIsAnsweredBeforeItsOutcomeIsHandled() async throws {
        await wallet.holdPay()
        let host = host()
        var answer: PaykitPayment?
        let payment = Task { answer = try await host.pay(self.requestId, plan: self.lightningPlan) }
        await eventually("Paykit pays") { await self.wallet.isPaying }
        await wallet.holdPayments()
        await wallet.endPay()

        await eventually("the payment is answered") { answer != nil }
        XCTAssertEqual(answer?.result, .outcome(.pending(attemptId: "a1")))
        await wallet.releasePayments()
        try await payment.value
        await host.outcomesHandled()

        wallet = FakeWallet(plans: plans, orders: orders)
        try await assertAClosedReviewKeepsItsContact(
            answeredBy: .outcome(outcome: .pending(attemptId: "a1")),
            as: .outcome(.pending(attemptId: "a1"))
        )
    }

    /// The pauses of a dispatch wait, a second each in the app, which here end as the test says.
    private final class ManualPauses: Sendable {
        private let counts = OSAllocatedUnfairLock(initialState: (asked: 0, ended: 0))

        var dispatchWait: PaykitDispatchWait {
            PaykitDispatchWait(pause: { [counts] in
                let pause = counts.withLock { counts in
                    counts.asked += 1
                    return counts.asked
                }
                while counts.withLock({ $0.ended < pause }) {
                    try await Task.sleep(for: .milliseconds(1))
                }
            })
        }

        /// Ends `count` pauses, one after the other, each with the stop that follows it.
        func end(_ count: Int) async {
            for _ in 0 ..< count {
                await nextBegins()
                counts.withLock { $0.ended += 1 }
                await nextBegins()
            }
        }

        private func nextBegins() async {
            while counts.withLock({ $0.asked <= $0.ended }) {
                await Task.yield()
            }
        }
    }

    /// What comes before the hand-over, as the read of the feed, can take longer than the seconds Paykit is given: a read of 6 s,
    /// and a payment call of 2 s that answers `wait_ended` once it is stopped.
    func testAPaymentHandedOverLateIsNotStoppedAtOnce() async throws {
        let contact = try key(1)
        let waitEnded = WalletError.RetryLater(failure: PaykitFakeFailure(code: "wait_ended"))
        for isPeriod in [false, true] {
            wallet = FakeWallet(plans: plans, orders: orders)
            if isPeriod {
                await wallet.set(recurring: [recurring(status: .subscribed, payee: contact.bytes, startsAt: Date().paykitMs - dayMs / 2)])
            }
            let pauses = ManualPauses()
            let host = host(dispatchWait: pauses.dispatchWait)
            let period = isPeriod ? try await host.incomingRequests().first(where: \.isPayable) : nil
            XCTAssertEqual(period != nil, isPeriod)
            let (unread, read) = AsyncStream<Void>.makeStream()
            await wallet.set(duringCatchUp: { for await _ in unread {} })
            await wallet.set(beforePaying: { [wallet = wallet!] in
                let before = wallet.dispatchStops.count
                await pauses.end(2)
                if wallet.dispatchStops.count > before {
                    await wallet.set(payResult: PaymentResult(decision: .error(error: waitEnded), publicFailures: []))
                }
            })

            let payment = Task {
                if let period {
                    try await host.payPeriod(of: period, plan: self.lightningPlan)
                } else {
                    try await host.pay(self.requestId, plan: self.lightningPlan)
                }
            }
            await pauses.end(6)
            read.finish()
            let result = try await payment.value.result

            XCTAssertEqual(result, .outcome(.pending(attemptId: "a1")), isPeriod ? "Billing Period" : "Request")
        }
    }

    /// Until Paykit is told to pay, another call of the user that holds the wallet is stopped from the fifth second after the
    /// tap. Its own call then gets its five seconds.
    func testTheSecondsCountAnewOncePaykitIsToldToPay() async throws {
        let pauses = ManualPauses()
        let (unread, read) = AsyncStream<Void>.makeStream()
        await wallet.set(duringCatchUp: { for await _ in unread {} })
        await wallet.holdPay()
        let host = host(dispatchWait: pauses.dispatchWait)

        let payment = Task { try await host.pay(self.requestId, plan: self.lightningPlan) }
        await pauses.end(4)
        XCTAssertEqual(wallet.dispatchStops.count, 0)
        await pauses.end(4)
        XCTAssertEqual(wallet.dispatchStops.count, 4)

        read.finish()
        await eventually("Paykit pays") { await self.wallet.isPaying }
        // The first of these pauses began before the hand-over.
        await pauses.end(5)
        XCTAssertEqual(wallet.dispatchStops.count, 4)
        await pauses.end(2)
        XCTAssertEqual(wallet.dispatchStops.count, 6)

        await wallet.endPay()
        _ = try await payment.value
    }

    func testAnAutomaticPaymentIsNeverStopped() async throws {
        let request = try oneTime(payee: key(1).bytes)
        await wallet.set(requests: [request])
        await wallet.holdPay()
        let destinations = FakeDestinations([destination(PaykitBitcoin.lightningBolt11)], plans: plans)
        let host = host(dispatchWait: quickDispatchWait, destinations: destinations)

        let payment = Task { try await host.payAutomatically(request, allowance: Data([1]), sats: 1500, isDue: { true }) }
        await eventually("Paykit pays") { await self.wallet.isPaying }
        try await Task.sleep(for: .milliseconds(100))

        XCTAssertEqual(wallet.dispatchStops.count, 0)
        let automatic = await wallet.allowancePayCalls.count
        XCTAssertEqual(automatic, 1)
        await wallet.endPay()
        _ = try await payment.value
    }

    // Paykit can wait long for its server after the payment method made the payment.

    private var openAttempt: PaykitMethodAttempt {
        PaykitMethodAttempt(
            attemptId: "a1", endpoint: PaykitBitcoin.lightningBolt11, payload: "lnbcrt1", amountValue: "0.000015", rail: .lightning,
            createdAtMs: 1
        )
    }

    /// Whatever Paykit says of it after that: the user was told once that it went through.
    @MainActor
    func testAPaymentIsAnsweredOnceItWentThroughAndToldOnlyOnce() async throws {
        let contact = try key(1)
        let oneTime = oneTime(payee: contact.bytes)
        let recurring = recurring(status: .subscribed, payee: contact.bytes, startsAt: Date().paykitMs - dayMs / 2)
        let paid = PaymentOutcome.paid(attemptId: "a1", proofMessageId: nil)
        let unanswered = WalletError.OutcomeUnknown(failure: PaykitFakeFailure(code: "transport_no_answer"))
        let unsent = WalletError.NotSent(failure: PaykitFakeFailure(code: "transport"))
        let lateAnswers: [(isPeriod: Bool, decision: PaymentDecision)] = [
            (false, .outcome(outcome: paid)), (true, .outcome(outcome: paid)),
            (false, .outcome(outcome: .paidOutcomeUnwritten(attemptId: "a1"))), (false, .error(error: unanswered)),
            (false, .error(error: unsent)), (true, .error(error: unsent)),
        ]
        for (isPeriod, decision) in lateAnswers {
            (ledger, effects) = (PaykitMemoryLedger(), FakeEffects())
            let wallet = FakeWallet(plans: plans, orders: orders)
            self.wallet = wallet
            await wallet.set(requests: isPeriod ? [] : [oneTime])
            await wallet.set(recurring: isPeriod ? [recurring] : [])
            let journal = PaykitMethodJournal(store: PaykitMemoryJournalStore([openAttempt]))
            let host = host(journal: journal)
            let requests = try await host.incomingRequests()
            let request = try XCTUnwrap(requests.first)
            XCTAssertEqual(request.period != nil, isPeriod)
            await wallet.set(payments: [paymentEntry("a1", of: request.requestId, period: request.period)], outcomes: [paid])
            await wallet.set(begins: "a1")
            await wallet.holdPay()
            var answer: PaykitPayment?
            let payment = Task { answer = try await host.pay(request, plan: self.lightningPlan) }
            await eventually("Paykit pays") { await wallet.isPaying }
            XCTAssertNil(answer, "One still open isn't answered by the payment method")

            try journal.update("a1") { $0.state = .paid }

            await eventually("the payment is answered, \(decision)") { answer != nil }
            XCTAssertEqual(answer?.result.attemptId, "a1", "\(decision)")
            XCTAssertEqual(answer.map { $0.result.mayHaveGoneOut && $0.attempt?.state == .paid }, true, "\(decision)")
            XCTAssertEqual(host.requestsBeingPaid, [request.id], "\(decision)")

            await wallet.set(payResult: PaymentResult(decision: decision, publicFailures: []))
            await wallet.endPay()
            try await payment.value
            await host.ordersSettled()
            await host.outcomesHandled()
            try await host.handleOutcomes(fromFeed: [paid], wallet: wallet)

            XCTAssertEqual(host.requestsBeingPaid, [request.id], "Never offered again: \(decision)")
            let applied = await effects.applied
            XCTAssertEqual(applied.last.map { PaykitOutcomeRank($0.outcome) }, .paid, "\(decision)")
            XCTAssertEqual(applied.filter { !$0.isShown }, [], "\(decision)")
        }
    }

    /// Nobody looks at it, so a notice tells it. Paykit still writes its records then, and the app can close before they are done.
    @MainActor
    func testAPaymentUnderAnAllowanceIsToldOnceAndAsSoonAsItWentThrough() async throws {
        let payee = try key(1)
        let request = oneTime(payee: payee.bytes)
        let paid = PaymentOutcome.paid(attemptId: "a1", proofMessageId: nil)
        let notice = PaykitAppOutcomeEffects.Notice.paidAutomatically(counterparty: payee.publicKey, sats: 1500)
        var attempt = openAttempt
        attempt.allowance = "01"
        let destinations = FakeDestinations([destination(PaykitBitcoin.lightningBolt11)], plans: plans)
        typealias Notices = [PaykitAppOutcomeEffects.Notice]
        typealias Change = (PaykitMemoryJournalStore) -> Void
        let cases: [(
            name: String, state: PaykitMethodAttempt.State, leaves: Bool, breaks: Change?, answer: PaymentOutcome, early: Notices, inAll: Notices
        )] = [
            ("paid", .paid, false, nil, paid, [notice], [notice]),
            ("not written as Paykit answers", .paid, false, { $0.breakSaves() }, paid, [notice], [notice]),
            ("not read as Paykit answers", .paid, false, { $0.breakStore() }, paid, [notice], [notice]),
            ("the app closes before Paykit's answer", .paid, false, nil, .pending(attemptId: "a1"), [notice], [notice]),
            ("still open as Paykit answers", .submitting, false, nil, .pending(attemptId: "a1"), [], [notice]),
            ("failed", .failed, false, nil, .failed(attemptId: "a1", reason: "no route"), [], []),
            ("signed out, not read as Paykit answers", .paid, true, { $0.breakStore() }, paid, [], [notice]),
        ]
        for (name, state, leaves, breaks, answer, early, inAll) in cases {
            ledger = PaykitMemoryLedger()
            let wallet = FakeWallet(plans: plans, orders: orders)
            self.wallet = wallet
            await wallet.set(requests: [request])
            await wallet.set(payments: [paymentEntry("a1", of: request.id, allowance: Data([1]))], outcomes: [])
            await wallet.set(payResult: PaymentResult(decision: .outcome(outcome: answer), publicFailures: []))
            await wallet.set(begins: "a1")
            await wallet.holdPay()
            let store = PaykitMemoryJournalStore([attempt])
            let journal = PaykitMethodJournal(store: store)
            let told = OSAllocatedUnfairLock(initialState: Notices())
            func effects(_ journal: PaykitMethodJournal) -> PaykitAppOutcomeEffects {
                PaykitAppOutcomeEffects(
                    checks: noChecks, linkContact: { _, _ in },
                    notify: { notice in
                        told.withLock { $0.append(notice) }
                        return true
                    },
                    isToldByApp: { _, _ in false }, noteToldPaid: { try journal.noteToldPaid($0) }
                )
            }
            let first = effects(journal)
            let host = host(destinations: destinations, effects: first, journal: journal)
            let payment = Task { try await host.payAutomatically(request, allowance: Data([1]), sats: 1500, isDue: { true }) }
            await eventually("Paykit pays, \(name)") { await wallet.isPaying }
            if leaves {
                ToastWindowManager.shared.removePaymentToasts()
            }

            try journal.update("a1") { $0.state = state }

            await first.toldPayments.settled()
            XCTAssertEqual(told.withLock { $0 }, early, name)
            XCTAssertEqual(store.saved.first?.isToldPaid == true, !early.isEmpty, name)
            breaks?(store)

            await wallet.endPay()
            let result = try await payment.value
            XCTAssertEqual(result, .outcome(answer), name)
            await host.outcomesHandled()
            if leaves {
                let untold = await wallet.acknowledged
                XCTAssertEqual(untold, [], "Paykit names it again once its identity is back")
                store.repairStore()
                try await host.handleOutcomes(fromFeed: [paid], wallet: wallet)
            }
            if case .pending = answer {
                // As after a restart, when Paykit has written the end of it.
                try journal.update("a1") { $0.state = .paid }
                ledger = PaykitMemoryLedger()
                let reopened = PaykitMethodJournal(store: store)
                try await self.host(effects: effects(reopened), journal: reopened).handleOutcomes(fromFeed: [paid], wallet: wallet)
            }

            XCTAssertEqual(told.withLock { $0 }, inAll, name)
            let acknowledged = await wallet.acknowledged
            XCTAssertEqual(acknowledged.last, state == .failed ? answer : paid, name)
        }
    }

    /// The pending screen follows it, so the app tells its end.
    @MainActor
    func testAPaymentThatPaykitAnsweredAsOpenIsStillToldOnceItWentThrough() async throws {
        let paid = PaymentOutcome.paid(attemptId: "a1", proofMessageId: nil)
        let open = PaymentOutcome.pending(attemptId: "a1")
        let request = try oneTime(payee: key(1).bytes)
        await wallet.set(requests: [request])
        await wallet.set(payments: [paymentEntry("a1", of: request.id)], outcomes: [paid])
        await wallet.set(begins: "a1")
        await wallet.set(payResult: PaymentResult(decision: .outcome(outcome: open), publicFailures: []))
        let journal = PaykitMethodJournal(store: PaykitMemoryJournalStore([openAttempt]))
        let host = host(journal: journal)

        let answer = try await host.pay(request.id, plan: lightningPlan)
        try journal.update("a1") { $0.state = .paid }
        try await host.handleOutcomes(fromFeed: [paid], wallet: wallet)

        XCTAssertEqual(answer.result, .outcome(open))
        let applied = await effects.applied
        XCTAssertEqual(applied.last?.outcome, paid)
        XCTAssertEqual(applied.last?.isShown, false)
    }

    func testEachCallThatCanLeaveAMessageTellsThatItFailed() async throws {
        let refused = WalletError.OutcomeUnknown(failure: PaykitFakeFailure(code: "outcome_unknown"))
        func tells(_ name: String, isRepeated: Bool = false, _ call: () async throws -> Void) async {
            failedCalls.withLock { $0 = [] }
            try? await call()
            XCTAssertEqual(failedCalls.withLock { $0 }, [isRepeated], name)
        }
        let payer = try key(2).publicKey
        let sent = sentOrder()
        await start(sent, .requested)
        await wallet.set(rejectError: refused)
        await wallet.set(cancelError: refused)
        await wallet.set(acceptError: refused)
        await wallet.set(cancelSentError: refused)
        var host = host()

        await tells("decline") { try await host.decline(requestId) }
        await tells("end") { try await host.endSubscription(requestId) }
        await tells("accept") { try await host.acceptSubscription(requestId, isHoldShown: false) }
        await tells("cancel") { try await host.cancelSentRequest(sent.id) }
        for code in ["outcome_unknown", "maybe_sent"] {
            await wallet.set(sendResult: .failure(WalletError.OutcomeUnknown(failure: PaykitFakeFailure(code: code))))
            await tells("send, \(code)") {
                _ = try await host.sendRequest(to: payer, sats: 1500, note: "", expiresAt: nil, endpoints: Self.ownEndpoints)
            }
        }

        let paid = PaykitReceivedPayment(rail: .lightning, paidAtMs: UInt64(paidAt.timeIntervalSince1970 * 1000))
        await start(sent, .requested)
        await wallet.set(cancelSentError: refused)
        host = self.host(received: PaykitReceivedPayments { _ in paid }, now: { [paidAt] in paidAt.addingTimeInterval(60 * 60) })
        await tells("cancel of one paid outside Paykit", isRepeated: true) { await host.followRead(of: wallet) }

        let period = PeriodView(
            record: Data([2]), billingPeriod: BillingPeriod(startsAt: 1, endsAt: 2), details: [], paid: true, credited: false, receipt: nil
        )
        var subscription = payee(3, hash: Data([3]), status: .accepted, recurring: true)
        subscription.periods = [period]
        for (name, record) in [
            ("proof", payee(1, hash: sent.requestHash, status: .proofReceived)),
            ("missed receipt", payee(1, hash: sent.requestHash, status: .receipted)),
            ("period", subscription),
        ] {
            await start(sent, .requested)
            await wallet.set(activity: [[record]])
            await wallet.set(receiptMsgIdOfRecord: { _ in throw refused })
            host = self.host()
            await tells(name, isRepeated: true) { await host.afterReceive(wallet) }
        }
    }

    /// Paykit finishes what it kept at its next read of the feed, so the user must not end the request a second time.
    func testARequestWhoseEndPaykitKeptCountsAsEnded() async throws {
        for isKept in [true, false] {
            let refused = WalletError.OutcomeUnknown(failure: PaykitFakeFailure(code: "outcome_unknown", keptBatch: isKept ? Data([1]) : nil))
            let sent = sentOrder()
            await start(sent, .requested)
            await wallet.set(rejectError: refused)
            await wallet.set(cancelError: refused)
            await wallet.set(cancelSentError: refused)
            let host = host()

            for (name, end) in [
                ("decline", { try await host.decline(self.requestId) }), ("end", { try await host.endSubscription(self.requestId) }),
                ("cancel", { try await host.cancelSentRequest(sent.id) }),
            ] as [(String, () async throws -> Void)] {
                do {
                    try await end()
                    XCTAssertTrue(isKept, name)
                } catch is WalletError {
                    XCTAssertFalse(isKept, name)
                }
            }

            XCTAssertEqual(orders.saved.map(\.status), [isKept ? .cancelled : .requested])
        }
    }

    func testARequestOrSubscriptionThatEndedBeforeCantBeEndedAnyMoreAndTheListsShowIt() async throws {
        let host = host()
        for (name, codes, end) in [
            (
                "decline", ["cancelled", "rejected", "already_paid", "deadline_passed", "not_found"],
                { try await host.decline(self.requestId) }
            ),
            ("end", ["cancelled", "rejected", "not_found"], { try await host.endSubscription(self.requestId) }),
        ] as [(String, [String], () async throws -> Void)] {
            for code in codes {
                let refused = WalletError.Permanent(failure: PaykitFakeFailure(code: code))
                await wallet.set(rejectError: refused)
                await wallet.set(cancelError: refused)
                let changed = expectation(forNotification: PaykitWalletRequests.changedNotification, object: nil)
                changed.assertForOverFulfill = false
                let reminders = scheduled.withLock { $0.count }

                do {
                    try await end()
                    XCTFail("\(name), \(code): nothing was ended")
                } catch {
                    XCTAssertEqual(error as? PaykitRequestsError, .requestUnavailable, "\(name), \(code)")
                }
                await fulfillment(of: [changed], timeout: 1)
                try await waitUntil { self.scheduled.withLock { $0.count } > reminders }
            }
        }
    }

    func testASentSubscriptionItsPayerCanceledBeforeCantBeCanceledAnyMoreAndReadsCanceled() async throws {
        for (code, expected, status) in [
            ("cancelled", .requestUnavailable, .cancelled),
            // The payer can still have one whose record isn't found here.
            ("not_found", nil, .requested),
        ] as [(String, PaykitRequestsError?, PaykitSentRequest.Status)] {
            let sent = sentOrder()
            await start(sent, .requested)
            await wallet.set(cancelSentError: .Permanent(failure: PaykitFakeFailure(code: code)))

            do {
                try await host().cancelSentRequest(sent.id)
                XCTFail("\(code): nothing was canceled")
            } catch {
                XCTAssertEqual(error as? PaykitRequestsError, expected, code)
            }

            XCTAssertEqual(orders.saved.map(\.status), [status], code)
        }
    }

    private func report(
        more: Bool = false, events: [WalletEvent] = [], unlisted: String? = nil, scopeKeysAwaited: Bool = false
    ) -> WalletReceiveReport {
        WalletReceiveReport(
            generation: 1, sequence: 1, stopped: false, more: more, heldCursor: nil, sendersAwaited: 0, events: events, applied: [],
            heldMessages: WalletHeldMessages(released: 0, withdrawn: 0, stillHeld: nil), resends: 0, resendRefused: nil,
            recordsUnlisted: unlisted, scopeKeysAwaited: scopeKeysAwaited, keyEpochsAwaited: [], accountGone: false,
            divergent: [], appRecordOwed: nil
        )
    }

    func testOnlyAReadToTheEndOfTheFeedIsToldWithWhenItBegan() async throws {
        let wallet = try XCTUnwrap(wallet)
        let ends = OSAllocatedUnfairLock(initialState: [ContinuousClock.Instant]())
        let host = host(wholeReadEnded: { start in ends.withLock { $0.append(start) } })
        let waiting = WalletEvent(id: nil, owners: [], data: .delivery(event: .keptBatchesWaiting(kept: 1, code: nil)))
        _ = await host.reading(wallet) { report(more: true) }
        _ = await host.reading(wallet) { report(events: [waiting]) }
        XCTAssertEqual(ends.withLock { $0.count }, 0)

        let before = ContinuousClock.now
        var during = before
        _ = await host.reading(wallet) {
            during = .now
            return report()
        }

        let started = try XCTUnwrap(ends.withLock { $0.first })
        XCTAssertTrue(before <= started && started <= during)
        _ = await host.reading(wallet) { report(scopeKeysAwaited: true) }
        XCTAssertEqual(ends.withLock { $0.count }, 2, "Keys can be awaited for days, and a button would stay locked until then")
        _ = await host.reading(wallet) { report(events: [waiting], scopeKeysAwaited: true) }
        XCTAssertEqual(ends.withLock { $0.count }, 2, "What this wallet did is still kept")
    }

    func testAWalletWasReadWholeOnceAReadSinceItOpenedGotToTheEndOfTheFeed() async throws {
        let wallet = try XCTUnwrap(wallet)
        let host = host()
        XCTAssertFalse(host.wasReadWhole(wallet))
        let waiting = WalletEvent(id: nil, owners: [], data: .delivery(event: .keptBatchesWaiting(kept: 1, code: nil)))
        _ = await host.reading(wallet) { report(more: true) }
        _ = await host.reading(wallet) { report(events: [waiting]) }
        _ = await host.reading(wallet) { report(unlisted: "busy") }
        XCTAssertFalse(host.wasReadWhole(wallet))

        _ = await host.reading(wallet) { report() }
        XCTAssertTrue(host.wasReadWhole(wallet))
        _ = await host.reading(wallet) { report(more: true) }
        XCTAssertTrue(host.wasReadWhole(wallet), "That the next one stops takes nothing back")

        let sent = ContinuousClock.now
        XCTAssertFalse(host.wasReadWhole(wallet, since: sent))
        _ = await host.reading(wallet) { report(more: true) }
        XCTAssertFalse(host.wasReadWhole(wallet, since: sent))
        _ = await host.reading(wallet) { report() }
        XCTAssertTrue(host.wasReadWhole(wallet, since: sent))

        let later = FakeWallet(plans: plans, orders: orders)
        XCTAssertFalse(host.wasReadWhole(later))
        _ = await host.reading(later) { report(scopeKeysAwaited: true) }
        XCTAssertTrue(host.wasReadWhole(later), "Keys can be awaited for days, and what this wallet did needs none of them")
    }

    /// A batch that Paykit drops may have gone out all the same. What it kept goes out before the feed is read.
    func testAReadTellsOfWhatPaykitHadKeptOnlyWhenItWasRefused() async throws {
        let wallet = try XCTUnwrap(wallet)
        let told = OSAllocatedUnfairLock(initialState: [String]())
        let host = host(keptWasRefused: { told.withLock { $0.append("refused") } }, wholeReadEnded: { _ in told.withLock { $0.append("whole") } })
        func event(_ delivery: DeliveryEvent) -> WalletEvent {
            WalletEvent(id: nil, owners: [], data: .delivery(event: delivery))
        }
        let refused = event(.batchRefused(batchId: Data([1]), code: "blocked"))

        _ = await host.reading(wallet) { report(events: [event(.keptBatchDropped(batchId: Data([1])))]) }
        XCTAssertEqual(told.withLock { $0 }, ["whole"])
        _ = await host.reading(wallet) { report(events: [refused]) }
        XCTAssertEqual(told.withLock { $0 }, ["whole", "refused", "whole"])
        _ = await host.reading(wallet) { report(more: true, events: [refused]) }
        XCTAssertEqual(told.withLock { $0 }, ["whole", "refused", "whole", "refused"])
    }

    /// Their records still call them open until then, as for all the time without a network.
    func testWhatPaykitKeptAsEndedStaysEndedUntilTheFeedIsReadToItsEnd() async throws {
        let wallet = try XCTUnwrap(wallet)
        let kept = WalletError.OutcomeUnknown(failure: PaykitFakeFailure(code: "outcome_unknown", keptBatch: Data([1])))
        await wallet.set(rejectError: kept)
        await wallet.set(cancelError: kept)
        var request = try oneTime(payee: key(5).bytes)
        request.manualOnly = false
        let running = try recurring(status: .subscribed, payee: key(3).bytes, startsAt: Date().paykitMs - dayMs / 2)
        let proposal = try recurring(status: .open, payee: key(4).bytes)
        await wallet.set(requests: [request])
        await wallet.set(recurring: [running, proposal])
        await wallet.set(allowances: [allowance(from: request.id.payee)])
        let app = app()
        func assertShown(_ requests: [PaykitIncomingRequest.Status], _ subscriptions: [PaykitSubscriptionState], _ name: String) async throws {
            let shown = try await app.host.incomingRequests()
            XCTAssertEqual(shown.map(\.status), requests, name)
            XCTAssertEqual(shown.filter(\.isBeingPaidAutomatically).count, 0, name)
            let listed = try await app.host.subscriptions()
            XCTAssertEqual(listed.map(\.lifecycleState), subscriptions, name)
        }
        try await assertShown([.payable, .payable], [.activeRecurring, .proposed], "before")

        // A read that began before says nothing about them.
        _ = try await app.host.reading(wallet) {
            try await app.host.decline(request.id)
            try await app.host.endSubscription(running.id)
            try await app.host.decline(proposal.id)
            return report()
        }

        try await assertShown([.declined], [.canceled, .rejected], "offline")
        _ = await app.host.reading(wallet) { report(more: true) }
        try await assertShown([.declined], [.canceled, .rejected], "more to read")
        // Paykit goes on listing it as open, and says that only the user can still pay it.
        request.manualOnly = true
        await wallet.set(requests: [request])
        await app.automatic.afterReceive(wallet, isReconciled: true).value
        try await assertShown([.declined], [.canceled, .rejected], "after a pass of the automatic payments")

        _ = await app.host.reading(wallet) { report() }
        await app.automatic.afterReceive(wallet, isReconciled: true).value
        try await assertShown([.payable, .payable], [.activeRecurring, .proposed], "what Paykit says")
        let paid = await wallet.allowancePayCalls.count
        XCTAssertEqual(paid, 0, "The user declined it")
    }

    /// The keys can take days. What Paykit had kept went out or was refused by then, so the records say how things stand.
    func testWhatPaykitKeptAsEndedShowsAsItsRecordSaysWhileKeysAreAwaited() async throws {
        let wallet = try XCTUnwrap(wallet)
        let waiting = WalletEvent(id: nil, owners: [], data: .delivery(event: .keptBatchesWaiting(kept: 1, code: nil)))
        let request = try oneTime(payee: key(5).bytes)
        let proposal = try recurring(status: .open, payee: key(4).bytes)
        await wallet.set(requests: [request])
        await wallet.set(recurring: [proposal])
        await wallet.set(rejectError: .OutcomeUnknown(failure: PaykitFakeFailure(code: "outcome_unknown", keptBatch: Data([1]))))
        let host = host()
        func assertShown(_ status: PaykitIncomingRequest.Status, _ subscription: PaykitSubscriptionState, _ name: String) async throws {
            let shown = try await host.incomingRequests()
            XCTAssertEqual(shown.map(\.status), [status], name)
            let listed = try await host.subscriptions()
            XCTAssertEqual(listed.map(\.lifecycleState), [subscription], name)
        }

        _ = try await host.reading(wallet) {
            try await host.decline(request.id)
            try await host.decline(proposal.id)
            return report(scopeKeysAwaited: true)
        }
        try await assertShown(.declined, .rejected, "a read that began before")
        _ = await host.reading(wallet) { report(events: [waiting], scopeKeysAwaited: true) }
        try await assertShown(.declined, .rejected, "it still waits")

        _ = await host.reading(wallet) { report(scopeKeysAwaited: true) }
        try await assertShown(.payable, .proposed, "what Paykit says")
    }

    func testADeclineThatWentOutCountsUntilPaykitCanReadTheRecordOfItsRequestAgain() async throws {
        let wallet = try XCTUnwrap(wallet)
        let request = try oneTime(payee: key(5).bytes)
        let proposal = try recurring(status: .open, payee: key(4).bytes)
        await wallet.set(requests: [request])
        await wallet.set(recurring: [proposal])
        await wallet.set(rejectError: .OutcomeUnknown(failure: PaykitFakeFailure(code: "outcome_unknown", keptBatch: Data([1]))))
        let host = host()
        func assertShown(_ status: PaykitIncomingRequest.Status, _ subscription: PaykitSubscriptionState, _ name: String) async throws {
            let shown = try await host.incomingRequests()
            XCTAssertEqual(shown.map(\.status), [status], name)
            let listed = try await host.subscriptions()
            XCTAssertEqual(listed.map(\.lifecycleState), [subscription], name)
        }
        try await assertShown(.payable, .proposed, "open")
        try await host.decline(request.id)
        try await host.decline(proposal.id)

        await wallet.set(requests: [])
        await wallet.set(recurring: [])
        await wallet.set(requestsLeftOut: 1)
        for _ in 0 ..< 2 {
            _ = await host.reading(wallet) { report(scopeKeysAwaited: true) }
            try await assertShown(.declined, .rejected, "What was last read is from before")
        }

        // The server refused it, as the records say. That holds also once they can't be read again.
        await wallet.set(requests: [request])
        await wallet.set(recurring: [proposal])
        try await assertShown(.payable, .proposed, "read again")
        await wallet.set(requests: [])
        await wallet.set(recurring: [])
        try await assertShown(.payable, .proposed, "as last read")
    }

    /// Only a list says that nothing has to be kept of a request any more, as of one whose decline Paykit has still to send, or sent
    /// while it can't read the record.
    func testACheckOfOneRequestForgetsNothingThatIsKeptOfTheOthers() async throws {
        let wallet = try XCTUnwrap(wallet)
        let declined = try oneTime(payee: key(5).bytes)
        await wallet.set(rejectError: .OutcomeUnknown(failure: PaykitFakeFailure(code: "outcome_unknown", keptBatch: Data([1]))))
        for isSent in [false, true] {
            var other = try oneTime(payee: key(1).bytes)
            other.id = RequestId(payee: other.id.payee, requestHash: Data(repeating: isSent ? 9 : 8, count: 32))
            await wallet.set(requests: [declined])
            await wallet.set(requestsLeftOut: 0)
            let host = host()
            _ = try await host.incomingRequests()
            try await host.decline(declined.id)

            // The record of the declined one waits for its key.
            await wallet.set(requests: [other])
            await wallet.set(requestsLeftOut: 1)
            if isSent {
                _ = await host.reading(wallet) { report(scopeKeysAwaited: true) }
            }
            let (lists, answers) = await (wallet.requestReads, wallet.requestAnswers)
            _ = try await host.pay(PaykitIncomingRequest(other, payee: key(1).publicKey), plan: lightningPlan)
            let (listsAfter, answersAfter) = await (wallet.requestReads, wallet.requestAnswers)
            XCTAssertEqual(listsAfter, lists, "sent: \(isSent)")
            XCTAssertEqual(answersAfter, answers + 1, "sent: \(isSent), it is read alone")

            let shown = try await host.incomingRequests().first { $0.requestId == declined.id }
            XCTAssertEqual(shown?.status, .declined, "sent: \(isSent)")
        }
    }

    func testAListReadBeforeADeclineWentOutDoesntTellHowTheRequestStandsSince() async throws {
        let wallet = try XCTUnwrap(wallet)
        let proposal = try recurring(status: .open, payee: key(4).bytes)
        await wallet.set(recurring: [proposal])
        await wallet.set(rejectError: .OutcomeUnknown(failure: PaykitFakeFailure(code: "outcome_unknown", keptBatch: Data([1]))))
        let host = host()
        // The list comes from before, or was asked for before and comes only once the decline went out.
        for isUnderWay in [false, true] {
            _ = try await host.subscriptions()
            let reminders = scheduled.withLock { $0.count }
            try await host.decline(proposal.id)
            // They read the list too, which would answer the next who asks.
            try await waitUntil { self.scheduled.withLock { $0.count } > reminders }
            if isUnderWay {
                PaykitWalletReads.shared.expire()
                await wallet.holdRecurring()
            }
            let reads = await wallet.recurringReads
            let listing = Task { try await host.subscriptions().map(\.lifecycleState) }
            if isUnderWay {
                try await waitUntil { await wallet.recurringReads > reads }
            } else {
                _ = try await listing.value
            }

            _ = await host.reading(wallet) { report() }
            await wallet.releaseRecurring()
            var shown = try await listing.value
            XCTAssertEqual(shown, [.rejected], "under way: \(isUnderWay)")

            // Its record can't be read now.
            await wallet.changesUntold(recurring: [], leftOut: 1)
            shown = try await host.subscriptions().map(\.lifecycleState)
            XCTAssertEqual(shown, [.rejected], "under way: \(isUnderWay)")

            await wallet.set(requestsLeftOut: 0)
            await wallet.set(recurring: [proposal])
            shown = try await host.subscriptions().map(\.lifecycleState)
            XCTAssertEqual(shown, [.proposed], "under way: \(isUnderWay)")
        }
    }

    func testAReadThatOverlapsTheOneThatOpenedTheRecordDoesntBringItsDeclineBack() async throws {
        let wallet = try XCTUnwrap(wallet)
        let request = try oneTime(payee: key(5).bytes)
        await wallet.set(requests: [request])
        await wallet.set(rejectError: .OutcomeUnknown(failure: PaykitFakeFailure(code: "outcome_unknown", keptBatch: Data([1]))))
        let host = host()
        _ = try await host.incomingRequests()
        try await host.decline(request.id)

        _ = try await host.reading(wallet) {
            _ = await host.reading(wallet) { report() }
            let refused = try await host.incomingRequests()
            XCTAssertEqual(refused.map(\.status), [.payable], "The server refused it, as the record says")
            await wallet.set(requests: [])
            await wallet.set(requestsLeftOut: 1)
            return report(scopeKeysAwaited: true)
        }

        let shown = try await host.incomingRequests()
        XCTAssertEqual(shown.map(\.status), [.payable])
    }

    /// Paykit drops what it kept once the server refuses it for good, and the payer can then still accept or go on.
    func testASentSubscriptionWhoseCancelPaykitKeptIsCanceledUntilNothingWaitsAndThenAsItsRecordSays() async throws {
        let kept = WalletError.OutcomeUnknown(failure: PaykitFakeFailure(code: "outcome_unknown", keptBatch: Data([1])))
        let waiting = WalletEvent(id: nil, owners: [], data: .delivery(event: .keptBatchesWaiting(kept: 1, code: nil)))
        let records: [(PayeeStatus, StoppedBy?, PaykitSentRequest.Status)] = [
            (.requested, nil, .requested), (.accepted, nil, .accepted), (.rejected, .payer, .declined), (.cancelled, .payee, .cancelled),
        ]
        for (status, stoppedBy, expected) in records {
            for isRestarted in [false, true] {
                let name = "\(status), restarted: \(isRestarted)"
                var sent = sentOrder()
                sent.frequency = .monthly
                await start(sent, .requested)
                let wallet = try XCTUnwrap(wallet)
                let record = payee(1, hash: sent.requestHash, status: status, stoppedBy: stoppedBy, recurring: true)
                await wallet.set(activity: [[record]])
                await wallet.set(cancelSentError: kept)
                var host = host()
                func read(_ report: WalletReceiveReport) async {
                    _ = await host.reading(wallet) { report }
                    await host.afterReceive(wallet)
                }
                await read(report())

                _ = try await host.reading(wallet) {
                    try await host.cancelSentRequest(sent.id)
                    return report()
                }
                await host.afterReceive(wallet)
                XCTAssertEqual(orders.saved.map(\.status), [.cancelled], "a read that began before, \(name)")
                if isRestarted {
                    host = self.host()
                }
                await read(report(more: true))
                XCTAssertEqual(orders.saved.map(\.status), [.cancelled], "more to read, \(name)")
                await read(report(events: [waiting]))
                XCTAssertEqual(orders.saved.map(\.status), [.cancelled], "it still waits, \(name)")

                await read(report())
                XCTAssertEqual(orders.saved.map(\.status), [expected], name)
            }
        }
    }

    /// The payer can still pay or accept it, which must not wait for the keys to show, nor start over with the app.
    func testWhatWasSentShowsAsItsRecordSaysAfterAKeptCancelWhileKeysAreAwaited() async throws {
        let kept = WalletError.OutcomeUnknown(failure: PaykitFakeFailure(code: "outcome_unknown", keptBatch: Data([1])))
        let waiting = WalletEvent(id: nil, owners: [], data: .delivery(event: .keptBatchesWaiting(kept: 1, code: nil)))
        for (isRecurring, isRestarted) in [(false, false), (false, true), (true, false), (true, true)] {
            let name = "recurring: \(isRecurring), restarted: \(isRestarted)"
            var sent = sentOrder()
            sent.frequency = isRecurring ? .monthly : nil
            await start(sent, .requested)
            let wallet = try XCTUnwrap(wallet)
            await wallet.set(activity: [[payee(1, hash: sent.requestHash, status: .requested, recurring: isRecurring)]])
            await wallet.set(cancelSentError: kept)
            var host = host()
            func read(_ report: WalletReceiveReport) async {
                _ = await host.reading(wallet) { report }
                await host.afterReceive(wallet)
            }
            await read(report(scopeKeysAwaited: true))
            _ = try await host.reading(wallet) {
                try await host.cancelSentRequest(sent.id)
                return report(scopeKeysAwaited: true)
            }
            await host.afterReceive(wallet)
            XCTAssertEqual(orders.saved.map(\.status), [.cancelled], "a read that began before, \(name)")
            if isRestarted {
                host = self.host()
            }
            await read(report(events: [waiting], scopeKeysAwaited: true))
            XCTAssertEqual(orders.saved.map(\.status), [.cancelled], "it still waits, \(name)")

            await read(report(scopeKeysAwaited: true))

            XCTAssertEqual(orders.saved.map(\.status), [.requested], name)
        }
    }

    func testASentSubscriptionOpenAgainAfterAKeptCancelCanBeCanceledAgain() async throws {
        var sent = sentOrder()
        sent.frequency = .monthly
        await start(sent, .requested)
        let wallet = try XCTUnwrap(wallet)
        await wallet.set(activity: [[payee(1, hash: sent.requestHash, status: .requested, recurring: true)]])
        let host = host()
        func read() async {
            _ = await host.reading(wallet) { report() }
            await host.afterReceive(wallet)
        }
        await wallet.set(cancelSentError: .OutcomeUnknown(failure: PaykitFakeFailure(code: "outcome_unknown", keptBatch: Data([1]))))
        try await host.cancelSentRequest(sent.id)
        await read()
        XCTAssertEqual(orders.saved.map(\.status), [.requested])

        await wallet.set(cancelSentError: nil)
        try await host.cancelSentRequest(sent.id)
        await read()

        XCTAssertEqual(orders.saved.map(\.status), [.cancelled], "Its record may be older than the cancel that went out")
    }

    func testWhatThisWalletDoesItselfAsksForABackupOfTheStore() async throws {
        func asks(_ name: String, _ change: () async throws -> Void) async throws {
            let before = storeChanges.withLock { $0 }
            try await change()
            XCTAssertGreaterThan(storeChanges.withLock { $0 }, before, name)
        }
        let host = host()
        let payer = try key(2)
        await wallet.set(requests: [oneTime(payee: requestId.payee)])
        let hash = Data(repeating: 5, count: 32)
        await wallet.set(sendResult: .success(SentRequest(
            msgId: "m1", delivery: .accepted(acceptedAtMs: 1), request: RequestId(payee: requestId.payee, requestHash: hash)
        )))
        await wallet.set(activity: [[payee(1, hash: hash, status: .requested)]])

        await host.afterReceive(wallet)
        XCTAssertEqual(storeChanges.withLock { $0 }, 0, "The feed's own news moves its cursor")
        try await asks("decline") { try await host.decline(requestId) }
        try await asks("send") {
            _ = try await host.sendRequest(to: payer.publicKey, sats: 1500, note: "", expiresAt: nil, endpoints: Self.ownEndpoints)
        }
        try await host.followOrders(wallet)
        let sent = try XCTUnwrap(orders.saved.first?.id)
        try await asks("cancel") { try await host.cancelSentRequest(sent) }
        try await asks("payment") { _ = try await host.pay(requestId, plan: lightningPlan) }
        let outcome = PaymentOutcome.paid(attemptId: "a1", proofMessageId: nil)
        await wallet.set(payments: [paymentEntry("a1")], outcomes: [outcome])
        try await asks("outcome of a payment") { await host.afterReceive(wallet) }
        try await asks("accept a subscription") { try await host.acceptSubscription(requestId, isHoldShown: false) }
        try await asks("end a subscription") { try await host.endSubscription(requestId) }
    }

    // MARK: One read for all

    /// How often the wallet was asked for each of its lists.
    private func reads() async throws -> [String: Int] {
        let wallet = try XCTUnwrap(wallet)
        return await [
            "requests": wallet.requestReads, "recurring": wallet.recurringReads, "payments": wallet.paymentsReads,
            "blocked": wallet.blockedReads,
        ]
    }

    func testTheListsTheBellAndTheRequestSheetReadOnePieceOfNewsOnce() async throws {
        let contact = try key(1)
        try orders.save([sentOrder(to: contact.publicKey)])
        await wallet.set(requests: [oneTime(payee: contact.bytes)])
        try await wallet.set(recurring: [recurring(status: .subscribed, payee: key(3).bytes, startsAt: Date().paykitMs - dayMs / 2)])
        let host = host()
        for read in 1 ... 2 {
            // One after the other as well as together.
            async let list = (host.subscriptions(), host.incomingRequests(), host.sentRequests())
            async let bell = host.incomingRequests()
            _ = try await (list, bell)
            let (sheet, listed) = try await (host.incomingRequests(), host.listedRequests())
            XCTAssertEqual(sheet.count, 2)
            XCTAssertEqual(listed?.count, 2)
            let counts = try await reads()
            XCTAssertEqual(counts, ["requests": read, "recurring": read, "payments": read, "blocked": read])

            await wallet.set(requests: [oneTime(payee: contact.bytes, value: "0.00002")])
        }
    }

    func testWhatThisWalletDoesItselfHasTheListsReadAnewAlsoWhenItFails() async throws {
        let (host, payer, other) = try (host(), key(2), key(4))
        await wallet.set(requests: [oneTime(payee: requestId.payee)])
        func expires(_ name: String, _ change: () async throws -> Void) async throws {
            _ = try await host.incomingRequests()
            let kept = try await reads()
            _ = try await host.incomingRequests()
            let again = try await reads()
            XCTAssertEqual(again, kept, "Kept before: \(name)")

            try? await change()
            let changed = try await reads()
            _ = try await host.incomingRequests()
            let anew = try await reads()
            XCTAssertEqual(anew["requests"], changed["requests"].map { $0 + 1 }, name)
            // The reminders can have read it first.
            XCTAssertGreaterThan(try XCTUnwrap(anew["blocked"]), try XCTUnwrap(kept["blocked"]), name)
        }
        let refused = WalletError.NotSent(failure: PaykitFakeFailure(code: "not_now"))
        let wallet = try XCTUnwrap(wallet)
        let contacts = PaykitWalletContacts(wallet: { wallet })

        // Before the payments, as looking up such a send reads the requests itself while one is being paid.
        try await expires("send that fails") {
            _ = try await host.sendRequest(to: payer.publicKey, sats: 1500, note: "", expiresAt: nil, endpoints: Self.ownEndpoints)
        }
        try await expires("payment") { _ = try await host.pay(requestId, plan: lightningPlan) }
        await wallet.set(payError: URLError(.timedOut))
        try await expires("payment that throws") { _ = try await host.pay(requestId, plan: lightningPlan) }
        try await expires("accept") { try await host.acceptSubscription(requestId, isHoldShown: false) }
        await wallet.set(acceptError: refused)
        try await expires("accept that fails") { try await host.acceptSubscription(requestId, isHoldShown: false) }
        try await expires("decline") { try await host.decline(requestId) }
        await wallet.set(rejectError: refused)
        try await expires("decline that fails") { try await host.decline(requestId) }
        try await expires("end") { try await host.endSubscription(requestId) }
        await wallet.set(cancelError: refused)
        try await expires("end that fails") { try await host.endSubscription(requestId) }
        var sent = sentOrder(to: payer.publicKey)
        sent.record = Data([5])
        try orders.save([sent])
        try await expires("cancel") { try await host.cancelSentRequest(sent.id) }
        await wallet.set(payments: [paymentEntry("a1", stage: .paying)], outcomes: [])
        try await expires("resume") { _ = try await host.resumePayments(wallet) }
        await wallet.set(resumeError: refused)
        try await expires("resume that fails") { _ = try await host.resumePayments(wallet) }
        try await expires("block") { try await contacts.blockContact(publicKey: other.publicKey, evenIfSaved: { true }, isStillCurrent: { true }) }
        try await expires("unblock") { try await contacts.saveContact(publicKey: other.publicKey) }
        let looksUp: [(String, () async throws -> Void)] = [
            ("Contacts", { _ = try await contacts.savedAndBlocked() }),
            ("a look-up of a contact", { _ = try await PaykitContactLists().isContact(payer.publicKey, in: wallet) }),
        ]
        for (name, look) in looksUp {
            for blocked in [[other.bytes], []] {
                try await expires("\(blocked.count) blocked in another app, found by \(name)") {
                    await wallet.changesUntold(requests: [oneTime(payee: requestId.payee)], blocked: Set(blocked))
                    try await look()
                }
            }
        }
        let kept = try await reads()
        _ = try await contacts.savedAndBlocked()
        _ = try await host.incomingRequests()
        let again = try await reads()
        XCTAssertEqual(again, kept, "The same are blocked as before")
        try await expires("close") { await host.walletClosed() }
    }

    /// The screen offers it by the kept answer, but what goes out is checked with the wallet.
    func testAPaymentFromSavingsIsSentAgainOnlyWhileTheWalletReadsItsRequestAsOpen() async throws {
        let wallet = try XCTUnwrap(wallet)
        let suite = "PaykitWalletRequestsTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let sends = PaykitRailOnchainSends(defaults: defaults)
        try sends.save("a1", PaykitRailOnchainSend(route: .savings, address: "bcrt1qpayee", sats: 1500, startedAt: 1))
        let payee = try key(1).bytes
        func request(_ status: OneTimeRequestStatus) -> OneTimeRequest {
            var request = oneTime(payee: payee, status: status)
            request.proposalExpiresAtMs = nil
            return request
        }
        let start = Date().paykitMs - dayMs / 2
        func subscription(_ status: RecurringRequestStatus) -> RecurringRequest {
            recurring(status: status, payee: payee, startsAt: start)
        }
        let paysFor = [
            "a1": PaykitIncomingRequest.ID(request: request(.open).id, periodStart: nil),
            "period": PaykitIncomingRequest.ID(request: subscription(.subscribed).id, periodStart: start),
        ]
        let journal = PaykitMethodJournal(store: PaykitMemoryJournalStore(paysFor.map { attemptId, id in
            PaykitMethodAttempt(
                attemptId: attemptId, endpoint: "btc-regtest-p2wpkh", payload: "bcrt1qpayee", amountValue: "0.000015", rail: .onchain,
                createdAtMs: 1, paysFor: id.journalKey
            )
        }))
        let txid = String(repeating: "cd", count: 32)
        var attempt = OnchainSendAttempt(
            id: UUID(), walletId: "node-0", requestId: OnchainSendRequestID(
                paymentRequestId: "a1", counterparty: PaykitLivePaymentRails.requestCounterparty, billingPeriodStartsAt: nil
            ), orderId: nil, address: "bcrt1qpayee", amountSats: 1500, isMaxAmount: false, status: .rejected, txid: txid
        )
        attempt.recoveryContext = OnchainSendRecoveryContext(
            inputs: [OnchainSendInput(txid: String(repeating: "ef", count: 32), vout: 0)], satsPerVbyte: 2, paymentIdentity: nil,
            candidateTxids: [txid]
        )
        let opened = PaykitOpenAttempt()
        let retry = PaykitSavingsRetry(
            host: host(), journal: journal, sends: sends, neverReachedNetwork: { _ in false }, openAttempt: { opened }
        )
        // Whether the screen offers it, and whether each of the checks before the broadcast lets it go out.
        func allowed(_ check: () async throws -> Void) async -> [Bool] {
            let isOffered = await retry.isOffered(attempt)
            return await [isOffered, (try? check()) != nil]
        }
        // The first check only needs the request to be there still, the one right before the broadcast judges its status too.
        let submission: () async throws -> Void = { _ = try await retry.submissionCheck(attempt) }
        let authorization: () async throws -> Void = { try await retry.authorize(attempt) }
        // The last one is made while the request is open, and asked in the node's queue.
        await wallet.set(requests: [request(.open)])
        let lastCheck = try await retry.submissionCheck(attempt)
        let last: () async throws -> Void = { try await Bitkit.ServiceQueue.background(.ldk) { try lastCheck() } }
        let ends: [(String, OneTimeRequestStatus, () async throws -> Void)] = [
            ("submission", .blocked, submission), ("authorization", .blocked, authorization), ("authorization", .cancelled, authorization),
            ("last check", .blocked, last), ("last check", .cancelled, last), ("last check", .paid, last),
        ]

        for (name, end, check) in ends {
            await wallet.set(blocked: [])
            await wallet.set(requests: [request(.open)])
            var isAllowed = await allowed(check)
            XCTAssertEqual(isAllowed, [true, true], "\(name), before \(end)")

            await wallet.changesUntold(requests: [request(end)], blocked: end == .blocked ? [payee] : [])
            isAllowed = await allowed(check)
            XCTAssertEqual(isAllowed, [true, false], "\(name), \(end)")
        }

        for (name, check) in [("submission", submission), ("authorization", authorization), ("last check", last)] {
            await wallet.set(blocked: [])
            await wallet.set(requestsLeftOut: 1)
            await wallet.set(requests: [request(.open)])
            var isAllowed = await allowed(check)
            XCTAssertEqual(isAllowed, [true, true], "\(name), only another record can't be read")

            await wallet.set(requestsLeftOut: 0)
            isAllowed = await allowed(check)
            XCTAssertEqual(isAllowed, [true, true], "\(name), all records are read")
            await wallet.changesUntold(requests: [], leftOut: 1)
            isAllowed = await allowed(check)
            XCTAssertEqual(isAllowed, [true, false], "\(name), its own record can't be read")
            isAllowed = await allowed(check)
            XCTAssertEqual(isAllowed, [false, false], "\(name), nor is it offered from then on")
        }

        // Each ends once the lists were read, all but the payments, which the last check still waits for.
        let period = OnchainSendAttempt(
            id: UUID(), walletId: "node-0", requestId: OnchainSendRequestID(
                paymentRequestId: "period", counterparty: PaykitLivePaymentRails.requestCounterparty, billingPeriodStartsAt: nil
            ), orderId: nil, address: "bcrt1qpayee", amountSats: 1500, isMaxAmount: false, status: .rejected, txid: txid
        )
        await wallet.set(requestsLeftOut: 0)
        await wallet.set(recurring: [subscription(.subscribed)])
        let periodCheck = try await retry.submissionCheck(period)
        let ended: [(String, () throws -> Void, Bool, () async -> Void)] = [
            ("request", lastCheck, true, {}), ("period", periodCheck, true, {}),
            ("cancelled request", lastCheck, false, { await wallet.set(requests: [request(.cancelled)]) }),
            ("request of a payee blocked elsewhere", lastCheck, false, {
                await wallet.changesUntold(requests: [request(.open)], blocked: [payee])
                PaykitWalletReads.shared.expireAllButPayments()
            }),
            ("period of a cancelled subscription", periodCheck, false, { await wallet.set(recurring: [subscription(.cancelled)]) }),
        ]
        func listReads() async -> [Int] {
            await [wallet.requestAnswers, wallet.recurringReads, wallet.blockedReads, wallet.paymentsReads]
        }
        for (name, check, isAllowed, end) in ended {
            await wallet.set(blocked: [])
            await wallet.set(requests: [request(.open)])
            await wallet.set(recurring: [subscription(.subscribed)])
            await wallet.holdPayments()
            let before = await listReads()
            let sent = Task { try await Bitkit.ServiceQueue.background(.ldk) { try check() } }
            try await waitUntil { await zip(listReads(), before).allSatisfy { $0 > $1 } }
            await end()
            await wallet.releasePayments()
            let isSent = await (try? sent.value) != nil
            XCTAssertEqual(isSent, isAllowed, name)
        }

        // The node waits for it, so it doesn't wait for the screens.
        await wallet.set(recurring: [])
        await wallet.set(requests: [request(.open)])
        let screens = DispatchSemaphore(value: 0)
        DispatchQueue.main.async { _ = screens.wait(timeout: .now() + 10) }
        let isSent = await (try? last()) != nil
        screens.signal()
        XCTAssertTrue(isSent, "While the main thread is busy")
    }

    func testAListThatLeavesSomethingOutIsReadAgain() async throws {
        try await wallet.set(requests: [oneTime(payee: key(1).bytes)])
        await wallet.set(requestsLeftOut: 1)
        let host = host()
        for read in 1 ... 2 {
            _ = try await host.incomingRequests()
            let counts = try await reads()
            XCTAssertEqual([counts["requests"], counts["recurring"], counts["blocked"]], [read, read, 1])
        }
    }

    @MainActor
    func testAnOpenListTakesPayAwayFromTheTapOnAndFollowsThePaymentByItself() async throws {
        let request = try oneTime(payee: key(1).bytes)
        await wallet.set(requests: [request])
        let host = host()
        let model = PaymentRequestsModel(host: host, checks: noChecks)
        let following = Task { await model.follow() }
        defer { following.cancel() }
        try await waitUntil { model.incoming.first?.isPayable == true }

        await wallet.holdPay()
        let payment = Task { try await host.pay(request.id, plan: self.lightningPlan) }
        try await waitUntil { model.incoming.first?.status == .beingPaid }
        XCTAssertFalse(model.incoming.contains(where: \.isPayable), "It shows while the payment still runs")

        // Paykit's record still calls the request open right after the payment.
        await wallet.endPay()
        _ = try await payment.value
        await model.load()
        XCTAssertEqual(model.incoming.map(\.status), [.beingPaid])

        await wallet.set(requests: [oneTime(payee: request.id.payee, status: .paid)])
        await host.showRead(of: wallet)
        try await waitUntil { model.incoming.first?.status == .paid }
    }

    /// The next app's Paykit knows nothing of the payments the old store had, and lists their requests as open.
    @MainActor
    func testAPaymentThatWasUnclearInAStoreThatCantBeReadIsStillRefusedInTheNextApp() async throws {
        let payee = try key(3)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("paykit-unreadable-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let storage = root.appendingPathComponent("paykit")
        func request(_ hash: UInt8) -> OneTimeRequest {
            var request = oneTime(payee: payee.bytes)
            request.id = RequestId(payee: payee.bytes, requestHash: Data(repeating: hash, count: 32))
            return request
        }
        let (sending, checked, failed, untouched) = (request(1), request(2), request(3), request(4))
        let (unreported, reported, late) = (request(5), request(6), request(7))
        let period = recurring(status: .subscribed, payee: payee.bytes, startsAt: Date().paykitMs - dayMs / 2)
        func attempt(_ id: String, for request: PaykitIncomingRequest.ID, state: PaykitMethodAttempt.State) -> PaykitMethodAttempt {
            var attempt = PaykitMethodAttempt(
                attemptId: id, endpoint: "btc-regtest-p2wpkh", payload: "bcrt1q", amountValue: "0.000015", rail: .onchain, createdAtMs: 1,
                state: state
            )
            attempt.paysFor = request.journalKey
            return attempt
        }
        let journal = PaykitMethodJournalFile(url: storage.appendingPathComponent(PaykitMethodJournalFile.live.url.lastPathComponent))
        let checks = PaykitPaymentChecks(
            url: storage.appendingPathComponent(PaykitPaymentChecks.live.url.lastPathComponent),
            failedAttempts: { try Set(journal.load().filter { $0.state == .failed }.map(\.attemptId)) }
        )
        try checks.save(PaykitPaymentCheck(attemptId: "checked", requestHash: checked.id.requestHash, activity: nil))
        try journal.save([
            attempt("sending", for: .init(request: sending.id), state: .submitting),
            attempt("failed", for: .init(request: failed.id), state: .failed),
            // Paid, but the app was closed before Paykit heard of it.
            attempt("unreported", for: .init(request: unreported.id), state: .paid),
            attempt("reported", for: .init(request: reported.id), state: .paid),
            attempt("late", for: .init(request: late.id), state: .paid),
            attempt("period", for: .init(request: period.id, periodStart: Date().paykitMs - dayMs / 2), state: .submitting),
        ])
        try PaykitOutcomeLedgerFile(url: storage.appendingPathComponent(PaykitOutcomeLedgerFile.live.url.lastPathComponent))
            .save(["reported": .paid, "late": .failed])
        let marker = PaykitEnrollmentState(
            reference: Data([7]), clientKey: Data(), authSecret: Data(), identity: payee.publicKey, scopes: "pay",
            replaced: .init(reference: Data([1]), appId: Data([4]))
        )

        try PaykitUnreadableStore.setAside(for: marker, storage: storage, ended: root.appendingPathComponent("ended"))

        await wallet.set(requests: [sending, checked, failed, untouched, unreported, late])
        let model = PaymentRequestsModel(host: host(), checks: checks)
        await model.load()
        for (request, obstacle) in [
            (sending, .mayBePaid), (checked, .mayBePaid), (unreported, .mayBePaid), (late, .mayBePaid), (failed, nil), (untouched, nil),
        ] as [(OneTimeRequest, PaymentRequestObstacle?)] {
            XCTAssertEqual(model.obstacle(toPaying: .init(request: request.id)), obstacle, request.id.requestHash.hex)
        }
        XCTAssertEqual(checks.all().first { $0.attemptId == "period" }?.requestHash, period.id.requestHash)
        XCTAssertNotNil(checks.all().first { $0.attemptId == "period" }?.periodStart)
        XCTAssertNil(checks.all().first { $0.attemptId == "reported" }?.activityId, "The user knows that one was paid")

        // The payment method finds out that nothing went out, which the next app's Paykit never asks.
        try journal.save(journal.load().map { attempt in
            var attempt = attempt
            attempt.state = attempt.attemptId == "sending" ? .failed : attempt.state
            return attempt
        })
        await model.load()
        for (request, obstacle) in [(sending, nil), (checked, .mayBePaid), (unreported, .mayBePaid)]
            as [(OneTimeRequest, PaymentRequestObstacle?)]
        {
            XCTAssertEqual(model.obstacle(toPaying: .init(request: request.id)), obstacle, request.id.requestHash.hex)
        }

        // As a backup from before that payment lists it, and as its record does.
        for (status, obstacle) in [(OneTimeRequestStatus.open, PaymentRequestObstacle.mayBePaid), (.paid, .alreadyPaid)] {
            var request = reported
            request.status = status
            await wallet.set(requests: [request])
            PaykitWalletReads.shared.expire()
            await model.load()

            let entry = try XCTUnwrap(model.entry(.incoming(.init(request: request.id))))
            XCTAssertNil(model.actionable(entry), "\(status)")
            XCTAssertEqual(model.active.map(\.id), status == .open ? [entry.id] : [], "\(status)")
            XCTAssertEqual(model.obstacle(toPaying: .init(request: request.id)), obstacle, "\(status)")
        }
    }

    func testARequestCanBePaidAgainOnlyOnceItsPaymentFailed() async throws {
        let request = try oneTime(payee: key(1).bytes)
        await wallet.set(requests: [request])
        let host = host()

        _ = try await host.pay(request.id, plan: lightningPlan)
        await wallet.set(payResult: refusing(PaykitFakeRefusal(.attemptFailed)))
        _ = try await host.pay(request.id, plan: lightningPlan)
        let afterRefusal = try await host.incomingRequests()
        XCTAssertEqual(afterRefusal.map(\.status), [.beingPaid], "Another payment Paykit refused leaves the first one's state")

        await wallet.set(payments: [paymentEntry("a1", of: request.id)], outcomes: [.failed(attemptId: "a1", reason: "no route")])
        await host.afterReceive(wallet)
        let afterFailure = try await host.incomingRequests()
        XCTAssertEqual(afterFailure.map(\.status), [.payable])
    }

    @MainActor
    func testAPaymentTheFeedSawFailBeforePayReturnedCanBePaidAgain() async throws {
        let request = try oneTime(payee: key(1).bytes)
        await wallet.set(requests: [request])
        await wallet.set(payResult: PaymentResult(decision: .outcome(outcome: .pending(attemptId: "a1")), publicFailures: []))
        await wallet.set(payments: [paymentEntry("a1", of: request.id)], outcomes: [])
        let host = host()

        await wallet.holdPay()
        let payment = Task { try await host.pay(request.id, plan: self.lightningPlan) }
        while await !wallet.isPaying {
            await Task.yield()
        }
        try await host.handleOutcomes([.failed(attemptId: "a1", reason: "no route")], wallet: wallet)
        await wallet.endPay()
        _ = try await payment.value

        let requests = try await host.incomingRequests()
        XCTAssertEqual(requests.map(\.status), [.payable])
    }

    /// Paykit answers first, but the app can act on the failure before it is done with that answer.
    @MainActor
    func testAnUnclearPaymentTheFeedSawFailMeanwhileCanBePaidAgain() async throws {
        let request = try oneTime(payee: key(1).bytes)
        let unclear = WalletError.OutcomeUnknown(failure: PaykitFakeFailure(code: "outcome_unknown", refusal: nil))
        await wallet.set(requests: [request])
        await wallet.set(begins: "a1")
        await wallet.set(payResult: PaymentResult(decision: .error(error: unclear), publicFailures: []))
        await wallet.set(payments: [paymentEntry("a1", of: request.id)], outcomes: [])
        journalStore = PaykitMemoryJournalStore([lightningAttempt("a1", paymentHash: "abcd")])
        let host = host()

        await wallet.holdPay()
        let payment = Task { try await host.pay(request.id, plan: self.lightningPlan) }
        while await !wallet.isPaying {
            await Task.yield()
        }
        try await host.handleOutcomes([.failed(attemptId: "a1", reason: "no route")], wallet: wallet)
        await wallet.endPay()
        let result = try await payment.value.result

        XCTAssertEqual(result, .unknown)
        let requests = try await host.incomingRequests()
        XCTAssertEqual(requests.map(\.status), [.payable])
    }

    @MainActor
    func testAFailedPaymentPaykitNoLongerListsCanBePaidAgain() async throws {
        let request = try oneTime(payee: key(1).bytes)
        let pending = PaymentResult(decision: .outcome(outcome: .pending(attemptId: "a1")), publicFailures: [])
        for isToldDuringTheCall in [true, false] {
            (ledger, effects) = (PaykitMemoryLedger(), FakeEffects())
            let wallet = FakeWallet(plans: plans, orders: orders)
            self.wallet = wallet
            await wallet.set(requests: [request])
            await wallet.set(begins: "a1")
            await wallet.set(payResult: pending)
            let host = host()
            let fail = { try await host.handleOutcomes([.failed(attemptId: "a1", reason: "no route")], wallet: wallet) }

            await wallet.holdPay()
            let payment = Task { try await host.pay(request.id, plan: self.lightningPlan) }
            while await !wallet.isPaying {
                await Task.yield()
            }
            if isToldDuringTheCall {
                try await fail()
            }
            await wallet.endPay()
            _ = try await payment.value
            await host.outcomesHandled()
            if !isToldDuringTheCall {
                try await fail()
            }

            XCTAssertEqual(host.requestsBeingPaid, [], "Told during the call: \(isToldDuringTheCall)")
        }
    }

    @MainActor
    func testAnUnansweredPaymentIsAnsweredBeforeItsNoteIsKept() async throws {
        let request = try oneTime(payee: key(1).bytes)
        let unanswered = WalletError.OutcomeUnknown(failure: PaykitFakeFailure(code: "transport_no_answer", refusal: nil))
        for isAutomatic in [false, true] {
            (ledger, effects) = (PaykitMemoryLedger(), FakeEffects())
            let wallet = FakeWallet(plans: plans, orders: orders)
            self.wallet = wallet
            await wallet.set(requests: [request])
            await wallet.set(begins: "a1")
            await wallet.set(payResult: PaymentResult(decision: .error(error: unanswered), publicFailures: []))
            journalStore = PaykitMemoryJournalStore([lightningAttempt("a1", paymentHash: "abcd")])
            let destinations = FakeDestinations([destination(PaykitBitcoin.lightningBolt11)], plans: plans)
            let host = host(destinations: destinations)

            await wallet.holdPay()
            var answer: PaykitPayResult?
            let payment = Task {
                answer = isAutomatic
                    ? try await host.payAutomatically(request, allowance: Data([1]), sats: 1500, isDue: { true })
                    : try await host.pay(request.id, plan: self.lightningPlan).result
            }
            await eventually("Paykit pays") { await wallet.isPaying }
            await wallet.holdPayments()
            let reads = await wallet.paymentsReads
            let other = Task { try await host.handleOutcomes([.failed(attemptId: "other", reason: "no route")], wallet: wallet) }
            await eventually("another outcome is being handled") { await wallet.paymentsReads > reads }
            await wallet.endPay()

            if isAutomatic {
                try await Task.sleep(for: .milliseconds(100))
                XCTAssertNil(answer, "An automatic payment waits until the note is kept")
            } else {
                await eventually("the payment is answered") { answer != nil }
            }
            var noted = await effects.unanswered
            XCTAssertEqual(noted, [], "Automatic: \(isAutomatic)")

            await wallet.releasePayments()
            try await payment.value
            try await other.value
            await host.outcomesHandled()
            XCTAssertEqual(answer, .unknown, "Automatic: \(isAutomatic)")
            noted = await effects.unanswered
            XCTAssertEqual(noted, [PaykitIncomingRequest.ID(request: request.id)], "Automatic: \(isAutomatic)")
        }

        (ledger, effects, wallet) = (PaykitMemoryLedger(), FakeEffects(), FakeWallet(plans: plans, orders: orders))
        try await assertAClosedReviewKeepsItsContact(answeredBy: .error(error: unanswered), as: .unknown)
        let noted = await effects.unanswered
        XCTAssertEqual(noted, [nil], "The note is kept")
    }

    /// The user's attempt to pay `contact` without a request, saved `age` seconds ago.
    private func openAttempt(_ attemptId: String, to contact: Key, age: TimeInterval = 0) -> PaykitMethodAttempt {
        var attempt = PaykitMethodAttempt(
            attemptId: attemptId, endpoint: PaykitBitcoin.lightningBolt11, payload: "lnbcrt1", amountValue: "0.000015", rail: .lightning,
            createdAtMs: UInt64((Date().timeIntervalSince1970 - age) * 1000)
        )
        attempt.payee = contact.bytes
        attempt.payer = Self.owner.flatMap { try? PaykitWalletContacts.peer($0) }
        attempt.paymentHash = "abcd"
        attempt.lightningSentOn = .ldk
        return attempt
    }

    private func assertHeldBack(_ contact: Key, _ host: PaykitWalletRequests, plan: PaykitPaymentPlan, _ name: String) async {
        do {
            _ = try await host.payContact(contact.publicKey, plan: plan)
            XCTFail("The contact was paid again, \(name)")
        } catch {
            XCTAssertEqual(sendFailureMessage(for: error), t("usdt__error_pending"), name)
        }
    }

    /// The user is asked about `attemptIds` to `contact`.
    private func payAgain(_ contact: Key, _ attemptIds: String...) throws -> PaykitPayAgain {
        try PaykitPayAgain(payer: PaykitWalletContacts.peer(XCTUnwrap(Self.owner)), payee: contact.bytes, attemptIds: Set(attemptIds))
    }

    private func agreed(_ again: PaykitPayAgain) -> PaykitPayAgain {
        var agreed = again
        agreed.isAgreed = true
        return agreed
    }

    /// Answers the question the app shows.
    @MainActor
    private func answer(_ app: AppViewModel, _ goesOn: Bool) throws {
        try app.answerPayAgain(goesOn, for: XCTUnwrap(app.payAgainPrompt?.id))
    }

    /// With `payAgain` for a user who agreed to it.
    private func onchainPlan(payAgain: PaykitPayAgain? = nil) -> PaykitPaymentPlan {
        var plan = PaykitPaymentPlan(rail: .onchain, amountSats: 1500, destination: destination("btc-regtest-p2wpkh"))
        plan.payAgain = payAgain.map(agreed)
        return plan
    }

    private func assertAsks(
        _ contact: Key, _ host: PaykitWalletRequests, agreed: PaykitPayAgain? = nil, about again: PaykitPayAgain, _ name: String = ""
    ) async {
        do {
            _ = try await host.payContact(contact.publicKey, plan: onchainPlan(payAgain: agreed))
            XCTFail("The contact was paid again, \(name)")
        } catch {
            XCTAssertEqual(error as? PaykitEarlierPaymentOpen, PaykitEarlierPaymentOpen(again: again), name)
        }
    }

    func testAnOpenPaymentToAContactHoldsBackAnotherOneAfterARestartUntilTheUserAgrees() async throws {
        let (contact, other) = try (key(1), key(2))
        let again = try payAgain(contact, "a1")
        for rail in [PaykitMethodAttempt.Rail.lightning, .onchain, .usdt] {
            let destinations = FakeDestinations([destination("btc-regtest-p2wpkh")], plans: plans)
            var attempt = PaykitMethodAttempt(
                attemptId: "a1", endpoint: "endpoint", payload: "payload", amountValue: "0.000015", rail: rail,
                createdAtMs: UInt64(Date().timeIntervalSince1970 * 1000)
            )
            attempt.payee = contact.bytes
            journalStore = PaykitMemoryJournalStore([attempt])
            let host = host(destinations: destinations, canPayWithoutRequest: true)

            XCTAssertEqual(host.contactHold(contact.publicKey), .open(again), "\(rail)")
            await assertAsks(contact, host, about: again, "\(rail)")

            XCTAssertNil(host.contactHold(other.publicKey), "\(rail)")
            _ = try await host.payContact(other.publicKey, plan: onchainPlan())
            _ = try await host.payContact(contact.publicKey, plan: onchainPlan(payAgain: again))
            let paid = await destinations.paid.map(\.payee)
            XCTAssertEqual(paid, [other.bytes, contact.bytes], "\(rail)")
            XCTAssertEqual(journalStore.saved.first?.state, .submitting, "The first is still looked up")
            XCTAssertEqual(host.contactHold(contact.publicKey), .open(again), "Each one asks")
        }
    }

    func testWhatTheUserAgreedToHoldsForThePayerTheContactAndTheOpenPaymentsItNamesOnly() async throws {
        let (contact, other) = try (key(1), key(2))
        let destinations = FakeDestinations([destination("btc-regtest-p2wpkh")], plans: plans)
        let journal = PaykitMethodJournal(store: PaykitMemoryJournalStore([openAttempt("a1", to: contact)]))
        let host = host(destinations: destinations, canPayWithoutRequest: true, journal: journal)
        let again = try payAgain(contact, "a1")
        for agreed in try [payAgain(contact), payAgain(contact, "a2")] {
            await assertAsks(contact, host, agreed: agreed, about: again, "\(agreed)")
        }
        let others = try [payAgain(other, "a1"), PaykitPayAgain(payer: other.bytes, payee: contact.bytes, attemptIds: ["a1"])]
        for agreed in others {
            try await assertAsks(contact, host, agreed: agreed, about: payAgain(contact), "\(agreed)")
        }

        _ = try journal.begin(openAttempt("a2", to: contact))
        let both = try payAgain(contact, "a1", "a2")
        await assertAsks(contact, host, agreed: again, about: both, "The user knows of one only")
        let paid = await destinations.paid.count
        XCTAssertEqual(paid, 0)

        _ = try await host.payContact(contact.publicKey, plan: onchainPlan(payAgain: both))
        let paidThen = await destinations.paid.count
        XCTAssertEqual(paidThen, 1)
    }

    func testAPaymentTheUserWasAskedAboutFirstPaysNothingOnceThatWentThroughUnlikeOnceItFailed() async throws {
        let contact = try key(1)
        let destinations = FakeDestinations([destination("btc-regtest-p2wpkh")], plans: plans)
        let journal = PaykitMethodJournal(store: PaykitMemoryJournalStore([openAttempt("a1", to: contact)]))
        let host = host(destinations: destinations, canPayWithoutRequest: true, journal: journal)
        let again = try payAgain(contact, "a1")

        // As after a lock, or while the question is open.
        var asked = onchainPlan()
        asked.payAgain = again
        XCTAssertEqual(host.contactHold(contact.publicKey, asked: again), .open(again))
        XCTAssertNil(host.contactHold(contact.publicKey, asked: agreed(again)))

        try journal.update("a1") { $0.state = .paid }
        try await assertAsks(contact, host, agreed: again, about: payAgain(contact))
        do {
            _ = try await host.payContact(contact.publicKey, plan: asked)
            XCTFail("The contact was paid again")
        } catch {
            XCTAssertEqual(error as? PaykitEarlierPaymentOpen, try PaykitEarlierPaymentOpen(again: payAgain(contact)))
        }
        XCTAssertNil(host.contactHold(contact.publicKey), "A payment opened since then is one of its own")
        let paid = await destinations.paid.count
        XCTAssertEqual(paid, 0)

        try journal.update("a1") { $0.state = .failed }
        _ = try await host.payContact(contact.publicKey, plan: asked)
        let paidThen = await destinations.paid.count
        XCTAssertEqual(paidThen, 1)
    }

    func testAnEarlierPaymentIsLookedAtAgainRightBeforeTheNextOneIsHandedOver() async throws {
        let contact = try key(1)
        let lnurl = destination(PaykitBitcoin.lightningLnurl, amount: PaykitBitcoin.amount(sats: 20), payload: "lnurl1xyz")
        let (again, both) = try (payAgain(contact, "a1"), payAgain(contact, "a1", "a2"))
        let another = openAttempt("a2", to: contact)
        let changes: [(name: String, asksAbout: PaykitPayAgain?, change: @Sendable (PaykitMethodJournal) throws -> Void)] = try [
            ("paid", payAgain(contact), { try $0.update("a1") { $0.state = .paid } }),
            ("another one", both, { _ = try $0.begin(another) }),
            ("still open", nil, { _ in }),
        ]
        for (name, asksAbout, change) in changes {
            let destinations = FakeDestinations([lnurl], plans: plans)
            let journal = PaykitMethodJournal(store: PaykitMemoryJournalStore([openAttempt("a1", to: contact)]))
            // It ends while this one waits for its invoice.
            let host = host(
                destinations: destinations, canPayWithoutRequest: true,
                lnurl: .fake(limits: (1000, 9_000_000)) { _, _ in
                    try change(journal)
                    return Self.invoice
                },
                journal: journal
            )
            var plan = PaykitPaymentPlan(rail: .lightning, amountSats: 20, destination: lnurl)
            plan.payAgain = agreed(again)

            do {
                _ = try await host.payContact(contact.publicKey, plan: plan)
                XCTAssertNil(asksAbout, name)
            } catch {
                XCTAssertEqual((error as? PaykitEarlierPaymentOpen)?.again, asksAbout, name)
            }
            let paid = await destinations.paid.count
            XCTAssertEqual(paid, asksAbout == nil ? 1 : 0, name)
        }
    }

    func testNothingTheUserAgreedToLetsTwoPaymentsGoOutAtOnce() async throws {
        let contact = try key(1)
        let destinations = FakeDestinations([destination("btc-regtest-p2wpkh")], plans: plans)
        let journal = PaykitMethodJournal(store: PaykitMemoryJournalStore([openAttempt("a1", to: contact)]))
        let host = host(destinations: destinations, canPayWithoutRequest: true, journal: journal)
        let again = try payAgain(contact, "a1")

        // The first is told to be paid again, as Paykit does by itself.
        journal.payStarted("a1")
        XCTAssertEqual(host.contactHold(contact.publicKey), .underWay)
        await assertHeldBack(contact, host, plan: onchainPlan(payAgain: again), "The first runs")
        journal.payEnded("a1")

        let answer = AsyncGate()
        await destinations.set(beforeFirstAnswer: { await answer.wait() })
        let paying = Task { [self] in try await host.payContact(contact.publicKey, plan: onchainPlan(payAgain: again)) }
        await eventually("Paykit is asked for the payment") { await destinations.paid.count == 1 }
        XCTAssertEqual(host.contactHold(contact.publicKey), .underWay)
        await assertHeldBack(contact, host, plan: onchainPlan(payAgain: again), "A second tap")
        answer.open()
        _ = try await paying.value
        let paid = await destinations.paid.count
        XCTAssertEqual(paid, 1)
    }

    @MainActor
    func testAPaymentAnsweredAsPendingIsAskedAboutUntilItsEndIsKnown() async throws {
        let contact = try key(1)
        let again = try payAgain(contact, "a1")
        for end in [PaykitMethodAttempt.State.paid, .failed] {
            let destinations = FakeDestinations([destination("btc-regtest-p2wpkh")], plans: plans)
            let journal = PaykitMethodJournal(store: PaykitMemoryJournalStore())
            let host = host(destinations: destinations, canPayWithoutRequest: true, journal: journal)
            _ = try await host.payContact(contact.publicKey, plan: reviewedPlan(contact, host))
            _ = try journal.begin(openAttempt("a1", to: contact))
            let asks = await destinations.contactAsks

            // The contact's new list changes nothing about it, and nobody asks for that list before the user agreed.
            await destinations.set(destinations: [destination("btc-lightning-bolt11")])
            let payment = try await PaykitContactPayment.resolve(contact.publicKey, includesUsdt: false, host: host)
            XCTAssertEqual(payment, .earlierOpen(again), "\(end)")
            let asksThen = await destinations.contactAsks
            XCTAssertEqual(asksThen, asks, "\(end)")
            let found = try await PaykitContactPayment.resolve(contact.publicKey, includesUsdt: false, agreed: agreed(again), host: host)
            guard case .open = found else { return XCTFail("The contact can't be paid, \(found)") }

            try journal.update("a1") { $0.state = end }
            XCTAssertNil(host.contactHold(contact.publicKey), "\(end)")
            _ = try await host.payContact(contact.publicKey, plan: reviewedPlan(contact, host))
            let paid = await destinations.paid.count
            XCTAssertEqual(paid, 2, "\(end)")
        }
    }

    func testAnOpenPaymentIsAskedAboutForAsLongAsItIsOpenWhateverThePhonesClockSays() throws {
        let contact = try key(1)
        let day: TimeInterval = 24 * 60 * 60
        for age in [0, day, 9 * day, -day] {
            journalStore = PaykitMemoryJournalStore([openAttempt("a1", to: contact, age: age)])
            let host = host(canPayWithoutRequest: true)
            for _ in 1 ... 2 {
                XCTAssertEqual(host.contactHold(contact.publicKey), try .open(payAgain(contact, "a1")), "\(age)")
            }
        }
    }

    /// One an older version saved names no payer.
    func testAnOpenPaymentHoldsBackThoseOfTheIdentityThatMadeItAndOfAnyWhenItNamesNone() throws {
        let (contact, other) = try (key(1), key(2))
        let owner = try PaykitWalletContacts.peer(XCTUnwrap(Self.owner))
        for payer in [owner, other.bytes, nil] {
            var attempt = openAttempt("a1", to: contact)
            attempt.payer = payer
            journalStore = PaykitMemoryJournalStore([attempt])
            for (user, name) in [(owner, Self.owner), (other.bytes, other.publicKey)] {
                let hold = PaykitContactHold.open(PaykitPayAgain(payer: user, payee: contact.bytes, attemptIds: ["a1"]))
                let isHeld = payer == nil || payer == user
                XCTAssertEqual(host(canPayWithoutRequest: true, openIdentity: name).contactHold(contact.publicKey), isHeld ? hold : nil)
            }
            XCTAssertNil(host(canPayWithoutRequest: true, openIdentity: nil).contactHold(contact.publicKey), "Nobody can pay")
        }
    }

    @MainActor
    func testAContactIsntPaidWhileNoWalletIsOpenToTellOfAnEarlierPayment() async throws {
        let contact = try key(1)
        let destinations = FakeDestinations([destination("btc-regtest-p2wpkh")], plans: plans)
        journalStore = PaykitMemoryJournalStore([openAttempt("a1", to: contact)])
        let host = host(destinations: destinations, canPayWithoutRequest: true, openIdentity: nil)

        do {
            _ = try await host.payContact(contact.publicKey, plan: onchainPlan(payAgain: payAgain(contact, "a1")))
            XCTFail("The contact was paid without a word of the earlier payment")
        } catch PaykitRequestsError.walletUnavailable {}
        let paid = await destinations.paid.count
        XCTAssertEqual(paid, 0)
    }

    @MainActor
    func testAContactIsntPaidWhileTheJournalCantTellOfAnEarlierPayment() async throws {
        let contact = try key(1)
        let again = try payAgain(contact, "a1")
        let destinations = FakeDestinations([destination("btc-regtest-p2wpkh")], plans: plans)
        journalStore = PaykitMemoryJournalStore([openAttempt("a1", to: contact)])
        let host = host(destinations: destinations, canPayWithoutRequest: true)
        journalStore.breakStore()
        XCTAssertEqual(host.contactHold(contact.publicKey), .unknown)
        let payment = try await PaykitContactPayment.resolve(contact.publicKey, includesUsdt: false, agreed: again, host: host)
        XCTAssertEqual(payment, .failure(messageKey: "wallet__contact_pay_refused"))

        for agreed in [nil, again] {
            do {
                _ = try await host.payContact(contact.publicKey, plan: onchainPlan(payAgain: agreed))
                XCTFail("The contact was paid again")
            } catch {
                XCTAssertEqual(sendFailureMessage(for: error), t("wallet__payment_failed_description"))
            }
        }
        let paid = await destinations.paid.count
        XCTAssertEqual(paid, 0)

        journalStore.repairStore()
        XCTAssertEqual(host.contactHold(contact.publicKey), .open(again))
    }

    @MainActor
    func testOnlyGoingOnAgreesToPayAgain() async throws {
        let contact = try key(1)
        let again = try payAgain(contact, "a1")
        journalStore = PaykitMemoryJournalStore([openAttempt("a1", to: contact)])
        let (app, host) = (AppViewModel(), host(canPayWithoutRequest: true))
        for goesOn in [false, true] {
            var agreed: PaykitPayAgainConsent?
            let asking = Task { agreed = await app.agreesToPayAgain(again, host: host) }
            await eventually("the user is asked") { app.payAgainPrompt?.again == again }

            let promptId = try XCTUnwrap(app.payAgainPrompt?.id)
            XCTAssertTrue(app.answerPayAgain(goesOn, for: promptId))
            // A second tap on the way out changes nothing.
            XCTAssertFalse(app.answerPayAgain(true, for: promptId))

            await asking.value
            XCTAssertEqual(agreed?.again, goesOn ? self.agreed(again) : nil)
            XCTAssertNil(app.payAgainPrompt)
        }
    }

    @MainActor
    func testAnAnswerCountsOnlyForTheQuestionItWasGivenTo() async throws {
        let contact = try key(1)
        journalStore = PaykitMemoryJournalStore([openAttempt("a1", to: contact), openAttempt("a2", to: contact)])
        let (app, host) = (AppViewModel(), host(canPayWithoutRequest: true))
        let (first, both) = try (payAgain(contact, "a1"), payAgain(contact, "a1", "a2"))
        var agreed: [PaykitPayAgainConsent?] = [nil, nil]
        let askingFirst = Task { agreed[0] = await app.agreesToPayAgain(first, host: host) }
        await eventually("the user is asked") { app.payAgainPrompt?.again == first }
        let goneId = try XCTUnwrap(app.payAgainPrompt?.id)
        let asking = Task { agreed[1] = await app.agreesToPayAgain(both, host: host) }
        await eventually("the user is asked about both") { app.payAgainPrompt?.again == both }
        await askingFirst.value

        for goesOn in [true, false] {
            XCTAssertFalse(app.answerPayAgain(goesOn, for: goneId))
            XCTAssertEqual(app.payAgainPrompt?.again, both)
        }

        try answer(app, true)
        await asking.value
        XCTAssertNil(agreed[0])
        XCTAssertEqual(agreed[1]?.again, self.agreed(both))
    }

    @MainActor
    func testTheQuestionEndsWithTheLockTheIdentityAndTheEarlierPayments() async throws {
        let contact = try key(1)
        let again = try payAgain(contact, "a1", "a2")
        let ends: [(name: String, end: @MainActor (AppViewModel, PaykitMethodJournal) throws -> Void)] = [
            ("locked", { app, _ in app.noteAppLocked() }),
            ("signed out", { _, _ in ToastWindowManager.shared.removePaymentToasts() }),
            ("one paid", { _, journal in try journal.update("a1") { $0.state = .paid } }),
            ("all failed", { _, journal in
                try journal.update("a1") { $0.state = .failed }
                try journal.update("a2") { $0.state = .failed }
            }),
        ]
        for (name, end) in ends {
            let journal = PaykitMethodJournal(store: PaykitMemoryJournalStore([openAttempt("a1", to: contact), openAttempt("a2", to: contact)]))
            let (app, host) = (AppViewModel(), host(canPayWithoutRequest: true, journal: journal))
            var agreed: PaykitPayAgainConsent?
            let asking = Task { agreed = await app.agreesToPayAgain(again, host: host) }
            await eventually("the user is asked, \(name)") { app.payAgainPrompt != nil }
            let promptId = try XCTUnwrap(app.payAgainPrompt?.id)

            try end(app, journal)

            await eventually("nothing is asked any more, \(name)") { app.payAgainPrompt == nil }
            XCTAssertFalse(app.answerPayAgain(true, for: promptId), name)
            await asking.value
            XCTAssertNil(agreed, name)
        }
    }

    @MainActor
    func testAnEarlierPaymentThatFailedLeavesTheQuestionAboutTheOther() async throws {
        let contact = try key(1)
        let journal = PaykitMethodJournal(store: PaykitMemoryJournalStore([openAttempt("a1", to: contact), openAttempt("a2", to: contact)]))
        let (app, host) = (AppViewModel(), host(canPayWithoutRequest: true, journal: journal))
        let again = try payAgain(contact, "a1", "a2")
        let asking = Task { _ = await app.agreesToPayAgain(again, host: host) }
        await eventually("the user is asked") { app.payAgainPrompt != nil }

        try journal.update("a1") { $0.state = .failed }
        try await Task.sleep(for: .milliseconds(50))

        XCTAssertNotNil(app.payAgainPrompt)
        try answer(app, false)
        await asking.value
    }

    @MainActor
    func testWhatTheUserAgreedToEndsWithTheLockAndTheIdentity() throws {
        let again = try payAgain(key(1), "a1")
        let ends: [@MainActor (AppViewModel) -> Void] = [
            { $0.noteAppLocked() }, { _ in ToastWindowManager.shared.removePaymentToasts() },
        ]
        for end in ends {
            let app = AppViewModel()
            var context = ContactPaymentContext(publicKey: "contact", destinations: [])
            context.payAgain = PaykitPayAgainConsent(again: agreed(again), isBeforeLock: app.lockCheck())
            XCTAssertEqual(context.askedPayAgain, agreed(again))

            end(app)
            app.noteAppUnlocked()

            XCTAssertEqual(context.askedPayAgain, again, "What was asked stays known")
        }
    }

    /// Another payment to the contact can be open by the time its details are looked up.
    @MainActor
    func testAContactIsLookedUpOnlyOnceTheUserAgreedToEveryOpenPayment() async throws {
        let contact = try key(1)
        let destinations = FakeDestinations([destination("btc-regtest-p2wpkh")], plans: plans)
        let journal = PaykitMethodJournal(store: PaykitMemoryJournalStore([openAttempt("a1", to: contact)]))
        let (app, host) = (AppViewModel(), host(destinations: destinations, canPayWithoutRequest: true, journal: journal))
        var found: (PaykitContactPayment, PaykitPayAgainConsent?)?
        let looking = Task {
            found = try await PaymentNavigationHelper.askingToPayAgain(in: app, host: host, isCurrent: { true }) { agreed in
                try await PaykitContactPayment.resolve(contact.publicKey, includesUsdt: false, agreed: agreed, host: host)
            }
        }
        let (first, both) = try (payAgain(contact, "a1"), payAgain(contact, "a1", "a2"))
        await eventually("the user is asked") { app.payAgainPrompt?.again == first }
        _ = try journal.begin(openAttempt("a2", to: contact))
        try answer(app, true)
        await eventually("the user is asked about both") { app.payAgainPrompt?.again == both }
        let asks = await destinations.contactAsks
        XCTAssertEqual(asks, 0)

        try answer(app, true)

        try await looking.value
        guard case .open = found?.0 else { return XCTFail("The contact can't be paid") }
        XCTAssertEqual(found?.1?.again, agreed(both))
        let paid = await destinations.paid.count
        XCTAssertEqual(paid, 0, "Only a swipe pays")
    }

    @MainActor
    func testAContactIsNotPaidOnceAnEarlierPaymentWentThroughDuringItsLookup() async throws {
        let contact = try key(1)
        let journal = PaykitMethodJournal(store: PaykitMemoryJournalStore([openAttempt("a1", to: contact)]))
        let (app, host) = (AppViewModel(), host(canPayWithoutRequest: true, journal: journal))
        let again = try payAgain(contact, "a1")
        var found: (PaykitContactPayment, PaykitPayAgainConsent?)?
        let looking = Task {
            found = try await PaymentNavigationHelper.askingToPayAgain(in: app, host: host, isCurrent: { true }) { agreed in
                guard agreed != nil else { return .earlierOpen(again) }
                try journal.update("a1") { $0.state = .paid }
                return .open([])
            }
        }
        await eventually("the user is asked") { app.payAgainPrompt != nil }

        try answer(app, true)

        try await looking.value
        XCTAssertNil(found)
    }

    @MainActor
    func testAReviewHeldBackAsksAndPaysWithItsNextSwipe() async throws {
        let contact = try key(1)
        let destinations = FakeDestinations([destination("btc-regtest-p2wpkh")], plans: plans)
        let journal = PaykitMethodJournal(store: PaykitMemoryJournalStore([openAttempt("a1", to: contact)]))
        let (app, host) = (AppViewModel(), host(destinations: destinations, canPayWithoutRequest: true, journal: journal))
        let context = ContactPaymentContext(publicKey: contact.publicKey, destinations: [destination("btc-regtest-p2wpkh")])
        XCTAssertTrue(app.claimContactPaymentContext(context))
        let earlier: PaykitEarlierPaymentOpen
        do {
            _ = try await PaykitSend(context: context, host: host).result(of: onchainPlan(), isShown: { true })
            return XCTFail("The contact was paid again")
        } catch let error as PaykitEarlierPaymentOpen {
            earlier = error
        }

        for goesOn in [false, true] {
            let asking = Task { await app.askToPayAgain(earlier, for: context, host: host) }
            await eventually("the user is asked") { app.payAgainPrompt != nil }
            try answer(app, goesOn)
            await asking.value
            XCTAssertEqual(app.contactPaymentContext?.askedPayAgain, goesOn ? agreed(earlier.again) : earlier.again)
        }
        let paid = await destinations.paid.count
        XCTAssertEqual(paid, 0)

        let reviewed = try XCTUnwrap(app.contactPaymentContext)
        _ = try await PaykitSend(context: reviewed, host: host).result(of: onchainPlan(), isShown: { true })
        let paidThen = await destinations.paid.count
        XCTAssertEqual(paidThen, 1)
    }

    /// Once while the review asks, and once after the user turned that down.
    @MainActor
    func testAReviewClosesOnceAPaymentItAskedAboutWentThrough() async throws {
        let contact = try key(1)
        let again = try payAgain(contact, "a1")
        for isAsking in [true, false] {
            let destinations = FakeDestinations([destination("btc-regtest-p2wpkh")], plans: plans)
            let journal = PaykitMethodJournal(store: PaykitMemoryJournalStore([openAttempt("a1", to: contact)]))
            let host = host(destinations: destinations, canPayWithoutRequest: true, journal: journal)
            let sheets = SheetViewModel()
            let app = AppViewModel(sheetViewModel: sheets, navigationViewModel: NavigationViewModel())
            let context = ContactPaymentContext(publicKey: contact.publicKey, destinations: [destination("btc-regtest-p2wpkh")])
            XCTAssertTrue(app.claimContactPaymentContext(context))
            sheets.showSheet(.send, data: SendConfig(view: .confirm))
            let asking = Task { await app.askToPayAgain(PaykitEarlierPaymentOpen(again: again), for: context, host: host) }
            await eventually("the user is asked") { app.payAgainPrompt != nil }

            if isAsking {
                try journal.update("a1") { $0.state = .paid }
                await asking.value
            } else {
                try answer(app, false)
                await asking.value
                XCTAssertNotNil(sheets.activeSheetConfiguration)
                try journal.update("a1") { $0.state = .paid }
                let reviewed = try XCTUnwrap(app.contactPaymentContext)
                do {
                    _ = try await PaykitSend(context: reviewed, host: host).result(of: onchainPlan(), isShown: { true })
                    XCTFail("The contact was paid again")
                } catch let over as PaykitEarlierPaymentOpen {
                    await app.askToPayAgain(over, for: reviewed, host: host)
                }
            }

            XCTAssertNil(app.payAgainPrompt, "\(isAsking)")
            XCTAssertNil(sheets.activeSheetConfiguration, "\(isAsking)")
            let paid = await destinations.paid.count
            XCTAssertEqual(paid, 0, "\(isAsking)")
        }
    }

    @MainActor
    func testASendBesideAnEarlierPaymentClosesOnlyOnceThatWentThrough() throws {
        let contact = try key(1)
        for end in [PaykitMethodAttempt.State.submitting, .failed, .paid] {
            var attempt = openAttempt("a1", to: contact)
            attempt.state = end
            journalStore = PaykitMemoryJournalStore([attempt])
            let sheets = SheetViewModel()
            let app = AppViewModel(sheetViewModel: sheets, navigationViewModel: NavigationViewModel())
            var context = ContactPaymentContext(publicKey: contact.publicKey, destinations: [])
            context.payAgain = try PaykitPayAgainConsent(again: payAgain(contact, "a1"), isBeforeLock: app.lockCheck())
            XCTAssertTrue(app.claimContactPaymentContext(context))
            sheets.showSheet(.send, data: SendConfig(view: .confirm))

            XCTAssertEqual(app.leavePayingAgain(host: host(canPayWithoutRequest: true)), end == .paid)

            XCTAssertEqual(sheets.activeSheetConfiguration == nil, end == .paid, "\(end)")
        }
    }

    func testAnOpenPaymentOfARequestOrToNobodyNamedHoldsBackNoPaymentToTheContact() throws {
        let contact = try key(1)
        var request = openAttempt("a1", to: contact)
        request.paysFor = "request"
        var older = openAttempt("a2", to: contact)
        older.payee = nil
        journalStore = PaykitMemoryJournalStore([request, older])

        XCTAssertNil(host(canPayWithoutRequest: true).contactHold(contact.publicKey))
    }

    func testTheOpenPaymentsThatLeftOnTheNodeAreShownButNoneThatEndedOrIsStillBeingSent() async throws {
        let contact = try key(1)
        let changes: [(name: String, change: (inout PaykitMethodAttempt) -> Void)] = [
            ("node", { _ in }), ("request", { $0.paysFor = "request" }), ("spark", { $0.lightningSentOn = .spark }),
            ("never sent", { $0.lightningSentOn = nil }), ("paid", { $0.state = .paid }), ("failed", { $0.state = .failed }),
            ("sending", { _ in }),
        ]
        let journal = PaykitMethodJournal(store: PaykitMemoryJournalStore(changes.map { name, change in
            var attempt = openAttempt(name, to: contact)
            change(&attempt)
            return attempt
        }))
        journal.payStarted("sending")

        await host(journal: journal).showOpenPayments()

        let shown = await effects.shownOpen
        XCTAssertEqual(shown, ["node", "request"])
    }

    @MainActor
    func testAContactIsntPaidOnceAnotherIdentitysWalletOpenedMeanwhile() async throws {
        let contact = try key(1)
        let shown = destination("btc-regtest-p2wpkh")
        let destinations = FakeDestinations([shown], plans: plans)
        let opened = FakeWallet(plans: plans, orders: orders)
        try await opened.set(identity: key(2).bytes)
        let host = host(destinations: destinations, canPayWithoutRequest: true, openWallet: { opened })

        do {
            _ = try await host.payContact(contact.publicKey, plan: PaykitPaymentPlan(rail: .onchain, amountSats: 1500, destination: shown))
            XCTFail("The contact was paid by another identity")
        } catch PaykitRequestsError.walletUnavailable {}
        let paid = await destinations.paid.count
        XCTAssertEqual(paid, 0)
    }

    func testAnEarlierFailureCountsAsPaidAgainWhileALaterPaymentOfItsInvoiceMayBeOutOnTheNode() throws {
        let contact = try key(1)
        let changes: [(name: String, change: (inout PaykitMethodAttempt) -> Void)] = [
            ("0A", { _ in }), ("0b", { $0.nodeRecordMsBefore = 0 }), ("0c", { $0.nodeRecordMsBefore = nil }),
            ("0d", { $0.lightningSentOn = .spark }), ("0e", { $0.state = .failed }), ("0f", { _ in }),
        ]
        let journal = PaykitMethodJournal(store: PaykitMemoryJournalStore(changes.map { name, change in
            var attempt = openAttempt(name, to: contact)
            (attempt.paymentHash, attempt.nodeRecordMsBefore) = (name, 7000)
            change(&attempt)
            return attempt
        }))
        journal.payStarted("0f")

        XCTAssertEqual(journal.paymentsMadeAgain().mapValues(\.attemptId), ["0a": "0A"])
    }

    /// The screen that paid can be gone by then, and nothing else tells of the payment before.
    @MainActor
    func testAContactIsPaidAgainOnlyOnceTheNoteOfAnUnansweredPaymentIsKept() async throws {
        let contact = try key(1)
        for isWritable in [true, false] {
            (ledger, effects, wallet) = (PaykitMemoryLedger(), FakeEffects(), FakeWallet(plans: plans, orders: orders))
            let (effects, wallet) = try (XCTUnwrap(effects), XCTUnwrap(wallet))
            let unanswered = WalletError.OutcomeUnknown(failure: PaykitFakeFailure(code: "transport_no_answer", refusal: nil))
            let destinations = FakeDestinations([destination("btc-regtest-p2wpkh")], plans: plans)
            await destinations.set(answer: .success(PaymentResult(decision: .error(error: unanswered), publicFailures: [])))
            await destinations.set(begins: "a1")
            journalStore = PaykitMemoryJournalStore([lightningAttempt("a1", paymentHash: "abcd")])
            let host = host(destinations: destinations, canPayWithoutRequest: true)
            let plan = try await reviewedPlan(contact, host)
            await effects.set(canWriteWarnings: isWritable)
            await wallet.holdPayments()
            let other = Task { try await host.handleOutcomes([.failed(attemptId: "other", reason: "no route")], wallet: wallet) }
            await eventually("another outcome is being handled") { await wallet.paymentsReads > 0 }

            let answer = try await host.payContact(contact.publicKey, plan: plan).result

            XCTAssertEqual(answer, .unknown)
            if !isWritable {
                await wallet.releasePayments()
                await eventually("the note is tried again") { await effects.failedWarnings > 2 }
            }
            XCTAssertEqual(host.contactHold(contact.publicKey), .underWay, "writable: \(isWritable)")
            do {
                _ = try await host.payContact(contact.publicKey, plan: plan)
                XCTFail("The contact was paid again, writable: \(isWritable)")
            } catch {
                XCTAssertEqual(sendFailureMessage(for: error), t("usdt__error_pending"))
            }

            await effects.set(canWriteWarnings: true)
            await wallet.releasePayments()
            try await other.value
            await eventually("the contact can be paid again") { host.contactHold(contact.publicKey) == nil }
            let noted = await effects.unanswered
            XCTAssertEqual(noted, [nil], "writable: \(isWritable)")
            let next = try await reviewedPlan(contact, host)
            XCTAssertEqual(next.destination?.earlierPayments, 1)
        }
    }

    @MainActor
    func testAContactIsPaidAgainOnceTheOutcomeOfAPaymentWhoseNoteCouldntBeKeptIsKnown() async throws {
        let contact = try key(1)
        let unanswered = WalletError.OutcomeUnknown(failure: PaykitFakeFailure(code: "transport_no_answer", refusal: nil))
        let destinations = FakeDestinations([destination("btc-regtest-p2wpkh")], plans: plans)
        await destinations.set(answer: .success(PaymentResult(decision: .error(error: unanswered), publicFailures: [])))
        await destinations.set(begins: "a1")
        journalStore = PaykitMemoryJournalStore([lightningAttempt("a1", paymentHash: "abcd")])
        let host = host(destinations: destinations, canPayWithoutRequest: true)
        let plan = try await reviewedPlan(contact, host)
        await effects.set(canWriteWarnings: false)
        _ = try await PaykitDispatchWait.$isShown.withValue({ false }) { try await host.payContact(contact.publicKey, plan: plan) }
        XCTAssertEqual(host.contactHold(contact.publicKey), .underWay)

        try await host.handleOutcomes([.failed(attemptId: "a1", reason: "no route")], wallet: wallet)

        await eventually("the contact can be paid again") { host.contactHold(contact.publicKey) == nil }
        let noted = await effects.unanswered
        XCTAssertEqual(noted, [], "What came of it is known")
    }

    /// Has a payment to `contact` get no answer while its note can't be kept, then runs `change` and lets the note be tried again.
    @MainActor
    private func leaveUnnoted(
        _ contact: Key, openWallet: (@Sendable () async -> PaykitRequestsWallet?)? = nil, _ change: (PaykitMethodJournal) throws -> Void
    ) async throws -> PaykitWalletRequests {
        let unanswered = WalletError.OutcomeUnknown(failure: PaykitFakeFailure(code: "transport_no_answer", refusal: nil))
        let destinations = FakeDestinations([destination("btc-regtest-p2wpkh")], plans: plans)
        await destinations.set(answer: .success(PaymentResult(decision: .error(error: unanswered), publicFailures: [])))
        await destinations.set(begins: "a1")
        let journal = PaykitMethodJournal(store: PaykitMemoryJournalStore([lightningAttempt("a1", paymentHash: "abcd")]))
        let (pauses, end) = AsyncStream<Void>.makeStream()
        let host = host(
            warningPause: { for await _ in pauses.prefix(1) {} }, destinations: destinations, canPayWithoutRequest: true,
            openWallet: openWallet, journal: journal
        )
        let plan = try await reviewedPlan(contact, host)
        await effects.set(canWriteWarnings: false)
        let answer = try await PaykitDispatchWait.$isShown.withValue({ false }) { try await host.payContact(contact.publicKey, plan: plan) }
        XCTAssertEqual(answer.result, .unknown)
        XCTAssertEqual(host.contactHold(contact.publicKey), .underWay)

        try change(journal)
        await effects.set(canWriteWarnings: true)
        end.yield()
        return host
    }

    /// The next wallet can be another identity's, which keeps its notes in the same place.
    @MainActor
    func testTheNoteOfAnUnansweredPaymentIsNotTriedAgainOnceItsWalletClosed() async throws {
        let contact = try key(1)
        for next in [nil, FakeWallet(plans: plans, orders: orders)] {
            let open = OSAllocatedUnfairLock<FakeWallet?>(initialState: wallet)
            let host = try await leaveUnnoted(contact, openWallet: { open.withLock { $0 } }) { _ in open.withLock { $0 = next } }

            await eventually("it is over") { host.contactHold(contact.publicKey) == nil }
            let noted = await effects.unanswered
            XCTAssertEqual(noted, [], "another one opened: \(next != nil)")
        }
    }

    @MainActor
    func testTheNoteOfAnUnansweredPaymentIsNotTriedAgainOnceTheMethodKnowsHowItEnded() async throws {
        let contact = try key(1)
        for state in [PaykitMethodAttempt.State.paid, .failed] {
            let host = try await leaveUnnoted(contact) { try $0.update("a1") { $0.state = state } }

            await eventually("the contact can be paid again") { host.contactHold(contact.publicKey) == nil }
            let noted = await effects.unanswered
            XCTAssertEqual(noted, [], "\(state)")
        }
    }

    /// A payment to a contact whose review closes before Paykit answers: it isn't answered, and the contact isn't paid again, until
    /// the outcome ahead of it and then its own are recorded.
    @MainActor
    private func assertAClosedReviewKeepsItsContact(answeredBy decision: PaymentDecision, as result: PaykitPayResult) async throws {
        let contact = try key(1)
        let destinations = FakeDestinations([destination("btc-regtest-p2wpkh")], plans: plans)
        await destinations.set(answer: .success(PaymentResult(decision: decision, publicFailures: [])))
        await destinations.set(begins: "a1")
        let (held, answering) = AsyncStream<Void>.makeStream()
        await destinations.set(beforeFirstAnswer: { for await _ in held {} })
        journalStore = PaykitMemoryJournalStore([lightningAttempt("a1", paymentHash: "abcd")])
        let host = host(destinations: destinations, canPayWithoutRequest: true)
        let plan = try await reviewedPlan(contact, host)
        let isOpen = OSAllocatedUnfairLock(initialState: true)

        var answer: PaykitPayResult?
        let payment = Task {
            answer = try await PaykitDispatchWait.$isShown.withValue({ isOpen.withLock { $0 } }) {
                try await host.payContact(contact.publicKey, plan: plan)
            }.result
        }
        await eventually("Paykit is asked to pay") { await destinations.paid.count == 1 }
        isOpen.withLock { $0 = false }
        await wallet.holdPayments()
        let reads = await wallet.paymentsReads
        let other = Task { try await host.handleOutcomes([.failed(attemptId: "other", reason: "no route")], wallet: wallet) }
        await eventually("another outcome is being handled") { await self.wallet.paymentsReads > reads }
        answering.finish()
        try await Task.sleep(for: .milliseconds(100))

        XCTAssertNil(answer, "Nobody sees this payment, so it is answered once it is recorded")
        do {
            _ = try await host.payContact(contact.publicKey, plan: plan)
            XCTFail("The contact was paid again")
        } catch {
            XCTAssertTrue(error is PaykitSendRefused, "\(error)")
        }

        await wallet.releasePayments()
        try await payment.value
        try await other.value
        await host.outcomesHandled()
        XCTAssertEqual(answer, result)
    }

    func testAFailedPaymentWhoseAttemptCouldntBeReadCanBePaidAgain() async throws {
        let request = try oneTime(payee: key(1).bytes)
        let unclear = WalletError.OutcomeUnknown(failure: PaykitFakeFailure(code: "outcome_unknown", refusal: nil))
        await wallet.set(requests: [request])
        await wallet.set(begins: "a1")
        await wallet.set(payResult: PaymentResult(decision: .error(error: unclear), publicFailures: []))
        journalStore = PaykitMemoryJournalStore([lightningAttempt("a1", paymentHash: "abcd")])
        let host = host()

        await wallet.holdPay()
        let payment = Task { try await host.pay(request.id, plan: self.lightningPlan) }
        while await !wallet.isPaying {
            await Task.yield()
        }
        journalStore.breakStore()
        await wallet.endPay()
        _ = try await payment.value
        journalStore.repairStore()
        XCTAssertEqual(host.requestsBeingPaid, [PaykitIncomingRequest.ID(request: request.id)])
        try await host.handleOutcomes([.failed(attemptId: "a1", reason: "no route")], wallet: wallet)

        XCTAssertEqual(host.requestsBeingPaid, [])
    }

    func testARefusedPaymentLeavesTheRequestPayable() async throws {
        let request = try oneTime(payee: key(1).bytes)
        await wallet.set(requests: [request])
        await wallet.set(payResult: refusing(PaykitFakeRefusal(.attemptFailed)))
        let host = host()

        _ = try await host.pay(request.id, plan: lightningPlan)

        let requests = try await host.incomingRequests()
        XCTAssertEqual(requests.map(\.status), [.payable])
        XCTAssertEqual(host.requestsBeingPaid, [])
    }

    func testARequestOfANewStoreIsntHeldBackByAPaymentOfTheOneBefore() async throws {
        let request = try oneTime(payee: key(1).bytes)
        await wallet.set(requests: [request])
        let host = host()
        _ = try await host.pay(request.id, plan: lightningPlan)
        let paid = try await host.incomingRequests()
        XCTAssertEqual(paid.map(\.status), [.beingPaid])

        host.storeRemoved()

        let listedAnew = try await host.incomingRequests()
        XCTAssertEqual(listedAnew.map(\.status), [.payable])
        XCTAssertEqual(host.requestsBeingPaid, [])
    }

    private var noChecks: PaykitPaymentChecks {
        PaykitPaymentChecks(url: FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).json"))
    }

    @MainActor
    private func waitUntil(_ condition: () async -> Bool, line: UInt = #line) async throws {
        for _ in 0 ..< 300 {
            if await condition() {
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("What was waited for never came", line: line)
    }

    // MARK: A request that ends while its payment is prepared

    func testARequestThatEndsWhileItsPaymentIsPreparedStopsThePayment() async throws {
        let wallet = try XCTUnwrap(wallet)
        let seller = try key(5)
        let open = request(from: seller.bytes)
        var divergent = open
        divergent.divergent = true
        let receipt = Receipt(
            record: Data([1]), payee: seller.bytes, requestHash: nil, period: nil, attemptId: "a1", messageId: "m1", acceptedAtMs: nil,
            paymentReference: nil, metadataJson: nil
        )
        let endings: [(String, (PaykitWalletRequests) async throws -> Void)] = [
            ("cancelled", { [self] host in
                await wallet.set(requests: [request(from: seller.bytes, status: .cancelled)])
                await host.showRead(of: wallet)
            }),
            ("declined in another app", { [self] host in
                await wallet.set(requests: [request(from: seller.bytes, status: .rejected)])
                await host.showRead(of: wallet)
            }),
            ("paid with another wallet", { [self] host in
                await wallet.set(requests: [request(from: seller.bytes, status: .paid)])
                await host.showRead(of: wallet)
            }),
            ("receipted", { [self] host in
                await wallet.set(requests: [request(from: seller.bytes, receipt: receipt)])
                await host.showRead(of: wallet)
            }),
            ("declined here", { host in try await host.decline(open.id) }),
            ("blocked", { host in
                await wallet.set(blocked: [seller.bytes])
                await host.showRead(of: wallet)
            }),
            ("divergent", { [divergent] host in
                await wallet.set(requests: [divergent])
                await host.showRead(of: wallet)
            }),
        ]

        for (name, end) in endings {
            await wallet.set(requests: [open])
            await wallet.set(blocked: [])
            let host = host()
            _ = try await host.pay(open.id, plan: lightningPlan)
            let staged = await wallet.payCalls.last?.stagedPlan
            let reviewed = try XCTUnwrap(staged?.request, name)

            await host.showRead(of: wallet)
            XCTAssertNil(reviewed.refusal, "\(name): still open")
            await wallet.set(requests: [request(from: seller.bytes, status: .beingPaidHere)])
            await host.showRead(of: wallet)
            XCTAssertNil(reviewed.refusal, "\(name): its own payment never ends it")
            try await end(host)
            XCTAssertEqual(reviewed.refusal, .requestClosed, name)
        }
    }

    /// The payment of another request reads the feed too, right before it goes out.
    func testAPaymentBeingPreparedStopsOnceAnotherOnesReadBringsTheEndOfItsRequest() async throws {
        let wallet = try XCTUnwrap(wallet)
        let (seller, other) = try (key(5), oneTime(payee: key(6).bytes))
        await wallet.set(requests: [request(from: seller.bytes), other])
        let host = host()
        let incoming = try await host.incomingRequests()
        let reviewed = try host.review(XCTUnwrap(incoming.first { $0.requestId.payee == seller.bytes }))
        let cancelled = request(from: seller.bytes, status: .cancelled)
        await wallet.set(duringCatchUp: { await wallet.set(requests: [cancelled, other]) })

        let paid = try await host.pay(other.id, plan: lightningPlan).result

        XCTAssertEqual(paid, .outcome(.pending(attemptId: "a1")))
        XCTAssertEqual(reviewed.refusal, .requestClosed)
    }

    /// A request sent without an answer reads the feed too, to look it up there.
    func testAPaymentBeingPreparedStopsOnceTheReadForASentRequestBringsTheEndOfItsRequest() async throws {
        let wallet = try XCTUnwrap(wallet)
        let (seller, payer) = try (key(5), key(2).publicKey)
        await wallet.set(requests: [request(from: seller.bytes)])
        let host = host()
        let incoming = try await host.incomingRequests()
        let reviewed = try host.review(XCTUnwrap(incoming.first))
        let cancelled = request(from: seller.bytes, status: .cancelled)
        await wallet.set(duringCatchUp: { await wallet.set(requests: [cancelled]) })
        await wallet.set(sendResult: .failure(WalletError.OutcomeUnknown(failure: PaykitFakeFailure(code: "maybe_sent"))))

        _ = try? await host.sendRequest(to: payer, sats: 1500, note: "", expiresAt: nil, endpoints: Self.ownEndpoints)

        XCTAssertEqual(reviewed.refusal, .requestClosed)
    }

    func testAPaymentGoesOutThoughWhatItsReadEndedCantBeLookedUp() async throws {
        let seller = try key(5)
        await wallet.set(requests: [request(from: seller.bytes)])
        let host = host()
        let incoming = try await host.incomingRequests()
        let reviewed = try host.review(XCTUnwrap(incoming.first))
        await wallet.set(duringCatchUp: { PaykitWalletReads.shared.expire() })
        await wallet.set(blockedError: URLError(.timedOut))

        let paid = try await host.pay(request(from: seller.bytes).id, plan: lightningPlan).result

        XCTAssertEqual(paid, .outcome(.pending(attemptId: "a1")))
        XCTAssertNil(reviewed.refusal)
    }

    func testAPaymentDeadlineThatPassesWhileTheSendWaitsStopsThePayment() async throws {
        let seller = try key(5)
        let (deadline, later): (UInt64, UInt64) = (2_000_000_000_000, 2_000_000_060_000)
        // The proposal's expiry and the payment deadline, of which the earlier one counts.
        let ends: [(expiry: UInt64?, deadline: UInt64?)] = [(nil, deadline), (later, deadline), (deadline, later), (deadline, nil)]
        for end in ends {
            let request = OneTimeRequest(
                id: RequestId(payee: seller.bytes, requestHash: Data(repeating: 1, count: 32)), record: Data([1]),
                amount: PaykitBitcoin.amount(sats: 1500), paymentReference: "Coffee", label: nil, proposalExpiresAtMs: end.expiry,
                paymentDeadlineMs: end.deadline, status: .open, held: nil, manualOnly: true, divergent: false, receipt: nil
            )
            await wallet.set(requests: [request])
            let clock = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 2_000_000_000))
            let sends = OSAllocatedUnfairLock(initialState: [Bool]())
            let plans = try XCTUnwrap(plans)
            await wallet.set(beforePaying: {
                let check = PaykitRailCancellation.$request.withValue(plans.current?.request) { PaykitRailCancellation.submissionCheck() }
                for passed in [0, 0.001] {
                    clock.withLock { $0 = Date(timeIntervalSince1970: 2_000_000_000 + passed) }
                    let goesOut = (try? check()) != nil
                    sends.withLock { $0.append(goesOut) }
                }
            })

            _ = try await host(now: { clock.withLock { $0 } }).pay(request.id, plan: lightningPlan)

            XCTAssertEqual(sends.withLock { $0 }, [true, false], "\(end)")
            let shown = PaykitIncomingRequest(request, payee: seller.publicKey)
            XCTAssertEqual(shown.expiresAt, Date(timeIntervalSince1970: 2_000_000_000), "\(end)")
            XCTAssertEqual(shown.shown(beingPaid: [], at: Date(timeIntervalSince1970: 2_000_000_001)).status, .expired, "\(end)")
        }
    }

    func testARequestThatEndsBeforeItsPaymentIsSentAgainStopsThat() async throws {
        let seller = try key(5)
        let open = request(from: seller.bytes)
        let cancelled = request(from: seller.bytes, status: .cancelled)
        let subscription = try recurring(status: .subscribed, payee: key(6).bytes, acceptedAt: startMs)
        try await XCTUnwrap(wallet).set(requests: [open])
        try await XCTUnwrap(wallet).set(recurring: [subscription])
        let host = host(now: { [startMs] in Date(paykitMs: startMs + 1000) })
        let incoming = try await host.incomingRequests()
        let oneTime = try XCTUnwrap(incoming.first { $0.period == nil })
        let period = try XCTUnwrap(incoming.first { $0.period != nil })
        // Whether the one-time request and the period can still be paid after a read of the feed.
        let reads: [(name: String, isOpen: [Bool], read: (FakeWallet) async -> Void)] = [
            ("cancelled", [false, true], { await $0.set(requests: [cancelled]) }),
            ("cancelled, no subscription can be read", [false, false], {
                await $0.set(requests: [cancelled])
                await $0.set(recurringError: URLError(.timedOut))
            }),
            ("another record can't be read", [true, true], { await $0.set(requestsLeftOut: 1) }),
            ("the request's record can't be read", [false, true], { await $0.set(requests: []) }),
            ("no request can be read", [false, true], { await $0.set(requestsError: URLError(.timedOut)) }),
            ("the subscription's record can't be read", [true, false], { await $0.set(recurring: []) }),
        ]

        for (name, isOpen, read) in reads {
            let wallet = try FakeWallet(plans: XCTUnwrap(plans), orders: XCTUnwrap(orders))
            await wallet.set(requests: [open])
            await wallet.set(recurring: [subscription])
            let reviewed = [host.review(oneTime), host.review(period)]
            XCTAssertEqual(reviewed.map(\.refusal), [nil, nil], name)

            await read(wallet)
            await host.showRead(of: wallet)

            let refusals: [PaykitPaymentRefusal?] = isOpen.map { $0 ? nil : .requestClosed }
            XCTAssertEqual(reviewed.map(\.refusal), refusals, name)
        }
    }

    func testADismissedRequestsPaymentStopsBeforePaykitTookTheDismissal() async throws {
        let seller = try key(5)
        await wallet.set(requests: [request(from: seller.bytes)])
        await wallet.set(rejectError: .RetryLater(failure: PaykitFakeFailure(code: "not_now")))
        let host = host()
        let incoming = try await host.incomingRequests()
        let reviewed = try host.review(XCTUnwrap(incoming.first))

        do {
            try await host.decline(XCTUnwrap(incoming.first).requestId)
            XCTFail("A dismissal Paykit didn't take is told")
        } catch is WalletError {}

        XCTAssertEqual(reviewed.refusal, .requestClosed)
    }

    func testAnotherRequestsEndLeavesThePaymentAlone() async throws {
        let wallet = try XCTUnwrap(wallet)
        let (seller, other) = try (key(5), key(6))
        await wallet.set(requests: [request(from: seller.bytes), request(from: other.bytes)])
        let host = host()
        _ = try await host.pay(request(from: seller.bytes).id, plan: lightningPlan)
        let staged = await wallet.payCalls.last?.stagedPlan
        let reviewed = try XCTUnwrap(staged?.request)

        await wallet.set(requests: [request(from: seller.bytes), request(from: other.bytes, status: .cancelled)])
        await wallet.set(blocked: [other.bytes])
        await host.showRead(of: wallet)

        XCTAssertNil(reviewed.refusal)
    }

    /// A request whose proposal stays open for as long as these tests exist.
    private func request(from payee: Data, status: OneTimeRequestStatus = .open, receipt: Receipt? = nil) -> OneTimeRequest {
        OneTimeRequest(
            id: RequestId(payee: payee, requestHash: Data(repeating: 2, count: 32)), record: Data([3]),
            amount: PaykitBitcoin.amount(sats: 1500), paymentReference: "Coffee", label: nil,
            proposalExpiresAtMs: 4_000_000_000_000, status: status, held: nil, manualOnly: true, divergent: false, receipt: receipt
        )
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
        for isToAnotherContact in [false, true] {
            var first = PaykitPaymentPlan.spending(sats: 100, onchainFeeCapSats: nil)
            var second = PaykitPaymentPlan(rail: .onchain, amountSats: 200, satsPerVbyte: 5)
            (first.payee, second.payee) = try (key(1).bytes, key(isToAnotherContact ? 2 : 1).bytes)
            let plans = try XCTUnwrap(plans)
            let (started, firstStarted) = AsyncStream.makeStream(of: Void.self)
            let (release, releaseFirst) = AsyncStream.makeStream(of: Void.self)
            let paying = Task { [first] in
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
            let waiting = Task { [second] in try await plans.during(second) { paid.withLock { $0 = true } } }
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
            XCTAssertTrue(plans.isIdle, "Nothing is kept of either contact")
        }
    }

    func testAPaymentAndAPreviewGoOnWhileOneToAnotherContactWaitsForItsAnswer() async throws {
        let plans = try XCTUnwrap(plans)
        var (first, second) = (lightningPlan, lightningPlan)
        (first.payee, second.payee) = try (key(1).bytes, key(2).bytes)
        let preview = PaykitPreview(paysFor: "request")
        let (unanswered, answer) = AsyncStream<Void>.makeStream()
        let began = OSAllocatedUnfairLock(initialState: [String]())
        let calls = OSAllocatedUnfairLock(initialState: [String]())
        func pay(_ plan: PaykitPaymentPlan, as name: String) -> Task<Void, Error> {
            Task {
                try await plans.during(plan, hasBegun: { id in began.withLock { $0.append(id) } }) {
                    calls.withLock { $0.append(name) }
                    XCTAssertEqual(plans.current, plan, name)
                    plans.began(attemptId: name)
                    if name == "first" {
                        for await _ in unanswered {}
                    }
                }
            }
        }

        let paying = pay(first, as: "first")
        await eventually("the first payment began") { began.withLock { $0 } == ["first"] }
        let payingAgain = pay(first, as: "again")
        let payingOther = pay(second, as: "other")
        await eventually("the other contact is paid") { began.withLock { $0 } == ["first", "other"] }
        let previewed = Task { try await plans.previewing(preview) { calls.withLock { $0.append("preview, \(plans.preview == preview)") } } }
        await eventually("a payment is previewed") { calls.withLock { $0.last } == "preview, true" }
        XCTAssertEqual(calls.withLock { $0 }, ["first", "other", "preview, true"], "The same contact waits")

        answer.finish()
        for payment in [paying, payingAgain, payingOther, previewed] {
            try await payment.value
        }
        XCTAssertEqual(began.withLock { $0 }, ["first", "other", "again"])
        XCTAssertTrue(plans.isIdle, "Nothing is kept of either contact")
    }

    func testClosingTheSheetWhilePayingKeepsTheChosenBalanceAndFeeLimit() async throws {
        let suiteName = "PaykitWalletRequestsTests-\(UUID().uuidString)"
        let balances = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { balances.removePersistentDomain(forName: suiteName) }
        balances.set(100_000, forKey: PaykitLivePaymentRails.lightningSendableKey)
        balances.set(100_000, forKey: PaykitLivePaymentRails.onchainSendableKey)
        let method = PaykitWalletPaymentMethod(
            rails: PaykitLivePaymentRails(balances: balances, plans: plans, isNodeOn: { true }),
            journal: PaykitMethodJournal(store: journalStore)
        )
        let candidates = [
            EndpointCandidate(id: 1, identifier: PaykitBitcoin.lightningLnurl, payload: "lnurl1xyz"),
            EndpointCandidate(id: 2, identifier: "btc-regtest-p2wpkh", payload: "bcrt1q6rhpng9evdsfnn833a4f4vej0asu6dk5srld6x"),
        ]
        let choices: [(plan: PaykitPaymentPlan, endpoint: UInt32)] = [
            (named(.spending(sats: 1500, onchainFeeCapSats: nil)), 1),
            (named(PaykitPaymentPlan(rail: .onchain, amountSats: 1500, satsPerVbyte: 5, savingsFeeCapSats: 700)), 2),
            (named(PaykitPaymentPlan(rail: .onchain, amountSats: 1500, viaSpending: true, spendingFeeCapSats: 300)), 2),
        ]

        for choice in choices {
            let (started, start) = AsyncStream.makeStream(of: Void.self)
            let release = OSAllocatedUnfairLock<CheckedContinuation<Void, Never>?>(initialState: nil)
            let selected = OSAllocatedUnfairLock<[UInt32]?>(initialState: nil)
            await wallet.set(beforePaying: {
                await withCheckedContinuation { continuation in
                    release.withLock { $0 = continuation }
                    start.yield()
                }
                let selection = try? method.selectEndpoints(candidates: candidates, requestedAmount: PaykitBitcoin.amount(sats: 1500))
                selected.withLock { $0 = selection?.payable }
            })
            let host = host()
            let paying = Task { try await host.pay(requestId, plan: choice.plan) }
            for await _ in started {
                break
            }

            paying.cancel()
            release.withLock { $0 }?.resume()
            _ = try await paying.value

            let calls = await wallet.payCalls
            var reviewed = choice.plan
            reviewed.paysFor = requestId.requestHash.hex
            reviewed.payee = requestId.payee
            reviewed.request = try XCTUnwrap(calls.last?.stagedPlan?.request)
            XCTAssertEqual(calls.last?.stagedPlan, reviewed)
            XCTAssertEqual(selected.withLock { $0 }, [choice.endpoint])
        }
        XCTAssertNil(plans.current)
    }

    // MARK: Destinations

    /// Shows destinations as Paykit does: every one that can be paid, each with what the user must have seen before.
    private actor FakeDestinations: PaykitDestinationWallet {
        private(set) var asked: [PaymentOptions] = []
        private(set) var amounts: [Amount] = []
        private(set) var paid: [(payee: Data, amount: Amount, options: PaymentOptions)] = []
        private(set) var previews: [PaykitPreview?] = []
        private(set) var hadPlan = false
        private var destinations: [PaykitDestination]
        /// What anyone finds of the payee. As in Paykit, shown only where the call takes public endpoints, and then alone.
        private let publicDestinations: [PaykitDestination]
        private let plans: PaykitPaymentPlans

        init(_ destinations: [PaykitDestination], publicDestinations: [PaykitDestination] = [], plans: PaykitPaymentPlans) {
            self.destinations = destinations
            self.publicDestinations = publicDestinations
            self.plans = plans
        }

        /// What the payee lists from now on.
        func set(destinations: [PaykitDestination]) {
            self.destinations = destinations
        }

        /// How a payment that names a listed destination ends.
        private var answer: Result<PaymentResult, Error> = .success(
            PaymentResult(decision: .outcome(outcome: .pending(attemptId: "a1")), publicFailures: [])
        )

        func set(answer: Result<PaymentResult, Error>) {
            self.answer = answer
        }

        private var begins: String?

        /// The payment method begins `attemptId` for the next payments.
        func set(begins attemptId: String?) {
            begins = attemptId
        }

        /// Runs before the first payment gets its answer.
        private var beforeFirstAnswer: (@Sendable () async -> Void)?

        func set(beforeFirstAnswer: @escaping @Sendable () async -> Void) {
            self.beforeFirstAnswer = beforeFirstAnswer
        }

        func requestDestinationPreview(id _: RequestId, options: PaymentOptions) async throws -> [ShownDestination] {
            try preview(options)
        }

        private(set) var periods: [(id: RequestId, period: BillingPeriod)] = []
        /// Runs before a period's destinations are told.
        private var beforePeriod: (@Sendable () async -> Void)?

        func set(beforePeriod: @escaping @Sendable () async -> Void) {
            self.beforePeriod = beforePeriod
        }

        func periodDestinationPreview(id: RequestId, period: BillingPeriod, options: PaymentOptions) async throws -> [ShownDestination] {
            await beforePeriod?()
            periods.append((id, period))
            return try preview(options)
        }

        /// Why the payee's own details can't be used from now on.
        private var privateRefusal: WalletError?

        func refusePrivate(_ refusal: WalletError?) {
            privateRefusal = refusal
        }

        private(set) var contactAsks = 0
        /// Runs before a contact's destinations are told.
        private var beforeContact: (@Sendable () async -> Void)?

        func set(beforeContact: @escaping @Sendable () async -> Void) {
            self.beforeContact = beforeContact
        }

        func contactDestinationPreview(payee _: Data, amount: Amount, options: PaymentOptions) async throws -> [ShownDestination] {
            contactAsks += 1
            await beforeContact?()
            amounts.append(amount)
            if let privateRefusal, !options.publicEndpointsConfirmed {
                throw privateRefusal
            }
            return try preview(options)
        }

        private var doubt: PaykitFakeRefusal?

        /// An earlier payment may have been made, which holds a payment until exactly `doubt` is confirmed.
        func set(doubt: PaykitFakeRefusal?) {
            self.doubt = doubt
        }

        private var unjudged: WalletError?

        /// What Paykit still has to do before it judges any payment.
        func set(unjudged: WalletError?) {
            self.unjudged = unjudged
        }

        /// As in Paykit, refused when nothing can be paid.
        private func preview(_ options: PaymentOptions) throws -> [ShownDestination] {
            asked.append(options)
            previews.append(plans.preview)
            hadPlan = hadPlan || plans.current != nil
            if let unjudged {
                throw unjudged
            }
            if let doubt, !options.confirmedRefusals.contains(where: { $0 === doubt }) {
                throw WalletError.NeedsUser(failure: PaykitFakeFailure(code: "may_be_paid", refusal: doubt))
            }
            let shown = options.publicEndpointsConfirmed && !publicDestinations.isEmpty ? publicDestinations : destinations
            guard !shown.isEmpty else {
                throw publicDestinations.isEmpty ? WalletError.NotSent(failure: PaykitFakeFailure(code: "no_destination"))
                    : .RetryLater(failure: PaykitFakeFailure(code: "waiting_for_list"))
            }
            return shown.map {
                ShownDestination(
                    appId: $0.appId, identifier: $0.endpoint, payload: $0.payload, payloadHash: $0.payloadHash, amount: $0.amount,
                    confirmations: $0.confirmations
                )
            }
        }

        func payWithoutRequest(payee: Data, amount: Amount, options: PaymentOptions) async throws -> PaymentResult {
            if let privateRefusal, !options.publicEndpointsConfirmed {
                return PaymentResult(decision: .error(error: privateRefusal), publicFailures: [])
            }
            let isListed = destinations.contains {
                $0.endpoint == options.endpoint && $0.payloadHash == options.expectedPayloadHash && $0.amount == options.expectedAmount
            }
            guard isListed else {
                let changed = PaykitFakeFailure(code: "destination_changed")
                return PaymentResult(decision: .error(error: .NeedsUser(failure: changed)), publicFailures: [])
            }
            paid.append((payee, amount, options))
            if let begins {
                plans.began(attemptId: begins)
            }
            if paid.count == 1 {
                await beforeFirstAnswer?()
            }
            return try answer.get()
        }
    }

    private func destination(
        _ endpoint: String, amount: Amount = PaykitBitcoin.amount(sats: 1500), payload: String = "payload",
        confirmations: [PaymentRefusal] = []
    ) -> PaykitDestination {
        PaykitDestination(
            appId: Data([4]), endpoint: endpoint, payload: payload, payloadHash: Data([5]), amount: amount, confirmations: confirmations
        )
    }

    func testPayingAReviewedRequestNamesItsDestinationAndWhatTheReviewShowed() async throws {
        let contact = try key(1)
        let held = PaykitFakeRefusal(.heldAfterRestore(record: Data([3])))
        await wallet.set(requests: [oneTime(payee: contact.bytes, status: .held, held: held)])
        let destinations = FakeDestinations([destination("btc-regtest-p2wpkh")], plans: plans)
        let host = host(destinations: destinations)
        let requests = try await host.incomingRequests()
        let request = try XCTUnwrap(requests.first)

        let offered = try await host.destinations(of: request)
        let reviewed = try XCTUnwrap(offered.first)
        _ = try await host.pay(
            request.requestId, plan: PaykitPaymentPlan(rail: .onchain, amountSats: 1500, destination: reviewed, savingsFeeCapSats: 700)
        )
        _ = try await host.pay(requestId, plan: lightningPlan)

        let calls = await wallet.payCalls
        XCTAssertEqual(calls.count, 2)
        XCTAssertEqual(calls.first?.options.endpoint, "btc-regtest-p2wpkh")
        XCTAssertEqual(calls.first?.options.listApp, Data([4]))
        XCTAssertEqual(calls.first?.options.expectedPayloadHash, Data([5]), "A payload that replaced it is never paid")
        XCTAssertEqual(calls.first?.options.expectedAmount, PaykitBitcoin.amount(sats: 1500))
        XCTAssertEqual(calls.first?.options.confirmedRefusals.count, 1)
        XCTAssertTrue(calls.first?.options.confirmedRefusals.first === held)
        XCTAssertEqual(calls.last?.options.confirmedRefusals.isEmpty, true)
        let (previews, hadPlan, asked) = await (destinations.previews, destinations.hadPlan, destinations.asked)
        XCTAssertEqual(previews, [PaykitPreview(paysFor: request.id.journalKey)])
        XCTAssertFalse(hadPlan, "Nothing could be paid while the review was made")
        XCTAssertTrue(asked.allSatisfy { $0.endpoint == nil && $0.expectedPayloadHash == nil }, "Paykit takes no such name in a preview")
    }

    // MARK: Requests from before the server lost the account

    func testARequestFromBeforeTheLossIsPaidOverTheWarningItsReviewShows() async throws {
        let contact = try key(1)
        await wallet.set(requests: [oneTime(payee: contact.bytes, status: .mayBePaid)])
        let destinations = FakeDestinations([destination("btc-regtest-p2wpkh")], plans: plans)
        let since = PaykitFakeRefusal(.mayBePaid(doubt: .sinceLoss()))
        await destinations.set(doubt: since)
        let host = host(destinations: destinations)

        let requests = try await host.incomingRequests()
        let request = try XCTUnwrap(requests.first)
        XCTAssertEqual(request.status, .held)
        _ = try await host.incomingRequests()
        let asked = await destinations.asked.count
        XCTAssertEqual(asked, 1, "The lists ask once until something changes")
        XCTAssertEqual(PaymentRequestEntry.incoming(request, needsCheck: false).actionable?.id, request.id, "The user can pay or dismiss it")
        let opening = await PaymentRequestPresenter.unshown([request], shown: [])
        XCTAssertTrue(opening.isEmpty, "It doesn't open by itself")

        let offered = try await host.destinations(of: request)
        XCTAssertEqual(request.warningKeys(payingAt: offered), ["wallet__payment_request_before_loss"])
        let reviewed = try XCTUnwrap(offered.first)
        _ = try await host.pay(
            request.requestId, plan: PaykitPaymentPlan(rail: .onchain, amountSats: 1500, destination: reviewed, savingsFeeCapSats: 700)
        )

        let confirmed = await wallet.payCalls.map(\.options.confirmedRefusals)
        XCTAssertEqual(confirmed.map(\.count), [1])
        XCTAssertTrue(confirmed.first?.first === since, "Paykit gets back exactly what it said")
    }

    /// Another app of the user's may have paid it, which Paykit knows only once it listed all records and reconciled them. Until then
    /// it judges no payment.
    func testARequestFromBeforeTheLossIsOfferedOnlyWhilePaykitSaysThatNothingElseIsInDoubt() async throws {
        try await wallet.set(requests: [oneTime(payee: key(1).bytes, status: .mayBePaid)])
        let destinations = FakeDestinations([destination("btc-regtest-p2wpkh")], plans: plans)
        let host = host(destinations: destinations)
        let unlisted = WalletError.RetryLater(failure: PaykitFakeFailure(code: "records_unlisted"))
        let reconciling = WalletError.RetryLater(failure: PaykitFakeFailure(code: "client_not_now"))
        var triedElsewhere = PriorPaymentDoubt.sinceLoss()
        triedElsewhere.otherAppFailed = ["a"]
        let steps: [(name: String, unjudged: WalletError?, doubt: PriorPaymentDoubt, isOffered: Bool)] = [
            ("not listed", unlisted, PriorPaymentDoubt.sinceLoss(), false), ("not reconciled", reconciling, PriorPaymentDoubt.sinceLoss(), false),
            ("judged", nil, PriorPaymentDoubt.sinceLoss(), true), ("lost once more", unlisted, PriorPaymentDoubt.sinceLoss(), false),
            ("judged again", nil, PriorPaymentDoubt.sinceLoss(), true), ("tried by another app", nil, triedElsewhere, false),
        ]
        for step in steps {
            await destinations.set(unjudged: step.unjudged)
            await destinations.set(doubt: PaykitFakeRefusal(.mayBePaid(doubt: step.doubt)))
            // As each read of the feed does.
            PaykitWalletReads.shared.expire()

            let requests = try await host.incomingRequests()
            XCTAssertEqual(requests.map(\.status), [step.isOffered ? .held : .mayBePaid], step.name)
            let byHand = try? await host.destinations(of: XCTUnwrap(requests.first))
            XCTAssertEqual(byHand?.count, step.isOffered ? 1 : nil, step.name)
        }
        let confirmed = await destinations.asked.filter { !$0.confirmedRefusals.isEmpty }.count
        XCTAssertEqual(confirmed, 2, "Only the two reviews that offered it")
    }

    /// Its record may be on its way from another app of the user's until then.
    func testNothingFromBeforeTheLossIsOfferedUntilTheAccountIsReconciledSince() async throws {
        let payee = try key(1).bytes
        let start = Date().paykitMs - dayMs / 2
        let period = BillingPeriod(startsAt: start, endsAt: start + dayMs)
        await wallet.set(requests: [oneTime(payee: payee, status: .mayBePaid)])
        await wallet.set(recurring: [recurring(status: .subscribed, payee: payee, startsAt: start, unpaidPeriods: [period])])
        let destinations = FakeDestinations([destination("btc-regtest-p2wpkh")], plans: plans)
        let accountLoss = PaykitAccountLoss(reconciledFile: reconciledFile, appId: { Data([4]) })
        let host = host(accountLoss: accountLoss, destinations: destinations)
        let lost = AccountLoss(dispatchOrigin: "https://dispatch.example", generation: 2, reason: .dataLost)
        let steps: [(name: String, generation: UInt64, isOffered: Bool, change: () -> Void)] = [
            ("not reconciled", 2, false, {}), ("reconciled", 2, true, { accountLoss.accountWasReconciled(at: 2) }),
            ("lost again", 2, false, { accountLoss.found(.lost(lost), at: accountLoss.version) }),
            ("started again", 3, false, { accountLoss.found(.none, at: accountLoss.version) }),
            ("reconciled again", 3, true, { accountLoss.accountWasReconciled(at: 3) }),
        ]
        for step in steps {
            step.change()
            await destinations.set(doubt: PaykitFakeRefusal(.mayBePaid(doubt: .sinceLoss(generation: step.generation))))
            PaykitWalletReads.shared.expire()

            let requests = try await host.incomingRequests()
            XCTAssertEqual(requests.map(\.isPayable), [step.isOffered, step.isOffered], step.name)
            for request in requests {
                do {
                    let offered = try await host.destinations(of: request)
                    XCTAssertTrue(step.isOffered, step.name)
                    XCTAssertEqual(request.warningKeys(payingAt: offered).count, 1, step.name)
                } catch let error as WalletError {
                    XCTAssertFalse(step.isOffered, step.name)
                    XCTAssertEqual(PaymentRequestObstacle(opening: error), .mayBePaid, step.name)
                }
            }
        }
        let confirmed = await destinations.asked.filter { !$0.confirmedRefusals.isEmpty }.count
        XCTAssertEqual(confirmed, 4, "Only the reviews that offered it")
    }

    /// A read of the feed that fails can tell of another loss, and then nothing else changes.
    func testARequestFromBeforeTheLossIsOfferedNoMoreOnceTheServerLostTheAccountAgain() async throws {
        try await wallet.set(requests: [oneTime(payee: key(1).bytes, status: .mayBePaid)])
        let destinations = FakeDestinations([destination("btc-regtest-p2wpkh")], plans: plans)
        await destinations.set(doubt: PaykitFakeRefusal(.mayBePaid(doubt: .sinceLoss(generation: 2))))
        let accountLoss = reconciledSinceLoss()
        let host = host(accountLoss: accountLoss, destinations: destinations)
        PaykitWalletReads.shared.expire()
        let offered = try await host.incomingRequests()
        XCTAssertEqual(offered.map(\.isPayable), [true])

        accountLoss.found(.lost(AccountLoss(dispatchOrigin: "https://dispatch.example", generation: 3, reason: .dataLost)), at: accountLoss.version)
        let lostAgain = try await host.incomingRequests()
        XCTAssertEqual(lostAgain.map(\.isPayable), [false])

        let start = try XCTUnwrap(accountLoss.begin())
        accountLoss.ended(.none, at: start.version)
        await destinations.set(doubt: PaykitFakeRefusal(.mayBePaid(doubt: .sinceLoss(generation: 3))))
        let startedAgain = try await host.incomingRequests()
        XCTAssertEqual(startedAgain.map(\.isPayable), [false], "Not reconciled since")
    }

    func testOnlyARequestInDoubtForTheLossAloneIsOffered() async throws {
        let contact = try key(1)
        await wallet.set(requests: [oneTime(payee: contact.bytes, status: .mayBePaid)])
        let sinceLoss = PaykitFakeRefusal(.mayBePaid(doubt: .sinceLoss()))
        XCTAssertEqual(sinceLoss.onlyLoss?.generation, 2)
        XCTAssertNil(PaykitFakeRefusal(.mayBePaid(doubt: nil)).onlyLoss)
        let changes: [(String, (inout PriorPaymentDoubt) -> Void)] = [
            ("no loss", { $0.beforeLoss = nil }), ("restored", { $0.restored = ["a"] }), ("unknown", { $0.unknown = ["a"] }),
            ("orphaned", { $0.orphaned = ["a"] }), ("pending", { $0.pendingAtMethod = ["a"] }),
            ("another app's", { $0.otherAppFailed = ["a"] }), ("duplicate", { $0.nextPossiblyDuplicate = true }),
            ("divergent", { $0.divergent = true }), ("distrust", { $0.afterDistrust = true }), ("pinned", { $0.earlyPin = true }),
            ("unverified", { $0.unverifiedHistory = true }), ("moved", { $0.mayBeMoved = true }),
            ("claim deleted", { $0.claimDeletedByAge = true }),
        ]
        for (name, change) in changes {
            var doubt = PriorPaymentDoubt.sinceLoss()
            change(&doubt)
            let destinations = FakeDestinations([destination("btc-regtest-p2wpkh")], plans: plans)
            await destinations.set(doubt: PaykitFakeRefusal(.mayBePaid(doubt: doubt)))
            let host = host(destinations: destinations)

            let requests = try await host.incomingRequests()
            XCTAssertEqual(requests.map(\.status), [.mayBePaid], name)
            do {
                _ = try await host.destinations(of: XCTUnwrap(requests.first))
                XCTFail("\(name): there is no way to pay it")
            } catch let error as WalletError {
                XCTAssertEqual(PaymentRequestObstacle(opening: error), .mayBePaid, name)
            }
            let confirmed = await destinations.asked.flatMap(\.confirmedRefusals)
            XCTAssertTrue(confirmed.isEmpty, name)
        }
    }

    /// The old server's note of the payment is gone, so Paykit itself names only the loss.
    func testAPaymentOnItsWayWhenTheAccountWasLostIsNeverSentAgain() async throws {
        let request = try oneTime(payee: key(1).bytes, status: .mayBePaid)
        await wallet.set(requests: [request])
        let destinations = FakeDestinations([destination(PaykitBitcoin.lightningBolt11)], plans: plans)
        await destinations.set(doubt: PaykitFakeRefusal(.mayBePaid(doubt: .sinceLoss())))
        var sent = lightningAttempt("a1", paymentHash: "abcd")
        sent.paysFor = PaykitIncomingRequest.ID(request: request.id).journalKey

        for (state, status) in [
            (PaykitMethodAttempt.State.submitting, PaykitIncomingRequest.Status.mayBePaid), (.paid, .mayBePaid), (.failed, .held),
        ] {
            sent.state = state
            journalStore = PaykitMemoryJournalStore([sent])
            let host = host(destinations: destinations)

            let requests = try await host.incomingRequests()
            XCTAssertEqual(requests.map(\.status), [status], "\(state)")
            let offered = try? await host.destinations(of: XCTUnwrap(requests.first))
            XCTAssertEqual(offered?.count, state == .failed ? 1 : nil, "\(state): only the user pays one that didn't go out")
            let result = try await host.payAutomatically(request, allowance: Data([1]), sats: 1500, isDue: { true })
            XCTAssertEqual(result, .refused(code: "may_be_paid"), "\(state)")
        }
        let (byHand, automatic) = await (wallet.payCalls.count, wallet.allowancePayCalls.count)
        XCTAssertEqual([byHand, automatic], [0, 0])
    }

    /// Sends every transfer, and tells nothing of it later.
    private struct SendingUsdt: PaykitUsdtRail {
        func isTurnedOn() -> Bool {
            true
        }

        func spendableUnits() -> UInt64? {
            10_000_000
        }

        func ownAddress() async throws -> String {
            throw PaykitUsdtRailError.unavailable
        }

        func quote(recipient: String, units: UInt64) async throws -> UsdtQuote {
            UsdtQuote(
                bridgeProvider: nil, id: "quote", recipient: recipient, destination: .arbitrum, amount: units, receivedAmount: units,
                maximumFee: 20, expiresAt: UInt64.max
            )
        }

        func quoted(_: String) async -> UsdtQuote? {
            nil
        }

        func send(_: UsdtQuote) async throws {}

        func transfer(id _: String) async throws -> UsdtTransfer? {
            throw PaykitUsdtRailError.unavailable
        }

        func proof(transferId _: String, binding _: UsdtPaymentProofBinding) async throws -> UsdtPaymentProof? {
            nil
        }

        func verify(binding _: UsdtPaymentProofBinding, proof _: UsdtPaymentProof) async throws -> UsdtVerifiedPayment? {
            nil
        }
    }

    func testARequestOrPeriodPaidInUsdtHereBeforeTheLossIsNotOfferedAgain() async throws {
        let contact = try key(3).bytes
        let start = Date().paykitMs - dayMs / 2
        let period = BillingPeriod(startsAt: start, endsAt: start + dayMs)
        let address = "0x5aaeb6053f3e94c9b9a09f33669435e7ef1beaed"
        let usdt = destination(PaykitUsdt.identifier, amount: PaykitUsdt.amount(units: 1_000_000), payload: address)
        let destinations = FakeDestinations([usdt], plans: plans)
        let host = host(destinations: destinations)
        await wallet.set(requests: [oneTime(payee: contact, status: .open)])
        await wallet.set(recurring: [recurring(status: .subscribed, payee: contact, startsAt: start)])
        let method = PaykitWalletPaymentMethod(
            rails: PaykitLivePaymentRails(plans: plans, isNodeOn: { true }), usdt: SendingUsdt(),
            journal: PaykitMethodJournal(store: journalStore)
        )
        let sends = OSAllocatedUnfairLock(initialState: [MethodOutcome]())
        await wallet.set(beforePaying: { [plans] in
            let attemptId = "a\(sends.withLock { $0.count })"
            let sent = try? await method.pay(payment: MethodPayment(
                payee: contact, endpoint: PaykitUsdt.identifier, payload: address, amount: usdt.amount, attemptId: attemptId,
                paymentReference: plans?.current?.reviewedReference
            ))
            sends.withLock { $0.append(sent ?? .failed) }
        })
        for request in try await host.incomingRequests() {
            var plan = PaykitPaymentPlan.usdt(units: 1_000_000, feeCap: 20)
            plan.destination = usdt
            _ = try await host.pay(request, plan: plan)
        }
        XCTAssertEqual(sends.withLock { $0 }, [.pending, .pending])

        // What the old server kept of both payments is gone.
        await wallet.set(requests: [oneTime(payee: contact, status: .mayBePaid)])
        await wallet.set(recurring: [recurring(status: .subscribed, payee: contact, startsAt: start, unpaidPeriods: [period])])
        await destinations.set(doubt: PaykitFakeRefusal(.mayBePaid(doubt: .sinceLoss())))
        let requests = try await host.incomingRequestsNow()

        XCTAssertEqual(requests.map(\.status), [.mayBePaid, .mayBePaid])
        for request in requests {
            let offered = try? await host.destinations(of: request)
            XCTAssertNil(offered, "\(request.period == nil ? "request" : "period")")
        }
    }

    func testAPeriodOfASubscriptionFromBeforeTheLossIsPaidOverItsWarning() async throws {
        let start = Date().paykitMs - dayMs - dayMs / 2
        let first = BillingPeriod(startsAt: start, endsAt: start + dayMs)
        // Paykit lists only a period with a record as one that may be paid, and refuses paying any other as well.
        try await wallet.set(recurring: [recurring(status: .subscribed, payee: key(3).bytes, startsAt: start, unpaidPeriods: [first])])
        let destinations = FakeDestinations([destination("btc-regtest-p2wpkh")], plans: plans)
        let since = PaykitFakeRefusal(.mayBePaid(doubt: .sinceLoss()))
        await destinations.set(doubt: since)
        let host = host(destinations: destinations)

        let periods = try await host.incomingRequests()
        XCTAssertEqual(periods.map(\.status), [.held, .payable])
        for period in periods {
            let offered = try await host.destinations(of: period)
            XCTAssertEqual(period.warningKeys(payingAt: offered), ["subscriptions__payment_before_loss"])
            let reviewed = try XCTUnwrap(offered.first)
            _ = try await host.pay(period, plan: PaykitPaymentPlan(rail: .onchain, amountSats: 1500, destination: reviewed))
        }

        let confirmed = await wallet.periodCalls.map(\.call.options.confirmedRefusals)
        XCTAssertEqual(confirmed.map(\.count), [1, 1])
        XCTAssertTrue(confirmed.allSatisfy { $0.first === since })
    }

    func testARequestOrPeriodFromBeforeTheLossStaysDismissed() async throws {
        let (identity, contact) = try (key(1).publicKey, key(3).bytes)
        let start = Date().paykitMs - dayMs / 2
        let period = BillingPeriod(startsAt: start, endsAt: start + dayMs)
        await wallet.set(requests: [oneTime(payee: contact, status: .mayBePaid)])
        await wallet.set(recurring: [recurring(status: .subscribed, payee: contact, startsAt: start, unpaidPeriods: [period])])
        // Paykit sends the decline later, so its record still says that the request may be paid.
        await wallet.set(rejectError: .OutcomeUnknown(failure: PaykitFakeFailure(code: "outcome_unknown", keptBatch: Data([1]))))
        let destinations = FakeDestinations([destination("btc-regtest-p2wpkh")], plans: plans)
        await destinations.set(doubt: PaykitFakeRefusal(.mayBePaid(doubt: .sinceLoss())))
        let host = host(destinations: destinations, openIdentity: identity)
        let offered = try await host.incomingRequests()
        XCTAssertEqual(offered.map(\.status), [.held, .held])

        for request in offered {
            try await host.dismiss(request)
        }

        let left = try await host.incomingRequests()
        XCTAssertEqual(left.map(\.status), [.declined])
        XCTAssertEqual(left.map(\.period), [nil], "The period is gone, as any the user dismissed")
    }

    func testAcceptingASubscriptionFromBeforeTheLossApprovesNoPayment() async throws {
        let payee = try key(3).bytes
        await wallet.set(recurring: [recurring(status: .open, payee: payee, startsAt: Date().paykitMs - dayMs / 2)])
        let destinations = FakeDestinations([destination(PaykitBitcoin.lightningBolt11)], plans: plans)
        await destinations.set(doubt: PaykitFakeRefusal(.mayBePaid(doubt: .sinceLoss())))
        let host = host(destinations: destinations)

        let acceptance = try await host
            .acceptSubscription(RequestId(payee: payee, requestHash: requestId.requestHash), isHoldShown: false)

        guard case .sent(nil) = acceptance else { return XCTFail("It went out, and nothing is approved") }
        let accepted = await wallet.accepted.count
        XCTAssertEqual(accepted, 1)
        await wallet.set(recurring: [recurring(status: .subscribed, payee: payee, startsAt: Date().paykitMs - dayMs / 2)])
        let periods = try await host.incomingRequests()
        let period = try XCTUnwrap(periods.first)
        let offered = try await host.destinations(of: period)
        XCTAssertEqual(period.warningKeys(payingAt: offered), ["subscriptions__payment_before_loss"], "Its payment gets a review of its own")
    }

    func testARequestHeldAfterARestoreAndFromBeforeTheLossSaysBoth() async throws {
        let held = PaykitFakeRefusal(.heldAfterRestore(record: Data([3])))
        try await wallet.set(requests: [oneTime(payee: key(1).bytes, status: .mayBePaid, held: held)])
        let destinations = FakeDestinations([destination("btc-regtest-p2wpkh")], plans: plans)
        let since = PaykitFakeRefusal(.mayBePaid(doubt: .sinceLoss()))
        await destinations.set(doubt: since)
        let host = host(destinations: destinations)

        let requests = try await host.incomingRequests()
        let request = try XCTUnwrap(requests.first)
        let offered = try await host.destinations(of: request)

        XCTAssertEqual(
            request.warningKeys(payingAt: offered), ["wallet__payment_request_held_after_restore", "wallet__payment_request_before_loss"]
        )
        let confirmations = try XCTUnwrap(offered.first).confirmations
        XCTAssertEqual(confirmations.compactMap { $0 as? PaykitFakeRefusal }.map(ObjectIdentifier.init), [held, since].map(ObjectIdentifier.init))
    }

    func testOnlyAPreviewOfARequestWithRatesSaysThatItHasThem() async throws {
        let contact = try key(1)
        let rates = RequestConversion.fixed(rates: [ConversionRate(asset: "usdt", value: "100000")])
        let plain = oneTime(payee: contact.bytes)
        var rated = plain
        rated.conversion = rates
        let subscribed = recurring(status: .subscribed, payee: contact.bytes, startsAt: Date().paykitMs - dayMs / 2)
        var ratedSubscription = subscribed
        ratedSubscription.conversion = rates
        let destinations = FakeDestinations([destination("btc-regtest-p2wpkh")], plans: plans)
        let host = host(destinations: destinations, canPayWithoutRequest: true)
        var expected: [PaykitPreview] = []

        for (oneTime, recurring) in [(plain, subscribed), (rated, ratedSubscription)] {
            await wallet.set(requests: [oneTime])
            await wallet.set(recurring: [recurring])
            let requests = try await host.incomingRequests()
            XCTAssertEqual(requests.count, 2)
            for request in requests {
                _ = try await host.destinations(of: request)
                expected.append(PaykitPreview(hasRates: oneTime.conversion != nil, paysFor: request.id.journalKey))
            }
        }
        _ = try await host.destinations(
            ofContact: contact.publicKey, amount: PaykitBitcoin.amount(sats: 1500), isEntered: true, isPublic: false
        )

        let previews = await destinations.previews
        XCTAssertEqual(previews, expected + [PaykitPreview()])
    }

    func testARequestTheListShowedIsPreviewedWithoutReadingTheRequestsAgain() async throws {
        let wallet = try XCTUnwrap(wallet)
        let contact = try key(1)
        await wallet.set(requests: [oneTime(payee: contact.bytes)])
        await wallet.set(recurring: [recurring(status: .subscribed, payee: contact.bytes, startsAt: Date().paykitMs - dayMs / 2)])
        let destinations = FakeDestinations([destination("btc-regtest-p2wpkh")], plans: plans)
        let host = host(destinations: destinations)
        let requests = try await host.incomingRequests()
        XCTAssertEqual(requests.count, 2)
        // Paykit judges a period by the last read of the feed, which its first preview makes.
        for request in requests {
            _ = try await host.destinations(of: request)
        }

        for request in requests {
            PaykitWalletReads.shared.expire()
            let before = await (wallet.requestReads, wallet.recurringReads)
            let offered = try await host.destinations(of: request)
            let after = await (wallet.requestReads, wallet.recurringReads)
            XCTAssertEqual(offered.map(\.endpoint), ["btc-regtest-p2wpkh"])
            XCTAssertTrue(before == after, "\(request.id.journalKey) waited for the wallet to list all it has: \(before) \(after)")
        }
    }

    func testOnePreviewListsEveryWayToPayWithWhatTheReviewShows() async throws {
        let price = price(sats: 1500)
        let transfer = PaykitFakeRefusal(.transfer(
            payee: requestId.payee, appId: Data([4]), endpoint: PaykitUsdt.identifier, payloadHash: Data([5]),
            requested: Amount(asset: "eur", value: "1"), amount: PaykitUsdt.amount(units: 1_100_000)
        ))
        let shown = [
            destination(PaykitBitcoin.lightningBolt11, payload: "lnbcrt1", confirmations: [price]),
            destination(PaykitUsdt.identifier, amount: PaykitUsdt.amount(units: 1_100_000), confirmations: [transfer]),
            destination("btc-regtest-p2wpkh"),
        ]
        let held = PaykitFakeRefusal(.heldAfterRestore(record: Data([3])))
        for held in [nil, held] {
            let destinations = FakeDestinations(shown, plans: plans)

            let offered = try await host(destinations: destinations).destinations(of: requestId, held: held, hasRates: false)

            XCTAssertEqual(offered, shown)
            let kept = held.map { [$0] } ?? []
            for (way, own) in zip(offered, [[price], [transfer], []]) {
                XCTAssertEqual(way.confirmations.map(ObjectIdentifier.init), (kept + own).map(ObjectIdentifier.init), way.endpoint)
            }
            let asked = await destinations.asked
            XCTAssertEqual(asked.count, 1)
            XCTAssertEqual(asked.first?.confirmedRefusals.map(ObjectIdentifier.init), kept.map(ObjectIdentifier.init))
        }
    }

    func testThePaymentConfirmsOnlyWhatTheChosenWaysReviewShowed() async throws {
        let price = price(sats: 1500)
        let destinations = FakeDestinations(
            [destination(PaykitBitcoin.lightningBolt11, confirmations: [price]), destination("btc-regtest-p2wpkh")], plans: plans
        )
        let host = host(destinations: destinations)
        let offered = try await host.destinations(of: requestId, held: nil, hasRates: false)

        for (rail, way) in zip([.lightning, .onchain] as [PaykitMethodAttempt.Rail], offered) {
            _ = try await host.pay(requestId, plan: PaykitPaymentPlan(rail: rail, amountSats: 1500, destination: way))
        }

        let options = await wallet.payCalls.map(\.options)
        XCTAssertEqual(options.map(\.endpoint), [PaykitBitcoin.lightningBolt11, "btc-regtest-p2wpkh"])
        XCTAssertTrue(options.first?.confirmedRefusals.first === price)
        XCTAssertEqual(options.map(\.confirmedRefusals.count), [1, 0])
    }

    func testABlockedPayeeHasNoWayToPayAndIsNeverConfirmed() async throws {
        let contact = try key(1)
        let blocked = PaykitFakeRefusal(.blocked(payee: contact.bytes, request: nil, period: nil, amount: PaykitBitcoin.amount(sats: 1500)))
        let destinations = FakeDestinations(
            [destination(PaykitBitcoin.lightningBolt11, confirmations: [price(sats: 1500), blocked])], plans: plans
        )
        let host = host(destinations: destinations, canPayWithoutRequest: true)
        let previews: [() async throws -> [PaykitDestination]] = [
            { try await host.destinations(of: self.requestId, held: nil, hasRates: false) },
            {
                try await host.destinations(
                    ofContact: contact.publicKey, amount: PaykitBitcoin.amount(sats: 1500), isEntered: true, isPublic: false
                )
            },
        ]

        for preview in previews {
            do {
                _ = try await preview()
                XCTFail("A blocked payee is never offered for payment")
            } catch {
                XCTAssertEqual(error as? PaykitSendRefused, PaykitSendRefused(reason: "blocked", message: t("wallet__contact_pay_refused")))
            }
        }
        let payment = try await PaykitContactPayment.resolve(contact.publicKey, includesUsdt: false, host: host)
        XCTAssertEqual(payment, .failure(messageKey: "wallet__contact_pay_refused"))
    }

    func testAWayThatAsksForWhatTheReviewDoesntShowIsNotOffered() async throws {
        let unseen = PaykitFakeRefusal(.divergent(records: []))
        let lightning = destination(PaykitBitcoin.lightningBolt11, confirmations: [price(sats: 1500), unseen])
        let savings = destination("btc-regtest-p2wpkh", confirmations: [price(sats: 1500)])

        let offered = try await host(destinations: FakeDestinations([lightning, savings], plans: plans))
            .destinations(of: requestId, held: nil, hasRates: false)

        XCTAssertEqual(offered.map(\.endpoint), ["btc-regtest-p2wpkh"])
        do {
            _ = try await host(destinations: FakeDestinations([lightning], plans: plans)).destinations(of: requestId, held: nil, hasRates: false)
            XCTFail("What the user didn't see is never confirmed")
        } catch {
            XCTAssertEqual(error as? PaykitSendRefused, PaykitSendRefused(reason: "blocked", message: t("wallet__contact_pay_refused")))
        }
    }

    private func price(sats: UInt64) -> PaykitFakeRefusal {
        PaykitFakeRefusal(.pricedByRate(
            request: requestId, period: nil, sourceHash: Data([1]), appId: Data([4]), endpoint: PaykitBitcoin.lightningBolt11,
            payloadHash: Data([5]), requested: Amount(asset: "eur", value: "1"), detailMessageId: nil, rate: Amount(asset: "btc", value: "0.000015"),
            amount: PaykitBitcoin.amount(sats: sats)
        ))
    }

    func testAnLnurlThatRefusesTheAmountGivesWayToAnotherWayToPay() async throws {
        let onchain = destination("btc-regtest-p2wpkh")
        let msats = 1_500_000 as UInt64
        let cases: [(limits: (min: UInt64, max: UInt64)?, isLeftOut: Bool)] = [
            ((1000, msats), false), ((msats + 1, 9_000_000), true), ((1000, msats - 1), true), (nil, true),
        ]
        for (limits, isLeftOut) in cases {
            let lnurl = destination(PaykitBitcoin.lightningLnurl, payload: "lnurl1xyz")
            let pay = PaykitLnurlPay.fake(limits: limits)
            let both = host(destinations: FakeDestinations([lnurl, onchain], plans: plans), lnurl: pay)
            let alone = host(destinations: FakeDestinations([lnurl], plans: plans), lnurl: pay)

            let offered = try await both.destinations(of: requestId, held: nil, hasRates: false)
            let only = try await alone.destinations(of: requestId, held: nil, hasRates: false)

            XCTAssertEqual(offered, isLeftOut ? [onchain] : [lnurl, onchain], "\(String(describing: limits))")
            XCTAssertEqual(only, [lnurl], "Without another way its own screen says why")
        }
    }

    func testAnLnurlThatGivesNoAnswerGivesWayToAnotherWayToPay() async throws {
        let contact = try key(1)
        let onchain = destination("btc-regtest-p2wpkh")
        let shown = [destination(PaykitBitcoin.lightningLnurl, payload: "lnurl1xyz"), onchain]
        var silent = PaykitLnurlPay.fake(limits: (1000, 9_000_000), delay: .seconds(10))
        silent.detailsLimit = .milliseconds(50)
        let host = host(destinations: FakeDestinations(shown, plans: plans), canPayWithoutRequest: true, lnurl: silent)

        let contacts = try await host.destinations(ofContact: contact.publicKey, amount: onchain.amount, isEntered: true, isPublic: false)
        let requests = try await host.destinations(of: requestId, held: nil, hasRates: false)

        XCTAssertEqual(contacts, [onchain])
        XCTAssertEqual(requests, [onchain])
    }

    func testAnInvoiceNobodyWaitsForAnyMoreIsntAskedFor() async throws {
        let isAsked = OSAllocatedUnfairLock(initialState: false)
        var slow = PaykitLnurlPay.fake(limits: (1, 9_000_000), delay: .milliseconds(300)) { _, _ in
            isAsked.withLock { $0 = true }
            return Self.invoice
        }
        slow.limit = .milliseconds(50)

        do {
            _ = try await slow.invoice(lnurl: "lnurl1xyz", amountMsats: 1_500_000, comment: nil)
            XCTFail("Its time was over")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .timedOut)
        }
        // Its service says what it takes only now.
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertFalse(isAsked.withLock { $0 })
    }

    func testAContactsWaysToPayAreFoundWithoutJudgingAnAmountNobodyEntered() async throws {
        let contact = try key(1)
        let sat = PaykitBitcoin.amount(sats: 1)
        let shown = [
            destination(PaykitBitcoin.lightningLnurl, amount: sat, payload: "lnurl1xyz"), destination("btc-regtest-p2wpkh", amount: sat),
        ]
        let destinations = FakeDestinations(shown, plans: plans)
        let host = host(destinations: destinations, canPayWithoutRequest: true, lnurl: .fake(limits: (2000, 9_000_000)))

        let found = try await host.destinations(ofContact: contact.publicKey, amount: sat, isEntered: false, isPublic: false)
        let entered = try await host.destinations(ofContact: contact.publicKey, amount: sat, isEntered: true, isPublic: false)

        XCTAssertEqual(found, shown)
        XCTAssertEqual(entered, [shown[1]], "The entered amount counts")
        let previews = await destinations.previews
        XCTAssertEqual(previews.map { $0?.judgesAmount }, [false, true])
    }

    func testPayingAContactNamesTheDestinationShownInItsMode() async throws {
        let contact = try key(1)
        for isPublic in [false, true] {
            let destinations = FakeDestinations([destination("btc-regtest-p2wpkh")], plans: plans)
            let host = host(destinations: destinations, canPayWithoutRequest: true)
            let offered = try await host.destinations(
                ofContact: contact.publicKey, amount: PaykitBitcoin.amount(sats: 1500), isEntered: true, isPublic: isPublic
            )

            _ = try await host.payContact(contact.publicKey, plan: PaykitPaymentPlan(rail: .onchain, amountSats: 1500, destination: offered[0]))

            let (asked, paid) = await (destinations.asked, destinations.paid)
            XCTAssertEqual(asked.map(\.publicEndpointsConfirmed), [isPublic])
            XCTAssertEqual(paid.map(\.payee), [contact.bytes])
            XCTAssertEqual(paid.map(\.amount), [PaykitBitcoin.amount(sats: 1500)])
            XCTAssertEqual(paid.map(\.options.endpoint), ["btc-regtest-p2wpkh"])
            XCTAssertEqual(paid.map(\.options.listApp), [Data([4])])
            XCTAssertEqual(paid.map(\.options.expectedPayloadHash), [Data([5])])
            XCTAssertEqual(paid.map(\.options.expectedAmount), [PaykitBitcoin.amount(sats: 1500)])
            XCTAssertEqual(paid.map(\.options.publicEndpointsConfirmed), [isPublic])
        }
    }

    func testAContactSavedSinceTheReviewIsNotPaidAtItsPublicDetails() async throws {
        let contact = try key(1)
        let cases: [(refusal: WalletError?, isPaid: Bool)] = [
            (nil, false), (.RetryLater(failure: PaykitFakeFailure(code: "waiting_for_list")), false),
            (.NotSent(failure: PaykitFakeFailure(code: "no_destination")), false),
            (.RetryLater(failure: PaykitFakeFailure(code: "transport")), false),
            (.Permanent(failure: PaykitFakeFailure(code: "no_private_lists")), true),
        ]
        for (refusal, isPaid) in cases {
            let destinations = FakeDestinations([destination("btc-regtest-p2wpkh")], plans: plans)
            let host = host(destinations: destinations, canPayWithoutRequest: true, contacts: [contact.publicKey])
            let reviewed = try await host.destinations(
                ofContact: contact.publicKey, amount: PaykitBitcoin.amount(sats: 1500), isEntered: true, isPublic: true
            )
            await destinations.refusePrivate(refusal)

            let payment = try await host.payContact(
                contact.publicKey, plan: PaykitPaymentPlan(rail: .onchain, amountSats: 1500, destination: reviewed[0])
            )

            let paid = await destinations.paid
            XCTAssertEqual(paid.count, isPaid ? 1 : 0, "\(String(describing: refusal))")
            guard !isPaid else { continue }
            guard case .refused(code: "destination_changed") = payment.result else { return XCTFail("Not reviewed again: \(payment)") }
        }
    }

    /// Has Paykit tell nothing of a contact until the flag is set, whoever stops waiting.
    private func holdContact(_ destinations: FakeDestinations) async -> OSAllocatedUnfairLock<Bool> {
        let isAnswered = OSAllocatedUnfairLock(initialState: false)
        await destinations.set(beforeContact: {
            for _ in 0 ..< 1000 where !isAnswered.withLock({ $0 }) {
                await Task { try? await Task.sleep(for: .milliseconds(10)) }.value
            }
        })
        return isAnswered
    }

    func testAContactIsGivenUpOnWithoutAnAnswerAndALateOneOpensNothing() async throws {
        let contact = try key(1)
        let destinations = try FakeDestinations([destination("btc-regtest-p2wpkh")], plans: XCTUnwrap(plans))
        let goesOn = OSAllocatedUnfairLock(initialState: false)
        let host = host(
            lastStoreWrite: { goesOn.withLock { $0 } ? .now : nil }, answerWait: .milliseconds(50), destinations: destinations,
            canPayWithoutRequest: true
        )
        let isAnswered = await holdContact(destinations)
        let unanswered = PaykitContactPayment.failure(messageKey: "wallet__payment_request_identity_unconfirmed")

        for _ in 1 ... 2 {
            let payment = try await PaykitContactPayment.resolve(contact.publicKey, includesUsdt: true, host: host)
            XCTAssertEqual(payment, unanswered)
        }
        var asks = await destinations.contactAsks
        XCTAssertEqual(asks, 1, "The second one waited for its turn")

        // Paykit goes on, and writes that down.
        goesOn.withLock { $0 = true }
        async let next = PaykitContactPayment.resolve(contact.publicKey, includesUsdt: false, host: host)
        try await Task.sleep(for: .milliseconds(200))
        isAnswered.withLock { $0 = true }
        guard case .open = try await next else { return XCTFail("The contact can be paid") }
        asks = await destinations.contactAsks
        XCTAssertEqual(asks, 2, "Nobody waited for the second one any more")
    }

    /// The wallet can be busy while its contacts are read too.
    func testNobodyIsTakenForAStrangerWithoutAnAnswer() async throws {
        let contact = try key(1)
        let destinations = try FakeDestinations([destination("btc-regtest-p2wpkh")], plans: XCTUnwrap(plans))
        await destinations.refusePrivate(WalletError.RetryLater(failure: PaykitFakeFailure(code: "waiting_for_list")))
        let isAnswered = OSAllocatedUnfairLock(initialState: false)
        defer { isAnswered.withLock { $0 = true } }
        let host = host(
            answerWait: .milliseconds(50), destinations: destinations, canPayWithoutRequest: true,
            beforeContacts: {
                for _ in 0 ..< 1000 where !isAnswered.withLock({ $0 }) {
                    try? await Task.sleep(for: .milliseconds(10))
                }
            }
        )

        let payment = try await PaykitContactPayment.resolve(contact.publicKey, includesUsdt: false, host: host)

        XCTAssertEqual(payment, .failure(messageKey: "wallet__payment_request_identity_unconfirmed"))
        let asks = await destinations.contactAsks
        XCTAssertEqual(asks, 1, "Not for the public details")
    }

    func testNoContactIsLookedUpOnceNobodyWaitsForThat() async throws {
        let contact = try key(1)
        for isSilent in [true, false] {
            let (isAsked, isOver) = (OSAllocatedUnfairLock(initialState: false), OSAllocatedUnfairLock(initialState: false))
            let host = host(answerWait: isSilent ? .milliseconds(50) : .seconds(9), beforeContacts: {
                isAsked.withLock { $0 = true }
                // As while the wallet opens, until it is cancelled.
                try? await Task.sleep(for: .seconds(5))
                isOver.withLock { $0 = Task.isCancelled }
            })
            let lookup = Task { try await host.isContact(contact.publicKey) }
            await eventually("the contact is looked up") { isAsked.withLock { $0 } }
            if !isSilent {
                lookup.cancel()
            }

            let error = await refusal { _ = try await lookup.value }

            if isSilent {
                XCTAssertEqual(error as? PaykitSendRefused, .noAnswer)
            } else {
                XCTAssertTrue(error is CancellationError, "\(String(describing: error))")
            }
            await eventually("the lookup ends, silent: \(isSilent)") { isOver.withLock { $0 } }
        }
    }

    func testAContactSavedSinceTheReviewIsNotPaidWithoutAnAnswer() async throws {
        let contact = try key(1)
        let destinations = try FakeDestinations([destination("btc-regtest-p2wpkh")], plans: XCTUnwrap(plans))
        let host = host(
            answerWait: .milliseconds(50), destinations: destinations, canPayWithoutRequest: true, contacts: [contact.publicKey]
        )
        let reviewed = try await host.destinations(
            ofContact: contact.publicKey, amount: PaykitBitcoin.amount(sats: 1500), isEntered: true, isPublic: true
        )
        let isAnswered = await holdContact(destinations)
        defer { isAnswered.withLock { $0 = true } }

        do {
            _ = try await host.payContact(
                contact.publicKey, plan: PaykitPaymentPlan(rail: .onchain, amountSats: 1500, destination: reviewed[0])
            )
            XCTFail("Nothing tells how the contact is paid")
        } catch {
            XCTAssertEqual(error as? PaykitSendRefused, .noAnswer)
        }
        let paid = await destinations.paid
        XCTAssertEqual(paid.count, 0)
    }

    func testARequestInTheFeedTellsWhoSentIt() throws {
        let (contact, other) = try (key(1).bytes, key(2).bytes)
        let receipt = EntryReceipt(entryId: Data([1]), inviteCodeHash: nil, serviceKey: Data([2]), readAtMs: 1)
        let events = [("paykit.payment_request", contact), ("paykit.private_payment_list", other)].map { kind, sender in
            WalletEvent(id: Data([1]), owners: [], data: .inbox(event: .messageReceived(
                receipt: receipt, seq: 1, kind: kind, msgId: "m1", sender: sender
            )))
        }

        XCTAssertEqual(PaykitWalletRequests.requestSenders(in: events), [contact])
        XCTAssertEqual(PaykitWalletRequests.listSenders(in: events), [other])
    }

    func testAContactsListIsToldToWhoeverWaitsForItUntilTheWaitIsOver() async throws {
        let (contact, other) = try (key(1), key(2))
        let host = host()
        let arrivals = host.listArrivals(from: contact.publicKey, within: .milliseconds(200))
        func note(_ kind: String, from sender: Data) {
            let receipt = EntryReceipt(entryId: Data([1]), inviteCodeHash: nil, serviceKey: Data([2]), readAtMs: 1)
            PaykitWalletRequests.noteLists(in: [
                WalletEvent(id: Data([1]), owners: [], data: .inbox(event: .messageReceived(
                    receipt: receipt, seq: 1, kind: kind, msgId: "m1", sender: sender
                ))),
            ])
        }

        note("paykit.private_payment_list", from: other.bytes)
        note("paykit.payment_request", from: contact.bytes)
        note("paykit.private_payment_list", from: contact.bytes)

        var count = 0
        for await _ in arrivals {
            count += 1
        }
        XCTAssertEqual(count, 1)
    }

    func testAnLnurlIsAskedForItsInvoiceOnceBeforeTheRequestIsPaid() async throws {
        let wallet = try XCTUnwrap(wallet)
        let asked = OSAllocatedUnfairLock<[String]>(initialState: [])
        let host = host(lnurl: .fake(limits: (1000, 9_000_000)) { msats, comment in
            asked.withLock { $0.append("\(msats) \(comment ?? "")") }
            return Self.invoice
        })
        var plan = PaykitPaymentPlan(rail: .lightning, amountSats: 20)
        plan.destination = destination(PaykitBitcoin.lightningLnurl, amount: PaykitBitcoin.amount(sats: 20), payload: "lnurl1xyz")
        plan.lnurlComment = "For rent"
        let invoicesBeforePaying = OSAllocatedUnfairLock(initialState: 0)
        await wallet.set(beforePaying: { invoicesBeforePaying.withLock { $0 = asked.withLock(\.count) } })

        _ = try await host.pay(requestId, plan: plan)

        XCTAssertEqual(asked.withLock { $0 }, ["20000 For rent"])
        XCTAssertEqual(invoicesBeforePaying.withLock { $0 }, 1)
        let (calls, payCalls) = await (wallet.calls, wallet.payCalls)
        XCTAssertEqual(calls, ["receive", "pay"], "The feed is read once the slow work is done")
        XCTAssertEqual(payCalls.first?.stagedPlan?.lnurlInvoice, Self.invoice)
    }

    func testAnLnurlThatGivesNoInvoiceForTheAmountPaysNothing() async throws {
        let onlyMore = PaykitLnurlPay.fake(limits: (20001, 9_000_000)) { _, _ in Self.invoice }
        let onlyLess = PaykitLnurlPay.fake(limits: (1, 19999)) { _, _ in Self.invoice }
        let another = PaykitLnurlPay.fake(limits: (1, 9_000_000)) { _, _ in Self.invoice }
        // As Bitkit Core refuses it.
        let refused = PaykitLnurlPay.fake(limits: (1, 9_000_000)) { msats, _ in
            throw LnurlError.AmountMismatch(requestedMsats: msats, invoiceMsats: 21000)
        }
        var silent = another
        silent.limit = .milliseconds(100)
        silent.invoice = { _, _, _ in
            try? await Task.sleep(for: .seconds(1))
            return Self.invoice
        }
        let cases: [(lnurl: PaykitLnurlPay, sats: UInt64, reason: String?)] = [
            (silent, 20, nil), (refused, 20, PaykitPaymentRefusal.invoiceAmountDiffers.rawValue),
            (onlyMore, 20, PaykitPaymentRefusal.belowMinimum.rawValue), (onlyLess, 20, PaykitPaymentRefusal.aboveMaximum.rawValue),
            (another, 21, PaykitPaymentRefusal.invoiceAmountDiffers.rawValue), (.fake(limits: nil), 20, nil),
        ]
        for (lnurl, sats, reason) in cases {
            var plan = PaykitPaymentPlan(rail: .lightning, amountSats: sats)
            plan.destination = destination(PaykitBitcoin.lightningLnurl, amount: PaykitBitcoin.amount(sats: sats), payload: "lnurl1xyz")
            do {
                _ = try await host(lnurl: lnurl).pay(requestId, plan: plan)
                XCTFail("\(reason ?? "No invoice")")
            } catch {
                XCTAssertEqual((error as? PaykitSendRefused)?.reason, reason)
            }
        }
        let calls = await wallet.payCalls
        XCTAssertTrue(calls.isEmpty, "A refused invoice uses up no attempt")
    }

    /// Paykit wasn't told to pay, so what the lists show doesn't wait for their next read.
    @MainActor
    func testARequestAndAPeriodWhoseLnurlGivesNoInvoiceArePayableAtOnce() async throws {
        let wallet = try XCTUnwrap(wallet)
        try await wallet.set(requests: [request(from: key(1).bytes)])
        try await wallet.set(recurring: [recurring(status: .subscribed, payee: key(3).bytes, startsAt: Date().paykitMs - dayMs / 2)])
        var plan = PaykitPaymentPlan(rail: .lightning, amountSats: 20)
        plan.destination = destination(PaykitBitcoin.lightningLnurl, amount: PaykitBitcoin.amount(sats: 20), payload: "lnurl1xyz")
        let (isAsked, isRead) = (OSAllocatedUnfairLock(initialState: false), OSAllocatedUnfairLock(initialState: true))
        await wallet.set(duringRequests: {
            while !isRead.withLock({ $0 }) {
                try? await Task.sleep(for: .milliseconds(10))
            }
        })
        let limits: [(min: UInt64, max: UInt64)?] = [nil, (20001, 9_000_000)]
        for limits in limits {
            var lnurl = PaykitLnurlPay.fake(limits: limits)
            lnurl.decode = { [decode = lnurl.decode] in
                while !isAsked.withLock({ $0 }) {
                    try await Task.sleep(for: .milliseconds(10))
                }
                return try await decode($0)
            }
            let host = host(lnurl: lnurl)
            let checks = PaykitPaymentChecks(url: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
            let model = PaymentRequestsModel(host: host, checks: checks, isWalletPaused: { false })
            let following = Task { await model.follow() }
            defer { following.cancel() }
            await eventually("the list offers both") { model.incoming.map(\.status) == [.payable, .payable] }
            await model.load()
            isRead.withLock { $0 = false }
            await wallet.holdRecurring()
            PaykitWalletReads.shared.expire()

            for request in model.incoming {
                isAsked.withLock { $0 = false }
                let payment = Task { try await host.pay(request, plan: plan) }
                await eventually("it shows as being paid") { model.incoming.first { $0.id == request.id }?.status == .beingPaid }
                isAsked.withLock { $0 = true }
                let result = await payment.result
                XCTAssertThrowsError(try result.get())
                await eventually("it can be paid again") { model.incoming.map(\.status) == [.payable, .payable] }
            }

            isRead.withLock { $0 = true }
            await wallet.releaseRecurring()
        }
        let calls = await wallet.calls
        XCTAssertFalse(calls.contains("pay"))
    }

    func testAPaymentReadsTheFeedFirstUnlessItWasJustRead() async throws {
        let now = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 1000))
        let host = host(now: { now.withLock { $0 } })
        let wallet = try XCTUnwrap(wallet)
        let cases: [(age: TimeInterval?, reads: Bool)] = [(nil, true), (0, false), (4, false), (5, true), (-1, true)]
        for (age, reads) in cases {
            if let age {
                host.noteRead(wallet, end: .complete)
                now.withLock { $0 += age }
            }
            let before = await wallet.calls.count

            _ = try await host.pay(requestId, plan: lightningPlan)

            let calls = await wallet.calls.dropFirst(before)
            XCTAssertEqual(Array(calls), reads ? ["receive", "pay"] : ["pay"], "\(String(describing: age))")
        }
    }

    func testAFeedNotReadToItsEndIsReadBeforeAPayment() async throws {
        let wallet = try XCTUnwrap(wallet)
        for end in [PaykitFeedReadEnd.incomplete, .deferred, .more, .stopped] {
            let host = host()
            host.noteRead(wallet, end: .complete)
            host.noteRead(wallet, end: end)
            let before = await wallet.calls.count

            _ = try await host.pay(requestId, plan: lightningPlan)

            let calls = await wallet.calls.dropFirst(before)
            XCTAssertEqual(Array(calls), ["receive", "pay"], "\(end)")
        }
    }

    func testTheFeedIsReadToItsEndBeforeAPayment() async throws {
        let wallet = try XCTUnwrap(wallet)
        for (ends, reads) in [([PaykitFeedReadEnd.more, .more, .complete], 3), ([.more, .stopped], 2), ([.more], 20)] {
            await wallet.set(readEnds: ends)
            let before = await wallet.calls.count

            _ = try await host().pay(requestId, plan: lightningPlan)

            let calls = await wallet.calls.dropFirst(before)
            XCTAssertEqual(Array(calls), Array(repeating: "receive", count: reads) + ["pay"], "\(ends)")
        }
    }

    func testAFeedThatCantBeReadDoesntStopAPayment() async throws {
        await wallet.set(catchUpError: URLError(.timedOut))

        let result = try await host().pay(requestId, plan: lightningPlan).result

        XCTAssertEqual(result, .outcome(.pending(attemptId: "a1")))
        let calls = await wallet.calls
        XCTAssertEqual(calls, ["receive", "pay"])
    }

    private let unanswered = PaykitPayResult.refused(code: "transport_no_answer")

    /// Lets the wallet's reads end only once the test says so, or after ten seconds.
    private func holdReads() async -> OSAllocatedUnfairLock<Bool> {
        let isAnswered = OSAllocatedUnfairLock(initialState: false)
        await wallet.set(duringCatchUp: {
            for _ in 0 ..< 1000 where !isAnswered.withLock({ $0 }) {
                try? await Task.sleep(for: .milliseconds(10))
            }
        })
        return isAnswered
    }

    func testAPaymentByHandEndsSoonWithoutAnAnswerAndTheNextTryJoinsItsRead() async throws {
        let isAnswered = await holdReads()
        let goesOn = OSAllocatedUnfairLock(initialState: false)
        let host = host(lastStoreWrite: { goesOn.withLock { $0 } ? .now : nil }, answerWait: .milliseconds(50))

        let first = try await host.pay(requestId, plan: lightningPlan)

        XCTAssertEqual(first.result, unanswered)
        XCTAssertNil(first.attempt)
        var calls = await wallet.calls
        XCTAssertEqual(calls, ["receive"], "Paykit isn't told to pay")

        goesOn.withLock { $0 = true }
        async let second = host.pay(requestId, plan: lightningPlan)
        try await Task.sleep(for: .milliseconds(100))
        isAnswered.withLock { $0 = true }
        let paid = try await second.result
        XCTAssertEqual(paid, .outcome(.pending(attemptId: "a1")))
        calls = await wallet.calls
        XCTAssertEqual(calls, ["receive", "pay"])
    }

    func testAPeriodsPaymentAndItsReviewEndSoonWithoutAnAnswer() async throws {
        let wallet = try XCTUnwrap(wallet)
        let start = Date().paykitMs - dayMs / 2
        try await wallet.set(recurring: [recurring(status: .subscribed, payee: key(3).bytes, startsAt: start)])
        let destinations = FakeDestinations([destination(PaykitBitcoin.lightningBolt11)], plans: plans)
        let host = host(answerWait: .milliseconds(50), destinations: destinations)
        let requests = try await host.incomingRequests()
        let due = try XCTUnwrap(requests.first)
        let isAnswered = await holdReads()
        defer { isAnswered.withLock { $0 = true } }

        let paid = try await host.pay(due, plan: lightningPlan).result
        XCTAssertEqual(paid, unanswered)
        do {
            _ = try await host.destinations(of: due)
            XCTFail("Expected no review")
        } catch {
            XCTAssertEqual(PaymentRequestObstacle(opening: error), .contactUnchecked)
        }

        let (periodCalls, previews) = await (wallet.periodCalls.count, destinations.periods.count)
        XCTAssertEqual([periodCalls, previews], [0, 0])
    }

    func testAReviewClosedDuringItsReadEndsAtOnceAndMakesNoOtherRead() async throws {
        let wallet = try XCTUnwrap(wallet)
        let start = Date().paykitMs - dayMs / 2
        try await wallet.set(recurring: [recurring(status: .subscribed, payee: key(3).bytes, startsAt: start)])
        await wallet.set(catchUpError: WalletError.OutcomeUnknown(failure: PaykitFakeFailure(code: "transport_no_answer")))
        for endsRead in [true, false] {
            let destinations = FakeDestinations([destination(PaykitBitcoin.lightningBolt11)], plans: plans)
            let host = host(answerWait: .seconds(4), destinations: destinations)
            let requests = try await host.incomingRequests()
            let due = try XCTUnwrap(requests.first)
            let isAnswered = await holdReads()
            defer { isAnswered.withLock { $0 = true } }
            let before = await wallet.calls.count

            let review = Task { try await host.destinations(of: due) }
            await eventually("the read began") { await wallet.calls.count > before }
            let closed = ContinuousClock.now
            review.cancel()
            isAnswered.withLock { $0 = endsRead }

            do {
                _ = try await review.value
                XCTFail("Expected no review")
            } catch {
                XCTAssertTrue(error is CancellationError, "\(error)")
            }
            XCTAssertLessThan(ContinuousClock.now - closed, .seconds(2))
            let reads = await wallet.calls.count - before
            XCTAssertEqual(reads, 1, "The read ended: \(endsRead)")
        }
    }

    func testAClosedReviewLeavesThePaymentWhoseReadItWaitedFor() async throws {
        let (wallet, id) = try (XCTUnwrap(wallet), requestId)
        let isAnswered = await holdReads()
        defer { isAnswered.withLock { $0 = true } }
        let destinations = FakeDestinations([destination(PaykitBitcoin.lightningBolt11)], plans: plans)
        let walletsAsked = OSAllocatedUnfairLock(initialState: 0)
        let host = host(destinations: destinations, openWallet: {
            walletsAsked.withLock { $0 += 1 }
            return wallet
        })

        let payment = Task { try await host.pay(id, plan: self.lightningPlan).result }
        await eventually("the read began") { await wallet.calls == ["receive"] }
        let before = walletsAsked.withLock { $0 }
        let review = Task { try await host.destinations(of: id, held: nil, hasRates: false) }
        await eventually("the review waits for that read") { walletsAsked.withLock { $0 } > before }
        review.cancel()

        do {
            _ = try await review.value
            XCTFail("Expected no review")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertFalse(isAnswered.withLock { $0 })
        isAnswered.withLock { $0 = true }
        let paid = try await payment.value
        XCTAssertEqual(paid, .outcome(.pending(attemptId: "a1")))
        let calls = await wallet.calls
        XCTAssertEqual(calls, ["receive", "pay"])
    }

    func testAPaymentCancelledDuringItsReadStillEndsAsOneWithoutAnAnswer() async throws {
        let (wallet, id) = try (XCTUnwrap(wallet), requestId)
        let isAnswered = await holdReads()
        defer { isAnswered.withLock { $0 = true } }
        let host = host(answerWait: .milliseconds(200))

        let payment = Task { try await host.pay(id, plan: self.lightningPlan).result }
        await eventually("the read began") { await wallet.calls == ["receive"] }
        payment.cancel()

        let result = try await payment.value
        XCTAssertEqual(result, unanswered)
        XCTAssertEqual(host.paymentsNeverMade, [PaykitIncomingRequest.ID(request: id)])
    }

    func testAReadThatEndsWithoutAnAnswerIsMadeOnceMoreBeforeAPaymentByHand() async throws {
        let wallet = try XCTUnwrap(wallet)
        let noAnswer = WalletError.OutcomeUnknown(failure: PaykitFakeFailure(code: "transport_no_answer"))
        let reads = OSAllocatedUnfairLock(initialState: 0)
        for (answersSecond, expected) in [(true, ["receive", "receive", "pay"]), (false, ["receive", "receive"])] {
            await wallet.set(catchUpError: noAnswer)
            reads.withLock { $0 = 0 }
            await wallet.set(duringCatchUp: {
                let read = reads.withLock { $0 += 1; return $0 }
                if read == 2, answersSecond {
                    await wallet.set(catchUpError: nil)
                }
            })
            let before = await wallet.calls.count

            let result = try await host().pay(requestId, plan: lightningPlan).result

            XCTAssertEqual(result, answersSecond ? .outcome(.pending(attemptId: "a1")) : unanswered)
            let calls = await wallet.calls.dropFirst(before)
            XCTAssertEqual(Array(calls), expected)
        }
    }

    func testAReadMadeOnceMoreBeforeAPaymentByHandHasTheWholeWaitAgain() async throws {
        let wallet = try XCTUnwrap(wallet)
        await wallet.set(catchUpError: WalletError.OutcomeUnknown(failure: PaykitFakeFailure(code: "transport_no_answer")))
        let reads = OSAllocatedUnfairLock(initialState: 0)
        await wallet.set(duringCatchUp: {
            try? await Task.sleep(for: .milliseconds(1200))
            if reads.withLock({ $0 += 1; return $0 }) == 2 {
                await wallet.set(catchUpError: nil)
            }
        })

        let result = try await host(answerWait: .seconds(2)).pay(requestId, plan: lightningPlan).result

        XCTAssertEqual(result, .outcome(.pending(attemptId: "a1")))
    }

    func testAPaymentByHandWaitsWhileItsReadGoesOnAndEndsSoonAfterAlsoWhileAnotherPaymentRuns() async throws {
        let (plans, plan) = try (XCTUnwrap(plans), lightningPlan)
        let isAnswered = await holdReads()
        defer { isAnswered.withLock { $0 = true } }
        let wait = Duration.milliseconds(50)
        let lastWrite = ContinuousClock.now + .milliseconds(500)

        let slow = try await host(lastStoreWrite: { min(.now, lastWrite) }, answerWait: wait).pay(requestId, plan: plan).result
        XCTAssertEqual(slow, unanswered)
        XCTAssertGreaterThan(ContinuousClock.now, lastWrite)

        let (started, hasStarted) = AsyncStream.makeStream(of: Void.self)
        let isOtherOver = OSAllocatedUnfairLock(initialState: false)
        let other = Task {
            try await plans.during(plan) {
                plans.began(attemptId: "other")
                hasStarted.yield()
                try? await Task.sleep(for: .seconds(5))
                isOtherOver.withLock { $0 = true }
            }
        }
        for await _ in started {
            break
        }
        let next = try await host(answerWait: wait).pay(requestId, plan: plan).result
        XCTAssertEqual(next, unanswered)
        XCTAssertFalse(isOtherOver.withLock { $0 })
        other.cancel()
        try await other.value
        let calls = await wallet.calls
        XCTAssertFalse(calls.contains("pay"))
    }

    @MainActor
    func testARequestWhosePaymentGotNoAnswerIsPayableAtOnceAndItsReviewEndsAsSoonAsThePayment() async throws {
        let request = try request(from: key(1).bytes)
        await wallet.set(requests: [request])
        let destinations = FakeDestinations([destination(PaykitBitcoin.lightningBolt11)], plans: plans)
        let host = host(answerWait: .milliseconds(200), destinations: destinations)
        let checks = PaykitPaymentChecks(url: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let model = PaymentRequestsModel(host: host, checks: checks, isWalletPaused: { false })
        let id = PaykitIncomingRequest.ID(request: request.id)
        let following = Task { await model.follow() }
        defer { following.cancel() }
        await eventually("the list offers Pay") { model.active.map(\.canPay) == [true] }
        await model.load()
        let isAnswered = await holdReads()
        defer { isAnswered.withLock { $0 = true } }
        // The wallet lists nothing while it reads.
        await wallet.set(duringRequests: {
            while !isAnswered.withLock({ $0 }) {
                try? await Task.sleep(for: .milliseconds(10))
            }
        })
        PaykitWalletReads.shared.expire()
        let listReads = await wallet.requestReads

        async let payment = host.pay(request.id, plan: lightningPlan)
        await eventually("the request shows as being paid") { model.incoming.map(\.status) == [.beingPaid] }
        await eventually("the list is read again") { await wallet.requestReads > listReads }
        let result = try await payment.result
        XCTAssertEqual(result, unanswered)
        await eventually("the list offers Pay again") { model.active.map(\.canPay) == [true] }
        XCTAssertFalse(isAnswered.withLock { $0 }, "It doesn't wait for the wallet's lists")
        XCTAssertNil(model.obstacle(toPaying: id))
        do {
            _ = try await host.destinations(of: request.id, held: nil, hasRates: false)
            XCTFail("Expected no review")
        } catch {
            XCTAssertEqual(PaymentRequestObstacle(opening: error), .contactUnchecked)
        }

        isAnswered.withLock { $0 = true }
        let paid = try await host.pay(request.id, plan: lightningPlan).result
        XCTAssertEqual(paid, .outcome(.pending(attemptId: "a1")))
        XCTAssertEqual(model.obstacle(toPaying: id), .beingPaid, "Paykit was told to pay this time")
    }

    func testARequestWhosePaymentWasNeverMadeIsWhatItWasBefore() throws {
        let cases: [(OneTimeRequestStatus, PaykitIncomingRequest.Status)] = [(.open, .payable), (.held, .held)]
        for (listed, status) in cases {
            let request = PaykitIncomingRequest(oneTime(payee: requestId.payee, status: listed), payee: "pubkypayee")
            let expiry = try XCTUnwrap(request.expiresAt)
            let before = expiry.addingTimeInterval(-1)
            let ids: Set = [request.id]
            XCTAssertEqual(request.shown(beingPaid: [], at: before).status, status)

            let paying = request.shown(beingPaid: ids, at: before)

            XCTAssertEqual(paying.status, .beingPaid)
            XCTAssertEqual(paying.shown(beingPaid: [], at: before).status, .beingPaid, "It may have been paid")
            XCTAssertEqual(paying.shown(beingPaid: [], neverMade: ids, at: before).status, status)
            XCTAssertEqual(paying.shown(beingPaid: [], neverMade: ids, at: expiry).status, .expired)
            XCTAssertEqual(paying.shown(beingPaid: ids, neverMade: ids, at: expiry).status, .beingPaid, "Another try is under way")
        }
    }

    /// What the read brings is then written before another identity takes over.
    func testAClosingWalletWaitsForTheReadThatAPaymentLeftBehind() async throws {
        let (isAnswered, isReadOver) = (OSAllocatedUnfairLock(initialState: false), OSAllocatedUnfairLock(initialState: false))
        await wallet.set(duringCatchUp: {
            while !isAnswered.withLock({ $0 }) {
                try? await Task.sleep(for: .milliseconds(10))
            }
            isReadOver.withLock { $0 = true }
        })
        let host = host(answerWait: .milliseconds(50))
        let result = try await host.pay(requestId, plan: lightningPlan).result
        XCTAssertEqual(result, unanswered)

        let closing = Task {
            await host.walletClosed()
            return isReadOver.withLock { $0 }
        }
        try await Task.sleep(for: .milliseconds(100))
        isAnswered.withLock { $0 = true }

        let isClosedAfterRead = await closing.value
        XCTAssertTrue(isClosedAfterRead)
    }

    /// The review of 1500 sats to a contact, who listed `address` for this wallet when Send opened.
    @MainActor
    private struct ContactReview {
        let app = AppViewModel()
        let host: PaykitWalletRequests

        init(of contact: String, at address: String, host: PaykitWalletRequests) {
            self.host = host
            app.contactPaymentContext = ContactPaymentContext(publicKey: contact, destinations: [Self.listed(address, 1)])
            app.scannedOnchainInvoice = OnChainInvoice(address: address, amountSatoshis: 0, label: nil, message: nil, params: nil)
        }

        static func listed(_ address: String, _ sats: UInt64 = 1500) -> PaykitDestination {
            PaykitDestination(
                appId: Data([4]), endpoint: "btc-regtest-p2wpkh", payload: address, payloadHash: Data(address.utf8),
                amount: PaykitBitcoin.amount(sats: sats)
            )
        }

        func show(again: Bool = false) async throws {
            try await app.previewContactPayment(PaykitAmount(asset: .btc, atomic: 1500), again: again, host: host) {
                .onChain(invoice: OnChainInvoice(address: $0, amountSatoshis: 0, label: nil, message: nil, params: nil))
            }
        }

        func pay() async throws -> PaykitPayment? {
            let send = try PaykitSend(context: XCTUnwrap(app.contactPaymentContext), host: host)
            return try await send.pay(send.plan(rail: .onchain, sats: 1500, destination: app.paykitDestination), isShown: { true })
        }
    }

    @MainActor
    func testAnAddressReplacedBetweenReviewAndTapIsReviewedAgainBeforeAnythingIsPaid() async throws {
        let destinations = FakeDestinations([ContactReview.listed("bcrt1qold")], plans: plans)
        let review = try ContactReview(
            of: key(1).publicKey, at: "bcrt1qold", host: host(destinations: destinations, canPayWithoutRequest: true)
        )
        try await review.show()

        await destinations.set(destinations: [ContactReview.listed("bcrt1qnew")])
        do {
            _ = try await review.pay()
            XCTFail("The review showed another address")
        } catch is PaykitDestinationChanged {}
        var paid = await destinations.paid
        XCTAssertEqual(paid.count, 0)

        try await review.show(again: true)
        XCTAssertEqual(review.app.scannedOnchainInvoice?.address, "bcrt1qnew")
        paid = await destinations.paid
        XCTAssertEqual(paid.count, 0, "The new review pays nothing by itself")

        let payment = try await review.pay()
        paid = await destinations.paid
        XCTAssertEqual(payment?.result, .outcome(.pending(attemptId: "a1")))
        XCTAssertEqual(paid.map(\.options.expectedPayloadHash), [Data("bcrt1qnew".utf8)])
    }

    @MainActor
    func testAContactWhoseAppsSendNoListsAnyMoreIsReviewedAgainAtItsPublicDetails() async throws {
        let contact = try key(1).publicKey
        let destinations = FakeDestinations([ContactReview.listed("bcrt1qown")], plans: plans)
        let review = ContactReview(
            of: contact, at: "bcrt1qown", host: host(destinations: destinations, canPayWithoutRequest: true, contacts: [contact])
        )
        try await review.show()

        await destinations.set(destinations: [ContactReview.listed("bcrt1qpublic")])
        await destinations.refusePrivate(.Permanent(failure: PaykitFakeFailure(code: "no_private_lists")))
        do {
            let payment = try await review.pay()
            XCTFail("The review showed its own address: \(String(describing: payment))")
        } catch is PaykitDestinationChanged {}

        try await review.show(again: true)
        XCTAssertEqual(review.app.scannedOnchainInvoice?.address, "bcrt1qpublic")
        XCTAssertEqual(review.app.paykitDestination?.isPublic, true)
        var paid = await destinations.paid
        XCTAssertEqual(paid.count, 0, "The new review pays nothing by itself")

        let payment = try await review.pay()
        paid = await destinations.paid
        XCTAssertEqual(payment?.result, .outcome(.pending(attemptId: "a1")))
        XCTAssertEqual(paid.map(\.options.expectedPayloadHash), [Data("bcrt1qpublic".utf8)])
        XCTAssertEqual(paid.map(\.options.publicEndpointsConfirmed), [true])
    }

    func testAContactsLnurlWithoutAnInvoiceIsReviewedAgainOnlyOnceTheContactListsAnotherWay() async throws {
        let contact = try key(1)
        let lnurl = destination(PaykitBitcoin.lightningLnurl, payload: "lnurl1old")
        let destinations = FakeDestinations([lnurl], plans: plans)
        let host = host(destinations: destinations, canPayWithoutRequest: true, lnurl: .fake(limits: (1000, 9_000_000)))
        let plan = PaykitPaymentPlan(rail: .lightning, amountSats: 1500, destination: lnurl)

        do {
            _ = try await host.payContact(contact.publicKey, plan: plan)
            XCTFail("Its server gave no invoice")
        } catch is Bitkit.AppError {}
        await destinations.set(destinations: [])
        do {
            _ = try await host.payContact(contact.publicKey, plan: plan)
            XCTFail("Where else it goes isn't known")
        } catch is Bitkit.AppError {}

        await destinations.set(destinations: [destination(PaykitBitcoin.lightningLnurl, payload: "lnurl1new")])
        var payment = try await host.payContact(contact.publicKey, plan: plan)

        XCTAssertEqual(payment.result, .refused(code: "destination_changed"), "The review then shows the new one")

        await destinations.refusePrivate(.Permanent(failure: PaykitFakeFailure(code: "no_private_lists")))
        payment = try await host.payContact(contact.publicKey, plan: plan)

        XCTAssertEqual(payment.result, .refused(code: "destination_changed"), "The review then shows its public details")
        let paid = await destinations.paid
        XCTAssertEqual(paid.count, 0)
    }

    func testAPaymentToAContactEndsOnceTheirLnurlGaveNoInvoiceInTime() async throws {
        let contact = try key(1)
        let lnurl = destination(PaykitBitcoin.lightningLnurl, payload: "lnurl1old")
        let destinations = FakeDestinations([destination(PaykitBitcoin.lightningLnurl, payload: "lnurl1new")], plans: plans)
        var silent = PaykitLnurlPay.fake(limits: (1000, 9_000_000))
        silent.limit = .milliseconds(100)
        silent.invoice = { _, _, _ in
            try? await Task.sleep(for: .seconds(1))
            return Self.invoice
        }
        let host = host(destinations: destinations, canPayWithoutRequest: true, lnurl: silent)

        do {
            let payment = try await host.payContact(
                contact.publicKey, plan: PaykitPaymentPlan(rail: .lightning, amountSats: 1500, destination: lnurl)
            )
            XCTFail("Its service gave no invoice: \(payment)")
        } catch {
            XCTAssertTrue(error is Bitkit.AppError, "\(error)")
        }

        let asks = await destinations.contactAsks
        XCTAssertEqual(asks, 0, "To find another way would take as long once more")
        XCTAssertNil(host.contactHold(contact.publicKey))
    }

    func testAContactsPaymentPaykitCantTellTheOutcomeOfIsNeverRefused() async throws {
        let contact = try key(1)
        let destinations = FakeDestinations([destination("btc-regtest-p2wpkh")], plans: plans)
        await destinations.set(begins: "a1")
        let host = host(destinations: destinations, canPayWithoutRequest: true)
        let errors: [WalletError] = [
            .OutcomeUnknown(failure: PaykitFakeFailure(code: "outcome_unknown")), .Storage(failure: .Unknown),
        ]
        for error in errors {
            let answers: [Result<PaymentResult, Error>] = [
                .failure(error), .success(PaymentResult(decision: .error(error: error), publicFailures: [])),
            ]
            for answer in answers {
                await destinations.set(answer: answer)

                let result = try await host.payContact(contact.publicKey, plan: reviewedPlan(contact, host)).result

                XCTAssertEqual(result, .unknown, "\(answer)")
            }
        }
    }

    // Paykit takes every payment without a request for a new one. Its call can stay open for long.

    /// Pays two contacts, the second while the first payment has no answer. `attempt` is the one that the payment method began for
    /// it by then. Returns whom Paykit was asked to pay, and why the second payment wasn't made.
    @MainActor
    private func pay(
        _ first: String, thenPay second: String, begins attempt: String? = nil
    ) async throws -> (paid: [Data], refusal: Error?) {
        let shown = destination("btc-regtest-p2wpkh")
        let plan = PaykitPaymentPlan(rail: .onchain, amountSats: 1500, destination: shown)
        let destinations = FakeDestinations([shown], plans: plans)
        await destinations.set(begins: attempt)
        let (unanswered, answer) = AsyncStream<Void>.makeStream()
        await destinations.set(beforeFirstAnswer: { for await _ in unanswered {} })
        let (wallet, walletsAsked) = (wallet, OSAllocatedUnfairLock(initialState: 0))
        let host = host(destinations: destinations, canPayWithoutRequest: true, openWallet: {
            walletsAsked.withLock { $0 += 1 }
            return wallet
        })

        XCTAssertNil(host.contactHold(first))
        let paying = Task { try await host.payContact(first, plan: plan) }
        await eventually("Paykit is asked for the first payment") { await destinations.paid.count == 1 }
        XCTAssertEqual(host.contactHold(first), .underWay)
        XCTAssertEqual(host.contactHold(second), first == second ? .underWay : nil)
        var refusal: Error?
        let payingNext = Task {
            do {
                _ = try await host.payContact(second, plan: plan)
            } catch {
                refusal = error
            }
        }
        await eventually("the second payment is refused or goes on") { refusal != nil || walletsAsked.withLock { $0 } == 2 }
        answer.finish()
        _ = try await paying.value
        await payingNext.value
        XCTAssertNil(host.contactHold(first))
        return await (destinations.paid.map(\.payee), refusal)
    }

    func testAContactIsPaidOnceWhileItsPaymentHasNoAnswer() async throws {
        let contact = try key(1)
        for attempt in [nil, "a1"] {
            let (paid, refusal) = try await pay(contact.publicKey, thenPay: contact.publicKey, begins: attempt)

            XCTAssertEqual(paid, [contact.bytes], "begun: \(attempt != nil)")
            XCTAssertEqual(refusal.map { sendFailureMessage(for: $0) }, t("usdt__error_pending"), "begun: \(attempt != nil)")
        }
    }

    /// Also after the payment method made the first payment, as only Paykit's answer says that it knows of it.
    @MainActor
    func testAContactWhosePaymentWentThroughWaitsForPaykitsAnswerBeforeTheNextOne() async throws {
        let contact = try key(1)
        let destinations = FakeDestinations([destination("btc-regtest-p2wpkh")], plans: plans)
        await destinations.set(begins: "a1")
        let (unanswered, answer) = AsyncStream<Void>.makeStream()
        await destinations.set(beforeFirstAnswer: { for await _ in unanswered {} })
        let journal = PaykitMethodJournal(store: PaykitMemoryJournalStore([openAttempt]))
        let host = host(destinations: destinations, canPayWithoutRequest: true, journal: journal)
        let plan = try await reviewedPlan(contact, host)
        var sent: PaykitPayment?
        let paying = Task { sent = try await host.payContact(contact.publicKey, plan: plan) }
        await eventually("Paykit is asked for the payment") { await destinations.paid.count == 1 }

        try journal.update("a1") { $0.state = .paid }

        await eventually("the payment is answered") { sent != nil }
        XCTAssertEqual(sent?.result.attemptId, "a1")
        XCTAssertEqual(host.contactHold(contact.publicKey), .underWay)
        answer.finish()
        try await paying.value
        await eventually("Paykit answered") { host.contactHold(contact.publicKey) == nil }
        let paid = await destinations.paid
        XCTAssertEqual(paid.count, 1)
    }

    /// The user reviewed it before knowing how the earlier payment ended.
    func testAReviewFromBeforeAnEarlierPaymentEndedIsNotPaid() async throws {
        let contact = try key(1)
        let destinations = FakeDestinations([destination("btc-regtest-p2wpkh")], plans: plans)
        let host = host(destinations: destinations, canPayWithoutRequest: true)
        let (first, second) = try await (reviewedPlan(contact, host), reviewedPlan(contact, host))
        let unsent = WalletError.RetryLater(failure: PaykitFakeFailure(code: "transport"))
        await destinations.set(answer: .success(PaymentResult(decision: .error(error: unsent), publicFailures: [])))
        _ = try await host.payContact(contact.publicKey, plan: first)
        await destinations.set(answer: .success(PaymentResult(decision: .outcome(outcome: .pending(attemptId: "a1")), publicFailures: [])))
        _ = try await host.payContact(contact.publicKey, plan: first)

        let stale = try await host.payContact(contact.publicKey, plan: second)

        XCTAssertEqual(stale, PaykitPayment(result: .refused(code: "destination_changed"), attempt: nil))
        let paid = await destinations.paid
        XCTAssertEqual(paid.count, 2, "The one that sent nothing can be tried again from its review")
        _ = try await host.payContact(contact.publicKey, plan: reviewedPlan(contact, host))
        let paidAfterReview = await destinations.paid
        XCTAssertEqual(paidAfterReview.count, 3)
    }

    func testNothingWaitsForAnAttemptOnceItsPaymentHasAnAnswer() async throws {
        let contact = try key(1)
        let destinations = FakeDestinations([destination("btc-regtest-p2wpkh")], plans: plans)
        let journal = PaykitMethodJournal(store: PaykitMemoryJournalStore([openAttempt]))
        let host = host(destinations: destinations, canPayWithoutRequest: true, journal: journal)
        let answers: [Result<PaymentResult, Error>] = [
            .success(PaymentResult(decision: .outcome(outcome: .pending(attemptId: "a1")), publicFailures: [])),
            .success(PaymentResult(decision: .outcome(outcome: .failed(attemptId: "a1", reason: "no route")), publicFailures: [])),
            .failure(WalletError.Storage(failure: .Unknown)),
        ]
        await destinations.set(begins: "a1")
        for answer in answers {
            await destinations.set(answer: answer)
            _ = try await host.payContact(contact.publicKey, plan: reviewedPlan(contact, host))
            XCTAssertEqual(journal.waiting.keys.sorted(), [], "\(answer)")
            XCTAssertEqual(journal.payCounts.keys.sorted(), [], "\(answer)")
        }
    }

    func testThePaysOfAnAttemptAreCountedOnlyWhileOneRunsOrItsPaymentHasNoAnswer() throws {
        let journal = PaykitMethodJournal(store: PaykitMemoryJournalStore([openAttempt]))
        journal.payStarted("a1")
        journal.whenPaid("a1") { _ in }
        try journal.update("a1") { $0.state = .paid }
        journal.payEnded("a1")
        journal.payStarted("a1")
        journal.payEnded("a1")
        let pays = journal.pays(of: "a1")
        XCTAssertFalse(pays.isRunning)
        XCTAssertEqual(pays.changes, 4, "Paykit's own answer is still to come")
        journal.stopWaiting(for: "a1")
        XCTAssertEqual(journal.payCounts.keys.sorted(), [])

        journal.payStarted("a2")
        journal.whenPaid("a2") { _ in }
        journal.stopWaiting(for: "a2")
        XCTAssertTrue(journal.pays(of: "a2").isRunning)
        XCTAssertTrue(journal.pays.isRunning)
        journal.payEnded("a2")
        XCTAssertEqual(journal.payCounts.keys.sorted(), [])

        // As one that goes on after a restart, which nobody waits for.
        journal.payStarted("a3")
        journal.payEnded("a3")
        XCTAssertEqual(journal.payCounts.keys.sorted(), [])
        XCTAssertFalse(journal.pays.isRunning)
        XCTAssertEqual(journal.pays.changes, 8, "Those of all attempts")
    }

    /// Neither the one that ended before the store was removed, nor the one that ends after that.
    @MainActor
    func testTheNextStoreKnowsNothingOfTheContactsPaidBefore() async throws {
        let contact = try key(1)
        let destinations = FakeDestinations([destination("btc-regtest-p2wpkh")], plans: plans)
        let (unanswered, answer) = AsyncStream<Void>.makeStream()
        await destinations.set(beforeFirstAnswer: { for await _ in unanswered {} })
        let host = host(destinations: destinations, canPayWithoutRequest: true)
        let plan = try await reviewedPlan(contact, host)
        let paying = Task { try await host.payContact(contact.publicKey, plan: plan) }
        await eventually("Paykit is asked for the payment") { await destinations.paid.count == 1 }

        host.storeRemoved()

        XCTAssertNil(host.contactHold(contact.publicKey))
        answer.finish()
        _ = try await paying.value
        // The next store's review knows of no payment before either.
        let payment = try await host.payContact(contact.publicKey, plan: plan)
        XCTAssertEqual(payment.result, .outcome(.pending(attemptId: "a1")), "The earlier payment is another store's")

        host.storeRemoved()

        let last = try await reviewedPlan(contact, host)
        XCTAssertEqual(last.destination?.earlierPayments, 0)
    }

    private func reviewedPlan(_ contact: Key, _ host: PaykitWalletRequests) async throws -> PaykitPaymentPlan {
        let shown = try await host.destinations(
            ofContact: contact.publicKey, amount: PaykitBitcoin.amount(sats: 1500), isEntered: true, isPublic: false
        )
        return PaykitPaymentPlan(rail: .onchain, amountSats: 1500, destination: shown.first)
    }

    @MainActor
    func testAnotherContactIsPaidWhileAPaymentWaitsForPaykitsAnswer() async throws {
        let (contact, other) = try (key(1), key(2))
        let destinations = FakeDestinations([destination("btc-regtest-p2wpkh")], plans: plans)
        await destinations.set(begins: "a1")
        let (unanswered, answer) = AsyncStream<Void>.makeStream()
        await destinations.set(beforeFirstAnswer: { for await _ in unanswered {} })
        let host = host(destinations: destinations, canPayWithoutRequest: true)
        let (plan, otherPlan) = try await (reviewedPlan(contact, host), reviewedPlan(other, host))
        let paying = Task { try await host.payContact(contact.publicKey, plan: plan) }
        await eventually("Paykit is asked for the payment") { await destinations.paid.count == 1 }

        var sent: PaykitPayment?
        let payingOther = Task { sent = try await host.payContact(other.publicKey, plan: otherPlan) }
        await eventually("the other contact is paid") { sent != nil }

        XCTAssertEqual(host.contactHold(contact.publicKey), .underWay)
        answer.finish()
        _ = try await paying.value
        try await payingOther.value
        let paid = await destinations.paid
        XCTAssertEqual(paid.map(\.payee), [contact.bytes, other.bytes])
        XCTAssertTrue(plans.isIdle, "Nothing is kept of either contact")
    }

    func testAPaymentToAnotherContactIsNotRefused() async throws {
        let (contact, other) = try (key(1), key(2))

        let (paid, refusal) = try await pay(contact.publicKey, thenPay: other.publicKey)

        XCTAssertEqual(paid, [contact.bytes, other.bytes])
        XCTAssertNil(refusal)
    }

    /// Also when the answer is that the payment goes on.
    func testAContactCanBePaidAgainOnceItsPaymentHasAnAnswer() async throws {
        let contact = try key(1)
        let destinations = FakeDestinations([destination("btc-regtest-p2wpkh")], plans: plans)
        let host = host(destinations: destinations, canPayWithoutRequest: true)
        let open = PaymentResult(decision: .outcome(outcome: .pending(attemptId: "a1")), publicFailures: [])
        let answers: [Result<PaymentResult, Error>] = [
            .success(open), .failure(WalletError.RetryLater(failure: PaykitFakeFailure(code: "transport"))),
            .failure(WalletError.Storage(failure: .Unknown)),
        ]

        for (count, answer) in answers.enumerated() {
            await destinations.set(answer: answer)
            let plan = try await reviewedPlan(contact, host)

            _ = try? await host.payContact(contact.publicKey, plan: plan)

            let paid = await destinations.paid
            XCTAssertEqual(paid.count, count + 1, "\(answer)")
            XCTAssertNil(host.contactHold(contact.publicKey), "\(answer)")
        }
    }

    func testAPaymentThatNamesNoDestinationIsNotMade() async throws {
        let contact = try key(1)
        let destinations = FakeDestinations([], plans: plans)
        let host = host(destinations: destinations, canPayWithoutRequest: true)
        let unnamed = PaykitPaymentPlan(rail: .lightning, amountSats: 1500)

        for pay in [{ try await host.pay(self.requestId, plan: unnamed) }, { try await host.payContact(contact.publicKey, plan: unnamed) }] {
            do {
                _ = try await pay()
                XCTFail("Paykit would pick where it goes")
            } catch {
                XCTAssertEqual(error as? PaykitRequestsError, .unnamedDestination)
            }
        }
        let (calls, paid) = await (wallet.payCalls, destinations.paid)
        XCTAssertTrue(calls.isEmpty && paid.isEmpty)
    }

    func testARequestCantBeReviewedWithoutAnOpenWallet() async throws {
        do {
            _ = try await host().destinations(of: requestId, held: nil, hasRates: false)
            XCTFail("Nothing says where it goes")
        } catch {
            XCTAssertEqual(error as? PaykitRequestsError, .walletUnavailable)
        }
    }

    func testAnUnclearPaymentStillNamesItsAttempt() async throws {
        let unclear = WalletError.OutcomeUnknown(failure: PaykitFakeFailure(code: "outcome_unknown", refusal: nil))
        await wallet.set(payResult: PaymentResult(decision: .error(error: unclear), publicFailures: []))
        let attempt = PaykitMethodAttempt(
            attemptId: "a1", endpoint: PaykitBitcoin.lightningBolt11, payload: "lnbcrt1", amountValue: "0.000015", rail: .lightning,
            createdAtMs: 1
        )
        journalStore = PaykitMemoryJournalStore([attempt])
        let plans = try XCTUnwrap(plans)
        await wallet.set(beforePaying: { plans.began(attemptId: "a1") })

        let payment = try await host().pay(requestId, plan: lightningPlan)

        XCTAssertEqual(payment, PaykitPayment(result: .unknown, attempt: attempt), "Its pending screen follows the attempt")
        XCTAssertTrue(plans.isIdle)
    }

    func testPayingARequestNeverUsesThePayeesPublicEndpoints() async throws {
        let contact = try key(1)
        await wallet.set(requests: [oneTime(payee: contact.bytes)])
        let savings = PaykitPaymentPlan(rail: .onchain, amountSats: 1500, satsPerVbyte: 5, savingsFeeCapSats: 700)

        for plan in [lightningPlan, savings, .spending(sats: 1500, onchainFeeCapSats: 300)] {
            _ = try await host().pay(requestId, plan: named(plan))
        }

        let options = await wallet.payCalls.map(\.options)
        XCTAssertEqual(options.count, 3)
        XCTAssertTrue(options.allSatisfy { !$0.publicEndpointsConfirmed })
    }

    /// Anyone may pay a public address, so its owner can't tell that a payment there was for the request.
    func testARequestABillingPeriodAndAnAllowancePaymentNeverGoToAPublicAddress() async throws {
        let wallet = try XCTUnwrap(wallet)
        let payee = try key(3).bytes
        let request = oneTime(payee: payee)
        await wallet.set(requests: [request])
        await wallet.set(recurring: [recurring(status: .subscribed, payee: payee, startsAt: Date().paykitMs - dayMs / 2)])
        // One that fails leaves the request to a second try.
        await wallet.set(payResult: PaymentResult(
            decision: .outcome(outcome: .failed(attemptId: "a1", reason: "no route")), publicFailures: []
        ))
        let listed = destination(PaykitBitcoin.lightningBolt11, payload: "listed")
        let own = PaykitDestination(
            appId: Data([4]), endpoint: PaykitBitcoin.lightningBolt11, payload: "own", payloadHash: Data([8]), amount: listed.amount
        )
        let open = destination("btc-regtest-p2wpkh", payload: "public")

        for ways in [[listed], [own], [listed, own]] {
            let destinations = FakeDestinations(ways, publicDestinations: [open], plans: plans)
            let host = host(destinations: destinations)
            let due = try await host.incomingRequests()
            XCTAssertEqual(due.count, 2)
            let before = await (wallet.payCalls.count, wallet.periodCalls.count, wallet.allowancePayCalls.count)

            for _ in ["the first try", "Try Again"] {
                for request in due {
                    let offered = try await host.destinations(of: request)
                    XCTAssertEqual(offered, ways)
                    let plan = PaykitPaymentPlan(rail: .lightning, amountSats: 1500, destination: offered[0])
                    if request.period == nil {
                        _ = try await host.pay(request.requestId, plan: plan)
                    } else {
                        _ = try await host.pay(request, plan: plan)
                    }
                }
                _ = try await host.payAutomatically(request, allowance: Data([1]), sats: 1500, isDue: { true })
            }

            let asked = await destinations.asked
            XCTAssertEqual(asked.count, 6)
            XCTAssertTrue(asked.allSatisfy { !$0.publicEndpointsConfirmed })
            let paid = await wallet.payCalls.map(\.options).dropFirst(before.0) + wallet.periodCalls.map(\.call.options).dropFirst(before.1)
            XCTAssertEqual(paid.map(\.expectedPayloadHash), Array(repeating: ways[0].payloadHash, count: 4))
            XCTAssertTrue(paid.allSatisfy { !$0.publicEndpointsConfirmed })
            let automatic = await wallet.allowancePayCalls.dropFirst(before.2).map(\.endpoint)
            XCTAssertEqual(automatic, [PaykitBitcoin.lightningBolt11, PaykitBitcoin.lightningBolt11])
        }
    }

    func testARequestWhosePayeeHasOnlyAPublicAddressIsNotPaidAndSaysToTryAgain() async throws {
        let wallet = try XCTUnwrap(wallet)
        let payee = try key(3).bytes
        let request = oneTime(payee: payee)
        await wallet.set(requests: [request])
        await wallet.set(recurring: [recurring(status: .subscribed, payee: payee, startsAt: Date().paykitMs - dayMs / 2)])
        let open = destination("btc-regtest-p2wpkh", payload: "public")
        let destinations = FakeDestinations([], publicDestinations: [open], plans: plans)
        let host = host(destinations: destinations)

        for request in try await host.incomingRequests() {
            for _ in ["the first try", "Try Again"] {
                do {
                    let offered = try await host.destinations(of: request)
                    XCTFail("Offered \(offered)")
                } catch {
                    XCTAssertEqual(PaymentRequestObstacle(opening: error), .waitingForDetails)
                }
            }
        }
        let automatic = try await host.payAutomatically(request, allowance: Data([1]), sats: 1500, isDue: { true })
        XCTAssertEqual(automatic, .refused(code: "waiting_for_list"))

        let asked = await destinations.asked
        XCTAssertEqual(asked.count, 5)
        XCTAssertTrue(asked.allSatisfy { !$0.publicEndpointsConfirmed })
        let calls = await wallet.payCalls.count + wallet.periodCalls.count + wallet.allowancePayCalls.count
        XCTAssertEqual(calls, 0)
        let after = try await host.incomingRequests()
        XCTAssertEqual(after.map(\.status), [.payable, .payable], "They stay the user's to pay")
    }

    func testAContactPaidWithoutARequestIsPaidAtAPublicAddressOnlyWhereThatIsAskedFor() async throws {
        let contact = try key(1)
        let listed = destination(PaykitBitcoin.lightningBolt11, payload: "listed")
        let open = destination("btc-regtest-p2wpkh", payload: "public")
        for (ways, isPublic, expected) in [([listed], false, "listed"), ([listed], true, "public"), ([], true, "public")] {
            let destinations = FakeDestinations(ways, publicDestinations: [open], plans: plans)

            let offered = try await host(destinations: destinations, canPayWithoutRequest: true).destinations(
                ofContact: contact.publicKey, amount: PaykitBitcoin.amount(sats: 1500), isEntered: true, isPublic: isPublic
            )

            XCTAssertEqual(offered.map(\.payload), [expected])
            XCTAssertEqual(offered.map(\.isPublic), [isPublic])
        }
    }

    func testARequestThatMayBePaidIsNeverPaidAgain() async throws {
        let refusals: [(PaymentRefusal, String)] = [
            (PaykitFakeRefusal(.mayBePaid(doubt: doubt(unknown: 3))), "may_be_paid"),
            (PaykitFakeRefusal(.mayBePaid(doubt: doubt(otherAppFailed: 2))), "may_be_paid"),
            (PaykitFakeRefusal(.mayBePaid(doubt: nil)), "may_be_paid"),
            (PaykitFakeRefusal(.attemptFailed, underlying: PaykitFakeRefusal(.mayBePaid(doubt: doubt(pendingAtMethod: 1)))), "attempt_failed"),
        ]
        for (refusal, code) in refusals {
            await wallet.set(payResult: refusing(refusal, code: code))

            let result = try await host().pay(requestId, plan: lightningPlan).result

            XCTAssertEqual(result, .mayBePaid, code)
        }
        let calls = await wallet.payCalls
        XCTAssertEqual(calls.count, refusals.count, "Each Pay asks Paykit once")
        XCTAssertTrue(calls.allSatisfy(\.options.confirmedRefusals.isEmpty))
    }

    func testDetailsReplacedAtTheLastCheckAreReviewedAgain() async throws {
        await wallet.set(payResult: refusing(
            PaykitFakeRefusal(.attemptFailed, underlying: PaykitFakeRefusal(.destination)), code: "attempt_failed"
        ))

        let result = try await host().pay(requestId, plan: lightningPlan).result

        XCTAssertEqual(result, .refused(code: "destination_changed"))
    }

    func testARequestThatEndedByTheLastCheckSaysHow() async throws {
        let ends: [(RefusalKind, String, PaymentRequestObstacle)] = [
            (.cancelled, "cancelled", .unavailable), (.rejected, "rejected", .unavailable), (.notFound, "not_found", .unavailable),
            (.alreadyPaid, "already_paid", .alreadyPaid), (.deadlinePassed, "deadline_passed", .expired),
        ]
        for (kind, code, obstacle) in ends {
            await wallet.set(payResult: refusing(
                PaykitFakeRefusal(.attemptFailed, underlying: PaykitFakeRefusal(kind, code: code)), code: "attempt_failed"
            ))

            let result = try await host().pay(requestId, plan: lightningPlan).result

            XCTAssertEqual(result, .refused(code: code))
            XCTAssertEqual(PaymentRequestObstacle(refusal: code), obstacle, code)
        }
    }

    @MainActor
    func testARateThatGivesAnotherAmountNowBringsTheReviewBackWithIt() async throws {
        let old = price(sats: 1500)
        let new = price(sats: 1600)
        let request = try oneTime(payee: key(1).bytes)
        await wallet.set(requests: [request])
        let shown = try PaykitIncomingRequest(request, payee: key(1).publicKey)
        let destinations = FakeDestinations([destination(PaykitBitcoin.lightningBolt11, confirmations: [old])], plans: plans)
        let host = host(destinations: destinations)
        func pay(_ sats: UInt64) async throws -> PaykitPayment? {
            let offered = try await host.destinations(of: request.id, held: nil, hasRates: false)
            let context = ContactPaymentContext(publicKey: shown.payee, incomingPaymentRequest: shown, destinations: offered)
            let send = PaykitSend(context: context, host: host)
            return try await send.pay(send.plan(rail: .lightning, sats: sats, destination: offered.first), isShown: { true })
        }

        await wallet.set(payResult: PaymentResult(
            decision: .error(error: .NeedsUser(failure: PaykitFakeFailure(code: "destination_changed"))), publicFailures: []
        ))
        do {
            _ = try await pay(1500)
            XCTFail("The review showed another amount")
        } catch is PaykitDestinationChanged {}
        let open = try await host.incomingRequests()
        XCTAssertEqual(open.map(\.status), [.payable])

        await destinations.set(destinations: [
            destination(PaykitBitcoin.lightningBolt11, amount: PaykitBitcoin.amount(sats: 1600), confirmations: [new]),
        ])
        await wallet.set(payResult: PaymentResult(decision: .outcome(outcome: .pending(attemptId: "a1")), publicFailures: []))
        _ = try await pay(1600)

        let options = await wallet.payCalls.map(\.options)
        XCTAssertEqual(options.map(\.expectedAmount), [1500, 1600].map { PaykitBitcoin.amount(sats: $0) })
        XCTAssertTrue(options.first?.confirmedRefusals.first === old)
        XCTAssertTrue(options.last?.confirmedRefusals.first === new)
    }

    func testAPaymentPastTheRequestsDeadlineSaysThatItExpired() async throws {
        await wallet.set(payResult: PaymentResult(
            decision: .error(error: .Permanent(failure: PaykitFakeFailure(code: "deadline_passed", refusal: PaykitFakeRefusal(.deadlinePassed)))),
            publicFailures: []
        ))

        let result = try await host().pay(requestId, plan: lightningPlan).result

        XCTAssertEqual(result, .refused(code: "deadline_passed"))
        XCTAssertEqual(PaymentRequestObstacle(refusal: "deadline_passed"), .expired)
    }

    func testARequestPaidOrEndedMeanwhileSaysSoAndIsReadAgain() async throws {
        let ends: [(code: String, status: OneTimeRequestStatus, shown: PaykitIncomingRequest.Status, text: String)] = [
            ("already_paid", .paid, .paid, "This request is already paid."),
            ("cancelled", .cancelled, .cancelled, "The payment request is no longer available."),
            ("rejected", .rejected, .declined, "The payment request is no longer available."),
        ]
        for (code, status, shown, text) in ends {
            var request = try oneTime(payee: key(1).bytes)
            await wallet.set(requests: [request])
            await wallet.set(payResult: PaymentResult(
                decision: .error(error: .Permanent(failure: PaykitFakeFailure(code: code))), publicFailures: []
            ))
            let host = host()
            let before = try await host.incomingRequests()
            XCTAssertEqual(before.map(\.status), [.payable], code)
            request.status = status
            await wallet.changesUntold(requests: [request])

            let result = try await host.pay(request.id, plan: lightningPlan).result

            XCTAssertEqual(result, .refused(code: code))
            let after = try await host.incomingRequests()
            XCTAssertEqual(after.map(\.status), [shown], code)
            let key = PaymentRequestDisplay.refusalKey(code, isRequest: true, otherwise: "other")
            XCTAssertEqual(LocalizationHelper.inEnglish { t(key) }, text, code)
        }
    }

    /// As a request that this identity's earlier wallet paid: it reads open until Paykit is asked to pay it.
    func testARequestAnotherWalletMayHavePaidOffersNoPaymentRightAfterItsRefusal() async throws {
        let unclear = PaykitFakeRefusal(.mayBePaid(doubt: doubt(otherAppFailed: 1)))
        let orphaned = PaykitFakeRefusal(.mayBePaid(doubt: nil))
        let handled = "being_handled_by_other_wallet"
        let ends: [(error: WalletError, result: PaykitPayResult, status: OneTimeRequestStatus, shown: PaykitIncomingRequest.Status)] = [
            (.NeedsUser(failure: PaykitFakeFailure(code: "may_be_paid", refusal: unclear)), .mayBePaid, .mayBePaid, .mayBePaid),
            (.NeedsUser(failure: PaykitFakeFailure(code: "may_be_paid_reconcile", refusal: orphaned)), .mayBePaid, .mayBePaid, .mayBePaid),
            (
                .RetryLater(failure: PaykitFakeFailure(code: handled)), .refused(code: handled), .beingHandledByOtherWallet, .handledElsewhere
            ),
            (.RetryLater(failure: PaykitFakeFailure(code: handled)), .refused(code: handled), .mayBePaid, .mayBePaid),
        ]
        for (error, result, status, shown) in ends {
            var request = try oneTime(payee: key(1).bytes)
            await wallet.set(requests: [request])
            await wallet.set(payResult: PaymentResult(decision: .error(error: error), publicFailures: []))
            let host = host()
            let before = try await host.incomingRequests()
            XCTAssertEqual(before.map(\.isPayable), [true], "\(error)")
            request.status = status
            await wallet.changesUntold(requests: [request])

            let payment = try await host.pay(request.id, plan: lightningPlan)

            XCTAssertEqual(payment, PaykitPayment(result: result, attempt: nil), "Nothing began: \(error)")
            let after = try await host.incomingRequests()
            XCTAssertEqual(after.map(\.status), [shown], "\(error)")
            XCTAssertEqual(after.map(\.isPayable), [false], "\(error)")
        }
    }

    func testAnyOtherRefusalPaysNothingAndIsNeverConfirmed() async throws {
        let refusals: [(PaymentRefusal, String)] = [
            (PaykitFakeRefusal(.blocked(payee: Data([7]), request: requestId, period: nil, amount: PaykitBitcoin.amount(sats: 1500))), "blocked"),
            (PaykitFakeRefusal(.heldAfterRestore(record: Data([3]))), "held_after_restore"),
            (PaykitFakeRefusal(.attemptFailed), "attempt_failed"),
            (
                PaykitFakeRefusal(.attemptFailed, underlying: PaykitFakeRefusal(.identityUnavailable, code: "identity_unavailable")),
                "attempt_failed"
            ),
            (PaykitFakeRefusal(.notFound), "not_found"),
        ]
        for (refusal, code) in refusals {
            await wallet.set(payResult: refusing(refusal, code: code))

            let result = try await host().pay(requestId, plan: lightningPlan).result

            XCTAssertEqual(result, .refused(code: code))
        }
        let calls = await wallet.payCalls
        XCTAssertTrue(calls.allSatisfy(\.options.confirmedRefusals.isEmpty))
        let applied = await effects.applied
        XCTAssertTrue(applied.isEmpty)
    }

    /// As when iOS ends the background time while Paykit still prepares the payment.
    func testAPaymentWhoseStoreWasTakenBeforeItBeganCanBeMadeAgain() async throws {
        let request = try oneTime(payee: key(1).bytes)
        let destinations = FakeDestinations([destination(PaykitBitcoin.lightningBolt11)], plans: plans)
        await wallet.set(requests: [request])
        for failure in [StorageError.Unavailable, .NotOwner] {
            await wallet.set(payResult: PaymentResult(decision: .error(error: .Storage(failure: failure)), publicFailures: []))
            let host = host(destinations: destinations)

            _ = try? await host.payAutomatically(request, allowance: Data([1]), sats: 1500, isDue: { true })

            let listed = try await host.incomingRequests()
            XCTAssertEqual(listed.map(\.status), [.payable], "\(failure): nothing was sent, so it isn't being paid")
            await wallet.set(payResult: PaymentResult(decision: .outcome(outcome: .pending(attemptId: "a1")), publicFailures: []))
            let again = try await host.payAutomatically(request, allowance: Data([1]), sats: 1500, isDue: { true })
            XCTAssertEqual(again, .outcome(.pending(attemptId: "a1")), "\(failure): the open wallet pays it")
        }
    }

    func testAPaymentWhoseStoreWasTakenAfterItBeganStaysBeingPaid() async throws {
        let request = try oneTime(payee: key(1).bytes)
        await wallet.set(requests: [request])
        await wallet.set(begins: "a1")
        for failure in [StorageError.Unavailable, .NotOwner] {
            await wallet.set(payResult: PaymentResult(decision: .error(error: .Storage(failure: failure)), publicFailures: []))
            let host = host()

            let result = try await host.pay(request.id, plan: lightningPlan).result

            XCTAssertEqual(result, .unknown, "\(failure)")
            let listed = try await host.incomingRequests()
            XCTAssertEqual(listed.map(\.status), [.beingPaid], "\(failure): it may have gone out")
        }
    }

    /// As when a connection times out while Paykit still prepares the payment.
    func testAPaymentWithoutAnAnswerBeforeItBeganSentNothing() async throws {
        let request = try oneTime(payee: key(1).bytes)
        let paid = PaymentResult(decision: .outcome(outcome: .pending(attemptId: "a1")), publicFailures: [])
        await wallet.set(requests: [request])
        let timeout = WalletError.OutcomeUnknown(failure: PaykitFakeFailure(code: "transport_no_answer"))
        let kept = WalletError.OutcomeUnknown(failure: PaykitFakeFailure(code: "transport_no_answer", keptBatch: Data([1])))
        for throwsIt in [false, true] {
            for (error, result, status) in [
                (timeout, PaykitPayResult.refused(code: "transport_no_answer"), PaykitIncomingRequest.Status.payable),
                (.Storage(failure: .Unknown), nil, .payable), (kept, .unknown, .beingPaid),
            ] {
                let name = "\(error), thrown: \(throwsIt)"
                await wallet.set(payError: throwsIt ? error : nil)
                await wallet.set(payResult: PaymentResult(decision: .error(error: error), publicFailures: []))
                let host = host()

                let answer = try? await host.pay(request.id, plan: lightningPlan).result

                XCTAssertEqual(answer, result, name)
                let requests = try await host.incomingRequests()
                XCTAssertEqual(requests.map(\.status), [status], name)
                guard status == .payable else { continue }
                await wallet.set(payError: nil)
                await wallet.set(payResult: paid)
                let again = try await host.pay(request.id, plan: lightningPlan).result
                XCTAssertEqual(again, .outcome(.pending(attemptId: "a1")), name)
            }
        }
    }

    func testAPaymentPaykitCantTellTheOutcomeOfIsNeverRefusedOrOfferedAgain() async throws {
        let request = try oneTime(payee: key(1).bytes)
        await wallet.set(requests: [request])
        await wallet.set(begins: "a1")
        let errors: [WalletError] = [
            .OutcomeUnknown(failure: PaykitFakeFailure(code: "outcome_unknown")), .Storage(failure: .Unknown),
        ]
        for error in errors {
            for throwsIt in [false, true] {
                await wallet.set(payError: throwsIt ? error : nil)
                await wallet.set(payResult: PaymentResult(decision: .error(error: error), publicFailures: []))
                let host = host()

                let result = try await host.pay(request.id, plan: lightningPlan).result

                XCTAssertEqual(result, .unknown, "\(error), thrown: \(throwsIt)")
                let requests = try await host.incomingRequests()
                XCTAssertEqual(requests.map(\.status), [.beingPaid], "\(error), thrown: \(throwsIt)")
            }
        }
    }

    @MainActor
    func testAPaymentMadeWhileTheWalletStoppedShowsPaidOrPending() async throws {
        let request = try oneTime(payee: key(1).bytes)
        await wallet.set(requests: [request])
        let shown = try PaykitIncomingRequest(request, payee: key(1).publicKey)
        let context = ContactPaymentContext(publicKey: shown.payee, incomingPaymentRequest: shown, destinations: [])
        let answers: [(PaymentOutcome, SendRoute)] = [
            (.paidUnreported(attemptId: "a1"), .success(paymentId: "a1")), (.pending(attemptId: "a1"), .unclearPending),
        ]
        for (outcome, route) in answers {
            await wallet.set(payResult: PaymentResult(decision: .outcome(outcome: outcome), publicFailures: []))
            let host = host()
            let send = PaykitSend(context: context, host: host)

            let sent = try await send.pay(lightningPlan, isShown: { true })
            let payment = try XCTUnwrap(sent)

            XCTAssertNil(send.failure(payment), "\(outcome)")
            let opened = await send.route(after: payment)
            XCTAssertEqual(opened, route)
            let requests = try await host.incomingRequests()
            XCTAssertEqual(requests.map(\.status), [.beingPaid], "\(outcome) isn't offered again")
        }
    }

    func testAPaymentRefusedByAStoppedOrRecoveringWalletPaidNothing() async throws {
        let request = try oneTime(payee: key(1).bytes)
        await wallet.set(requests: [request])
        for (code, throwsIt) in [("stopped", false), ("stopped", true), ("recovery_required", false), ("recovery_required", true)] {
            let refusal = WalletError.Recovery(failure: PaykitFakeFailure(code: code))
            await wallet.set(payError: throwsIt ? refusal : nil)
            await wallet.set(payResult: PaymentResult(decision: .error(error: refusal), publicFailures: []))
            let host = host()

            let result = try await host.pay(request.id, plan: lightningPlan).result

            XCTAssertEqual(result, .refused(code: code), "thrown: \(throwsIt)")
            let requests = try await host.incomingRequests()
            XCTAssertEqual(requests.map(\.status), [.payable], "\(code), thrown: \(throwsIt)")
        }
    }

    func testAPaymentRefusedAsAnotherPhoneGoesOnTellsOfThePauseAtOnce() async throws {
        defer { PaykitWalletPause.shared.set(false) }
        let request = try oneTime(payee: key(1).bytes)
        await wallet.set(requests: [request])
        let refusal = WalletError.Recovery(failure: PaykitFakeFailure(code: "paused"))
        await wallet.set(payResult: PaymentResult(decision: .error(error: refusal), publicFailures: []))
        for throwsIt in [false, true] {
            PaykitWalletPause.shared.set(false)
            await wallet.set(payError: throwsIt ? refusal : nil)

            let result = try await host().pay(request.id, plan: lightningPlan).result

            XCTAssertEqual(result, .refused(code: "paused"), "thrown: \(throwsIt)")
            XCTAssertTrue(PaykitWalletPause.shared.stands, "thrown: \(throwsIt)")
        }

        await wallet.set(beforePaying: { PaykitWalletPause.shared.set(false) })
        _ = try await host().pay(request.id, plan: lightningPlan)
        XCTAssertFalse(PaykitWalletPause.shared.stands, "A wallet opened since isn't the one that refused")
    }

    func testAPaymentAnAppThatIsNotCurrentCannotMakePaidNothing() async throws {
        let request = try oneTime(payee: key(1).bytes)
        await wallet.set(requests: [request])
        for code in ["dispatch_not_current", "gone", "left"] {
            await wallet.set(payError: WalletError.Recovery(failure: PaykitFakeFailure(code: code)))

            let result = try await host().pay(request.id, plan: lightningPlan).result

            XCTAssertEqual(result, .refused(code: code))
        }
    }

    func testAnErrorSaysThatNothingWasPaidOnlyWhileThePaymentHadNotBegun() async throws {
        let plans = try XCTUnwrap(plans)
        for error in [WalletError.Closed, CancellationError()] as [Error] {
            await wallet.set(payError: error)
            for hasBegun in [false, true] {
                await wallet.set(beforePaying: {
                    if hasBegun {
                        plans.began(attemptId: "a1")
                    }
                })
                let result = try? await host().pay(requestId, plan: lightningPlan).result
                XCTAssertEqual(result, hasBegun ? .unknown : nil, "\(error)")
            }
        }
    }

    func testAPaymentWithoutAnAnswerKeepsItsWarningAcrossARestartUntilItsOutcomeArrives() async throws {
        let request = try oneTime(payee: key(1).bytes)
        let error = WalletError.Storage(failure: .Unknown)
        await wallet.set(requests: [request])
        await wallet.set(begins: "a1")
        await wallet.set(payments: [paymentEntry("a1", of: request.id)], outcomes: [])
        for (payError, answer) in [(nil, error), (error, error), (WalletError.Closed, error)] as [(WalletError?, WalletError)] {
            ledger = PaykitMemoryLedger()
            journalStore = PaykitMemoryJournalStore([lightningAttempt("a1", paymentHash: "abcd")])
            let checks = noChecks
            defer { try? FileManager.default.removeItem(at: checks.url) }
            let host = host(effects: PaykitAppOutcomeEffects(checks: checks, linkContact: { _, _ in }, notify: { _ in true }))
            await wallet.set(payError: payError)
            await wallet.set(payResult: PaymentResult(decision: .error(error: answer), publicFailures: []))

            _ = try? await host.pay(request.id, plan: lightningPlan)
            await host.outcomesHandled()

            // What a relaunched app reads.
            let reopened = PaykitPaymentChecks(url: checks.url)
            XCTAssertEqual(reopened.check(requestHash: request.id.requestHash)?.attemptId, "a1", "\(String(describing: payError))")
            XCTAssertEqual(reopened.check(activityId: "abcd")?.attemptId, "a1", "\(String(describing: payError))")

            try await host.handleOutcomes([.paid(attemptId: "a1", proofMessageId: nil)], wallet: wallet)
            XCTAssertEqual(reopened.all(), [])
        }
    }

    /// The method paid, and only Paykit's record of the payment contradicts itself.
    @MainActor
    func testAPaymentWithADivergentRecordIsNeitherOfferedNorFailedAlsoAfterARestart() async throws {
        let payee = try key(1).bytes
        let request = oneTime(payee: payee)
        await wallet.set(requests: [request])
        await wallet.set(payments: [paymentEntry("a1", of: request.id)], outcomes: [])
        let outcome = PaymentOutcome.recordDivergent(attemptId: "a1", record: request.record)
        await wallet.set(payResult: PaymentResult(decision: .outcome(outcome: outcome), publicFailures: []))
        let checks = noChecks
        defer { try? FileManager.default.removeItem(at: checks.url) }
        let effects = PaykitAppOutcomeEffects(checks: checks, linkContact: { _, _ in }, notify: { _ in true })

        let payment = try await host(effects: effects).pay(request.id, plan: lightningPlan)

        XCTAssertEqual(payment.result, .outcome(outcome))
        XCTAssertTrue(payment.result.mayHaveGoneOut)
        for status in [OneTimeRequestStatus.open, .beingPaidHere, .mayBePaid, .divergent] {
            await wallet.set(requests: [oneTime(payee: payee, status: status)])
            PaykitWalletReads.shared.expire()
            // What a relaunched app reads.
            let model = PaymentRequestsModel(host: host(effects: effects), checks: PaykitPaymentChecks(url: checks.url))
            await model.load()

            let id = PaykitIncomingRequest.ID(request: request.id)
            let entry = try XCTUnwrap(model.entry(.incoming(id)), "\(status)")
            XCTAssertEqual(entry.statusText, t("wallet__payment_request_needs_check"), "\(status)")
            XCTAssertEqual(model.active.map(\.id), [entry.id], "\(status)")
            XCTAssertNil(model.actionable(entry), "\(status)")
            XCTAssertEqual(model.obstacle(toPaying: id), .mayBePaid, "\(status)")
        }
    }

    func testAPaymentKnownToHaveEndedKeepsNoWarning() async throws {
        let request = try oneTime(payee: key(1).bytes)
        await wallet.set(requests: [request])
        await wallet.set(payResult: PaymentResult(decision: .error(error: .Storage(failure: .Unknown)), publicFailures: []))
        var failed = lightningAttempt("a1", paymentHash: "abcd")
        failed.state = .failed
        let cases: [(begins: String?, attempt: PaykitMethodAttempt, rank: PaykitOutcomeRank?, reason: String)] = [
            (nil, lightningAttempt("a1", paymentHash: "abcd"), nil, "The method was never asked"),
            ("a1", failed, nil, "The method sent nothing"),
            ("a1", lightningAttempt("a1", paymentHash: "abcd"), .paid, "Its outcome came first"),
        ]
        for (begins, attempt, rank, reason) in cases {
            ledger = PaykitMemoryLedger(rank.map { ["a1": $0] } ?? [:])
            journalStore = PaykitMemoryJournalStore([attempt])
            await wallet.set(begins: begins)
            let checks = noChecks
            let host = host(effects: PaykitAppOutcomeEffects(checks: checks, linkContact: { _, _ in }, notify: { _ in true }))

            _ = try? await host.pay(request.id, plan: lightningPlan)
            await host.outcomesHandled()

            XCTAssertEqual(checks.all(), [], reason)
        }
    }

    private func lightningAttempt(_ attemptId: String, paymentHash: String) -> PaykitMethodAttempt {
        var attempt = PaykitMethodAttempt(
            attemptId: attemptId, endpoint: PaykitBitcoin.lightningBolt11, payload: "lnbcrt1", amountValue: "0.000015", rail: .lightning,
            createdAtMs: 1
        )
        attempt.paymentHash = paymentHash
        return attempt
    }

    func testPayingWithoutAnOpenWalletThrows() async {
        do {
            _ = try await host(walletAvailable: false).pay(requestId, plan: lightningPlan)
            XCTFail("Nothing is paid without a wallet")
        } catch {
            XCTAssertEqual(error as? PaykitRequestsError, .walletUnavailable)
        }
        XCTAssertNil(plans.current)
    }

    func testDismissingARequestRejectsItWhichItsRecordSaysOnEveryDevice() async throws {
        let request = try oneTime(payee: key(1).bytes)
        await wallet.set(requests: [request])

        try await host().decline(request.id)

        let (rejected, cancelled) = await (wallet.rejectedRequests, wallet.cancelledRequests)
        XCTAssertEqual(rejected, [request.id])
        XCTAssertEqual(cancelled, [])
        let restored = try await host().incomingRequests()
        XCTAssertEqual(restored.map(\.status), [.declined])
        let text = LocalizationHelper.inEnglish { restored.map { t(PaymentRequestDisplay.statusKey($0.status)) } }
        XCTAssertEqual(text, ["Rejected"])
    }

    func testARequestWhosePaymentFailedIsCancelledAsPaykitRejectsNoAcceptedOne() async throws {
        await wallet.set(rejectError: .NotSent(failure: PaykitFakeFailure(code: "already_accepted")))

        try await host().decline(requestId)

        let cancelled = await wallet.cancelledRequests
        XCTAssertEqual(cancelled, [requestId])
    }

    func testARequestWhosePaymentIsOpenOrUnclearCantBeDismissed() async throws {
        let request = try oneTime(payee: key(1).bytes)
        await wallet.set(requests: [request])
        let refusals: [WalletError] = [
            .RetryLater(failure: PaykitFakeFailure(code: "payment_in_progress")),
            .NeedsUser(failure: PaykitFakeFailure(code: "may_be_paid_reconcile")),
            .NotSent(failure: PaykitFakeFailure(code: "usage")),
        ]
        for refusal in refusals {
            await wallet.set(rejectError: refusal)
            do {
                try await host().decline(request.id)
                XCTFail("A dismissal Paykit didn't take is told")
            } catch is WalletError {}

            let shown = try await host().incomingRequests()
            XCTAssertEqual(shown.map(\.status), [.payable])
        }
        let cancelled = await wallet.cancelledRequests
        XCTAssertEqual(cancelled, [], "It isn't cancelled instead")
    }

    func testARequestTheUserEndedReadsRejectedAndOneItsSenderCancelledCanceled() async throws {
        try await wallet.set(requests: [
            oneTime(payee: key(1).bytes, status: .cancelled, stoppedBy: .payer),
            oneTime(payee: key(2).bytes, status: .cancelled, stoppedBy: .payee),
        ])

        let shown = try await host().incomingRequests()

        XCTAssertEqual(shown.map(\.status), [.declined, .cancelled])
        let texts = LocalizationHelper.inEnglish { shown.map { t(PaymentRequestDisplay.statusKey($0.status)) } }
        XCTAssertEqual(texts, ["Rejected", "Canceled"])
    }

    /// Paykit lists it like that until its record names who canceled.
    func testAnEndNotRecordedYetIsShownAsEnded() async throws {
        try await wallet.set(requests: [oneTime(payee: key(1).bytes, status: .cancelled)])
        try await wallet.set(recurring: [recurring(status: .cancelled, payee: key(3).bytes)])

        let shown = try await host().incomingRequests()
        let subscriptions = try await host().subscriptions()

        XCTAssertEqual(shown.map(\.status), [.cancelled], "No period is offered")
        XCTAssertEqual(subscriptions.map(\.lifecycleState), [.canceled])
    }

    func testASubscriptionWhoseRecordKeptChangingIsNotEndedAndSaysToTryAgain() async throws {
        try await wallet.set(recurring: [recurring(status: .subscribed, payee: key(3).bytes)])
        await wallet.set(cancelError: .RetryLater(failure: PaykitFakeFailure(code: "conflict")))
        let host = host()

        do {
            try await host.endSubscription(requestId)
            XCTFail("Nothing was canceled")
        } catch {
            XCTAssertEqual(LocalizationHelper.inEnglish { AppViewModel.toastDescription(for: error) }, "Please try again.")
        }
        let subscriptions = try await host.subscriptions()
        XCTAssertEqual(subscriptions.map(\.lifecycleState), [.activeRecurring])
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
        let expiry = Date(timeIntervalSince1970: 4_000_000_000)

        let order = try await host().sendRequest(to: payer.publicKey, sats: 1500, note: "Lunch", expiresAt: expiry, endpoints: endpoints)

        let drafts = await wallet.drafts
        let sent = try XCTUnwrap(drafts.first)
        XCTAssertEqual(sent.peer, payer.bytes)
        XCTAssertEqual(sent.ordersAtSend.map(\.id), [order.id], "the order is kept before the request goes out")
        XCTAssertEqual(sent.ordersAtSend.first?.status, .sending)
        XCTAssertEqual(sent.draft.amount, PaykitBitcoin.amount(sats: 1500))
        XCTAssertEqual(sent.draft.destination, .endpoints(endpoints: endpoints))
        XCTAssertEqual(sent.draft.paymentReference, "Lunch")
        XCTAssertEqual(sent.draft.proposalExpiresAtMs, 4_000_000_000_000)
        XCTAssertNil(sent.draft.recurrence)
        XCTAssertEqual(order.status, .requested)
        XCTAssertEqual(order.requestHash, hash)
        XCTAssertEqual(order.invoice, "lnbcrt1")
        XCTAssertEqual(order.address, address)
        XCTAssertEqual(orders.saved, [order])
    }

    func testADollarRequestFixesItsRatesAndCreditsPaymentsADayPastItsExpiry() async throws {
        let payer = try key(2)
        await wallet.set(sendResult: .success(SentRequest(msgId: "m1", delivery: .accepted(acceptedAtMs: 1), request: nil)))
        let address = "bcrt1q6rhpng9evdsfnn833a4f4vej0asu6dk5srld6x"
        let endpoints = [
            ListEndpoint(identifier: PaykitBitcoin.lightningBolt11, payload: "lnbcrt1"),
            ListEndpoint(identifier: PaykitBitcoin.onchainIdentifiers()[0], payload: address),
            ListEndpoint(identifier: PaykitUsdt.identifier, payload: "0xabc"),
        ]
        let rates = [ConversionRate(asset: "btc", value: "0.00001"), ConversionRate(asset: "usdt", value: "1")]
        let expiry = Date(timeIntervalSince1970: 4_000_000_000)

        let order = try await host().sendRequest(
            to: payer.publicKey,
            offer: PaykitRequestOffer(price: PaykitAmount(asset: .usd, atomic: 510), sats: 5100, endpoints: endpoints, rates: rates),
            note: "Lunch",
            expiresAt: expiry
        )

        let drafts = await wallet.drafts
        let draft = try XCTUnwrap(drafts.first?.draft)
        XCTAssertEqual(draft.amount, Amount(asset: "usd", value: "5.1"))
        XCTAssertEqual(draft.destination, .endpoints(endpoints: endpoints))
        XCTAssertEqual(draft.conversion, .fixed(rates: rates))
        XCTAssertEqual(draft.proposalExpiresAtMs, 4_000_000_000_000)
        XCTAssertEqual(draft.paymentDeadlineMs, 4_000_086_400_000)
        XCTAssertEqual(order.expiresAt, expiry)
        XCTAssertEqual(order.shownStatus(at: expiry), .expired, "The deadline doesn't keep it open")
        XCTAssertEqual(order.price, PaykitAmount(asset: .usd, atomic: 510))
        XCTAssertEqual(order.sats, 5100, "a payment that arrives without a proof is checked against these")
        XCTAssertEqual(order.invoice, "lnbcrt1")
        XCTAssertEqual(order.address, address)
        XCTAssertEqual(order.usdtUnits, 5_100_000)
        XCTAssertNil(PaymentRequestEntry.sent(order).paymentOption)
        XCTAssertEqual(PaymentRequestEntry.sent(order).amount, draft.amount)
    }

    func testABitcoinRequestThatAlsoTakesUsdtHasNoPaymentDeadline() async throws {
        let payer = try key(2)
        await wallet.set(sendResult: .success(SentRequest(msgId: "m1", delivery: .accepted(acceptedAtMs: 1), request: nil)))
        let rates = [ConversionRate(asset: "usdt", value: "100000")]

        let order = try await host().sendRequest(
            to: payer.publicKey,
            offer: PaykitRequestOffer(
                price: PaykitAmount(asset: .btc, atomic: 1500), sats: 1500,
                endpoints: Self.ownEndpoints + [ListEndpoint(identifier: PaykitUsdt.identifier, payload: "0xabc")], rates: rates
            ),
            note: "",
            expiresAt: Date(timeIntervalSince1970: 4_000_000_000)
        )

        let drafts = await wallet.drafts
        XCTAssertEqual(drafts.first?.draft.amount, PaykitBitcoin.amount(sats: 1500))
        XCTAssertEqual(drafts.first?.draft.conversion, .fixed(rates: rates))
        XCTAssertNil(drafts.first?.draft.paymentDeadlineMs)
        XCTAssertEqual(drafts.first?.draft.proposalExpiresAtMs, 4_000_000_000_000)
        XCTAssertEqual(order.usdtUnits, 1_500_000)
    }

    func testABitcoinRequestPaidOnlyInUsdtKeepsItsPrice() async throws {
        let payer = try key(2)
        await wallet.set(sendResult: .success(SentRequest(msgId: "m1", delivery: .accepted(acceptedAtMs: 1), request: nil)))
        let price = PaykitAmount(asset: .btc, atomic: 1500)

        let order = try await host().sendRequest(
            to: payer.publicKey,
            offer: PaykitRequestOffer(
                price: price, sats: 0,
                endpoints: [ListEndpoint(identifier: PaykitUsdt.identifier, payload: "0xabc")],
                rates: [ConversionRate(asset: "usdt", value: "100000")]
            ),
            note: "",
            expiresAt: Date(timeIntervalSince1970: 4_000_000_000)
        )

        XCTAssertEqual(order.price, price)
        XCTAssertEqual(PaymentRequestEntry.sent(order).paymentOption, .usdt)
        XCTAssertEqual(PaymentRequestEntry.sent(order).amount, PaykitBitcoin.amount(sats: 1500))
    }

    func testARequestThatExpiredOffersNothingOrLacksARateOrItsUsdtAmountIsNotSent() async throws {
        let payer = try key(2)
        let price = PaykitAmount(asset: .usd, atomic: 510)
        let endpoint = ListEndpoint(identifier: PaykitUsdt.identifier, payload: "0xabc")
        let invoice = ListEndpoint(identifier: PaykitBitcoin.lightningBolt11, payload: "lnbcrt1")
        let usdtRate = [ConversionRate(asset: "usdt", value: "1")]
        let later = Date(timeIntervalSince1970: 4_000_000_000)
        for (offer, expiry) in [
            (PaykitRequestOffer(price: price, sats: 0, endpoints: [], rates: []), later),
            (PaykitRequestOffer(price: PaykitAmount(asset: .usd, atomic: 0), sats: 0, endpoints: [endpoint], rates: usdtRate), later),
            (PaykitRequestOffer(price: price, sats: 0, endpoints: [endpoint], rates: usdtRate), Date(timeIntervalSince1970: 1)),
            (PaykitRequestOffer(price: price, sats: 0, endpoints: [endpoint], rates: []), later),
            (PaykitRequestOffer(price: price, sats: 5100, endpoints: [endpoint, invoice], rates: usdtRate), later),
            // More than an amount of USDT can say.
            (PaykitRequestOffer(price: PaykitAmount(asset: .usd, atomic: .max / 100), sats: 0, endpoints: [endpoint], rates: usdtRate), later),
        ] {
            do {
                _ = try await host().sendRequest(to: payer.publicKey, offer: offer, note: "", expiresAt: expiry)
                XCTFail("sent")
            } catch is PaykitRequestsError {}
        }
        let drafts = await wallet.drafts
        XCTAssertTrue(drafts.isEmpty)
        XCTAssertTrue(orders.saved.isEmpty)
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
        await eventually("the request goes out") { await wallet.drafts.count == 1 }

        try await host.followOrders(wallet)
        let order = try await sending.value

        XCTAssertEqual(order.status, .sending, "Only the send's delivery says the payer has it")
        XCTAssertEqual(orders.saved.first?.msgId, "m1")
    }

    /// Paykit answers as soon as it kept the request, and tries it after that. A request that arrived never shows as queued first.
    func testASendAnswersOnceItsFirstTryEnded() async throws {
        let payer = try key(2)
        let ends: [(MessageDelivery, PaykitSentRequest.Status)] = [
            (.accepted(acceptedAtMs: 2), .requested), (.failed(reason: "expired", failedAtMs: 3), .failed),
            (.queued(tries: 1, lastError: nil), .sending),
        ]
        for (delivery, status) in ends {
            orders = PaykitMemorySentRequests()
            wallet = FakeWallet(plans: plans, orders: orders)
            await wallet.set(sendResult: .success(SentRequest(msgId: "m1", delivery: .queued(tries: 0, lastError: nil), request: nil)))
            await wallet.set(isTryUnderWay: true)
            let (host, sender) = try (host(), XCTUnwrap(wallet))

            let sending = Task {
                try await host.sendRequest(to: payer.publicKey, sats: 1500, note: "", expiresAt: nil, endpoints: Self.ownEndpoints)
            }
            await eventually("Paykit is asked for the try") { await sender.tries == 1 }
            XCTAssertEqual(orders.saved.map(\.msgId), ["m1"])
            XCTAssertEqual(orders.saved.map(\.status), [.sending])
            // The close of the wallet ends the try, so it can't wait for it.
            await host.ordersSettled()

            await wallet.set(delivery: delivery, for: "m1")
            await wallet.set(isTryUnderWay: false)
            let order = try await sending.value
            XCTAssertEqual(order.status, status)
            XCTAssertEqual(orders.saved, [order])
        }
    }

    func testAScreenGoesOnBeforeAFirstTryThatTakesLongAndTheListFollowsIt() async throws {
        let wallet = try XCTUnwrap(wallet)
        let service = host(uploadIcon: { _, _ in "pubky://creator/icon" })
        for (proposals, send) in try sends(to: key(2).publicKey).enumerated() {
            let (name, msgId) = ("proposal: \(proposals == 1)", "m\(proposals)")
            try orders.save([])
            await wallet.set(sendResult: .success(SentRequest(msgId: msgId, delivery: .queued(tries: 0, lastError: nil), request: nil)))
            await wallet.set(isTryUnderWay: true)
            let sending = PaykitRequestSend(answerLimit: .milliseconds(50))

            let shown = try await run(sending) { try await send(service, sending) }
            XCTAssertEqual(shown.status, .sending, name)
            XCTAssertEqual(orders.saved.map(\.status), [.sending], name)

            await wallet.set(delivery: .accepted(acceptedAtMs: 2), for: msgId)
            await wallet.set(isTryUnderWay: false)
            await eventually(name) { self.orders.saved.map(\.status) == [.requested] }
            let drafts = await wallet.drafts.count
            XCTAssertEqual(drafts, proposals + 1, "\(name): Paykit is asked once")
        }
    }

    /// As while the user's own server doesn't answer, also when the call begins only after another one.
    func testARequestWithoutAnAnswerIsKeptOnceTheUserWaited() async throws {
        let wallet = try XCTUnwrap(wallet)
        let service = host(uploadIcon: { _, _ in "pubky://creator/icon" })
        for (proposals, send) in try sends(to: key(2).publicKey).enumerated() {
            let (name, msgId) = ("proposal: \(proposals == 1)", "m\(proposals)")
            try orders.save([])
            await wallet.set(sendResult: .success(SentRequest(msgId: msgId, delivery: .kept(batchId: Data([1])), request: nil)))
            // The first ask finds another call under way, which it doesn't end.
            await wallet.set(beforeAnswer: { [stops = wallet.firstTryStops.stream] in
                var stops = stops.makeAsyncIterator()
                await stops.next()
                await stops.next()
            })
            let sending = PaykitRequestSend(answerLimit: .milliseconds(50))

            let shown = try await run(sending) { try await send(service, sending) }
            XCTAssertEqual(shown.status, .sending, name)

            await eventually("\(name): Paykit answered") { self.orders.saved.map(\.msgId) == [msgId] }
            XCTAssertEqual(orders.saved.map(\.status), [.sending], name)
            await eventually("\(name): it goes out with the next read") { self.keptRequests.withLock { $0 } == proposals + 1 }
            XCTAssertEqual(storeChanges.withLock { $0 }, 0, "\(name): no pass can send it")
            let drafts = await wallet.drafts.count
            XCTAssertEqual(drafts, proposals + 1, "\(name): Paykit is asked once")
        }
    }

    func testARequestAnsweredInTimeIsNotAskedToStopWaiting() async throws {
        let wallet = try XCTUnwrap(wallet)
        let results: [Result<SentRequest, Error>] = [.success(queued), .failure(WalletError.Closed)]
        let answerLimit = Duration.seconds(1)
        for result in results {
            await wallet.set(sendResult: result)
            wallet.firstTryStopTimes.withLock { $0 = [] }
            let sending = PaykitRequestSend(answerLimit: answerLimit)
            let send = try XCTUnwrap(sends(to: key(2).publicKey).first)
            // The screen can go on before the answer, so the send's time is taken where it ends.
            let times = OSAllocatedUnfairLock<(start: ContinuousClock.Instant, end: ContinuousClock.Instant)?>(initialState: nil)
            let answered = expectation(description: "The send ends")
            _ = try await run(sending) {
                let start = ContinuousClock.now
                defer {
                    times.withLock { $0 = (start, .now) }
                    answered.fulfill()
                }
                return try await send(self.host(), sending)
            }
            await fulfillment(of: [answered], timeout: 30)
            let (start, end) = try XCTUnwrap(times.withLock { $0 })
            // Long enough that asking which went on after the answer is seen twice.
            try await Task.sleep(for: .milliseconds(2500))

            // An ask follows each whole limit without an answer: none where it comes at once, as here unless the machine is slow.
            let stops = wallet.firstTryStopTimes.withLock { $0 }
            for (number, stop) in stops.enumerated() {
                XCTAssertGreaterThanOrEqual(stop - start, answerLimit * (number + 1), "Asked too early")
            }
            XCTAssertLessThanOrEqual(stops.count, Int((end - start) / answerLimit), "Asked after the answer")
        }
    }

    func testNoTryIsAskedForWhereThePayerHasTheRequestAlready() async throws {
        let payer = try key(2)
        await wallet.set(sendResult: .success(SentRequest(msgId: "m1", delivery: .accepted(acceptedAtMs: 1), request: nil)))
        let endpoints = [ListEndpoint(identifier: PaykitBitcoin.lightningBolt11, payload: "lnbcrt1")]

        _ = try await host().sendRequest(to: payer.publicKey, sats: 1500, note: "", expiresAt: nil, endpoints: endpoints)

        try await Task.sleep(for: .milliseconds(50))
        let tries = await wallet.tries
        XCTAssertEqual(tries, 0)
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
        await eventually("the request goes out") { await wallet.drafts.count == 1 }

        await host.ordersSettled()

        XCTAssertEqual(orders.saved.first?.status, .requested, "The send wrote its order before the close went on")
        _ = try await sending.value
    }

    func testAClosingWalletWaitsForADeliveryItsLastPassFollows() async throws {
        try orders.save([sendingOrder()])
        await wallet.set(delivery: .accepted(acceptedAtMs: 1), for: "m1")
        await wallet.set(deliveryDelay: .milliseconds(100))
        let host = host()
        let sender = try XCTUnwrap(wallet)
        let following = Task { await host.followDeliveries(sender) }
        await eventually("the pass asks what became of the request") { await sender.deliveryReads == 1 }

        await host.ordersSettled()

        XCTAssertEqual(orders.saved.first?.status, .requested, "The pass wrote it before the close went on")
        await following.value
    }

    /// What ends after its wallet closed could otherwise write a deleted store's requests again.
    func testReadingTheSentRequestsAgainWritesOnlyWhatChanged() async throws {
        try orders.save([sendingOrder()])
        await wallet.set(delivery: .queued(tries: 1, lastError: nil), for: "m1")
        let writes = orders.saves.count

        try await host().followOrders(wallet)
        await host().followDeliveries(wallet)
        XCTAssertEqual(orders.saves.count, writes)

        await wallet.set(delivery: .accepted(acceptedAtMs: 1), for: "m1")
        try await host().followOrders(wallet)
        XCTAssertEqual(orders.saves.count, writes + 1)
        XCTAssertEqual(orders.saved.first?.status, .requested)
    }

    func testAPassThatOutlivesItsWalletWritesNoReceipt() async throws {
        var order = sendingOrder()
        order.status = .accepted
        order.periodReceipts = ["r1", "r2"].map { PaykitSentReceipt(msgId: $0, payments: [$0]) }
        try orders.save([order])
        await wallet.set(delivery: .accepted(acceptedAtMs: 1), for: "r1")
        await wallet.set(delivery: .accepted(acceptedAtMs: 1), for: "r2")
        let host = host()
        let sender = try XCTUnwrap(wallet)

        await sender.set(deliveryDelay: .zero, closesAfterDeliveryReads: 1)
        await host.followDeliveries(sender)
        XCTAssertEqual(orders.saved, [order], "The wallet closed")

        await sender.set(deliveryDelay: .milliseconds(50))
        let following = Task { await host.followDeliveries(sender) }
        await eventually("the pass asks what became of a receipt") { await sender.deliveryReads == 1 }
        following.cancel()
        await following.value
        XCTAssertEqual(orders.saved, [order], "The pass was cancelled")

        await host.followDeliveries(sender)
        XCTAssertEqual(orders.saved.first?.periodReceipts?.map(\.state), [.sent, .sent])
    }

    private func sendingOrder() -> PaykitSentRequest {
        PaykitSentRequest(
            id: UUID(), payer: "a", sats: 1500, note: "", createdAt: Date(), expiresAt: nil, invoice: nil, address: nil,
            requestHash: Data([1]), msgId: "m1"
        )
    }

    func testAClosingWalletWaitsForAPaymentUnderWay() async throws {
        let outcome = PaymentOutcome.paid(attemptId: "a1", proofMessageId: nil)
        await wallet.set(payResult: PaymentResult(decision: .outcome(outcome: outcome), publicFailures: []))
        await wallet.set(payments: [paymentEntry("a1")], outcomes: [])
        await wallet.set(sendDelay: .milliseconds(100))
        let host = host()
        let paying = Task { try await host.pay(requestId, plan: lightningPlan) }
        await eventually("the payment goes out") { await wallet.calls.contains("pay") }

        await host.walletClosed()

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

    func testARequestThatWentOutIsSentEvenWhenRecordingItFails() async throws {
        let payer = try key(2)
        let hash = Data(repeating: 5, count: 32)
        await wallet.set(sendResult: .success(SentRequest(
            msgId: "m1", delivery: .accepted(acceptedAtMs: 1), request: RequestId(payee: Data(repeating: 7, count: 32), requestHash: hash)
        )))
        let orders = try XCTUnwrap(orders)
        await wallet.set(duringSend: { orders.set(saveError: CocoaError(.fileWriteOutOfSpace)) })

        let order = try await host().sendRequest(to: payer.publicKey, sats: 1500, note: "Lunch", expiresAt: nil, endpoints: Self.ownEndpoints)

        XCTAssertEqual(order.requestHash, hash)
        XCTAssertEqual(order.status, .requested)
        XCTAssertEqual(orders.saved.map(\.id), [order.id], "The order kept before the send is there for the feed to match")
    }

    func testARequestWithoutANoteCarriesAReferenceBothAppsReadAsNoNote() async throws {
        let payer = try key(2)
        await wallet.set(sendResult: .success(SentRequest(
            msgId: "m1", delivery: .kept(batchId: Data([1])),
            request: RequestId(payee: Data(repeating: 7, count: 32), requestHash: Data(repeating: 5, count: 32))
        )))

        let order = try await host().sendRequest(to: payer.publicKey, sats: 1500, note: "", expiresAt: nil, endpoints: Self.ownEndpoints)

        let drafts = await wallet.drafts
        let reference = try XCTUnwrap(drafts.first).draft.paymentReference
        let hex = order.id.uuidString.lowercased().replacingOccurrences(of: "-", with: "")
        XCTAssertEqual(reference, "bitkit-\(hex.prefix(8))")
        XCTAssertEqual(PaykitPaymentReference.note(reference), "")
        XCTAssertEqual(PaykitPaymentReference.note("bitkit-0a1b2c3d"), "", "Android's generated reference reads as no note too")
        XCTAssertEqual(PaykitPaymentReference.note("bitkit-lunch"), "bitkit-lunch")
        XCTAssertEqual(PaykitPaymentReference.note("Lunch"), "Lunch")
    }

    func testANoteThatLooksLikeAGeneratedReferenceIsStillReadAsANote() {
        let reference = PaykitPaymentReference.make(note: "bitkit-0a1b2c3d", orderId: UUID())

        XCTAssertEqual(reference, "bitkit-0a1b2c3d ")
        XCTAssertEqual(PaykitPaymentReference.note(reference), "bitkit-0a1b2c3d ")
        XCTAssertEqual(PaykitPaymentReference.make(note: "bitkit-lunch", orderId: UUID()), "bitkit-lunch")
    }

    /// The request and its invoice carry the note as the field has it, and an invoice prints a control character as "\u{FFFD}".
    func testLineBreaksAndOtherControlCharactersInANoteBecomeSpaces() {
        XCTAssertEqual(
            PaykitPaymentReference.oneLine("Dinner\r\nfor\ntwo\tat\u{2028}eight\u{7}!"), "Dinner for two at eight !"
        )
    }

    /// "\r\n" counts as one space, which leaves room for what follows it.
    func testANoteIsPutOnOneLineBeforeItIsCut() {
        let letters = String(repeating: "a", count: 254)

        XCTAssertEqual(PaykitPaymentReference.entered(letters + "\r\nX"), letters + " X")
    }

    func testAPlainNoteStaysAsTyped() {
        for note in ["", "Dinner for two", "  spaced  ", "Café 👨‍👩‍👧 🇨🇭"] {
            XCTAssertEqual(PaykitPaymentReference.oneLine(note), note)
        }
    }

    func testANoteTravelsWithoutControlCharactersAndIsRefusedOnlyWhenPaykitCantTakeIt() async throws {
        let payer = try key(2)
        await wallet.set(sendResult: .success(SentRequest(msgId: "m1", delivery: .accepted(acceptedAtMs: 1), request: nil)))
        // One character to the user, seven code points to Paykit.
        let family = "👨‍👩‍👧‍👦"

        for note in ["Lunch\nand coffee", String(repeating: "💜", count: 256), String(repeating: family, count: 36)] {
            _ = try await host().sendRequest(to: payer.publicKey, sats: 1500, note: note, expiresAt: nil, endpoints: Self.ownEndpoints)
        }
        do {
            _ = try await host().sendRequest(
                to: payer.publicKey, sats: 1500, note: String(repeating: family, count: 37), expiresAt: nil, endpoints: Self.ownEndpoints
            )
            XCTFail("Paykit takes 256 code points")
        } catch {
            XCTAssertEqual(error as? PaykitRequestsError, .noteTooLong)
            XCTAssertEqual(error.localizedDescription, t("wallet__payment_request_note_too_long"))
        }

        let drafts = await wallet.drafts
        XCTAssertEqual(drafts.map(\.draft.paymentReference), [
            "Lunch and coffee", String(repeating: "💜", count: 256), String(repeating: family, count: 36),
        ])
        XCTAssertEqual(orders.saved.count, 3, "A refused note leaves no order behind")
    }

    func testARequestPaykitDidntSendRemovesItsOrder() async throws {
        let payer = try key(2)
        await wallet.set(sendResult: .failure(WalletError.NotSent(failure: PaykitFakeFailure(code: "not_sent"))))

        do {
            _ = try await host().sendRequest(to: payer.publicKey, sats: 1500, note: "", expiresAt: nil, endpoints: Self.ownEndpoints)
            XCTFail("The send error reaches the caller")
        } catch is WalletError {}

        let drafts = await wallet.drafts
        XCTAssertEqual(drafts.first?.ordersAtSend.count, 1)
        XCTAssertEqual(orders.saved, [])
    }

    /// Both sends of the app: a request and a subscription proposal, whose icon is uploaded first.
    private func sends(to payer: String) -> [(PaykitWalletRequests, PaykitRequestSend) async throws -> PaykitSentRequest] {
        let offer = PaykitRequestOffer(price: PaykitAmount(asset: .btc, atomic: 1500), sats: 1500, endpoints: Self.ownEndpoints, rates: [])
        return [
            { try await $0.sendRequest(to: payer, offer: offer, note: "", expiresAt: nil, as: $1) },
            { try await $0.sendSubscription(self.proposal(iconData: Data([1])), to: payer, as: $1) },
        ]
    }

    private func run(
        _ sending: PaykitRequestSend, offline: AnyPublisher<Bool, Never> = Just(false).eraseToAnyPublisher(),
        lateError: @escaping @MainActor (Error) -> Void = { XCTFail("Told late: \($0)") },
        _ work: @escaping () async throws -> PaykitSentRequest
    ) async throws -> PaykitSentRequest {
        let order = try await sending.run(offline: offline, lateError: lateError, work)
        return try XCTUnwrap(order)
    }

    func testAUserWhoLeavesBeforeTheOrderIsSavedSendsNothing() async throws {
        let wallet = try XCTUnwrap(wallet)
        await wallet.set(sendResult: .success(queued))
        for send in try sends(to: key(2).publicKey) {
            let sending = PaykitRequestSend()
            let service = host(
                uploadIcon: { _, _ in "pubky://creator/icon" },
                openWallet: {
                    // While the wallet is opened.
                    sending.end()
                    return wallet
                }
            )

            do {
                _ = try await run(sending) { try await send(service, sending) }
                XCTFail("The user believes it was stopped")
            } catch is CancellationError {}

            // Also what is ready only after the user is told that nothing was sent.
            _ = try? await send(service, sending)
            XCTAssertEqual(orders.saved, [])
        }
        let drafts = await wallet.drafts
        XCTAssertEqual(drafts.count, 0)
    }

    func testAnIconThatTakesTooLongEndsAProposal() async throws {
        let sending = PaykitRequestSend(limit: .milliseconds(50))
        let uploaded = expectation(description: "The icon comes too late")
        let service = host(uploadIcon: { _, _ in
            await withCheckedContinuation { continuation in
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { continuation.resume() }
            }
            uploaded.fulfill()
            return "pubky://creator/icon"
        })

        do {
            _ = try await run(sending) {
                try await service.sendSubscription(self.proposal(iconData: Data([1])), to: self.key(2).publicKey, as: sending)
            }
            XCTFail("Too slow")
        } catch PaykitRequestSendError.tooSlow {}

        await fulfillment(of: [uploaded], timeout: 5)
        try await Task.sleep(for: .milliseconds(50))
        let drafts = await wallet.drafts
        XCTAssertEqual(drafts.count, 0)
        XCTAssertEqual(orders.saved, [])
    }

    func testASendGoesOnToItsEndOnceTheOrderIsSaved() async throws {
        await wallet.set(sendDelay: .milliseconds(200))
        await wallet.set(sendResult: .success(queued))
        for (index, send) in try sends(to: key(2).publicKey).enumerated() {
            let sending = PaykitRequestSend(limit: .milliseconds(100))
            let offline = CurrentValueSubject<Bool, Never>(false)
            let service = host(uploadIcon: { _, _ in "pubky://creator/icon" })
            await wallet.set(duringSend: {
                XCTAssertFalse(sending.end(), "The user who leaves now knows that it goes out")
                offline.value = true
            })

            let order = try await run(sending, offline: offline.eraseToAnyPublisher()) { try await send(service, sending) }

            XCTAssertEqual(order.status, .sending, "Kept, so it goes out by itself")
            XCTAssertEqual(orders.saved.count, index + 1)
            XCTAssertEqual(orders.saved.last, order)
        }
        let drafts = await wallet.drafts
        XCTAssertEqual(drafts.count, 2)
    }

    func testASendAfterOneThatFailedIsANewRequestAndTheOnlyOne() async throws {
        let offline = CurrentValueSubject<Bool, Never>(false)
        let service = host(uploadIcon: { _, _ in "pubky://creator/icon" })
        for send in try sends(to: key(2).publicKey) {
            let saved = orders.saved.count
            offline.value = true
            let lost = PaykitRequestSend()
            do {
                _ = try await run(lost, offline: offline.eraseToAnyPublisher()) { try await send(service, lost) }
                XCTFail("There is no network")
            } catch PaykitRequestSendError.offline {}
            offline.value = false

            await wallet.set(sendResult: .failure(WalletError.RetryLater(failure: PaykitFakeFailure(code: "transport_no_connection"))))
            let refused = PaykitRequestSend()
            do {
                _ = try await run(refused, offline: offline.eraseToAnyPublisher()) { try await send(service, refused) }
                XCTFail("Paykit kept nothing")
            } catch is WalletError {}
            XCTAssertEqual(orders.saved.count, saved, "Nothing of either is left")

            await wallet.set(sendResult: .success(queued))
            let again = PaykitRequestSend()
            _ = try await run(again, offline: offline.eraseToAnyPublisher()) { try await send(service, again) }
            XCTAssertEqual(orders.saved.count, saved + 1)
        }
        let references = await wallet.drafts.map(\.draft.paymentReference)
        XCTAssertEqual(references.count, 4, "The first of each never got to Paykit")
        XCTAssertNotEqual(references[0], references[1], "Each request has its own reference")
    }

    /// What the screen of a sent request, or of a proposal, says of `order`.
    private func content(of order: PaykitSentRequest) -> PaymentRequestSentView.Content {
        PaykitSubscription(order).map { SubscriptionProposalSentView.content(for: $0.deliveryStatus) } ?? PaymentRequestSentView.content(for: order)
    }

    /// Its screen goes on without Paykit's answer, and follows the list.
    func testAScreenThatWentOnSaysQueuedOnlyOncePaykitAnswered() async throws {
        let orders = try XCTUnwrap(orders)
        let service = host(uploadIcon: { _, _ in "pubky://creator/icon" })
        await wallet.set(sendResult: .success(queued))
        for (proposals, send) in try sends(to: key(2).publicKey).enumerated() {
            let sending = PaykitRequestSend(answerLimit: .seconds(60))
            let (untilAnswer, answer) = AsyncStream<Void>.makeStream()
            await wallet.set(duringSend: { XCTAssertFalse(sending.leave()) })
            await wallet.set(beforeAnswer: { for await _ in untilAnswer {} })

            let shown = try await run(sending) { try await send(service, sending) }

            let saved = try await service.sentRequests().first { $0.id == shown.id }
            XCTAssertEqual(saved, shown)
            XCTAssertEqual(
                content(of: shown).headline,
                proposals == 1 ? "subscriptions__proposal_sending_headline" : "wallet__payment_request_sending_headline"
            )
            XCTAssertNil(content(of: shown).description)
            let told = expectation(forNotification: PaykitWalletRequests.changedNotification, object: nil) { _ in
                orders.saved.contains { $0.id == shown.id && $0.msgId != nil }
            }
            answer.finish()
            await fulfillment(of: [told], timeout: 10)
            let answered = try await service.sentRequests().first { $0.id == shown.id }
            XCTAssertEqual(answered?.status, .sending)
            XCTAssertEqual(try content(of: XCTUnwrap(answered)).title, "subscriptions__proposal_queued_title")
        }
    }

    /// The user read that it goes out by itself, or left, so it never just vanishes.
    func testARequestRefusedOnceItsScreenWentOnStaysListedAsFailed() async throws {
        let wallet = try XCTUnwrap(wallet)
        let service = host(uploadIcon: { _, _ in "pubky://creator/icon" })
        // Refused, or without an answer and a record.
        let errors: [Error] = [WalletError.NotSent(failure: PaykitFakeFailure(code: "not_sent")), SendFailed()]
        for (hasLeft, error) in [(false, errors[0]), (false, errors[1]), (true, errors[0]), (true, errors[1])] {
            for (proposals, send) in try sends(to: key(2).publicKey).enumerated() {
                let name = "proposal: \(proposals == 1), left: \(hasLeft), \(error)"
                try orders.save([])
                let earlier = await wallet.drafts.count
                let sending = PaykitRequestSend(answerLimit: hasLeft ? .seconds(60) : .milliseconds(50))
                await wallet.set(sendDelay: .milliseconds(300))
                await wallet.set(sendResult: .failure(error))
                await wallet.set(duringSend: {
                    if hasLeft {
                        XCTAssertFalse(sending.leave(), name)
                    }
                })
                let told = expectation(description: name)

                let shown = try await run(sending, lateError: { _ in told.fulfill() }) { try await send(service, sending) }

                XCTAssertEqual(shown.status, .sending, name)
                await fulfillment(of: [told], timeout: 5)
                XCTAssertEqual(orders.saved.map(\.id), [shown.id], name)
                XCTAssertEqual(orders.saved.map(\.status), [.failed], name)
                let expired = subscriptionSections(subscriptions: orders.saved.compactMap { PaykitSubscription($0) }, now: shown.createdAt).expired
                XCTAssertEqual(expired.count, proposals, "\(name): Subscriptions lists it")
                let drafts = await wallet.drafts.count
                XCTAssertEqual(drafts, earlier + 1, "\(name): Paykit is asked once")
            }
        }
    }

    /// It may be out, and the user would send a second one from a screen that is free again.
    func testASendThatAClosingWalletCutsShortStaysListed() async throws {
        for error in [WalletError.Closed, CancellationError()] as [Error] {
            try orders.save([])
            await wallet.set(sendResult: .failure(error))

            let order = try await host().sendRequest(to: key(2).publicKey, sats: 1500, note: "", expiresAt: nil, endpoints: Self.ownEndpoints)

            XCTAssertEqual(order.status, .sending)
            XCTAssertEqual(orders.saved, [order])
        }
    }

    func testASentRequestIsListedFromItsSaveOnAndGoneOnceRefused() async throws {
        let listed = OSAllocatedUnfairLock(initialState: [Int]())
        let orders = try XCTUnwrap(orders)
        let observer = NotificationCenter.default.addObserver(forName: PaykitWalletRequests.changedNotification, object: nil, queue: nil) { _ in
            listed.withLock { $0.append(orders.saved.count) }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        await wallet.set(duringSend: { XCTAssertEqual(listed.withLock { $0 }.last, 1, "While Paykit's answer is awaited") })
        await wallet.set(sendResult: .failure(WalletError.NotSent(failure: PaykitFakeFailure(code: "not_sent"))))

        do {
            _ = try await host().sendRequest(to: key(2).publicKey, sats: 1500, note: "", expiresAt: nil, endpoints: Self.ownEndpoints)
            XCTFail("The send error reaches the caller")
        } catch is WalletError {}

        XCTAssertEqual(listed.withLock { $0 }.last, 0)
    }

    func testTheNoteFieldTakesNoMoreThanPaykitDoes() {
        let family = "👨‍👩‍👧‍👦"
        XCTAssertEqual(family.unicodeScalars.count, 7)

        XCTAssertEqual(PaykitPaymentReference.capped("Lunch\n" + family), "Lunch\n" + family)
        XCTAssertEqual(PaykitPaymentReference.capped(String(repeating: "a", count: 257)), String(repeating: "a", count: 256))
        XCTAssertEqual(PaykitPaymentReference.capped(String(repeating: family, count: 40)), String(repeating: family, count: 36))
    }

    func testARequestTheContactsDispatchRefusesSaysThatItCantReceiveOne() async throws {
        let payer = try key(2)
        await wallet.set(sendResult: .failure(WalletError.NotSent(failure: PaykitFakeFailure(code: "dispatch_not_admitted"))))

        do {
            _ = try await host().sendRequest(to: payer.publicKey, sats: 1500, note: "", expiresAt: nil, endpoints: Self.ownEndpoints)
            XCTFail("The send error reaches the caller")
        } catch PaykitRequestsError.contactCantReceive {}

        XCTAssertEqual(
            PaykitRequestsError.contactCantReceive.errorDescription,
            "Payment requests can only be sent to a saved contact with a private connection."
        )
        XCTAssertEqual(orders.saved, [])
    }

    func testAnUnansweredSendWhoseRequestTheFeedHoldsIsSent() async throws {
        let payer = try key(2)
        await wallet.set(readEnds: [.more, .complete])
        let errors: [Error] = [WalletError.OutcomeUnknown(failure: PaykitFakeFailure(code: "maybe_sent")), SendFailed()]
        for (index, error) in errors.enumerated() {
            let note = index == 0 ? "" : "Coffee\nand cake"
            let hash = Data(repeating: UInt8(index + 5), count: 32)
            await wallet.set(recordsOfSent: { [Self.record(of: $0, hash: hash)] })
            await wallet.set(sendResult: .failure(error))

            let sent = try await host().sendRequest(to: payer.publicKey, sats: 1500, note: note, expiresAt: nil, endpoints: Self.ownEndpoints)

            XCTAssertEqual(sent.requestHash, hash)
            XCTAssertEqual(sent.status, .requested)
            XCTAssertEqual(orders.saved.last, sent)
        }
        let drafts = await wallet.drafts
        XCTAssertEqual(drafts.count, errors.count, "The payer never gets a second one")
    }

    func testARequestPaykitRefusedToSendIsNotKept() async throws {
        let payer = try key(2)
        let refusals: [WalletError] = [
            .RetryLater(failure: PaykitFakeFailure(code: "transport_no_connection")), .NeedsUser(failure: PaykitFakeFailure(code: "blocked")),
            .NeedsUser(failure: PaykitFakeFailure(code: "app_removed")), .Permanent(failure: PaykitFakeFailure(code: "unknown")),
            .Recovery(failure: PaykitFakeFailure(code: "stopped")), .Recovery(failure: PaykitFakeFailure(code: "dispatch_not_current")),
            .Recovery(failure: PaykitFakeFailure(code: "paused")),
            .OutcomeUnknown(failure: PaykitFakeFailure(code: "outcome_unknown")), .Storage(failure: .Unknown), .NotSigner,
            .InvalidInput(field: "payment_reference"),
        ]
        for refusal in refusals {
            await wallet.set(sendResult: .failure(refusal))
            do {
                _ = try await host().sendRequest(
                    to: payer.publicKey, sats: 1500, note: "Coffee", expiresAt: nil, endpoints: Self.ownEndpoints
                )
                XCTFail("The user sees that it wasn't sent")
            } catch is WalletError {}

            XCTAssertEqual(orders.saved, [], "\(refusal)")
        }
        let calls = await wallet.calls
        XCTAssertFalse(calls.contains("receive"), "Nothing went out, so there is nothing to look up")
    }

    func testAnUnansweredSendWhoseRequestTheFeedLacksWasNotSent() async throws {
        let payer = try key(2)
        let own = Self.ownEndpoints
        let others: [@Sendable (Data, RequestDraft) -> PayeeRequest] = [
            { Self.record(of: ($0, $1), hash: Data([5]), payer: Data(repeating: 9, count: 32)) },
            { Self.record(of: ($0, $1), hash: Data([5]), reference: "Tea") },
            { Self.record(of: ($0, $1), hash: Data([5]), amount: PaykitBitcoin.amount(sats: 1600)) },
            { Self.record(of: ($0, $1), hash: Data([5]), endpoints: [own[0], ListEndpoint(identifier: own[1].identifier, payload: "bcrt1qother")]) },
            { Self.record(of: ($0, $1), hash: Data([5]), label: "shop") },
        ]
        await wallet.set(recordsOfSent: { sent in others.map { $0(sent.peer, sent.draft) } })

        do {
            _ = try await host().sendRequest(to: payer.publicKey, sats: 1500, note: "Coffee", expiresAt: nil, endpoints: own)
            XCTFail("The send error reaches the caller")
        } catch is SendFailed {}

        XCTAssertEqual(orders.saved, [], "The user can send it again")
    }

    func testAnUnansweredSendIsOnlyCancelledOnceItsRecordIsOpen() async throws {
        let payer = try key(2)
        let wallet = try XCTUnwrap(wallet)
        let host = host()
        await wallet.set(leftOut: 1)

        let sent = try await host.sendRequest(to: payer.publicKey, sats: 1500, note: "Coffee", expiresAt: nil, endpoints: Self.ownEndpoints)
        await host.afterReceive(wallet)

        XCTAssertEqual(sent.status, .sending)
        XCTAssertEqual(orders.saved, [sent], "Neither sent nor failed: the payer may have it")

        do {
            try await host.cancelSentRequest(sent.id)
            XCTFail("The payer may still pay it")
        } catch {
            XCTAssertEqual(error as? PaykitRequestsError, .unknownRequest)
        }
        XCTAssertEqual(orders.saved, [sent])

        await wallet.set(leftOut: 0)
        await wallet.set(recordsOfSent: { [Self.record(of: $0, hash: Data([5]))] })
        try await host.cancelSentRequest(sent.id)
        XCTAssertEqual(orders.saved.map(\.status), [.cancelled])
        let cancelled = await wallet.cancelledRecords
        XCTAssertEqual(cancelled, [Data([5])])

        await wallet.set(recordsOfSent: { _ in [] })
        let other = try await sentWhileUnread(to: payer.publicKey, host: host)
        await wallet.set(readEnds: [.complete])
        await host.afterReceive(wallet)
        XCTAssertEqual(orders.saved.last?.id, other.id)
        XCTAssertEqual(orders.saved.last?.status, .failed, "With every record open, none is its own")
    }

    func testAnUnansweredSendCantBeCancelledWhileTheFeedCantBeRead() async throws {
        let host = host()
        let sent = try await sentWhileUnread(to: key(2).publicKey, host: host)
        await wallet.set(leftOut: 1)

        do {
            try await host.cancelSentRequest(sent.id)
            XCTFail("Its record may still come, and is cancelled then")
        } catch {
            XCTAssertEqual(error as? PaykitRequestsError, .unknownRequest)
        }
        XCTAssertEqual(orders.saved.map(\.status), [.sending])
    }

    /// A record that can't be opened leaves the send open, until another read of the feed decides it while the cancel still follows
    /// the orders.
    func testAnUnansweredSendDecidedWhileItsCancelIsUnderWayShowsWhatWasDecided() async throws {
        let payer = try key(2)
        for isOut in [true, false] {
            orders = PaykitMemorySentRequests()
            wallet = FakeWallet(plans: plans, orders: orders)
            let wallet = try XCTUnwrap(wallet)
            await wallet.set(leftOut: 1)
            let host = host()
            let sent = try await host.sendRequest(to: payer.publicKey, sats: 1500, note: "Coffee", expiresAt: nil, endpoints: Self.ownEndpoints)
            XCTAssertEqual(sent.status, .sending)
            let reads = OSAllocatedUnfairLock(initialState: 0)
            await wallet.set(beforeActivity: {
                let read = reads.withLock {
                    $0 += 1
                    return $0
                }
                // The cancel reads it once to look the send up, and then for the orders.
                guard read == 2 else { return }
                await wallet.set(leftOut: 0)
                if isOut {
                    await wallet.set(recordsOfSent: { [Self.record(of: $0, hash: Data([5]))] })
                }
                await host.afterReceive(wallet)
            })

            var error: Error?
            do {
                try await host.cancelSentRequest(sent.id)
            } catch let thrown {
                error = thrown
            }

            let cancelled = await wallet.cancelledRecords
            XCTAssertEqual(cancelled, isOut ? [Data([5])] : [])
            XCTAssertEqual(error as? PaykitRequestsError, isOut ? nil : .unknownRequest)
            XCTAssertEqual(orders.saved.map(\.status), [isOut ? .cancelled : .failed], "Nobody has to cancel one that never went out")
        }
    }

    private func sentWhileUnread(to payer: String, host: PaykitWalletRequests) async throws -> PaykitSentRequest {
        await wallet.set(readEnds: [.incomplete])
        return try await host.sendRequest(to: payer, sats: 1500, note: "Tea", expiresAt: nil, endpoints: Self.ownEndpoints)
    }

    func testAnUnansweredSendStaysSendingUntilTheFeedCanBeRead() async throws {
        let payer = try key(2)
        let hash = Data(repeating: 5, count: 32)
        await wallet.set(recordsOfSent: { [Self.record(of: $0, hash: hash)] })
        let wallet = try XCTUnwrap(wallet)
        let host = host()

        for isOffline in [true, false] {
            await wallet.set(catchUpError: isOffline ? URLError(.notConnectedToInternet) : nil)
            await wallet.set(readEnds: [isOffline ? .incomplete : .deferred])
            let sent = try await host.sendRequest(to: payer.publicKey, sats: 1500, note: "Coffee", expiresAt: nil, endpoints: Self.ownEndpoints)
            await host.afterReceive(wallet)

            XCTAssertEqual(sent.status, .sending)
            XCTAssertNil(sent.requestHash)
            XCTAssertEqual(orders.saved, [sent], "Neither sent nor failed while something may still be missing")

            await wallet.set(catchUpError: nil)
            await wallet.set(readEnds: [.complete])
            await host.afterReceive(wallet)

            XCTAssertEqual(orders.saved.map(\.status), [.requested])
            XCTAssertEqual(orders.saved.map(\.requestHash), [hash])
            try orders.save([])
        }
    }

    func testAnUnansweredSendStaysSendingWhileTheSentRequestsCantBeRead() async throws {
        let payer = try key(2)
        let hash = Data(repeating: 5, count: 32)
        let orders = try XCTUnwrap(orders)
        await wallet.set(recordsOfSent: { [Self.record(of: $0, hash: hash)] })
        await wallet.set(beforeActivity: { orders.set(loadError: CocoaError(.fileReadUnknown)) })
        let host = host()

        let sent = try await host.sendRequest(to: payer.publicKey, sats: 1500, note: "Coffee", expiresAt: nil, endpoints: Self.ownEndpoints)

        XCTAssertEqual(sent.status, .sending)
        XCTAssertEqual(orders.saved, [sent], "The request may be out, so the user isn't told to send it again")

        orders.set(loadError: nil)
        await wallet.set(beforeActivity: {})
        await host.afterReceive(wallet)
        XCTAssertEqual(orders.saved.map(\.requestHash), [hash])
        XCTAssertEqual(orders.saved.map(\.status), [.requested])
    }

    func testARequestWhoseSendTheAppWasClosedDuringIsDecidedByTheFeed() async throws {
        let payer = try key(2)
        func order(_ address: String) -> PaykitSentRequest {
            PaykitSentRequest(
                id: UUID(), payer: payer.publicKey, sats: 1500, note: "Coffee", createdAt: Date(), expiresAt: nil, invoice: nil, address: address
            )
        }
        let sent = order("bcrt1qsent")
        let never = order("bcrt1qnever")
        orders = PaykitMemorySentRequests([never, sent])
        wallet = FakeWallet(plans: plans, orders: orders)
        let hash = Data(repeating: 5, count: 32)
        let draft = RequestDraft(
            amount: PaykitBitcoin.amount(sats: 1500),
            destination: .endpoints(endpoints: [ListEndpoint(identifier: "btc-regtest-p2wpkh", payload: "bcrt1qsent")]), paymentReference: "Coffee",
            proposalExpiresAtMs: nil, paymentDeadlineMs: nil, acceptedEndpointIdentifiers: nil, conversion: nil, recurrence: nil,
            periodDeadlineS: nil, perPeriodEndpoints: false, metadataJson: nil, inviteCode: nil
        )
        await wallet.set(activity: [[Self.record(of: (payer.bytes, draft), hash: hash)]])

        await host().afterReceive(wallet)

        XCTAssertEqual(orders.saved.map(\.status), [.failed, .requested], "The same note to the same payer is told apart by its address")
        XCTAssertEqual(orders.saved.map(\.requestHash), [nil, hash])
        let calls = await wallet.calls
        XCTAssertEqual(calls, ["receive"])
    }

    /// The identity's next app decides what the send of the one before left unclear.
    func testAnUnclearSendOfARemovedAppThatWentOutIsCanceledUnlessItWasPaid() async throws {
        let payer = try key(2)
        let hash = Data(repeating: 5, count: 32)
        let draft = RequestDraft(
            amount: PaykitBitcoin.amount(sats: 1500),
            destination: .endpoints(endpoints: [ListEndpoint(identifier: "btc-regtest-p2wpkh", payload: "bcrt1qsent")]), paymentReference: "Coffee",
            proposalExpiresAtMs: nil, paymentDeadlineMs: nil, acceptedEndpointIdentifiers: nil, conversion: nil, recurrence: nil,
            periodDeadlineS: nil, perPeriodEndpoints: false, metadataJson: nil, inviteCode: nil
        )
        // The app that sent it, its record's status, whether it expired, and what it shows. The open wallet's app is 7.
        let cases: [(app: UInt8?, record: PayeeStatus?, isExpired: Bool, shown: PaykitSentRequest.Status)] = [
            (4, .requested, false, .cancelled), (4, .receipted, false, .paid), (4, .requested, true, .expired), (4, nil, false, .failed),
            (7, .requested, false, .requested), (nil, .requested, false, .requested),
        ]
        for (app, status, isExpired, shown) in cases {
            var order = PaykitSentRequest(
                id: UUID(), payer: payer.publicKey, sats: 1500, note: "Coffee", createdAt: paidAt,
                expiresAt: paidAt.addingTimeInterval(isExpired ? 1 : 60), invoice: nil, address: "bcrt1qsent"
            )
            order.appId = app.map { Data([$0]) }
            orders = PaykitMemorySentRequests([order])
            wallet = FakeWallet(plans: plans, orders: orders)
            var record = Self.record(of: (payer.bytes, draft), hash: hash)
            record.status = status ?? .requested
            record.proposalExpiresAtMs = order.proposalExpiresAtMs
            await wallet.set(activity: [status == nil ? [] : [record]])
            let host = host(now: { [paidAt] in paidAt.addingTimeInterval(2) })

            await host.afterReceive(wallet)
            await host.afterReceive(wallet)

            let name = "app \(app.map(String.init) ?? "unknown"), \(status.map { "\($0)" } ?? "no record"), expired: \(isExpired)"
            XCTAssertEqual(orders.saved.map { $0.shownStatus(at: paidAt.addingTimeInterval(2)) }, [shown], name)
            XCTAssertEqual(orders.saved.map(\.requestHash), [status == nil ? nil : hash], name)
        }
    }

    func testOfTwoUnclearSendsToOnePayerForOneAmountOnlyTheOneWithARecordWasSent() async throws {
        let payer = try key(2)
        let hash = Data(repeating: 5, count: 32)
        // The note, and the invoice and address of the two: without a note only their references differ.
        let cases: [(note: String, first: (String, String), second: (String, String))] = [
            ("", ("lnbcrt1same", "bcrt1qsame"), ("lnbcrt1same", "bcrt1qsame")),
            ("Coffee", ("lnbcrt1first", "bcrt1qsame"), ("lnbcrt1second", "bcrt1qsame")),
            ("Coffee", ("lnbcrt1same", "bcrt1qfirst"), ("lnbcrt1same", "bcrt1qsecond")),
        ]
        for (note, first, second) in cases {
            for sentIndex in 0 ..< 2 {
                let unclear = [first, second].map { invoice, address in
                    PaykitSentRequest(
                        id: UUID(), payer: payer.publicKey, sats: 1500, note: note, createdAt: Date(), expiresAt: nil, invoice: invoice,
                        address: address
                    )
                }
                let sent = unclear[sentIndex]
                orders = PaykitMemorySentRequests(unclear)
                wallet = FakeWallet(plans: plans, orders: orders)
                let draft = try RequestDraft(
                    amount: PaykitBitcoin.amount(sats: 1500),
                    destination: .endpoints(endpoints: [
                        ListEndpoint(identifier: PaykitBitcoin.lightningBolt11, payload: XCTUnwrap(sent.invoice)),
                        ListEndpoint(identifier: "btc-regtest-p2wpkh", payload: XCTUnwrap(sent.address)),
                    ]),
                    paymentReference: PaykitPaymentReference.make(note: note, orderId: sent.id), proposalExpiresAtMs: nil,
                    paymentDeadlineMs: nil, acceptedEndpointIdentifiers: nil, conversion: nil, recurrence: nil, periodDeadlineS: nil,
                    perPeriodEndpoints: false, metadataJson: nil, inviteCode: nil
                )
                await wallet.set(activity: [[Self.record(of: (payer.bytes, draft), hash: hash)]])

                await host().afterReceive(wallet)

                let other = 1 - sentIndex
                XCTAssertEqual(orders.saved[sentIndex].status, .requested, "\(note) \(first) \(second)")
                XCTAssertEqual(orders.saved[sentIndex].requestHash, hash)
                XCTAssertEqual(orders.saved[other].status, .failed, "\(note) \(first) \(second)")
                XCTAssertNil(orders.saved[other].requestHash)
            }
        }
    }

    /// Nothing else tells two requests with one note apart that take USDT alone, as its address is always the same.
    func testOfTwoUnclearSendsForUsdtAloneTheOneThatExpiresWithTheRecordWasSent() async throws {
        let payer = try key(2)
        let hash = Data(repeating: 5, count: 32)
        let expiries: [Date?] = [paidAt.addingTimeInterval(60), paidAt.addingTimeInterval(3600), nil]
        for (missing, recorded) in [(0, 1), (1, 0), (2, 0), (0, 2)] {
            let unclear = [missing, recorded].map {
                PaykitSentRequest(
                    id: UUID(), payer: payer.publicKey, sats: 1500, note: "Lunch", createdAt: paidAt, expiresAt: expiries[$0], invoice: nil,
                    address: nil, usdtUnits: 1_500_000
                )
            }
            orders = PaykitMemorySentRequests(unclear)
            wallet = FakeWallet(plans: plans, orders: orders)
            var record = PayeeRequest(
                record: hash, payer: payer.bytes, requestHash: hash, paymentReference: "Lunch",
                destination: .endpoints(endpoints: [ListEndpoint(identifier: PaykitUsdt.identifier, payload: "0xabc")]),
                amount: PaykitBitcoin.amount(sats: 1500), label: nil, attemptId: nil, status: .requested, divergent: false, recurring: false,
                periods: []
            )
            record.proposalExpiresAtMs = unclear[1].proposalExpiresAtMs
            await wallet.set(activity: [[record]])

            await host(now: { [paidAt] in paidAt }).afterReceive(wallet)

            XCTAssertEqual(orders.saved.map(\.status), [.failed, .requested], "\(missing) \(recorded)")
            XCTAssertEqual(orders.saved.map(\.requestHash), [nil, hash], "\(missing) \(recorded)")
        }
    }

    func testARequestsRecordExpiresWithItAlsoWhereTheWalletBackupKeptIt() throws {
        let payer = try key(2)
        var order = PaykitSentRequest(
            id: UUID(), payer: payer.publicKey, sats: 1500, note: "Coffee", createdAt: paidAt,
            expiresAt: Date(timeIntervalSince1970: 4_000_000_000.0007), invoice: nil, address: "bcrt1qown"
        )
        order.status = .failed
        let restored = try XCTUnwrap(PaykitBackedUpRequest(order)?.order(id: order.id))
        for (expiresAtMs, isIts) in [(4_000_000_000_000, true), (4_000_000_060_000, false), (nil, false)] as [(UInt64?, Bool)] {
            var record = PayeeRequest(
                record: Data([5]), payer: payer.bytes, requestHash: Data([5]), paymentReference: "Coffee",
                destination: .endpoints(endpoints: [ListEndpoint(identifier: "btc-regtest-p2wpkh", payload: "bcrt1qown")]),
                amount: PaykitBitcoin.amount(sats: 1500), label: nil, attemptId: nil, status: .requested, divergent: false, recurring: false,
                periods: []
            )
            record.proposalExpiresAtMs = expiresAtMs
            for order in [order, restored] {
                let found = PaykitWalletRequests.record(of: order, in: [record], orders: [order])
                XCTAssertEqual(found != nil, isIts, "\(String(describing: expiresAtMs))")
            }
        }
    }

    func testAnUnclearSendForUsdtAloneNeverTakesTheRecordOfOneThatTakesBitcoinToo() async throws {
        let payer = try key(2)
        let hash = Data(repeating: 5, count: 32)
        func unclear(invoice: String?, address: String?, usdtUnits: UInt64?) -> PaykitSentRequest {
            PaykitSentRequest(
                id: UUID(), payer: payer.publicKey, sats: 1500, note: "Coffee", createdAt: Date(), expiresAt: nil, invoice: invoice,
                address: address, usdtUnits: usdtUnits
            )
        }
        let usdt = ListEndpoint(identifier: PaykitUsdt.identifier, payload: "0xabc")
        let both = unclear(invoice: "lnbcrt1own", address: "bcrt1qown", usdtUnits: 1_500_000)
        let cases: [(sent: PaykitSentRequest, endpoints: [ListEndpoint], other: PaykitSentRequest)] = [
            (both, Self.ownEndpoints + [usdt], unclear(invoice: nil, address: nil, usdtUnits: 1_500_000)),
            (both, Self.ownEndpoints + [usdt], unclear(invoice: "lnbcrt1own", address: nil, usdtUnits: 1_500_000)),
            (both, Self.ownEndpoints + [usdt], unclear(invoice: "lnbcrt1own", address: "bcrt1qown", usdtUnits: nil)),
            (unclear(invoice: "lnbcrt1own", address: "bcrt1qown", usdtUnits: nil), Self.ownEndpoints, both),
            (unclear(invoice: nil, address: nil, usdtUnits: 1_500_000), [usdt], both),
        ]
        for (index, (sent, endpoints, other)) in cases.enumerated() {
            orders = PaykitMemorySentRequests([other, sent])
            wallet = FakeWallet(plans: plans, orders: orders)
            await wallet.set(activity: [[PayeeRequest(
                record: hash, payer: payer.bytes, requestHash: hash, paymentReference: PaykitPaymentReference.make(note: "Coffee", orderId: sent.id),
                destination: .endpoints(endpoints: endpoints), amount: PaykitBitcoin.amount(sats: 1500), label: nil, attemptId: nil,
                status: .requested, divergent: false, recurring: false, periods: []
            )]])

            await host().afterReceive(wallet)

            XCTAssertEqual(orders.saved.map(\.status), [.failed, .requested], "case \(index)")
            XCTAssertEqual(orders.saved.map(\.requestHash), [nil, hash], "case \(index)")
        }
    }

    func testOnlyAReadOfTheWholeFeedSaysThatNoRequestIsMissing() {
        func end(
            stopped: Bool = false, more: Bool = false, unlisted: String? = nil, events: [WalletEvent] = [],
            scopeKeysAwaited: Bool = false, keyEpochsAwaited: [UInt64] = [], accountGone: Bool = false
        ) -> PaykitFeedReadEnd {
            PaykitFeedReadEnd(WalletReceiveReport(
                generation: 1, sequence: 1, stopped: stopped, more: more, heldCursor: nil, sendersAwaited: 0, events: events, applied: [],
                heldMessages: WalletHeldMessages(released: 0, withdrawn: 0, stillHeld: nil), resends: 0, resendRefused: nil,
                recordsUnlisted: unlisted, scopeKeysAwaited: scopeKeysAwaited,
                keyEpochsAwaited: keyEpochsAwaited, accountGone: accountGone, divergent: [], appRecordOwed: nil
            ))
        }
        let waiting = WalletEvent(id: nil, owners: [], data: .delivery(event: .keptBatchesWaiting(kept: 1, code: nil)))

        let deferred = WalletEvent(
            id: nil, owners: [], data: .inbox(event: .protocolDeferred(seq: 1, storedId: nil, protocol: "paykit", reason: "allowance"))
        )

        XCTAssertEqual(end(), .complete)
        XCTAssertEqual(end(events: [deferred]), .deferred, "A message still waits for what it needs")
        XCTAssertEqual(end(more: true, events: [deferred]), .more)
        XCTAssertEqual(end(events: [deferred, waiting]), .incomplete)
        XCTAssertEqual(end(more: true), .more)
        XCTAssertEqual(end(stopped: true, more: true), .stopped)
        XCTAssertEqual(end(stopped: true), .stopped)
        XCTAssertEqual(end(unlisted: "listing"), .incomplete)
        XCTAssertEqual(end(events: [waiting]), .incomplete, "A request this wallet kept may still go out, or the record of one received")
        XCTAssertEqual(end(scopeKeysAwaited: true), .incomplete, "Records wait for the keys")
        XCTAssertEqual(end(scopeKeysAwaited: true, keyEpochsAwaited: [2]), .incomplete)
        XCTAssertEqual(end(more: true, scopeKeysAwaited: true, keyEpochsAwaited: [2]), .more, "The keys may come with the next read")
        for (stopped, more) in [(false, false), (true, false), (false, true), (true, true)] {
            XCTAssertEqual(end(stopped: stopped, more: more, accountGone: true), .accountGone, "Nothing more is read there")
        }
    }

    func testARequestToAKeyThatDoesntReadIsNeverSent() async {
        do {
            _ = try await host().sendRequest(to: "not-a-key", sats: 1500, note: "", expiresAt: nil, endpoints: Self.ownEndpoints)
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
        XCTAssertEqual(orders.saved.map(\.status), [.cancelled, .failed], "The feed holds no record of it, so it was never sent")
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
        await wallet.set(receiptMsgId: "receipt")

        await host().afterReceive(wallet)

        let confirmed = await wallet.confirmedRecords
        XCTAssertEqual(confirmed, [Data([1])])
        XCTAssertEqual(orders.saved.first?.status, .paid)
        XCTAssertEqual(orders.saved.first?.record, Data([1]))
    }

    // MARK: Paid without a proof

    func testARecordLeftOutCountsAsNeverReadOnceTheClockWasSetBack() {
        var listed = PaykitLastListed<Int, Int>(id: { $0 })
        let (wallet, start) = (NSObject(), Date(timeIntervalSince1970: 1_800_000_000))
        let ahead = start.addingTimeInterval(100)
        _ = listed.records([1, 2], isWhole: true, of: wallet, at: ahead, now: ahead)

        _ = listed.records([2], isWhole: false, of: wallet, at: start, now: start)
        XCTAssertEqual(listed.readAt, [2: start])

        for began in [.distantPast, start.addingTimeInterval(50)] {
            _ = listed.records([], isWhole: false, of: wallet, at: began, now: start.addingTimeInterval(50))
            XCTAssertEqual(listed.readAt, [2: start], "It was not read since")
        }
    }

    private let paidAt = Date(timeIntervalSince1970: 1_800_000_000)

    private func sentOrder(
        status: PaykitSentRequest.Status = .requested, expiresAt: Date? = nil, address: String? = "bcrt1qrequest"
    ) -> PaykitSentRequest {
        var order = PaykitSentRequest(
            id: UUID(), payer: "a", sats: 1500, note: "", createdAt: paidAt, expiresAt: expiresAt, invoice: nil, address: address
        )
        order.requestHash = Data(repeating: 5, count: 32)
        order.status = status
        return order
    }

    private func start(_ order: PaykitSentRequest, _ status: PayeeStatus, stoppedBy: StoppedBy? = nil) async {
        orders = PaykitMemorySentRequests([order])
        wallet = FakeWallet(plans: plans, orders: orders)
        await wallet.set(activity: [[payee(1, hash: order.requestHash, status: status, stoppedBy: stoppedBy)]])
    }

    func testARequestKeepsTheAppThatSentItAndASubscriptionDoesNot() async throws {
        await wallet.set(sendResult: .success(queued))
        let host = host()

        _ = try await host.sendRequest(to: key(2).publicKey, sats: 1500, note: "Coffee", expiresAt: nil, endpoints: Self.ownEndpoints)
        _ = try await host.sendSubscription(proposal(), to: key(2).publicKey)

        XCTAssertEqual(orders.saved.map(\.appId), [Data([7]), nil])
    }

    func testTheOpenRequestsOfARemovedAppEndWithIt() {
        func order(_ status: PaykitSentRequest.Status = .requested, app: UInt8? = 4, expiresAt: Date? = nil) -> PaykitSentRequest {
            var order = sentOrder(status: status, expiresAt: expiresAt)
            order.appId = app.map { Data([$0]) }
            return order
        }
        var paid = order()
        paid.paidAtMs = 1
        var unclear = order(.sending)
        unclear.requestHash = nil
        let expired = order(expiresAt: paidAt)
        let kept = [
            order(app: 5), order(app: nil), order(.accepted), order(.proofReceived), order(.paid), order(.declined), order(.failed),
            paid, unclear, expired,
        ]
        orders = PaykitMemorySentRequests([order(), order(.sending)] + kept)

        host(now: { [paidAt] in paidAt }).appWasRemoved(Data([4]))

        XCTAssertEqual(orders.saved.prefix(2).map(\.status), [.cancelled, .cancelled])
        XCTAssertEqual(Array(orders.saved.dropFirst(2)), kept)
    }

    /// The identity's next app reads the same record, which says requested until the payer's proof is there.
    func testARequestThatEndedWithItsAppStaysCanceledUntilItWasPaid() async throws {
        var order = sentOrder()
        order.appId = Data([4])
        await start(order, .requested)
        let host = host()

        host.appWasRemoved(Data([4]))
        let backup = try XCTUnwrap(PaykitBackedUpRequest(XCTUnwrap(orders.saved.first)))
        await host.afterReceive(wallet)

        XCTAssertEqual(orders.saved.map(\.status), [.cancelled])
        XCTAssertEqual(backup.status, .cancelled, "A later approval brings it back from the wallet backup")

        await wallet.set(activity: [[payee(1, hash: order.requestHash, status: .receipted, attemptId: "a")]])
        await host.afterReceive(wallet)
        XCTAssertEqual(orders.saved.map(\.status), [.paid], "Paid before the app was removed")
    }

    /// Its removal can fail to end them, and leaves one that is still being sent.
    func testTheNextAppEndsTheRequestsARemovedOneLeftOpen() async {
        // The app that sent it, its record's status and what it shows. The open wallet's app is 7.
        let cases: [(app: UInt8?, record: PayeeStatus, shown: PaykitSentRequest.Status)] = [
            (4, .requested, .cancelled), (4, .receipted, .paid), (7, .requested, .requested), (nil, .requested, .requested),
        ]
        for (app, status, shown) in cases {
            var order = sentOrder()
            order.appId = app.map { Data([$0]) }
            await start(order, status)

            await host().afterReceive(wallet)

            XCTAssertEqual(orders.saved.map(\.status), [shown], "app \(app.map(String.init) ?? "unknown"), \(status)")
        }
    }

    /// The identity still lists an app that another one came in the place of here, as its store couldn't be read.
    func testWhatAReplacedAppSentStaysOpenInTheNextAppAndWhatNeverWentOutFails() async throws {
        let payer = try key(2)
        func order(_ hash: UInt8?, _ status: PaykitSentRequest.Status) -> PaykitSentRequest {
            var order = PaykitSentRequest(
                id: UUID(), payer: payer.publicKey, sats: 1500, note: "Coffee", createdAt: paidAt, expiresAt: nil, invoice: nil,
                address: "bcrt1q\(hash.map(String.init) ?? "unclear")"
            )
            order.requestHash = hash.map { Data([$0]) }
            order.status = status
            order.msgId = hash.map { "message \($0)" }
            order.appId = Data([4])
            return order
        }
        // The app was closed before it heard that the second one went out. The fourth waited for the network.
        orders = PaykitMemorySentRequests([order(1, .requested), order(2, .sending), order(nil, .sending), order(4, .sending)])
        wallet = FakeWallet(plans: plans, orders: orders)
        let draft = RequestDraft(
            amount: PaykitBitcoin.amount(sats: 1500),
            destination: .endpoints(endpoints: [ListEndpoint(identifier: "btc-regtest-p2wpkh", payload: "bcrt1qunclear")]),
            paymentReference: "Coffee", proposalExpiresAtMs: nil, paymentDeadlineMs: nil, acceptedEndpointIdentifiers: nil, conversion: nil,
            recurrence: nil, periodDeadlineS: nil, perPeriodEndpoints: false, metadataJson: nil, inviteCode: nil
        )
        await wallet.set(activity: [[1, 2, 3].map { Self.record(of: (payer.bytes, draft), hash: Data([$0])) }])
        let host = host(now: { [paidAt] in paidAt })

        host.appWasRemoved(Data([4]), endsSent: false)
        await wallet.set(readEnds: [.incomplete])
        host.noteRead(wallet, end: .incomplete)
        await host.afterReceive(wallet)
        XCTAssertEqual(orders.saved.last?.status, .sending, "Its record may still come")
        await wallet.set(readEnds: [.complete])
        host.noteRead(wallet, end: .complete)
        await wallet.set(deliveryDelay: .zero, closesAfterDeliveryReads: 0)
        await host.afterReceive(wallet)
        XCTAssertEqual(orders.saved.last?.status, .sending, "Not known whether Paykit still sends it")
        await wallet.set(deliveryDelay: .zero)
        await host.afterReceive(wallet)
        await host.afterReceive(wallet)

        XCTAssertEqual(orders.saved.map(\.status), [.requested, .requested, .requested, .failed])
        XCTAssertEqual(orders.saved.map(\.requestHash), [Data([1]), Data([2]), Data([3]), Data([4])])

        // The open wallet's app is 7. Without the profile nobody can pay them.
        host.appWasRemoved(Data([7]), endsUnknown: true)
        XCTAssertEqual(orders.saved.map(\.status), [.cancelled, .cancelled, .cancelled, .failed])
    }

    /// Any app of the identity can go on with one that the payer has.
    func testASubscriptionFailsWithItsAppsStoreOnlyWhenItNeverWentOut() async {
        for endsSent in [true, false] {
            orders = PaykitMemorySentRequests([PaykitSentRequest.Status.requested, .sending, .sending].enumerated().map { index, status in
                var order = sentOrder()
                order.frequency = .monthly
                order.requestHash = Data([UInt8(index)])
                order.msgId = "message \(index)"
                order.status = status
                return order
            })
            wallet = FakeWallet(plans: plans, orders: orders)
            await wallet.set(activity: [[payee(0, hash: Data([0]), status: .requested), payee(1, hash: Data([1]), status: .requested)]])
            let host = host()

            host.appWasRemoved(Data([4]), endsSent: endsSent)
            XCTAssertEqual(orders.saved.map(\.status), [.requested, .sending, .sending], "ends sent: \(endsSent)")
            host.noteRead(wallet, end: .complete)
            await host.afterReceive(wallet)

            XCTAssertEqual(orders.saved.map(\.status), [.requested, .requested, .failed], "ends sent: \(endsSent)")
        }
    }

    /// Whether the app left isn't known when a profile is deleted without a connection. The wallet backup brings its requests back.
    func testWhatAnAppSentStaysOpenAfterTheNextSignInUnlessItLeft() async throws {
        for hasLeft in [false, true] {
            var order = sentOrder()
            order.appId = Data([4])
            await start(order, .requested)
            host().appWasRemoved(Data([4]), endsUnknown: true, endsSent: hasLeft)

            let kept = try XCTUnwrap(PaykitBackedUpRequest(XCTUnwrap(orders.saved.first)))
            try await start(XCTUnwrap(kept.order(id: order.id)), .requested)
            await host().afterReceive(wallet)

            XCTAssertEqual(orders.saved.map(\.status), [hasLeft ? .cancelled : .requested], "left: \(hasLeft)")
        }
    }

    func testARequestPaidWithoutAProofShowsPaidAndIsCancelledAtThePayerAnHourLater() async {
        await start(sentOrder(), .requested)
        let clock = TestClock(paidAt.addingTimeInterval(60 * 60 - 1))
        let paid = PaykitReceivedPayment(rail: .lightning, paidAtMs: UInt64(paidAt.timeIntervalSince1970 * 1000))
        let host = host(received: PaykitReceivedPayments { _ in paid }, now: { clock.date })

        await host.followRead(of: wallet)

        XCTAssertEqual(orders.saved.first?.shownStatus(), .paid)
        XCTAssertNil(orders.saved.first?.receiptState, "Paykit makes no receipt without a proof")
        XCTAssertEqual(orders.saved.first?.paidWith, .lightning)
        var cancelled = await wallet.cancelledRecords
        XCTAssertEqual(cancelled, [], "A proof may still follow")
        XCTAssertEqual(storeChanges.withLock { $0 }, 0)

        clock.date = paidAt.addingTimeInterval(60 * 60)
        await host.followRead(of: wallet)
        XCTAssertEqual(storeChanges.withLock { $0 }, 1, "The store is backed up with the cancel")
        cancelled = await wallet.cancelledRecords
        let reasons = await wallet.cancelReasons
        XCTAssertEqual(cancelled, [Data([1])])
        XCTAssertEqual(reasons, ["Paid outside Paykit"])
        XCTAssertEqual(orders.saved.first?.shownStatus(), .paid)

        await wallet.set(activity: [[payee(1, hash: orders.saved.first?.requestHash, status: .cancelled)]])
        await host.followRead(of: wallet)
        cancelled = await wallet.cancelledRecords
        XCTAssertEqual(cancelled.count, 1)
        XCTAssertEqual(orders.saved.first?.shownStatus(), .paid)
    }

    func testAProofThatComesAfterTheCancelStillCounts() async {
        var order = sentOrder(status: .cancelled)
        order.paidAtMs = UInt64(paidAt.timeIntervalSince1970 * 1000)
        await start(order, .proofReceived)
        await wallet.set(activity: [
            [payee(1, hash: order.requestHash, status: .proofReceived)], [payee(1, hash: order.requestHash, status: .receipted)],
        ])
        await wallet.set(receiptMsgId: "receipt")
        await wallet.set(delivery: .accepted(acceptedAtMs: 1), for: "receipt")
        let later = paidAt.addingTimeInterval(2 * 60 * 60)

        await host(now: { later }).followRead(of: wallet)

        let confirmed = await wallet.confirmedRecords
        let cancelled = await wallet.cancelledRecords
        XCTAssertEqual(confirmed, [Data([1])])
        XCTAssertEqual(cancelled, [])
        XCTAssertEqual(orders.saved.first?.status, .paid)
        XCTAssertEqual(orders.saved.first?.receiptState, .sent)
    }

    /// The next read is followed while the cancels after the last one go out.
    func testARequestWhoseProofComesWhileAnotherIsCancelledIsNotCancelled() async {
        for isRecordRead in [true, false] {
            let sent = [Data([5]), Data([6])].map { hash in
                var order = sentOrder()
                (order.requestHash, order.paidAtMs) = (hash, paidAt.paykitMs)
                return order
            }
            orders = PaykitMemorySentRequests(sent)
            wallet = FakeWallet(plans: plans, orders: orders)
            func records(_ second: PayeeStatus) -> [PayeeRequest] {
                [payee(1, hash: sent[0].requestHash, status: .requested), payee(2, hash: sent[1].requestHash, status: second)]
            }
            await wallet.set(activity: [records(.requested)])
            await wallet.set(receiptMsgId: "receipt")
            let host = host(now: { [paidAt] in paidAt.addingTimeInterval(60 * 60) })
            let proof = [records(.proofReceived), records(.receipted)]
            await wallet.set(onCancel: { [wallet] _ in
                let reads = Counter()
                await wallet!.set(activity: proof)
                await wallet!.set(beforeActivity: {
                    if reads.next() == 2, !isRecordRead {
                        throw WalletError.Closed
                    }
                })
                await host.afterReceive(wallet!)
                return "msg"
            })

            await host.followRead(of: wallet)

            let cancelled = await wallet.cancelledRecords
            XCTAssertEqual(cancelled, [Data([1])], "record read: \(isRecordRead)")
            XCTAssertEqual(orders.saved.map(\.status), [.cancelled, isRecordRead ? .paid : .requested])
            XCTAssertEqual(orders.saved.map(\.receipt?.msgId), [nil, "receipt"])
        }
    }

    func testARequestWhoseProofComesDuringItsCancelKeepsItsReceipt() async {
        var order = sentOrder()
        order.paidAtMs = paidAt.paykitMs
        await start(order, .requested)
        await wallet.set(delivery: .accepted(acceptedAtMs: 1), for: "receipt")
        await wallet.set(receiptMsgId: "receipt")
        let host = host(now: { [paidAt] in paidAt.addingTimeInterval(60 * 60) })
        let proof = [PayeeStatus.proofReceived, .receipted].map { [payee(1, hash: order.requestHash, status: $0)] }
        await wallet.set(onCancel: { [wallet] _ in
            await wallet!.set(activity: proof)
            await host.afterReceive(wallet!)
            return "msg"
        })

        await host.followRead(of: wallet)

        let cancelled = await wallet.cancelledRecords
        XCTAssertEqual(cancelled, [Data([1])])
        XCTAssertEqual(orders.saved.map(\.status), [.paid])
        XCTAssertEqual(orders.saved.map(\.receiptState), [.sent])
    }

    func testAProofForARequestThatReadsCancelledIsCreditedAndShowsPaid() async {
        let order = sentOrder()
        await start(order, .cancelled, stoppedBy: .payer)
        let host = host()
        await host.afterReceive(wallet)
        XCTAssertEqual(orders.saved.first?.shownStatus(), .declined)

        await wallet.set(activity: [
            [payee(1, hash: order.requestHash, status: .proofReceived)], [payee(1, hash: order.requestHash, status: .receipted)],
        ])
        await wallet.set(receiptMsgId: "receipt")
        await wallet.set(delivery: .accepted(acceptedAtMs: 1), for: "receipt")
        await host.afterReceive(wallet)

        let confirmed = await wallet.confirmedRecords
        XCTAssertEqual(confirmed, [Data([1])])
        XCTAssertEqual(orders.saved.first?.shownStatus(), .paid)
        XCTAssertEqual(orders.saved.first?.receiptState, .sent)
    }

    func testARequestThatExpiredOrHasItsProofIsNotCancelled() async {
        let later = paidAt.addingTimeInterval(2 * 60 * 60)
        let paid = PaykitReceivedPayment(rail: .lightning, paidAtMs: UInt64(paidAt.timeIntervalSince1970 * 1000))
        for (order, status) in [
            (sentOrder(expiresAt: later), PayeeStatus.requested), (sentOrder(), .proofReceived), (sentOrder(), .receipted), (sentOrder(), .rejected),
        ] {
            await start(order, status)
            await host(received: PaykitReceivedPayments { _ in paid }, now: { later }).followRead(of: wallet)

            let cancelled = await wallet.cancelledRecords
            XCTAssertEqual(cancelled, [], "\(status)")
            XCTAssertEqual(orders.saved.first?.shownStatus(), .paid, "\(status)")
        }
    }

    func testAnUnansweredReadIsAskedAgainAfterTheNextReceiveAndAnAnsweredOneOnlyWhenPaymentsChange() async {
        await start(sentOrder(), .requested)
        let reads = Counter()
        let host = host(received: PaykitReceivedPayments { _ in
            guard reads.next() > 1 else { throw PaykitRailUnavailable() }
            return nil
        })

        await host.followRead(of: wallet)
        await host.followRead(of: wallet)
        await host.followRead(of: wallet)
        XCTAssertEqual(reads.count, 2)

        await host.checkReceivedPayments()
        XCTAssertEqual(reads.count, 3)
    }

    /// The wallet is closed while the app is in the background, and the payment's activity is the last change for a while.
    func testAPaymentThatArrivesWhileTheWalletIsClosedIsFoundOnceItIsOpenAgain() async {
        let paid = PaykitReceivedPayment(rail: .onchain, paidAtMs: UInt64(paidAt.timeIntervalSince1970 * 1000))
        for (toldToHost, changesPayments) in [(true, true), (true, false), (false, true)] {
            await start(sentOrder(), .requested)
            let isOpen = OSAllocatedUnfairLock(initialState: true)
            let payment = OSAllocatedUnfairLock<PaykitReceivedPayment?>(initialState: nil)
            let reads = Counter()
            let host = host(received: PaykitReceivedPayments { _ in
                _ = reads.next()
                return payment.withLock { $0 }
            }, openWallet: { [wallet] in isOpen.withLock { $0 } ? wallet : nil })
            await host.followRead(of: wallet)
            await host.followRead(of: wallet)
            XCTAssertEqual(reads.count, 1)

            isOpen.withLock { $0 = false }
            if toldToHost {
                await host.walletClosed()
            }
            payment.withLock { $0 = paid }
            if changesPayments {
                await host.checkReceivedPayments()
            }
            XCTAssertNil(orders.saved.first?.paidAtMs)
            isOpen.withLock { $0 = true }
            await host.followRead(of: wallet)

            XCTAssertEqual(orders.saved.first?.paidAtMs, paid.paidAtMs, "told \(toldToHost), changes \(changesPayments)")
            await host.followRead(of: wallet)
            XCTAssertEqual(reads.count, 2, "Each opening looks once")
        }
    }

    func testARequestLongExpiredIsLookedForOncePerLaunch() async {
        await start(sentOrder(expiresAt: paidAt), .requested)
        let reads = Counter()
        let date = paidAt.addingTimeInterval(25 * 60 * 60)
        let host = host(received: PaykitReceivedPayments { _ in
            _ = reads.next()
            return nil
        }, now: { date })

        await host.checkReceivedPayments()
        await host.checkReceivedPayments()

        XCTAssertEqual(reads.count, 1)
    }

    func testAReceiptsLineIsThatOfTheCreditedPaymentAndFollowsItsDelivery() async {
        await start(sentOrder(), .proofReceived)
        await wallet.set(activity: [
            [payee(1, hash: sentOrder().requestHash, status: .proofReceived, attemptId: "a1")],
            [payee(1, hash: sentOrder().requestHash, status: .receipted, attemptId: "a1")],
        ])
        let host = host()
        await wallet.set(receiptMsgId: "receipt", duringConfirm: { host.paymentVerified(attemptId: "a1", payments: ["txid"]) })
        await wallet.set(delivery: .queued(tries: 1, lastError: nil), for: "receipt")

        await host.afterReceive(wallet)
        XCTAssertEqual(PaykitReceipts.states(of: orders.saved), ["txid": .sending])

        await wallet.set(delivery: .failed(reason: "gone", failedAtMs: 1), for: "receipt")
        await host.afterReceive(wallet)
        XCTAssertEqual(PaykitReceipts.states(of: orders.saved), ["txid": .failed])

        await wallet.set(delivery: .accepted(acceptedAtMs: 1), for: "receipt")
        await host.afterReceive(wallet)
        XCTAssertEqual(PaykitReceipts.states(of: orders.saved), ["txid": .sent])
    }

    func testAReceiptIsKeptWhenTheActivityCannotBeReadAfterItsPaymentWasCredited() async {
        let hash = sentOrder().requestHash
        await start(sentOrder(), .proofReceived)
        await wallet.set(activity: [
            [payee(1, hash: hash, status: .proofReceived, attemptId: "a1")], [payee(1, hash: hash, status: .receipted, attemptId: "a1")],
        ])
        let reads = Counter()
        await wallet.set(beforeActivity: {
            if reads.next() == 2 {
                throw WalletError.Closed
            }
        })
        let host = host()
        await wallet.set(receiptMsgId: "receipt", duringConfirm: { host.paymentVerified(attemptId: "a1", payments: ["txid"]) })
        await wallet.set(delivery: .accepted(acceptedAtMs: 1), for: "receipt")

        await host.afterReceive(wallet)
        XCTAssertEqual(orders.saved.first?.receipt, PaykitSentReceipt(msgId: "receipt", payments: ["txid"]))

        await host.afterReceive(wallet)
        let confirmed = await wallet.confirmedRecords
        XCTAssertEqual(confirmed.count, 1)
        XCTAssertEqual(orders.saved.first?.status, .paid)
        XCTAssertEqual(PaykitReceipts.states(of: orders.saved), ["txid": .sent])
    }

    func testTheScreensHearOnceOfACreditedPaymentAlsoWhenTheActivityCantBeReadAgain() async {
        let hash = sentOrder().requestHash
        var subscription = payee(1, hash: hash, status: .proofReceived, recurring: true)
        subscription.periods = [PeriodView(
            record: Data([2]), billingPeriod: BillingPeriod(startsAt: 1, endsAt: 2), details: [], paid: true, credited: false, receipt: nil
        )]
        let told = OSAllocatedUnfairLock(initialState: 0)
        let observer = NotificationCenter.default.addObserver(
            forName: PaykitWalletRequests.changedNotification, object: nil, queue: nil
        ) { _ in
            told.withLock { $0 += 1 }
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        for record in [payee(1, hash: hash, status: .proofReceived), subscription] {
            for failingRead in [2, nil] {
                let name = "\(record.recurring ? "subscription" : "request"), \(failingRead == nil ? "read again" : "not read again")"
                await start(sentOrder(), .proofReceived)
                await wallet.set(activity: [[record]])
                await wallet.set(receiptMsgId: "receipt")
                let reads = Counter()
                await wallet.set(beforeActivity: {
                    if reads.next() == failingRead {
                        throw WalletError.Closed
                    }
                })
                told.withLock { $0 = 0 }

                try? await host().followOrders(wallet)

                let confirmed = await wallet.confirmedRecords
                XCTAssertEqual(confirmed.count, 1, name)
                XCTAssertEqual(told.withLock { $0 }, 1, name)
            }
        }
    }

    func testAReceiptTheOrdersCouldNotBeWrittenWithIsKeptOnALaterPass() async {
        let hash = sentOrder().requestHash
        await start(sentOrder(), .proofReceived)
        await wallet.set(activity: [
            [payee(1, hash: hash, status: .proofReceived, attemptId: "a1")], [payee(1, hash: hash, status: .receipted, attemptId: "a1")],
        ])
        let host = host()
        await wallet.set(receiptMsgId: "receipt", duringConfirm: { host.paymentVerified(attemptId: "a1", payments: ["txid"]) })
        await wallet.set(delivery: .accepted(acceptedAtMs: 1), for: "receipt")

        orders.set(saveError: CocoaError(.fileWriteOutOfSpace))
        await host.afterReceive(wallet)
        XCTAssertNil(orders.saved.first?.receipt)

        orders.set(saveError: nil)
        await host.afterReceive(wallet)
        XCTAssertEqual(orders.saved.first?.status, .paid)
        XCTAssertEqual(PaykitReceipts.states(of: orders.saved), ["txid": .sent])

        await host.afterReceive(wallet)
        let confirmed = await wallet.confirmedRecords
        XCTAssertEqual(confirmed.count, 2, "A receipt once kept isn't asked for again")
    }

    func testAReceiptThatCouldntBeKeptAtOnceIsKeptInTheSamePass() async throws {
        let hash = sentOrder().requestHash
        await start(sentOrder(), .proofReceived)
        await wallet.set(activity: [
            [payee(1, hash: hash, status: .proofReceived, attemptId: "a1")], [payee(1, hash: hash, status: .receipted, attemptId: "a1")],
        ])
        let orders = try XCTUnwrap(orders)
        let host = host()
        let confirms = Counter()
        await wallet.set(receiptMsgId: "receipt", duringConfirm: {
            orders.set(saveError: confirms.next() == 1 ? CocoaError(.fileWriteOutOfSpace) : nil)
            host.paymentVerified(attemptId: "a1", payments: ["txid"])
        })
        await wallet.set(beforeActivity: { orders.set(saveError: nil) })
        await wallet.set(delivery: .accepted(acceptedAtMs: 1), for: "receipt")

        await host.afterReceive(wallet)

        XCTAssertEqual(confirms.count, 2)
        XCTAssertEqual(PaykitReceipts.states(of: orders.saved), ["txid": .sent])
    }

    func testAReceiptThatCameWhileItsSendWasLookedUpIsKeptOnALaterPass() async throws {
        let payer = try key(2)
        let hash = Data(repeating: 5, count: 32)
        let confirms = Counter()
        await wallet.set(recordsOfSent: {
            [Self.record(of: $0, hash: hash, status: confirms.count < 1 ? .proofReceived : .receipted, attemptId: "a1")]
        })
        let wallet = try XCTUnwrap(wallet)
        let host = host()
        await wallet.set(receiptMsgId: "receipt", duringConfirm: {
            _ = confirms.next()
            host.paymentVerified(attemptId: "a1", payments: ["txid"])
        })
        await wallet.set(delivery: .accepted(acceptedAtMs: 1), for: "receipt")
        await wallet.set(duringCatchUp: { await host.afterReceive(wallet) })

        let sent = try await host.sendRequest(to: payer.publicKey, sats: 1500, note: "Coffee", expiresAt: nil, endpoints: Self.ownEndpoints)
        XCTAssertEqual(sent.requestHash, hash)
        XCTAssertEqual(confirms.count, 1, "Its payment was credited before the order had its record")

        await host.afterReceive(wallet)
        XCTAssertEqual(orders.saved.first?.status, .paid)
        XCTAssertEqual(PaykitReceipts.states(of: orders.saved), ["txid": .sent])

        await host.afterReceive(wallet)
        XCTAssertEqual(confirms.count, 2, "A receipt once kept isn't asked for again")
    }

    func testAReceiptPaykitGaveUpShowsNoLine() async {
        var order = sentOrder(status: .paid)
        order.receipt = PaykitSentReceipt(msgId: "receipt", payments: ["txid"])
        orders = PaykitMemorySentRequests([order])
        wallet = FakeWallet(plans: plans, orders: orders)
        await wallet.set(delivery: .queued(tries: 1, lastError: nil), for: "receipt")
        let host = host()
        await host.afterReceive(wallet)
        XCTAssertEqual(PaykitReceipts.states(of: orders.saved), ["txid": .sending])

        await wallet.set(delivery: nil, for: "receipt")
        await host.afterReceive(wallet)

        XCTAssertEqual(orders.saved.first?.receipt?.state, .unknown)
        XCTAssertEqual(PaykitReceipts.states(of: orders.saved), [:])
    }

    func testAReceiptABackupBroughtAsSentStaysSent() async throws {
        var order = sentOrder(status: .paid)
        order.receipt = PaykitSentReceipt(msgId: "receipt", state: .sent, payments: ["txid"])
        orders = PaykitMemorySentRequests()
        wallet = FakeWallet(plans: plans, orders: orders)
        let host = host()
        try host.restore([XCTUnwrap(PaykitBackedUpRequest(order)?.order(id: order.id))])

        await host.afterReceive(wallet)

        XCTAssertEqual(PaykitReceipts.states(of: orders.saved), ["txid": .sent])
        let reads = await wallet.deliveryReads
        XCTAssertEqual(reads, 0)
    }

    /// The host after a wallet backup brought a request back whose payment Paykit credited before: without its receipt.
    private func hostWithRestoredReceiptedRequest(now: @escaping @Sendable () -> Date = { Date() }) async throws -> PaykitWalletRequests {
        let order = sentOrder()
        orders = PaykitMemorySentRequests()
        wallet = FakeWallet(plans: plans, orders: orders)
        await wallet.set(activity: [[payee(1, hash: order.requestHash, status: .receipted, attemptId: "a1")]])
        let host = host(now: now)
        try host.restore([XCTUnwrap(PaykitBackedUpRequest(order)?.order(id: order.id))])
        return host
    }

    func testARestoredRequestGetsItsReceiptFromPaykitOnce() async throws {
        let host = try await hostWithRestoredReceiptedRequest()
        await wallet.set(receiptMsgId: "receipt", duringConfirm: { host.paymentVerified(attemptId: "a1", payments: ["txid"]) })

        for _ in 0 ..< 3 {
            await host.afterReceive(wallet)
        }

        XCTAssertEqual(orders.saved.first?.status, .paid)
        // Paykit no longer knows how a receipt from before the restore was delivered, so no line claims anything.
        XCTAssertEqual(orders.saved.first?.receipt, PaykitSentReceipt(msgId: "receipt", state: .unknown, payments: ["txid"]))
        XCTAssertEqual(PaykitReceipts.states(of: orders.saved), [:])
        let reads = await wallet.deliveryReads
        XCTAssertEqual(reads, 1, "Nothing can make it known later")
        let confirmed = await wallet.confirmedRecords
        XCTAssertEqual(confirmed.count, 1)
    }

    func testARestoredRequestGetsItsReceiptOnceTheWalletHasItsPaymentsAgain() async throws {
        let clock = TestClock(paidAt)
        let host = try await hostWithRestoredReceiptedRequest(now: { clock.date })
        await host.afterReceive(wallet)
        XCTAssertNil(orders.saved.first?.receipt, "A wallet that hasn't synced confirms no payment")

        clock.date = paidAt.addingTimeInterval(5 * 60)
        await wallet.set(delivery: .accepted(acceptedAtMs: 1), for: "receipt")
        await wallet.set(receiptMsgId: "receipt", duringConfirm: { host.paymentVerified(attemptId: "a1", payments: ["txid"]) })
        await host.afterReceive(wallet)

        XCTAssertEqual(PaykitReceipts.states(of: orders.saved), ["txid": .sent])
    }

    func testAReceiptWhosePaymentIsNeverConfirmedIsNotAskedForWithoutEnd() async throws {
        let clock = TestClock(paidAt)
        let host = try await hostWithRestoredReceiptedRequest(now: { clock.date })
        for minute in 0 ..< 60 {
            clock.date = paidAt.addingTimeInterval(TimeInterval(minute * 60))
            await host.afterReceive(wallet)
        }

        XCTAssertEqual(orders.saved.first?.status, .paid)
        let confirmed = await wallet.confirmedRecords
        XCTAssertEqual(confirmed.count, 10)
    }

    func testAReceiptIsAskedForAnewOnceTheStoreWasReplaced() async throws {
        let clock = TestClock(paidAt)
        let host = try await hostWithRestoredReceiptedRequest(now: { clock.date })
        await host.afterReceive(wallet)
        clock.date = paidAt.addingTimeInterval(60 * 60)

        host.storeRemoved()
        await wallet.set(delivery: .accepted(acceptedAtMs: 1), for: "receipt")
        await wallet.set(receiptMsgId: "receipt", duringConfirm: { host.paymentVerified(attemptId: "a1", payments: ["txid"]) })
        await host.afterReceive(wallet)

        XCTAssertEqual(PaykitReceipts.states(of: orders.saved), ["txid": .sent])
    }

    // MARK: USDT transfers for a sent request

    private func usdtOrder(hash: UInt8 = 5, usdCents: UInt64 = 500, address: String? = nil) -> PaykitSentRequest {
        var order = PaykitSentRequest(
            id: UUID(), payer: "payer\(hash)", sats: address == nil ? 0 : 5000, note: "", createdAt: paidAt, expiresAt: nil, invoice: nil,
            address: address, usdtUnits: usdCents * 10000, usdCents: usdCents
        )
        order.requestHash = Data(repeating: hash, count: 32)
        order.status = .requested
        return order
    }

    private func usdtOrder(hash: UInt8, holding transfer: PaykitUsdtReceived?) -> PaykitSentRequest {
        var order = usdtOrder(hash: hash)
        order.usdtReceived = transfer
        return order
    }

    private func transfer(units: UInt64) -> PaykitUsdtReceived {
        PaykitUsdtReceived(transfer: "0xab:7", units: units, receivedAtMs: UInt64(paidAt.timeIntervalSince1970 * 1000))
    }

    func testACreditedUsdtTransferStaysWithItsOrderAndShowsItsReceipt() async throws {
        let order = usdtOrder()
        await start(order, .proofReceived)
        await wallet.set(activity: [
            [payee(1, hash: order.requestHash, status: .proofReceived, attemptId: "a")],
            [payee(1, hash: order.requestHash, status: .receipted, attemptId: "a")],
        ])
        await wallet.set(delivery: .accepted(acceptedAtMs: 1), for: "receipt")
        let host = host()
        let received = transfer(units: 5_000_000)
        await wallet.set(receiptMsgId: "receipt", duringConfirm: {
            host.usdtReceived(attemptId: "a", received)
            host.paymentVerified(attemptId: "a", payments: [received.transfer])
        })

        await host.afterReceive(wallet)
        host.usdtReceived(attemptId: "a", received)
        await host.afterReceive(wallet)

        let saved = try XCTUnwrap(orders.saved.first)
        XCTAssertEqual(saved.status, .paid)
        XCTAssertEqual(saved.usdtReceived?.transfer, "0xab:7")
        XCTAssertEqual(PaykitReceipts.states(of: orders.saved), ["0xab:7": .sent])
        XCTAssertEqual(
            PaymentRequestEntry.sent(saved).statusText,
            t("wallet__payment_request_payment_verified") + " · " + usdtExactAmount(5_000_000) + " USDT"
        )
    }

    /// The backup carries no receipt still on its way, and Paykit can name it again without checking the payment.
    func testARestoredUsdtPaymentStaysWhenPaykitNamesItsReceiptWithoutCheckingIt() async throws {
        let received = transfer(units: 5_000_000)
        var order = usdtOrder()
        order.status = .paid
        order.usdtReceived = received
        order.receipt = PaykitSentReceipt(msgId: "receipt", state: .sending, payments: [received.transfer])
        orders = PaykitMemorySentRequests()
        wallet = FakeWallet(plans: plans, orders: orders)
        await wallet.set(activity: [[payee(1, hash: order.requestHash, status: .receipted, attemptId: "a")]])
        await wallet.set(receiptMsgId: "receipt")
        let host = host()
        try host.restore([XCTUnwrap(PaykitBackedUpRequest(order)?.order(id: order.id))])

        await host.afterReceive(wallet)

        let saved = try XCTUnwrap(orders.saved.first)
        XCTAssertEqual(saved.receipt?.msgId, "receipt")
        XCTAssertEqual(saved.status, .paid)
        XCTAssertEqual(saved.usdtReceived, received)
    }

    func testAUsdtPaymentPaykitCreditedShowsThoughBitcoinArrivedForTheRequestToo() async throws {
        let received = transfer(units: 5_000_000)
        let order = usdtOrder(address: "bcrt1q")
        var credited = order
        credited.status = .paid
        credited.usdtReceived = received
        credited.receipt = PaykitSentReceipt(msgId: "receipt", state: .sent, payments: [received.transfer])
        var both = credited
        both.paidAtMs = 1
        both.paidWith = .onchain
        XCTAssertEqual(PaymentRequestEntry.sent(both).statusText, Self.paidInUsdt, "The receipt says what paid it")
        XCTAssertEqual(PaymentRequestEntry.sent(both).paymentOption, .usdt)

        // Paykit credits it while the bitcoin payment is looked up.
        await start(order, .receipted)
        let orders = try XCTUnwrap(orders)
        let paid = PaykitReceivedPayment(rail: .onchain, paidAtMs: 1)
        await host(received: PaykitReceivedPayments { [credited] _ in
            try orders.save([credited])
            return paid
        }).checkReceivedPayments()

        XCTAssertEqual(orders.saved, [credited])
    }

    private static let paidInUsdt = t("wallet__payment_request_payment_verified") + " · " + usdtExactAmount(5_000_000) + " USDT"

    /// A dollar request paid in USDT, and what the wallet backup has of it.
    private func backedUpUsdtOrder() throws -> (order: PaykitSentRequest, backup: [String: JSONValue]) {
        let received = transfer(units: 5_000_000)
        var order = usdtOrder(address: "bcrt1q")
        order.status = .paid
        order.usdtReceived = received
        order.receipt = PaykitSentReceipt(msgId: "receipt", state: .sent, payments: [received.transfer])
        XCTAssertEqual(PaymentRequestEntry.sent(order).statusText, Self.paidInUsdt)
        return try (order, JSONDecoder().decode([String: JSONValue].self, from: JSONEncoder().encode(PaykitBackedUpRequest(order))))
    }

    private func hostRestoring(_ backup: [String: JSONValue], id: UUID, activity: [PayeeRequest]) async throws -> PaykitWalletRequests {
        orders = PaykitMemorySentRequests()
        wallet = FakeWallet(plans: plans, orders: orders)
        await wallet.set(activity: [activity])
        let host = host()
        let request = try JSONDecoder().decode(PaykitBackedUpRequest.self, from: JSONEncoder().encode(backup))
        try host.restore([XCTUnwrap(request.order(id: id))])
        return host
    }

    func testARestoredRequestReadsPaidInUsdtAtOnce() async throws {
        let (order, backup) = try backedUpUsdtOrder()
        // Paykit has no record of it when the wallet joined anew after the restore.
        for activity in [[], [payee(1, hash: order.requestHash, status: .receipted, attemptId: "a")]] {
            let host = try await hostRestoring(backup, id: order.id, activity: activity)

            for _ in 0 ..< 2 {
                let restored = try XCTUnwrap(orders.saved.first)
                XCTAssertEqual(restored.price, order.price)
                XCTAssertEqual(restored.usdtUnits, order.usdtUnits)
                XCTAssertEqual(restored.usdtReceived, order.usdtReceived)
                XCTAssertEqual(PaymentRequestEntry.sent(restored).statusText, Self.paidInUsdt)
                XCTAssertEqual(PaymentRequestEntry.sent(restored).paymentOption, .usdt)
                XCTAssertEqual(PaykitReceipts.states(of: orders.saved), PaykitReceipts.states(of: [order]))
                await host.afterReceive(wallet)
            }

            let asked = await wallet.confirmedRecords
            XCTAssertEqual(asked, [], "Nothing is missing that Paykit has to tell")
        }
    }

    func testARequestOfABackupWithoutItsReceiptReadsPaidInUsdtOncePaykitNamedIt() async throws {
        var (order, backup) = try backedUpUsdtOrder()
        let received = try XCTUnwrap(order.usdtReceived)
        backup["receipt"] = nil
        let host = try await hostRestoring(
            backup, id: order.id, activity: [payee(1, hash: order.requestHash, status: .receipted, attemptId: "a")]
        )
        let restored = try XCTUnwrap(orders.saved.first)
        XCTAssertEqual(PaymentRequestEntry.sent(restored).statusText, t("wallet__payment_request_status_paid"))
        await wallet.set(receiptMsgId: "receipt", duringConfirm: {
            host.usdtReceived(attemptId: "a", received)
            host.paymentVerified(attemptId: "a", payments: [received.transfer])
        })

        await host.afterReceive(wallet)

        let shown = try XCTUnwrap(orders.saved.first)
        XCTAssertEqual(PaymentRequestEntry.sent(shown).statusText, Self.paidInUsdt)
    }

    func testTooLittleUsdtIsKeptWithTheOrderThoughPaykitCreditsNothing() async throws {
        let order = usdtOrder()
        await start(order, .proofReceived)
        await wallet.set(activity: [[payee(1, hash: order.requestHash, status: .proofReceived, attemptId: "a")]])
        let host = host()
        let received = transfer(units: 4_000_000)
        await wallet.set(receiptMsgId: nil, duringConfirm: {
            host.usdtReceived(attemptId: "a", received)
            throw SendFailed()
        })

        await host.afterReceive(wallet)

        let saved = try XCTUnwrap(orders.saved.first)
        XCTAssertEqual(saved.status, .proofReceived)
        XCTAssertEqual(
            PaymentRequestEntry.sent(saved).statusText,
            t("wallet__payment_request_underpaid") + " · " + usdtExactAmount(4_000_000) + " USDT"
        )
        XCTAssertEqual(PaykitReceipts.states(of: orders.saved), [:], "Paykit sends no receipt for it")
    }

    func testAUsdtTransferPaykitCreditsNothingForNeverReadsAsAPayment() async throws {
        let order = usdtOrder()
        await start(order, .proofReceived)
        await wallet.set(activity: [[payee(1, hash: order.requestHash, status: .proofReceived, attemptId: "a")]])
        let host = host()
        let received = transfer(units: 5_000_000)
        // The payer may have paid another request, or a contact, with it.
        await wallet.set(receiptMsgId: nil, duringConfirm: {
            host.usdtReceived(attemptId: "a", received)
            host.paymentVerified(attemptId: "a", payments: [received.transfer])
        })

        await host.afterReceive(wallet)

        let saved = try XCTUnwrap(orders.saved.first)
        XCTAssertEqual(PaymentRequestEntry.sent(saved).statusText, t("wallet__payment_request_status_proof_submitted"))
        XCTAssertEqual(PaymentRequestEntry.sent(saved).amountStatus, t("wallet__payment_request_status_pending").localizedLowercase)
    }

    func testAUsdtTransferRefusedForOneRequestGoesToTheOneItPays() async throws {
        let (refused, paid) = (usdtOrder(hash: 5, usdCents: 1000), usdtOrder(hash: 6))
        let received = transfer(units: 5_000_000)
        for records in [[1, 2], [2, 1]] as [[UInt8]] {
            func activity(_ paidStatus: PayeeStatus) -> [PayeeRequest] {
                records.map {
                    $0 == 1 ? payee(1, hash: refused.requestHash, status: .proofReceived, attemptId: "a")
                        : payee(2, hash: paid.requestHash, status: paidStatus, attemptId: "b")
                }
            }
            orders = PaykitMemorySentRequests([refused, paid])
            wallet = FakeWallet(plans: plans, orders: orders)
            await wallet.set(activity: [activity(.requested), activity(.proofReceived), activity(.receipted)])
            let host = host()
            await wallet.set(receiptMsgIdOfRecord: { record in
                let attemptId = record == Data([1]) ? "a" : "b"
                host.usdtReceived(attemptId: attemptId, received)
                guard attemptId == "b" else { throw SendFailed() }
                host.paymentVerified(attemptId: attemptId, payments: [received.transfer])
                return "receipt"
            })

            await host.afterReceive(wallet)
            XCTAssertEqual(
                try PaymentRequestEntry.sent(XCTUnwrap(orders.saved.first)).statusText,
                t("wallet__payment_request_underpaid") + " · " + usdtExactAmount(5_000_000) + " USDT"
            )

            for _ in 0 ..< 2 {
                await host.afterReceive(wallet)
                XCTAssertEqual(orders.saved.map { $0.usdtReceived?.transfer }, [nil, received.transfer], "\(records)")
                XCTAssertEqual(orders.saved.map { PaymentRequestEntry.sent($0).statusText }, [
                    t("wallet__payment_request_status_proof_submitted"),
                    t("wallet__payment_request_payment_verified") + " · " + usdtExactAmount(5_000_000) + " USDT",
                ], "\(records)")
            }
        }
    }

    func testARequestThatBitcoinPaidAfterTooLittleUsdtKeepsOnlyWhatPaidIt() async throws {
        let order = usdtOrder(address: "bcrt1q")
        await start(order, .proofReceived)
        await wallet.set(activity: [
            [payee(1, hash: order.requestHash, status: .proofReceived, attemptId: "a")],
            [payee(1, hash: order.requestHash, status: .proofReceived, attemptId: "b")],
            [payee(1, hash: order.requestHash, status: .receipted, attemptId: "b")],
        ])
        let host = host()
        let received = transfer(units: 4_000_000)
        await wallet.set(receiptMsgIdOfRecord: { _ in
            host.usdtReceived(attemptId: "a", received)
            throw SendFailed()
        })
        await host.afterReceive(wallet)
        XCTAssertEqual(orders.saved.first?.usdtReceived, received)

        await wallet.set(receiptMsgIdOfRecord: { _ in
            host.paymentVerified(attemptId: "b", payments: ["txid"])
            return "receipt"
        })
        await host.afterReceive(wallet)

        let saved = try XCTUnwrap(orders.saved.first)
        XCTAssertNil(saved.usdtReceived)
        XCTAssertEqual(PaymentRequestEntry.sent(saved).statusText, t("wallet__payment_request_status_paid"))
        XCTAssertEqual(PaymentRequestEntry.sent(saved).paymentOption, .savings)
    }

    func testAPaidRequestKeepsTheUsdtTransferThatPaidItWhenAnOlderProofNamesAnotherOne() async throws {
        let credited = transfer(units: 5_000_000)
        // Its receipt can still be missing here, as after a restore.
        for receipt in [PaykitSentReceipt(msgId: "receipt", state: .sent, payments: [credited.transfer]), nil] {
            var order = usdtOrder()
            (order.status, order.usdtReceived, order.receipt) = (.paid, credited, receipt)
            await start(order, .proofReceived)
            await wallet.set(activity: [[payee(1, hash: order.requestHash, status: .proofReceived, attemptId: "a")]])
            let host = host()
            await wallet.set(receiptMsgId: nil, duringConfirm: {
                host.usdtReceived(attemptId: "a", PaykitUsdtReceived(transfer: "0xcd:1", units: 4_000_000, receivedAtMs: credited.receivedAtMs))
                throw SendFailed()
            })

            await host.afterReceive(wallet)

            let saved = try XCTUnwrap(orders.saved.first)
            XCTAssertEqual(saved.usdtReceived, credited, "receipt: \(receipt != nil)")
            XCTAssertEqual(saved.status, .paid, "receipt: \(receipt != nil)")
        }
    }

    /// The backup had the receipt without the transfer it is for.
    func testARestoredRequestTakesOnlyTheUsdtTransferItsReceiptNamesWhenConfirmingFails() async throws {
        let credited = transfer(units: 5_000_000)
        var order = usdtOrder(address: "bcrt1q")
        (order.status, order.receipt) = (.paid, PaykitSentReceipt(msgId: "receipt", state: .sent, payments: [credited.transfer]))
        let restored = try XCTUnwrap(PaykitBackedUpRequest(order)?.order(id: order.id))
        await start(restored, .proofReceived)
        await wallet.set(activity: [[payee(1, hash: order.requestHash, status: .proofReceived, attemptId: "a")]])
        let host = host()
        let other = PaykitUsdtReceived(transfer: "0xcd:1", units: 4_000_000, receivedAtMs: credited.receivedAtMs)
        for (found, kept) in [(other, nil), (credited, credited), (other, credited)] {
            await wallet.set(receiptMsgId: nil, duringConfirm: {
                host.usdtReceived(attemptId: "a", found)
                throw SendFailed()
            })

            await host.afterReceive(wallet)

            XCTAssertEqual(orders.saved.first?.usdtReceived, kept)
        }
        let shown = try PaymentRequestEntry.sent(XCTUnwrap(orders.saved.first))
        XCTAssertEqual(
            shown.statusText, t("wallet__payment_request_payment_verified") + " · " + usdtExactAmount(5_000_000) + " USDT"
        )
        XCTAssertEqual(shown.paymentOption, .usdt)
    }

    /// A request that was refused a transfer and paid in bitcoin can still hold it, with a receipt that names no payment.
    func testTheRequestWhoseReceiptNamesAUsdtTransferTakesItFromOneThatDoesNot() async throws {
        let credited = transfer(units: 5_000_000)
        var refused = usdtOrder(hash: 6, address: "bcrt1q")
        (refused.status, refused.usdtReceived, refused.receipt) = (.paid, credited, PaykitSentReceipt(msgId: "a", state: .sent))
        var order = usdtOrder()
        (order.status, order.usdtReceived) = (.paid, credited)
        order.receipt = PaykitSentReceipt(msgId: "b", state: .sent, payments: [credited.transfer])
        let restored = try XCTUnwrap(PaykitBackedUpRequest(order)?.order(id: order.id))
        var withoutTransfer = restored
        withoutTransfer.usdtReceived = nil

        // The transfer comes with the backup, or only with the check of a proof that fails.
        for isRestored in [true, false] {
            orders = PaykitMemorySentRequests(isRestored ? [refused] : [refused, withoutTransfer])
            wallet = FakeWallet(plans: plans, orders: orders)
            await wallet.set(activity: [[payee(1, hash: order.requestHash, status: .proofReceived, attemptId: "a")]])
            let host = host()
            if isRestored {
                try host.restore([restored])
            } else {
                await wallet.set(receiptMsgId: nil, duringConfirm: {
                    host.usdtReceived(attemptId: "a", credited)
                    throw SendFailed()
                })
                await host.afterReceive(wallet)
            }

            XCTAssertEqual(orders.saved.map(\.usdtReceived), [nil, credited], "restored: \(isRestored)")
        }
    }

    func testARestoredReceiptBringsItsUsdtTransferToARequestThatHasItWithoutOne() throws {
        let credited = transfer(units: 5_000_000)
        var here = usdtOrder()
        (here.status, here.usdtReceived) = (.paid, credited)
        var backedUp = here
        backedUp.usdtReceived = PaykitUsdtReceived(transfer: "0xcd:1", units: 4_000_000, receivedAtMs: credited.receivedAtMs)
        backedUp.receipt = PaykitSentReceipt(msgId: "receipt", state: .sent, payments: [credited.transfer])
        orders = PaykitMemorySentRequests([here])

        try host().restore([XCTUnwrap(PaykitBackedUpRequest(backedUp)?.order(id: backedUp.id))])

        XCTAssertEqual(orders.saved.map(\.usdtReceived), [credited])
    }

    func testARestoreGivesATransferToTheOnlyRequestWhoseReceiptNamesIt() throws {
        let credited = transfer(units: 5_000_000)
        let other = PaykitUsdtReceived(transfer: "0xcd:1", units: 4_000_000, receivedAtMs: credited.receivedAtMs)
        var here = usdtOrder()
        (here.status, here.receipt) = (.paid, PaykitSentReceipt(msgId: "receipt", state: .sent, payments: [credited.transfer]))
        var named = usdtOrder(hash: 6, holding: credited)
        (named.status, named.receipt) = (.paid, PaykitSentReceipt(msgId: "another", state: .sent, payments: [credited.transfer]))
        // What another request holds here, what the backup brings for this one, and what both are left with.
        for (holds, brings, kept) in [
            (usdtOrder(hash: 7, holding: credited), credited, [nil, credited]),
            (usdtOrder(hash: 7, holding: credited), nil, [nil, credited]),
            (usdtOrder(hash: 7, holding: other), other, [other, nil]),
            (usdtOrder(hash: 7), other, [nil, nil]),
            (usdtOrder(hash: 7), credited, [nil, credited]),
            // Two receipts name it, so it stays where it is.
            (named, credited, [credited, nil]),
        ] {
            var backedUp = here
            (backedUp.receipt, backedUp.usdtReceived) = (nil, brings)
            let restored = try XCTUnwrap(PaykitBackedUpRequest(backedUp)?.order(id: backedUp.id))
            orders = PaykitMemorySentRequests([holds, here])
            let host = host()

            for _ in 0 ..< 2 {
                try host.restore([restored])

                XCTAssertEqual(orders.saved.map(\.usdtReceived), kept)
            }
        }
    }

    func testARestoreEndsTheSameWhicheverRequestOfTheBackupComesFirst() throws {
        let credited = transfer(units: 5_000_000)
        let other = PaykitUsdtReceived(transfer: "0xcd:1", units: 4_000_000, receivedAtMs: credited.receivedAtMs)
        let holder = usdtOrder(hash: 7, holding: credited)
        let first = usdtOrder(hash: 7, holding: other)
        var second = usdtOrder(hash: 6, holding: credited)
        (second.status, second.receipt) = (.paid, PaykitSentReceipt(msgId: "receipt", state: .sent, payments: [credited.transfer]))
        let restored = try [first, second].map { try XCTUnwrap(PaykitBackedUpRequest($0)?.order(id: $0.id)) }

        for backedUp in [restored, Array(restored.reversed())] {
            orders = PaykitMemorySentRequests([holder])
            let host = host()

            for _ in 0 ..< 2 {
                try host.restore(backedUp)

                XCTAssertEqual(orders.saved.first { $0.requestHash == first.requestHash }?.usdtReceived, other)
                XCTAssertEqual(orders.saved.first { $0.requestHash == second.requestHash }?.usdtReceived, credited)
            }
        }
    }

    func testARestoreGivesTheUsdtTransfersAlikeInAnyOrderOfTheCopiesAndAgain() throws {
        let credited = transfer(units: 5_000_000)
        let other = PaykitUsdtReceived(transfer: "0xcd:1", units: 4_000_000, receivedAtMs: credited.receivedAtMs)
        func copy(_ hash: UInt8, holding: PaykitUsdtReceived? = nil, receiptFor payment: String? = nil, isPaid: Bool = false) throws
            -> PaykitSentRequest
        {
            var order = usdtOrder(hash: hash, holding: holding)
            if isPaid || payment != nil {
                order.status = .paid
            }
            order.receipt = payment.map { PaykitSentReceipt(msgId: "receipt \(hash)", state: .sent, payments: [$0]) }
            return try XCTUnwrap(PaykitBackedUpRequest(order)?.order(id: order.id))
        }
        var unreadable = try copy(7)
        (unreadable.status, unreadable.receipt) = (.paid, PaykitSentReceipt(msgId: "unreadable", state: .sent))
        let third = PaykitUsdtReceived(transfer: "0x12:1", units: 3_000_000, receivedAtMs: credited.receivedAtMs)
        // The request with hash 7 holds `credited` here, and nothing else does.
        let cases: [(name: String, backup: [PaykitSentRequest], kept: [(UInt8, PaykitUsdtReceived?)])] = try [
            ("Its receipt names bitcoin, two others the transfer", [
                copy(7, receiptFor: "bitcoin"), copy(6, receiptFor: credited.transfer), copy(4, receiptFor: credited.transfer),
            ], [(7, nil), (4, nil), (6, nil)]),
            ("Its receipt names bitcoin", [copy(7, receiptFor: "bitcoin"), copy(6, holding: credited)], [(7, nil), (6, credited)]),
            ("Its receipt names another transfer", [copy(7, receiptFor: "0xef:1"), copy(6, holding: credited)], [(7, nil), (6, credited)]),
            ("Two receipts name it", [
                copy(7, holding: other, isPaid: true), copy(5, holding: other), copy(6, receiptFor: credited.transfer),
                copy(4, receiptFor: credited.transfer),
            ], [(7, credited), (4, nil), (5, other), (6, nil)]),
            ("What would replace it goes elsewhere", [
                copy(7, holding: other, isPaid: true), copy(6, receiptFor: other.transfer), copy(5, holding: credited),
            ], [(7, credited), (5, nil), (6, other)]),
            ("Its receipt's payments can't be read", [unreadable], [(7, nil)]),
            ("A later one claims the replacement too", [
                copy(7, holding: other, isPaid: true), copy(6, holding: other, isPaid: true), copy(5, holding: credited),
            ], [(7, other), (6, nil), (5, credited)]),
        ]
        // Here the request with hash 6 holds `other` besides.
        let casesOfTwo: [(name: String, backup: [PaykitSentRequest], kept: [(UInt8, PaykitUsdtReceived?)])] = try [
            ("What would replace it is held by another", [
                copy(7, holding: other, isPaid: true), copy(5, holding: credited),
            ], [(7, credited), (6, other), (5, nil)]),
            ("Two copies of a request, one paid with what another holds", [
                copy(7, holding: other, isPaid: true), copy(7, holding: third),
            ], [(7, credited), (6, other)]),
            ("A receipt gives the other holder another", [
                copy(6, holding: third, receiptFor: third.transfer), copy(7, holding: other, isPaid: true), copy(5, holding: credited),
            ], [(7, other), (6, third), (5, credited)]),
            ("Two want the same one", [
                copy(7, holding: third, isPaid: true), copy(6, holding: third, isPaid: true),
            ], [(7, credited), (6, third)]),
            ("Two would swap", [
                copy(7, holding: other, isPaid: true), copy(6, holding: credited, isPaid: true),
            ], [(7, credited), (6, other)]),
        ]
        let one = [usdtOrder(hash: 7, holding: credited)]
        let two = one + [usdtOrder(hash: 6, holding: other)]
        let all = cases.map { (here: one, $0) } + casesOfTwo.map { (here: two, $0) }

        for (here, (name, backup, kept)) in all {
            for (present, backedUp) in [here, here.reversed()].flatMap({ present in
                [backup, backup.reversed()].map { (Array(present), Array($0)) }
            }) {
                orders = PaykitMemorySentRequests(present)
                let host = host()

                for _ in 0 ..< 2 {
                    try host.restore(backedUp)

                    // Each request by its hash, as the new ones are listed in the backup's order.
                    let saved = orders.saved.sorted { ($0.requestHash?.first ?? 0) < ($1.requestHash?.first ?? 0) }
                    let expected = kept.sorted { $0.0 < $1.0 }
                    XCTAssertEqual(saved.map { $0.requestHash?.first }, expected.map { Optional($0.0) }, name)
                    XCTAssertEqual(saved.map(\.usdtReceived), expected.map(\.1), name)
                }
            }
        }
    }

    func testARestoreKeepsBothOfTwoRequestsWithTheSameTermsWhicheverComesFirst() throws {
        let payer = try key(2).publicKey
        func request() -> PaykitSentRequest {
            PaykitSentRequest(
                id: UUID(), payer: payer, sats: 1500, note: "Coffee", createdAt: paidAt, expiresAt: nil, invoice: "lnbc", address: nil
            )
        }
        let here = request()
        var own = here
        (own.requestHash, own.status) = (Data(repeating: 7, count: 32), .requested)
        var twin = request()
        (twin.requestHash, twin.status) = (Data(repeating: 6, count: 32), .paid)

        for backedUp in [[own, twin], [twin, own]] {
            orders = PaykitMemorySentRequests([here])
            let host = host()

            for _ in 0 ..< 2 {
                try host.restore(backedUp)

                XCTAssertEqual(orders.saved.map(\.id), [here.id, twin.id])
                XCTAssertEqual(orders.saved.map(\.requestHash), [own.requestHash, twin.requestHash])
            }
        }
    }

    func testARestoreMatchesNeitherOfTwoCopiesWithTheSameTermsToAnUnclearSend() throws {
        let payer = try key(2).publicKey
        func request() -> PaykitSentRequest {
            PaykitSentRequest(
                id: UUID(), payer: payer, sats: 1500, note: "Coffee", createdAt: paidAt, expiresAt: nil, invoice: "lnbc", address: nil
            )
        }
        let here = request()
        var open = request()
        (open.requestHash, open.status) = (Data(repeating: 7, count: 32), .requested)
        var paid = request()
        (paid.requestHash, paid.status) = (Data(repeating: 6, count: 32), .paid)

        for backedUp in [[open, paid], [paid, open]] {
            orders = PaykitMemorySentRequests([here])
            let host = host()

            for _ in 0 ..< 2 {
                try host.restore(backedUp)

                XCTAssertEqual(orders.saved.map(\.id), [here.id] + backedUp.map(\.id), "In the backup's order")
                XCTAssertEqual(orders.saved.map(\.requestHash), [nil] + backedUp.map(\.requestHash))
                XCTAssertEqual(orders.saved.map(\.status), [here.status] + backedUp.map(\.status))
            }
        }
    }

    func testARestoreTakesTwoCopiesOfARequestAsOne() throws {
        let payer = try key(2).publicKey
        func request() -> PaykitSentRequest {
            PaykitSentRequest(
                id: UUID(), payer: payer, sats: 1500, note: "Coffee", createdAt: paidAt, expiresAt: nil, invoice: "lnbc", address: nil
            )
        }
        let hash = Data(repeating: 7, count: 32)
        let here = request()
        let twin = request()
        var own = here
        (own.requestHash, own.status) = (hash, .requested)
        var listed = request()
        (listed.requestHash, listed.status) = (hash, .requested)
        var again = request()
        (again.requestHash, again.status) = (hash, .requested)
        // What is here, what the backup holds, and the hashes left here.
        let cases: [(here: [PaykitSentRequest], backup: [PaykitSentRequest], kept: [Data?])] = [
            // Its copy under another ID belongs to it once its hash is known, not to the twin with the same terms.
            ([here, twin], [own, listed], [hash, nil]),
            // Two copies with one hash are one request.
            ([here], [listed, again], [hash]),
        ]

        for (present, backup, kept) in cases {
            for backedUp in [backup, Array(backup.reversed())] {
                orders = PaykitMemorySentRequests(present)
                let host = host()

                for _ in 0 ..< 2 {
                    try host.restore(backedUp)

                    XCTAssertEqual(orders.saved.map(\.id), present.map(\.id))
                    XCTAssertEqual(orders.saved.map(\.requestHash), kept)
                }
            }
        }
    }

    func testAListThatIsBroughtBackKeepsItsOrder() throws {
        let ids = try ["00000000-0000-0000-0000-000000000001", "00000000-0000-0000-0000-000000000002"].map {
            try XCTUnwrap(UUID(uuidString: $0))
        }
        let ofSeven = try XCTUnwrap(PaykitBackedUpRequest(usdtOrder(hash: 7)))
        let first = try XCTUnwrap(ofSeven.order(id: ids[1]))
        let second = try XCTUnwrap(PaykitBackedUpRequest(usdtOrder(hash: 6))?.order(id: UUID()))
        let again = try XCTUnwrap(ofSeven.order(id: ids[0]))
        orders = PaykitMemorySentRequests([])

        try host().restore([first, second, again])

        // Two copies of one request are listed where the first is, under the smaller ID.
        XCTAssertEqual(orders.saved.map(\.id), [ids[0], second.id])
        XCTAssertEqual(orders.saved.map(\.requestHash), [first.requestHash, second.requestHash])
    }

    func testAReceiptAndTheUsdtTransferItIsForAreSavedTogether() async {
        let order = usdtOrder()
        await start(order, .proofReceived)
        await wallet.set(activity: [
            [payee(1, hash: order.requestHash, status: .proofReceived, attemptId: "a")],
            [payee(1, hash: order.requestHash, status: .receipted, attemptId: "a")],
        ])
        let host = host()
        let received = transfer(units: 5_000_000)
        await wallet.set(receiptMsgId: "receipt", duringConfirm: {
            host.usdtReceived(attemptId: "a", received)
            host.paymentVerified(attemptId: "a", payments: [received.transfer])
        })

        await host.afterReceive(wallet)

        XCTAssertEqual(orders.saved.first?.usdtReceived, received)
        XCTAssertFalse(orders.saves.contains { ($0.first?.receipt == nil) != ($0.first?.usdtReceived == nil) })
    }

    func testAReceiptReadAgainWithoutItsPaymentsKeepsTheOnesItHas() async {
        let order = usdtOrder()
        await start(order, .proofReceived)
        await wallet.set(activity: [
            [payee(1, hash: order.requestHash, status: .proofReceived, attemptId: "a")],
            [payee(1, hash: order.requestHash, status: .proofReceived, attemptId: "a")],
            [payee(1, hash: order.requestHash, status: .proofReceived, attemptId: "a")],
            [payee(1, hash: order.requestHash, status: .receipted, attemptId: "a")],
        ])
        let host = host()
        let received = transfer(units: 5_000_000)
        let confirms = Counter()
        // Two passes checked it at once, and the other one took what was found.
        await wallet.set(receiptMsgId: "receipt", duringConfirm: {
            guard confirms.next() == 1 else { return }
            host.usdtReceived(attemptId: "a", received)
            host.paymentVerified(attemptId: "a", payments: [received.transfer])
        })

        await host.afterReceive(wallet)
        await host.afterReceive(wallet)

        XCTAssertEqual(confirms.count, 2)
        XCTAssertEqual(orders.saved.first?.receipt?.payments, [received.transfer])
        XCTAssertEqual(orders.saved.first?.usdtReceived, received)
    }

    func testWhatWasFoundForAPaymentGoesWithTheStoreItWasCheckedFor() async {
        let order = usdtOrder()
        await start(order, .proofReceived)
        await wallet.set(activity: [
            [payee(1, hash: order.requestHash, status: .proofReceived, attemptId: "a")],
            [payee(1, hash: order.requestHash, status: .receipted, attemptId: "a")],
        ])
        await wallet.set(receiptMsgId: "receipt")
        let host = host()
        let received = transfer(units: 5_000_000)
        host.usdtReceived(attemptId: "a", received)
        host.paymentVerified(attemptId: "a", payments: [received.transfer])

        host.storeRemoved()
        await host.afterReceive(wallet)

        XCTAssertEqual(orders.saved.first?.receipt?.msgId, "receipt")
        XCTAssertNil(orders.saved.first?.receipt?.payments)
        XCTAssertNil(orders.saved.first?.usdtReceived)
    }

    func testAUsdtTransferTheOrdersCouldNotBeWrittenWithIsKeptWithItsReceipt() async {
        let order = usdtOrder()
        await start(order, .proofReceived)
        await wallet.set(activity: [
            [payee(1, hash: order.requestHash, status: .proofReceived, attemptId: "a")],
            [payee(1, hash: order.requestHash, status: .receipted, attemptId: "a")],
        ])
        let host = host()
        let received = transfer(units: 5_000_000)
        await wallet.set(receiptMsgId: "receipt", duringConfirm: {
            host.usdtReceived(attemptId: "a", received)
            host.paymentVerified(attemptId: "a", payments: [received.transfer])
        })

        orders.set(saveError: CocoaError(.fileWriteOutOfSpace))
        await host.afterReceive(wallet)
        XCTAssertNil(orders.saved.first?.usdtReceived)

        orders.set(saveError: nil)
        await host.afterReceive(wallet)
        XCTAssertEqual(orders.saved.first?.receipt?.payments, [received.transfer])
        XCTAssertEqual(orders.saved.first?.usdtReceived, received)
    }

    func testOneUsdtTransferCountsForOneOrderOnly() async {
        let (first, second) = (usdtOrder(hash: 5), usdtOrder(hash: 6))
        orders = PaykitMemorySentRequests([first, second])
        wallet = FakeWallet(plans: plans, orders: orders)
        await wallet.set(activity: [[
            payee(1, hash: first.requestHash, status: .proofReceived, attemptId: "a"),
            payee(2, hash: second.requestHash, status: .proofReceived, attemptId: "b"),
        ]])
        let host = host()
        let received = transfer(units: 5_000_000)
        await wallet.set(receiptMsgId: nil, duringConfirm: {
            host.usdtReceived(attemptId: "a", received)
            host.usdtReceived(attemptId: "b", received)
        })

        await host.afterReceive(wallet)

        XCTAssertEqual(orders.saved.map { $0.usdtReceived?.transfer }, ["0xab:7", nil])
    }

    /// The feed carries what every app of the identity sold, and a shop credits its own payments.
    func testAShopsPaymentIsNeitherConfirmedNorTakenForThisWalletsOwn() async throws {
        let payer = try key(2)
        orders = PaykitMemorySentRequests([PaykitSentRequest(
            id: UUID(), payer: payer.publicKey, sats: 1500, note: "", createdAt: Date(), expiresAt: nil, invoice: nil, address: nil
        )])
        wallet = FakeWallet(plans: plans, orders: orders)
        await wallet.set(activity: [[PayeeRequest(
            record: Data([1]), payer: payer.bytes, requestHash: Data(repeating: 5, count: 32), amount: PaykitBitcoin.amount(sats: 1500),
            label: "shop", attemptId: nil, status: .proofReceived, divergent: false, recurring: false, periods: []
        )]])

        await host().afterReceive(wallet)

        let confirmed = await wallet.confirmedRecords
        XCTAssertTrue(confirmed.isEmpty)
        XCTAssertNil(orders.saved.first?.requestHash)
        XCTAssertEqual(orders.saved.first?.status, .failed)
    }

    private func serviceRequest(payer: Data, address: String, reference: String = "locks-639767d3e38fe93aa1a384814d92aa2d") -> PayeeRequest {
        PayeeRequest(
            record: Data(address.utf8), payer: payer, requestHash: Data(address.utf8), paymentReference: reference,
            destination: .endpoints(endpoints: [ListEndpoint(identifier: "btc-regtest-p2wpkh", payload: address)]),
            amount: PaykitBitcoin.amount(sats: 1500), label: "service", attemptId: nil, status: .requested, divergent: false, recurring: false,
            periods: []
        )
    }

    func testAPaymentToAShopsOrLocksRequestNamesItsPayer() async throws {
        let (own, buyer, reader) = try (key(1), key(2), key(3))
        var sent = PaykitSentRequest(
            id: UUID(), payer: own.publicKey, sats: 1500, note: "", createdAt: Date(), expiresAt: nil, invoice: nil, address: "bcrt1qown"
        )
        sent.requestHash = Data([1])
        sent.status = .requested
        orders = PaykitMemorySentRequests([sent])
        wallet = FakeWallet(plans: plans, orders: orders)
        let requests = [
            serviceRequest(payer: buyer.bytes, address: "bcrt1qshop", reference: "order-1"),
            serviceRequest(payer: reader.bytes, address: "bcrt1qlocks"),
        ]
        let tries = Counter()
        let host = host(namePayers: { tries.next() > 1 })
        let payer = { PaykitSentRequest.payer(forAddresses: [$0], in: host.requestsWithPayers()) }

        for (end, count) in [(PaykitFeedReadEnd.more, 0), (.complete, 1), (.complete, 2), (.complete, 2), (.more, 2)] {
            // Only a read to the end of the feed counts, so the shorter list changes nothing.
            await wallet.set(activity: [end == .complete ? requests : Array(requests.prefix(1))])
            host.noteRead(wallet, end: end)
            await host.afterReceive(wallet)
            // The payments already in the activity list are looked up, and again after a try that failed.
            try await waitUntil { tries.count == count }
            await host.ordersSettled()
            XCTAssertEqual(tries.count, count, "\(end)")
        }

        XCTAssertEqual(payer("bcrt1qown"), own.publicKey)
        XCTAssertEqual(payer("bcrt1qshop"), buyer.publicKey)
        XCTAssertEqual(payer("bcrt1qlocks"), reader.publicKey)
        XCTAssertEqual(orders.saved.count, 1, "A service's request is none of this wallet's own")

        host.storeRemoved()
        XCTAssertNil(payer("bcrt1qlocks"))
        XCTAssertEqual(payer("bcrt1qown"), own.publicKey)
    }

    func testAClosingWalletWaitsForThePaymentsBeingNamedAndAClosedOneNamesNone() async throws {
        let buyer = try key(2)
        await wallet.set(activity: [[serviceRequest(payer: buyer.bytes, address: "bcrt1qshop", reference: "order-1")]])
        let started = expectation(description: "The payments are being named")
        let named = OSAllocatedUnfairLock(initialState: 0)
        let closing = host(namePayers: {
            started.fulfill()
            try? await Task.sleep(for: .milliseconds(200))
            named.withLock { $0 += 1 }
            return true
        })
        closing.noteRead(wallet, end: .complete)
        await closing.afterReceive(wallet)
        await fulfillment(of: [started], timeout: 1)

        await closing.walletClosed()
        XCTAssertEqual(named.withLock { $0 }, 1, "Nothing writes payments once the wallet closed")

        let closed = host(walletAvailable: false, namePayers: {
            named.withLock { $0 += 1 }
            return true
        })
        closed.noteRead(wallet, end: .complete)
        await closed.afterReceive(wallet)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(named.withLock { $0 }, 1)
    }

    func testAClosedWalletsLocksReadersWaitForThePeopleOf32Again() async throws {
        let seller = try key(1)
        let locksReaders = try locksReaders(
            saving: OSAllocatedUnfairLock(initialState: []), backup: OSAllocatedUnfairLock(initialState: nil),
            open: OSAllocatedUnfairLock(initialState: nil)
        )
        XCTAssertTrue(locksReaders.allowSaving(for: seller.publicKey))

        await host(locksReaders: locksReaders).walletClosed()

        XCTAssertTrue(locksReaders.allowSaving(for: seller.publicKey))
    }

    func testAPayingLocksReaderIsSavedAfterAWholeFeedReadAndOnlyInTheOpenWallet() async throws {
        let (seller, reader) = try (key(1), key(3))
        await wallet.set(identity: seller.bytes)
        await wallet.set(activity: [[serviceRequest(payer: reader.bytes, address: "bcrt1qlocks")]])
        let backup = OSAllocatedUnfairLock<Data?>(initialState: nil)
        let open = OSAllocatedUnfairLock<PaykitWalletRequests?>(initialState: nil)
        let saved = OSAllocatedUnfairLock(initialState: [String]())
        let locksReaders = try locksReaders(saving: saved, backup: backup, open: open)
        _ = locksReaders.allowSaving(for: seller.publicKey)
        // Waits for the check that the receive may have started.
        func receive(_ host: PaykitWalletRequests, end: PaykitFeedReadEnd) async {
            open.withLock { $0 = host }
            host.noteRead(wallet, end: end)
            await host.afterReceive(wallet)
            await locksReaders.check([], wallet: wallet)?.value
        }

        await receive(host(locksReaders: locksReaders), end: .more)
        await receive(host(locksReaders: locksReaders), end: .incomplete)
        let reads = await wallet.identityReads
        XCTAssertEqual(reads, 0)

        await receive(host(walletAvailable: false, locksReaders: locksReaders), end: .complete)
        let readsWhenClosed = await wallet.identityReads
        XCTAssertEqual(readsWhenClosed, 1)
        XCTAssertEqual(saved.withLock { $0 }, [])
        XCTAssertNil(backup.withLock { $0 })

        await receive(host(locksReaders: locksReaders), end: .complete)
        XCTAssertEqual(saved.withLock { $0 }, [reader.publicKey])
    }

    func testAReaderReadBeforeThePeopleOf32WereInIsSavedOnceTheyAreInAndAWholeFeedIsRead() async throws {
        let (seller, reader) = try (key(1), key(3))
        await wallet.set(identity: seller.bytes)
        await wallet.set(activity: [[serviceRequest(payer: reader.bytes, address: "bcrt1qlocks")]])
        for ends in [[PaykitFeedReadEnd.complete], [.complete, .incomplete], [.incomplete]] {
            let open = OSAllocatedUnfairLock<PaykitWalletRequests?>(initialState: nil)
            let saved = OSAllocatedUnfairLock(initialState: [String]())
            let locksReaders = try locksReaders(saving: saved, backup: OSAllocatedUnfairLock(initialState: nil), open: open)
            let host = host(locksReaders: locksReaders)
            open.withLock { $0 = host }
            for end in ends {
                host.noteRead(wallet, end: end)
                await host.afterReceive(wallet)
            }
            await locksReaders.check([], wallet: wallet)?.value
            XCTAssertEqual(saved.withLock { $0 }, [])

            await host.legacyContactsTakenOver(for: seller.publicKey)
            await locksReaders.check([], wallet: wallet)?.value

            XCTAssertEqual(saved.withLock { $0 }, ends.contains(.complete) ? [reader.publicKey] : [], "\(ends)")
        }
    }

    /// Everyone's payment arrived in time. `open` holds the host whose wallet the readers are saved in.
    private func locksReaders(
        saving saved: OSAllocatedUnfairLock<[String]>, backup: OSAllocatedUnfairLock<Data?>, open: OSAllocatedUnfairLock<PaykitWalletRequests?>
    ) throws -> PaykitLocksReaders {
        try PaykitLocksReaders(
            contacts: SavingContacts { publicKey in saved.withLock { $0.append(publicKey) } },
            received: PaykitReceivedPayments { _ in PaykitReceivedPayment(rail: .onchain, paidAtMs: 1) },
            backup: PaykitWalletBackupStore(load: { backup.withLock { $0 } }, save: { data in backup.withLock { $0 = data } }),
            deleted: DeletedContacts(defaults: makeIsolatedDefaults()), readDeletions: {},
            profile: { PubkyProfile(publicKey: $0, name: "Reader", bio: "", imageUrl: nil, links: [], status: nil) },
            isRestorePending: { false }, whileOpen: { try await open.withLock { $0 }!.whileOpen($0, $1) }
        )
    }

    private struct SavingContacts: PaykitContactsHost {
        let save: @Sendable (String) -> Void

        func contacts() async throws -> [PaykitContactEntry] {
            []
        }

        func saveContact(publicKey: String, isStillCurrent _: @escaping @Sendable () async -> Bool) async throws {
            save(publicKey)
        }

        func saveContactUnlessBlocked(
            publicKey: String, isDeleted _: @escaping @Sendable () -> Bool, isStillCurrent _: @escaping @Sendable () async -> Bool
        ) async throws -> Bool {
            save(publicKey)
            return true
        }

        func removeContact(
            publicKey _: String, isStillCurrent _: @escaping @Sendable () async -> Bool, willRemove _: @escaping @Sendable () async throws -> Void
        ) async throws {}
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

    /// As after a restore from an older backup: the payer can have paid it since, which only its record tells.
    func testASentRequestDoesntReadExpiredWhileItsRecordMayStillLoad() async throws {
        let wallet = try XCTUnwrap(wallet)
        let past = Date(timeIntervalSince1970: 1000)
        let host = host()
        for (loading, isRecorded, status) in [(1, false, .requested), (1, true, .expired), (0, false, .expired)]
            as [(UInt64, Bool, PaykitSentRequest.Status)]
        {
            let order = sentOrder(expiresAt: past)
            try orders.save([order])
            await wallet.set(activity: [isRecorded ? [payee(1, hash: order.requestHash, status: .requested)] : []])
            await wallet.set(notLoaded: 0, activity: loading)
            PaykitWalletReads.shared.expire()

            let sent = try await host.sentRequests()

            XCTAssertEqual(sent.map { $0.shownStatus() }, [status], "Still to load: \(loading), recorded: \(isRecorded)")
        }
    }

    func testASentRequestDoesntReadExpiredWhileItsRecordSaysOrMaySayThatItWasPaid() async throws {
        let wallet = try XCTUnwrap(wallet)
        let host = host()
        for (leftOut, recorded, status) in [
            (1, nil, .requested), (1, .requested, .expired), (0, .receipted, .requested), (0, .requested, .expired), (0, nil, .expired),
        ] as [(UInt64, PayeeStatus?, PaykitSentRequest.Status)] {
            let order = sentOrder(expiresAt: Date(timeIntervalSince1970: 1000))
            try orders.save([order])
            await wallet.set(activity: [recorded.map { [payee(1, hash: order.requestHash, status: $0)] } ?? []])
            await wallet.set(leftOut: leftOut)
            PaykitWalletReads.shared.expire()

            let sent = try await host.sentRequests()

            XCTAssertEqual(sent.map { $0.shownStatus() }, [status], "Left out: \(leftOut), recorded: \(String(describing: recorded))")
        }
    }

    func testASentRequestThatExpiredByItsRecordStaysSoUntilThatSaysItWasPaid() async throws {
        let wallet = try XCTUnwrap(wallet)
        let host = host()
        let order = sentOrder(expiresAt: Date(timeIntervalSince1970: 1000))
        try orders.save([order])
        for (leftOut, recorded, status) in [
            (1, .requested, .expired), (1, nil, .expired), (0, .receipted, .requested), (1, nil, .requested),
        ] as [(UInt64, PayeeStatus?, PaykitSentRequest.Status)] {
            await wallet.set(activity: [recorded.map { [payee(1, hash: order.requestHash, status: $0)] } ?? []])
            await wallet.set(leftOut: leftOut)
            PaykitWalletReads.shared.expire()

            let sent = try await host.sentRequests()

            XCTAssertEqual(sent.map { $0.shownStatus() }, [status], "Left out: \(leftOut), recorded: \(String(describing: recorded))")
        }
    }

    func testASentRequestThatExpiredStaysSoOnceItsContactIsUnblocked() async throws {
        let wallet = try XCTUnwrap(wallet)
        let host = host()
        let sent = try [key(1), key(2)].map { contact in
            var order = PaykitSentRequest(
                id: UUID(), payer: contact.publicKey, sats: 1500, note: "", createdAt: paidAt, expiresAt: Date(timeIntervalSince1970: 1000),
                invoice: nil, address: "bcrt1qrequest", status: .requested
            )
            order.requestHash = contact.bytes
            return order
        }
        try orders.save(sent)
        func shown(blocked: Set<Data>, leftOut: UInt64) async throws -> [PaykitSentRequest.Status] {
            await wallet.set(blocked: blocked)
            await wallet.set(leftOut: leftOut)
            PaykitWalletReads.shared.expire()
            return try await host.sentRequests().map { $0.shownStatus() }
        }
        let first = try await shown(blocked: [], leftOut: 0)
        XCTAssertEqual(first, [.expired, .expired])
        let blocked = try await shown(blocked: [key(1).bytes], leftOut: 0)
        XCTAssertEqual(blocked, [.expired])

        let unblocked = try await shown(blocked: [], leftOut: 1)
        XCTAssertEqual(unblocked, [.expired, .expired])

        await wallet.set(activity: [[payee(1, hash: sent[0].requestHash, status: .receipted)]])
        let paidWhileBlocked = try await shown(blocked: [key(1).bytes], leftOut: 0)
        XCTAssertEqual(paidWhileBlocked, [.expired], "The other one was not paid")
        await wallet.set(activity: [[]])
        let unblockedOncePaid = try await shown(blocked: [], leftOut: 1)
        XCTAssertEqual(unblockedOncePaid.filter { $0 == .requested }.count, 1, "Its record said that it was paid")
        XCTAssertEqual(unblockedOncePaid.filter { $0 == .expired }.count, 1)
    }

    func testASoleSentRequestPaidWhileItsContactWasBlockedShowsSo() async throws {
        let wallet = try XCTUnwrap(wallet)
        let host = host()
        var order = try PaykitSentRequest(
            id: UUID(), payer: key(1).publicKey, sats: 1500, note: "", createdAt: paidAt, expiresAt: Date(timeIntervalSince1970: 1000),
            invoice: nil, address: "bcrt1qrequest", status: .requested
        )
        order.requestHash = try key(1).bytes
        try orders.save([order])
        func shown(blocked: Set<Data>, leftOut: UInt64, recorded: Bool = false) async throws -> [PaykitSentRequest.Status] {
            await wallet.set(blocked: blocked)
            await wallet.set(leftOut: leftOut)
            await wallet.set(activity: [recorded ? [payee(1, hash: order.requestHash, status: .receipted)] : []])
            PaykitWalletReads.shared.expire()
            return try await host.sentRequests().map { $0.shownStatus() }
        }
        let first = try await shown(blocked: [], leftOut: 0)
        XCTAssertEqual(first, [.expired])

        let paidWhileBlocked = try await shown(blocked: [key(1).bytes], leftOut: 0, recorded: true)
        XCTAssertEqual(paidWhileBlocked, [])
        let unblocked = try await shown(blocked: [], leftOut: 1)
        XCTAssertEqual(unblocked, [.requested], "Its record said that it was paid")
    }

    /// As for a proposal: the clock was ahead at a read and was put right since.
    func testASentRequestReadWithTheClockAheadDoesntStayExpired() async throws {
        let wallet = try XCTUnwrap(wallet)
        try orders.save([sentOrder(expiresAt: Date(paykitMs: startMs + 60000))])
        for wasAhead in [true, false] {
            let clock = OSAllocatedUnfairLock(initialState: Date(paykitMs: startMs))
            let host = host(now: { clock.withLock { $0 } })
            func shown(at time: UInt64, leftOut: UInt64) async throws -> [PaykitSentRequest.Status] {
                clock.withLock { $0 = Date(paykitMs: time) }
                await wallet.set(leftOut: leftOut)
                PaykitWalletReads.shared.expire()
                return try await host.sentRequests().map { $0.shownStatus(at: Date(paykitMs: time)) }
            }
            let first = try await shown(at: wasAhead ? startMs + dayMs : startMs + 120_000, leftOut: 0)
            XCTAssertEqual(first, [.expired])

            // Before the deadline once the clock was put right, when nothing is overdue.
            let second = try await shown(at: wasAhead ? startMs : startMs + 150_000, leftOut: 1)
            XCTAssertEqual(second, [wasAhead ? .requested : .expired])
            let third = try await shown(at: startMs + 180_000, leftOut: 1)
            XCTAssertEqual(third, [wasAhead ? .requested : .expired], "Ahead: \(wasAhead)")
        }
    }

    func testASentRequestDoesntExpireByAClockPutRightWhileItIsRead() async throws {
        let wallet = try XCTUnwrap(wallet)
        let deadline = startMs + 60000
        try orders.save([sentOrder(expiresAt: Date(paykitMs: deadline))])
        let clock = OSAllocatedUnfairLock(initialState: Date(paykitMs: startMs + dayMs))
        let host = host(now: { clock.withLock { $0 } })
        await wallet.set(beforeActivity: { [startMs] in clock.withLock { $0 = Date(paykitMs: startMs) } })
        let read = try await host.sentRequests()
        XCTAssertEqual(read.map { $0.shownStatus(at: Date(paykitMs: deadline)) }, [.requested])

        await wallet.set(beforeActivity: {})
        for (time, leftOut, expected) in [(deadline, 1, .requested), (deadline + 1000, 0, .expired)] as [(UInt64, UInt64, PaykitSentRequest.Status)] {
            clock.withLock { $0 = Date(paykitMs: time) }
            await wallet.set(leftOut: leftOut)
            PaykitWalletReads.shared.expire()
            let later = try await host.sentRequests()
            XCTAssertEqual(later.map { $0.shownStatus(at: Date(paykitMs: time)) }, [expected])
        }
    }

    /// Only the hidden one is looked at then, so the list doesn't wait for its record.
    func testAHiddenExpiredRequestDoesntFailTheListWhenItsRecordCantBeRead() async throws {
        let wallet = try XCTUnwrap(wallet)
        let host = host()
        let sent = try [key(1), key(2)].map { contact in
            var order = PaykitSentRequest(
                id: UUID(), payer: contact.publicKey, sats: 1500, note: "", createdAt: paidAt, expiresAt: Date(timeIntervalSince1970: 1000),
                invoice: nil, address: "bcrt1qrequest", status: .requested
            )
            order.requestHash = contact.bytes
            return order
        }
        try orders.save([sent[0]])
        PaykitWalletReads.shared.expire()
        let first = try await host.sentRequests().map { $0.shownStatus() }
        XCTAssertEqual(first, [.expired])

        try await wallet.set(blocked: [key(1).bytes])
        await wallet.set(beforeActivity: { throw WalletError.RetryLater(failure: PaykitFakeFailure(code: "transport")) })
        PaykitWalletReads.shared.expire()
        let blocked = try await host.sentRequests()
        XCTAssertEqual(blocked.map(\.id), [])

        // One that is shown says nothing right without its record.
        try orders.save(sent)
        PaykitWalletReads.shared.expire()
        do {
            _ = try await host.sentRequests()
            XCTFail("It didn't fail")
        } catch {
            XCTAssertTrue(error is WalletError, "\(error)")
        }
    }

    func testASentRequestIsNeitherExpiredNorFailedUntilTheWalletHasReadAll() async throws {
        let wallet = try XCTUnwrap(wallet)
        let past = Date(timeIntervalSince1970: 1000)
        let requested = sentOrder(expiresAt: past)
        var sending = sentOrder(status: .sending, expiresAt: past, address: "bcrt1qsending")
        sending.requestHash = Data(repeating: 6, count: 32)
        sending.msgId = "msg"
        try orders.save([requested, sending])
        // The record is as it was in the backup.
        await wallet.set(activity: [[payee(1, hash: requested.requestHash, status: .requested)]])
        await wallet.set(readEnds: [.complete])
        let host = host()

        for (isComplete, statuses) in [(false, [.requested, .sending]), (true, [.expired, .failed])] as [(Bool, [PaykitSentRequest.Status])] {
            await wallet.set(isComplete: isComplete)
            _ = await host.reading(wallet) { report() }
            await host.afterReceive(wallet)

            let sent = try await host.sentRequests()

            XCTAssertEqual([requested, sending].map { order in sent.first { $0.id == order.id }?.shownStatus() }, statuses)
        }
    }

    func testARequestWithoutARecordIsntDecidedWhileItMayStillLoad() async throws {
        let wallet = try XCTUnwrap(wallet)
        let past = Date(timeIntervalSince1970: 1000)
        var unanswered = sentOrder(status: .sending, expiresAt: past, address: "bcrt1qunanswered")
        unanswered.requestHash = nil
        var undelivered = sentOrder(status: .sending, expiresAt: past)
        undelivered.msgId = "msg"
        var endless = sentOrder(status: .sending)
        endless.msgId = "msg"
        let host = host()

        for loading in [1, 0] as [UInt64] {
            for order in [unanswered, undelivered, endless] {
                try orders.save([order])
                await wallet.set(activity: [[]])
                await wallet.set(notLoaded: 0, activity: loading)
                await wallet.set(readEnds: [.complete])
                _ = await host.reading(wallet) { report() }

                await host.afterReceive(wallet)

                XCTAssertEqual(orders.saved.map(\.status), [loading > 0 ? .sending : .failed], "\(order.msgId ?? "no answer")")
            }
        }
    }

    /// Its record can't have moved: that takes until after the expiry, and one of a subscription never does.
    func testARequestWhoseRecordCantHaveMovedIsDecidedWhileOthersLoad() async throws {
        let wallet = try XCTUnwrap(wallet)
        var current = sentOrder(status: .sending, expiresAt: paidAt.addingTimeInterval(24 * 60 * 60))
        current.msgId = "msg"
        var subscription = sentOrder(status: .sending, expiresAt: Date(timeIntervalSince1970: 1000))
        subscription.msgId = "msg"
        subscription.frequency = .monthly
        let host = host(now: { [paidAt] in paidAt })
        for order in [current, subscription] {
            try orders.save([order])
            await wallet.set(activity: [[]])
            await wallet.set(notLoaded: 0, activity: 1)
            await wallet.set(readEnds: [.complete])
            _ = await host.reading(wallet) { report() }

            await host.afterReceive(wallet)

            XCTAssertEqual(orders.saved.map(\.status), [.failed], order.frequency == nil ? "one-time" : "subscription")
        }
    }

    /// As with a file that can't be read, of which Paykit never stops telling.
    func testTheListsWaitForNoPaymentThatAnUpdateCouldntLoad() async throws {
        let wallet = try XCTUnwrap(wallet)
        let host = host()
        let told = OSAllocatedUnfairLock(initialState: 0)
        let changes = NotificationCenter.default.addObserver(forName: PaykitWalletRequests.changedNotification, object: nil, queue: nil) { _ in
            told.withLock { $0 += 1 }
        }
        defer { NotificationCenter.default.removeObserver(changes) }
        await wallet.set(notLoaded: 1, activity: 2)
        PaykitWalletReads.shared.expire()

        await host.noteNoneLoaded(wallet)
        await host.noteNoneLoaded(wallet)

        var isLoading = try await host.isHistoryLoading()
        XCTAssertFalse(isLoading)
        XCTAssertEqual(told.withLock { $0 }, 1, "The lists learn it once")

        await wallet.set(notLoaded: 1, activity: 1)
        let left = await host.showLoaded(wallet)
        XCTAssertEqual(left, 2)
        isLoading = try await host.isHistoryLoading()
        XCTAssertTrue(isLoading, "One was loaded, so more can come")
    }

    func testAPaymentJustLoadedShowsOnItsRequest() async throws {
        let wallet = try XCTUnwrap(wallet)
        let host = host()
        let order = sentOrder()
        try orders.save([order])
        for (requests, activity) in [(1, 0), (0, 1)] as [(UInt64, UInt64)] {
            await wallet.set(notLoaded: requests, activity: activity)
            PaykitWalletReads.shared.expire()
            let isLoading = try await host.isHistoryLoading(of: wallet)
            XCTAssertTrue(isLoading, "Received: \(requests), sent: \(activity)")
        }

        await wallet.set(notLoaded: 0, activity: 0)
        await wallet.set(activity: [[payee(1, hash: order.requestHash, status: .receipted)]])
        let told = expectation(forNotification: PaykitWalletRequests.changedNotification, object: nil)
        told.assertForOverFulfill = false
        let left = await host.showLoaded(wallet)

        await fulfillment(of: [told], timeout: 2)
        XCTAssertEqual(orders.saved.map(\.status), [.paid])
        XCTAssertEqual(left, 0)
        let isLoading = try await host.isHistoryLoading(of: wallet)
        XCTAssertFalse(isLoading, "The lists were read anew")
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

    func testTheExpiryAUserPicksEndsTheRequestOnBothSides() async throws {
        let payer = try key(2)
        await wallet.set(sendResult: .success(SentRequest(msgId: "m1", delivery: .accepted(acceptedAtMs: 1), request: nil)))
        let expiry = Date(timeIntervalSince1970: 4_000_000_000)

        let order = try await host().sendRequest(
            to: payer.publicKey, sats: 1500, note: "", expiresAt: expiry,
            endpoints: [ListEndpoint(identifier: PaykitBitcoin.lightningBolt11, payload: "lnbcrt1")]
        )

        let drafts = await wallet.drafts
        let draft = try XCTUnwrap(drafts.first?.draft)
        XCTAssertEqual(draft.proposalExpiresAtMs, 4_000_000_000_000, "Paykit starts no payment and takes no acceptance after it")
        XCTAssertNil(draft.paymentDeadlineMs)
        let received = PaykitIncomingRequest(
            OneTimeRequest(
                id: RequestId(payee: Data(repeating: 7, count: 32), requestHash: Data(repeating: 1, count: 32)), record: Data([1]),
                amount: draft.amount, paymentReference: draft.paymentReference, label: nil, proposalExpiresAtMs: draft.proposalExpiresAtMs,
                status: .open, held: nil, manualOnly: true, divergent: false, receipt: nil
            ),
            payee: "pubkypayee"
        )
        let before = expiry.addingTimeInterval(-1)
        XCTAssertTrue(received.shown(beingPaid: [], at: before).isPayable)
        XCTAssertEqual(order.shownStatus(at: before), .requested)
        let after = received.shown(beingPaid: [], at: expiry)
        XCTAssertEqual(after.status, .expired)
        XCTAssertFalse(after.isPayable)
        XCTAssertFalse(after.isDeclinable)
        XCTAssertEqual(order.shownStatus(at: expiry), .expired)
    }

    func testASentRequestKeepsWhyThePayerStoppedIt() async throws {
        let hash = Data(repeating: 5, count: 32)
        var order = PaykitSentRequest(
            id: UUID(), payer: "a", sats: 1500, note: "", createdAt: Date(), expiresAt: nil, invoice: nil, address: nil
        )
        (order.requestHash, order.status) = (hash, .requested)
        orders = PaykitMemorySentRequests([order])
        wallet = FakeWallet(plans: plans, orders: orders)
        await wallet.set(activity: [[PayeeRequest(
            record: Data([8]), payer: Data(repeating: 4, count: 32), requestHash: hash, amount: nil, label: nil, attemptId: nil,
            status: .rejected, stopReason: "Already\npaid you", divergent: false, recurring: false, periods: []
        )]])

        await host().afterReceive(wallet)

        XCTAssertEqual(orders.saved.map(\.status), [.declined])
        XCTAssertEqual(orders.saved.map(\.stopReason), ["Already paid you"])
        XCTAssertEqual(try PaymentRequestEntry.sent(XCTUnwrap(orders.saved.first)).stopReason, "Already paid you")
    }

    func testPayeeStatusMapsOntoTheOrder() {
        let cases: [(PayeeStatus, StoppedBy?, PaykitSentRequest.Status, PaykitSentRequest.Status)] = [
            (.requested, nil, .requested, .requested),
            (.requested, nil, .cancelled, .cancelled),
            (.requested, nil, .failed, .failed),
            (.accepted, nil, .requested, .accepted),
            (.rejected, .payer, .requested, .declined),
            (.cancelled, .payer, .accepted, .declined),
            (.cancelled, .payee, .accepted, .cancelled),
            (.cancelled, .payee, .cancelled, .cancelled),
            (.proofReceived, nil, .requested, .proofReceived),
            (.receipted, nil, .proofReceived, .paid),
            (.other, nil, .accepted, .accepted),
        ]
        for (status, stoppedBy, current, expected) in cases {
            let record = payee(1, hash: nil, status: status, stoppedBy: stoppedBy)
            XCTAssertEqual(PaykitWalletRequests.status(record, current: current), expected)
        }
        for side in [StoppedBy.payer, .payee] {
            let record = payee(1, hash: nil, status: .cancelled, stoppedBy: side, recurring: true)
            XCTAssertEqual(PaykitWalletRequests.status(record, current: .accepted), .cancelled, "Either side ends a subscription")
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

    func testWhatAnOutcomeChangedShowsAlsoWhenALaterOneFails() async {
        let outcomes = ["a1", "a2"].map { PaymentOutcome.paid(attemptId: $0, proofMessageId: nil) }
        await wallet.set(payments: [paymentEntry("a1"), paymentEntry("a2")], outcomes: outcomes)
        await wallet.set(refusedAttempt: "a2")
        let told = expectation(forNotification: PaykitWalletRequests.changedNotification, object: nil)
        told.assertForOverFulfill = false

        await host().afterReceive(wallet)

        await fulfillment(of: [told], timeout: 1)
        let acknowledged = await wallet.acknowledged
        XCTAssertEqual(acknowledged, [outcomes[0]])
    }

    func testAReadOfTheFeedResumesNoPayment() async {
        await wallet.set(payments: [paymentEntry("a1", stage: .paying)], outcomes: [])
        let host = host()
        for _ in 1 ... 10 {
            await host.afterReceive(wallet)
        }

        let resumes = await wallet.resumes
        XCTAssertEqual(resumes, 0)
    }

    /// Such as one that ended while the app was closed.
    func testAResumeActsOnWhatPaykitLearnedAndTellsTheScreens() async throws {
        let outcome = PaymentOutcome.paid(attemptId: "a1", proofMessageId: nil)
        await wallet.set(payments: [paymentEntry("a1", stage: .paying)], outcomes: [])
        let host = host()
        _ = try await host.incomingRequests()
        await wallet.set(onResume: ([paymentEntry("a1")], [outcome]))
        let told = expectation(forNotification: PaykitWalletRequests.changedNotification, object: nil)

        let resumed = try await host.resumePayments(wallet)

        await fulfillment(of: [told], timeout: 5)
        XCTAssertEqual(resumed.entries?.map(\.stage), [.finished])
        XCTAssertEqual(resumed.uncertain, [])
        let applied = await effects.applied
        XCTAssertEqual(applied.map(\.outcome), [outcome])
        let acknowledged = await wallet.acknowledged
        XCTAssertEqual(acknowledged, [outcome])
    }

    func testARecentUsdtPaymentIsAwaitedUntilPaykitKnowsHowItEnded() async throws {
        await wallet.set(payments: [paymentEntry("a1", stage: .paying)], outcomes: [])
        try journalStore.save([usdtAttempt("a1", at: 0)])
        let host = host(now: { Date(timeIntervalSince1970: 10) })
        let hasEnded = OSAllocatedUnfairLock(initialState: false)
        let waiting = Task { [wallet] in
            let answer = try await host.recentUsdtEnded(in: XCTUnwrap(wallet), pause: .milliseconds(10)) { true }
            hasEnded.withLock { $0 = true }
            return answer
        }
        try await Task.sleep(for: .milliseconds(100))
        try journalStore.save([usdtAttempt("a1", at: 0, .paid)])
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(hasEnded.withLock { $0 }, "Paykit has no proof to send before it knows")

        await wallet.set(onResume: ([paymentEntry("a1")], [.paid(attemptId: "a1", proofMessageId: nil)]))
        _ = try await host.resumePayments(wallet)

        let answer = try await waiting.value
        XCTAssertTrue(answer)
        let resumes = await wallet.resumes
        XCTAssertEqual(resumes, 1, "The wait asks Paykit for nothing itself")
    }

    func testARecentUsdtPaymentIsAwaitedWhilePaykitLacksHowItEnded() async throws {
        await wallet.set(payments: [], outcomes: [])
        try journalStore.save([usdtAttempt("a1", at: 0)])
        let host = host(now: { Date(timeIntervalSince1970: 10) })
        let hasEnded = OSAllocatedUnfairLock(initialState: false)
        let waiting = Task { [wallet] in
            let answer = try await host.recentUsdtEnded(in: XCTUnwrap(wallet), pause: .milliseconds(10)) { true }
            hasEnded.withLock { $0 = true }
            return answer
        }
        try await Task.sleep(for: .milliseconds(50))
        try journalStore.save([usdtAttempt("a1", at: 0, .paid)])
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(hasEnded.withLock { $0 }, "The call that pays still runs, so the payments last read lack it")

        await wallet.set(payments: [paymentEntry("a1", paidByMethod: false)], outcomes: [])
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(hasEnded.withLock { $0 }, "For Paykit it failed")

        await wallet.set(payments: [paymentEntry("a1")], outcomes: [])
        let answer = try await waiting.value
        XCTAssertTrue(answer)
    }

    func testNoPaymentIsAwaitedWithoutARecentUsdtOneOrOnceTheWalletEnds() async throws {
        await wallet.set(payments: [paymentEntry("a1", stage: .paying)], outcomes: [])
        let seconds = OSAllocatedUnfairLock(initialState: TimeInterval(60))
        let host = host(now: { Date(timeIntervalSince1970: seconds.withLock { $0 }) })
        let isOpen = OSAllocatedUnfairLock(initialState: true)
        func ended() async throws -> Bool {
            try await host.recentUsdtEnded(in: wallet, pause: .milliseconds(10)) { isOpen.withLock { $0 } }
        }
        var answer = try await ended()
        XCTAssertFalse(answer, "None was made")
        try journalStore.save([usdtAttempt("a1", at: 0)])
        answer = try await ended()
        XCTAssertFalse(answer, "It is a minute old")

        seconds.withLock { $0 = 10 }
        for end in ["the wallet closed", "the payment isn't recent anymore"] {
            let waiting = Task { try await ended() }
            try await Task.sleep(for: .milliseconds(50))
            if end == "the wallet closed" {
                isOpen.withLock { $0 = false }
            } else {
                seconds.withLock { $0 = 60 }
            }
            answer = try await waiting.value
            XCTAssertFalse(answer, end)
            isOpen.withLock { $0 = true }
        }
    }

    private func usdtAttempt(_ id: String, at createdAtMs: UInt64, _ state: PaykitMethodAttempt.State = .submitting) -> PaykitMethodAttempt {
        PaykitMethodAttempt(
            attemptId: id, endpoint: PaykitUsdt.identifier, payload: "address", amountValue: "1", rail: .usdt, createdAtMs: createdAtMs, state: state
        )
    }

    func testAResumeThatHadNothingToLearnKeepsOnlyThePaymentsRead() async throws {
        await wallet.set(payments: [paymentEntry("a1")], outcomes: [])
        let host = host()
        _ = try await host.incomingRequests()
        _ = try await host.payments(of: wallet)
        let told = expectation(forNotification: PaykitWalletRequests.changedNotification, object: nil)
        told.isInverted = true

        _ = try await host.resumePayments(wallet)
        _ = try await host.incomingRequests()

        await fulfillment(of: [told], timeout: 0.2)
        let reads = try await reads()
        XCTAssertEqual(reads, ["requests": 2, "recurring": 2, "payments": 1, "blocked": 2])
        let resumes = await wallet.resumes
        XCTAssertEqual(resumes, 1)
    }

    func testAResumeDuringWhichSomethingChangedReadsThePaymentsAnew() async throws {
        await wallet.set(payments: [paymentEntry("a1")], outcomes: [])
        await wallet.set(changedDuringResume: [paymentEntry("a1"), paymentEntry("a2", stage: .paying)])

        let resumed = try await host().resumePayments(wallet)

        XCTAssertEqual(resumed.entries?.map(\.stage), [.finished, .paying])
    }

    /// It is no error, and Paykit is asked again after the next read. Its request says meanwhile that it may be paid.
    func testAPaymentPaykitCantTellOfByItselfGetsNoMessage() async throws {
        let outcomes: [PaymentOutcome] = [.uncertain(attemptId: "a1"), .failed(attemptId: "a2", reason: "expired")]
        let entries = [paymentEntry("a1", stage: .paying), paymentEntry("a2", stage: .paying)]
        for isResumed in [true, false] {
            (ledger, effects) = (PaykitMemoryLedger(), FakeEffects())
            await wallet.set(payments: entries, outcomes: isResumed ? [] : outcomes)
            let host = host()
            if isResumed {
                await wallet.set(onResume: (entries, outcomes))
                let resumed = try await host.resumePayments(wallet)
                XCTAssertEqual(resumed.uncertain, ["a1"])
            } else {
                await host.afterReceive(wallet)
            }

            let applied = await effects.applied
            XCTAssertEqual(Dictionary(uniqueKeysWithValues: applied.map { ($0.paymentAttemptId, $0.isShown) }), ["a1": true, "a2": false])
            XCTAssertEqual(ledger.saved, ["a1": .needsCheck, "a2": .failed])
        }
        let acknowledged = await wallet.acknowledged
        XCTAssertEqual(acknowledged.count, 4)
    }

    func testASignOutWhileOneOutcomeIsHandledTellsNothingOfTheNext() async throws {
        let outcomes = ["a1", "a2"].map { PaymentOutcome.failed(attemptId: $0, reason: "no route") }
        await wallet.set(payments: [paymentEntry("a1"), paymentEntry("a2")], outcomes: [])
        for (leaves, count) in [(false, 2), (true, 0)] {
            ledger = PaykitMemoryLedger()
            let told = OSAllocatedUnfairLock(initialState: 0)
            var effects = PaykitAppOutcomeEffects(checks: noChecks, linkContact: { _, _ in }, notify: { _ in
                told.withLock { $0 += 1 }
                return true
            })
            effects.isToldByApp = { attemptId, _ in
                if leaves, attemptId == "a1" {
                    await ToastWindowManager.shared.removePaymentToasts()
                }
                return false
            }
            let before = await wallet.acknowledged

            try await host(effects: effects).handleOutcomes(outcomes, wallet: wallet)

            XCTAssertEqual(told.withLock { $0 }, count, "signed out: \(leaves)")
            let acknowledged = await wallet.acknowledged
            XCTAssertEqual(Array(acknowledged.dropFirst(before.count)), outcomes)
        }
    }

    /// Paykit's answer can come after the sign-out, which doesn't wait for it without end.
    func testAnOutcomeAskedForBeforeASignOutTellsNothing() async throws {
        let request = try oneTime(payee: key(1).bytes)
        let outcome = PaymentOutcome.failed(attemptId: "a1", reason: "no route")
        let asks: [(String, (PaykitWalletRequests, FakeWallet) async throws -> Void)] = [
            ("feed", { host, wallet in await host.afterReceive(wallet) }),
            ("resume", { host, wallet in _ = try await host.resumePayments(wallet) }),
            ("reconcile", { host, wallet in try await host.reconcile(wallet) }),
            ("payment", { host, _ in _ = try await host.payAutomatically(request, allowance: Data([1]), sats: 1500, isDue: { true }) }),
        ]
        let destinations = FakeDestinations([destination(PaykitBitcoin.lightningBolt11)], plans: plans)
        for (name, ask) in asks {
            for (leaves, count) in [(false, 1), (true, 0)] {
                (ledger, wallet) = (PaykitMemoryLedger(), FakeWallet(plans: plans, orders: orders))
                await wallet.set(requests: [request])
                await wallet.set(payments: [paymentEntry("a1", of: request.id)], outcomes: name == "payment" ? [] : [outcome])
                await wallet.set(reconciled: [outcome])
                await wallet.set(payResult: PaymentResult(decision: .outcome(outcome: outcome), publicFailures: []))
                let leave = { @Sendable in
                    guard leaves else { return }
                    await ToastWindowManager.shared.removePaymentToasts()
                }
                await wallet.set(duringOutcomes: leave)
                await wallet.set(beforePaying: leave)
                let told = OSAllocatedUnfairLock(initialState: 0)
                var effects = PaykitAppOutcomeEffects(checks: noChecks, linkContact: { _, _ in }, notify: { _ in
                    told.withLock { $0 += 1 }
                    return true
                })
                effects.isToldByApp = { _, _ in false }

                try await ask(host(destinations: destinations, effects: effects), wallet)

                XCTAssertEqual(told.withLock { $0 }, count, "\(name), signed out: \(leaves)")
                let acknowledged = await wallet.acknowledged
                XCTAssertEqual(acknowledged, [outcome], name)
            }
        }
    }

    /// The payments can be read behind a call the wallet still runs, which a sign-out doesn't wait for without end.
    func testASignOutWhileAResumeReadsThePaymentsTellsNothing() async throws {
        let outcome = PaymentOutcome.failed(attemptId: "a1", reason: "no route")
        for (leaves, count) in [(false, 1), (true, 0)] {
            (ledger, wallet) = (PaykitMemoryLedger(), FakeWallet(plans: plans, orders: orders))
            await wallet.set(payments: [paymentEntry("a1")], outcomes: [outcome])
            await wallet.holdPayments()
            let told = OSAllocatedUnfairLock(initialState: 0)
            var effects = PaykitAppOutcomeEffects(checks: noChecks, linkContact: { _, _ in }, notify: { _ in
                told.withLock { $0 += 1 }
                return true
            })
            effects.isToldByApp = { _, _ in false }
            let (host, asked) = try (host(effects: effects), XCTUnwrap(wallet))

            let resume = Task { try await host.resumePayments(asked) }
            await eventually("the payments are read") { await asked.paymentsReads > 0 }
            if leaves {
                await ToastWindowManager.shared.removePaymentToasts()
            }
            await asked.releasePayments()
            _ = try await resume.value

            XCTAssertEqual(told.withLock { $0 }, count, "signed out: \(leaves)")
            let acknowledged = await asked.acknowledged
            XCTAssertEqual(acknowledged, [outcome])
        }
    }

    func testAnUncertainOutcomeIsKeptAlsoWhenALaterOneCantBeHandled() async throws {
        let uncertain = PaymentOutcome.uncertain(attemptId: "a1")
        await wallet.set(payments: [paymentEntry("a1", stage: .paying), paymentEntry("a2", stage: .paying)], outcomes: [])
        await effects.set(failingAttemptId: "a2")
        do {
            try await host().handleOutcomes(fromFeed: [uncertain, .failed(attemptId: "a2", reason: "expired")], wallet: wallet)
            XCTFail("It counts as handled")
        } catch {}

        XCTAssertEqual(ledger.saved, ["a1": .needsCheck])
        let acknowledged = await wallet.acknowledged
        XCTAssertEqual(acknowledged, [uncertain])
    }

    @MainActor
    func testARequestWhosePaymentFailedCanBePaidAgainAlsoWhenAnOutcomeBeforeItCantBeHandled() async throws {
        let request = try oneTime(payee: key(1).bytes)
        let failed = PaymentOutcome.failed(attemptId: "a1", reason: "no route")
        await wallet.set(requests: [request])
        await wallet.set(payResult: PaymentResult(decision: .outcome(outcome: .pending(attemptId: "a1")), publicFailures: []))
        let host = host()
        _ = try await host.pay(request.id, plan: lightningPlan)
        let paying = try await host.incomingRequests()
        XCTAssertEqual(paying.map(\.status), [.beingPaid])

        await wallet.set(
            payments: [paymentEntry("a2", stage: .paying), paymentEntry("a1", of: request.id, paidByMethod: false)], outcomes: []
        )
        await effects.set(failingAttemptId: "a2")
        do {
            try await host.handleOutcomes([.uncertain(attemptId: "a2"), failed], wallet: wallet)
            XCTFail("It counts as handled")
        } catch {}

        let requests = try await host.incomingRequests()
        XCTAssertEqual(requests.map(\.status), [.payable])
        XCTAssertEqual(ledger.saved["a1"], .failed)
        XCTAssertNil(ledger.saved["a2"])
        let acknowledged = await wallet.acknowledged
        XCTAssertEqual(acknowledged.last, failed)
        XCTAssertFalse(acknowledged.contains(.uncertain(attemptId: "a2")))
    }

    /// Paykit tells it only until it is acknowledged, to whichever call asks first, also before the app started again.
    func testAPaymentPaykitCantTellOfStaysUncertainUntilItIsOver() async throws {
        let uncertain = PaymentOutcome.uncertain(attemptId: "a1")
        let other = paymentEntry("a2", stage: .paying)
        let open = [paymentEntry("a1", stage: .paying), other]
        await wallet.set(payments: open, outcomes: [])
        try await host().handleOutcomes([uncertain], wallet: wallet)

        for _ in 1 ... 2 {
            let resumed = try await host().resumePayments(wallet)
            XCTAssertEqual(resumed.uncertain, ["a1"])
        }

        await wallet.set(payments: [paymentEntry("a1"), other], outcomes: [])
        let resumed = try await host().resumePayments(wallet)
        XCTAssertEqual(resumed.uncertain, [])
    }

    func testAResumeThatFailsIsToldAndHasTheListsReadAnew() async throws {
        await wallet.set(resumeError: .NotSent(failure: PaykitFakeFailure(code: "unreachable")))
        let host = host()
        let told = expectation(forNotification: PaykitWalletRequests.changedNotification, object: nil)
        do {
            _ = try await host.resumePayments(wallet)
            XCTFail("It counts as one that asked nothing")
        } catch {}
        await fulfillment(of: [told], timeout: 5)
    }

    func testAReconciliationActsOnWhatItResolvedAndHasTheListsReadAnew() async throws {
        let outcome = PaymentOutcome.paid(attemptId: "a1", proofMessageId: nil)
        let host = host()
        _ = try await host.incomingRequests()
        await wallet.set(payments: [paymentEntry("a1")], outcomes: [])
        await wallet.set(reconciled: [outcome])
        let told = expectation(forNotification: PaykitWalletRequests.changedNotification, object: nil)
        told.assertForOverFulfill = false

        try await host.reconcile(wallet)

        await fulfillment(of: [told], timeout: 5)
        let acknowledged = await wallet.acknowledged
        XCTAssertEqual(acknowledged, [outcome])
        _ = try await host.incomingRequests()
        let reads = try await reads()
        XCTAssertEqual(reads["requests"], 2)
    }

    func testOnlyAPaymentThatPaykitDidNotDecideHasItAskAtOnce() async throws {
        let refused: (String) -> PaymentDecision = { .error(error: .RetryLater(failure: PaykitFakeFailure(code: $0))) }
        let cases: [(name: String, decision: PaymentDecision?, asks: Int)] = [
            ("paid", .outcome(outcome: .paid(attemptId: "a1", proofMessageId: nil)), 0),
            ("failed", .outcome(outcome: .failed(attemptId: "a1", reason: "no route")), 0),
            ("refused", refused("dispatch_unavailable"), 0),
            ("in progress", refused("payment_in_progress"), 1),
            ("pending", .outcome(outcome: .pending(attemptId: "a1")), 1),
            ("paid, not told", .outcome(outcome: .paidUnreported(attemptId: "a1")), 1),
            ("unknown", .error(error: .OutcomeUnknown(failure: PaykitFakeFailure(code: "outcome_unknown"))), 1),
            ("no answer", nil, 1),
        ]
        for paid in cases {
            let resumes = PaykitPaymentResumes()
            let asked = OSAllocatedUnfairLock(initialState: 0)
            let asking = Task {
                await resumes.run(isNodeRunning: { true }, payments: { [] }, resume: {
                    asked.withLock { $0 += 1 }
                    return PaykitResumedPayments(entries: [], uncertain: [], wholeReads: 0)
                })
            }
            defer { asking.cancel() }
            for _ in 0 ..< 300 where asked.withLock({ $0 }) == 0 {
                try await Task.sleep(for: .milliseconds(10))
            }
            if let decision = paid.decision {
                await wallet.set(payError: nil)
                await wallet.set(payResult: PaymentResult(decision: decision, publicFailures: []))
            } else {
                await wallet.set(payError: URLError(.timedOut))
            }

            _ = try? await host(resumes: resumes).pay(requestId, plan: lightningPlan)

            for _ in 0 ..< 300 where asked.withLock({ $0 }) < 1 + paid.asks {
                try await Task.sleep(for: .milliseconds(10))
            }
            try await Task.sleep(for: .milliseconds(50))
            XCTAssertEqual(asked.withLock { $0 }, 1 + paid.asks, paid.name)
            resumes.returned()
            for _ in 0 ..< 300 where asked.withLock({ $0 }) < 2 {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertEqual(asked.withLock { $0 }, 2, "Once until the return: \(paid.name)")
        }
    }

    func testPayingAContactWithoutARequestIsOff() async throws {
        let payee = try key(3)
        do {
            _ = try await host().payContact(payee.publicKey, plan: PaykitPaymentPlan(rail: .lightning, amountSats: 1500))
            XCTFail("Paying without a request is off")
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

    func testRequestErrorsSayWhatWentWrong() {
        for error in [PaykitRequestsError.walletUnavailable, .invalidPublicKey, .unknownRequest] {
            XCTAssertFalse(error.errorDescription?.isEmpty ?? true)
        }
    }

    // MARK: Subscriptions the user pays

    private let dayMs: UInt64 = 86_400_000
    private let startMs: UInt64 = 1_800_000_000_000

    private func recurring(
        status: RecurringRequestStatus,
        payee: Data? = nil,
        startsAt: UInt64? = nil,
        acceptedAt: UInt64? = nil,
        paidPeriods: [BillingPeriod] = [],
        unpaidPeriods: [BillingPeriod] = [],
        anchor: UInt64? = nil,
        held: PaymentRefusal? = nil,
        metadata: String? = nil
    ) -> RecurringRequest {
        let start = startsAt ?? startMs
        let isProposal = [.open, .held, .rejected, .expired].contains(status)
        return RecurringRequest(
            id: RequestId(payee: payee ?? requestId.payee, requestHash: requestId.requestHash), amount: PaykitBitcoin.amount(sats: 1500),
            paymentReference: "Gym", acceptanceCreatedAtMs: acceptedAt ?? (isProposal ? nil : start),
            metadataJson: metadata.map { Data($0.utf8) }, status: status, held: held,
            recurrence: Recurrence(every: 1, unit: .day, anchor: anchor ?? start, startsAt: start, endsAt: nil),
            periods: paidPeriods.map { PeriodView(record: Data([8]), billingPeriod: $0, details: [], paid: true, mayBePaid: false,
                                                  credited: false, receipt: nil, allowance: nil) }
                + unpaidPeriods.map { PeriodView(record: Data([9]), billingPeriod: $0, details: [], paid: false, mayBePaid: true,
                                                 credited: false, receipt: nil, allowance: nil) }
        )
    }

    private func day(_ number: UInt64) -> BillingPeriod {
        BillingPeriod(startsAt: startMs + number * dayMs, endsAt: startMs + (number + 1) * dayMs)
    }

    private func date(_ ms: UInt64) -> Date {
        Date(timeIntervalSince1970: TimeInterval(ms) / 1000)
    }

    func testAPeriodIsPaidExactlyAsItsPreviewShowedItAfterTheFeedWasRead() async throws {
        let wallet = try XCTUnwrap(wallet)
        let start = Date().paykitMs - dayMs / 2
        let held = PaykitFakeRefusal(.heldAfterRestore(record: Data([3])))
        try await wallet.set(recurring: [recurring(status: .held, payee: key(3).bytes, startsAt: start, acceptedAt: start, held: held)])
        let priced = price(sats: 1500)
        let destinations = FakeDestinations(
            [destination("btc-regtest-p2wpkh"), destination(PaykitBitcoin.lightningBolt11, confirmations: [priced])], plans: plans
        )
        let callsAtPreview = OSAllocatedUnfairLock(initialState: [String]())
        await destinations.set(beforePeriod: {
            let calls = await wallet.calls
            callsAtPreview.withLock { $0 = calls }
        })
        let host = host(destinations: destinations)
        let requests = try await host.incomingRequests()
        let due = try XCTUnwrap(requests.first)
        let period = BillingPeriod(startsAt: start, endsAt: start + dayMs)

        let offered = try await host.destinations(of: due)
        XCTAssertEqual(callsAtPreview.withLock { $0 }, ["receive"], "Paykit judges the period by the last read")
        XCTAssertEqual(offered.map(\.endpoint), ["btc-regtest-p2wpkh", PaykitBitcoin.lightningBolt11])
        let reviewed = try XCTUnwrap(offered.last)
        _ = try await host.pay(due, plan: PaykitPaymentPlan(rail: .lightning, amountSats: 1500, destination: reviewed))

        let (asked, previewed, previews) = await (destinations.periods, destinations.asked, destinations.previews)
        XCTAssertEqual(asked.map(\.id), [due.requestId])
        XCTAssertEqual(asked.map(\.period), [period])
        XCTAssertEqual(previews, [PaykitPreview(paysFor: due.id.journalKey)])
        XCTAssertEqual(previewed.map(\.confirmedRefusals.count), [1], "What the review says of the restore")
        let calls = await wallet.periodCalls
        XCTAssertEqual(calls.map(\.period), [period])
        let options = try XCTUnwrap(calls.first?.call.options)
        XCTAssertEqual(options.endpoint, reviewed.endpoint)
        XCTAssertEqual(options.listApp, reviewed.appId)
        XCTAssertEqual(options.expectedPayloadHash, reviewed.payloadHash)
        XCTAssertEqual(options.expectedAmount, reviewed.amount)
        XCTAssertEqual(
            options.confirmedRefusals.compactMap { $0 as? PaykitFakeRefusal }.map(ObjectIdentifier.init),
            [held, priced].map(ObjectIdentifier.init)
        )
        XCTAssertFalse(options.publicEndpointsConfirmed)
    }

    func testAPeriodPaidOnchainKeepsTheSubscriptionsName() async throws {
        let wallet = try XCTUnwrap(wallet)
        let journal = try PaykitMethodJournal(store: XCTUnwrap(journalStore))
        let rails = try PaykitLivePaymentRails(plans: XCTUnwrap(plans), isNodeOn: { true })
        let method = PaykitWalletPaymentMethod(rails: rails, journal: journal)
        try await wallet.set(recurring: [recurring(
            status: .subscribed, payee: key(3).bytes, startsAt: Date().paykitMs - dayMs / 2, metadata: #"{"note":"Gym pass"}"#
        )])
        let payee = try key(3).bytes
        await wallet.set(beforePaying: {
            _ = try? await method.pay(payment: MethodPayment(
                payee: payee, endpoint: "btc-regtest-p2wpkh", payload: "bcrt1qgym", amount: PaykitBitcoin.amount(sats: 1500),
                attemptId: "period", paymentReference: "Gym"
            ))
        })
        let host = host()
        let requests = try await host.incomingRequests()

        _ = try await host.pay(XCTUnwrap(requests.first), plan: PaykitPaymentPlan(
            rail: .onchain, amountSats: 1500, destination: destination("btc-regtest-p2wpkh", payload: "bcrt1qgym")
        ))

        XCTAssertEqual(try journal.attempt("period")?.note, "Gym pass")
    }

    func testAPeriodOfABlockedPayeeOrWithoutAReviewedDestinationIsNeverPaid() async throws {
        let start = Date().paykitMs - dayMs / 2
        let payee = try key(3).bytes
        await wallet.set(recurring: [recurring(status: .subscribed, payee: payee, startsAt: start)])
        let blocked = PaykitFakeRefusal(.blocked(payee: payee, request: nil, period: nil, amount: PaykitBitcoin.amount(sats: 1500)))
        let host = host(destinations: FakeDestinations([destination(PaykitBitcoin.lightningBolt11, confirmations: [blocked])], plans: plans))
        let requests = try await host.incomingRequests()
        let due = try XCTUnwrap(requests.first)

        do {
            _ = try await host.destinations(of: due)
            XCTFail("Bitkit pays nobody the user blocked")
        } catch is PaykitSendRefused {}
        do {
            _ = try await host.pay(due, plan: PaykitPaymentPlan(rail: .lightning, amountSats: 1500))
            XCTFail("Nothing names where it would go")
        } catch PaykitRequestsError.unnamedDestination {}

        let calls = await wallet.periodCalls
        XCTAssertTrue(calls.isEmpty)
        let after = try await host.incomingRequests()
        XCTAssertEqual(after.map(\.status), [.payable], "It stays the user's to pay")
    }

    func testPayingAPeriodPaysThatPeriodAndNamesWhatTheReviewShowed() async throws {
        let start = Date().paykitMs - dayMs / 2
        try await wallet.set(recurring: [recurring(status: .subscribed, payee: key(3).bytes, startsAt: start)])
        let host = host()
        let requests = try await host.incomingRequests()
        let due = try XCTUnwrap(requests.first)

        _ = try await host.pay(due, plan: lightningPlan)

        let calls = await wallet.periodCalls
        XCTAssertEqual(calls.map(\.period), [BillingPeriod(startsAt: start, endsAt: start + dayMs)])
        let call = try XCTUnwrap(calls.first?.call)
        XCTAssertEqual(call.id, due.requestId)
        XCTAssertEqual(call.options.endpoint, lightningPlan.destination?.endpoint)
        XCTAssertEqual(call.options.expectedPayloadHash, lightningPlan.destination?.payloadHash)
        XCTAssertFalse(call.options.publicEndpointsConfirmed)
        XCTAssertEqual(call.stagedPlan?.paysFor, due.id.journalKey)
        XCTAssertEqual(call.stagedPlan?.reviewedReference, "Gym")
        let oneTime = await wallet.payCalls
        XCTAssertTrue(oneTime.isEmpty)
        let accepted = await wallet.accepted
        XCTAssertTrue(accepted.isEmpty, "Paying never accepts anything")
    }

    func testAPeriodsPaymentPaykitCantTellTheOutcomeOfIsNeverRefusedOrOfferedAgain() async throws {
        let start = Date().paykitMs - dayMs - dayMs / 2
        try await wallet.set(recurring: [recurring(status: .subscribed, payee: key(3).bytes, startsAt: start)])
        await wallet.set(begins: "a1")
        let errors: [WalletError] = [
            .OutcomeUnknown(failure: PaykitFakeFailure(code: "outcome_unknown")),
            .Storage(failure: .Unknown),
        ]
        for error in errors {
            for throwsIt in [false, true] {
                await wallet.set(payError: throwsIt ? error : nil)
                await wallet.set(payResult: PaymentResult(decision: .error(error: error), publicFailures: []))
                let host = host()
                let due = try await host.incomingRequests()
                XCTAssertEqual(due.map(\.status), [.payable, .payable])

                let result = try await host.pay(XCTUnwrap(due.first), plan: lightningPlan).result

                XCTAssertEqual(result, .unknown, "\(error), thrown: \(throwsIt)")
                let after = try await host.incomingRequests()
                XCTAssertEqual(after.map(\.status), [.beingPaid, .payable], "\(error), thrown: \(throwsIt)")
            }
        }
    }

    /// As after the wallet lost its records: Paykit can't tell whether the period was paid.
    func testAPeriodThatMayBePaidIsNeverPaidAgain() async throws {
        let start = Date().paykitMs - dayMs / 2
        try await wallet.set(recurring: [recurring(status: .subscribed, payee: key(3).bytes, startsAt: start)])
        for doubt in [doubt(unknown: 1), nil] {
            await wallet.set(payResult: refusing(PaykitFakeRefusal(.mayBePaid(doubt: doubt)), code: "may_be_paid"))
            let host = host()
            let due = try await host.incomingRequests()

            let result = try await host.pay(XCTUnwrap(due.first), plan: lightningPlan).result

            XCTAssertEqual(result, .mayBePaid)
        }
        let calls = await wallet.periodCalls
        XCTAssertEqual(calls.count, 2, "Each Pay asks Paykit once")
        XCTAssertTrue(calls.allSatisfy(\.call.options.confirmedRefusals.isEmpty))
    }

    /// As when the payee's cancellation is judged only with the payment.
    func testASubscriptionCanceledBeforeItsFirstPaymentIsRefusedItAndIsntActiveAnyMore() async throws {
        let payee = try key(3).bytes
        let start = Date().paykitMs - dayMs / 2
        await wallet.set(recurring: [recurring(status: .subscribed, payee: payee, startsAt: start)])
        let host = host()
        let checks = PaykitPaymentChecks(url: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let model = await PaymentRequestsModel(host: host, checks: checks, isWalletPaused: { false })
        await model.load()
        let listed = await model.incoming
        let due = try XCTUnwrap(listed.first)
        let isPayable = await model.obstacle(toPaying: due.id) == nil
        XCTAssertTrue(isPayable)
        await wallet.set(payResult: PaymentResult(
            decision: .error(error: .Permanent(failure: PaykitFakeFailure(code: "cancelled"))), publicFailures: []
        ))
        let cancelled = recurring(status: .cancelled, payee: payee, startsAt: start)
        await wallet.set(beforePaying: { [wallet] in await wallet?.changesUntold(recurring: [cancelled]) })

        let result = try await host.pay(due, plan: lightningPlan).result

        XCTAssertEqual(result, .refused(code: "cancelled"))
        let subscriptions = try await host.subscriptions()
        XCTAssertEqual(subscriptions.map { $0.isActive(at: Date()) }, [false])
        await model.load()
        guard case .unavailable = await model.obstacle(toPaying: due.id) else { return XCTFail("The payment can be made again") }
    }

    func testAPeriodsPaymentThatHadBegunIsKeptAsPendingWhateverTheErrorSays() async throws {
        let plans = try XCTUnwrap(plans)
        let start = Date().paykitMs - dayMs / 2
        try await wallet.set(recurring: [recurring(status: .subscribed, payee: key(3).bytes, startsAt: start)])
        journalStore = PaykitMemoryJournalStore([lightningAttempt("a1", paymentHash: "abcd")])
        let requests = try await host().incomingRequests()
        let due = try XCTUnwrap(requests.first)
        for error in [WalletError.Closed, CancellationError()] as [Error] {
            await wallet.set(payError: error)
            for hasBegun in [false, true] {
                await wallet.set(beforePaying: {
                    if hasBegun {
                        plans.began(attemptId: "a1")
                    }
                })
                let host = host()
                let result = try? await host.pay(due, plan: lightningPlan).result
                await host.outcomesHandled()
                XCTAssertEqual(result, hasBegun ? .unknown : nil, "\(error)")
            }
        }
        let unanswered = await effects.unanswered
        XCTAssertEqual(unanswered, [due.id, due.id], "The warning is the period's, not the whole subscription's")
    }

    func testASubscriptionThatEndsWhileAPeriodsPaymentIsPreparedStopsThePayment() async throws {
        let wallet = try XCTUnwrap(wallet)
        let payee = try key(3).bytes
        let start = Date().paykitMs - dayMs / 2
        let subscribed = recurring(status: .subscribed, payee: payee, startsAt: start)
        let cancelled = recurring(status: .cancelled, payee: payee, startsAt: start)
        var divergent = subscribed
        divergent.divergent = true
        await wallet.set(recurring: [subscribed])
        let requests = try await host().incomingRequests()
        let request = try XCTUnwrap(requests.first)
        let endings: [(String, (PaykitWalletRequests) async throws -> Void)] = [
            ("cancelled", { host in
                await wallet.set(recurring: [cancelled])
                await host.showRead(of: wallet)
            }),
            ("cancelled here", { host in try await host.endSubscription(request.requestId) }),
            ("blocked", { host in
                await wallet.set(blocked: [payee])
                await host.showRead(of: wallet)
            }),
            ("divergent", { host in
                await wallet.set(recurring: [divergent])
                await host.showRead(of: wallet)
            }),
        ]

        for (name, end) in endings {
            await wallet.set(recurring: [subscribed])
            await wallet.set(blocked: [])
            let host = host()
            _ = try await host.pay(request, plan: lightningPlan)
            let staged = await wallet.periodCalls.last?.call.stagedPlan
            let reviewed = try XCTUnwrap(staged?.request, name)

            await host.showRead(of: wallet)
            XCTAssertNil(reviewed.refusal, "\(name): still subscribed")
            try await end(host)
            XCTAssertEqual(reviewed.refusal, .requestClosed, name)
        }
    }

    func testAcceptingASubscriptionPaysNothingAndAnEarlierAcceptanceIsNoError() async throws {
        let payee = try key(3).bytes
        await wallet.set(recurring: [recurring(status: .open, payee: payee)])
        let id = RequestId(payee: payee, requestHash: requestId.requestHash)
        let changed = expectation(forNotification: PaykitWalletRequests.changedNotification, object: nil)
        changed.assertForOverFulfill = false

        try await host().acceptSubscription(id, isHoldShown: false)
        await wallet.set(acceptError: WalletError.Permanent(failure: PaykitFakeFailure(code: "subscribed")))
        try await host().acceptSubscription(id, isHoldShown: false)

        await fulfillment(of: [changed], timeout: 1)
        let (accepted, periods, payments) = await (wallet.accepted, wallet.periodCalls.count, wallet.payCalls.count)
        XCTAssertEqual(accepted.map(\.id), [id, id])
        XCTAssertEqual(periods + payments, 0)
        // The reminders follow the accepted subscription.
        try await waitUntil { self.scheduled.withLock { $0.count } == 2 }

        // Another phone accepted it a day ago and paid the first period, while this one still shows the proposal.
        await wallet.set(recurring: [recurring(status: .open, payee: payee, startsAt: Date().paykitMs - dayMs - dayMs / 2)])
        await wallet.set(acceptError: WalletError.Permanent(failure: PaykitFakeFailure(code: "subscribed")))
        let paying = host(destinations: FakeDestinations([destination(PaykitBitcoin.lightningBolt11)], plans: plans))
        let acceptance = try await paying.acceptSubscription(id, isHoldShown: false)
        guard case .sent(nil) = acceptance else { return XCTFail("The period due now is the user's to approve") }

        await wallet.set(acceptError: WalletError.Permanent(failure: PaykitFakeFailure(code: "expired")))
        do {
            try await host().acceptSubscription(id, isHoldShown: false)
            XCTFail("A failed acceptance is never a success")
        } catch let error as WalletError {
            XCTAssertEqual(PaykitWalletRequests.failure(of: error)?.code(), "expired")
        }
    }

    /// Paykit can have kept an acceptance from before a restart. Until that went out, its proposal still reads as open.
    func testASecondAcceptanceNeverSubscribesTwice() async throws {
        let payee = try key(3).bytes
        await wallet.set(recurring: [recurring(status: .open, payee: payee)])
        let id = RequestId(payee: payee, requestHash: requestId.requestHash)
        // The code is about what Paykit kept.
        for code in ["transport_no_answer", "kept_batches_ahead", "cancelled"] {
            await wallet.set(acceptError: WalletError.NotSent(failure: PaykitFakeFailure.behindKept(code: code)))
            guard case .kept = try await host().acceptSubscription(id, isHoldShown: false) else { return XCTFail("It isn't out yet: \(code)") }
        }

        await wallet.set(acceptError: WalletError.NotSent(failure: PaykitFakeFailure(code: "subscribed")))
        guard case .sent = try await host().acceptSubscription(id, isHoldShown: false) else { return XCTFail("It is subscribed to") }

        await wallet.set(acceptError: WalletError.NotSent(failure: PaykitFakeFailure(code: "transport_no_answer")))
        do {
            try await host().acceptSubscription(id, isHoldShown: false)
            XCTFail("Nothing is kept")
        } catch is WalletError {}
    }

    func testAnEndSaysWhetherPaykitStillHasSomethingToSend() async throws {
        let behind = WalletError.NotSent(failure: PaykitFakeFailure.behindKept(code: "transport_no_answer"))
        let cases: [(name: String, error: WalletError?, isKept: Bool)] = [
            ("sent", nil, false), ("behind", behind, true),
            ("kept", .OutcomeUnknown(failure: PaykitFakeFailure(code: "kept_batches_ahead", keptBatch: Data([1]))), true),
        ]
        for (name, error, isKept) in cases {
            var sent = sentOrder()
            sent.frequency = .monthly
            await start(sent, .requested)
            await wallet.set(cancelError: error)
            await wallet.set(cancelSentError: error)
            let host = host()

            let isEndKept = try await host.endSubscription(requestId)
            let isCancelKept = try await host.cancelSentRequest(sent.id)

            XCTAssertEqual(isEndKept, isKept, name)
            XCTAssertEqual(isCancelKept, isKept, name)
            XCTAssertEqual(orders.saved.map(\.status), [name == "behind" ? .requested : .cancelled], name)
        }

        await wallet.set(rejectError: behind)
        do {
            try await host().decline(requestId)
            XCTFail("Nothing of it is kept")
        } catch is WalletError {}
    }

    func testAProposalThatEndedAsAtItsPayeeOrOnAnotherDeviceCantBeSubscribedToAnyMore() async throws {
        let payee = try key(3).bytes
        await wallet.set(recurring: [recurring(status: .open, payee: payee)])
        for code in ["cancelled", "rejected", "deadline_passed", "not_found"] {
            await wallet.set(acceptError: WalletError.Permanent(failure: PaykitFakeFailure(code: code)))
            // The screens read their lists again, so none shows it open any more.
            let changed = expectation(forNotification: PaykitWalletRequests.changedNotification, object: nil)
            changed.assertForOverFulfill = false

            do {
                try await host().acceptSubscription(RequestId(payee: payee, requestHash: requestId.requestHash), isHoldShown: false)
                XCTFail("\(code): a proposal that ended is never subscribed to")
            } catch {
                XCTAssertEqual(error as? PaykitRequestsError, code == "deadline_passed" ? .requestExpired : .requestUnavailable, code)
            }
            await fulfillment(of: [changed], timeout: 1)
        }
    }

    func testAnAcceptanceApprovesThePeriodDueNowWhereItCouldBePaidBefore() async throws {
        let payee = try key(3).bytes
        let id = RequestId(payee: payee, requestHash: requestId.requestHash)
        let start = Date().paykitMs - dayMs / 2
        let held = PaykitFakeRefusal(.heldAfterRestore(record: Data([3])))
        await wallet.set(recurring: [recurring(status: .held, payee: payee, startsAt: start, held: held)])
        let wallet = try XCTUnwrap(wallet)
        let shown = [destination(PaykitBitcoin.lightningBolt11), destination("btc-regtest-p2wpkh")]
        let destinations = FakeDestinations(shown, plans: plans)
        let acceptedBefore = OSAllocatedUnfairLock(initialState: [Int]())
        await destinations.set(beforePeriod: {
            let count = await wallet.accepted.count
            acceptedBefore.withLock { $0.append(count) }
        })

        guard case let .sent(approved) = try await host(destinations: destinations).acceptSubscription(id, isHoldShown: true)
        else { return XCTFail("It went out") }

        let (periods, asked, accepted) = await (destinations.periods, destinations.asked, wallet.accepted.count)
        XCTAssertEqual(approved?.period, BillingPeriod(startsAt: start, endsAt: start + dayMs))
        XCTAssertEqual(approved?.destinations, shown)
        XCTAssertEqual(periods.map(\.id), [id])
        XCTAssertTrue(asked.first?.confirmedRefusals.first === held, "The review said so")
        XCTAssertEqual(acceptedBefore.withLock { $0 }, [0], "Asked before the acceptance, which approves it")
        XCTAssertEqual(accepted, 1)
    }

    /// The sheet waits anew after each: Paykit's turn has come, the proposal is read, the feed, what Paykit finds of the ways to
    /// pay, each LNURL's limits, and so the ways are known.
    @MainActor
    func testAnAcceptanceTellsTheSheetWhichStepsAreDone() async throws {
        let payee = try key(3).bytes
        let id = RequestId(payee: payee, requestHash: requestId.requestHash)
        let subject = PaykitActionsUnderWay.Subject.subscription(.incoming(id))
        let underWay = PaykitActionsUnderWay.shared
        defer { underWay.reset() }
        let now = Date().paykitMs
        let bolt11 = destination(PaykitBitcoin.lightningBolt11)
        let lnurl = destination(PaykitBitcoin.lightningLnurl, payload: "lnurl1xyz")
        let cases: [(start: UInt64, shown: [PaykitDestination], steps: Int)] = [
            (now - dayMs / 2, [bolt11], 5), (now - dayMs / 2, [lnurl, bolt11], 6), (now - dayMs / 2, [lnurl, lnurl, bolt11], 7),
            (now + dayMs, [bolt11], 3),
        ]
        for (start, shown, steps) in cases {
            await wallet.set(recurring: [recurring(status: .open, payee: payee, startsAt: start)])
            let host = host(destinations: FakeDestinations(shown, plans: plans), lnurl: .fake(limits: (1000, 9_000_000)))

            let done = try await underWay.run(.accept, on: subject) {
                _ = try await host.acceptSubscription(id, isHoldShown: false)
                return underWay.finishedSteps(on: subject)
            }

            XCTAssertEqual(done, steps)
        }
    }

    func testAnAcceptanceApprovesNoPaymentThatCantFollowIt() async throws {
        let payee = try key(3).bytes
        let id = RequestId(payee: payee, requestHash: requestId.requestHash)
        let now = Date().paykitMs
        let known = [destination(PaykitBitcoin.lightningBolt11)]
        let cases: [(String, UInt64, [PaykitDestination])] = [
            ("The first period hasn't started", now + dayMs, known),
            ("Where it goes comes after the acceptance", now - 1000, []),
        ]
        for (index, (name, start, shown)) in cases.enumerated() {
            await wallet.set(recurring: [recurring(status: .open, payee: payee, startsAt: start)])

            let acceptance = try await host(destinations: FakeDestinations(shown, plans: plans)).acceptSubscription(id, isHoldShown: false)

            guard case .sent(nil) = acceptance else { return XCTFail(name) }
            let accepted = await wallet.accepted.count
            XCTAssertEqual(accepted, index + 1, "\(name): the user subscribed all the same")
        }
    }

    /// Its request reads as open until the server took the acceptance.
    func testAnAcceptanceThatPaykitKeepsIsToldAsKept() async throws {
        let payee = try key(3).bytes
        let id = RequestId(payee: payee, requestHash: requestId.requestHash)
        await wallet.set(recurring: [recurring(status: .open, payee: payee, startsAt: Date().paykitMs - 1000)])
        await wallet.set(acceptDelivery: .kept(batchId: Data([1])))
        let host = host(destinations: FakeDestinations([destination(PaykitBitcoin.lightningBolt11)], plans: plans))
        let proposals = try await host.subscriptions()

        guard case .kept = try await SubscriptionsModel(host: host, underWay: PaykitActionsUnderWay()).accept(XCTUnwrap(proposals.first)) else {
            return XCTFail("It hasn't left this device")
        }

        let accepted = await wallet.accepted.map(\.id)
        XCTAssertEqual(accepted, [id])
    }

    func testAHeldProposalIsAcceptedAsHeldOnlyWhenTheReviewSaidSo() async throws {
        let payee = try key(3).bytes
        let held = PaykitFakeRefusal(.heldAfterRestore(record: Data([3])))
        await wallet.set(recurring: [recurring(status: .held, payee: payee, held: held)])
        let id = RequestId(payee: payee, requestHash: requestId.requestHash)

        try await host().acceptSubscription(id, isHoldShown: false)
        try await host().acceptSubscription(id, isHoldShown: true)

        let options = await wallet.accepted.map(\.options)
        XCTAssertNil(options.first??.possiblyCancelledConfirmed)
        XCTAssertTrue(options.last??.possiblyCancelledConfirmed === held)
    }

    /// The phone that took over reminds of them.
    func testAWalletThatStandsStillSchedulesNoReminder() async throws {
        defer { PaykitWalletPause.shared.set(false) }
        let payee = try key(3).bytes
        await wallet.set(recurring: [recurring(status: .open, payee: payee)])
        PaykitWalletPause.shared.set(true)

        try await host().acceptSubscription(RequestId(payee: payee, requestHash: requestId.requestHash), isHoldShown: false)

        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(scheduled.withLock { $0.count }, 0)
    }

    func testAProposalIsNoPaymentRequest() async throws {
        try await wallet.set(recurring: [recurring(status: .open, payee: key(3).bytes, startsAt: Date().paykitMs - dayMs / 2)])

        let requests = try await host().incomingRequests()
        XCTAssertTrue(requests.isEmpty)
        let subscriptions = try await host().subscriptions()
        XCTAssertEqual(subscriptions.map { $0.isProposalActionable(at: Date()) }, [true])
    }

    func testCancellingASubscriptionTheUserPaysCancelsItsRecurringRequest() async throws {
        let payee = try key(3).bytes
        let start = Date().paykitMs - dayMs / 2
        await wallet.set(recurring: [recurring(status: .subscribed, payee: payee, startsAt: start)])

        try await host().endSubscription(RequestId(payee: payee, requestHash: requestId.requestHash))

        let cancelled = await wallet.cancelledRequests
        XCTAssertEqual(cancelled, [RequestId(payee: payee, requestHash: requestId.requestHash)])
        // The cancelled subscription's reminder goes at once.
        try await waitUntil { self.scheduled.withLock { $0.count } == 1 }
        await wallet.set(recurring: [recurring(status: .cancelled, payee: payee, startsAt: start)])
        let requests = try await host().incomingRequests()
        XCTAssertTrue(requests.isEmpty, "No period is offered once cancelled")
    }

    func testAMissedPeriodCanStillBePaidOnItsOwn() async throws {
        let start = Date().paykitMs - 3 * dayMs - dayMs / 2
        func period(_ number: UInt64) -> BillingPeriod {
            BillingPeriod(startsAt: start + number * dayMs, endsAt: start + (number + 1) * dayMs)
        }
        try await wallet.set(recurring: [recurring(
            status: .subscribed, payee: key(3).bytes, startsAt: start, paidPeriods: [period(0)], unpaidPeriods: [period(2)]
        )])
        let host = host()

        let requests = try await host.incomingRequests()

        XCTAssertEqual(requests.map(\.period), (0 ... 3).map { period($0) }, "The one due longest first")
        XCTAssertEqual(requests.map(\.status), [.paid, .payable, .mayBePaid, .payable], "An unclear payment stays pending")
        _ = try await host.pay(XCTUnwrap(requests.first(where: \.isPayable)), plan: lightningPlan)
        let calls = await wallet.periodCalls
        XCTAssertEqual(calls.map(\.period), [period(1)])
    }

    func testNothingIsOwedForTheTimeBeforeTheAcceptance() async throws {
        let start = Date().paykitMs - 3 * dayMs - dayMs / 2
        try await wallet.set(recurring: [recurring(
            status: .subscribed, payee: key(3).bytes, startsAt: start, acceptedAt: start + 3 * dayMs + 1
        )])

        let requests = try await host().incomingRequests()

        XCTAssertEqual(requests.map(\.period?.startsAt), [start + 3 * dayMs])
    }

    func testPayingAPeriodTakesPayAwayFromThatPeriodOnlyUntilItsPaymentFailed() async throws {
        let start = Date().paykitMs - dayMs - dayMs / 2
        let request = try recurring(status: .subscribed, payee: key(3).bytes, startsAt: start)
        await wallet.set(recurring: [request])
        let host = host()
        let due = try await host.incomingRequests()
        XCTAssertEqual(due.map(\.status), [.payable, .payable])
        let missed = try XCTUnwrap(due.first)

        _ = try await host.pay(missed, plan: lightningPlan)

        XCTAssertEqual(host.requestsBeingPaid, [missed.id])
        // Paykit's record still calls the period open right after the payment.
        let paying = try await host.incomingRequests()
        XCTAssertEqual(paying.map(\.status), [.beingPaid, .payable])

        await wallet.set(
            payments: [paymentEntry("a1", of: request.id, period: missed.period, paidByMethod: false)],
            outcomes: [.failed(attemptId: "a1", reason: "no route")]
        )
        await host.afterReceive(wallet)
        let failed = try await host.incomingRequests()
        XCTAssertEqual(failed.map(\.status), [.payable, .payable])
    }

    func testADismissedPeriodStaysOutWhileTheSubscriptionRunsOn() async throws {
        let start = Date().paykitMs - dayMs - dayMs / 2
        try await wallet.set(recurring: [recurring(status: .subscribed, payee: key(3).bytes, startsAt: start)])
        let (identity, other) = try (key(1).publicKey, key(2).publicKey)
        let host = host(openIdentity: identity)
        let before = try await host.incomingRequests()
        XCTAssertEqual(before.map(\.status), [.payable, .payable])

        try await host.dismiss(before[0])

        let after = try await host.incomingRequests()
        XCTAssertEqual(after.map(\.id), [before[1].id])
        let restarted = try await self.host(openIdentity: identity).incomingRequests()
        XCTAssertEqual(restarted.map(\.id), [before[1].id], "Also after a restart")
        let others = try await self.host(openIdentity: other).incomingRequests()
        XCTAssertEqual(others.count, 2, "It is this identity's choice")
        let cancelled = await wallet.cancelledRequests
        XCTAssertTrue(cancelled.isEmpty, "The subscription itself goes on")
        let subscriptions = try await host.subscriptions()
        XCTAssertEqual(subscriptions.map { $0.isActive(at: Date()) }, [true])
    }

    func testAPeriodDismissedBeforeARestoreIsNotOfferedAgain() async throws {
        let start = Date().paykitMs - dayMs - dayMs / 2
        let (identity, payee) = try (key(1), key(3).bytes)
        await wallet.set(recurring: [recurring(status: .subscribed, payee: payee, startsAt: start)])
        let request = "\(payee.hex):\(requestId.requestHash.hex)"
        let backup = Data(#"{"subscriptions":{"\#(identity.bytes.hex)":{"\#(request)":{"dismissed":{"\#(start)":true}}}}}"#.utf8)
        let restored = try JSONDecoder().decode(PaykitWalletBackup.self, from: backup)
        try walletBackup.update { $0.add(restored) }
        let host = host(openIdentity: identity.publicKey)

        await host.afterReceive(wallet)

        let due = try await host.incomingRequests()
        XCTAssertEqual(due.compactMap(\.period?.startsAt), [start + dayMs])
        try await host.dismiss(XCTUnwrap(due.first))
        let left = try await host.incomingRequests()
        XCTAssertEqual(left.map(\.id), [])
        XCTAssertEqual(try walletBackup.current().parts["subscriptions"]?.object?[identity.bytes.hex]?.object?[request], .object([
            "dismissed": .object([String(start): .bool(true), String(start + dayMs): .bool(true)]),
        ]))
        let (paid, accepted) = await (wallet.periodCalls.count, wallet.accepted.count)
        XCTAssertEqual([paid, accepted], [0, 0], "A restore pays and accepts nothing by itself")
    }

    func testAProposalOpensItsReviewOnceAlsoAfterARestore() async throws {
        let (identity, other) = try (key(1).publicKey, key(2).publicKey)
        try await wallet.set(recurring: [recurring(status: .open, payee: key(3).bytes, startsAt: Date().paykitMs)])
        let first = try await host(openIdentity: identity).proposalForPresentation()
        let proposal = try XCTUnwrap(first)

        host(openIdentity: identity).markProposalPresented(proposal)

        let backup = try walletBackup.current()
        savedBackup.withLock { $0 = nil }
        let again = try await host(openIdentity: identity).proposalForPresentation()
        XCTAssertEqual(again?.id, proposal.id, "Nothing on the phone or in the backup says that it was shown")
        try walletBackup.update { $0.add(backup) }
        let restored = try await host(openIdentity: identity).proposalForPresentation()
        XCTAssertNil(restored)
        let others = try await host(openIdentity: other).proposalForPresentation()
        XCTAssertEqual(others?.id, proposal.id, "Another identity wasn't shown it")
    }

    func testOnlyAnOpenProposalOfAContactOpensByItself() async throws {
        let identity = try key(1).publicKey
        let payee = try key(3).bytes
        var expired = recurring(status: .open, payee: payee)
        expired.proposalExpiresAtMs = 1
        for request in [expired, recurring(status: .cancelled, payee: payee), recurring(status: .subscribed, payee: payee)] {
            await wallet.set(recurring: [request])
            let shown = try await host(openIdentity: identity).proposalForPresentation()
            XCTAssertNil(shown, "\(request.status)")
        }
        await wallet.set(recurring: [])
        await wallet.set(sendResult: .success(queued))
        _ = try await host().sendSubscription(proposal(), to: key(2).publicKey)
        let own = try await host(openIdentity: identity).proposalForPresentation()
        XCTAssertNil(own, "One the user sent")
    }

    func testASubscriptionStaysSubscribedThroughItsPaymentsAndHolds() {
        for status: RecurringRequestStatus in [.subscribed, .beingPaidHere, .beingHandledByOtherWallet, .mayBePaid, .paid] {
            XCTAssertTrue(recurring(status: status).isSubscribed, "\(status)")
        }
        XCTAssertFalse(recurring(status: .held).isSubscribed, "A held proposal with no period paid isn't a subscription yet")
        XCTAssertTrue(recurring(status: .held, paidPeriods: [day(0)]).isSubscribed)
    }

    func testAPeriodPaidMeanwhileCannotBeDismissed() async throws {
        let start = Date().paykitMs - dayMs / 2
        var request = try recurring(status: .subscribed, payee: key(3).bytes, startsAt: start)
        await wallet.set(recurring: [request])
        let host = try host(openIdentity: key(1).publicKey)
        let shown = try await host.incomingRequests()
        let due = try XCTUnwrap(shown.first)
        request.periods = try [PeriodView(
            record: Data([8]), billingPeriod: XCTUnwrap(due.period), details: [], paid: true, credited: false, receipt: nil
        )]
        await wallet.set(recurring: [request])

        do {
            try await host.dismissPeriod(of: due)
            XCTFail("A payment that went out is not dismissed")
        } catch PaykitRequestsError.unknownRequest {}

        let after = try await host.incomingRequests()
        XCTAssertEqual(after.map(\.status), [.paid])
    }

    func testOnlyRunningSubscriptionsKeepAContact() async throws {
        let contact = try key(3)
        let end = Date(paykitMs: Date().paykitMs + 30 * dayMs)
        let past = Date(paykitMs: Date().paykitMs - dayMs)
        func paid(_ status: RecurringRequestStatus, endsAt: Date? = nil) -> RecurringRequest {
            var request = recurring(status: status)
            request.id = RequestId(payee: contact.bytes, requestHash: requestId.requestHash)
            request.recurrence.endsAt = endsAt?.paykitMs
            return request
        }
        await wallet.set(activity: [[]])
        let host = host()
        let cases: [(RecurringRequest, [Date?])] = [
            (paid(.subscribed), [nil]), (paid(.subscribed, endsAt: end), [end]), (paid(.ended, endsAt: past), []),
            (paid(.cancelled), []), (paid(.open), []), (paid(.rejected), []),
        ]
        for (request, expected) in cases {
            await wallet.set(recurring: [request])
            let ends = try await host.activeSubscriptionEnds(with: contact.publicKey)
            XCTAssertEqual(ends, expected, "\(request.status)")
            let others = try await host.activeSubscriptionEnds(with: key(4).publicKey)
            XCTAssertTrue(others.isEmpty, "Another contact's subscription")
        }

        await wallet.set(recurring: [])
        for (status, frequency, expected) in [
            (PaykitSentRequest.Status.accepted, SubscriptionFrequency.monthly, 1), (.proofReceived, .monthly, 1),
            (.cancelled, .monthly, 0), (.requested, .monthly, 0), (.accepted, nil, 0),
        ] {
            var order = sentOrder(to: contact.publicKey)
            (order.status, order.frequency) = (status, frequency)
            try orders.save([order])
            let ends = try await host.activeSubscriptionEnds(with: contact.publicKey)
            let name = frequency.map { "\($0)" } ?? "one-time"
            XCTAssertEqual(ends.count, expected, "One the contact pays: \(status), \(name)")
        }
    }

    func testASubscriptionANewAppDoesntShowYetKeepsItsContact() async throws {
        let contact = try key(3)
        var order = sentOrder(to: contact.publicKey)
        (order.status, order.frequency) = (.accepted, .monthly)
        try orders.save([order])
        await wallet.set(activity: [[]])
        let host = host(awaitsFirstRead: { true })
        let shown = try await host.subscriptions()
        XCTAssertEqual(shown.map(\.id), [])

        let ends = try await host.activeSubscriptionEnds(with: contact.publicKey)
        XCTAssertEqual(ends, [nil])
        let others = try await host.activeSubscriptionEnds(with: key(4).publicKey)
        XCTAssertEqual(others, [])
    }

    func testASubscriptionAcceptedWhileTheOthersAreReadKeepsItsContact() async throws {
        let contact = try key(3)
        var order = sentOrder(to: contact.publicKey)
        (order.status, order.frequency) = (.requested, .monthly)
        try orders.save([order])
        await wallet.holdRecurring()
        let host = host()

        let read = Task { try await host.activeSubscriptionEnds(with: contact.publicKey) }
        while await wallet.recurringReads == 0 {
            await Task.yield()
        }
        order.status = .accepted
        try orders.save([order])
        await wallet.releaseRecurring()

        let ends = try await read.value
        XCTAssertEqual(ends, [nil])
    }

    func testASubscriptionTheUserCantSeeKeepsNoContact() async throws {
        let contact = try key(3)
        var paid = recurring(status: .subscribed)
        paid.id = RequestId(payee: contact.bytes, requestHash: requestId.requestHash)
        // One another phone or a shop created has no order here.
        var sold = payee(3, hash: Data(repeating: 6, count: 32), status: .accepted, recurring: true)
        sold.payer = contact.bytes
        await wallet.set(activity: [[sold]])
        let host = host()
        let withoutOrder = try await host.activeSubscriptionEnds(with: contact.publicKey)
        XCTAssertEqual(withoutOrder, [])

        var order = sentOrder(to: contact.publicKey)
        (order.status, order.frequency) = (.accepted, .monthly)
        try orders.save([order])
        await wallet.set(recurring: [paid])
        await wallet.set(blocked: [contact.bytes])
        let shown = try await host.subscriptions()
        XCTAssertEqual(shown.map(\.id), [])
        let blocked = try await host.activeSubscriptionEnds(with: contact.publicKey)
        XCTAssertEqual(blocked, [])
    }

    // MARK: Deleting the profile

    /// As the deletion of the profile whose wallet `host` reads asks it.
    private static func requireDeletable(
        _ host: PaykitWalletRequests, endsSubscriptions: Bool = false, isOfRing: Bool = false, within limit: Duration = .seconds(20),
        flush: @escaping @Sendable () async -> Void = {}
    ) async throws {
        try await PaykitWalletService.requireDeletableProfile(
            endsSubscriptions: endsSubscriptions, within: limit,
            found: {
                try await PaykitWalletService.subscriptionsBeforeProfileDeletion(
                    isOpen: { true }, hasWallet: { true }, isOfRing: { isOfRing },
                    readNow: { try await host.readBeforeProfileDeletion(canEnd: $0, finishedRead: $1) }, wakeFeed: {}
                )
            },
            requests: host, flush: flush
        )
    }

    /// What refuses the deletion of the profile whose wallet `host` reads. Nothing of the profile goes.
    @MainActor
    private func refusedDeletion(
        _ host: PaykitWalletRequests, _ name: String = "", endsSubscriptions: Bool = false
    ) async throws -> Error? {
        let manager = PubkyProfileManager(
            profileDeleter: { _ in
                XCTFail("The profile stays \(name)")
                throw CancellationError()
            },
            requireDeletable: { try await Self.requireDeletable(host, endsSubscriptions: $0) }
        )
        manager.publicKey = "pubky" + String(repeating: "y", count: 52)
        manager.authState = .authenticated
        let session = try XCTUnwrap(manager.currentSession)
        do {
            try await manager.deleteProfile(endsSubscriptions: endsSubscriptions) { XCTFail("The contacts stay \(name)") }
            return nil
        } catch {
            XCTAssertEqual(manager.currentSession, session, name)
            return error
        }
    }

    /// Runs `body` while the profile is being deleted, which fails after it. The user left the profile's screen by then.
    @MainActor
    private func whileTheProfileIsDeleted(_ body: @escaping @Sendable () async -> Void) async {
        let defaults = UserDefaults.standard
        let previousDeletion = defaults.object(forKey: "pubky_profile_deletion")
        defer { defaults.set(previousDeletion, forKey: "pubky_profile_deletion") }
        let manager = PubkyProfileManager(profileDeleter: { _ in throw CancellationError() }, requireDeletable: { _ in await body() })
        manager.publicKey = "pubky" + String(repeating: "y", count: 52)
        manager.authState = .authenticated
        try? await manager.deleteProfile()
    }

    func testAPausedPhoneWithAnOldListDeletesNothing() async throws {
        await wallet.set(activity: [[]])
        let listed = try await host().runningSubscriptions()
        XCTAssertEqual(listed.subscriptions, [], "What it held before the other phone took over")

        // The read that finds it out still answers.
        for end in [PaykitFeedReadEnd.stopped, .complete, .accountGone] {
            await wallet.set(pause: nil)
            await wallet.set(readEnds: [end])
            await wallet.set(duringCatchUp: { [wallet] in await wallet?.set(pause: WalletPause(n: 2, seenAtMs: 1)) })
            let refusal = try await refusedDeletion(host(), "\(end)")
            XCTAssertEqual(refusal as? PaykitRequestsError, .walletPaused, "\(end)")
        }

        await wallet.set(catchUpError: WalletError.Recovery(failure: PaykitFakeFailure(code: "paused")))
        let refusal = try await refusedDeletion(host())
        XCTAssertTrue(refusal.map(PaykitWalletPause.isRefusal) == true, "Every later read is refused: \(String(describing: refusal))")
    }

    func testAProfileStaysWhileItsFeedIsntReadToTheEnd() async throws {
        await wallet.set(activity: [[]])
        for end in [PaykitFeedReadEnd.deferred, .stopped, .incomplete] {
            await wallet.set(readEnds: [end])
            let refusal = try await refusedDeletion(host(), "\(end)")
            XCTAssertEqual(refusal as? PaykitRequestsError, .walletUnavailable, "\(end)")
        }
        let reads = await wallet.calls.count
        XCTAssertEqual(reads, 3, "Each is read once")

        await wallet.set(readEnds: [.complete])
        let new = host(awaitsFirstRead: { true }, feedWasRead: { _ in throw PaykitRequestsError.walletUnavailable })
        let isUnkept = try await refusedDeletion(new)
        XCTAssertEqual(isUnkept as? PaykitRequestsError, .walletUnavailable, "What was sent doesn't show yet")
        await wallet.set(catchUpError: URLError(.notConnectedToInternet))
        let offline = try await refusedDeletion(host())
        XCTAssertTrue(offline is URLError, "\(String(describing: offline))")
    }

    /// While other calls wait, Paykit ends each read after one message, so the end can take more reads than a payment waits for.
    func testTheCheckBeforeADeletionReadsALongFeedToItsEnd() async throws {
        await wallet.set(activity: [[]])
        await wallet.set(readEnds: Array(repeating: .more, count: 30) + [.complete])

        let found = try await host().readBeforeProfileDeletion(canEnd: true)

        XCTAssertEqual(found.running.subscriptions, [])
        let long = await wallet.calls.count
        XCTAssertEqual(long, 31)

        // Only the wait for each read counts: three that each take more than a third of the limit get to the end.
        await wallet.set(readEnds: [.more, .more, .complete])
        await wallet.set(duringCatchUp: { try? await Task.sleep(for: .milliseconds(400)) })
        let host = host()
        func check() async throws -> PaykitBeforeProfileDeletion? {
            try await PaykitWalletService.subscriptionsBeforeProfileDeletion(
                isOpen: { true }, isOfRing: { false }, within: .seconds(1),
                readNow: { try await host.readBeforeProfileDeletion(canEnd: $0, finishedRead: $1) }, wakeFeed: {}
            )
        }
        let through = try await check()
        XCTAssertEqual(through?.running.subscriptions, [])

        // One read that never ends is waited for no longer than the limit, and nothing is read after it.
        await wallet.set(readEnds: [.more, .complete])
        let isAnswered = await holdReads()
        let before = await wallet.calls.count
        let start = ContinuousClock.now
        do {
            _ = try await check()
            XCTFail("The profile stays")
        } catch {
            XCTAssertEqual(error as? PaykitRequestsError, .walletUnavailable)
        }
        // The limit ends it, well before the 9 seconds without a sign of life would.
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(5))
        isAnswered.withLock { $0 = true }
        try await Task.sleep(for: .milliseconds(100))
        let reads = await wallet.calls.count - before
        XCTAssertEqual(reads, 1, "Nobody waits for more")
    }

    /// That read is as good as the feed's first, which may still wait for the screens.
    func testTheProfileOfANewAppIsJudgedByTheDeletionsOwnRead() async throws {
        let contact = try key(3)
        var order = sentOrder(to: contact.publicKey)
        (order.status, order.frequency) = (.accepted, .monthly)
        await wallet.set(activity: [[]])
        for sent in [[], [order]] {
            try orders.save(sent)
            let isAwaited = OSAllocatedUnfairLock(initialState: true)
            let host = host(awaitsFirstRead: { isAwaited.withLock { $0 } }, feedWasRead: { [wallet] read in
                XCTAssertTrue(read as AnyObject === wallet)
                isAwaited.withLock { $0 = false }
            })

            let found = try await host.readBeforeProfileDeletion(canEnd: true)

            XCTAssertEqual(found.running.subscriptions.count, sent.count)
            XCTAssertFalse(isAwaited.withLock { $0 })
        }
    }

    func testACheckNobodyWaitsForReadsNoFurther() async throws {
        await wallet.set(activity: [[]])
        for end in [PaykitFeedReadEnd.more, .complete] {
            await wallet.set(readEnds: [end])
            // Paykit's calls go on when their task is canceled.
            let isAnswered = await holdReads()
            let earlier = await wallet.calls.count
            let isKept = OSAllocatedUnfairLock(initialState: false)
            let host = host(awaitsFirstRead: { true }, feedWasRead: { _ in isKept.withLock { $0 = true } })

            let check = Task { try await host.readBeforeProfileDeletion(canEnd: true) }
            await eventually("the feed is read") { await self.wallet.calls.count > earlier }
            check.cancel()
            isAnswered.withLock { $0 = true }
            do {
                _ = try await check.value
                XCTFail("Expected no answer: \(end)")
            } catch is CancellationError {}

            try await Task.sleep(for: .milliseconds(50))
            let reads = await wallet.calls.count - earlier
            XCTAssertEqual(reads, 1, "A retry reads the same wallet: \(end)")
            XCTAssertFalse(isKept.withLock { $0 })
        }
    }

    /// Nothing ended yet, so the user can try again or disconnect soon.
    func testACheckWithoutAnAnswerKeepsTheProfileSoonAndReadsNoFurther() async throws {
        await wallet.set(activity: [[]])
        await wallet.set(readEnds: [.more])
        let isAnswered = await holdReads()
        let goesOn = OSAllocatedUnfairLock(initialState: false)
        let host = host(lastStoreWrite: { goesOn.withLock { $0 } ? .now : nil }, answerWait: .milliseconds(50))

        let refused = try await refusedDeletion(host)

        XCTAssertEqual(refused as? PaykitRequestsError, .walletUnavailable)
        isAnswered.withLock { $0 = true }
        try await Task.sleep(for: .milliseconds(50))
        let reads = await wallet.calls.count
        XCTAssertEqual(reads, 1, "Nobody waits for more")

        // Paykit goes on, and writes that down.
        goesOn.withLock { $0 = true }
        isAnswered.withLock { $0 = false }
        await wallet.set(readEnds: [.complete])
        let check = Task { try await host.readBeforeProfileDeletion(canEnd: true) }
        try await Task.sleep(for: .milliseconds(200))
        isAnswered.withLock { $0 = true }
        let found = try await check.value
        XCTAssertEqual(found.running.subscriptions, [])
    }

    func testASubscriptionTheOtherPhoneAcceptedKeepsTheProfile() async throws {
        var accepted = recurring(status: .subscribed)
        accepted.id = try RequestId(payee: key(3).bytes, requestHash: requestId.requestHash)
        await wallet.set(activity: [[]])
        await wallet.set(readEnds: [.more, .complete])
        // Only the end of the feed has it.
        await wallet.set(duringCatchUp: { [wallet, accepted] in
            guard let wallet, await wallet.calls.count == 2 else { return }
            await wallet.set(recurring: [accepted])
        })
        let listed = try await host().runningSubscriptions()
        XCTAssertEqual(listed.subscriptions, [], "What this phone held when it took over again")

        let refusal = try await refusedDeletion(host())

        XCTAssertEqual(refusal as? PaykitContactsError, .subscriptionsToEnd)
        let cancelled = await wallet.cancelledRequests
        XCTAssertEqual(cancelled, [], "The user wasn't told of it")
    }

    /// Its sheet closes before a slow server answers, and Paykit calls it open until then.
    func testASubscriptionTheUserIsAcceptingKeepsTheProfile() async throws {
        let wallet = try XCTUnwrap(wallet)
        let payee = try key(3).bytes
        let id = RequestId(payee: payee, requestHash: requestId.requestHash)
        let start = Date().paykitMs - 1000
        await wallet.set(activity: [[]])
        await wallet.set(recurring: [recurring(status: .open, payee: payee, startsAt: start)])
        let destinations = FakeDestinations([destination(PaykitBitcoin.lightningBolt11)], plans: plans)
        let (isAsked, isAnswered) = (OSAllocatedUnfairLock(initialState: false), OSAllocatedUnfairLock(initialState: false))
        await destinations.set(beforePeriod: {
            isAsked.withLock { $0 = true }
            for _ in 0 ..< 1000 where !isAnswered.withLock({ $0 }) {
                try? await Task.sleep(for: .milliseconds(10))
            }
        })
        let host = host(destinations: destinations)
        let acceptance = Task { try await host.acceptSubscription(id, isHoldShown: false) }
        await eventually("the first payment is looked up") { isAsked.withLock { $0 } }

        let refusal = try await refusedDeletion(host)

        XCTAssertEqual(refusal as? PaykitRequestsError, .walletUnavailable)
        isAnswered.withLock { $0 = true }
        guard case .sent = try await acceptance.value else { return XCTFail("It went out") }
        await wallet.set(recurring: [recurring(status: .subscribed, payee: payee, startsAt: start)])
        let later = try await refusedDeletion(host)
        XCTAssertEqual(later as? PaykitContactsError, .subscriptionsToEnd, "It runs, so the user is told of it")
        let cancelled = await wallet.cancelledRequests
        XCTAssertEqual(cancelled, [])
    }

    @MainActor
    func testNoSubscriptionIsAcceptedWhileTheProfileIsDeleted() async throws {
        let wallet = try XCTUnwrap(wallet)
        let payee = try key(3).bytes
        let id = RequestId(payee: payee, requestHash: requestId.requestHash)
        await wallet.set(recurring: [recurring(status: .open, payee: payee, startsAt: Date().paykitMs + dayMs)])
        let host = host()
        // The user left the profile's screen and subscribes elsewhere.
        let manager = PubkyProfileManager(
            profileDeleter: { _ in throw CancellationError() },
            requireDeletable: { _ in try await host.acceptSubscription(id, isHoldShown: false) }
        )
        manager.publicKey = "pubky" + String(repeating: "y", count: 52)
        manager.authState = .authenticated

        do {
            try await manager.deleteProfile()
            XCTFail("The profile stays")
        } catch {
            XCTAssertEqual(error as? PaykitRequestsError, .walletUnavailable)
        }
        var accepted = await wallet.accepted.count
        XCTAssertEqual(accepted, 0)
        guard case .sent = try await host.acceptSubscription(id, isHoldShown: false) else { return XCTFail("It went out") }
        accepted = await wallet.accepted.count
        XCTAssertEqual(accepted, 1, "The profile is still there")
    }

    @MainActor
    func testASubscriptionTheUserIsAcceptingKeepsItsContact() async throws {
        let wallet = try XCTUnwrap(wallet)
        let (contact, other) = try (key(3), key(4))
        let id = RequestId(payee: contact.bytes, requestHash: requestId.requestHash)
        let start = Date().paykitMs - 1000
        await wallet.set(recurring: [recurring(status: .open, payee: contact.bytes, startsAt: start)])
        let destinations = FakeDestinations([destination(PaykitBitcoin.lightningBolt11)], plans: plans)
        let isAsked = OSAllocatedUnfairLock(initialState: false)
        let (unanswered, answer) = AsyncStream<Void>.makeStream()
        await destinations.set(beforePeriod: {
            isAsked.withLock { $0 = true }
            for await _ in unanswered {}
        })
        let host = host(destinations: destinations)
        let acceptance = Task { try await host.acceptSubscription(id, isHoldShown: false) }
        await eventually("the first payment is looked up") { isAsked.withLock { $0 } }

        do {
            let ends = try await host.activeSubscriptionEnds(with: contact.publicKey)
            XCTFail("The contact would go, ends \(ends)")
        } catch {
            XCTAssertEqual(error as? PaykitRequestsError, .walletUnavailable)
        }
        let others = try await host.activeSubscriptionEnds(with: other.publicKey)
        XCTAssertEqual(others, [])

        answer.finish()
        guard case .sent = try await acceptance.value else { return XCTFail("It went out") }
        await wallet.set(recurring: [recurring(status: .subscribed, payee: contact.bytes, startsAt: start)])
        let ends = try await host.activeSubscriptionEnds(with: contact.publicKey)
        XCTAssertEqual(ends, [nil], "It runs, so the user is told of it")
    }

    func testNoSubscriptionIsAcceptedWhileItsContactIsDeleted() async throws {
        let wallet = try XCTUnwrap(wallet)
        let contact = try key(3)
        let id = RequestId(payee: contact.bytes, requestHash: requestId.requestHash)
        await wallet.set(recurring: [recurring(status: .open, payee: contact.bytes, startsAt: Date().paykitMs + dayMs)])
        let automatic = PaykitAutomaticPayments(wallet: { nil }, file: automaticFile)
        let host = host(automaticPayments: automatic)

        automatic.noteLeaving(contact.bytes, isUnderWay: true)
        do {
            _ = try await host.acceptSubscription(id, isHoldShown: false)
            XCTFail("The contact goes")
        } catch {
            XCTAssertEqual(error as? PaykitRequestsError, .walletUnavailable)
        }
        var accepted = await wallet.accepted.count
        XCTAssertEqual(accepted, 0)

        automatic.noteLeaving(contact.bytes, isUnderWay: false)
        guard case .sent = try await host.acceptSubscription(id, isHoldShown: false) else { return XCTFail("It went out") }
        accepted = await wallet.accepted.count
        XCTAssertEqual(accepted, 1, "The contact is still there")
    }

    /// Paykit keeps a removal that got no answer, and sends it by itself later.
    func testNoSubscriptionIsAcceptedWhileTheRemovalOfItsContactIsUnsent() async throws {
        let wallet = try XCTUnwrap(wallet)
        let contact = try key(3)
        let id = RequestId(payee: contact.bytes, requestHash: requestId.requestHash)
        await wallet.set(recurring: [recurring(status: .open, payee: contact.bytes, startsAt: Date().paykitMs + dayMs)])
        await wallet.set(kept: [contact.bytes])
        await wallet.set(removalError: .OutcomeUnknown(failure: PaykitFakeFailure(code: "transport_no_answer")))
        let automatic = PaykitAutomaticPayments(wallet: { nil }, file: automaticFile, isListedDeleted: { $0 == contact.bytes })
        let host = host(automaticPayments: automatic)
        let contacts = PaykitWalletContacts(
            wallet: { wallet }, subscriptionEnds: { _ in [] }, denyListChanged: {},
            contactGone: { try automatic.noteGone($0, isUnsent: $1) }, contactKept: { automatic.noteKept($0) },
            contactsRead: { automatic.noteContacts($0) }, requestsLeft: { _ in }
        )
        do {
            try await contacts.removeContact(publicKey: contact.publicKey)
            XCTFail("It got no answer")
        } catch {}

        do {
            _ = try await host.acceptSubscription(id, isHoldShown: false)
            XCTFail("The contact goes")
        } catch {
            XCTAssertEqual(error as? PaykitRequestsError, .walletUnavailable)
        }
        var accepted = await wallet.accepted.count
        XCTAssertEqual(accepted, 0)

        // The wallet lists its contacts again, without this one.
        automatic.noteContacts([])
        guard case .sent = try await host.acceptSubscription(id, isHoldShown: false) else { return XCTFail("It went out") }
        accepted = await wallet.accepted.count
        XCTAssertEqual(accepted, 1, "The removal is long done")
    }

    /// Also one that a payment screen told as sent by then.
    @MainActor
    func testAPaymentThatPaykitHasntAnsweredKeepsTheProfile() async throws {
        let contact = try key(3)
        for isRequest in [true, false] {
            let name = isRequest ? "a one-time request" : "a contact"
            wallet = FakeWallet(plans: plans, orders: orders)
            let wallet = try XCTUnwrap(wallet)
            await wallet.set(activity: [[]])
            await wallet.set(recurring: [recurring(status: .subscribed, payee: contact.bytes, startsAt: Date().paykitMs - 1000)])
            await wallet.set(payResult: PaymentResult(decision: .outcome(outcome: .pending(attemptId: "a1")), publicFailures: []))
            let destinations = FakeDestinations([destination("btc-regtest-p2wpkh")], plans: plans)
            let isAsked = OSAllocatedUnfairLock(initialState: false)
            let (unanswered, answer) = AsyncStream<Void>.makeStream()
            let wait: @Sendable () async -> Void = {
                isAsked.withLock { $0 = true }
                for await _ in unanswered {}
            }
            await wallet.set(beforePaying: wait)
            await destinations.set(beforeFirstAnswer: wait)
            let host = host(destinations: destinations, canPayWithoutRequest: true)
            let plan = try await reviewedPlan(contact, host)
            let payment = Task {
                isRequest ? try await host.pay(self.requestId, plan: self.lightningPlan) : try await host.payContact(contact.publicKey, plan: plan)
            }
            await eventually("Paykit is asked to pay \(name)") { isAsked.withLock { $0 } }

            let refusal = try await refusedDeletion(host, name, endsSubscriptions: true)

            XCTAssertEqual(refusal as? PaykitRequestsError, .walletUnavailable, name)
            let cancelled = await wallet.cancelledRequests
            XCTAssertEqual(cancelled, [], "Nothing ends for \(name)")
            answer.finish()
            let result = try await payment.value.result
            XCTAssertEqual(result, .outcome(.pending(attemptId: "a1")), name)
            let later = try await refusedDeletion(host, name)
            XCTAssertEqual(later as? PaykitContactsError, .subscriptionsToEnd, "\(name) only waits for its confirmation")
        }
    }

    /// Also once its subscription no longer runs, or runs where only Pubky Ring could end it.
    func testAPaymentOfABillingPeriodThatPaykitHasntAnsweredKeepsTheProfile() async throws {
        let contact = try key(3)
        let unclear = PaykitContactsError.activeSubscription(endsAt: nil)
        let cases: [(name: String, isOfRing: Bool, later: PaykitContactsError?, change: (inout RecurringRequest) -> Void)] = [
            ("running", false, unclear, { _ in }),
            ("canceled by its payee", false, nil, { ($0.status, $0.stoppedBy) = (.cancelled, .payee) }),
            ("past its end date", false, nil, { $0.recurrence.endsAt = Date().paykitMs - 1 }),
            ("with a blocked contact", true, nil, { $0.status = .blocked }),
            ("whose cancel isn't recorded", true, nil, { $0.status = .cancelled }),
        ]
        for (name, isOfRing, expected, change) in cases {
            wallet = FakeWallet(plans: plans, orders: orders)
            let wallet = try XCTUnwrap(wallet)
            await wallet.set(activity: [[]])
            var subscription = recurring(status: .subscribed, payee: contact.bytes, startsAt: Date().paykitMs - dayMs / 2)
            await wallet.set(recurring: [subscription])
            await wallet.set(payResult: PaymentResult(decision: .outcome(outcome: .pending(attemptId: "a1")), publicFailures: []))
            let isAsked = OSAllocatedUnfairLock(initialState: false)
            let (unanswered, answer) = AsyncStream<Void>.makeStream()
            await wallet.set(beforePaying: {
                isAsked.withLock { $0 = true }
                for await _ in unanswered {}
            })
            let host = host()
            let due = try await host.incomingRequests()
            let request = try XCTUnwrap(due.first { $0.period != nil }, name)
            let payment = Task { try await host.pay(request, plan: self.lightningPlan) }
            await eventually("Paykit is asked to pay one \(name)") { isAsked.withLock { $0 } }
            change(&subscription)
            await wallet.set(recurring: [subscription])
            PaykitWalletReads.shared.expire()

            let error = await refusal { try await Self.requireDeletable(host, endsSubscriptions: true, isOfRing: isOfRing) }

            XCTAssertEqual(error as? PaykitRequestsError, .walletUnavailable, "\(name): \(String(describing: error))")
            let cancelled = await wallet.cancelledRequests
            XCTAssertEqual(cancelled, [], "Nothing ends for one \(name)")
            answer.finish()
            let result = try await payment.value.result
            XCTAssertEqual(result, .outcome(.pending(attemptId: "a1")), name)
            let later = await refusal { try await Self.requireDeletable(host, endsSubscriptions: true, isOfRing: isOfRing) }
            XCTAssertEqual(later.map { "\($0)" }, expected.map { "\($0)" }, "The deletion goes on once it is answered: \(name)")
        }
    }

    @MainActor
    func testNoPaymentStartsWhileTheProfileIsDeleted() async throws {
        let wallet = try XCTUnwrap(wallet)
        let contact = try key(3)
        let request = oneTime(payee: contact.bytes)
        await wallet.set(requests: [request])
        await wallet.set(recurring: [recurring(status: .subscribed, payee: contact.bytes, startsAt: Date().paykitMs - dayMs / 2)])
        let lightning = destination(PaykitBitcoin.lightningBolt11)
        let destinations = FakeDestinations([lightning], plans: plans)
        let host = host(destinations: destinations, canPayWithoutRequest: true)
        let due = try await host.incomingRequests()
        XCTAssertEqual(due.compactMap(\.period).count, 1)
        XCTAssertEqual(due.count, 2)
        let plan = PaykitPaymentPlan(rail: .lightning, amountSats: 1500, destination: lightning)
        let contactPlan = try await reviewedPlan(contact, host)
        let refusals = OSAllocatedUnfairLock<[String]>(initialState: [])
        await whileTheProfileIsDeleted {
            for request in due {
                do {
                    _ = try await host.pay(request, plan: plan)
                } catch {
                    refusals.withLock { $0.append(sendFailureMessage(for: error)) }
                }
            }
            XCTAssertEqual(host.paymentsNeverMade, Set(due.map(\.id)), "The list shows them as before, also while it can't be read")
            do {
                _ = try await host.payContact(contact.publicKey, plan: contactPlan)
            } catch {
                refusals.withLock { $0.append(sendFailureMessage(for: error)) }
            }
            let automatic = try? await host.payAutomatically(request, allowance: Data([1]), sats: 1500, isDue: { true })
            XCTAssertNil(automatic, "It waits")
            XCTAssertEqual(host.paymentsNeverMade, Set(due.map(\.id)), "Nor does it show as being paid")
        }

        XCTAssertEqual(
            refusals.withLock { $0 },
            [t("wallet__payment_request_refused"), t("wallet__payment_request_refused"), t("wallet__contact_pay_refused")]
        )
        let asked = await wallet.payCalls.count + wallet.periodCalls.count + wallet.allowancePayCalls.count + destinations.paid.count
        XCTAssertEqual(asked, 0, "Paykit isn't asked to pay")
        XCTAssertTrue(plans.isIdle)
        XCTAssertNil(host.contactHold(contact.publicKey))
        XCTAssertEqual(host.requestsBeingPaid, [])

        _ = try await host.pay(request.id, plan: plan)

        let paid = await wallet.payCalls.count
        XCTAssertEqual(paid, 1, "The profile is still there")
    }

    @MainActor
    func testARequestRefusedWhileTheProfileIsDeletedIsNotPaidAutomaticallyLater() async throws {
        let wallet = try XCTUnwrap(wallet)
        let payee = try key(5).bytes
        var request = oneTime(payee: payee)
        request.manualOnly = false
        await wallet.set(requests: [])
        await wallet.set(allowances: [allowance(from: payee)])
        let (host, automatic) = app()
        await automatic.afterReceive(wallet, isReconciled: true).value
        await wallet.set(requests: [request])
        let (id, plan) = (request.id, lightningPlan)

        await whileTheProfileIsDeleted {
            do {
                _ = try await host.pay(id, plan: plan)
                XCTFail("The profile goes")
            } catch {
                XCTAssertEqual(sendFailureMessage(for: error), t("wallet__payment_request_refused"))
            }
        }
        await automatic.afterReceive(wallet, isReconciled: true).value

        let calls = await wallet.allowancePayCalls.count
        XCTAssertEqual(calls, 0, "The user was told that nothing was sent")
        let listed = try await host.incomingRequests()
        XCTAssertEqual(listed.map(\.status), [.payable], "The user can pay it again")
        XCTAssertEqual(listed.map(\.awaitsAutomaticPayment), [false])
    }

    /// The payment method can be done long before Paykit is.
    @MainActor
    func testAPaymentToldAsSentKeepsTheProfileUntilPaykitAnswers() async throws {
        let contact = try key(3)
        let plans = try XCTUnwrap(plans)
        for isRequest in [true, false] {
            let name = isRequest ? "a one-time request" : "a contact"
            (ledger, effects, wallet) = (PaykitMemoryLedger(), FakeEffects(), FakeWallet(plans: plans, orders: orders))
            let wallet = try XCTUnwrap(wallet)
            await wallet.set(activity: [[]])
            await wallet.set(recurring: [recurring(status: .subscribed, payee: contact.bytes, startsAt: Date().paykitMs - 1000)])
            await wallet.set(payResult: PaymentResult(decision: .outcome(outcome: .pending(attemptId: "a1")), publicFailures: []))
            let isPaying = OSAllocatedUnfairLock(initialState: false)
            let (unanswered, answer) = AsyncStream<Void>.makeStream()
            // Only the payment waits, the wallet's reads go on.
            let begin: @Sendable () async -> Void = {
                plans.began(attemptId: "a1")
                isPaying.withLock { $0 = true }
                for await _ in unanswered {}
            }
            await wallet.set(beforePaying: begin)
            let destinations = FakeDestinations([destination("btc-regtest-p2wpkh")], plans: plans)
            await destinations.set(beforeFirstAnswer: begin)
            let journal = PaykitMethodJournal(store: PaykitMemoryJournalStore([openAttempt]))
            let host = host(destinations: destinations, canPayWithoutRequest: true, journal: journal)
            let plan = try await reviewedPlan(contact, host)
            var sent: PaykitPayment?
            let payment = Task {
                sent = isRequest
                    ? try await host.pay(self.requestId, plan: self.lightningPlan)
                    : try await host.payContact(contact.publicKey, plan: plan)
            }
            await eventually("Paykit pays \(name)") { isPaying.withLock { $0 } }

            try journal.update("a1") { $0.state = .paid }
            await eventually("\(name) is told as sent") { sent != nil }
            let refusal = try await refusedDeletion(host, name, endsSubscriptions: true)

            XCTAssertEqual(refusal as? PaykitRequestsError, .walletUnavailable, name)
            let cancelled = await wallet.cancelledRequests
            XCTAssertEqual(cancelled, [], "Nothing ends for \(name)")
            answer.finish()
            try await payment.value
            await host.ordersSettled()
            let later = try await refusedDeletion(host, name)
            XCTAssertEqual(later as? PaykitContactsError, .subscriptionsToEnd, name)
        }
    }

    func testASubscriptionAContactJustAcceptedKeepsTheProfile() async throws {
        let contact = try key(3)
        var order = sentOrder(to: contact.publicKey)
        (order.requestHash, order.frequency) = (Data(repeating: 6, count: 32), .monthly)
        var sold = payee(3, hash: order.requestHash, status: .accepted, recurring: true)
        sold.payer = contact.bytes
        sold.amount = PaykitBitcoin.amount(sats: 1500)
        sold.recurrence = SubscriptionFrequency.monthly.recurrence(startingAt: Date())
        await wallet.set(activity: [[sold]])

        // The second was created on the other phone.
        for saved in [[order], []] {
            try orders.save(saved)
            let listed = try await host().runningSubscriptions()
            XCTAssertEqual(listed.subscriptions, [], "Before its records were followed")

            let refusal = try await refusedDeletion(host())

            XCTAssertEqual(refusal as? PaykitContactsError, .subscriptionsToEnd, "\(saved.count)")
        }
    }

    func testASubscriptionWhoseSendIsUnclearIsDecidedByTheDeletionsReadOrKeepsTheProfile() async throws {
        let contact = try key(3)
        var order = sentOrder(to: contact.publicKey)
        (order.status, order.frequency) = (.sending, .monthly)
        var sold = payee(3, hash: Data(repeating: 6, count: 32), status: .accepted, recurring: true)
        sold.payer = contact.bytes
        sold.amount = order.price.wire
        sold.paymentReference = PaykitPaymentReference.make(note: order.note, orderId: order.id)
        sold.recurrence = SubscriptionFrequency.monthly.recurrence(startingAt: order.createdAt)

        for (records, leftOut, isKept) in [([sold], 0, true), ([], 1, true), ([], 0, false)] as [([PayeeRequest], UInt64, Bool)] {
            let name = "records: \(records.count), left out: \(leftOut)"
            try orders.save([order])
            await wallet.set(activity: [records])
            await wallet.set(leftOut: leftOut)
            // Another read wouldn't get to the end.
            await wallet.set(readEnds: [.complete, .incomplete])
            let earlier = await wallet.calls.filter { $0 == "receive" }.count

            if isKept {
                let refusal = try await refusedDeletion(host(), name)
                if records.isEmpty {
                    XCTAssertEqual(refusal as? PaykitRequestsError, .walletUnavailable, name)
                } else {
                    XCTAssertEqual(refusal as? PaykitContactsError, .subscriptionsToEnd, name)
                }
            } else {
                let found = try await host().readBeforeProfileDeletion(canEnd: true)
                XCTAssertEqual(found.running.subscriptions, [], "It never went out")
            }
            let reads = await wallet.calls.filter { $0 == "receive" }.count - earlier
            XCTAssertEqual(reads, 1, name)
        }
    }

    func testWithoutASubscriptionAtTheEndOfTheFeedAProfileCanGo() async throws {
        var cancelled = recurring(status: .cancelled)
        cancelled.stoppedBy = .payer
        cancelled.id = try RequestId(payee: key(3).bytes, requestHash: requestId.requestHash)
        var running = cancelled
        running.status = .subscribed
        await wallet.set(activity: [[]])
        await wallet.set(recurring: [running])
        await wallet.set(duringCatchUp: { [wallet, cancelled] in await wallet?.set(recurring: [cancelled]) })

        try await Self.requireDeletable(host())

        let canceledHere = await wallet.cancelledRequests
        XCTAssertEqual(canceledHere, [], "The other phone canceled it")
    }

    /// No read gets further there, so what the wallet holds is all there is.
    func testAnAccountThatIsGoneIsJudgedByWhatTheWalletHolds() async throws {
        var running = recurring(status: .subscribed)
        running.id = try RequestId(payee: key(3).bytes, requestHash: requestId.requestHash)
        await wallet.set(activity: [[]])
        await wallet.set(readEnds: [.accountGone])
        for held in [[], [running]] {
            await wallet.set(recurring: held)
            let found = try await host().readBeforeProfileDeletion(canEnd: true)
            XCTAssertEqual(found.running.subscriptions.count, held.count)
            XCTAssertFalse(found.canEnd, "Its server records nothing any more")
        }

        // Nor does a cancel that Paykit kept go out there.
        await wallet.set(recurring: [])
        var cancelled = try createdSubscription(5, .cancelled)
        cancelled.isCancelKept = true
        try orders.save([cancelled])
        try await Self.requireDeletable(host(), flush: { XCTFail("Nothing is on its way") })
    }

    // MARK: Ending the subscriptions of a profile

    private func paidSubscription(_ seed: UInt8, _ status: RecurringRequestStatus = .subscribed) throws -> RecurringRequest {
        var request = recurring(status: status)
        request.id = try RequestId(payee: key(seed).bytes, requestHash: Data(repeating: seed, count: 32))
        return request
    }

    private func createdSubscription(_ seed: UInt8, _ status: PaykitSentRequest.Status = .accepted) throws -> PaykitSentRequest {
        var order = try sentOrder(to: key(seed).publicKey)
        (order.status, order.frequency) = (status, .monthly)
        (order.requestHash, order.record) = (Data(repeating: seed, count: 32), Data([seed]))
        return order
    }

    /// The wallet records each cancel, and each message is named after the record it is about.
    private func recordCancels(_ before: @escaping @Sendable (Data) async throws -> Void = { _ in }) async {
        await wallet.set(activity: [[]])
        await wallet.set(onCancel: { [wallet] cancelled in
            try await before(cancelled)
            await wallet?.recordCancel(of: cancelled)
            return "message \(cancelled.hex)"
        })
    }

    private func message(_ seed: UInt8) -> String {
        "message \(Data([seed]).hex)"
    }

    private func running(_ host: PaykitWalletRequests) async throws -> [PaykitSubscription.ID] {
        try await host.runningSubscriptions().subscriptions.map(\.id)
    }

    private func refusal(_ check: () async throws -> Void) async -> Error? {
        do {
            try await check()
            return nil
        } catch {
            return error
        }
    }

    func testASubscriptionTheUserPaysRunsUntilItsEndIsRecordedAlsoWithABlockedPayee() async throws {
        await wallet.set(activity: [[]])
        let end = Date(paykitMs: Date().paykitMs + 30 * dayMs)
        let base = try paidSubscription(3)
        func changed(_ change: (inout RecurringRequest) -> Void) -> RecurringRequest {
            var request = base
            change(&request)
            return request
        }
        let runs = PaykitRunningSubscription(id: .incoming(base.id))
        let hidden = PaykitRunningSubscription(id: .incoming(base.id), isShown: false)
        let cancelled = changed { $0.status = .cancelled }
        let cases: [(RecurringRequest, PaykitRunningSubscription?)] = try [
            (base, runs), (changed { $0.status = .held }, runs), (changed { $0.status = .divergent }, runs),
            (changed { $0.recurrence.endsAt = end.paykitMs }, PaykitRunningSubscription(id: runs.id, endsAt: end)),
            // Paykit goes by the server's time, so it can list one as ended while this phone's clock isn't there yet.
            (changed { ($0.status, $0.recurrence.endsAt) = (.ended, end.paykitMs) }, nil),
            (changed {
                ($0.status, $0.recurrence.endsAt) = (.ended, end.paykitMs)
                $0.periods = recurring(status: .subscribed, unpaidPeriods: [day(0)]).periods
            }, PaykitRunningSubscription(id: runs.id, endsAt: end, mayBePaid: true)),
            (changed { $0.periods = recurring(status: .subscribed, unpaidPeriods: [day(0)]).periods },
             PaykitRunningSubscription(id: runs.id, mayBePaid: true)),
            // It goes on while its payee is blocked, which Paykit says of a proposal too.
            (changed { $0.status = .blocked }, hidden),
            (changed { ($0.status, $0.recurrence.endsAt) = (.blocked, end.paykitMs) },
             PaykitRunningSubscription(id: runs.id, endsAt: end, isShown: false)),
            (changed { ($0.status, $0.periods) = (.blocked, recurring(status: .subscribed, unpaidPeriods: [day(0)]).periods) },
             PaykitRunningSubscription(id: runs.id, isShown: false, mayBePaid: true)),
            (changed { ($0.status, $0.acceptanceCreatedAtMs) = (.blocked, nil) }, nil),
            (changed { ($0.status, $0.recurrence.endsAt) = (.blocked, 1) }, nil),
            // Until it is recorded, another app of the user can still pay it.
            (cancelled, hidden),
            (changed { ($0.status, $0.stoppedBy) = (.cancelled, .payer) }, nil), (changed { ($0.status, $0.stoppedBy) = (.cancelled, .payee) }, nil),
            // Nor did the user subscribe to a proposal whose decline isn't recorded.
            (changed { ($0.status, $0.acceptanceCreatedAtMs) = (.cancelled, nil) }, nil),
            (changed { ($0.status, $0.acceptanceCreatedAtMs) = (.open, nil) }, nil), (paidSubscription(3, .rejected), nil),
            (changed { $0.recurrence.endsAt = 1 }, nil),
            // The Subscriptions screen can't show it.
            (changed { $0.amount = Amount(asset: "doge", value: "1") }, nil),
        ]
        let host = host()
        for (index, (request, expected)) in cases.enumerated() {
            await wallet.set(recurring: [request])
            let found = try await host.runningSubscriptions()
            XCTAssertEqual(found.subscriptions, expected.map { [$0] } ?? [], "\(index): \(request.status)")
            XCTAssertTrue(found.isWhole)
        }

        await wallet.set(recurring: [base])
        await wallet.set(blocked: [base.id.payee])
        let blocked = try await host.runningSubscriptions()
        XCTAssertEqual(blocked.subscriptions, [hidden])
    }

    func testAPaymentOfARunningSubscriptionMayHaveGoneOutUntilItsPeriodIsShownAsPaid() async throws {
        let wallet = try XCTUnwrap(wallet)
        await wallet.set(activity: [[]])
        let (host, payee) = try (host(), key(3).bytes)
        let start = Date().paykitMs - dayMs - dayMs / 2
        func period(_ number: UInt64) -> BillingPeriod {
            BillingPeriod(startsAt: start + number * dayMs, endsAt: start + (number + 1) * dayMs)
        }
        func mayBePaid(paid: [UInt64], unclear: [UInt64] = []) async throws -> Bool? {
            await wallet.set(recurring: [recurring(
                status: .subscribed, payee: payee, startsAt: start, paidPeriods: paid.map(period), unpaidPeriods: unclear.map(period)
            )])
            return try await host.runningSubscriptions().subscriptions.first?.mayBePaid
        }
        let isUnpaid = try await mayBePaid(paid: [0])
        XCTAssertEqual(isUnpaid, false)

        let requests = try await host.incomingRequests()
        let request = try XCTUnwrap(requests.first { $0.period == period(1) })
        XCTAssertEqual(request.status, .payable)
        let outcome = PaymentOutcome.paid(attemptId: "a1", proofMessageId: nil)
        await wallet.set(payResult: PaymentResult(decision: .outcome(outcome: outcome), publicFailures: []))
        await wallet.holdPay()
        let payment = Task { try await host.pay(request, plan: self.lightningPlan) }
        await eventually("Paykit pays") { await wallet.isPaying }
        let underWay = await refusal { _ = try await mayBePaid(paid: [0]) }
        XCTAssertEqual(underWay as? PaykitRequestsError, .walletUnavailable)

        await wallet.endPay()
        _ = try await payment.value
        let isSentOut = try await mayBePaid(paid: [0])
        XCTAssertEqual(isSentOut, true)
        let isPaid = try await mayBePaid(paid: [0, 1])
        XCTAssertEqual(isPaid, false)
        let isAnotherUnclear = try await mayBePaid(paid: [0, 1], unclear: [2])
        XCTAssertEqual(isAnotherUnclear, true)
    }

    func testASubscriptionTheUserCreatedRunsUntilItIsCanceledAlsoWithABlockedPayer() async throws {
        await wallet.set(activity: [[]])
        let order = try createdSubscription(3)
        var oneTime = try createdSubscription(4)
        oneTime.frequency = nil
        try orders.save([order, oneTime, createdSubscription(5, .requested), createdSubscription(6, .cancelled)])
        let host = host()
        let found = try await host.runningSubscriptions()
        XCTAssertEqual(found.subscriptions, [PaykitRunningSubscription(id: .sent(order.id))])

        try await wallet.set(blocked: [key(3).bytes])
        let blocked = try await host.runningSubscriptions()
        XCTAssertEqual(blocked.subscriptions, [PaykitRunningSubscription(id: .sent(order.id), isShown: false)])

        try await host.cancelSentRequest(order.id)
        let none = try await running(host)
        XCTAssertEqual(none, [])
    }

    func testARecordThatCantBeOpenedKeepsAProfileOnlyWhileASubscriptionHasToEnd() async throws {
        await recordCancels()
        let host = host()
        for (paid, sent) in [(1, 0), (0, 1)] as [(UInt64, UInt64)] {
            await wallet.set(recurring: [])
            await wallet.set(requestsLeftOut: paid)
            await wallet.set(leftOut: sent)
            PaykitWalletReads.shared.expire()
            let found = try await host.runningSubscriptions()
            XCTAssertFalse(found.isWhole)
            try await Self.requireDeletable(host, endsSubscriptions: true)

            try await wallet.set(recurring: [paidSubscription(3)])
            let error = await refusal { try await Self.requireDeletable(host, endsSubscriptions: true) }
            XCTAssertEqual(error as? PaykitContactsError, .activeSubscription(endsAt: nil), "It can be of one more")
        }
        let cancelled = await wallet.cancelledRequests
        XCTAssertEqual(cancelled, [])
    }

    func testDeletingAProfileEndsTheSubscriptionsOfBothSidesAlsoThoseWithABlockedContact() async throws {
        await recordCancels()
        let wallet = try XCTUnwrap(wallet)
        let (paid, created) = try ([paidSubscription(3), paidSubscription(4, .blocked)], [createdSubscription(5), createdSubscription(6)])
        await wallet.set(recurring: paid)
        try orders.save(created)
        try await wallet.set(blocked: [key(4).bytes, key(6).bytes])
        for seed: UInt8 in [5, 6] {
            await wallet.set(delivery: .accepted(acceptedAtMs: 1), for: message(seed))
        }
        let host = host()
        let isAnnounced = await PaykitWalletService.hasSubscriptionsToEnd(isOfRing: { false }, requests: host)
        XCTAssertTrue(isAnnounced)

        let isUntold = await refusal { try await Self.requireDeletable(host) }
        XCTAssertEqual(isUntold as? PaykitContactsError, .subscriptionsToEnd)
        let untouched = await (wallet.cancelledRequests.count, wallet.cancelledRecords.count)
        XCTAssertEqual(untouched.0 + untouched.1, 0)

        try await Self.requireDeletable(host, endsSubscriptions: true, flush: { XCTFail("Every message arrived") })

        let requests = await wallet.cancelledRequests
        XCTAssertEqual(Set(requests), Set(paid.map(\.id)))
        let records = await wallet.cancelledRecords
        XCTAssertEqual(Set(records), [Data([5]), Data([6])])
        XCTAssertEqual(orders.saved.map(\.cancelMsgId), [message(5), message(6)])
        let left = try await running(host)
        XCTAssertEqual(left, [])
        let isAsked = await PaykitWalletService.hasSubscriptionsToEnd(isOfRing: { false }, requests: host)
        XCTAssertFalse(isAsked)
    }

    func testNothingEndsWhileOneSubscriptionCantEndHere() async throws {
        await recordCancels()
        let wallet = try XCTUnwrap(wallet)
        let end = Date(paykitMs: Date().paykitMs + 30 * dayMs)
        var (fixed, later, unclear) = try (paidSubscription(3), paidSubscription(4), paidSubscription(5))
        fixed.recurrence.endsAt = end.paykitMs
        later.recurrence.endsAt = end.paykitMs + dayMs
        unclear.periods = recurring(status: .subscribed, unpaidPeriods: [day(0)]).periods
        let open = try paidSubscription(6)
        let host = host()
        // The end date says when the profile can go only where each has one.
        let cases: [(name: String, [RecurringRequest], isOfRing: Bool, Date?)] = [
            ("fixed end", [fixed], false, end), ("two fixed ends", [fixed, later], false, end.addingTimeInterval(24 * 60 * 60)),
            ("one of two", [open, fixed], false, nil), ("may be paid", [open, unclear], false, nil), ("of Pubky Ring", [open], true, nil),
        ]
        for (name, subscriptions, isOfRing, endsAt) in cases {
            await wallet.set(recurring: subscriptions)
            let isAnnounced = await PaykitWalletService.hasSubscriptionsToEnd(isOfRing: { isOfRing }, requests: host)
            XCTAssertFalse(isAnnounced, name)
            for endsSubscriptions in [true, false] {
                let error = await refusal { try await Self.requireDeletable(host, endsSubscriptions: endsSubscriptions, isOfRing: isOfRing) }
                XCTAssertEqual(error as? PaykitContactsError, .activeSubscription(endsAt: endsAt), name)
            }
        }

        // No screen shows one with a blocked contact, but it goes on all the same.
        await wallet.set(blocked: [fixed.id.payee, unclear.id.payee])
        (fixed.status, unclear.status) = (.blocked, .blocked)
        for (subscriptions, endsAt) in [([fixed], end), ([open, fixed], nil), ([open, unclear], nil)] as [([RecurringRequest], Date?)] {
            await wallet.set(recurring: subscriptions)
            let error = await refusal { try await Self.requireDeletable(host, endsSubscriptions: true) }
            XCTAssertEqual(error as? PaykitContactsError, .activeSubscription(endsAt: endsAt), "\(subscriptions.count)")
        }
        // Where none can end, it keeps no profile, as the user couldn't see why.
        await wallet.set(recurring: [fixed, unclear])
        try await Self.requireDeletable(host, endsSubscriptions: true, isOfRing: true)

        let cancelled = await wallet.cancelledRequests
        XCTAssertEqual(cancelled, [])
    }

    func testAProfileStaysWhenOneSubscriptionFailsToEndAndTheOthersStayEnded() async throws {
        let wallet = try XCTUnwrap(wallet)
        let (failing, other) = try (paidSubscription(3), paidSubscription(4))
        let failure = OSAllocatedUnfairLock<WalletError?>(initialState: .RetryLater(failure: PaykitFakeFailure(code: "transport")))
        await recordCancels { hash in
            if hash == failing.id.requestHash, let failure = failure.withLock({ $0 }) {
                throw failure
            }
        }
        await wallet.set(recurring: [failing, other])
        let host = host()

        // One that Paykit keeps to record it later says as little.
        for error in [nil, WalletError.OutcomeUnknown(failure: PaykitFakeFailure(code: "outcome_unknown", keptBatch: Data([1])))] {
            if let error {
                failure.withLock { $0 = error }
            }
            let refused = await refusal { try await Self.requireDeletable(host, endsSubscriptions: true) }
            XCTAssertEqual(refused as? PaykitContactsError, .activeSubscription(endsAt: nil))
            let left = try await running(host)
            XCTAssertEqual(left, [.incoming(failing.id)])
        }

        failure.withLock { $0 = nil }
        try await Self.requireDeletable(host, endsSubscriptions: true)
        let cancelled = await wallet.cancelledRequests
        XCTAssertEqual(cancelled.filter { $0 == other.id }.count, 1)
    }

    /// The user's own cancel counts as kept then. Nothing of it was.
    func testAnEndThatWaitsBehindSomethingKeptKeepsTheProfile() async throws {
        let wallet = try XCTUnwrap(wallet)
        try await wallet.set(recurring: [paidSubscription(3)])
        try orders.save([createdSubscription(5)])
        let behind = WalletError.NotSent(failure: PaykitFakeFailure.behindKept(code: "transport_no_answer"))
        await wallet.set(cancelError: behind)
        await wallet.set(cancelSentError: behind)
        let host = host()
        let subscriptions = try await host.runningSubscriptions().subscriptions
        XCTAssertEqual(subscriptions.count, 2)

        for subscription in subscriptions {
            let error = await refusal { _ = try await host.end(subscription) }
            guard case .NotSent = error as? WalletError else { return XCTFail("\(subscription.id): \(String(describing: error))") }
        }
        let refused = await refusal { try await Self.requireDeletable(host, endsSubscriptions: true) }
        XCTAssertEqual(refused as? PaykitContactsError, .activeSubscription(endsAt: nil))
    }

    func testAnEndWithoutAnAnswerKeepsAProfileInTimeAndGoesOnAlsoWhenNobodyWaits() async throws {
        let wallet = try XCTUnwrap(wallet)
        for isCutOff in [false, true] {
            let isAnswered = OSAllocatedUnfairLock(initialState: false)
            await recordCancels { _ in
                while !isAnswered.withLock({ $0 }) {
                    try await Task.sleep(for: .milliseconds(5))
                }
            }
            try await wallet.set(recurring: [paidSubscription(3), paidSubscription(4)])
            let host = host()
            let earlier = await wallet.cancelledRequests.count

            let deletion = Task {
                try await Self.requireDeletable(host, endsSubscriptions: true, within: isCutOff ? .seconds(20) : .milliseconds(200))
            }
            if isCutOff {
                try await waitUntil { await wallet.cancelledRequests.count == earlier + 2 }
                deletion.cancel()
            }
            let error = await refusal { try await deletion.value }
            XCTAssertEqual(error as? PaykitContactsError, .activeSubscription(endsAt: nil), "cut off: \(isCutOff)")
            let left = try await running(host)
            XCTAssertEqual(left.count, 2)

            isAnswered.withLock { $0 = true }
            // Both end all the same.
            try await waitUntil { await (try? self.running(host))?.isEmpty == true }
        }
    }

    func testAContactThatCantBeReachedKeepsAProfileInTimeUntilTheCancelArrived() async throws {
        let wallet = try XCTUnwrap(wallet)
        await recordCancels()
        try orders.save([createdSubscription(5), createdSubscription(6)])
        await wallet.set(delivery: .queued(tries: 0, lastError: nil), for: message(5))
        await wallet.set(delivery: .queued(tries: 0, lastError: nil), for: message(6))
        let host = host()

        let (silence, _) = AsyncStream<Void>.makeStream()
        let isPending = await refusal {
            try await Self.requireDeletable(host, endsSubscriptions: true, within: .milliseconds(300), flush: { [accepted = message(6)] in
                await wallet.set(delivery: .accepted(acceptedAtMs: 1), for: accepted)
                for await _ in silence {}
            })
        }
        XCTAssertEqual(isPending as? PaykitRequestsError, .walletUnavailable)
        XCTAssertEqual(orders.saved.map(\.status), [.cancelled, .cancelled], "What ended stays ended")

        // Nothing is left to end, so what is on its way is tried once more, also for a user who is told nothing.
        let isTried = await refusal { try await Self.requireDeletable(host) }
        XCTAssertEqual(isTried as? PaykitRequestsError, .walletUnavailable, "It was tried and didn't arrive")
        try await Self.requireDeletable(host, flush: { [accepted = message(5)] in
            await wallet.set(delivery: .accepted(acceptedAtMs: 1), for: accepted)
        })
        let cancelled = await wallet.cancelledRecords
        XCTAssertEqual(cancelled.count, 2)
    }

    /// The payer can pay a subscription until its cancel arrives, however it was canceled.
    func testACancelIsOnItsWayUntilThePayersServerHasItAlsoOnceTheAppWasClosed() async throws {
        let wallet = try XCTUnwrap(wallet)
        await recordCancels()
        let order = try createdSubscription(5)
        try orders.save([order])
        try await host().cancelSentRequest(order.id)
        XCTAssertEqual(orders.saved.map(\.cancelMsgId), [message(5)])

        let states: [(delivery: MessageDelivery?, isOnItsWay: Bool, isJustSent: Bool)] = [
            (nil, false, true), (.kept(batchId: Data([1])), true, true), (.queued(tries: 3, lastError: "transport"), true, true),
            (.waitingForAdmission(sinceMs: 1, tries: 3), true, true), (.certificateNotCurrent(sinceMs: 1, tries: 3), true, true),
            (.accepted(acceptedAtMs: 1), false, false), (.failed(reason: "refused", failedAtMs: 1), true, true),
        ]
        for (delivery, isOnItsWay, isJustSent) in states {
            if let delivery {
                await wallet.set(delivery: delivery, for: message(5))
            }
            // Started anew, it knows only what it saved.
            let later = try await host().isCancelOnItsWay()
            XCTAssertEqual(later, isOnItsWay, "\(String(describing: delivery))")
            let now = try await host().isCancelOnItsWay(justSent: [message(5)])
            XCTAssertEqual(now, isJustSent, "Just sent: \(String(describing: delivery))")
        }

        await wallet.set(deliveryDelay: .zero, closesAfterDeliveryReads: 0)
        let isUnknown = try await host().isCancelOnItsWay()
        XCTAssertTrue(isUnknown, "Its own server gave no answer")

        var oneTime = order
        oneTime.frequency = nil
        try orders.save([oneTime])
        let ofRequest = try await host().isCancelOnItsWay()
        XCTAssertFalse(ofRequest, "A one-time request keeps no profile")
    }

    func testACancelThatFailedForGoodIsOnItsWayUntil30DaysAfterItWasMade() async throws {
        let wallet = try XCTUnwrap(wallet)
        await recordCancels()
        let cancelledAt = startMs + 100 * dayMs
        let clock = OSAllocatedUnfairLock(initialState: cancelledAt)
        let host = host(now: { clock.withLock { Date(paykitMs: $0) } })
        let order = try createdSubscription(5)
        try orders.save([order])
        try await host.cancelSentRequest(order.id)
        // Paykit takes no second one, so that doesn't count.
        clock.withLock { $0 += dayMs }
        await wallet.set(cancelSentError: .Permanent(failure: PaykitFakeFailure(code: "cancelled")))
        let again = await refusal { try await host.cancelSentRequest(order.id) }
        XCTAssertEqual(again as? PaykitRequestsError, .requestUnavailable)

        // One saved without its time counts from when it failed.
        let failedAt = cancelledAt + 10 * dayMs
        await wallet.set(delivery: .failed(reason: "refused", failedAtMs: failedAt), for: message(5))
        let saved = try XCTUnwrap(orders.saved.first)
        var untimed = saved
        untimed.cancelSentAtMs = nil
        for (order, since) in [(saved, cancelledAt), (untimed, failedAt)] {
            try orders.save([order])
            // The clock can be set back.
            let expected: [(atMs: UInt64, isOnItsWay: Bool)] = [
                (0, true), (since - 1, true), (since, true), (since + 30 * dayMs - 1, true), (since + 30 * dayMs, false),
            ]
            for (atMs, isOnItsWay) in expected {
                clock.withLock { $0 = atMs }
                let later = try await host.isCancelOnItsWay()
                let now = try await host.isCancelOnItsWay(justSent: [message(5)])
                XCTAssertEqual([later, now], [isOnItsWay, isOnItsWay], "\(atMs), since \(since)")
            }
        }
    }

    func testACancelPaykitKeptIsOnItsWayUntilAReadOfTheFeedDecidesIt() async throws {
        let wallet = try XCTUnwrap(wallet)
        await wallet.set(activity: [[]])
        let order = try createdSubscription(5)
        try orders.save([order])
        await wallet.set(cancelSentError: .OutcomeUnknown(failure: PaykitFakeFailure(code: "outcome_unknown", keptBatch: Data([1]))))
        let host = host()
        try await host.cancelSentRequest(order.id)
        XCTAssertEqual(orders.saved.map(\.cancelMsgId), [nil])
        let isKept = try await (host.isCancelOnItsWay(), self.host().isCancelOnItsWay())
        XCTAssertTrue(isKept.0 && isKept.1)

        await wallet.set(activity: [[payee(5, hash: order.requestHash, status: .cancelled, stoppedBy: .payee, recurring: true)]])
        _ = await host.reading(wallet) { report() }
        await host.afterReceive(wallet)
        let isDecided = try await host.isCancelOnItsWay()
        XCTAssertFalse(isDecided)
    }

    func testAProfileStaysWhenAnotherPhoneOrANewSubscriptionComesWhileTheOthersEnd() async throws {
        let wallet = try XCTUnwrap(wallet)
        let (first, second) = try (paidSubscription(3), paidSubscription(4))
        let host = host()
        await wallet.set(recurring: [first])
        await recordCancels { _ in await wallet.set(recurring: [first, second]) }
        let isNew = await refusal { try await Self.requireDeletable(host, endsSubscriptions: true) }
        XCTAssertEqual(isNew as? PaykitContactsError, .activeSubscription(endsAt: nil))
        let left = try await running(host)
        XCTAssertEqual(left, [.incoming(second.id)])

        await wallet.set(recurring: [first])
        await recordCancels { _ in await wallet.set(pause: WalletPause(n: 2, seenAtMs: 1)) }
        let isPaused = await refusal { try await Self.requireDeletable(host, endsSubscriptions: true) }
        XCTAssertEqual(isPaused as? PaykitRequestsError, .walletPaused)
    }

    func testAWalletThatDoesntAnswerInTimeHasTheUserAskedAsWithoutSubscriptions() async throws {
        await wallet.set(activity: [[]])
        try await wallet.set(recurring: [paidSubscription(3)])
        let isClosed = await PaykitWalletService.hasSubscriptionsToEnd(isOfRing: { false }, requests: host(walletAvailable: false))
        XCTAssertFalse(isClosed)

        await wallet.holdRecurring()
        let isAsked = await PaykitWalletService.hasSubscriptionsToEnd(within: .milliseconds(200), isOfRing: { false }, requests: host())
        XCTAssertFalse(isAsked)
        await wallet.releaseRecurring()
    }

    func testTheSentRequestsFileIsDecodedAgainOnlyOnceItChanged() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let decodes = OSAllocatedUnfairLock(initialState: 0)
        var file = PaykitSentRequestFile(url: url)
        file.decode = { data in
            decodes.withLock { $0 += 1 }
            return try JSONDecoder().decode([PaykitSentRequest].self, from: data)
        }
        let order = sentOrder()
        try file.save([order])

        XCTAssertEqual(try file.load(), [order])
        XCTAssertEqual(try file.load(), [order])
        XCTAssertEqual(decodes.withLock { $0 }, 1)

        try file.save([order, sentOrder()])
        XCTAssertEqual(try file.load().count, 2, "Saved")
        try JSONEncoder().encode([order]).write(to: url, options: .atomic)
        XCTAssertEqual(try file.load(), [order], "Replaced")
        try FileManager.default.removeItem(at: url)
        XCTAssertEqual(try file.load(), [], "Deleted")
        XCTAssertEqual(decodes.withLock { $0 }, 3)

        try file.save([order])
        XCTAssertEqual(try file.load(), [order])
        PaykitSentRequestFile.removeKept()
        XCTAssertEqual(try file.load(), [order])
        XCTAssertEqual(decodes.withLock { $0 }, 5, "Nothing is kept once a store was removed")
    }

    func testALoadThatAStoreRemovalOvertakesKeepsNothing() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let decodes = OSAllocatedUnfairLock(initialState: 0)
        var file = PaykitSentRequestFile(url: url)
        file.decode = { data in
            let count = decodes.withLock { count in
                count += 1
                return count
            }
            if count == 1 {
                PaykitSentRequestFile.removeKept()
            }
            return try JSONDecoder().decode([PaykitSentRequest].self, from: data)
        }
        let order = sentOrder()
        try file.save([order])

        XCTAssertEqual(try file.load(), [order])
        XCTAssertEqual(try file.load(), [order])
        XCTAssertEqual(decodes.withLock { $0 }, 2)
    }

    func testAnInvoiceParsedAfterARemovalDuringTheLoadIsNotKept() {
        let parse = PaykitInvoiceHashes.parse
        defer {
            PaykitInvoiceHashes.parse = parse
            PaykitInvoiceHashes.removeAll()
        }
        let parsed = OSAllocatedUnfairLock(initialState: [String]())
        PaykitInvoiceHashes.parse = { invoice in
            parsed.withLock { $0.append(invoice) }
            return "hash of \(invoice)"
        }
        PaykitInvoiceHashes.removeAll()
        let orders = ["one", "two"].map { invoice in
            PaykitSentRequest(id: UUID(), payer: invoice, sats: 20, note: "", createdAt: paidAt, expiresAt: nil, invoice: invoice, address: nil)
        }

        // The removal comes while the requests are loaded.
        let load = {
            PaykitInvoiceHashes.removeAll()
            return orders
        }

        XCTAssertEqual(PaykitSentRequest.payer(forPaymentHash: "hash of two", in: load()), "two")
        XCTAssertEqual(PaykitInvoiceHashes.hash(of: "two"), "hash of two")
        XCTAssertEqual(parsed.withLock { $0 }, ["one", "two", "two"])
    }

    /// Only its file number tells such a replacement apart.
    func testAReplacementOfTheSameSizeAndTimeIsReadAgain() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let file = PaykitSentRequestFile(url: url)
        var order = sentOrder()
        // A whole second, which the file system keeps exactly.
        let changedAt: [FileAttributeKey: Any] = [.modificationDate: Date(timeIntervalSince1970: 1_000_000)]
        try file.save([order])
        try FileManager.default.setAttributes(changedAt, ofItemAtPath: url.path)
        XCTAssertEqual(try file.load(), [order])
        let before = try FileManager.default.attributesOfItem(atPath: url.path)

        order.requestHash = Data(repeating: 6, count: 32)
        try file.save([order])
        try FileManager.default.setAttributes(changedAt, ofItemAtPath: url.path)

        let after = try FileManager.default.attributesOfItem(atPath: url.path)
        XCTAssertEqual(after[.size] as? Int, before[.size] as? Int)
        XCTAssertEqual(after[.modificationDate] as? Date, before[.modificationDate] as? Date)
        XCTAssertEqual(try file.load(), [order])
    }

    func testEachInvoiceKeepsItsOwnPaymentHashAlsoAmongTextsThatAreNone() throws {
        let hash = try String(Bolt11Invoice.fromStr(invoiceStr: Self.invoice).paymentHash())
        let orders = [Self.invoice, "lnbcrt1none", Self.invoice, nil, "lnbcrt1none"].map { invoice in
            PaykitSentRequest(id: UUID(), payer: "a", sats: 20, note: "", createdAt: paidAt, expiresAt: nil, invoice: invoice, address: nil)
        }

        for _ in 0 ..< 2 {
            XCTAssertEqual(orders.map(\.paymentHash), [hash, nil, hash, nil, nil])
        }
    }

    func testAFailedReadOfTheSentRequestsIsNotKept() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let isFailing = OSAllocatedUnfairLock(initialState: true)
        var file = PaykitSentRequestFile(url: url)
        file.decode = { data in
            if isFailing.withLock({ $0 }) {
                throw CocoaError(.fileReadCorruptFile)
            }
            return try JSONDecoder().decode([PaykitSentRequest].self, from: data)
        }
        let order = sentOrder()
        try file.save([order])

        XCTAssertThrowsError(try file.load())
        isFailing.withLock { $0 = false }

        XCTAssertEqual(try file.load(), [order])
    }

    func testASavedOrderKeepsTheMessageOfItsCancelAndOneFromBeforeLoads() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("sent-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let file = PaykitSentRequestFile(url: url)
        var order = try createdSubscription(5, .cancelled)
        (order.cancelMsgId, order.cancelSentAtMs) = ("message", startMs)
        try file.save([order])
        XCTAssertEqual(try file.load(), [order])

        var saved = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [[String: Any]])
        XCTAssertNotNil(saved[0].removeValue(forKey: "cancelMsgId"))
        XCTAssertNotNil(saved[0].removeValue(forKey: "cancelSentAtMs"))
        try JSONSerialization.data(withJSONObject: saved).write(to: url)
        (order.cancelMsgId, order.cancelSentAtMs) = (nil, nil)
        XCTAssertEqual(try file.load(), [order], "As a version before this one saved it")

        // The wallet backup keeps no subscription, and a one-time request without it.
        order.cancelMsgId = "message"
        XCTAssertNil(PaykitBackedUpRequest(order))
        order.frequency = nil
        let backedUp = try XCTUnwrap(PaykitBackedUpRequest(order))
        XCTAssertEqual(try JSONDecoder().decode(PaykitBackedUpRequest.self, from: JSONEncoder().encode(backedUp)), backedUp)
        XCTAssertNil(try XCTUnwrap(backedUp.order(id: order.id)).cancelMsgId)
    }

    // MARK: Subscriptions the user created

    private func proposal(
        _ amount: Bitkit.PaykitAmount = Bitkit.PaykitAmount(asset: .btc, atomic: 100_000),
        endpoints: [String]? = [PaykitBitcoin.lightningBolt11],
        description: String = "",
        expiration: PaymentRequestExpiration = .hour,
        iconData: Data? = nil
    ) -> PaykitSubscriptionDraft {
        PaykitSubscriptionDraft(
            amount: amount, acceptedPaymentEndpointIdentifiers: endpoints, name: " Monthly support ", description: description,
            frequency: .monthly, expiration: expiration, iconData: iconData
        )
    }

    private let queued = SentRequest(
        msgId: "m1", delivery: .kept(batchId: Data([1])),
        request: RequestId(payee: Data(repeating: 7, count: 32), requestHash: Data([5]))
    )

    /// The draft can have been filled in long before, and a month is the one that follows the proposal.
    func testAProposalsOfferCountsFromWhenItIsProposed() async throws {
        await wallet.set(sendResult: .success(queued))
        // The first of March 2030, a month of 31 days.
        let proposed = Date(timeIntervalSince1970: 1_898_596_800)
        let monthLater = try XCTUnwrap(Calendar.current.date(byAdding: .month, value: 1, to: proposed))

        let order = try await host(now: { proposed }).sendSubscription(proposal(expiration: .month), to: key(2).publicKey)

        XCTAssertEqual(order.expiresAt, monthLater)
        let drafts = await wallet.drafts
        XCTAssertEqual(drafts.first?.draft.proposalExpiresAtMs, UInt64(monthLater.timeIntervalSince1970 * 1000))
    }

    func testAnUnansweredProposalLinksOnlyToARecordOfTheSameTerms() async throws {
        await wallet.set(recordsOfSent: { sent in
            var oneTime = PayeeRequest(
                record: Data([1]), payer: sent.peer, requestHash: Data([1]), paymentReference: sent.draft.paymentReference,
                destination: .any, amount: sent.draft.amount, label: nil, attemptId: nil, status: .requested, divergent: false,
                recurring: false, periods: []
            )
            oneTime.proposalExpiresAtMs = sent.draft.proposalExpiresAtMs
            var yearly = oneTime
            yearly.requestHash = Data([2])
            yearly.recurring = true
            yearly.recurrence = sent.draft.recurrence.map {
                Recurrence(every: 1, unit: .year, anchor: $0.anchor, startsAt: $0.startsAt, endsAt: nil)
            }
            var same = yearly
            same.requestHash = Data([3])
            same.recurrence = sent.draft.recurrence
            return [oneTime, yearly, same]
        })
        await wallet.set(sendResult: .failure(WalletError.OutcomeUnknown(failure: PaykitFakeFailure(code: "maybe_sent"))))

        let order = try await host().sendSubscription(proposal(), to: key(2).publicKey)

        XCTAssertEqual(order.requestHash, Data([3]))
        XCTAssertEqual(order.status, .requested)
    }

    func testCreatorProposalBuildsRecurringTermsAndStaysQueuedUntilDelivery() async throws {
        let payer = try key(2)
        await wallet.set(sendResult: .success(queued))
        let savings = PaykitBitcoin.onchainIdentifiers()
        let draft = proposal(endpoints: savings, description: " Thank you ")

        let order = try await host().sendSubscription(draft, to: payer.publicKey)

        let drafts = await wallet.drafts
        XCTAssertEqual(drafts.map(\.peer), [payer.bytes])
        let sent = try XCTUnwrap(drafts.first?.draft)
        XCTAssertEqual(sent.amount, Amount(asset: "btc", value: "0.001"))
        XCTAssertEqual(sent.paymentReference, "Monthly support")
        XCTAssertEqual(sent.acceptedEndpointIdentifiers, savings)
        XCTAssertNil(sent.conversion)
        XCTAssertEqual(sent.proposalExpiresAtMs, try UInt64(XCTUnwrap(order.expiresAt).timeIntervalSince1970 * 1000))
        let start = UInt64(order.createdAt.timeIntervalSince1970 * 1000)
        XCTAssertEqual(sent.recurrence, Recurrence(every: 1, unit: .month, anchor: start, startsAt: start, endsAt: nil))
        XCTAssertEqual(PaykitSubscriptionMetadata(json: sent.metadataJson).description, "Thank you")
        guard case .any = sent.destination, !sent.perPeriodEndpoints else {
            return XCTFail("A subscription carries no address and no invoice: each period is paid from a fresh private list")
        }
        let subscription = try XCTUnwrap(PaykitSubscription(order))
        XCTAssertTrue(subscription.isCreatedByUser)
        XCTAssertEqual(subscription.deliveryStatus, .queued)
        XCTAssertEqual(subscription.note, "Monthly support")
        XCTAssertEqual(subscription.metadata.description, "Thank you")
        let shown = try await host().subscriptions()
        XCTAssertEqual(shown, [subscription.notExpiring()])
    }

    /// Paykit's record of the subscription `draft` asked `payer` for.
    private static func record(ofSubscription sent: (peer: Data, draft: RequestDraft), hash: Data = Data([5])) -> PayeeRequest {
        PayeeRequest(
            record: hash, payer: sent.peer, requestHash: hash, paymentReference: sent.draft.paymentReference, destination: .any,
            amount: sent.draft.amount, label: nil, attemptId: nil, status: .requested, stopReason: nil, stoppedBy: nil, divergent: false,
            recurring: true,
            recurrence: sent.draft.recurrence, perPeriodEndpoints: false, createdAtMs: nil, acceptanceCreatedAtMs: nil,
            proposalExpiresAtMs: sent.draft.proposalExpiresAtMs, paymentDeadlineMs: nil, periodDeadlineS: nil,
            acceptedEndpointIdentifiers: sent.draft.acceptedEndpointIdentifiers, conversion: sent.draft.conversion,
            metadataJson: sent.draft.metadataJson, periods: []
        )
    }

    func testAPaidPeriodOfACreatedSubscriptionHasTheColorOfTheOneWayItsTermsAccept() async throws {
        await wallet.set(sendResult: .success(SentRequest(
            msgId: "m1", delivery: .accepted(acceptedAtMs: 1), request: RequestId(payee: Data(repeating: 7, count: 32), requestHash: Data([5]))
        )))
        let host = host()
        let order = try await host.sendSubscription(proposal(endpoints: PaykitBitcoin.onchainIdentifiers()), to: key(2).publicKey)
        let drafts = await wallet.drafts
        let sent = try XCTUnwrap(drafts.first)
        var record = Self.record(ofSubscription: (sent.peer, sent.draft))
        record.periods = [PeriodView(
            record: Data([20]), billingPeriod: BillingPeriod(startsAt: 0, endsAt: 1), details: [], paid: true, credited: true, receipt: nil
        )]
        await wallet.set(activity: [[record], [record]])

        await host.afterReceive(wallet)
        let shown = try await host.subscriptions()

        let subscription = try XCTUnwrap(shown.first)
        XCTAssertEqual(subscription.onlyWay, .savings)
        XCTAssertEqual(PaymentRequestEntry.sent(order).paymentColors(onlyWay: subscription.onlyWay).icon, .brandAccent)
        XCTAssertEqual(subscription.accepting([PaykitBitcoin.lightningBolt11, PaykitBitcoin.lightningLnurl]).onlyWay, .spending)
        XCTAssertEqual(subscription.accepting([PaykitUsdt.identifier]).onlyWay, .usdt)
        let both = subscription.accepting([PaykitBitcoin.lightningBolt11] + PaykitBitcoin.onchainIdentifiers())
        XCTAssertNil(both.onlyWay)
        XCTAssertEqual(PaymentRequestEntry.sent(order).paymentColors(onlyWay: both.onlyWay).icon, .purpleAccent)
        XCTAssertNil(subscription.accepting([]).onlyWay)
    }

    func testASubscriptionThisWalletAskedForIsListedAgainAfterARestore() async throws {
        await wallet.set(sendResult: .success(SentRequest(
            msgId: "m1", delivery: .accepted(acceptedAtMs: 1), request: RequestId(payee: Data(repeating: 7, count: 32), requestHash: Data([5]))
        )))
        for price in [Bitkit.PaykitAmount(asset: .btc, atomic: 100_000), Bitkit.PaykitAmount(asset: .usd, atomic: 550)] {
            let endpoints = [price.asset == .btc ? PaykitBitcoin.lightningBolt11 : PaykitUsdt.identifier]
            _ = try await host().sendSubscription(proposal(price, endpoints: endpoints, description: "Thank you"), to: key(2).publicKey)
            let drafts = await wallet.drafts
            var record = try Self.record(ofSubscription: XCTUnwrap(drafts.last.map { ($0.peer, $0.draft) }))
            let start = try XCTUnwrap(record.recurrence?.startsAt)
            record.status = .accepted
            record.periods = [PeriodView(
                record: Data([20]), billingPeriod: BillingPeriod(startsAt: start, endsAt: start + dayMs), details: [], paid: true, credited: true,
                receipt: nil
            )]
            await wallet.set(activity: [[record]])
            await host().afterReceive(wallet)
            let before = try await host().subscriptions()
            XCTAssertEqual(before.map(\.wasAccepted), [true])

            // The restored wallet has Paykit's store and no order of its own.
            try orders.save([])
            await host().afterReceive(wallet)
            await host().afterReceive(wallet)

            let restored = try await host().subscriptions()
            XCTAssertEqual(restored.count, 1, "\(price)")
            let (old, new) = try (XCTUnwrap(before.first), XCTUnwrap(restored.first))
            XCTAssertEqual(new.price, price)
            XCTAssertEqual(new.amount, old.amount)
            XCTAssertEqual(new.counterparty, old.counterparty)
            XCTAssertEqual(new.note, "Monthly support")
            XCTAssertEqual(new.metadata, old.metadata)
            XCTAssertEqual(new.recurrence, old.recurrence)
            XCTAssertEqual(new.proposalExpiresAt?.paykitMs, record.proposalExpiresAtMs)
            XCTAssertEqual(new.deliveryStatus, .sent)
            XCTAssertEqual(new.lifecycleState, .activeRecurring)
            XCTAssertEqual(new.paidPeriods, old.paidPeriods)
            let requests = await PaymentRequestsModel(host: host())
            await requests.load()
            let listed = await requests.pending + requests.active + requests.history
            XCTAssertTrue(listed.isEmpty, "It is no one-time request")
            try orders.save([])
        }
    }

    /// Canceled once by this wallet and once by its payer.
    func testACanceledSubscriptionThisWalletAskedForIsListedAgainAfterARestoreWithItsPaidPeriod() async throws {
        await wallet.set(sendResult: .success(SentRequest(
            msgId: "m1", delivery: .accepted(acceptedAtMs: 1), request: RequestId(payee: Data(repeating: 7, count: 32), requestHash: Data([5]))
        )))
        for isCanceledHere in [true, false] {
            let order = try await host().sendSubscription(proposal(), to: key(2).publicKey)
            let drafts = await wallet.drafts
            var record = try Self.record(ofSubscription: XCTUnwrap(drafts.last.map { ($0.peer, $0.draft) }))
            let start = try XCTUnwrap(record.recurrence?.startsAt)
            record.status = .accepted
            record.acceptanceCreatedAtMs = start
            record.periods = [PeriodView(
                record: Data([20]), billingPeriod: BillingPeriod(startsAt: start, endsAt: start + 30 * dayMs), details: [], paid: true,
                credited: true, receipt: nil
            )]
            await wallet.set(activity: [[record]])
            await host().afterReceive(wallet)
            if isCanceledHere {
                try await host().cancelSentRequest(order.id)
            }
            record.status = .cancelled
            await wallet.set(activity: [[record]])
            await host().afterReceive(wallet)
            let before = try await host().subscriptions()
            XCTAssertEqual(before.map(\.lifecycleState), [.canceled])

            try orders.save([])
            await host().afterReceive(wallet)

            let restored = try await host().subscriptions()
            XCTAssertEqual(restored.map(\.lifecycleState), [.canceled], "Canceled here: \(isCanceledHere)")
            XCTAssertEqual(restored.map(\.paidPeriods), [record.periods.map(\.billingPeriod)])
            XCTAssertEqual(restored.map { $0.isCreatedVisible(at: Date()) }, [true])
            XCTAssertEqual(restored.first?.canceledPaidThrough, before.first?.canceledPaidThrough)
            try orders.save([])
        }
    }

    func testASubscriptionWhoseSendIsUnclearIsNotListedTwice() async throws {
        await wallet.set(sendResult: .success(queued))
        _ = try await host().sendSubscription(proposal(), to: key(2).publicKey)
        let drafts = await wallet.drafts
        let record = try Self.record(ofSubscription: XCTUnwrap(drafts.last.map { ($0.peer, $0.draft) }))
        await wallet.set(activity: [[record]])
        var unclear = try XCTUnwrap(orders.saved.first)
        unclear.requestHash = nil
        unclear.msgId = nil
        try orders.save([unclear])

        try await host().followOrders(wallet)

        XCTAssertEqual(orders.saved, [unclear], "The record may be the one of this send")

        var failed = unclear
        failed.status = .failed
        try orders.save([failed])

        try await host().followOrders(wallet)

        XCTAssertEqual(orders.saved.first, failed)
        XCTAssertEqual(orders.saved.dropFirst().map(\.requestHash), [record.requestHash], "It never went out")
    }

    func testOnlyASubscriptionBitkitAskedForAndCanShowIsListed() async throws {
        await wallet.set(sendResult: .success(queued))
        _ = try await host().sendSubscription(proposal(), to: key(2).publicKey)
        let drafts = await wallet.drafts
        let own = try Self.record(ofSubscription: XCTUnwrap(drafts.last.map { ($0.peer, $0.draft) }))
        try orders.save([])
        var shop = own
        shop.label = "shop"
        var oneTime = own
        oneTime.recurring = false
        oneTime.recurrence = nil
        var twoMonths = own
        twoMonths.recurrence?.every = 2
        var unknownAsset = own
        unknownAsset.amount = Amount(asset: "doge", value: "1")
        var withoutHash = own
        withoutHash.requestHash = nil

        for record in [shop, oneTime, twoMonths, unknownAsset, withoutHash] {
            await wallet.set(activity: [[record]])
            await host().afterReceive(wallet)
            XCTAssertEqual(orders.saved, [])
        }

        var inUsdt = own
        inUsdt.amount = Amount(asset: "usdt", value: "2.5")
        await wallet.set(activity: [[inUsdt]])
        await host().afterReceive(wallet)
        XCTAssertEqual(orders.saved.map(\.requestHash), [own.requestHash])
        XCTAssertEqual(orders.saved.map(\.price), [Bitkit.PaykitAmount(asset: .usdt, atomic: 2_500_000)])
    }

    // MARK: One-time requests without an order

    /// The payee's record of the request sent last, as Paykit reads it back.
    private func recordOfLastSent(
        hash: Data = Data([5]), status: PayeeStatus = .requested, label: String? = nil, attemptId: String? = nil
    ) async throws -> PayeeRequest {
        let drafts = await wallet.drafts
        let sent = try XCTUnwrap(drafts.last)
        var record = Self.record(of: (sent.peer, sent.draft), hash: hash, label: label, status: status, attemptId: attemptId)
        record.conversion = sent.draft.conversion
        record.createdAtMs = startMs
        record.paymentDeadlineMs = sent.draft.paymentDeadlineMs
        return record
    }

    /// The order of a request that went out, as after the app was closed before it knew that.
    private static func unclear(_ sent: PaykitSentRequest) -> PaykitSentRequest {
        var order = sent
        order.requestHash = nil
        order.msgId = nil
        order.status = .sending
        return order
    }

    private func offer(_ price: Bitkit.PaykitAmount, sats: UInt64, takesUsdt: Bool) throws -> PaykitRequestOffer {
        let endpoints = (sats > 0 ? Self.ownEndpoints : []) + (takesUsdt ? [ListEndpoint(identifier: PaykitUsdt.identifier, payload: "0xab")] : [])
        let market = PaykitExchangeRate(price: "100000", timestamp: Date())
        return try PaykitRequestOffer(
            price: price, sats: sats, endpoints: endpoints,
            rates: PaykitRequestPricing.rates(for: price, sats: sats, endpoints: endpoints.map(\.identifier), market: market, at: Date())
        )
    }

    /// Both a wallet restored without a backup of the request and one whose phone was lost right after it was sent.
    func testARequestThisWalletSentIsListedFromItsRecordOnceTheFeedIsReadToItsEnd() async throws {
        await wallet.set(sendResult: .success(queued))
        let offers = try [
            offer(.init(asset: .btc, atomic: 1500), sats: 1500, takesUsdt: false),
            offer(.init(asset: .btc, atomic: 1500), sats: 1500, takesUsdt: true),
            offer(.init(asset: .btc, atomic: 1500), sats: 0, takesUsdt: true),
            offer(.init(asset: .usd, atomic: 550), sats: 5500, takesUsdt: true),
            offer(.init(asset: .usd, atomic: 550), sats: 0, takesUsdt: true),
        ]
        for (index, offer) in offers.enumerated() {
            for (note, expiresAt) in [("Coffee", Date(paykitMs: expiresAtMs)), ("", nil)] {
                let name = "offer \(index), \(note)"
                try orders.save([])
                let host = host()
                let old = try await host.sendRequest(to: key(2).publicKey, offer: offer, note: note, expiresAt: expiresAt)
                try await wallet.set(activity: [[recordOfLastSent()]])
                let sends = await wallet.drafts.count
                try orders.save([])

                host.noteRead(wallet, end: .more)
                await host.afterReceive(wallet)
                XCTAssertEqual(orders.saved, [], "\(name): what is still to be read can tell more")

                for _ in 0 ..< 2 {
                    host.noteRead(wallet, end: .complete)
                    await host.afterReceive(wallet)
                }
                XCTAssertEqual(orders.saved.count, 1, name)
                let new = try XCTUnwrap(orders.saved.first)
                XCTAssertEqual(new.payer, old.payer, name)
                XCTAssertEqual(new.price, old.price, name)
                XCTAssertEqual(new.sats, old.sats, name)
                XCTAssertEqual(new.usdtUnits, old.usdtUnits, name)
                XCTAssertEqual(new.note, note, name)
                XCTAssertEqual(new.createdAt, Date(paykitMs: startMs), name)
                XCTAssertEqual(new.expiresAt?.paykitMs, expiresAt?.paykitMs, name)
                XCTAssertEqual([new.invoice, new.address], [old.invoice, old.address], name)
                XCTAssertEqual(new.requestHash, old.requestHash, name)
                XCTAssertEqual(new.status, .requested, name)
                let sendsAfter = await wallet.drafts.count
                XCTAssertEqual(sendsAfter, sends, "\(name): listing it sends nothing")
            }
        }
        let ended = await (wallet.cancelledRecords, wallet.confirmedRecords)
        XCTAssertEqual(ended.0, [])
        XCTAssertEqual(ended.1, [])
        let requests = await PaymentRequestsModel(host: host())
        await requests.load()
        let shown = await (requests.active, requests.pending)
        XCTAssertEqual(shown.0.count, 1)
        XCTAssertEqual(shown.1.count, 0, "The user can't pay it")
    }

    /// The order of the wallet backup, of another phone, and the one listed from Paykit's record each have an ID of their own.
    func testARequestIsListedOnceWhoeverBringsItsOrder() async throws {
        await wallet.set(sendResult: .success(queued))
        let host = host()
        let order = try await host.sendRequest(to: key(2).publicKey, sats: 1500, note: "Coffee", expiresAt: nil, endpoints: Self.ownEndpoints)
        try await wallet.set(activity: [[recordOfLastSent()]])
        let backedUp = try XCTUnwrap(PaykitBackedUpRequest(order))
        let ids = try ["00000000-0000-0000-0000-000000000001", "00000000-0000-0000-0000-000000000002"].map {
            try XCTUnwrap(UUID(uuidString: $0))
        }
        let copies = try ids.map { try XCTUnwrap(backedUp.order(id: $0)) }

        for restored in [copies, Array(copies.reversed())] {
            try orders.save([])
            try host.restore(restored)
            XCTAssertEqual(orders.saved.map(\.id), [ids[0]], "Two phones backed it up")
            host.noteRead(wallet, end: .complete)
            await host.afterReceive(wallet)
            XCTAssertEqual(orders.saved.map(\.id), [ids[0]], "Its own order is there")
        }

        try orders.save([])
        await host.afterReceive(wallet)
        let listed = orders.saved
        XCTAssertEqual(listed.map(\.requestHash), [order.requestHash])
        try host.restore(copies)
        XCTAssertEqual(orders.saved, listed, "The backup came after the record")
    }

    func testAPaidRequestListedFromItsRecordReadsPaidWithItsReceipt() async throws {
        await wallet.set(sendResult: .success(queued))
        let host = host()
        _ = try await host.sendRequest(to: key(2).publicKey, sats: 1500, note: "Coffee", expiresAt: nil, endpoints: Self.ownEndpoints)
        try await wallet.set(activity: [[recordOfLastSent(status: .receipted, attemptId: "a1")]])
        try orders.save([])
        await wallet.set(delivery: .accepted(acceptedAtMs: 1), for: "receipt")
        await wallet.set(receiptMsgId: "receipt", duringConfirm: { host.paymentVerified(attemptId: "a1", payments: ["txid"]) })

        for _ in 0 ..< 3 {
            host.noteRead(wallet, end: .complete)
            await host.afterReceive(wallet)
        }

        XCTAssertEqual(orders.saved.map(\.status), [.paid])
        XCTAssertEqual(PaykitReceipts.states(of: orders.saved), ["txid": .sent], "The activity shows the receipt by the payment")
        let confirmed = await wallet.confirmedRecords
        XCTAssertEqual(confirmed.count, 1, "Paykit names the receipt it sent before")
    }

    /// The end of the feed can come long after the first read, by which the received payments were looked up already.
    func testAPaymentWithoutAProofShowsOnARequestListedFromItsRecord() async throws {
        await wallet.set(sendResult: .success(queued))
        let paidAtMs = Date().paykitMs
        let host = host(received: PaykitReceivedPayments { _ in PaykitReceivedPayment(rail: .onchain, paidAtMs: paidAtMs) })
        _ = try await host.sendRequest(to: key(2).publicKey, sats: 1500, note: "Coffee", expiresAt: nil, endpoints: Self.ownEndpoints)
        try await wallet.set(activity: [[recordOfLastSent()]])
        try orders.save([])
        host.noteRead(wallet, end: .more)
        await host.followRead(of: wallet)

        host.noteRead(wallet, end: .complete)
        await host.followRead(of: wallet)

        XCTAssertEqual(orders.saved.map(\.paidAtMs), [paidAtMs])
        XCTAssertEqual(orders.saved.map { $0.shownStatus() }, [.paid])
    }

    /// The rest of the feed can come while the node is still being built.
    func testARequestListedFromItsRecordWhileReceivedMoneyIsLookedForIsLookedForToo() async throws {
        await wallet.set(sendResult: .success(queued))
        let paidAtMs = Date().paykitMs
        let other = sentOrder()
        let (looks, ends) = (Counter(), AsyncStream<Void>.makeStream())
        let host = host(received: PaykitReceivedPayments { order in
            _ = looks.next()
            for await _ in ends.stream {}
            return order.id == other.id ? nil : PaykitReceivedPayment(rail: .onchain, paidAtMs: paidAtMs)
        })
        _ = try await host.sendRequest(to: key(2).publicKey, sats: 1500, note: "Coffee", expiresAt: nil, endpoints: Self.ownEndpoints)
        try orders.save([other])
        host.noteRead(wallet, end: .more)
        await host.afterReceive(wallet)
        let (reads, read) = AsyncStream<Void>.makeStream()
        let following = Task { [wallet] in await host.followReceived(after: reads, wallet!) }
        read.yield()
        try await waitUntil { looks.count == 1 }

        try await wallet.set(activity: [[recordOfLastSent()]])
        host.noteRead(wallet, end: .complete)
        await host.afterReceive(wallet)
        read.yield()
        read.finish()
        ends.continuation.finish()
        await following.value

        XCTAssertEqual(orders.saved.map(\.paidAtMs), [nil, paidAtMs])
    }

    /// A payment that arrives starts a look too, also before the requests of a backup are back.
    func testARequestRestoredWhileReceivedMoneyIsLookedForIsLookedForToo() async throws {
        let (here, restored) = (sentOrder(), sentOrder())
        await start(here, .requested)
        let (looks, ends, paidAtMs) = (Counter(), AsyncStream<Void>.makeStream(), paidAt.paykitMs)
        let host = host(received: PaykitReceivedPayments { order in
            _ = looks.next()
            for await _ in ends.stream {}
            return order.id == here.id ? nil : PaykitReceivedPayment(rail: .onchain, paidAtMs: paidAtMs)
        }, now: { [paidAt] in paidAt })
        let look = Task { await host.checkReceivedPayments() }
        try await waitUntil { looks.count == 1 }

        var copy = restored
        copy.requestHash = Data([6])
        try host.restore([copy])
        await host.followRead(of: wallet)
        ends.continuation.finish()
        await look.value

        XCTAssertEqual(orders.saved.map(\.id), [here.id, restored.id])
        XCTAssertEqual(orders.saved.map { $0.shownStatus(at: paidAt) }, [.requested, .paid])
    }

    /// Paykit can answer once and for all that a payment isn't credited, so what it found then is told only then.
    func testARequestIsListedBeforeItsPaymentIsLookedAtAndItsPayerNamed() async throws {
        await wallet.set(sendResult: .success(queued))
        let named = OSAllocatedUnfairLock(initialState: [String?]())
        let sent = try await host().sendRequest(
            to: key(2).publicKey, offer: offer(.init(asset: .btc, atomic: 1500), sats: 1500, takesUsdt: true), note: "Coffee", expiresAt: nil
        )
        let found = PaykitUsdtReceived(transfer: "0xab:1", units: 1, receivedAtMs: startMs)
        try await wallet.set(activity: [[recordOfLastSent(status: .proofReceived, attemptId: "a1")]])
        try orders.save([])
        let host = host(namePayers: { [orders] in
            let saved = orders?.saved ?? []
            named.withLock { $0.append(PaykitSentRequest.payer(forAddresses: ["bcrt1qown"], in: saved)) }
            return true
        })
        await wallet.set(receiptMsgIdOfRecord: { _ in
            host.usdtReceived(attemptId: "a1", found)
            throw WalletError.RetryLater(failure: PaykitFakeFailure(code: "maybe_credited"))
        })

        host.noteRead(wallet, end: .complete)
        await host.afterReceive(wallet)

        XCTAssertEqual(orders.saved.map(\.requestHash), [sent.requestHash])
        XCTAssertEqual(orders.saved.map(\.status), [.proofReceived])
        XCTAssertEqual(orders.saved.map(\.usdtReceived), [found])
        try await waitUntil { named.withLock { !$0.isEmpty } }
        await host.ordersSettled()
        XCTAssertEqual(named.withLock { $0 }, [sent.payer])
    }

    /// Another phone was restored and listed it from its record, under an ID of its own and with the note as the record has it.
    func testABackupsCopyTellsThatAnUnclearSendWentOut() async throws {
        await wallet.set(sendResult: .success(queued))
        let host = host()
        for note in ["Coffee", "", "Lunch\nand coffee", "bitkit-0a1b2c3d"] {
            try orders.save([])
            let sent = try await host.sendRequest(
                to: key(2).publicKey, sats: 1500, note: note, expiresAt: Date(paykitMs: expiresAtMs), endpoints: Self.ownEndpoints
            )
            let record = try await recordOfLastSent()
            await wallet.set(activity: [[record]])
            let unclear = Self.unclear(sent)
            let copy = try XCTUnwrap(PaykitSentRequest(oneTime: record).flatMap(PaykitBackedUpRequest.init)?.order(id: UUID()))

            try orders.save([unclear])
            try host.restore([copy])
            XCTAssertEqual(orders.saved.map(\.id), [sent.id], note)
            XCTAssertEqual(orders.saved.map(\.requestHash), [sent.requestHash], note)
            host.noteRead(wallet, end: .complete)
            await host.afterReceive(wallet)
            XCTAssertEqual(orders.saved.map(\.id), [sent.id], note)
            XCTAssertEqual(orders.saved.map(\.status), [.requested], note)

            var twin = try XCTUnwrap(PaykitBackedUpRequest(sent)?.order(id: UUID()))
            twin.requestHash = nil
            twin.status = .sending
            let other = PaykitSentRequest(
                id: UUID(), payer: sent.payer, sats: sent.sats, note: "Tea", createdAt: sent.createdAt, expiresAt: sent.expiresAt,
                invoice: sent.invoice, address: sent.address
            )
            var otherUsdt = unclear
            otherUsdt.usdtUnits = 1
            let others = [("either could be it", [unclear, twin]), ("another request", [other]), ("another USDT amount", [otherUsdt])]
            for (name, saved) in others {
                try orders.save(saved)
                try host.restore([copy])
                XCTAssertEqual(orders.saved, saved + [copy], name)
            }
        }
    }

    /// One phone listed it from Paykit's record, which doesn't have what the other phone learned besides.
    func testABackupsCopyAddsWhatOnlyItKnowsOfARequest() async throws {
        await wallet.set(sendResult: .success(queued))
        let host = host()
        var sent = try await host.sendRequest(to: key(2).publicKey, sats: 1500, note: "Coffee", expiresAt: nil, endpoints: Self.ownEndpoints)
        (sent.status, sent.msgId) = (.requested, nil)
        let record = try await recordOfLastSent()
        let paidAtMs = sent.createdAt.paykitMs + dayMs
        let usdt = PaykitUsdtReceived(transfer: "0xab:1", units: 1, receivedAtMs: paidAtMs)
        var (failed, paid, credited) = (sent, sent, sent)
        failed.status = .failed
        (paid.paidAtMs, paid.paidWith) = (paidAtMs, .lightning)
        (credited.status, credited.usdtReceived) = (.paid, usdt)
        credited.receipt = PaykitSentReceipt(msgId: "receipt", state: .sent, payments: [usdt.transfer])
        // A proof named the same transfer for another request, which it doesn't pay.
        var uncredited = try XCTUnwrap(PaykitBackedUpRequest(sent)?.order(id: UUID()))
        (uncredited.requestHash, uncredited.status) = (Data([9]), .proofReceived)
        (uncredited.usdtUnits, uncredited.usdtReceived) = (2, usdt)
        XCTAssertEqual(uncredited.usdtPaymentFit, .underpaid)
        for id in [sent.id, UUID()] {
            func restore(_ known: PaykitSentRequest) throws -> PaykitSentRequest {
                try host.restore([XCTUnwrap(PaykitBackedUpRequest(known)?.order(id: id))])
                return try XCTUnwrap(orders.saved.last)
            }
            await wallet.set(activity: [[record]])
            try orders.save([sent])
            XCTAssertEqual(try restore(sent), sent)
            XCTAssertEqual(try restore(failed).status, .failed)
            host.noteRead(wallet, end: .complete)
            await host.afterReceive(wallet)
            XCTAssertEqual(orders.saved.map(\.status), [.failed], "Its record still reads requested")

            try orders.save([sent])
            let received = try restore(paid)
            XCTAssertEqual([received.paidAtMs, received.paidWith == .lightning ? 1 : 0], [paidAtMs, 1])
            XCTAssertEqual(received.shownStatus(), .paid)
            (paid.paidAtMs, paid.paidWith) = (paidAtMs + 1, .onchain)
            XCTAssertEqual(try restore(paid), received, "What is known here stays")
            (paid.paidAtMs, paid.paidWith) = (paidAtMs, .lightning)

            await wallet.set(activity: [[]])
            try orders.save([sent])
            XCTAssertEqual(try restore(credited).usdtReceived, usdt)
            await host.afterReceive(wallet)
            XCTAssertEqual(orders.saved.map { $0.shownStatus() }, [.paid], "Paykit has no record of it on this phone")
            XCTAssertEqual(orders.saved.map(\.receiptState), [.sent])
            XCTAssertEqual(orders.saved.map(\.usdtPaymentFit), [.verified])

            // One transfer shows with one request only, the one it was credited to, whichever is here first.
            try orders.save([uncredited, sent])
            _ = try restore(credited)
            XCTAssertEqual(orders.saved.map(\.usdtPaymentFit), [nil, .verified])
            XCTAssertEqual(orders.saved.map { $0.shownStatus() }, [.proofReceived, .paid])
            try orders.save([credited])
            try host.restore([uncredited])
            XCTAssertEqual(orders.saved.map(\.usdtPaymentFit), [.verified, nil])
            XCTAssertEqual(orders.saved.map { $0.shownStatus() }, [.paid, .proofReceived])
        }
    }

    /// Paykit's records on a restored wallet can be older than the wallet backup.
    func testARequestRestoredAsPaidStaysPaidWhileItsRecordDoesNotSaySo() async throws {
        let sent = sentOrder()
        let hour = Date(timeIntervalSince1970: TimeInterval(startMs) / 1000 + 60 * 60)
        let sentReceipt = PaykitSentReceipt(msgId: "m", state: .sent, payments: ["hash"])
        for (paidAtMs, receipt) in [(nil, nil), (nil, sentReceipt), (startMs, sentReceipt), (startMs, nil)] {
            for record in [PayeeStatus.requested, .accepted, .proofReceived] {
                var paid = sent
                (paid.status, paid.paidAtMs, paid.receipt) = (.paid, paidAtMs, receipt)
                await start(sent, record)
                try orders.save([])
                let host = host(now: { hour })
                try host.restore([XCTUnwrap(PaykitBackedUpRequest(paid)?.order(id: UUID()))])

                for _ in 0 ..< 2 {
                    await host.followRead(of: wallet)
                }

                XCTAssertEqual(orders.saved.map { $0.shownStatus() }, [.paid], "\(record)")
                XCTAssertEqual(orders.saved.map(\.receiptState), [receipt?.state])
                // One paid without a proof is still ended at the payer, who could pay it again.
                let cancelled = await wallet.cancelledRecords
                let isOpenThere = receipt == nil && paidAtMs != nil && record != .proofReceived
                XCTAssertEqual(cancelled.isEmpty, !isOpenThere, "\(record)")
            }
        }
    }

    /// Its record reads requested on every phone, though nobody can pay it any more.
    func testARequestThatEndedWithItsAppIsCanceledAfterARestoreWhicheverComesFirst() async throws {
        await wallet.set(sendResult: .success(queued))
        let host = host()
        var sent = try await host.sendRequest(to: key(2).publicKey, sats: 1500, note: "Coffee", expiresAt: nil, endpoints: Self.ownEndpoints)
        (sent.status, sent.msgId) = (.requested, nil)
        try orders.save([sent])
        try await wallet.set(activity: [[recordOfLastSent()]])
        host.appWasRemoved(Data([7]))
        let copy = try XCTUnwrap(PaykitBackedUpRequest(XCTUnwrap(orders.saved.last))?.order(id: UUID()))
        func readFeed() async {
            host.noteRead(wallet, end: .complete)
            await host.afterReceive(wallet)
        }
        for isReadFirst in [true, false] {
            try orders.save([])
            if isReadFirst {
                await readFeed()
            }
            XCTAssertEqual(orders.saved.map(\.status), isReadFirst ? [.requested] : [])

            try host.restore([copy])
            XCTAssertEqual(orders.saved.map(\.status), [.cancelled], "Read first: \(isReadFirst)")
            await readFeed()
            XCTAssertEqual(orders.saved.map(\.status), [.cancelled], "Read first: \(isReadFirst)")
        }

        // What the payer did counts more, whether this phone knows of it before or after.
        for status in [PaykitSentRequest.Status.accepted, .proofReceived, .paid] {
            sent.status = status
            try orders.save([sent])
            try host.restore([copy])
            XCTAssertEqual(orders.saved.map(\.status), [status])
        }
        try orders.save([copy])
        try await wallet.set(activity: [[recordOfLastSent(status: .accepted)]])
        await readFeed()
        XCTAssertEqual(orders.saved.map(\.status), [.accepted])
    }

    /// The older of two backups can have a request as still being sent. Its message is on the phone that sent it.
    func testARequestRestoredAsBeingSentEndsAsAnotherBackupSaysWhicheverComesFirst() async throws {
        await wallet.set(sendResult: .success(queued))
        let host = host()
        let sent = try await host.sendRequest(to: key(2).publicKey, sats: 1500, note: "Coffee", expiresAt: nil, endpoints: Self.ownEndpoints)
        XCTAssertEqual(sent.status, .sending)
        XCTAssertEqual(sent.msgId, "m1")
        try await wallet.set(activity: [[recordOfLastSent()]])
        func copy(_ status: PaykitSentRequest.Status) throws -> PaykitSentRequest {
            var known = sent
            known.status = status
            return try XCTUnwrap(PaykitBackedUpRequest(known)?.order(id: UUID()))
        }
        for status in [PaykitSentRequest.Status.failed, .cancelled] {
            for copies in [[.sending, status], [status, .sending]] {
                try orders.save([])

                for known in copies {
                    try host.restore([copy(known)])
                }
                XCTAssertEqual(orders.saved.map(\.status), [status], "\(copies)")
                host.noteRead(wallet, end: .complete)
                await host.afterReceive(wallet)
                XCTAssertEqual(orders.saved.map(\.status), [status], "\(copies)")
            }

            // How the send of one from this phone ended is known here.
            try orders.save([sent])
            try host.restore([copy(status)])
            XCTAssertEqual(orders.saved.map(\.status), [.sending])
        }
    }

    /// Two requests that take USDT alone have the same address, and without an expiry nothing tells them apart.
    func testARequestThatNeverWentOutHidesNoLaterOneOfTheSameTerms() async throws {
        await wallet.set(sendResult: .success(queued))
        let host = host()
        let usdt = try offer(.init(asset: .usd, atomic: 550), sats: 0, takesUsdt: true)
        let sent = try await host.sendRequest(to: key(2).publicKey, offer: usdt, note: "Coffee", expiresAt: nil)
        try await wallet.set(activity: [[recordOfLastSent()]])
        var failed = Self.unclear(sent)
        failed.status = .failed
        try orders.save([failed])

        host.noteRead(wallet, end: .complete)
        await host.afterReceive(wallet)

        XCTAssertEqual(orders.saved.map(\.requestHash), [nil, sent.requestHash])
        XCTAssertEqual(orders.saved.map(\.status), [.failed, .requested])
    }

    func testOnlyARequestBitkitSentAndCanShowIsListedFromItsRecord() async throws {
        await wallet.set(sendResult: .success(queued))
        let host = host()
        _ = try await host.sendRequest(
            to: key(2).publicKey, offer: offer(.init(asset: .usd, atomic: 550), sats: 5500, takesUsdt: true), note: "Coffee", expiresAt: nil
        )
        let own = try await recordOfLastSent()
        var shop = own
        shop.label = "shop"
        var withoutHash = own
        withoutHash.requestHash = nil
        var withoutAddress = own
        withoutAddress.destination = .any
        var unknownAsset = own
        unknownAsset.amount = Amount(asset: "doge", value: "1")
        var withoutRate = own
        withoutRate.conversion = nil
        var withDamagedRate = own
        withDamagedRate.destination = .endpoints(endpoints: Self.ownEndpoints)
        withDamagedRate.conversion = .fixed(rates: [ConversionRate(asset: PaykitBitcoin.asset, value: "-")])
        var withoutEndpoints = own
        withoutEndpoints.destination = .endpoints(endpoints: [])
        var withDeadline = own
        withDeadline.paymentDeadlineMs = expiresAtMs
        var bitcoinWithDeadline = own
        bitcoinWithDeadline.amount = PaykitBitcoin.amount(sats: 5500)
        bitcoinWithDeadline.destination = .endpoints(endpoints: Self.ownEndpoints)
        bitcoinWithDeadline.proposalExpiresAtMs = expiresAtMs
        bitcoinWithDeadline.paymentDeadlineMs = expiresAtMs + 86_400_000
        for record in [
            shop, withoutHash, withoutAddress, unknownAsset, withoutRate, withDamagedRate, withoutEndpoints, withDeadline, bitcoinWithDeadline,
        ] {
            try orders.save([])
            await wallet.set(activity: [[record]])
            host.noteRead(wallet, end: .complete)
            await host.afterReceive(wallet)
            XCTAssertEqual(orders.saved, [])
        }

        await wallet.set(activity: [[own, own]])
        await host.afterReceive(wallet)
        XCTAssertEqual(orders.saved.map(\.requestHash), [own.requestHash])
    }

    /// The order may still be linked to that record, or Paykit may be sending it right now.
    func testARecordThatMayBeOfAnUnclearSendGetsNoRowOfItsOwn() async throws {
        await wallet.set(sendResult: .success(queued))
        let host = host()
        _ = try await host.sendRequest(to: key(2).publicKey, sats: 1500, note: "Coffee", expiresAt: nil, endpoints: Self.ownEndpoints)
        var record = try await recordOfLastSent()
        record.amount = PaykitBitcoin.amount(sats: 1600)
        await wallet.set(activity: [[record]])
        var unclear = try Self.unclear(XCTUnwrap(orders.saved.first))
        try orders.save([unclear])
        host.noteRead(wallet, end: .complete)

        try await host.followOrders(wallet)
        XCTAssertEqual(orders.saved, [unclear])

        unclear.status = .failed
        try orders.save([unclear])
        try await host.followOrders(wallet)
        XCTAssertEqual(orders.saved.map(\.requestHash), [nil, record.requestHash], "It never went out, so the record is of another one")
    }

    /// Two requests that take USDT alone have the same address, so with the same note nothing else tells them apart.
    func testARecordWithAnotherExpiryIsListedAsAnotherRequest() async throws {
        await wallet.set(sendResult: .success(queued))
        let host = host()
        let usdt = try offer(.init(asset: .usd, atomic: 550), sats: 0, takesUsdt: true)
        let unclear = try await Self.unclear(
            host.sendRequest(to: key(2).publicKey, offer: usdt, note: "Coffee", expiresAt: Date(paykitMs: expiresAtMs))
        )
        // An order from the wallet backup can be a millisecond off.
        for (expiry, isIts) in [(expiresAtMs, true), (expiresAtMs - 1, true), (expiresAtMs + 60000, false), (nil, false)] as [(UInt64?, Bool)] {
            var record = try await recordOfLastSent()
            record.proposalExpiresAtMs = expiry
            record.paymentDeadlineMs = expiry.map { $0 + 86_400_000 }
            await wallet.set(activity: [[record]])
            try orders.save([unclear])
            host.noteRead(wallet, end: .complete)

            await host.afterReceive(wallet)

            let name = String(describing: expiry)
            XCTAssertEqual(orders.saved.map(\.requestHash), isIts ? [record.requestHash] : [nil, record.requestHash], name)
            XCTAssertEqual(orders.saved.map(\.status), isIts ? [.requested] : [.failed, .requested], name)
        }
    }

    func testARequestToABlockedContactListedFromItsRecordStaysHidden() async throws {
        await wallet.set(sendResult: .success(queued))
        let host = host()
        let payer = try key(2)
        _ = try await host.sendRequest(to: payer.publicKey, sats: 1500, note: "Coffee", expiresAt: nil, endpoints: Self.ownEndpoints)
        try await wallet.set(activity: [[recordOfLastSent()]])
        try orders.save([])
        await wallet.set(blocked: [payer.bytes])
        host.noteRead(wallet, end: .complete)

        await host.afterReceive(wallet)

        let hidden = try await host.sentRequests()
        XCTAssertEqual(hidden, [])
        await wallet.set(blocked: [])
        let shown = try await host.sentRequests()
        XCTAssertEqual(shown.count, 1)
    }

    func testDollarSubscriptionFixesParityForFuturePayments() async throws {
        await wallet.set(sendResult: .success(queued))
        let price = Bitkit.PaykitAmount(asset: .usd, atomic: 550)

        let order = try await host().sendSubscription(proposal(price, endpoints: [PaykitUsdt.identifier]), to: key(2).publicKey)

        let drafts = await wallet.drafts
        let sent = try XCTUnwrap(drafts.first?.draft)
        XCTAssertEqual(sent.amount, Amount(asset: "usd", value: "5.5"))
        XCTAssertEqual(sent.acceptedEndpointIdentifiers, [PaykitUsdt.identifier])
        XCTAssertEqual(sent.conversion, .fixed(rates: [ConversionRate(asset: "usdt", value: "1")]))
        XCTAssertEqual(PaykitSubscription(order)?.price, price)
    }

    func testASubscriptionWithoutAPriceANameOrAMethodIsNotProposed() async throws {
        await wallet.set(sendResult: .success(queued))
        var unnamed = proposal()
        unnamed.name = " "
        let drafts = [proposal(Bitkit.PaykitAmount(asset: .btc, atomic: 0)), unnamed, proposal(endpoints: []), proposal(endpoints: nil)]

        for draft in drafts {
            do {
                _ = try await host().sendSubscription(draft, to: key(2).publicKey)
                XCTFail("Nothing to propose: \(draft)")
            } catch {
                XCTAssertEqual(error as? PaykitRequestsError, .requestUnavailable)
            }
        }
        let sent = await wallet.drafts
        XCTAssertTrue(sent.isEmpty)
        XCTAssertTrue(orders.saved.isEmpty)
    }

    func testSubscriptionRevalidatesAfterIconUploadBeforeEnqueue() async throws {
        let wallet = try XCTUnwrap(wallet)
        let other = FakeWallet(plans: plans, orders: orders)
        await other.set(sendResult: .success(queued))
        await wallet.set(sendResult: .success(queued))

        for change in ["unchanged", "expired", "cleared", "identity"] {
            let open = OSAllocatedUnfairLock<PaykitRequestsWallet?>(initialState: wallet)
            let uploads = OSAllocatedUnfairLock<[(icon: Data, identity: String)]>(initialState: [])
            let clock = OSAllocatedUnfairLock(initialState: Date())
            try orders.save([])
            let before = await wallet.drafts.count
            let service = host(
                uploadIcon: { icon, identity in
                    uploads.withLock { $0.append((icon, identity)) }
                    switch change {
                    case "expired": clock.withLock { $0 += 2 * 60 * 60 }
                    case "cleared": open.withLock { $0 = nil }
                    case "identity": open.withLock { $0 = other }
                    default: break
                    }
                    return "pubky://creator/icon"
                },
                openWallet: { open.withLock { $0 } },
                now: { clock.withLock { $0 } }
            )
            do {
                let order = try await service.sendSubscription(
                    proposal(iconData: Data([1])), to: key(2).publicKey
                )
                XCTAssertEqual(change, "unchanged")
                XCTAssertEqual(PaykitSubscription(order)?.metadata.iconURI, "pubky://creator/icon")
            } catch {
                XCTAssertNotEqual(change, "unchanged")
                XCTAssertEqual(error as? PaykitRequestsError, change == "expired" ? .requestExpired : .walletUnavailable, change)
            }
            XCTAssertEqual(uploads.withLock { $0.map(\.icon) }, [Data([1])], change)
            XCTAssertEqual(uploads.withLock { $0.map(\.identity) }, try [key(9).publicKey], "Only the wallet's own identity may take it")
            let sent = await wallet.drafts.count - before
            XCTAssertEqual(sent, change == "unchanged" ? 1 : 0, change)
            XCTAssertEqual(orders.saved.count, change == "unchanged" ? 1 : 0, change)
        }
        let elsewhere = await other.drafts
        XCTAssertTrue(elsewhere.isEmpty, "Another identity never sends it")
    }

    func testNothingGoesOutFromAnotherWalletThanItWasMadeWith() async throws {
        let wallet = try XCTUnwrap(wallet)
        let other = FakeWallet(plans: plans, orders: orders)
        await wallet.set(sendResult: .success(queued))
        await other.set(sendResult: .success(queued))
        let payer = try key(2).publicKey
        let sends: [(PaykitWalletRequests) async throws -> PaykitSentRequest] = [
            { try await $0.sendSubscription(self.proposal(), to: payer) },
            { try await $0.sendRequest(to: payer, sats: 1500, note: "Coffee", expiresAt: nil, endpoints: Self.ownEndpoints) },
        ]

        for send in sends {
            // Another identity signs in before it goes out.
            let opened = OSAllocatedUnfairLock(initialState: 0)
            let service = host(openWallet: {
                opened.withLock {
                    $0 += 1
                    return $0 == 1 ? wallet : other
                }
            })
            do {
                _ = try await send(service)
                XCTFail("expected no wallet")
            } catch {
                XCTAssertEqual(error as? PaykitRequestsError, .walletUnavailable)
            }
        }

        let drafts = await (wallet.drafts, other.drafts)
        XCTAssertTrue(drafts.0.isEmpty && drafts.1.isEmpty)
        XCTAssertTrue(orders.saved.isEmpty)
    }

    func testOversizedCreatorProposalIsRejectedBeforeIconUploadOrEnqueue() async throws {
        let uploads = OSAllocatedUnfairLock(initialState: 0)
        let service = host(uploadIcon: { _, _ in
            uploads.withLock { $0 += 1 }
            return "pubky://creator/icon"
        })

        for iconData in [nil, Data([0, 1, 2])] as [Data?] {
            do {
                let draft = proposal(description: String(repeating: "👩‍👩‍👧‍👦", count: 1024), iconData: iconData)
                _ = try await service.sendSubscription(draft, to: key(2).publicKey)
                XCTFail("Oversized proposals must be rejected before external writes")
            } catch {
                XCTAssertEqual(error as? PaykitRequestsError, .subscriptionTooLong)
            }
        }

        XCTAssertEqual(uploads.withLock { $0 }, 0)
        let drafts = await wallet.drafts
        XCTAssertTrue(drafts.isEmpty)
        XCTAssertTrue(orders.saved.isEmpty)
    }

    func testAPausedPhoneRefusesAProposalBeforeItsIconIsUploaded() async throws {
        PaykitWalletPause.shared.set(true)
        defer { PaykitWalletPause.shared.set(false) }
        let uploads = OSAllocatedUnfairLock(initialState: 0)
        let service = host(uploadIcon: { _, _ in
            uploads.withLock { $0 += 1 }
            return "pubky://creator/icon"
        })

        do {
            _ = try await service.sendSubscription(proposal(iconData: Data([1])), to: key(2).publicKey)
            XCTFail("expected a refusal")
        } catch {
            XCTAssertTrue(PaykitWalletPause.isRefusal(error), "The user reads that another phone goes on with the wallet: \(error)")
        }

        XCTAssertEqual(uploads.withLock { $0 }, 0)
    }

    /// Its task is cancelled only a moment after it ended.
    func testAProposalThatEndedUploadsNoIcon() async throws {
        let uploads = OSAllocatedUnfairLock(initialState: 0)
        let service = host(uploadIcon: { _, _ in
            uploads.withLock { $0 += 1 }
            return "pubky://creator/icon"
        })
        let sending = PaykitRequestSend()
        sending.end(PaykitRequestSendError.offline)

        do {
            _ = try await service.sendSubscription(proposal(iconData: Data([1])), to: key(2).publicKey, as: sending)
            XCTFail("It ended")
        } catch PaykitRequestSendError.offline {}

        XCTAssertEqual(uploads.withLock { $0 }, 0)
    }

    func testAProposalTheUserLeftAsTheWalletOpenedUploadsNoIcon() async throws {
        let wallet = try XCTUnwrap(wallet)
        let sending = PaykitRequestSend()
        let uploads = OSAllocatedUnfairLock(initialState: 0)
        let over = expectation(description: "The proposal goes no further")
        let service = host(
            uploadIcon: { _, _ in
                uploads.withLock { $0 += 1 }
                return "pubky://creator/icon"
            },
            openWallet: {
                sending.leave()
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(5))
                }
                return wallet
            }
        )

        do {
            _ = try await run(sending) {
                defer { over.fulfill() }
                return try await service.sendSubscription(self.proposal(iconData: Data([1])), to: self.key(2).publicKey, as: sending)
            }
            XCTFail("The user believes it was stopped")
        } catch is CancellationError {}

        await fulfillment(of: [over], timeout: 5)
        XCTAssertEqual(uploads.withLock { $0 }, 0)
    }

    func testANamePaykitRefusesAsksToShortenItAndLeavesNoOrder() async throws {
        await wallet.set(sendResult: .failure(WalletError.InvalidInput(field: "payment_reference")))

        do {
            _ = try await host().sendSubscription(proposal(), to: key(2).publicKey)
            XCTFail("expected a refusal")
        } catch {
            XCTAssertEqual(error as? PaykitRequestsError, .subscriptionTooLong)
        }

        XCTAssertTrue(orders.saved.isEmpty, "A proposal that never went out isn't shown as sending")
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

    func testACreditPaykitCantTellIsAskedForOnce() async throws {
        let oneTime = payee(1, hash: Data(repeating: 6, count: 32), status: .proofReceived)
        var subscription = payee(2, hash: Data(repeating: 7, count: 32), status: .accepted, recurring: true)
        let period = BillingPeriod(startsAt: 0, endsAt: 1)
        subscription.periods = [
            PeriodView(record: Data([20]), billingPeriod: period, details: [], paid: true, credited: false, receipt: nil),
        ]
        var changedOneTime = oneTime
        changedOneTime.divergent = true
        var changedSubscription = subscription
        changedSubscription.periods[0].details = [
            PeriodDetailsView(msgId: "m1", appId: Data([9]), createdAtMs: 1, expiresAtMs: 2, endpointIds: [], rates: []),
        ]
        for (code, isAskedAgain) in [("maybe_credited", false), ("settlement_bucket_full", false), ("dispatch_unavailable", true)] {
            let wallet = FakeWallet(plans: plans, orders: orders)
            await wallet.set(receiptMsgIdOfRecord: { _ in throw WalletError.RetryLater(failure: PaykitFakeFailure(code: code)) })
            await wallet.set(activity: [[oneTime, subscription]])
            let host = host()
            host.noteRead(wallet, end: .complete)

            for _ in 0 ..< 3 {
                try await host.followOrders(wallet)
            }
            let asked = [Data([1]), Data([20])]
            var expected = isAskedAgain ? asked + asked + asked : asked
            var confirmed = await wallet.confirmedRecords
            XCTAssertEqual(confirmed, expected, code)

            await wallet.set(activity: [[changedOneTime, changedSubscription]])
            try await host.followOrders(wallet)
            try await host.followOrders(wallet)
            expected += isAskedAgain ? asked + asked : asked
            confirmed = await wallet.confirmedRecords
            XCTAssertEqual(confirmed, expected, "\(code), once the records changed")

            let opened = FakeWallet(plans: plans, orders: orders)
            await opened.set(receiptMsgIdOfRecord: { _ in throw WalletError.RetryLater(failure: PaykitFakeFailure(code: code)) })
            await opened.set(activity: [[changedOneTime, changedSubscription]])
            host.noteRead(opened, end: .complete)
            try await host.followOrders(opened)
            confirmed = await opened.confirmedRecords
            XCTAssertEqual(confirmed, asked, "\(code), by the wallet opened anew")
        }
    }

    /// What this wallet sold, a one-time request and a subscription, each with a payment that waits for its credit at record 1.
    private func paidRecords() -> [(name: String, waiting: PayeeRequest, changed: PayeeRequest)] {
        let request = payee(1, hash: Data(repeating: 6, count: 32), status: .proofReceived)
        var changedRequest = request
        changedRequest.divergent = true
        var subscription = payee(2, hash: Data(repeating: 6, count: 32), status: .accepted, recurring: true)
        subscription.periods = [PeriodView(
            record: Data([1]), billingPeriod: BillingPeriod(startsAt: 0, endsAt: 1), details: [], paid: true, credited: false, receipt: nil
        )]
        var changedSubscription = subscription
        changedSubscription.periods[0].details = [
            PeriodDetailsView(msgId: "m1", appId: Data([9]), createdAtMs: 1, expiresAtMs: 2, endpointIds: [], rates: []),
        ]
        return [("request", request, changedRequest), ("subscription", subscription, changedSubscription)]
    }

    func testAPaymentThatStillConfirmsIsAskedForByEachReadAndBackedUpOnceAndAgainOnceCredited() async throws {
        let told = OSAllocatedUnfairLock(initialState: 0)
        let observer = NotificationCenter.default.addObserver(
            forName: PaykitWalletRequests.changedNotification, object: nil, queue: nil
        ) { _ in
            told.withLock { $0 += 1 }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        for (name, waiting, _) in paidRecords() {
            let wallet = FakeWallet(plans: plans, orders: orders)
            let activityReads = Counter()
            await wallet.set(beforeActivity: { _ = activityReads.next() })
            await wallet.set(activity: [[waiting]])
            let host = host()
            storeChanges.withLock { $0 = 0 }
            try await host.followOrders(wallet)
            XCTAssertEqual(storeChanges.withLock { $0 }, 1, name)

            let reads = activityReads.count
            told.withLock { $0 = 0 }
            for _ in 0 ..< 2 {
                try await host.followOrders(wallet)
            }
            XCTAssertEqual(storeChanges.withLock { $0 }, 1, name)
            XCTAssertEqual(activityReads.count, reads + 2, name)
            XCTAssertEqual(told.withLock { $0 }, 0, name)
            var confirmed = await wallet.confirmedRecords
            XCTAssertEqual(confirmed.count, 3, name)

            await wallet.set(receiptMsgId: "receipt")
            try await host.followOrders(wallet)
            XCTAssertEqual(storeChanges.withLock { $0 }, 2, name)
            XCTAssertEqual(activityReads.count, reads + 4, name)
            XCTAssertEqual(told.withLock { $0 }, 1, name)
            confirmed = await wallet.confirmedRecords
            XCTAssertEqual(confirmed.count, 4, name)
        }
    }

    func testAPaymentThatStillConfirmsIsBackedUpAgainOnceItsRecordChangedOrTheWalletOpenedAnew() async throws {
        for (name, waiting, changed) in paidRecords() {
            let host = host()
            storeChanges.withLock { $0 = 0 }
            let wallet = FakeWallet(plans: plans, orders: orders)
            let opened = FakeWallet(plans: plans, orders: orders)
            for (index, (wallet, record)) in [(wallet, waiting), (wallet, changed), (opened, changed)].enumerated() {
                await wallet.set(activity: [[record]])
                for _ in 0 ..< 2 {
                    try await host.followOrders(wallet)
                }
                XCTAssertEqual(storeChanges.withLock { $0 }, index + 1, name)
            }
        }
    }

    func testWhatPaykitCreditedNothingForIsForgottenWithItsReceiptAndAsTheWalletCloses() async throws {
        for (name, waiting, _) in paidRecords() {
            let wallet = FakeWallet(plans: plans, orders: orders)
            await wallet.set(activity: [[waiting]])
            let host = host()
            storeChanges.withLock { $0 = 0 }
            try await host.followOrders(wallet)
            await wallet.set(receiptMsgId: "receipt")
            try await host.followOrders(wallet)
            await wallet.set(receiptMsgId: nil)
            XCTAssertEqual(storeChanges.withLock { $0 }, 2, name)

            try await host.followOrders(wallet)
            XCTAssertEqual(storeChanges.withLock { $0 }, 3, "\(name): the receipt came since")
            await host.walletClosed()
            try await host.followOrders(wallet)
            XCTAssertEqual(storeChanges.withLock { $0 }, 4, "\(name): the wallet closed since")
        }
    }

    /// The wallet can close, with its last backup, before another read of the feed.
    func testTheNoticesAreCheckedRightAfterPaykitWasAskedToCreditAPayment() async {
        for (name, waiting, _) in paidRecords() {
            let wallet = FakeWallet(plans: plans, orders: orders)
            let checked = OSAllocatedUnfairLock(initialState: [[String]]())
            let host = host(noticesStand: { notices in checked.withLock { $0.append(notices.map(\.id)) } })
            await host.afterReceive(wallet)
            XCTAssertEqual(checked.withLock { $0 }, [], "\(name): nothing was asked")

            await wallet.set(activity: [[waiting]])
            await host.afterReceive(wallet)
            await wallet.set(notices: [.fake("elsewhere", .settlementCreditedElsewhere)])
            await host.afterReceive(wallet)
            _ = await host.showLoaded(wallet)

            XCTAssertEqual(checked.withLock { $0 }, [[], ["elsewhere"], ["elsewhere"]], name)
        }
    }

    func testAUsdtTransferFoundByALaterReadIsToldThoughPaykitCreditsNothingForIt() async throws {
        let order = usdtOrder()
        await start(order, .proofReceived)
        await wallet.set(activity: [[payee(1, hash: order.requestHash, status: .proofReceived, attemptId: "a")]])
        let host = host()
        try await host.followOrders(wallet)
        let received = transfer(units: 5_000_000)
        await wallet.set(receiptMsgId: nil, duringConfirm: { host.usdtReceived(attemptId: "a", received) })
        let told = OSAllocatedUnfairLock(initialState: 0)
        let observer = NotificationCenter.default.addObserver(
            forName: PaykitWalletRequests.changedNotification, object: nil, queue: nil
        ) { _ in
            told.withLock { $0 += 1 }
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        for _ in 0 ..< 2 {
            try await host.followOrders(wallet)
        }

        XCTAssertEqual(orders.saved.first?.usdtReceived, received)
        XCTAssertEqual(told.withLock { $0 }, 1)
    }

    func testACreditPaykitCantTellYetIsAskedForUntilItCan() async throws {
        let oneTime = payee(1, hash: Data(repeating: 6, count: 32), status: .proofReceived)
        await wallet.set(receiptMsgIdOfRecord: { _ in throw WalletError.RetryLater(failure: PaykitFakeFailure(code: "maybe_credited")) })
        await wallet.set(activity: [[oneTime]])
        let host = host()

        // With records still to be listed, the answer can change by itself.
        host.noteRead(wallet, end: .incomplete)
        try await host.followOrders(wallet)
        try await host.followOrders(wallet)
        host.noteRead(wallet, end: .complete)
        try await host.followOrders(wallet)
        try await host.followOrders(wallet)
        var confirmed = await wallet.confirmedRecords
        XCTAssertEqual(confirmed.count, 3)

        // Once reconciled, the wallet may tell, of the same record.
        host.walletReconciled()
        await wallet.set(receiptMsgIdOfRecord: { _ in "receipt" })
        try await host.followOrders(wallet)
        confirmed = await wallet.confirmedRecords
        XCTAssertEqual(confirmed.count, 4)
    }

    /// As a new app of the identity asks for once, which Paykit doesn't do by itself.
    func testACreditPaykitCouldntTellIsAskedForAgainOnceTheWalletIsReconciled() async throws {
        await wallet.set(receiptMsgIdOfRecord: { _ in throw WalletError.RetryLater(failure: PaykitFakeFailure(code: "maybe_credited")) })
        await wallet.set(activity: [[payee(1, hash: Data(repeating: 6, count: 32), status: .proofReceived)]])
        let host = host()
        host.noteRead(wallet, end: .complete)
        try await host.followOrders(wallet)

        for (resolved, asks) in [(nil, 1), ([PaymentOutcome](), 2)] {
            await wallet.set(reconciled: resolved)
            try? await host.reconcile(wallet)
            try await host.followOrders(wallet)
            try await host.followOrders(wallet)
            let confirmed = await wallet.confirmedRecords
            XCTAssertEqual(confirmed.count, asks, "reconciled: \(resolved != nil)")
        }
    }

    func testEachCreditedPeriodKeepsTheReceiptOfItsPayment() async throws {
        let hash = Data(repeating: 6, count: 32)
        var order = try sentOrder(to: key(2).publicKey)
        order.frequency = .monthly
        order.requestHash = hash
        try orders.save([order])
        func activity(credited: Int, paid: Int) -> [PayeeRequest] {
            var request = payee(2, hash: hash, status: .accepted, recurring: true)
            request.periods = (0 ..< paid).map { index in
                let period = BillingPeriod(startsAt: UInt64(index), endsAt: UInt64(index + 1))
                return PeriodView(
                    record: Data([UInt8(20 + index)]), billingPeriod: period, details: [], paid: true, credited: index < credited,
                    receipt: index < credited ? Receipt(
                        record: Data([UInt8(20 + index)]), payee: Data(repeating: 1, count: 32), requestHash: hash, period: period,
                        attemptId: "a\(index)", messageId: "receipt\(index)", acceptedAtMs: nil, paymentReference: nil, metadataJson: nil
                    ) : nil
                )
            }
            return [request]
        }
        let host = host()
        await wallet.set(delivery: .queued(tries: 1, lastError: nil), for: "receipt0")
        await wallet.set(delivery: .accepted(acceptedAtMs: 1), for: "receipt1")

        await wallet.set(activity: [activity(credited: 0, paid: 1), activity(credited: 1, paid: 1)])
        await wallet.set(receiptMsgId: "receipt0", duringConfirm: { host.paymentVerified(attemptId: "a0", payments: ["TX0"]) })
        orders.set(saveError: CocoaError(.fileWriteOutOfSpace))
        await host.afterReceive(wallet)
        XCTAssertEqual(PaykitReceipts.states(of: orders.saved), [:])
        orders.set(saveError: nil)
        await host.afterReceive(wallet)
        XCTAssertEqual(PaykitReceipts.states(of: orders.saved), ["tx0": .sending], "Kept once the orders can be written")

        await wallet.set(activity: [activity(credited: 1, paid: 2), activity(credited: 2, paid: 2)])
        await wallet.set(receiptMsgId: "receipt1", duringConfirm: { host.paymentVerified(attemptId: "a1", payments: ["tx1"]) })
        await wallet.set(delivery: .accepted(acceptedAtMs: 1), for: "receipt0")
        await host.afterReceive(wallet)
        XCTAssertEqual(PaykitReceipts.states(of: orders.saved), ["tx0": .sent, "tx1": .sent])
        await host.afterReceive(wallet)
        XCTAssertEqual(PaykitReceipts.states(of: orders.saved), ["tx0": .sent, "tx1": .sent])
        let confirmed = await wallet.confirmedRecords
        XCTAssertEqual(confirmed, [Data([20]), Data([21])])
    }

    func testAPeriodCountsAsPaidOnlyOnceThisWalletConfirmedItsPayment() async throws {
        let hash = Data(repeating: 6, count: 32)
        var order = try sentOrder(to: key(2).publicKey)
        order.frequency = .monthly
        order.requestHash = hash
        try orders.save([order])
        var request = payee(2, hash: hash, status: .accepted, recurring: true)
        request.periods = [
            PeriodView(
                record: Data([20]), billingPeriod: BillingPeriod(startsAt: 0, endsAt: 1), details: [], paid: true, credited: true, receipt: nil
            ),
            PeriodView(
                record: Data([21]), billingPeriod: BillingPeriod(startsAt: 1, endsAt: 2), details: [], paid: true, credited: false, receipt: nil
            ),
        ]
        await wallet.set(activity: [[request], [request]])

        await host().afterReceive(wallet)

        XCTAssertEqual(orders.saved.first?.paidPeriods, [.init(startsAt: 0, endsAt: 1)], "A proof alone doesn't show that the money came")
    }

    /// Two calls can read them at the same time, and the one that read them first can be the last to save.
    func testACreditedPeriodStaysPaidAfterOlderRecords() async throws {
        let hash = Data(repeating: 6, count: 32)
        var order = try sentOrder(to: key(2).publicKey)
        order.frequency = .monthly
        order.requestHash = hash
        try orders.save([order])
        let host = host()
        // By when each period starts, and whether it is credited.
        for (name, periods, paid, submitted): (String, KeyValuePairs<UInt64, Bool>, [UInt64], [UInt64]) in [
            ("credited", [1: true, 2: false], [1], [2]),
            ("before it was credited", [1: false, 2: false], [1], [2]),
            ("before it had a record", [2: false], [1], [2]),
            ("the next one", [1: true, 2: true, 3: false], [1, 2], [3]),
            ("before the next one", [1: true], [1, 2], []),
            ("one from before", [0: true, 1: true, 2: true], [0, 1, 2], []),
        ] {
            var request = payee(2, hash: hash, status: .accepted, recurring: true)
            request.periods = periods.map { start, isCredited in
                PeriodView(
                    record: Data([UInt8(20 + start)]), billingPeriod: BillingPeriod(startsAt: start, endsAt: start + 1),
                    details: [], paid: true, credited: isCredited, receipt: nil
                )
            }
            await wallet.set(activity: [[request]])

            try await host.followOrders(wallet)

            XCTAssertEqual(orders.saved.first?.paidPeriods?.map(\.startsAt), paid, name)
            XCTAssertEqual(orders.saved.first?.submittedPeriods?.map(\.startsAt), submitted, name)
        }
    }

    func testAPeriodWhoseProofIsNotConfirmedYetIsListedAsPending() async throws {
        let hash = Data(repeating: 6, count: 32)
        var order = try sentOrder(to: key(2).publicKey)
        order.frequency = .monthly
        order.requestHash = hash
        try orders.save([order])
        var request = payee(2, hash: hash, status: .accepted, recurring: true)
        request.periods = [(true, true), (true, false), (false, false)].enumerated().map { index, proof in
            PeriodView(
                record: Data([UInt8(20 + index)]), billingPeriod: BillingPeriod(startsAt: UInt64(index), endsAt: UInt64(index + 1)),
                details: [], paid: proof.0, credited: proof.1, receipt: nil
            )
        }
        await wallet.set(activity: [[request], [request]])
        let host = host()

        await host.afterReceive(wallet)

        let model = await PaymentRequestsModel(host: host)
        await model.load()
        let subscription = try XCTUnwrap(orders.saved.first.flatMap(PaykitSubscription.init))
        let payments = await model.payments(of: subscription)
        XCTAssertEqual(payments.map(\.period.startsAt), [1, 0], "The payer sent no proof for the last one")
        XCTAssertEqual(payments.map(\.isPending), [true, false])
        XCTAssertEqual(subscription.paidPeriods.map(\.startsAt), [0])
    }

    func testAShopsPaidPeriodIsNotConfirmed() async {
        var request = payee(2, hash: Data(repeating: 6, count: 32), status: .accepted, recurring: true)
        request.label = "shop"
        request.periods = [PeriodView(
            record: Data([20]), billingPeriod: BillingPeriod(startsAt: 0, endsAt: 1), details: [], paid: true, credited: false, receipt: nil
        )]
        await wallet.set(activity: [[request], [request]])

        await host().afterReceive(wallet)

        let confirmed = await wallet.confirmedRecords
        XCTAssertTrue(confirmed.isEmpty)
    }

    /// Nothing pays them on its own any more, so the ones an Allowance held back would open all at once.
    func testTheRequestsOfADeletedContactStayInTheListWithoutOpening() async throws {
        let (contact, other, me) = try (key(5), key(6), key(9))
        func request(_ hash: UInt8, from payee: Key, status: OneTimeRequestStatus = .open) -> OneTimeRequest {
            var request = oneTime(payee: payee.bytes, status: status)
            request.id = RequestId(payee: payee.bytes, requestHash: Data(repeating: hash, count: 32))
            return request
        }
        // They can still open once the payment fails, the contact is unblocked or the restore is over.
        let waiting: [OneTimeRequestStatus] = [.beingPaidHere, .held, .mayBePaid, .blocked]
        let unpaid = [request(1, from: contact), request(2, from: contact)]
            + waiting.enumerated().map { request(UInt8(10 + $0), from: contact, status: $1) }
        let requests = unpaid + [request(3, from: contact, status: .paid), request(4, from: other)]
        await wallet.set(requests: requests)
        let earlier = PaykitIncomingRequest.ID(request: request(5, from: other).id)
        let shown = OSAllocatedUnfairLock(initialState: [me.publicKey: Set([earlier])])
        let shownRequests = PaykitShownRequests(
            load: { identity in shown.withLock { $0[identity, default: []] } },
            save: { ids, identity in shown.withLock { $0[identity] = ids } }
        )

        await self.host(openIdentity: nil).leaveInList(from: contact.publicKey, shown: shownRequests)
        XCTAssertEqual(shown.withLock { $0 }, [me.publicKey: [earlier]], "No wallet is open")

        let host = host(openIdentity: me.publicKey)
        await host.leaveInList(from: contact.publicKey, shown: shownRequests)
        let ids = shown.withLock { $0 }
        XCTAssertEqual(ids, [me.publicKey: Set([earlier] + unpaid.map { PaykitIncomingRequest.ID(request: $0.id) })])
        let listed = try await host.incomingRequests()
        XCTAssertEqual(listed.filter { $0.status == .payable }.count, 3)
        let opening = await opening(of: listed, shown: ids[me.publicKey] ?? [])
        XCTAssertEqual(opening, [requests.last?.id])
    }

    /// Those that open on their own.
    private func opening(of listed: [PaykitIncomingRequest], shown: Set<PaykitIncomingRequest.ID>) async -> [RequestId] {
        await PaymentRequestPresenter.unshown(listed, shown: shown).map(\.id.request)
    }

    // MARK: Automatic payments

    /// Accepted before any request of these tests was made.
    private func allowance(from payee: Data) -> AllowanceView {
        var allowance = AllowanceView(
            record: Data([1]), counterparty: payee, role: .allower,
            terms: PaykitWalletAllowances.terms(perPaymentSats: 5000, monthlySats: 50000), status: .accepted, consented: true
        )
        allowance.acceptanceCreatedAtMs = 1
        return allowance
    }

    private func automaticPayments(
        canPay: Bool = true,
        by payingHost: PaykitWalletRequests? = nil,
        now: @escaping @Sendable () -> Date = { Date() }
    ) -> PaykitAutomaticPayments {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("automatic-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let (wallet, host) = (wallet, payingHost ?? host())
        return PaykitAutomaticPayments(
            wallet: { wallet }, file: PaykitStateFile(url: url), journal: PaykitMethodJournal(store: journalStore),
            isAppActive: { true }, isSignedIn: { true }, canPay: { _ in canPay }, isListedDeleted: { _ in false },
            wasReadToEnd: { _ in true }, pay: { try await host.payAutomatically($0, allowance: $1, sats: $2, isDue: $3) }, tell: { _ in },
            now: now, sleep: { _ in }
        )
    }

    /// The requests and the automatic payments as the app has them, each knowing the other. Made again, they are the
    /// app after a restart.
    private func app(
        isEnabled: @escaping @Sendable () -> Bool = { true },
        isAppActive: @escaping @Sendable () -> Bool = { true },
        isSignedIn: @escaping @Sendable () -> Bool = { true },
        canPay: @escaping @Sendable () -> Bool = { true },
        isListedDeleted: @escaping @Sendable (Data) -> Bool = { _ in false },
        openIdentity: String? = nil,
        tell: @escaping @Sendable (PaykitAllowanceEvent) -> Void = { _ in },
        now: @escaping @Sendable () -> Date = { Date() }
    ) -> (host: PaykitWalletRequests, automatic: PaykitAutomaticPayments) {
        let (wallet, paying) = (wallet, OSAllocatedUnfairLock<PaykitWalletRequests?>(initialState: nil))
        let automatic = PaykitAutomaticPayments(
            wallet: { wallet }, file: automaticFile, journal: PaykitMethodJournal(store: journalStore),
            isEnabled: isEnabled, isAppActive: { isAppActive() }, isSignedIn: { isSignedIn() }, canPay: { _ in canPay() },
            isListedDeleted: isListedDeleted, wasReadToEnd: { _ in true },
            pay: { try await paying.withLock { $0 }?.payAutomatically($0, allowance: $1, sats: $2, isDue: $3) },
            tell: tell, now: now, sleep: { _ in }
        )
        let destinations = FakeDestinations([destination(PaykitBitcoin.lightningBolt11)], plans: plans)
        let host = host(destinations: destinations, openIdentity: openIdentity, automaticPayments: automatic)
        paying.withLock { $0 = host }
        addTeardownBlock { paying.withLock { $0 = nil } }
        return (host, automatic)
    }

    func testADeclinedRequestIsntPaidAfterARestart() async throws {
        let payee = try key(5).bytes
        await wallet.set(allowances: [allowance(from: payee)])
        var request = oneTime(payee: payee)
        request.manualOnly = false
        await wallet.set(requests: [request])
        let first = app(canPay: { false })
        await first.automatic.afterReceive(wallet, isReconciled: true).value
        var listed = try await first.host.incomingRequests()
        XCTAssertEqual(listed.map(\.awaitsAutomaticPayment), [true])
        // The app closes before Paykit has the answer.
        await wallet.set(rejectError: .Closed)
        do {
            try await first.host.decline(request.id)
            XCTFail("Paykit didn't take it")
        } catch {}

        let restarted = app()
        await restarted.automatic.afterReceive(wallet, isReconciled: true).value

        let payments = await wallet.allowancePayCalls.count
        XCTAssertEqual(payments, 0)
        listed = try await restarted.host.incomingRequests()
        XCTAssertEqual(listed.map(\.status), [.payable], "It is open, and the user's to pay or decline")
        XCTAssertEqual(listed.map(\.awaitsAutomaticPayment), [false])
    }

    /// Its details are read alone where the requests weren't shown since the start. Paykit tells none of them while this phone waits
    /// for the keys to what its new certificate reads.
    func testAnAutomaticPaymentWaitsWhileItsRequestCannotBeReadForWantOfKeys() async throws {
        let wallet = try XCTUnwrap(wallet)
        let payee = try key(5).bytes
        await wallet.set(allowances: [allowance(from: payee)])
        var request = oneTime(payee: payee)
        request.manualOnly = false
        await wallet.set(requests: [request])
        await wallet.set(requestError: WalletError.RetryLater(failure: PaykitFakeFailure(code: "scope_keys_awaited")))
        let handedBack = OSAllocatedUnfairLock(initialState: 0)
        let handBacks = PaykitAutomaticPayments.handBacks.sink { handedBack.withLock { $0 += 1 } }
        defer { handBacks.cancel() }
        let (host, automatic) = app()

        await automatic.afterReceive(wallet, isReconciled: true).value
        var payments = await wallet.allowancePayCalls.count
        XCTAssertEqual(payments, 0)
        let covered = await automatic.covered(among: [request])
        XCTAssertEqual(covered, .init(hidden: [request.id]))
        XCTAssertEqual(handedBack.withLock { $0 }, 0, "It isn't left to the user")

        await wallet.set(requestError: nil)
        await automatic.afterReceive(wallet, isReconciled: true).value
        payments = await wallet.allowancePayCalls.count
        XCTAssertEqual(payments, 1)
        withExtendedLifetime(host) {}
    }

    func testADeclinedRequestThatStaysOpenDoesntOpenByItself() async throws {
        let (payee, me) = try (key(5).bytes, key(9).publicKey)
        await wallet.set(allowances: [allowance(from: payee)])
        var request = oneTime(payee: payee)
        request.manualOnly = false
        await wallet.set(requests: [request])
        await wallet.set(rejectError: .RetryLater(failure: PaykitFakeFailure(code: "not_now")))
        let ids = OSAllocatedUnfairLock(initialState: [String: Set<PaykitIncomingRequest.ID>]())
        let shown = PaykitShownRequests(
            load: { identity in ids.withLock { $0[identity] ?? [] } }, save: { new, identity in ids.withLock { $0[identity] = new } }
        )
        let host = host(openIdentity: me, shown: shown)

        try? await host.decline(request.id)

        let listed = try await host.incomingRequests()
        XCTAssertEqual(listed.map(\.status), [.payable], "The user can still pay it from the list")
        let opening = await PaymentRequestPresenter.unshown(listed, shown: shown.load(me)).map(\.id)
        XCTAssertEqual(opening, [])
    }

    func testAPaymentOnItsWayOutStopsAsTheUserEndsItsAllowance() async throws {
        let (wallet, plans) = try (XCTUnwrap(wallet), XCTUnwrap(plans))
        let allowance = try allowance(from: key(5).bytes)
        await wallet.set(allowances: [allowance])
        var request = oneTime(payee: allowance.counterparty)
        request.manualOnly = false
        await wallet.set(requests: [request])
        let app = app()
        let ended = try XCTUnwrap(PaykitAllowance(allowance))
        let refusals = OSAllocatedUnfairLock(initialState: [PaykitPaymentRefusal?]())
        await wallet.set(beforePaying: {
            let check = { @Sendable in
                let refusal = plans.current?.request?.refusal
                refusals.withLock { $0.append(refusal) }
            }
            check()
            // The wallet is asked for once the user ended it.
            let allowances = PaykitWalletAllowances(wallet: {
                check()
                return nil
            }, automaticPayments: app.automatic, tell: { _ in }, storeChanged: {})
            _ = try? await allowances.end(ended)
        })

        await app.automatic.afterReceive(wallet, isReconciled: true).value

        XCTAssertEqual(refusals.withLock { $0 }, [nil, .requestClosed])
    }

    /// Whatever is sent to a deleted contact lets Paykit take their messages again.
    func testADeletedContactIsntPaidAutomaticallyAfterAnAnswerToTheirOldRequest() async throws {
        let wallet = try XCTUnwrap(wallet)
        let (contact, me) = try (key(5), key(9))
        let date = OSAllocatedUnfairLock(initialState: Date())
        // Each a minute after the last.
        func request(_ hash: UInt8) -> OneTimeRequest {
            var request = oneTime(payee: contact.bytes)
            request.id = RequestId(payee: contact.bytes, requestHash: Data(repeating: hash, count: 32))
            request.createdAtMs = date.withLock {
                $0 += 60
                return $0.paykitMs
            }
            request.manualOnly = false
            return request
        }
        for (index, name) in ["paid", "declined"].enumerated() {
            let first = UInt8(index * 10)
            let isDeleted = OSAllocatedUnfairLock(initialState: false)
            let shown = OSAllocatedUnfairLock(initialState: Set<PaykitIncomingRequest.ID>())
            let shownRequests = PaykitShownRequests(
                load: { _ in shown.withLock { $0 } }, save: { ids, _ in shown.withLock { $0 = ids } }
            )
            try? FileManager.default.removeItem(at: automaticFile.url)
            await wallet.set(kept: [contact.bytes])
            await wallet.set(allowances: [allowance(from: contact.bytes)])
            let old = [request(first + 1), request(first + 2)]
            await wallet.set(requests: old)
            let canPay = OSAllocatedUnfairLock(initialState: false)
            let (host, automatic) = app(
                canPay: { canPay.withLock { $0 } }, isListedDeleted: { _ in isDeleted.withLock { $0 } }, openIdentity: me.publicKey,
                now: { date.withLock { $0 } }
            )
            await automatic.afterReceive(wallet, isReconciled: true).value
            var listed = try await host.incomingRequests()
            XCTAssertEqual(listed.map(\.awaitsAutomaticPayment), [true, true], "\(name): they wait until the wallet can pay them")
            let contacts = PaykitWalletContacts(
                wallet: { wallet }, subscriptionEnds: { _ in [] }, denyListChanged: {},
                contactGone: { try automatic.noteGone($0, isUnsent: $1) }, contactKept: { automatic.noteKept($0) },
                requestsLeft: { await host.leaveInList(from: $0, shown: shownRequests) }
            )

            isDeleted.withLock { $0 = true }
            try await contacts.removeContact(publicKey: contact.publicKey)
            canPay.withLock { $0 = true }
            listed = try await host.incomingRequests()
            XCTAssertEqual(listed.map(\.status), [.payable, .payable], "\(name): they can be paid by hand")
            var opening = await opening(of: listed, shown: shown.withLock { $0 })
            XCTAssertEqual(opening, [], "\(name): none opens on its own")
            if name == "paid" {
                _ = try await host.pay(old[0].id, plan: lightningPlan)
            } else {
                try await host.decline(old[0].id)
            }
            let canReply = try await wallet.allowList().peers.contains { $0.pubky == contact.bytes }
            XCTAssertTrue(canReply, name)
            date.withLock { $0 += 60 }
            await wallet.set(requests: [old[1]])
            await automatic.afterReceive(wallet, isReconciled: true).value

            let since = request(first + 3)
            await wallet.set(requests: [old[1], since])
            await automatic.afterReceive(wallet, isReconciled: true).value
            var paid = await wallet.allowancePayCalls.map(\.id).filter { $0.requestHash[0] > first }
            XCTAssertEqual(paid, [], name)
            listed = try await host.incomingRequests()
            XCTAssertEqual(listed.map(\.awaitsAutomaticPayment), [false, false], name)
            opening = await self.opening(of: listed, shown: shown.withLock { $0 })
            XCTAssertEqual(opening, [since.id], "\(name): the user is asked")

            try await contacts.saveContact(publicKey: contact.publicKey)
            isDeleted.withLock { $0 = false }
            date.withLock { $0 += 60 }
            await automatic.afterReceive(wallet, isReconciled: true).value
            await automatic.afterReceive(wallet, isReconciled: true, awaitingRead: automatic.awaitingRead).value
            let next = request(first + 4)
            await wallet.set(requests: [old[1], since, next])
            await automatic.afterReceive(wallet, isReconciled: true).value
            paid = await wallet.allowancePayCalls.map(\.id).filter { $0.requestHash[0] > first }
            XCTAssertEqual(paid, [next.id], "\(name): only what was asked for since")
        }
    }

    func testARequestWhosePaymentByHandFailedIsNeverPaidAutomatically() async throws {
        let wallet = try XCTUnwrap(wallet)
        let payee = try key(5).bytes
        for (index, isThrown) in [false, true].enumerated() {
            var request = oneTime(payee: payee)
            request.id = RequestId(payee: payee, requestHash: Data(repeating: UInt8(index + 1), count: 32))
            request.manualOnly = false
            await wallet.set(requests: [])
            await wallet.set(allowances: [allowance(from: payee)])
            let app = app()
            await app.automatic.afterReceive(wallet, isReconciled: true).value

            // Paykit began no payment, so none is in the payment journal.
            await wallet.set(requests: [request])
            await wallet.set(payError: isThrown ? URLError(.timedOut) : nil)
            await wallet.set(payResult: refusing(PaykitFakeRefusal(.attemptFailed)))
            _ = try? await app.host.pay(request.id, plan: lightningPlan)
            await wallet.set(payError: nil)
            await app.automatic.afterReceive(wallet, isReconciled: true).value
            await self.app().automatic.afterReceive(wallet, isReconciled: true).value

            let calls = await wallet.allowancePayCalls.count
            XCTAssertEqual(calls, 0, "thrown: \(isThrown)")
            let listed = try await app.host.incomingRequests()
            XCTAssertEqual(listed.map(\.status), [.payable], "The user can pay it again")
            XCTAssertEqual(listed.map(\.awaitsAutomaticPayment), [false])
        }
    }

    func testAnAutomaticPaymentWaitsOutAnOutageOnlyWhenNothingWasPaidAndNoneBegan() async throws {
        let wallet = try XCTUnwrap(wallet)
        let payee = try key(5).bytes
        func attemptFailed(_ cause: RefusalKind, _ code: String) -> PaykitFakeFailure {
            PaykitFakeFailure(
                code: "attempt_failed", refusal: PaykitFakeRefusal(.attemptFailed, underlying: PaykitFakeRefusal(cause, code: code))
            )
        }
        let unconfirmed = WalletError.RetryLater(failure: attemptFailed(.identityUnavailable, "identity_unavailable"))
        let answers: [(name: String, error: WalletError, begins: String?, waits: Bool)] = [
            ("no connection", .RetryLater(failure: PaykitFakeFailure(code: "transport")), nil, true),
            ("no Homeserver", .RetryLater(failure: PaykitFakeFailure(code: "homeserver")), nil, true),
            ("no answer before it", .OutcomeUnknown(failure: PaykitFakeFailure(code: "transport_no_answer")), nil, true),
            ("attempt failed, identity", unconfirmed, nil, true),
            ("attempt failed, server", .RetryLater(failure: attemptFailed(.dispatchUnavailable, "dispatch_unavailable")), nil, true),
            ("attempt failed, stopped", .Recovery(failure: attemptFailed(.unknown, "stopped")), nil, true),
            ("attempt failed, check", .NeedsUser(failure: attemptFailed(.heldForUser(reason: .attemptCheck), "attempt_check")), nil, false),
            ("attempt failed, destination", .NotSent(failure: attemptFailed(.destination, "destination")), nil, false),
            (
                "Paykit still sends it",
                .OutcomeUnknown(failure: PaykitFakeFailure(code: "transport_no_answer", keptBatch: Data([1]))), nil, false
            ),
            ("no answer after it began", .OutcomeUnknown(failure: PaykitFakeFailure(code: "transport_no_answer")), "a1", false),
            ("attempt failed after it began", unconfirmed, "a2", false),
        ]
        for (index, (name, error, begins, waits)) in answers.enumerated() {
            var request = oneTime(payee: payee)
            request.id = RequestId(payee: payee, requestHash: Data(repeating: UInt8(index + 1), count: 32))
            request.manualOnly = false
            await wallet.set(requests: [])
            await wallet.set(allowances: [allowance(from: payee)])
            let app = app()
            await app.automatic.afterReceive(wallet, isReconciled: true).value
            await wallet.set(requests: [request])
            let before = await wallet.allowancePayCalls.count

            await wallet.set(begins: begins)
            if let begins {
                var begun = lightningAttempt(begins, paymentHash: "abcd")
                begun.paysFor = PaykitIncomingRequest.ID(request: request.id).journalKey
                await wallet.set(beforePaying: { [journalStore, begun] in try? journalStore?.save([begun]) })
            }
            await wallet.set(payResult: PaymentResult(decision: .error(error: error), publicFailures: []))
            await app.automatic.afterReceive(wallet, isReconciled: true).value
            let covered = await app.automatic.covered(among: [request])
            XCTAssertEqual(covered.hidden, waits ? [request.id] : [], name)

            await wallet.set(begins: nil)
            await wallet.set(beforePaying: {})
            let paid = PaymentOutcome.paid(attemptId: "b\(index)", proofMessageId: nil)
            await wallet.set(payResult: PaymentResult(decision: .outcome(outcome: paid), publicFailures: []))
            for _ in 0 ..< 2 {
                await app.automatic.afterReceive(wallet, isReconciled: true).value
            }
            let calls = await wallet.allowancePayCalls.count - before
            XCTAssertEqual(calls, waits ? 2 : 1, name)
        }
    }

    func testAnAutomaticPaymentTheCloseStoppedAfterItBeganLeavesTheRequestUnpaid() async throws {
        let wallet = try XCTUnwrap(wallet)
        let payee = try key(5).bytes
        var request = oneTime(payee: payee)
        request.manualOnly = false
        await wallet.set(allowances: [allowance(from: payee)])
        let app = app()
        await app.automatic.afterReceive(wallet, isReconciled: true).value
        await wallet.set(requests: [request])
        var stopped = lightningAttempt("a1", paymentHash: "abcd")
        stopped.paysFor = PaykitIncomingRequest.ID(request: request.id).journalKey
        stopped.allowance = "01"
        stopped.state = .failed
        stopped.failureReason = "cancelled"
        await wallet.set(begins: "a1")
        await wallet.set(payError: WalletError.Closed)
        await wallet.set(beforePaying: { [journalStore, stopped] in
            try? journalStore?.save([stopped])
            app.automatic.stop()
        })
        await app.automatic.afterReceive(wallet, isReconciled: true).value
        await wallet.set(payError: nil)

        for (host, automatic) in [app, self.app()] {
            await automatic.afterReceive(wallet, isReconciled: true).value
            let listed = try await host.incomingRequests()
            XCTAssertEqual(listed.map(\.status), [.payable], "The user can pay it")
            XCTAssertEqual(listed.map(\.awaitsAutomaticPayment), [false])
        }
        let calls = await wallet.allowancePayCalls.count
        XCTAssertEqual(calls, 1)
        let unanswered = await effects.unanswered
        XCTAssertEqual(unanswered, [], "Nothing was sent, so nothing says that it may be paid")
        let applied = await effects.applied
        XCTAssertEqual(applied, [])
    }

    /// What can change while an automatic payment waits for another payment to end.
    private enum Change: CaseIterable {
        case none, allowancesOff, appLeft, signedOut, cancelled, paused, ended, opened, paidByHand
    }

    func testAnAutomaticPaymentIsCheckedAgainWhenItsTurnComes() async throws {
        let wallet = try XCTUnwrap(wallet)
        let payee = try key(5).bytes
        for (index, change) in Change.allCases.enumerated() {
            let name = "\(change)"
            var request = oneTime(payee: payee)
            request.id = RequestId(payee: payee, requestHash: Data(repeating: UInt8(index + 1), count: 32))
            request.manualOnly = false
            let isEnabled = OSAllocatedUnfairLock(initialState: true)
            let isAppActive = OSAllocatedUnfairLock(initialState: true)
            let isSignedIn = OSAllocatedUnfairLock(initialState: true)
            let told = OSAllocatedUnfairLock(initialState: [PaykitAllowanceEvent]())
            let (host, automatic) = app(
                isEnabled: { isEnabled.withLock { $0 } }, isAppActive: { isAppActive.withLock { $0 } },
                isSignedIn: { isSignedIn.withLock { $0 } },
                tell: { event in told.withLock { $0.append(event) } }
            )
            await wallet.set(requests: [])
            await wallet.set(allowances: [allowance(from: payee)])
            await automatic.afterReceive(wallet, isReconciled: true).value
            let paidBefore = await wallet.allowancePayCalls.count

            let other = AsyncStream<Void>.makeStream()
            let isOtherPaid = OSAllocatedUnfairLock(initialState: false)
            let turn = Task { [plans, lightningPlan] in
                try await plans?.during(lightningPlan) {
                    isOtherPaid.withLock { $0 = true }
                    for await _ in other.stream {}
                }
            }
            while !isOtherPaid.withLock({ $0 }) {
                await Task.yield()
            }
            await wallet.set(requests: [request])
            let pass = automatic.afterReceive(wallet, isReconciled: true)
            while !host.requestsBeingPaid.contains(PaykitIncomingRequest.ID(request: request.id)) {
                await Task.yield()
            }

            var byHand: Task<PaykitPayment, Error>?
            var sheets: SheetViewModel?
            switch change {
            case .none: break
            case .allowancesOff: isEnabled.withLock { $0 = false }
            case .appLeft: isAppActive.withLock { $0 = false }
            case .signedOut: isSignedIn.withLock { $0 = false }
            case .cancelled:
                request.status = .cancelled
                await wallet.set(requests: [request])
            case .paused, .ended:
                var changed = allowance(from: payee)
                changed.resumeNeeded = change == .paused
                changed.status = change == .ended ? .ended : .accepted
                await wallet.set(allowances: [changed])
            case .opened: sheets = try await self.sheets(showing: request, for: automatic)
            case .paidByHand:
                await wallet.set(payResult: refusing(PaykitFakeRefusal(.attemptFailed)))
                byHand = Task { [id = request.id, lightningPlan] in try await host.pay(id, plan: lightningPlan) }
                for _ in 0 ..< 200 where try !automaticFile.load().manualRequests.contains(request.id.key) {
                    try await Task.sleep(for: .milliseconds(10))
                }
            }
            other.continuation.finish()
            _ = try await turn.value
            _ = try await byHand?.value
            await pass.value

            let paid = await wallet.allowancePayCalls.count - paidBefore
            XCTAssertEqual(paid, change == .none ? 1 : 0, name)
            XCTAssertEqual(told.withLock { $0 }, [], "\(name): no limit was reached")
            XCTAssertEqual(try automaticFile.load().manualRequests.contains(request.id.key), change == .paidByHand, name)
            withExtendedLifetime(sheets) {}
        }
    }

    /// The sheets with the payment sheet of `request` open, as the scene opens it.
    @MainActor
    private func sheets(showing request: OneTimeRequest, for automatic: PaykitAutomaticPayments) throws -> SheetViewModel {
        let stores = PaykitStoreBackups(directory: FileManager.default.temporaryDirectory)
        let sheets = SheetViewModel(allowsWalletWork: { true }, paykitStores: stores, automaticPayments: automatic)
        let request = try PaykitIncomingRequest(request, payee: PaykitWalletContacts.publicKey(request.id.payee))
        sheets.showSheet(.send, data: SendConfig(view: .confirm, preparation: PaymentRequestPreparation(request: request, identity: nil)))
        return sheets
    }

    @MainActor
    func testARequestIsTheUsersOnlyWhileItsPaymentSheetIsOpen() async throws {
        let wallet = try XCTUnwrap(wallet)
        let payee = try key(5).bytes
        await wallet.set(allowances: [allowance(from: payee)])
        let ends: [(name: String, wakes: Bool, end: (inout SheetViewModel?) -> Void)] = [
            ("swiped down", true, { $0?.sendSheetItem = nil }),
            ("closed", true, { $0?.hideSheet() }),
            ("replaced", true, { $0?.showSheet(.receive) }),
            ("gone with its scene", false, { $0 = nil }),
        ]
        for (index, (name, wakes, end)) in ends.enumerated() {
            var request = oneTime(payee: payee)
            request.id = RequestId(payee: payee, requestHash: Data(repeating: UInt8(index + 1), count: 32))
            request.manualOnly = false
            let canPay = OSAllocatedUnfairLock(initialState: false)
            let told = OSAllocatedUnfairLock(initialState: [PaykitAllowanceEvent]())
            let app = app(canPay: { canPay.withLock { $0 } }, tell: { event in told.withLock { $0.append(event) } })
            await wallet.set(requests: [])
            await app.automatic.afterReceive(wallet, isReconciled: true).value
            await wallet.set(requests: [request])
            await app.automatic.payWaiting()?.value
            let before = await wallet.allowancePayCalls.count

            var sheets = try Optional(sheets(showing: request, for: app.automatic))
            canPay.withLock { $0 = true }
            await app.automatic.payWaiting()?.value

            var payments = await wallet.allowancePayCalls.count - before
            XCTAssertEqual(payments, 0, "\(name): the user has it open")
            let listed = try await app.host.incomingRequests()
            XCTAssertEqual(listed.map(\.status), [.payable], name)
            XCTAssertEqual(try automaticFile.load().manualRequests, [], name)

            end(&sheets)
            for _ in 0 ..< 200 where payments == 0 && wakes {
                try await Task.sleep(for: .milliseconds(10))
                payments = await wallet.allowancePayCalls.count - before
            }
            await app.automatic.payWaiting()?.value
            payments = await wallet.allowancePayCalls.count - before
            XCTAssertEqual(payments, 1, name)
            XCTAssertEqual(told.withLock { $0 }, [], name)
        }
    }

    func testARequestAnAllowanceIsPayingSaysSo() async throws {
        let wallet = try XCTUnwrap(wallet)
        let payee = try key(5).bytes
        var request = oneTime(payee: payee)
        request.manualOnly = false
        await wallet.set(allowances: [allowance(from: payee)])
        let (host, automatic) = app()
        await automatic.afterReceive(wallet, isReconciled: true).value
        await wallet.set(requests: [request])
        let during = OSAllocatedUnfairLock(initialState: [PaykitIncomingRequest]())
        await wallet.set(beforePaying: {
            let requests = try? await host.incomingRequests()
            during.withLock { $0 = requests ?? [] }
        })

        await automatic.afterReceive(wallet, isReconciled: true).value

        XCTAssertEqual(during.withLock { $0 }.map(\.status), [.beingPaid])
        XCTAssertEqual(during.withLock { $0 }.map(\.isBeingPaidAutomatically), [true])
        let afterwards = try await host.incomingRequests()
        XCTAssertEqual(afterwards.map(\.isBeingPaidAutomatically), [false], "It is listed once Paykit has answered")
    }

    func testAnAutomaticPaymentOf20SatsMayPay5SatsInFees() async throws {
        let request = try oneTime(payee: key(5).bytes)
        await wallet.set(requests: [request])
        let destinations = FakeDestinations([destination(PaykitBitcoin.lightningBolt11)], plans: plans)

        _ = try await host(destinations: destinations)
            .payAutomatically(request, allowance: Data([0xA1]), sats: 20, isDue: { true })

        let calls = await wallet.allowancePayCalls
        XCTAssertEqual(calls.map(\.stagedPlan?.lightningFeeCapMsats), [5000])
    }

    func testAnAutomaticPaymentPaysTheLightningDestinationItLookedUp() async throws {
        let request = try oneTime(payee: key(5).bytes)
        await wallet.set(requests: [request])
        let lightning = destination(PaykitBitcoin.lightningBolt11)
        let destinations = FakeDestinations([destination("btc-regtest-p2wpkh"), lightning], plans: plans)

        let result = try await host(destinations: destinations)
            .payAutomatically(request, allowance: Data([0xA1]), sats: 1500, isDue: { true })

        XCTAssertEqual(result, .outcome(.pending(attemptId: "a1")))
        let calls = await wallet.allowancePayCalls
        XCTAssertEqual(calls.map(\.id), [request.id])
        XCTAssertEqual(calls.map(\.allowance), [Data([0xA1])])
        XCTAssertEqual(calls.map(\.endpoint), [PaykitBitcoin.lightningBolt11])
        let plan = try XCTUnwrap(calls.first?.stagedPlan)
        XCTAssertEqual(plan.rail, .lightning)
        XCTAssertEqual(plan.amountSats, 1500)
        XCTAssertEqual(plan.destination?.payload, lightning.payload)
        XCTAssertEqual(plan.lightningFeeCapMsats, 15000, "1 % at most")
        XCTAssertEqual(plan.allowance, "a1")
        XCTAssertEqual(plan.paysFor, request.id.requestHash.hex)
        XCTAssertEqual(plan.reviewedReference, "Coffee")
        let byHand = await wallet.payCalls
        XCTAssertTrue(byHand.isEmpty)
        let all = await wallet.calls
        XCTAssertEqual(all, ["receive", "pay"], "The feed is read first, as before a payment by hand")
    }

    func testNothingIsPaidAutomaticallyUnlessTheFeedIsReadToItsEndRightBefore() async throws {
        let wallet = try XCTUnwrap(wallet)
        let request = try oneTime(payee: key(5).bytes)
        await wallet.set(requests: [request])
        let destinations = FakeDestinations([destination(PaykitBitcoin.lightningBolt11)], plans: plans)
        // Where the feed's read a minute ago ended, if there was one, and the payment's own; that one fails where it is nil.
        let cases: [(feed: PaykitFeedReadEnd?, own: PaykitFeedReadEnd?, isPaid: Bool)] = [
            (nil, .complete, true), (nil, .incomplete, true), (nil, nil, false),
            (nil, .more, false), (nil, .stopped, false),
            (.complete, .complete, true), (.complete, nil, false),
            (.more, .complete, true), (.more, .more, false), (.more, nil, false),
            (.stopped, .complete, true), (.stopped, .stopped, false), (.stopped, nil, false), (.incomplete, nil, false),
        ]
        for (feed, own, isPaid) in cases {
            let name = "feed: \(String(describing: feed)), own: \(String(describing: own))"
            let now = OSAllocatedUnfairLock(initialState: Date())
            let host = host(destinations: destinations, now: { now.withLock { $0 } })
            if let feed {
                host.noteRead(wallet, end: feed)
                now.withLock { $0 += 60 }
            }
            await wallet.set(catchUpError: own == nil ? URLError(.timedOut) : nil)
            await wallet.set(readEnds: [own ?? .complete])
            let before = await wallet.calls.count

            let result = try await host.payAutomatically(request, allowance: Data([1]), sats: 1500, isDue: { true })

            XCTAssertEqual(result, isPaid ? .outcome(.pending(attemptId: "a1")) : .refused(code: "read_again"), name)
            let calls = await wallet.calls.dropFirst(before)
            let reads = Array(repeating: "receive", count: own == .more ? 20 : 1)
            XCTAssertEqual(Array(calls), isPaid ? reads + ["pay"] : reads, name)
            if !isPaid {
                let byHand = try await host.pay(request.id, plan: lightningPlan).result
                XCTAssertEqual(byHand, .outcome(.pending(attemptId: "a1")), "\(name): the user can still pay it")
            }
        }
    }

    func testARequestFoundWhenTheAppIsBackInFrontIsPaidOnlyOnceTheFeedIsReadToItsEnd() async throws {
        let wallet = try XCTUnwrap(wallet)
        let payee = try key(5).bytes
        await wallet.set(allowances: [allowance(from: payee)])
        let destinations = FakeDestinations([destination(PaykitBitcoin.lightningBolt11)], plans: plans)
        for (isCancelled, payments) in [(true, 0), (false, 1)] {
            var request = oneTime(payee: payee)
            request.manualOnly = false
            await wallet.set(requests: [])
            let host = host(destinations: destinations)
            let automatic = automaticPayments(by: host)
            await automatic.afterReceive(wallet, isReconciled: true).value

            // The read right before the payment brings no more than the request.
            await wallet.set(requests: [request])
            await wallet.set(readEnds: [.more])
            await automatic.payWaiting()?.value
            let early = await wallet.allowancePayCalls.count
            XCTAssertEqual(early, 0, "Its cancellation may be further on")
            let covered = await automatic.covered(among: [request])
            XCTAssertEqual(covered, .init(hidden: [request.id]))

            if isCancelled {
                request.status = .cancelled
                await wallet.set(requests: [request])
            }
            host.noteRead(wallet, end: .complete)
            await automatic.afterReceive(wallet, isReconciled: true).value
            let calls = await wallet.allowancePayCalls.count
            XCTAssertEqual(calls, payments, "cancelled: \(isCancelled)")
        }
    }

    func testARequestWhoseReadRightBeforeFailsIsPaidWithoutAWordOnceAReadGoesThrough() async throws {
        let wallet = try XCTUnwrap(wallet)
        let payee = try key(5).bytes
        await wallet.set(allowances: [allowance(from: payee)])
        var request = oneTime(payee: payee)
        request.manualOnly = false
        let told = OSAllocatedUnfairLock(initialState: 0)
        let app = app(tell: { _ in told.withLock { $0 += 1 } })
        let handBacks = PaykitAutomaticPayments.handBacks.sink { told.withLock { $0 += 1 } }
        defer { handBacks.cancel() }
        await app.automatic.afterReceive(wallet, isReconciled: true).value
        await wallet.set(requests: [request])
        await wallet.set(catchUpError: URLError(.notConnectedToInternet))

        await app.automatic.payWaiting()?.value

        var payments = await wallet.allowancePayCalls.count
        XCTAssertEqual(payments, 0, "Its payee may have cancelled it since the last read")
        let listed = try await app.host.incomingRequests()
        XCTAssertEqual(listed.map(\.isBeingPaidAutomatically), [true], "It isn't the user's to pay yet")

        await wallet.set(catchUpError: nil)
        app.host.noteRead(wallet, end: .complete)
        await app.automatic.afterReceive(wallet, isReconciled: true).value
        payments = await wallet.allowancePayCalls.count
        XCTAssertEqual(payments, 1)
        XCTAssertEqual(told.withLock { $0 }, 0)
    }

    /// The pass after a whole read can run late, as while the payments are resumed, and a read can end during the last check.
    func testNothingIsPaidOnceANewerReadLeftMoreOfTheFeed() async throws {
        let wallet = try XCTUnwrap(wallet)
        var request = try oneTime(payee: key(5).bytes)
        request.manualOnly = false
        await wallet.set(allowances: [allowance(from: request.id.payee)])
        await wallet.set(requests: [request])
        let host = host(destinations: FakeDestinations([destination(PaykitBitcoin.lightningBolt11)], plans: plans))
        let automatic = automaticPayments(by: host)
        host.noteRead(wallet, end: .complete)
        host.noteRead(wallet, end: .more)
        await wallet.set(readEnds: [.more])

        await automatic.afterReceive(wallet, isReconciled: true).value

        host.noteRead(wallet, end: .complete)
        let duringTheCheck = try await host.payAutomatically(request, allowance: Data([1]), sats: 1500, isDue: {
            host.noteRead(wallet, end: .more)
            return true
        })
        XCTAssertEqual(duringTheCheck, .refused(code: "read_again"))
        var calls = await wallet.allowancePayCalls.count
        XCTAssertEqual(calls, 0, "Its cancellation may be further on")

        host.noteRead(wallet, end: .complete)
        await automatic.afterReceive(wallet, isReconciled: true).value
        calls = await wallet.allowancePayCalls.count
        XCTAssertEqual(calls, 1)
    }

    @MainActor
    func testAPaymentUnderAnAllowanceThatWaitedForAnotherOneGoesOutOnlyOnANewRead() async throws {
        let (wallet, plans) = try (XCTUnwrap(wallet), XCTUnwrap(plans))
        let request = oneTime(payee: requestId.payee)
        var first = request
        first.id = requestId
        await wallet.set(requests: [first, request])
        let destinations = FakeDestinations([destination(PaykitBitcoin.lightningBolt11)], plans: plans)
        let waits: [(name: String, seconds: TimeInterval, isBack: Bool, error: Error?, calls: [String])] = [
            ("not long", 4.9, false, nil, ["pay"]), ("long", 5, false, nil, ["receive", "pay"]),
            ("the app was left", 0, true, nil, ["receive", "pay"]), ("no connection", 5, false, URLError(.timedOut), ["receive"]),
        ]
        for (name, seconds, isBack, error, expected) in waits {
            let now = OSAllocatedUnfairLock(initialState: Date())
            let host = host(destinations: destinations, now: { now.withLock { $0 } })
            await wallet.set(catchUpError: nil)
            let isPaying = OSAllocatedUnfairLock(initialState: false)
            let (held, goOn) = AsyncStream<Void>.makeStream()
            await wallet.set(beforePaying: {
                isPaying.withLock { $0 = true }
                for await _ in held {}
            })
            let byHand = Task { try await host.pay(self.requestId, plan: self.lightningPlan) }
            await eventually("the first payment goes out") { isPaying.withLock { $0 } }
            let looks = OSAllocatedUnfairLock(initialState: 0)
            let automatic = Task {
                try await host.payAutomatically(request, allowance: Data([1]), sats: 1500, isDue: {
                    looks.withLock { $0 += 1 }
                    return true
                })
            }
            await eventually("the next one waits for its turn") { self.paymentsWaiting(in: plans) == 1 }
            XCTAssertEqual(looks.withLock { $0 }, 0, name)
            let before = await wallet.calls.count

            now.withLock { $0 += seconds }
            if isBack {
                host.returned()
            }
            await wallet.set(catchUpError: error)
            goOn.finish()
            _ = try await byHand.value
            let result = try await automatic.value

            XCTAssertEqual(result, error == nil ? .outcome(.pending(attemptId: "a1")) : .refused(code: "read_again"), name)
            let calls = await wallet.calls.dropFirst(before)
            XCTAssertEqual(Array(calls), ["pay"] + expected, name)
            XCTAssertEqual(looks.withLock { $0 }, error == nil ? 1 : 0, name)
        }
    }

    func testAPaymentUnderAnAllowanceIsLookedAtAgainOnceAReadEndedMeanwhileOrItsOwnGotTooOld() async throws {
        let wallet = try XCTUnwrap(wallet)
        let request = try oneTime(payee: key(5).bytes)
        await wallet.set(requests: [request])
        let destinations = FakeDestinations([destination(PaykitBitcoin.lightningBolt11)], plans: plans)
        let now = OSAllocatedUnfairLock(initialState: Date())
        let read = report()
        typealias Change = @Sendable (PaykitWalletRequests) async -> Void
        let changes: [(name: String, duringTheLook: Change, reads: Int, looks: Int)] = [
            ("nothing", { _ in }, 1, 1),
            ("a read", { host in _ = await host.reading(wallet) { read } }, 1, 2),
            ("a read that failed", { host in _ = try? await host.reading(wallet) { throw URLError(.timedOut) } }, 2, 2),
            ("the app was left", { host in host.returned() }, 2, 2),
            ("a short look", { _ in now.withLock { $0 += 4.9 } }, 1, 1),
            ("a long look", { _ in now.withLock { $0 += 5 } }, 2, 2),
        ]
        for (name, duringTheLook, reads, looks) in changes {
            let host = host(destinations: destinations, now: { now.withLock { $0 } })
            let looked = OSAllocatedUnfairLock(initialState: 0)
            let before = await wallet.calls.count

            let result = try await host.payAutomatically(request, allowance: Data([1]), sats: 1500, isDue: {
                let isFirst = looked.withLock {
                    $0 += 1
                    return $0 == 1
                }
                if isFirst {
                    await duringTheLook(host)
                }
                return true
            })

            XCTAssertEqual(result, .outcome(.pending(attemptId: "a1")), name)
            XCTAssertEqual(looked.withLock { $0 }, looks, name)
            let calls = await wallet.calls.dropFirst(before)
            XCTAssertEqual(Array(calls), Array(repeating: "receive", count: reads) + ["pay"], name)
        }
    }

    /// Reads the feed of `wallet` until `held` ends.
    private func read(_ wallet: PaykitRequestsWallet, by host: PaykitWalletRequests, until held: AsyncStream<Void>) -> Task<Void, Never> {
        let report = report()
        return Task {
            _ = await host.reading(wallet) {
                for await _ in held {}
                return report
            }
        }
    }

    /// Where that read fails, the feed is read again first, as a cancellation can be in what wasn't read.
    @MainActor
    func testAPaymentUnderAnAllowanceWaitsForAReadUnderWayAndGoesOutAfterOneLook() async throws {
        let wallet = try XCTUnwrap(wallet)
        let request = oneTime(payee: requestId.payee)
        var byHand = request
        byHand.id = requestId
        await wallet.set(requests: [byHand, request])
        let destinations = FakeDestinations([destination(PaykitBitcoin.lightningBolt11)], plans: plans)
        let report = report()
        let reads: [(name: String, isAnswered: Bool, error: Error?, calls: [String])] = [
            ("a whole one", true, nil, ["pay"]), ("what follows it fails", true, URLError(.timedOut), ["pay"]),
            ("it fails", false, URLError(.timedOut), ["receive", "pay"]),
        ]
        for (name, isAnswered, error, expected) in reads {
            let host = host(destinations: destinations)
            host.noteRead(wallet, end: .complete)
            let before = await wallet.calls.count
            let (held, goOn) = AsyncStream<Void>.makeStream()
            let read = Task {
                _ = try await host.reading(wallet) { onAnswer in
                    for await _ in held {}
                    if isAnswered {
                        onAnswer(report)
                    }
                    if let error {
                        throw error
                    }
                    return report
                }
            }
            await eventually("the read is under way") { host.isBehind(wallet) }
            let looks = OSAllocatedUnfairLock(initialState: 0)

            let payment = Task {
                try await host.payAutomatically(request, allowance: Data([1]), sats: 1500, isDue: {
                    looks.withLock { $0 += 1 }
                    return true
                })
            }
            try await Task.sleep(for: .milliseconds(200))
            XCTAssertEqual(looks.withLock { $0 }, 0, "Its cancellation may be in what is read")
            goOn.finish()

            let result = try await payment.value
            XCTAssertEqual(result, .outcome(.pending(attemptId: "a1")), name)
            XCTAssertEqual(looks.withLock { $0 }, 1, name)
            let calls = await wallet.calls.dropFirst(before)
            XCTAssertEqual(Array(calls), expected, name)
            _ = await read.result
        }

        let host = host(destinations: destinations)
        host.noteRead(wallet, end: .complete)
        _ = try? await host.reading(wallet) { _ in throw URLError(.timedOut) }
        let before = await wallet.calls.count
        _ = try await host.pay(requestId, plan: lightningPlan)
        let calls = await wallet.calls.dropFirst(before)
        XCTAssertEqual(Array(calls), ["pay"], "The user who pays saw the request")
    }

    @MainActor
    func testAPaymentUnderAnAllowanceIsntMadeDuringAReadThatGoesOnOrBeginsDuringTheLook() async throws {
        let wallet = try XCTUnwrap(wallet)
        let request = try oneTime(payee: key(5).bytes)
        await wallet.set(requests: [request])
        let destinations = FakeDestinations([destination(PaykitBitcoin.lightningBolt11)], plans: plans)
        for beginsDuringTheLook in [false, true] {
            let host = host(readWait: .milliseconds(200), destinations: destinations)
            host.noteRead(wallet, end: .complete)
            let (held, goOn) = AsyncStream<Void>.makeStream()
            let begin: @MainActor @Sendable () async -> Void = {
                _ = self.read(wallet, by: host, until: held)
                await self.eventually("the read is under way") { host.isBehind(wallet) }
            }
            if !beginsDuringTheLook {
                await begin()
            }
            let looks = OSAllocatedUnfairLock(initialState: 0)

            let result = try await host.payAutomatically(request, allowance: Data([1]), sats: 1500, isDue: {
                looks.withLock { $0 += 1 }
                await begin()
                return true
            })

            XCTAssertEqual(result, .refused(code: "read_again"), "It waits for the next pass")
            XCTAssertEqual(looks.withLock { $0 }, beginsDuringTheLook ? 1 : 0)
            let calls = await wallet.calls
            XCTAssertEqual(calls, [])
            goOn.finish()
            await eventually("the read ends") { !host.isBehind(wallet) }
        }
    }

    /// Paykit counts an earlier payment for the Allowance until it was asked how that ended, also one that never went out.
    @MainActor
    func testAPaymentUnderAnAllowanceGoesOutOnlyOnceThoseThatTheReadCanDecideWereAskedFor() async throws {
        let wallet = try XCTUnwrap(wallet)
        let request = try oneTime(payee: key(5).bytes)
        await wallet.set(requests: [request])
        let isEarlierCounted = OSAllocatedUnfairLock(initialState: true)
        let limit = PaymentDecision.error(error: .Permanent(failure: PaykitFakeFailure(code: "allowance_limit")))
        await wallet.set(beforePaying: {
            let decision = isEarlierCounted.withLock { $0 } ? limit : .outcome(outcome: .pending(attemptId: "a1"))
            await wallet.set(payResult: PaymentResult(decision: decision, publicFailures: []))
        })
        let earlier = paymentEntry("a0", stage: .paying)
        let destinations = FakeDestinations([destination(PaykitBitcoin.lightningBolt11)], plans: plans)
        for isHandled in [true, false] {
            isEarlierCounted.withLock { $0 = true }
            let before = await wallet.calls.count
            let resumes = PaykitPaymentResumes()
            let host = host(resumes: resumes, readWait: isHandled ? .seconds(60) : .milliseconds(300), destinations: destinations)
            host.noteRead(wallet, end: .complete)
            let (unanswered, answer) = AsyncStream<Void>.makeStream()
            defer { answer.finish() }
            let asking = Task {
                await resumes.run(isNodeRunning: { true }, payments: { [earlier] }, resume: {
                    let isRead = resumes.wholeReads > 0
                    if isRead, !isHandled {
                        for await _ in unanswered {}
                    }
                    isEarlierCounted.withLock { $0 = !isRead }
                    return PaykitResumedPayments(
                        entries: isRead ? [] : [earlier], uncertain: isRead ? [] : ["a0"], wholeReads: resumes.wholeReads
                    )
                })
            }
            defer { asking.cancel() }
            await eventually("Paykit can't tell before the read") { resumes.uncertain == ["a0"] }
            let (held, goOn) = AsyncStream<Void>.makeStream()
            let report = report()
            let read = Task {
                let number = OSAllocatedUnfairLock(initialState: 0)
                _ = await host.reading(wallet) { onAnswer in
                    for await _ in held {}
                    onAnswer(report)
                    number.withLock { $0 = resumes.feedAnswered() }
                    return report
                }
                return number.withLock { $0 }
            }
            await eventually("the read is under way") { host.isBehind(wallet) }

            let payment = Task {
                try await host.payAutomatically(request, allowance: Data([1]), sats: 1500, isDue: { true })
            }
            try await Task.sleep(for: .milliseconds(100))
            goOn.finish()
            let number = await read.value
            // What it brought is handled only after that.
            try await Task.sleep(for: .milliseconds(100))
            var calls = await wallet.calls.dropFirst(before)
            XCTAssertEqual(Array(calls), [])
            if isHandled {
                resumes.feedWasRead(number)
            }

            let result = try await payment.value
            XCTAssertEqual(result, isHandled ? .outcome(.pending(attemptId: "a1")) : .refused(code: "read_again"))
            if !isHandled {
                isEarlierCounted.withLock { $0 = false }
                let patient = self.host(resumes: resumes, readWait: .seconds(60), destinations: destinations)
                let start = ContinuousClock.now
                _ = try await patient.pay(requestId, plan: lightningPlan)
                XCTAssertLessThan(ContinuousClock.now - start, .seconds(10), "A payment by hand doesn't wait")
                XCTAssertTrue(resumes.isOwed, "Paykit didn't answer yet")
            }
            calls = await wallet.calls.dropFirst(before)
            XCTAssertEqual(calls.filter { $0 == "pay" }.count, 1)
        }
    }

    /// Its own read can decide an earlier payment as well as the feed's.
    @MainActor
    func testAPaymentUnderAnAllowanceHasPaykitAskedAfterItsOwnReadAndOneByHandDoesnt() async throws {
        let wallet = try XCTUnwrap(wallet)
        let request = oneTime(payee: requestId.payee)
        var byHand = request
        byHand.id = requestId
        await wallet.set(requests: [byHand, request])
        let paid = PaymentResult(decision: .outcome(outcome: .paid(attemptId: "a1", proofMessageId: nil)), publicFailures: [])
        await wallet.set(payResult: paid)
        // By hand first, and how long before.
        for byHandBefore: TimeInterval? in [5, 1, nil] {
            let before = await wallet.calls.count
            // Nothing else has Paykit asked again.
            let resumes = PaykitPaymentResumes(sleep: { _ in throw CancellationError() })
            let earlier = paymentEntry("a0", stage: .paying)
            let asks = OSAllocatedUnfairLock(initialState: 0)
            let asking = Task {
                await resumes.run(isNodeRunning: { true }, payments: { [earlier] }, resume: {
                    asks.withLock { $0 += 1 }
                    return PaykitResumedPayments(entries: [earlier], uncertain: ["a0"], wholeReads: resumes.wholeReads)
                })
            }
            defer { asking.cancel() }
            await eventually("Paykit can't tell before the read") { resumes.uncertain == ["a0"] && !resumes.isOwed }
            await wallet.set(duringCatchUp: { resumes.feedAnsweredApart() })
            let now = OSAllocatedUnfairLock(initialState: Date())
            let host = host(
                resumes: resumes, destinations: FakeDestinations([destination(PaykitBitcoin.lightningBolt11)], plans: plans),
                now: { now.withLock { $0 } }
            )

            if let byHandBefore {
                _ = try await host.pay(requestId, plan: lightningPlan)
                try await Task.sleep(for: .milliseconds(100))
                XCTAssertEqual(asks.withLock { $0 }, 1)
                XCTAssertTrue(resumes.isOwed)
                now.withLock { $0 += byHandBefore }
            }
            let result = try await host.payAutomatically(request, allowance: Data([1]), sats: 1500, isDue: { true })
            XCTAssertEqual(result, .outcome(.paid(attemptId: "a1", proofMessageId: nil)))
            let name = "by hand before: \(String(describing: byHandBefore))"
            XCTAssertEqual(asks.withLock { $0 }, 2, name)
            let calls = await wallet.calls.dropFirst(before)
            let own = byHandBefore == 1 ? ["pay"] : ["receive", "pay"]
            XCTAssertEqual(Array(calls), (byHandBefore == nil ? [] : ["receive", "pay"]) + own, name)
        }
    }

    /// Only with the node Paykit can be asked, and it can start while the Allowances are looked at.
    @MainActor
    func testAPaymentUnderAnAllowanceIsPutOffWhenTheNodeStartsMeanwhile() async throws {
        let request = try oneTime(payee: key(5).bytes)
        await wallet.set(requests: [request])
        let resumes = PaykitPaymentResumes()
        let hasNode = OSAllocatedUnfairLock(initialState: false)
        let isAsking = OSAllocatedUnfairLock(initialState: false)
        let asking = Task {
            await resumes.run(isNodeRunning: { hasNode.withLock { $0 } }, payments: {
                isAsking.withLock { $0 = true }
                return []
            }, resume: { PaykitResumedPayments(entries: [], uncertain: [], wholeReads: 0) })
        }
        defer { asking.cancel() }
        await eventually("it waits for the node") { isAsking.withLock { $0 } && !resumes.isOwed }
        let host = host(resumes: resumes, destinations: FakeDestinations([destination(PaykitBitcoin.lightningBolt11)], plans: plans))

        let result = try await host.payAutomatically(request, allowance: Data([1]), sats: 1500, isDue: {
            hasNode.withLock { $0 = true }
            resumes.nodeStarted()
            return true
        })

        XCTAssertEqual(result, .refused(code: "read_again"))
        let calls = await wallet.calls
        XCTAssertFalse(calls.contains("pay"))
    }

    /// What a read brought can take long to handle, and the feed goes on meanwhile.
    func testTheAgeOfAReadCountsFromItsOwnEnd() async throws {
        let wallet = try XCTUnwrap(wallet)
        let request = try oneTime(payee: key(5).bytes)
        var next = request
        next.id = RequestId(payee: request.id.payee, requestHash: Data(repeating: 9, count: 32))
        await wallet.set(requests: [request, next])
        let now = OSAllocatedUnfairLock(initialState: Date())
        let host = host(
            destinations: FakeDestinations([destination(PaykitBitcoin.lightningBolt11)], plans: plans), now: { now.withLock { $0 } }
        )
        let slowReads = OSAllocatedUnfairLock(initialState: 1)
        wallet.noteEnd.withLock {
            $0.append { _, _ in
                if slowReads.withLock({
                    $0 -= 1
                    return $0 >= 0
                }) {
                    now.withLock { $0 += 5 }
                }
            }
        }

        var result = try await host.payAutomatically(request, allowance: Data([1]), sats: 1500, isDue: { true })
        XCTAssertEqual(result, .outcome(.pending(attemptId: "a1")))
        var calls = await wallet.calls
        XCTAssertEqual(calls, ["receive", "receive", "pay"])

        slowReads.withLock { $0 = .max }
        now.withLock { $0 += 5 }
        result = try await host.payAutomatically(next, allowance: Data([1]), sats: 1500, isDue: { true })
        XCTAssertEqual(result, .refused(code: "read_again"), "It waits for the next read")
        calls = await wallet.calls
        XCTAssertEqual(calls.dropFirst(3), ["receive", "receive", "receive"])
        XCTAssertEqual(host.requestsBeingPaid, [PaykitIncomingRequest.ID(request: request.id)], "Only the first is under way")
    }

    /// What follows the answer can take a while, and what the user's other devices changed meanwhile isn't in it.
    func testTheAgeOfAReadCountsFromPaykitsAnswer() async throws {
        let wallet = try XCTUnwrap(wallet)
        let request = try oneTime(payee: key(5).bytes)
        await wallet.set(requests: [request])
        let now = OSAllocatedUnfairLock(initialState: Date())
        let host = host(
            destinations: FakeDestinations([destination(PaykitBitcoin.lightningBolt11)], plans: plans), now: { now.withLock { $0 } }
        )
        let read = report()
        _ = await host.reading(wallet) { onAnswer in
            onAnswer(read)
            now.withLock { $0 += 5 }
            return read
        }

        let result = try await host.payAutomatically(request, allowance: Data([1]), sats: 1500, isDue: { true })
        XCTAssertEqual(result, .outcome(.pending(attemptId: "a1")))
        let calls = await wallet.calls
        XCTAssertEqual(calls, ["receive", "pay"])
    }

    func testAReadThatEndsAfterALaterAnswerDoesntReplaceIt() async throws {
        let wallet = try XCTUnwrap(wallet)
        let host = host()
        let (complete, more) = (report(), report(more: true))

        _ = await host.reading(wallet) { onAnswer in
            onAnswer(complete)
            _ = await host.reading(wallet) { more }
            return complete
        }

        XCTAssertTrue(host.isBehind(wallet))
        XCTAssertFalse(host.wasReadToEnd(wallet))
    }

    /// As when it can't be told then whether another phone took over.
    func testAnAnswerCountsThoughWhatFollowsTheReadFails() async throws {
        let wallet = try XCTUnwrap(wallet)
        let host = host()
        let (complete, more) = (report(), report(more: true))
        _ = await host.reading(wallet) { complete }

        _ = try? await host.reading(wallet) { onAnswer in
            onAnswer(more)
            throw URLError(.timedOut)
        }

        XCTAssertTrue(host.isBehind(wallet))
        XCTAssertFalse(host.wasReadToEnd(wallet))
    }

    func testNothingIsPaidUnderAnAllowanceOnAReadThatBeganBeforeTheUserCameBack() async throws {
        let wallet = try XCTUnwrap(wallet)
        let request = try oneTime(payee: key(5).bytes)
        var next = request
        next.id = RequestId(payee: request.id.payee, requestHash: Data(repeating: 9, count: 32))
        await wallet.set(requests: [request, next])
        let start = Date()
        let host = host(destinations: FakeDestinations([destination(PaykitBitcoin.lightningBolt11)], plans: plans), now: { start })
        let returns = OSAllocatedUnfairLock(initialState: 1)
        let read = report()
        wallet.noteEnd.withLock { $0 = [] }
        await wallet.set(duringCatchUp: { [weak host] in
            _ = await host?.reading(wallet) {
                if returns.withLock({
                    $0 -= 1
                    return $0 >= 0
                }) {
                    host?.returned()
                }
                return read
            }
        })

        var result = try await host.payAutomatically(request, allowance: Data([1]), sats: 1500, isDue: { true })
        XCTAssertEqual(result, .outcome(.pending(attemptId: "a1")))
        var calls = await wallet.calls
        XCTAssertEqual(calls, ["receive", "receive", "pay"])

        returns.withLock { $0 = .max }
        host.returned()
        result = try await host.payAutomatically(next, allowance: Data([1]), sats: 1500, isDue: { true })
        XCTAssertEqual(result, .refused(code: "read_again"), "It waits for the next read")
        calls = await wallet.calls
        XCTAssertEqual(calls.dropFirst(3), ["receive", "receive", "receive"])
    }

    func testAReadToTheEndOfTheFeedCountsAsOneThoughSomethingInItStillWaits() throws {
        let wallet = try XCTUnwrap(wallet)
        let host = host()
        XCTAssertFalse(host.wasReadToEnd(wallet))
        let ends: [(PaykitFeedReadEnd, isAtEnd: Bool)] = [
            (.complete, true), (.incomplete, true), (.deferred, true), (.more, false), (.stopped, false), (.accountGone, false),
        ]
        for (end, isAtEnd) in ends {
            host.noteRead(wallet, end: end)
            XCTAssertEqual(host.wasReadToEnd(wallet), isAtEnd, "\(end)")
        }
        host.noteRead(wallet, end: .complete)
        XCTAssertFalse(host.wasReadToEnd(FakeWallet(plans: plans, orders: orders)), "Another wallet's")
    }

    /// The wallet of a sign-out still answers until all that is under way with it has ended.
    func testNothingIsPaidByItselfOnceItsWalletIsNoLongerTheOpenOne() async throws {
        let wallet = try XCTUnwrap(wallet)
        var request = try oneTime(payee: key(5).bytes)
        request.manualOnly = false
        await wallet.set(requests: [request])
        for next in [nil, FakeWallet(plans: plans, orders: orders)] {
            let open = OSAllocatedUnfairLock<FakeWallet?>(initialState: wallet)
            let host = host(
                destinations: FakeDestinations([destination(PaykitBitcoin.lightningBolt11)], plans: plans),
                openWallet: { open.withLock { $0 } }
            )
            host.noteRead(wallet, end: .complete)

            let result = try await host.payAutomatically(request, allowance: Data([1]), sats: 1500, isDue: {
                open.withLock { $0 = next }
                return true
            })

            XCTAssertNil(result, "another opened: \(next != nil)")
            XCTAssertEqual(host.requestsBeingPaid, [])
        }
        let payments = await wallet.allowancePayCalls.count
        XCTAssertEqual(payments, 0)
    }

    func testARequestInAReadThatLeftMoreIsListedToPayByHandThoughNoPassRan() async throws {
        let wallet = try XCTUnwrap(wallet)
        var request = try oneTime(payee: key(5).bytes)
        request.manualOnly = false
        await wallet.set(allowances: [allowance(from: request.id.payee)])
        await wallet.set(requests: [request])
        for end in [PaykitFeedReadEnd.more, .stopped] {
            let host = host(automaticPayments: automaticPayments())
            host.noteRead(wallet, end: end)
            await host.afterReceive(wallet)

            let listed = try await host.incomingRequests()
            XCTAssertEqual(listed.map(\.status), [.payable], "\(end)")
            XCTAssertEqual(listed.map(\.awaitsAutomaticPayment), [true], "\(end): an Allowance may still pay it")
            let paid = try await host.pay(request.id, plan: lightningPlan).result
            XCTAssertEqual(paid, .outcome(.pending(attemptId: "a1")), "\(end)")
        }
        let automatic = await wallet.allowancePayCalls.count
        XCTAssertEqual(automatic, 0)
    }

    func testARequestShowsAfterAMinuteWhileTheFeedStaysStoppedAndIsPaidOnceItIsReadOn() async throws {
        let wallet = try XCTUnwrap(wallet)
        let now = OSAllocatedUnfairLock(initialState: Date())
        var request = try oneTime(payee: key(5).bytes)
        request.manualOnly = false
        await wallet.set(allowances: [allowance(from: request.id.payee)])
        let destinations = FakeDestinations([destination(PaykitBitcoin.lightningBolt11)], plans: plans)
        let host = host(destinations: destinations, now: { now.withLock { $0 } })
        let automatic = automaticPayments(by: host, now: { now.withLock { $0 } })
        await automatic.afterReceive(wallet, isReconciled: true).value
        await wallet.set(requests: [request])
        await wallet.set(readEnds: [.stopped])

        await automatic.payWaiting()?.value
        let atFirst = await automatic.covered(among: [request])
        XCTAssertEqual(atFirst, .init(hidden: [request.id]))

        now.withLock { $0 += PaykitAutomaticPayments.hiddenWait }
        await automatic.payWaiting()?.value
        let afterwards = await automatic.covered(among: [request])
        XCTAssertEqual(afterwards, .init(waiting: [request.id]), "The user can pay it")
        let early = await wallet.allowancePayCalls.count
        XCTAssertEqual(early, 0)

        host.noteRead(wallet, end: .complete)
        await automatic.afterReceive(wallet, isReconciled: true).value
        let calls = await wallet.allowancePayCalls.count
        XCTAssertEqual(calls, 1)
    }

    func testAnAutomaticPaymentWithoutALightningDestinationPaysNothing() async throws {
        let request = try oneTime(payee: key(5).bytes)
        await wallet.set(requests: [request])
        let savings = FakeDestinations([destination("btc-regtest-p2wpkh")], plans: plans)
        let none = FakeDestinations([], plans: plans)

        for (destinations, code) in [(savings, "no_lightning_destination"), (none, "no_destination")] {
            let host = host(destinations: destinations)
            let result = try await host.payAutomatically(request, allowance: Data([1]), sats: 1500, isDue: { true })
            XCTAssertEqual(result, .refused(code: code))
            XCTAssertEqual(host.requestsBeingPaid, [], "The user can pay it")
        }

        let calls = await wallet.allowancePayCalls
        XCTAssertTrue(calls.isEmpty)
    }

    func testAnAutomaticPaymentsOutcomeIsToldSinceNoScreenShowsIt() async throws {
        let request = try oneTime(payee: key(5).bytes)
        await wallet.set(requests: [request])
        await wallet.set(payResult: PaymentResult(
            decision: .outcome(outcome: .paid(attemptId: "a1", proofMessageId: nil)), publicFailures: []
        ))
        let destinations = FakeDestinations([destination(PaykitBitcoin.lightningBolt11)], plans: plans)

        _ = try await host(destinations: destinations)
            .payAutomatically(request, allowance: Data([1]), sats: 1500, isDue: { true })

        let applied = await effects.applied
        XCTAssertEqual(applied.map(\.isShown), [false])
    }

    func testARequestTheUserIsPayingIsNotPaidAutomaticallyToo() async throws {
        let wallet = try XCTUnwrap(wallet)
        let request = try oneTime(payee: key(5).bytes)
        await wallet.set(requests: [request])
        await wallet.holdPay()
        let host = host(destinations: FakeDestinations([destination(PaykitBitcoin.lightningBolt11)], plans: plans))
        let byHand = Task { try await host.pay(request.id, plan: lightningPlan) }
        while await !wallet.isPaying {
            await Task.yield()
        }

        let meanwhile = try await host.payAutomatically(request, allowance: Data([1]), sats: 1500, isDue: { true })
        XCTAssertNil(meanwhile)
        await wallet.endPay()
        _ = try await byHand.value
        XCTAssertEqual(host.requestsBeingPaid, [PaykitIncomingRequest.ID(request: request.id)])
        let afterwards = try await host.payAutomatically(request, allowance: Data([1]), sats: 1500, isDue: { true })
        XCTAssertNil(afterwards, "Theirs may have gone out")

        let calls = await wallet.allowancePayCalls
        XCTAssertTrue(calls.isEmpty)
    }

    func testRequestsSayWhatAnAllowancePaysOrMayStillPay() async throws {
        let wallet = try XCTUnwrap(wallet)
        let payee = try key(5).bytes
        var covered = oneTime(payee: payee)
        covered.manualOnly = false
        var paid = oneTime(payee: payee, status: .paid)
        paid.id = RequestId(payee: payee, requestHash: Data(repeating: 8, count: 32))
        paid.allowance = Data([1])
        await wallet.set(allowances: [allowance(from: payee)])
        let automatic = automaticPayments(canPay: false)
        await automatic.afterReceive(wallet, isReconciled: true).value
        await wallet.set(requests: [covered, paid])

        let requests = try await host(automaticPayments: automatic).incomingRequests()

        XCTAssertEqual(requests.map(\.awaitsAutomaticPayment), [true, false])
        XCTAssertEqual(requests.map(\.isAutoPaid), [false, true])
        XCTAssertEqual(requests.first?.status, .payable, "The user can still pay it from the list")
    }

    func testAPeriodAnotherAppPaidUnderAnAllowanceSaysSo() async throws {
        let start = Date().paykitMs - 2 * dayMs - dayMs / 2
        let periods = (0 ..< 2).map { BillingPeriod(startsAt: start + $0 * dayMs, endsAt: start + ($0 + 1) * dayMs) }
        var subscribed = try recurring(status: .subscribed, payee: key(3).bytes, startsAt: start, paidPeriods: periods)
        subscribed.periods[1].allowance = Data([1])
        await wallet.set(recurring: [subscribed])

        let requests = try await host().incomingRequests()

        XCTAssertEqual(requests.map(\.status), [.paid, .paid, .payable])
        XCTAssertEqual(requests.map(\.isAutoPaid), [false, true, false])
    }

    func testADuePeriodIsNeverPaidUnderAnAllowanceAndItsReminderStays() async throws {
        let wallet = try XCTUnwrap(wallet)
        let payee = try key(3).bytes
        let start = Date().paykitMs - dayMs / 2
        var subscribed = recurring(status: .subscribed, payee: payee, startsAt: start)
        subscribed.manualOnly = false
        await wallet.set(allowances: [allowance(from: payee)])
        let automatic = automaticPayments()
        let host = host(automaticPayments: automatic)
        await automatic.afterReceive(wallet, isReconciled: true).value

        await wallet.set(recurring: [subscribed])
        await host.afterReceive(wallet)
        await automatic.afterReceive(wallet, isReconciled: true).value

        let (periods, allowances) = await (wallet.periodCalls.count, wallet.allowancePayCalls.count)
        XCTAssertEqual(periods, 0)
        XCTAssertEqual(allowances, 0)
        let requests = try await host.incomingRequests()
        XCTAssertEqual(requests.map(\.status), [.payable], "The user pays the period")
        XCTAssertEqual(requests.map(\.awaitsAutomaticPayment), [false])
        let subscriptions = try await host.subscriptions()
        XCTAssertEqual(
            PaykitSubscriptionReminders.reminders(subscriptions, now: Date()).first?.periodStart, start + dayMs, "The next one is reminded of"
        )
    }

    // MARK: Reminders

    func testNoReminderFallsForAPeriodAlreadyPaid() throws {
        let subscription = try XCTUnwrap(PaykitSubscription(recurring(status: .subscribed, paidPeriods: [day(0)]), payee: key(3).publicKey))

        let reminders = PaykitSubscriptionReminders.reminders([subscription], now: date(startMs - dayMs))

        XCTAssertEqual(reminders.first?.date, date(startMs + dayMs), "The first period was paid on acceptance; the second is due")
    }

    func testAFirstPeriodThatStartedAtItsAnchorBeforeTheRecurrenceGetsNoReminderInThePast() throws {
        // The first period runs from the anchor, half a day before the recurrence starts; now lies between the two.
        let anchor = startMs - dayMs / 2
        let subscription = try XCTUnwrap(PaykitSubscription(recurring(status: .subscribed, anchor: anchor), payee: key(3).publicKey))

        let reminders = PaykitSubscriptionReminders.reminders([subscription], now: date(startMs - dayMs / 4))

        XCTAssertEqual(reminders.first?.date, date(anchor + dayMs), "The next period, at the anchor's next boundary")
    }

    func testOnlyAnAcceptedSubscriptionGetsReminders() throws {
        let open = try XCTUnwrap(PaykitSubscription(recurring(status: .open), payee: key(3).publicKey))

        XCTAssertTrue(PaykitSubscriptionReminders.reminders([open], now: date(startMs + dayMs / 2)).isEmpty)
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

    func testNobodyWaitsForLongWhileIOSDoesNotAnswerAboutRemindersAndTheirOrderStays() async {
        let generation = PaykitSubscriptionReminders.Generation()
        let steps = OSAllocatedUnfairLock<[String]>(initialState: [])
        let (answers, answer) = AsyncStream<Void>.makeStream()
        defer { answer.finish() }
        let returned = expectation(description: "Neither the removal nor the refresh after it is waited out")
        Task {
            await PaykitSubscriptionReminders.removeAll(in: generation, removePending: {
                for await _ in answers {}
                steps.withLock { $0.append("removed") }
            })
            await PaykitSubscriptionReminders.refresh(in: generation, from: { [] }, schedule: { _, _ in
                steps.withLock { $0.append("scheduled") }
            })
            returned.fulfill()
        }
        await fulfillment(of: [returned], timeout: 10)
        XCTAssertEqual(steps.withLock { $0 }, [])

        answer.finish()
        await eventually("the refresh follows the removal") { steps.withLock { $0 } == ["removed", "scheduled"] }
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
}

private final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var now: Date

    init(_ now: Date) {
        self.now = now
    }

    var date: Date {
        get { lock.withLock { now } }
        set { lock.withLock { now = newValue } }
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    var count: Int {
        lock.withLock { value }
    }

    func next() -> Int {
        lock.withLock {
            value += 1
            return value
        }
    }
}

private extension PaykitWalletRequests {
    /// All that follows a read of the feed, one after the other.
    func followRead(of wallet: PaykitRequestsWallet) async {
        await afterReceive(wallet)
        let (reads, read) = AsyncStream<Void>.makeStream()
        read.yield()
        read.finish()
        await followReceived(after: reads, wallet)
    }
}
