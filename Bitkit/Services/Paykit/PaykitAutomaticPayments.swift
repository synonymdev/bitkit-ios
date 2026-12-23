import Combine
import Foundation
import Paykit
import UIKit

/// The wallet calls paying under an Allowance reads.
protocol PaykitAutomaticPaymentsWallet: Sendable {
    func allowances() async throws -> AllowanceList
    func requests() async throws -> OneTimeRequestList
    func admits(peer: Data) async throws -> Bool
    func appId() async throws -> Data
}

extension NativeWallet: PaykitAutomaticPaymentsWallet {}

/// What this device keeps about paying under Allowances, beside the payment journal.
struct PaykitAutomaticPaymentState: PaykitStoredState {
    /// Since when this wallet pays under each Allowance, by record in hex, in Unix milliseconds: only what was asked for since
    /// then is paid.
    var startedAtMs: [String: UInt64] = [:]
    /// Those that were accepted but paid nothing at the last read, as while they are paused: each starts anew once it pays again.
    var stoppedAllowances: Set<String> = []
    /// When Allowances were last switched on, in Unix milliseconds: none pays for what was asked for before.
    var enabledAtMs: UInt64 = 0
    /// Requests that are the user's to pay for good, by `RequestId.key`: there before the Allowance started, above its limits,
    /// or with an automatic payment that failed or found the contact's payment details changed.
    var manualRequests: Set<String> = []
}

extension PaykitStateFile where State == PaykitAutomaticPaymentState {
    static var live: Self {
        Self(url: Env.paykitStorage.appendingPathComponent("automatic-payments.json"))
    }
}

/// Pays, without the user, the one-time requests an Allowance this wallet pays under covers, as 3.2 did: in whole sats, from
/// the spending balance and within the Allowance's limits. Anything else stays the user's to pay, subscriptions included.
final class PaykitAutomaticPayments: @unchecked Sendable {
    /// Pays `request` under the Allowance `record`; nil, paying nothing, while the user pays it.
    typealias Pay = @Sendable (_ request: OneTimeRequest, _ record: Data, _ sats: UInt64) async throws -> PaykitPayResult?

    /// The covered requests that nothing has paid yet.
    struct Covered: Equatable {
        /// Left out of the user's requests while they are being paid or, for `hiddenWait`, wait for the contact's payment list.
        var hidden: Set<RequestId> = []
        /// Shown, but not opening on their own, as they may still be paid.
        var waiting: Set<RequestId> = []
    }

    static let shared = PaykitAutomaticPayments()

    static let handBacks = PassthroughSubject<Void, Never>()

    /// A request became the user's to pay, so it may open now. One publisher for all, as `PaykitWalletAllowances.eventPublisher`.
    static let handBackPublisher: AnyPublisher<Void, Never> = handBacks.receive(on: DispatchQueue.main).eraseToAnyPublisher()

    private static let context = "PaykitAutomaticPayments"

    /// Refusals the next read can lift: the contact's private list, a record or its key hasn't arrived yet, or Paykit waits for
    /// one.
    private static let waitingCodes: Set<String> = ["waiting_for_list", "record_read_owed", "read_again", "client_not_now", "value_awaits_key"]
    /// How long a request that waits for that stays out of the user's requests.
    static let hiddenWait: TimeInterval = 60

    private struct Candidate {
        let request: OneTimeRequest
        let sats: UInt64
        /// The Allowances one payment of this size fits under.
        let allowances: [AllowanceView]
        /// Every Allowance this wallet pays under, by record in hex.
        let paying: Set<String>

        /// Those it can be paid under now. One whose total Paykit can't tell may have paid more than anything here shows, so
        /// nothing is paid under it until Paykit can tell again. One without consent yet, as right after its acceptance,
        /// is refused until its first grant lands.
        var usable: [AllowanceView] {
            allowances.filter { $0.totals != nil && $0.consented }
        }
    }

    /// The Allowances this wallet pays under, as Paykit lists them.
    private struct Paying {
        var allowances: [AllowanceView] = []
        /// Those Paykit holds and can't read for now, as it listed them last. None counts as ended, and none is paid under.
        var leftOut: [AllowanceView] = []
        /// Those that were accepted and pay nothing now, by record in hex.
        var stopped: Set<String> = []
        /// Every Allowance Paykit lists, by record in hex, and its contact.
        var listed: [String: Data] = [:]
        /// Whether Paykit can read all it holds.
        var isWhole = true
    }

    private let wallet: @Sendable () async -> PaykitAutomaticPaymentsWallet?
    private let file: PaykitStateFile<PaykitAutomaticPaymentState>
    private let journal: PaykitMethodJournal
    private let isEnabled: @Sendable () -> Bool
    private let isAppActive: @Sendable () async -> Bool
    private let canPay: @Sendable (UInt64) async -> Bool
    private let pay: Pay
    private let tell: @Sendable (PaykitAllowanceEvent) -> Void
    private let now: @Sendable () -> Date
    private let lock = NSLock()
    /// Requests handed to the user, by `RequestId.key`, each with every Allowance this wallet paid under then: once these
    /// change or the app starts again, one that isn't the user's for good is tried once more.
    private var handedBack: [String: Set<String>] = [:]
    /// Allowances whose executor was refused for good, by record: no wait clears that, so nothing is paid under them.
    private var notResumed: Set<Data> = []
    /// The requests the running pass still has to pay, by `RequestId.key`: from its start, so none shows while an earlier one
    /// is paid.
    private var due: Set<String> = []
    /// Requests the last pass put off until the next read, by `RequestId.key`, and since when.
    private var deferred: [String: Date] = [:]
    private var pass: Task<Void, Never>?
    private var isAnotherPassDue = false
    /// The wallet for which Paykit knows every payment made before it opened, as the feed settled after a restore or a loss of
    /// the service's data. Until then Paykit refuses to pay.
    private weak var reconciled: AnyObject?
    /// Whether a message waits in the feed that may be the answer to an Allowance.
    private var isAnswerDeferred = false
    private var lastAllowances = PaykitLastListed<Data, AllowanceView>(id: \.record)

    init(
        wallet: @escaping @Sendable () async -> PaykitAutomaticPaymentsWallet? = { await PaykitWalletService.shared.nativeWallet },
        file: PaykitStateFile<PaykitAutomaticPaymentState> = .live,
        journal: PaykitMethodJournal = .live,
        isEnabled: @escaping @Sendable () -> Bool = { PaykitFeatureFlags.areAllowancesEnabled },
        isAppActive: @escaping @Sendable () async -> Bool = { @MainActor in UIApplication.shared.applicationState == .active },
        canPay: @escaping @Sendable (UInt64) async -> Bool = { @MainActor in PaykitAutomaticPayments.canPayNow($0) },
        pay: @escaping Pay = { try await PaykitWalletRequests.shared.payAutomatically($0, allowance: $1, sats: $2) },
        tell: @escaping @Sendable (PaykitAllowanceEvent) -> Void = { PaykitWalletAllowances.tell($0) },
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.wallet = wallet
        self.file = file
        self.journal = journal
        self.isEnabled = isEnabled
        self.isAppActive = isAppActive
        self.canPay = canPay
        self.pay = pay
        self.tell = tell
        self.now = now
    }

    // MARK: Feed

    /// After each `receive`. It runs beside the feed, which a payment that takes long would hold up. One pass at a time.
    @discardableResult
    func afterReceive(_ wallet: PaykitAutomaticPaymentsWallet, isReconciled: Bool, isDeferred: Bool = false) -> Task<Void, Never> {
        lock.withLock {
            reconciled = isReconciled ? wallet as AnyObject : nil
            isAnswerDeferred = isDeferred
            if let pass {
                isAnotherPassDue = true
                return pass
            }
            let next = Task { await self.runPasses(wallet) }
            pass = next
            return next
        }
    }

    /// The app is in front again: what waited for that is paid without another read of the feed. A wallet whose first read
    /// isn't done yet pays after it.
    @discardableResult
    func appBecameActive() async -> Task<Void, Never>? {
        guard let wallet = await wallet(), lock.withLock({ reconciled === wallet as AnyObject }) else { return nil }
        return afterReceive(wallet, isReconciled: true, isDeferred: lock.withLock { isAnswerDeferred })
    }

    /// The wallet closes: no further payment starts. One under way goes on, and the close waits for it.
    func stop() {
        lock.withLock {
            pass?.cancel()
            pass = nil
            isAnotherPassDue = false
        }
    }

    /// A sign-out or a wipe: the next identity's requests start afresh.
    func reset() {
        stop()
        lock.withLock {
            handedBack.removeAll()
            deferred.removeAll()
        }
    }

    func isNotResumed(_ record: Data) -> Bool {
        lock.withLock { notResumed.contains(record) }
    }

    func setNotResumed(_ record: Data) {
        lock.withLock { _ = notResumed.insert(record) }
    }

    /// The executor of the Allowance `record`, or of every one, may resume again.
    func clearNotResumed(_ record: Data? = nil) {
        lock.withLock {
            if let record {
                notResumed.remove(record)
            } else {
                notResumed.removeAll()
            }
        }
    }

    private func runPasses(_ wallet: PaykitAutomaticPaymentsWallet) async {
        var isDue = true
        while isDue {
            do {
                try await payRequests(wallet)
            } catch {
                Logger.warn("Automatic payments not made: \(PaykitWalletService.describe(error))", context: Self.context)
            }
            isDue = lock.withLock {
                guard !Task.isCancelled else { return false }
                defer { isAnotherPassDue = false }
                if !isAnotherPassDue {
                    pass = nil
                }
                return isAnotherPassDue
            }
        }
    }

    private func payRequests(_ wallet: PaykitAutomaticPaymentsWallet) async throws {
        let isReconciled = lock.withLock { reconciled === wallet as AnyObject }
        let paying = try await payingAllowances(wallet)
        let requests = try await wallet.requests()
        guard !Task.isCancelled else { return }
        // An Allowance whose answer still waits may cover them.
        if !lock.withLock({ isAnswerDeferred }) {
            try noteStarts(paying, requests: requests)
        }
        // Without the user in front of it, iOS could stop the app in the middle of a payment.
        let isAppActive = await isAppActive()
        var payable: [Candidate] = []
        for candidate in try candidates(requests.entries, allowances: paying.allowances) {
            if candidate.allowances.isEmpty {
                // Above what one payment may ever be, the user is asked at once rather than when the node is ready.
                reachLimit(candidate)
            } else if isAppActive, isReconciled, !candidate.usable.isEmpty, await canPay(candidate.sats) {
                payable.append(candidate)
            } else {
                Logger.info("A covered request waits until this wallet can pay it", context: Self.context)
            }
        }
        startPaying(payable)
        defer { stopPaying() }
        for candidate in payable {
            // A payment can take a while, and Allowances can be turned off or the app left meanwhile.
            guard !Task.isCancelled, isEnabled(), await self.isAppActive() else { return }
            let key = candidate.request.id.key
            let isDeferred = await payCandidate(candidate)
            lock.withLock {
                due.remove(key)
                deferred[key] = isDeferred ? deferred[key] ?? now() : nil
            }
            Self.notifyRequestsChanged()
        }
    }

    private func startPaying(_ payable: [Candidate]) {
        let hidesMore = lock.withLock {
            due = Set(payable.map(\.request.id.key))
            // One that now waits for the node shows again.
            deferred = deferred.filter { due.contains($0.key) }
            return due != Set(deferred.keys)
        }
        if hidesMore {
            Self.notifyRequestsChanged()
        }
    }

    /// What a pass that stopped early leaves unpaid shows again.
    private func stopPaying() {
        let hidMore = lock.withLock {
            defer { due.removeAll() }
            return !due.isEmpty
        }
        if hidMore {
            Self.notifyRequestsChanged()
        }
    }

    /// Whether it waits for the next read.
    private func payCandidate(_ candidate: Candidate) async -> Bool {
        let (request, sats) = (candidate.request, candidate.sats)
        for allowance in candidate.usable {
            do {
                // A task of its own, as a payment is never cut short by a pass that was stopped, nor by the user leaving the app.
                let payment = Task {
                    try await BackgroundTime.during("paykit automatic payment") { try await pay(request, allowance.record, sats) }
                }
                switch try await payment.value {
                case .refused(code: "allowance_limit"):
                    continue
                case let .refused(code) where Self.waitingCodes.contains(code):
                    return true
                case let .outcome(outcome) where PaykitOutcomeRank(outcome) == .failed:
                    handBack(candidate, forGood: true)
                case .refused(code: "destination"), .refused(code: "destination_changed"):
                    handBack(candidate, forGood: true)
                case .refused, nil:
                    handBack(candidate, forGood: false)
                case .outcome, .mayBePaid, .unknown:
                    break
                }
            } catch {
                guard !Task.isCancelled else { return false }
                Logger.warn("A covered request stays the user's to pay: \(PaykitWalletService.describe(error))", context: Self.context)
                handBack(candidate, forGood: false)
            }
            return false
        }
        reachLimit(candidate)
        return false
    }

    private func reachLimit(_ candidate: Candidate) {
        handBack(candidate, forGood: true)
        if let counterparty = try? PaykitWalletContacts.publicKey(candidate.request.id.payee) {
            tell(.limitReached(counterparty: counterparty, sats: candidate.sats))
        }
    }

    // MARK: What is paid

    /// Which of these requests an Allowance pays or may still pay.
    func covered(among requests: [OneTimeRequest]) async -> Covered {
        guard requests.contains(where: { $0.status == .open }), let wallet = await wallet() else { return Covered() }
        do {
            let paying = try await payingAllowances(wallet)
            let candidates = try Set(candidates(requests, allowances: paying.allowances + paying.leftOut).map(\.request.id))
            let (dueKeys, deferredSince) = lock.withLock { (due, deferred) }
            let date = now()
            let hidden = candidates.filter { deferredSince[$0.key] != nil }.union(requests.map(\.id).filter { dueKeys.contains($0.key) })
                .filter { deferredSince[$0.key].map { date.timeIntervalSince($0) < Self.hiddenWait } ?? true }
            return Covered(hidden: hidden, waiting: candidates.subtracting(hidden))
        } catch {
            Logger.warn("Covered requests not read: \(PaykitWalletService.describe(error))", context: Self.context)
            return Covered()
        }
    }

    /// Before the user accepts an Allowance: what is open by now stays theirs to pay, whatever its contact's clock says.
    func leaveOpenRequests() async {
        await noteStarts(resumed: [])
    }

    /// Right after the user resumed the Allowances `records`: each pays only what is asked for from now on.
    func resumed(_ records: [Data]) async {
        await noteStarts(resumed: records)
    }

    /// Before a switch that may turn Allowances on: they pay only what is asked for from then on, also where nothing was read
    /// while they were off.
    func noteSwitch() {
        guard !isEnabled() else { return }
        do {
            try mutateState { $0.enabledAtMs = now().paykitMs }
        } catch {
            Logger.warn("The start of Allowances not noted: \(error)", context: Self.context)
        }
    }

    private func noteStarts(resumed records: [Data]) async {
        do {
            // Kept first: should the lists not be read now, the next read notes the start.
            try mutateState { $0.stoppedAllowances.formUnion(records.map(\.hex)) }
            guard let wallet = await wallet() else { return }
            try await noteStarts(payingAllowances(wallet), requests: wallet.requests())
        } catch {
            Logger.warn("The start of an Allowance not noted: \(PaykitWalletService.describe(error))", context: Self.context)
        }
    }

    /// Notes since when each Allowance pays, and leaves the open requests none covers yet to the user, who may have seen them for
    /// a decision. While Paykit can't read every Allowance, a contact it lists none for may have one all the same, so its
    /// requests aren't decided yet.
    private func noteStarts(_ paying: Paying, requests: OneTimeRequestList) throws {
        let nowMs = now().paykitMs
        let contacts = Set(paying.listed.values)
        let running = Set(paying.allowances.map(\.record.hex))
        let isHeld = { !paying.isWhole || paying.listed[$0] != nil }
        try mutateState { state in
            let last = state
            // Those of a blocked contact are open again once it is unblocked.
            let uncovered = requests.entries.filter { request in
                [.open, .blocked].contains(request.status) && (paying.isWhole || contacts.contains(request.id.payee))
                    && !(paying.allowances + paying.leftOut).contains { Self.covers($0, request, in: last) }
            }
            state.manualRequests.formUnion(uncovered.map(\.id.key))
            if requests.leftOut == 0 {
                state.manualRequests.formIntersection(requests.entries.map(\.id.key))
            }
            state.stoppedAllowances = last.stoppedAllowances.filter { isHeld($0) && !running.contains($0) }.union(paying.stopped)
            state.startedAtMs = last.startedAtMs.filter { isHeld($0.key) && !paying.stopped.contains($0.key) }
            for allowance in paying.allowances {
                state.startedAtMs[allowance.record.hex] = Self.start(of: allowance, in: last) ?? nowMs
            }
        }
    }

    /// Since when `allowance` pays, nil for one that starts only now. The first time that is its acceptance, as in 3.2: with the
    /// app closed, a request made after it can arrive in the same read.
    private static func start(of allowance: AllowanceView, in state: PaykitAutomaticPaymentState) -> UInt64? {
        let record = allowance.record.hex
        guard !state.stoppedAllowances.contains(record), let start = state.startedAtMs[record] ?? allowance.acceptanceCreatedAtMs
        else { return nil }
        return max(start, state.enabledAtMs)
    }

    /// Whether `request` was made since `allowance` pays, by the clock of the contact who made it.
    private static func covers(_ allowance: AllowanceView, _ request: OneTimeRequest, in state: PaykitAutomaticPaymentState) -> Bool {
        guard allowance.counterparty == request.id.payee, let start = start(of: allowance, in: state) else { return false }
        return request.createdAtMs >= start
    }

    private func candidates(_ requests: [OneTimeRequest], allowances: [AllowanceView]) throws -> [Candidate] {
        guard !allowances.isEmpty else { return [] }
        let (state, handedBackKeys) = try lock.withLock { try (file.load(), handedBack) }
        let records = Set(allowances.map(\.record.hex))
        // One a payment was ever started for isn't tried again, whatever became of it.
        let attempted = try Set(journal.attempts().compactMap(\.paysFor))
        return requests.compactMap { request in
            let covering = allowances.filter { Self.covers($0, request, in: state) }
            guard !covering.isEmpty, request.status == .open, request.held == nil, !request.manualOnly,
                  !state.manualRequests.contains(request.id.key), handedBackKeys[request.id.key] != records,
                  !attempted.contains(PaykitIncomingRequest.ID(request: request.id).journalKey),
                  let sats = PaykitBitcoin.sats(request.amount), sats > 0
            else { return nil }
            return Candidate(request: request, sats: sats, allowances: covering.filter { allowance in
                allowance.terms.flatMap(PaykitAllowance.bitkitLimits).map { sats <= min($0.perPayment, $0.monthly) } == true
            }, paying: records)
        }
    }

    /// The Allowances this wallet pays under, without those of a contact the user deleted or blocked, those another app of the
    /// identity pays under and those whose payments can't resume. None while they are off.
    private func payingAllowances(_ wallet: PaykitAutomaticPaymentsWallet) async throws -> Paying {
        var paying = Paying()
        let isEnabled = isEnabled()
        let appId = try await wallet.appId()
        let list = try await Self.list(wallet)
        paying.isWhole = list.leftOut == 0
        paying.listed = Dictionary(list.entries.map { ($0.record.hex, $0.counterparty) }) { first, _ in first }
        let known = lock.withLock { lastAllowances.records(list.entries, leftOut: list.leftOut, of: wallet as AnyObject) }
        for allowance in known {
            let mayPay = isEnabled && Self.pays(allowance) && !isNotResumed(allowance.record) && allowance.isExecuted(by: appId)
            guard mayPay, try await wallet.admits(peer: allowance.counterparty) else {
                if Self.wasAccepted(allowance) {
                    paying.stopped.insert(allowance.record.hex)
                }
                continue
            }
            if paying.listed[allowance.record.hex] == nil {
                paying.leftOut.append(allowance)
            } else {
                paying.allowances.append(allowance)
            }
        }
        return paying
    }

    /// While an Allowance waits for its key, Paykit may answer nothing at all, which leaves them all out.
    private static func list(_ wallet: PaykitAutomaticPaymentsWallet) async throws -> AllowanceList {
        do {
            return try await wallet.allowances()
        } catch let WalletError.RetryLater(failure) where failure.code() == "value_awaits_key" {
            return AllowanceList(entries: [], leftOut: 1)
        }
    }

    /// Not one that waits for its answer, or for the check of its acceptance: it starts with that acceptance.
    private static func wasAccepted(_ allowance: AllowanceView) -> Bool {
        allowance.role == .allower && ![.proposed, .awaitingConflictCheck].contains(allowance.status)
    }

    /// Active, on Bitkit's own terms, and not paused.
    private static func pays(_ allowance: AllowanceView) -> Bool {
        allowance.isPayable && allowance.blocked != true && !allowance.confirmationNeeded && !allowance.resumeNeeded
    }

    /// Whether a payment sent now can go out: a channel that reconnected, or Spark once it is connected, covers it. A stopped
    /// node leaves its last channels listed, so it has to run.
    @MainActor
    static func canPayNow(_ sats: UInt64) -> Bool {
        LightningService.shared.status?.isRunning == true && LightningService.shared.canSend(amountSats: sats)
    }

    private func handBack(_ candidate: Candidate, forGood: Bool) {
        let key = candidate.request.id.key
        lock.withLock { handedBack[key] = candidate.paying }
        if forGood, !Task.isCancelled {
            do {
                try mutateState { $0.manualRequests.insert(key) }
            } catch {
                Logger.warn("A request left to the user not noted: \(PaykitWalletService.describe(error))", context: Self.context)
            }
        }
        Self.notifyRequestsChanged()
        Self.handBacks.send()
    }

    private static func notifyRequestsChanged() {
        NotificationCenter.default.post(name: PaykitWalletRequests.changedNotification, object: nil)
    }

    private func mutateState(_ change: (inout PaykitAutomaticPaymentState) -> Void) throws {
        try lock.withLock { try file.mutate(change) }
    }
}
