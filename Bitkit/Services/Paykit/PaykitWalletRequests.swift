import Foundation
import Paykit

/// The `NativeWallet` calls the request flows make, so the mapping can run against a fake.
protocol PaykitRequestsWallet: Sendable {
    func requests() async throws -> [OneTimeRequest]
    func payRequest(id: RequestId, options: PaymentOptions) async throws -> PaymentResult
    func cancelRequest(id: RequestId, reason: String?) async throws -> String
    func sendRequest(to: Data, draft: RequestDraft) async throws -> SentRequest
    func payeeActivity() async throws -> [PayeeRequest]
    func cancelSentRequest(record: Data, reason: String?) async throws -> String
    func confirmPayment(record: Data, details: ReceiptDetails?) async throws -> String?
    func payments() async throws -> [PaymentEntry]
    func paymentOutcomes() async throws -> [PaymentOutcome]
    func acknowledgePaymentOutcome(outcome: PaymentOutcome) async throws
    func resumePayments() async throws -> [PaymentOutcome]
    func messageDelivery(msgId: String) async throws -> MessageDelivery?
    /// The peers the user blocked, in this or another app.
    func blockedPeers() async throws -> Set<Data>
    /// Reads the feed once, so a `record_read_owed` edit can go again.
    @discardableResult
    func catchUp() async throws -> PaykitFeedReadEnd
}

/// Where one read of the feed ended.
enum PaykitFeedReadEnd {
    /// At the end of the feed, with every record listed and everything this wallet kept sent.
    case complete
    /// The next read goes on.
    case more
    /// Something still waits, so what the wallet's records lack may yet come.
    case incomplete
}

extension NativeWallet: PaykitRequestsWallet {
    func blockedPeers() async throws -> Set<Data> {
        try await Set(allowList().deny)
    }

    func catchUp() async throws -> PaykitFeedReadEnd {
        try await PaykitFeedReadEnd(receive())
    }
}

extension PaykitFeedReadEnd {
    init(_ report: WalletReceiveReport) {
        let keepsBatches = report.events.contains {
            if case .delivery(.keptBatchesWaiting) = $0.data {
                true
            } else {
                false
            }
        }
        // Entries a refused certificate holds back aren't in the records either.
        self = if report.stopped || report.certificateRefused != nil {
            .incomplete
        } else if report.more {
            .more
        } else {
            report.recordsUnlisted == nil && !keepsBatches ? .complete : .incomplete
        }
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
        do {
            return try JSONDecoder().decode([PaykitSentRequest].self, from: Data(contentsOf: url))
        } catch CocoaError.fileReadNoSuchFile {
            return []
        }
    }

    func save(_ requests: [PaykitSentRequest]) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(requests).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}

/// The requests the user dismissed here, by payee and request hash.
protocol PaykitDismissedRequestStoring: Sendable {
    func load() throws -> Set<String>
    func save(_ keys: Set<String>) throws
}

struct PaykitDismissedRequestFile: PaykitDismissedRequestStoring {
    let url: URL

    static var live: PaykitDismissedRequestFile {
        PaykitDismissedRequestFile(url: Env.paykitStorage.appendingPathComponent("dismissed-requests.json"))
    }

    func load() throws -> Set<String> {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        return try JSONDecoder().decode(Set<String>.self, from: Data(contentsOf: url))
    }

    func save(_ keys: Set<String>) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(keys).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}

/// What a payment outcome does in the app before Paykit is told it was handled: the payee's contact goes on the
/// payment's activity, and request screens reload.
protocol PaykitOutcomeEffects: Sendable {
    /// `isShown` when the screen that paid shows how it ended, so nothing else has to say it.
    func apply(_ outcome: PaymentOutcome, payment: PaymentEntry?, attempt: PaykitMethodAttempt?, isShown: Bool) async throws
    /// Keeps, also across a restart, that `attempt` may have paid: it began, and Paykit didn't answer how it ended.
    func keepUnanswered(_ attempt: PaykitMethodAttempt, requestHash: Data?) async throws
}

enum PaykitRequestsError: LocalizedError {
    case walletUnavailable
    case invalidPublicKey
    case unknownRequest
    /// The payment names no destination the user reviewed.
    case unnamedDestination
    case contactCantReceive
    case noteTooLong

    var errorDescription: String? {
        switch self {
        case .walletUnavailable: t("contacts__error_unavailable")
        case .invalidPublicKey, .unknownRequest, .unnamedDestination: t("common__error")
        case .contactCantReceive: t("wallet__payment_request_recipient_unavailable")
        case .noteTooLong: t("wallet__payment_request_note_too_long")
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

    /// Posted when a request or a payment changed, so screens that show them reload.
    static let changedNotification = Notification.Name("PaykitRequestsChanged")

    /// Why this wallet cancels a request paid without a proof, as the payer reads it. A text of the protocol, so not translated.
    static let paidOutsideReason = "Paid outside Paykit"
    /// How long a proof may take to follow the money before the request is cancelled at the payer.
    static let proofWait: TimeInterval = 60 * 60
    /// How long a receipt is asked for again. Paykit names it only while this wallet confirms its payment: a restored one
    /// does once it has synced, or never, so it isn't asked at each pass for good.
    static let receiptWait: TimeInterval = 10 * 60

    /// How old the last read of the feed may be when a payment starts.
    static let freshRead: TimeInterval = 5
    /// How many reads in a row look for a request, so a feed that keeps growing doesn't hold its screen.
    private static let maxFeedReads = 20

    /// The payer's Dispatch takes nothing from this wallet.
    static let notAdmittedCode = "dispatch_not_admitted"

    private static let context = "PaykitWalletRequests"

    private let wallet: @Sendable () async -> PaykitRequestsWallet?
    private let orders: PaykitSentRequestStoring
    private let journal: PaykitMethodJournal
    private let ledger: PaykitOutcomeLedgerStoring
    private let dismissed: PaykitDismissedRequestStoring
    private let plans: PaykitPaymentPlans
    private let effects: @Sendable () -> PaykitOutcomeEffects?
    private let destinationWallet: @Sendable () async -> PaykitDestinationWallet?
    private let canPayWithoutRequest: @Sendable () -> Bool
    private let lnurl: PaykitLnurlPay
    private let received: PaykitReceivedPayments
    private let walletBackup: PaykitWalletBackupStore
    private let openIdentity: @Sendable () -> String?
    private let now: @Sendable () -> Date
    private let lock = NSLock()
    private var outcomesTail: Task<Void, Error>?
    /// Payments, request sends and cancels under way, which a closing wallet waits for, so none writes its journals, outcomes
    /// or orders after a wipe.
    private var orderWorkCount = 0
    private var orderWorkWaiters: [CheckedContinuation<Void, Never>] = []
    /// Orders whose send hasn't returned yet: only the send sets their status, from its delivery, so the feed matching
    /// the payee's record meanwhile never reads them as requested before the payer's inbox has them.
    private var sendsInFlight: Set<UUID> = []
    /// Running payments of each request, and the requests a payment went out for that has not failed since.
    private var paymentsInFlight: [RequestId: Int] = [:]
    private var paidRequests: Set<RequestId> = []
    /// The latest payment's view of each request, gone once no payment of it is prepared any more.
    private var reviewedRequests: [RequestId: () -> PaykitReviewedRequest?] = [:]
    /// Attempts that failed: the feed can learn it before `pay` returns the same attempt as still open.
    private var failedAttempts: Set<String> = []
    /// What the payment of each attempt is known by, from Paykit checking its proof until its receipt is kept.
    private var verifiedPayments: [String: [String]] = [:]
    /// When each receipt was first asked for again, by the record it is in.
    private var receiptsAskedAt: [Data: Date] = [:]
    /// The deny list as last read, and the wallet it was read from, so the request lists never wait for a read. It is
    /// that wallet's alone: after a sign-out, a wipe or a change of identity nothing is known until it is read again.
    private var denyList: DenyList?

    /// When the feed was last read to its end, and the wallet that read it.
    private var lastRead: FeedRead?

    private struct FeedRead {
        weak var wallet: AnyObject?
        let at: Date
    }

    private struct DenyList {
        weak var wallet: AnyObject?
        let peers: Set<Data>
    }

    /// The check for payments without a proof: under way, asked for again meanwhile, and still owed an answer.
    private var isCheckingReceived = false
    private var isReceivedCheckWanted = false
    private var isReceivedCheckOwed = true
    /// Orders whose money was looked for since launch, so one long over isn't looked for again.
    private var receivedChecked: Set<UUID> = []

    init(
        wallet: @escaping @Sendable () async -> PaykitRequestsWallet? = { await PaykitWalletService.shared.nativeWallet },
        orders: PaykitSentRequestStoring = PaykitSentRequestFile.live,
        journal: PaykitMethodJournal = .live,
        ledger: PaykitOutcomeLedgerStoring = PaykitOutcomeLedgerFile.live,
        dismissed: PaykitDismissedRequestStoring = PaykitDismissedRequestFile.live,
        plans: PaykitPaymentPlans = .shared,
        effects: @escaping @Sendable () -> PaykitOutcomeEffects? = { PaykitOutcomeEffectsRegistry.shared.effects },
        destinationWallet: @escaping @Sendable () async -> PaykitDestinationWallet? = { await PaykitWalletService.shared.nativeWallet },
        canPayWithoutRequest: @escaping @Sendable () -> Bool = { PaykitFeatureFlags.canPayWithoutRequest },
        lnurl: PaykitLnurlPay = .live,
        received: PaykitReceivedPayments = .live,
        walletBackup: PaykitWalletBackupStore = .keychain,
        openIdentity: @escaping @Sendable () -> String? = { PaykitWalletService.openWalletIdentity },
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.received = received
        self.walletBackup = walletBackup
        self.openIdentity = openIdentity
        self.now = now
        self.destinationWallet = destinationWallet
        self.canPayWithoutRequest = canPayWithoutRequest
        self.lnurl = lnurl
        self.wallet = wallet
        self.orders = orders
        self.journal = journal
        self.ledger = ledger
        self.dismissed = dismissed
        self.plans = plans
        self.effects = effects
    }

    // MARK: Payer

    func incomingRequests() async throws -> [PaykitIncomingRequest] {
        let wallet = try await openWallet()
        let requests = try await wallet.requests()
        let blocked = lastReadDenyList(of: wallet) ?? []
        let beingPaid = requestsBeingPaid
        let dismissed = requests.contains { $0.status == .cancelled } ? dismissedRequests() : []
        let listed: [PaykitIncomingRequest] = requests.compactMap { request in
            // Paykit marks a blocked payee's open request from its own last read of the deny list.
            guard request.status != .blocked, let payee = try? PaykitWalletContacts.publicKey(request.id.payee) else { return nil }
            var shown = PaykitIncomingRequest(request, payee: payee).shown(beingPaid: beingPaid)
            if dismissed.contains(Self.key(request.id)) {
                shown = shown.shownDismissed()
            }
            // As on Bitkit 3.2, nothing of a blocked contact stays in the history.
            guard PaymentRequestDisplay.isActive(shown.status) || !blocked.contains(request.id.payee) else { return nil }
            return shown
        }
        return await addingPaidEndpoints(listed, wallet: wallet)
    }

    /// Gives each paid request the endpoint it was paid to, and whether spending paid it. Only its icon needs that, so
    /// payments that can't be read leave the list as it is.
    private func addingPaidEndpoints(
        _ requests: [PaykitIncomingRequest], wallet: PaykitRequestsWallet
    ) async -> [PaykitIncomingRequest] {
        guard requests.contains(where: { $0.status == .paid }) else { return requests }
        let payments: [PaymentEntry]
        do {
            payments = try await wallet.payments()
        } catch {
            Logger.warn("Paykit can't tell how requests were paid: \(PaykitWalletService.describe(error))", context: Self.context)
            return requests
        }
        var viaSpending: Set<String> = []
        do {
            viaSpending = try Set(journal.attempts().filter(\.viaSpending).map(\.attemptId))
        } catch {
            // The endpoint still tells the balance, but for an on-chain payment from spending.
            Logger.warn("The payments from spending not read: \(error)", context: Self.context)
        }
        return requests.map { request in
            guard request.status == .paid, let payment = payments.last(where: {
                $0.paidByMethod && $0.payee == request.id.payee && $0.requestHash == request.id.requestHash
            }) else { return request }
            var paid = request
            paid.paidEndpoint = payment.endpoint
            paid.paidViaSpending = viaSpending.contains(payment.attemptId)
            return paid
        }
    }

    /// Keeps the deny list just read from `wallet` for the request lists, which reload when it changed.
    func keepDenyList(_ peers: Set<Data>, of wallet: AnyObject) {
        let changed = lock.withLock {
            let known = denyList.flatMap { $0.wallet === wallet ? $0.peers : nil } ?? []
            denyList = DenyList(wallet: wallet, peers: peers)
            return known != peers
        }
        if changed {
            notifyChanged()
        }
    }

    private func lastReadDenyList(of wallet: PaykitRequestsWallet) -> Set<Data>? {
        let wallet = wallet as AnyObject
        return lock.withLock { denyList.flatMap { $0.wallet === wallet ? $0.peers : nil } }
    }

    private func readDenyList(_ wallet: PaykitRequestsWallet) async throws -> Set<Data> {
        let peers = try await wallet.blockedPeers()
        keepDenyList(peers, of: wallet as AnyObject)
        return peers
    }

    var requestsBeingPaid: Set<RequestId> {
        lock.withLock { paidRequests.union(paymentsInFlight.keys) }
    }

    func destinations(of id: RequestId, held: PaymentRefusal?) async throws -> [PaykitDestination] {
        let payer = try await openDestinations()
        return try await destinations(confirming: held.map { [$0] } ?? []) {
            try await payer.requestDestinationPreview(id: id, options: $0)
        }
    }

    func pay(_ id: RequestId, plan: PaykitPaymentPlan) async throws -> PaykitPayment {
        lock.withLock { paymentsInFlight[id, default: 0] += 1 }
        notifyChanged()
        defer {
            lock.withLock {
                let others = (paymentsInFlight[id] ?? 1) - 1
                paymentsInFlight[id] = others > 0 ? others : nil
            }
            notifyChanged()
        }
        return try await orderWork {
            let payment = try await payNow(id, plan: plan)
            lock.withLock {
                if payment.result.mayHaveGoneOut, !failedAttempts.contains(payment.result.attemptId ?? "") {
                    paidRequests.insert(id)
                }
            }
            return payment
        }
    }

    private func payNow(_ id: RequestId, plan: PaykitPaymentPlan) async throws -> PaykitPayment {
        let wallet = try await openWallet()
        guard let destination = plan.destination else { throw PaykitRequestsError.unnamedDestination }
        var plan = try await invoiced(plan, to: destination)
        await readFeedUnlessFresh(wallet)
        let request = try await wallet.requests().first { $0.id == id }
        plan.reviewedReference = request?.paymentReference
        plan.paysFor = id.requestHash.hex
        plan.request = review(id, expiresAtMs: request?.payableUntilMs)
        return try await paying(plan, requestHash: id.requestHash, wallet: wallet) {
            try await wallet.payRequest(id: id, options: Self.options(paying: destination))
        }
    }

    func review(_ request: PaykitIncomingRequest) -> PaykitReviewedRequest {
        review(request.id, expiresAtMs: request.expiresAtMs)
    }

    private func review(_ id: RequestId, expiresAtMs: UInt64?) -> PaykitReviewedRequest {
        let reviewed = PaykitReviewedRequest(
            expiresAtMs: expiresAtMs, now: { [now] in UInt64(now().timeIntervalSince1970 * 1000) }
        )
        lock.withLock {
            reviewedRequests = reviewedRequests.filter { $0.value() != nil }
            reviewedRequests[id] = { [weak reviewed] in reviewed }
        }
        return reviewed
    }

    func destinations(
        ofContact publicKey: String, amount: Amount, isEntered: Bool, isPublic: Bool
    ) async throws -> [PaykitDestination] {
        let payee = try Self.peer(publicKey)
        let payer = try await openContactPay()
        return try await destinations(judgesAmount: isEntered, isPublic: isPublic) {
            try await payer.contactDestinationPreview(payee: payee, amount: amount, options: $0)
        }
    }

    func payContact(_ publicKey: String, plan: PaykitPaymentPlan) async throws -> PaykitPayment {
        try await orderWork {
            let payee = try Self.peer(publicKey)
            let payer = try await openContactPay()
            let wallet = try await openWallet()
            guard let destination = plan.destination else { throw PaykitRequestsError.unnamedDestination }
            let plan = try await invoiced(plan, to: destination)
            return try await paying(plan, requestHash: nil, wallet: wallet) {
                try await payer.payWithoutRequest(payee: payee, amount: destination.amount, options: Self.options(paying: destination))
            }
        }
    }

    /// `plan` with the invoice of the LNURL it pays. It is asked for before Paykit is told to pay: the wallet does nothing
    /// else until the payment method returns, so a cancel that arrives while a server is slow would go unread.
    private func invoiced(_ plan: PaykitPaymentPlan, to destination: PaykitDestination) async throws -> PaykitPaymentPlan {
        guard destination.kind == .lnurl, let msats = PaykitBitcoin.msats(destination.amount) else { return plan }
        var plan = plan
        do {
            plan.lnurlInvoice = try await lnurl.invoice(lnurl: destination.payload, amountMsats: msats, comment: plan.lnurlComment)
        } catch let refused as PaykitSendRefused {
            throw refused
        } catch {
            try Task.checkCancellation()
            Logger.warn("No invoice from an LNURL: \(error)", context: Self.context)
            throw AppError(paymentFailureReason: nil)
        }
        return plan
    }

    /// Reads the feed right before a payment, unless it was just read, so a request cancelled meanwhile isn't paid. A read
    /// that fails doesn't stop the payment.
    private func readFeedUnlessFresh(_ wallet: PaykitRequestsWallet) async {
        let isFresh = lock.withLock {
            lastRead.map { $0.wallet === wallet as AnyObject && (0 ..< Self.freshRead).contains(now().timeIntervalSince($0.at)) } ?? false
        }
        guard !isFresh else { return }
        do {
            try await wallet.catchUp()
        } catch {
            Logger.warn("Paykit feed not read before a payment: \(PaykitWalletService.describe(error))", context: Self.context)
        }
    }

    /// Every way to pay, the wallet's first choice first. Paykit shows one destination at a time, so the payment method then
    /// answers each other endpoint it was offered alone. One Paykit refuses is left out.
    private func destinations(
        judgesAmount: Bool = true, isPublic: Bool = false, confirming shown: [PaymentRefusal] = [],
        _ ask: (PaymentOptions) async throws -> ShownDestination
    ) async throws -> [PaykitDestination] {
        var preview = PaykitPreview(judgesAmount: judgesAmount)
        let (first, offered) = try await destination(preview, isPublic: isPublic, confirming: shown, ask)
        var destinations: [PaykitDestination] = []
        for endpoint in offered {
            guard endpoint != PaykitPreview.Endpoint(identifier: first.endpoint, payload: first.payload) else {
                destinations.append(first)
                continue
            }
            preview.only = endpoint
            do {
                try await destinations.append(destination(preview, isPublic: isPublic, confirming: shown, ask).0)
            } catch let error as WalletError {
                guard let failure = Self.failure(of: error) else { throw error }
                Logger.info("Paykit left out \(endpoint.identifier): code=\(failure.code())", context: Self.context)
            }
        }
        // An amount in another currency than the endpoint takes has no rate, so nothing says what to pay there.
        return await withoutRefusingLnurls(destinations.filter { $0.units != nil }, judgesAmount: judgesAmount)
    }

    /// One destination, and the endpoints the wallet pays of those it was picked from. A price a rate made comes back as a
    /// refusal first, which the review answers by showing the exact amount, so it is asked again with that refusal confirmed.
    private func destination(
        _ preview: PaykitPreview, isPublic: Bool, confirming shown: [PaymentRefusal],
        _ ask: (PaymentOptions) async throws -> ShownDestination
    ) async throws -> (PaykitDestination, offered: [PaykitPreview.Endpoint]) {
        func answer(_ confirmations: [PaymentRefusal]) async throws -> (PaykitDestination, offered: [PaykitPreview.Endpoint]) {
            try await plans.previewing(preview) {
                let shown = try await ask(PaymentOptions(
                    endpoint: nil, listApp: nil, publicEndpointsConfirmed: isPublic, unconfirmedIdentityConfirmed: false,
                    confirmedRefusals: confirmations
                ))
                let destination = PaykitDestination(
                    appId: shown.appId, endpoint: shown.identifier, payload: shown.payload, payloadHash: shown.payloadHash,
                    amount: shown.amount, isPublic: isPublic, confirmations: confirmations
                )
                return (destination, plans.offeredEndpoints)
            }
        }
        do {
            return try await answer(shown)
        } catch let error as WalletError {
            guard let failure = Self.failure(of: error), failure.code() == "priced_by_rate", let price = failure.refusal() else { throw error }
            return try await answer(shown + [price])
        }
    }

    /// Leaves out an LNURL that can't be read or doesn't take the amount, while there is another way to pay.
    private func withoutRefusingLnurls(_ destinations: [PaykitDestination], judgesAmount: Bool) async -> [PaykitDestination] {
        guard destinations.count > 1 else { return destinations }
        var payable: [PaykitDestination] = []
        for destination in destinations {
            if destination.kind == .lnurl {
                guard let limits = try? await lnurl.limits(destination.payload) else { continue }
                if judgesAmount, let msats = PaykitBitcoin.msats(destination.amount), limits.refusal(amountMsats: msats) != nil {
                    continue
                }
            }
            payable.append(destination)
        }
        return payable.isEmpty ? destinations : payable
    }

    /// Names the destination the user approved and its amount, so Paykit pays exactly that or nothing.
    private static func options(paying destination: PaykitDestination) -> PaymentOptions {
        PaymentOptions(
            endpoint: destination.endpoint, listApp: destination.appId, publicEndpointsConfirmed: destination.isPublic,
            unconfirmedIdentityConfirmed: false, confirmedRefusals: destination.confirmations,
            expectedPayloadHash: destination.payloadHash, expectedAmount: destination.amount
        )
    }

    private func paying(
        _ plan: PaykitPaymentPlan, requestHash: Data?, wallet: PaykitRequestsWallet, _ body: () async throws -> PaymentResult
    ) async throws -> PaykitPayment {
        var attemptId: String?
        let result: PaykitPayResult
        do {
            result = try await decide(wallet: wallet) {
                try await plans.during(plan) {
                    defer { attemptId = plans.attemptId }
                    return try await body()
                }
            }
        } catch where attemptId != nil {
            // The method had begun to pay, so an error that decides nothing, as when the wallet closes, may hide a payment.
            Logger.warn("A Paykit payment ended without an answer: \(PaykitWalletService.describe(error))", context: Self.context)
            result = .unknown
        }
        if result == .unknown {
            await keepUnanswered(attemptId, requestHash: requestHash)
        }
        return PaykitPayment(result: result, attempt: (attemptId ?? result.attemptId).flatMap { try? journal.attempt($0) })
    }

    /// Keeps the warning that a payment may have gone out, unless the method knows that it didn't or its outcome came
    /// meanwhile. Nothing went out when the method never began one.
    private func keepUnanswered(_ attemptId: String?, requestHash: Data?) async {
        guard let attemptId else { return }
        do {
            try await inOutcomeOrder { [journal, ledger, effects] in
                guard let attempt = try journal.attempt(attemptId), attempt.state != .failed,
                      try ledger.load()[attemptId] ?? .open < .needsCheck
                else { return }
                try await effects()?.keepUnanswered(attempt, requestHash: requestHash)
            }
        } catch {
            Logger.warn("Can't keep that a Paykit payment may have gone out: \(error)", context: Self.context)
        }
        notifyChanged()
    }

    private func decide(wallet: PaykitRequestsWallet, _ pay: () async throws -> PaymentResult) async throws -> PaykitPayResult {
        let decision: PaymentDecision
        do {
            decision = try await pay().decision
        } catch let error as WalletError where Self.leavesOutcomeOpen(error) {
            decision = .error(error: error)
        }
        notifyChanged()
        switch decision {
        case let .outcome(outcome):
            // The payment is decided; an outcome not handled now comes back from the feed and is handled there.
            do {
                try await handleOutcomes([outcome], wallet: wallet, isShown: true)
            } catch {
                Logger.warn("Paykit payment outcome not handled yet: \(PaykitWalletService.describe(error))", context: Self.context)
            }
            return .outcome(outcome)
        case let .error(error):
            if Self.leavesOutcomeOpen(error) {
                Logger.warn("Paykit can't tell whether a payment went out: \(PaykitWalletService.describe(error))", context: Self.context)
                return .unknown
            }
            guard let failure = Self.failure(of: error) else { throw error }
            Logger.warn("Paykit refused paying a request: code=\(failure.code())", context: Self.context)
            let refusal = failure.refusal()
            if case .mayBePaid = (refusal?.attemptedFailure() ?? refusal)?.kind() {
                return .mayBePaid
            }
            // Paykit's last check before handing the payment over found the payee's details replaced or withdrawn.
            if case .destination = refusal?.attemptedFailure()?.kind() {
                return .refused(code: "destination_changed")
            }
            return .refused(code: failure.code())
        }
    }

    /// Whether a payment or a request may have gone out despite `error`. Besides an unknown outcome, Paykit answers the other
    /// three also when it did and only the record of that couldn't be written.
    private static func leavesOutcomeOpen(_ error: WalletError) -> Bool {
        switch error {
        case .OutcomeUnknown, .Recovery, .Storage, .RestoreQuestionOpen: true
        default: false
        }
    }

    static func failure(of error: WalletError) -> WalletFailure? {
        switch error {
        case let .NeedsUser(failure), let .RetryLater(failure), let .NotSent(failure), let .Permanent(failure):
            failure
        default:
            nil
        }
    }

    func decline(_ id: RequestId) async throws {
        try await orderWork {
            let wallet = try await openWallet()
            // Before Paykit takes the decline, as the app or the wallet can close right after.
            keepDismissed(id, true)
            do {
                _ = try await PaykitRecordReadOwed.retrying(receive: { try await wallet.catchUp() }) {
                    try await wallet.cancelRequest(id: id, reason: nil)
                }
            } catch {
                if (error as? WalletError).map(Self.leavesOutcomeOpen) != true {
                    keepDismissed(id, false)
                }
                throw error
            }
            lock.withLock { reviewedRequests[id] }?()?.close()
        }
        notifyChanged()
    }

    /// Only how a request that was cancelled reads depends on it, so a file that can't be written fails nothing.
    private func keepDismissed(_ id: RequestId, _ isDismissed: Bool) {
        do {
            try lock.withLock {
                let known = try dismissed.load()
                try dismissed.save(isDismissed ? known.union([Self.key(id)]) : known.subtracting([Self.key(id)]))
            }
        } catch {
            Logger.warn("Can't keep that a request was dismissed: \(error)", context: Self.context)
        }
    }

    private func dismissedRequests() -> Set<String> {
        do {
            return try lock.withLock { try dismissed.load() }
        } catch {
            Logger.warn("Can't read which requests were dismissed: \(error)", context: Self.context)
            return []
        }
    }

    private static func key(_ id: RequestId) -> String {
        "\(id.payee.hex):\(id.requestHash.hex)"
    }

    /// Closes the requests that can't be paid any more, so a payment of one still being prepared stops before it goes out.
    private func closeEndedRequests(_ wallet: PaykitRequestsWallet) async throws {
        let beingPrepared = lock.withLock { reviewedRequests.compactMapValues { $0() } }
        guard !beingPrepared.isEmpty else { return }
        let blocked = try await readDenyList(wallet)
        for request in try await wallet.requests() {
            guard let reviewed = beingPrepared[request.id] else { continue }
            // A payment under way here shows as being paid until it ended, so a paid request was paid another way.
            let status = PaykitIncomingRequest.status(request.status, receipted: request.receipt != nil)
            if blocked.contains(request.id.payee) || [.cancelled, .declined, .paid].contains(status) {
                reviewed.close()
            }
        }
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

    private func send(_ order: PaykitSentRequest, amount: Amount, endpoints: [ListEndpoint]) async throws -> PaykitSentRequest {
        guard PaykitPaymentReference.fits(order.note) else { throw PaykitRequestsError.noteTooLong }
        return try await orderWork { try await sendNow(order, amount: amount, endpoints: endpoints) }
    }

    private func sendNow(_ order: PaykitSentRequest, amount: Amount, endpoints: [ListEndpoint]) async throws -> PaykitSentRequest {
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
            destination: .endpoints(endpoints: endpoints),
            paymentReference: PaykitPaymentReference.make(note: order.note, orderId: order.id),
            proposalExpiresAtMs: order.expiresAt.map { UInt64($0.timeIntervalSince1970 * 1000) },
            paymentDeadlineMs: nil,
            acceptedEndpointIdentifiers: nil,
            conversion: nil,
            recurrence: nil,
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
            switch error as? WalletError {
            case .Closed: throw error
            case let refusal? where !Self.leavesOutcomeOpen(refusal):
                try? dropOrder(order.id)
                throw Self.failure(of: refusal)?.code() == Self.notAdmittedCode ? PaykitRequestsError.contactCantReceive : error
            default: return try await lookedUp(order, after: error, wallet: wallet)
            }
        }
        // Only the hash, the message and the sending status change: the feed may have matched the order to its record
        // meanwhile. A request Paykit only queued stays sending until the payer's inbox accepts it.
        let requestHash = sent.request?.requestHash
        order.requestHash = requestHash
        order.msgId = sent.msgId
        order.status = Self.status(sending: sent.delivery)
        do {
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
        } catch {
            // The request is out, so a failure to record that never fails the send: the user would send a second one.
            // The feed matches the kept order to its record.
            Logger.warn("Failed to record a sent Paykit request: \(error)", context: Self.context)
        }
        notifyChanged()
        return order
    }

    /// What became of `order`, whose send ended in `error` without saying whether the request went out. Asking again would
    /// send the payer a second one, so this throws only once the feed shows that there is no first one. While that can't be
    /// read, the order stays sending, and the feed decides it later.
    private func lookedUp(_ order: PaykitSentRequest, after error: Error, wallet: PaykitRequestsWallet) async throws -> PaykitSentRequest {
        if error is CancellationError {
            throw error
        }
        Logger.warn("A Paykit request's send ended unclear: \(PaykitWalletService.describe(error))", context: Self.context)
        let records: [PayeeRequest]
        do {
            guard let read = try await activityOfWholeFeed(wallet) else { return order }
            records = read
        } catch {
            Logger.warn("A Paykit request's send not looked up: \(PaykitWalletService.describe(error))", context: Self.context)
            return order
        }
        guard let record = try Self.record(of: order, in: records, orders: lock.withLock { try orders.load() }) else {
            try? dropOrder(order.id)
            throw error
        }
        var order = order
        order.link(record)
        try? mutateOrders { orders in
            if let index = orders.firstIndex(where: { $0.id == order.id }) {
                orders[index].link(record)
            }
        }
        notifyChanged()
        return order
    }

    /// What this wallet sold, once its feed was read to the end; nil while something may still be missing.
    private func activityOfWholeFeed(_ wallet: PaykitRequestsWallet) async throws -> [PayeeRequest]? {
        for _ in 0 ..< Self.maxFeedReads {
            switch try await wallet.catchUp() {
            case .complete: return try await ownActivity(wallet)
            case .incomplete: return nil
            case .more: continue
            }
        }
        return nil
    }

    private func dropOrder(_ id: UUID) throws {
        try mutateOrders { orders in
            orders.removeAll { $0.id == id }
        }
    }

    func sentRequests() async throws -> [PaykitSentRequest] {
        let sent = try lock.withLock { try orders.load() }.sorted { $0.createdAt > $1.createdAt }
        guard let wallet = await wallet(), let blocked = lastReadDenyList(of: wallet), !blocked.isEmpty else { return sent }
        return sent.filter { (try? PaykitWalletContacts.peer($0.payer)).map { !blocked.contains($0) } ?? true }
    }

    func legacyPayments() async -> [LegacyPaykitPayment] {
        guard let wallet = await wallet(), let identity = openIdentity().flatMap({ try? PaykitWalletContacts.peer($0) }) else { return [] }
        do {
            let blocked = lastReadDenyList(of: wallet) ?? []
            return try walletBackup.current().legacyPayments(of: identity).filter { payment in
                (try? PaykitWalletContacts.peer(payment.contact)).map { !blocked.contains($0) } ?? false
            }
        } catch {
            Logger.warn("The payments of Bitkit 3.2 not read: \(PaykitWalletService.describe(error))", context: Self.context)
            return []
        }
    }

    /// Adds a wallet backup's requests that are missing here. The feed finds their records by request hash.
    func restore(_ backedUp: [PaykitSentRequest]) throws {
        guard !backedUp.isEmpty else { return }
        var isChanged = false
        try mutateOrders { orders in
            let here = Set(orders.map(\.id))
            let missing = backedUp.filter { !here.contains($0.id) }
            isChanged = !missing.isEmpty
            orders += missing
        }
        if isChanged {
            notifyChanged()
        }
    }

    func cancelSentRequest(_ id: UUID) async throws {
        try await orderWork { try await cancelSentRequestNow(id) }
    }

    private func cancelSentRequestNow(_ id: UUID) async throws {
        let wallet = try await openWallet()
        if try order(id)?.record == nil {
            try await decideUnclearSends(wallet)
            try await followOrders(wallet)
        }
        // A request whose record isn't known yet can't be cancelled at the payer, so it isn't shown cancelled either.
        guard let record = try order(id)?.record else { throw PaykitRequestsError.unknownRequest }
        _ = try await PaykitRecordReadOwed.retrying(receive: { try await wallet.catchUp() }) {
            try await wallet.cancelSentRequest(record: record, reason: nil)
        }
        try setCancelled(id)
        notifyChanged()
    }

    // MARK: Feed

    /// Runs after each `receive` and after payments resume: acts on and acknowledges payment outcomes, follows the
    /// orders' records and credits each proof that arrived. `end` and `returnedAt` tell how far that receive read and when
    /// it returned: only a feed read to its end is fresh, and only as of then.
    func afterReceive(_ wallet: PaykitRequestsWallet, end: PaykitFeedReadEnd, returnedAt: Date) async {
        if end == .complete {
            lock.withLock { lastRead = FeedRead(wallet: wallet as AnyObject, at: returnedAt) }
        }
        // What arrived shows even when a step below fails.
        defer { notifyChanged() }
        do {
            try await closeEndedRequests(wallet)
        } catch {
            Logger.warn("Paykit requests being paid not checked: \(PaykitWalletService.describe(error))", context: Self.context)
        }
        do {
            // A payment still open (a Lightning payment that outlasted `pay`, an outcome not yet written) progresses
            // only through a resume.
            let isOpen = try await wallet.payments().contains { ![.finished, .abandoned].contains($0.stage) }
            try await handleOutcomes(isOpen ? wallet.resumePayments() : wallet.paymentOutcomes(), wallet: wallet)
        } catch {
            Logger.warn("Paykit payment outcomes not handled: \(PaykitWalletService.describe(error))", context: Self.context)
        }
        do {
            try await decideUnclearSends(wallet)
        } catch {
            Logger.warn("Paykit requests whose send ended unclear not looked up: \(PaykitWalletService.describe(error))", context: Self.context)
        }
        do {
            try await followOrders(wallet)
        } catch {
            Logger.warn("Paykit sent requests not refreshed: \(PaykitWalletService.describe(error))", context: Self.context)
        }
        let isOwed = lock.withLock { isReceivedCheckOwed }
        if isOwed {
            await checkReceivedPayments()
        }
        await cancelPaidOutsidePaykit(wallet)
        // The request lists hide a blocked contact's requests by this list, which they never read themselves.
        if lastReadDenyList(of: wallet) == nil {
            do {
                _ = try await readDenyList(wallet)
            } catch {
                Logger.warn("Paykit deny list not read: \(PaykitWalletService.describe(error))", context: Self.context)
            }
        }
    }

    /// Marks the sent requests whose money arrived, with or without a proof. Runs when this wallet's payments change, and
    /// after a `receive` while the wallet couldn't answer yet.
    func checkReceivedPayments() async {
        let starts = lock.withLock {
            isReceivedCheckWanted = true
            defer { isCheckingReceived = true }
            return !isCheckingReceived
        }
        guard starts else { return }
        while nextReceivedCheck() {
            await orderWork { await markReceivedPayments() }
        }
    }

    private func nextReceivedCheck() -> Bool {
        lock.withLock {
            defer { isReceivedCheckWanted = false }
            isCheckingReceived = isReceivedCheckWanted
            return isReceivedCheckWanted
        }
    }

    private func markReceivedPayments() async {
        guard await wallet() != nil, let saved = try? lock.withLock({ try orders.load() }) else { return }
        // A payment can still arrive after the expiry, so an expired request is watched for another day.
        let watchedUntil = now().addingTimeInterval(-24 * 60 * 60)
        var paidAt: [UUID: UInt64] = [:]
        var isOwed = false
        for order in saved where order.paidAtMs == nil && order.status != .paid {
            let isOver = order.expiresAt.map { $0 < watchedUntil } ?? false
            guard !isOver || !lock.withLock({ receivedChecked.contains(order.id) }) else { continue }
            do {
                paidAt[order.id] = try await received.paidAt(order)
                lock.withLock { _ = receivedChecked.insert(order.id) }
            } catch {
                isOwed = true
            }
        }
        lock.withLock { isReceivedCheckOwed = isOwed }
        guard !paidAt.isEmpty else { return }
        do {
            try mutateOrders { orders in
                for index in orders.indices where paidAt[orders[index].id] != nil {
                    orders[index].paidAtMs = paidAt[orders[index].id]
                }
            }
            notifyChanged()
        } catch {
            Logger.warn("Received payments not saved on their requests: \(error)", context: Self.context)
        }
    }

    /// Takes Pay off the payer's screen for a request paid without a proof, once a proof had time to follow. One that
    /// comes later still counts, and the request keeps showing paid here.
    private func cancelPaidOutsidePaykit(_ wallet: PaykitRequestsWallet) async {
        let date = now()
        let due = ((try? lock.withLock { try orders.load() }) ?? []).filter { order in
            guard let paidAt = order.paidAtMs, date.timeIntervalSince1970 - TimeInterval(paidAt) / 1000 >= Self.proofWait else { return false }
            let isExpired = order.expiresAt.map { $0 <= date } ?? false
            return order.status == .accepted || (order.status == .requested && !isExpired)
        }
        for order in due {
            guard let record = order.record else { continue }
            do {
                try await orderWork {
                    _ = try await wallet.cancelSentRequest(record: record, reason: Self.paidOutsideReason)
                    try setCancelled(order.id)
                }
            } catch {
                Logger.warn("A request paid outside Paykit not cancelled: \(PaykitWalletService.describe(error))", context: Self.context)
            }
        }
    }

    private func setCancelled(_ id: UUID) throws {
        try mutateOrders { orders in
            if let index = orders.firstIndex(where: { $0.id == id }) {
                orders[index].status = .cancelled
            }
        }
    }

    /// `isShown` for the outcome of a payment whose own screen shows how it ended.
    func handleOutcomes(_ outcomes: [PaymentOutcome], wallet: PaykitRequestsWallet, isShown: Bool = false) async throws {
        guard !outcomes.isEmpty else { return }
        try await inOutcomeOrder { try await self.handleOutcomesInOrder(outcomes, wallet: wallet, isShown: isShown) }
    }

    /// One batch at a time, so the outcome ledger never loses a rank to a batch running alongside.
    private func inOutcomeOrder(_ body: @escaping @Sendable () async throws -> Void) async throws {
        let task = lock.withLock {
            let previous = outcomesTail
            let next = Task {
                _ = await previous?.result
                try await body()
            }
            outcomesTail = next
            return next
        }
        try await task.value
    }

    /// The Paykit store was deleted: the payments that went out were that store's, and the next one may list their
    /// requests as open again and hold none of the receipts asked for.
    func storeRemoved() {
        lock.withLock {
            paidRequests = []
            failedAttempts = []
            receiptsAskedAt = [:]
        }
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

    private func orderWork<T>(_ body: () async throws -> T) async rethrows -> T {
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

    private func handleOutcomesInOrder(_ outcomes: [PaymentOutcome], wallet: PaykitRequestsWallet, isShown: Bool) async throws {
        let payments = try await wallet.payments()
        let handler = PaykitPaymentOutcomes(
            ledger: ledger,
            apply: { [journal, effects] outcome in
                let attemptId = PaykitOutcomeRank.attemptId(outcome)
                let payment = payments.first { $0.attemptId == attemptId }
                if PaykitOutcomeRank(outcome) == .failed, let payment, let requestHash = payment.requestHash {
                    self.lock.withLock {
                        self.failedAttempts.insert(attemptId)
                        self.paidRequests.remove(RequestId(payee: payment.payee, requestHash: requestHash))
                    }
                }
                try await effects()?.apply(outcome, payment: payment, attempt: try? journal.attempt(attemptId), isShown: isShown)
            },
            acknowledge: { try await wallet.acknowledgePaymentOutcome(outcome: $0) }
        )
        try await handler.handle(outcomes)
        notifyChanged()
    }

    /// What this wallet sold. The identity's other apps, such as a shop, sell under a label and credit their own payments.
    private func ownActivity(_ wallet: PaykitRequestsWallet) async throws -> [PayeeRequest] {
        try await wallet.payeeActivity().filter { $0.label == nil }
    }

    /// Decides the requests whose send ended without an answer, also when the app was closed during it: one with a record
    /// was sent, and one without never was. The feed is read after those sends ended, so none is judged by an older read.
    private func decideUnclearSends(_ wallet: PaykitRequestsWallet) async throws {
        let unclear = try lock.withLock {
            try orders.load().filter { $0.isSendUnclear && !sendsInFlight.contains($0.id) }.map(\.id)
        }
        guard !unclear.isEmpty, let records = try await activityOfWholeFeed(wallet) else { return }
        try mutateOrders { orders in
            for index in orders.indices where unclear.contains(orders[index].id) && orders[index].isSendUnclear {
                // The record found could be the one of a send still under way, so that one takes it first.
                let isTwinInFlight = orders.contains { sendsInFlight.contains($0.id) && Self.isSameRequest($0, orders[index]) }
                guard !isTwinInFlight else { continue }
                if let record = Self.record(of: orders[index], in: records, orders: orders) {
                    orders[index].link(record)
                } else {
                    orders[index].status = .failed
                }
            }
        }
    }

    /// Keeps what the payment Paykit is about to credit for `attemptId` is known by, for the receipt it sends.
    func paymentVerified(attemptId: String, payments: [String]) {
        lock.withLock { verifiedPayments[attemptId] = payments }
    }

    /// For the receipt of that payment alone: another one to the same address was not credited.
    private func takeVerifiedPayments(of record: PayeeRequest) -> [String]? {
        guard let attemptId = record.attemptId else { return nil }
        return lock.withLock { verifiedPayments.removeValue(forKey: attemptId) }
    }

    func followOrders(_ wallet: PaykitRequestsWallet) async throws {
        let records = try await ownActivity(wallet)
        var changed = false
        for record in records where record.status == .proofReceived && !record.recurring && record.requestHash != nil {
            do {
                let msgId = try await wallet.confirmPayment(record: record.record, details: nil)
                changed = true
                if let msgId {
                    keepReceipt(PaykitSentReceipt(msgId: msgId, payments: takeVerifiedPayments(of: record)), of: record)
                }
            } catch {
                Logger.warn("Paykit payment not credited: \(PaykitWalletService.describe(error))", context: Self.context)
            }
        }
        let current = changed ? try await ownActivity(wallet) : records
        var deliveries: [String: MessageDelivery] = [:]
        for msgId in try lock.withLock({ try orders.load() }).filter({ $0.status == .sending }).compactMap(\.msgId) {
            deliveries[msgId] = try? await wallet.messageDelivery(msgId: msgId)
        }
        try mutateOrders { orders in
            for index in orders.indices where !sendsInFlight.contains(orders[index].id) {
                let wasSending = orders[index].status == .sending
                if let hash = orders[index].requestHash, let record = current.first(where: { $0.requestHash == hash }) {
                    orders[index].record = record.record
                    orders[index].status = Self.status(record.status, current: orders[index].status)
                    orders[index].stopReason = PaykitPaymentReference.stopReason(record.stopReason)
                }
                // The payee's own record reads requested before the payer's inbox has the request: only its delivery says.
                if wasSending, [.sending, .requested].contains(orders[index].status), let msgId = orders[index].msgId {
                    orders[index].status = deliveries[msgId].map(Self.status(sending:)) ?? .sending
                }
            }
        }
        try await keepMissedReceipts(of: records, wallet)
        try await followReceipts(wallet)
    }

    /// Saved as soon as Paykit credited the payment, as the activity may not be readable after it.
    private func keepReceipt(_ receipt: PaykitSentReceipt, of record: PayeeRequest) {
        do {
            try mutateOrders { orders in
                if let index = orders.firstIndex(where: { $0.requestHash == record.requestHash }) {
                    orders[index].receipt = receipt
                } else if let index = orders.firstIndex(where: {
                    // The end of its send is still unclear, but what was paid was requested.
                    $0.requestHash == nil && !sendsInFlight.contains($0.id) && Self.record(of: $0, in: [record], orders: orders) != nil
                }) {
                    orders[index].link(record)
                    orders[index].receipt = receipt
                }
            }
        } catch {
            Logger.warn("A Paykit receipt not kept: \(error)", context: Self.context)
        }
    }

    /// A receipt is sent before it is kept, so one its order couldn't take then is asked for again: Paykit checks the
    /// payment once more and names the receipt it sent.
    private func keepMissedReceipts(of records: [PayeeRequest], _ wallet: PaykitRequestsWallet) async throws {
        let missing = try Set(lock.withLock { try orders.load() }.filter { $0.receipt == nil }.compactMap(\.requestHash))
        let missed = records.filter { record in
            record.status == .receipted && !record.recurring && record.requestHash.map(missing.contains) == true
        }
        let date = now()
        let asked = lock.withLock {
            missed.filter {
                let askedAt = receiptsAskedAt[$0.record] ?? date
                receiptsAskedAt[$0.record] = askedAt
                return date.timeIntervalSince(askedAt) < Self.receiptWait
            }
        }
        guard !asked.isEmpty else { return }
        // That a request is paid shows without waiting for the answers.
        notifyChanged()
        for record in asked {
            do {
                if let msgId = try await wallet.confirmPayment(record: record.record, details: nil) {
                    keepReceipt(PaykitSentReceipt(msgId: msgId, payments: takeVerifiedPayments(of: record)), of: record)
                }
            } catch {
                Logger.warn("A Paykit receipt not read again: \(PaykitWalletService.describe(error))", context: Self.context)
            }
        }
    }

    private func followReceipts(_ wallet: PaykitRequestsWallet) async throws {
        var states: [String: PaykitSentReceipt.State] = [:]
        for receipt in try lock.withLock({ try orders.load() }).compactMap(\.receipt) where receipt.state != .sent {
            do {
                switch try await wallet.messageDelivery(msgId: receipt.msgId) {
                case .accepted: states[receipt.msgId] = .sent
                case .failed: states[receipt.msgId] = .failed
                // Paykit forgets a delivery long after it was accepted, and at a restore.
                case nil: states[receipt.msgId] = receipt.state == .failed ? .failed : .sent
                default: states[receipt.msgId] = .sending
                }
            } catch {
                Logger.warn("A receipt's delivery not read: \(PaykitWalletService.describe(error))", context: Self.context)
            }
        }
        guard !states.isEmpty else { return }
        try mutateOrders { orders in
            for index in orders.indices {
                if let receipt = orders[index].receipt, let state = states[receipt.msgId] {
                    orders[index].receipt?.state = state
                }
            }
        }
    }

    /// The record of an order's request, by the payment reference it was sent with. A note is the reference of every request
    /// that carries it, so the payer, the amount and the order's own invoice or address must be the record's too, and one
    /// that another order holds is not this one's.
    static func record(of order: PaykitSentRequest, in records: [PayeeRequest], orders: [PaykitSentRequest]) -> PayeeRequest? {
        guard let peer = try? PaykitWalletContacts.peer(order.payer) else { return nil }
        let reference = PaykitPaymentReference.make(note: order.note, orderId: order.id)
        let amount = Self.amount(of: order)
        let linked = Set(orders.compactMap(\.requestHash))
        return records.first { record in
            guard let hash = record.requestHash, !linked.contains(hash), !record.recurring, record.paymentReference == reference,
                  record.payer == peer, record.amount == amount, case let .endpoints(endpoints) = record.destination else { return false }
            return Set([order.invoice, order.address].compactMap { $0 }).isSubset(of: endpoints.map(\.payload))
        }
    }

    /// Whether nothing in their records would tell the two orders apart.
    private static func isSameRequest(_ one: PaykitSentRequest, _ other: PaykitSentRequest) -> Bool {
        PubkyPublicKeyFormat.matches(one.payer, other.payer) && amount(of: one) == amount(of: other) && one.note == other.note &&
            one.invoice == other.invoice && one.address == other.address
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
        // Paykit doesn't say who cancelled: the payer dismisses with a cancel, and this wallet marks its own as it makes one.
        case .cancelled: current == .cancelled ? .cancelled : .declined
        case .proofReceived: .proofReceived
        case .receipted: .paid
        case .other: current
        }
    }

    // MARK: Helpers

    private func order(_ id: UUID) throws -> PaykitSentRequest? {
        try lock.withLock { try orders.load() }.first { $0.id == id }
    }

    private func openContactPay() async throws -> PaykitDestinationWallet {
        guard canPayWithoutRequest() else { throw PaykitRequestsError.walletUnavailable }
        return try await openDestinations()
    }

    private func openDestinations() async throws -> PaykitDestinationWallet {
        guard let payer = await destinationWallet() else { throw PaykitRequestsError.walletUnavailable }
        return payer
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

    private func mutateOrders(_ change: (inout [PaykitSentRequest]) -> Void) throws {
        let isBackupChanged = try lock.withLock {
            let saved = try orders.load()
            var current = saved
            change(&current)
            try orders.save(current)
            return PaykitBackedUpRecords.isChanged(from: saved, to: current)
        }
        if isBackupChanged {
            PaykitWalletBackupStore.recordsChanged()
        }
    }

    private func notifyChanged() {
        NotificationCenter.default.post(name: Self.changedNotification, object: nil)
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
