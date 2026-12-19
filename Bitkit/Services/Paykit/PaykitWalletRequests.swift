import Foundation
import Paykit

/// The `NativeWallet` calls the request flows make, so the mapping can run against a fake.
protocol PaykitRequestsWallet: Sendable {
    func requests() async throws -> [OneTimeRequest]
    func recurringRequests() async throws -> [RecurringRequest]
    func payRequest(id: RequestId, options: PaymentOptions) async throws -> PaymentResult
    func acceptSubscription(id: RequestId, options: AcceptOptions?) async throws -> SentMessage
    func payPeriod(id: RequestId, period: BillingPeriod, options: PaymentOptions) async throws -> PaymentResult
    func cancelRequest(id: RequestId, reason: String?) async throws -> String
    func sendRequest(to: Data, draft: RequestDraft) async throws -> SentRequest
    func payeeActivity() async throws -> [PayeeRequest]
    func cancelSentRequest(record: Data, reason: String?) async throws -> String
    func confirmPayment(record: Data, details: ReceiptDetails?) async throws -> String?
    func messageDelivery(msgId: String) async throws -> MessageDelivery?
    func payments() async throws -> [PaymentEntry]
    func paymentOutcomes() async throws -> [PaymentOutcome]
    func acknowledgePaymentOutcome(outcome: PaymentOutcome) async throws
    func resumePayments() async throws -> [PaymentOutcome]
    /// Reads the feed once, so a `record_read_owed` edit can go again.
    func catchUp() async throws
}

extension NativeWallet: PaykitRequestsWallet {
    func catchUp() async throws {
        _ = try await receive()
    }
}

/// The orders this identity sent, kept by the host before Paykit sends them.
protocol PaykitSentRequestStoring: Sendable {
    func load() throws -> [PaykitSentRequest]
    func save(_ requests: [PaykitSentRequest]) throws
}

struct PaykitSentRequestFile: PaykitSentRequestStoring {
    let url: URL

    static var live: PaykitSentRequestFile {
        PaykitSentRequestFile(url: Env.paykitStorage.appendingPathComponent("sent-requests.json"))
    }

    func load() throws -> [PaykitSentRequest] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        return try JSONDecoder().decode([PaykitSentRequest].self, from: Data(contentsOf: url))
    }

    func save(_ requests: [PaykitSentRequest]) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(requests).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}

/// What a payment outcome does in the app before Paykit is told it was handled: the payee's contact goes on the
/// payment's activity, and request screens reload.
protocol PaykitOutcomeEffects: Sendable {
    func apply(_ outcome: PaymentOutcome, payment: PaymentEntry?, attempt: PaykitMethodAttempt?) async throws
}

enum PaykitRequestsError: LocalizedError {
    case walletUnavailable
    case invalidPublicKey
    case unknownRequest

    var errorDescription: String? {
        switch self {
        case .walletUnavailable: t("contacts__error_unavailable")
        case .invalidPublicKey, .unknownRequest: t("common__error")
        }
    }
}

@MainActor
extension PaykitRequestsError {
    /// Whether a request call that threw `error` ended because the wallet went away under it, as at a wipe or a sign-out,
    /// or because its screen is gone: then it has nothing to report.
    static func isQuietEnd(_ error: Error, isShown: Bool) -> Bool {
        if error is CancellationError || !isShown {
            return true
        }
        if case .Closed = error as? WalletError {
            return true
        }
        if case .walletUnavailable = error as? PaykitRequestsError {
            return !WipeCoordinator.shared.allowsWalletWork
        }
        return false
    }
}

/// `PaykitRequestsHost` on the open Paykit wallet.
final class PaykitWalletRequests: PaykitRequestsHost, @unchecked Sendable {
    static let shared = PaykitWalletRequests()

    /// Posted when a request or a payment changed, or the wallet closed, so screens that show them reload. Only a change
    /// also marks the wallet backup.
    static let changedNotification = Notification.Name("PaykitRequestsChanged")

    private static let context = "PaykitWalletRequests"

    private let wallet: @Sendable () async -> PaykitRequestsWallet?
    private let orders: PaykitSentRequestStoring
    private let journal: PaykitMethodJournal
    private let ledger: PaykitOutcomeLedgerStoring
    private let plans: PaykitPaymentPlans
    private let effects: @Sendable () -> PaykitOutcomeEffects?
    private let usdtAddress: @Sendable () async throws -> String
    private let contactPay: @Sendable () async -> PaykitContactPayWallet?
    private let reminders: @Sendable (@escaping @Sendable () async -> [PaykitIncomingRequest]?) async -> Void
    private let receipts: PaykitReceiptTracking
    private let verified: PaykitVerifiedPayment
    private let creditAsking: PaykitCreditAsking
    private let lock = NSLock()
    private var outcomesTail: Task<Void, Error>?
    /// Payments, request sends and cancels under way, which a closing wallet waits for, so none writes its journals, outcomes
    /// or orders after a wipe.
    private var orderWorkCount = 0
    private var orderWorkWaiters: [CheckedContinuation<Void, Never>] = []
    /// Orders whose send hasn't returned yet: only the send sets their status, from its delivery, so the feed matching
    /// the payee's record meanwhile never reads them as requested before the payer's inbox has them.
    private var sendsInFlight: Set<UUID> = []
    /// The refusals each subscription's acceptance took, by request hash, so a later Pay of the same sheet leaves them out.
    private var acceptances: [Data: AcceptOptions] = [:]
    private var creditTail: Task<Bool, Never>?
    private var forgets = 0

    init(
        wallet: @escaping @Sendable () async -> PaykitRequestsWallet? = { await PaykitWalletService.shared.nativeWallet },
        orders: PaykitSentRequestStoring = PaykitSentRequestFile.live,
        journal: PaykitMethodJournal = PaykitMethodJournal(store: PaykitMethodJournalFile.live),
        ledger: PaykitOutcomeLedgerStoring = PaykitOutcomeLedgerFile.live,
        plans: PaykitPaymentPlans = .shared,
        effects: @escaping @Sendable () -> PaykitOutcomeEffects? = { PaykitOutcomeEffectsRegistry.shared.effects },
        usdtAddress: @escaping @Sendable () async throws -> String = { try await PaykitUsdtLiveRail.shared.ownAddress() },
        contactPay: @escaping @Sendable () async -> PaykitContactPayWallet? = { nil },
        reminders: @escaping @Sendable (@escaping @Sendable () async -> [PaykitIncomingRequest]?) async -> Void = {
            await PaykitSubscriptionReminders.refresh(from: $0)
        },
        receipts: PaykitReceiptTracking = .live,
        verified: PaykitVerifiedPayment = .shared,
        creditAsking: PaykitCreditAsking = .live
    ) {
        self.creditAsking = creditAsking
        self.receipts = receipts
        self.verified = verified
        self.contactPay = contactPay
        self.reminders = reminders
        self.wallet = wallet
        self.orders = orders
        self.journal = journal
        self.ledger = ledger
        self.plans = plans
        self.effects = effects
        self.usdtAddress = usdtAddress
    }

    // MARK: Payer

    func incomingRequests() async throws -> [PaykitIncomingRequest] {
        let wallet = try await openWallet()
        let oneTime = try await wallet.requests().compactMap { request in
            (try? PaykitWalletContacts.publicKey(request.id.payee)).map { PaykitIncomingRequest(request, payee: $0) }
        }
        let now = Date()
        let recurring = try await wallet.recurringRequests().compactMap { request in
            (try? PaykitWalletContacts.publicKey(request.id.payee)).flatMap { PaykitIncomingRequest(request, payee: $0, now: now) }
        }
        return oneTime + recurring
    }

    func payPeriod(of request: PaykitIncomingRequest, plan: PaykitPaymentPlan, confirmed: [PaymentRefusal]) async throws -> PaykitPayResult {
        try await orderWork { try await payPeriodNow(of: request, plan: plan, confirmed: confirmed) }
    }

    private func payPeriodNow(
        of request: PaykitIncomingRequest,
        plan: PaykitPaymentPlan,
        confirmed: [PaymentRefusal]
    ) async throws -> PaykitPayResult {
        guard let period = request.period else { throw PaykitRequestsError.unknownRequest }
        let wallet = try await openWallet()
        if !request.isSubscribed {
            let acceptance = Self.acceptOptions(confirmed)
            do {
                _ = try await PaykitRecordReadOwed.retrying(receive: { try await wallet.catchUp() }) {
                    try await wallet.acceptSubscription(id: request.id, options: acceptance)
                }
                if let acceptance {
                    lock.withLock { acceptances[request.id.requestHash] = acceptance }
                }
            } catch let WalletError.NeedsUser(failure) {
                // A request held after a restore, or a blocked payee's, is accepted only on the user's yes to that refusal.
                if let question = failure.refusal().flatMap(PaykitPaymentConfirmation.init) {
                    return .needsConfirmation(question)
                }
                guard failure.code() == "subscribed" else { throw WalletError.NeedsUser(failure: failure) }
            } catch {
                // An acceptance that landed earlier answers `subscribed`; the period is paid all the same.
                guard Self.failureCode(error) == "subscribed" else { throw error }
            }
            // The screens and reminders show it as a subscription now, whatever the payment comes to.
            notifyChanged()
            await refreshReminders()
        }
        // As for a one-time request: a period's payment at another amount than the one reviewed sends nothing.
        var plan = plan
        plan.reviewedReference = try await wallet.recurringRequests().first { $0.id == request.id }?.paymentReference
        plan.isRequestReview = true
        // The refusals an acceptance took aren't the payment's, whichever Pay made it.
        let accepted = lock.withLock { acceptances[request.id.requestHash] }
        let confirmed = confirmed.filter { refusal in
            accepted.map { $0.possiblyCancelledConfirmed !== refusal && $0.blockedConfirmed !== refusal } ?? true
        }
        var result = try await plans.during(plan) {
            try await wallet.payPeriod(id: request.id, period: period, options: Self.periodOptions(confirmed, publicEndpoints: false))
        }
        // Bitkit's subscriptions name no destination and Bitkit sends no Private Payment List, so a period waiting for
        // one would wait for good: the Pay the user tapped for this payee pays its public endpoints instead.
        if case let .error(error) = result.decision, let code = Self.failure(of: error)?.code(),
           ContactPaymentRefusal.offersPublicEndpoints(code)
        {
            result = try await plans.during(plan) {
                try await wallet.payPeriod(id: request.id, period: period, options: Self.periodOptions(confirmed, publicEndpoints: true))
            }
        }
        let decided = try await decide(result, wallet: wallet)
        // Kept only while the user is asked: the Pay that answers leaves those holds out.
        if !Self.isAsking(decided) {
            lock.withLock { acceptances[request.id.requestHash] = nil }
        }
        await refreshReminders()
        return decided
    }

    private static func isAsking(_ result: PaykitPayResult) -> Bool {
        if case .needsConfirmation = result {
            return true
        }
        return false
    }

    private func isForgotten(since started: Int) -> Bool {
        lock.withLock { forgets } != started
    }

    /// The identity's acceptances go with it, and a credit still running keeps nothing.
    func forgetAcceptances() {
        lock.withLock {
            acceptances = [:]
            forgets += 1
        }
    }

    /// The reminders follow a subscription accepted, paid or cancelled here at once, not at the next `receive`, which
    /// may never come before the app is closed.
    private func refreshReminders() async {
        await reminders { try? await self.incomingRequests() }
    }

    /// The holds the user confirmed for accepting a subscription, nil when there are none.
    static func acceptOptions(_ confirmed: [PaymentRefusal]) -> AcceptOptions? {
        let held = confirmed.first {
            if case .heldAfterRestore = $0.kind() {
                return true
            }
            return false
        }
        let blocked = confirmed.first {
            if case .blocked = $0.kind() {
                return true
            }
            return false
        }
        guard held != nil || blocked != nil else { return nil }
        return AcceptOptions(possiblyCancelledConfirmed: held, blockedConfirmed: blocked)
    }

    private static func periodOptions(_ confirmed: [PaymentRefusal], publicEndpoints: Bool) -> PaymentOptions {
        PaymentOptions(
            endpoint: nil, listApp: nil, publicEndpointsConfirmed: publicEndpoints, unconfirmedIdentityConfirmed: false,
            confirmedRefusals: confirmed
        )
    }

    static func failureCode(_ error: Error) -> String? {
        switch error as? WalletError {
        case let .NeedsUser(failure), let .Permanent(failure), let .RetryLater(failure), let .NotSent(failure), let .OutcomeUnknown(failure):
            failure.code()
        default:
            nil
        }
    }

    func pay(_ id: RequestId, plan: PaykitPaymentPlan, confirmed: [PaymentRefusal]) async throws -> PaykitPayResult {
        try await orderWork { try await payNow(id, plan: plan, confirmed: confirmed) }
    }

    private func payNow(_ id: RequestId, plan: PaykitPaymentPlan, confirmed: [PaymentRefusal]) async throws -> PaykitPayResult {
        let wallet = try await openWallet()
        let options = PaymentOptions(
            endpoint: nil, listApp: nil, publicEndpointsConfirmed: false, unconfirmedIdentityConfirmed: false, confirmedRefusals: confirmed
        )
        var plan = plan
        plan.reviewedReference = try await wallet.requests().first { $0.id == id }?.paymentReference
        plan.isRequestReview = true
        let result = try await plans.during(plan) { try await wallet.payRequest(id: id, options: options) }
        return try await decide(result, wallet: wallet)
    }

    func payContact(
        _ publicKey: String,
        plan: PaykitPaymentPlan,
        publicEndpoint: PaykitPublicEndpoint?,
        confirmed: [PaymentRefusal]
    ) async throws -> PaykitPayResult {
        try await orderWork { try await payContactNow(publicKey, plan: plan, publicEndpoint: publicEndpoint, confirmed: confirmed) }
    }

    private func payContactNow(
        _ publicKey: String,
        plan: PaykitPaymentPlan,
        publicEndpoint: PaykitPublicEndpoint?,
        confirmed: [PaymentRefusal]
    ) async throws -> PaykitPayResult {
        let payee = try Self.peer(publicKey)
        let (wallet, payer) = try await openContactPay()
        let amount = plan.rail == .usdt ? PaykitUsdt.amount(units: plan.usdtUnits ?? 0) : PaykitBitcoin.amount(sats: plan.amountSats)
        // Public endpoints are paid only when the user picked one; the wallet never switches lists by itself.
        let options = PaymentOptions(
            endpoint: publicEndpoint?.identifier, listApp: publicEndpoint?.appId, publicEndpointsConfirmed: publicEndpoint != nil,
            unconfirmedIdentityConfirmed: false, confirmedRefusals: confirmed
        )
        let result = try await plans.during(plan) { try await payer.payWithoutRequest(payee: payee, amount: amount, options: options) }
        return try await decide(result, wallet: wallet)
    }

    func publicEndpoints(of publicKey: String) async throws -> [PaykitPublicEndpoint] {
        let payee = try Self.peer(publicKey)
        return try await openContactPay().payer.payeePublicEndpoints(payee: payee, unconfirmedIdentityConfirmed: false)
    }

    private func decide(_ result: PaymentResult, wallet: PaykitRequestsWallet) async throws -> PaykitPayResult {
        notifyChanged()
        switch result.decision {
        case let .outcome(outcome):
            // The payment is decided; an outcome not handled now comes back from the feed and is handled there.
            do {
                try await handleOutcomes([outcome], wallet: wallet)
            } catch {
                Logger.warn("Paykit payment outcome not handled yet: \(PaykitWalletService.describe(error))", context: Self.context)
            }
            return .outcome(outcome)
        case let .error(error):
            if case .OutcomeUnknown = error {
                Logger.warn("Paykit can't tell whether a payment went out", context: Self.context)
                return .unknown
            }
            guard let failure = Self.failure(of: error) else { throw error }
            if let refusal = failure.refusal(), let question = PaykitPaymentConfirmation(refusal) {
                return .needsConfirmation(question)
            }
            Logger.warn("Paykit refused paying a request: code=\(failure.code())", context: Self.context)
            return .refused(code: failure.code())
        }
    }

    private static func failure(of error: WalletError) -> WalletFailure? {
        switch error {
        case let .NeedsUser(failure), let .RetryLater(failure), let .NotSent(failure), let .Permanent(failure), let .Recovery(failure):
            failure
        default:
            nil
        }
    }

    func decline(_ id: RequestId) async throws {
        let wallet = try await openWallet()
        _ = try await PaykitRecordReadOwed.retrying(receive: { try await wallet.catchUp() }) {
            try await wallet.cancelRequest(id: id, reason: nil)
        }
        notifyChanged()
        await refreshReminders()
    }

    // MARK: Payee

    func sendRequest(
        to payer: String,
        sats: UInt64,
        note: String,
        expiresAt: Date?,
        endpoints: [ListEndpoint]
    ) async throws -> PaykitSentRequest {
        let invoice = endpoints.first { $0.identifier == PaykitBitcoin.lightningBolt11 }?.payload
        let address = endpoints.first { PaykitBitcoin.isOnchain($0.identifier) }?.payload
        let order = PaykitSentRequest(
            id: UUID(), payer: payer, sats: sats, note: note, createdAt: Date(), expiresAt: expiresAt, invoice: invoice, address: address
        )
        return try await send(order, amount: PaykitBitcoin.amount(sats: sats), endpoints: endpoints)
    }

    func sendRequest(to payer: String, usdtUnits: UInt64, note: String, expiresAt: Date?) async throws -> PaykitSentRequest {
        let address = try await usdtAddress()
        let order = PaykitSentRequest(
            id: UUID(), payer: payer, sats: 0, note: note, createdAt: Date(), expiresAt: expiresAt, invoice: nil, address: nil,
            usdtUnits: usdtUnits
        )
        return try await send(
            order, amount: PaykitUsdt.amount(units: usdtUnits), endpoints: [ListEndpoint(identifier: PaykitUsdt.identifier, payload: address)]
        )
    }

    /// The payer pays each period to this wallet's public endpoints, which stay current as they rotate.
    func sendSubscription(to payer: String, sats: UInt64, note: String, frequency: SubscriptionFrequency) async throws -> PaykitSentRequest {
        let order = PaykitSentRequest(
            id: UUID(), payer: payer, sats: sats, note: note, createdAt: Date(), expiresAt: nil, invoice: nil, address: nil, frequency: frequency
        )
        return try await send(
            order,
            amount: PaykitBitcoin.amount(sats: sats),
            endpoints: nil,
            recurrence: frequency.recurrence(startingAt: order.createdAt)
        )
    }

    private func send(
        _ order: PaykitSentRequest,
        amount: Amount,
        endpoints: [ListEndpoint]?,
        recurrence: Recurrence? = nil
    ) async throws -> PaykitSentRequest {
        try await orderWork { try await sendNow(order, amount: amount, endpoints: endpoints, recurrence: recurrence) }
    }

    private func sendNow(
        _ order: PaykitSentRequest,
        amount: Amount,
        endpoints: [ListEndpoint]?,
        recurrence: Recurrence?
    ) async throws -> PaykitSentRequest {
        var order = order
        let peer: Data
        do {
            peer = try PaykitWalletContacts.peer(order.payer)
        } catch {
            throw PaykitRequestsError.invalidPublicKey
        }
        let wallet = try await openWallet()
        // The order is kept before the request goes out, so a crash in between can still be matched (host guide,
        // "Selling with a request").
        try mutateOrders {
            $0.append(order)
            sendsInFlight.insert(order.id)
        }
        defer { lock.withLock { _ = sendsInFlight.remove(order.id) } }
        let draft = RequestDraft(
            amount: amount,
            destination: endpoints.map { .endpoints(endpoints: $0) } ?? .any,
            paymentReference: PaykitPaymentReference.make(note: order.note, orderId: order.id),
            proposalExpiresAtMs: order.expiresAt.map { UInt64($0.timeIntervalSince1970 * 1000) },
            paymentDeadlineMs: nil,
            acceptedEndpointIdentifiers: nil,
            conversion: nil,
            recurrence: recurrence,
            periodDeadlineS: nil,
            perPeriodEndpoints: false,
            metadataJson: nil,
            inviteCode: nil
        )
        let sent: SentRequest
        do {
            sent = try await PaykitRecordReadOwed.retrying(receive: { try await wallet.catchUp() }) {
                try await wallet.sendRequest(to: peer, draft: draft)
            }
        } catch {
            // Only a request Paykit didn't send loses its order; any other failure may still land, and the feed
            // matches the order to its record.
            if case .NotSent = error as? WalletError {
                _ = try? mutateOrders { orders in
                    orders.removeAll { $0.id == order.id }
                }
            }
            throw error
        }
        // Only the hash, the message and the sending status change: the feed may have matched the order to its record
        // meanwhile. A request Paykit only queued stays sending until the payer's inbox accepts it.
        let requestHash = sent.request?.requestHash
        order.requestHash = requestHash
        order.msgId = sent.msgId
        order.status = Self.status(sending: sent.delivery)
        try mutateOrders { orders in
            if let index = orders.firstIndex(where: { $0.id == order.id }) {
                orders[index].requestHash = orders[index].requestHash ?? requestHash
                orders[index].msgId = sent.msgId
                if orders[index].status == .sending {
                    orders[index].status = Self.status(sending: sent.delivery)
                }
                order = orders[index]
            }
        }
        notifyChanged()
        return order
    }

    func sentRequests() async throws -> [PaykitSentRequest] {
        try lock.withLock { try orders.load() }.sorted { $0.createdAt > $1.createdAt }
    }

    func cancelSentRequest(_ id: UUID) async throws {
        try await orderWork { try await cancelSentRequestNow(id) }
    }

    private func cancelSentRequestNow(_ id: UUID) async throws {
        let wallet = try await openWallet()
        if try order(id)?.record == nil {
            try await followOrders(wallet)
        }
        // A request whose record isn't known yet can't be cancelled at the payer, so it isn't shown cancelled either.
        guard let record = try order(id)?.record else { throw PaykitRequestsError.unknownRequest }
        _ = try await PaykitRecordReadOwed.retrying(receive: { try await wallet.catchUp() }) {
            try await wallet.cancelSentRequest(record: record, reason: nil)
        }
        try mutateOrders { orders in
            if let index = orders.firstIndex(where: { $0.id == id }) {
                orders[index].status = .cancelled
            }
        }
        notifyChanged()
    }

    // MARK: Feed

    /// Runs after each `receive` and after payments resume: acts on and acknowledges payment outcomes, follows the
    /// orders' records and credits each proof that arrived.
    func afterReceive(_ wallet: PaykitRequestsWallet) async {
        do {
            // A payment still open (a Lightning payment that outlasted `pay`, an outcome not yet written) progresses
            // only through a resume.
            let isOpen = try await wallet.payments().contains { ![.finished, .abandoned].contains($0.stage) }
            try await handleOutcomes(isOpen ? wallet.resumePayments() : wallet.paymentOutcomes(), wallet: wallet)
        } catch {
            Logger.warn("Paykit payment outcomes not handled: \(PaykitWalletService.describe(error))", context: Self.context)
        }
        do {
            try await followOrders(wallet)
        } catch {
            Logger.warn("Paykit sent requests not refreshed: \(PaykitWalletService.describe(error))", context: Self.context)
        }
        await refreshReceipts(wallet)
    }

    /// Reads where each receipt's delivery stands, after a credit or a flush sent it.
    func refreshReceipts(_ wallet: PaykitRequestsWallet) async {
        await receipts.refresh { try await wallet.messageDelivery(msgId: $0) }
    }

    /// One batch at a time, so the outcome ledger never loses a rank to a batch running alongside.
    func handleOutcomes(_ outcomes: [PaymentOutcome], wallet: PaykitRequestsWallet) async throws {
        guard !outcomes.isEmpty else { return }
        try await inLedgerOrder { try await self.handleOutcomesInOrder(outcomes, wallet: wallet) }
    }

    /// The strongest outcome handled per attempt, for the wallet backup.
    func outcomeLedger() async throws -> [String: PaykitOutcomeRank] {
        try await inLedgerOrder { try self.ledger.load() }
    }

    /// Puts a backup's ledger back before its wallet is restored, so outcomes the restore brings back act once.
    func restoreOutcomeLedger(_ ranks: [String: PaykitOutcomeRank]) async throws {
        try await inLedgerOrder { try self.ledger.save(ranks) }
    }

    private func inLedgerOrder<T: Sendable>(_ body: @escaping @Sendable () async throws -> T) async throws -> T {
        let task = lock.withLock {
            let previous = outcomesTail
            let next = Task {
                _ = await previous?.result
                return try await body()
            }
            outcomesTail = Task { _ = try await next.value }
            return next
        }
        return try await task.value
    }

    /// Returns once no payment, request send or cancel is under way.
    func ordersSettled() async {
        await withCheckedContinuation { (settled: CheckedContinuation<Void, Never>) in
            let isIdle = lock.withLock {
                guard orderWorkCount > 0 else { return true }
                orderWorkWaiters.append(settled)
                return false
            }
            if isIdle {
                settled.resume()
            }
        }
    }

    private func orderWork<T>(_ body: () async throws -> T) async throws -> T {
        lock.withLock { orderWorkCount += 1 }
        defer {
            let waiters: [CheckedContinuation<Void, Never>] = lock.withLock {
                orderWorkCount -= 1
                guard orderWorkCount == 0 else { return [] }
                defer { orderWorkWaiters = [] }
                return orderWorkWaiters
            }
            waiters.forEach { $0.resume() }
        }
        return try await body()
    }

    /// Returns once every batch handed to `handleOutcomes` ended, a batch chained while it waits included, so a closing
    /// wallet waits for a payment's outcome.
    func outcomesHandled() async {
        var tail = lock.withLock { outcomesTail }
        while let waited = tail {
            _ = await waited.result
            tail = lock.withLock { outcomesTail == waited ? nil : outcomesTail }
        }
    }

    private func handleOutcomesInOrder(_ outcomes: [PaymentOutcome], wallet: PaykitRequestsWallet) async throws {
        let payments = try await wallet.payments()
        let handler = PaykitPaymentOutcomes(
            ledger: ledger,
            apply: { [journal, effects] outcome in
                let attemptId = PaykitOutcomeRank.attemptId(outcome)
                let payment = payments.first { $0.attemptId == attemptId }
                try await effects()?.apply(outcome, payment: payment, attempt: try? journal.attempt(attemptId))
            },
            acknowledge: { try await wallet.acknowledgePaymentOutcome(outcome: $0) }
        )
        // Only outcomes acted on change anything: one whose acknowledgement keeps failing comes back on every pass.
        let before = try ledger.load()
        defer {
            if (try? ledger.load()) != before {
                notifyChanged()
            }
        }
        try await handler.handle(outcomes)
    }

    /// Credits the payment `record` holds once the user accepted the risk its refusal named.
    func creditAccepted(_ record: Data, wallet: PaykitRequestsWallet) async {
        guard await credit(record, wallet: wallet) else { return }
        // The sent request shows its new state at once, not at the next receive.
        try? await followOrders(wallet)
        await refreshReceipts(wallet)
        notifyChanged()
    }

    /// Credits a received payment and sends its receipt, true when it did. Credits run one at a time: the payment Paykit
    /// verified is read from one slot.
    private func credit(_ record: Data, wallet: PaykitRequestsWallet) async -> Bool {
        let task = lock.withLock {
            let previous = creditTail
            let task = Task { _ = await previous?.value; return await self.creditNow(record, wallet: wallet) }
            creditTail = task
            return task
        }
        return await task.value
    }

    /// A refusal that only the user's yes can lift is asked, never answered here.
    private func creditNow(_ record: Data, wallet: PaykitRequestsWallet) async -> Bool {
        _ = verified.take()
        // A credit that outlasts a sign-out or wipe shows and asks nothing for the identity that left.
        let started = lock.withLock { forgets }
        // Read again where the receipt or question is shown, so a forget between this check and that one leaves nothing.
        let isCurrent: @Sendable () -> Bool = { [self] in !isForgotten(since: started) }
        do {
            let messageId = try await wallet.confirmPayment(record: record, details: creditAsking.details(record))
            guard isCurrent() else { return false }
            if let messageId, let paymentId = verified.take() {
                await receipts.issued(paymentId, messageId, isCurrent)
            }
            return true
        } catch _ where isForgotten(since: started) {
            return false
        } catch let WalletError.NeedsUser(failure) {
            if let risk = PaykitCreditQuestion.Risk(code: failure.code()) {
                await creditAsking.ask(PaykitCreditQuestion(record: record, risk: risk), isCurrent)
            } else {
                Logger.warn("Paykit payment not credited: \(failure.code())", context: Self.context)
            }
        } catch {
            Logger.warn("Paykit payment not credited: \(PaykitWalletService.describe(error))", context: Self.context)
        }
        return false
    }

    func followOrders(_ wallet: PaykitRequestsWallet) async throws {
        let records = try await wallet.payeeActivity()
        var changed = false
        // A recurring request is credited by Billing Period, each with its own record (host guide, "Selling with a request").
        let oneTime: [Data] = records.filter { $0.status == .proofReceived && !$0.recurring && $0.requestHash != nil }.map(\.record)
        let periods: [Data] = records.filter(\.recurring).flatMap { $0.periods.filter { $0.paid && !$0.credited }.map(\.record) }
        let credits = oneTime + periods
        for record in credits where await credit(record, wallet: wallet) {
            changed = true
        }
        let current = changed ? try await wallet.payeeActivity() : records
        var deliveries: [String: MessageDelivery] = [:]
        for msgId in try lock.withLock({ try orders.load() }).filter({ $0.status == .sending }).compactMap(\.msgId) {
            deliveries[msgId] = try? await wallet.messageDelivery(msgId: msgId)
        }
        let followed = try mutateOrders { orders in
            for index in orders.indices where !sendsInFlight.contains(orders[index].id) {
                if orders[index].requestHash == nil, let hash = Self.unlinkedRecord(of: orders[index], in: current, orders: orders) {
                    orders[index].requestHash = hash
                }
                let wasSending = orders[index].status == .sending
                if let hash = orders[index].requestHash, let record = current.first(where: { $0.requestHash == hash }) {
                    orders[index].record = record.record
                    orders[index].status = Self.status(record.status, current: orders[index].status)
                }
                // The payee's own record reads requested before the payer's inbox has the request: only its delivery says.
                if wasSending, [.sending, .requested].contains(orders[index].status), let msgId = orders[index].msgId {
                    orders[index].status = deliveries[msgId].map(Self.status(sending:)) ?? .sending
                }
            }
        }
        // A quiet pass changes nothing, so nothing reloads or is backed up.
        if changed || followed {
            notifyChanged()
        }
    }

    /// The record an order whose send went unanswered made: the only one to that payer for that amount that no other
    /// order holds, while no other order still unlinked asked that payer for that amount. A payee's record carries no
    /// payment reference, so two such orders can't be told apart and both stay unlinked rather than risk swapping.
    static func unlinkedRecord(of order: PaykitSentRequest, in records: [PayeeRequest], orders: [PaykitSentRequest]) -> Data? {
        guard let peer = try? PaykitWalletContacts.peer(order.payer) else { return nil }
        let amount = Self.amount(of: order)
        let isTwin = { (other: PaykitSentRequest) in
            other.id != order.id && other.requestHash == nil && Self.amount(of: other) == amount
                && PubkyPublicKeyFormat.matches(other.payer, order.payer)
        }
        guard !orders.contains(where: isTwin) else { return nil }
        let linked = Set(orders.compactMap(\.requestHash))
        let matches = records.filter {
            $0.payer == peer && $0.amount == amount && $0.recurring == (order.frequency != nil)
                && $0.requestHash.map { !linked.contains($0) } == true
        }
        return matches.count == 1 ? matches[0].requestHash : nil
    }

    private static func amount(of order: PaykitSentRequest) -> Amount {
        order.usdtUnits.map(PaykitUsdt.amount(units:)) ?? PaykitBitcoin.amount(sats: order.sats)
    }

    /// A sent request's status from its delivery: requested once the payer's inbox accepted it, failed once delivery
    /// ended, else still sending.
    static func status(sending delivery: MessageDelivery) -> PaykitSentRequest.Status {
        switch delivery {
        case .accepted: .requested
        case .failed: .failed
        default: .sending
        }
    }

    static func status(_ status: PayeeStatus, current: PaykitSentRequest.Status) -> PaykitSentRequest.Status {
        switch status {
        // The payee's own record reads requested whatever the delivery did, so it never undoes a cancel or a failed delivery.
        case .requested: [.cancelled, .failed].contains(current) ? current : .requested
        case .accepted: .accepted
        case .rejected: .declined
        case .cancelled: .cancelled
        case .proofReceived: .proofReceived
        case .receipted: .paid
        case .other: current
        }
    }

    // MARK: Helpers

    private func order(_ id: UUID) throws -> PaykitSentRequest? {
        try lock.withLock { try orders.load() }.first { $0.id == id }
    }

    private func openContactPay() async throws -> (wallet: PaykitRequestsWallet, payer: PaykitContactPayWallet) {
        guard PaykitFeatureFlags.canPayWithoutRequest, let payer = await contactPay() else { throw PaykitRequestsError.walletUnavailable }
        return try await (openWallet(), payer)
    }

    private static func peer(_ publicKey: String) throws -> Data {
        do {
            return try PaykitWalletContacts.peer(publicKey)
        } catch {
            throw PaykitRequestsError.invalidPublicKey
        }
    }

    private func openWallet() async throws -> PaykitRequestsWallet {
        guard let wallet = await wallet() else { throw PaykitRequestsError.walletUnavailable }
        return wallet
    }

    /// Whether `change` changed the orders.
    @discardableResult
    private func mutateOrders(_ change: (inout [PaykitSentRequest]) -> Void) throws -> Bool {
        try lock.withLock {
            let before = try orders.load()
            var current = before
            change(&current)
            guard current != before else { return false }
            try orders.save(current)
            return true
        }
    }

    private func notifyChanged() {
        NotificationCenter.default.post(name: Self.changedNotification, object: nil)
        PaykitWalletService.markBackupChanged()
    }
}

/// Where the app registers its outcome effects at launch, so the host stays free of UI types.
final class PaykitOutcomeEffectsRegistry: @unchecked Sendable {
    static let shared = PaykitOutcomeEffectsRegistry()

    private let lock = NSLock()
    private var registered: PaykitOutcomeEffects?

    var effects: PaykitOutcomeEffects? {
        get { lock.withLock { registered } }
        set { lock.withLock { registered = newValue } }
    }
}
