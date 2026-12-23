import Combine
import Foundation
import Paykit
import UIKit

/// The wallet calls paying under an Allowance reads.
protocol PaykitAutomaticPaymentsWallet: Sendable {
    func allowances() async throws -> [AllowanceView]
    func requests() async throws -> [OneTimeRequest]
    func admits(peer: Data) async throws -> Bool
    func finishReconciliation() async throws -> ReconciliationFinish
    func appId() async throws -> Data
    func flush() async throws
}

extension NativeWallet: PaykitAutomaticPaymentsWallet {}

/// What this device keeps about paying under Allowances, beside the payment journal.
struct PaykitAutomaticPaymentState: PaykitStoredState {
    /// The Allowances this wallet paid under at the last read that reached the end, by record in hex: only what comes
    /// after that is paid.
    var payingAllowances: Set<String> = []
    /// Those it took up but doesn't pay under, as while they are paused or turned off. Once it does again they start
    /// anew: what came until a read reaches the end stays the user's.
    var pausedAllowances: Set<String> = []
    /// By an Allowance's record in hex, the open requests it doesn't pay, by `RequestId.key`: they came before it.
    /// Another Allowance with the contact may still pay them.
    var olderRequests: [String: Set<String>] = [:]
    /// Requests that are the user's to pay for good, by `RequestId.key`: older than the Allowance, above its limits,
    /// once paid by hand, or with an automatic payment that failed or found the contact's payment details changed.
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
    /// Pays `request` under the Allowance `record` if `isDue` still holds right before; nil, paying nothing, when it
    /// doesn't or while the user pays it.
    typealias Pay = @Sendable (
        _ request: OneTimeRequest, _ record: Data, _ sats: UInt64, _ isDue: @escaping @Sendable () async -> Bool
    ) async throws -> PaykitPayResult?

    /// The covered requests that nothing has paid yet.
    struct Covered: Equatable {
        /// Left out of the user's lists while they are being paid or, for `hiddenWait`, wait for a read of the feed.
        var hidden: Set<RequestId> = []
        /// Shown, but not opening on their own, as they may still be paid.
        var waiting: Set<RequestId> = []
    }

    static let shared = PaykitAutomaticPayments()

    static let handBacks = PassthroughSubject<Void, Never>()

    /// A request became the user's to pay, so it may open now. One publisher for all, as `PaykitWalletAllowances.eventPublisher`.
    static let handBackPublisher: AnyPublisher<Void, Never> = handBacks.receive(on: DispatchQueue.main).eraseToAnyPublisher()

    private static let context = "PaykitAutomaticPayments"

    /// Refusals the next read can lift: the contact's private list, a record or more of the feed hasn't arrived yet.
    private static let waitingCodes: Set<String> = ["waiting_for_list", "record_read_owed", "read_again"]
    /// How long a request that waits for that stays out of the user's lists.
    static let hiddenWait: TimeInterval = 60
    /// How far the clocks of a request's sender and of who accepted the Allowance may be apart, as in 3.2.
    private static let acceptanceClockToleranceMs: UInt64 = 30000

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

    private let wallet: @Sendable () async -> PaykitAutomaticPaymentsWallet?
    private let file: PaykitStateFile<PaykitAutomaticPaymentState>
    private let journal: PaykitMethodJournal
    private let isEnabled: @Sendable () -> Bool
    private let isAppActive: @Sendable () async -> Bool
    private let canPay: @Sendable (UInt64) async -> Bool
    private let isBehind: @Sendable (PaykitAutomaticPaymentsWallet) -> Bool
    private let isStoreLost: @Sendable () -> Bool
    private let pay: Pay
    private let tell: @Sendable (PaykitAllowanceEvent) -> Void
    private let now: @Sendable () -> Date
    private let sleep: @Sendable (Duration) async -> Void
    private let lock = NSLock()
    /// Requests handed to the user, by `RequestId.key`, each with every Allowance this wallet paid under then: once these
    /// change or the app starts again, one that isn't the user's for good is tried once more.
    private var handedBack: [String: Set<String>] = [:]
    /// What became the user's for good since the app started, by `RequestId.key`, also if it couldn't be written down.
    private var leftForGood: Set<String> = []
    /// Allowances whose executor was refused for good, by record: no wait clears that, so nothing is paid under them.
    private var notResumed: Set<Data> = []
    /// The requests the running pass still has to pay, by `RequestId.key`: from its start, so none shows while an earlier one
    /// is paid.
    private var due: Set<String> = []
    /// Requests the last pass put off until the next read, by `RequestId.key`, and since when.
    private var deferred: [String: Date] = [:]
    private var pass: Task<Void, Never>?
    private var isAnotherPassDue = false
    /// The feed was read to its end since the last pass began, so an Allowance that isn't paid under yet can start.
    private var isReadNew = false
    /// The wallet that has settled what a restore or a loss of the service's data left open.
    private weak var reconciled: AnyObject?

    init(
        wallet: @escaping @Sendable () async -> PaykitAutomaticPaymentsWallet? = { await PaykitWalletService.shared.nativeWallet },
        file: PaykitStateFile<PaykitAutomaticPaymentState> = .live,
        journal: PaykitMethodJournal = .live,
        isEnabled: @escaping @Sendable () -> Bool = { PaykitFeatureFlags.areAllowancesEnabled },
        isAppActive: @escaping @Sendable () async -> Bool = { @MainActor in UIApplication.shared.applicationState == .active },
        canPay: @escaping @Sendable (UInt64) async -> Bool = { @MainActor in PaykitAutomaticPayments.canPayNow($0) },
        isBehind: @escaping @Sendable (PaykitAutomaticPaymentsWallet) -> Bool = {
            PaykitWalletRequests.shared.isBehind($0)
        },
        isStoreLost: @escaping @Sendable () -> Bool = { PaykitWalletService.isStoreLost },
        pay: @escaping Pay = {
            try await PaykitWalletRequests.shared.payAutomatically($0, allowance: $1, sats: $2, isDue: $3)
        },
        tell: @escaping @Sendable (PaykitAllowanceEvent) -> Void = { PaykitWalletAllowances.tell($0) },
        now: @escaping @Sendable () -> Date = { Date() },
        sleep: @escaping @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) }
    ) {
        self.wallet = wallet
        self.file = file
        self.journal = journal
        self.isEnabled = isEnabled
        self.isAppActive = isAppActive
        self.canPay = canPay
        self.isBehind = isBehind
        self.isStoreLost = isStoreLost
        self.pay = pay
        self.tell = tell
        self.now = now
        self.sleep = sleep
    }

    // MARK: Feed

    /// After each `receive` that reached the end of the feed. It runs beside the feed, which a payment that takes long
    /// would hold up. One pass at a time.
    @discardableResult
    func afterReceive(_ wallet: PaykitAutomaticPaymentsWallet) -> Task<Void, Never> {
        lock.withLock {
            isReadNew = true
            return startPass(wallet)
        }
    }

    /// Called with the lock held.
    private func startPass(_ wallet: PaykitAutomaticPaymentsWallet) -> Task<Void, Never> {
        if let pass, !pass.isCancelled {
            isAnotherPassDue = true
            return pass
        }
        let stopped = pass
        let next = Task {
            await stopped?.value
            await self.runPasses(wallet)
        }
        pass = next
        return next
    }

    /// The app is in front again, the node can pay again or an Allowance changed: what waited for that is paid without
    /// waiting for the feed's next read. A wallet whose first read isn't done yet pays after it.
    @discardableResult
    func payWaiting() async -> Task<Void, Never>? {
        guard let wallet = await wallet() else { return nil }
        return lock.withLock { reconciled === wallet as AnyObject ? startPass(wallet) : nil }
    }

    /// The wallet closes: no further payment starts. One under way goes on, and the close waits for it with `ended`.
    func stop() {
        lock.withLock {
            pass?.cancel()
            isAnotherPassDue = false
            isReadNew = false
            reconciled = nil
        }
    }

    /// Returns once a stopped pass has ended, so nothing of it reaches the next wallet or a store that was removed.
    func ended() async {
        await lock.withLock { pass }?.value
    }

    /// A sign-out or a wipe: the next identity's requests start afresh.
    func reset() {
        stop()
        lock.withLock {
            handedBack.removeAll()
            leftForGood.removeAll()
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
        let isReconciled = await finishReconciliation(wallet)
        let isAtEnd = lock.withLock {
            defer { isReadNew = false }
            return isReadNew
        }
        let (taken, paying) = try await allowances(wallet)
        let requests = try await wallet.requests()
        guard !Task.isCancelled else { return }
        // The feed goes on beside a pass, and its next read can have left more.
        try leaveOlderRequests(requests, taken: taken, paying: paying, starts: isAtEnd && !isBehind(wallet))
        // Without the user in front of it, iOS could stop the app in the middle of a payment.
        let isAppActive = await isAppActive()
        var payable: [Candidate] = []
        for candidate in try candidates(requests, allowances: paying) {
            if candidate.allowances.isEmpty {
                // Above what one payment may ever be, the user is asked at once rather than when the node is ready.
                reachLimit(candidate)
            } else if isAppActive, isReconciled, !candidate.usable.isEmpty, await canPay(candidate.sats) {
                payable.append(candidate)
            } else {
                Logger.info("A covered request waits until this wallet can pay it", context: Self.context)
            }
        }
        guard await payInTurn(payable), !Task.isCancelled else { return }
        do {
            // So the proofs don't wait for the feed's next read, which tries again what this can't send.
            try await wallet.flush()
        } catch {
            let reason = PaykitWalletService.describe(error)
            Logger.warn("Automatic payment proofs not sent: \(reason)", context: Self.context)
        }
    }

    /// Whether Paykit took on any of the payments, whatever came of it.
    private func payInTurn(_ payable: [Candidate]) async -> Bool {
        var hasBegun = false
        startPaying(payable)
        defer { stopPaying() }
        for candidate in payable {
            // A payment can take a while, and Allowances can be turned off or the app left meanwhile.
            guard !Task.isCancelled, isEnabled(), await isAppActive() else { break }
            let key = candidate.request.id.key
            let end = await payCandidate(candidate)
            hasBegun = hasBegun || end == .begun
            let beganToWait = lock.withLock {
                due.remove(key)
                defer { deferred[key] = end == .deferred ? deferred[key] ?? now() : nil }
                return end == .deferred && deferred[key] == nil
            }
            Self.notifyRequestsChanged()
            if beganToWait {
                notifyAfterHiddenWait()
            }
        }
        return hasBegun
    }

    /// Nothing else tells the lists that a request has waited long enough to show, as while no read goes through.
    private func notifyAfterHiddenWait() {
        Task { [sleep] in
            await sleep(.seconds(Self.hiddenWait))
            Self.notifyRequestsChanged()
        }
    }

    /// Whether Paykit knows every payment made before this wallet opened. It can take several reads, and until then Paykit
    /// refuses to pay.
    private func finishReconciliation(_ wallet: PaykitAutomaticPaymentsWallet) async -> Bool {
        if lock.withLock({ reconciled === wallet as AnyObject }) {
            return true
        }
        do {
            guard case .done = try await wallet.finishReconciliation() else { return false }
            return lock.withLock {
                guard !Task.isCancelled else { return false }
                reconciled = wallet as AnyObject
                return true
            }
        } catch {
            Logger.warn("Earlier payments not settled yet: \(PaykitWalletService.describe(error))", context: Self.context)
            return false
        }
    }

    private func startPaying(_ payable: [Candidate]) {
        let hidesOthers = lock.withLock {
            let hidden = Set(deferred.keys)
            due = Set(payable.map(\.request.id.key))
            // One that now waits for the node, or whose Allowance ended, shows again.
            deferred = deferred.filter { due.contains($0.key) }
            return due != hidden
        }
        if hidesOthers {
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

    private enum CandidateEnd {
        /// Paykit took the payment on.
        case begun
        /// It waits for the next read.
        case deferred
        case notPaid
    }

    private func payCandidate(_ candidate: Candidate) async -> CandidateEnd {
        let (request, sats) = (candidate.request, candidate.sats)
        for allowance in candidate.usable {
            guard !Task.isCancelled else { return .notPaid }
            do {
                // A task of its own, as a payment is never cut short by a pass that was stopped, nor by the user leaving the app.
                let payment = Task {
                    try await BackgroundTime.during("paykit automatic payment") {
                        try await pay(request, allowance.record, sats) {
                            await self.isDue(request.id, sats: sats, under: allowance.record)
                        }
                    }
                }
                switch try await payment.value {
                case let .refused(code) where !Self.waitingCodes.contains(code) && isStoppedBeforeItBegan(request.id):
                    return .notPaid
                case .refused(code: "allowance_limit"):
                    continue
                case let .refused(code) where Self.waitingCodes.contains(code):
                    return .deferred
                case let .outcome(outcome):
                    if PaykitOutcomeRank(outcome) == .failed {
                        handBack(candidate, forGood: true)
                    }
                    return .begun
                case .unknown:
                    return .begun
                case .refused(code: "destination"), .refused(code: "destination_changed"):
                    handBack(candidate, forGood: true)
                case .refused:
                    handBack(candidate, forGood: false)
                case .mayBePaid, nil:
                    break
                }
            } catch {
                guard !isStoppedBeforeItBegan(request.id) else { return .notPaid }
                Logger.warn("A covered request stays the user's to pay: \(PaykitWalletService.describe(error))", context: Self.context)
                handBack(candidate, forGood: false)
            }
            return .notPaid
        }
        // Another Allowance that covers it can't be used just now, so it waits for that one. It can also be over by now, or
        // the user's own.
        guard candidate.usable.count == candidate.allowances.count, await isOpen(candidate.request.id) else { return .notPaid }
        reachLimit(candidate)
        return .notPaid
    }

    /// Whether the wallet closes, or iOS took its store, with no payment of the request begun, so its answer comes from that
    /// alone. The next open wallet goes on with the request then. Once one was begun it never does: the user may have paid
    /// that invoice or address from elsewhere, and a second payment can get another one.
    private func isStoppedBeforeItBegan(_ id: RequestId) -> Bool {
        guard Task.isCancelled || isStoreLost() else { return false }
        return (try? attempted().contains(PaykitIncomingRequest.ID(request: id).journalKey)) == false
    }

    /// The requests a payment was ever begun for, whatever became of it.
    private func attempted() throws -> Set<String> {
        try Set(journal.attempts().compactMap(\.paysFor))
    }

    /// Asked right before Paykit is told to pay, since a payment can wait for another one, which can spend what this one
    /// needs: whether the Allowance `record` may still pay the request, as both are now, and the wallet can.
    private func isDue(_ id: RequestId, sats: UInt64, under record: Data) async -> Bool {
        guard isEnabled(), await isAppActive(), await canPay(sats), let wallet = await wallet() else { return false }
        do {
            let paying = try await allowances(wallet).paying
            let request = try await wallet.requests().filter { $0.id == id }
            return try candidates(request, allowances: paying).first?.usable.contains { $0.record == record } == true
        } catch {
            let reason = PaykitWalletService.describe(error)
            Logger.warn("A covered request not checked again: \(reason)", context: Self.context)
            return false
        }
    }

    /// Whether the request can still be paid, and the user hasn't begun to.
    private func isOpen(_ id: RequestId) async -> Bool {
        guard !lock.withLock({ leftForGood.contains(id.key) }) else { return false }
        return await (try? wallet()?.requests())?.contains { $0.id == id && $0.status == .open } == true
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
            let paying = try await allowances(wallet).paying
            let candidates = try Set(candidates(requests, allowances: paying).map(\.request.id))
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

    /// Before Paykit hears the user's yes to the Allowance `record`, or to its payments going on: what is open by then
    /// stays theirs to pay, also if the app ends right after. When that can't be kept it throws, and the yes isn't
    /// given.
    func leaveOpenRequests(under record: Data, isResumed: Bool = false) async throws {
        let requests = try await wallet()?.requests() ?? []
        let open = requests.filter { [.open, .blocked].contains($0.status) }
        try mutateState {
            $0.olderRequests[record.hex, default: []].formUnion(open.map(\.id.key))
            if isResumed {
                $0.payingAllowances.remove(record.hex)
                $0.pausedAllowances.insert(record.hex)
            }
        }
        // It starts only from a later read, as this one may lack what came until now.
        lock.withLock { isReadNew = false }
    }

    /// A request that came before the Allowance, or while it was paused, may have been shown to the user for a decision, so
    /// it stays theirs. An Allowance `starts` when the feed was read to its end, so none from before can still turn up.
    private func leaveOlderRequests(
        _ requests: [OneTimeRequest], taken: Set<String>, paying: [AllowanceView], starts: Bool
    ) throws {
        try mutateState { state in
            let before = state
            let keys = Set(requests.map(\.id.key))
            // Those of a blocked contact are open again once it is unblocked.
            let open = requests.filter { [.open, .blocked].contains($0.status) }
            for allowance in paying {
                let older = open.filter { !Self.covers(allowance, $0, in: before) }
                state.olderRequests[allowance.record.hex, default: []].formUnion(older.map(\.id.key))
            }
            state.olderRequests = state.olderRequests.mapValues { $0.intersection(keys) }.filter { !$0.value.isEmpty }
            let uncovered = open.filter { request in !paying.contains { Self.covers($0, request, in: before) } }
            state.manualRequests.formUnion(uncovered.map(\.id.key))
            // Also those that couldn't be written down before.
            state.manualRequests.formUnion(leftForGood)
            state.manualRequests.formIntersection(keys)
            let records = Set(paying.map(\.record.hex))
            state.payingAllowances = starts ? records : before.payingAllowances.intersection(records)
            state.pausedAllowances = taken.subtracting(records)
                .union(before.pausedAllowances.intersection(records).subtracting(state.payingAllowances))
        }
    }

    /// Whether `request` came after `allowance`: it is new since this wallet pays under it, or its contact made it
    /// after the acceptance, as in 3.2. Both can arrive in one read, after the app was closed. After a pause only the
    /// first counts.
    private static func covers(
        _ allowance: AllowanceView, _ request: OneTimeRequest, in state: PaykitAutomaticPaymentState
    ) -> Bool {
        let record = allowance.record.hex
        guard allowance.counterparty == request.id.payee,
              state.olderRequests[record]?.contains(request.id.key) != true
        else { return false }
        if state.payingAllowances.contains(record) {
            return true
        }
        guard !state.pausedAllowances.contains(record), let acceptedAtMs = allowance.acceptanceCreatedAtMs
        else { return false }
        return request.createdAtMs >= acceptedAtMs - min(acceptedAtMs, acceptanceClockToleranceMs)
    }

    private func candidates(_ requests: [OneTimeRequest], allowances: [AllowanceView]) throws -> [Candidate] {
        guard !allowances.isEmpty else { return [] }
        let (state, handedBackKeys, leftKeys) = try lock.withLock { try (file.load(), handedBack, leftForGood) }
        let records = Set(allowances.map(\.record.hex))
        // None of these is tried again.
        let attempted = try attempted()
        return requests.compactMap { request in
            let covering = allowances.filter { Self.covers($0, request, in: state) }
            guard !covering.isEmpty, request.status == .open, request.held == nil, !request.manualOnly,
                  !state.manualRequests.contains(request.id.key), !leftKeys.contains(request.id.key),
                  handedBackKeys[request.id.key] != records,
                  !attempted.contains(PaykitIncomingRequest.ID(request: request.id).journalKey),
                  let sats = PaykitBitcoin.sats(request.amount), sats > 0
            else { return nil }
            return Candidate(request: request, sats: sats, allowances: covering.filter { allowance in
                allowance.terms.flatMap(PaykitAllowance.bitkitLimits).map { sats <= min($0.perPayment, $0.monthly) } == true
            }, paying: records)
        }
    }

    /// The Allowances this wallet took up, by record in hex, and those among them it pays under: without those of a
    /// contact the user deleted or blocked, those another app of the identity pays under and those whose payments can't
    /// resume. None while they are off.
    private func allowances(
        _ wallet: PaykitAutomaticPaymentsWallet
    ) async throws -> (taken: Set<String>, paying: [AllowanceView]) {
        let taken = try await wallet.allowances().filter(\.isPayable)
        var paying: [AllowanceView] = []
        if isEnabled() {
            let appId = try await wallet.appId()
            for allowance in taken where Self.pays(allowance) && !isNotResumed(allowance.record) {
                if allowance.isExecuted(by: appId), try await wallet.admits(peer: allowance.counterparty) {
                    paying.append(allowance)
                }
            }
        }
        return (Set(taken.map(\.record.hex)), paying)
    }

    private static func pays(_ allowance: AllowanceView) -> Bool {
        allowance.blocked != true && !allowance.confirmationNeeded && !allowance.resumeNeeded
    }

    /// Whether a payment sent now can go out: a channel that reconnected, or Spark once it is connected, covers it. A stopped
    /// node leaves its last channels listed, so it has to run.
    @MainActor
    static func canPayNow(_ sats: UInt64) -> Bool {
        LightningService.shared.status?.isRunning == true && LightningService.shared.canSend(amountSats: sats)
    }

    private func handBack(_ candidate: Candidate, forGood: Bool) {
        lock.withLock { handedBack[candidate.request.id.key] = candidate.paying }
        if forGood {
            leaveToUser(candidate.request.id)
        }
        Self.notifyRequestsChanged()
        Self.handBacks.send()
    }

    /// The request is the user's to pay for good. A payment by hand says so as it begins, so whatever comes of it, none
    /// is made automatically after it.
    func leaveToUser(_ id: RequestId) {
        lock.withLock {
            leftForGood.insert(id.key)
            deferred[id.key] = nil
            due.remove(id.key)
        }
        do {
            try mutateState { $0.manualRequests.insert(id.key) }
        } catch {
            let reason = PaykitWalletService.describe(error)
            Logger.warn("A request left to the user not noted: \(reason)", context: Self.context)
        }
    }

    private static func notifyRequestsChanged() {
        NotificationCenter.default.post(name: PaykitWalletRequests.changedNotification, object: nil)
    }

    private func mutateState(_ change: (inout PaykitAutomaticPaymentState) -> Void) throws {
        try lock.withLock { try file.mutate(change) }
    }
}
