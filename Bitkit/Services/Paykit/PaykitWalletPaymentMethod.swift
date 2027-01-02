import BitkitCore
import Combine
import Foundation
import LDKNode
import os
import Paykit

/// The wallet's rails as the Paykit payment method uses them. The synchronous reads answer from local state only.
protocol PaykitPaymentRails: Sendable {
    /// Whether the node runs. While it doesn't, only Spark alone pays, and only what Spark shows paid is judged.
    func isNodeRunning() -> Bool
    /// Whether Spark alone pays this BOLT11 invoice now, as the node is off and the wallet has no channel.
    func sparkAlonePays(bolt11: String, amountSats: UInt64) -> Bool
    /// What each rail can send now, read from a cache with no network.
    func spendableSats() -> (lightning: UInt64, onchain: UInt64)
    /// The choice the user made for the payment Paykit is about to make, if one is staged.
    func stagedPlan() -> PaykitPaymentPlan?
    /// That choice, if it was made for `payment`.
    func stagedPlan(for payment: MethodPayment) -> PaykitPaymentPlan?
    /// Keeps the attempt that pays the staged `plan`, which Paykit's answer doesn't always name. False when nothing may be sent for
    /// it, as another attempt pays the plan or it is no longer staged.
    func began(_ plan: PaykitPaymentPlan, attemptId: String) -> Bool
    /// Whether Paykit only asks where a payment would go, before the user made that choice. Nothing is paid then.
    func preview() -> PaykitPreview?
    /// About what `amount` in another currency is in sats at this wallet's own cached rate; nil when unknown. Never paid.
    func estimatedSats(_ amount: Amount) -> UInt64?
    /// The payment hash of a BOLT11 invoice, read locally; nil for a malformed one.
    func paymentHash(bolt11: String) -> String?
    /// Why this wallet can't pay `amountMsats` to a BOLT11 invoice, read from the invoice alone; nil when it can. Without
    /// an amount only the rest is checked.
    func invoiceRefusal(bolt11: String, amountMsats: UInt64?) -> PaykitPaymentRefusal?
    /// Submits the invoice under the attempt's key. Throws `PaykitRailError.notSent` only when nothing went out, also for
    /// an invoice an earlier payment already paid. The payment's activity gets `tags`. `onAdmitted` runs with the rail it
    /// goes out on right before this send is submitted; when it throws, nothing is.
    func payLightning(
        bolt11: String,
        amountMsats: UInt64,
        maxFeeMsats: UInt64?,
        attemptId: String,
        tags: [String],
        sparkOnly: Bool,
        onAdmitted: @escaping @Sendable (PaykitLightningRail) throws -> Void
    ) async throws
    /// The newest outbound attempt of `paymentHash` Spark lists, without asking the node. Throws when Spark can't be read.
    func sparkPayment(paymentHash: String) async throws -> PaykitRailPayment?
    /// The newest outbound attempt of `paymentHash` on any Lightning rail, nil when none is known.
    func lightningPayment(paymentHash: String) async throws -> PaykitRailPayment?
    /// How many outbound attempts of `paymentHash` Spark lists; nil when Spark can't be read now.
    func sparkAttempts(paymentHash: String) async -> Int?
    /// When the node last changed its record of paying `paymentHash`, 0 without one; nil when the node can't be read now.
    /// Only inside the node's queue, where `onAdmitted` runs for a send over the node.
    func nodeRecordMs(paymentHash: String) -> UInt64?
    /// Whether `attempt`'s own send surely paid nothing and never will. The node keeps one record per invoice, which a send
    /// resets, and Spark lists one per attempt, so a failure is this send's only once that differs from before it. False
    /// when that can't be told.
    func isLightningSendOver(_ attempt: PaykitMethodAttempt) async -> Bool
    /// Why the node's own payment of `paymentHash` failed; nil when it gave no reason, as Spark never does.
    func lightningFailureReason(paymentHash: String) async -> PaymentFailureReason?
    /// The payment hash of each Lightning payment the node or Spark reports as paid or failed. Only news: it says to look.
    var paymentEnds: AnyPublisher<String, Never> { get }
    /// Whether this wallet's own history shows a payment to `address`, also from before it was restored. Where that history
    /// can lack one, any payment to `address` counts.
    func hasPaid(address: String) async throws -> Bool
    /// Sends on-chain under the attempt's key and returns the txid: from savings at `satsPerVbyte` as `savings` says, or
    /// with `viaSpending` from the spending balance (a Pubky Swap of `swapProvider`, or a Spark withdrawal without one), for
    /// at most `maxFeeSats` in fees. The payment's activity gets `tags`. Throws `PaykitRailError.notSent` only when nothing
    /// went out.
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
    ) async throws -> String
    /// Broadcasts `transaction`, which pays `address` exactly `sats`, under the attempt's key and returns its txid. Throws
    /// `PaykitRailError.notSent` only when it didn't go out.
    func sendSigned(_ transaction: PaykitSignedTransaction, address: String, sats: UInt64, attemptId: String) async throws -> String
    /// Where an on-chain send made under the attempt's key stands.
    func onchainSend(attemptId: String) async throws -> PaykitRailOnchainStatus

    /// When this wallet received `paymentHash` over Lightning for at least `msats`, in Unix milliseconds; nil when it
    /// hasn't settled here for that much.
    func receivedLightning(paymentHash: String, msats: UInt64) async throws -> UInt64?
    /// The confirmed payments to `address` that, added up in the order they confirmed and spent ones included, first
    /// reached `sats`, none that isn't needed; nil while they don't. Throws when that can't be told now. What savings sent
    /// there itself is no payment; what came in from spending, a swap or a hardware wallet is, as from any other wallet.
    func receivedOnchain(address: String, sats: UInt64) async throws -> PaykitOnchainReceived?
    /// Has the wallet look at the chain, once for each attempt, for the payment to `address` that its payer says is made,
    /// unless it sees one there already or `isWalletOpen` turned false. Nothing waits for the look, and only
    /// `receivedOnchain` tells what arrived.
    func lookForOnchain(address: String, attemptId: String, isWalletOpen: @escaping @Sendable () -> Bool)
}

/// The payments to an address that together reached an amount.
struct PaykitOnchainReceived: Equatable {
    /// When the one that reached it confirmed, in Unix milliseconds.
    let confirmedAtMs: UInt64
    let txids: [String]
}

struct PaykitRailPayment: Equatable {
    enum Status: Equatable {
        case pending, succeeded, failed
    }

    let status: Status
    let preimage: String?
    let timestampMs: UInt64?
}

enum PaykitRailOnchainStatus: Equatable {
    /// Not settled yet, or not known here.
    case pending
    case sent(txid: String)
    /// Ended without paying the payee: nothing went out, or what went out came back.
    case failed
    /// No send began under the attempt's key, so nothing went out unless its `pay` still runs.
    case unsent
}

enum PaykitRailError: Error, Equatable {
    /// Nothing went out, and nothing will for this call.
    case notSent(String)
}

/// A USDT transfer this wallet received for a Paykit attempt.
struct PaykitUsdtReceived: Codable, Hashable {
    /// Its ID in the activity: the transaction's hash and the transfer's log index in its block, in lower case.
    let transfer: String
    let units: UInt64
    let receivedAtMs: UInt64
}

/// The amounts an LNURL-pay endpoint takes.
struct PaykitLnurlLimits: Equatable {
    let minMsats: UInt64
    let maxMsats: UInt64

    /// The least it takes, in whole sats.
    var minimumSats: UInt64 {
        PaykitBitcoin.satsRoundedUp(msats: max(1, minMsats))
    }

    /// Why it doesn't take exactly `amountMsats`, checked in millisats so no rounding widens its limits.
    func refusal(amountMsats: UInt64) -> PaykitPaymentRefusal? {
        if amountMsats < max(1, minMsats) {
            return .belowMinimum
        }
        return amountMsats > maxMsats ? .aboveMaximum : nil
    }
}

/// Why a payment sent nothing, where the user is told more than that it didn't go through.
enum PaykitPaymentRefusal: String {
    /// The endpoint holds no invoice this wallet can read, or one of another network.
    case invoiceInvalid = "invalid invoice"
    case invoiceExpired = "invoice expired"
    /// The invoice asks for another amount than the one paid.
    case invoiceAmountDiffers = "invoice amount differs"
    /// The amount is outside what an LNURL-pay endpoint takes.
    case belowMinimum = "below the LNURL minimum"
    case aboveMaximum = "above the LNURL maximum"
    case invoiceAlreadyPaid = "invoice already paid"
    /// The request expired while its payment was prepared.
    case requestExpired = "request expired"
    /// The request was cancelled or declined, or its payee blocked, while its payment was prepared.
    case requestClosed = "request closed"
    /// The address was paid for another request or period, so its payee could not tell this payment from that one.
    case addressAlreadyPaid = "address already paid"
    /// An earlier payment from savings may still go through, and the wallet sends one at a time.
    case earlierSendOpen = "another on-chain send is unresolved"
    /// An earlier withdrawal from spending may still settle, and Spark takes one at a time.
    case withdrawalSettling = "withdrawal settling"
    /// Spending can't pay it the way the user reviewed any more: Spark, or the swap of that provider.
    case routeChanged = "spending route changed"
    /// The invoice may have been paid by this wallet before it was restored.
    case restoredInvoice = "restored invoice"
    /// What the node gave as the reason of a Lightning payment that failed.
    case recipientRejected = "recipient rejected"
    case abandoned
    case retriesExhausted = "retries exhausted"
    case paymentExpired = "payment expired"
    case routeNotFound = "route not found"
    case unknownRequiredFeatures = "unknown required features"

    /// Nil for a reason the user isn't told more about than that the payment failed.
    init?(_ reason: PaymentFailureReason?) {
        switch reason {
        case .recipientRejected: self = .recipientRejected
        case .userAbandoned: self = .abandoned
        case .retriesExhausted: self = .retriesExhausted
        case .paymentExpired: self = .paymentExpired
        case .routeNotFound: self = .routeNotFound
        case .unknownRequiredFeatures: self = .unknownRequiredFeatures
        default: return nil
        }
    }

    /// The node's reason, which also tells whether trying again needs its routing caches reset.
    var nodeReason: PaymentFailureReason? {
        switch self {
        case .recipientRejected: .recipientRejected
        case .abandoned: .userAbandoned
        case .retriesExhausted: .retriesExhausted
        case .paymentExpired: .paymentExpired
        case .routeNotFound: .routeNotFound
        case .unknownRequiredFeatures: .unknownRequiredFeatures
        case .invoiceInvalid, .invoiceExpired, .invoiceAmountDiffers, .belowMinimum, .aboveMaximum, .invoiceAlreadyPaid,
             .requestExpired, .requestClosed, .addressAlreadyPaid, .earlierSendOpen, .withdrawalSettling, .routeChanged, .restoredInvoice: nil
        }
    }

    /// `belowMinimum`'s text also names the least amount, as `amount`.
    var messageKey: String {
        switch self {
        case .invoiceInvalid: "wallet__send_paykit_no_route__description"
        case .invoiceExpired: "other__scan__error__expired"
        case .invoiceAmountDiffers: "wallet__payment_request_mismatch"
        case .belowMinimum: "wallet__lnurl_pay__error_min__description"
        case .aboveMaximum: "wallet__lnurl_pay__error_max__description"
        case .invoiceAlreadyPaid: "wallet__send_quickpay__already_paid"
        case .requestExpired: "wallet__payment_request_expired"
        case .requestClosed: "wallet__payment_request_unavailable"
        case .addressAlreadyPaid: "wallet__payment_request_refused"
        case .earlierSendOpen: "wallet__onchain_send_unresolved"
        case .withdrawalSettling: "wallet__send_paykit_withdrawal_settling__description"
        case .routeChanged: "wallet__contact_pay_refused"
        case .restoredInvoice: "wallet__payment_restored_invoice"
        case .recipientRejected, .abandoned, .retriesExhausted, .paymentExpired, .routeNotFound, .unknownRequiredFeatures:
            PaymentFailureReason.userMessageKey(for: nodeReason)
        }
    }
}

/// The request a payment pays, as the wallet knows it while the payment is prepared. Every rail checks it right before
/// anything goes out, as an invoice, a quote or a signature can take longer than the request stays payable.
final class PaykitReviewedRequest: @unchecked Sendable, Equatable {
    private let expiresAtMs: UInt64?
    private let now: @Sendable () -> UInt64
    /// Whether the user ended the Allowance it is paid under.
    private let isStopped: @Sendable () -> Bool
    /// Whether it also closes once the wallet can't read its record: a payment sent again goes out without Paykit, which would
    /// look at it itself.
    let needsRecord: Bool
    private let isClosed = OSAllocatedUnfairLock(initialState: false)

    init(
        expiresAtMs: UInt64?, now: @escaping @Sendable () -> UInt64 = { UInt64(Date().timeIntervalSince1970 * 1000) },
        isStopped: @escaping @Sendable () -> Bool = { false }, needsRecord: Bool = false
    ) {
        self.expiresAtMs = expiresAtMs
        self.now = now
        self.isStopped = isStopped
        self.needsRecord = needsRecord
    }

    /// The last moment the request can be paid at, nil when it doesn't expire.
    var expiresAt: Date? {
        expiresAtMs.map { Date(timeIntervalSince1970: TimeInterval($0) / 1000) }
    }

    /// Called once the wallet learns the request can't be paid any more.
    func close() {
        isClosed.withLock { $0 = true }
    }

    /// Why the request can't be paid now, nil while it can.
    var refusal: PaykitPaymentRefusal? {
        if isClosed.withLock({ $0 }) || isStopped() {
            return .requestClosed
        }
        // Its own millisecond is the last one it can be paid at.
        return expiresAtMs.map { now() > $0 } == true ? .requestExpired : nil
    }

    static func == (lhs: PaykitReviewedRequest, rhs: PaykitReviewedRequest) -> Bool {
        lhs === rhs
    }
}

/// What the user picked for a payment from savings beside its fee.
struct PaykitSavingsChoice: Equatable {
    /// The only coins the payment may spend; nil when the wallet picks them.
    var coins: [OnchainSendInput]?
    var sendMax = false
}

/// A transaction a hardware wallet signed, its consensus-encoded `bytes` in hex.
struct PaykitSignedTransaction: Codable, Equatable {
    let txid: String
    let bytes: String
    let feeSats: UInt64
    /// The hardware wallet that signed it, whose activity shows the payment.
    var walletId: String
    /// Set when a server may have had it before this payment, so one that refuses it now doesn't prove that it isn't out.
    var wasHandedOver: Bool?

    /// Whether `bytes` are the transaction of `txid` and pay `address` exactly `sats`.
    func pays(_ address: String, sats: UInt64) -> Bool {
        guard let script = PaykitBitcoin.script(ofAddress: address), let transaction = try? SignedTransactionId.decode(bytes),
              transaction.txid.caseInsensitiveCompare(txid) == .orderedSame
        else { return false }
        return transaction.outputs.filter { $0.script == script }.reduce(0) { $0.saturatingAdd($1.sats) } == sats
    }
}

/// The user's choice for the next payment Paykit makes: which rail, for on-chain the fee rate, for USDT the fee cap.
struct PaykitPaymentPlan: Equatable {
    let rail: PaykitMethodAttempt.Rail
    let amountSats: UInt64
    /// What the user was asked before a payment to a contact with earlier ones still open.
    var payAgain: PaykitPayAgain?
    /// Where the review sent the payment, so Paykit pays that endpoint or nothing; nil when Paykit chooses it.
    var destination: PaykitDestination?
    var satsPerVbyte: UInt32?
    /// An on-chain endpoint paid from the spending balance. With `rail` Lightning, the spending balance pays either
    /// kind of endpoint: Lightning first, an on-chain one within `spendingFeeCapSats`.
    var viaSpending = false
    /// The most an on-chain payment from spending may pay in fees, as the user reviewed it.
    var spendingFeeCapSats: UInt64?
    /// The provider of the Pubky Swap the user reviewed for an on-chain payment from spending, the only one that may pay
    /// it; nil for a Spark withdrawal, which no swap stands in for.
    var swapProvider: String?
    /// The most an on-chain payment from savings may pay in mining fees, as the user reviewed it.
    var savingsFeeCapSats: UInt64?
    /// The USDT amount in atomic units.
    var usdtUnits: UInt64?
    /// The most the USDT payment may pay in fees, in atomic units: the reviewed quote's maximum fee.
    var usdtFeeCap: UInt64?
    /// The most a Lightning payment may pay in routing fees, in millisats; nil for no limit of its own.
    var lightningFeeCapMsats: UInt64?
    /// For a payment from savings, the only coins it may spend; nil when the wallet picks them.
    var coins: [OutPoint]?
    /// For a payment from savings of everything in it. Never for a request, whose amount is fixed.
    var sendMax = false
    /// The tags the payment's activity gets. A USDT transfer takes none.
    var tags: [String] = []
    /// What the user writes to the payee of an LNURL, sent as its invoice is asked for.
    var lnurlComment: String?
    /// The invoice an LNURL gave for exactly this payment, asked for before Paykit pays, which waits only so long for the payment
    /// method.
    var lnurlInvoice: String?
    /// The USDT quote the user reviewed, the only one sent; nil to quote the transfer as it is paid.
    var usdtQuoteId: String?
    /// The payment as the user's hardware wallet signed it: paying only broadcasts it.
    var signedTransaction: PaykitSignedTransaction?
    /// The payment reference of the request the user reviewed, which Paykit copies into that request's payment: another
    /// amount on the plan's rail under it is the reviewed payment with changed terms. Nil when paying without a request.
    var reviewedReference: String?
    /// That request's note, which the payment keeps.
    var note: String?
    /// The request, or the Billing Period of one, the plan pays; nil when paying a contact without one.
    var paysFor: String?
    /// That request, so its payment stops once it can't be paid any more.
    var request: PaykitReviewedRequest?
    /// The record, in hex, of the Allowance the payment is made under; nil for one the user makes.
    var allowance: String?
    /// The identity it pays.
    var payee: Data?

    /// The spending balance as the source: any Lightning endpoint, or an on-chain one for at most `onchainFeeCapSats`.
    static func spending(sats: UInt64, onchainFeeCapSats: UInt64?) -> PaykitPaymentPlan {
        PaykitPaymentPlan(rail: .lightning, amountSats: sats, viaSpending: true, spendingFeeCapSats: onchainFeeCapSats)
    }

    /// Whether the user picked something that only a payment from savings or a hardware wallet can honor.
    var isSavingsOnly: Bool {
        coins != nil || sendMax || signedTransaction != nil
    }

    /// Whether the plan pays an endpoint on `rail`.
    func covers(_ rail: PaykitMethodAttempt.Rail) -> Bool {
        self.rail == rail || (self.rail == .lightning && viaSpending && rail == .onchain && spendingFeeCapSats != nil)
    }

    /// Whether `payment` is the one the user reviewed, or one that Paykit makes under the plan's Allowance.
    func isFor(_ payment: MethodPayment) -> Bool {
        guard payee == payment.payee, reviewedReference == payment.paymentReference, payment.userStarted == (allowance == nil),
              payment.allowanceRecordKey?.hex == allowance
        else { return false }
        return allowance != nil || (destination?.endpoint == payment.endpoint && destination?.payload == payment.payload)
    }

    static func usdt(units: UInt64, feeCap: UInt64) -> PaykitPaymentPlan {
        PaykitPaymentPlan(rail: .usdt, amountSats: 0, usdtUnits: units, usdtFeeCap: feeCap)
    }
}

/// The wallet's payment method: Lightning (BOLT11 and LNURL) and on-chain bitcoin, journaled per Paykit attempt ID so a
/// payment is never submitted twice and its lookup survives a restart. Paykit calls it off the main thread.
/// Set while the Paykit wallet closes, from its shutdown until its drain ended, so a payment's wait for its Lightning
/// outcome and a lookup's for a USDT server end at once rather than hold the close.
enum PaykitPaymentWaits {
    private static let closing = OSAllocatedUnfairLock(initialState: false)

    static var isClosing: Bool {
        closing.withLock { $0 }
    }

    static func setClosing(_ isClosing: Bool) {
        closing.withLock { $0 = isClosing }
    }
}

final class PaykitWalletPaymentMethod: PaymentMethod, @unchecked Sendable {
    /// Lightning is idempotent under the attempt's key through the journal, and the journal is the history; it lives on
    /// this device only. With a history kept for good, Paykit asks `payment` about an attempt a restart interrupted and
    /// never calls `pay` for it again. The user's choice of balance and fees relies on that: it is held in memory until
    /// `pay` writes it into the attempt, so other values here would let a payment go out without it.
    static let declaration = MethodDeclaration(
        idempotent: true,
        idempotencyRetentionMs: nil,
        history: true,
        historyRetentionMs: nil,
        historySurvivesRestore: false,
        longestCompletionMs: 24 * 60 * 60 * 1000,
        paymentTimeToleranceMs: 2 * 60 * 60 * 1000
    )

    static var endpoints: [EndpointSupport] {
        PaykitBitcoin.endpointSupport() + (Env.isUsdtEnabled ? [PaykitUsdt.endpointSupport] : [])
    }

    /// How long `pay` waits for a Lightning payment to settle before answering `Pending`; Paykit records the answer
    /// that comes later by itself.
    static let lightningWait: Duration = .seconds(10)
    static let lightningPoll: Duration = .seconds(1)

    private let rails: PaykitPaymentRails
    private let usdt: PaykitUsdtRail
    private let journal: PaykitMethodJournal
    private let now: @Sendable () -> UInt64
    /// Told of each USDT transfer to this wallet that `verify` finds signed by the proof's payer, also one of another amount than
    /// the payment's or at a time Paykit doesn't accept. It is told again each time Paykit asks again. A payment without a
    /// request comes without its attempt, as no request waits for it.
    private let onUsdtReceived: @Sendable (_ attemptId: String?, _ proof: MethodProof, _ payment: PaykitUsdtReceived) -> Void
    /// Told what the payment `verify` confirms for the attempt of a request is known by: its Lightning payment hash, on-chain
    /// transaction IDs or USDT transfer ID. Told again each time Paykit asks again.
    private let onVerified: @Sendable (_ attemptId: String, _ payments: [String]) -> Void
    /// The settlement IDs of the USDT transfers recorded before Paykit v0.2, which pay nothing again. Throws while they can't be
    /// read.
    private let usdtRecordedBefore: @Sendable () throws -> Set<String>
    /// Whether the wallet this method pays for is open: once it closed, no payment is handed over any more.
    private let isWalletOpen: @Sendable () -> Bool
    /// Runs after a lookup has read its attempt from the journal; a test seam.
    private let afterLookupRead: (@Sendable () async -> Void)?
    private let lock = NSLock()
    /// Attempts whose `pay` is still running in this process, with how many calls run for each. A repeat of an attempt
    /// counts its own call only, so it never clears the mark of an original still sending.
    private var paying: [String: Int] = [:]
    /// Bumped each time a `pay` of an attempt starts or ends here, so a lookup sees whether one ran during its wait.
    private var payingChanges: [String: Int] = [:]

    /// What a lookup saw of an attempt's `pay` calls as it began: it may conclude Failed or NeverSent only while the
    /// same calls, and no others, have run since.
    private struct PayingMark: Equatable {
        let ownPays: Int
        let changes: Int
    }

    init(
        rails: PaykitPaymentRails,
        usdt: PaykitUsdtRail = PaykitUsdtLiveRail.shared,
        journal: PaykitMethodJournal = .live,
        now: @escaping @Sendable () -> UInt64 = { UInt64(Date().timeIntervalSince1970 * 1000) },
        onUsdtReceived: @escaping @Sendable (_ attemptId: String?, _ proof: MethodProof, _ payment: PaykitUsdtReceived) -> Void = { _, _, _ in },
        onVerified: @escaping @Sendable (_ attemptId: String, _ payments: [String]) -> Void = { _, _ in },
        usdtRecordedBefore: @escaping @Sendable () throws -> Set<String> = { [] },
        isWalletOpen: @escaping @Sendable () -> Bool = { true },
        afterLookupRead: (@Sendable () async -> Void)? = nil
    ) {
        self.rails = rails
        self.usdt = usdt
        self.journal = journal
        self.now = now
        self.onUsdtReceived = onUsdtReceived
        self.onVerified = onVerified
        self.usdtRecordedBefore = usdtRecordedBefore
        self.isWalletOpen = isWalletOpen
        self.afterLookupRead = afterLookupRead
    }

    // MARK: Selection

    func selectEndpoints(candidates: [EndpointCandidate], requestedAmount amount: Amount?) throws -> SelectedEndpoints {
        // Anyone may pay a public address or invoice, so its payee credits no request for that. A USDT payment names its payer.
        let candidates = candidates.filter { $0.source != .public || $0.paidFor == .unrequested || $0.identifier == PaykitUsdt.identifier }
        if let preview = rails.preview() {
            return SelectedEndpoints(payable: endpoints(for: preview, of: candidates, amount: amount), undecided: [])
        }
        guard rails.isNodeRunning() else {
            let plan = rails.stagedPlan()
            let sats = amount.flatMap(PaykitBitcoin.satsRoundedUp) ?? plan?.amountSats
            let payable = candidates.filter {
                isPayable($0, amount: amount, judgesAmount: true, hasRates: false)
                    && sparkAlonePays($0.identifier, payload: $0.payload, sats: sats, plan: plan)
            }.map(\.id)
            return SelectedEndpoints(payable: payable, undecided: candidates.filter { !payable.contains($0.id) }.map {
                UndecidedEndpoint(id: $0.id, error: .NotSubmitted(reason: Self.nodeIsOff))
            })
        }
        let plan = rails.stagedPlan()
        var payable: [(id: UInt32, rank: Int)] = []
        var undecided: [UndecidedEndpoint] = []
        for candidate in candidates {
            switch answer(candidate, amount: amount, plan: plan) {
            case .payable: payable.append((candidate.id, Self.rank(candidate.identifier)))
            case let .notNow(reason): undecided.append(UndecidedEndpoint(id: candidate.id, error: .NotSubmitted(reason: reason)))
            case .notPaid: break
            }
        }
        return SelectedEndpoints(payable: payable.sorted { $0.rank < $1.rank }.map(\.id), undecided: undecided)
    }

    /// What the method says of one endpoint once the user approved the payment.
    private enum Answer {
        case payable
        /// Only this wallet's own state is in the way, so other endpoints of the payee's wouldn't help.
        case notNow(String)
        /// Not an endpoint this wallet pays, or not one the user approved.
        case notPaid
    }

    private func answer(_ candidate: EndpointCandidate, amount: Amount?, plan: PaykitPaymentPlan?) -> Answer {
        // The review of a request with rates showed what it comes to in USDT.
        guard isPayable(candidate, amount: amount, judgesAmount: true, hasRates: plan?.rail == .usdt),
              candidate.identifier != PaykitUsdt.identifier || usdt.isTurnedOn()
        else { return .notPaid }
        guard let plan else { return .notNow(Self.needsTheUser) }
        // For a price in another currency Paykit works out what the endpoint gets only after this, and then pays the reviewed
        // amount or nothing.
        if candidate.identifier == PaykitUsdt.identifier {
            guard plan.rail == .usdt, let feeCap = plan.usdtFeeCap, let units = amount.flatMap(PaykitUsdt.units) ?? plan.usdtUnits else {
                return .notPaid
            }
            return Self.covers(usdt.spendableUnits(), units, fee: feeCap) ? .payable : .notNow(Self.balanceTooLow)
        }
        guard let rail = Self.rail(of: candidate.identifier), plan.covers(rail) else { return .notPaid }
        let sats = amount.flatMap(PaykitBitcoin.satsRoundedUp) ?? plan.amountSats
        // A hardware wallet pays from its own coins, so this wallet's balances don't matter.
        if let signed = plan.signedTransaction {
            return signed.pays(candidate.payload, sats: sats) ? .payable : .notPaid
        }
        // The quote the user reviewed weighed a payment from spending to an address against what can carry it, Spark's
        // balance or a swap; the Lightning limit is neither.
        if rail == .onchain, plan.viaSpending {
            return .payable
        }
        let balances = rails.spendableSats()
        let isCovered = rail == .onchain
            ? Self.covers(balances.onchain, sats, fee: plan.savingsFeeCapSats ?? 0)
            : Self.covers(balances.lightning, sats, fee: 0)
        return isCovered ? .payable : .notNow(Self.balanceTooLow)
    }

    /// Whether the plan pays a request or period with `payload` from spending over Lightning, and Spark alone pays it now.
    private func sparkAlonePays(_ endpoint: String, payload: String, sats: UInt64?, plan: PaykitPaymentPlan?) -> Bool {
        guard endpoint == PaykitBitcoin.lightningBolt11, let plan, plan.paysFor != nil, plan.covers(.lightning), plan.signedTransaction == nil,
              let sats
        else {
            return false
        }
        return rails.sparkAlonePays(bolt11: payload, amountSats: sats)
    }

    private static func covers(_ balance: UInt64?, _ amount: UInt64, fee: UInt64) -> Bool {
        let (needed, overflow) = amount.addingReportingOverflow(fee)
        return !overflow && balance.map { $0 >= needed } == true
    }

    /// Where a payment can go before the user chose how to pay: every endpoint this wallet pays, also one its balances
    /// don't cover, as a hardware wallet may pay it. Lightning comes first while spending covers it, then on-chain. USDT
    /// comes last, unless the payment is priced in it, or in dollars, and its balance covers that. Turned off, it is offered
    /// only where nothing else is, and the amount screen then asks to turn it on.
    private func endpoints(for preview: PaykitPreview, of candidates: [EndpointCandidate], amount: Amount?) -> [UInt32] {
        let sats = amount.flatMap { PaykitBitcoin.satsRoundedUp($0) ?? rails.estimatedSats($0) }
        let units = amount.flatMap { [PaykitUsdt.asset, PaykitUsdt.pegged].contains($0.asset) ? PaykitUsdt.units(ofValue: $0.value) : nil }
        let isSpendingEnough = sats.map { $0 <= rails.spendableSats().lightning } ?? false
        let isUsdtEnough = units.map { $0 <= usdt.spendableUnits() ?? 0 } ?? false
        func order(_ candidate: EndpointCandidate) -> Int {
            switch candidate.identifier {
            case PaykitUsdt.identifier: isUsdtEnough ? 0 : 4
            case let identifier where PaykitBitcoin.isLightning(identifier): isSpendingEnough ? 1 : 3
            default: 2
            }
        }
        let payable = candidates.filter {
            isPayable($0, amount: amount, judgesAmount: preview.judgesAmount, hasRates: preview.hasRates)
                && !isPaidByAnother($0, paysFor: preview.paysFor)
        }
        let withoutUsdt = payable.filter { $0.identifier != PaykitUsdt.identifier }
        return (usdt.isTurnedOn() || withoutUsdt.isEmpty ? payable : withoutUsdt)
            .sorted { (order($0), Self.rank($0.identifier)) < (order($1), Self.rank($1.identifier)) }
            .map(\.id)
    }

    /// Whether this wallet pays `amount` to the endpoint, whatever its balances. One priced in another currency is
    /// payable by the rate its request agreed, which Paykit applies; without a rate `transfer` refuses it. One priced in
    /// bitcoin goes to USDT only if its request `hasRates`, so any other still has Paykit ask the payee for details it can pay.
    private func isPayable(_ candidate: EndpointCandidate, amount: Amount?, judgesAmount: Bool, hasRates: Bool) -> Bool {
        // The payee could never confirm a payment of 0, whatever asset it is in.
        let isZero = amount.map { $0.value.allSatisfy { "0.".contains($0) } } ?? false
        guard !isZero else { return false }
        let isBitcoin = amount?.asset == PaykitBitcoin.asset
        let isUsdt = amount?.asset == PaykitUsdt.asset
        if candidate.identifier == PaykitUsdt.identifier {
            return (!isBitcoin || hasRates) && (!isUsdt || amount.flatMap(PaykitUsdt.units) != nil)
                && PaykitUsdt.address(payload: candidate.payload) != nil
        }
        guard let rail = Self.rail(of: candidate.identifier), !isUsdt else { return false }
        let msats = isBitcoin ? amount.flatMap(PaykitBitcoin.msats) : nil
        guard !isBitcoin || msats != nil else { return false }
        return rail == .onchain
            ? PaykitBitcoin.isAddress(candidate.payload, of: candidate.identifier)
            : lightningRefusal(candidate.identifier, payload: candidate.payload, msats: judgesAmount ? msats : nil) == nil
    }

    /// Whether the candidate is an invoice that another payment than the one for `paysFor` paid or, for a payment without a request,
    /// may still pay, as a contact can still list it, and an invoice is paid once.
    private func isPaidByAnother(_ candidate: EndpointCandidate, paysFor: String?) -> Bool {
        guard candidate.identifier == PaykitBitcoin.lightningBolt11, let hash = rails.paymentHash(bolt11: candidate.payload) else {
            return false
        }
        return (try? journal.hasPaidInvoice(hash, notFor: paysFor)) == true
    }

    /// Why a Lightning endpoint can't be paid `msats`, as far as the wallet knows without asking anyone; nil also while
    /// the amount in sats isn't known, for what depends on it.
    private func lightningRefusal(_ identifier: String, payload: String, msats: UInt64?) -> PaykitPaymentRefusal? {
        identifier == PaykitBitcoin.lightningLnurl ? nil : rails.invoiceRefusal(bolt11: payload, amountMsats: msats)
    }

    /// Paykit takes the next endpoint when this refuses one.
    func transfer(endpoint: String, payload: String, amount: Amount) throws -> MethodTransfer {
        if endpoint == PaykitUsdt.identifier {
            guard PaykitUsdt.units(amount) != nil else { throw MethodError.NotSubmitted(reason: "unsupported amount") }
            return try MethodTransfer(amount: amount)
        }
        guard let rail = Self.rail(of: endpoint), let msats = PaykitBitcoin.msats(amount) else {
            throw MethodError.NotSubmitted(reason: "unsupported amount")
        }
        let judged = rails.preview()?.judgesAmount == false ? nil : msats
        if rail == .lightning, let refusal = lightningRefusal(endpoint, payload: payload, msats: judged) {
            throw MethodError.NotSubmitted(reason: refusal.rawValue)
        }
        return try MethodTransfer(amount: amount)
    }

    // MARK: Paying

    func pay(payment: MethodPayment) async throws -> MethodOutcome {
        var answer = "unknown"
        defer { Logger.info("The payment method answered a payment: \(answer)", context: "PaykitPaymentMethod") }
        do {
            let outcome = try await payToTheEnd(payment)
            answer = switch outcome {
            case .paid: "paid"
            case .failed: "failed"
            case .pending: "pending"
            }
            return outcome
        } catch let error as MethodError {
            if case .NotSubmitted = error {
                answer = "not submitted"
            }
            throw error
        }
    }

    /// Marks the attempt from the start, before it is saved, so no lookup answers meanwhile that Paykit never asked to pay it.
    private func payToTheEnd(_ payment: MethodPayment) async throws -> MethodOutcome {
        if let outcome = try await whilePaying(payment.attemptId, { try await payNew(payment) }) {
            return outcome
        }
        // That call sent nothing, so its own mark mustn't keep an attempt that never sent open.
        return await lookUpAfterPay(payment.attemptId)
    }

    private func whilePaying(_ attemptId: String, _ pay: () async throws -> MethodOutcome?) async throws -> MethodOutcome? {
        beginPaying(attemptId)
        journal.payStarted(attemptId)
        defer {
            journal.payEnded(attemptId)
            endPaying(attemptId)
        }
        return try await pay()
    }

    /// Nil, sending nothing, for an attempt that was saved before: its record answers.
    private func payNew(_ payment: MethodPayment) async throws -> MethodOutcome? {
        // While the node is off only what Spark alone pays is paid or journaled. An attempt journaled before may have gone out.
        let isNodeOn = rails.isNodeRunning()
        if !isNodeOn {
            guard try !isJournaled(payment.attemptId) else { throw MethodError.Unknown(reason: Self.nodeIsOff) }
            let sats = PaykitBitcoin.msats(payment.amount).map(PaykitBitcoin.satsRoundedUp(msats:))
            guard sparkAlonePays(payment.endpoint, payload: payment.payload, sats: sats, plan: rails.stagedPlan(for: payment)) else {
                throw MethodError.NotSubmitted(reason: Self.nodeIsOff)
            }
        }
        if payment.endpoint == PaykitUsdt.identifier {
            return try await payUsdt(payment)
        }
        guard let rail = Self.rail(of: payment.endpoint), let msats = PaykitBitcoin.msats(payment.amount) else {
            throw MethodError.NotSubmitted(reason: "unsupported endpoint")
        }
        // The plan holds only for the payment it was made for, on its rail and at its amount. Another payment, or the reviewed
        // request's at another amount, such as changed terms, sends nothing.
        let staged = rails.stagedPlan(for: payment).flatMap { $0.covers(rail) ? $0 : nil }
        let isReviewedAmount = staged?.amountSats == PaykitBitcoin.satsRoundedUp(msats: msats)
        if let staged, !isReviewedAmount, staged.paysFor != nil, staged.reviewedReference == payment.paymentReference {
            throw MethodError.NotSubmitted(reason: "amount differs from the review")
        }
        let plan = isReviewedAmount ? staged : nil
        // Paykit holds a payment the user makes to what its review showed, but not one under an Allowance: details the payee
        // changed since they were looked up get nothing.
        if let plan, plan.allowance != nil,
           plan.destination?.endpoint != payment.endpoint || plan.destination?.payload != payment.payload
        {
            throw MethodError.NotSubmitted(reason: "the payee's details changed")
        }
        if let plan, plan.isSavingsOnly, rail != .onchain || plan.viaSpending {
            throw MethodError.NotSubmitted(reason: "not a savings payment")
        }
        if let plan, plan.sendMax, plan.paysFor != nil {
            throw MethodError.NotSubmitted(reason: "a request's amount is fixed")
        }
        var fresh = PaykitMethodAttempt(
            attemptId: payment.attemptId, endpoint: payment.endpoint, payload: payment.payload, amountValue: payment.amount.value,
            rail: rail, createdAtMs: now(), satsPerVbyte: plan?.satsPerVbyte, viaSpending: rail == .onchain && plan?.viaSpending == true,
            spendingFeeCapSats: plan?.spendingFeeCapSats, swapProvider: plan?.swapProvider, savingsFeeCapSats: plan?.savingsFeeCapSats
        )
        fresh.note = plan?.note.flatMap { $0.isEmpty ? nil : $0 }
        fresh.paysFor = plan?.paysFor
        fresh.payee = payment.payee
        fresh.payer = payment.payer
        fresh.allowance = plan?.allowance
        fresh.lightningFeeCapMsats = plan?.lightningFeeCapMsats
        fresh.coins = plan?.coins?.map { OnchainSendInput(txid: $0.txid, vout: $0.vout) }
        fresh.sendMax = plan?.sendMax
        fresh.tags = plan?.tags
        fresh.signedTransaction = plan?.signedTransaction
        fresh.isOnchainSendAsked = rail == .onchain ? false : nil
        let begun = try begin(fresh)
        guard begun.isNew else { return nil }
        // Only the user, or an allowance the user set, chooses a payment, so one nobody chose is not made.
        guard let plan, rails.began(plan, attemptId: fresh.attemptId) else {
            return try markFailed(begun.attempt, reason: Self.needsTheUser)
        }
        let bolt11 = payment.endpoint == PaykitBitcoin.lightningLnurl ? plan.lnurlInvoice : payment.payload
        return try await whilePayable(plan.request) {
            switch rail {
            case .lightning: try await payLightning(begun.attempt, bolt11: bolt11, msats: msats, sparkOnly: !isNodeOn)
            // An address gets whole sats: the reviewed ones, which are the payment's amount rounded up.
            case .onchain: try await payOnchain(begun.attempt, sats: plan.amountSats)
            case .usdt: throw MethodError.NotSubmitted(reason: "unsupported endpoint")
            }
        }
    }

    /// Saves the attempt while the wallet is open. The staged plan counts as begun only after that: a payment whose attempt
    /// isn't saved sends nothing, so it mustn't read as one that may have gone out.
    private func begin(_ fresh: PaykitMethodAttempt) throws -> (attempt: PaykitMethodAttempt, isNew: Bool) {
        do {
            return try journal.begin(fresh, isWalletOpen: isWalletOpen)
        } catch {
            throw MethodError.NotSubmitted(
                reason: PaykitRailCancellation.stoppedBeforeDispatch(error) ? "cancelled" : "journal unavailable"
            )
        }
    }

    /// Runs a payment that is handed over only while `request` can be paid and the wallet is open.
    private func whilePayable(_ request: PaykitReviewedRequest?, _ pay: () async throws -> MethodOutcome) async throws -> MethodOutcome {
        try await PaykitRailCancellation.$isWalletOpen.withValue(isWalletOpen) {
            try await PaykitRailCancellation.$request.withValue(request, operation: pay)
        }
    }

    private func payLightning(
        _ attempt: PaykitMethodAttempt, bolt11: String?, msats: UInt64, sparkOnly: Bool
    ) async throws -> MethodOutcome {
        try failIfCancelled(attempt)
        guard let bolt11 else { return try markFailed(attempt, reason: "no invoice of the LNURL") }
        guard let paymentHash = rails.paymentHash(bolt11: bolt11) else {
            return try markFailed(attempt, reason: PaykitPaymentRefusal.invoiceInvalid.rawValue)
        }
        // An earlier attempt at the invoice that failed meanwhile no longer keeps it from being paid.
        for earlier in (try? journal.attempts()) ?? []
            where earlier.attemptId != attempt.attemptId && earlier.state == .submitting
            && PaykitMethodJournal.isSameHash(earlier.paymentHash, paymentHash)
        {
            _ = try? await lookUp(earlier.attemptId)
        }
        try failIfCancelled(attempt)
        // Listens before the send, so news of an end that comes during it isn't missed.
        let news = PaykitPaymentNewsWait(rails.paymentEnds, paymentHash: paymentHash)
        // Unreadable, it leaves a failure on Spark unattributed, so it never fails the attempt.
        let sparkAttemptsBefore = await rails.sparkAttempts(paymentHash: paymentHash)
        try failIfCancelled(attempt)
        let begun: PaykitMethodAttempt?
        do {
            begun = try journal.beginLightningSend(
                attempt.attemptId, bolt11: bolt11, paymentHash: paymentHash, sparkAttemptsBefore: sparkAttemptsBefore,
                sparkNumberBefore: SparkSendAttempts.latestNumber(paymentHash: paymentHash)
            )
        } catch let PaykitRailError.notSent(reason) {
            return try markFailed(attempt, reason: reason)
        } catch {
            throw MethodError.Unknown(reason: "journal unavailable")
        }
        // A lookup that found nothing sent may have closed the attempt meanwhile, or a reset removed it; then nothing goes out.
        guard begun?.state == .submitting else { return .failed }
        do {
            try await rails.payLightning(
                bolt11: bolt11, amountMsats: msats, maxFeeMsats: attempt.lightningFeeCapMsats, attemptId: attempt.attemptId,
                tags: attempt.tags ?? [], sparkOnly: sparkOnly
            ) { [journal, rails] rail in
                // Read here, where no earlier send of the invoice can still end before this one goes out, so its failure is
                // never taken for this one's.
                let nodeRecordMsBefore = rail == .ldk ? rails.nodeRecordMs(paymentHash: paymentHash) : nil
                try journal.admitLightningSend(attempt.attemptId, on: rail, nodeRecordMsBefore: nodeRecordMsBefore)
            }
        } catch let PaykitRailError.notSent(reason) {
            // Nothing went out, so this attempt gives up its place, in the same save that fails it, and an earlier
            // sender's failure stays its own.
            let reason = attempt.allowance == nil && reason == Self.balanceTooLow ? "lightning send refused" : reason
            try failIfCancelled(attempt, reason: reason, with: Self.giveUpLightningPlace)
            return try markFailed(attempt, reason: reason, with: Self.giveUpLightningPlace)
        } catch {
            throw MethodError.Unknown(reason: "lightning send unanswered")
        }
        // From here the node's record is this send's. Best effort: unsaved, a failure counts only once the record changed.
        _ = try? save(attempt.attemptId) { $0.nodeRecordMsBefore = 0 }
        let deadline = ContinuousClock.now + Self.lightningWait
        while ContinuousClock.now < deadline {
            // A closing wallet ends the wait: the payment stays pending, never failed, and its outcome is read once the
            // wallet opens again, so nothing pays twice.
            guard !Task.isCancelled, !PaykitPaymentWaits.isClosing else { return .pending }
            if let outcome = try? await lookUp(attempt.attemptId, ownPays: 1), outcome != .pending {
                return outcome
            }
            do {
                try await news.next(orAfter: min(Self.lightningPoll, deadline - ContinuousClock.now))
            } catch {
                return .pending
            }
        }
        return .pending
    }

    private func payOnchain(_ attempt: PaykitMethodAttempt, sats: UInt64) async throws -> MethodOutcome {
        try failIfCancelled(attempt)
        guard PaykitBitcoin.isAddress(attempt.payload, of: attempt.endpoint) else { return try markFailed(attempt, reason: "invalid address") }
        if let signed = attempt.signedTransaction, !signed.pays(attempt.payload, sats: sats) {
            return try markFailed(attempt, reason: Self.signedForAnother)
        }
        // Each source needs the fee cap the user reviewed, so a send never goes out without one.
        let isReviewed = attempt.signedTransaction != nil || (attempt.viaSpending
            ? attempt.spendingFeeCapSats != nil
            : attempt.satsPerVbyte != nil && attempt.savingsFeeCapSats != nil)
        guard isReviewed else { return try markFailed(attempt, reason: Self.needsTheUser) }
        // The proof of an on-chain payment names the address it paid, so a payee credits one request or period by it. An
        // invoice needs no such check, as a rail never pays one twice.
        if attempt.paysFor != nil {
            do {
                // The journal also knows a send still in doubt, the history also one from before a restore.
                var isPaid = try journal.hasPaidAddress(of: attempt)
                if !isPaid {
                    isPaid = try await rails.hasPaid(address: attempt.payload)
                }
                guard !isPaid else { return try markFailed(attempt, reason: PaykitPaymentRefusal.addressAlreadyPaid.rawValue) }
            } catch let error as MethodError {
                throw error
            } catch {
                try failIfCancelled(attempt, error: error)
                return try markFailed(attempt, reason: "payment history unavailable")
            }
        }
        guard attempt.coins?.isEmpty != true else { return try markFailed(attempt, reason: "no coins picked") }
        let asked = try save(attempt.attemptId) {
            guard $0.state == .submitting else { return }
            $0.isOnchainSendAsked = true
        }
        // One that ended meanwhile, or went with a reset, sends nothing any more.
        guard asked?.state == .submitting else { return try markFailed(attempt, reason: "ended before it was sent") }
        let txid: String
        do {
            if let signed = attempt.signedTransaction {
                txid = try await rails.sendSigned(signed, address: attempt.payload, sats: sats, attemptId: attempt.attemptId)
            } else {
                txid = try await rails.sendOnchain(
                    address: attempt.payload, sats: sats, satsPerVbyte: attempt.satsPerVbyte ?? 0, viaSpending: attempt.viaSpending,
                    swapProvider: attempt.swapProvider, maxFeeSats: attempt.viaSpending ? attempt.spendingFeeCapSats : attempt.savingsFeeCapSats,
                    attemptId: attempt.attemptId, savings: PaykitSavingsChoice(coins: attempt.coins, sendMax: attempt.sendMax == true),
                    tags: attempt.tags ?? []
                )
            }
        } catch let PaykitRailError.notSent(reason) {
            // Nothing went out, such as a swap quote the cancellation stopped.
            try failIfCancelled(attempt, reason: reason)
            return try markFailed(attempt, reason: reason)
        } catch is PaykitRailInDoubt {
            // A send under way, such as a swap's paid hold invoice or a Spark withdrawal without its txid yet: a lookup
            // settles it.
            return .pending
        } catch {
            throw MethodError.Unknown(reason: "on-chain send unanswered")
        }
        // The transaction went out, so a journal that can't record it leaves the attempt pending, never an error.
        let paid = try? save(attempt.attemptId) {
            $0.txid = txid
            $0.state = .paid
        }
        return paid.map(Self.paidOutcome) ?? .pending
    }

    private func payUsdt(_ payment: MethodPayment) async throws -> MethodOutcome? {
        guard let units = PaykitUsdt.units(payment.amount) else { throw MethodError.NotSubmitted(reason: "unsupported amount") }
        // Without the two identities no proof could be signed for a payment already sent.
        guard let payer = PaykitUsdt.pubkyId(payment.payer), let payee = PaykitUsdt.pubkyId(payment.payee) else {
            throw MethodError.NotSubmitted(reason: "unsupported identity")
        }
        // The user may have turned USDT off since the request was reviewed; a fresh attempt is then neither saved nor sent.
        // A retry of one already journaled may have sent while USDT was on, so its record answers it.
        guard usdt.isTurnedOn() else {
            guard try isJournaled(payment.attemptId) else { throw MethodError.NotSubmitted(reason: "usdt is off") }
            return nil
        }
        let plan = rails.stagedPlan(for: payment).flatMap { $0.usdtUnits == units ? $0 : nil }
        var fresh = PaykitMethodAttempt(
            attemptId: payment.attemptId, endpoint: payment.endpoint, payload: payment.payload, amountValue: payment.amount.value,
            rail: .usdt, createdAtMs: now(), usdtFeeCap: plan?.usdtFeeCap, reviewedUsdtQuoteId: plan?.usdtQuoteId, usdtPayer: payer,
            usdtPayee: payee
        )
        fresh.paysFor = plan?.paysFor
        fresh.payee = payment.payee
        fresh.payer = payment.payer
        let begun = try begin(fresh)
        guard begun.isNew else { return nil }
        // Only the user approves a USDT fee, so a payment nobody reviewed is not made.
        guard let plan, let feeCap = plan.usdtFeeCap, rails.began(plan, attemptId: fresh.attemptId) else {
            return try markFailed(begun.attempt, reason: Self.needsTheUser)
        }
        return try await whilePayable(plan.request) {
            try await sendUsdt(begun.attempt, units: units, feeCap: feeCap)
        }
    }

    private func sendUsdt(_ attempt: PaykitMethodAttempt, units: UInt64, feeCap: UInt64) async throws -> MethodOutcome {
        try failIfCancelled(attempt)
        guard let address = PaykitUsdt.address(payload: attempt.payload) else { return try markFailed(attempt, reason: "invalid address") }
        let quote: UsdtQuote
        do {
            if let reviewed = attempt.reviewedUsdtQuoteId {
                guard let known = await usdt.quoted(reviewed) else { return try markFailed(attempt, reason: "quote unavailable") }
                quote = known
            } else {
                quote = try await usdt.quote(recipient: address, units: units)
            }
        } catch {
            try failIfCancelled(attempt, error: error)
            return try markFailed(attempt, reason: "quote unavailable")
        }
        try failIfCancelled(attempt)
        guard quote.maximumFee <= feeCap else { return try markFailed(attempt, reason: "fee above the approved cap") }
        guard quote.amount == units, quote.destination == .arbitrum, quote.recipient.lowercased() == address,
              quote.expiresAt > now() / 1000
        else {
            return try markFailed(attempt, reason: "quote does not match")
        }
        // A lookup that found nothing sent may have closed the attempt meanwhile; then nothing goes out.
        // Recorded only on an attempt still submitting, in the same update that checks it, so a closed one keeps no quote.
        let quoted = try save(attempt.attemptId) {
            if $0.state == .submitting {
                $0.usdtQuoteId = quote.id
            }
        }
        guard quoted?.state == .submitting else { return .failed }
        do {
            try await usdt.send(quote)
        } catch let PaykitRailError.notSent(reason) {
            try failIfCancelled(attempt, reason: reason)
            return try markFailed(attempt, reason: reason)
        } catch {
            throw MethodError.Unknown(reason: "usdt send unanswered")
        }
        return .pending
    }

    private func isJournaled(_ attemptId: String) throws -> Bool {
        do {
            return try journal.attempt(attemptId) != nil
        } catch {
            throw MethodError.Unknown(reason: "journal unavailable")
        }
    }

    private static func giveUpLightningPlace(_ attempt: inout PaykitMethodAttempt) {
        attempt.lightningSendOrder = nil
    }

    /// Nothing went out yet, so a cancelled payment fails its attempt as every other abort before sending does, and says so.
    /// A step that ended in `CancellationError`, or a rail that sent nothing because it was cancelled, counts as cancelled,
    /// as a wallet wipe stops one without cancelling the task, and so does one whose wallet closed. A request that can't be
    /// paid any more ends its payment the same way.
    private func failIfCancelled(
        _ attempt: PaykitMethodAttempt, error: Error? = nil, reason: String? = nil,
        with change: (inout PaykitMethodAttempt) -> Void = { _ in }
    ) throws {
        let isCancelled = Task.isCancelled || !isWalletOpen()
        let refusal = isCancelled ? nil : PaykitRailCancellation.request?.refusal
        guard isCancelled || refusal != nil || error is CancellationError || reason == "cancelled" else { return }
        let why = refusal?.rawValue ?? "cancelled"
        _ = try markFailed(attempt, reason: why, with: change)
        throw MethodError.NotSubmitted(reason: why)
    }

    private func usdtOutcome(of attempt: PaykitMethodAttempt, since mark: PayingMark?) async throws -> MethodOutcome? {
        guard let quoteId = attempt.usdtQuoteId else {
            // Nothing is sent before the quote is saved, so once `pay` stopped without one nothing went out.
            return try neverSent(attempt, since: mark)
        }
        let transfer: UsdtTransfer?
        do {
            transfer = try await usdt.transfer(id: quoteId)
        } catch {
            return .pending
        }
        guard let transfer else { return try neverSent(attempt, since: mark) }
        switch transfer.status {
        case .failed, .replaced, .bridgeRefunded:
            return try lookupFailed(attempt, reason: "usdt transfer failed", since: mark)
        case .pending, .bridging, .bridgeNeedsAttention, .bridgeFailed:
            return .pending
        case .confirmed:
            guard let payer = attempt.usdtPayer, let payee = attempt.usdtPayee,
                  let proof = try? await usdt.proof(transferId: quoteId, binding: PaykitUsdt.binding(payer: payer, payee: payee))
            else { return .pending }
            let paid = try save(attempt.attemptId) {
                $0.usdtProof = PaykitUsdt.Proof(proof)
                $0.paidAtMs = transfer.timestamp * 1000
                $0.state = .paid
            }
            return paid.map(Self.paidOutcome)
        }
    }

    private func beginPaying(_ attemptId: String) {
        lock.withLock {
            paying[attemptId, default: 0] += 1
            payingChanges[attemptId, default: 0] += 1
        }
    }

    private func endPaying(_ attemptId: String) {
        lock.withLock {
            paying[attemptId, default: 1] -= 1
            if paying[attemptId] == 0 {
                paying[attemptId] = nil
            }
            payingChanges[attemptId, default: 0] += 1
        }
    }

    /// The mark of `attemptId`'s `pay` calls now, or nil while any but the caller's own `ownPays` run.
    private func payingMark(_ attemptId: String, ownPays: Int) -> PayingMark? {
        lock.withLock {
            guard paying[attemptId, default: 0] == ownPays else { return nil }
            return PayingMark(ownPays: ownPays, changes: payingChanges[attemptId, default: 0])
        }
    }

    /// Fails an attempt from a lookup, only when no other `pay` of it ran here from the lookup's start until now: one
    /// that did may have sent after the rail was read. Nor once the node stopped meanwhile, as then nothing is judged.
    /// Otherwise the attempt stays pending.
    private func lookupFailed(
        _ attempt: PaykitMethodAttempt, reason: String, since mark: PayingMark?,
        with change: (inout PaykitMethodAttempt) -> Void = { _ in }
    ) throws -> MethodOutcome {
        guard rails.isNodeRunning(), let mark, payingMark(attempt.attemptId, ownPays: mark.ownPays) == mark else { return .pending }
        return try markFailed(attempt, reason: reason, with: change)
    }

    /// Fails an attempt that sent nothing, under the same rule as `lookupFailed`.
    private func neverSent(_ attempt: PaykitMethodAttempt, since mark: PayingMark?) throws -> MethodOutcome {
        try lookupFailed(attempt, reason: "never sent", since: mark, with: Self.giveUpLightningPlace)
    }

    func payment(attemptId: String) async throws -> MethodOutcome? {
        guard rails.isNodeRunning() else { return try await paymentWithoutNode(attemptId) }
        return try await lookUp(attemptId)
    }

    /// Without the node: how an attempt the journal holds as ended did, and an open one that Spark shows paid. Unknown for
    /// every other, also one the journal lacks: nil or Failed would let Paykit pay it again.
    private func paymentWithoutNode(_ attemptId: String) async throws -> MethodOutcome {
        let attempt: PaykitMethodAttempt?
        do {
            attempt = try journal.attempt(attemptId)
        } catch {
            throw MethodError.Unknown(reason: "journal unavailable")
        }
        if let attempt, attempt.state != .submitting || attempt.lightningSentOn == .spark,
           let outcome = try await lookUp(attemptId), outcome != .pending
        {
            return outcome
        }
        guard lock.withLock({ paying[attemptId] != nil }) else { throw MethodError.Unknown(reason: Self.nodeIsOff) }
        return .pending
    }

    /// Looks up the attempts still open whenever `lookups` tells to, so the journal learns how each ended also when Paykit doesn't ask.
    func followOpenAttempts(_ lookups: PaykitAttemptLookups = .shared) async {
        // One that can't be looked up now stays open.
        async let recentEnd: Void = lookups.runRecent(
            recent: { try? journal.recentUsdt(at: now()).filter { $0.state == .submitting }.map(\.attemptId) },
            lookUp: { _ = try? await payment(attemptId: $0) }
        )
        // On its own, as a USDT server that doesn't answer holds up the others.
        async let usdtEnd: Void = lookups.run(
            open: { openAttempts { $0.rail == .usdt } }, lookUp: { _ = try? await payment(attemptId: $0) }
        )
        await lookups.run(open: { openAttempts { $0.rail != .usdt } }, lookUp: { _ = try? await payment(attemptId: $0) })
        await recentEnd
        await usdtEnd
    }

    private func openAttempts(where isIncluded: (PaykitMethodAttempt) -> Bool) -> [String] {
        ((try? journal.attempts()) ?? []).filter { $0.state == .submitting && isIncluded($0) }.map(\.attemptId)
    }

    /// The attempt's outcome. Nil lets Paykit have it paid again, so that is the answer only when the journal has no such attempt and
    /// no `pay` of it runs or ran since the lookup began. Every lookup marks the attempt's `pay` calls first, then
    /// reads the attempt, then asks its rail, so a `pay` that saved, sent and ended after the read still changes the mark
    /// the lookup compares before it concludes Failed or NeverSent. `ownPays` counts the caller's own running `pay`.
    private func lookUp(_ attemptId: String, ownPays: Int = 0) async throws -> MethodOutcome? {
        let mark = payingMark(attemptId, ownPays: ownPays)
        let attempt: PaykitMethodAttempt?
        do {
            attempt = try journal.attempt(attemptId)
        } catch {
            throw MethodError.Unknown(reason: "journal unavailable")
        }
        await afterLookupRead?()
        guard let attempt else {
            guard let mark, payingMark(attemptId, ownPays: ownPays) == mark else { return .pending }
            return nil
        }
        return try await outcome(of: attempt, since: mark) ?? .pending
    }

    /// A lookup inside `pay`: a journal that can't be read again, or no longer holds the attempt, answers Pending rather
    /// than anything read before the pay.
    private func lookUpAfterPay(_ attemptId: String) async -> MethodOutcome {
        await (try? lookUp(attemptId)) ?? .pending
    }

    /// The attempt's outcome from the journal copy `lookUp` read, refreshed from its rail while it is open. While another
    /// `pay` of it runs the rail is not asked at all: the attempt is Pending until that pay ends.
    private func outcome(of attempt: PaykitMethodAttempt, since mark: PayingMark?) async throws -> MethodOutcome? {
        switch attempt.state {
        case .paid: return Self.paidOutcome(attempt)
        case .failed: return .failed
        case .submitting: break
        }
        // Checked again right before the rail is asked: a pay that began since the mark, even after the journal read, stops it.
        guard let mark, payingMark(attempt.attemptId, ownPays: mark.ownPays) == mark else { return .pending }
        switch attempt.rail {
        case .usdt:
            return try await usdtOutcome(of: attempt, since: mark)
        case .lightning:
            // The hash is saved before anything is submitted, and the rail's admission right before that, so an attempt
            // without either sent nothing, whatever the rail shows of an earlier payment of the invoice.
            guard let paymentHash = attempt.paymentHash, attempt.awaitsLightningAdmission != true else {
                return try neverSent(attempt, since: mark)
            }
            let payment: PaykitRailPayment?
            do {
                if rails.isNodeRunning() {
                    payment = try await rails.lightningPayment(paymentHash: paymentHash)
                } else {
                    // Without the node only a payment Spark shows paid is judged.
                    guard attempt.lightningSentOn == .spark else { return .pending }
                    payment = try await rails.sparkPayment(paymentHash: paymentHash)
                    guard payment?.status == .succeeded else { return .pending }
                }
            } catch {
                return .pending
            }
            switch payment?.status {
            case .pending:
                return .pending
            case .failed, nil:
                // The attempt is over only when it sent the invoice last and the rail its send went out on shows that this
                // send paid nothing. Unknown stays pending.
                guard (try? journal.isLatestLightningSender(attempt)) == true, await rails.isLightningSendOver(attempt) else { return .pending }
                let isNodes = attempt.lightningSentOn == .ldk
                let why = isNodes ? await PaykitPaymentRefusal(rails.lightningFailureReason(paymentHash: paymentHash)) : nil
                return try lookupFailed(attempt, reason: why?.rawValue ?? "lightning payment failed", since: mark)
            case .succeeded:
                switch try? journal.payer(ofInvoiceSentBy: attempt) {
                case .thisAttempt: break
                case .anotherAttempt:
                    return try lookupFailed(attempt, reason: PaykitPaymentRefusal.invoiceAlreadyPaid.rawValue, since: mark)
                case .undecided, nil: return .pending
                }
                guard let preimage = payment?.preimage else { return .pending }
                // A preimage of another hash proves nothing to the payee, so it is neither kept nor sent.
                guard PaykitMethodJournal.isSameHash(PaykitBitcoin.Proof.lightning(preimage: preimage).settlementId?.hex, paymentHash) else {
                    Logger.warn("The preimage of '\(paymentHash)' doesn't match it, so the payment stays open", context: "PaykitPaymentMethod")
                    return .pending
                }
                let paid = try save(attempt.attemptId) {
                    $0.preimage = preimage
                    $0.paidAtMs = payment?.timestampMs
                    $0.state = .paid
                }
                return paid.map(Self.paidOutcome)
            }
        case .onchain:
            // Its rail has no record of a send it was never asked for, which alone proves nothing.
            guard attempt.isOnchainSendAsked != false else { return try neverSent(attempt, since: mark) }
            switch try? await rails.onchainSend(attemptId: attempt.attemptId) {
            case let .sent(txid):
                let paid = try save(attempt.attemptId) {
                    $0.txid = txid
                    $0.state = .paid
                }
                return paid.map(Self.paidOutcome)
            case .failed:
                return try lookupFailed(attempt, reason: "on-chain send failed", since: mark)
            case .unsent:
                return try neverSent(attempt, since: mark)
            case .pending, nil:
                return .pending
            }
        }
    }

    func allowanceHistory(payer _: Data) async throws -> [MethodHandoff]? {
        // The journal covers this device only, never the whole account.
        nil
    }

    // MARK: Payee side

    func verify(proof: MethodProof) async throws -> UInt64? {
        if proof.endpoint == PaykitUsdt.identifier {
            return try await verifyUsdt(proof)
        }
        // Any payment would cover an amount of 0, so none shows that it was paid.
        guard let parsed = PaykitBitcoin.Proof(json: proof.proofJson), parsed.isForEndpoint(proof.endpoint),
              let rail = Self.rail(of: proof.endpoint), let msats = PaykitBitcoin.msats(proof.amount), msats > 0
        else { return nil }
        switch (rail, parsed) {
        case (.lightning, .lightning):
            // Every node that forwards a payment learns its preimage, so it shows who paid only for an invoice this payer was
            // given. Bitkit offers no LNURL. The preimage doesn't prove the amount, which the received payment must cover.
            guard proof.endpoint == PaykitBitcoin.lightningBolt11, let invoice = proof.payload, let hash = parsed.settlementId?.hex,
                  rails.paymentHash(bolt11: invoice)?.lowercased() == hash
            else { return nil }
            let receivedAtMs = try await Self.answered { try await self.rails.receivedLightning(paymentHash: hash, msats: msats) }
            if receivedAtMs != nil {
                noteVerified(proof, [hash])
            }
            return receivedAtMs
        case let (.onchain, .onchain(script, _)):
            // Without the address the request named, nothing ties the payment to the payer: a peer could present a
            // stranger's payment to an address of ours. It stays unproven, and Paykit asks again after each receive.
            guard let address = proof.payload, PaykitBitcoin.script(ofAddress: address) == script else { return nil }
            let received = try await Self.answered {
                try await self.rails.receivedOnchain(address: address, sats: PaykitBitcoin.satsRoundedUp(msats: msats))
            }
            guard let received else {
                // The proof can be here before the wallet's next look at the chain
                if proof.paidFor != .unrequested {
                    rails.lookForOnchain(address: address, attemptId: proof.attemptId, isWalletOpen: isWalletOpen)
                }
                return nil
            }
            noteVerified(proof, received.txids)
            return received.confirmedAtMs
        default:
            return nil
        }
    }

    /// For the receipt, which only a payment for a request gets.
    private func noteVerified(_ proof: MethodProof, _ payments: [String]) {
        guard proof.paidFor != .unrequested else { return }
        onVerified(proof.attemptId, payments)
    }

    /// A read that fails is no answer, so it is thrown rather than read as a payment that isn't there. Paykit asks again.
    private static func answered<T>(_ body: () async throws -> T) async throws -> T {
        do {
            return try await body()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw MethodError.Unknown(reason: "received payments unavailable")
        }
    }

    private func verifyUsdt(_ proof: MethodProof) async throws -> UInt64? {
        guard let parsed = PaykitUsdt.Proof(json: proof.proofJson), let units = PaykitUsdt.units(proof.amount),
              let payer = PaykitUsdt.pubkyId(proof.payer), let payee = PaykitUsdt.pubkyId(proof.payee)
        else { return nil }
        let own = try await Self.answered { try await self.usdt.ownAddress().lowercased() }
        if let payload = proof.payload, PaykitUsdt.address(payload: payload) != own {
            return nil
        }
        let binding = PaykitUsdt.binding(payer: payer, payee: payee)
        let verified: UsdtVerifiedPayment? = try await Self.answered {
            do {
                return try await self.usdt.verify(binding: binding, proof: parsed.core)
            } catch UsdtError.InvalidPaymentProof {
                return nil
            }
        }
        guard let verified, verified.recipient.lowercased() == own else { return nil }
        // Before anyone is told of it, as it would show with this request. Paykit asks again while this can't be read.
        let recordedBefore = try await Self.answered { try usdtRecordedBefore() }
        guard !recordedBefore.contains(String(decoding: parsed.settlementId, as: UTF8.self)) else { return nil }
        let receivedAtMs = verified.timestamp * 1000
        let transfer = verified.transferId.lowercased()
        let attemptId = proof.paidFor == .unrequested ? nil : proof.attemptId
        onUsdtReceived(attemptId, proof, PaykitUsdtReceived(transfer: transfer, units: verified.amount, receivedAtMs: receivedAtMs))
        // A request may be paid more than it asks for. Without one the payer states the amount, which Paykit records as the
        // amount paid, so the transfer must be exactly that. No transfer shows that 0 was paid.
        guard units > 0, proof.paidFor == .unrequested ? verified.amount == units : verified.amount >= units else { return nil }
        noteVerified(proof, [transfer])
        return receivedAtMs
    }

    /// Whether `sender` made a payment without a request that `verify` confirmed. For USDT it did so only with the sending
    /// account's signature over the payer's identity, so nobody else paid it. No other endpoint shows who paid.
    func paidBy(proof: MethodProof, sender: Data) async throws -> Bool {
        guard proof.endpoint == PaykitUsdt.identifier else { throw MethodError.Unknown(reason: "payer not shown") }
        return proof.payer == sender
    }

    func settlementId(endpoint: String, proofJson: Data) throws -> Data? {
        PaykitWakePaymentMethod.settlementId(endpoint: endpoint, proofJson: proofJson)
    }

    // MARK: Helpers

    private static let needsTheUser = "needs the user"
    static let balanceTooLow = "balance too low"
    private static let nodeIsOff = "the node is off"
    private static let signedForAnother = "signed transaction pays something else"

    static func rail(of identifier: String) -> PaykitMethodAttempt.Rail? {
        if PaykitBitcoin.isLightning(identifier) {
            return .lightning
        }
        if PaykitBitcoin.isOnchain(identifier) {
            return .onchain
        }
        return nil
    }

    /// Lightning first, BOLT11 before LNURL, then on-chain in the wallet's order.
    private static func rank(_ identifier: String) -> Int {
        if identifier == PaykitUsdt.identifier {
            return 0
        }
        if identifier == PaykitBitcoin.lightningBolt11 {
            return 0
        }
        if identifier == PaykitBitcoin.lightningLnurl {
            return 1
        }
        return 2 + (PaykitBitcoin.onchainIdentifiers().firstIndex(of: identifier) ?? 9)
    }

    static func paidOutcome(_ attempt: PaykitMethodAttempt) -> MethodOutcome {
        if let proof = attempt.usdtProof {
            return .paid(proofJson: proof.json, paidAtMs: attempt.paidAtMs)
        }
        if let preimage = attempt.preimage {
            return .paid(proofJson: PaykitBitcoin.Proof.lightning(preimage: preimage).json, paidAtMs: attempt.paidAtMs)
        }
        // Only an address with a script was ever paid.
        if let txid = attempt.txid, let script = PaykitBitcoin.script(ofAddress: attempt.payload) {
            return .paid(proofJson: PaykitBitcoin.Proof.onchain(script: script, txid: txid).json, paidAtMs: attempt.paidAtMs)
        }
        return .pending
    }

    /// Fails an attempt that is still open. One that ended meanwhile keeps how it ended, and that is the answer.
    private func markFailed(
        _ attempt: PaykitMethodAttempt, reason: String, with change: (inout PaykitMethodAttempt) -> Void = { _ in }
    ) throws -> MethodOutcome {
        let saved = try save(attempt.attemptId) {
            guard $0.state == .submitting else { return }
            change(&$0)
            $0.state = .failed
            $0.failureReason = reason
        }
        if let saved, saved.state == .paid {
            return Self.paidOutcome(saved)
        }
        Logger.info("Paykit method attempt failed before sending: \(reason)", context: "PaykitPaymentMethod")
        return .failed
    }

    @discardableResult
    private func save(_ attemptId: String, _ change: (inout PaykitMethodAttempt) -> Void) throws -> PaykitMethodAttempt? {
        do {
            return try journal.update(attemptId, change)
        } catch {
            throw MethodError.Unknown(reason: "journal unavailable")
        }
    }
}

extension PaykitBitcoin {
    /// The output script of an address, in lowercase hex; nil when it isn't a bitcoin address.
    static func script(ofAddress address: String) -> String? {
        try? SparkExitAddress.scriptPubKey(address).hex
    }
}
