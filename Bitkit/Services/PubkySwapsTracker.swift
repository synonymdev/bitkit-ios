import BitkitCore
import Foundation

/// The hold payment of a swap: its hash, and, for a swap this app paid, its invoice, which the channel-free rail is
/// asked about. A restored swap has only the hash bitkit-core reports, as restore adopts only swaps the node paid.
struct PubkySwapHoldPayment: Codable, Equatable {
    let paymentHash: String
    let invoice: String?
}

/// What an advance of a swap returned: its state, and the hash of its hold invoice once bitkit-core reports it.
struct PubkySwapAdvance: Equatable {
    let state: PubkySwapRouteState
    var paymentHash: String?
}

/// The swaps committed or restored whose claim has not confirmed, with the hold payment of each committed one, kept
/// across launches so each start resumes them. A wipe clears it with the rest of the app's defaults.
struct UnfinishedPubkySwapsStore {
    static let swapIdsKey = "unfinishedPubkySwaps"
    static let holdPaymentsKey = "pubkySwapHoldPayments"

    var defaults: UserDefaults = .standard

    var swapIds: [String] {
        defaults.stringArray(forKey: Self.swapIdsKey) ?? []
    }

    func track(_ ids: [String]) {
        var tracked = swapIds
        for id in ids where !tracked.contains(id) {
            tracked.append(id)
        }
        defaults.set(tracked, forKey: Self.swapIdsKey)
    }

    func untrack(_ id: String) {
        defaults.set(swapIds.filter { $0 != id }, forKey: Self.swapIdsKey)
        var payments = holdPayments
        payments[id] = nil
        save(payments)
    }

    func holdPayment(for id: String) -> PubkySwapHoldPayment? {
        holdPayments[id]
    }

    func setHoldPayment(_ payment: PubkySwapHoldPayment, for id: String) {
        var payments = holdPayments
        payments[id] = payment
        save(payments)
    }

    func clear() {
        defaults.removeObject(forKey: Self.swapIdsKey)
        defaults.removeObject(forKey: Self.holdPaymentsKey)
    }

    private var holdPayments: [String: PubkySwapHoldPayment] {
        guard let data = defaults.data(forKey: Self.holdPaymentsKey) else { return [:] }
        return (try? JSONDecoder().decode([String: PubkySwapHoldPayment].self, from: data)) ?? [:]
    }

    private func save(_ payments: [String: PubkySwapHoldPayment]) {
        guard let data = try? JSONEncoder().encode(payments) else { return }
        defaults.set(data, forKey: Self.holdPaymentsKey)
    }
}

/// Keeps each committed or restored swap advancing until its claim confirms or it fails, also after a restart: the
/// provider settles the hold invoice once it sees the claim, so a claim that never confirms could leave the contact
/// unpaid.
actor PubkySwapsTracker {
    typealias Advance = @Sendable (_ swapId: String) async throws -> PubkySwapAdvance
    typealias HoldPaymentCheck = @Sendable (PubkySwapHoldPayment) async -> Bool

    static let shared = PubkySwapsTracker(
        advance: { try await PubkySwapsRouteService.advance(swapId: $0) },
        isHoldPaymentFailed: { await PubkySwapsRouteService.isHoldPaymentFailed($0) }
    )

    private let store: UnfinishedPubkySwapsStore
    private let advance: Advance
    private let isHoldPaymentFailed: HoldPaymentCheck
    private let claimPollInterval: Duration
    private let confirmationPollInterval: Duration

    /// Swaps a caller awaits the claim of, which no resume advances beside it.
    private var claiming: Set<String> = []
    /// The loop advancing each swap in the background, one per swap.
    private var advancing: [String: Task<Void, Never>] = [:]
    /// The sleep each background loop is in between two advances, which a node start cuts short.
    private var sleeps: [String: Task<Void, Never>] = [:]
    /// Background loops a node start found mid-advance, which advance again without sleeping.
    private var advanceAgain: Set<String> = []
    /// Swaps this session committed, which the send flow drives, so a restore listing them leaves them alone.
    private var committed: Set<String> = []
    /// Swaps whose hold payment failed this session, which nothing advances again.
    private var dropped: Set<String> = []
    /// Counts wipes, so a claim wait started for a wiped wallet ends at its next step and its result advances nothing.
    private var generation = 0

    init(
        store: UnfinishedPubkySwapsStore = UnfinishedPubkySwapsStore(),
        advance: @escaping Advance,
        isHoldPaymentFailed: @escaping HoldPaymentCheck,
        claimPollInterval: Duration = .seconds(2),
        confirmationPollInterval: Duration = .seconds(30)
    ) {
        self.store = store
        self.advance = advance
        self.isHoldPaymentFailed = isHoldPaymentFailed
        self.claimPollInterval = claimPollInterval
        self.confirmationPollInterval = confirmationPollInterval
    }

    var unfinishedSwapIds: [String] {
        store.swapIds
    }

    func isAdvancing(_ swapId: String) -> Bool {
        advancing[swapId] != nil
    }

    func didCommit(_ swapId: String) {
        committed.insert(swapId)
        store.track([swapId])
    }

    /// Recorded before the hold payment goes out, so a hold failing at any point stops the swap, also after a restart.
    func watchHold(_ payment: PubkySwapHoldPayment, swapId: String) {
        store.setHoldPayment(payment, for: swapId)
    }

    /// Records the hash bitkit-core reports for a tracked swap with no hold payment on record, as one a restore found,
    /// so its hold payment failing stops it too. A hold payment the app recorded keeps its invoice. Returns the hold
    /// payment this call recorded, if any.
    private func recordHold(of swapId: String, paymentHash: String) -> PubkySwapHoldPayment? {
        guard !paymentHash.isEmpty, store.holdPayment(for: swapId) == nil, store.swapIds.contains(swapId) else { return nil }
        let hold = PubkySwapHoldPayment(paymentHash: paymentHash, invoice: nil)
        store.setHoldPayment(hold, for: swapId)
        return hold
    }

    /// Takes up the swaps a restore found. A swap committed or dropped this session is the send flow's, so the known
    /// swaps returned leave it out.
    func adoptRestored(restored: [String], known: [String]) -> (restored: [String], known: [String]) {
        let known = known.filter { !committed.contains($0) && !dropped.contains($0) }
        store.track(restored + known)
        return (restored, known)
    }

    /// Advances each swap a closed app left unfinished until its claim confirms or it fails. A swap already advancing
    /// advances again now: a node start may bring Electrum back, and its loop may be backing off for up to 32 minutes.
    func resume() {
        for swapId in store.swapIds where !claiming.contains(swapId) {
            if advancing[swapId] != nil {
                wake(swapId)
            } else {
                advanceInBackground(swapId)
            }
        }
    }

    /// Cuts the loop's sleep short. A loop mid-advance is left to finish, as a second advance beside it would overlap,
    /// and advances again once it does, since that advance began before the node start.
    private func wake(_ swapId: String) {
        if let sleep = sleeps.removeValue(forKey: swapId) {
            sleep.cancel()
        } else {
            advanceAgain.insert(swapId)
        }
    }

    /// Stops a swap whose hold payment failed or never went out: the provider never funds it, so advancing it would
    /// only poll until bitkit-core gives up.
    func drop(_ swapId: String) {
        dropped.insert(swapId)
        advancing.removeValue(forKey: swapId)?.cancel()
        advanceAgain.remove(swapId)
        store.untrack(swapId)
    }

    /// Stops the wiped wallet's swaps, so a wallet restored next starts from nothing. A claim wait still running ends at
    /// its next step, without advancing its swap in the background.
    func resetForWipe() {
        generation += 1
        advancing.values.forEach { $0.cancel() }
        advancing.removeAll()
        sleeps.removeAll()
        advanceAgain.removeAll()
        claiming.removeAll()
        committed.removeAll()
        dropped.removeAll()
        store.clear()
    }

    /// Advances the swap until bitkit-core broadcasts the claim, returning the claim txid, then keeps advancing it in the
    /// background until the claim confirms. A wait that runs out, or a caller that stops waiting, leaves it advancing in
    /// the background too, as the provider may still settle the hold payment.
    func awaitClaim(swapId: String, timeout: TimeInterval) async throws -> String {
        guard !dropped.contains(swapId) else { throw PubkySwapClaimError.holdFailed }
        let started = generation
        claiming.insert(swapId)
        defer { claiming.remove(swapId) }
        do {
            let txid = try await pollClaim(
                swapId: swapId, generation: started, interval: claimPollInterval, timeout: timeout, untilConfirmed: false
            )
            advanceInBackground(swapId)
            return txid
        } catch let PubkySwapClaimError.timedOut(lastFailure) {
            advanceInBackground(swapId)
            throw PubkySwapClaimError.timedOut(lastFailure)
        } catch is CancellationError {
            // A swap of a wallet wiped since the wait began is no one's to advance.
            if generation == started {
                advanceInBackground(swapId)
            }
            throw CancellationError()
        } catch {
            if case PubkySwapClaimError.holdFailed = error {
                dropped.insert(swapId)
            }
            store.untrack(swapId)
            throw error
        }
    }

    private func advanceInBackground(_ swapId: String) {
        guard advancing[swapId] == nil, !dropped.contains(swapId) else { return }
        let started = generation
        advancing[swapId] = Task { await self.awaitConfirmation(swapId, generation: started) }
    }

    private func awaitConfirmation(_ swapId: String, generation started: Int) async {
        do {
            let txid = try await pollClaim(
                swapId: swapId, generation: started, interval: confirmationPollInterval, timeout: nil, untilConfirmed: true
            )
            Logger.info("Confirmed Pubky Swaps claim \(txid) for \(swapId)", context: "PubkySwapsRoute")
        } catch is CancellationError {
            return
        } catch {
            if case PubkySwapClaimError.holdFailed = error {
                dropped.insert(swapId)
            }
            Logger.warn("Failed to confirm Pubky Swaps claim for \(swapId): \(error)", context: "PubkySwapsRoute")
        }
        // A drop or a wipe that cancelled this loop already removed it.
        guard !Task.isCancelled else { return }
        advancing[swapId] = nil
        advanceAgain.remove(swapId)
        store.untrack(swapId)
    }

    /// Ends work started for a wallet wiped since, as a wipe can land while it awaits.
    private func checkNotWiped(since started: Int) throws {
        guard generation == started else { throw CancellationError() }
    }

    private func pollClaim(
        swapId: String,
        generation started: Int,
        interval: Duration,
        timeout: TimeInterval?,
        untilConfirmed: Bool
    ) async throws -> String {
        let deadline = timeout.map { Date().addingTimeInterval($0) }
        var lastFailure: Error = AppError(message: "Swap \(swapId) not claimed yet", debugMessage: nil)
        var consecutiveFailures = 0
        // The send flow watches the hold payment of a swap it committed, so its claim wait leaves the hold to it. Every
        // other wait checks the hold before each advance: an earlier check may have found it pending, or the rail not
        // yet synced.
        let checksHold = untilConfirmed || !committed.contains(swapId)
        while true {
            try Task.checkCancellation()
            try checkNotWiped(since: started)
            if checksHold, let hold = store.holdPayment(for: swapId) {
                let holdFailed = await isHoldPaymentFailed(hold)
                try checkNotWiped(since: started)
                if holdFailed {
                    throw PubkySwapClaimError.holdFailed
                }
            }
            // A swap whose hold failed, also while the app was closed or over Spark, is never funded. This comes after
            // the check above, so a drop that lands while it awaits still stops the swap here.
            if dropped.contains(swapId) {
                throw PubkySwapClaimError.holdFailed
            }
            var advanced: PubkySwapAdvance?
            var advanceFailure: Error?
            do {
                advanced = try await advance(swapId)
            } catch {
                advanceFailure = error
            }
            try checkNotWiped(since: started)
            let newHold = advanced?.paymentHash.flatMap { recordHold(of: swapId, paymentHash: $0) }
            let state = advanced?.state
            if let advanceFailure {
                // A swap bitkit-core has no record of, as one carried over by a backup, never advances.
                if PubkySwapsRouteService.isUnknownSwap(advanceFailure) {
                    throw advanceFailure
                }
                // A failed advance, such as a transient Electrum error, is retried: the swap is already funded.
                Logger.warn("Failed to advance Pubky Swaps route \(swapId): \(advanceFailure)", context: "PubkySwapsRoute")
                lastFailure = advanceFailure
                consecutiveFailures += 1
            } else {
                consecutiveFailures = 0
            }
            switch state {
            case let .claimed(txid)?:
                return txid
            case let .claimBroadcast(txid)? where !untilConfirmed:
                return txid
            case let .failed(reason)?:
                throw PubkySwapClaimError.failed(reason)
            case let state?:
                Logger.debug("Pubky Swaps route \(swapId): \(state)", context: "PubkySwapsRoute")
                lastFailure = AppError(message: "Swap \(swapId) not claimed yet", debugMessage: "\(state)")
            case nil:
                break
            }
            // A hold payment just recorded may have failed already, so it is checked now rather than after the pause.
            if checksHold, let newHold {
                let holdFailed = await isHoldPaymentFailed(newHold)
                try checkNotWiped(since: started)
                if holdFailed {
                    throw PubkySwapClaimError.holdFailed
                }
            }
            if let deadline, Date() >= deadline {
                throw PubkySwapClaimError.timedOut(lastFailure)
            }
            let pause = interval * Self.backoff(afterFailures: consecutiveFailures, untilConfirmed: untilConfirmed)
            if untilConfirmed {
                try await sleepInBackground(swapId, for: pause)
            } else {
                try await Task.sleep(for: pause)
            }
        }
    }

    /// Sleeps between two advances of the background loop, ending early at a node start (`wake`), or not at all if one
    /// came during the advance. A drop or a wipe that cancels the loop ends the sleep too.
    private func sleepInBackground(_ swapId: String, for pause: Duration) async throws {
        guard advanceAgain.remove(swapId) == nil else { return }
        let sleep = Task { _ = try? await Task.sleep(for: pause) }
        sleeps[swapId] = sleep
        await withTaskCancellationHandler {
            await sleep.value
        } onCancel: {
            sleep.cancel()
        }
        if sleeps[swapId] == sleep {
            sleeps[swapId] = nil
        }
        try Task.checkCancellation()
    }

    /// The background loop waits twice as long after each advance that failed in a row, as against an Electrum server
    /// that stays unreachable, up to 64 intervals (32 minutes at 30 seconds). A claim wait keeps its interval.
    static func backoff(afterFailures failures: Int, untilConfirmed: Bool) -> Int {
        untilConfirmed ? 1 << min(failures, 6) : 1
    }
}
