import Foundation
import Paykit

/// The requests this identity received and sent, and its payments from Bitkit 3.2, read through `PaykitWalletRequests` and
/// reloaded when they change. The scene follows one for every screen.
@Observable @MainActor
final class PaymentRequestsModel {
    private(set) var incoming: [PaykitIncomingRequest] = []
    private(set) var sent: [PaykitSentRequest] = []
    private(set) var legacy: [LegacyPaykitPayment] = []
    /// Requests whose payment may already have been paid and needs checking.
    private(set) var checked: Set<Data> = []
    private(set) var hasLoaded = false
    /// The requests that just expired while they could still be paid; `expirations` counts each time some did.
    private(set) var expired: [RequestId] = []
    private(set) var expirations = 0
    /// The request the user asked to pay, which the scene opens in Send, until its review shows or it couldn't open.
    private(set) var opening: Opening?

    struct Opening: Identifiable {
        let id = UUID()
        let request: PaykitIncomingRequest
    }

    private let host: PaykitRequestsHost
    private let checks: PaykitPaymentChecks
    private let now: () -> Date
    /// The latest load; an older one that ends later keeps its result to itself.
    private var loads = 0
    @ObservationIgnored private var reportedExpirations: Set<RequestId> = []
    @ObservationIgnored private var nextExpiration: Task<Void, Never>?

    init(
        host: PaykitRequestsHost = PaykitWalletRequests.shared,
        checks: PaykitPaymentChecks = .live,
        now: @escaping () -> Date = { Date() }
    ) {
        self.host = host
        self.checks = checks
        self.now = now
    }

    private var entries: [PaymentRequestEntry] {
        incoming.map { .incoming($0, needsCheck: checked.contains($0.id.requestHash)) } + sent.map { .sent($0) } + legacy.map { .legacy($0) }
    }

    /// The requests the user can pay or dismiss, newest first.
    var pending: [PaymentRequestEntry] {
        Self.newestFirst(entries.filter { $0.actionable != nil })
    }

    /// The requests that wait on someone, newest first. One whose date isn't known comes first, so it isn't missed.
    var active: [PaymentRequestEntry] {
        Self.newestFirst(entries.filter(\.isActive))
    }

    /// The ended requests, newest first and those without a date last.
    var history: [PaymentRequestEntry] {
        Self.newestFirst(entries.filter { !$0.isActive }, undated: .distantPast)
    }

    func entry(_ id: PaymentRequestEntry.ID) -> PaymentRequestEntry? {
        entries.first { $0.id == id }
    }

    private static func newestFirst(_ entries: [PaymentRequestEntry], undated: Date = .distantFuture) -> [PaymentRequestEntry] {
        entries.sorted { ($0.createdAt ?? undated) > ($1.createdAt ?? undated) }
    }

    /// Why the request can't be opened to pay now, nil when it can. The caller tells the user, so an expiry named here isn't
    /// told a second time.
    func obstacle(toPaying id: RequestId) -> PaymentRequestObstacle? {
        guard let request = incoming.first(where: { $0.id == id })?.shown(beingPaid: host.requestsBeingPaid, at: now()) else {
            return .unavailable
        }
        if checked.contains(id.requestHash) {
            return .beingPaid
        }
        switch request.status {
        case .payable, .held: return nil
        case .beingPaid, .handledElsewhere, .mayBePaid: return .beingPaid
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

    func isOpening(_ id: RequestId) -> Bool {
        opening?.request.id == id
    }

    func endOpening(_ id: Opening.ID?) {
        if opening?.id == id {
            opening = nil
        }
    }

    /// Whether the request can't be paid any more, so its review closes. A payment under way ends the review itself.
    func isOver(_ id: RequestId) -> Bool {
        incoming.first { $0.id == id }?.isOver == true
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

    func load() async {
        loads += 1
        let load = loads
        do {
            let incoming = try await host.incomingRequests()
            let sent = try await host.sentRequests()
            let legacy = await host.legacyPayments()
            // A file read, so off the main actor, as `PaykitPaymentCheckRefresh` reads it.
            let checks = checks
            let checked = await Task.detached { Set(checks.all().compactMap(\.requestHash)) }.value
            guard load == loads else { return }
            // Before the new list replaces the one that still had them payable.
            update()
            // One can have expired, or started being paid, since the host read it.
            let beingPaid = host.requestsBeingPaid
            let date = now()
            self.incoming = incoming.map { $0.shown(beingPaid: beingPaid, at: date) }
            self.sent = sent
            self.legacy = legacy
            self.checked = checked
        } catch PaykitRequestsError.walletUnavailable, WalletError.Closed {
            // No wallet, as after a sign-out or one that closed while this read, shows no requests; the next change
            // notification loads them once it opens.
            guard load == loads else { return }
            incoming = []
            sent = []
            legacy = []
            checked = []
        } catch {
            guard load == loads, !Task.isCancelled, !(error is CancellationError) else { return }
            Logger.warn("Payment requests not loaded: \(error)", context: "PaymentRequestsModel")
        }
        guard load == loads else { return }
        hasLoaded = true
        scheduleNextExpiration()
    }

    func decline(_ request: PaykitIncomingRequest) async throws {
        try await host.decline(request.id)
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
}
