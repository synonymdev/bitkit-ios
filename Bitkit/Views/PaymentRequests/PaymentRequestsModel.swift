import Foundation
import Paykit

/// The requests this identity received and sent, and its payments from Bitkit 3.2, read through `PaykitWalletRequests` and
/// reloaded when they change. The scene follows one for every screen.
@Observable @MainActor
final class PaymentRequestsModel {
    private(set) var incoming: [PaykitIncomingRequest] = []
    private(set) var sent: [PaykitSentRequest] = []
    private(set) var legacy: [LegacyPaykitPayment] = []
    /// The payments that may already have gone out and need checking, whose requests are never offered again.
    private(set) var checked: [PaykitPaymentCheck] = []
    /// Whether `checked` could be read. Until it can, no request opens unless the user opens it from the list.
    private var isCheckedRead = true
    /// Whether an empty list means that there is nothing. Until then, also while the wallet opens, the screens load.
    var hasLoaded: Bool {
        listRead != .unread && !walletStarts.isOpening
    }

    private var listRead = PaykitListRead.unread
    /// The requests that just expired while they could still be paid; `expirations` counts each time some did.
    private(set) var expired: [PaykitIncomingRequest.ID] = []
    private(set) var expirations = 0
    /// The request the user asked to pay, which the scene opens in Send, until its review shows or it couldn't open.
    private(set) var opening: Opening?

    struct Opening: Identifiable {
        let id = UUID()
        let request: PaykitIncomingRequest
        /// Set when the swipe that subscribed approved it.
        var firstPayment: PaykitFirstPayment?
    }

    private let host: PaykitRequestsHost
    private let checks: PaykitPaymentChecks
    private let isWalletPaused: () -> Bool
    private let walletStarts: PaykitWalletStarts
    /// How long, in seconds, to wait before the list is read again for a payment that fell due while it couldn't be.
    private let retryDelay: TimeInterval
    private let now: () -> Date
    /// The latest load; an older one that ends later keeps its result to itself.
    private var loads = 0
    @ObservationIgnored private var latestLoad: Task<Bool, Never>?
    /// The subscriptions as they were last read, which say when the next payment falls due.
    @ObservationIgnored private var subscriptions: [PaykitSubscription] = []
    /// When the last load that worked began, `distantPast` without one since the wallet opened. A payment that fell due since
    /// isn't listed yet.
    @ObservationIgnored private var listedAt = Date.distantPast
    @ObservationIgnored private var reportedExpirations: Set<PaykitIncomingRequest.ID> = []
    @ObservationIgnored private var nextExpiration: Task<Void, Never>?
    @ObservationIgnored private var nextRenewal: Task<Void, Never>?

    init(
        host: PaykitRequestsHost = PaykitWalletRequests.shared,
        checks: PaykitPaymentChecks = .live,
        isWalletPaused: @escaping () -> Bool = { PaykitWalletPause.shared.stands },
        walletStarts: PaykitWalletStarts? = nil,
        retryDelay: TimeInterval = 30,
        now: @escaping () -> Date = { Date() }
    ) {
        self.host = host
        self.checks = checks
        self.isWalletPaused = isWalletPaused
        self.walletStarts = walletStarts ?? .shared
        self.retryDelay = retryDelay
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
        checked.contains { $0.isFor(request) }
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
            incoming.filter { $0.requestId == id && $0.status == .paid && !needsCheck($0) }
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
        guard let request = incoming.first(where: { $0.id == id })?.shown(beingPaid: host.requestsBeingPaid, at: now()) else {
            return .unavailable
        }
        if needsCheck(request) || opensByItself && !isCheckedRead {
            return .mayBePaid
        }
        switch request.status {
        case .payable, .held: return nil
        case .beingPaid, .handledElsewhere: return .beingPaid
        case .mayBePaid: return .mayBePaid
        case .paid: return .alreadyPaid
        case .expired:
            reportedExpirations.insert(id)
            return .expired
        case .declined, .cancelled, .blocked, .unavailable: return .unavailable
        }
    }

    func open(_ request: PaykitIncomingRequest) {
        opening = Opening(request: request)
    }

    func isOpening(_ id: PaykitIncomingRequest.ID) -> Bool {
        opening?.request.id == id
    }

    func endOpening(_ id: Opening.ID?) {
        if opening?.id == id {
            opening = nil
        }
    }

    /// Opens the payment a tapped subscription reminder was for once the list has it. The tap waits while `canOpen` doesn't
    /// hold, or the wallet or the payments to check can't be read; one paid or ended meanwhile opens nothing.
    func openDue(of tap: PaykitSubscriptionReminders.Tap, canOpen: () -> Bool, onEnded: () -> Void) async {
        guard let due = tap.due, canOpen(), await load(), isCheckedRead, tap.due == due, canOpen() else { return }
        tap.due = nil
        guard let request = incoming.first(where: { due.isFor($0) && $0.isPayable }) else { return onEnded() }
        open(request)
    }

    /// Opens the first payment of a subscription accepted in the sheet `presentationID`, in that sheet's place. False when it
    /// can't be paid any more, which leaves the sheet up.
    func openFirstPayment(_ payment: PaykitFirstPayment, from presentationID: UUID, in sheets: SheetViewModel) async -> Bool {
        await load()
        // The sheet can have closed, or another taken its place, during the load.
        guard sheets.activeSheetConfiguration?.presentationID == presentationID else { return true }
        guard let request = incoming.first(where: { $0.id == payment.request.id && $0.isPayable }) else { return false }
        sheets.hideSheetBeforePerforming(reason: "Subscription accepted") {
            self.opening = Opening(request: request, firstPayment: payment.destinations == nil ? nil : payment)
        }
        return true
    }

    /// Whether the request can't be paid any more, so its review closes: also once the wallet doesn't list it, as when its
    /// subscription turned unavailable, and once another payment may have paid it. The review's own payment ends the review itself.
    func isOver(_ id: PaykitIncomingRequest.ID) -> Bool {
        guard let request = incoming.first(where: { $0.id == id }) else { return listedAt != .distantPast }
        return request.isOver || request.status == .mayBePaid && !host.requestsBeingPaid.contains(id)
    }

    /// Loads the requests, and again at each change until cancelled. A request being paid shows it at once, since the load
    /// itself waits for the payment to end.
    func follow() async {
        let changes = NotificationCenter.default.notifications(named: PaykitWalletRequests.changedNotification)
        await load()
        for await _ in changes {
            update()
            Task { await load() }
        }
    }

    /// Loads the requests; false when the wallet can't be read. A load that a newer one replaces ends with that one, so
    /// whoever waits for the list has it then.
    @discardableResult
    func load() async -> Bool {
        loads += 1
        let load = loads
        listRead.loadStarts()
        var latest = Task { await read(load) }
        latestLoad = latest
        var isRead = await latest.value
        while let newer = latestLoad, newer != latest {
            latest = newer
            isRead = await newer.value
        }
        return isRead
    }

    private func read(_ load: Int) async -> Bool {
        // A payment that falls due during the load isn't in it yet, so the next one is counted from here.
        let started = now()
        var isRead = false
        var listRead = PaykitListRead.read
        do {
            let incoming = try await host.incomingRequests()
            let sent = try await host.sentRequests()
            let legacy = await host.legacyPayments()
            let subscriptions = try? await host.subscriptions()
            // A file read, so off the main actor, as `PaykitPaymentCheckRefresh` reads it.
            let checks = checks
            let checked = await Task.detached { try? checks.stored() }.value
            guard load == loads else { return false }
            // Before the new list replaces the one that still had them payable.
            update()
            // One can have expired, or started being paid, since the host read it.
            let beingPaid = host.requestsBeingPaid
            let date = now()
            self.incoming = incoming.map { $0.shown(beingPaid: beingPaid, at: date) }
            self.sent = sent
            self.legacy = legacy
            self.checked = checked ?? []
            isCheckedRead = checked != nil
            self.subscriptions = subscriptions ?? self.subscriptions
            listedAt = started
            isRead = true
        } catch PaykitRequestsError.walletUnavailable where host.isWalletAway, WalletError.Closed where host.isWalletAway {
            // The app was in the background: what was read last stays until the wallet is open again, which loads anew.
            return false
        } catch PaykitRequestsError.walletUnavailable, WalletError.Closed {
            // No wallet, as after a sign-out or one that closed while this read, shows no requests; the next change
            // notification loads them once it opens.
            guard load == loads else { return false }
            incoming = []
            sent = []
            legacy = []
            checked = []
            subscriptions = []
            listedAt = .distantPast
            listRead = .noWallet
        } catch {
            guard load == loads, !(error is CancellationError) else { return false }
            Logger.warn("Payment requests not loaded: \(PaykitWalletService.describe(error))", context: "PaymentRequestsModel")
            listRead = PaykitListRead(failure: error)
        }
        self.listRead = listRead
        scheduleNextExpiration()
        scheduleNextRenewal(afterFailure: !isRead)
        return isRead
    }

    func decline(_ request: PaykitIncomingRequest) async throws {
        try await host.dismiss(request)
        // One dismissed as it expires needs no word about the expiry.
        reportedExpirations.insert(request.id)
        await load()
    }

    /// Shows a request being paid, or one that expired since the last load, as such.
    private func update() {
        let beingPaid = host.requestsBeingPaid
        let date = now()
        let payable = Set(pending.compactMap(\.actionable?.id))
        incoming = incoming.map { $0.shown(beingPaid: beingPaid, at: date) }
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
        guard let next = pending.compactMap(\.expiresAt).min() else { return }
        let delay = max(0, next.timeIntervalSince(now()))
        nextExpiration = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            self?.update()
            self?.scheduleNextExpiration()
        }
    }

    /// A Billing Period falls due as it starts, which changes nothing Paykit would tell of, so the requests load again then.
    /// When that load fails, they load again after `retryDelay` until one works.
    private func scheduleNextRenewal(afterFailure: Bool) {
        nextRenewal?.cancel()
        nextRenewal = nil
        let periods = subscriptions.filter { $0.isPayer && $0.isActive(at: listedAt) }.compactMap { $0.recurrence.nextPeriod(after: listedAt) }
        guard let next = periods.map(\.startDate).min() else { return }
        let wait = next.timeIntervalSince(now())
        let delay = wait > 0 ? wait : afterFailure ? retryDelay : 0
        nextRenewal = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            await self?.load()
        }
    }
}
