import BitkitCore
import Combine
import Foundation
import LDKNode
import Paykit

/// What paying a request came to.
enum PaykitPayResult: Equatable {
    /// Paykit decided the payment: show the outcome and keep its attempt.
    case outcome(PaymentOutcome)
    /// An earlier payment may already have gone out, so Paykit refused this one.
    case mayBePaid
    /// Paykit refused: nothing was paid.
    case refused(code: String)
    /// Paykit can't tell whether the payment went out: it may have, so it is shown as on its way, never as unsent.
    case unknown

    /// Whether money left or may have, so the request is not offered for payment again.
    var mayHaveGoneOut: Bool {
        switch self {
        case let .outcome(outcome): PaykitOutcomeRank(outcome) != .failed
        case .unknown: true
        case .mayBePaid, .refused: false
        }
    }

    var attemptId: String? {
        guard case let .outcome(outcome) = self else { return nil }
        return PaykitOutcomeRank.attemptId(outcome)
    }

    /// For the log.
    var kind: String {
        switch self {
        case let .outcome(outcome): "\(PaykitOutcomeRank(outcome))"
        case .mayBePaid: "may be paid"
        case let .refused(code): "refused: \(code)"
        case .unknown: "unknown"
        }
    }

    /// Whether Paykit wrote how the payment ended, or made none. Otherwise it still has to ask the payment method, also about an
    /// earlier payment of the same request.
    var isDecided: Bool {
        switch self {
        case .outcome(.paid), .outcome(.failed), .mayBePaid: true
        case .outcome, .unknown: false
        case let .refused(code): code != "payment_in_progress"
        }
    }
}

/// What paying came to, with the attempt that paid. Paykit's own answer doesn't always name the attempt.
struct PaykitPayment: Equatable {
    let result: PaykitPayResult
    let attempt: PaykitMethodAttempt?
    /// The attempt that began, when its journal entry couldn't be read.
    var unreadAttemptId: String?
}

/// The payment hashes of invoices already parsed, as every look-up of a received payment compares them.
enum PaykitInvoiceHashes {
    /// An empty one stands for a text that is no invoice.
    private nonisolated(unsafe) static let parsed: NSCache<NSString, NSString> = {
        let cache = NSCache<NSString, NSString>()
        cache.countLimit = 10000
        return cache
    }()

    private static let lock = NSLock()
    /// A parse that began before a removal keeps nothing.
    private nonisolated(unsafe) static var removals = 0

    /// How often the hashes were removed so far.
    static var removalCount: Int {
        lock.withLock { removals }
    }

    /// Replaced by a test.
    nonisolated(unsafe) static var parse: (String) -> String? = { invoice in
        (try? Bolt11Invoice.fromStr(invoiceStr: invoice)).map { String($0.paymentHash()) }
    }

    static func removeAll() {
        lock.withLock {
            removals += 1
            parsed.removeAllObjects()
        }
    }

    /// `count` is `removalCount` from before the requests that have the invoice were loaded, nil for one at hand.
    static func hash(of invoice: String, since count: Int? = nil) -> String? {
        let before = count ?? removalCount
        if let hash = parsed.object(forKey: invoice as NSString) {
            return hash.length == 0 ? nil : hash as String
        }
        let hash = parse(invoice)
        lock.withLock {
            guard removals == before else { return }
            parsed.setObject((hash ?? "") as NSString, forKey: invoice as NSString)
        }
        return hash
    }
}

/// A request this identity sent: the host's own order, kept before Paykit sends it.
struct PaykitSentRequest: Codable, Identifiable, Hashable {
    enum Status: String, Codable {
        /// `expired` is only shown, never stored: see `shownStatus(at:)`.
        case sending, requested, accepted, declined, cancelled, proofReceived, paid, failed, expired
    }

    /// How a USDT transfer fits the request it was made for.
    enum UsdtPaymentFit {
        case beforeRequest, underpaid, afterExpiry, verified
    }

    let id: UUID
    let payer: String
    let sats: UInt64
    let note: String
    let createdAt: Date
    let expiresAt: Date?
    let invoice: String?
    let address: String?
    var requestHash: Data?
    var record: Data?
    var status: Status = .sending
    /// What it takes in USDT, in atomic units; nil when it can't be paid in it.
    var usdtUnits: UInt64?
    /// A price in US dollars, in cents. `sats` is then what its invoice and address expect at the rate its terms fix, 0 when
    /// it takes no bitcoin.
    var usdCents: UInt64?
    /// The USDT transfer its payer's proof names, also one that doesn't pay it.
    var usdtReceived: PaykitUsdtReceived?
    /// The sent request's message ID, whose delivery moves the order on from `sending`.
    var msgId: String?
    /// The App ID that sent a one-time request, whose payer's wallet pays only while the identity still lists that app. Nil when
    /// not known here, as after a restore, once another app came in its place while the identity still lists it, and for a
    /// subscription, which is paid to what any app of the identity shares.
    var appId: Data?
    /// A subscription's frequency; nil for a one-time request.
    var frequency: SubscriptionFrequency?
    /// A subscription's description and icon as its terms carry them.
    var metadataJson: Data?
    /// The Billing Periods of a subscription whose payment this wallet confirmed.
    var paidPeriods: [PaidPeriod]?
    /// Those the payer sent a proof for that this wallet hasn't confirmed.
    var submittedPeriods: [PaidPeriod]?

    /// What it asks for, in the smallest unit of its asset.
    var price: PaykitAmount {
        if let usdCents {
            return PaykitAmount(asset: .usd, atomic: usdCents)
        }
        if sats == 0, let usdtUnits {
            return PaykitAmount(asset: .usdt, atomic: usdtUnits)
        }
        return PaykitAmount(asset: .btc, atomic: sats)
    }

    struct PaidPeriod: Codable, Hashable {
        let startsAt: UInt64
        let endsAt: UInt64

        init(startsAt: UInt64, endsAt: UInt64) {
            self.startsAt = startsAt
            self.endsAt = endsAt
        }

        init(_ period: BillingPeriod) {
            self.init(startsAt: period.startsAt, endsAt: period.endsAt)
        }

        var billingPeriod: BillingPeriod {
            BillingPeriod(startsAt: startsAt, endsAt: endsAt)
        }
    }

    /// When this wallet had the full amount, confirmed or settled, in Unix milliseconds, whether or not a proof came.
    var paidAtMs: UInt64?
    /// How that amount arrived, nil while it hasn't.
    var paidWith: PaykitMethodAttempt.Rail?
    /// The receipt sent for its payment.
    var receipt: PaykitSentReceipt?
    /// Those sent for the payments of a subscription's Billing Periods.
    var periodReceipts: [PaykitSentReceipt]?

    /// Why the payer rejected or stopped the request, in the payer's own words, so it is shown as such and says nothing about
    /// whether the request was paid.
    var stopReason: String?

    /// Whether Paykit kept the cancel that ended it, to send it later. The server can still refuse that for good, so its record
    /// decides once nothing waits any more.
    var isCancelKept: Bool?

    /// The message that tells the payer of this wallet's cancel; nil for one that Paykit kept or that never was.
    var cancelMsgId: String?

    /// When that message was sent, in Unix milliseconds; nil for one from before this was saved.
    var cancelSentAtMs: UInt64?

    /// Whether its record may still have to be loaded from the homeserver, or can't be read now, so `status` may be out of date. Only
    /// shown, never stored.
    var isRecordUnloaded: Bool?

    /// When it expires as its terms say it, in Unix milliseconds. A damaged time counts as none.
    var proposalExpiresAtMs: UInt64? {
        expiresAt.flatMap { UInt64(exactly: ($0.timeIntervalSince1970 * 1000).rounded(.towardZero)) }
    }

    /// Whether Paykit answered that it has the request, which then goes out by itself, also after a restart.
    var isWithPaykit: Bool {
        msgId != nil || requestHash != nil
    }

    /// Whether the send ended, or the app was closed, before anything said that the request went out.
    var isSendUnclear: Bool {
        status == .sending && requestHash == nil
    }

    /// Whether it never went out. One Paykit has a record of may have reached the payer though its delivery failed.
    var wasNeverSent: Bool {
        shownStatus() == .failed && requestHash == nil
    }

    /// The request went out, as `record` of it shows.
    mutating func link(_ record: PayeeRequest) {
        requestHash = record.requestHash
        self.record = record.record
        status = .requested
    }

    /// Takes on what `copy`, the same request from a wallet backup, knows and this one lacks.
    mutating func fill(from copy: PaykitSentRequest) {
        let isPaidUnknown = paidAtMs == nil && status != .paid && (copy.paidAtMs != nil || copy.status == .paid)
        if isSendUnclear, copy.requestHash != nil {
            requestHash = copy.requestHash
            status = copy.status
        }
        // Paykit's record doesn't tell that the payer never got it, or can't pay it since its app was removed. Nor has a restored
        // one a message on this phone that says how its send ended.
        if status == .requested || status == .sending && msgId == nil, [.failed, .cancelled].contains(copy.status) {
            status = copy.status
        }
        if isPaidUnknown {
            paidAtMs = copy.paidAtMs
            paidWith = copy.paidWith
        }
        let hasSameReceipt = receipt?.msgId == copy.receipt?.msgId
        if receipt == nil || hasSameReceipt {
            var taken = copy.receipt
            // A backup that can't tell how it was delivered takes away nothing this phone knows of that.
            if hasSameReceipt, let state = receipt?.state, taken?.state == .unknown {
                taken?.state = state
            }
            receipt = taken
        }
        // Paykit's record may not be on this phone to say that the request is paid.
        if copy.status == .paid || receipt != nil {
            status = .paid
        }
    }

    /// The app that sent it was removed from the identity, so nobody can pay it any more. Only one still open ends with that.
    mutating func endWithItsApp(at now: Date) {
        guard [.sending, .requested].contains(shownStatus(at: now)) else { return }
        status = .cancelled
    }

    /// How long after its expiry a dollar request still takes a payment at its fixed rate, so one made in time can confirm.
    private static let confirmationMs: UInt64 = 24 * 60 * 60 * 1000

    /// The latest time a payment of a dollar request counts at, in Unix milliseconds. A bitcoin request has none, nor has a
    /// subscription.
    var paymentDeadlineMs: UInt64? {
        guard usdCents != nil, frequency == nil else { return nil }
        return proposalExpiresAtMs.map(Self.paymentDeadlineMs)
    }

    private static func paymentDeadlineMs(expiresAtMs: UInt64) -> UInt64 {
        expiresAtMs + min(confirmationMs, .max - expiresAtMs)
    }

    func isPastDeadline(_ arrivedAtMs: UInt64) -> Bool {
        paymentDeadlineMs.map { arrivedAtMs > $0 } ?? false
    }

    /// How the USDT transfer fits it. That it paid the request only Paykit's receipt says: the same transfer may have paid
    /// something else. Until then the rules Paykit credits a payment by can say why it doesn't. Nil when neither says
    /// anything, and once bitcoin paid it without such a receipt.
    var usdtPaymentFit: UsdtPaymentFit? {
        guard let usdtReceived else { return nil }
        guard status != .paid else {
            return receipt?.payments?.contains(usdtReceived.transfer) == true ? .verified : nil
        }
        guard paidAtMs == nil else { return nil }
        let createdAtMs = UInt64(exactly: (createdAt.timeIntervalSince1970 * 1000).rounded(.towardZero)) ?? 0
        if createdAtMs > usdtReceived.receivedAtMs,
           createdAtMs - usdtReceived.receivedAtMs > PaykitWalletPaymentMethod.declaration.paymentTimeToleranceMs
        {
            return .beforeRequest
        }
        if let usdtUnits, usdtReceived.units < usdtUnits {
            return .underpaid
        }
        return isPastDeadline(usdtReceived.receivedAtMs) ? .afterExpiry : nil
    }

    /// Whether its receipt says that `payment` paid it.
    func receiptNames(_ payment: String) -> Bool {
        receipt?.payments?.contains(payment) == true
    }

    /// The payment hash of its invoice.
    var paymentHash: String? {
        invoice.flatMap { PaykitInvoiceHashes.hash(of: $0) }
    }

    /// nil until Paykit credited its payment: one without a proof gets no receipt.
    var receiptState: PaykitSentReceipt.State? {
        status == .paid ? receipt?.state : nil
    }

    /// Whether Paykit credited its payment. A record that doesn't say so is then older, as after a restore. One paid without a
    /// proof has only the time of its payment and still follows its record, which says whether the payer can pay it again.
    var isCredited: Bool {
        status == .paid && frequency == nil && (receipt != nil || paidAtMs == nil)
    }

    /// Keeps the receipts of the credited `periods`, each with what its payment is known by, once that is known.
    mutating func keepReceipts(of periods: [PeriodView], payments: [String: [String]]) {
        for receipt in periods.compactMap(\.receipt) {
            guard let payments = payments[receipt.attemptId], periodReceipts?.contains(where: { $0.msgId == receipt.messageId }) != true
            else { continue }
            periodReceipts = (periodReceipts ?? []) + [PaykitSentReceipt(msgId: receipt.messageId, payments: payments)]
        }
    }

    /// The note of the sent request whose invoice has `paymentHash`, nil when none has or its note is empty.
    static func note(forPaymentHash paymentHash: String, in orders: @autoclosure () -> [PaykitSentRequest]) -> String? {
        let removals = PaykitInvoiceHashes.removalCount
        return orders().first { !$0.note.isEmpty && $0.hasInvoice(paymentHash: paymentHash, since: removals) }?.note
    }

    /// The payer of the sent request whose invoice has `paymentHash`, which a received payment of it shows as its contact.
    static func payer(forPaymentHash paymentHash: String, in orders: @autoclosure () -> [PaykitSentRequest]) -> String? {
        let removals = PaykitInvoiceHashes.removalCount
        return orders().first { $0.hasInvoice(paymentHash: paymentHash, since: removals) }?.payer
    }

    /// The payer of the sent requests with these on-chain `addresses`, all paid by one transaction, which shows them as
    /// its contact. nil when it pays requests of more than one payer.
    static func payer(forAddresses addresses: [String], in orders: [PaykitSentRequest]) -> String? {
        let paid = Set(addresses.map(OnchainAddress.comparable))
        let payers = Set(orders.filter { $0.address.map { paid.contains(OnchainAddress.comparable($0)) } == true }.map(\.payer))
        return payers.count == 1 ? payers.first : nil
    }

    private func hasInvoice(paymentHash: String, since removals: Int) -> Bool {
        invoice.flatMap { PaykitInvoiceHashes.hash(of: $0, since: removals) }?.caseInsensitiveCompare(paymentHash) == .orderedSame
    }

    /// The status the user sees: a request the payer hasn't accepted reads expired once its expiry passed. One already
    /// accepted, paid or ended keeps its own status, and so does one that a record still to load may show as paid. One whose money
    /// arrived reads paid whatever became of the request.
    func shownStatus(at now: Date = Date()) -> Status {
        if paidAtMs != nil {
            return .paid
        }
        guard [.sending, .requested].contains(status), isRecordUnloaded != true, let expiresAt, expiresAt <= now else { return status }
        return .expired
    }

    /// The request as read at `now`, which shows as expired only by a read since its deadline: a record still to come may say that it
    /// was paid.
    func notExpiring(from now: Date) -> PaykitSentRequest {
        guard shownStatus(at: now) != .expired else { return self }
        var request = self
        request.isRecordUnloaded = true
        return request
    }
}

extension PaykitSentRequest {
    /// What a request that a connected service sent for this identity, such as a shop's, asks for and where, as this wallet
    /// keeps its own. `sats` is 0 when it takes no bitcoin.
    init?(service record: PayeeRequest) {
        guard let requestHash = record.requestHash, let payer = try? PaykitWalletContacts.publicKey(record.payer),
              case let .endpoints(endpoints) = record.destination
        else { return nil }
        self.init(
            id: UUID(), payer: payer, sats: Self.sats(of: record) ?? 0, note: "",
            createdAt: Date(timeIntervalSince1970: TimeInterval(record.createdAtMs ?? 0) / 1000), expiresAt: nil,
            invoice: endpoints.first { $0.identifier == PaykitBitcoin.lightningBolt11 }?.payload,
            address: endpoints.first { PaykitBitcoin.isOnchain($0.identifier) }?.payload, requestHash: requestHash
        )
    }

    /// The one-time request this wallet sent as Paykit's `record` has it, for a wallet that has no order of it, as after a
    /// restore. Nil for one Bitkit doesn't make: without its own endpoints, for a price it can't show, or with a payment deadline
    /// that Bitkit wouldn't give it, by which Paykit then judges its payments.
    init?(oneTime record: PayeeRequest) {
        guard !record.recurring, record.label == nil, let requestHash = record.requestHash, case let .endpoints(endpoints) = record.destination,
              let price = record.amount.flatMap(PaykitAmount.init), price.asset != .usdt,
              let payer = try? PaykitWalletContacts.publicKey(record.payer)
        else { return nil }
        var rates: [ConversionRate] = []
        if case let .fixed(fixed) = record.conversion {
            rates = fixed
        }
        let offer = PaykitRequestOffer(price: price, sats: Self.sats(of: record) ?? 0, endpoints: endpoints, rates: rates)
        let deadline = price.asset == .usd ? record.proposalExpiresAtMs.map(Self.paymentDeadlineMs) : nil
        let takesBitcoin = endpoints.contains { PaykitRequestPricing.asset(ofEndpoint: $0.identifier) == .btc }
        guard !endpoints.isEmpty, offer.hasEveryRate, offer.sats > 0 || !takesBitcoin, record.paymentDeadlineMs == deadline else { return nil }
        self.init(
            id: UUID(), payer: payer, sats: offer.sats,
            note: PaykitPaymentReference.note(
                metadataJson: record.metadataJson, label: record.label, reference: record.paymentReference ?? ""
            ),
            createdAt: Date(paykitMs: record.createdAtMs ?? 0), expiresAt: record.proposalExpiresAtMs.map(Date.init(paykitMs:)),
            invoice: endpoints.first { $0.identifier == PaykitBitcoin.lightningBolt11 }?.payload,
            address: endpoints.first { PaykitBitcoin.isOnchain($0.identifier) }?.payload,
            requestHash: requestHash, status: .requested, usdtUnits: offer.usdtUnits, usdCents: price.asset == .usd ? price.atomic : nil
        )
    }

    /// Its bitcoin price, or its price at its own fixed rate, rounded up as the payer's wallet does.
    private static func sats(of record: PayeeRequest) -> UInt64? {
        guard let amount = record.amount, amount.asset != PaykitBitcoin.asset else { return record.amount.flatMap(PaykitBitcoin.satsRoundedUp) }
        guard case let .fixed(rates) = record.conversion, let rate = rates.first(where: { $0.asset == PaykitBitcoin.asset }),
              let asset = PaykitAsset(rawValue: amount.asset)
        else { return nil }
        return try? PaykitAmount(asset: asset, value: amount.value).quoted(to: .btc, multiplier: rate.value).atomic
    }

    /// The subscription Paykit's `record` is of, for a wallet that has no order of it, as after a restore. Nil for one Bitkit
    /// can't show.
    init?(subscription record: PayeeRequest) {
        guard record.recurring, let requestHash = record.requestHash, let recurrence = record.recurrence,
              let frequency = SubscriptionFrequency.allCases.first(where: { $0.recurrence(startingAt: recurrence.startDate) == recurrence }),
              let price = record.amount.flatMap(PaykitAmount.init), let payer = try? PaykitWalletContacts.publicKey(record.payer)
        else { return nil }
        self.init(
            id: UUID(), payer: payer, sats: price.asset == .btc ? price.atomic : 0,
            note: PaykitPaymentReference.note(
                metadataJson: record.metadataJson, label: record.label, reference: record.paymentReference ?? ""
            ),
            createdAt: recurrence.startDate, expiresAt: record.proposalExpiresAtMs.map(Date.init(paykitMs:)), invoice: nil, address: nil,
            requestHash: requestHash, status: .requested, usdtUnits: price.asset == .usdt ? price.atomic : nil,
            usdCents: price.asset == .usd ? price.atomic : nil, frequency: frequency, metadataJson: record.metadataJson
        )
    }
}

/// The wallet calls that show where a payment would go before the user approves it, and that pay a contact without a
/// request.
protocol PaykitDestinationWallet: Sendable {
    /// Where paying the request could go now, in the payment method's order. Refuses what paying it would, and pays nothing.
    func requestDestinationPreview(id: RequestId, options: PaymentOptions) async throws -> [ShownDestination]
    /// Where paying the Billing Period `period` of the subscription could go now, as of the wallet's last `receive`.
    func periodDestinationPreview(id: RequestId, period: BillingPeriod, options: PaymentOptions) async throws -> [ShownDestination]
    /// Where paying the contact `amount` could go now: to its private list, or to its public endpoints once `options`
    /// confirms them.
    func contactDestinationPreview(payee: Data, amount: Amount, options: PaymentOptions) async throws -> [ShownDestination]
    func payWithoutRequest(payee: Data, amount: Amount, options: PaymentOptions) async throws -> PaymentResult
}

extension NativeWallet: PaykitDestinationWallet {}

/// What the payment method answers while Paykit only shows where a payment would go.
struct PaykitPreview: Equatable {
    /// False while the user hasn't entered the amount: then no endpoint is left out for the amounts it takes.
    var judgesAmount = true
    /// Whether the payment is of a request that agreed rates, by which Paykit works out what another asset's endpoint gets.
    var hasRates = false
    /// The request, or the Billing Period of one, the payment is for, as in `PaykitPaymentPlan`; nil when paying a contact
    /// without one.
    var paysFor: String?
}

/// The Billing Period due at once, and the ways it could be paid when the user accepted its subscription.
struct PaykitApprovedPeriod {
    let period: BillingPeriod
    let destinations: [PaykitDestination]
}

/// How accepting a subscription went, with what it makes due at once.
enum PaykitSubscriptionAcceptance<Due> {
    case sent(Due?)
    /// Paykit sends it once its server answers. Until then the wallet lists the proposal as before, and nothing is due.
    case kept
}

/// The first payment of a subscription the user just accepted.
struct PaykitFirstPayment {
    let subscription: PaykitSubscription
    let request: PaykitIncomingRequest
    /// The ways to pay it that the acceptance approved; nil when the payment needs a review of its own.
    let destinations: [PaykitDestination]?
}

/// The two parts of the received requests, which the wallet reads one by one: a subscription asks for its payments by Billing Period.
enum PaykitReceivedPart {
    case oneTime
    case periods
}

/// What the last load of a list told a screen of the Paykit wallet.
enum PaykitListRead {
    /// Nothing yet: no load ended, or the wallet itself hasn't read what it holds, as after a restore. The first feed read ends
    /// that and has the screens load again.
    case unread
    case read
    /// Read without what `hidesWhatWasDone` hides.
    case readInPart
    /// There was no wallet, which says nothing about one that opened since.
    case noWallet

    init(failure: Error) {
        self = if case PaykitRequestsError.recordsNotListed = failure {
            .unread
        } else {
            .read
        }
    }

    /// What is known once a load failed with `failure`: what an earlier one told, as this one says nothing about the list.
    func after(_ failure: Error) -> PaykitListRead {
        switch failure {
        case PaykitRequestsError.recordsNotListed: .unread
        case PaykitRequestsError.walletPaused, is Swift.DecodingError: .read
        default: self
        }
    }

    /// Whether a load that failed with `failure` is to be repeated after a while, as nothing tells when it would work. The lists are
    /// told once one that isn't complete is, and once a wallet opens. A saved file that is damaged stays so.
    static func isRepeated(after failure: Error) -> Bool {
        switch failure {
        case PaykitRequestsError.recordsNotListed, PaykitRequestsError.walletPaused, PaykitRequestsError.walletUnavailable,
             WalletError.Closed, is CancellationError, is Swift.DecodingError: false
        default: true
        }
    }

    mutating func loadStarts() {
        if self == .noWallet {
            self = .unread
        }
    }
}

/// The payer and payee calls the request flows make on the open Paykit wallet.
protocol PaykitRequestsHost: Sendable {
    /// Whether the wallet is closed only while the app is in the background, so the lists stay as last read.
    var isWalletAway: Bool { get }
    /// Whose wallet is open, nil without one.
    var identity: Data? { get }
    /// Whether what was done before this app was set up stays hidden, as its wallet doesn't know yet whom the user blocked.
    func hidesWhatWasDone() async -> Bool
    /// The requests received, without those of a blocked payee.
    func incomingRequests() async throws -> [PaykitIncomingRequest]
    /// The same for the screens, also while the wallet hasn't listed all. Hands over the one-time ones as soon as they are read, which
    /// the rest can keep waiting for a while, and when they can't be read the Billing Periods.
    func shownRequests(
        partRead: (@MainActor (PaykitReceivedPart, PaykitShownList<PaykitIncomingRequest>) async -> Void)?
    ) async throws -> PaykitShownList<PaykitIncomingRequest>
    /// The requests received as the wallet has them now, never an answer kept for the screens. What a payment goes by asks this.
    func incomingRequestsNow() async throws -> [PaykitIncomingRequest]
    /// The same for the last look before money goes out: the lists are read one after the other, and what comes in between isn't in
    /// those read before it, so they are read again until nothing did. Only the caller limits that.
    func settledRequests() async throws -> [PaykitIncomingRequest]
    /// The next lists are the wallet's own then, not answers kept for the screens.
    func forgetLists()
    /// Every request the wallet has, subscriptions and those of a blocked payee included; nil while it can't read some.
    func listedRequests() async throws -> Set<RequestId>?
    /// The recurring requests both ways, those the user pays and those the user created.
    func subscriptions() async throws -> [PaykitSubscription]
    /// The same for the screens, also while the wallet hasn't listed all.
    func shownSubscriptions() async throws -> PaykitShownList<PaykitSubscription>
    /// Those the user pays alone, which don't need the saved requests the user sent.
    func incomingSubscriptions() async throws -> [PaykitSubscription]
    /// Those the user pays alone, also while the wallet hasn't listed all.
    func shownIncomingSubscriptions() async throws -> PaykitShownList<PaykitSubscription>
    /// The requests and Billing Periods a payment is under way for, from the user's tap until Paykit's own record shows how
    /// it ended.
    var requestsBeingPaid: Set<PaykitIncomingRequest.ID> { get }
    /// Those whose last payment ended before Paykit was told to make it, so it changed nothing.
    var paymentsNeverMade: Set<PaykitIncomingRequest.ID> { get }
    /// The ways the request can be paid now, the wallet's first choice first. `held` is the request's own, which the review
    /// tells the user about, and `hasRates` whether it agreed rates.
    func destinations(of id: RequestId, held: PaymentRefusal?, hasRates: Bool) async throws -> [PaykitDestination]
    /// The ways `request`'s Billing Period can be paid now.
    func periodDestinations(of request: PaykitIncomingRequest) async throws -> [PaykitDestination]
    /// Pays the request exactly as the user approved it.
    func pay(_ id: RequestId, plan: PaykitPaymentPlan) async throws -> PaykitPayment
    /// Pays `request`'s Billing Period exactly as the user approved it.
    func payPeriod(of request: PaykitIncomingRequest, plan: PaykitPaymentPlan) async throws -> PaykitPayment
    /// What a payment of `request` that is sent again asks right before it goes out: whether it can still be paid, for as long as
    /// the payment keeps it.
    func review(_ request: PaykitIncomingRequest) -> PaykitReviewedRequest
    /// Accepts a subscription a contact proposed. Nothing is paid: each period is a payment of its own. `isHoldShown` when
    /// the user saw that the contact may have canceled it. Gives the period that can be paid now, unless Paykit tells only
    /// later where it goes.
    @discardableResult
    func acceptSubscription(_ id: RequestId, isHoldShown: Bool) async throws -> PaykitSubscriptionAcceptance<PaykitApprovedPeriod>
    /// Refuses a request.
    func decline(_ id: RequestId) async throws
    /// Ends a subscription the user pays, so no later period is due. Returns whether Paykit still has that to send, or what it kept
    /// earlier.
    @discardableResult
    func endSubscription(_ id: RequestId) async throws -> Bool
    /// Leaves `request`'s Billing Period out from now on, on this device only. The subscription goes on.
    func dismissPeriod(of request: PaykitIncomingRequest) async throws
    /// Sends a request to `payer` for what `offer` asks, and keeps the order, unless `send` ended by then.
    func sendRequest(
        to payer: String, offer: PaykitRequestOffer, note: String, expiresAt: Date?, as send: PaykitRequestSend
    ) async throws -> PaykitSentRequest
    /// The requests sent, newest first, without those to a blocked payer, whom only an open wallet knows.
    func sentRequests() async throws -> [PaykitSentRequest]
    /// Whether payments whose records moved to the homeserver are still to load, as after a restore.
    func isHistoryLoading() async throws -> Bool
    /// Returns as `endSubscription`.
    @discardableResult
    func cancelSentRequest(_ id: UUID) async throws -> Bool
    /// Proposes a subscription to `payer`, which pays each period from its private list, and keeps the order, unless `send` ended by
    /// then. A custom icon is uploaded as a public file first.
    func sendSubscription(_ draft: PaykitSubscriptionDraft, to payer: String, as send: PaykitRequestSend) async throws -> PaykitSentRequest
    /// The payments made and received on Bitkit 3.2, without those of a blocked contact. Nil while some stay hidden, as
    /// `hidesWhatWasDone` says.
    func legacyPayments() async throws -> [LegacyPaykitPayment]?
    /// The ways a contact can be paid `amount` now without a request: from its private list, or at its public endpoints.
    /// Until the user entered the amount, `isEntered` is false and none is left out for the amounts it takes.
    func destinations(ofContact publicKey: String, amount: Amount, isEntered: Bool, isPublic: Bool) async throws -> [PaykitDestination]
    /// Makes `ask`, which the user waits for and which comes after what the wallet still does. It can still record a payment made
    /// before, which it is told to put off: that payment stays as it was shown, and is recorded later.
    func stoppingWaits<T>(_ ask: () async throws -> T) async throws -> T
    /// Whether the wallet's feed can be read, as it was just now or anew.
    func isFeedReadable() async throws -> Bool
    /// Whether the wallet has the contact, so its public endpoints are no substitute for its private list.
    func isContact(_ publicKey: String) async throws -> Bool
    /// Whether the contact ever sent this wallet a private list, which may be used up or expired by now.
    func hasSentList(_ publicKey: String) -> Bool
    /// Yields each time a private list of the contact arrives, from this call until `wait` is over.
    func listArrivals(from publicKey: String, within wait: Duration) -> AsyncStream<Void>
    /// Why `payContact` pays the contact nothing now, nil when it can, also once the user was `asked`.
    func contactHold(_ publicKey: String, asked: PaykitPayAgain?) -> PaykitContactHold?
    /// How the payments that `again` names did so far; none while that can't be read.
    func earlierPayments(_ again: PaykitPayAgain) -> [PaykitMethodAttempt.State]
    /// Sends once a payment has another end than before.
    var paymentEnds: AnyPublisher<Void, Never> { get }
    /// Pays a contact without a request exactly as the user approved it, one payment at a time. Throws `PaykitEarlierPaymentOpen` while
    /// earlier ones are open that its `payAgain` doesn't allow, and once one it names went through.
    func payContact(_ publicKey: String, plan: PaykitPaymentPlan) async throws -> PaykitPayment
}

extension PaykitRequestsHost {
    var isWalletAway: Bool {
        false
    }

    var identity: Data? {
        nil
    }

    func hidesWhatWasDone() async -> Bool {
        false
    }

    func forgetLists() {}

    func shownRequests(
        partRead: (@MainActor (PaykitReceivedPart, PaykitShownList<PaykitIncomingRequest>) async -> Void)?
    ) async throws -> PaykitShownList<PaykitIncomingRequest> {
        let requests = try await incomingRequests()
        await partRead?(.oneTime, PaykitShownList(entries: requests.filter { $0.period == nil }, refusal: nil))
        return PaykitShownList(entries: requests, refusal: nil)
    }

    func shownSubscriptions() async throws -> PaykitShownList<PaykitSubscription> {
        try await PaykitShownList(entries: subscriptions(), refusal: nil)
    }

    func incomingSubscriptions() async throws -> [PaykitSubscription] {
        try await subscriptions().filter(\.isPayer)
    }

    func shownIncomingSubscriptions() async throws -> PaykitShownList<PaykitSubscription> {
        try await PaykitShownList(entries: incomingSubscriptions(), refusal: nil)
    }

    func incomingRequestsNow() async throws -> [PaykitIncomingRequest] {
        try await incomingRequests()
    }

    func settledRequests() async throws -> [PaykitIncomingRequest] {
        try await incomingRequestsNow()
    }

    func listedRequests() async throws -> Set<RequestId>? {
        try await Set(incomingRequests().map(\.requestId))
    }

    var requestsBeingPaid: Set<PaykitIncomingRequest.ID> {
        []
    }

    func isHistoryLoading() async throws -> Bool {
        false
    }

    var paymentsNeverMade: Set<PaykitIncomingRequest.ID> {
        []
    }

    /// The ways a one-time request or a Billing Period can be paid now.
    func destinations(of request: PaykitIncomingRequest) async throws -> [PaykitDestination] {
        if request.period != nil {
            try await periodDestinations(of: request)
        } else {
            try await destinations(of: request.requestId, held: request.held, hasRates: request.hasRates)
        }
    }

    /// Pays a one-time request or a Billing Period exactly as the user approved it.
    func pay(_ request: PaykitIncomingRequest, plan: PaykitPaymentPlan) async throws -> PaykitPayment {
        var plan = plan
        plan.reviewedReference = request.paymentReference
        return if request.period != nil {
            try await payPeriod(of: request, plan: plan)
        } else {
            try await pay(request.requestId, plan: plan)
        }
    }

    /// What Dismiss does: it never ends a subscription the user accepted.
    func dismiss(_ request: PaykitIncomingRequest) async throws {
        if request.period != nil {
            try await dismissPeriod(of: request)
        } else {
            try await decline(request.requestId)
        }
    }

    func subscriptions() async throws -> [PaykitSubscription] {
        throw PaykitRequestsError.walletUnavailable
    }

    func acceptSubscription(_: RequestId, isHoldShown _: Bool) async throws -> PaykitSubscriptionAcceptance<PaykitApprovedPeriod> {
        throw PaykitRequestsError.walletUnavailable
    }

    func dismissPeriod(of _: PaykitIncomingRequest) async throws {
        throw PaykitRequestsError.walletUnavailable
    }

    func periodDestinations(of _: PaykitIncomingRequest) async throws -> [PaykitDestination] {
        throw PaykitRequestsError.walletUnavailable
    }

    func payPeriod(of _: PaykitIncomingRequest, plan _: PaykitPaymentPlan) async throws -> PaykitPayment {
        throw PaykitRequestsError.walletUnavailable
    }

    func sendSubscription(_: PaykitSubscriptionDraft, to _: String, as _: PaykitRequestSend) async throws -> PaykitSentRequest {
        throw PaykitRequestsError.walletUnavailable
    }

    func review(_ request: PaykitIncomingRequest) -> PaykitReviewedRequest {
        PaykitReviewedRequest(expiresAtMs: request.expiresAtMs)
    }

    func legacyPayments() async throws -> [LegacyPaykitPayment]? {
        []
    }

    func destinations(of _: RequestId, held _: PaymentRefusal?, hasRates _: Bool) async throws -> [PaykitDestination] {
        throw PaykitRequestsError.walletUnavailable
    }

    func destinations(ofContact _: String, amount _: Amount, isEntered _: Bool, isPublic _: Bool) async throws -> [PaykitDestination] {
        throw PaykitRequestsError.walletUnavailable
    }

    func stoppingWaits<T>(_ ask: () async throws -> T) async throws -> T {
        try await ask()
    }

    func isFeedReadable() async throws -> Bool {
        true
    }

    func isContact(_: String) async throws -> Bool {
        throw PaykitRequestsError.walletUnavailable
    }

    func hasSentList(_: String) -> Bool {
        false
    }

    func listArrivals(from _: String, within _: Duration) -> AsyncStream<Void> {
        AsyncStream { $0.finish() }
    }

    func contactHold(_ publicKey: String) -> PaykitContactHold? {
        contactHold(publicKey, asked: nil)
    }

    func contactHold(_: String, asked _: PaykitPayAgain?) -> PaykitContactHold? {
        nil
    }

    func earlierPayments(_: PaykitPayAgain) -> [PaykitMethodAttempt.State] {
        []
    }

    var paymentEnds: AnyPublisher<Void, Never> {
        Empty().eraseToAnyPublisher()
    }

    func payContact(_: String, plan _: PaykitPaymentPlan) async throws -> PaykitPayment {
        throw PaykitRequestsError.walletUnavailable
    }
}

/// The user's choice for the next payment, which the method reads as it begins to pay. One is staged at a time, so no payment reads
/// another one's, and each contact has one payment at a time.
final class PaykitPaymentPlans: @unchecked Sendable {
    static let shared = PaykitPaymentPlans()

    private final class Staged {
        let plan: PaykitPaymentPlan
        let hasBegun: (String) -> Void
        var isOver = false

        init(plan: PaykitPaymentPlan, hasBegun: @escaping (String) -> Void) {
            self.plan = plan
            self.hasBegun = hasBegun
        }
    }

    private enum Turn: Hashable {
        /// While a payment is staged or previewed.
        case stage
        /// Until Paykit answered a payment to this contact.
        case contact(Data?)
    }

    private let lock = NSLock()
    private var staged: Staged?
    private var shownPreview: PaykitPreview?
    /// Who waits for each turn that is taken.
    private var turns: [Turn: [CheckedContinuation<Void, Never>]] = [:]
    private var refused: Set<String> = []

    /// The plan staged now, nil once an attempt began to pay it.
    var current: PaykitPaymentPlan? {
        lock.withLock { staged?.plan }
    }

    /// Whether no payment and no preview is under way.
    var isIdle: Bool {
        lock.withLock { turns.isEmpty }
    }

    /// The plan staged now, if it was made for `payment`.
    func plan(for payment: MethodPayment) -> PaykitPaymentPlan? {
        lock.withLock {
            guard let plan = staged?.plan, plan.isFor(payment), !refused.contains(payment.attemptId) else { return nil }
            return plan
        }
    }

    /// Gives the staged `plan` to the attempt that pays it, and to no other one, so the next payment can be staged while Paykit still
    /// waits for this one. False when nothing may be sent for the attempt, as the plan is no longer there or its call ended.
    func began(_ plan: PaykitPaymentPlan, attemptId: String) -> Bool {
        lock.withLock {
            guard let staged, staged.plan == plan, !refused.contains(attemptId) else { return false }
            staged.hasBegun(attemptId)
            end(staged)
            return true
        }
    }

    /// Paykit's call for the attempt ended before the method began it. The method can still be told to pay it, as after the app stood
    /// still, and gets no plan then: the one staged by that time is for another payment.
    func refuse(attemptId: String) {
        lock.withLock { _ = refused.insert(attemptId) }
    }

    /// Set while Paykit only asks where a payment would go: no plan is staged then, so nothing is paid.
    var preview: PaykitPreview? {
        lock.withLock { shownPreview }
    }

    /// Stages `plan` until `body`, which pays, began an attempt. `hasBegun` runs with that one before the method sends anything. A second
    /// payment to the same contact waits until `body` ends. Throws `CancellationError`, paying nothing, for a payment cancelled while it
    /// waited its turn.
    func during<T>(
        _ plan: PaykitPaymentPlan, hasBegun: @escaping (String) -> Void = { _ in }, _ body: () async throws -> T
    ) async throws -> T {
        try await inTurn(.contact(plan.payee)) {
            let payment = Staged(plan: plan, hasBegun: hasBegun)
            await take(.stage)
            defer { lock.withLock { end(payment) } }
            try Task.checkCancellation()
            lock.withLock { staged = payment }
            return try await body()
        }
    }

    /// Runs `body`, which previews a payment, while no payment is staged or previewed.
    func previewing<T>(_ preview: PaykitPreview = PaykitPreview(), _ body: () async throws -> T) async throws -> T {
        try await inTurn(.stage) {
            lock.withLock { shownPreview = preview }
            defer { lock.withLock { shownPreview = nil } }
            return try await body()
        }
    }

    private func inTurn<T>(_ turn: Turn, _ body: () async throws -> T) async throws -> T {
        await take(turn)
        defer { lock.withLock { pass(turn) } }
        try Task.checkCancellation()
        return try await body()
    }

    private func take(_ turn: Turn) async {
        await withCheckedContinuation { next in
            lock.withLock {
                if turns[turn] == nil {
                    turns[turn] = []
                    next.resume()
                } else {
                    turns[turn]?.append(next)
                }
            }
        }
    }

    /// Called under the lock, as is `end`.
    private func pass(_ turn: Turn) {
        if turns[turn]?.isEmpty == false {
            turns[turn]?.removeFirst().resume()
        } else {
            turns[turn] = nil
        }
    }

    /// Lets the next payment be staged, once for each payment.
    private func end(_ payment: Staged) {
        guard !payment.isOver else { return }
        payment.isOver = true
        staged = nil
        pass(.stage)
    }
}

/// How sure an outcome is that money moved, so a weaker one Paykit reports again for an attempt (a restored backup
/// brings old outcomes back) changes nothing, and a stronger one (paid after failed or pending) does.
enum PaykitOutcomeRank: Int, Codable, Comparable {
    /// Saved raw values; `order` ranks them.
    case open = 0, failed = 1, paid = 2, needsCheck = 3

    init(_ outcome: PaymentOutcome) {
        switch outcome {
        // The method paid, also where Paykit still has to write that down.
        case .paid, .paidUnreported, .recordHeld, .paidOutcomeUnwritten: self = .paid
        case .uncertain, .recordDivergent: self = .needsCheck
        case .failed: self = .failed
        case .pending, .resolved, .other: self = .open
        }
    }

    private var order: Int {
        switch self {
        case .open: 0
        case .needsCheck: 1
        case .failed: 2
        case .paid: 3
        }
    }

    static func < (lhs: PaykitOutcomeRank, rhs: PaykitOutcomeRank) -> Bool {
        lhs.order < rhs.order
    }

    static func attemptId(_ outcome: PaymentOutcome) -> String {
        switch outcome {
        case let .paid(attemptId, _), let .paidUnreported(attemptId), let .failed(attemptId, _), let .pending(attemptId),
             let .uncertain(attemptId), let .paidOutcomeUnwritten(attemptId), let .recordHeld(attemptId),
             let .recordDivergent(attemptId, _), let .resolved(attemptId), let .other(attemptId):
            attemptId
        }
    }
}

/// The strongest outcome the host has acted on, per attempt.
protocol PaykitOutcomeLedgerStoring: Sendable {
    func load() throws -> [String: PaykitOutcomeRank]
    func save(_ ranks: [String: PaykitOutcomeRank]) throws
}

struct PaykitOutcomeLedgerFile: PaykitOutcomeLedgerStoring {
    let url: URL

    static var live: PaykitOutcomeLedgerFile {
        PaykitOutcomeLedgerFile(url: Env.paykitStorage.appendingPathComponent("outcomes.json"))
    }

    func load() throws -> [String: PaykitOutcomeRank] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [:] }
        return try JSONDecoder().decode([String: PaykitOutcomeRank].self, from: Data(contentsOf: url))
    }

    func save(_ ranks: [String: PaykitOutcomeRank]) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(ranks).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}

/// Acts on each payment outcome once and acknowledges it after: an outcome the host already acted on at the same or a
/// stronger rank is only acknowledged, a stronger one is acted on again and acknowledged again (Paykit spec 7.2).
struct PaykitPaymentOutcomes {
    let ledger: PaykitOutcomeLedgerStoring
    /// Makes the outcome's effect durable (activity, request state) before it is acknowledged.
    let apply: (PaymentOutcome) async throws -> Void
    let acknowledge: (PaymentOutcome) async throws -> Void

    /// One that can't be handled keeps none of the others back. Paykit names it again, as it isn't acknowledged, and the first error
    /// is thrown in the end.
    func handle(_ outcomes: [PaymentOutcome]) async throws {
        var ranks = try ledger.load()
        var firstError: Error?
        for outcome in outcomes {
            do {
                try await handle(outcome, &ranks)
            } catch let error as CancellationError {
                throw error
            } catch {
                firstError = firstError ?? error
            }
        }
        if let firstError {
            throw firstError
        }
    }

    private func handle(_ outcome: PaymentOutcome, _ ranks: inout [String: PaykitOutcomeRank]) async throws {
        let attemptId = PaykitOutcomeRank.attemptId(outcome)
        let rank = PaykitOutcomeRank(outcome)
        if ranks[attemptId].map({ $0 < rank }) ?? true {
            try await apply(outcome)
            // Only once it is saved, as the next one's save would otherwise keep it too.
            let kept = ranks.merging([attemptId: rank]) { $1 }
            try ledger.save(kept)
            ranks = kept
        }
        try await acknowledge(outcome)
    }
}
