import Combine
import Foundation
import os
import Paykit

/// Whose wallet this is and whom that identity blocks.
protocol PaykitIdentityWallet: Sendable {
    /// The identity's public key.
    func identity() async throws -> Data
    /// The peers the user blocked, in this or another app, from the wallet's own copy: nothing asks the server.
    func blockedCounterparties() async throws -> [Data]
}

/// The wallet calls that read the one-time requests.
protocol PaykitRequestReading: Sendable {
    func requests() async throws -> OneTimeRequestList
    /// One of them as `requests` lists it, without a read of the others.
    func request(id: RequestId) async throws -> OneTimeRequest
}

extension PaykitRequestReading {
    /// The request as the wallet has it now, nil when it doesn't list it. What a payment goes by is read here, never from an answer kept
    /// for the screens. As by the list, it throws while Paykit hasn't listed all it holds.
    func requestNow(_ id: RequestId) async throws -> OneTimeRequest? {
        do {
            return try await request(id: id)
        } catch let WalletError.Permanent(failure) where failure.code() == "not_found" {
            return nil
        } catch let WalletError.RetryLater(failure) where ["records_not_listed", "scope_keys_awaited"].contains(failure.code()) {
            throw PaykitRequestsError.recordsNotListed
        } catch where PaykitWalletPause.isRefusal(error) {
            throw PaykitRequestsError.walletPaused
        }
    }
}

/// The `NativeWallet` calls the request flows make, so the mapping can run against a fake.
protocol PaykitRequestsWallet: PaykitIdentityWallet, PaykitRequestReading {
    func recurringRequests() async throws -> RecurringRequestList
    func payRequest(id: RequestId, options: PaymentOptions) async throws -> PaymentResult
    func payUnderAllowance(id: RequestId, allowance: Data, endpoint: String?) async throws -> PaymentResult
    func acceptSubscription(id: RequestId, options: AcceptOptions?) async throws -> SentMessage
    func payPeriod(id: RequestId, period: BillingPeriod, options: PaymentOptions) async throws -> PaymentResult
    func rejectRequest(id: RequestId, reason: String?) async throws -> String
    func cancelRequest(id: RequestId, reason: String?) async throws -> String
    func sendRequest(to: Data, draft: RequestDraft) async throws -> SentRequest
    /// Has the `sendRequest` under way answer that its request is kept, once its first try only waits for the server. It goes out with
    /// the next read of the feed.
    func stopWaitingForFirstTry()
    /// Ends the wait of the payment or Allowance call under way for the user's own Dispatch.
    func stopWaitingForDispatch()
    func appId() async throws -> Data
    func payeeActivity() async throws -> PayeeActivityList
    func cancelSentRequest(record: Data, reason: String?) async throws -> String
    func confirmPayment(record: Data, details: ReceiptDetails?) async throws -> String?
    func payments() async throws -> [PaymentEntry]
    func paymentOutcomes() async throws -> [PaymentOutcome]
    func acknowledgePaymentOutcome(outcome: PaymentOutcome) async throws
    func resumePayments() async throws -> [PaymentOutcome]
    func reconcile() async throws -> WalletReconciliation
    func messageDelivery(msgId: String) async throws -> MessageDelivery?
    /// As `messageDelivery`, once Paykit tried a message that it just kept, which it does right after the call that sends it.
    func messageDeliveryAfterTry(msgId: String) async throws -> MessageDelivery?
    func notices() async throws -> [WalletNotice]
    /// Reads the feed once.
    @discardableResult
    func catchUp() async throws -> PaykitFeedReadEnd
    /// Whether another phone took over, known without a request.
    func paused() async throws -> WalletPause?
}

extension PaykitRequestsWallet {
    /// The subscription as the wallet has it now. One alone takes Paykit as long as all of them, as it looks for its periods.
    func recurringRequestNow(_ id: RequestId) async throws -> RecurringRequest? {
        try await recurringRequests().listed().entries.first { $0.id == id }
    }
}

/// Where one read of the feed ended.
enum PaykitFeedReadEnd {
    /// At the end of the feed, with every record listed and everything this wallet kept sent.
    case complete
    /// The next read goes on.
    case more
    /// At the end of the feed, but a message in it waits for something it needs, so what it brings is missing until then.
    case deferred
    /// More waits, but reading on at once doesn't get to it, as behind an event that has to be handled first.
    case stopped
    /// Something else still waits, so what the wallet's records lack may yet come.
    case incomplete
    /// The account is gone for good, so no read shows anything more.
    case accountGone

    /// Whether it got to the end of the feed, also where something in it still waits.
    var isAtEnd: Bool {
        ![.more, .stopped, .accountGone].contains(self)
    }
}

extension NativeWallet: PaykitRequestsWallet {
    func catchUp() async throws -> PaykitFeedReadEnd {
        try await PaykitFeedReadEnd(PaykitWalletRequests.shared.reading(self) { onAnswer in
            try await readFeed(waitsForPause: false) { report in
                onAnswer(report)
                // Paykit is asked after the feed's next read or before a payment under an Allowance, as it would hold up one by hand.
                if report.leavesNothing {
                    PaykitPaymentResumes.shared.feedAnsweredApart()
                }
            }
        })
    }
}

extension WalletReceiveReport {
    /// Whether the read couldn't send all that Paykit kept from earlier calls, so what they were to change may still change.
    var keepsBatches: Bool {
        events.contains {
            if case .delivery(.keptBatchesWaiting) = $0.data {
                true
            } else {
                false
            }
        }
    }

    /// Whether it got to the end of the feed with every record listed and all that Paykit kept sent, so what this wallet did before
    /// shows. That needs none of the keys it may await, which can take days.
    var showsWhatWasDone: Bool {
        !more && !stopped && !accountGone && recordsUnlisted == nil && !keepsBatches
    }

    /// Whether a message in the feed waits for something it needs, also where `PaykitFeedReadEnd` names something else that waits.
    var hasDeferred: Bool {
        events.contains {
            if case .inbox(.protocolDeferred) = $0.data {
                true
            } else {
                false
            }
        }
    }

    /// Whether it got to the end of the feed with every record listed and no message left waiting, so Paykit can tell of more payments.
    var leavesNothing: Bool {
        !more && !stopped && recordsUnlisted == nil && !hasDeferred
    }

    /// Whether the server refused for good something that Paykit had kept. What it only dropped may have gone through.
    var hasRefusedKept: Bool {
        events.contains {
            if case .delivery(.batchRefused) = $0.data {
                true
            } else {
                false
            }
        }
    }
}

extension PaykitFeedReadEnd {
    init(_ report: WalletReceiveReport) {
        self = if report.accountGone {
            .accountGone
        } else if report.stopped {
            .stopped
        } else if report.more {
            .more
        } else if report.recordsUnlisted != nil || report.keepsBatches || report.scopeKeysAwaited {
            // Entries that a missing key holds back aren't in the records either. The key can come with the next read.
            .incomplete
        } else {
            report.hasDeferred ? .deferred : .complete
        }
    }
}

private extension PaymentOutcome {
    /// Whether Paykit can't tell how the payment did.
    var isUncertain: Bool {
        if case .uncertain = self {
            true
        } else {
            false
        }
    }
}

/// The orders this identity sent, kept by the host before Paykit sends them.
protocol PaykitSentRequestStoring: Sendable {
    func load() throws -> [PaykitSentRequest]
    func save(_ requests: [PaykitSentRequest]) throws
}

/// Payment syncs look requests up once or twice per payment, so what was decoded is kept until the file changes.
struct PaykitSentRequestFile: PaykitSentRequestStoring {
    /// What changes with every write of the file, as each makes a new one.
    private struct Stamp: Equatable {
        let number: Int
        let size: Int
        let changedAt: Date
    }

    private static let lock = NSLock()
    private nonisolated(unsafe) static var kept: [URL: (stamp: Stamp, requests: [PaykitSentRequest])] = [:]
    /// A load that began before a removal keeps nothing.
    private nonisolated(unsafe) static var removals = 0

    let url: URL
    var decode: @Sendable (Data) throws -> [PaykitSentRequest] = { try JSONDecoder().decode([PaykitSentRequest].self, from: $0) }

    static var live: PaykitSentRequestFile {
        PaykitSentRequestFile(url: Env.paykitStorage.appendingPathComponent("sent-requests.json"))
    }

    /// Drops what was decoded of every file, as for a store that was removed.
    static func removeKept() {
        lock.withLock {
            removals += 1
            kept = [:]
        }
    }

    func load() throws -> [PaykitSentRequest] {
        // Taken before the read, so a write during it is read the next time.
        let stamp = stamp()
        // The count is taken with the look-up, so no removal falls between the two.
        let (kept, removals) = Self.lock.withLock { (Self.kept[url], Self.removals) }
        if let stamp, let kept, kept.stamp == stamp {
            return kept.requests
        }
        Self.lock.withLock { Self.kept[url] = nil }
        do {
            let requests = try decode(Data(contentsOf: url))
            if let stamp {
                Self.lock.withLock {
                    guard Self.removals == removals else { return }
                    Self.kept[url] = (stamp, requests)
                }
            }
            return requests
        } catch CocoaError.fileReadNoSuchFile {
            return []
        }
    }

    private func stamp() -> Stamp? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let number = attributes[.systemFileNumber] as? Int, let size = attributes[.size] as? Int,
              let changedAt = attributes[.modificationDate] as? Date
        else { return nil }
        return Stamp(number: number, size: size, changedAt: changedAt)
    }

    func save(_ requests: [PaykitSentRequest]) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(requests).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}

/// What a payment outcome does in the app before Paykit is told it was handled: the payee's contact goes on the
/// payment's activity, and request screens reload.
protocol PaykitOutcomeEffects: Sendable {
    /// `isShown` when the screen that paid shows how it ended, so nothing else has to say it. `removals` are the
    /// `ToastWindowManager.paymentToastRemovals` from before Paykit was asked for the outcome. With another one since, the identity that
    /// paid has left, and nothing is said.
    func apply(
        _ outcome: PaymentOutcome, payment: PaymentEntry?, attempt: PaykitMethodAttempt?, isShown: Bool, removals: Int
    ) async throws
    /// Keeps, also across a restart, that `attempt` may have paid the request or Billing Period `id`: it began, and Paykit
    /// didn't answer how it ended.
    func keepUnanswered(_ attempt: PaykitMethodAttempt, for id: PaykitIncomingRequest.ID?) async throws
    /// Tells that `attempt`, made under an Allowance, paid `payee`, unless that was told before. `removals` are those from before the
    /// payment.
    func tellPaid(_ attempt: PaykitMethodAttempt, to payee: Data, removals: Int)
    /// Shows `attempt`, a Lightning payment whose end isn't known, as pending, unless the activity has it.
    func showOpen(_ attempt: PaykitMethodAttempt) async throws
}

/// What keeps a payment to a contact, made for no request, from going out now.
enum PaykitContactHold: Equatable {
    /// Another one is being made right now.
    case underWay
    /// Nothing tells how earlier ones ended, so another goes out only once the user agreed to pay beside them. It names none once one
    /// the user was asked about went through, or another identity would pay now: what was opened beside it is over then.
    case open(PaykitPayAgain)
    /// Whether there is an earlier one can't be read.
    case unknown
}

/// What the user is asked before paying a contact while earlier payments to it can still go through: the ones of `attemptIds`, from
/// `payer` to `payee`. It says nothing of any other one, and is never saved. Those stay known once `isAgreed` ended, as one that went
/// through since ends the payment opened beside it.
struct PaykitPayAgain: Equatable {
    let payer: Data
    let payee: Data
    var attemptIds: Set<String>
    var isAgreed = false

    func isBetweenSame(_ other: PaykitPayAgain) -> Bool {
        payer == other.payer && payee == other.payee
    }

    /// Whether the user agreed to pay beside every payment `now` names.
    func allows(_ now: PaykitPayAgain) -> Bool {
        isAgreed && isBetweenSame(now) && attemptIds.isSuperset(of: now.attemptIds)
    }
}

/// Nothing was paid, as earlier payments to the contact are open that the user didn't agree to pay beside, or as `PaykitContactHold.open`
/// says that the payment is over.
struct PaykitEarlierPaymentOpen: Error, Equatable {
    let again: PaykitPayAgain
}

enum PaykitRequestsError: LocalizedError {
    case walletUnavailable
    case invalidPublicKey
    case unknownRequest
    /// The payment names no destination the user reviewed.
    case unnamedDestination
    case requestUnavailable
    case requestExpired
    case contactCantReceive
    case noteTooLong
    case subscriptionTooLong
    /// Another phone goes on with the wallet.
    case walletPaused
    /// The wallet hasn't listed all it holds.
    case recordsNotListed

    var errorDescription: String? {
        switch self {
        case .walletUnavailable: t("contacts__error_unavailable")
        case .invalidPublicKey, .unknownRequest, .unnamedDestination: t("common__error")
        case .requestUnavailable: t("wallet__payment_request_unavailable")
        case .requestExpired: t("wallet__payment_request_expired")
        case .contactCantReceive: t("wallet__payment_request_recipient_unavailable")
        case .noteTooLong: t("wallet__payment_request_note_too_long")
        case .subscriptionTooLong: t("subscriptions__content_too_long")
        case .walletPaused: t("subscriptions__phone_paused_description")
        case .recordsNotListed: t("other__try_again")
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

private struct UnconfirmedCredit {
    let record: AnyHashable
    weak var wallet: AnyObject?
    let reconciliation: Int

    func isSame(as other: UnconfirmedCredit) -> Bool {
        record == other.record && wallet === other.wallet && reconciliation == other.reconciliation
    }
}

private struct Unloadable {
    weak var wallet: AnyObject?
    let count: UInt64
}

/// What was over when `wallet` last read the records of it, at `readAt`.
private struct Expired<ID: Hashable> {
    weak var wallet: AnyObject?
    var ids: Set<ID> = []
    var readAt = Date.distantPast

    /// Once `date` is before that read, the clock was ahead then and has been put right. They are dropped, so they don't count
    /// again once it passes that time.
    mutating func ids(in wallet: AnyObject, at date: Date) -> Set<ID> {
        if readAt > date {
            ids = []
        }
        return self.wallet === wallet ? ids : []
    }
}

/// `PaykitRequestsHost` on the open Paykit wallet.
final class PaykitWalletRequests: PaykitRequestsHost, @unchecked Sendable {
    static let shared = PaykitWalletRequests()

    /// Posted when a request or a payment changed, so screens that show them reload.
    static let changedNotification = Notification.Name("PaykitRequestsChanged")
    /// One publisher for all, as `PaykitWalletAllowances.eventPublisher`.
    static let changedPublisher: AnyPublisher<Void, Never> = NotificationCenter.default.publisher(for: changedNotification)
        .map { _ in }.receive(on: DispatchQueue.main).eraseToAnyPublisher()

    /// Posted when a contact's private list arrived, with the contact's key as its object.
    private static let listArrivedNotification = Notification.Name("PaykitContactListArrived")

    /// Why this wallet cancels a request paid without a proof, as the payer reads it. A text of the protocol, so not translated.
    static let paidOutsideReason = "Paid outside Paykit"
    /// How long a proof may take to follow the money before the request is cancelled at the payer.
    static let proofWait: TimeInterval = 60 * 60
    /// How long a receipt is asked for again. Paykit names it only while this wallet confirms its payment: a restored one
    /// does once it has synced, or never, so it isn't asked at each pass for good.
    static let receiptWait: TimeInterval = 10 * 60

    /// How long after a cancel its payer may still pay the subscription without having heard of it: by then the last payment list it
    /// got has run out. Paykit gives up on a message after as long.
    private static let unheardCancelLimit: TimeInterval = 30 * 24 * 60 * 60

    /// How old the last read of the feed may be when a payment starts.
    static let freshRead: TimeInterval = 5
    /// How often a payment under an Allowance has the feed read for it in a row, until its turn comes soon enough after that.
    static let maxAutomaticTries = 3
    /// Paykit's code for a server that gave no answer.
    private static let noAnswer = "transport_no_answer"
    private static let waitEnded = "wait_ended"
    /// How many reads in a row go for the end of the feed, so one that keeps growing doesn't hold a screen.
    static let maxFeedReads = 20

    /// The payer's Dispatch takes nothing from this wallet.
    static let notAdmittedCode = "dispatch_not_admitted"
    private static let cancelledCode = "cancelled"
    private static let expiredCode = "deadline_passed"
    /// Refusals of a request that is no longer available: canceled or declined, as on another device or at its payee, or one that
    /// Paykit has no more.
    static let unavailableCodes: Set = [cancelledCode, "rejected", "not_found"]
    /// Those of a request that has ended, which also one does that was paid or expired.
    private static let endedCodes = unavailableCodes.union(["already_paid", expiredCode])
    /// Paykit's codes for a credit it can't tell to be safe, which only a shop operator should confirm.
    private static let unconfirmedCreditCodes: Set = ["maybe_credited", "settlement_bucket_full"]

    private static let context = "PaykitWalletRequests"

    private let wallet: @Sendable () async -> PaykitRequestsWallet?
    private let orders: PaykitSentRequestStoring
    private let journal: PaykitMethodJournal
    private let ledger: PaykitOutcomeLedgerStoring
    private let plans: PaykitPaymentPlans
    private let effects: @Sendable () -> PaykitOutcomeEffects?
    /// Uploads a JPEG as a public file of the identity's, whose key comes second, and gives its link.
    private let uploadIcon: @Sendable (Data, String) async throws -> String
    private let automaticPayments: @Sendable () -> PaykitAutomaticPayments
    private let reminders: @Sendable (@escaping @Sendable () async -> [PaykitSubscription]?) async -> Void
    private let destinationWallet: @Sendable () async -> PaykitDestinationWallet?
    private let canPayWithoutRequest: @Sendable () -> Bool
    private let isSavedContact: @Sendable (String) async throws -> Bool
    private let lnurl: PaykitLnurlPay
    private let received: PaykitReceivedPayments
    private let walletBackup: PaykitWalletBackupStore
    private let openIdentity: @Sendable () -> String?
    private let shown: PaykitShownRequests
    /// Whether the open wallet's app was just enrolled and hasn't read its feed to the end yet.
    private let awaitsFirstRead: @Sendable () throws -> Bool
    private let feedWasRead: @Sendable (PaykitRequestsWallet) async throws -> Void
    /// Asks for a backup of Paykit's store and for a pass over what waits to be sent, for what this wallet did itself: its feed
    /// doesn't always tell.
    private let storeChanged: @Sendable () -> Void
    /// As `storeChanged` when the call can have left a message all the same. `isRepeated` when the feed makes it again.
    private let callFailed: @Sendable (_ error: Error, _ isRepeated: Bool) -> Void
    /// As `storeChanged` for a request that Paykit kept.
    private let requestKept: @Sendable () -> Void
    /// Has the notices of a payment that Paykit credited nothing for backed up.
    private let noticesStand: @Sendable ([WalletNotice]) -> Void
    private let locksReaders: @Sendable () -> PaykitLocksReaders
    private let resumes: PaykitPaymentResumes
    private let accountLoss: PaykitAccountLoss
    /// Tells that the server refused for good something that Paykit had kept.
    private let keptWasRefused: @Sendable () async -> Void
    /// Tells when a read of the feed began that shows what this wallet did before.
    private let wholeReadEnded: @Sendable (_ start: ContinuousClock.Instant) async -> Void
    private let namePayers: @Sendable () async -> Bool
    /// How long the user waits for Paykit's server before a payment while nothing comes from it.
    private let answerWait: PaykitAnswerWait
    private let dispatchWait: PaykitDispatchWait
    /// How long a payment under an Allowance waits in all for reads of the feed that are under way as its turn comes, and for what they have
    /// Paykit asked.
    private let readWait: Duration
    /// Before a warning that couldn't be written is tried again.
    private let warningPause: @Sendable () async -> Void
    private let now: @Sendable () -> Date
    private let lock = NSLock()
    private var outcomesTail: Task<Void, Error>?
    /// Payments, request sends and cancels under way, which a closing wallet waits for, so none writes its journals, outcomes
    /// or orders after a wipe.
    private let pendingOrders = PaykitPendingWork()
    /// Orders whose send hasn't returned yet: only the send sets their status, from its delivery, so the feed matching
    /// the payee's record meanwhile never reads them as requested before the payer's inbox has them.
    private var sendsInFlight: Set<UUID> = []
    /// Running payments of each request or Billing Period, and those a payment went out for that has not failed since.
    private var paymentsInFlight: [PaykitIncomingRequest.ID: Int] = [:]

    var needsWalletForPayment: Bool {
        lock.withLock {
            readToPay != nil || !acceptancesUnderWay.isEmpty || !contactsBeingPaid.isEmpty || !paymentsInFlight.isEmpty || !sendsInFlight.isEmpty
        }
    }

    private var paidRequests: Set<PaykitIncomingRequest.ID> = []
    /// What each of those attempts paid: Paykit's list may no longer have an attempt by the time it is told as failed.
    private var paidByAttempt: [String: PaykitIncomingRequest.ID] = [:]
    private var neverMade: Set<PaykitIncomingRequest.ID> = []
    /// How many subscriptions of each payee the user accepted that Paykit didn't answer for yet.
    private var acceptancesUnderWay: [Data: Int] = [:]
    /// The payment without a request that has no answer yet, or whose warning isn't kept yet, by the contact's identity. Paykit takes each
    /// one for a new payment.
    private var contactsBeingPaid: [Data: UUID] = [:]
    /// How many payments without a request each contact, by identity, got since the app started.
    private var contactPayments: [Data: Int] = [:]
    /// The payments under way whose own screen shows how they end, each with the attempt that pays it once that began.
    private var paymentsOnScreen: [UUID: OSAllocatedUnfairLock<String?>] = [:]
    /// The latest payment's view of each request or Billing Period, gone once no payment of it is prepared any more.
    private var reviewedRequests: [PaykitIncomingRequest.ID: () -> PaykitReviewedRequest?] = [:]
    /// Attempts that failed: the feed can learn it before `pay` returns the same attempt as still open.
    private var failedAttempts: Set<String> = []
    /// Attempts whose payer was told that they went through, so nothing Paykit says of them later is told again.
    private var attemptsToldPaid: Set<String> = []
    /// Requests the user ended whose end Paykit kept: their records call them open until a read that began after it showed what this
    /// wallet did.
    private var keptEnds: Set<RequestId> = []
    /// Those whose end went out or was refused by now, each with the `changes` of the reads as of then, until Paykit lists their
    /// records again.
    private var sentEnds: [RequestId: Int] = [:]
    /// Orders whose cancel Paykit kept, until such a read.
    private var keptCancels: Set<UUID> = []
    /// What the payment of each attempt is known by, from Paykit checking its proof until its receipt is kept.
    private var verifiedPayments: [String: [String]] = [:]
    /// When each receipt was first asked for again, by the record it is in.
    private var receiptsAskedAt: [Data: Date] = [:]
    /// The records Paykit couldn't say whether to credit, each as it read then, with the wallet that was asked.
    private var unconfirmedCredits: [Data: UnconfirmedCredit] = [:]
    /// The same for those Paykit credited nothing for, which every read asks for again.
    private var uncredited: [Data: UnconfirmedCredit] = [:]
    /// Only what was answered since the wallet last reconciled counts.
    private var reconciliations = 0
    /// The last read of the feed, by the feed itself or right before a payment.
    private var lastRead: FeedRead?
    /// The read of the feed that the user waits for, as before a payment by hand.
    private var readToPay: (wallet: AnyObject, end: Task<PaykitFeedReadEnd, Error>)?
    /// The wallet whose feed was read to its end since it opened, and when the last such read began.
    private weak var readWallet: AnyObject?
    private var readStart = ContinuousClock.now
    /// How many reads of a wallet's feed are under way.
    private var readsUnderWay: [ObjectIdentifier: Int] = [:]
    /// How many reads of the feed ever began, also those that failed.
    private var readsBegun = 0
    /// Who waits until none of a wallet's is under way.
    private var readWaits: [UUID: (wallet: ObjectIdentifier, end: AsyncStream<Void>.Continuation)] = [:]

    private struct FeedRead {
        weak var wallet: AnyObject?
        let end: PaykitFeedReadEnd
        let at: Date
        /// How often the app had come back as it began. Nil once a read after it failed, which may have missed something new.
        var returns: Int?
    }

    /// How often the app came back to the front or online.
    private var returns = 0

    private var lastRequests = PaykitLastListed<RequestId, OneTimeRequest>(id: \.id)
    private var lastSubscriptions = PaykitLastListed<RequestId, RecurringRequest>(id: \.id)
    private var expiredSubscriptions = Expired<PaykitSubscription.ID>(wallet: nil, ids: [])
    private var expiredOrders = Expired<UUID>(wallet: nil, ids: [])
    private var lastPayments: [PaymentEntry] = []
    /// The requests and periods that Paykit said may be paid only since the server lost the account, until something changes: news can
    /// show that another app of the user's paid one, or that the server lost the account once more.
    private var beforeLoss: (changes: Int, ids: Set<PaykitIncomingRequest.ID>) = (0, [])
    private let reads = PaykitWalletReads.shared
    /// The payments still to load that the last update of the history couldn't load.
    private var unloadable = Unloadable(wallet: nil, count: 0)
    /// Whether the sent requests changed since the screens were last told.
    private var areOrdersUntold = false

    /// The check for payments without a proof: under way, asked for again meanwhile, and still owed an answer.
    private var isCheckingReceived = false
    private var isReceivedCheckWanted = false
    private var isReceivedCheckOwed = true
    /// Orders whose money was looked for since launch, so one long over isn't looked for again.
    private var receivedChecked: Set<UUID> = []
    /// USDT transfers verified for a payer's attempt, until they are kept with their order.
    private var usdtTransfers: [String: PaykitUsdtReceived] = [:]
    /// The requests that the identity's connected services sent, as of the last read of a whole feed, and what each asks for
    /// and where.
    private var serviceRecords: [PayeeRequest] = []
    private var serviceRequests: [PaykitSentRequest] = []
    /// The wallet they were read from.
    private weak var serviceWallet: AnyObject?
    /// Some of them still have to be looked up for the received payments that name no payer.
    private var arePayersOwed = false

    init(
        wallet: @escaping @Sendable () async -> PaykitRequestsWallet? = { await PaykitWalletService.shared.nativeWallet },
        orders: PaykitSentRequestStoring = PaykitSentRequestFile.live,
        journal: PaykitMethodJournal = .live,
        ledger: PaykitOutcomeLedgerStoring = PaykitOutcomeLedgerFile.live,
        plans: PaykitPaymentPlans = .shared,
        effects: @escaping @Sendable () -> PaykitOutcomeEffects? = { PaykitOutcomeEffectsRegistry.shared.effects },
        uploadIcon: @escaping @Sendable (Data, String) async throws -> String = { icon, identity in
            guard await PubkyPublicKeyFormat.matches(PubkyService.currentPublicKey(), identity) else {
                throw PaykitRequestsError.walletUnavailable
            }
            return try await PubkyService.uploadPubkyAppAvatar(bytes: icon, contentType: "image/jpeg", expectedIdentity: identity)
        },
        automaticPayments: @escaping @Sendable () -> PaykitAutomaticPayments = { .shared },
        reminders: @escaping @Sendable (@escaping @Sendable () async -> [PaykitSubscription]?) async -> Void = {
            await PaykitSubscriptionReminders.refresh(from: $0)
        },
        destinationWallet: @escaping @Sendable () async -> PaykitDestinationWallet? = { await PaykitWalletService.shared.nativeWallet },
        canPayWithoutRequest: @escaping @Sendable () -> Bool = { PaykitFeatureFlags.canPayWithoutRequest },
        isSavedContact: @escaping @Sendable (String) async throws -> Bool = {
            guard let wallet = await PaykitWalletService.shared.nativeWallet else { throw PaykitRequestsError.walletUnavailable }
            return try await PaykitContactLists.shared.isContact($0, in: wallet)
        },
        lnurl: PaykitLnurlPay = .live,
        received: PaykitReceivedPayments = .live,
        walletBackup: PaykitWalletBackupStore = .keychain,
        openIdentity: @escaping @Sendable () -> String? = { PaykitWalletService.openWalletIdentity },
        shown: PaykitShownRequests = .keychain,
        awaitsFirstRead: @escaping @Sendable () throws -> Bool = {
            try KeychainPaykitEnrollmentStateStore().load()?.awaitsFirstRead == true
        },
        feedWasRead: @escaping @Sendable (PaykitRequestsWallet) async throws -> Void = {
            try await PaykitWalletService.shared.feedWasRead(by: $0)
        },
        storeChanged: @escaping @Sendable () -> Void = { PaykitWalletService.callEnded() },
        callFailed: @escaping @Sendable (_ error: Error, _ isRepeated: Bool) -> Void = { PaykitWalletService.callEnded($0, isRepeated: $1) },
        requestKept: @escaping @Sendable () -> Void = { PaykitWalletService.callKept() },
        noticesStand: @escaping @Sendable ([WalletNotice]) -> Void = { PaykitStoreBackups.shared.noticesStand($0) },
        locksReaders: @escaping @Sendable () -> PaykitLocksReaders = { .shared },
        resumes: PaykitPaymentResumes = .shared,
        accountLoss: PaykitAccountLoss = .shared,
        keptWasRefused: @escaping @Sendable () async -> Void = {
            await MainActor.run { PaykitActionsUnderWay.shared.keptWasRefused() }
        },
        wholeReadEnded: @escaping @Sendable (_ start: ContinuousClock.Instant) async -> Void = { start in
            await MainActor.run { PaykitActionsUnderWay.shared.feedWasRead(since: start) }
        },
        namePayers: @escaping @Sendable () async -> Bool = { await PaykitWalletRequests.nameReceivedPayments() },
        answerWait: PaykitAnswerWait = PaykitAnswerWait(),
        dispatchWait: PaykitDispatchWait = PaykitDispatchWait(),
        readWait: Duration = .seconds(5),
        warningPause: @escaping @Sendable () async -> Void = { try? await Task.sleep(for: .seconds(5)) },
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.received = received
        self.walletBackup = walletBackup
        self.openIdentity = openIdentity
        self.shown = shown
        self.awaitsFirstRead = awaitsFirstRead
        self.feedWasRead = feedWasRead
        self.storeChanged = storeChanged
        self.callFailed = callFailed
        self.requestKept = requestKept
        self.noticesStand = noticesStand
        self.locksReaders = locksReaders
        self.resumes = resumes
        self.accountLoss = accountLoss
        self.keptWasRefused = keptWasRefused
        self.wholeReadEnded = wholeReadEnded
        self.namePayers = namePayers
        self.answerWait = answerWait
        self.dispatchWait = dispatchWait
        self.readWait = readWait
        self.warningPause = warningPause
        self.now = now
        self.destinationWallet = destinationWallet
        self.canPayWithoutRequest = canPayWithoutRequest
        self.isSavedContact = isSavedContact
        self.lnurl = lnurl
        self.wallet = wallet
        self.orders = orders
        self.uploadIcon = uploadIcon
        self.automaticPayments = automaticPayments
        self.reminders = reminders
        self.journal = journal
        self.ledger = ledger
        self.plans = plans
        self.effects = effects
    }

    // MARK: Payer

    func hidesWhatWasDone() async -> Bool {
        (try? awaitsFirstRead()) == true
    }

    /// Tells the peers whose old rows stay hidden: the ones the user blocked, or everyone while a new app doesn't know them yet.
    private func hiddenPeers(_ wallet: PaykitRequestsWallet) async throws -> @Sendable (Data) -> Bool {
        if try awaitsFirstRead() {
            return { _ in true }
        }
        let blocked = try await reads.blockedCounterparties(of: wallet)
        return { blocked.contains($0) }
    }

    func incomingRequests() async throws -> [PaykitIncomingRequest] {
        try await shownRequests(partRead: nil).listed()
    }

    func shownRequests(
        partRead: (@MainActor (PaykitReceivedPart, PaykitShownList<PaykitIncomingRequest>) async -> Void)?
    ) async throws -> PaykitShownList<PaykitIncomingRequest> {
        let wallet = try await openWallet()
        // Asked for together: the wallet takes one call after the other, and a read of the feed between two takes seconds.
        async let hiddenPeers = hiddenPeers(wallet)
        async let coverage = automaticPayments().coverage()
        async let recurring = recurringRequests(wallet)
        let askedAt = reads.changes
        let (list, began): (OneTimeRequestList, Date)
        do {
            (list, began) = try await reads.shownRequests(of: wallet, now: now())
        } catch {
            // The payments of the subscriptions don't need what failed.
            let subscriptions = try await recurring
            let periods = try await listed(shownPeriods(of: subscriptions, wallet), hiding: hiddenPeers)
            await partRead?(.periods, PaykitShownList(entries: addingPaidEndpoints(periods), refusal: subscriptions.list.refusal))
            throw error
        }
        let (requests, lacked, readAt) = lock.withLock {
            let ended = shownEnded(listed: list.complete ? list.entries.map(\.id) : [], askedAt: askedAt)
            let requests = lastRequests
                .records(list.entries, isWhole: list.isWhole, isComplete: list.complete, of: wallet as AnyObject, at: began, now: now())
                .map { ended.contains($0.id) ? $0.ended : $0 }
            return (requests, lastRequests.lacked, lastRequests.readAt)
        }
        let isHidden = try await hiddenPeers
        let covered = await coverage(requests)
        let beingPaid = requestsBeingPaid
        let oneTime: [PaykitIncomingRequest] = await offeringBeforeLoss(requests.compactMap { request in
            // Paykit marks a blocked payee's open request from its own last read of the deny list.
            guard request.status != .blocked, let payee = try? PaykitWalletContacts.publicKey(request.id.payee)
            else { return nil }
            var received = PaykitIncomingRequest(request, payee: payee)
            if !list.complete {
                received = received.shownBehind()
            } else if lacked.contains(request.id) {
                received = received.unread(since: readAt[request.id])
            }
            var shown = received.shown(beingPaid: beingPaid, at: now())
            shown.awaitsAutomaticPayment = covered.waiting.contains(request.id)
            return covered.hidden.contains(request.id) ? shown.shownBeingPaidAutomatically() : shown
        })
        await partRead?(.oneTime, PaykitShownList(
            entries: addingPaidEndpoints(listed(oneTime, hiding: isHidden)), refusal: list.refusal, isWhole: list.isWhole
        ))
        let subscriptions = try await recurring
        let all = try await listed(shownPeriods(of: subscriptions, wallet) + oneTime, hiding: isHidden)
        // With a subscription the periods have just read them.
        if subscriptions.list.entries.isEmpty, all.contains(where: { $0.status == .paid }) {
            await readPayments(wallet)
        }
        return PaykitShownList(entries: addingPaidEndpoints(all), refusal: list.refusal ?? subscriptions.list.refusal)
    }

    /// As on Bitkit 3.2, nothing of a blocked contact stays listed once it is over here. Paykit doesn't mark what a restore holds as
    /// blocked.
    private func listed(_ requests: [PaykitIncomingRequest], hiding isHidden: (Data) -> Bool) -> [PaykitIncomingRequest] {
        requests.compactMap { isHidden($0.requestId.payee) ? $0.shownWhileBlocked() : $0 }
    }

    private func shownPeriods(of recurring: RecurringRead, _ wallet: PaykitRequestsWallet) async throws -> [PaykitIncomingRequest] {
        let periods = try await periods(of: recurring.list, wallet).map {
            recurring.behind.contains($0.requestId) ? $0.unread(since: recurring.readAt[$0.requestId]) : $0
        }
        let beingPaid = requestsBeingPaid
        return await offeringBeforeLoss(periods.map { $0.shown(beingPaid: beingPaid, at: now()) })
    }

    /// The `requests` with those as payable that may be paid only since the server lost the account, which Paykit tells without
    /// asking anybody.
    private func offeringBeforeLoss(_ requests: [PaykitIncomingRequest]) async -> [PaykitIncomingRequest] {
        guard requests.contains(where: { $0.status == .mayBePaid }), let paidFor = ownPayments(), let payer = await destinationWallet()
        else { return requests }
        let unclear = requests.filter { $0.status == .mayBePaid && !paidFor.contains($0.id.journalKey) }
        let changes = reads.changes
        let known = lock.withLock { beforeLoss.changes == changes ? beforeLoss.ids : [] }
        // Asked for together, as the lists are.
        let offered = await withTaskGroup(of: PaykitIncomingRequest.ID?.self) { group in
            for request in unclear {
                group.addTask {
                    if known.contains(request.id) {
                        return request.id
                    }
                    return await self.isOnlyBeforeLoss(request, payer) ? request.id : nil
                }
            }
            return await group.reduce(into: Set()) { ids, id in id.map { _ = ids.insert($0) } }
        }
        lock.withLock {
            if beforeLoss.changes < changes {
                beforeLoss = (changes, offered)
            } else if beforeLoss.changes == changes {
                beforeLoss.ids.formUnion(offered)
            }
        }
        let beingPaid = requestsBeingPaid
        return requests.map { offered.contains($0.id) ? $0.shownFromBeforeLoss().shown(beingPaid: beingPaid, at: now()) : $0 }
    }

    private func isOnlyBeforeLoss(_ request: PaykitIncomingRequest, _ payer: PaykitDestinationWallet) async -> Bool {
        let options = PaymentOptions(
            endpoint: nil, listApp: nil, publicEndpointsConfirmed: false, unconfirmedIdentityConfirmed: false,
            confirmedRefusals: request.held.map { [$0] } ?? []
        )
        do {
            _ = if let period = request.period {
                try await payer.periodDestinationPreview(id: request.requestId, period: period, options: options)
            } else {
                try await payer.requestDestinationPreview(id: request.requestId, options: options)
            }
            return false
        } catch {
            return doubtSinceLoss(error) != nil
        }
    }

    /// What Paykit wants confirmed where only the account's loss leaves open whether a request is paid. Nothing before the wallet
    /// reconciled all records since, as one still to come can say that another app of the user's paid it.
    private func doubtSinceLoss(_ error: Error) -> PaymentRefusal? {
        guard let refusal = (error as? WalletError).flatMap(Self.failure)?.refusal(), let loss = refusal.onlyLoss,
              accountLoss.isReconciled(since: loss.generation)
        else { return nil }
        return refusal
    }

    /// The requests and periods, by their journal keys, that a payment from here went out for, or may have; nil when that can't
    /// be read.
    private func ownPayments() -> Set<String>? {
        do {
            return try Set(journal.attempts().filter { $0.state != .failed }.compactMap(\.paysFor))
        } catch {
            Logger.warn("The payments made not read: \(error)", context: Self.context)
            return nil
        }
    }

    /// Has the screens read again what Paykit has just shown to be paid or ended.
    func foundEnded() {
        reads.expire()
        notifyChanged()
    }

    func incomingRequestsNow() async throws -> [PaykitIncomingRequest] {
        forgetLists()
        return try await incomingRequests()
    }

    func settledRequests() async throws -> [PaykitIncomingRequest] {
        while true {
            reads.expire()
            let changes = reads.changes
            let requests = try await incomingRequests()
            if reads.changes == changes {
                return requests
            }
            try Task.checkCancellation()
        }
    }

    func forgetLists() {
        reads.expire()
    }

    func listedRequests() async throws -> Set<RequestId>? {
        let wallet = try await openWallet()
        let oneTime = try await reads.requests(of: wallet)
        let recurring = try await reads.recurringRequests(of: wallet)
        guard oneTime.leftOut == 0, recurring.leftOut == 0 else { return nil }
        return Set(oneTime.entries.map(\.id) + recurring.entries.map(\.id))
    }

    /// Before the contact `publicKey` is deleted, after which no Allowance pays their requests: those stay in the list, for the user to
    /// pay on purpose, and don't open on their own. Also one whose payment under way fails, and what a block or a restore holds until
    /// it ends.
    func leaveInList(from publicKey: String, shown: PaykitShownRequests = .keychain) async {
        guard let identity = openIdentity() else { return }
        do {
            let payee = try PaykitWalletContacts.peer(publicKey)
            let requests = try await reads.requests(of: openWallet()).entries.filter { $0.id.payee == payee }
                .map { PaykitIncomingRequest($0, payee: publicKey) }.filter { !$0.isOver || $0.status == .blocked }
            guard !requests.isEmpty else { return }
            // The sheets note there what they show, too.
            await MainActor.run {
                shown.markShown(Set(requests.map(\.id)), identity: identity)
            }
        } catch {
            Logger.warn("The requests of a deleted contact may open: \(PaykitWalletService.describe(error))", context: Self.context)
        }
    }

    /// Subscriptions as last listed, those of them whose records can say more than was read, and as of when each was read.
    private typealias RecurringRead = (list: PaykitShownList<RecurringRequest>, behind: Set<RequestId>, readAt: [RequestId: Date])

    /// The subscriptions the user pays or is offered, as the screens show them. A proposal whose deadline passed is as listed since.
    private func recurringRequests(_ wallet: PaykitRequestsWallet) async throws -> RecurringRead {
        let askedAt = reads.changes
        var (list, began) = try await reads.shownRecurringRequests(of: wallet, now: now())
        let date = now()
        let deadlines = list.entries.filter { $0.subscriptionState == .proposed }.compactMap(\.proposalExpiresAtMs).map(Date.init(paykitMs:))
        if let deadline = deadlines.filter({ $0 <= date }).max() {
            (list, began) = try await reads.shownRecurringRequests(of: wallet, since: deadline, now: now())
        }
        return lock.withLock {
            let ended = shownEnded(listed: list.complete ? list.entries.map(\.id) : [], askedAt: askedAt)
            let requests = lastSubscriptions
                .records(list.entries, isWhole: list.isWhole, isComplete: list.complete, of: wallet as AnyObject, at: began, now: now())
                .map { ended.contains($0.id) ? $0.ended : $0 }
            let behind = list.complete ? lastSubscriptions.lacked : Set(requests.map(\.id))
            return (PaykitShownList(entries: requests, refusal: list.refusal), behind, lastSubscriptions.readAt)
        }
    }

    /// The requests that show as ended whatever is known of their records: Paykit still keeps the end, or can't read the record since
    /// that went out, so that it stays as it was before. `listed` are the ones just read, none where they can be behind, for who asked as
    /// of the changes `askedAt`: what went out only after that isn't in them. Runs under the lock.
    private func shownEnded(listed: [RequestId], askedAt: Int) -> Set<RequestId> {
        for id in listed where sentEnds[id].map({ $0 <= askedAt }) == true {
            sentEnds[id] = nil
        }
        return keptEnds.union(sentEnds.keys)
    }

    /// The payments the user's subscriptions ask for, the one due longest first as in 3.2. One the user dismissed stays away
    /// also while it may be paid, as that can come from the account's loss alone, after which it would be offered again.
    private func periods(
        of recurring: PaykitShownList<RecurringRequest>, _ wallet: PaykitRequestsWallet
    ) async throws -> [PaykitIncomingRequest] {
        guard !recurring.entries.isEmpty else { return [] }
        let payments = try await reads.payments(of: wallet)
        lock.withLock { lastPayments = payments }
        let dismissed = dismissedPeriods()
        let date = now()
        return recurring.entries.flatMap { request -> [PaykitIncomingRequest] in
            guard let payee = try? PaykitWalletContacts.publicKey(request.id.payee) else { return [] }
            return PaykitIncomingRequest.requests(request, payee: payee, payments: payments, isListed: recurring.refusal == nil, now: date)
                .filter { !$0.isPayable && $0.status != .mayBePaid || dismissed[request.id.key]?.contains($0.period?.startsAt ?? 0) != true }
        }
        .sorted { ($0.period?.startsAt ?? .max) < ($1.period?.startsAt ?? .max) }
    }

    private func dismissedPeriods() -> [String: Set<UInt64>] {
        guard let identity else { return [:] }
        do {
            return try walletBackup.current().dismissedPeriods(of: identity)
        } catch {
            Logger.warn("Can't read which subscription payments were dismissed: \(error)", context: Self.context)
            return [:]
        }
    }

    func subscriptions() async throws -> [PaykitSubscription] {
        try await shownSubscriptions().listed()
    }

    func shownSubscriptions() async throws -> PaykitShownList<PaykitSubscription> {
        // One whose deadline passes meanwhile is left to the next read.
        let asked = now()
        let wallet = try await openWallet()
        let (list, behind) = try await paidSubscriptions(wallet)
        var (sent, refusal) = ([PaykitSentRequest](), list.refusal)
        do {
            sent = try await sentRequests()
        } catch let error as Swift.DecodingError {
            // The file of the sent ones is damaged, so waiting for them would hide the others for good.
            refusal = refusal ?? error
        }
        let readAt = asked.readTime(endedAt: now())
        let expired = lock.withLock {
            // One whose record can say more than was read stays as it was.
            let before = expiredSubscriptions.ids(in: wallet as AnyObject, at: now())
            let ids = Set(list.entries.filter { behind.contains($0.id) ? before.contains($0.id) : $0.isExpired(at: readAt) }.map(\.id))
            expiredSubscriptions = Expired(wallet: wallet as AnyObject, ids: ids, readAt: readAt)
            return ids
        }
        // Their records name the ways their terms accept, which colors what was paid. Read after `readAt` is taken, so it moves no expiry.
        var accepted: [Data: [String]] = [:]
        if sent.contains(where: { $0.paidPeriods?.isEmpty == false }) {
            let records = await (try? reads.shownActivity(of: wallet))?.entries ?? []
            accepted = Dictionary(
                records.compactMap { record in record.requestHash.map { ($0, record.acceptedEndpointIdentifiers ?? []) } }
            ) { first, _ in first }
        }
        let entries = list.entries.map { expired.contains($0.id) ? $0 : $0.notExpiring() } + sent.compactMap { order in
            PaykitSubscription(order).map { created in
                let subscription = created.accepting(order.requestHash.flatMap { accepted[$0] } ?? [])
                return order.isRecordUnloaded != true && subscription.isExpired(at: readAt) ? subscription : subscription.notExpiring()
            }
        }
        return PaykitShownList(entries: entries, refusal: refusal)
    }

    func incomingSubscriptions() async throws -> [PaykitSubscription] {
        try await shownIncomingSubscriptions().listed()
    }

    func shownIncomingSubscriptions() async throws -> PaykitShownList<PaykitSubscription> {
        try await paidSubscriptions(openWallet()).list
    }

    /// Those the wallet lists now, for a tapped alert, without the ones listed only before. Apart from them the ones of `blocked` contacts.
    func incomingSubscriptionsNow() async throws -> (list: PaykitShownList<PaykitSubscription>, blocked: Set<RequestId>) {
        let wallet = try await openWallet()
        let askedAt = reads.changes
        let list = try await wallet.recurringRequests()
        let blocked = try await wallet.blockedCounterparties()
        let ended = lock.withLock { shownEnded(listed: list.complete ? list.entries.map(\.id) : [], askedAt: askedAt) }
        // One listed as blocked was that as the list was read, also where the block ended since.
        let hidden = Set(list.entries.filter { $0.status == .blocked || blocked.contains($0.id.payee) }.map(\.id))
        let subscriptions = list.entries.filter { !hidden.contains($0.id) }.compactMap { request in
            (try? PaykitWalletContacts.publicKey(request.id.payee))
                .flatMap { PaykitSubscription(ended.contains(request.id) ? request.ended : request, payee: $0) }
        }
        return (PaykitShownList(entries: subscriptions, refusal: list.refusal, isWhole: list.isWhole), hidden)
    }

    private func paidSubscriptions(
        _ wallet: PaykitRequestsWallet
    ) async throws -> (list: PaykitShownList<PaykitSubscription>, behind: Set<PaykitSubscription.ID>) {
        async let blockedPeers = reads.blockedCounterparties(of: wallet)
        let recurring = try await recurringRequests(wallet)
        let blocked = try await blockedPeers
        let subscriptions = recurring.list.entries.filter { !blocked.contains($0.id.payee) }.compactMap { request in
            (try? PaykitWalletContacts.publicKey(request.id.payee)).flatMap { PaykitSubscription(request, payee: $0) }
        }
        return (PaykitShownList(entries: subscriptions, refusal: recurring.list.refusal), Set(recurring.behind.map { .incoming($0) }))
    }

    /// A subscription a contact proposed whose review didn't open by itself yet.
    func proposalForPresentation() async throws -> PaykitSubscription? {
        let date = now()
        let proposals = try await subscriptions().filter { $0.isPayer && $0.isProposalVisible(at: date) }
        guard !proposals.isEmpty, let identity else { return nil }
        let presented = try walletBackup.current().presentedSubscriptions(of: identity)
        return proposals.first { $0.incomingRequest.map { !presented.contains($0.key) } == true }
    }

    func markProposalPresented(_ subscription: PaykitSubscription) {
        guard let request = subscription.incomingRequest, let identity else { return }
        do {
            try walletBackup.update { $0.setSubscriptionPresented(request: request.key, of: identity) }
        } catch {
            Logger.warn("Subscription proposal not marked as shown: \(PaykitWalletService.describe(error))", context: Self.context)
        }
    }

    /// When each subscription that runs with this contact ends, whichever side pays it; nil for one without an end. Only one the
    /// Subscriptions screen shows counts, as the user can end no other, and one it will show once a new app's first read is noted.
    /// Throws while the user's acceptance of one is under way.
    func activeSubscriptionEnds(with publicKey: String) async throws -> [Date?] {
        let peer = try Self.peer(publicKey)
        guard lock.withLock({ acceptancesUnderWay[peer] == nil }) else { throw PaykitRequestsError.walletUnavailable }
        let paid = try await incomingSubscriptions()
        let blocked = try await reads.blockedCounterparties(of: openWallet())
        // Last, so that what a read of the feed brings meanwhile counts, such as an acceptance.
        let sent = try Self.orders(savedOrders()) { blocked.contains($0) }.compactMap(PaykitSubscription.init)
        let running = (paid + sent).filter {
            $0.lifecycleState == .activeRecurring && (try? Self.peer($0.counterparty)) == peer
        }
        let date = now()
        return running.map(\.recurrence.endDate).filter { $0.map { $0 > date } ?? true }
    }

    /// The subscriptions still running, whichever side pays them, for the deletion of the profile, which has to end each. Unlike
    /// `activeSubscriptionEnds` it has those with a blocked contact too, as they go on, and one whose cancel isn't recorded yet:
    /// until then another app of the user pays it. Throws while the user's acceptance of one is under way, as that can begin to run
    /// at any time, and until Paykit answered each payment made here, also one of a subscription that no longer runs.
    func runningSubscriptions() async throws -> PaykitRunningSubscriptions {
        let isBusy = lock.withLock { !acceptancesUnderWay.isEmpty || !contactsBeingPaid.isEmpty || !paymentsInFlight.isEmpty }
        guard !isBusy else { throw PaykitRequestsError.walletUnavailable }
        let wallet = try await openWallet()
        let blocked = try await reads.blockedCounterparties(of: wallet)
        let listed = try await recurringRequests(wallet).list.listed()
        let hasAllPaid = try await reads.recurringRequests(of: wallet).isWhole
        let hasAllSent = await (try? reads.activity(of: wallet).isWhole) == true
        let (beingPaid, date) = (requestsBeingPaid, now())
        func running(_ subscription: PaykitSubscription?, isShown: Bool, mayBePaid: Bool = false) -> PaykitRunningSubscription? {
            // One Paykit lists as ended no longer runs, unless a payment of it is under way or may have gone out.
            guard let subscription, subscription.lifecycleState == .activeRecurring, !subscription.isListedEnded || mayBePaid
            else { return nil }
            let endsAt = subscription.recurrence.endDate
            guard endsAt.map({ $0 > date }) ?? true else { return nil }
            return PaykitRunningSubscription(id: subscription.id, endsAt: endsAt, isShown: isShown, mayBePaid: mayBePaid)
        }
        let paid = listed.compactMap { request -> PaykitRunningSubscription? in
            guard let payee = try? PaykitWalletContacts.publicKey(request.id.payee) else { return nil }
            // The lists show neither as active: one whose cancel isn't recorded yet, and one the user accepted from a blocked payee.
            let isHidden = request.isCancelUnrecorded || request.status == .blocked && request.isSubscribed
            var open = request
            if isHidden {
                open.status = .subscribed
            }
            return running(
                PaykitSubscription(open, payee: payee), isShown: !isHidden && !blocked.contains(request.id.payee),
                mayBePaid: Self.mayBePaid(request, beingPaid: beingPaid)
            )
        }
        // Last, so that what a read of the feed brings meanwhile counts, such as an acceptance.
        let sent = try savedOrders().compactMap { order in
            running(PaykitSubscription(order), isShown: (try? Self.peer(order.payer)).map { !blocked.contains($0) } ?? true)
        }
        return PaykitRunningSubscriptions(subscriptions: paid + sent, isWhole: hasAllPaid && hasAllSent)
    }

    /// Whether a payment of the subscription is under way or unclear, also one of `beingPaid` that Paykit doesn't show yet.
    private static func mayBePaid(_ request: RecurringRequest, beingPaid: Set<PaykitIncomingRequest.ID>) -> Bool {
        let paid = Set(request.periods.filter(\.paid).map(\.billingPeriod.startsAt))
        return request.periods.contains { !$0.paid && ($0.mayBePaid || $0.beingPaidHere) } || beingPaid.contains {
            $0.request == request.id && !($0.periodStart.map(paid.contains) ?? false)
        }
    }

    /// Ends a subscription as the user would by hand; one that ended meanwhile is no error. Returns the message that tells the payer
    /// of one this identity created, nil for any other and for a cancel that Paykit kept.
    func end(_ subscription: PaykitRunningSubscription) async throws -> String? {
        do {
            switch subscription.id {
            case let .incoming(request):
                try await cancelNow(request)
                return nil
            case let .sent(order):
                return try await orderWork { try await cancelSentRequestNow(order) }
            }
        } catch PaykitRequestsError.requestUnavailable {
            return nil
        }
    }

    /// Whether a payer may still have to hear that this identity canceled a subscription, and could pay it until then: Paykit kept
    /// the cancel, or tries to send it, or can't say. One that failed for good counts for `unheardCancelLimit`, and one Paykit no
    /// longer knows only if it is of `justSent`.
    func isCancelOnItsWay(justSent: Set<String> = []) async throws -> Bool {
        let wallet = try await openWallet()
        for order in try savedOrders() where order.frequency != nil {
            if order.isCancelKept == true {
                return true
            }
            if await isCancelOnItsWay(order, wallet, justSent: justSent) {
                return true
            }
        }
        return false
    }

    private func isCancelOnItsWay(_ order: PaykitSentRequest, _ wallet: PaykitRequestsWallet, justSent: Set<String>) async -> Bool {
        guard let msgId = order.cancelMsgId else { return false }
        do {
            return switch try await wallet.messageDelivery(msgId: msgId) {
            case .accepted: false
            // Negative once the clock was set back, so it still counts then.
            case let .failed(_, failedAtMs):
                now().timeIntervalSince(Date(paykitMs: order.cancelSentAtMs ?? failedAtMs)) < Self.unheardCancelLimit
            case nil: justSent.contains(msgId)
            default: true
            }
        } catch {
            Logger.warn("A cancel not looked up: \(PaykitWalletService.describe(error))", context: Self.context)
            return true
        }
    }

    /// Throws once another phone took over.
    func requireNotPaused() async throws {
        guard try await openWallet().paused() == nil else { throw PaykitRequestsError.walletPaused }
    }

    /// What has to end before the profile goes, by a read of the feed to its end that begins now, as the contact or another phone may
    /// have changed a subscription since the last one. `canEnd` tells whether this wallet may end one. Throws when that doesn't get to
    /// the end, goes on for too long without any sign of an answer, finds that another phone took over, or leaves open whether a
    /// subscription the user sent went out, as the contact may have accepted it.
    func readBeforeProfileDeletion(
        canEnd: Bool, finishedRead: @escaping @Sendable () -> Void = {}
    ) async throws -> PaykitBeforeProfileDeletion {
        let wallet = try await openWallet()
        let unclear = try unclearSends()
        // Paykit's calls don't stop once nobody waits, and a retry reads the same wallet.
        // No count of reads here: while other calls wait, each brings one message. The caller's limit on the wait for each read and
        // `answerWait` bound it.
        let read = Task {
            try await readWholeFeed(wallet, atMost: .max, beforeRead: { try Task.checkCancellation() }, afterRead: finishedRead)
        }
        defer { read.cancel() }
        guard let end = try await answerWait.endUnlessSilent(read)?.get() else { throw PaykitRequestsError.walletUnavailable }
        // The read that finds it out still answers.
        try await requireNotPaused()
        switch end {
        case .complete:
            // Until a first read is noted, nothing the user sent shows. This one is as good.
            if try awaitsFirstRead() {
                try await feedWasRead(wallet)
            }
            try await orderWork {
                if !unclear.isEmpty {
                    try await decideUnclearSends(unclear, by: ownActivity(wallet))
                }
                try await followOrders(wallet)
            }
            await showRead(of: wallet)
            guard try !lock.withLock({ try orders.load().contains { $0.isSendUnclear && $0.frequency != nil } }) else {
                throw PaykitRequestsError.walletUnavailable
            }
        case .accountGone:
            // What the wallet holds is all there will be.
            break
        case .more, .deferred, .stopped, .incomplete:
            throw PaykitRequestsError.walletUnavailable
        }
        // An account that is gone records no end any more, nor does a cancel go out there.
        let isUpToDate = end == .complete
        return try await PaykitBeforeProfileDeletion(
            running: runningSubscriptions(), canEnd: canEnd && isUpToDate, isCancelOnItsWay: isUpToDate ? isCancelOnItsWay() : false
        )
    }

    @discardableResult
    func acceptSubscription(_ id: RequestId, isHoldShown: Bool) async throws -> PaykitSubscriptionAcceptance<PaykitApprovedPeriod> {
        lock.withLock { acceptancesUnderWay[id.payee, default: 0] += 1 }
        defer {
            lock.withLock {
                let others = (acceptancesUnderWay[id.payee] ?? 1) - 1
                acceptancesUnderWay[id.payee] = others > 0 ? others : nil
            }
            automaticPayments().resumeDeferredNotices()
        }
        // Only once it counts: a deletion of the profile or the contact that begins later finds it under way.
        guard await !PubkyProfileManager.isProfileDeletionInFlight, !automaticPayments().isBeingDeleted(id.payee) else {
            throw PaykitRequestsError.walletUnavailable
        }
        let subject = PaykitActionsUnderWay.Subject.subscription(.incoming(id))
        let acceptance: PaykitSubscriptionAcceptance<PaykitApprovedPeriod> = try await orderWork {
            let wallet = try await openWallet()
            // The sheet waits anew after each step: here Paykit's turn has come.
            await PaykitActionsUnderWay.shared.finishedStep(on: subject)
            let proposal = try? await wallet.recurringRequestNow(id)
            await PaykitActionsUnderWay.shared.finishedStep(on: subject)
            let held = isHoldShown ? proposal?.held : nil
            let due = await duePeriod(of: proposal, held: held)
            await PaykitActionsUnderWay.shared.finishedStep(on: subject)
            do {
                let sent = try await sending {
                    try await wallet.acceptSubscription(
                        id: id, options: held.map { AcceptOptions(possiblyCancelledConfirmed: $0, blockedConfirmed: nil) }
                    )
                }
                if case .kept = sent.delivery {
                    return .kept
                }
            } catch where Self.waitsBehindKept(error) {
                // What Paykit kept can be this acceptance, given before a restart.
                return .kept
            } catch let error as WalletError {
                switch Self.failure(of: error)?.code() {
                case "subscribed":
                    // An acceptance that landed earlier approves no payment: the period due now can be a later one.
                    return .sent(nil)
                case let code? where Self.endedCodes.contains(code):
                    // The screens can still show it open.
                    notifyChanged()
                    throw code == Self.expiredCode ? PaykitRequestsError.requestExpired : .requestUnavailable
                default: throw error
                }
            }
            return .sent(due)
        }
        notifyChanged()
        // Not awaited: they ask the wallet, which can be sending.
        Task { await refreshReminders() }
        return acceptance
    }

    /// The period that accepting `proposal` makes due, asked for before the acceptance so that this approves its payment too:
    /// Paykit then pays only what was known. Nil before it starts, and while Paykit can't tell where it goes.
    private func duePeriod(of proposal: RecurringRequest?, held: PaymentRefusal?) async -> PaykitApprovedPeriod? {
        let nowMs = now().paykitMs
        guard let proposal, proposal.recurrence.startsAt <= nowMs,
              let period = try? billingPeriodAt(recurrence: proposal.recurrence, atMs: nowMs)
        else { return nil }
        do {
            return try await PaykitApprovedPeriod(
                period: period,
                // One that may be paid already gets a review of its own, which says so.
                destinations: destinations(
                    of: period, request: proposal.id, held: held, hasRates: proposal.conversion != nil, isReviewed: false
                )
            )
        } catch {
            Logger.info("No first payment with the subscription: \(PaykitWalletService.describe(error))", context: Self.context)
            return nil
        }
    }

    func dismissPeriod(of request: PaykitIncomingRequest) async throws {
        try await orderWork {
            // One paid or cancelled since it was shown is no longer the user's to dismiss.
            guard let identity, let start = request.period?.startsAt,
                  try await incomingRequests().contains(where: { $0.id == request.id && $0.isPayable })
            else { throw PaykitRequestsError.unknownRequest }
            try walletBackup.update { $0.dismissPeriod(startingAt: start, request: request.requestId.key, of: identity) }
            lock.withLock { reviewedRequests[request.id] }?()?.close()
        }
        notifyChanged()
    }

    /// The reminders follow a subscription accepted, paid or cancelled here at once, not at the next `receive`, which may
    /// never come before the app is closed.
    private func refreshReminders() async {
        await reminders {
            // The phone that took over reminds of them.
            guard !PaykitWalletPause.shared.stands else { return nil }
            // Only those the user pays have reminders, and they don't need the file of the sent ones, which may be damaged.
            return try? await self.incomingSubscriptions()
        }
    }

    /// Only the icons of the paid requests need them, so they stay as last read when they can't be read.
    private func readPayments(_ wallet: PaykitRequestsWallet) async {
        do {
            let payments = try await reads.payments(of: wallet)
            lock.withLock { lastPayments = payments }
        } catch {
            Logger.warn("Paykit can't tell how requests were paid: \(PaykitWalletService.describe(error))", context: Self.context)
        }
    }

    /// Gives each paid request the endpoint it was paid to, and whether spending paid it, by the payments last read.
    private func addingPaidEndpoints(_ requests: [PaykitIncomingRequest]) -> [PaykitIncomingRequest] {
        let payments = lock.withLock { lastPayments }
        guard !payments.isEmpty, requests.contains(where: { $0.status == .paid }) else { return requests }
        var viaSpending: Set<String> = []
        do {
            viaSpending = try Set(journal.attempts().filter(\.viaSpending).map(\.attemptId))
        } catch {
            // The endpoint still tells the balance, but for an on-chain payment from spending.
            Logger.warn("The payments from spending not read: \(error)", context: Self.context)
        }
        return requests.map { request in
            guard request.status == .paid, let payment = payments.last(where: {
                $0.paidByMethod && $0.payee == request.requestId.payee && $0.requestHash == request.requestId.requestHash
                    && $0.period == request.period
            }) else { return request }
            var paid = request
            paid.paidEndpoint = payment.endpoint
            paid.paidViaSpending = viaSpending.contains(payment.attemptId)
            return paid
        }
    }

    var requestsBeingPaid: Set<PaykitIncomingRequest.ID> {
        lock.withLock { paidRequests.union(paymentsInFlight.keys) }
    }

    var paymentsNeverMade: Set<PaykitIncomingRequest.ID> {
        lock.withLock { neverMade }
    }

    func destinations(of id: RequestId, held: PaymentRefusal?, hasRates: Bool) async throws -> [PaykitDestination] {
        // The wallet does nothing else during a read, so without an answer this ends as a payment does.
        if lock.withLock({ readToPay != nil }) {
            try await readFeedForReview(openWallet())
        }
        return try await destinations(of: id, held: held, hasRates: hasRates, isReviewed: true)
    }

    private func destinations(
        of id: RequestId, held: PaymentRefusal?, hasRates: Bool, isReviewed: Bool
    ) async throws -> [PaykitDestination] {
        let payer = try await openDestinations()
        let paysFor = PaykitIncomingRequest.ID(request: id).journalKey
        return try await destinations(PaykitPreview(hasRates: hasRates, paysFor: paysFor), held: held, isReviewed: isReviewed) {
            try await payer.requestDestinationPreview(id: id, options: $0)
        }
    }

    func periodDestinations(of request: PaykitIncomingRequest) async throws -> [PaykitDestination] {
        guard let period = request.period else { throw PaykitRequestsError.unknownRequest }
        return try await destinations(
            of: period, request: request.requestId, held: request.held, hasRates: request.hasRates, isReviewed: true
        )
    }

    /// The feed is read first: Paykit judges the period's start and deadline, and its payment details, by the last read.
    private func destinations(
        of period: BillingPeriod, request id: RequestId, held: PaymentRefusal?, hasRates: Bool, isReviewed: Bool
    ) async throws -> [PaykitDestination] {
        let payer = try await openDestinations()
        let wallet = try await openWallet()
        if isReviewed {
            try await readFeedForReview(wallet)
        } else {
            try await readFeedByHand(wallet)
            // Only an acceptance asks without a review.
            await PaykitActionsUnderWay.shared.finishedStep(on: .subscription(.incoming(id)))
        }
        let paysFor = PaykitIncomingRequest.ID(request: id, periodStart: period.startsAt).journalKey
        return try await destinations(PaykitPreview(hasRates: hasRates, paysFor: paysFor), held: held, isReviewed: isReviewed) {
            try await payer.periodDestinationPreview(id: id, period: period, options: $0)
        }
    }

    func pay(_ id: RequestId, plan: PaykitPaymentPlan) async throws -> PaykitPayment {
        let id = PaykitIncomingRequest.ID(request: id)
        lock.withLock { paymentsInFlight[id, default: 0] += 1 }
        return try await untilPaid { [self] hasBegun in
            try await following(id) {
                automaticPayments().leaveToUser(id.request)
                try await requireProfileStays(paying: id)
                return try await payNow(id, plan: plan, hasBegun: hasBegun)
            }
        }
    }

    func payPeriod(of request: PaykitIncomingRequest, plan: PaykitPaymentPlan) async throws -> PaykitPayment {
        guard let period = request.period else { throw PaykitRequestsError.unknownRequest }
        lock.withLock { paymentsInFlight[request.id, default: 0] += 1 }
        return try await untilPaid { [self] hasBegun in
            let payment = try await following(request.id) {
                try await requireProfileStays(paying: request.id)
                return try await payNow(request.id, period: period, plan: plan, hasBegun: hasBegun)
            }
            // They ask the wallet too, which the user who paid doesn't wait for.
            Task { await refreshReminders() }
            return payment
        }
    }

    /// Refuses a payment while the profile is being deleted, of the request or Billing Period `id` or, without one, to a contact. Asked
    /// once the payment counts as under way, so a deletion that begins later finds it.
    private func requireProfileStays(paying id: PaykitIncomingRequest.ID? = nil) async throws {
        guard await PubkyProfileManager.isProfileDeletionInFlight else { return }
        if let id {
            lock.withLock { _ = neverMade.insert(id) }
        }
        throw PaykitSendRefused(
            reason: "profile being deleted", message: t(id == nil ? "wallet__contact_pay_refused" : "wallet__payment_request_refused")
        )
    }

    /// Has `pay` make a payment that the user waits for, and answers as soon as the payment method knows that it went through. Paykit can
    /// take long to say so while its server gives no answer. `pay` goes on until then, and its own answer tells the user nothing more.
    private func untilPaid(
        _ pay: @escaping (_ hasBegun: @escaping (String) -> Void) async throws -> PaykitPayment
    ) async throws -> PaykitPayment {
        let (answers, answer) = AsyncStream<Result<PaykitPayment, Error>>.makeStream()
        let attempt = OSAllocatedUnfairLock<String?>(initialState: nil)
        let handOvers = OSAllocatedUnfairLock(initialState: 0)
        let call = Task {
            do {
                let payment = try await PaykitDispatchWait.$handsOver.withValue({ handOvers.withLock { $0 += 1 } }) {
                    try await pay { [journal] attemptId in
                        attempt.withLock { $0 = attemptId }
                        journal.whenPaid(attemptId) {
                            answer.yield(.success(PaykitPayment(result: .outcome(.paidUnreported(attemptId: attemptId)), attempt: $0)))
                        }
                    }
                }
                answer.yield(.success(payment))
            } catch {
                answer.yield(.failure(error))
            }
        }
        // Until it is answered: also while it waits behind another call, before and after the method's `pay`. Counted anew from the
        // hand-over, as a read or an invoice before it can take longer than Paykit's own call is given.
        let stops = Task { [dispatchWait, journal, wallet] in
            await dispatchWait.run(
                pays: {
                    let pays = attempt.withLock { $0 }.map(journal.pays(of:)) ?? (isRunning: false, changes: 0)
                    return (pays.isRunning, pays.changes + handOvers.withLock { $0 })
                },
                stop: { await wallet()?.stopWaitingForDispatch() }
            )
        }
        defer { stops.cancel() }
        // On its own, as a payment that is cancelled still says how it ended.
        let first = Task { await answers.first { _ in true } }
        let payment = try await withTaskCancellationHandler {
            await first.value ?? .failure(CancellationError())
        } onCancel: {
            call.cancel()
        }.get()
        if case let .outcome(outcome) = payment.result, PaykitOutcomeRank(outcome) == .paid {
            lock.withLock { _ = attemptsToldPaid.insert(PaykitOutcomeRank.attemptId(outcome)) }
        }
        return payment
    }

    /// Pays a request under the Allowance `record`: over Lightning, within `PaykitBitcoin.automaticFeeCapMsats`. Nil, paying
    /// nothing, while the user pays it, once a payment of theirs may have gone out, or when `isDue` no longer holds as
    /// its turn comes.
    func payAutomatically(
        _ request: OneTimeRequest, allowance record: Data, sats: UInt64, isDue: @Sendable () async -> Bool
    ) async throws -> PaykitPayResult? {
        let id = PaykitIncomingRequest.ID(request: request.id)
        let isFree = lock.withLock {
            guard paymentsInFlight[id] == nil, !paidRequests.contains(id) else { return false }
            paymentsInFlight[id] = 1
            return true
        }
        guard isFree else { return nil }
        do {
            return try await following(id) {
                guard await (try? requireProfileStays(paying: id)) != nil else { throw NotStarted.notDue }
                return try await payNow(request, allowance: record, sats: sats, isDue: isDue)
            }.result
        } catch NotStarted.notDue {
            return nil
        }
    }

    /// Why a payment doesn't start when its turn comes.
    private enum NotStarted: Error {
        case behind, notDue
        /// The read of the feed it goes by is too old, or from before the app came back, or another one began since.
        case outdated
        /// An earlier payment to the contact keeps this one back by now, for the reason given.
        case heldBack(Error)
    }

    /// Paykit gave no answer, as without a connection, before the payment method got anything.
    struct NothingSent: Error {
        let code: String
    }

    /// Shows the request or Billing Period `id`, counted in `paymentsInFlight` already, as being paid while `pay` runs, and
    /// after it unless no money left.
    private func following(_ id: PaykitIncomingRequest.ID, _ pay: () async throws -> PaykitPayment) async throws -> PaykitPayment {
        lock.withLock { _ = neverMade.remove(id) }
        notifyChanged()
        defer {
            lock.withLock {
                let others = (paymentsInFlight[id] ?? 1) - 1
                paymentsInFlight[id] = others > 0 ? others : nil
            }
            automaticPayments().resumeDeferredNotices()
            notifyChanged()
        }
        return try await orderWork {
            let payment: PaykitPayment
            do {
                payment = try await pay()
            } catch let error as NothingSent {
                lock.withLock { _ = neverMade.insert(id) }
                payment = PaykitPayment(result: .refused(code: error.code), attempt: nil)
            }
            // An unclear result doesn't name its attempt itself. Its method can know that nothing was sent, as when the wallet
            // closed first.
            let attemptId = payment.result.attemptId ?? payment.attempt?.attemptId ?? payment.unreadAttemptId
            let sentNothing = payment.result == .unknown && payment.attempt?.state == .failed
            lock.withLock {
                if payment.result.mayHaveGoneOut, !sentNothing, !failedAttempts.contains(attemptId ?? "") {
                    paidRequests.insert(id)
                    if let attemptId {
                        paidByAttempt[attemptId] = id
                    }
                }
            }
            return payment
        }
    }

    private func payNow(
        _ id: PaykitIncomingRequest.ID, plan: PaykitPaymentPlan, hasBegun: @escaping (String) -> Void
    ) async throws -> PaykitPayment {
        let wallet = try await openWallet()
        guard let destination = plan.destination else { throw PaykitRequestsError.unnamedDestination }
        let plan = try await prepared(plan, for: id, to: destination, wallet: wallet)
        return try await paying(plan, for: id, wallet: wallet, hasBegun: hasBegun) {
            try await wallet.payRequest(id: id.request, options: Self.options(paying: destination))
        }
    }

    private func payNow(
        _ id: PaykitIncomingRequest.ID, period: BillingPeriod, plan: PaykitPaymentPlan, hasBegun: @escaping (String) -> Void
    ) async throws -> PaykitPayment {
        let wallet = try await openWallet()
        guard let destination = plan.destination else { throw PaykitRequestsError.unnamedDestination }
        var plan = try await invoiced(plan, to: destination, for: id)
        try await readFeedByHand(wallet)
        // What a request says never changes, so the one last listed does, without waiting for the wallet once more. Whether it can
        // still be paid is Paykit's to check.
        var request = lock.withLock { lastSubscriptions.record(id.request, of: wallet as AnyObject) }
        if request == nil {
            request = try await wallet.recurringRequestNow(id.request)
        }
        plan.note = request?.note
        plan.paysFor = id.journalKey
        plan.payee = id.request.payee
        plan.request = review(id, expiresAtMs: request?.periodDeadlineS.map { period.startsAt + $0 * 1000 })
        return try await paying(plan, for: id, wallet: wallet, hasBegun: hasBegun) {
            try await wallet.payPeriod(id: id.request, period: period, options: Self.options(paying: destination))
        }
    }

    /// Goes by a read of the feed right before. Where that isn't new any more once the payment's turn comes, as after one that took long,
    /// the feed is read once more and everything looked at again. After the last try the request waits for the next read.
    private func payNow(
        _ request: OneTimeRequest, allowance record: Data, sats: UInt64, isDue: () async -> Bool
    ) async throws -> PaykitPayment {
        let deadline = ContinuousClock.now + readWait
        for _ in 0 ..< Self.maxAutomaticTries {
            do {
                return try await payOnce(request, allowance: record, sats: sats, waitingForReadsUntil: deadline, isDue: isDue)
            } catch NotStarted.outdated {
                continue
            } catch NotStarted.behind {
                break
            }
        }
        return PaykitPayment(result: .refused(code: "read_again"), attempt: nil)
    }

    /// Nobody looks at this payment first, so it goes to the first Lightning destination its preview names, or nowhere: a
    /// mining fee is no part of an Allowance's limits. It isn't made during a read of the feed, nor before Paykit was asked how the
    /// earlier payments ended where that is owed, so it waits for both, until `deadline` at most.
    private func payOnce(
        _ request: OneTimeRequest, allowance record: Data, sats: UInt64, waitingForReadsUntil deadline: ContinuousClock.Instant,
        isDue: () async -> Bool
    ) async throws -> PaykitPayment {
        let id = PaykitIncomingRequest.ID(request: request.id)
        let wallet = try await openWallet()
        let ways: [PaykitDestination]
        do {
            ways = try await destinations(of: request.id, held: nil, hasRates: request.conversion != nil, isReviewed: false)
        } catch let error as WalletError {
            guard let failure = Self.failure(of: error) else { throw error }
            return PaykitPayment(result: .refused(code: failure.code()), attempt: nil)
        }
        guard let destination = ways.first(where: { $0.kind?.isLightning == true }) else {
            return PaykitPayment(result: .refused(code: "no_lightning_destination"), attempt: nil)
        }
        let plan = PaykitPaymentPlan(
            rail: .lightning, amountSats: sats, destination: destination,
            lightningFeeCapMsats: PaykitBitcoin.automaticFeeCapMsats(sats: sats), reviewedReference: request.paymentReference, allowance: record.hex
        )
        let prepared = try await prepared(plan, for: id, to: destination, wallet: wallet, needsRead: true)
        // Before its turn, so that a payment by hand doesn't wait for that too.
        await readsUnderWayEnd(of: wallet, by: deadline)
        // Also after a read that another payment just made, which counts for this one too.
        resumes.askAfterReadApart()
        await resumes.owedAreAsked(by: deadline)
        return try await paying(prepared, for: id, wallet: wallet, isShown: false) {
            let readsBefore = lock.withLock { readsBegun }
            // Its cancellation may be further on in the feed, so it waits for the read that gets there.
            guard !isBehind(wallet), !resumes.isOwed else { throw NotStarted.behind }
            guard hasNewRead(of: wallet) else { throw NotStarted.outdated }
            guard await isDue() else { throw NotStarted.notDue }
            // A sign-out can begin while that asks the wallet, which goes on answering until all that is under way has ended.
            guard let open = await self.wallet(), open as AnyObject === wallet as AnyObject else { throw NotStarted.notDue }
            // Again, as a read can begin or end, or the user leave the app, meanwhile, and what was asked can be from before a read that
            // is over by now.
            guard !isBehind(wallet) else { throw NotStarted.behind }
            guard hasNewRead(of: wallet), lock.withLock({ readsBegun == readsBefore }) else { throw NotStarted.outdated }
            // The node can have started again.
            guard !resumes.isOwed else { throw NotStarted.behind }
            return try await wallet.payUnderAllowance(
                id: request.id, allowance: record, endpoint: destination.endpoint
            )
        }
    }

    /// `plan` with what its payment of the one-time request `id` needs right before it goes out. With `needsRead` it waits while
    /// the feed can't be read.
    private func prepared(
        _ plan: PaykitPaymentPlan, for id: PaykitIncomingRequest.ID, to destination: PaykitDestination, wallet: PaykitRequestsWallet,
        needsRead: Bool = false
    ) async throws -> PaykitPaymentPlan {
        var plan = try await invoiced(plan, to: destination, for: id)
        if !needsRead {
            try await readFeedByHand(wallet)
        } else if await (try? readFeedUnlessFresh(wallet, sinceReturn: true)) == nil {
            throw NotStarted.behind
        }
        // As for a Billing Period.
        var request = lock.withLock { lastRequests.record(id.request, of: wallet as AnyObject) }
        if request == nil {
            request = try await wallet.requestNow(id.request)
        }
        plan.note = request?.note
        plan.paysFor = id.journalKey
        plan.payee = id.request.payee
        plan.request = review(id, expiresAtMs: request?.payableUntilMs, allowance: plan.allowance)
        return plan
    }

    func review(_ request: PaykitIncomingRequest) -> PaykitReviewedRequest {
        review(request.id, expiresAtMs: request.expiresAtMs, needsRecord: true)
    }

    /// `allowance` is the record, in hex, of the one that pays it without the user.
    private func review(
        _ id: PaykitIncomingRequest.ID, expiresAtMs: UInt64?, allowance: String? = nil, needsRecord: Bool = false
    ) -> PaykitReviewedRequest {
        let reviewed = PaykitReviewedRequest(
            expiresAtMs: expiresAtMs, now: { [now] in UInt64(now().timeIntervalSince1970 * 1000) },
            isStopped: { [automaticPayments] in allowance.map { automaticPayments().isEnding($0) } ?? false }, needsRecord: needsRecord
        )
        lock.withLock {
            reviewedRequests = reviewedRequests.filter { $0.value() != nil }
            reviewedRequests[id] = { [weak reviewed] in reviewed }
        }
        return reviewed
    }

    /// The wallet closes: a payment that waits to be sent again ends with it, as one sent for the first time does.
    func endRetries() {
        lock.withLock { reviewedRequests.values.compactMap { $0() } }.filter(\.needsRecord).forEach { $0.close() }
    }

    func destinations(
        ofContact publicKey: String, amount: Amount, isEntered: Bool, isPublic: Bool
    ) async throws -> [PaykitDestination] {
        let payee = try Self.peer(publicKey)
        let earlierPayments = lock.withLock { contactPayments[payee, default: 0] }
        let payer = try await openContactPay()
        var destinations = try await destinations(PaykitPreview(judgesAmount: isEntered), isPublic: isPublic, endsWhenSilent: true) {
            try await payer.contactDestinationPreview(payee: payee, amount: amount, options: $0)
        }
        for index in destinations.indices {
            destinations[index].earlierPayments = earlierPayments
        }
        return destinations
    }

    func stoppingWaits<T>(_ ask: () async throws -> T) async throws -> T {
        let stops = Task { [dispatchWait, journal, wallet] in
            await dispatchWait.run(pays: { journal.pays }, stop: { await wallet()?.stopWaitingForDispatch() })
        }
        defer { stops.cancel() }
        return try await withTaskCancellationHandler {
            try await ask()
        } onCancel: {
            stops.cancel()
        }
    }

    /// The journal knows of an earlier payment also after its call was answered and after a restart, until it learns how that ended.
    func contactHold(_ publicKey: String, asked: PaykitPayAgain?) -> PaykitContactHold? {
        guard let payee = try? Self.peer(publicKey) else { return nil }
        guard !lock.withLock({ contactsBeingPaid[payee] != nil }) else { return .underWay }
        // Nobody can pay then, which asking for the contact's details says.
        guard let payer = identity else { return nil }
        do {
            return try hold(of: payee, from: payer, asked: asked)
        } catch {
            Logger.warn("The open payments to a contact not read: \(error)", context: Self.context)
            return .unknown
        }
    }

    /// Read from the journal anew each time, as an earlier payment ends by itself. One that names no payer can be the user's own.
    private func hold(of payee: Data, from payer: Data, asked: PaykitPayAgain?) throws -> PaykitContactHold? {
        let open = try Set(journal.open(to: payee).filter { $0.payer == nil || $0.payer == payer }.map(\.attemptId))
        var again = PaykitPayAgain(payer: payer, payee: payee, attemptIds: open)
        if let asked, try !asked.isBetweenSame(again) || states(of: asked).contains(.paid) {
            again.attemptIds = []
            return .open(again)
        }
        guard !open.contains(where: { journal.pays(of: $0).isRunning }) else { return .underWay }
        return open.isEmpty || asked?.allows(again) == true ? nil : .open(again)
    }

    private static var earlierUnended: PaykitSendRefused {
        PaykitSendRefused(reason: "earlier payment to this contact didn't end yet", message: t("usdt__error_pending"))
    }

    /// Throws while an earlier payment keeps the contact from being paid.
    private func requireAlone(_ payee: Data, from payer: Data, asked: PaykitPayAgain?) throws {
        let hold: PaykitContactHold?
        do {
            hold = try self.hold(of: payee, from: payer, asked: asked)
        } catch {
            // Refused like a payment whose attempt can't be saved.
            Logger.warn("The open payments to a contact not read: \(error)", context: Self.context)
            throw AppError(paymentFailureReason: nil, underlyingError: error)
        }
        if case let .open(again) = hold {
            throw PaykitEarlierPaymentOpen(again: again)
        }
        guard hold == nil else { throw Self.earlierUnended }
    }

    private func states(of again: PaykitPayAgain) throws -> [PaykitMethodAttempt.State] {
        try journal.attempts().filter { again.attemptIds.contains($0.attemptId) }.map(\.state)
    }

    func earlierPayments(_ again: PaykitPayAgain) -> [PaykitMethodAttempt.State] {
        (try? states(of: again)) ?? []
    }

    var paymentEnds: AnyPublisher<Void, Never> {
        journal.ended.eraseToAnyPublisher()
    }

    /// Shows the open payments that left on the node in the activity. The node saves one only after sending it, so it may lack one
    /// the app ended with.
    func showOpenPayments() async {
        for attempt in (try? journal.openNodePayments()) ?? [] {
            guard !Task.isCancelled else { return }
            do {
                try await effects()?.showOpen(attempt)
            } catch {
                Logger.warn("An open payment not shown: \(error)", context: Self.context)
            }
        }
    }

    func payContact(_ publicKey: String, plan: PaykitPaymentPlan) async throws -> PaykitPayment {
        let payee = try Self.peer(publicKey)
        let payment = UUID()
        let isFree = lock.withLock {
            guard contactsBeingPaid[payee] == nil else { return false }
            contactsBeingPaid[payee] = payment
            return true
        }
        guard isFree else { throw Self.earlierUnended }
        return try await untilPaid { [self] hasBegun in
            var isPaid = false
            var warningKept: Task<Void, Never>?
            defer { free(payee, after: payment, isPaid: isPaid, once: warningKept) }
            guard let payer = identity else { throw PaykitRequestsError.walletUnavailable }
            try requireAlone(payee, from: payer, asked: plan.payAgain)
            try await requireProfileStays()
            let answer = try await orderWork {
                try await payNow(payee, from: payer, publicKey: publicKey, plan: plan, hasBegun: hasBegun, isUnanswered: { warningKept = $0 })
            }
            isPaid = answer.result.mayHaveGoneOut
            return answer
        }
    }

    /// The contact can be paid again, `once` the warning that this payment may have gone out is kept: nothing would tell of it before.
    private func free(_ payee: Data, after payment: UUID, isPaid: Bool, once warningKept: Task<Void, Never>?) {
        guard let warningKept else {
            defer { automaticPayments().resumeDeferredNotices() }
            return lock.withLock {
                // Its store can be gone by now, and the next one has payments of its own.
                guard contactsBeingPaid[payee] == payment else { return }
                contactsBeingPaid[payee] = nil
                contactPayments[payee, default: 0] += isPaid ? 1 : 0
            }
        }
        Task {
            await warningKept.value
            free(payee, after: payment, isPaid: isPaid, once: nil)
        }
    }

    private func payNow(
        _ payee: Data, from payer: Data, publicKey: String, plan: PaykitPaymentPlan, hasBegun: @escaping (String) -> Void,
        isUnanswered: (_ warningKept: Task<Void, Never>) -> Void
    ) async throws -> PaykitPayment {
        let contactPay = try await openContactPay()
        let wallet = try await openWallet()
        // Another identity's can have opened since, and the hold was asked for `payer`.
        guard try await wallet.identity() == payer else { throw PaykitRequestsError.walletUnavailable }
        guard let destination = plan.destination else { throw PaykitRequestsError.unnamedDestination }
        // Reviewed before an earlier payment to the contact ended, so the user looks at it again.
        guard destination.earlierPayments == lock.withLock({ contactPayments[payee, default: 0] }) else {
            return PaykitPayment(result: .refused(code: "destination_changed"), attempt: nil)
        }
        if destination.isPublic, try await isPaidPrivately(publicKey, amount: destination.amount) {
            return PaykitPayment(result: .refused(code: "destination_changed"), attempt: nil)
        }
        var plan = plan
        plan.payee = payee
        do {
            plan = try await invoiced(plan, to: destination)
        } catch where !(error is PaykitSendRefused || error is CancellationError) {
            // Its server can be gone because the contact replaced the LNURL, and then the review shows what it lists now. One that
            // gave no answer in time would be asked once more for that.
            let isSilent = ((error as? AppError)?.underlyingError as? URLError)?.code == .timedOut
            guard !isSilent, await isUnlisted(destination, ofContact: publicKey) else { throw error }
            return PaykitPayment(result: .refused(code: "destination_changed"), attempt: nil)
        }
        let asked = plan.payAgain
        do {
            return try await paying(plan, for: nil, wallet: wallet, hasBegun: hasBegun, isUnanswered: isUnanswered) {
                // Again as the last thing, as the earlier payment can go through while this one waits for its turn.
                do {
                    try requireAlone(payee, from: payer, asked: asked)
                } catch {
                    throw NotStarted.heldBack(error)
                }
                return try await contactPay.payWithoutRequest(
                    payee: payee, amount: destination.amount, options: Self.options(paying: destination)
                )
            }
        } catch let NotStarted.heldBack(error) {
            throw error
        }
    }

    func isContact(_ publicKey: String) async throws -> Bool {
        let call = Task { [isSavedContact] in try await isSavedContact(publicKey) }
        defer { call.cancel() }
        // The wallet can be busy for long, and no answer doesn't say that it isn't one.
        guard let answer = try await answerWait.endUnlessSilent(call) else { throw PaykitSendRefused.noAnswer }
        return try answer.get()
    }

    func hasSentList(_ publicKey: String) -> Bool {
        PaykitContactLists.shared.hasSentList(publicKey)
    }

    /// Whether the contact is paid only at its private list now, as when it was saved since the review.
    private func isPaidPrivately(_ publicKey: String, amount: Amount) async throws -> Bool {
        guard try await isContact(publicKey) else { return false }
        do {
            _ = try await destinations(ofContact: publicKey, amount: amount, isEntered: true, isPublic: false)
            return true
        } catch let error as WalletError {
            return try await !PaykitContactPayment.isPaidPublicly(publicKey, refusal: error, host: self)
        }
    }

    func listArrivals(from publicKey: String, within wait: Duration) -> AsyncStream<Void> {
        let (arrivals, continuation) = AsyncStream<Void>.makeStream()
        let contact = try? Self.peer(publicKey)
        let observer = NotificationCenter.default.publisher(for: Self.listArrivedNotification)
            .filter { $0.object as? Data == contact }
            .sink { _ in continuation.yield() }
        let end = Task {
            try await Task.sleep(for: wait)
            continuation.finish()
        }
        continuation.onTermination = { _ in
            observer.cancel()
            end.cancel()
        }
        return arrivals
    }

    /// Tells whoever waits for a contact's list which ones a read of the feed brought.
    static func noteLists(in events: [WalletEvent]) {
        for sender in listSenders(in: events) {
            NotificationCenter.default.post(name: listArrivedNotification, object: sender)
        }
    }

    /// Whose private lists a read of the feed brought.
    static func listSenders(in events: [WalletEvent]) -> [Data] {
        senders(of: "paykit.private_payment_list", in: events)
    }

    /// Who asked for a payment in what a read of the feed brought.
    static func requestSenders(in events: [WalletEvent]) -> [Data] {
        senders(of: "paykit.payment_request", in: events)
    }

    private static func senders(of kind: String, in events: [WalletEvent]) -> [Data] {
        events.compactMap {
            guard case let .inbox(.messageReceived(_, _, received, _, sender)) = $0.data, received == kind else { return nil }
            return sender
        }
    }

    /// Whether the contact surely no longer lists `destination`, or lists another way to pay beside one that can't be reached.
    private func isUnlisted(_ destination: PaykitDestination, ofContact publicKey: String) async -> Bool {
        do {
            return try await !destinations(
                ofContact: publicKey, amount: destination.amount, isEntered: true, isPublic: destination.isPublic
            ).contains { $0.endpoint == destination.endpoint && $0.payload == destination.payload }
        } catch let error as WalletError where Self.failure(of: error)?.code() == "no_private_lists" {
            return true
        } catch {
            Logger.warn("A contact's details not read again: \(PaykitWalletService.describe(error))", context: Self.context)
            return false
        }
    }

    /// `plan` with the invoice of the LNURL it pays. It is asked for before Paykit is told to pay: Paykit waits only so long for the
    /// payment method, and a slow server would use that up. So without one nothing changed for `id`, the request or Billing Period it pays.
    private func invoiced(
        _ plan: PaykitPaymentPlan, to destination: PaykitDestination, for id: PaykitIncomingRequest.ID? = nil
    ) async throws -> PaykitPaymentPlan {
        guard destination.kind == .lnurl, let msats = PaykitBitcoin.msats(destination.amount) else { return plan }
        var plan = plan
        do {
            plan.lnurlInvoice = try await lnurl.invoice(lnurl: destination.payload, amountMsats: msats, comment: plan.lnurlComment)
        } catch {
            if let id {
                lock.withLock { _ = neverMade.insert(id) }
            }
            guard !(error is PaykitSendRefused) else { throw error }
            try Task.checkCancellation()
            Logger.warn("No invoice from an LNURL: \(error)", context: Self.context)
            throw AppError(paymentFailureReason: nil, underlyingError: error)
        }
        return plan
    }

    /// Reads the feed before a payment by hand, as for its review. It goes on when its caller is cancelled, so that without an
    /// answer the request is payable again.
    private func readFeedByHand(_ wallet: PaykitRequestsWallet) async throws {
        try await Task { try await readFeedForReview(wallet) }.value
    }

    /// Reads the feed before the review of a payment by hand, until its caller is cancelled. Throws once Paykit's server gives no
    /// answer: Paykit needs it for the payment too, and would only wait for it anew, so it isn't told to pay. A read that fails
    /// otherwise doesn't stop a payment the user makes.
    private func readFeedForReview(_ wallet: PaykitRequestsWallet) async throws {
        try Task.checkCancellation()
        var isAnswered = try await isReadToPayAnswered(wallet)
        if isAnswered == false {
            // One that only lost its connection gets its answer over the next one.
            isAnswered = try await isReadToPayAnswered(wallet)
        }
        guard isAnswered == true else {
            Logger.warn("No answer from Paykit's server before a payment", context: Self.context)
            throw NothingSent(code: Self.noAnswer)
        }
    }

    /// Nil once the read went on for too long without any sign of an answer.
    private func isReadToPayAnswered(_ wallet: PaykitRequestsWallet) async throws -> Bool? {
        switch try await readForUser(wallet) {
        case nil: nil
        case .success: true
        case let .failure(error): !PaykitWalletService.hadNoAnswer(error)
        }
    }

    func isFeedReadable() async throws -> Bool {
        guard case let .success(end) = try await readForUser(openWallet()) else { return false }
        return end != .stopped && end != .accountGone
    }

    private func readForUser(_ wallet: PaykitRequestsWallet) async throws -> Result<PaykitFeedReadEnd, Error>? {
        try await answerWait.endUnlessSilent(joinReadToPay(wallet))
    }

    /// The read goes on when nobody waits for it any more, and the next payment joins it: the wallet makes only one at a time.
    private func joinReadToPay(_ wallet: PaykitRequestsWallet) -> Task<PaykitFeedReadEnd, Error> {
        lock.withLock {
            if let readToPay, readToPay.wallet === wallet as AnyObject {
                return readToPay.end
            }
            let end = Task {
                defer {
                    lock.withLock {
                        if readToPay?.wallet === wallet as AnyObject {
                            readToPay = nil
                        }
                    }
                    automaticPayments().resumeDeferredNotices()
                }
                return try await readFeedUnlessFresh(wallet)
            }
            readToPay = (wallet as AnyObject, end)
            return end
        }
    }

    /// Reads the feed to its end right before a payment, unless it was just read, so a request cancelled meanwhile isn't
    /// paid. With `sinceReturn` one from before the app came back or another read failed doesn't count. Throws why it couldn't be read.
    private func readFeedUnlessFresh(_ wallet: PaykitRequestsWallet, sinceReturn: Bool = false) async throws -> PaykitFeedReadEnd {
        let isFresh = lock.withLock {
            guard let lastRead, isNew(lastRead, of: wallet) else { return false }
            return lastRead.end == .complete && (!sinceReturn || lastRead.returns == returns)
        }
        guard !isFresh else { return .complete }
        do {
            var end = PaykitFeedReadEnd.more
            for _ in 0 ..< Self.maxFeedReads where end == .more {
                end = try await wallet.catchUp()
                await stopEndedPayments(wallet)
            }
            return end
        } catch {
            Logger.warn("Paykit feed not read before a payment: \(PaykitWalletService.describe(error))", context: Self.context)
            throw error
        }
    }

    /// The caller holds `lock`.
    private func isNew(_ read: FeedRead, of wallet: PaykitRequestsWallet) -> Bool {
        read.wallet === wallet as AnyObject && (0 ..< Self.freshRead).contains(now().timeIntervalSince(read.at))
    }

    /// Whether a payment under an Allowance may go by the last read of the feed: whom the user keeps as a contact and what the Allowance
    /// allows can have changed elsewhere since an older one, while the app was away and since a read that failed.
    private func hasNewRead(of wallet: PaykitRequestsWallet) -> Bool {
        lock.withLock { lastRead.map { isNew($0, of: wallet) && $0.returns == returns } == true }
    }

    /// Every way to pay whose review shows all that Paykit wants the user to have seen, the wallet's first choice first. That it
    /// goes to a blocked payee is never shown, so such a payment has none. Only with `isReviewed`, as the review says so, has one
    /// any that may be paid already since the server lost the account. With `endsWhenSilent` it throws `noAnswer` once Paykit goes on for
    /// too long without any sign of an answer, and a late one is dropped.
    private func destinations(
        _ preview: PaykitPreview, isPublic: Bool = false, held: PaymentRefusal? = nil, isReviewed: Bool = false, endsWhenSilent: Bool = false,
        _ ask: @escaping (PaymentOptions) async throws -> [ShownDestination]
    ) async throws -> [PaykitDestination] {
        func ways(_ confirmed: [PaymentRefusal]) async throws -> [ShownDestination] {
            let options = PaymentOptions(
                endpoint: nil, listApp: nil, publicEndpointsConfirmed: isPublic, unconfirmedIdentityConfirmed: false,
                confirmedRefusals: confirmed
            )
            guard endsWhenSilent else {
                return try await plans.previewing(preview) { try await ask(options) }
            }
            // Its turn lasts until Paykit answers, also when nobody waits for that any more. One that still waits for its turn then
            // isn't asked.
            let call = Task { [plans] in
                try await plans.previewing(preview) { try await ask(options) }
            }
            defer { call.cancel() }
            guard let end = try await answerWait.endUnlessSilent(call) else { throw PaykitSendRefused.noAnswer }
            return try end.get()
        }
        var confirmed = held.map { [$0] } ?? []
        let shown: [ShownDestination]
        do {
            shown = try await ways(confirmed)
        } catch let error as WalletError where isReviewed {
            guard let doubt = doubtSinceLoss(error), let paysFor = preview.paysFor, ownPayments()?.contains(paysFor) == false
            else { throw error }
            confirmed.append(doubt)
            shown = try await ways(confirmed)
        }
        await PaykitActionsUnderWay.shared.finishedStepOfCall()
        let reviewable = shown.filter { $0.confirmations.allSatisfy(PaykitDestination.isShownInReview) }
        guard shown.isEmpty || !reviewable.isEmpty else {
            throw PaykitSendRefused(reason: "blocked", message: t("wallet__contact_pay_refused"))
        }
        let destinations = reviewable.map {
            PaykitDestination(
                appId: $0.appId, endpoint: $0.identifier, payload: $0.payload, payloadHash: $0.payloadHash, amount: $0.amount,
                isPublic: isPublic, confirmations: confirmed + $0.confirmations
            )
        }
        return await withoutRefusingLnurls(destinations, judgesAmount: preview.judgesAmount)
    }

    /// Leaves out an LNURL that can't be read, also as its service gives no answer, or that doesn't take the amount, while there is
    /// another way to pay.
    private func withoutRefusingLnurls(_ destinations: [PaykitDestination], judgesAmount: Bool) async -> [PaykitDestination] {
        guard destinations.count > 1 else { return destinations }
        var payable: [PaykitDestination] = []
        for destination in destinations {
            if destination.kind == .lnurl {
                let limits = try? await lnurl.limits(destination.payload)
                await PaykitActionsUnderWay.shared.finishedStepOfCall()
                guard let limits else { continue }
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

    /// `isShown` when the screen that pays shows how it ends, and `isUnanswered` is told when nothing says yet whether it went out.
    private func paying(
        _ plan: PaykitPaymentPlan, for id: PaykitIncomingRequest.ID?, wallet: PaykitRequestsWallet, isShown: Bool = true,
        hasBegun: @escaping (String) -> Void = { _ in }, isUnanswered: (_ warningKept: Task<Void, Never>) -> Void = { _ in },
        _ body: () async throws -> PaymentResult
    ) async throws -> PaykitPayment {
        // A call that gives no answer, as when the wallet closes, decided nothing.
        var end = PaykitPaymentResumes.CallEnd.undecided
        let begun = OSAllocatedUnfairLock<String?>(initialState: nil)
        var attemptId: String? {
            begun.withLock { $0 }
        }
        resumes.callBegan()
        defer { resumes.callEnded(end, attemptId: attemptId) }
        let screen = UUID()
        defer { lock.withLock { paymentsOnScreen[screen] = nil } }
        Logger.info("Paykit is asked to pay: \(plan.rail.rawValue)", context: Self.context)
        var answer = "error"
        defer { Logger.info("Paykit answered a payment: \(answer)", context: Self.context) }
        // However it ended, the call's own answer tells it now.
        defer {
            if let attemptId {
                journal.stopWaiting(for: attemptId)
            }
        }
        let removals = ToastWindowManager.paymentToastRemovals
        var result: PaykitPayResult
        do {
            result = try await decide(wallet: wallet, isShown: isShown, hasBegun: { attemptId != nil }) {
                try await plans.during(plan, hasBegun: { [resumes, journal, effects] id in
                    begun.withLock { $0 = id }
                    resumes.callBegan(attemptId: id)
                    if plan.allowance != nil, let payee = plan.payee {
                        // As by hand, the user doesn't wait for what Paykit writes once the payment method has paid.
                        journal.whenPaid(id) { effects()?.tellPaid($0, to: payee, removals: removals) }
                    }
                    hasBegun(id)
                }) {
                    // Not while it waits for its turn, as nothing in the feed is about it until then.
                    lock.withLock { paymentsOnScreen[screen] = isShown ? begun : nil }
                    PaykitDispatchWait.handsOver()
                    let answer = try await body()
                    if attemptId == nil, case let .outcome(outcome) = answer.decision {
                        plans.refuse(attemptId: PaykitOutcomeRank.attemptId(outcome))
                    }
                    return answer
                }
            }
            // What the payment method sent isn't unsent because Paykit failed after that.
            if !result.mayHaveGoneOut, let attemptId, (try? journal.attempt(attemptId))?.state == .paid {
                result = .unknown
            }
            end = result.isDecided ? .decided : .undecided
        } catch let error as NotStarted {
            end = .notMade
            throw error
        } catch let error as NothingSent {
            // Paykit may still hold the payment as one being made, so it is asked soon, which ends that.
            result = .refused(code: error.code)
            // Nothing changed, so paying it again waits for no read of the requests.
            if error.code == Self.waitEnded, let id {
                lock.withLock { _ = neverMade.insert(id) }
            }
        } catch where attemptId != nil {
            // The method had begun to pay, so an error that decides nothing, as when the wallet closes, may hide a payment.
            Logger.warn("A Paykit payment ended without an answer: \(PaykitWalletService.describe(error))", context: Self.context)
            result = .unknown
        }
        answer = result.kind
        if result == .unknown, let warning = keepUnanswered(attemptId, for: id, wallet: wallet) {
            isUnanswered(warning.kept)
            if await !isStillWatched(isShown) {
                _ = await warning.firstTry.value
            }
        }
        let attempt = (attemptId ?? result.attemptId).flatMap { try? journal.attempt($0) }
        return PaykitPayment(result: result, attempt: attempt, unreadAttemptId: attempt == nil ? attemptId : nil)
    }

    /// Keeps the warning that a payment may have gone out, unless the method knows that it didn't or its outcome came
    /// meanwhile. Nothing went out when the method never began one.
    /// Its place among the outcomes is taken before this returns, so none told later overtakes it. An outcome ahead of it can hold up
    /// the `firstTry` for long. One that can't be written is tried again until it is `kept`, the method knows how the payment ended or
    /// its `wallet` closed: the next one that opens asks. Nil when there is none to keep.
    private func keepUnanswered(
        _ attemptId: String?, for id: PaykitIncomingRequest.ID?, wallet: PaykitRequestsWallet
    ) -> (firstTry: Task<Bool, Never>, kept: Task<Void, Never>)? {
        // Looked at first, as this one needs no place among them.
        guard let attemptId, (try? journal.attempt(attemptId))?.state != .failed else { return nil }
        let firstTry = tryToKeepUnanswered(attemptId, for: id)
        let kept = Task {
            var isKept = await firstTry.value
            while !isKept {
                await warningPause()
                isKept = await tryToKeepUnanswered(attemptId, for: id, againIn: wallet).value
            }
        }
        return (firstTry, kept)
    }

    /// Answers whether nothing is left to try.
    private func tryToKeepUnanswered(
        _ attemptId: String, for id: PaykitIncomingRequest.ID?, againIn payer: PaykitRequestsWallet? = nil
    ) -> Task<Bool, Never> {
        let kept = nextOutcomeTask { [wallet, journal, ledger, effects] in
            if let payer {
                // A close waits for this one, so it never gets into what the next identity keeps.
                guard let open = await wallet(), open as AnyObject === payer as AnyObject else { return }
            }
            guard let attempt = try journal.attempt(attemptId), attempt.state != .failed, payer == nil || attempt.state != .paid,
                  try ledger.load()[attemptId] ?? .open < .needsCheck
            else { return }
            try await effects()?.keepUnanswered(attempt, for: id)
        }
        return Task {
            defer { notifyChanged() }
            do {
                try await kept.value
                return true
            } catch {
                Logger.warn("Can't keep that a Paykit payment may have gone out: \(error)", context: Self.context)
                return false
            }
        }
    }

    /// Whether somebody still looks at this payment. A review closed meanwhile shows nothing any more.
    private func isStillWatched(_ isShown: Bool) async -> Bool {
        guard isShown else { return false }
        return await PaykitDispatchWait.isShown()
    }

    private func decide(
        wallet: PaykitRequestsWallet, isShown: Bool, hasBegun: () -> Bool, _ pay: () async throws -> PaymentResult
    ) async throws -> PaykitPayResult {
        let decision: PaymentDecision
        let pauseVersion = PaykitWalletPause.shared.version
        let removals = ToastWindowManager.paymentToastRemovals
        do {
            decision = try await reads.changing(pay).decision
        } catch let error as WalletError where Self.isRecovery(error) || Self.leavesPaymentOpen(error) {
            decision = .error(error: error)
        }
        storeChanged()
        notifyChanged()
        switch decision {
        case let .outcome(outcome):
            // The payment is decided; an outcome not handled now comes back from the feed and is handled there.
            let handling = nextOutcomeTask {
                do {
                    try await self.handleOutcomesInOrder([outcome], wallet: wallet, removals: removals) { _ in isShown }
                } catch {
                    Logger.warn("Paykit payment outcome not handled yet: \(PaykitWalletService.describe(error))", context: Self.context)
                }
            }
            // Handling one asks the wallet, which can be busy for long. Whoever watches a payment that paid isn't kept waiting for
            // that, as Paykit has it recorded and doesn't pay it again. Nor are they for one still open, as handling it changes
            // nothing that they see.
            let rank = PaykitOutcomeRank(outcome)
            if await !isStillWatched(isShown) || (rank != .paid && rank != .open) {
                _ = await handling.result
            }
            return .outcome(outcome)
        case let .error(error):
            PaykitWalletPause.shared.isTold(by: error, at: pauseVersion)
            // Paykit hands a payment to the method last, so nothing went out before the method began, unless Paykit kept something
            // that it still sends.
            if !hasBegun() {
                switch error {
                case .Storage: throw error
                case let .OutcomeUnknown(failure) where failure.keptBatch() == nil:
                    Logger.warn("Paykit gave no answer before a payment began: code=\(failure.code())", context: Self.context)
                    throw NothingSent(code: failure.code())
                // Paykit ended the wait for the user's Dispatch, so the same can be paid again at once.
                case let .RetryLater(failure) where failure.code() == Self.waitEnded:
                    throw NothingSent(code: failure.code())
                default: break
                }
            }
            if Self.leavesPaymentOpen(error) {
                Logger.warn("Paykit can't tell whether a payment went out: \(PaykitWalletService.describe(error))", context: Self.context)
                return .unknown
            }
            // Nobody looks at an automatic payment, so it waits when its attempt failed for something that a later read can lift.
            if !isShown, let cause = Self.attemptedFailure(error)?.code, PaykitAutomaticPayments.waitingCodes.contains(cause) {
                return .refused(code: cause)
            }
            guard let refusal = Self.refusal(error) else { throw error }
            return refusal
        }
    }

    /// Why Paykit closed the attempt it had written, with nothing paid; nil when `error` is no such failure.
    private static func attemptedFailure(_ error: WalletError) -> PaymentRefusal? {
        if case let .Recovery(failure) = error {
            return failure.refusal()?.attemptedFailure()
        }
        return failure(of: error)?.refusal()?.attemptedFailure()
    }

    /// How a payment ends that Paykit refused with `error`; nil for an error that names no refusal, as when it can't tell what
    /// went out.
    static func refusal(_ error: WalletError) -> PaykitPayResult? {
        if case let .Recovery(failure) = error {
            return .refused(code: failure.code())
        }
        guard let failure = failure(of: error) else { return nil }
        Logger.warn("Paykit refused paying a request: code=\(failure.code())", context: context)
        let refusal = failure.refusal()
        if case .mayBePaid = (refusal?.attemptedFailure() ?? refusal)?.kind() {
            return .mayBePaid
        }
        // Paykit's last check before handing the payment over found the payee's details replaced or withdrawn, or the request
        // ended, so nothing went out.
        if let cause = refusal?.attemptedFailure() {
            if case .destination = cause.kind() {
                return .refused(code: "destination_changed")
            }
            if endedCodes.contains(cause.code) {
                return .refused(code: cause.code)
            }
        }
        return .refused(code: failure.code())
    }

    /// Whether a request may have gone out despite `error`. After any other answer Paykit kept none, and sends none later.
    private static func leavesRequestOpen(_ error: WalletError) -> Bool {
        guard case let .OutcomeUnknown(failure) = error else { return false }
        return failure.code() == "maybe_sent"
    }

    private static func isRecovery(_ error: WalletError) -> Bool {
        if case .Recovery = error {
            return true
        }
        return false
    }

    /// Whether a payment may have gone out despite `error`. Paykit answers one that may have with its outcome, also when the
    /// wallet stopped meanwhile, so an error that names what failed paid nothing.
    private static func leavesPaymentOpen(_ error: WalletError) -> Bool {
        switch error {
        case .OutcomeUnknown, .Storage: true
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
        // Before Paykit hears of it, so it stays in the list when the answer fails or the app ends first: it doesn't open on its own,
        // and no Allowance pays it.
        if let identity = openIdentity() {
            // The sheets note there what they show, too.
            await MainActor.run { [shown] in shown.markShown(PaykitIncomingRequest.ID(request: id), identity: identity) }
        }
        automaticPayments().leaveToUser(id)
        try await stop(id) { wallet in
            do {
                return try await wallet.rejectRequest(id: id, reason: nil)
            } catch let WalletError.NotSent(failure) where failure.code() == "already_accepted" {
                // An earlier payment accepted the request and then failed, and Paykit ends an accepted one with a cancel.
                return try await wallet.cancelRequest(id: id, reason: nil)
            }
        }
    }

    @discardableResult
    func endSubscription(_ id: RequestId) async throws -> Bool {
        do {
            return try await cancelNow(id)
        } catch where Self.waitsBehindKept(error) {
            return true
        }
    }

    /// Unlike `endSubscription` it fails where only something kept earlier is still to send: nothing of this end was kept.
    @discardableResult
    private func cancelNow(_ id: RequestId) async throws -> Bool {
        try await stop(id) { try await $0.cancelRequest(id: id, reason: nil) }
    }

    /// Whether Paykit sent and kept nothing of the call that failed, as what it kept earlier goes first. The error's code is about that.
    static func waitsBehindKept(_ error: Error) -> Bool {
        guard case let WalletError.NotSent(failure) = error, case .keptBatchesAhead = failure.dispatchRefusal()?.kind() else { return false }
        return true
    }

    /// Returns whether Paykit kept the answer.
    @discardableResult
    private func stop(_ id: RequestId, answer: (PaykitRequestsWallet) async throws -> String) async throws -> Bool {
        // Before Paykit hears of it, so a payment being prepared stops. A subscription that ends takes the payments of its
        // periods with it.
        lock.withLock { reviewedRequests.filter { $0.key.request == id }.compactMap { $0.value() } }.forEach { $0.close() }
        let end = try await orderWork {
            let wallet = try await openWallet()
            let end = try await ending { try await answer(wallet) }
            if end == .kept {
                lock.withLock { _ = keptEnds.insert(id) }
            }
            return end
        }
        notifyChanged()
        // As after an acceptance.
        Task { await refreshReminders() }
        if end == .before {
            throw PaykitRequestsError.requestUnavailable
        }
        return end == .kept
    }

    /// Makes a call that can leave a message for a contact, and has that sent unless its answer says that it did nothing.
    private func sending<T>(
        isRepeated: Bool = false, isKept: (T) -> Bool = { _ in false }, didNothing: (T) -> Bool = { _ in false },
        _ call: () async throws -> T
    ) async throws -> T {
        do {
            let answer = try await reads.changing(call)
            if isKept(answer) {
                requestKept()
            } else if !didNothing(answer) {
                storeChanged()
            }
            return answer
        } catch {
            callFailed(error, isRepeated)
            throw error
        }
    }

    private enum RequestEnd {
        case sent
        /// Paykit sends it later. The request counts as ended all the same, as the user would else end it a second time.
        case kept
        /// The request had ended before the call.
        case before
    }

    /// Ends a request, which one of `endedCodes` refuses for a request that had ended before.
    private func ending(
        endedCodes: Set<String> = PaykitWalletRequests.endedCodes, _ call: () async throws -> String
    ) async throws -> RequestEnd {
        do {
            _ = try await sending(call)
            return .sent
        } catch where PaykitWalletService.isKept(error) {
            Logger.warn("Paykit ends a request at its next read of the feed: \(PaykitWalletService.describe(error))", context: Self.context)
            return .kept
        } catch let WalletError.Permanent(failure) where endedCodes.contains(failure.code()) {
            return .before
        }
    }

    /// Closes the requests that can't be paid any more, so a payment of one still being prepared stops before it goes out.
    private func closeEndedRequests(_ wallet: PaykitRequestsWallet) async throws {
        let beingPrepared = lock.withLock { reviewedRequests.compactMapValues { $0() } }
        guard !beingPrepared.isEmpty else { return }
        // What one list tells counts as soon as it is read, also when the next one takes long or can't be read.
        var failure: Error?
        func entries<Entry>(_ read: () async throws -> [Entry]) async -> [Entry] {
            do {
                return try await read()
            } catch {
                failure = error
                return []
            }
        }
        func close(_ isOver: (_ id: PaykitIncomingRequest.ID, _ needsRecord: Bool) -> Bool) {
            for (id, reviewed) in beingPrepared where isOver(id, reviewed.needsRecord) {
                reviewed.close()
            }
        }
        let blocked = await entries { try await reads.blockedCounterparties(of: wallet) }
        close { id, _ in blocked.contains(id.request.payee) }
        let oneTime = await entries { try await reads.requests(of: wallet).entries }
        // A payment under way here shows as being paid until it ended, so a paid request was paid another way. One whose record
        // contradicts itself may have been canceled.
        let ended = oneTime
            .filter { [.cancelled, .rejected, .paid].contains($0.status) || $0.divergent || $0.receipt != nil }
            .map { PaykitIncomingRequest.ID(request: $0.id) }
        close { id, needsRecord in
            ended.contains(id) || (needsRecord && id.periodStart == nil && !oneTime.contains { $0.id == id.request })
        }
        let recurring = await entries { try await reads.recurringRequests(of: wallet).entries }
        let stopped = Set(recurring.filter { [.cancelled, .rejected].contains($0.status) || $0.isUnavailable }.map(\.id))
        let paidPeriods = recurring.flatMap { request in
            request.periods.filter(\.paid).map { PaykitIncomingRequest.ID(request: request.id, periodStart: $0.billingPeriod.startsAt) }
        }
        close { id, needsRecord in
            stopped.contains(id.request) || paidPeriods.contains(id)
                || (needsRecord && id.periodStart != nil && !recurring.contains { $0.id == id.request })
        }
        if let failure {
            throw failure
        }
    }

    // MARK: Payee

    func sendRequest(
        to payer: String, offer: PaykitRequestOffer, note: String, expiresAt: Date?, as send: PaykitRequestSend = PaykitRequestSend()
    ) async throws -> PaykitSentRequest {
        let price = offer.price
        guard price.atomic > 0, !offer.endpoints.isEmpty, offer.hasEveryRate else { throw PaykitRequestsError.requestUnavailable }
        if let expiresAt, expiresAt <= now() {
            throw PaykitRequestsError.requestExpired
        }
        var order = PaykitSentRequest(
            id: UUID(), payer: payer, sats: price.asset == .btc ? price.atomic : offer.sats, note: note, createdAt: now(), expiresAt: expiresAt,
            invoice: offer.endpoints.first { $0.identifier == PaykitBitcoin.lightningBolt11 }?.payload,
            address: offer.endpoints.first { PaykitBitcoin.isOnchain($0.identifier) }?.payload
        )
        order.usdCents = price.asset == .usd ? price.atomic : nil
        order.usdtUnits = offer.usdtUnits
        let wallet = try await openWallet()
        order.appId = try? await wallet.appId()
        return try await sendOrder(
            order, as: send, from: wallet, amount: price.wire, endpoints: offer.endpoints,
            conversion: offer.rates.isEmpty ? nil : .fixed(rates: offer.rates)
        )
    }

    /// Its terms name no address: the payer pays each period to what this wallet's private list for it has then.
    func sendSubscription(
        _ draft: PaykitSubscriptionDraft, to payer: String, as send: PaykitRequestSend = PaykitRequestSend()
    ) async throws -> PaykitSentRequest {
        guard draft.amount.atomic > 0, !draft.trimmedName.isEmpty,
              let endpoints = draft.acceptedPaymentEndpointIdentifiers, !endpoints.isEmpty
        else { throw PaykitRequestsError.requestUnavailable }
        let expiresAt = draft.expiration.date(from: now())
        // USDT counts as one dollar, so a dollar price needs no market rate.
        let rates = try PaykitRequestPricing.rates(requested: draft.amount.asset, endpoints: endpoints, market: nil, at: now())
        let wallet = try await openWallet()
        var metadata = try draft.metadataJson(iconURI: draft.iconData == nil ? nil : PaykitSubscriptionDraft.reservedIconURI)
        if let icon = draft.iconData {
            // The wallet itself refuses only the proposal, when the icon is public already.
            guard !PaykitWalletPause.shared.stands else { throw PaykitRequestsError.walletPaused }
            let identity = try await PaykitWalletContacts.publicKey(wallet.identity())
            // It can have ended while the wallet opened.
            try send.checkGoesOn()
            metadata = try await draft.metadataJson(iconURI: uploadIcon(icon, identity))
            guard expiresAt > now() else { throw PaykitRequestsError.requestExpired }
        }
        var order = PaykitSentRequest(
            id: UUID(), payer: payer, sats: draft.amount.asset == .btc ? draft.amount.atomic : 0, note: draft.trimmedName,
            createdAt: now(), expiresAt: expiresAt, invoice: nil, address: nil
        )
        order.usdCents = draft.amount.asset == .usd ? draft.amount.atomic : nil
        order.frequency = draft.frequency
        order.metadataJson = metadata
        do {
            return try await sendOrder(
                order, as: send, from: wallet, amount: order.price.wire, endpoints: nil, acceptedEndpointIdentifiers: endpoints,
                conversion: rates.isEmpty ? nil : .fixed(rates: rates),
                recurrence: draft.frequency.recurrence(startingAt: order.createdAt)
            )
        } catch PaykitRequestsError.noteTooLong {
            throw PaykitRequestsError.subscriptionTooLong
        } catch let WalletError.InvalidInput(field) where field == "payment_reference" {
            throw PaykitRequestsError.subscriptionTooLong
        }
    }

    private func sendOrder(
        _ order: PaykitSentRequest,
        as send: PaykitRequestSend,
        from wallet: PaykitRequestsWallet,
        amount: Amount,
        endpoints: [ListEndpoint]?,
        acceptedEndpointIdentifiers: [String]? = nil,
        conversion: RequestConversion? = nil,
        recurrence: Recurrence? = nil
    ) async throws -> PaykitSentRequest {
        guard PaykitPaymentReference.fits(order.note) else { throw PaykitRequestsError.noteTooLong }
        let draft = RequestDraft(
            amount: amount,
            destination: endpoints.map { .endpoints(endpoints: $0) } ?? .any,
            paymentReference: PaykitPaymentReference.make(note: order.note, orderId: order.id),
            proposalExpiresAtMs: order.proposalExpiresAtMs,
            paymentDeadlineMs: order.paymentDeadlineMs,
            acceptedEndpointIdentifiers: acceptedEndpointIdentifiers,
            conversion: conversion,
            recurrence: recurrence,
            periodDeadlineS: nil,
            perPeriodEndpoints: false,
            metadataJson: order.metadataJson,
            inviteCode: nil
        )
        let sent = try await orderWork { try await sendNow(order, as: send, from: wallet, draft: draft) }
        return await tried(sent, wallet)
    }

    private func sendNow(
        _ order: PaykitSentRequest, as send: PaykitRequestSend, from wallet: PaykitRequestsWallet, draft: RequestDraft
    ) async throws -> PaykitSentRequest {
        var order = order
        let peer: Data
        do {
            peer = try PaykitWalletContacts.peer(order.payer)
        } catch {
            throw PaykitRequestsError.invalidPublicKey
        }
        // The identity can have signed out, and another in, since the user sent it.
        guard try await openWallet() as AnyObject === wallet as AnyObject else { throw PaykitRequestsError.walletUnavailable }
        // The order is kept before the request goes out, so a crash in between can still be matched (host guide,
        // "Selling with a request").
        try send.save(order) {
            try mutateOrders {
                $0.append(order)
                sendsInFlight.insert(order.id)
            }
        }
        defer {
            lock.withLock { _ = sendsInFlight.remove(order.id) }
            automaticPayments().resumeDeferredNotices()
        }
        // The user can have left the screen, so the lists show it from now on.
        notifyChanged()
        // Once the user waited, a request without an answer is kept instead. Paykit takes that only while the first try is under way.
        let impatience = Task {
            while await (try? Task.sleep(for: send.answerLimit)) != nil {
                wallet.stopWaitingForFirstTry()
            }
        }
        defer { impatience.cancel() }
        let sent: SentRequest
        do {
            sent = try await sending(isKept: {
                guard case .kept = $0.delivery else { return false }
                return true
            }) {
                try await wallet.sendRequest(to: peer, draft: draft)
            }
        } catch {
            switch error as? WalletError {
            // The call was cut short. The request may be out, so it stays listed, and the next wallet's feed decides.
            case .Closed: return order
            case let refusal? where !Self.leavesRequestOpen(refusal):
                try? endRefused(order.id, as: send)
                throw Self.failure(of: refusal)?.code() == Self.notAdmittedCode ? PaykitRequestsError.contactCantReceive : error
            default:
                return try await lookedUp(order, as: send, after: error, wallet: wallet)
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

    /// `order` as it stands once Paykit tried its request, which it does right after the call that keeps it. The payer's server can
    /// take long to answer: the screen that sent it goes on before that, see `PaykitRequestSend`, and no other send waits for it.
    private func tried(_ order: PaykitSentRequest, _ wallet: PaykitRequestsWallet) async -> PaykitSentRequest {
        guard order.status == .sending, let msgId = order.msgId else { return order }
        do {
            guard let delivery = try await wallet.messageDeliveryAfterTry(msgId: msgId), Self.status(sending: delivery) != .sending else {
                return order
            }
        } catch {
            Logger.debug("The first try of a Paykit request not followed: \(PaykitWalletService.describe(error))", context: Self.context)
            return order
        }
        await followDeliveries(wallet)
        return (try? lock.withLock { try orders.load() })?.first { $0.id == order.id } ?? order
    }

    /// What became of `order`, whose send ended in `error` without saying whether the request went out. Asking again would
    /// send the payer a second one, so this throws only once the wallet's records show that there is no first one. While
    /// they can't, the order stays sending, and the feed decides it later.
    private func lookedUp(
        _ order: PaykitSentRequest, as send: PaykitRequestSend, after error: Error, wallet: PaykitRequestsWallet
    ) async throws -> PaykitSentRequest {
        if error is CancellationError {
            return order
        }
        Logger.warn("A Paykit request's send ended unclear: \(PaykitWalletService.describe(error))", context: Self.context)
        let activity: Activity
        let saved: [PaykitSentRequest]
        do {
            guard let read = try await activityOfWholeFeed(wallet) else { return order }
            activity = read
            saved = try lock.withLock { try orders.load() }
        } catch {
            Logger.warn("A Paykit request's send not looked up: \(PaykitWalletService.describe(error))", context: Self.context)
            return order
        }
        guard let record = Self.record(of: order, in: activity.records, orders: saved) else {
            guard activity.lacks(order, at: now()) else { return order }
            try? endRefused(order.id, as: send)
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

    private struct Activity {
        let records: [PayeeRequest]
        /// False while the wallet holds records it can't open, any of which may be of a request it sent.
        let isWhole: Bool
        /// Whether payments whose records moved to the homeserver are still to load.
        let isLoading: Bool

        /// Whether no record of `order`, which `records` don't have, is there. One still to load can be of a one-time
        /// request that is past its expiry or has none.
        func lacks(_ order: PaykitSentRequest, at date: Date) -> Bool {
            isWhole && !(isLoading && order.frequency == nil && order.expiresAt.map { $0 <= date } ?? true)
        }
    }

    /// What this wallet sold, once its feed was read to the end; nil while something may still be missing.
    private func activityOfWholeFeed(_ wallet: PaykitRequestsWallet) async throws -> Activity? {
        guard try await readWholeFeed(wallet) == .complete else { return nil }
        return try await ownActivity(wallet)
    }

    /// Reads the feed until a read has nothing more to go on with, `more` when it still has after `atMost` reads.
    private func readWholeFeed(
        _ wallet: PaykitRequestsWallet, atMost: Int = maxFeedReads, beforeRead: () throws -> Void = {},
        afterRead: () -> Void = {}
    ) async throws -> PaykitFeedReadEnd {
        for _ in 0 ..< atMost {
            try beforeRead()
            let end = try await wallet.catchUp()
            afterRead()
            await stopEndedPayments(wallet)
            guard end == .more else { return end }
        }
        return .more
    }

    /// Paykit recorded nothing of the order. It goes while the screen that sent it still waits and tells so, as the user sends it again
    /// from there. Else they may have seen it listed, so it stays as one that failed.
    private func endRefused(_ id: UUID, as send: PaykitRequestSend) throws {
        let isAwaited = send.refuse()
        try mutateOrders { orders in
            if isAwaited {
                orders.removeAll { $0.id == id }
            } else if let index = orders.firstIndex(where: { $0.id == id }) {
                orders[index].status = .failed
            }
        }
        notifyChanged()
    }

    func sentRequests() async throws -> [PaykitSentRequest] {
        let wallet = try await openWallet()
        let isHidden = try await hiddenPeers(wallet)
        let saved = try savedOrders()
        let shown = Self.orders(saved, hiding: isHidden)
        let date = now()
        func isOverdue(_ order: PaykitSentRequest) -> Bool {
            guard order.requestHash != nil, let expiresAt = order.expiresAt, expiresAt <= date else { return false }
            // The payer may have a subscription whose delivery failed, so that is still a proposal.
            return order.shownStatus(at: date) == .expired || order.status == .failed && order.frequency != nil
        }
        let overdue = shown.filter(isOverdue)
        // One that had expired is looked at also while its contact is blocked, as its record can say by now that it was paid.
        let expiredBefore = lock.withLock { expiredOrders.ids(in: wallet as AnyObject, at: now()) }
        let hidden = saved.filter { expiredBefore.contains($0.id) && isOverdue($0) }
        guard let deadline = (overdue + hidden).compactMap(\.expiresAt).max() else { return shown }
        let list: PayeeActivityList
        do {
            list = try await reads.shownActivity(of: wallet, since: deadline, now: now())
        } catch {
            switch error {
            case is CancellationError, WalletError.Closed, PaykitRequestsError.walletUnavailable: throw error
            default:
                // When only hidden ones are looked at, the list doesn't wait for their records: they stay as they were.
                guard overdue.isEmpty, !Task.isCancelled else { throw error }
                return shown
            }
        }
        let activity = Activity(records: list.complete ? list.entries : [], isWhole: list.isWhole, isLoading: list.notLoaded > 0)
        let records = Dictionary(activity.records.map { ($0.requestHash, $0) }) { first, _ in first }
        let readAt = date.readTime(endedAt: now())
        let expired = lock.withLock {
            let before = expiredOrders.ids(in: wallet as AnyObject, at: now())
            let shownIds = Set(shown.map(\.id))
            let ids = Set(saved.filter(isOverdue).filter { order in
                // The order follows an answer or a payment only later.
                let isOpen = records[order.requestHash].map { Self.status($0, current: .requested) == .requested }
                // One that had expired before stays so, also while its contact is blocked.
                if before.contains(order.id) {
                    return isOpen ?? true
                }
                // Its record can be still to load, behind or not readable now, and an order from an older backup is as it was then.
                return readAt == date && shownIds.contains(order.id) && (isOpen ?? activity.lacks(order, at: date))
            }.map(\.id))
            expiredOrders = Expired(wallet: wallet as AnyObject, ids: ids, readAt: readAt)
            return ids
        }
        return shown.map { order in
            guard isOverdue(order), !expired.contains(order.id) else { return order }
            var order = order
            order.isRecordUnloaded = true
            return order
        }
    }

    /// The last one first.
    private func savedOrders() throws -> [PaykitSentRequest] {
        try lock.withLock { try orders.load() }.sorted { $0.createdAt > $1.createdAt }
    }

    private static func orders(_ orders: [PaykitSentRequest], hiding isHidden: (Data) -> Bool) -> [PaykitSentRequest] {
        orders.filter { (try? PaykitWalletContacts.peer($0.payer)).map { !isHidden($0) } ?? true }
    }

    func isHistoryLoading() async throws -> Bool {
        try await isHistoryLoading(of: openWallet())
    }

    func isHistoryLoading(of wallet: PaykitRequestsWallet) async throws -> Bool {
        let count = try await historyToLoad(of: wallet)
        return lock.withLock { count > 0 && !(unloadable.wallet === wallet as AnyObject && unloadable.count == count) }
    }

    /// How many payments whose records moved to the homeserver are still to load, as after a restore.
    func historyToLoad(of wallet: PaykitRequestsWallet) async throws -> UInt64 {
        try await reads.requests(of: wallet).notLoaded + reads.activity(of: wallet).notLoaded
    }

    /// Shows the payments whose records were just loaded from the homeserver, and answers how many are left.
    func showLoaded(_ wallet: PaykitRequestsWallet) async -> UInt64 {
        reads.expire()
        do {
            try await followOrders(wallet)
        } catch {
            Logger.warn("Sent requests not refreshed from the homeserver: \(PaykitWalletService.describe(error))", context: Self.context)
        }
        notifyChanged()
        return await (try? historyToLoad(of: wallet)) ?? 0
    }

    /// An update of the history ended that loaded none of the payments still to load, as when their file can't be read. The lists
    /// wait for them no longer, until a later update loads some.
    func noteNoneLoaded(_ wallet: PaykitRequestsWallet) async {
        guard let count = try? await historyToLoad(of: wallet), count > 0 else { return }
        let isNew = lock.withLock {
            defer { unloadable = Unloadable(wallet: wallet as AnyObject, count: count) }
            return !(unloadable.wallet === wallet as AnyObject && unloadable.count == count)
        }
        if isNew {
            notifyChanged()
        }
    }

    func legacyPayments() async throws -> [LegacyPaykitPayment]? {
        let wallet = try await openWallet()
        guard let identity else { throw PaykitRequestsError.walletUnavailable }
        let payments: [LegacyPaykitPayment]
        do {
            payments = try walletBackup.current().legacyPayments(of: identity)
        } catch is Swift.DecodingError {
            // Damaged, so no later read finds any either.
            return []
        }
        guard try payments.isEmpty || !awaitsFirstRead() else { return nil }
        let isHidden = try await hiddenPeers(wallet)
        return payments.filter { payment in
            (try? PaykitWalletContacts.peer(payment.contact)).map { !isHidden($0) } ?? false
        }
    }

    /// Adds a wallet backup's requests that are missing here, and to the others what only the backup knows. The feed finds their
    /// records by request hash. One that is here already can have another ID there, as Paykit's record lists it anew on each phone
    /// without its order. `transfers` is every USDT transfer the backup has, also one that its own request is left without.
    func restore(_ backedUp: [PaykitSentRequest], transfers: [PaykitUsdtReceived] = []) throws {
        guard !backedUp.isEmpty else { return }
        var isChanged = false
        try mutateOrders { orders in
            let saved = orders
            orders = Self.settled(backedUp, into: saved, transfers: transfers + (saved + backedUp).compactMap(\.usdtReceived))
            isChanged = orders != saved
        }
        if isChanged {
            // As for one listed from its record: its payment can have arrived long ago.
            lock.withLock { isReceivedCheckOwed = true }
            notifyChanged()
        }
    }

    private static func key(_ order: PaykitSentRequest) -> String {
        order.requestHash?.hex ?? order.id.uuidString
    }

    /// The requests with `backedUp` merged in. All but their USDT transfers is merged first, which nothing else depends on. Then
    /// each transfer goes to one request and each request gets one, in an order that doesn't depend on that of the copies, and none
    /// that the request's own receipt doesn't name. One whose payments aren't known takes a transfer only from who has that same
    /// receipt. `known` has the transfers as they were before the merge.
    private static func settled(
        _ backedUp: [PaykitSentRequest], into orders: [PaykitSentRequest], transfers known: [PaykitUsdtReceived]
    ) -> [PaykitSentRequest] {
        func withoutTransfer(_ order: PaykitSentRequest) -> PaykitSentRequest {
            var order = order
            order.usdtReceived = nil
            return order
        }
        var result = merged(backedUp.map(withoutTransfer), into: orders.map(withoutTransfer))
        let transfers = Dictionary(known.map { ($0.transfer, $0) }) { $1 }
        let namings = result.reduce(into: [String: Int]()) { namings, order in
            for payment in Set(order.receipt?.payments ?? []) {
                namings[payment, default: 0] += 1
            }
        }
        var given: Set<String> = []
        // `source` is the receipt of the request or copy that has the transfer.
        func give(_ transfer: PaykitUsdtReceived?, to index: Int, from source: String? = nil) {
            let receipt = result[index].receipt
            let payments = receipt?.payments ?? []
            guard let transfer, result[index].usdtReceived == nil, !given.contains(transfer.transfer),
                  payments.contains(transfer.transfer) || payments.isEmpty && (receipt == nil || receipt?.msgId == source)
            else { return }
            result[index].usdtReceived = transfer
            given.insert(transfer.transfer)
        }
        // One that a single receipt names is that receipt's request's.
        for index in result.indices {
            give(result[index].receipt?.payments?.lazy.compactMap { namings[$0] == 1 ? transfers[$0] : nil }.first, to: index)
        }
        let copies = backedUp.compactMap { copy in
            index(of: copy, in: result).map { (index: $0, copy: copy, isPaid: copy.status == .paid || copy.paidAtMs != nil) }
        }
        // Then what a request holds here. A copy that knows it is paid can name the transfer that paid it instead, unless two receipts
        // name the one held. That other one is given at once, where it is free and each request that holds it here got another: only then
        // is the one held let go. In the order of the hashes, not the phone's.
        for (index, order) in orders.enumerated().sorted(by: { key($0.element) < key($1.element) }) {
            guard let held = order.usdtReceived else { continue }
            if namings[held.transfer, default: 0] < 2, order.status != .paid, order.paidAtMs == nil {
                let paid = copies.filter { $0.index == index && $0.isPaid }.map(\.copy)
                for copy in paid.sorted(by: { ($0.usdtReceived?.transfer ?? "") < ($1.usdtReceived?.transfer ?? "") }) {
                    let isHeld = orders.indices.contains { other in
                        orders[other].usdtReceived?.transfer == copy.usdtReceived?.transfer && result[other].usdtReceived == nil
                    }
                    if !isHeld {
                        give(copy.usdtReceived, to: index, from: copy.receipt?.msgId)
                    }
                }
            }
            give(held, to: index, from: order.receipt?.msgId)
        }
        // Then what the backup holds, a request with a receipt first and then one that a copy knows is paid.
        func rank(_ entry: (index: Int, copy: PaykitSentRequest, isPaid: Bool)) -> (Int, Int, String, String) {
            let order = result[entry.index]
            return (
                order.receipt == nil ? 1 : 0, entry.isPaid ? 0 : 1, key(order),
                entry.copy.usdtReceived?.transfer ?? ""
            )
        }
        for entry in copies.sorted(by: { rank($0) < rank($1) }) {
            give(entry.copy.usdtReceived, to: entry.index, from: entry.copy.receipt?.msgId)
        }
        return result
    }

    /// Each request of `backedUp` added to `orders`, or filled into the one that is there. Those that match one here by ID or hash
    /// go first. A send that is unclear here is then matched by its terms only where one request of the backup and one here have
    /// them: otherwise the order of the copies would say which of them it is.
    private static func merged(_ backedUp: [PaykitSentRequest], into orders: [PaykitSentRequest]) -> [PaykitSentRequest] {
        var filled = orders
        var matched: Set<Int> = []
        var others: [PaykitSentRequest] = []
        for copy in backedUp.sorted(by: { (key($0), $0.id.uuidString) < (key($1), $1.id.uuidString) }) {
            if let index = index(of: copy, in: orders) {
                filled[index].fill(from: copy)
                matched.insert(index)
            } else {
                others.append(copy)
            }
        }
        // One whose hash is known here by now belongs to that request.
        let new = others.filter { index(of: $0, in: filled) == nil }
        let unclear = filled.indices.filter { filled[$0].isSendUnclear && !matched.contains($0) }
        var byTerms: [Data: Int] = [:]
        for index in unclear {
            let hashes = Set(new.filter { hasTerms($0, ofUnclear: filled[index]) }.map(\.requestHash))
            guard hashes.count == 1, let hash = hashes.first ?? nil else { continue }
            let here = unclear.filter { other in new.contains { $0.requestHash == hash && hasTerms($0, ofUnclear: filled[other]) } }
            if here.count == 1 {
                byTerms[hash] = index
            }
        }
        for copy in others {
            if let index = copy.requestHash.flatMap({ byTerms[$0] }) ?? index(of: copy, in: filled) {
                filled[index].fill(from: copy)
            } else {
                filled.append(copy)
            }
        }
        // The sorting only settles the matching. The new ones stay in the order the backup has them.
        func position(_ order: PaykitSentRequest) -> Int {
            backedUp.firstIndex { index(of: $0, in: [order]) != nil } ?? backedUp.count
        }
        return filled.prefix(orders.count) + filled.dropFirst(orders.count).sorted { position($0) < position($1) }
    }

    /// Where the request with the ID or the hash of a backup's `copy` is.
    private static func index(of copy: PaykitSentRequest, in orders: [PaykitSentRequest]) -> Int? {
        orders.firstIndex { $0.id == copy.id || $0.requestHash != nil && $0.requestHash == copy.requestHash }
    }

    /// Whether `copy` can be the request whose send is unclear here.
    private static func hasTerms(_ copy: PaykitSentRequest, ofUnclear order: PaykitSentRequest) -> Bool {
        // The other phone can have listed it from Paykit's record, which has the note as it was carried.
        order.frequency == nil && PubkyPublicKeyFormat.matches(order.payer, copy.payer) && order.price == copy.price &&
            order.usdtUnits == copy.usdtUnits &&
            PaykitPaymentReference.carried(order.note) == PaykitPaymentReference.carried(copy.note) &&
            order.invoice == copy.invoice && order.address == copy.address &&
            isSameExpiry(order.proposalExpiresAtMs, copy.proposalExpiresAtMs)
    }

    @discardableResult
    func cancelSentRequest(_ id: UUID) async throws -> Bool {
        do {
            return try await orderWork { try await cancelSentRequestNow(id) } == nil
        } catch where Self.waitsBehindKept(error) {
            return true
        }
    }

    /// Returns the message that tells the payer, nil when Paykit kept it to send it later.
    private func cancelSentRequestNow(_ id: UUID) async throws -> String? {
        let wallet = try await openWallet()
        if try order(id)?.record == nil {
            try await decideUnclearSends(wallet)
            try await followOrders(wallet)
        }
        // One whose record isn't known yet can't be cancelled at the payer, so it isn't shown cancelled either.
        guard let record = try order(id)?.record else { throw PaykitRequestsError.unknownRequest }
        // A record that isn't found doesn't say that it had ended: the payer can still have the request.
        var msgId: String?
        let end = try await ending(endedCodes: [Self.cancelledCode]) {
            let sent = try await wallet.cancelSentRequest(record: record, reason: nil)
            msgId = sent
            return sent
        }
        try setCancelled(id, isKept: end == .kept, msgId: msgId)
        notifyChanged()
        if end == .before {
            throw PaykitRequestsError.requestUnavailable
        }
        return msgId
    }

    /// Ends the open requests of an app that was removed from its identity, as nobody can pay them any more. Paykit's record of
    /// one reads requested to the identity's next app too. One paid before still shows it, and one whose send is unclear stays
    /// for the feed to decide. `endsUnknown` also ends those whose app isn't known here, once the whole profile goes. Without
    /// `endsSent`, while its identity may still list the app, one that went out, or may have, can be paid and stays open, also for
    /// the next app, which ends those of an app before it.
    func appWasRemoved(_ appId: Data, endsUnknown: Bool = false, endsSent: Bool = true) {
        let senders: [Data?] = endsUnknown ? [appId, nil] : [appId]
        let date = now()
        do {
            try mutateOrders { orders in
                for index in orders.indices where senders.contains(orders[index].appId) {
                    if !endsSent {
                        orders[index].appId = nil
                    } else if !orders[index].isSendUnclear {
                        orders[index].endWithItsApp(at: date)
                    }
                }
            }
            notifyChanged()
        } catch {
            Logger.warn("The requests of a removed Paykit app not ended: \(error)", context: Self.context)
        }
    }

    // MARK: Feed

    /// Notes, as Paykit answers each `receive`, how far it read: a payment can start before what follows the read is done, and another read
    /// can be answered. `returns` is how often the app had come back as the read began, unless it didn't since.
    func noteRead(_ wallet: PaykitRequestsWallet, end: PaykitFeedReadEnd, returns: Int? = nil) {
        lock.withLock {
            lastRead = FeedRead(wallet: wallet as AnyObject, end: end, at: now(), returns: returns ?? self.returns)
        }
    }

    /// The app came back to the front or online.
    func returned() {
        lock.withLock { returns += 1 }
    }

    /// Runs `read`, a `receive` of the wallet, notes how far it read and stops the payments being prepared whose request it ended,
    /// also when the next read follows at once. `read` calls `onAnswer` as Paykit answers: the read is as old as that, and counts also if
    /// what follows fails.
    func reading(
        _ wallet: PaykitRequestsWallet, _ read: (_ onAnswer: (WalletReceiveReport) -> Void) async throws -> WalletReceiveReport
    ) async rethrows -> WalletReceiveReport {
        let id = ObjectIdentifier(wallet as AnyObject)
        let start = ContinuousClock.now
        let (ended, cancelled, returnsBefore) = lock.withLock {
            readsUnderWay[id, default: 0] += 1
            readsBegun += 1
            return (keptEnds, keptCancels, self.returns)
        }
        var isAnswered = false
        defer {
            let over: [AsyncStream<Void>.Continuation] = lock.withLock {
                if !isAnswered {
                    lastRead?.returns = nil
                }
                let others = (readsUnderWay[id] ?? 1) - 1
                readsUnderWay[id] = others > 0 ? others : nil
                guard others <= 0 else { return [] }
                defer { readWaits = readWaits.filter { $0.value.wallet != id } }
                return readWaits.values.filter { $0.wallet == id }.map(\.end)
            }
            over.forEach { $0.finish() }
        }
        let report = try await read {
            isAnswered = true
            noteRead(wallet, end: PaykitFeedReadEnd($0), returns: returnsBefore)
        }
        if report.showsWhatWasDone {
            lock.withLock {
                // Not what a read meanwhile found sent already, as its record may have been read since.
                let sent = ended.intersection(keptEnds)
                if !sent.isEmpty {
                    // The lists read before now don't tell how these stand.
                    reads.expire()
                    let sentAt = reads.changes
                    sent.forEach { sentEnds[$0] = sentAt }
                }
                keptEnds.subtract(ended)
                keptCancels.subtract(cancelled)
                (readWallet, readStart) = (wallet as AnyObject, start)
            }
        }
        await stopEndedPayments(wallet)
        // Also in a read that leaves more of the feed, as what was kept goes out before it.
        if report.hasRefusedKept {
            await keptWasRefused()
        }
        if report.showsWhatWasDone {
            await wholeReadEnded(start)
        }
        return report
    }

    /// Returns once no read of the wallet's feed is under way, or at `deadline`.
    private func readsUnderWayEnd(of wallet: PaykitRequestsWallet, by deadline: ContinuousClock.Instant) async {
        let (id, wallet) = (UUID(), ObjectIdentifier(wallet as AnyObject))
        let (ended, end) = AsyncStream<Void>.makeStream()
        let isAnyUnderWay = lock.withLock {
            guard readsUnderWay[wallet] != nil else { return false }
            readWaits[id] = (wallet, end)
            return true
        }
        guard isAnyUnderWay else { return }
        _ = await withDeadline(deadline) { for await _ in ended {} }
        lock.withLock { readWaits[id] = nil }
    }

    /// Whether a read of the feed is under way or the last one left more of it, which can cancel a request that is still open here.
    func isBehind(_ wallet: Any) -> Bool {
        lock.withLock {
            guard readsUnderWay[ObjectIdentifier(wallet as AnyObject)] == nil else { return true }
            guard let lastRead, lastRead.wallet === wallet as AnyObject else { return false }
            return !lastRead.end.isAtEnd
        }
    }

    /// Whether the last read of `wallet` got to the end of the feed, so it knows what the user's other devices changed by then.
    func wasReadToEnd(_ wallet: Any) -> Bool {
        lock.withLock { lastRead?.wallet === wallet as AnyObject && lastRead?.end.isAtEnd == true }
    }

    /// Whether a read of the feed got to its end since `wallet` opened, and if given one that began after `since`.
    func wasReadWhole(_ wallet: Any, since: ContinuousClock.Instant? = nil) -> Bool {
        lock.withLock { readWallet === wallet as AnyObject && since.map { $0 <= readStart } ?? true }
    }

    /// Whether the last read got to the end of the feed. The caller holds `lock`.
    private func isWholeRead(of wallet: PaykitRequestsWallet) -> Bool {
        lastRead?.wallet === wallet as AnyObject && lastRead?.end == .complete
    }

    /// Runs after each `receive`: what it brought shows, without a wait for the network.
    func showRead(of wallet: PaykitRequestsWallet) async {
        await stopEndedPayments(wallet)
        notifyChanged()
    }

    /// Stops the payments being prepared whose request a read has just ended.
    private func stopEndedPayments(_ wallet: PaykitRequestsWallet) async {
        do {
            try await closeEndedRequests(wallet)
        } catch {
            Logger.warn("Paykit requests being paid not checked: \(PaykitWalletService.describe(error))", context: Self.context)
        }
    }

    /// Runs beside the feed after its reads: acts on and acknowledges payment outcomes, follows the orders' records and credits each
    /// proof that arrived.
    func afterReceive(_ wallet: PaykitRequestsWallet) async {
        let isWhole = lock.withLock { isWholeRead(of: wallet) }
        // What changed shows even when a step below fails.
        defer {
            if lock.withLock({ areOrdersUntold }) {
                notifyChanged()
            }
        }
        let removals = ToastWindowManager.paymentToastRemovals
        do {
            try await handleOutcomes(fromFeed: wallet.paymentOutcomes(), wallet: wallet, removals: removals)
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
        if isWhole {
            locksReaders().check(lock.withLock { serviceRecords }, wallet: wallet)
        }
    }

    /// Looks for received money after each of `reads`, while it is owed. That waits until the node is built, so nothing else that
    /// follows a read waits for it.
    func followReceived(after reads: AsyncStream<Void>, _ wallet: PaykitRequestsWallet) async {
        for await _ in reads {
            if lock.withLock({ isReceivedCheckOwed }) {
                await checkReceivedPayments()
            }
            guard !Task.isCancelled else { return }
            await cancelPaidOutsidePaykit(wallet)
            if lock.withLock({ areOrdersUntold }) {
                notifyChanged()
            }
        }
    }

    func payments(of wallet: PaykitRequestsWallet) async throws -> [PaymentEntry] {
        try await reads.payments(of: wallet)
    }

    /// Waits until `wallet` knows how each USDT payment just made ended. False when there is none, once none is recent anymore, and
    /// when `goesOn` says so.
    func recentUsdtEnded(
        in wallet: PaykitRequestsWallet, pause: Duration = .seconds(1), while goesOn: () async -> Bool
    ) async throws -> Bool {
        while await goesOn() {
            let recent = try journal.recentUsdt(at: now().paykitMs)
            guard !recent.isEmpty else { return false }
            let entries = try await payments(of: wallet)
            // While the call that makes one runs, the payments last read lack it.
            let isAnyUnknown = recent.contains { attempt in
                attempt.state == .submitting || entries.first { $0.attemptId == attempt.attemptId }?.isBehind(attempt.state) != false
            }
            guard isAnyUnknown else { return true }
            try await Task.sleep(for: pause)
        }
        return false
    }

    /// Has Paykit ask the payment method how its payments ended, and acts on what it learned. Answers with the payments after that.
    /// Throws when Paykit couldn't ask. `resumes` has it ask, by default the requests' own.
    func resumePayments(_ wallet: PaykitRequestsWallet, for resumes: PaykitPaymentResumes? = nil) async throws -> PaykitResumedPayments {
        let resumes = resumes ?? self.resumes
        let changes = reads.changes
        let removals = ToastWindowManager.paymentToastRemovals
        let before = try await reads.payments(of: wallet)
        let outcomes: [PaymentOutcome]
        do {
            outcomes = try await wallet.resumePayments()
        } catch {
            // It can have settled some of them.
            reads.expire()
            notifyChanged()
            throw error
        }
        let wholeReads = resumes.wholeReads
        Logger.info("Resumed Paykit payments, outcomes=\(outcomes.count)", context: Self.context)
        // With none open, nothing to tell and no other change meanwhile the payments are still as they were read.
        guard !outcomes.isEmpty || before.contains(where: \.isOpen) || reads.changes != changes else {
            reads.expireAllButPayments()
            return PaykitResumedPayments(entries: before, uncertain: [], wholeReads: wholeReads)
        }
        reads.expire()
        defer { notifyChanged() }
        do {
            try await handleOutcomes(fromFeed: outcomes, wallet: wallet, removals: removals)
        } catch {
            Logger.warn("Paykit payment outcomes not handled: \(PaykitWalletService.describe(error))", context: Self.context)
        }
        // Paykit tells it only until that is acknowledged. After that the ledger has it, or while that can't be read the last answer.
        let told = Set(outcomes.filter(\.isUncertain).map(PaykitOutcomeRank.attemptId))
        let toldBefore = (try? ledger.load()).map { Set($0.filter { $0.value == .needsCheck }.keys) } ?? resumes.uncertain
        var entries: [PaymentEntry]?
        do {
            entries = try await reads.payments(of: wallet)
        } catch {
            Logger.warn("Payments not read after Paykit asked how they ended: \(PaykitWalletService.describe(error))", context: Self.context)
        }
        let uncertain = (entries ?? before).filter { $0.isOpen && (told.contains($0.attemptId) || toldBefore.contains($0.attemptId)) }
        return PaykitResumedPayments(entries: entries, uncertain: Set(uncertain.map(\.attemptId)), wholeReads: wholeReads)
    }

    /// Has Paykit compare this wallet with what the identity's other apps did, and acts on what that settled.
    func reconcile(_ wallet: PaykitRequestsWallet) async throws {
        // Also when it fails, as it can have settled some of them.
        defer {
            reads.expire()
            notifyChanged()
        }
        let removals = ToastWindowManager.paymentToastRemovals
        let report = try await wallet.reconcile()
        walletReconciled()
        Logger.info("Reconciled a Paykit wallet, resolved=\(report.resolved.count) doubtful=\(report.doubtful.count)", context: Self.context)
        reads.expire()
        do {
            try await handleOutcomes(fromFeed: report.resolved, wallet: wallet, removals: removals)
        } catch {
            Logger.warn("Paykit payment outcomes not handled: \(PaykitWalletService.describe(error))", context: Self.context)
        }
    }

    /// Marks the sent requests whose money arrived, with or without a proof. Runs when this wallet's payments change, after
    /// the first `receive` of each opening, and after later ones while the wallet couldn't answer yet.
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
        // Not owed from here on, so that a request listed during the look has it owed again.
        guard await wallet() != nil, let saved = try? lock.withLock({
            isReceivedCheckOwed = false
            return try orders.load()
        }) else {
            lock.withLock { isReceivedCheckOwed = true }
            return
        }
        // A payment can still arrive after the expiry, so an expired request is watched for another day.
        let watchedUntil = now().addingTimeInterval(-24 * 60 * 60)
        var payments: [UUID: PaykitReceivedPayment] = [:]
        for order in saved where order.paidAtMs == nil && order.status != .paid && order.frequency == nil {
            let isOver = order.expiresAt.map { $0 < watchedUntil } ?? false
            guard !isOver || !lock.withLock({ receivedChecked.contains(order.id) }) else { continue }
            do {
                payments[order.id] = try await received.payment(order)
                lock.withLock { _ = receivedChecked.insert(order.id) }
            } catch {
                lock.withLock { isReceivedCheckOwed = true }
            }
        }
        guard !payments.isEmpty else { return }
        do {
            try mutateOrders { orders in
                for index in orders.indices {
                    // Paykit can have credited another payment of it since it was read.
                    guard let payment = payments[orders[index].id], orders[index].status != .paid else { continue }
                    orders[index].paidAtMs = payment.paidAtMs
                    orders[index].paidWith = payment.rail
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
        let due = ((try? lock.withLock { try orders.load() }) ?? []).filter { Self.isCancelDue($0, at: date) }
        for id in due.map(\.id) {
            do {
                try await orderWork {
                    // A read beside this can have brought the proof since.
                    guard let current = try order(id), Self.isCancelDue(current, at: date), let record = current.record else { return }
                    _ = try await sending(isRepeated: true) {
                        try await wallet.cancelSentRequest(record: record, reason: Self.paidOutsideReason)
                    }
                    try setCancelled(id) { Self.isCancelDue($0, at: date) }
                }
            } catch {
                Logger.warn("A request paid outside Paykit not cancelled: \(PaykitWalletService.describe(error))", context: Self.context)
            }
        }
    }

    private static func isCancelDue(_ order: PaykitSentRequest, at date: Date) -> Bool {
        // The receipt is kept before the status says paid.
        guard let paidAt = order.paidAtMs, order.receipt == nil, date.timeIntervalSince1970 - TimeInterval(paidAt) / 1000 >= proofWait
        else { return false }
        let isExpired = order.expiresAt.map { $0 <= date } ?? false
        return order.status == .accepted || (order.status == .requested && !isExpired)
    }

    /// Takes a USDT transfer the payment method verified for a payer's attempt. It can tell of the same one again.
    func usdtReceived(attemptId: String, _ payment: PaykitUsdtReceived) {
        lock.withLock { usdtTransfers[attemptId] = payment }
    }

    /// `isKept` when Paykit still has to send the cancel. An order that isn't `isOpen` any more stays as it is.
    private func setCancelled(
        _ id: UUID, isKept: Bool = false, msgId: String? = nil, isOpen: (PaykitSentRequest) -> Bool = { _ in true }
    ) throws {
        if isKept {
            // First, so the last read doesn't count for it.
            lock.withLock { _ = keptCancels.insert(id) }
        }
        let date = now()
        try mutateOrders { orders in
            if let index = orders.firstIndex(where: { $0.id == id && isOpen($0) }) {
                orders[index].status = .cancelled
                orders[index].isCancelKept = isKept ? true : nil
                if let msgId {
                    (orders[index].cancelMsgId, orders[index].cancelSentAtMs) = (msgId, date.paykitMs)
                }
            }
        }
    }

    /// The orders whose kept cancel went out or was refused by now, so their records say how they stand.
    private func decidedCancels(_ wallet: PaykitRequestsWallet) throws -> Set<UUID> {
        try lock.withLock {
            guard readWallet === wallet as AnyObject else { return [] }
            return try Set(orders.load().filter { $0.isCancelKept == true }.map(\.id)).subtracting(keptCancels)
        }
    }

    /// Acts on what the feed hands over. That can hold a payment's outcome before the screen that pays has it, so that one waits for
    /// the next read, and so do all until it is known which attempt pays.
    func handleOutcomes(
        fromFeed outcomes: [PaymentOutcome], wallet: PaykitRequestsWallet, removals: Int = ToastWindowManager.paymentToastRemovals
    ) async throws {
        let onScreen = lock.withLock { paymentsOnScreen.values.map { $0.withLock { $0 } } }
        guard !onScreen.contains(nil) else { return }
        try await handleOutcomes(outcomes.filter { !onScreen.contains(PaykitOutcomeRank.attemptId($0)) }, wallet: wallet, removals: removals)
    }

    func handleOutcomes(
        _ outcomes: [PaymentOutcome], wallet: PaykitRequestsWallet, removals: Int = ToastWindowManager.paymentToastRemovals
    ) async throws {
        guard !outcomes.isEmpty else { return }
        // An uncertain one is no error to tell of: the request says that it may be paid, and Paykit is asked again.
        try await inOutcomeOrder {
            try await self.handleOutcomesInOrder(outcomes, wallet: wallet, removals: removals) { $0.isUncertain }
        }
    }

    /// One batch at a time, so the outcome ledger never loses a rank to a batch running alongside.
    private func inOutcomeOrder(_ body: @escaping @Sendable () async throws -> Void) async throws {
        try await nextOutcomeTask(body).value
    }

    private func nextOutcomeTask(_ body: @escaping @Sendable () async throws -> Void) -> Task<Void, Error> {
        lock.withLock {
            let previous = outcomesTail
            let next = Task {
                _ = await previous?.result
                try await body()
            }
            outcomesTail = next
            return next
        }
    }

    /// The Paykit store was deleted: the payments that went out were that store's, and the next one may list their
    /// requests as open again and hold none of the receipts asked for.
    func storeRemoved() {
        lock.withLock {
            paidRequests = []
            paidByAttempt = [:]
            neverMade = []
            contactsBeingPaid = [:]
            contactPayments = [:]
            failedAttempts = []
            attemptsToldPaid = []
            keptEnds = []
            sentEnds = [:]
            keptCancels = []
            receiptsAskedAt = [:]
            verifiedPayments = [:]
            usdtTransfers = [:]
            lastPayments = []
            serviceRecords = []
            serviceRequests = []
            arePayersOwed = false
        }
        resumes.forget()
    }

    var isWalletAway: Bool {
        PaykitWalletService.isWalletAway
    }

    /// Returns once no payment, request send or cancel is under way.
    func ordersSettled() async {
        await pendingOrders.settled()
    }

    /// The wallet closed. Returns once no work with it writes any more, and what was learned for it counts no longer.
    func walletClosed() async {
        await ordersSettled()
        // A payment can have left it behind, and what it brings is written until it is over.
        while let read = lock.withLock({ readToPay?.end }) {
            _ = await read.result
        }
        // After the payments among them, whose outcomes can still be handled when they end.
        await outcomesHandled()
        lock.withLock {
            uncredited = [:]
            // A payment can arrive before the next one opens.
            isReceivedCheckOwed = true
        }
        reads.expire()
        locksReaders().walletClosed()
    }

    /// The people that Bitkit 3.2 left `seller` are in, which the readers of locked posts waited for.
    func legacyContactsTakenOver(for seller: String) async {
        guard locksReaders().allowSaving(for: seller), let wallet = await wallet() else { return }
        let records = lock.withLock { serviceWallet === wallet as AnyObject ? serviceRecords : [] }
        locksReaders().check(records, wallet: wallet)
    }

    /// Runs `body` only while `wallet` is still the open one, whose close then waits for it.
    func whileOpen(_ wallet: PaykitIdentityWallet, _ body: () async throws -> Void) async throws {
        try await orderWork {
            guard let open = await self.wallet(), open as AnyObject === wallet as AnyObject else { throw PaykitRequestsError.walletUnavailable }
            try await body()
        }
    }

    private func orderWork<T>(_ body: () async throws -> T) async rethrows -> T {
        try await pendingOrders.run(body)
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

    /// `isShown` tells whether a screen already says how that payment ended.
    private func handleOutcomesInOrder(
        _ outcomes: [PaymentOutcome], wallet: PaykitRequestsWallet, removals: Int, isShown: @escaping (PaymentOutcome) -> Bool
    ) async throws {
        let payments = try await wallet.payments()
        let handler = PaykitPaymentOutcomes(
            ledger: ledger,
            apply: { [journal, effects] outcome in
                let attemptId = PaykitOutcomeRank.attemptId(outcome)
                let payment = payments.first { $0.attemptId == attemptId }
                if PaykitOutcomeRank(outcome) == .failed {
                    self.lock.withLock {
                        self.failedAttempts.insert(attemptId)
                        if let id = self.paidByAttempt.removeValue(forKey: attemptId) {
                            self.paidRequests.remove(id)
                        }
                        if let payment, let requestHash = payment.requestHash {
                            self.paidRequests.remove(PaykitIncomingRequest.ID(
                                request: RequestId(payee: payment.payee, requestHash: requestHash), periodStart: payment.period?.startsAt
                            ))
                        }
                    }
                }
                let isTold = self.lock.withLock { self.attemptsToldPaid.contains(attemptId) }
                try await effects()?.apply(
                    outcome, payment: payment, attempt: try? journal.attempt(attemptId), isShown: isTold || isShown(outcome),
                    removals: removals
                )
            },
            acknowledge: { try await wallet.acknowledgePaymentOutcome(outcome: $0) }
        )
        // Also for those handled before one fails.
        defer {
            storeChanged()
            notifyChanged()
        }
        try await handler.handle(outcomes)
    }

    /// What this wallet sold. The identity's other apps, such as a shop, sell under a label and credit their own payments;
    /// their requests are kept for the names of their payers.
    private func ownActivity(_ wallet: PaykitRequestsWallet) async throws -> Activity {
        let activity = try await wallet.payeeActivity().listed()
        keepServiceRecords(activity.entries.filter { $0.label != nil }, wallet)
        nameOwedPayers(wallet)
        return Activity(
            records: activity.entries.filter { $0.label == nil }, isWhole: activity.leftOut == 0, isLoading: activity.notLoaded > 0
        )
    }

    /// A read that stopped before the end of the feed can show them as they were a while ago, so it changes nothing.
    private func keepServiceRecords(_ records: [PayeeRequest], _ wallet: PaykitRequestsWallet) {
        lock.withLock {
            guard isWholeRead(of: wallet) else { return }
            serviceWallet = wallet as AnyObject
            if records != serviceRecords {
                let known = Set(serviceRequests.map(\.requestHash))
                serviceRecords = records
                serviceRequests = records.compactMap(PaykitSentRequest.init(service:))
                arePayersOwed = arePayersOwed || serviceRequests.contains { !known.contains($0.requestHash) }
            }
        }
    }

    /// A payment can be in the activity list before its request is read here, as after the app's launch.
    private func nameOwedPayers(_ wallet: PaykitRequestsWallet) {
        guard lock.withLock({ arePayersOwed && isWholeRead(of: wallet) }) else { return }
        // The wallet's close waits for it, or it would write a wiped wallet's payments into the next one.
        Task {
            try? await whileOpen(wallet) {
                let isStillOwed = lock.withLock {
                    defer { arePayersOwed = false }
                    return arePayersOwed
                }
                guard isStillOwed, await !namePayers() else { return }
                lock.withLock { arePayersOwed = true }
            }
        }
    }

    /// Every request whose address or invoice tells who paid: those this wallet sent and those of the connected services.
    func requestsWithPayers() -> [PaykitSentRequest] {
        lock.withLock { ((try? orders.load()) ?? []) + serviceRequests }
    }

    /// Syncs the activity list, which looks up the payer of each received payment that shows none. False when it couldn't.
    private static func nameReceivedPayments() async -> Bool {
        guard let payments = await LightningService.shared.listPayments() else { return false }
        do {
            try await CoreService.shared.activity.syncLdkNodePayments(payments)
            return true
        } catch {
            Logger.warn("Received payments not looked up in the new requests: \(error)", context: context)
            return false
        }
    }

    /// Decides the `unclearSends` by a read of the feed.
    private func decideUnclearSends(_ wallet: PaykitRequestsWallet) async throws {
        let unclear = try unclearSends()
        guard !unclear.isEmpty, let activity = try await activityOfWholeFeed(wallet) else { return }
        try decideUnclearSends(unclear, by: activity)
    }

    /// The requests whose send ended without an answer, also when the app was closed during it.
    private func unclearSends() throws -> [UUID] {
        try lock.withLock {
            try orders.load().filter { $0.isSendUnclear && !sendsInFlight.contains($0.id) }.map(\.id)
        }
    }

    /// One with a record was sent, and one without never was. `activity` is of a feed read after those sends ended, so none is
    /// judged by an older read. They stay sending while the wallet holds records it can't open or has theirs still to load.
    private func decideUnclearSends(_ unclear: [UUID], by activity: Activity) throws {
        let date = now()
        try mutateOrders { orders in
            for index in orders.indices where unclear.contains(orders[index].id) && orders[index].isSendUnclear {
                // The record found could be the one of a send still under way, so that one takes it first.
                let isTwinInFlight = orders.contains { sendsInFlight.contains($0.id) && Self.isSameRequest($0, orders[index]) }
                guard !isTwinInFlight else { continue }
                if let record = Self.record(of: orders[index], in: activity.records, orders: orders) {
                    orders[index].link(record)
                } else if activity.lacks(orders[index], at: date) {
                    orders[index].status = .failed
                }
            }
        }
    }

    /// Paykit finished reconciling the wallet, which can lift `maybe_credited`: each credit is asked about once more.
    func walletReconciled() {
        lock.withLock { reconciliations += 1 }
    }

    /// Keeps what the payment Paykit is about to credit for `attemptId` is known by, for the receipt it sends.
    func paymentVerified(attemptId: String, payments: [String]) {
        lock.withLock { verifiedPayments[attemptId] = payments }
    }

    /// What became of the requests still being sent, as Paykit keeps it on this phone. Nil for one it keeps nothing of, as when the
    /// store of the app that sent it was lost.
    private func keptDeliveries(_ wallet: PaykitRequestsWallet) async throws -> [String: MessageDelivery?] {
        var deliveries: [String: MessageDelivery?] = [:]
        for msgId in try lock.withLock({ try orders.load() }).filter({ $0.status == .sending }).compactMap(\.msgId) {
            do {
                try await deliveries.updateValue(wallet.messageDelivery(msgId: msgId), forKey: msgId)
            } catch {
                Logger.debug("Paykit delivery not read: \(PaykitWalletService.describe(error))", context: Self.context)
            }
        }
        return deliveries
    }

    /// After a flush: a request or receipt it delivered no longer shows as being sent. The feed says nothing of a delivery, so its
    /// next read can be long after.
    func followDeliveries(_ wallet: PaykitRequestsWallet) async {
        defer {
            if lock.withLock({ areOrdersUntold }) {
                notifyChanged()
            }
        }
        do {
            // The close of the wallet cancels the pass, but waits for this.
            try await orderWork {
                let ended = try await keptDeliveries(wallet).compactMapValues { $0.map(Self.status(sending:)) }.filter { $0.value != .sending }
                if !ended.isEmpty {
                    try mutateOrders { orders in
                        for index in orders.indices where orders[index].status == .sending {
                            orders[index].status = orders[index].msgId.flatMap { ended[$0] } ?? .sending
                        }
                    }
                }
                try await followReceipts(wallet)
            }
        } catch {
            Logger.warn("Paykit messages just sent not refreshed: \(PaykitWalletService.describe(error))", context: Self.context)
        }
    }

    func followOrders(_ wallet: PaykitRequestsWallet) async throws {
        // All before the records and what is asked below, so those are at least as new.
        let decided = try decidedCancels(wallet)
        let (reconciliation, isReadWhole) = lock.withLock { (reconciliations, isWholeRead(of: wallet)) }
        let activity = try await ownActivity(wallet)
        let records = activity.records
        // Before their payments are credited and named, so those find them. Until the feed is read whole a record can still be of an
        // order whose send ended unclear.
        try list(isReadWhole ? records : records.filter(\.recurring), wallet)
        var (wasAsked, changed) = (false, false)
        var isTold = false
        // The screens hear of a credited payment also when a step below fails.
        defer {
            if changed, !isTold {
                notifyChanged()
            }
        }
        for record in records where record.status == .proofReceived && !record.recurring && record.requestHash != nil
            && !isLeftUnconfirmed(record.record, reading: record, wallet)
        {
            let asked = UnconfirmedCredit(record: record, wallet: wallet as AnyObject, reconciliation: reconciliation)
            wasAsked = true
            do {
                if try await confirmPayment(of: record, asked, wallet) {
                    changed = true
                }
            } catch {
                leaveUnconfirmed(error, record.record, asked, isReadWhole: isReadWhole)
                Logger.warn("Paykit payment not credited: \(PaykitWalletService.describe(error))", context: Self.context)
            }
        }
        // A subscription is credited by Billing Period, each with its own record (host guide, "Selling with a request").
        for period in records.filter(\.recurring).flatMap(\.periods) where period.paid && !period.credited
            && !isLeftUnconfirmed(period.record, reading: period, wallet)
        {
            let asked = UnconfirmedCredit(record: period, wallet: wallet as AnyObject, reconciliation: reconciliation)
            wasAsked = true
            do {
                if try await credit(period.record, asked, wallet).isNew {
                    changed = true
                }
            } catch {
                leaveUnconfirmed(error, period.record, asked, isReadWhole: isReadWhole)
                Logger.warn("Paykit subscription payment not credited: \(PaykitWalletService.describe(error))", context: Self.context)
            }
        }
        if wasAsked {
            await checkNotices(wallet)
        }
        let newest = changed ? try await ownActivity(wallet) : activity
        let current = newest.records
        let deliveries = try await keptDeliveries(wallet)
        let verified = lock.withLock { verifiedPayments }
        let (appId, date) = try await (wallet.appId(), now())
        try mutateOrders { orders in
            for index in orders.indices where !sendsInFlight.contains(orders[index].id) {
                let wasSending = orders[index].status == .sending
                let record = orders[index].requestHash.flatMap { hash in current.first { $0.requestHash == hash } }
                if let record {
                    orders[index].record = record.record
                    if decided.contains(orders[index].id) {
                        orders[index].isCancelKept = nil
                        orders[index].status = .requested
                    }
                    if orders[index].isCancelKept != true, !orders[index].isCredited {
                        orders[index].status = Self.status(record, current: orders[index].status)
                    }
                    orders[index].stopReason = PaykitPaymentReference.stopReason(record.stopReason)
                    if record.recurring {
                        // Another call can have credited one since these records were read, also one they don't have yet.
                        var paid = Set(orders[index].paidPeriods ?? [])
                        paid.formUnion(record.periods.filter(\.credited).map { PaykitSentRequest.PaidPeriod($0.billingPeriod) })
                        orders[index].paidPeriods = paid.sorted { $0.startsAt < $1.startsAt }
                        let submitted = record.periods.filter(\.paid).map { PaykitSentRequest.PaidPeriod($0.billingPeriod) }
                        orders[index].submittedPeriods = submitted.filter { !paid.contains($0) }
                        orders[index].keepReceipts(of: record.periods, payments: verified)
                    }
                }
                // The payee's own record reads requested before the payer's inbox has the request: only its delivery says.
                if wasSending, [.sending, .requested].contains(orders[index].status), let msgId = orders[index].msgId {
                    if let delivery = deliveries[msgId] ?? nil {
                        orders[index].status = Self.status(sending: delivery)
                    } else if deliveries[msgId] == nil {
                        orders[index].status = .sending
                    } else if record == nil, isReadWhole, newest.lacks(orders[index], at: date) {
                        // Paykit keeps nothing of its message and no record, so it never went out and won't.
                        orders[index].status = .failed
                    }
                }
                // One of an app the identity had before ended with that app, also when its removal couldn't end it.
                if let sender = orders[index].appId, sender != appId, !orders[index].isSendUnclear {
                    orders[index].endWithItsApp(at: date)
                }
            }
        }
        if changed {
            notifyChanged()
            isTold = true
        }
        lock.withLock {
            for receipt in current.flatMap(\.periods).compactMap(\.receipt) {
                verifiedPayments[receipt.attemptId] = nil
                usdtTransfers[receipt.attemptId] = nil
            }
        }
        try await keepMissedReceipts(of: current, wallet)
        try await followReceipts(wallet)
    }

    /// Right after Paykit was asked, as the wallet can close, with its last backup, before another read of the feed.
    private func checkNotices(_ wallet: PaykitRequestsWallet) async {
        do {
            try await noticesStand(wallet.notices())
        } catch {
            Logger.warn("Paykit notices not read: \(PaykitWalletService.describe(error))", context: Self.context)
        }
    }

    private func isLeftUnconfirmed(_ key: Data, reading record: AnyHashable, _ wallet: PaykitRequestsWallet) -> Bool {
        lock.withLock {
            let left = unconfirmedCredits[key]
            return left?.record == record && left?.wallet === (wallet as AnyObject) && left?.reconciliation == reconciliations
        }
    }

    /// These answers show the payment as received but unconfirmed and ask nothing (host guide, "Crediting a payment exactly
    /// once"), so they aren't asked for again until the record changes or the wallet opens anew. Any other is, by every read.
    /// So is `maybe_credited` while records are still to be listed, as listing them can lift it.
    private func leaveUnconfirmed(_ error: Error, _ key: Data, _ asked: UnconfirmedCredit, isReadWhole: Bool) {
        guard let code = (error as? WalletError).flatMap(Self.failure)?.code(), Self.unconfirmedCreditCodes.contains(code),
              isReadWhole || code != "maybe_credited"
        else { return }
        lock.withLock { unconfirmedCredits[key] = asked }
    }

    /// Adds what `records` say this wallet asked for that no order is of, as after a restore.
    private func list(_ records: [PayeeRequest], _ wallet: PaykitRequestsWallet) throws {
        var listed: [PaykitSentRequest] = []
        try mutateOrders { orders in
            listed = Self.unlisted(in: records, orders: orders)
            orders += listed
        }
        guard listed.contains(where: { $0.frequency == nil }) else { return }
        // Their payments can have arrived long ago.
        lock.withLock {
            isReceivedCheckOwed = true
            arePayersOwed = true
        }
        nameOwedPayers(wallet)
    }

    /// What this wallet asked for that `orders` don't have. A record that may be of an order whose send ended unclear, or is under
    /// way, is left to that one.
    private static func unlisted(in records: [PayeeRequest], orders: [PaykitSentRequest]) -> [PaykitSentRequest] {
        var listed = Set(orders.compactMap(\.requestHash))
        let unclear = orders.filter(\.isSendUnclear)
        return records.compactMap { record in
            guard let hash = record.requestHash, !listed.contains(hash),
                  var request = record.recurring ? PaykitSentRequest(subscription: record) : PaykitSentRequest(oneTime: record),
                  !unclear.contains(where: { mayBe(record, of: $0) })
            else { return nil }
            listed.insert(hash)
            request.status = status(record, current: request.status)
            return request
        }
    }

    /// Whether `record`, which no order holds, may be of `order`, whose send is unclear.
    private static func mayBe(_ record: PayeeRequest, of order: PaykitSentRequest) -> Bool {
        if order.frequency == nil, !record.recurring, let peer = try? PaykitWalletContacts.peer(order.payer),
           record.payer == peer, record.paymentReference == PaykitPaymentReference.make(note: order.note, orderId: order.id)
        {
            return true
        }
        return Self.record(of: order, in: [record], orders: []) != nil
    }

    /// Has Paykit credit the payment that the record at `key` holds a proof of, `asked` as it reads now, and returns the receipt.
    /// Without one it credits nothing, as while the payment confirms. Every read asks again, but only the first such answer is new
    /// until the record changes or the wallet opens anew. A notice that Paykit adds with a later one is backed up by itself, see
    /// `PaykitStoreBackups.noticesStand`.
    private func credit(
        _ key: Data, _ asked: UnconfirmedCredit, _ wallet: PaykitRequestsWallet
    ) async throws -> (receiptMsgId: String?, isNew: Bool) {
        var isNew = true
        let receiptMsgId = try await sending(isRepeated: true, didNothing: { receiptMsgId in
            isNew = lock.withLock {
                guard receiptMsgId == nil else {
                    uncredited[key] = nil
                    return true
                }
                return uncredited.updateValue(asked, forKey: key)?.isSame(as: asked) != true
            }
            return !isNew
        }) { try await wallet.confirmPayment(record: key, details: nil) }
        return (receiptMsgId, isNew)
    }

    /// Has Paykit check the payment the proof of `record` names, and keeps with its order what that found. Returns whether any of it
    /// is new.
    @discardableResult
    private func confirmPayment(of record: PayeeRequest, _ asked: UnconfirmedCredit, _ wallet: PaykitRequestsWallet) async throws -> Bool {
        do {
            let (receiptMsgId, isNew) = try await credit(record.record, asked, wallet)
            return keepFound(receiptMsgId, of: record) || isNew
        } catch {
            // The order then says why its USDT transfer doesn't pay it.
            keepFound(nil, of: record)
            throw error
        }
    }

    /// Keeps the receipt Paykit sent for the payment of `record` and the USDT transfer found for it in one save, before the
    /// activity is read again, as that may fail. Returns whether a transfer that Paykit credited nothing for is new.
    @discardableResult
    private func keepFound(_ receiptMsgId: String?, of record: PayeeRequest) -> Bool {
        var isNew = false
        let payments = record.attemptId.flatMap { id in lock.withLock { verifiedPayments.removeValue(forKey: id) } }
        let transfer = record.attemptId.flatMap { id in lock.withLock { usdtTransfers.removeValue(forKey: id) } }
        do {
            if let receiptMsgId {
                let receipt = PaykitSentReceipt(msgId: receiptMsgId, payments: payments)
                try mutateOrders { credit(receipt, transfer, for: record, in: &$0) }
            } else if let transfer {
                try mutateOrders { orders in
                    // One transfer shows with one order only. A paid order keeps what paid it, whatever an older proof names, and takes
                    // only the one its receipt names, which it can lack after a restore.
                    guard let index = orders.firstIndex(where: { $0.requestHash == record.requestHash }),
                          orders[index].receipt.map({ $0.payments?.contains(transfer.transfer) == true }) ?? !orders[index].isCredited
                    else { return }
                    // Another order keeps it, unless only this one's receipt names it.
                    let isNamed = orders[index].receiptNames(transfer.transfer)
                    let holders = orders.indices.filter { $0 != index && orders[$0].usdtReceived?.transfer == transfer.transfer }
                    guard holders.allSatisfy({ isNamed && !orders[$0].receiptNames(transfer.transfer) }) else { return }
                    for holder in holders {
                        orders[holder].usdtReceived = nil
                    }
                    isNew = orders[index].usdtReceived != transfer
                    orders[index].usdtReceived = transfer
                }
            }
        } catch {
            Logger.warn("What was found for a Paykit payment not kept: \(error)", context: Self.context)
            return false
        }
        return isNew
    }

    /// The order keeps only what paid it. No other order keeps that USDT transfer, as one that Paykit refused it for may.
    private func credit(
        _ receipt: PaykitSentReceipt, _ transfer: PaykitUsdtReceived?, for record: PayeeRequest, in orders: inout [PaykitSentRequest]
    ) {
        if !orders.contains(where: { $0.requestHash == record.requestHash }), let index = orders.firstIndex(where: {
            // The end of its send is still unclear, but what was paid was requested.
            $0.requestHash == nil && !sendsInFlight.contains($0.id) && Self.record(of: $0, in: [record], orders: orders) != nil
        }) {
            orders[index].link(record)
        }
        // Of two checks at once only one has what was found.
        guard let index = orders.firstIndex(where: { $0.requestHash == record.requestHash }),
              receipt.payments != nil || orders[index].receipt == nil else { return }
        if let transfer {
            for other in orders.indices where orders[other].usdtReceived?.transfer == transfer.transfer {
                orders[other].usdtReceived = nil
            }
        }
        orders[index].receipt = receipt
        // Paykit can name a receipt it sent without checking the payment again, which says nothing of what paid it.
        orders[index].usdtReceived = receipt.payments == nil ? transfer ?? orders[index].usdtReceived : transfer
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
        let reconciliation = lock.withLock { reconciliations }
        for record in asked {
            do {
                let asked = UnconfirmedCredit(record: record, wallet: wallet as AnyObject, reconciliation: reconciliation)
                try await confirmPayment(of: record, asked, wallet)
            } catch {
                Logger.warn("A Paykit receipt not read again: \(PaykitWalletService.describe(error))", context: Self.context)
            }
        }
    }

    private func followReceipts(_ wallet: PaykitRequestsWallet) async throws {
        var states: [String: PaykitSentReceipt.State] = [:]
        let sent = try lock.withLock { try orders.load() }.flatMap { [$0.receipt].compactMap(\.self) + ($0.periodReceipts ?? []) }
        for receipt in sent where receipt.state != .sent && receipt.state != .unknown {
            do {
                let state: PaykitSentReceipt.State = switch try await wallet.messageDelivery(msgId: receipt.msgId) {
                case .accepted: .sent
                case .failed: .failed
                // Paykit forgets a delivery long after it was accepted, at a restore and as it gives one up.
                case nil: receipt.state == .failed ? .failed : .unknown
                default: .sending
                }
                if state != receipt.state {
                    states[receipt.msgId] = state
                }
            } catch WalletError.Closed {
                return
            } catch {
                Logger.warn("A receipt's delivery not read: \(PaykitWalletService.describe(error))", context: Self.context)
            }
            guard !Task.isCancelled else { return }
        }
        guard !states.isEmpty else { return }
        func followed(_ receipt: PaykitSentReceipt) -> PaykitSentReceipt {
            var receipt = receipt
            // Another refresh can have saved it as sent meanwhile.
            receipt.state = receipt.state == .sent ? .sent : states[receipt.msgId] ?? receipt.state
            return receipt
        }
        try mutateOrders { orders in
            for index in orders.indices {
                orders[index].receipt = orders[index].receipt.map(followed)
                orders[index].periodReceipts = orders[index].periodReceipts?.map(followed)
            }
        }
    }

    /// The record of an order's request, by the payment reference it was sent with. A note is the reference of every request
    /// that carries it, so the payer, the amount, the ways to pay and the expiry must be the record's too, and one that another
    /// order holds is not this one's.
    static func record(of order: PaykitSentRequest, in records: [PayeeRequest], orders: [PaykitSentRequest]) -> PayeeRequest? {
        guard let peer = try? PaykitWalletContacts.peer(order.payer) else { return nil }
        let reference = PaykitPaymentReference.make(note: order.note, orderId: order.id)
        let linked = Set(orders.compactMap(\.requestHash))
        return records.first { record in
            guard let hash = record.requestHash, !linked.contains(hash), record.paymentReference == reference,
                  record.payer == peer, record.amount == order.price.wire,
                  isSameExpiry(record.proposalExpiresAtMs, order.proposalExpiresAtMs)
            else { return false }
            if let frequency = order.frequency {
                return record.recurrence == frequency.recurrence(startingAt: order.createdAt)
            }
            guard !record.recurring, case let .endpoints(endpoints) = record.destination else { return false }
            let bitcoin = endpoints.filter { $0.identifier != PaykitUsdt.identifier }
            return Set(bitcoin.map(\.payload)) == Set([order.invoice, order.address].compactMap { $0 }) &&
                (bitcoin.count < endpoints.count) == (order.usdtUnits != nil)
        }
    }

    /// Whether nothing in their records would tell the two orders apart.
    private static func isSameRequest(_ one: PaykitSentRequest, _ other: PaykitSentRequest) -> Bool {
        PubkyPublicKeyFormat.matches(one.payer, other.payer) && one.price == other.price &&
            PaykitPaymentReference.make(note: one.note, orderId: one.id) == PaykitPaymentReference.make(note: other.note, orderId: other.id) &&
            one.invoice == other.invoice && one.address == other.address &&
            isSameExpiry(one.proposalExpiresAtMs, other.proposalExpiresAtMs) &&
            one.frequency?.recurrence(startingAt: one.createdAt) == other.frequency?.recurrence(startingAt: other.createdAt)
    }

    /// An order from the wallet backup has its time rounded to the millisecond, where its terms have it cut off.
    private static func isSameExpiry(_ one: UInt64?, _ other: UInt64?) -> Bool {
        guard let one, let other else { return one == other }
        return max(one, other) - min(one, other) <= 1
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

    static func status(_ record: PayeeRequest, current: PaykitSentRequest.Status) -> PaykitSentRequest.Status {
        switch record.status {
        // The payee's own record reads requested whatever the delivery did, so it never undoes a cancel or a failed delivery.
        case .requested: [.cancelled, .failed].contains(current) ? current : .requested
        case .accepted: .accepted
        case .rejected: .declined
        // The payer ends a request it already tried to pay with a cancel, which declines it like a rejection. Either side
        // ends a subscription with one, which then runs until it is paid through.
        case .cancelled: record.stoppedBy == .payer && !record.recurring ? .declined : .cancelled
        case .proofReceived: .proofReceived
        case .receipted: .paid
        case .other: current
        }
    }

    // MARK: Helpers

    /// The public key of the identity whose wallet is open.
    var identity: Data? {
        openIdentity().flatMap { try? PaykitWalletContacts.peer($0) }
    }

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

    /// Saves only what `change` changes.
    private func mutateOrders(_ change: (inout [PaykitSentRequest]) -> Void) throws {
        let isBackupChanged = try lock.withLock {
            let saved = try orders.load()
            var current = saved
            change(&current)
            guard current != saved else { return false }
            try orders.save(current)
            areOrdersUntold = true
            return PaykitBackedUpRecords.isChanged(from: saved, to: current)
        }
        if isBackupChanged {
            PaykitWalletBackupStore.recordsChanged()
        }
    }

    func notifyChanged() {
        lock.withLock { areOrdersUntold = false }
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
