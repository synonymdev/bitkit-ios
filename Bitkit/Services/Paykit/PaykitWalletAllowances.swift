import Combine
import Foundation
import Paykit

/// The wallet calls Allowances need (Paykit host guide, "Allowances").
protocol PaykitAllowancesWallet: Sendable {
    func appId() async throws -> Data
    func allowances() async throws -> AllowanceList
    func proposeExecutableAllowance(to: Data, terms: AllowanceTerms, userConfirmed: Bool) async throws -> SentAllowance
    func acceptExecutableAllowance(record: Data, userConfirmed: Bool) async throws -> String
    func acceptAllowance(record: Data) async throws -> String
    func rejectAllowance(record: Data) async throws -> String
    func endAllowance(record: Data) async throws -> String
    func confirmAllowanceExecutor(hold: AllowanceHold, userConfirmed: Bool) async throws
    func resumeAllowanceExecutor(record: Data) async throws
    func allowanceResume(record: Data) async throws -> AllowanceResume
    func confirmAllowanceResume(token: AllowanceResumeToken, userConfirmed: Bool) async throws -> ResumeOutcome
    /// Ends the wait of the call under way for the user's own Dispatch.
    func stopWaitingForDispatch()
    func ledgerAlarm() async throws -> DispatchAlarm?
    /// Reads the feed once, so an Allowance that may have been sent shows.
    @discardableResult
    func catchUp() async throws -> PaykitFeedReadEnd
}

extension NativeWallet: PaykitAllowancesWallet {}

/// An Allowance as the screens show it.
struct PaykitAllowance: Identifiable, Hashable {
    enum Status: Equatable {
        case active
        case notYetActive
        case expired
        case awaitingAnswer
        case awaitingMyAnswer
        case declined
        case ended
        /// It pays nothing until the user ends it: both sides hold another one, or this wallet can't pay under it any more.
        case conflicted
    }

    let record: Data
    let counterparty: String
    let role: AllowanceRole
    /// This identity proposed it, not the contact.
    let isProposedHere: Bool
    private let recordedStatus: Status
    /// Accepted, and on hold while Paykit checks its record for a conflict, which may never settle.
    private let isHeldForCheck: Bool
    /// Another app of this identity pays under it.
    let isPaidElsewhere: Bool
    /// This wallet never pays under it again, as one that was restored: only a new one pays.
    let needsNewOne: Bool
    let perPaymentMaxSats: UInt64?
    let monthlyLimitSats: UInt64?
    /// The dollar limits the user picked when setting it.
    fileprivate(set) var limits: PaykitAllowanceLimits?
    /// What was paid under it, nil where Paykit can't tell an amount it trusts.
    let autoPaidSats: UInt64?
    let activeFrom: Date?
    let expiresAt: Date?

    var id: Data {
        record
    }

    /// This identity pays under it.
    var isAllower: Bool {
        role == .allower
    }

    var canEnd: Bool {
        recordedStatus == .active || recordedStatus == .awaitingAnswer || isHeldForCheck
    }

    var isDeclinedOrEnded: Bool {
        recordedStatus == .declined || recordedStatus == .ended
    }

    /// Proposed by this wallet and not answered yet.
    var isAwaitingAnswer: Bool {
        recordedStatus == .awaitingAnswer
    }

    var isAnswerable: Bool {
        recordedStatus == .awaitingMyAnswer
    }

    /// A received proposal whose proposer pays. The money and the decision are theirs, so this wallet accepts it without
    /// asking. One that makes this wallet pay waits for the user's decision.
    var isOfferFromAllower: Bool {
        isAnswerable && role == .allowee
    }

    func status(at now: Date) -> Status {
        guard recordedStatus == .active else { return recordedStatus }
        if let expiresAt, now >= expiresAt {
            return .expired
        }
        if needsNewOne {
            return .conflicted
        }
        if let activeFrom, now < activeFrom {
            return .notYetActive
        }
        return .active
    }

    /// Nil for one Bitkit can't show truly: without bitcoin terms, or where this wallet would pay within other limits than
    /// Bitkit's own. `isExecutor` unless another app of the identity pays under it, and `canResume` unless its payments can't.
    init?(_ view: AllowanceView, limits picked: PaykitAllowanceLimits? = nil, isExecutor: Bool = true, canResume: Bool = true) {
        guard let counterparty = try? PaykitWalletContacts.publicKey(view.counterparty), let role = view.role, role != .other,
              let terms = view.terms, terms.asset == PaykitBitcoin.asset
        else { return nil }
        let bitkitLimits = Self.bitkitLimits(terms)
        guard role == .allowee || bitkitLimits != nil else { return nil }
        record = view.record
        self.counterparty = counterparty
        self.role = role
        isProposedHere = view.proposedHere
        recordedStatus = Self.status(view.status, proposedHere: view.proposedHere)
        isHeldForCheck = view.status == .awaitingConflictCheck && view.acceptanceCreatedAtMs != nil
        isPaidElsewhere = role == .allower && !isExecutor
        needsNewOne = role == .allower && !(isExecutor && canResume) && !PaykitWalletAllowances.isPaused(view)
        perPaymentMaxSats = bitkitLimits?.perPayment
        monthlyLimitSats = bitkitLimits?.monthly
        limits = picked
        autoPaidSats = view.totals.flatMap { PaykitBitcoin.sats($0.paid) }
        activeFrom = terms.activeFrom.flatMap(Self.date)
        expiresAt = terms.expiresAt.flatMap(Self.date)
    }

    private static func date(_ value: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        if let date = formatter.date(from: value) {
            return date
        }
        formatter.formatOptions.insert(.withFractionalSeconds)
        return formatter.date(from: value)
    }

    /// Nil for other terms than Bitkit's own: bitcoin, a whole-sat maximum for each payment and one limit for each calendar
    /// month, nothing else capped.
    static func bitkitLimits(_ terms: AllowanceTerms) -> (perPayment: UInt64, monthly: UInt64)? {
        guard terms.asset == PaykitBitcoin.asset, terms.lifetimeAmountLimit == nil, terms.periodLimits.count == 1,
              terms.activeFrom == nil, terms.expiresAt == nil, terms.allowedPaymentEndpointIdentifiers == nil,
              terms.perPaymentAmount.flatMap({ PaykitBitcoin.sats($0.minimum) }) == 0,
              let limit = terms.periodLimits.first, limit.paymentCountLimit == nil,
              case let .anchored(every, unit, anchor) = limit.period, every == 1, unit == "month",
              anchor == PaykitWalletAllowances.monthAnchor,
              let monthly = limit.amountLimit.flatMap(PaykitBitcoin.sats),
              let perPayment = terms.perPaymentAmount.flatMap({ PaykitBitcoin.sats($0.maximum) })
        else { return nil }
        return (perPayment, monthly)
    }

    static func status(_ status: AllowanceStatus, proposedHere: Bool) -> Status {
        switch status {
        case .proposed: proposedHere ? .awaitingAnswer : .awaitingMyAnswer
        case .accepted: .active
        case .rejected: .declined
        case .ended: .ended
        case .conflicted, .awaitingConflictCheck, .other: .conflicted
        }
    }
}

extension AllowanceView {
    /// Accepted, and this wallet pays under it within Bitkit's own limits. Under others nothing is confirmed, resumed or paid.
    var isPayable: Bool {
        status == .accepted && role == .allower && terms.flatMap(PaykitAllowance.bitkitLimits) != nil
    }

    /// Whether an end still has something to end. Paykit takes none once it is over.
    var isOpen: Bool {
        [.proposed, .accepted, .awaitingConflictCheck].contains(status)
    }

    /// Whether the app `appId` pays under it, as each does before its first grant. A wallet that was restored or installed
    /// anew is another app to Paykit than the one that set the Allowance.
    func isExecuted(by appId: Data) -> Bool {
        executorAppId == nil || executorAppId == appId
    }
}

/// Why nothing is paid automatically although this wallet pays under an Allowance.
enum PaykitAllowancePause: Equatable {
    /// The wallet was restored from a backup, or its account started again after the server lost it, until the user resumes.
    /// `mayHaveEnded` where the backup may be older than the end of an Allowance, which resuming would bring back.
    case walletRestored(mayHaveEnded: Bool)
    /// Paykit asks for the user's yes again, until the user resumes.
    case needsConfirmation
    /// Paykit offers no way to resume, or pays nothing at all while a ledger alarm stands.
    case unavailable

    var canResume: Bool {
        switch self {
        case .walletRestored, .needsConfirmation: true
        case .unavailable: false
        }
    }
}

/// The automatic payments as the user sees them paused. A yes to that confirms the `offers` alone.
struct PaykitPausedPayments {
    enum Offer {
        case resume(AllowanceResumeToken)
        case confirm(AllowanceHold)
        /// It couldn't be read, so the user wasn't told yet what resuming means.
        case unread
    }

    let pause: PaykitAllowancePause
    /// By the record of the Allowance each is for.
    var offers: [(record: Data, offer: Offer)] = []
}

enum PaykitAllowanceError: LocalizedError {
    case unavailable
    /// The wallet has this one for the contact already and the user didn't see it, so no new one is set beside it.
    case alreadySet(PaykitAllowance)

    var errorDescription: String? {
        t("subscriptions__allowance_error_unavailable")
    }
}

/// Allowances on the open Paykit wallet. `PaykitAutomaticPayments` pays under them.
final class PaykitWalletAllowances: @unchecked Sendable {
    static let shared = PaykitWalletAllowances()

    /// Posted when an Allowance changed, so screens that show them reload.
    static let changedNotification = Notification.Name("PaykitAllowancesChanged")
    static let changedPublisher: AnyPublisher<Void, Never> = NotificationCenter.default.publisher(for: changedNotification)
        .map { _ in }.receive(on: DispatchQueue.main).eraseToAnyPublisher()

    /// Bitkit's terms: a per-payment range up to a maximum and a limit per anchored UTC calendar month.
    static let monthAnchor = "2025-01-01T00:00:00Z"

    private static let context = "PaykitWalletAllowances"

    /// With the `paymentToastRemovals` as it was told, so that one still on its way when its identity leaves isn't told to the next.
    private static let events = PassthroughSubject<(event: PaykitAllowanceEvent, removals: Int), Never>()
    /// Received on the main thread. One publisher for all: a view that names a new one each time it updates subscribes anew,
    /// and loses the event that is on its way to the main thread just then.
    static let eventPublisher: AnyPublisher<PaykitAllowanceEvent, Never> = events.receive(on: DispatchQueue.main)
        .filter { $0.removals == ToastWindowManager.paymentToastRemovals }.map(\.event).eraseToAnyPublisher()

    private let wallet: @Sendable () async -> PaykitAllowancesWallet?
    private let state: PaykitStateFile<PaykitAllowanceState>
    private let walletBackup: PaykitWalletBackupStore
    /// The public key of the identity whose wallet is open.
    private let identity: @Sendable () -> Data?
    private let automaticPayments: PaykitAutomaticPayments
    private let isNodeRunning: @Sendable () -> Bool
    private let isEnabled: @Sendable () -> Bool
    private let tell: @Sendable (PaykitAllowanceEvent) -> Void
    /// Asks for a backup of Paykit's store and for a pass over what waits to be sent, for what this wallet did itself: its feed
    /// doesn't always tell.
    private let storeChanged: @Sendable () -> Void
    /// As `storeChanged` when the call can have left a message all the same. `isRepeated` when the feed makes it again, or the
    /// user does, so that the feed needn't be read at once.
    private let callFailed: @Sendable (_ error: Error, _ isRepeated: Bool) -> Void
    /// Has the requests show what a read of the feed brought, which can end a payment being prepared.
    private let showRead: @Sendable (PaykitAllowancesWallet) async -> Void
    /// Whether a read of the feed got to its end since the wallet opened, and if given one that began after `since`.
    private let wasReadWhole: @Sendable (_ wallet: PaykitAllowancesWallet, _ since: ContinuousClock.Instant?) -> Bool
    private let isAway: @Sendable () -> Bool
    private let reads = PaykitWalletReads.shared
    private let lock = NSLock()
    private var alarm: DispatchAlarm?
    /// Offers the user was told about, so one whose mark couldn't be cleared isn't told again after every read.
    private var announcedOffers: Set<String> = []
    /// The generation of the account in which each Allowance's executor last went on, by its record.
    private var resumedIn: [Data: UInt64] = [:]
    private var lastAllowances = PaykitLastListed<Data, AllowanceView>(id: \.record)
    private var lastShown: (identity: Data?, allowances: [PaykitAllowance]) = (nil, [])
    /// When a proposal last ended that may have been sent. The wallet can lack it until a read that began later got to the end.
    private var mayHaveSentAt: ContinuousClock.Instant?
    private let pendingChanges = PaykitPendingWork()
    private let dispatchWait: PaykitDispatchWait

    init(
        wallet: @escaping @Sendable () async -> PaykitAllowancesWallet? = { await PaykitWalletService.shared.nativeWallet },
        state: PaykitStateFile<PaykitAllowanceState> = .live,
        walletBackup: PaykitWalletBackupStore = .keychain,
        identity: @escaping @Sendable () -> Data? = { PaykitWalletService.openWalletIdentity.flatMap { try? PaykitWalletContacts.peer($0) } },
        automaticPayments: PaykitAutomaticPayments = .shared,
        isNodeRunning: @escaping @Sendable () -> Bool = { LightningService.shared.isRunning },
        isEnabled: @escaping @Sendable () -> Bool = { PaykitFeatureFlags.areAllowancesEnabled },
        tell: @escaping @Sendable (PaykitAllowanceEvent) -> Void = { PaykitWalletAllowances.tell($0) },
        storeChanged: @escaping @Sendable () -> Void = {
            PaykitWalletReads.shared.expire()
            PaykitWalletService.callEnded()
        },
        callFailed: @escaping @Sendable (_ error: Error, _ isRepeated: Bool) -> Void = { PaykitWalletService.callEnded($0, isRepeated: $1) },
        showRead: @escaping @Sendable (PaykitAllowancesWallet) async -> Void = { wallet in
            guard let wallet = wallet as? NativeWallet else { return }
            await PaykitWalletRequests.shared.showRead(of: wallet)
        },
        wasReadWhole: @escaping @Sendable (_ wallet: PaykitAllowancesWallet, _ since: ContinuousClock.Instant?) -> Bool = {
            PaykitWalletRequests.shared.wasReadWhole($0, since: $1)
        },
        isAway: @escaping @Sendable () -> Bool = { PaykitWalletService.isWalletAway },
        dispatchWait: PaykitDispatchWait = PaykitDispatchWait()
    ) {
        self.dispatchWait = dispatchWait
        self.isAway = isAway
        self.wallet = wallet
        self.state = state
        self.walletBackup = walletBackup
        self.identity = identity
        self.automaticPayments = automaticPayments
        self.isNodeRunning = isNodeRunning
        self.isEnabled = isEnabled
        self.tell = tell
        self.storeChanged = storeChanged
        self.callFailed = callFailed
        self.showRead = showRead
        self.wasReadWhole = wasReadWhole
    }

    static func tell(_ event: PaykitAllowanceEvent) {
        events.send((event, ToastWindowManager.paymentToastRemovals))
    }

    /// Whether the wallet is closed only while the app is in the background, so the list stays as last read.
    var isWalletAway: Bool {
        isAway()
    }

    /// The Allowances as they were read last for the identity whose wallet is open.
    var lastRead: [PaykitAllowance] {
        guard let identity = identity() else { return [] }
        return lock.withLock { lastShown.identity == identity ? lastShown.allowances : [] }
    }

    func allowances() async throws -> [PaykitAllowance] {
        try await read(openWallet()).allowances.listed()
    }

    /// The list for the screen, also while the wallet hasn't listed all, and why its automatic payments are paused. Both come
    /// from one read of Paykit, so the pause is of the rows beside it. A look that decides about a payment reads for itself.
    func shownAllowancesAndPause() async throws
        -> (list: PaykitShownList<PaykitAllowance>, paused: Result<PaykitPausedPayments?, Error>)
    {
        let wallet = try await openWallet()
        let (list, _, _, views) = try await read(wallet)
        do {
            return try await (list, .success(pausedPayments(of: views, wallet)))
        } catch {
            return (list, .failure(error))
        }
    }

    /// `hasAllThatOpen` and `isWhole` as in `AllowanceList`.
    private func read(
        _ wallet: PaykitAllowancesWallet
    ) async throws -> (
        allowances: PaykitShownList<PaykitAllowance>, hasAllThatOpen: Bool, isWhole: Bool, views: PaykitShownList<AllowanceView>
    ) {
        // Another one can have been signed in while this waited for the wallet.
        let identity = identity()
        let (views, hasAllThatOpen, isWhole) = try await listedAllowances(wallet)
        let appId = try await wallet.appId()
        let (limits, ending) = (pickedLimits(), automaticPayments.endingAllowances)
        let allowances = views.entries.compactMap { listed in
            let isExecutor = listed.isExecuted(by: appId)
            var view = listed
            // One the user ended reads as over before Paykit recorded its end, unless another app pays under it: that one can until then.
            if isExecutor || listed.role != .allower {
                if listed.isOpen, ending.contains(listed.record.hex) {
                    view.status = .ended
                }
            } else if listed.endNotRecorded, listed.acceptanceCreatedAtMs != nil {
                view.status = .accepted
            }
            return PaykitAllowance(
                view, limits: limits[view.record.hex], isExecutor: isExecutor, canResume: !automaticPayments.isNotResumed(view.record)
            )
        }
        if views.refusal == nil {
            lock.withLock { lastShown = (identity, allowances) }
        }
        return (PaykitShownList(entries: allowances, refusal: views.refusal), hasAllThatOpen, isWhole, views)
    }

    /// The Allowances as Paykit lists them, with those listed before in place of the ones left out.
    private func listedAllowances(
        _ wallet: PaykitAllowancesWallet
    ) async throws -> (views: PaykitShownList<AllowanceView>, hasAllThatOpen: Bool, isWhole: Bool) {
        let list = try await wallet.allowances()
        let views = lock.withLock { lastAllowances.records(list.entries, isWhole: list.isWhole, of: wallet as AnyObject) }
        return (PaykitShownList(entries: views, refusal: list.refusal), list.hasAllThatOpen, list.isWhole)
    }

    /// The user confirmed the counterparty, the limits and that this wallet pays under them. None is sent beside one for the
    /// contact that isn't among the `seen` records, those the user saw listed: two would pay up to twice the limits. It throws
    /// `alreadySet` with that one then. So the user can try again after an error that leaves open whether this one was sent.
    /// Returns the record of the new one.
    @discardableResult
    func propose(
        to publicKey: String, terms: AllowanceTerms, limits: PaykitAllowanceLimits, besides seen: [Data] = []
    ) async throws -> Data {
        try await pendingChanges.run { try await proposeNow(to: publicKey, terms: terms, limits: limits, besides: seen) }
    }

    private func proposeNow(
        to publicKey: String, terms: AllowanceTerms, limits: PaykitAllowanceLimits, besides seen: [Data]
    ) async throws -> Data {
        let peer = try PaykitWalletContacts.peer(publicKey)
        let wallet = try await openWallet()
        guard let identity = identity() else { throw PaykitRequestsError.walletUnavailable }
        guard let (perPaymentSats, monthlySats) = PaykitAllowance.bitkitLimits(terms) else { throw PaykitAllowanceError.unavailable }
        let open = try lock.withLock { try state.load() }.openTry(of: identity, for: peer)
        let seen = open?.seen ?? seen
        func attempt(_ limits: PaykitAllowanceLimits?, record: Data? = nil) -> PaykitAllowanceTry {
            PaykitAllowanceTry(seen: seen, perPaymentSats: perPaymentSats, monthlySats: monthlySats, limits: limits, record: record)
        }
        // The Allowance of an earlier try the user wasn't shown can be among the records left out, also among those that never open.
        if let (found, isOfTry) = try await unseenAllowance(for: publicKey, of: open ?? attempt(limits), wallet, isRepeated: open != nil) {
            var unseen = found
            // One that no earlier try sent was set elsewhere, so what is picked now isn't for it.
            let earlier = open.map { isOfTry ? $0.found(unseen) : $0 } ?? attempt(nil, record: unseen.record)
            try mutateState { $0.setOpenTry(earlier, of: identity, for: peer) }
            if isOfTry {
                keepLimits(of: earlier, for: &unseen, identity)
            }
            notifyChanged()
            throw PaykitAllowanceError.alreadySet(unseen)
        }
        // First, as the app can end before the answer. Without it the next try wouldn't look for this one, so none is sent then.
        let current = attempt(limits)
        try mutateState { $0.setOpenTry(current, of: identity, for: peer) }
        let sent: SentAllowance
        do {
            sent = try await reads.changing {
                try await userWaits(on: wallet) {
                    try await wallet.proposeExecutableAllowance(to: peer, terms: terms, userConfirmed: true)
                }
            }
        } catch where !Self.mayGoOut(error) {
            note { $0.setOpenTry(open, of: identity, for: peer) }
            throw error
        } catch {
            Logger.warn("An Allowance may have been sent: \(PaykitWalletService.describe(error))", context: Self.context)
            lock.withLock { mayHaveSentAt = .now }
            defer { notifyChanged() }
            // A read now would wait as long for the server again, or has no wallet any more, so the next try makes it.
            guard !PaykitWalletService.hadNoAnswer(error), !Self.wasCutOff(error) else {
                callFailed(error, true)
                throw error
            }
            let unseen = try? await unseenAllowance(for: publicKey, of: current, wallet)
            storeChanged()
            // Any other one leaves open whether this one was sent.
            guard let (found, isOfTry) = unseen, isOfTry else { throw error }
            var match = found
            note { $0.setOpenTry(current.found(match), of: identity, for: peer) }
            keepLimits(of: current, for: &match, identity)
            return match.record
        }
        // Until the user is shown that it was set, see `shows`. The app can end before that, and before its limits are kept.
        note { $0.setOpenTry(attempt(limits, record: sent.record), of: identity, for: peer) }
        storeChanged()
        keep(limits, for: sent.record, identity)
        notifyChanged()
        return sent.record
    }

    /// The user is shown the Allowance `record` for the contact, a new one or one there was already, so from now on they can set another
    /// one beside it. A try that may have sent one of its own since is still looked for, and one stays while nothing else has its limits. So does
    /// one that doesn't know its Allowance, unless this is another one: the next try finds what came of it.
    func shows(_ record: Data, for publicKey: String) {
        guard let identity = identity(), let peer = try? PaykitWalletContacts.peer(publicKey),
              let attempt = lock.withLock({ try? state.load() })?.openTry(of: identity, for: peer)
        else { return }
        let isAnother = lastRead.contains { $0.record == record && !attempt.isOf($0) }
        guard attempt.record != nil || isAnother else { return }
        if let limits = attempt.limits, attempt.record == record, !keep(limits, for: record, identity) {
            return
        }
        note { $0.setOpenTry($0.openTry(of: identity, for: peer)?.shown(record), of: identity, for: peer) }
    }

    /// Keeps how a try went on. One that stays as it was only has the next try show first what it finds.
    private func note(_ change: (inout PaykitAllowanceState) -> Void) {
        do {
            try mutateState(change)
        } catch {
            Logger.warn("Not kept how a try to set an Allowance went on: \(PaykitWalletService.describe(error))", context: Self.context)
        }
    }

    /// Keeps the dollar limits picked at `attempt` for `found`, unless that has its own or didn't come of it.
    private func keepLimits(of attempt: PaykitAllowanceTry, for found: inout PaykitAllowance, _ identity: Data) {
        guard let limits = attempt.limits, found.limits == nil, attempt.isOf(found) else { return }
        found.limits = limits
        keep(limits, for: found.record, identity)
    }

    /// Returns whether the wallet backup has limits for the Allowance `record`, those there before it `limits`.
    @discardableResult
    private func keep(_ limits: PaykitAllowanceLimits, for record: Data, _ identity: Data) -> Bool {
        do {
            try walletBackup.update {
                guard $0.allowanceLimits(of: identity)[record.hex] == nil else { return }
                $0.setAllowanceLimits(limits, record: record.hex, of: identity)
            }
            return true
        } catch {
            // The Allowance is sent all the same, and shows its bitcoin terms at today's rate.
            Logger.warn("Allowance limits not kept: \(PaykitWalletService.describe(error))", context: Self.context)
            return false
        }
    }

    /// An Allowance for the contact that this wallet pays under or proposed, if it has one that the user hadn't seen listed at `attempt`,
    /// first the one of that try. Throws while nothing says that there is none. Paykit can have kept one before the app started again or
    /// the user signed in again, and then nothing here knows of it until the wallet read its feed.
    private func unseenAllowance(
        for publicKey: String, of attempt: PaykitAllowanceTry, _ wallet: PaykitAllowancesWallet, isRepeated: Bool = false
    ) async throws -> (PaykitAllowance, isOfTry: Bool)? {
        var failure: Error?
        let sentAt = lock.withLock { mayHaveSentAt }
        if !wasReadWhole(wallet, sentAt) {
            do {
                var end = PaykitFeedReadEnd.more
                for _ in 0 ..< PaykitWalletRequests.maxFeedReads where end == .more {
                    end = try await wallet.catchUp()
                }
            } catch {
                failure = error
            }
            await showRead(wallet)
        }
        // Asked before the list is read, which can lack what a read that ends later brings.
        let wasReadWhole = wasReadWhole(wallet, sentAt)
        let (allowances, hasAllThatOpen, isWhole, _) = try await read(wallet)
        // Also in what came before a read that failed or stopped.
        let unseen = allowances.refusal != nil ? [] : allowances.entries.filter {
            $0.isAllower && $0.canEnd && PubkyPublicKeyFormat.matches($0.counterparty, publicKey) && !attempt.seen.contains($0.record)
        }
        if let found = unseen.first(where: attempt.isOf) ?? unseen.first {
            // Limits alone tell it only where no record is left out, as the one of the try can be among those.
            return (found, attempt.isOf(found) && (attempt.record != nil || isWhole))
        }
        if let failure {
            throw failure
        }
        _ = try allowances.listed()
        // One that the list names as declined or ended is over, so nothing of that try can be among the records left out.
        let isOver = allowances.entries.contains { $0.record == attempt.record && $0.isDeclinedOrEnded }
        guard isRepeated && !isOver ? isWhole : hasAllThatOpen, wasReadWhole else { throw PaykitAllowanceError.unavailable }
        return nil
    }

    /// Whether a new Allowance or an end that failed can go out all the same. Paykit can't tell of a store that failed whether it kept
    /// it there, as when iOS ends the background time during the call, and nobody is told what it kept before the wallet closed.
    private static func mayGoOut(_ error: Error) -> Bool {
        if case WalletError.Storage = error {
            return true
        }
        return wasCutOff(error) || PaykitWalletService.mayTakeEffect(error)
    }

    /// Whether the app closed the wallet before the call was over, as in the background or at a sign-out.
    private static func wasCutOff(_ error: Error) -> Bool {
        if case WalletError.Closed = error {
            return true
        }
        return error is CancellationError
    }

    /// Returns once neither a proposal nor the user's answer to an Allowance is under way: they still write after their call.
    func changesSettled() async {
        await pendingChanges.settled()
    }

    /// An Allowance a contact asks this wallet to pay under, whose review didn't open by itself yet.
    func proposalForPresentation() async throws -> PaykitAllowance? {
        guard isEnabled() else { return nil }
        let proposals = try await allowances().filter { $0.isAnswerable && $0.isAllower }
        guard !proposals.isEmpty, let identity = identity() else { return nil }
        let presented = try walletBackup.current().presentedAllowances(of: identity)
        return proposals.first { !presented.contains($0.record.hex) }
    }

    func markProposalPresented(_ allowance: PaykitAllowance) {
        guard let identity = identity() else { return }
        do {
            try walletBackup.update { $0.setAllowancePresented(record: allowance.record.hex, of: identity) }
        } catch {
            Logger.warn("Allowance proposal not marked as shown: \(PaykitWalletService.describe(error))", context: Self.context)
        }
    }

    /// Accepting as the payer grants this wallet's executor, on the user's yes.
    func accept(_ allowance: PaykitAllowance) async throws {
        try await pendingChanges.run { try await acceptNow(allowance) }
    }

    /// Makes a call that can leave a message for a contact, and has that sent.
    private func sending<T>(isRepeated: Bool = false, _ call: () async throws -> T) async throws -> T {
        do {
            let answer = try await reads.changing(call)
            storeChanged()
            return answer
        } catch {
            callFailed(error, isRepeated)
            throw error
        }
    }

    /// Makes a call that the user waits for. Never for one made on its own. Unlike a payment, it is stopped also once its sheet is
    /// closed: the action belongs to the app (`PaykitActionsUnderWay`), and the user then only hears sooner that nothing changed.
    private func userWaits<T>(on wallet: PaykitAllowancesWallet, _ call: () async throws -> T) async rethrows -> T {
        let stops = Task { [dispatchWait] in await dispatchWait.run { wallet.stopWaitingForDispatch() } }
        defer { stops.cancel() }
        return try await call()
    }

    private func acceptNow(_ allowance: PaykitAllowance) async throws {
        let wallet = try await openWallet()
        do {
            if allowance.isAllower {
                try await automaticPayments.leaveOpenRequests()
                _ = try await sending {
                    try await userWaits(on: wallet) {
                        try await wallet.acceptExecutableAllowance(record: allowance.record, userConfirmed: true)
                    }
                }
            } else {
                _ = try await sending { try await userWaits(on: wallet) { try await wallet.acceptAllowance(record: allowance.record) } }
            }
        } catch let WalletError.NotSent(failure) where failure.code() == "already_accepted" {
            // An acceptance that landed earlier.
        }
        if allowance.isAllower {
            await automaticPayments.payWaiting()
        }
        notifyChanged()
    }

    func reject(_ allowance: PaykitAllowance) async throws {
        try await pendingChanges.run { try await rejectNow(allowance) }
    }

    private func rejectNow(_ allowance: PaykitAllowance) async throws {
        let wallet = try await openWallet()
        _ = try await sending { try await userWaits(on: wallet) { try await wallet.rejectAllowance(record: allowance.record) } }
        notifyChanged()
    }

    /// Returns whether nothing confirms the end yet: it is kept here and goes out later.
    @discardableResult
    func end(_ allowance: PaykitAllowance) async throws -> Bool {
        try await pendingChanges.run { try await endNow(allowance) }
    }

    private func endNow(_ allowance: PaykitAllowance) async throws -> Bool {
        let wasEnding = automaticPayments.isEnding(allowance.record.hex)
        automaticPayments.noteEnd(of: allowance.record)
        defer { notifyChanged() }
        var asked: PaykitAllowancesWallet?
        do {
            let wallet = try await openWallet()
            asked = wallet
            _ = try await sending { try await userWaits(on: wallet) { try await wallet.endAllowance(record: allowance.record) } }
            let list = try? await wallet.allowances()
            await automaticPayments.payWaiting()
            return !Self.confirms(list, endOf: allowance)
        } catch {
            Logger.warn("Allowance may not have ended yet: \(PaykitWalletService.describe(error))", context: Self.context)
            // Paykit keeps an end before it sends it, so a call that failed in between ended it all the same. The list says so.
            let listed = try? await asked?.allowances().entries.first { $0.record == allowance.record }
            if let listed, listed.status == .ended {
                return listed.endNotRecorded
            }
            // The one before may have gone out.
            if !wasEnding, !Self.mayGoOut(error) {
                automaticPayments.noteEndFailed(of: allowance.record)
            }
            // `endAgain` goes on with one that stays noted. Another app can still pay under it until then, which the user is told.
            guard automaticPayments.endingAllowances.contains(allowance.record.hex), !allowance.isPaidElsewhere else { throw error }
            return true
        }
    }

    /// Whether `list`, read once Paykit answered the call that ended `allowance`, says that this is recorded. Paykit answers also when
    /// it only kept the end. An offer that was taken back isn't listed any more.
    private static func confirms(_ list: AllowanceList?, endOf allowance: PaykitAllowance) -> Bool {
        guard let list else { return false }
        guard let listed = list.entries.first(where: { $0.record == allowance.record }) else {
            return allowance.isAwaitingAnswer && list.complete && list.leftOut == 0
        }
        return listed.status == .ended && !listed.endNotRecorded
    }

    /// Ends each of `allowances` that the user ended before Paykit had it, as when the app closed first, or that the contact accepted
    /// meanwhile. Each goes again after the next read, until Paykit lists it as over.
    private func endAgain(_ allowances: [AllowanceView], wallet: PaykitAllowancesWallet) async {
        let ending = automaticPayments.endingAllowances
        for allowance in allowances where ending.contains(allowance.record.hex) {
            guard !Task.isCancelled else { return }
            guard allowance.isOpen else {
                automaticPayments.noteEnded(allowance.record)
                continue
            }
            do {
                _ = try await sending(isRepeated: true) { try await wallet.endAllowance(record: allowance.record) }
            } catch {
                Logger.warn("Allowance not ended: \(PaykitWalletService.describe(error))", context: Self.context)
            }
        }
    }

    /// Why automatic payments are paused, or nil when none are. While one Allowance can be resumed that is what counts, since
    /// the user resumes all of them at once. One whose resume can't be read, as without a connection, is paused all the same.
    /// Nil also while the whole wallet stands still, which has its own notice. Only a list read to the end says it.
    private func pausedPayments(
        of list: PaykitShownList<AllowanceView>, _ wallet: PaykitAllowancesWallet
    ) async throws -> PaykitPausedPayments? {
        guard !PaykitWalletPause.shared.stands else { return nil }
        guard lock.withLock({ alarm == nil }) else { return PaykitPausedPayments(pause: .unavailable) }
        var pauses: [PaykitAllowancePause] = []
        var offers: [(record: Data, offer: PaykitPausedPayments.Offer)] = []
        let views = try list.listed()
        // There is nothing to resume of one the user ended.
        let ending = automaticPayments.endingAllowances
        for allowance in views where Self.isPaused(allowance) && !ending.contains(allowance.record.hex) {
            var resume: AllowanceResume?
            do {
                resume = try await wallet.allowanceResume(record: allowance.record)
            } catch {
                try Task.checkCancellation()
                Logger.warn("An Allowance's resume not read: \(PaykitWalletService.describe(error))", context: Self.context)
            }
            pauses.append(Self.pause(of: allowance, resume: resume))
            switch resume {
            case let .offered(offer): offers.append((allowance.record, .resume(offer.token)))
            case .notOffered(.notHeld) where allowance.confirmationNeeded:
                offers.append((allowance.record, .confirm(allowance.hold)))
            case .notOffered: break
            case nil: offers.append((allowance.record, .unread))
            }
        }
        let bySignificance: [PaykitAllowancePause] = [
            .walletRestored(mayHaveEnded: true), .walletRestored(mayHaveEnded: false), .needsConfirmation, .unavailable,
        ]
        return bySignificance.first(where: pauses.contains).map { PaykitPausedPayments(pause: $0, offers: offers) }
    }

    private static func pause(of allowance: AllowanceView, resume: AllowanceResume?) -> PaykitAllowancePause {
        var mayHaveEnded = false
        switch resume {
        // An offer after a loss can confirm the Allowance too, but only a restore has its view ask for that.
        case let .offered(offer): mayHaveEnded = offer.confirmsAllowance && allowance.confirmationNeeded
        case .notOffered(.notHeld) where allowance.confirmationNeeded: break
        case .notOffered: return .unavailable
        case nil: break
        }
        return allowance.resumeNeeded ? .walletRestored(mayHaveEnded: mayHaveEnded) : .needsConfirmation
    }

    /// Turns automatic payments on again for every Allowance the user saw as `paused`, on their yes to that. One that
    /// can't go on doesn't stop the others, and what Paykit says of it stays on the screen, as does one that changed
    /// since: the screen reads it again, and the user can tap again.
    func resumeAutomaticPayments(_ paused: PaykitPausedPayments) async throws {
        try await pendingChanges.run { try await resumeAutomaticPaymentsNow(paused) }
    }

    private func resumeAutomaticPaymentsNow(_ paused: PaykitPausedPayments) async throws {
        let wallet = try await openWallet()
        var failure: Error?
        for (record, offer) in paused.offers {
            do {
                try await automaticPayments.leaveOpenRequests(resuming: record)
                // A feed read since can have ended it.
                let isPaused = try await wallet.allowances().listed().entries.contains { $0.record == record && Self.isPaused($0) }
                    && !automaticPayments.isEnding(record.hex)
                var isResumed = false
                if isPaused {
                    isResumed = try await confirm(offer, of: record, wallet: wallet)
                }
                if isResumed {
                    automaticPayments.clearNotResumed(record)
                } else {
                    Logger.info("An Allowance isn't resumed as the user saw it", context: Self.context)
                }
            } catch {
                Logger.warn("Automatic payments not resumed: \(PaykitWalletService.describe(error))", context: Self.context)
                failure = failure ?? error
            }
        }
        storeChanged()
        await automaticPayments.payWaiting()
        notifyChanged()
        if let failure {
            throw failure
        }
    }

    /// Whether Paykit took the user's yes. It takes none for an offer that changed since they saw it.
    private func confirm(
        _ offer: PaykitPausedPayments.Offer, of record: Data, wallet: PaykitAllowancesWallet
    ) async throws -> Bool {
        switch offer {
        case let .resume(token):
            // The one of these calls that waits for the user's Dispatch, so a stop for another would end someone else's wait.
            switch try await userWaits(on: wallet, { try await wallet.confirmAllowanceResume(token: token, userConfirmed: true) }) {
            case .resumed: return true
            case .changed: return false
            }
        case let .confirm(hold):
            do {
                try await wallet.confirmAllowanceExecutor(hold: hold, userConfirmed: true)
                return true
            } catch let error as WalletError {
                let code = PaykitWalletRequests.failure(of: error)?.code()
                guard code == "allowance_confirmation_needed" else { throw error }
                // It is held for something newer.
                return false
            }
        case .unread:
            // Asked again only so the user hears why it still can't be read.
            _ = try await wallet.allowanceResume(record: record)
            return false
        }
    }

    fileprivate static func isPaused(_ allowance: AllowanceView) -> Bool {
        allowance.isPayable && (allowance.resumeNeeded || allowance.confirmationNeeded)
    }

    /// A sign-out or wipe ends this identity's Allowances on the device: what was held for them goes, and screens reload.
    func reset() {
        automaticPayments.clearNotResumed()
        lock.withLock {
            alarm = nil
            lastShown = (nil, [])
            announcedOffers.removeAll()
            resumedIn.removeAll()
        }
        notifyChanged()
    }

    // MARK: Feed

    /// After each `receive`: ends the Allowances the user ended once more where Paykit doesn't have that yet, resumes the executor of
    /// each other accepted Allowance this wallet pays under, until it answers, and accepts the Allowances contacts offer this wallet.
    /// One refused for good stops; any other failure goes again after the next `receive`. `isComplete` for one that left nothing to
    /// list. `generation` is that of an account that started again, once it is reconciled there.
    func afterReceive(_ wallet: PaykitAllowancesWallet, isComplete: Bool = true, reconciledAt generation: UInt64? = nil) async {
        let allowances: [AllowanceView]
        let appId: Data
        do {
            allowances = try await wallet.allowances().listed().entries
            appId = try await wallet.appId()
        } catch {
            Logger.warn("Allowances not read: \(PaykitWalletService.describe(error))", context: Self.context)
            return
        }
        await endAgain(allowances, wallet: wallet)
        let unresumed = allowances.filter {
            (Self.needsResume($0) || mayHaveStopped($0, at: generation)) && $0.isExecuted(by: appId)
                && !automaticPayments.isNotResumed($0.record)
        }
        // The user can end one while another is resumed.
        for allowance in unresumed where !automaticPayments.isEnding(allowance.record.hex) {
            // A feed that teardown cancelled resumes nothing more on the closing wallet.
            guard !Task.isCancelled else { return }
            do {
                try await sending(isRepeated: true) { try await wallet.resumeAllowanceExecutor(record: allowance.record) }
                if let generation {
                    lock.withLock { resumedIn[allowance.record] = generation }
                }
            } catch {
                if await isNotResumed(error, for: allowance, isComplete: isComplete, wallet: wallet) {
                    automaticPayments.setNotResumed(allowance.record)
                }
                Logger.warn("Allowance executor not resumed: \(PaykitWalletService.describe(error))", context: Self.context)
            }
        }
        await acceptOffers(allowances, wallet: wallet)
        guard !Task.isCancelled else { return }
        notifyChanged()
    }

    /// An Allowance a contact offers to pay under costs this wallet nothing, so it is accepted without asking and the user
    /// is told. Each is marked before it is accepted, so one accepted by a call that was cut short is still told, once. One
    /// that isn't listed stays unanswered.
    private func acceptOffers(_ allowances: [AllowanceView], wallet: PaykitAllowancesWallet) async {
        for offer in allowances where PaykitAllowance(offer)?.isOfferFromAllower == true {
            guard !Task.isCancelled, isEnabled() else { return }
            do {
                try mutateState { $0.unannouncedOffers.insert(offer.record.hex) }
                _ = try await sending(isRepeated: true) { try await wallet.acceptAllowance(record: offer.record) }
            } catch {
                Logger.warn("Offered Allowance not accepted: \(PaykitWalletService.describe(error))", context: Self.context)
            }
        }
        guard !Task.isCancelled else { return }
        do {
            try await announceOffers(wallet)
        } catch {
            Logger.warn("Accepted Allowances not announced: \(PaykitWalletService.describe(error))", context: Self.context)
        }
    }

    private func announceOffers(_ wallet: PaykitAllowancesWallet) async throws {
        let marked = try lock.withLock { try state.load() }.unannouncedOffers
        guard !marked.isEmpty else { return }
        let list = try await wallet.allowances().listed()
        let allowances = list.entries
        guard !Task.isCancelled else { return }
        let accepted = allowances.filter { $0.status == .accepted && $0.role == .allowee && marked.contains($0.record.hex) }
        let isNew = lock.withLock {
            accepted.map { announcedOffers.insert($0.record.hex).inserted }
        }
        let counterparties = zip(accepted, isNew).filter(\.1).compactMap { try? PaykitWalletContacts.publicKey($0.0.counterparty) }
        if !counterparties.isEmpty {
            tell(.offersAccepted(counterparties: counterparties))
        }
        // One still unanswered, one accepted and still checked by Paykit, or one Paykit can't read for now keeps its mark; one
        // ended or withdrawn meanwhile is never told.
        let open = Set(allowances.filter { [.proposed, .awaitingConflictCheck].contains($0.status) }.map(\.record.hex))
        let listed = Set(allowances.map(\.record.hex))
        try mutateState { state in
            state.unannouncedOffers = state.unannouncedOffers.filter { listed.contains($0) ? open.contains($0) : list.leftOut > 0 }
        }
    }

    /// Reads whether a ledger alarm stands, which stops every new payment, manual ones too (host guide, "Allowances"). One
    /// that can't be read now leaves what is known.
    func readLedgerAlarm(_ wallet: PaykitAllowancesWallet) async {
        do {
            let current = try await wallet.ledgerAlarm()
            guard !Task.isCancelled else { return }
            let hasChanged = lock.withLock {
                defer { alarm = current }
                return current != alarm
            }
            guard hasChanged else { return }
            if let current {
                Logger.error("Paykit ledger alarm: \(current)", context: Self.context)
            }
            notifyChanged()
        } catch {
            Logger.warn("Paykit ledger alarm not read: \(PaykitWalletService.describe(error))", context: Self.context)
        }
    }

    /// Until consent is held: a freshly accepted executable Allowance stays unconsented until the resume lands its first
    /// grant, which the host retries until it succeeds (Paykit host guide, "Allowances"). One that needs confirming waits
    /// for the user.
    static func needsResume(_ allowance: AllowanceView) -> Bool {
        allowance.isPayable && !allowance.consented && !allowance.confirmationNeeded && !allowance.resumeNeeded
    }

    /// Whether it may pay nothing any more since the account started again at `generation`. One that the user can resume says so
    /// itself, but where Paykit offers no resume only its executor's answer does.
    private func mayHaveStopped(_ allowance: AllowanceView, at generation: UInt64?) -> Bool {
        guard let generation, allowance.isPayable, allowance.consented, !allowance.confirmationNeeded, !allowance.resumeNeeded
        else { return false }
        return lock.withLock { resumedIn[allowance.record] != generation }
    }

    /// Whether no wait lets this wallet pay under `allowance`, whose executor answered `error`. One that is held can go on after a
    /// later read, unless Paykit has nothing here to go on from.
    private func isNotResumed(
        _ error: Error, for allowance: AllowanceView, isComplete: Bool, wallet: PaykitAllowancesWallet
    ) async -> Bool {
        switch error as? WalletError {
        case let .Permanent(failure):
            // An account that the server lost can start again.
            return failure.code() != "dispatch_not_found"
        case let .NeedsUser(failure), let .RetryLater(failure), let .NotSent(failure):
            switch failure.code() {
            case "allowance_not_resumed_after_restore": return true
            // Without the node Paykit holds one for any payment it can't be told the end of, which says nothing about it.
            case "allowance_execution_held" where isComplete && isNodeRunning(): return await needsNewOne(allowance, wallet: wallet)
            default: return false
            }
        default:
            return false
        }
    }

    /// Whether only a new one pays again in place of `allowance`, which Paykit holds. Its grant and what Paykit keeps of it here are
    /// written together, so a record that names this app beside a store without that comes from a restore of an older backup. One
    /// accepted a moment ago names no app yet.
    private func needsNewOne(_ allowance: AllowanceView, wallet: PaykitAllowancesWallet) async -> Bool {
        guard allowance.executorAppId != nil else { return false }
        do {
            switch try await wallet.allowanceResume(record: allowance.record) {
            case .notOffered(.noExecutorState), .notOffered(.providerLoss), .notOffered(.grantChanged), .notOffered(.ledgerNotAccepted):
                return true
            case .offered, .notOffered:
                return false
            }
        } catch {
            Logger.warn("An Allowance's resume not read: \(PaykitWalletService.describe(error))", context: Self.context)
            return false
        }
    }

    static func terms(perPaymentSats: UInt64, monthlySats: UInt64) -> AllowanceTerms {
        AllowanceTerms(
            asset: PaykitBitcoin.asset,
            perPaymentAmount: PerPaymentRange(minimum: PaykitBitcoin.amount(sats: 0), maximum: PaykitBitcoin.amount(sats: perPaymentSats)),
            periodLimits: [
                PeriodLimit(
                    amountLimit: PaykitBitcoin.amount(sats: monthlySats),
                    paymentCountLimit: nil,
                    period: .anchored(every: 1, unit: "month", anchor: monthAnchor)
                ),
            ],
            lifetimeAmountLimit: nil,
            activeFrom: nil,
            expiresAt: nil,
            allowedPaymentEndpointIdentifiers: nil
        )
    }

    private func openWallet() async throws -> PaykitAllowancesWallet {
        guard let wallet = await wallet() else { throw PaykitRequestsError.walletUnavailable }
        return wallet
    }

    /// What the screens add to Paykit's records; when it can't be read they show the records alone.
    private func pickedLimits() -> [String: PaykitAllowanceLimits] {
        guard let identity = identity() else { return [:] }
        do {
            return try walletBackup.current().allowanceLimits(of: identity)
        } catch {
            Logger.warn("Allowance limits not read: \(PaykitWalletService.describe(error))", context: Self.context)
            return [:]
        }
    }

    private func mutateState(_ change: (inout PaykitAllowanceState) -> Void) throws {
        try lock.withLock { try state.mutate(change) }
    }

    private func notifyChanged() {
        NotificationCenter.default.post(name: Self.changedNotification, object: nil)
    }
}
