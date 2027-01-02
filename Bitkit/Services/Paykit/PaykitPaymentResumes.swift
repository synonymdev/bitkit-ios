import Foundation
import Paykit

/// What Paykit learned when it asked how the payments ended.
struct PaykitResumedPayments {
    /// The wallet's payments after that, nil when they couldn't be read.
    let entries: [PaymentEntry]?
    /// The open ones it couldn't tell of, as while something from their payee isn't judged yet.
    let uncertain: Set<String>
    /// How many whole reads of the feed there were by Paykit's answer, as what the next one brings can decide those.
    let wholeReads: Int

    /// The attempts still open after that, nil when that isn't known.
    var open: Set<String>? {
        entries.map { Set($0.filter(\.isOpen).map(\.attemptId)) }
    }
}

/// Decides when Paykit asks the payment method how the payments ended. Paykit asks only when told to, and for that it goes through
/// every payment it keeps while the wallet does nothing else, which takes seconds. So that happens once the wallet opened, when the
/// app comes back to the front or online, when a payment may have ended without Paykit, and else only while one is open, after pauses
/// that grow. Where Paykit can't tell of one, it is asked once more after the next read of the feed.
final class PaykitPaymentResumes: @unchecked Sendable {
    static let shared = PaykitPaymentResumes()

    static let firstPause: Duration = .seconds(60)
    static let longestPause: Duration = .seconds(5 * 60)

    /// Why Paykit asks.
    enum Reason: String {
        /// The wallet opened for the first time since the app started, or since it was another one.
        case opened
        /// The app came back to the front or online.
        case returned
        /// The payment method learned how a payment ended that Paykit doesn't know the end of.
        case ended
        /// Paykit was told to pay and can't tell how the payment did.
        case undecided
        /// The feed was read, which can bring what Paykit lacked to tell of a payment.
        case read
        /// A payment was open when Paykit asked last.
        case stillOpen

        /// Whether it is about the payments from before, and put off while another one is made. `read` waits here once the node stopped
        /// while Paykit was asked.
        var waitsForPayments: Bool {
            [.opened, .returned, .read].contains(self)
        }
    }

    enum CallEnd {
        /// Paykit was never told to pay.
        case notMade
        /// Paykit knows how the payment did, or that it made none.
        case decided
        case undecided
    }

    private let sleep: @Sendable (Duration) async throws -> Void
    private let isNodeRunning: @Sendable () -> Bool
    private let lock = NSLock()
    private var waking: AsyncStream<Void>.Continuation?
    private var reason: Reason?
    private var wasOpened = false
    /// Whether nothing was open when Paykit asked last, and it wasn't told to pay since. Kept only in memory, so an app that was
    /// closed asks again.
    private var isSettled = false
    private var lastUncertain: Set<String> = []
    /// Those still open when it asked last, among them one that was paid but whose end it couldn't write.
    private var lastOpen: Set<String> = []
    private var readsAnswered = 0
    /// The last of them that wasn't the feed's own, by its number.
    private var readApart = 0
    /// The last whole read of which all it brought is handled, by its number.
    private var readHandled = 0
    /// How many whole reads there were when Paykit couldn't tell of each payment, until it is asked after the next one.
    private var uncertainSince: [String: Int] = [:]
    private var callsRunning = 0
    /// The attempts these calls pay. Each call tells how its own ended.
    private var attemptsRunning: Set<String> = []
    private var callsMade = 0
    /// Whether a call that made a payment ended since the payments were last looked at.
    private var isPaymentNew = false
    /// How attempts ended by the payment method, since the payments were last looked at.
    private var reports: [String: PaykitMethodAttempt.State] = [:]
    /// Attempts Spark paid, and those of them Paykit was asked about while the node was off.
    private var sparkPaid: Set<String> = []
    private var askedSparkPaid: Set<String> = []
    /// Rises with each return and each news of a payment, and what it was when Paykit was last asked while the node was off.
    private var newsCount = 0
    private var newsAsked = 0
    /// Whether Paykit is asked right now for what `isOwed` tells of.
    private var isAskingOwed = false
    /// Whether Paykit couldn't be asked for that, and wasn't since.
    private var isRetryOwed = false
    /// Whether the node was off when that was last looked at, so that Paykit isn't asked before it runs.
    private var isWithoutNode = false
    private var waits: [UUID: AsyncStream<Void>.Continuation] = [:]

    init(
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        isNodeRunning: @escaping @Sendable () -> Bool = { LightningService.shared.isRunning }
    ) {
        (self.sleep, self.isNodeRunning) = (sleep, isNodeRunning)
    }

    /// Those Paykit couldn't tell of when it asked last.
    var uncertain: Set<String> {
        lock.withLock { lastUncertain }
    }

    /// How often the feed was read to its end, with no message left waiting. What the last ones brought may still be handled.
    var wholeReads: Int {
        lock.withLock { readsAnswered }
    }

    /// The app came back to the front or online. Nothing is asked again when nothing can have changed since.
    func returned() {
        news {
            $0.reason = $0.reason ?? .returned
            $0.newsCount += 1
        }
    }

    /// The payment method can tell how a payment ended only while the node runs.
    func nodeStarted() {
        news { $0.isWithoutNode = false }
    }

    /// Whether Paykit is still to hear how the earlier payments ended, as the wallet opened, the app came back or the feed was read: from
    /// Paykit's answer to that read on, though it is asked only once what the read brought is handled. A payment that begins meanwhile
    /// has it asked only later, and one that never went out can count until then for what an Allowance pays.
    var isOwed: Bool {
        lock.withLock { isOwedNow }
    }

    /// Called with the lock held.
    private var isOwedNow: Bool {
        // The node runs a moment before its start is told.
        guard waking != nil, !isWithoutNode || isNodeRunning() else { return false }
        return isAskingOwed || isRetryOwed || reason?.waitsForPayments == true || uncertainSince.values.contains { readsAnswered > $0 }
    }

    /// Returns once nothing of that is owed, or at `deadline`.
    func owedAreAsked(by deadline: ContinuousClock.Instant) async {
        let (id, (asked, end)) = (UUID(), AsyncStream<Void>.makeStream())
        let isOwed = lock.withLock {
            guard isOwedNow else { return false }
            waits[id] = end
            return true
        }
        guard isOwed else { return }
        _ = await withDeadline(deadline) { for await _ in asked {} }
        lock.withLock { waits[id] = nil }
    }

    /// Ends the waits once a `change` leaves nothing owed.
    private func noteAsked(_ change: (PaykitPaymentResumes) -> Void) {
        let over: [AsyncStream<Void>.Continuation] = lock.withLock {
            change(self)
            guard !isOwedNow else { return [] }
            defer { waits = [:] }
            return Array(waits.values)
        }
        over.forEach { $0.finish() }
    }

    func callBegan() {
        lock.withLock { callsRunning += 1 }
    }

    func callBegan(attemptId: String) {
        lock.withLock { _ = attemptsRunning.insert(attemptId) }
    }

    func callEnded(_ end: CallEnd, attemptId: String? = nil) {
        news {
            $0.callsRunning -= 1
            if let attemptId {
                $0.attemptsRunning.remove(attemptId)
            }
            guard end != .notMade else { return }
            $0.callsMade += 1
            $0.newsCount += 1
            $0.isSettled = false
            $0.isPaymentNew = true
            if end == .undecided {
                $0.reason = .undecided
            }
        }
    }

    /// The payment method learned how `attempt` ended.
    func ended(_ attempt: PaykitMethodAttempt) {
        news {
            $0.reports[attempt.attemptId] = attempt.state
            $0.newsCount += 1
            if attempt.state == .paid, attempt.rail == .lightning, attempt.lightningSentOn == .spark {
                $0.sparkPaid.insert(attempt.attemptId)
            }
        }
    }

    /// The attempts Spark paid that Paykit is to be asked about without the node, nil for none: each once, and one that stayed open
    /// again with later news.
    private func takeSparkPaid() -> Set<String>? {
        lock.withLock {
            if newsCount != newsAsked {
                askedSparkPaid.subtract(lastOpen)
                newsAsked = newsCount
            }
            let new = sparkPaid.subtracting(askedSparkPaid)
            guard !new.isEmpty else { return nil }
            askedSparkPaid.formUnion(new)
            return new
        }
    }

    /// The wallet answered a read of its feed to the end, with no message left waiting. Counts here, as Paykit can answer how the
    /// payments ended before what the read brought is handled. Answers with its number, for `feedWasRead`.
    func feedAnswered() -> Int {
        lock.withLock {
            readsAnswered += 1
            return readsAnswered
        }
    }

    /// As `feedAnswered`, for a read that isn't the feed's own. It doesn't have Paykit asked by itself, as that would hold up a payment
    /// by hand.
    func feedAnsweredApart() {
        lock.withLock {
            readsAnswered += 1
            readApart = readsAnswered
        }
    }

    /// Has Paykit asked at once about what the last read that wasn't the feed's own can decide, as before a payment nobody waits for.
    func askAfterReadApart() {
        news { $0.readHandled = max($0.readHandled, $0.readApart) }
    }

    /// What the whole read with this number brought is handled, or won't be before the next read.
    func feedWasRead(_ number: Int) {
        news { $0.readHandled = max($0.readHandled, number) }
    }

    /// The next wallet can be another one, or have paid on another phone.
    func forget() {
        lock.withLock {
            reason = nil
            wasOpened = false
            isSettled = false
            lastUncertain = []
            lastOpen = []
            uncertainSince = [:]
            isRetryOwed = false
            isPaymentNew = false
            reports = [:]
            sparkPaid = []
            askedSparkPaid = []
            newsCount = 0
            newsAsked = 0
        }
    }

    private func news(_ change: (PaykitPaymentResumes) -> Void) {
        lock.withLock {
            change(self)
            return waking
        }?.yield()
    }

    /// Has Paykit ask by `resume`, one call at a time, until the task is cancelled. Begins once the wallet read its feed. Both
    /// answer with the wallet's payments, `resume` with those after it.
    func run(
        isNodeRunning: () -> Bool, payments: () async throws -> [PaymentEntry], resume: () async throws -> PaykitResumedPayments
    ) async {
        // What comes during a call needs only one more.
        let (wakes, waking) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        lock.withLock {
            self.waking = waking
            reason = wasOpened ? reason ?? .returned : .opened
            wasOpened = true
            isWithoutNode = false
            // Nothing handles any more what a feed read that ended before it could.
            readHandled = readsAnswered
        }
        waking.yield()
        var timer: Task<Void, Never>?
        defer {
            timer?.cancel()
            noteAsked { ($0.waking, $0.isAskingOwed) = (nil, false) }
        }
        var pause = Self.firstPause
        // The attempts still open when Paykit asked last, nil while that isn't known, as after an ask that failed before the wallet closed.
        var open: Set<String>? = lock.withLock { isRetryOwed } ? nil : []
        // Without the node nothing is learned, but until it asked Paykit refuses to pay an open payment's request again.
        if !isNodeRunning(), let entries = try? await payments(), entries.contains(where: \.isOpen) {
            await askWithoutNode(about: takeSparkPaid() ?? [], resume)
        }
        for await _ in wakes {
            // Spark can tell of a payment without the node.
            if !isNodeRunning(), let taken = takeSparkPaid() {
                await askWithoutNode(about: taken, resume)
            }
            while isNodeRunning(), let reason = await due(open: open, payments) {
                // Until it is known, so that a wallet that closes meanwhile asks when it opens again.
                lock.withLock { isSettled = false }
                guard !Task.isCancelled else { return }
                timer?.cancel()
                open = await ask(reason, isNodeRunning, resume)
                pause = reason == .stillOpen ? min(pause * 2, Self.longestPause) : Self.firstPause
                timer = open?.isEmpty == true ? nil : wake(after: pause)
            }
            // Looked at with the lock held, so that a node that starts meanwhile is noted after it.
            noteAsked { ($0.isAskingOwed, $0.isWithoutNode) = (false, !isNodeRunning()) }
        }
    }

    private func wake(after pause: Duration) -> Task<Void, Never> {
        Task { [sleep] in
            guard await (try? sleep(pause)) != nil, !Task.isCancelled else { return }
            news { $0.reason = $0.reason ?? .stillOpen }
        }
    }

    /// Has Paykit ask about what Spark can tell of, those `taken` among them.
    private func askWithoutNode(about taken: Set<String>, _ resume: () async throws -> PaykitResumedPayments) async {
        do {
            let resumed = try await resume()
            lock.withLock {
                // This isn't yet what a read has it ask, which needs the node.
                let since = uncertainSince
                noteUncertain(resumed, after: .ended)
                uncertainSince.merge(since.filter { resumed.uncertain.contains($0.key) }) { min($0, $1) }
            }
        } catch {
            // Asked again at the next wake, as Paykit didn't hear of them.
            lock.withLock { askedSparkPaid.subtract(taken) }
        }
    }

    private func ask(_ reason: Reason, _ isNodeRunning: () -> Bool, _ resume: () async throws -> PaykitResumedPayments) async -> Set<String>? {
        let startsBefore = LightningService.shared.nodeStarts
        let (callsBefore, readsBefore) = lock.withLock {
            // A read can have ended while the payments were looked at.
            isAskingOwed = isAskingOwed || uncertainSince.values.contains { readHandled > $0 }
            return (callsMade, readHandled)
        }
        Logger.info("Paykit asks how the payments ended: \(reason.rawValue)", context: "PaykitPaymentResumes")
        do {
            let resumed = try await resume()
            let open = resumed.open
            // The node can also have stopped and be back by now.
            let hadNode = isNodeRunning() && LightningService.shared.nodeStarts == startsBefore
            return lock.withLock {
                noteUncertain(resumed, after: reason)
                if hadNode {
                    isRetryOwed = false
                    isSettled = open?.isEmpty == true && callsRunning == 0 && callsMade == callsBefore
                    return open
                }
                // It stopped meanwhile, so this may have learned nothing.
                isRetryOwed = isRetryOwed || isAskingOwed
                self.reason = self.reason ?? reason
                return nil
            }
        } catch {
            Logger.warn("Paykit couldn't ask how the payments ended: \(PaykitWalletService.describe(error))", context: "PaykitPaymentResumes")
            let hadNode = isNodeRunning() && LightningService.shared.nodeStarts == startsBefore
            // What a read had it ask is made up for after the next one, whatever else did too.
            lock.withLock {
                uncertainSince = uncertainSince.mapValues { max($0, readsBefore) }
                isRetryOwed = isRetryOwed || isAskingOwed
                // As after an answer: a node that stopped meanwhile can be what failed it, and it is asked again as that one runs.
                if !hadNode {
                    self.reason = self.reason ?? reason
                }
            }
            return nil
        }
    }

    /// One that stays uncertain has it ask after one read only, as that holds the wallet. A pause that ends before the feed was read
    /// changes nothing about it. Called with the lock held.
    private func noteUncertain(_ resumed: PaykitResumedPayments, after reason: Reason) {
        uncertainSince = uncertainSince.filter { resumed.uncertain.contains($0.key) && $0.value == resumed.wholeReads }
        for attemptId in resumed.uncertain where !lastUncertain.contains(attemptId) || ![.read, .stillOpen].contains(reason) {
            uncertainSince[attemptId] = resumed.wholeReads
        }
        lastUncertain = resumed.uncertain
        lastOpen = resumed.open ?? sparkPaid
    }

    /// Why Paykit has to ask now, nil when nothing can have ended without it. While it makes a payment, which can take long, only what
    /// tells how another one ended has it ask.
    private func due(open: Set<String>?, _ payments: () async throws -> [PaymentEntry]) async -> Reason? {
        let news: (reason: Reason?, isPaymentNew: Bool, isPaying: Bool, reports: [String: PaykitMethodAttempt.State]) = lock.withLock {
            let isPaying = callsRunning > 0
            let ended = reports.filter { !attemptsRunning.contains($0.key) }
            guard !isPaying || reason == .undecided || !ended.isEmpty else { return (nil, false, isPaying, [:]) }
            defer {
                (reason, isPaymentNew) = (nil, isPaymentNew && isPaying)
                reports = reports.filter { ended[$0.key] == nil }
            }
            let isReadSince = uncertainSince.values.contains { readHandled > $0 }
            isAskingOwed = isReadSince || reason?.waitsForPayments == true
            return (reason ?? (isReadSince ? .read : nil), isPaymentNew, isPaying, ended)
        }
        switch news.reason {
        case .opened, .undecided, .ended, .read:
            return news.reason
        case .returned:
            if !lock.withLock({ isSettled }) {
                return .returned
            }
            Logger.info("No payment can have ended since Paykit asked last", context: "PaykitPaymentResumes")
        case .stillOpen where open == nil:
            return .stillOpen
        case .stillOpen, nil:
            break
        }
        guard news.reason == .stillOpen || news.isPaymentNew || !news.reports.isEmpty else { return nil }
        guard let entries = try? await payments() else { return news.reason ?? .ended }
        // Paykit can also have begun a payment without asking the payment method about it. One it makes now is open as well.
        let hasEnded = entries.contains {
            news.reports[$0.attemptId].map($0.isBehind) == true || !news.isPaying && $0.isOpen && open?.contains($0.attemptId) != true
        }
        if hasEnded {
            return .ended
        }
        return news.reason == .stillOpen && entries.contains(where: \.isOpen) ? .stillOpen : nil
    }
}

extension PaymentEntry {
    /// Whether Paykit still has to learn how the payment ended, or to finish what follows from it.
    var isOpen: Bool {
        stage != .finished && stage != .abandoned
    }

    /// Whether Paykit lacks the `result` that the payment method knows, also of one paid after all that failed for Paykit.
    func isBehind(_ result: PaykitMethodAttempt.State) -> Bool {
        isOpen || result == .paid && !paidByMethod
    }
}
