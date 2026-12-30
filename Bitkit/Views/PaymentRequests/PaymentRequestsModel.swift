import Foundation
import Paykit

/// The requests this identity received and sent, and its payments from Bitkit 3.2, read through `PaykitWalletRequests` and
/// reloaded when they change. The scene follows one for every screen.
@Observable @MainActor
final class PaymentRequestsModel {
    var incoming: [PaykitIncomingRequest] {
        lists.periods.value + lists.oneTime.value
    }

    var sent: [PaykitSentRequest] {
        lists.sent.value
    }

    var legacy: [LegacyPaykitPayment] {
        lists.legacy.value ?? []
    }

    /// The subscriptions as last read.
    var subscriptions: [PaykitSubscription] {
        lists.subscriptions.value.list
    }

    /// The subscriptions, none once another identity is signed in than they were read for, for which the next load empties them, nor
    /// when they were read later than now: the clock was ahead then, so they say nothing of what expired.
    var subscriptionsOfIdentity: [PaykitSubscription] {
        host.identity == listedIdentity && lists.subscriptions.value.readAt <= now() ? subscriptions : []
    }

    /// The payments that may already have gone out and need checking, whose requests are never offered again.
    var checked: [PaykitPaymentCheck] {
        lists.checked.value ?? []
    }

    /// Whether `checked` could be read. Until it can, no request opens unless the user opens it from the list.
    private var isCheckedRead: Bool {
        lists.checked.value != nil
    }

    private var lists = Lists()

    /// What the loads read, each part shown once it is there: every call to the wallet can wait for a while.
    private struct Lists {
        var oneTime = Part<[PaykitIncomingRequest]>([])
        var periods = Part<[PaykitIncomingRequest]>([])
        var sent = Part<[PaykitSentRequest]>([])
        /// Nil until they were read, and while some stay hidden.
        var legacy = Part<[LegacyPaykitPayment]?>(nil)
        var checked = Part<[PaykitPaymentCheck]?>([])
        /// As they were last read, which say when the next payment falls due, and when the load that read them began.
        var subscriptions = Part<(list: [PaykitSubscription], readAt: Date)>(([], .distantPast))
        var isHistoryLoading = Part(false)
        /// When the last load that worked began, `distantPast` without one since the wallet opened. A payment that fell due
        /// since isn't listed yet.
        var readAt = Part(Date.distantPast)

        mutating func clear(of load: Int) {
            oneTime.take([], of: load)
            periods.take([], of: load)
            sent.take([], of: load)
            legacy.take(nil, of: load)
            checked.take([], of: load)
            subscriptions.take(([], .distantPast), of: load)
            isHistoryLoading.take(false, of: load)
            readAt.take(.distantPast, of: load)
        }
    }

    /// Of several loads under way, the newest that has this part already counts.
    private struct Part<Value> {
        var value: Value
        private var load = 0

        init(_ value: Value) {
            self.value = value
        }

        @discardableResult
        mutating func take(_ value: Value, of load: Int) -> Bool {
            guard load >= self.load else { return false }
            (self.value, self.load) = (value, load)
            return true
        }
    }

    /// Whether an empty list means that there is nothing. Until then, also while the wallet opens, the screens load.
    var hasLoaded: Bool {
        listRead != .unread && !walletStarts.isOpening
    }

    /// Whether older payments are still to load, so that a list without any may only be unfinished.
    var isHistoryLoading: Bool {
        lists.isHistoryLoading.value
    }

    /// Whether something may be missing from the list: no wallet was open to read it from, or the open one can't list it yet or hides it.
    var isIncomplete: Bool {
        listRead != .read
    }

    /// How far the import from Bitkit 3.2 was as the list was read. Until it is over it can still bring payments.
    private(set) var legacyImport = LegacyPaykitImport.Progress.over

    /// Whether the list is empty because no wallet was open to read it from.
    var lacksWallet: Bool {
        listRead == .noWallet
    }

    private var listRead = PaykitListRead.unread
    /// Whose requests and payments these are.
    @ObservationIgnored private var listedIdentity: Data?
    /// Whether the last load read all that was received, and not what was sent, whose file is damaged.
    @ObservationIgnored private var isOnlySentUnread = false
    /// The last load that got a complete list of the one-time requests, and whether that lacks none.
    @ObservationIgnored private var oneTimeRead = (load: 0, isWhole: false)
    /// Runs once a load has `oneTimeRead`, before it reads the rest.
    @ObservationIgnored private var oneTimeWasRead: (@MainActor () -> Void)?
    private let importProgress: () -> LegacyPaykitImport.Progress
    /// The requests that just expired while they could still be paid; `expirations` counts each time some did.
    private(set) var expired: [PaykitIncomingRequest.ID] = []
    private(set) var expirations = 0
    /// The request the user asked to pay, which the scene opens in Send, until its review shows or it couldn't open.
    private(set) var opening: Opening? {
        didSet {
            // Nothing waits for the ways to pay any more: a review that opened has them.
            oldValue?.destinations.cancel()
        }
    }

    struct Opening: Identifiable {
        let id = UUID()
        let request: PaykitIncomingRequest
        /// Set when the swipe that subscribed approved it.
        let firstPayment: PaykitFirstPayment?
        /// The ways to pay it now.
        let destinations: Task<[PaykitDestination], Error>
    }

    private let host: PaykitRequestsHost
    private let checks: PaykitPaymentChecks
    private let isWalletPaused: () -> Bool
    private let walletStarts: PaykitWalletStarts
    private let screenReads: PaykitScreenReads
    /// How long, in seconds, to wait before the list is read again for a payment that fell due while it couldn't be.
    private let retryDelay: TimeInterval
    /// Has what changes load only once the payments under Allowances are made.
    private let loadAfterPayments: PaykitReadAfterPayments
    /// Asks for the fee rates that Send reads as it opens.
    private let prepareFeeRates: () -> Void
    private let now: () -> Date
    private var loads = 0
    @ObservationIgnored private var latestLoad: Task<Bool, Never>?
    @ObservationIgnored private var reportedExpirations: Set<PaykitIncomingRequest.ID> = []
    @ObservationIgnored private var nextExpiration: Task<Void, Never>?
    @ObservationIgnored private var nextLoad: Task<Void, Never>?
    /// Whether the newest load ended with something that couldn't be read, and is to be repeated.
    @ObservationIgnored private var hasFailed = false

    init(
        host: PaykitRequestsHost = PaykitWalletRequests.shared,
        checks: PaykitPaymentChecks = .live,
        isWalletPaused: @escaping () -> Bool = { PaykitWalletPause.shared.stands },
        walletStarts: PaykitWalletStarts? = nil,
        screenReads: PaykitScreenReads = .shared,
        legacyImport: @escaping () -> LegacyPaykitImport.Progress = { .over },
        retryDelay: TimeInterval = 30,
        loadAfterPayments: PaykitReadAfterPayments? = nil,
        prepareFeeRates: @escaping () -> Void = {},
        now: @escaping () -> Date = { Date() }
    ) {
        self.host = host
        self.checks = checks
        self.isWalletPaused = isWalletPaused
        self.walletStarts = walletStarts ?? .shared
        self.screenReads = screenReads
        importProgress = legacyImport
        self.retryDelay = retryDelay
        self.loadAfterPayments = loadAfterPayments ?? PaykitReadAfterPayments()
        self.prepareFeeRates = prepareFeeRates
        self.now = now
    }

    private var entries: [PaymentRequestEntry] {
        incoming.map { .incoming($0, needsCheck: needsCheck($0)) } + sent.filter { $0.frequency == nil }.map { .sent($0) }
            + legacy.map { .legacy($0) }
    }

    /// Without those an Allowance is paying.
    private var listed: [PaymentRequestEntry] {
        entries.filter { !$0.isBeingPaidAutomatically }
    }

    private func needsCheck(_ request: PaykitIncomingRequest) -> Bool {
        request.status != .paid && checked.contains { $0.isFor(request) }
    }

    /// The request of `entry` when the user can pay or dismiss it here, which they can't while the wallet stands still.
    func actionable(_ entry: PaymentRequestEntry) -> PaykitIncomingRequest? {
        isWalletPaused() ? nil : entry.actionable
    }

    /// The requests the user can pay or dismiss, newest first.
    var pending: [PaymentRequestEntry] {
        Self.newestFirst(entries.filter { actionable($0) != nil })
    }

    /// The requests that wait on someone, newest first. One whose date isn't known comes first, so it isn't missed.
    var active: [PaymentRequestEntry] {
        Self.newestFirst(listed.filter(\.isActive))
    }

    /// The ended requests, newest first and those without a date last.
    var history: [PaymentRequestEntry] {
        Self.newestFirst(listed.filter { !$0.isActive }, undated: .distantPast)
    }

    func entry(_ id: PaymentRequestEntry.ID) -> PaymentRequestEntry? {
        entries.first { $0.id == id }
    }

    /// A payment of one Billing Period; `isPending` while the payer's proof of it isn't confirmed.
    typealias PeriodPayment = (period: BillingPeriod, entry: PaymentRequestEntry, isPending: Bool)

    /// The payments of a subscription's Billing Periods, newest first: those the user made, or received for one they created.
    func payments(of subscription: PaykitSubscription) -> [PeriodPayment] {
        let payments: [PeriodPayment] = switch subscription.id {
        case let .incoming(id):
            incoming.filter { $0.requestId == id && $0.status == .paid }
                .compactMap { request in request.period.map { ($0, .incoming(request, needsCheck: false), false) } }
        case let .sent(id):
            sent.first { $0.id == id }.map { order in
                subscription.paidPeriods.map { ($0, .sent(order), false) } + subscription.submittedPeriods.map { ($0, .sent(order), true) }
            } ?? []
        }
        return payments.sorted { $0.period.startsAt > $1.period.startsAt }
    }

    private static func newestFirst(_ entries: [PaymentRequestEntry], undated: Date = .distantFuture) -> [PaymentRequestEntry] {
        entries.sorted { ($0.createdAt ?? undated) > ($1.createdAt ?? undated) }
    }

    /// Why the request can't be opened to pay now, nil when it can. The caller tells the user, so an expiry named here isn't
    /// told a second time. `opensByItself` when the user didn't ask for it.
    func obstacle(toPaying id: PaykitIncomingRequest.ID, opensByItself: Bool = false) -> PaymentRequestObstacle? {
        guard !isWalletPaused() else { return .walletPaused }
        guard let request = shown(incoming.filter { $0.id == id }).first else { return .unavailable }
        if needsCheck(request) || opensByItself && !isCheckedRead {
            return .mayBePaid
        }
        switch request.status {
        case .payable, .held: return nil
        case .beingPaid, .handledElsewhere: return .beingPaid
        case .mayBePaid: return .mayBePaid
        case .paid: return .alreadyPaid
        case .expired:
            noteReportedExpiry(of: id)
            return .expired
        case .declined, .cancelled, .blocked, .unavailable: return .unavailable
        }
    }

    /// Why the review of `request`, which is over, closes. One the wallet no longer lists, or can't read, expired when its expiry passed.
    func obstacleClosingReview(of request: PaykitIncomingRequest) -> PaymentRequestObstacle {
        let listed = incoming.first { $0.id == request.id }
        if listed?.isPastExpiry ?? request.isExpired(at: now()) {
            noteReportedExpiry(of: request.id)
            return .expired
        }
        return obstacle(toPaying: request.id) ?? .unavailable
    }

    /// The caller says that it expired, so a notice of it that still waits to be shown leaves it out.
    private func noteReportedExpiry(of id: PaykitIncomingRequest.ID) {
        reportedExpirations.insert(id)
        expired.removeAll { $0 == id }
    }

    func open(_ request: PaykitIncomingRequest) {
        opening = prepareOpening(of: request)
    }

    /// Opens the request once the sheet on screen, if any, is away.
    func open(
        _ request: PaykitIncomingRequest, firstPayment: PaykitFirstPayment? = nil, inPlaceOfSheetIn sheets: SheetViewModel, reason: String
    ) {
        let opening = prepareOpening(of: request, firstPayment: firstPayment)
        sheets.hideSheetBeforePerforming(reason: reason, onDiscard: { opening.destinations.cancel() }) {
            self.opening = opening
        }
    }

    /// Asks at once for what the review shows, so that it is there when Send is, or soon after.
    private func prepareOpening(of request: PaykitIncomingRequest, firstPayment: PaykitFirstPayment? = nil) -> Opening {
        prepareFeeRates()
        return Opening(request: request, firstPayment: firstPayment, destinations: Task { [host] in
            if let approved = firstPayment?.destinations {
                return approved
            }
            do {
                return try await host.destinations(of: request)
            } catch {
                if !(error is CancellationError) {
                    Logger.warn("Payment request not opened: \(PaykitWalletService.describe(error))", context: "PaymentRequestsModel")
                }
                throw error
            }
        })
    }

    func isOpening(_ id: PaykitIncomingRequest.ID) -> Bool {
        opening?.request.id == id
    }

    func endOpening(_ id: Opening.ID?) {
        if opening?.id == id {
            opening = nil
        }
    }

    /// A request alert may be hours old. Only the exact request, checked again after unlocking, can open a review. Otherwise
    /// `onEnded` gets why it doesn't: one an Allowance may still pay, or that may be paid already, opens from the list alone.
    /// The tap waits for the next read while the one-time requests can't be read, or the request is missing or behind. It needs
    /// nothing of the subscriptions, nor of what was sent, and doesn't wait for them.
    func openNotified(
        of pending: PaykitPushTap.Pending, canOpen: @escaping @MainActor () -> Bool,
        onEnded: @escaping @MainActor (PaymentRequestObstacle) -> Void, onLetGo: @escaping @MainActor () -> Void
    ) async {
        guard let tap = pending.tap, case let .request(requestId) = tap.subject, canOpen() else { return }
        pending.readBegins(canOpen: canOpen, onLetGo: onLetGo)
        host.forgetLists()
        let load = loads + 1
        func openOnceRead() {
            guard pending.tap == tap, canOpen(), oneTimeRead.load >= load, isCheckedRead else { return }
            let id = PaykitIncomingRequest.ID(request: requestId)
            let request = incoming.first { $0.id == id }
            guard request.map({ !$0.mayBeBehind }) ?? oneTimeRead.isWhole else { return }
            pending.tap = nil
            if let obstacle = obstacle(toPaying: id, opensByItself: true) {
                return onEnded(obstacle)
            }
            guard let request, request.isAskedFor else { return onEnded(.unavailable) }
            guard !request.awaitsAutomaticPayment else { return onEnded(.beingPaid) }
            guard request.status == .payable else { return onEnded(.mayBePaid) }
            open(request)
        }
        oneTimeWasRead = openOnceRead
        await self.load()
        oneTimeWasRead = nil
        openOnceRead()
    }

    /// Opens the payment a tapped subscription reminder was for once the list has it. The tap waits while `canOpen` doesn't
    /// hold, or the wallet or the payments to check can't be read; one paid or ended meanwhile opens nothing.
    func openDue(of tap: PaykitSubscriptionReminders.Tap, canOpen: () -> Bool, onEnded: () -> Void) async {
        guard let due = tap.due, canOpen(), await loadToOpenTapped(), tap.due == due, canOpen() else { return }
        tap.due = nil
        guard let request = incoming.first(where: { due.isFor($0) && $0.isPayable }) else { return onEnded() }
        open(request)
    }

    /// Whether a load read what a tapped reminder needs. It is of no sent request, so a damaged file of those doesn't hold the tap up.
    private func loadToOpenTapped() async -> Bool {
        let isRead = await load()
        return (isRead || isOnlySentUnread) && isCheckedRead
    }

    /// Opens the first payment of a subscription in place of the sheet that accepted it, while the user is still in that one. False
    /// when it can't be paid any more, which leaves the sheet up.
    func openFirstPayment(_ payment: PaykitFirstPayment, in sheets: SheetViewModel, isOpen: () -> Bool) async -> Bool {
        await load()
        // The user can have left the sheet, or another taken its place, during the load.
        guard isOpen() else { return true }
        guard let request = incoming.first(where: { $0.id == payment.request.id && $0.isPayable }) else { return false }
        open(
            request, firstPayment: payment.destinations == nil ? nil : payment, inPlaceOfSheetIn: sheets, reason: "Subscription accepted"
        )
        return true
    }

    /// Whether the request can't be paid any more, so its review closes: also once the wallet doesn't list it, as when its
    /// subscription turned unavailable, once another payment may have paid it, and past its expiry while its record can't be read. The
    /// review's own payment ends the review itself.
    func isOver(_ id: PaykitIncomingRequest.ID) -> Bool {
        guard let request = incoming.first(where: { $0.id == id }) else { return lists.readAt.value != .distantPast }
        return request.isOver || request.isPastExpiry || request.status == .mayBePaid && !host.requestsBeingPaid.contains(id)
    }

    /// Loads the requests, and again at each change until cancelled. A request being paid shows it at once, since the load
    /// itself waits for the payment to end. While an Allowance is about to pay, the changes wait too, unless there is no list yet.
    func follow() async {
        let changes = NotificationCenter.default.notifications(named: PaykitWalletRequests.changedNotification)
        screenReads.start()
        defer { screenReads.stop() }
        await load()
        for await _ in changes {
            update()
            // One that can be paid again may expire before the load ends.
            scheduleNextExpiration()
            if lists.readAt.value == .distantPast {
                Task { await load() }
            } else {
                loadAfterPayments.run { [weak self] in _ = await self?.load() }
            }
        }
    }

    /// Loads the requests; false when the wallet can't be read. A load that a newer one replaces ends with that one, so
    /// whoever waits for the list has it then.
    @discardableResult
    func load() async -> Bool {
        loads += 1
        let load = loads
        listRead.loadStarts()
        if let identity = host.identity {
            if let listedIdentity, listedIdentity != identity {
                // None of what was read for one shows for the next, nor what a load for it still brings.
                clear(.unread, of: load)
            }
            listedIdentity = identity
        }
        hasFailed = false
        isOnlySentUnread = false
        var latest = Task { await read(load) }
        latestLoad = latest
        var isRead = await latest.value
        while let newer = latestLoad, newer != latest {
            latest = newer
            isRead = await newer.value
        }
        return isRead
    }

    /// Loads the requests again if the last load failed, without the wait for `retryDelay`, as a screen with the list opens.
    func loadIfFailed() async {
        guard hasFailed else { return }
        await load()
    }

    /// Loads the requests before `id` is paid again. After a payment that was never made nothing changed, and the wallet can
    /// still be waiting for Paykit's server, so that doesn't wait for it.
    func loadForRetry(of id: PaykitIncomingRequest.ID) async {
        if host.paymentsNeverMade.contains(id) {
            update()
            scheduleNextExpiration()
        } else {
            await load()
        }
    }

    private func read(_ load: Int) async -> Bool {
        // A payment that falls due during the load isn't in it yet, so the next one is counted from here.
        let started = now()
        let change = screenReads.change
        defer { screenReads.readEnded(change, hasLists: lists.readAt.value != .distantPast) }
        var isRead = false
        var isRepeated = false
        // Before the payments it can bring.
        let progress = importProgress()
        do {
            let isInPart = await host.hidesWhatWasDone()
            // Asked for with the requests, so that one read of the wallet answers both.
            async let subscriptions = try? host.subscriptions()
            let failure = try await takeReceived(of: load)
            // One whose deadline passes meanwhile is left to the next read.
            let asked = now()
            let sent: [PaykitSentRequest]
            do {
                sent = try await host.sentRequests().map { $0.notExpiring(from: asked.readTime(endedAt: now())) }
            } catch let error as Swift.DecodingError {
                // Their file is damaged for good, while the received ones may still be read later.
                if load == loads {
                    isOnlySentUnread = failure == nil
                }
                throw failure ?? error
            }
            lists.sent.take(sent, of: load)
            if let failure {
                throw failure
            }
            let isLegacyRead = try await takeLegacyPayments(of: load)
            let isEmpty = incoming.isEmpty && !sent.contains { $0.frequency == nil }
            try await lists.isHistoryLoading.take(isEmpty ? host.isHistoryLoading() : false, of: load)
            if let subscriptions = await subscriptions {
                lists.subscriptions.take((subscriptions, started), of: load)
            }
            update()
            if lists.readAt.take(started, of: load) {
                listRead = isInPart ? .readInPart : .read
                legacyImport = importProgress(after: progress)
            }
            isRead = true
            isRepeated = !isLegacyRead
        } catch PaykitRequestsError.walletUnavailable, WalletError.Closed {
            guard clearWithoutWallet(load) else { return false }
        } catch {
            guard load == loads, !(error is CancellationError) else { return false }
            Logger.warn("Payment requests not loaded: \(PaykitWalletService.describe(error))", context: "PaymentRequestsModel")
            var failures = [error]
            if error is Swift.DecodingError {
                // No later load gets past the damaged file. The renewals are those the user pays, which don't need it.
                if let paid = try? await host.incomingSubscriptions() {
                    lists.subscriptions.take((paid, started), of: load)
                }
                do {
                    try await lists.isHistoryLoading.take(incoming.isEmpty ? host.isHistoryLoading() : false, of: load)
                } catch {
                    failures.append(error)
                }
            }
            do {
                // The payments of Bitkit 3.2 don't need what failed.
                isRepeated = try await !takeLegacyPayments(of: load) || failures.contains(where: PaykitListRead.isRepeated)
                guard load == loads else { return false }
                listRead = listRead.after(error)
                legacyImport = importProgress(after: progress)
            } catch {
                guard clearWithoutWallet(load) else { return false }
            }
        }
        scheduleNextExpiration()
        if load == loads {
            hasFailed = isRepeated
        }
        scheduleNextLoad(after: started)
        return isRead
    }

    /// Shows the received requests that can be read, and answers why the others can't. Throws without an open wallet, and once one that
    /// listed all has to do so again, as then what was sent stays too.
    private func takeReceived(of load: Int) async throws -> Error? {
        do {
            let list = try await host.shownRequests { part, list in
                guard let requests = try? self.requestsToShow(list, of: load) else { return }
                await self.take(requests, [part], of: load)
                if part == .oneTime, list.refusal == nil, load >= self.oneTimeRead.load {
                    self.oneTimeRead = (load, list.isWhole)
                    self.oneTimeWasRead?()
                }
            }
            try await take(requestsToShow(list, of: load), [.oneTime, .periods], of: load)
            return list.refusal
        } catch where PaykitListRead.isRepeated(after: error) {
            return error
        }
    }

    /// No wallet, as after a sign-out or one that closed while this `load` read, shows no requests; the next change notification
    /// loads them once it opens. While the app was in the background, what was read last stays until the wallet is open again, which
    /// loads anew. Answers whether the lists were emptied.
    private func clearWithoutWallet(_ load: Int) -> Bool {
        guard !host.isWalletAway, load == loads else { return false }
        clear(.noWallet, of: load)
        return true
    }

    private func clear(_ read: PaykitListRead, of load: Int) {
        lists.clear(of: load)
        oneTimeRead = (load, false)
        listRead = read
        legacyImport = .over
    }

    /// Shows the payments of Bitkit 3.2, or leaves those shown and answers false if they can't be read. Throws only without an open
    /// wallet.
    private func takeLegacyPayments(of load: Int) async throws -> Bool {
        do {
            try await lists.legacy.take(host.legacyPayments(), of: load)
            return true
        } catch PaykitRequestsError.walletUnavailable, WalletError.Closed {
            throw PaykitRequestsError.walletUnavailable
        } catch {
            Logger.warn("The payments of Bitkit 3.2 not read: \(PaykitWalletService.describe(error))", context: "PaymentRequestsModel")
            return false
        }
    }

    /// How far the import from Bitkit 3.2 is: the `progress` before its payments were read, unless some can be in that don't show yet.
    private func importProgress(after progress: LegacyPaykitImport.Progress) -> LegacyPaykitImport.Progress {
        lists.legacy.value == nil && progress == .over ? .due : progress
    }

    /// One that isn't complete shows until the first that is. After that the last complete one stays, as no Billing Period falls due in
    /// any other, and one would go and come back. What it has open doesn't expire any more, until the next complete one says how it ended.
    private func requestsToShow(_ list: PaykitShownList<PaykitIncomingRequest>, of load: Int) throws -> [PaykitIncomingRequest] {
        guard lists.readAt.value != .distantPast else { return list.entries }
        if list.refusal != nil {
            lists.oneTime.take(lists.oneTime.value.map { $0.notExpiring() }, of: load)
            lists.periods.take(lists.periods.value.map { $0.notExpiring() }, of: load)
        }
        return try list.listed()
    }

    /// Shows the received requests, which are all there are of these `parts`.
    private func take(_ requests: [PaykitIncomingRequest], _ parts: Set<PaykitReceivedPart>, of load: Int) async {
        // Read after them, so none is offered that one of these may have paid. A file read, so off the main actor, as
        // `PaykitPaymentCheckRefresh` reads it.
        let checks = checks
        let checked = await Task.detached { try? checks.open() }.value
        // Before the new list replaces the one that still had them payable.
        update()
        lists.checked.take(checked, of: load)
        let payable = payableIds
        // One can have expired, or started being paid, since the host read it.
        let shown = shown(requests)
        if parts.contains(.oneTime) {
            lists.oneTime.take(shown.filter { $0.period == nil }, of: load)
        }
        if parts.contains(.periods) {
            lists.periods.take(shown.filter { $0.period != nil }, of: load)
        }
        // Before the first complete list nothing says that it expired since the user saw it open.
        if lists.readAt.value != .distantPast {
            reportExpirations(of: payable)
        }
        scheduleNextExpiration()
    }

    func decline(_ request: PaykitIncomingRequest) async throws {
        try await host.dismiss(request)
        // One dismissed as it expires needs no word about the expiry.
        reportedExpirations.insert(request.id)
        await load()
    }

    /// `requests` as they are now, whatever their payments did since they were read.
    private func shown(_ requests: [PaykitIncomingRequest]) -> [PaykitIncomingRequest] {
        let (beingPaid, neverMade, date) = (host.requestsBeingPaid, host.paymentsNeverMade, now())
        return requests.map { $0.shown(beingPaid: beingPaid, neverMade: neverMade, at: date) }
    }

    /// Shows a request being paid, or one that expired since the last load, as such.
    private func update() {
        let payable = payableIds
        lists.oneTime.value = shown(lists.oneTime.value)
        lists.periods.value = shown(lists.periods.value)
        reportExpirations(of: payable)
    }

    private var payableIds: Set<PaykitIncomingRequest.ID> {
        Set(pending.compactMap(\.actionable?.id))
    }

    /// Tells of those that expired of the `payable` ones, each once.
    private func reportExpirations(of payable: Set<PaykitIncomingRequest.ID>) {
        let newlyExpired = incoming
            .filter { $0.status == .expired && payable.contains($0.id) && !reportedExpirations.contains($0.id) }
            .map(\.id)
        guard !newlyExpired.isEmpty else { return }
        reportedExpirations.formUnion(newlyExpired)
        expired = newlyExpired
        expirations += 1
    }

    private func scheduleNextExpiration() {
        nextExpiration?.cancel()
        nextExpiration = nil
        guard let next = pending.compactMap(\.actionable).filter({ !$0.isPastExpiry }).compactMap(\.expiresAt).min() else { return }
        let delay = max(0, next.timeIntervalSince(now()))
        nextExpiration = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            self?.update()
            self?.scheduleNextExpiration()
        }
    }

    /// A Billing Period falls due as it starts, and a request the user sent expires at its deadline, which changes nothing Paykit would
    /// tell of, so the requests load again then. What was due as the last load `started` isn't tried again, also if that failed. A load
    /// whose failure can pass is repeated after `retryDelay` until one works.
    private func scheduleNextLoad(after started: Date) {
        nextLoad?.cancel()
        nextLoad = nil
        let date = now()
        let readAt = lists.readAt.value.readTime(endedAt: date)
        let lastTry = max(readAt, started.readTime(endedAt: date))
        let periods = subscriptions.filter { $0.isPayer && $0.isActive(at: readAt) }
            .compactMap { $0.recurrence.nextPeriod(after: lastTry) }
        let deadlines = lists.sent.value.filter { $0.frequency == nil && [.sending, .requested].contains($0.shownStatus(at: lastTry)) }
            .compactMap(\.expiresAt).filter { $0 > lastTry }
        let renewal = (periods.map(\.startDate) + deadlines).min().map { max(0, $0.timeIntervalSince(date)) }
        guard let delay = [renewal, hasFailed ? retryDelay : nil].compactMap(\.self).min() else { return }
        nextLoad = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            await self?.load()
        }
    }
}
