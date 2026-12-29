import BitkitCore
import Foundation
import Paykit

/// A sign-in through Pubky Ring as the keychain keeps it until it ends, so a return to a relaunched Bitkit goes on with it.
/// The link and the secrets let whoever has them take the approval: they are never logged.
struct PaykitRingSignInState: Codable, Equatable {
    enum Step: Codable, Equatable {
        case waiting
        /// The homeserver session Ring granted. The relay hands it out once, so it is saved before anything else.
        case granted(session: String)
        /// The wallet accepted Ring's approval, which no longer depends on the relay.
        case accepted(session: String, receipt: Receipt)
        /// The wallet is enrolled; only the relay still holds the approval.
        case acknowledging(Receipt)
    }

    struct Receipt: Codable, Equatable {
        var progress: Data
        var retryAtMs: UInt64?
    }

    let pubky: String
    let reference: Data
    let appId: Data
    let returnNonce: String
    /// When Ring last opened with the link.
    var openedAt: Date
    let capabilities: String
    let clientKey: Data
    let clientSecretKey: String
    let authSecret: Data
    let link: String
    var step: Step = .waiting
    /// Asked for a pubky made in Bitkit, which Ring manages.
    var isOfOwnPubky: Bool?

    /// The session of a sign-in that didn't enroll the wallet yet.
    var unusedSession: String? {
        switch step {
        case .waiting, .acknowledging: nil
        case let .granted(session), let .accepted(session, _): session
        }
    }
}

/// The calls a sign-in makes, replaceable in tests. None of them signs for the pubky: Ring does.
struct PaykitRingSignInCalls {
    var begin: (_ reference: Data) async throws -> (appId: Data, capabilities: String)
    var prepare: (_ reference: Data, _ grant: PubkyGrantAuthRequest) async throws -> Data
    var accept: (_ reference: Data, _ pubky: String, _ claim: Data) async throws -> Void
    /// Whether the wallet's store may be replaced by one of `pubky`: this phone has no identity yet, or has this one.
    var mayTakeWallet: (_ pubky: String) throws -> Bool
    /// Whether the homeserver still takes the session Ring granted with its approval of the app. Throws when that isn't known.
    var isStanding: (_ session: String, _ appId: Data) async throws -> Bool
    /// Keeps that Ring took back Bitkit's access to `pubky`, where this phone had one.
    var keepEnd: (_ pubky: String) async throws -> Void
    /// Whether the wallet's store is already the one the sign-in enrolled, for this session.
    var isInstalled: (PaykitRingSignInState, _ session: String) throws -> Bool
    /// Installs the accepted enrollment in the sign-in's own store, and fails when that one is gone.
    var install: (PaykitRingSignInState, _ session: String) async throws -> Void
    /// Closes the wallet, then calls `then` before anything can open it again.
    var closeWallet: (_ then: @escaping @Sendable () throws -> Void) async throws -> Void
    /// Makes the store of the app the marker names the wallet's, if that is still to come.
    var adoptStore: () throws -> Void
    /// Deletes what a sign-in that didn't enroll left in its own store. One the marker's app still waits for moves in instead, and stays
    /// where it is when that fails.
    var discardStore: () throws -> Void
    var startGrant: (_ capabilities: String, _ clientSecretKey: String?, _ authSecret: Data?) async throws -> PubkyGrantAuthRequest
    var awaitGrant: (_ requestId: String, _ seconds: UInt64) async throws -> PubkyGrantSession
    var cancelGrant: (_ requestId: String) async -> Void
    var revoke: (_ session: String) async throws -> Void
    var link: (_ grantUrl: String, _ signedRequest: Data) throws -> String
    var awaitApproval: (_ link: String, _ seconds: UInt32) async throws -> DispatchApproval?
    var acknowledge: (_ link: String, _ receipt: DispatchApprovalReceipt) async throws -> DispatchAcknowledgment
    var openRing: (URL) async -> Bool
    var loadState: () throws -> PaykitRingSignInState?
    var saveState: (PaykitRingSignInState) throws -> Void
    var deleteState: () throws -> Void
    var saveEnrollment: (PaykitEnrollmentState) throws -> Void
    var random: (Int) throws -> Data = PaykitEnrollmentState.secureRandom
    var now: () -> Date = Date.init
    var sleep: (Duration) async -> Void = { try? await Task.sleep(for: $0) }
    /// Whether `pubky` is the one made in Bitkit. Throws where the own key can't be read, which isn't the same as no.
    var isOwnPubky: (String) throws -> Bool = { pubky in
        let own = try Keychain.loadString(key: .pubkySecretKey)
        return PubkyProfileManager.isOwnPubky(pubky, storedKey: { own })
    }

    /// The enrollment marker.
    var loadMarker: () throws -> PaykitEnrollmentState? = { try KeychainPaykitEnrollmentStateStore().load() }
    /// Whether Ring shares the key of `pubky`, so it isn't one Ring only refers to. Throws where Ring's records can't be read.
    var isRingsPubky: (String) throws -> Bool = { pubky in
        try SharedPubkyKeychain.readRingIdentities().contains { PubkyPublicKeyFormat.matches($0, pubky) }
    }

    /// Whether the user's tap to have Bitkit manage its pubky is under way.
    var isTakingOver: () -> Bool = { PaykitManageHere.current != nil }
}

/// Signs in with a pubky Pubky Ring manages: Ring approves Bitkit's enrollment and grants its homeserver session, and Bitkit
/// never signs for that pubky. One sign-in runs at a time, and one for another pubky ends the one before.
actor PaykitRingSignIn {
    enum Ending: Equatable {
        case signedIn, cancelled, failed
    }

    /// Why it failed is in the log: the user can only try again.
    struct Failed: LocalizedError {
        var errorDescription: String? {
            t("other__try_again")
        }
    }

    private struct Refused: Error {}
    /// Nobody said whether Ring's approval still stands.
    private struct Unanswered: Error {}

    /// How long Ring can still send an approval it keeps.
    private static let lifetime: TimeInterval = 60 * 60
    /// How long the relay keeps what Ring sent.
    private static let relayLifetime: TimeInterval = 5 * 60
    /// How long to look for an approval Ring says it sent.
    private static let sentLimit: TimeInterval = 60
    private static let lookSeconds: UInt64 = 2
    private static let longestPause = 15
    private static let context = "PaykitRingSignIn"

    private let calls: PaykitRingSignInCalls
    private var attempt: PaykitOpenAttempt?
    private var run: Task<Ending, Never>?
    /// The run `pause` left, until it is known to be over: it may still save a grant, which the relay hands out once.
    private var left: Task<Ending, Never>?
    /// The screen that waits for the run; nil when none does.
    private var visit: PaykitOpenAttempt?
    private var acknowledging: Task<Void, Never>?
    private var requestId: String?
    /// Counts the sign-ins started, so an end that waited leaves the store of a later one alone.
    private var starts = 0
    /// Counts the calls of `signIn` and `stop`, so a sign-in still waiting for an earlier one to end neither starts after a
    /// sign-out nor ends a later one.
    private var turns = 0
    /// The last return from Ring no look has followed yet.
    private var returned: PaykitRingReturn?

    init(calls: PaykitRingSignInCalls) {
        self.calls = calls
    }

    /// Whether a sign-in for `pubky` still waits for Ring or for Bitkit to go on with it.
    func isOpen(for pubky: String) -> Bool {
        (try? openState(for: pubky)) != nil
    }

    /// Whether Ring approved Bitkit for `pubky` and the wallet isn't installed yet. Throws when that can't be read.
    func isApproved(for pubky: String) async throws -> Bool {
        guard let state = try calls.loadState(), PubkyPublicKeyFormat.matches(state.pubky, pubky) else { return false }
        return state.unusedSession != nil
    }

    /// Asks Ring to approve Bitkit for `pubky` and waits for the answer. A sign-in for it that is still open goes on, and
    /// Ring opens with the same link again unless it answered already. `pause` can only end a wait that runs, so a `visit`
    /// that ended before starts none. `mayAsk` is set where nobody tapped, and says right before Ring opens whether it still may.
    func signIn(
        pubky: String, visit: PaykitOpenAttempt = PaykitOpenAttempt(), isOfOwnPubky: Bool = false,
        mayAsk: (@MainActor @Sendable () -> Bool)? = nil
    ) async -> Ending {
        guard PubkyPublicKeyFormat.normalized(pubky) != nil else {
            return .failed
        }
        // A pubky made in Bitkit that a sign-out took meanwhile is not to be linked from Ring.
        guard visit.isCurrent else { return .cancelled }
        if isOfOwnPubky {
            // While the own key can't be read, nothing that is saved ends for a new request.
            guard let isOwn = try? calls.isOwnPubky(pubky) else { return .failed }
            guard isOwn else { return .cancelled }
        }
        turns += 1
        let turn = turns
        repeat {
            await pause()
            guard visit.isCurrent, turns == turn else { return .cancelled }
        } while run != nil
        let open: PaykitRingSignInState?
        do {
            open = try openState(for: pubky)
        } catch {
            // It may hold Ring's approval, so it doesn't end for a new request.
            return .failed
        }
        if let open {
            guard !mayStillGetGrant(open) else { return .failed }
            self.visit = visit
            return await start { attempt in try await self.reopen(open, attempt: attempt, mayAsk: mayAsk) }
        }
        repeat {
            await end()
            guard visit.isCurrent, turns == turn else { return .cancelled }
        } while run != nil
        self.visit = visit
        return await start { attempt in
            try await self.request(pubky: pubky, isOfOwnPubky: isOfOwnPubky, attempt: attempt, mayAsk: mayAsk)
        }
    }

    /// Opens Ring again for the request that `signIn` waits with for `pubky`. It makes no new one and ends none.
    func reopenRing(for pubky: String) async throws {
        guard run != nil, let state = try? openState(for: pubky), case .waiting = state.step,
              let url = PaykitRingLink.request(authUrl: state.link, pubky: state.pubky, nonce: state.returnNonce)
        else { return }
        guard await calls.openRing(url) else { throw Failed() }
    }

    /// Goes on with a sign-in an earlier launch, a wait the user left or a failure Ring may still turn around left open. Nil
    /// when there is none, when it is running already, when it is left again before it ended, or when this phone has another
    /// identity by now, which ends it.
    func resume() async -> (pubky: String, ending: Ending)? {
        guard run == nil else { return nil }
        let turn = turns
        await waitForLeft()
        guard run == nil, turns == turn, let state = loadState(), !mayStillGetGrant(state) else { return nil }
        if case let .acknowledging(receipt) = state.step {
            acknowledge(state, receipt, attempt: currentAttempt())
            return nil
        }
        if let mayTake = try? mayTakeWallet(state), !mayTake {
            await end()
            return nil
        }
        visit = nil
        let attempt = currentAttempt()
        let ending = await start { _ in state }
        guard ending == .signedIn || attempt.isCurrent else { return nil }
        return (state.pubky, ending)
    }

    /// Moves in the store of the app `marker` names, where that is still to come, as after Bitkit was closed in between. False while a
    /// sign-in under way does it, which then starts the wallet too.
    func bringStore(of marker: PaykitEnrollmentState, attempt: PaykitOpenAttempt) throws -> Bool {
        guard marker.awaitsStore == true else { return true }
        guard run == nil, left == nil else { return false }
        try attempt.write { try calls.adoptStore() }
        return true
    }

    /// Takes note of a return from Ring, and reports whether it is the open sign-in's.
    @discardableResult
    func receive(_ url: URL) -> Bool {
        guard let state = loadState(), let returned = PaykitRingReturn(url, nonce: state.returnNonce) else { return false }
        switch state.step {
        case .waiting: self.returned = returned
        // Ring's answer is in already, so the sign-in goes on whatever the link says.
        case .granted, .accepted: break
        case .acknowledging: return false
        }
        return true
    }

    /// Ends the wait, as when the user leaves the screen, and keeps what the sign-in saved, so it can go on later.
    func pause() async {
        guard let run else {
            await waitForLeft()
            return
        }
        endAttempt()
        let requestId = requestId
        self.run = nil
        self.requestId = nil
        left = run
        await waitForLeft(cancelling: requestId)
    }

    /// Ends the wait of the screen the user left. A newer one's goes on.
    func pause(_ visit: PaykitOpenAttempt) async {
        guard self.visit === visit else { return }
        await pause()
    }

    /// Ends the sign-in for good, as for a sign-out or a wipe: nothing it does from now on is saved, and a session it holds but
    /// doesn't use is signed out, for at most `signOutDeadline`.
    func stop() async {
        turns += 1
        await end()
    }

    /// Ends a sign-in that still names `appId`, which Ring removed since: going on with it would count as a new approval and
    /// open the removed app again.
    func end(appId: Data) async {
        guard loadState()?.appId == appId else { return }
        await stop()
    }

    // MARK: - Run

    private func waitForLeft(cancelling requestId: String? = nil) async {
        guard let left else { return }
        let calls = calls
        let ending = await withDeadline(PubkySessionService.signOutDeadline()) {
            if let requestId {
                await calls.cancelGrant(requestId)
            }
            return await left.value
        }
        if ending != nil, self.left == left {
            self.left = nil
        }
    }

    /// Whether the run the user left is still taking the grant `state` waits for. Another one would look for it in vain, and
    /// end the sign-in the grant is saved in.
    private func mayStillGetGrant(_ state: PaykitRingSignInState) -> Bool {
        left != nil && state.step == .waiting
    }

    /// What `stop` does, also for a new sign-in.
    private func end() async {
        endAttempt()
        let starts = starts
        let (run, left, acknowledging, requestId, state) = (run, left, acknowledging, requestId, loadState())
        self.run = nil
        // Without the saved sign-in it can't save its grant any more, but it may still write into the sign-in's store.
        self.left = nil
        self.acknowledging = nil
        self.requestId = nil
        acknowledging?.cancel()
        let (calls, unusedSession) = (calls, unusedSession(of: state))
        deleteState()
        if run != nil || left != nil || acknowledging != nil || requestId != nil || state != nil {
            _ = await withDeadline(PubkySessionService.signOutDeadline()) {
                async let cancelled: Void = {
                    if let requestId {
                        await calls.cancelGrant(requestId)
                    }
                }()
                async let revoked: Void = {
                    if let unusedSession {
                        await Self.revoke(unusedSession, calls)
                    }
                }()
                _ = await (cancelled, revoked, run?.value, left?.value, acknowledging?.value)
            }
        }
        if self.starts == starts {
            // Once more, where it couldn't be deleted before the wait.
            if let state, loadState()?.reference == state.reference {
                deleteState()
            }
            discardStore()
        }
    }

    private func endAttempt() {
        attempt?.end()
        attempt = nil
        returned = nil
    }

    private func currentAttempt() -> PaykitOpenAttempt {
        let current = attempt ?? PaykitOpenAttempt()
        attempt = current
        return current
    }

    private func start(_ state: @escaping (PaykitOpenAttempt) async throws -> PaykitRingSignInState?) async -> Ending {
        starts += 1
        let attempt = currentAttempt()
        let task = Task {
            do {
                guard let state = try await state(attempt) else { return Ending.failed }
                return try await finish(state, attempt: attempt)
            } catch {
                return await fail(error, attempt: attempt)
            }
        }
        run = task
        let ending = await task.value
        if run == task {
            run = nil
        }
        return ending
    }

    /// Saves the request before Ring opens. Core stops listening meanwhile: it takes the grant off the relay, and iOS may end
    /// Bitkit while Ring is in front. Paykit names what the app asks the homeserver for. Nil when Ring didn't open.
    private func request(
        pubky: String, isOfOwnPubky: Bool, attempt: PaykitOpenAttempt, mayAsk: (@MainActor @Sendable () -> Bool)?
    ) async throws -> PaykitRingSignInState? {
        try attempt.check()
        try calls.discardStore()
        let reference = try calls.random(16)
        let app = try await calls.begin(reference)
        try attempt.check()
        let grant = try await calls.startGrant(app.capabilities, nil, nil)
        await calls.cancelGrant(grant.requestId)
        try attempt.check()
        let signedRequest = try await calls.prepare(reference, grant)
        let state = try PaykitRingSignInState(
            pubky: pubky, reference: reference, appId: app.appId, returnNonce: calls.random(16).hex, openedAt: calls.now(),
            capabilities: grant.capabilities, clientKey: grant.clientKey, clientSecretKey: grant.clientSecretKey,
            authSecret: grant.authSecret, link: calls.link(grant.authUrl, signedRequest),
            isOfOwnPubky: isOfOwnPubky ? true : nil
        )
        guard !isLeftBehind(state) else { throw CancellationError() }
        return try await openRing(with: state, attempt: attempt, mayAsk: mayAsk)
    }

    /// The saved sign-in for `pubky`, unless it only has the relay to clear or Ring's time to answer is over. Throws as `savedState`.
    private func openState(for pubky: String) throws -> PaykitRingSignInState? {
        guard let state = try savedState(), PubkyPublicKeyFormat.matches(state.pubky, pubky), !isLeftBehind(state) else { return nil }
        switch state.step {
        case .waiting: return calls.now() < state.openedAt.addingTimeInterval(Self.lifetime) ? state : nil
        case .granted, .accepted: return state
        case .acknowledging: return nil
        }
    }

    /// Whether the pubky made in Bitkit that the sign-in was asked for is gone, as after a sign-out cut short. Going on with it would
    /// link that pubky from Ring. A key that can't be read doesn't say that it is gone.
    private func isLeftBehind(_ state: PaykitRingSignInState) -> Bool {
        state.isOfOwnPubky == true && (try? calls.isOwnPubky(state.pubky)) == false
    }

    private func mayTakeWallet(_ state: PaykitRingSignInState) throws -> Bool {
        try Self.mayTakeWallet(state, calls)
    }

    /// Ring was asked to approve a pubky made in Bitkit because it signs for it, which a restart can leave nothing else to say. So
    /// that one may take the wallet while its key is here and Ring still shares it.
    private static func mayTakeWallet(_ state: PaykitRingSignInState, _ calls: PaykitRingSignInCalls) throws -> Bool {
        if state.isOfOwnPubky == true {
            // None while the user has Bitkit sign for the pubky, whose app isn't in the marker until that is over.
            guard try calls.isOwnPubky(state.pubky), !calls.isTakingOver() else { return false }
            // An app Bitkit signs for itself by now stays.
            if let marker = try calls.loadMarker(), PubkyPublicKeyFormat.matches(marker.identity, state.pubky),
               let appId = marker.appId, appId != state.appId, marker.isSignedElsewhere != true
            {
                return false
            }
            if try calls.isRingsPubky(state.pubky) {
                return true
            }
        }
        return try calls.mayTakeWallet(state.pubky)
    }

    private func reopen(
        _ saved: PaykitRingSignInState, attempt: PaykitOpenAttempt, mayAsk: (@MainActor @Sendable () -> Bool)?
    ) async throws -> PaykitRingSignInState? {
        guard case .waiting = saved.step else { return saved }
        var state = saved
        state.openedAt = calls.now()
        return try await openRing(with: state, attempt: attempt, mayAsk: mayAsk)
    }

    private func openRing(
        with state: PaykitRingSignInState, attempt: PaykitOpenAttempt, mayAsk: (@MainActor @Sendable () -> Bool)?
    ) async throws -> PaykitRingSignInState? {
        guard let url = PaykitRingLink.request(authUrl: state.link, pubky: state.pubky, nonce: state.returnNonce) else { throw Refused() }
        guard await mayAsk?() ?? true else { throw CancellationError() }
        try attempt.write { try calls.saveState(state) }
        // A return that came while nobody waited says nothing about this try.
        returned = nil
        guard await calls.openRing(url) else {
            Logger.warn("Pubky Ring did not open", context: Self.context)
            discard(attempt)
            return nil
        }
        return state
    }

    /// Each step is saved before the next, and running one again changes nothing, so this goes on wherever a launch ended.
    private func finish(_ saved: PaykitRingSignInState, attempt: PaykitOpenAttempt) async throws -> Ending {
        var state = saved
        if case .waiting = state.step {
            switch try await waitForGrant(state, attempt: attempt) {
            case let .granted(session):
                let isExpected = PubkyPublicKeyFormat.matches(session.publicKey, state.pubky)
                    && Self.isExpected(session.capabilities, asked: state.capabilities) && session.clientId == PubkySessionService.clientID
                state.step = .granted(session: session.sessionSecret)
                guard saveGrant(state, isExpected: isExpected) else {
                    await Self.revoke(session.sessionSecret, calls)
                    try attempt.check()
                    throw Refused()
                }
                try attempt.check()
            case let .ended(ending, canStillSucceed):
                if !canStillSucceed {
                    discard(attempt)
                }
                // Before too: by now the open request may be a later sign-in's.
                try attempt.check()
                await endRequest()
                try attempt.check()
                return ending
            }
        }
        if let session = state.unusedSession, try !calls.isInstalled(state, session) {
            try await checkApproval(state, session, attempt: attempt)
        }
        if case let .granted(session) = state.step {
            guard let approval = try await waitForApproval(state, attempt: attempt) else { throw Refused() }
            try await calls.accept(state.reference, state.pubky, approval.claim)
            state.step = .accepted(session: session, receipt: .init(approval.receipt))
            try save(state, attempt)
        }
        if case let .accepted(session, receipt) = state.step {
            guard try mayTakeWallet(state) else { throw Refused() }
            let isInstalled = try calls.isInstalled(state, session)
            state.step = .acknowledging(receipt)
            if isInstalled {
                try save(state, attempt)
            } else {
                try await install(state, session, attempt: attempt)
            }
            try attempt.check()
        }
        if case let .acknowledging(receipt) = state.step {
            acknowledge(state, receipt, attempt: attempt)
        }
        return .signedIn
    }

    /// Asks the homeserver before Ring's approval is used: while it waited for Bitkit, the user can have taken it back in Ring. That ended
    /// Bitkit's access to the pubky, and with it this sign-in. Without an answer the approval waits on.
    private func checkApproval(_ state: PaykitRingSignInState, _ session: String, attempt: PaykitOpenAttempt) async throws {
        let isStanding: Bool
        do {
            isStanding = try await calls.isStanding(session, state.appId)
        } catch {
            Logger.warn("Pubky Ring's approval not checked: \(PaykitWalletService.describe(error))", context: Self.context)
            throw Unanswered()
        }
        try attempt.check()
        guard !isStanding else { return }
        // Before the approval goes: where Bitkit is closed in between, the next start finds it and asks again.
        try await calls.keepEnd(state.pubky)
        throw Refused()
    }

    /// Saves the grant also when the user just left, so Ring's return or the next tap goes on with it. The relay hands it out
    /// once: when it can't be saved or isn't the expected one, the request goes too, and the next tap asks Ring anew.
    private func saveGrant(_ state: PaykitRingSignInState, isExpected: Bool) -> Bool {
        // Gone after a sign-out, a wipe or a sign-in for another pubky.
        guard let saved = loadState(), saved.reference == state.reference, case .waiting = saved.step else { return false }
        if isExpected {
            do {
                try calls.saveState(state)
                return true
            } catch {
                Logger.warn("Grant not saved: \(PaykitWalletService.describe(error))", context: Self.context)
            }
        }
        deleteState()
        discardStore()
        return false
    }

    /// Whether what the user granted lets the app join: its own record, which is asked for first. The wallet works without a folder
    /// they declined. Anything that wasn't asked for makes it another grant.
    private static func isExpected(_ granted: String, asked: String) -> Bool {
        let (granted, asked) = (granted.split(separator: ","), asked.split(separator: ","))
        guard let record = asked.first else { return false }
        return granted.contains(record) && Set(granted).isSubset(of: asked)
    }

    /// Enrolls the wallet with `session`, then saves `state`, the step after it.
    private func install(_ state: PaykitRingSignInState, _ session: String, attempt: PaykitOpenAttempt) async throws {
        try await calls.install(state, session)
        // Again after the wait: by now the wallet may be the one of another identity, which stays open.
        try attempt.check()
        guard try mayTakeWallet(state) else { throw Refused() }
        let calls = calls
        try await calls.closeWallet {
            guard try Self.mayTakeWallet(state, calls) else { throw Refused() }
            // One write, so a wipe or a sign-out comes before all of it or after. The marker goes first: it never names an
            // earlier pubky beside this one's store.
            try attempt.write {
                try calls.saveEnrollment(PaykitEnrollmentState(
                    reference: state.reference, clientKey: state.clientKey, authSecret: state.authSecret,
                    appId: state.appId, identity: PubkyPublicKeyFormat.normalized(state.pubky), scopes: PaykitSdkEnrollmentSteps.scopes.recordKey,
                    ringSession: session, awaitsFirstRead: true, awaitsReconciliation: true, awaitsStore: true
                ))
                try calls.adoptStore()
                try calls.saveState(state)
            }
        }
    }

    private func save(_ state: PaykitRingSignInState, _ attempt: PaykitOpenAttempt) throws {
        try attempt.write { try calls.saveState(state) }
    }

    /// Keeps a sign-in that failed on something that may pass, for the next `resume`, and ends any other.
    private func fail(_ error: Error, attempt: PaykitOpenAttempt) async -> Ending {
        guard attempt.isCurrent, !(error is CancellationError) else { return .cancelled }
        Logger.warn("Sign-in through Pubky Ring failed: \(PaykitWalletService.describe(error))", context: Self.context)
        if !Self.mayPass(error) {
            let (calls, session) = (calls, unusedSession(of: loadState()))
            discard(attempt)
            if let session {
                Task { await Self.revoke(session, calls) }
            }
        }
        await endRequest()
        return attempt.isCurrent ? .failed : .cancelled
    }

    private static func mayPass(_ error: Error) -> Bool {
        switch error {
        case is Unanswered, PubkyError.Transport, DispatchApprovalError.Unavailable, DispatchApprovalError.Server, is KeychainError,
             WalletError.Storage, WalletError.RuntimeUnavailable, WalletError.RetryLater,
             WalletError.OutcomeUnknown, WalletError.NotSent, WalletError.Closed, WalletError.Reentrant,
             // The store itself, before Paykit has it: opening it, or putting it in the place of the wallet's.
             is StorageError, is CocoaError: true
        default: false
        }
    }

    private func discard(_ attempt: PaykitOpenAttempt) {
        guard attempt.isCurrent else { return }
        deleteState()
        discardStore()
    }

    /// One that can't move in now does with the next start or sign-in.
    private func discardStore() {
        do {
            try calls.discardStore()
        } catch {
            Logger.warn("Store of a sign-in that ended not moved: \(PaykitWalletService.describe(error))", context: Self.context)
        }
    }

    /// Core would go on listening and take a grant nobody waits for. It ends a request only once a delivery under way is
    /// through, so not longer than `signOutDeadline`.
    private func endRequest() async {
        guard let requestId else { return }
        self.requestId = nil
        let calls = calls
        _ = await withDeadline(PubkySessionService.signOutDeadline()) { await calls.cancelGrant(requestId) }
    }

    /// The session nothing uses once the sign-in ends. An installed wallet goes on with its own, also when only the save after
    /// its installation is missing.
    private func unusedSession(of state: PaykitRingSignInState?) -> String? {
        guard let state, let session = state.unusedSession else { return nil }
        guard case .accepted = state.step else { return session }
        do {
            return try calls.isInstalled(state, session) ? nil : session
        } catch {
            Logger.warn("Session kept, enrollment not read: \(PaykitWalletService.describe(error))", context: Self.context)
            return nil
        }
    }

    private static func revoke(_ session: String, _ calls: PaykitRingSignInCalls) async {
        do {
            try await calls.revoke(session)
        } catch {
            Logger.warn("Unused session not ended: \(PaykitWalletService.describe(error))", context: context)
        }
    }

    /// Nil also where it can't be read.
    private func loadState() -> PaykitRingSignInState? {
        try? savedState()
    }

    /// Throws where the keychain doesn't give the sign-in out, which isn't the same as none. One that can't be decoded reads the same
    /// every time, so it counts as none.
    private func savedState() throws -> PaykitRingSignInState? {
        do {
            return try calls.loadState()
        } catch {
            Logger.warn("Saved sign-in not read: \(PaykitWalletService.describe(error))", context: Self.context)
            guard error is Swift.DecodingError else { throw error }
            return nil
        }
    }

    private func deleteState() {
        do {
            try calls.deleteState()
        } catch {
            Logger.warn("Saved sign-in not deleted: \(PaykitWalletService.describe(error))", context: Self.context)
        }
    }

    // MARK: - Relay

    private enum Wait {
        case granted(PubkyGrantSession)
        case ended(Ending, canStillSucceed: Bool)
    }

    /// Looks on the relay until the grant is there. A return only brings the next look forward and says what a look that
    /// finds nothing means. A request Ring says nothing about in its time ends as one the user closed.
    private func waitForGrant(_ state: PaykitRingSignInState, attempt: PaykitOpenAttempt) async throws -> Wait {
        var limit = state.openedAt.addingTimeInterval(Self.lifetime)
        var pause = 1
        var unanswered = Ending.cancelled
        while true {
            let returned = returned
            self.returned = nil
            if let session = try await lookForGrant(state, attempt: attempt) {
                return .granted(session)
            }
            switch returned {
            case .cancelled: return .ended(.cancelled, canStillSucceed: false)
            case .refused, .labelTaken: return .ended(.failed, canStillSucceed: false)
            case .failed: return .ended(.failed, canStillSucceed: true)
            case .sent:
                limit = min(limit, calls.now().addingTimeInterval(Self.sentLimit))
                pause = 1
                unanswered = .failed
            case .pending, .unconfirmed: unanswered = .failed
            case nil: break
            }
            guard calls.now() < limit else { return .ended(unanswered, canStillSucceed: false) }
            for _ in 0 ..< pause where self.returned == nil && attempt.isCurrent {
                await calls.sleep(.seconds(1))
            }
            pause = min(pause * 2, Self.longestPause)
        }
    }

    /// Twice, since the first look may find only the connection iOS cut while Bitkit was suspended. Core answers a wait that
    /// ran out and a relay that failed alike; asking again with the same secrets goes on with the first and restarts the
    /// second.
    private func lookForGrant(_ state: PaykitRingSignInState, attempt: PaykitOpenAttempt) async throws -> PubkyGrantSession? {
        for _ in 0 ..< 2 {
            try attempt.check()
            do {
                let grant = try await calls.startGrant(state.capabilities, state.clientSecretKey, state.authSecret)
                guard attempt.isCurrent else {
                    await calls.cancelGrant(grant.requestId)
                    throw CancellationError()
                }
                requestId = grant.requestId
                return try await calls.awaitGrant(grant.requestId, Self.lookSeconds)
            } catch PubkyError.Transport {
                continue
            }
        }
        return nil
    }

    /// Ring sends its approval before the grant, so one that isn't there by now is gone.
    private func waitForApproval(_ state: PaykitRingSignInState, attempt: PaykitOpenAttempt) async throws -> DispatchApproval? {
        let limit = calls.now().addingTimeInterval(Self.relayLifetime)
        let end = state.openedAt.addingTimeInterval(Self.lifetime)
        var emptyLooks = 0
        while emptyLooks < 3 {
            try attempt.check()
            do {
                if let approval = try await calls.awaitApproval(state.link, 5) {
                    return approval
                }
                emptyLooks += 1
            } catch let error as DispatchApprovalError {
                guard Self.mayPass(error), calls.now() < end else { throw Refused() }
                guard calls.now() < limit else { throw error }
                await calls.sleep(.seconds(2))
            }
        }
        return nil
    }

    /// Clears the approval off the relay, which forgets it by itself soon after. Nobody waits for it.
    private func acknowledge(_ state: PaykitRingSignInState, _ receipt: PaykitRingSignInState.Receipt, attempt: PaykitOpenAttempt) {
        guard acknowledging == nil else { return }
        acknowledging = Task {
            await clearRelay(state, receipt, attempt: attempt)
            if attempt.isCurrent {
                deleteState()
            }
            // `end` cancels it and may have made room for a later one.
            if !Task.isCancelled {
                acknowledging = nil
            }
        }
    }

    private func clearRelay(_ saved: PaykitRingSignInState, _ first: PaykitRingSignInState.Receipt, attempt: PaykitOpenAttempt) async {
        let limit = calls.now().addingTimeInterval(Self.relayLifetime)
        var (state, receipt) = (saved, first)
        while attempt.isCurrent, calls.now() < limit {
            let retryAt = receipt.retryAtMs.map { Date(timeIntervalSince1970: TimeInterval($0) / 1000) } ?? .distantPast
            guard calls.now() >= retryAt else {
                await calls.sleep(.seconds(1))
                continue
            }
            do {
                guard case let .incomplete(next, _) = try await calls.acknowledge(saved.link, receipt.received) else { return }
                receipt = .init(next)
                state.step = .acknowledging(receipt)
                try save(state, attempt)
            } catch {
                guard Self.mayPass(error) else { return }
            }
            await calls.sleep(.seconds(2))
        }
    }
}

private extension PaykitRingSignInState.Receipt {
    init(_ receipt: DispatchApprovalReceipt) {
        self.init(progress: receipt.progress, retryAtMs: receipt.retryAtMs)
    }

    var received: DispatchApprovalReceipt {
        DispatchApprovalReceipt(progress: progress, retryAtMs: retryAtMs)
    }
}
