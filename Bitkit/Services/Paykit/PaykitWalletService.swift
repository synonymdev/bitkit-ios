import BitkitCore
import Combine
import Foundation
import os
import Paykit

/// How many starts are opening the Paykit wallet; while any is, its contacts are not read yet.
@MainActor
@Observable
final class PaykitWalletStarts {
    static let shared = PaykitWalletStarts()

    private var count = 0

    var isOpening: Bool {
        count >= 1
    }

    /// Whether the wallet is closed, or the open one still hides what was done before, because something couldn't be reached. It stays so
    /// while that is tried again, until it works or won't be tried by itself any more.
    private(set) var isUnreached = false
    /// Whether it opens because the user asked for it.
    private(set) var isAsked = false

    func begin() {
        count += 1
    }

    /// Runs `open` for the user, one at a time.
    func tryAgain(_ open: () async -> Void) async {
        guard !isAsked else { return }
        isAsked = true
        defer { isAsked = false }
        await open()
    }

    /// Ends a start after the main run loop has delivered what it already queued, such as the wallet-opened notification,
    /// so a screen waiting on it starts its reload before the start counts as over.
    nonisolated func end() {
        Self.afterQueuedWork { self.count -= 1 }
    }

    /// `end()` of the app's one counter, for callers off the main actor, through the same one run-loop hop.
    nonisolated static func end() {
        afterQueuedWork { shared.count -= 1 }
    }

    /// Goes the same way as `end`, so a start that failed is over only once this tells why, and an open wallet's lists load first.
    nonisolated static func setUnreached(_ isUnreached: Bool) {
        afterQueuedWork { shared.isUnreached = isUnreached }
    }

    private nonisolated static func afterQueuedWork(_ change: @escaping @MainActor () -> Void) {
        RunLoop.main.perform {
            MainActor.assumeIsolated(change)
        }
    }
}

/// The app's own grant session, for the wallet of `attempt`, which may be open before it.
actor PaykitWalletSession {
    private let sessions: PubkySessionService
    private let attempt: PaykitOpenAttempt
    /// The stored session, opened once for all that a leaving identity still takes back.
    private var opening: Task<PubkyGrantSession?, Never>?

    init(_ sessions: PubkySessionService, of attempt: PaykitOpenAttempt) {
        self.sessions = sessions
        self.attempt = attempt
    }

    /// While the wallet is open it waits for the restore. An identity that leaves before that ended uses the stored session, for
    /// no longer than a sign-out waits for the server.
    func secret(for publicKey: String) async -> String? {
        if let secret = await sessions.restoredSessionSecret(for: publicKey, while: { [attempt] in attempt.isCurrent }) {
            return secret
        }
        guard attempt.identityLeft else { return nil }
        let opening = opening ?? Task { [sessions] in
            await withDeadline(PubkySessionService.signOutDeadline()) { try? await sessions.currentOrStoredSession() } ?? nil
        }
        self.opening = opening
        guard let session = await opening.value, session.publicKey == publicKey else { return nil }
        return session.sessionSecret
    }
}

extension PaykitHomeserver {
    /// The homeserver on the app's own grant session.
    static func app(_ sessions: PubkySessionService = .shared, of attempt: PaykitOpenAttempt) -> PaykitHomeserver {
        let session = PaykitWalletSession(sessions, of: attempt)
        return PaykitHomeserver(
            sessionSecret: { await sessions.sessionSecret(for: $0) },
            restoredSessionSecret: {
                let secret = await session.secret(for: $0)
                if secret == nil {
                    PaykitWalletService.sessionMissing()
                }
                return secret
            }
        )
    }
}

/// Paykit v0.2's wallet on this device: it enrolls the user's own identity (or reopens the installed app), resumes the
/// payments a restart cut short and reads the feed. Off while `PaykitFeatureFlags` is off.
final class PaykitWalletService: Sendable {
    static let shared = PaykitWalletService()

    private static let context = "PaykitWalletService"
    private static let feedWaitSeconds: UInt32 = 60
    private static let retryDelay: Duration = .seconds(30)

    let lifecycle: PaykitWalletLifecycle<NativeWallet>
    /// The sign-in through Pubky Ring, which enrolls the wallet of a pubky Ring manages.
    let ringSignIn: PaykitRingSignIn

    private init() {
        let lifecycle = PaykitWalletLifecycle(operations: PaykitWalletService.operations)
        self.lifecycle = lifecycle
        ringSignIn = PaykitRingSignIn(calls: .live(closeWallet: { try await lifecycle.shutdown(then: $0) }))
    }

    /// The open wallet, for hosts that call it directly (paykit-wake). Waits for one that opens again on the app's return.
    var nativeWallet: NativeWallet? {
        get async { await lifecycle.openedWallet() }
    }

    /// The user was told that a call was refused because another phone goes on. The open wallet says whether that is so for it,
    /// as the refusal can be an earlier one's.
    func askForPause() async {
        let version = PaykitWalletPause.shared.version
        do {
            try await nativeWallet?.checkPause(at: version)
        } catch {
            Logger.warn("Not read whether the Paykit wallet is paused: \(Self.describe(error))", context: Self.context)
        }
    }

    private static let openSigningWallet = OSAllocatedUnfairLock<PaykitSigningWallet?>(initialState: nil)
    /// The last one, which the next goes on with after a close for the background.
    private static let closedSigningWallet = OSAllocatedUnfairLock<PaykitSigningWallet?>(initialState: nil)
    private static let openStore = OSAllocatedUnfairLock<PaykitWalletStore?>(initialState: nil)
    /// What the open wallet pays with. It alone knows which payments still run, so nothing else looks its attempts up.
    private static let openMethod = OSAllocatedUnfairLock<PaykitWalletPaymentMethod?>(initialState: nil)

    /// The open wallet for the calls signed with the identity's key; nil while no wallet is open.
    var signingWallet: PaykitSigningWallet? {
        get async { await lifecycle.openedWallet() == nil ? nil : Self.openSigningWallet.withLock { $0 } }
    }

    /// The same, without waiting for an open or a close that runs. While the app is in the background it is the closed one.
    static var currentSigningWallet: PaykitSigningWallet? {
        openSigningWallet.withLock { $0 } ?? (isWalletAway ? closedSigningWallet.withLock { $0 } : nil)
    }

    /// Posted when a start opens the wallet, so screens that needed it load again.
    static let walletOpenedNotification = Notification.Name("PaykitWalletOpened")

    /// One publisher for all, as `PaykitWalletAllowances.eventPublisher`.
    static let walletOpenedPublisher: AnyPublisher<Void, Never> = NotificationCenter.default.publisher(for: walletOpenedNotification)
        .map { _ in }.receive(on: RunLoop.main).eraseToAnyPublisher()

    /// Posted once the open wallet handled the requests of a feed read with nothing more waiting to be read at once.
    static let feedReadNotification = Notification.Name("PaykitFeedRead")

    /// One publisher for all, as `PaykitWalletAllowances.eventPublisher`.
    static let feedReadPublisher: AnyPublisher<Void, Never> = NotificationCenter.default.publisher(for: feedReadNotification)
        .map { _ in }.receive(on: RunLoop.main).eraseToAnyPublisher()

    /// How long a sign-out or a wipe waits for the contacts' payment lists to be taken back, and for what else waits for contacts to
    /// be sent. A profile deletion takes them back before its sign-out, see `takeBackListsBeforeProfileDeletion`.
    static let listWithdrawalLimit: Duration = .seconds(3)
    /// How long a wipe waits for the public endpoints to be taken back.
    static let endpointWithdrawalLimit: Duration = .seconds(3)
    /// How long a wipe waits for its wallet's server to answer before it asks for anything to be taken back.
    static let answerLimit: Duration = .seconds(5)
    /// How long the app of a deleted profile gets to leave its identity, once those are taken back. Paykit allows no more.
    static let leaveLimit: Duration = .seconds(5)
    /// How long the deletion of a profile waits for its wallet to open, and then for the read of its feed.
    static let deletionLimit: Duration = .seconds(30)
    /// How long a profile deletion waits for the withdrawals of the contacts' payment lists to be sent.
    static let deletionListSendLimit: Duration = .seconds(3)
    /// Whether the start for the last deletion of a profile ended because another installation signs for the pubky.
    private static let foundOtherSigner = OSAllocatedUnfairLock(initialState: false)
    /// What Paykit said as the app was to leave its identity.
    private static let leaveAnswer = OSAllocatedUnfairLock<LeaveOutcome?>(initialState: nil)
    /// Whether the wallet of a deleted profile knew that the server lost its account.
    private static let leavesLostAccount = OSAllocatedUnfairLock(initialState: false)
    private static let feedWaker = PaykitFeedWaker<FeedWake>()
    /// Ends the pause after a read of the feed that stopped or failed, once the account started again.
    private static let retryWaker = PaykitFeedWaker<Void>()
    static let sendPasses = PaykitSendPasses()
    private static let activeFlushes = OSAllocatedUnfairLock(initialState: 0)
    static var isFlushing: Bool {
        activeFlushes.withLock { $0 > 0 }
    }

    static let feedReads = PaykitFeedReads()
    static let lastReads = PaykitLastReads<FeedRead>()
    /// Each read, nil where it left more to read at once: what the public endpoints go by.
    private static let publications = PaykitLastReads<FeedRead?>()

    /// The identity the open wallet made its last complete feed read under, whatever the screen showed meanwhile; nil
    /// from a feed's start until its first, and while the wallet stands still, so nothing opens by itself to be paid here.
    static var lastFeedReadIdentity: String? {
        PaykitWalletPause.shared.stands ? nil : feedReads.lastReadIdentity
    }

    /// The identity the open wallet opened under, whose requests it lists; nil while none is open. One closed for the
    /// background counts as open.
    static var openWalletIdentity: String? {
        feedReads.openIdentity
    }

    /// The payable requests for a push wake, read by a wallet opened for the wake alone (`PaykitWalletWake`), which pays
    /// nothing and shuts down before this returns. Nil while the app holds the wallet (its own feed reads them), or when
    /// the wallet is off, not installed, in use by another process or fails to open.
    /// The wake runs in turn with start, shutdown and wipe, so they wait for it.
    func openForWake() async -> [PaykitIncomingRequest]? {
        await lifecycle.whileClosed { attempt in
            // Checked in turn, as `openWallet` does: a wipe or sign-out queued before the wake has ended by now.
            // A pubky linked from Pubky Ring registers no wake.
            guard await Self.allowsOpen(), PaykitFeatureFlags.isUIEnabled, Env.paykitDispatchOrigin != nil,
                  AdoptedPubkyReference.current == nil, let secretKeyHex = Self.heldSecretKeyHex(),
                  let identity = try? PubkyProfileManager.publicKeyFromSecretKey(secretKeyHex)
            else { return nil }
            var wake = PaykitWalletWake(homeserver: { PaykitHomeserver.app(of: attempt) }, includesUsdt: Env.isUsdtEnabled)
            wake.identity = { identity }
            wake.scopes = PaykitSdkEnrollmentSteps.scopes.recordKey
            // No sign-in in the wake's short time when no wallet is installed for the identity.
            guard wake.installedAppId() != nil else { return nil }
            // The homeserver reads under the identity's session, which a cold launch from a push has not set up yet.
            do {
                try await PubkySessionService.shared.ensureDispatchSession(secretKeyHex: secretKeyHex)
            } catch {
                Logger.info("Paykit wake has no Pubky session: \(type(of: error))", context: "PaykitWalletService")
                return nil
            }
            guard attempt.isCurrent else { return nil }
            return await wake.openForWake(isCurrent: { attempt.isCurrent })?.requests
        }
    }

    /// Answers with what kept the wallet closed, if anything did.
    @discardableResult
    func start() async -> Error? {
        if let failure = await open() {
            return failure
        }
        return await checkSession()
    }

    /// Opens a wallet that couldn't open, as `PaykitWalletLifecycle.startOnTap` does, and has one that is open read its feed again. The
    /// screens go on saying why it is closed until it is open, so this doesn't count as a start of theirs.
    func startOnTap() async {
        guard await lifecycle.openWallet() == nil else { return await Self.readAgain() }
        await lifecycle.startOnTap()
    }

    /// Has the feed read as soon as it may be, and returns as that read ends. One that is under way serves for it.
    static func readAgain() async {
        let (end, isUnderWay) = feedReads.nextEnd()
        if !isUnderWay {
            readFeedNow(alsoAfterFailure: true)
        }
        for await _ in end {}
    }

    /// Opens the wallet without waiting for its session.
    @discardableResult
    private func open() async -> Error? {
        await PaykitWalletStarts.shared.begin()
        defer { PaykitWalletStarts.end() }
        return await lifecycle.start()
    }

    /// Whether the open wallet is another identity's than the one signed in now: one that opened before its session, which was
    /// never restored, while the user signed in with another pubky.
    static func isOfAnother(open: String? = openWalletIdentity, held: String? = heldIdentity()) -> Bool {
        guard let open, let held else { return false }
        return !PubkyPublicKeyFormat.matches(open, held)
    }

    /// Closes the open wallet once its session answers that there is none for it, and answers with that.
    @discardableResult
    private func checkSession() async -> Error? {
        await lifecycle.check {
            // The session of an identity signed in since says nothing about this wallet, which that one's start closes.
            guard let state = try? KeychainPaykitEnrollmentStateStore().load(), !Self.isOfAnother(),
                  let secretKeyHex = Self.heldSecretKeyHex(),
                  try await Self.hasSessionOfOpenWallet(state, {
                      try await PubkySessionService.shared.ensureSessionOfOpenWallet(secretKeyHex: secretKeyHex)
                  }),
                  Self.feedReads.takeMissingSession()
            else { return }
            // Whatever failed without the session is tried again, as when the wallet opens.
            Self.feedWaker.wake()
            NotificationCenter.default.post(name: Self.walletOpenedNotification, object: nil)
        }
    }

    /// `hasSession` for the open wallet of `state`, false where it writes with the session Pubky Ring granted: a pubky linked from Ring
    /// does. One made in Bitkit writes with its own, also after Ring's approval.
    static func hasSessionOfOpenWallet(
        _ state: PaykitEnrollmentState, isLinkedFromRing: Bool = AdoptedPubkyReference.current != nil,
        _ ensure: () async throws -> Void
    ) async throws -> Bool {
        guard state.ringSession == nil || !isLinkedFromRing else { return false }
        return try await hasSession(ensure)
    }

    /// Opens the wallet at launch if this phone enrolled it for the identity it holds, without waiting for the session.
    func startEnrolled() async {
        guard let identity = Self.heldIdentity(), let state = try? KeychainPaykitEnrollmentStateStore().load(),
              Self.isEnrolled(state, identity: identity)
        else { return }
        await start()
    }

    /// Something of the open wallet needed the session while there was none.
    static func sessionMissing() {
        feedReads.sessionMissing()
    }

    /// For a wallet that is enrolled, which opens without the session too. At launch `checkSession` asks once it is restored.
    static func askForSession(secretKeyHex: String, _ sessions: PubkySessionService = .shared) async throws {
        try await sessions.configureClient()
        guard await !sessions.isFirstRestoreRunning else { return }
        _ = try await hasSession { try await sessions.ensureSessionOfOpenWallet(secretKeyHex: secretKeyHex) }
    }

    /// Whether `ensure` found the session. Throws only an answer that there is none: it is another identity's, was refused or signed
    /// out, or can't do what the Dispatch needs. Anything else, such as no connection, a homeserver in trouble or a locked keychain,
    /// says nothing about it, so the wallet stays open and the next start asks again. So does `PaykitSessionRefusal.Refused`, of a pubky
    /// made in Bitkit: its app stays, and the wallet reads what it holds until Ring approved again.
    static func hasSession(_ ensure: () async throws -> Void) async throws -> Bool {
        do {
            try await ensure()
            return true
        } catch PubkyServiceError.identityChanged {
            throw PubkyServiceError.identityChanged
        } catch let removed as PaykitRingRemoval.RemovedByRing {
            throw removed
        } catch let error as PubkyError {
            switch error {
            case .Identity, .AuthFailed, .Refused, .InvalidCapabilities: throw error
            default: Logger.warn("The Paykit wallet is open without a Pubky session: \(error)", context: context)
            }
        } catch {
            Logger.warn("The Paykit wallet is open without a Pubky session: \(error)", context: context)
        }
        return false
    }

    /// Whether `state` is of a wallet this phone enrolled for `identity`. That one needs the session for nothing it opens with, only
    /// to write to the homeserver later.
    static func isEnrolled(
        _ state: PaykitEnrollmentState?, identity: String, scopes: String = PaykitSdkEnrollmentSteps.scopes.recordKey,
        databaseExists: Bool = FileManager.default.fileExists(atPath: PaykitWalletStore.databaseUrl(in: Env.paykitStorage).path)
    ) -> Bool {
        guard let state, databaseExists, state.matches(identity: identity, scopes: scopes) else { return false }
        return state.appId != nil && state.isRestoring != true
    }

    // MARK: In the background

    /// Whether the wallet is closed only while the app is in the background, so what the screens show still holds.
    static var isWalletAway: Bool {
        shared.lifecycle.isAway
    }

    /// Whether iOS ended the background time under the open wallet, which can't use its store since.
    static var isStoreLost: Bool {
        openStore.withLock { $0?.isRevoked == true }
    }

    /// Returns once nothing that the user, an Allowance or a sign-out began runs in the wallet, it neither opens nor closes, and
    /// its changes are backed up.
    func workEnded() async {
        await lifecycle.stepsEnded()
        await PaykitWalletRequests.shared.ordersSettled()
        await PaykitWalletRequests.shared.outcomesHandled()
        await PaykitWalletAllowances.shared.changesSettled()
        // After an answer to an Allowance, which can start its payments.
        await PaykitAutomaticPayments.shared.ended()
        await PaykitWalletContacts.shared.changesEnded()
        await Self.currentSigningWallet?.callsSettled()
        // Last, as what ended may have changed the store, which can't be backed up again before the wallet is open.
        await BackupService.shared.backUpChangedPaykitStore()
    }

    /// Sends what waits for contacts while the wallet is still open: a payment or an answer ends before the contact has its message.
    func sendBeforeClose() async {
        guard !Task.isCancelled, let wallet = await nativeWallet else { return }
        await Self.sendWaiting(wallet)
    }

    /// Waits until Paykit knows how a USDT payment just made ended, which leaves its proof to send. False without such a payment,
    /// and once the wallet isn't the open one anymore or stands still. What settles the payment runs beside the feed.
    func recentPaymentEnded() async -> Bool {
        guard let wallet = await nativeWallet else { return false }
        do {
            return try await PaykitWalletRequests.shared.recentUsdtEnded(in: wallet) {
                await nativeWallet === wallet && !PaykitWalletPause.shared.stands
            }
        } catch {
            guard !Task.isCancelled else { return false }
            Logger.warn("Not known how a payment just made ended: \(Self.describe(error))", context: Self.context)
            return false
        }
    }

    /// Closes the wallet until `openAfterBackground`. The user stays signed in, and neither a request to Pubky Ring nor what
    /// the screens show ends.
    func closeForBackground() async {
        // First, so an automatic payment the close cuts short isn't handed to the user: the next open wallet goes on with it.
        PaykitAutomaticPayments.shared.stop()
        await lifecycle.pause()
    }

    func openAfterBackground() async {
        // Also for a wallet that stayed open.
        Self.returned()
        await lifecycle.resume()
    }

    /// The app came back to the front or online, where payments may have ended meanwhile and contacts can be reached again.
    static func returned() {
        PaykitWalletRequests.shared.returned()
        PaykitPaymentResumes.shared.returned()
        sendPasses.ask()
        // Pubky Ring may have started the account again, which only a read tells.
        if PaykitAccountLoss.shared.state != .none {
            retryWaker.wake()
        }
    }

    /// Whether `failure` kept the wallet closed because another installation signs for the identity, or removed this app. Paykit
    /// answers so before it changes anything, and only `takeOverSigning`, which Bitkit never calls, would take signing from it.
    static func isManagedElsewhere(_ failure: Error?) -> Bool {
        if failure is PaykitRingRemoval.RemovedByRing {
            return true
        }
        return switch failure as? WalletError {
        case .NotSigner, .SignerRestoreRequired: true
        default: false
        }
    }

    /// Whether a signer call that ended in `failure` found that the signer on this phone can't go on until its account starts again.
    static func isSignerStopped(_ failure: Error) -> Bool {
        guard case let WalletError.Recovery(failure) = failure else { return false }
        return failure.code() == "stopped"
    }

    /// Whether `failure` is the refusal of a signer on this phone that began a start of the account which was cut short. The call did
    /// nothing, and can be made again once that start is finished.
    static func isStartUnfinished(_ failure: Error) -> Bool {
        guard case let WalletError.Recovery(failure) = failure else { return false }
        return failure.code() == "account_start_unfinished"
    }

    /// Opens the wallet if the sign-in didn't, and has what follows a read of the feed go by the last one again: only while the node
    /// runs can the payment method tell which payments arrived or are still open, and whether the public invoice was paid. None of
    /// that waits for the session.
    func nodeStarted(checkSession: @escaping @Sendable () async -> Void = { await shared.checkSession() }) async {
        await open()
        Task { await checkSession() }
        Self.lastReads.followAgain()
        Self.publications.followAgain()
        PaykitPaymentResumes.shared.nodeStarted()
        PaykitAttemptLookups.shared.attemptMayHaveChanged()
    }

    /// Whether `failure` kept the wallet closed only because a server couldn't be reached or has to be waited for.
    static func couldNotReach(_ failure: Error) -> Bool {
        switch failure {
        case WalletError.RetryLater: true
        case WalletError.OutcomeUnknown: hadNoAnswer(failure)
        default: BackupService.isTemporaryBackupFailure(failure)
        }
    }

    /// Whether the call ended because its server gave no answer in time, so it may have done what it was to do.
    static func hadNoAnswer(_ error: Error) -> Bool {
        guard case let WalletError.OutcomeUnknown(failure) = error else { return false }
        return failure.code() == "transport_no_answer"
    }

    /// Whether the call ended because its server couldn't be connected to, or gave no answer in time. That can also be for what was kept
    /// before and has to go out first.
    static func lacksConnection(_ error: Error) -> Bool {
        switch error {
        case let WalletError.RetryLater(failure), let WalletError.OutcomeUnknown(failure), let WalletError.NotSent(failure):
            ["transport", "transport_no_answer"].contains(failure.code())
        default:
            false
        }
    }

    /// Of a call that sent nothing, these are about what it asked: made again as it was, it gets the same answer.
    private static let refusedCodes: Set<String> = [
        "usage", "client_usage", "invalid_input", "dispatch_not_admitted",
        "message_too_large", "body_over_cap", "dispatch_too_large", "transport_invalid_request",
    ]

    /// Whether what made the call fail may pass, so it is worth making again. It doesn't where Paykit or the app refused what
    /// was asked, where the user would have to act first, which may hold one contact or a full account for good, or where the
    /// app left its identity or was removed. Anything else may pass, also a wallet that reports its account as gone, which
    /// alone is no proof of that.
    static func canPass(_ error: Error) -> Bool {
        if lacksConnection(error) || PaykitWalletPause.isRefusal(error) || PaykitWalletRequests.waitsBehindKept(error) {
            return true
        }
        if PaykitSdkEnrollmentSteps.hasEnded(error) {
            return false
        }
        switch error {
        case let WalletError.NotSent(failure):
            return !refusedCodes.contains(failure.code())
        case WalletError.NeedsUser, WalletError.Permanent, WalletError.InvalidInput, PaykitContactsError.invalidPublicKey:
            return false
        default:
            return true
        }
    }

    /// How long a server that limits the rate asks to wait before the next try, an hour at most.
    static func pauseAsked(by error: Error) -> Duration {
        .milliseconds(min(failure(of: error)?.retryAfterMs() ?? 0, 3_600_000))
    }

    /// Whether `error` proves that the identity's signer removed this app: the one place that decides it. Only `app_removed`
    /// does. `dispatch_not_current` also comes from a Dispatch set back to an older state, `gone`, a stopped report and the
    /// event `Removed` from one that lost the identity, and `left` is this app's own leave.
    static func isRemoved(_ error: Error) -> Bool {
        guard case let WalletError.NeedsUser(failure) = error else { return false }
        return failure.code() == "app_removed"
    }

    /// Ends the feed and releases the store's writer, so another handle can open it. A sign-out stops here: the store and its
    /// enrollment marker stay, so the same identity opens its wallet again without enrolling anew.
    /// A sign-in through Pubky Ring that still waits ends too, and so does a shop's approval. `identityLeaves` is true at a
    /// sign-out, a wipe and when Paykit is turned off, which take the contacts' payment lists back; after any other close the
    /// contacts keep them.
    ///
    /// The endpoints of an identity that leaves are withdrawn first, as 3.2.0 did, since payers could otherwise keep paying
    /// them. With no wallet open the one installed for it opens for that and the payment lists alone. That signs with the Pubky
    /// session, so it runs before the session goes, and once no start can open another wallet. The session Pubky Ring granted goes
    /// after it.
    ///
    /// `keepsPause` is true when only Paykit is turned off: the pubky stays signed in, and its profile is still the other phone's.
    func shutdown(identityLeaves: Bool, keepsPause: Bool = false) async {
        await shutdown(identityLeaves: identityLeaves, appLeaves: false, keepsPause: keepsPause)
    }

    /// As at a sign-out, for a wipe. A call that the wallet's server doesn't answer goes on for up to 40 seconds, and the wallet closes
    /// only after it. So what the identity shares is taken back only once in a wipe, with `takesBack`, and only while that server
    /// answers. What stays can be paid until it expires. A wallet that has to be opened for it gets the session for that in the time of
    /// `remoteCleanup`, which the wipe's other remote steps share.
    func shutdownForWipe(takesBack: Bool, remoteCleanup: RemoteCleanup) async {
        let identity = Self.heldIdentity()
        await Self.shutDownForWipe(ringSignIn, .shared, lifecycle, takesBack: takesBack, takeBack: { wallet in
            await Self.takeBackOnce(from: wallet) { await PaykitPublicEndpoints.shared.withdraw(wallet, endsOffline: true) }
        }, installed: {
            await Self.openForWithdrawal(of: identity, appLeaves: false) { enrollment in
                // The wake unregistration still has to reach its own server.
                await remoteCleanup.run(leaving: .seconds(2)) { _ in
                    await Self.homeserverSession(of: enrollment, PubkySessionService.shared)
                } ?? nil
            }
        }, then: {
            // Also for a wallet that wasn't open: no alert reads its store from here on.
            PaykitPushContext.suspend(identity: identity)
            Self.endRingSession(of: identity)
        })
        await Self.forgetIdentityState()
    }

    /// Without `takesBack` nothing is taken back, and no wallet is opened for it.
    static func shutDownForWipe<Wallet: Sendable>(
        _ ringSignIn: PaykitRingSignIn,
        _ ringShops: PaykitRingShopApproval,
        _ lifecycle: PaykitWalletLifecycle<Wallet>,
        takesBack: Bool,
        takeBack: @escaping PaykitWalletLifecycle<Wallet>.Teardown,
        installed: @escaping PaykitWalletLifecycle<Wallet>.Installed,
        then body: @escaping @Sendable () throws -> Void = {}
    ) async {
        await shutDown(ringSignIn, ringShops, lifecycle, identityLeaves: true, teardown: { wallet in
            guard takesBack else { return }
            await takeBack(wallet)
        }, onlyTeardown: true, installed: {
            guard takesBack else { return nil }
            return await installed()
        }, then: body)
    }

    /// Takes back the public endpoints, with `endpoints`, and then the contacts' payment lists. Those come after them, as they first wait
    /// for an update of theirs under way. The request notifications end last, with `push`, as nobody can pay through them. Asks nothing
    /// of a server that doesn't answer, and no more of one that stops answering, so at most one call without an answer holds the close.
    /// Offline that question gets an answer as well, so `endpoints` tells whether to go on. Nothing is taken back once another phone goes
    /// on with the wallet.
    static func takeBackOnce(
        from wallet: NativeWallet, lists: PaykitContactLists = .shared, answersWithin limit: Duration = answerLimit,
        push: @escaping @Sendable (NativeWallet) async -> Void = { await PaykitPushRegistration.shared.leave(wallet: $0) },
        endpoints: @escaping @Sendable () async -> Bool
    ) async {
        // Before the wallet closes, so no approval goes on for the pubky meanwhile.
        openSigningWallet.withLock { $0 }?.close()
        guard await answers(wallet, within: limit) else {
            Logger.warn("The wipe takes nothing back: no answer from Paykit's server, or another phone goes on with the wallet", context: context)
            return
        }
        guard await withDeadline(endpointWithdrawalLimit, endpoints) == true else { return }
        await takeBackLists(from: wallet, lists: lists, sendsRest: false, push: push)
    }

    /// As in a wipe, at a sign-out, where the public endpoints are taken back meanwhile. What the sending delivers is noted at once, as the
    /// limit can end the rest.
    static func takeBackAtSignOut(
        from wallet: NativeWallet, lists: PaykitContactLists = .shared, endsDeletion: Bool = false,
        push: @escaping @Sendable (NativeWallet) async -> Void = { await PaykitPushRegistration.shared.leave(wallet: $0) }
    ) async {
        // Before the wallet closes, so no approval goes on for the pubky while its lists are taken back.
        openSigningWallet.withLock { $0 }?.close()
        await takeBackLists(
            from: wallet, lists: lists, sendsRest: true, endsDeletion: endsDeletion,
            partSent: { await PaykitWalletRequests.shared.followDeliveries(wallet) }, push: push
        )
    }

    /// Takes back the contacts' payment lists, sends what waits, and ends the request notifications last, all within one limit. `partSent`
    /// runs while that is sent and once more after it. With `sendsRest`, a withdrawal that found no connection doesn't keep back what waits.
    private static func takeBackLists(
        from wallet: NativeWallet, lists: PaykitContactLists, sendsRest: Bool, endsDeletion: Bool = false,
        partSent: @escaping @Sendable () async -> Void = {},
        push: @escaping @Sendable (NativeWallet) async -> Void
    ) async {
        let end = ContinuousClock.now.advanced(by: listWithdrawalLimit)
        // With many contacts, the last second is for sending what was taken back until then.
        _ = await withDeadline(end) {
            let answers = await lists.withdrawAll(
                wallet, startsUntil: end - .seconds(1), sendsRest: sendsRest, endsDeletion: endsDeletion, partSent: partSent
            )
            await partSent()
            guard answers, !Task.isCancelled else { return }
            await push(wallet)
        }
    }

    /// Whether no other phone took over the wallet, no other call holds it and its server answers. The question itself holds up no call,
    /// not the close either, but goes on by itself when nobody waits for it any more. What it finds is still there for the next read of
    /// the feed.
    private static func answers(_ wallet: NativeWallet, within limit: Duration) async -> Bool {
        await withDeadline(limit) {
            do {
                // What is shared belongs to the phone that took over. Without this the wait asks nothing after a call that failed.
                guard try await wallet.paused() == nil else { return false }
                _ = try await wallet.feedWait(seconds: 1)
                return true
            } catch {
                return false
            }
        } ?? false
    }

    /// Ends the wallet of a profile the user deletes, like a sign-out, but the app leaves the identity for good: its store and its
    /// enrollment marker go, whether or not Paykit could tell the Dispatch. The same pubky enrolls a new app when it is used
    /// again here, unless another phone made the copy in the wallet backup or the server had lost the account. The signer ID the
    /// wallet backup keeps stays for that.
    /// Its copy in the wallet backup goes only once Paykit says that it left. One that another phone took over leaves on this phone
    /// alone, and what is backed up is the other phone's: the wallet tells of it, or a copy further on than this phone got. While
    /// neither can be told, the copy stays.
    /// What another pubky left here at its sign-out stays for its next sign-in: the deleted one's wallet never opened then.
    func deleteApp(removeBackup: (_ appId: Data, _ identity: Data, _ readTo: PaykitStoreBackup.Cursor) -> Void = { appId, identity, cursor in
        // The deletion doesn't wait for the backup server.
        Task.detached { await BackupService.shared.removePaykitStore(appId: appId, of: identity, readTo: cursor) }
    }) async {
        let held = Self.heldIdentity()
        let marker = try? KeychainPaykitEnrollmentStateStore().load()
        // Before the store goes, which has it noted.
        let position = (marker?.appId).flatMap { PaykitStoreBackups.shared.position(of: $0) }
        let hasLeft = await shutdown(identityLeaves: true, appLeaves: true)
        guard hasLeft, PubkyPublicKeyFormat.matches(marker?.identity, held), let appId = marker?.appId, let position,
              let identity = marker?.identity.flatMap({ try? PaykitWalletContacts.peer($0) }) else { return }
        removeBackup(appId, identity, position)
    }

    /// Whether the app left the identity for good, as `hasLeftForGood` says.
    @discardableResult
    private func shutdown(identityLeaves: Bool, appLeaves: Bool, keepsPause: Bool = false) async -> Bool {
        // Read before anything waits: another identity can be signed in once a slow stop gets to the wallet.
        let identity = Self.heldIdentity()
        let cleanup = await RemoteCleanup()
        let hasLeft = OSAllocatedUnfairLock(initialState: false)
        await Self.shutDown(ringSignIn, .shared, lifecycle, identityLeaves: identityLeaves, appLeaves: appLeaves, teardown: { wallet in
            await cleanup.run { _ in await PaykitPublicEndpoints.shared.withdraw(wallet) }
        }, installed: {
            await Self.openForWithdrawal(of: identity, appLeaves: appLeaves) { enrollment in
                await cleanup.run { _ in await Self.homeserverSession(of: enrollment, PubkySessionService.shared) } ?? nil
            }
        }, backUp: {
            await Self.backUpLastChanges(in: cleanup)
        }, then: {
            if identityLeaves {
                PaykitPushContext.suspend(identity: identity)
                Self.endRingSession(of: identity)
            }
            let removal = Result<Void, Error> {
                guard appLeaves else { return }
                try KeychainPaykitEnrollmentStateStore().changing { try Self.removeLeftStore(of: identity) }
            }
            hasLeft.withLock { $0 = Self.hasLeftForGood() }
            // Within the close, as the state belongs to the next wallet once that opens.
            await Self.forgetIdentityState(keepsPause: keepsPause)
            try removal.get()
        })
        return hasLeft.withLock { $0 }
    }

    /// Whether the app that was to leave its identity did, and no other phone goes on with its wallet. Asked once per leave.
    static func hasLeftForGood() -> Bool {
        let answer = leaveAnswer.withLock { answer in
            defer { answer = nil }
            return answer
        }
        return answer == .left && !PaykitWalletPause.shared.stands
    }

    /// The open wallet's last changes go into the wallet backup, as before a wipe and within the same limit, since the next
    /// identity's sign-in deletes the store. Once another phone took over, the backup is that one's.
    static func backUpLastChanges(
        in cleanup: RemoteCleanup, _ backUp: @escaping @Sendable () async -> Void = { await BackupService.shared.backUpChangedPaykitStore() }
    ) async {
        guard !PaykitWalletPause.shared.stands else { return }
        await cleanup.run(leaving: .seconds(3)) { _ in await backUp() }
    }

    /// Ends a session Pubky Ring granted on the server; a test seam.
    nonisolated(unsafe) static var revokeRingSession: @Sendable (String) async throws -> Void = { try await PaykitRingWallet.revoke($0) }

    /// The session goes from this phone at once, so the wallet's next opening writes through the identity's own one, which needs
    /// no approval in Ring. The server is told beside it, as nobody waits for that. One of an identity signed in since stays.
    private static func endRingSession(of identity: String?) {
        do {
            guard let session = try KeychainPaykitEnrollmentStateStore().endRingSession(of: identity) else { return }
            let revoke = revokeRingSession
            Task.detached { await endOnServer(session, revoke) }
        } catch {
            Logger.warn("The session Pubky Ring granted not forgotten: \(describe(error))", context: context)
        }
    }

    private static func endOnServer(_ session: String, _ revoke: @Sendable (String) async throws -> Void) async {
        do {
            try await revoke(session)
        } catch {
            Logger.warn("The session Pubky Ring granted not ended: \(describe(error))", context: context)
        }
    }

    /// The identity's reminders, its Allowances' notifications and the allowance state kept in memory go with it; the requests
    /// screens, the header's count and the allowances reload, and show none once the wallet is gone.
    private static func forgetIdentityState(keepsPause: Bool = false) async {
        PaykitWalletAllowances.shared.reset()
        PaykitAutomaticPayments.shared.reset()
        if !keepsPause {
            PaykitWalletPause.shared.set(false)
        }
        PaykitAccountLoss.shared.reset()
        await PaykitPushRegistration.shared.forgetRegistration()
        leavesLostAccount.withLock { $0 = false }
        NotificationCenter.default.post(name: PaykitWalletRequests.changedNotification, object: nil)
        // Last, and only so long, as the next wallet may wait for this to open. What iOS answers later goes then.
        let notices = await PaykitAllowanceNotifier.removeAll()
        _ = await withDeadline(PaykitAllowanceNotifier.waitLimit) {
            await forgetReminders()
            await notices.value
        }
        PaykitSubscriptionReminders.Generation.identityLeft()
    }

    /// iOS shows a scheduled reminder whether or not Paykit is on, and a tap would open nothing. The next wallet's first feed
    /// read schedules them again.
    private static func forgetReminders() async {
        await MainActor.run {
            PaykitSubscriptionReminders.Tap.shared.due = nil
            PaykitPushTap.Pending.shared.tap = nil
        }
        await PaykitSubscriptionReminders.removeAll()
        _ = await withDeadline(PaykitAllowanceNotifier.waitLimit) { await PaykitPushWake.clearDelivered() }
    }

    /// Both at once: a sign-out waits only so long, and a wallet that closed after the slow end of a sign-in could be the one
    /// of the identity signed in next. `teardown` takes back what the identity published, so it runs only when that one leaves.
    /// Before it `backUp` runs, unless the app leaves for good too.
    static func shutDown<Wallet: Sendable>(
        _ ringSignIn: PaykitRingSignIn,
        _ ringShops: PaykitRingShopApproval,
        _ lifecycle: PaykitWalletLifecycle<Wallet>,
        identityLeaves: Bool = false,
        appLeaves: Bool = false,
        teardown: PaykitWalletLifecycle<Wallet>.Teardown? = nil,
        onlyTeardown: Bool = false,
        installed: @escaping PaykitWalletLifecycle<Wallet>.Installed = { nil },
        backUp: @escaping @Sendable () async -> Void = {},
        then body: @escaping @Sendable () async throws -> Void = {}
    ) async {
        async let ended: Void = ringSignIn.stop()
        let lastCalls: PaykitWalletLifecycle<Wallet>.Teardown = { wallet in
            if !appLeaves {
                await backUp()
            }
            await teardown?(wallet)
        }
        do {
            try await lifecycle.shutdown(
                identityLeaves: identityLeaves, appLeaves: appLeaves, teardown: identityLeaves ? lastCalls : nil, onlyTeardown: onlyTeardown,
                installed: installed, then: body
            )
        } catch {
            Logger.error("The store of a deleted profile's Paykit wallet not removed: \(describe(error))", context: context)
        }
        // Only now: a call that still ran in the wallet may have asked Ring for a shop.
        await ringShops.end()
        await ended
    }

    /// A pubky made in Bitkit, which signs for it itself, goes on with a new app where the marker's was removed, as one that was
    /// while the pubky was linked from Ring. Another installation that signs refuses that new one.
    static func replaceRemovedApp(of identity: String?, store: PaykitEnrollmentStateStore = KeychainPaykitEnrollmentStateStore()) throws {
        guard let marker = try store.load(), PubkyPublicKeyFormat.matches(marker.identity, identity), marker.isRemoved,
              let appId = marker.appId
        else { return }
        _ = try store.enrollAnew(insteadOf: appId)
    }

    /// The store of an app that left `identity`, with its enrollment marker, but not what the wallet backup carries of it. One
    /// whose app Pubky Ring removed stays as it is, until Ring approves another, and so does one of another identity.
    private static func removeLeftStore(of identity: String?) throws {
        guard let marker = try KeychainPaykitEnrollmentStateStore().load(), !marker.isRemoved,
              PubkyPublicKeyFormat.matches(marker.identity, identity)
        else { return }
        // Before the wallet backup keeps them, which doesn't say which app sent one. The phone that took over goes on with its own.
        if let appId = marker.appId, !PaykitWalletPause.shared.stands {
            // Else what went out can still be paid, maybe also what looked as if it was still being sent.
            let hasLeft = leaveAnswer.withLock { $0 } == .left
            PaykitWalletRequests.shared.appWasRemoved(appId, endsUnknown: true, endsSent: hasLeft)
            // A lost account starts again only from its app, and no new one can be enrolled until then.
            if PaykitAccountLoss.shared.offered == .none, !leavesLostAccount.withLock({ $0 }) {
                PaykitStoreBackups.shared.profileDeleted(appId: appId)
            }
        }
        keepBackedUpRecords()
        try removeStore()
        try Keychain.delete(key: .paykitEnrollment)
    }

    /// The wallet wipe: the enrollment marker goes with the keychain wipe. The endpoints were withdrawn when the wipe
    /// stopped the wallet, while the session was still there.
    func wipe() async throws {
        try await Self.wipe(ringSignIn, .shared, lifecycle)
        await Self.forgetIdentityState()
    }

    static func wipe(
        _ ringSignIn: PaykitRingSignIn, _ ringShops: PaykitRingShopApproval, _ lifecycle: PaykitWalletLifecycle<some Sendable>
    ) async throws {
        await shutDown(ringSignIn, ringShops, lifecycle, identityLeaves: true)
        try await lifecycle.wipe()
    }

    /// Publishes the public endpoints now, after something they show changed, rather than at the next `receive`.
    func syncPublicEndpoints() async {
        await PaykitPublicEndpoints.shared.markStale()
        guard !PaykitWalletPause.shared.stands, let (wallet, attempt) = await lifecycle.openWallet() else { return }
        await PaykitPublicEndpoints.shared.sync(wallet, in: attempt)
    }

    /// Notes that `wallet`, while it is the open one, read its feed to the end, so what the user sent shows.
    func feedWasRead(by wallet: PaykitRequestsWallet) async throws {
        guard let (open, attempt) = await lifecycle.openWallet(), open === wallet as AnyObject else {
            throw PaykitRequestsError.walletUnavailable
        }
        try await Self.noteFirstRead(by: open, in: attempt)
    }

    /// Opens the wallet before its profile is deleted, as only the open one tells which subscriptions still run. Throws while the
    /// one this phone has or may still get can't be opened or doesn't open in time.
    static func openBeforeProfileDeletion(
        hasWallet: () async throws -> Bool = { try await mayHaveWallet() },
        within timeout: Duration = deletionLimit,
        start: @escaping () async -> Error? = { await shared.start() }
    ) async throws {
        let answer = await withDeadline(timeout) { await start() }
        let isSignedElsewhere = if case .some(WalletError.NotSigner) = answer ?? nil {
            true
        } else {
            false
        }
        foundOtherSigner.withLock { $0 = isSignedElsewhere }
        guard try await hasWallet() else { return }
        guard let answer else { throw PaykitRequestsError.walletUnavailable }
        if let failure = answer {
            throw failure
        }
    }

    /// Whether deleting the profile ends subscriptions, by what this phone read last, for what the user is asked before. Not where one
    /// keeps the profile, which `requireDeletableProfile` refuses then.
    static func hasSubscriptionsToEnd(
        within timeout: Duration = .seconds(2),
        isOfRing: @escaping () -> Bool = { AdoptedPubkyReference.current != nil },
        requests: PaykitWalletRequests = .shared
    ) async -> Bool {
        await withDeadline(timeout) {
            do {
                return try await !PaykitBeforeProfileDeletion(running: requests.runningSubscriptions(), canEnd: !isOfRing()).toEnd().isEmpty
            } catch {
                Logger.info("Found no Paykit subscriptions to end: \(describe(error))", context: context)
                return false
            }
        } ?? false
    }

    /// The store of a deleted profile's wallet goes at the sign-out, with whatever still waits in it, so the contacts' payment
    /// lists are taken back and sent before anything is deleted. Throws when something that can pass kept that from ending, and
    /// while the wallet this phone has or may get is closed. With an account the server lost nothing can be sent, and the deletion goes on.
    static func takeBackListsBeforeProfileDeletion(
        lists: PaykitContactLists = .shared,
        within timeout: Duration = deletionLimit,
        sendingFor sendLimit: Duration = deletionListSendLimit,
        wallet: () async -> PaykitListsWallet? = { await shared.nativeWallet },
        hasWallet: () async throws -> Bool = { try await mayHaveWallet() },
        isAccountLost: () -> Bool = { PaykitAccountLoss.shared.state != .none }
    ) async throws {
        await lists.forgetSendTime()
        guard !isAccountLost() else {
            // Nothing of an earlier deletion that was cancelled is left to this one's sign-out.
            await lists.forgetDeletion()
            return
        }
        let closings = await lists.closings
        guard let wallet = await wallet() else {
            guard try await !hasWallet() else { throw PaykitRequestsError.walletUnavailable }
            return
        }
        guard await lists.takeBackForDeletion(wallet, within: timeout, sendingFor: sendLimit, unlessClosedSince: closings) else {
            throw PaykitWalletPause.shared.stands ? PaykitRequestsError.walletPaused : PaykitRequestsError.walletUnavailable
        }
        // A read under way can have found another phone before the app heard of it.
        let pause: WalletPause?
        do {
            pause = try await wallet.paused()
        } catch {
            guard !canPass(error) else { throw PaykitRequestsError.walletUnavailable }
            pause = nil
        }
        guard pause == nil else {
            PaykitWalletPause.shared.set(true)
            throw PaykitRequestsError.walletPaused
        }
    }

    /// After a deletion that failed or was cancelled past `requireDeletableProfile`.
    static func giveListsAgainAfterFailedDeletion(
        lists: PaykitContactLists = .shared, wallet: () async -> PaykitListsWallet? = { await shared.nativeWallet }
    ) async {
        await lists.forgetSendTime()
        // The take-back may not have got as far as the wallet.
        await lists.endMakingRoom()
        guard let wallet = await wallet() else { return }
        await lists.giveListsAgain(wallet)
    }

    /// Refuses the deletion of the profile while a subscription runs. With `endsSubscriptions`, as the user was told, those end first,
    /// and it returns only once each did and the contacts know. Where the user wasn't told of any it ends none, and throws
    /// `subscriptionsToEnd`. None ends either where one can't, as for a pubky of Pubky Ring, which stays.
    static func requireDeletableProfile(
        endsSubscriptions: Bool,
        within timeout: Duration = deletionLimit,
        found: () async throws -> PaykitBeforeProfileDeletion? = { try await subscriptionsBeforeProfileDeletion() },
        requests: PaykitWalletRequests = .shared,
        flush: @escaping @Sendable () async -> Void = {
            guard let wallet = await shared.nativeWallet else { return }
            await sendWaiting(wallet)
        },
        lists: PaykitContactLists = .shared
    ) async throws {
        // The wallet answers one call at a time, and the check gives up on one that stays silent. Where it lets the deletion go on,
        // the room lasts until the take-back of the lists has the wallet, so no list goes out in between.
        await lists.makeRoom(within: timeout)
        do {
            let hasWallet = try await endBeforeProfileDeletion(
                endsSubscriptions: endsSubscriptions, within: timeout, found: found, requests: requests, flush: flush
            )
            // Without one nothing takes the lists back.
            if !hasWallet {
                await lists.endMakingRoom()
            }
        } catch {
            await lists.endMakingRoom()
            throw error
        }
    }

    /// What `requireDeletableProfile` does. False where there is no wallet to read.
    private static func endBeforeProfileDeletion(
        endsSubscriptions: Bool, within timeout: Duration, found: () async throws -> PaykitBeforeProfileDeletion?,
        requests: PaykitWalletRequests, flush: @escaping @Sendable () async -> Void
    ) async throws -> Bool {
        guard let found = try await found() else { return false }
        let toEnd = try found.toEnd()
        guard toEnd.isEmpty || endsSubscriptions else { throw PaykitContactsError.subscriptionsToEnd }
        guard !toEnd.isEmpty || found.isCancelOnItsWay else { return true }
        // Tasks of their own, so what began to end does also when nobody waits for it any more. All beside each other, and so are the
        // messages to the contacts: one whose server stays silent holds up no other.
        let ends = toEnd.map { subscription in
            Task { () -> String? in
                do {
                    return try await requests.end(subscription)
                } catch {
                    Logger.warn("A Paykit subscription not ended: \(describe(error))", context: context)
                    return nil
                }
            }
        }
        let areOver = OSAllocatedUnfairLock(initialState: false)
        let ended: Result<Void, Error>? = await withDeadline(timeout) {
            do {
                var sent: Set<String> = []
                for end in ends {
                    if let msgId = await end.value {
                        sent.insert(msgId)
                    }
                }
                areOver.withLock { $0 = true }
                try await requireAllEnded(requests, canEnd: found.canEnd)
                try await awaitCancels(sent, requests, flush)
                try await requireAllEnded(requests, canEnd: found.canEnd)
                return .success(())
            } catch {
                return .failure(error)
            }
        }
        guard let ended else {
            throw areOver.withLock { $0 } ? PaykitRequestsError.walletUnavailable : PaykitContactsError.activeSubscription(endsAt: nil)
        }
        try ended.get()
        return true
    }

    private static func requireAllEnded(_ requests: PaykitWalletRequests, canEnd: Bool) async throws {
        try await requests.requireNotPaused()
        guard try await PaykitBeforeProfileDeletion(running: requests.runningSubscriptions(), canEnd: canEnd).toEnd().isEmpty else {
            throw PaykitContactsError.activeSubscription(endsAt: nil)
        }
    }

    /// Returns once no payer still has to hear of a cancel. Throws once each message was tried and one didn't arrive.
    private static func awaitCancels(
        _ sent: Set<String>, _ requests: PaykitWalletRequests, _ flush: @escaping @Sendable () async -> Void
    ) async throws {
        guard try await requests.isCancelOnItsWay(justSent: sent) else { return }
        let sending = Task { await flush() }
        while true {
            let isTried = await withDeadline(.seconds(1)) { await sending.value } != nil
            guard try await requests.isCancelOnItsWay(justSent: sent) else { return }
            try Task.checkCancellation()
            guard !isTried else { throw PaykitRequestsError.walletUnavailable }
        }
    }

    /// The subscriptions still running, for the deletion of the profile: by a read of the feed made for it, and nil where this phone
    /// can't have a wallet. Throws while the one it has or may still get is closed, can't be read to its end, goes on for `timeout`
    /// without a read of the feed finishing, or stands still as another phone took over.
    static func subscriptionsBeforeProfileDeletion(
        isOpen: () async -> Bool = { await shared.nativeWallet != nil },
        hasWallet: () async throws -> Bool = { try await mayHaveWallet() },
        isOfRing: () -> Bool = { AdoptedPubkyReference.current != nil },
        within timeout: Duration = deletionLimit,
        readNow: @escaping (_ canEnd: Bool, _ finishedRead: @escaping @Sendable () -> Void) async throws -> PaykitBeforeProfileDeletion = {
            try await PaykitWalletRequests.shared.readBeforeProfileDeletion(canEnd: $0, finishedRead: $1)
        },
        held: () async throws -> PaykitRunningSubscriptions = { try await PaykitWalletRequests.shared.runningSubscriptions() },
        wakeFeed: () -> Void = { feedWaker.wake() }
    ) async throws -> PaykitBeforeProfileDeletion? {
        guard await isOpen() else {
            guard try await !hasWallet() else { throw PaykitRequestsError.walletUnavailable }
            return nil
        }
        let canEnd = !isOfRing()
        // A long feed takes many reads, so only the wait since the last one that finished counts.
        let lastRead = OSAllocatedUnfairLock(initialState: ContinuousClock.now)
        let read: Result<PaykitBeforeProfileDeletion, Error>? = await withDeadline(until: {
            var end = lastRead.withLock { $0 } + timeout
            while ContinuousClock.now < end {
                try await Task.sleep(until: end, clock: .continuous)
                end = lastRead.withLock { $0 } + timeout
            }
        }) {
            do {
                return try await .success(readNow(canEnd) { lastRead.withLock { $0 = .now } })
            } catch {
                return .failure(error)
            }
        }
        guard let read else { throw PaykitRequestsError.walletUnavailable }
        do {
            return try read.get()
        } catch where isRemoved(error) {
            if !canEnd {
                // Pubky Ring removed the app, so no read gets further. The feed isn't woken, as its next read closes the wallet.
                return try await PaykitBeforeProfileDeletion(running: held(), canEnd: false)
            }
            // A pubky made in Bitkit gets a new app, which reads on, once the feed's next read ends this one.
            wakeFeed()
            throw error
        }
    }

    /// Whether this phone, whose wallet is closed, has one or may still get one, so nobody here knows what it holds. One that was
    /// set up here counts, whatever keeps it closed, unless Pubky Ring removed it. While Paykit is switched off that one counts too,
    /// as nothing can be asked then. Where none was, as on a phone just restored, none can come while Paykit is switched off, without
    /// a key that signs, before Pubky Ring approved the app of its pubky, or once another installation signs and the wallet backup
    /// keeps no app. Throws when the key store or that backup can't be read.
    static func mayHaveWallet(
        isAvailable: Bool = PaykitFeatureFlags.isUIAvailable && Env.paykitDispatchOrigin != nil,
        isSwitchOn: Bool = PaykitFeatureFlags.uiSwitch.isOn,
        ringPubky: String? = AdoptedPubkyReference.current?.pubky,
        signedIn: () async throws -> (pubky: String?, isKeyHere: Bool) = { try await signedInPubky() },
        foundOtherSigner: Bool = foundOtherSigner.withLock { $0 },
        isApprovedByRing: (String) async throws -> Bool = { try await shared.ringSignIn.isApproved(for: $0) },
        hasBackup: (String) async throws -> Bool = {
            try await restorableBackup(of: PaykitWalletContacts.peer($0)) != nil
        },
        store: PaykitEnrollmentStateStore = KeychainPaykitEnrollmentStateStore()
    ) async throws -> Bool {
        guard isAvailable else { return false }
        let (pubky, isKeyHere): (String?, Bool) = if let ringPubky {
            (ringPubky, false)
        } else {
            try await signedIn()
        }
        guard let pubky else { return false }
        let state = try store.load().flatMap { PubkyPublicKeyFormat.matches($0.identity, pubky) ? $0 : nil }
        if ringPubky != nil, isSwitchOn {
            if let state, state.appId != nil, !state.isRemoved {
                return true
            }
            return try await isApprovedByRing(pubky)
        }
        // Bitkit enrolls the app after a removed one by itself. Until it is installed, the marker names the removed one.
        if let state, state.appId != nil || state.removedAppId != nil {
            return true
        }
        guard isSwitchOn, isKeyHere else { return false }
        guard foundOtherSigner else { return true }
        // An app this wallet had, here or on another phone, goes on while another installation signs.
        return try await hasBackup(pubky)
    }

    /// The pubky made in Bitkit that is signed in, and whether the key that signs for it is here. Throws when that can't be read,
    /// which never means there is none.
    static func signedInPubky(
        storedKey: () throws -> String? = { try Keychain.loadString(key: .pubkySecretKey) },
        session: () async throws -> String? = { try await PubkySessionService.shared.currentOrStoredSession()?.publicKey }
    ) async throws -> (pubky: String?, isKeyHere: Bool) {
        if let key = try storedKey(), !key.isEmpty {
            return try (PubkyProfileManager.publicKeyFromSecretKey(key), true)
        }
        return try await (session(), false)
    }

    /// Carries on here with the wallet another phone took over. Only the user's tap calls it.
    func useThisPhone() async throws {
        guard let identity = Self.heldIdentity(), let enrollment = Self.enrollment(of: identity) else {
            throw PaykitRequestsError.walletUnavailable
        }
        let peer = try PaykitWalletContacts.peer(identity)
        // From here on, as the wallet is closed for most of it.
        await PaykitWalletStarts.shared.begin()
        defer { PaykitWalletStarts.end() }
        await PaykitPushRegistration.shared.forgetRegistration()
        guard enrollment.replaced == nil else { return try await Self.openWithNewestBackup() }
        try await PaykitTakeBack(
            newestBackup: {
                // The other phone may sign for the identity by now, by an ID this one doesn't know yet.
                try await BackupService.shared.addStoredPaykitRecords()
                guard let backup = try await BackupService.shared.storedPaykitStore(of: peer) else { throw PaykitTakeBack.NoBackup() }
                return backup
            },
            closeWallet: { [lifecycle] in try await lifecycle.shutdown(then: $0) },
            mayRestore: { await Self.mayRestore(identity, enrollment) },
            forgetLists: { await PaykitContactLists.shared.takenOver() },
            restore: { backup in
                guard let session = await Self.homeserverSession(of: enrollment, .shared), let dispatchOrigin = Env.paykitDispatchOrigin
                else { throw PaykitRequestsError.walletUnavailable }
                let store = try PaykitWalletStore(directory: Env.paykitStorage)
                let host = try await Self.closedWalletHost(store: store, identity: identity, session: session)
                try await Self.enrollmentFlow(
                    host, store: store, attempt: PaykitOpenAttempt(), identity: enrollment.identity ?? identity, peer: peer,
                    dispatchOrigin: dispatchOrigin
                ).takeBack(backup)
            },
            openWallet: { [self] in await start() }
        ).run()
    }

    /// Starts the account again at its server, which lost it. Only the user's tap calls it. Paykit goes on with a start that had
    /// begun when it is asked for the same loss again. False without one to begin, as while another one runs, and when a sign-out or
    /// wipe came before its end.
    @discardableResult
    static func startAccountAgain(
        _ lost: PaykitAccountLoss = .shared,
        start: (AccountLoss?) async throws -> Void = { try await PaykitAppApproval().startAccountAgain($0) },
        isLeaving: () async -> Bool = { await !allowsOpen() },
        pushEnded: @MainActor () -> Void = { PaykitPushRegistration.shared.forgetRegistration() }
    ) async throws -> Bool {
        guard let begun = lost.begin() else { return false }
        // Either way the next read tells how the account stands, also after a start whose answer was lost.
        defer { retryWaker.wake() }
        do {
            try await start(begun.loss)
        } catch {
            Logger.warn("The Paykit account not started again: \(describe(error))", context: context)
            let isCurrent = isManagedElsewhere(error) ? lost.ended(.inRing(begun.loss), at: begun.version) : lost.failed(at: begun.version)
            guard isCurrent, await !isLeaving() else { return false }
            throw error
        }
        // The registration for request notifications went with the account.
        await pushEnded()
        guard lost.ended(.none, at: begun.version) else { return false }
        return await !isLeaving()
    }

    /// A read of the feed that began at `version` found the account running. If it was lost before, the registration for request
    /// notifications went with it, whoever started the account again.
    static func accountRuns(
        at version: Int, _ lost: PaykitAccountLoss = .shared,
        pushEnded: @MainActor () -> Void = { PaykitPushRegistration.shared.forgetRegistration() }
    ) async {
        if lost.found(.none, at: version) {
            await pushEnded()
        }
    }

    private static let newestBackupWanted = OSAllocatedUnfairLock(initialState: false)

    /// Whether the user asked for this phone to go on with the wallet, whichever phone stored the backup.
    static var takesNewestBackup: Bool {
        newestBackupWanted.withLock { $0 }
    }

    /// Carries on here in the place of a store that can't be read, with whatever the wallet backup has now.
    static func openWithNewestBackup(
        addRecords: () async throws -> Void = { try await BackupService.shared.addStoredPaykitRecords() },
        start: () async -> Error? = { await shared.start() }
    ) async throws {
        try await addRecords()
        newestBackupWanted.withLock { $0 = true }
        let failure = await start()
        // No later opening takes another phone's wallet by itself.
        newestBackupWanted.withLock { $0 = false }
        if let failure {
            throw failure
        }
    }

    /// Whether the wallet may still be restored as `enrollment` of `identity`: while the backup was read, the user may have
    /// signed out, or a wipe may have begun or ended.
    static func mayRestore(_ identity: String, _ enrollment: PaykitEnrollmentState) async -> Bool {
        guard await allowsOpen(), PubkyPublicKeyFormat.matches(heldIdentity(), identity) else { return false }
        return Self.enrollment(of: identity) == enrollment
    }

    static let operations = PaykitWalletLifecycle<NativeWallet>.Operations(
        open: { try await PaykitWalletService.openWallet($0) },
        close: { wallet in await close { try await wallet.shutdown() } },
        leave: { wallet in
            await close {
                // The leave ends the same for one another phone took over, whose copy in the backup has to stay. It stays too when
                // the wallet can't tell.
                if await (try? wallet.paused() != nil) ?? true {
                    PaykitWalletPause.shared.set(true)
                }
                // Nothing told of it yet where the wallet opened for this alone.
                if await (try? wallet.accountLoss() != nil) ?? false {
                    leavesLostAccount.withLock { $0 = true }
                }
                let outcome = try await wallet.leaveDispatch(limitMs: UInt64(leaveLimit.components.seconds) * 1000)
                leaveAnswer.withLock { $0 = outcome }
                if outcome == .takenOver {
                    // Nothing told this phone before.
                    PaykitWalletPause.shared.set(true)
                }
                Logger.info("Asked to leave the identity of a deleted profile: \(outcome)", context: PaykitWalletService.context)
            }
        },
        identityLeaves: { await takeBackAtSignOut(from: $0) },
        deletedProfileLeaves: { await takeBackAtSignOut(from: $0, endsDeletion: true) },
        leaveAsked: { PaykitNoticeDelivery.identityLeaves() },
        leaving: {
            // Neither its requests nor its contacts' names show from here on, however long the rest takes. The lists wait for no payment any
            // more, none starts, and none is told.
            PaykitPushContext.suspend(identity: openWalletIdentity)
            PaykitNoticeDelivery.identityLeaves()
            PaykitAutomaticPayments.shared.identityLeaves()
            PaykitScreenReads.shared.identityLeaves()
            feedReads.closed()
            NotificationCenter.default.post(name: PaykitWalletRequests.changedNotification, object: nil)
            NotificationCenter.default.post(name: PaykitWalletAllowances.changedNotification, object: nil)
        },
        isOfAnother: { isOfAnother() },
        identity: { heldIdentity() },
        otherLeaves: { _ in await backUpLastChanges(in: RemoteCleanup()) },
        otherClosed: {
            PaykitRingNote.forgetOthers(than: heldIdentity())
            // Its messages about payments too, which the pubky signed in meanwhile isn't to read.
            await ToastWindowManager.shared.removePaymentToasts()
            await forgetIdentityState()
        },
        feed: { wallet, attempt in
            let finishRestore = unfinishedRestore.withLock { finish in
                defer { finish = nil }
                return finish
            }
            // Where another phone took over, it signs too. `useThisPhone` begins the restore anew.
            if let finishRestore, !PaykitWalletPause.shared.stands {
                // The close waits for its call as for every other the identity's key signs.
                Task { await finishRestore() }
            }
            await PaykitWalletService.runFeed(wallet, attempt: attempt)
        },
        removeStore: {
            try PaykitWalletService.removeStore()
            try PaykitWalletService.remove(PaykitRingRemoval.endedStorage)
            // A sign-in through Pubky Ring removes its own as it ends, but can't say that it failed.
            try PaykitWalletService.remove(PaykitRingWallet.pendingStorage)
        },
        opened: {
            PaykitAutomaticPayments.shared.walletOpened()
            NotificationCenter.default.post(name: PaykitWalletService.walletOpenedNotification, object: nil)
            // The stored requests are readable now, even before a receive brings anything new.
            NotificationCenter.default.post(name: PaykitWalletRequests.changedNotification, object: nil)
            // Also of one that opens again on the app's return, for which nothing calls `start`.
            Task { await shared.checkSession() }
        },
        unreached: { PaykitWalletStarts.setUnreached($0) },
        nothingToOpen: { await forgetReminders() },
        endFeedWait: { feedWaker.reset() },
        // A closed or wiped wallet's reads count for nothing.
        feedEnded: {
            closedSigningWallet.withLock { $0 = nil }
            unfinishedRestore.withLock { $0 = nil }
            feedReads.closed()
            PaykitPaymentResumes.shared.forget()
            PaykitStoreBackups.shared.closed()
            // The screens empty, also when the wallet opens again: it can be another one, or this one restored.
            NotificationCenter.default.post(name: PaykitWalletRequests.changedNotification, object: nil)
            NotificationCenter.default.post(name: PaykitWalletAllowances.changedNotification, object: nil)
        },
        drain: { await drain() },
        away: {
            unfinishedRestore.withLock { $0 = nil }
            feedReads.away()
            PaykitStoreBackups.shared.closed()
        }
    )

    /// Returns once nothing the closed wallet started writes any more.
    static func drain(
        contacts: PaykitWalletContacts = .shared, toldPayments: PaykitToldPayments = PaykitAppOutcomeEffects.live.toldPayments
    ) async {
        // They note who is gone in the store, which a wipe removes next. The closed wallet refuses what they still ask of it.
        await contacts.changesEnded()
        await PaykitContactLists.shared.passEnded()
        await PaykitWalletRequests.shared.walletClosed()
        await PaykitWalletAllowances.shared.changesSettled()
        await PaykitAutomaticPayments.shared.ended()
        await toldPayments.settled()
        PaykitNoticeDelivery.walletClosed()
        PaykitPaymentWaits.setClosing(false)
    }

    private static func close(_ end: () async throws -> Void) async {
        PaykitWalletRequests.shared.endRetries()
        let signingWallet = openSigningWallet.withLock { open in
            defer { open = nil }
            return open
        }
        signingWallet?.close()
        PaykitAutomaticPayments.shared.stop()
        // Until the drain ends: a payment still waiting for its Lightning outcome stops waiting, so the close isn't held.
        PaykitPaymentWaits.setClosing(true)
        await PaykitContactLists.shared.walletClosed()
        do {
            try await end()
        } catch {
            Logger.warn("Paykit wallet shutdown failed: \(describe(error))", context: context)
        }
        await signingWallet?.callsEnded()
        closedSigningWallet.withLock { $0 = signingWallet }
        openStore.withLock { $0 = nil }
        openMethod.withLock { $0 = nil }
    }

    /// What is left to do for a restored wallet beside its feed. It holds the wallet's store, so a close drops it.
    static let unfinishedRestore = OSAllocatedUnfairLock<(@Sendable () async -> Void)?>(initialState: nil)

    /// The wallet installed for `identity`, opened only for its end while none is open, as before the node started: to withdraw
    /// its public endpoints and the contacts' payment lists, and with `appLeaves` to leave. It pays nothing. Nil when it has
    /// nothing left to do, no wallet is installed for the identity or no session is left to write with.
    private static func openForWithdrawal(
        of identity: String?, appLeaves: Bool, session: (PaykitEnrollmentState) async -> String?
    ) async -> NativeWallet? {
        guard let identity, let enrollment = Self.enrollment(of: identity), let appId = enrollment.appId,
              await opensOnceMore(enrollment, of: identity, appLeaves: appLeaves),
              FileManager.default.fileExists(atPath: PaykitWalletStore.databaseUrl(in: Env.paykitStorage).path),
              let session = await session(enrollment)
        else { return nil }
        do {
            let store = try PaykitWalletStore(directory: Env.paykitStorage)
            return try await closedWalletHost(store: store, identity: identity, session: session).load(appId: appId)
        } catch {
            Logger.warn("Paykit wallet not opened to withdraw what it shares: \(describe(error))", context: context)
            return nil
        }
    }

    /// The host for one call on the wallet of `identity` while it isn't open in the app. It pays nothing.
    private static func closedWalletHost(store: PaykitWalletStore, identity: String, session: String) async throws -> WalletHost {
        try await PubkySessionService.shared.configureClient()
        return try walletHost(
            store: store, homeserver: PaykitHomeserver(sessionSecret: { PubkyPublicKeyFormat.matches($0, identity) ? session : nil }),
            method: PaykitWakePaymentMethod()
        )
    }

    /// Whether the closed wallet of `identity` opens for its end: with something left to withdraw, and always for an app that
    /// leaves for good, since only the wallet knows whether another phone took over. One that Pubky Ring removed has left.
    static func opensOnceMore(
        _ enrollment: PaykitEnrollmentState, of identity: String, appLeaves: Bool,
        push: PaykitPushContext.Store? = PaykitPushContext.store, endpoints: PaykitPublicEndpoints = .shared, lists: PaykitContactListFile = .live
    ) async -> Bool {
        guard let appId = enrollment.appId else { return false }
        if !enrollment.isRemoved, let key = PubkyPublicKeyFormat.normalized(identity),
           push?.mayBeRegistered(.init(identity: key, appId: appId)) == true
        {
            return true
        }
        if appLeaves, !enrollment.isRemoved {
            return true
        }
        return await hasLeftToWithdraw(of: identity, appId: appId, endpoints: endpoints, lists: lists)
    }

    /// Whether the endpoints this app of `identity` published aren't down yet, or a contact may still hold a payment list of it.
    static func hasLeftToWithdraw(
        of identity: String, appId: Data, endpoints: PaykitPublicEndpoints = .shared, lists: PaykitContactListFile = .live
    ) async -> Bool {
        guard await endpoints.isTakenDown(identity: identity, appId: appId) else { return true }
        return (try? lists.load())?.hasListsToWithdraw(of: identity, appId: appId) ?? false
    }

    /// The enrollment kept on this phone when it is `identity`'s. A sign-out leaves it here, so it can also be that of
    /// an identity that left before, whose endpoints and lists are not for the next one to withdraw.
    static func enrollment(of identity: String) -> PaykitEnrollmentState? {
        guard let state = try? KeychainPaykitEnrollmentStateStore().load(),
              PubkyPublicKeyFormat.matches(state.identity, identity),
              state.scopes == PaykitSdkEnrollmentSteps.scopes.recordKey
        else { return nil }
        return state
    }

    /// The session an installed wallet writes with: the one Ring granted it, else the identity's own. A wipe before
    /// this launch restored the session, as from the PIN screen, uses the stored one.
    static func homeserverSession(of state: PaykitEnrollmentState, _ sessions: PubkySessionService) async -> String? {
        if let ringSession = state.ringSession {
            return ringSession
        }
        let session = try? await sessions.currentOrStoredSession()
        // The session names the raw key, the enrollment the prefixed one.
        guard let session, PubkyPublicKeyFormat.matches(session.publicKey, state.identity) else { return nil }
        return session.sessionSecret
    }

    private static func removeStore() throws {
        try remove(Env.paykitStorage)
        storeRemoved()
        PaykitAutomaticPayments.shared.forgetRemovals()
        PaykitContactListFile.live.removed()
    }

    /// What the app keeps in memory of a removed store's requests and Allowances goes with it.
    static func storeRemoved() {
        PaykitWalletRequests.shared.storeRemoved()
        PaykitSentRequestFile.removeKept()
        PaykitInvoiceHashes.removeAll()
        PaykitAppOutcomeEffects.live.toldPayments.forget()
        PaykitWalletAllowances.shared.reset()
        PaykitAutomaticPayments.shared.reset()
        Task { @MainActor in PaykitActionsUnderWay.shared.reset() }
    }

    private static func remove(_ directory: URL) throws {
        if FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.removeItem(at: directory)
        }
    }

    /// The Paykit app that a phone without one goes on with. One whose profile the user deleted on this phone is over for it.
    static func restorableBackup(
        of identity: Data, backups: PaykitStoreBackups = .shared,
        stored: (Data) async throws -> PaykitStoreBackup.Store? = { try await BackupService.shared.storedPaykitStore(of: $0) }
    ) async throws -> PaykitStoreBackup.Store? {
        guard let backup = try await stored(identity), try !backups.isOfDeletedProfile(backup) else { return nil }
        return backup
    }

    /// What opening must clear before it enrolls anew.
    struct StoreReset: Equatable {
        var removeStore = false
        var dropMarker = false
        /// Another app of the same pubky comes in the place of the marker's, and goes on with what Bitkit itself keeps beside the store.
        var enrollsAnew = false
    }

    static func storeReset(
        state: PaykitEnrollmentState?,
        identity: String,
        scopes: String = PaykitSdkEnrollmentSteps.scopes.recordKey,
        storeExists: Bool,
        databaseExists: Bool,
        // Whether the store of the marker's app was set aside for the next app of the pubky.
        isSetAside: Bool
    ) -> StoreReset {
        guard let state else {
            // No marker on this device: the store was copied or restored, so it never goes live.
            return StoreReset(removeStore: storeExists)
        }
        if !state.matches(identity: identity, scopes: scopes) {
            // Another identity's wallet, one enrolled with other scopes, or a marker saved before either was recorded.
            return StoreReset(removeStore: storeExists, dropMarker: true, enrollsAnew: PubkyPublicKeyFormat.matches(state.identity, identity))
        }
        if state.appId != nil, !databaseExists {
            // The marker came back without its store (a device backup restored here, or a reinstall); files left beside
            // the missing database go too. Or Bitkit was closed before the next app's marker was saved.
            return StoreReset(removeStore: storeExists, dropMarker: true, enrollsAnew: isSetAside)
        }
        return StoreReset()
    }

    /// Clears what `reset` says about the marker `state`, and nothing once `attempt` ended or the marker is another one. The requests
    /// `endedApp` left open end with its store.
    static func clear(_ reset: StoreReset, of state: PaykitEnrollmentState?, endedApp: Data? = nil, attempt: PaykitOpenAttempt) throws {
        guard reset != StoreReset() else { return }
        let store = KeychainPaykitEnrollmentStateStore()
        var givenUpSession: String?
        try attempt.write {
            try store.changing {
                let marker = try store.load()
                guard marker == state else { throw CancellationError() }
                var next: PaykitEnrollmentState?
                if reset.enrollsAnew, let marker, let identity = marker.identity {
                    next = try .fresh(identity: identity, scopes: PaykitSdkEnrollmentSteps.scopes.recordKey)
                    next?.keepWhatIsKnown(ofPubkyIn: marker)
                } else if reset.dropMarker, let marker, marker.isSessionRefused == true, let identity = marker.identity {
                    // Without it, the next start would sign in with the own key again.
                    next = try .fresh(identity: identity, scopes: PaykitSdkEnrollmentSteps.scopes.recordKey)
                    next?.keepWhatIsKnown(ofPubkyIn: marker)
                }
                // Also without a store, which a start that was cut short can have set aside already.
                if reset.removeStore || next != nil {
                    // Before the wallet backup keeps them, which doesn't say which app sent one.
                    if let endedApp {
                        PaykitWalletRequests.shared.appWasRemoved(endedApp)
                    } else if let marker, let next {
                        keepSentRequests(of: marker, replacedBy: next)
                    }
                    keepBackedUpRecords()
                    try PaykitRingRemoval.setStoreAside(of: marker, for: next.map { ($0.identity, Env.paykitStorage) })
                    if next == nil {
                        try removeStore()
                    } else {
                        storeRemoved()
                        PaykitContactListFile.live.removed()
                    }
                }
                if let next {
                    try store.save(next)
                } else if reset.dropMarker {
                    try Keychain.delete(key: .paykitEnrollment)
                }
                if AdoptedPubkyReference.current == nil, next != nil || reset.dropMarker {
                    givenUpSession = marker?.ringSession
                }
            }
        }
        endGivenUpSession(givenUpSession)
    }

    /// Ends, on the server, the session Ring granted an app of Bitkit's own pubky that another one replaces.
    static func endGivenUpSession(_ session: String?) {
        guard let session else { return }
        let revoke = revokeRingSession
        Task.detached { await endOnServer(session, revoke) }
    }

    /// Forgets the enrollment of `marker`, whose store goes with the next opening. It stays where Bitkit keeps something beside that
    /// store, which an app before it left.
    static func endRefusedEnrollment(_ marker: PaykitEnrollmentState, attempt: PaykitOpenAttempt) throws {
        guard !PaykitRingRemoval.hasOwnFiles() else {
            if AdoptedPubkyReference.current == nil {
                try? attempt.write { keepSignedElsewhere(in: marker) }
            }
            return
        }
        try attempt.write {
            // Before the drop, so a kill in between loses nothing. Where it can't be saved, the enrollment stays and the next start asks again.
            if AdoptedPubkyReference.current == nil, let identity = marker.identity {
                do {
                    try PaykitRingNote.save(identity) { $0.isSignedElsewhere = true }
                } catch {
                    // The marker that stays says it then: a sign-in asks before the enrollment is tried again.
                    keepSignedElsewhere(in: marker)
                    throw error
                }
            }
            try clear(StoreReset(dropMarker: true), of: marker, attempt: attempt)
        }
    }

    /// Says in `marker`, as far as that can be saved, that another installation signs for its pubky, unless another one took its place.
    private static func keepSignedElsewhere(in marker: PaykitEnrollmentState) {
        let store = KeychainPaykitEnrollmentStateStore()
        try? store.changing {
            guard try store.load() == marker else { return }
            var kept = marker
            kept.isSignedElsewhere = true
            try store.save(kept)
        }
    }

    /// Before `next`, of the same pubky, takes the place of an app that wasn't removed: its identity still lists that, so what it sent
    /// can be paid.
    static func keepSentRequests(of marker: PaykitEnrollmentState, replacedBy next: PaykitEnrollmentState) {
        guard !marker.isRemoved, let appId = marker.appId ?? marker.replaced?.appId, PubkyPublicKeyFormat.matches(marker.identity, next.identity)
        else { return }
        PaykitWalletRequests.shared.appWasRemoved(appId, endsSent: false)
    }

    /// Whether the app shows Recovery Mode, which opens no wallet and closes one that was open before it.
    @MainActor static var isRecoveryModeShown = false {
        didSet {
            if isRecoveryModeShown, !oldValue {
                Task { await shared.shutdown(identityLeaves: false) }
            }
        }
    }

    /// Whether the wallet backup's copy of the identity's Paykit app is to be restored: when this device has none, its store
    /// went missing or can't be read included. An enrollment under way goes on, and one that has to ask for other scopes starts anew,
    /// as does the one in the place of an app whose store was set aside.
    static func restoresBackup(
        state: PaykitEnrollmentState?, identity: String, scopes: String = PaykitSdkEnrollmentSteps.scopes.recordKey, databaseExists: Bool,
        isSetAside: Bool
    ) -> Bool {
        guard let state, PubkyPublicKeyFormat.matches(state.identity, identity) else { return true }
        return state.scopes == scopes && (state.replaced != nil || state.appId != nil && !databaseExists && !isSetAside)
    }

    /// The one gate every start passes: a sign-out, reset, wipe or profile deletion is taking the identity's keys and
    /// session away, so a start meanwhile opens nothing. A wipe that failed part way keeps its gate up until it is
    /// retried, though its session hold has ended. A wallet restore still pending opens nothing either, as the signer its
    /// backup names may be missing here until it ends. In Recovery Mode it stays closed too.
    static func allowsOpen() async -> Bool {
        guard await !PubkySessionService.shared.isTeardownRunning, !BackupService.shared.hasPendingWalletRestore() else { return false }
        return await MainActor.run {
            WipeCoordinator.shared.allowsWalletWork && !PubkyProfileManager.isProfileDeletionInFlight && !isRecoveryModeShown
        }
    }

    /// The key of the identity the wallet opens for: Bitkit's own, or for a pubky linked from Pubky Ring the one Ring shares,
    /// read each time and never kept.
    static func heldSecretKeyHex(
        adopted: (sourceApp: String, pubky: String)? = AdoptedPubkyReference.current,
        storedKey: () -> String? = { try? Keychain.loadString(key: .pubkySecretKey) },
        sharedKey: (String, String) -> String? = SharedPubkyKeychain.loadSecret
    ) -> String? {
        try? readSecretKeyHex(adopted: adopted, storedKey: storedKey, sharedKey: sharedKey)
    }

    /// As `heldSecretKeyHex`, but a key that can't be read now throws.
    static func readSecretKeyHex(
        adopted: (sourceApp: String, pubky: String)? = AdoptedPubkyReference.current,
        storedKey: () throws -> String? = { try Keychain.loadString(key: .pubkySecretKey) },
        sharedKey: (String, String) throws -> String? = { try SharedPubkyKeychain.readSecret(sourceApp: $0, pubky: $1) }
    ) throws -> String? {
        let key = if let adopted {
            try sharedKey(adopted.sourceApp, adopted.pubky)
        } else {
            try storedKey()
        }
        guard let key, !key.isEmpty else { return nil }
        return key
    }

    /// The key that signs for a pubky made in Bitkit; nil for one Pubky Ring signs for. Throws when it can't be read now, and
    /// when a sign-out took it away meanwhile: neither says that there is no signer.
    static func signerKeyHex(
        adopted: (sourceApp: String, pubky: String)?,
        storedKey: () throws -> String? = { try Keychain.loadString(key: .pubkySecretKey) }
    ) throws -> String? {
        guard adopted == nil else { return nil }
        guard let key = try storedKey(), !key.isEmpty else { throw CancellationError() }
        return key
    }

    /// The identity signed in on this phone: the pubky linked from Pubky Ring, else the one whose key Bitkit holds.
    static func heldIdentity() -> String? {
        if let adopted = AdoptedPubkyReference.current {
            return PubkyPublicKeyFormat.normalized(adopted.pubky)
        }
        return heldSecretKeyHex().flatMap { try? PubkyProfileManager.publicKeyFromSecretKey($0) }
    }

    /// Where Pubky Ring finds the ID Bitkit signs a pubky's account with, after a call that opens the wallet or signs: shared once
    /// it succeeds, taken back when Paykit answers that another installation signs. Any other answer doesn't say, so the entry stays.
    /// A pubky made in Bitkit keeps none while that answer is noted, as its wallet opens without signing.
    static func sharingSignerId<Wallet>(
        _ signerIds: PaykitSignerIdStore, attempt: PaykitOpenAttempt, adopted: (sourceApp: String, pubky: String)?, identity: String,
        store: PaykitEnrollmentStateStore = KeychainPaykitEnrollmentStateStore(), open: () async throws -> Wallet
    ) async throws -> Wallet {
        guard let pubky = sharingPubky(adopted: adopted, identity: identity) else { return try await open() }
        do {
            let wallet = try await open()
            // Not once a sign-out or wipe ended the attempt: the entry goes with the identity.
            try? attempt.write {
                let marker = adopted == nil ? try store.load() : nil
                if let marker, marker.isSignedElsewhere == true, PubkyPublicKeyFormat.matches(marker.identity, pubky) {
                    SharedRingEntry.signerId.remove(for: pubky)
                } else {
                    if adopted == nil {
                        PaykitRingNote.forget(\.isSignedElsewhere)
                    }
                    if let signerId = try signerIds.load() {
                        SharedRingEntry.signerId.share(signerId.hex, for: pubky)
                    }
                }
            }
            return wallet
        } catch let error as WalletError where saysSignedElsewhere(error, signerIds, adopted: adopted) {
            noteRefusal(of: pubky, attempt: attempt, adopted: adopted)
            throw error
        }
    }

    /// Whether `error` says that another installation signs for the identity. `SignerRestoreRequired` says so only of a pubky made in
    /// Bitkit whose signer this store never was, as on a Bitkit updated after Ring took over. With a signer ID kept, or while the
    /// wallet is paused, it says that the repair didn't happen.
    static func saysSignedElsewhere(
        _ error: Error, _ signerIds: PaykitSignerIdStore, adopted: (sourceApp: String, pubky: String)?
    ) -> Bool {
        guard case WalletError.SignerRestoreRequired = error else { return isManagedElsewhere(error) }
        guard adopted == nil, !PaykitWalletPause.shared.stands else { return false }
        do {
            return try signerIds.load() == nil
        } catch {
            return false
        }
    }

    /// Paykit answered that another installation signs for `pubky`.
    private static func noteRefusal(of pubky: String, attempt: PaykitOpenAttempt, adopted: (sourceApp: String, pubky: String)?) {
        // As above: the entry of a sign-in made since stays.
        try? attempt.write {
            SharedRingEntry.signerId.remove(for: pubky)
            if adopted == nil {
                PaykitRingNote.update(pubky) { $0.isSignedElsewhere = true }
            }
        }
    }

    /// Keeps who signs for `identity`, as Paykit answered last. The signer ID goes back where another installation does.
    static func noteSigner(
        isElsewhere: Bool, of identity: String, attempt: PaykitOpenAttempt,
        store: PaykitEnrollmentStateStore = KeychainPaykitEnrollmentStateStore()
    ) throws {
        try? attempt.write {
            if isElsewhere {
                SharedRingEntry.signerId.remove(for: identity)
            }
            if AdoptedPubkyReference.current == nil {
                if isElsewhere {
                    PaykitRingNote.update(identity) { $0.isSignedElsewhere = true }
                } else {
                    PaykitRingNote.forget(\.isSignedElsewhere)
                }
            }
        }
        try store.noteSigner(isElsewhere: isElsewhere)
    }

    /// The pubky Bitkit tells Ring about: the one linked from it, or its own.
    private static func sharingPubky(adopted: (sourceApp: String, pubky: String)?, identity: String) -> String? {
        guard let adopted else { return identity }
        return adopted.sourceApp == SharedPubkyKeychain.ringSourceApp ? adopted.pubky : nil
    }

    /// Shares the app of a pubky with Ring, whoever manages the pubky.
    static func shareApp(_ appId: Data, attempt: PaykitOpenAttempt, adopted: (sourceApp: String, pubky: String)?, identity: String) {
        guard let pubky = sharingPubky(adopted: adopted, identity: identity) else { return }
        // Not once a sign-out or wipe ended the attempt: the entry goes with the identity.
        try? attempt.write { SharedRingEntry.app.share("\(appId.hex):\(PubkySessionService.clientID)", for: pubky) }
    }

    /// The host of the app's wallet, which pays with `method`.
    static func walletHost(store: PaykitWalletStore, homeserver: PaykitHomeserver, method: PaymentMethod) throws -> WalletHost {
        try WalletHost(
            store: store,
            homeserver: homeserver,
            method: method,
            declaration: PaykitWalletPaymentMethod.declaration,
            endpoints: PaykitWalletPaymentMethod.endpoints,
            // Public endpoints are signed into the app record, which only a publishing app keeps on the Homeserver.
            config: WalletConfig(publishesRecord: true)
        )
    }

    /// The app's own payment method, which pays while the wallet is open.
    static func paymentMethod(
        usdt: PaykitUsdtRail = PaykitUsdtLiveRail.shared,
        usdtContacts: PaykitUsdtContacts = .live,
        usdtRecordedBefore: @escaping @Sendable () throws -> Set<String> = { try LegacyPaykitWalletBackup.recordedUsdtTransfers() },
        isWalletOpen: @escaping @Sendable () -> Bool
    ) -> PaykitWalletPaymentMethod {
        PaykitWalletPaymentMethod(
            rails: PaykitLivePaymentRails.shared,
            usdt: usdt,
            onUsdtReceived: { attemptId, proof, payment in
                if let attemptId {
                    PaykitWalletRequests.shared.usdtReceived(attemptId: attemptId, payment)
                }
                do {
                    try usdtContacts.set(PaykitWalletContacts.publicKey(proof.payer), forTransfer: payment.transfer, of: proof.payee)
                } catch {
                    Logger.warn("The contact of a received USDT payment not saved: \(describe(error))", context: context)
                }
            },
            onVerified: { PaykitWalletRequests.shared.paymentVerified(attemptId: $0, payments: $1) },
            usdtRecordedBefore: usdtRecordedBefore,
            isWalletOpen: isWalletOpen
        )
    }

    private static func openWallet(_ attempt: PaykitOpenAttempt) async throws -> NativeWallet? {
        let marker = PaykitAttemptStateStore(base: KeychainPaykitEnrollmentStateStore(), attempt: attempt)
        do {
            return try await PaykitUnreadableStore.replacing(marker: marker, leaving: { old in
                guard let session = old.ringSession else { return }
                let revoke = revokeRingSession
                Task.detached { await endOnServer(session, revoke) }
            }, { try await openStoredWallet(attempt) })
        } catch let removed as PaykitRingRemoval.RemovedByRing {
            NotificationCenter.default.post(name: PaykitRingRemoval.removedNotification, object: nil)
            throw removed
        }
    }

    private static func openStoredWallet(_ attempt: PaykitOpenAttempt) async throws -> NativeWallet? {
        unfinishedRestore.withLock { $0 = nil }
        guard await allowsOpen(), PaykitFeatureFlags.isUIEnabled, let dispatchOrigin = Env.paykitDispatchOrigin else { return nil }
        // Read once, so one open never mixes two identities.
        let adopted = AdoptedPubkyReference.current
        if try PaykitRingRemoval.stands(for: adopted?.pubky) {
            throw PaykitRingRemoval.RemovedByRing()
        }
        if adopted == nil {
            // By the own key alone: a link made meanwhile must not have its removed app replaced, which waits for Ring.
            let own = heldSecretKeyHex(adopted: nil).flatMap { try? PubkyProfileManager.publicKeyFromSecretKey($0) }
            try Self.replaceRemovedApp(of: own)
        }
        if let marker = try KeychainPaykitEnrollmentStateStore().load(), PubkyPublicKeyFormat.matches(
               marker.identity,
               adopted?.pubky ?? heldIdentity()
           ),
           try await !shared.ringSignIn.bringStore(of: marker, attempt: attempt)
        {
            return nil
        }
        if let identity = adopted.flatMap({ PubkyPublicKeyFormat.normalized($0.pubky) }),
           let opened = try await PaykitRingWallet.open(pubky: identity, adopted: adopted, attempt: attempt)
        {
            opens(
                signingWallet(opened.wallet, host: opened.host, publicKey: identity, store: opened.store), store: opened.store,
                method: opened.method
            )
            await noteOpened(opened.wallet, identity: identity, adopted: adopted, attempt: attempt)
            return opened.wallet
        }
        let stateStore = PaykitAttemptStateStore(base: KeychainPaykitEnrollmentStateStore(), attempt: attempt)
        guard let secretKeyHex = heldSecretKeyHex(adopted: adopted) else {
            guard let adopted, try waitsForRing(adopted, stateStore, attempt: attempt) else { return nil }
            throw PaykitRingRemoval.RemovedByRing()
        }
        let identity = try PubkyProfileManager.publicKeyFromSecretKey(secretKeyHex)
        let fileManager = FileManager.default
        let state = try stateStore.load()
        let databaseExists = fileManager.fileExists(atPath: PaykitWalletStore.databaseUrl(in: Env.paykitStorage).path)
        let isSetAside = PaykitRingRemoval.isSetAside(state)
        let restoresBackup = restoresBackup(state: state, identity: identity, databaseExists: databaseExists, isSetAside: isSetAside)
        try clear(storeReset(
            state: state, identity: identity, storeExists: fileManager.fileExists(atPath: Env.paykitStorage.path), databaseExists: databaseExists,
            isSetAside: isSetAside
        ), of: state, attempt: attempt)
        if restoresBackup, state?.replaced != nil {
            try setAside(for: state, attempt: attempt)
        }
        try attempt.check()
        if Self.isEnrolled(state, identity: identity, databaseExists: databaseExists) {
            try await askForSession(secretKeyHex: secretKeyHex)
        } else {
            try await PubkySessionService.shared.ensureDispatchSession(secretKeyHex: secretKeyHex)
        }
        try attempt.check()

        var identitySecret = secretKeyHex.hexaData
        defer { identitySecret.resetBytes(in: 0 ..< identitySecret.count) }
        let peer = try PaykitWalletContacts.peer(identity)
        let signerIds = PaykitSignerIdStore.backedUp(attempt, identity: peer)
        var opensWith: (host: WalletHost, store: PaykitWalletStore, method: PaykitWalletPaymentMethod)?
        let opening = PaykitWalletOpening(
            adopted: adopted,
            flow: {
                let store = try PaykitUnreadableStore.store(in: Env.paykitStorage)
                let method = paymentMethod(isWalletOpen: { attempt.isCurrent })
                let host = try walletHost(store: store, homeserver: .app(of: attempt), method: method)
                opensWith = (host, store, method)
                var flow = enrollmentFlow(
                    host, store: store, attempt: attempt, identity: identity, peer: peer, dispatchOrigin: dispatchOrigin
                )
                if adopted == nil, let takeOver = PaykitManageHere.takeOverUnderWay, PubkyPublicKeyFormat.matches(takeOver.identity, identity) {
                    flow.takeOver = takeOver
                }
                return flow
            },
            backup: {
                guard restoresBackup else { return nil }
                if let replaced = state?.replaced {
                    return try await backup(for: replaced, of: peer, attempt: attempt)
                }
                let backup = try await restorableBackup(of: peer)
                try attempt.check()
                return backup
            },
            endRefused: { try endRefusedEnrollment($0, attempt: attempt) },
            removeStore: { endedApp in
                try clear(
                    StoreReset(removeStore: true, dropMarker: true, enrollsAnew: true), of: stateStore.load(), endedApp: endedApp, attempt: attempt
                )
            }
        )
        let opened = try await sharingSignerId(signerIds, attempt: attempt, adopted: adopted, identity: identity) {
            do {
                return try await opening.open(identitySecret: identitySecret, restoringSigner: attempt.restoringSigner)
            } catch let unreadable as PaykitUnreadableStore.Unreadable {
                // So the next try gets the store at once.
                opensWith?.store.revoke()
                throw unreadable
            }
        }
        if let opensWith {
            let flow = enrollmentFlow(
                opensWith.host, store: opensWith.store, attempt: attempt, identity: identity, peer: peer, dispatchOrigin: dispatchOrigin
            )
            let signerCare = PaykitSigningWallet.SignerCare(
                restore: { identitySecret in
                    // Where another phone took over, it signs too.
                    guard !PaykitWalletPause.shared.stands else { throw WalletError.SignerRestoreRequired }
                    try await sharingSignerId(flow.signerIds, attempt: attempt, adopted: adopted, identity: identity) {
                        try await flow.repairSigner(identitySecret: identitySecret, restoringSigner: attempt.restoringSigner)
                    }
                },
                keepId: { signerId in
                    guard try flow.signerIds.load() != signerId else { return }
                    try await sharingSignerId(flow.signerIds, attempt: attempt, adopted: adopted, identity: identity) {
                        try flow.signerIds.save(signerId)
                    }
                },
                startAccountAgain: { identitySecret, loss, isFinishing in
                    // Pubky Ring does it for a pubky it manages.
                    guard adopted == nil else { throw WalletError.NotSigner }
                    try await flow.startAccountAgain(identitySecret: identitySecret, loss: loss, isFinishing: isFinishing)
                },
                noteSigner: { try noteSigner(isElsewhere: $0, of: identity, attempt: attempt, store: flow.stateStore) },
                saysElsewhere: { saysSignedElsewhere($0, flow.signerIds, adopted: adopted) },
                takeOverSigning: { identitySecret in
                    guard adopted == nil else { throw WalletError.NotSigner }
                    try await sharingSignerId(flow.signerIds, attempt: attempt, adopted: adopted, identity: identity) {
                        try await flow.takeOverSigning(identitySecret: identitySecret)
                    }
                }
            )
            let signingWallet = signingWallet(
                opened.wallet, host: opensWith.host, publicKey: identity, signerCare: signerCare, store: opensWith.store
            )
            opens(signingWallet, store: opensWith.store, method: opensWith.method)
            if let unfinished = opened.unfinished {
                unfinishedRestore.withLock { $0 = finishing(unfinished, attempt: attempt, adopted: adopted, signingWallet: signingWallet) }
            }
        }
        await noteOpened(opened.wallet, identity: identity, adopted: adopted, attempt: attempt)
        return opened.wallet
    }

    /// Whether the app that is to come in the place of one whose store can't be read waits for Pubky Ring's approval already, as
    /// Bitkit can't even open the backup without the key that Ring shares.
    private static func waitsForRing(
        _ adopted: (sourceApp: String, pubky: String), _ stateStore: PaykitEnrollmentStateStore, attempt: PaykitOpenAttempt
    ) throws -> Bool {
        guard let state = try stateStore.load(), state.replaced != nil, PubkyPublicKeyFormat.matches(state.identity, adopted.pubky),
              try SharedPubkyKeychain.readSecret(sourceApp: adopted.sourceApp, pubky: adopted.pubky) == nil
        else { return false }
        try setAside(for: state, attempt: attempt)
        return try stateStore.waitForRing()
    }

    private static func setAside(for state: PaykitEnrollmentState?, attempt: PaykitOpenAttempt) throws {
        try attempt.write {
            try PaykitUnreadableStore.setAside(for: state)
            storeRemoved()
            PaykitContactListFile.live.removed()
        }
    }

    /// The backup that comes in the place of `replaced`, see `PaykitUnreadableStore.backup`. Where another phone goes on with the app,
    /// this one shows what it shows whenever that happens, with the button that takes the wallet back.
    private static func backup(
        for replaced: PaykitEnrollmentState.ReplacedApp, of identity: Data, attempt: PaykitOpenAttempt
    ) async throws -> PaykitStoreBackup.Store? {
        let stored = try await BackupService.shared.readablePaykitStore(of: identity)
        try attempt.check()
        do {
            return try PaykitUnreadableStore.backup(
                stored, for: replaced, usesThisPhone: takesNewestBackup, isLast: PaykitStoreBackups.shared.isLast
            )
        } catch PaykitRequestsError.walletPaused {
            PaykitWalletPause.shared.set(true)
            throw PaykitRequestsError.walletPaused
        }
    }

    private static func enrollmentFlow(
        _ host: WalletHost, store: PaykitWalletStore, attempt: PaykitOpenAttempt, identity: String, peer: Data, dispatchOrigin: String
    ) -> PaykitEnrollmentFlow<PaykitSdkEnrollmentSteps> {
        PaykitEnrollmentFlow(
            steps: PaykitSdkEnrollmentSteps(enrollment: WalletEnrollment(store: store), host: host),
            stateStore: PaykitAttemptStateStore(base: KeychainPaykitEnrollmentStateStore(), attempt: attempt),
            signerIds: .backedUp(attempt, identity: peer),
            clientId: PubkySessionService.clientID,
            identity: identity,
            dispatchOrigin: dispatchOrigin,
            checkStillWanted: { try attempt.check() },
            onRestored: PaykitStoreBackups.shared.restored
        )
    }

    private static func noteOpened(
        _ wallet: NativeWallet, identity: String, adopted: (sourceApp: String, pubky: String)?, attempt: PaykitOpenAttempt
    ) async {
        feedReads.opened(identity: identity)
        do {
            try await shareApp(wallet.appId(), attempt: attempt, adopted: adopted, identity: identity)
        } catch {
            Logger.warn("Bitkit's app not shared with Pubky Ring: \(describe(error))", context: context)
        }
        do {
            // Known from the store alone, so also without a connection.
            try await PaykitWalletPause.shared.set(wallet.paused() != nil)
        } catch {
            Logger.warn("Not read whether the Paykit wallet is paused: \(describe(error))", context: context)
        }
        await noteLoss(of: wallet)
    }

    /// A loss an earlier read found is told as the wallet opens, before the feed is read. That there is none only a read can say.
    static func noteLoss(of wallet: NativeWallet) async {
        let version = PaykitAccountLoss.shared.version
        do {
            guard let loss = try await wallet.accountLoss() else { return }
            await PaykitAccountLoss.shared.found(state(of: loss), at: version)
        } catch {
            Logger.warn("Not read whether the Paykit account is lost: \(describe(error))", context: context)
        }
    }

    /// Beside the feed, so the wallet opens without waiting for its signer. A failure leaves the restore unfinished, and a
    /// later opening tries again.
    private static func finishing(
        _ flow: PaykitEnrollmentFlow<PaykitSdkEnrollmentSteps>, attempt: PaykitOpenAttempt, adopted: (sourceApp: String, pubky: String)?,
        signingWallet: PaykitSigningWallet
    ) -> @Sendable () async -> Void {
        {
            var identitySecret: Data?
            defer {
                if let count = identitySecret?.count {
                    identitySecret?.resetBytes(in: 0 ..< count)
                }
            }
            let version = PaykitAccountLoss.shared.version
            do {
                identitySecret = try signerKeyHex(adopted: adopted)?.hexaData
                try await signingWallet.run { [identitySecret] _ in
                    try await flow.finishRestore(identitySecret: identitySecret, restoringSigner: attempt.restoringSigner)
                }
            } catch {
                if isSignerStopped(error) {
                    PaykitAccountLoss.shared.signerFound(isStopped: true, at: version)
                }
                Logger.warn("The signer of a restored Paykit wallet isn't back: \(describe(error))", context: context)
            }
        }
    }

    private static func signingWallet(
        _ wallet: NativeWallet, host: WalletHost, publicKey: String, signerCare: PaykitSigningWallet.SignerCare? = nil, store: PaykitWalletStore
    ) -> PaykitSigningWallet {
        PaykitSigningWallet(
            host: host, publicKey: publicKey, signerCare: signerCare, sign: { try await wallet.signStatement(label: $0, fields: $1) },
            revokeStore: { store.revoke() }, continuing: closedSigningWallet.withLock { $0 }
        )
    }

    private static func opens(_ signingWallet: PaykitSigningWallet, store: PaykitWalletStore, method: PaykitWalletPaymentMethod) {
        openSigningWallet.withLock { $0 = signingWallet }
        // `signingWallet` took over what it goes on with.
        closedSigningWallet.withLock { $0 = nil }
        openStore.withLock { $0 = store }
        openMethod.withLock { $0 = method }
    }

    // MARK: - Feed

    /// The store of another identity or other scopes goes, but not what the wallet backup carries of it.
    static func keepBackedUpRecords() {
        do {
            try PaykitBackedUpRecords().keep()
        } catch {
            Logger.warn("The records of a replaced Paykit store not kept: \(describe(error))", context: context)
        }
    }

    static func runFeed(
        _ wallet: NativeWallet, attempt: PaykitOpenAttempt, passes: PaykitSendPasses = sendPasses, resumes: PaykitPaymentResumes = .shared,
        isNodeRunning: @escaping @Sendable () -> Bool = { LightningService.shared.isRunning },
        isPaymentAwaited: @escaping @Sendable () -> Bool = { PaykitAutomaticPayments.shared.isAnyAwaited }
    ) async {
        await withTaskGroup(of: Void.self) { beside in
            if !PaykitWalletPause.shared.stands {
                // Its first read brings what was asked for while no feed ran.
                feedWaker.reset()
                retryWaker.reset()
                feedReads.feedStarted()
                let reads = lastReads.start()
                let publishable = publications.start()
                let firstRead = AsyncStream<Void>.makeStream()
                let wholeReads = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
                let notable = AsyncStream<Int>.makeStream(bufferingPolicy: .bufferingNewest(1))
                let asks = passes.start()
                beside.addTask { await passes.run(asks) { await sendWaiting(wallet) } }
                beside.addTask { await followReads(reads, of: wallet) }
                beside.addTask { await noteFirstRead(after: notable.stream, by: wallet, in: attempt) }
                beside.addTask {
                    await PaykitWalletRequests.shared.showOpenPayments()
                    await openMethod.withLock { $0 }?.followOpenAttempts()
                }
                beside.addTask {
                    for await _ in firstRead.stream {}
                    guard !Task.isCancelled else { return }
                    await followPayments(of: wallet, resumes, passes, isNodeRunning: isNodeRunning, isPaymentAwaited: isPaymentAwaited)
                }
                beside.addTask { await publish(after: publishable, wallet, attempt: attempt, passes, isNodeRunning: isNodeRunning) }
                beside.addTask {
                    // As the wallet opens too: without the Dispatch no read gets to the end, and a restored wallet can have nothing to show
                    // but payments that are on the homeserver.
                    await updateHistory(of: wallet)
                    for await _ in wholeReads.stream {
                        await updateHistory(of: wallet)
                    }
                }
                await followFeed(wallet, attempt: attempt, passes: passes, resumes: resumes) { read in
                    if let read {
                        lastReads.ended(read)
                        if read.showsWhatWasDone {
                            notable.continuation.yield(feedReads.endsLater())
                        }
                        // Behind an event the feed stopped at, a contact can have cancelled what a payment is for.
                        if read.isWhole {
                            firstRead.continuation.finish()
                            wholeReads.continuation.yield()
                        }
                        if let number = read.wholeRead {
                            resumes.feedWasRead(number)
                        }
                    }
                    publications.ended(read)
                }
                beside.cancelAll()
                // The next feed doesn't join a wait on this one.
                feedWaker.reset()
                retryWaker.reset()
                feedReads.feedEnded()
            }
        }
        PaykitWalletStarts.setUnreached(false)
        // Only now, as a Paykit call goes on when its task is cancelled, and what follows it could remind and pay again.
        if PaykitWalletPause.shared.stands, !Task.isCancelled {
            await standStill(wallet)
        }
    }

    /// A read of the feed that what follows it goes by.
    struct FeedRead {
        let end: PaykitFeedReadEnd
        /// The account's, which rises when it starts again.
        let generation: UInt64
        let isReconciled: Bool
        /// The `PaykitAutomaticPayments.reconciliationVersion` that `isReconciled` is from.
        let reconciliationVersion: Int
        /// Nothing more waits behind an event the feed stopped at, which could cancel a request.
        let isWhole: Bool
        /// The number `PaykitPaymentResumes` counts it by, nil when a message still waits, as what decides a payment can be in it.
        let wholeRead: Int?
        /// As in its report.
        let showsWhatWasDone: Bool
        let keepsBatches: Bool
        /// `PaykitAutomaticPayments.goneAtMs` before it.
        let gone: [String: UInt64]
        /// `PaykitAutomaticPayments.awaitingRead` before it.
        let awaitingRead: [String: Int]
    }

    /// All that acts on what a read brought and can wait for the network. It runs beside the feed, so neither what a read brought
    /// nor the next read waits for it, and goes by the last read when several came meanwhile.
    static func followReads(
        _ reads: AsyncStream<FeedRead>, of wallet: NativeWallet, requests: PaykitWalletRequests = .shared,
        automaticPayments: PaykitAutomaticPayments = .shared
    ) async {
        let followed = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        // Ends with this, so a wallet that closes waits for it.
        async let _: Void = requests.followReceived(after: followed.stream, wallet)
        for await read in reads {
            await requests.afterReceive(wallet)
            guard !Task.isCancelled else { return }
            followed.continuation.yield()
            let isReconciled = PaykitAccountLoss.shared.isReconciled(since: read.generation)
            await PaykitWalletAllowances.shared.afterReceive(
                wallet, isComplete: [.complete, .deferred].contains(read.end), reconciledAt: isReconciled ? read.generation : nil
            )
            guard !Task.isCancelled else { return }
            if read.isWhole {
                // The account can be lost since that read, or have started again.
                automaticPayments.afterReceive(
                    wallet, isReconciled: read.isReconciled, at: read.reconciliationVersion, end: read.end,
                    keepsBatches: read.keepsBatches, gone: read.gone, awaitingRead: read.awaitingRead
                )
            }
            await PaykitSubscriptionReminders.refresh { try? await requests.incomingSubscriptions() }
            guard !Task.isCancelled else { return }
        }
    }

    /// Has Paykit read what the homeserver holds of payments that ended long ago, so that it knows what was paid already. Nobody waits
    /// for that, and each call does only a small part: the rest goes on once no payment screen is open, after a later read of the feed.
    /// After a restore it loads those payments, which the lists show as they come.
    private static func updateHistory(of wallet: NativeWallet) async {
        let requests = PaykitWalletRequests.shared
        var isUpdated = false
        var isAnyLoaded = false
        while true {
            await PaykitScreenReads.shared.areDone()
            guard !Task.isCancelled, !PaykitWalletPause.shared.stands, !PaykitStoreBackups.shared.isPayScreenOpen else { break }
            let toLoad = await (try? requests.historyToLoad(of: wallet)) ?? 0
            // The close of the wallet doesn't wait for a homeserver that doesn't answer.
            let goesOn = await withDeadline(.seconds(60)) {
                do {
                    return try await wallet.updateHistory()
                } catch {
                    if !Task.isCancelled {
                        Logger.warn("The history of the payments not updated: \(describe(error))", context: context)
                    }
                    return false
                }
            }
            if toLoad > 0, !Task.isCancelled {
                isAnyLoaded = await requests.showLoaded(wallet) < toLoad || isAnyLoaded
            }
            guard goesOn == true else {
                if !isAnyLoaded, !Task.isCancelled {
                    await requests.noteNoneLoaded(wallet)
                }
                break
            }
            isUpdated = true
        }
        if isUpdated {
            PaykitStoreBackups.shared.historyMoved()
            PaykitWalletReads.shared.expire()
            requests.notifyChanged()
        }
    }

    /// Notes the first read of a new app's feed after one of `reads`, by their numbers, which then shows what was done before. Only that
    /// waits for it. After a failure the next read tries again.
    private static func noteFirstRead(after reads: AsyncStream<Int>, by wallet: NativeWallet, in attempt: PaykitOpenAttempt) async {
        for await read in reads {
            await PaykitScreenReads.shared.areDone()
            // It asks the same server as a read of the feed.
            while let wait = feedReads.askedWait {
                guard await (try? Task.sleep(for: wait)) != nil else { return }
            }
            guard !Task.isCancelled else { return }
            do {
                if try await noteFirstRead(by: wallet, in: attempt) {
                    NotificationCenter.default.post(name: PaykitWalletRequests.changedNotification, object: nil)
                }
                feedReads.ended(late: read)
            } catch {
                Logger.warn("The first read of a Paykit feed not kept: \(describe(error))", context: context)
                feedReads.askedToWait(for: pauseAsked(by: error))
                readFailed(with: error, late: read, in: attempt)
            }
        }
    }

    /// `error` ended a read of the feed, or the question whom the user blocked after it. Has the screens ask for a connection where that
    /// keeps the first read from its end, until which they hide what was done before.
    private static func readFailed(with error: Error, late read: Int? = nil, in attempt: PaykitOpenAttempt) {
        feedReads.ended(late: read)
        let marker = PaykitAttemptStateStore(base: KeychainPaykitEnrollmentStateStore(), attempt: attempt)
        guard couldNotReach(error), (try? marker.load())?.awaitsFirstRead == true else { return }
        PaykitWalletStarts.setUnreached(true)
    }

    /// Notes the first read of a new app's feed, once `wallet` knows whom the user blocked. A read gets to its end without that list
    /// too, which the wallet then has as empty, so this asks the server for it. False when no first read is awaited.
    @discardableResult
    private static func noteFirstRead(by wallet: NativeWallet, in attempt: PaykitOpenAttempt) async throws -> Bool {
        let marker = PaykitAttemptStateStore(base: KeychainPaykitEnrollmentStateStore(), attempt: attempt)
        guard try marker.load()?.awaitsFirstRead == true else { return false }
        _ = try await PaykitWalletContacts.allowList(of: wallet)
        // Before the note, as the screens may still have the empty one.
        PaykitWalletReads.shared.expireAllButPayments()
        try marker.feedWasRead()
        PaykitWalletStarts.setUnreached(false)
        return true
    }

    /// Has Paykit learn how the payments ended. That holds the wallet, so the lists show first, unless they wait for a payment under
    /// an Allowance: how the earlier ones ended counts for that.
    private static func followPayments(
        of wallet: NativeWallet, _ resumes: PaykitPaymentResumes, _ passes: PaykitSendPasses, isNodeRunning: @Sendable () -> Bool,
        isPaymentAwaited: @Sendable () -> Bool
    ) async {
        let requests = PaykitWalletRequests.shared
        await resumes.run(isNodeRunning: isNodeRunning, payments: { try await requests.payments(of: wallet) }, resume: {
            if !isPaymentAwaited() {
                await passes.screenReads.areDone()
            }
            // It only queues what it has for contacts, also when it fails or has no outcome.
            defer { passes.ask() }
            return try await requests.resumePayments(wallet, for: resumes)
        })
    }

    /// `reads` has nil for a read that left more to read at once. Only after another one are the public endpoints brought up to date,
    /// and is the wallet reconciled where Paykit doesn't do that by itself.
    private static func publish(
        after reads: AsyncStream<FeedRead?>, _ wallet: NativeWallet, attempt: PaykitOpenAttempt, _ passes: PaykitSendPasses,
        isNodeRunning: @Sendable () -> Bool
    ) async {
        var mayBeNew = true
        for await read in reads {
            if let read {
                await PaykitPublicEndpoints.shared.afterReceive(wallet, in: attempt)
                guard !Task.isCancelled else { return }
                // The payment method can tell of a payment only while the node runs.
                if isNodeRunning() {
                    await reconcileIfOwed(wallet, after: read, asNewApp: &mayBeNew, attempt: attempt, passes)
                    guard !Task.isCancelled else { return }
                }
            }
            do {
                let notices = try await wallet.notices()
                PaykitStoreBackups.shared.noticesStand(notices)
                for notice in notices {
                    Logger.info("Paykit notice \(noticeName(notice.kind)) subject=\(subjectName(notice.settlement))", context: context)
                }
            } catch {
                Logger.warn("Paykit notices not read: \(describe(error))", context: context)
            }
        }
    }

    /// Has Paykit compare the wallet with what the identity's other apps did, where it doesn't by itself: once in a new app, and once
    /// for each start of an account the server lost, whose requests from before that another app may have paid. Paykit asks the server
    /// for every payment there was, so that is made while nobody waits for the wallet, once `read` has all records. After a failure that
    /// can pass, the next read asks again. After any other one it does so only for an account the server lost: a new app asks again at a
    /// later opening, so `mayBeNew` ends, as it does once this worked. What a read deferred is a contact's message, never a record of
    /// another app.
    private static func reconcileIfOwed(
        _ wallet: NativeWallet, after read: FeedRead, asNewApp mayBeNew: inout Bool, attempt: PaykitOpenAttempt, _ passes: PaykitSendPasses
    ) async {
        let marker = PaykitAttemptStateStore(base: KeychainPaykitEnrollmentStateStore(), attempt: attempt)
        let loss = PaykitAccountLoss.shared
        mayBeNew = mayBeNew && (try? marker.load())?.awaitsReconciliation == true
        let isSinceLoss = read.generation > max(PaykitAccountLoss.firstGeneration, loss.reconciledGeneration)
        guard mayBeNew || isSinceLoss, read.isReconciled, [.complete, .deferred].contains(read.end) else { return }
        await PaykitScreenReads.shared.areDone()
        guard !Task.isCancelled, !PaykitStoreBackups.shared.isPayScreenOpen(closed: { publications.followAgain() }) else { return }
        // It only queues what it has for contacts, also when it fails.
        defer { passes.ask() }
        do {
            try await PaykitWalletRequests.shared.reconcile(wallet)
            mayBeNew = false
            // Not for a later generation, should the account have started again meanwhile.
            loss.accountWasReconciled(at: read.generation)
            PaykitStoreBackups.shared.changed()
            PaykitWalletRequests.shared.notifyChanged()
            // Which Allowances still pay can be asked now.
            lastReads.followAgain()
            try marker.wasReconciled()
        } catch {
            switch error {
            case WalletError.RetryLater: break
            default: mayBeNew = false
            }
            Logger.warn("A Paykit wallet not reconciled with the identity's other apps: \(describe(error))", context: context)
        }
    }

    /// One pass over what waits to be sent.
    private static func sendWaiting(_ wallet: NativeWallet) async {
        guard !PaykitWalletPause.shared.stands else { return }
        activeFlushes.withLock { $0 += 1 }
        defer {
            let idle = activeFlushes.withLock {
                $0 -= 1
                return $0 == 0
            }
            if idle {
                PaykitAutomaticPayments.shared.resumeDeferredNotices()
            }
        }
        let version = PaykitWalletPause.shared.version
        let followDeliveries = { @Sendable in await PaykitWalletRequests.shared.followDeliveries(wallet) }
        do {
            try await PaykitSendPasses.sendAll(partSent: followDeliveries) {
                try await PaykitWalletReads.shared.changing { try await wallet.flush() }
            }
            await followDeliveries()
        } catch WalletError.Closed {
            // Closing the wallet ends it, and the next start sends what is left.
        } catch {
            guard !Task.isCancelled else { return }
            Logger.warn("What waits for contacts not sent: \(describe(error))", context: context)
            if PaykitWalletPause.shared.isTold(by: error, at: version) || isRemoved(error) {
                // Its next read ends the feed.
                feedWaker.wake()
            }
        }
    }

    /// Has the feed read without waiting for something new, nor `alsoAfterFailure` for the pause after a read that failed.
    static func readFeedNow(alsoAfterFailure: Bool = false) {
        if alsoAfterFailure {
            retryWaker.wake()
        }
        feedWaker.wake()
    }

    /// After each call that can leave a message for a contact, which Paykit only queues: backs up its store and has the message sent.
    /// One that failed can have left one too. The next read of the feed finishes that before it can go out, and nothing makes the
    /// call again before.
    ///
    /// `isRepeated` for a call the feed makes again after its next read. That one comes by itself, as a call that keeps failing
    /// would have the feed read without a pause.
    static func callEnded(_ error: Error? = nil, isRepeated: Bool = false) {
        if let error {
            guard mayTakeEffect(error) else { return }
            callKept(readsNow: !isRepeated)
        } else {
            sendPasses.ask()
            PaykitStoreBackups.shared.changed()
        }
    }

    /// Paykit kept what a call was to do, or may have. Its next read of the feed sends that, and no pass can before.
    static func callKept(readsNow: Bool = true) {
        sendPasses.askAfterRead()
        if readsNow {
            feedWaker.wake()
        }
        PaykitStoreBackups.shared.changed()
    }

    /// Whether the call that failed may have done what it was to do, or still does.
    static func mayTakeEffect(_ error: Error) -> Bool {
        if case WalletError.OutcomeUnknown = error {
            return true
        }
        if error is PaykitAnswersMiscounted {
            return true
        }
        return isKept(error)
    }

    /// `mayTakeEffect` of a contact of `keepPeers` or `removePeers`, where more errors leave open whether it was done: the
    /// answer is missing, or the wallet stopped before it could tell.
    static func mayTakeEffectAmongMany(_ error: Error) -> Bool {
        switch error {
        case WalletError.Storage, WalletError.Recovery, WalletError.Closed: true
        default: mayTakeEffect(error)
        }
    }

    /// Whether Paykit kept what the call that failed was to do, and does it at its next read of the feed.
    static func isKept(_ error: Error) -> Bool {
        failure(of: error)?.keptBatch() != nil
    }

    /// What Paykit tells of the call that failed, if anything.
    private static func failure(of error: Error) -> WalletFailure? {
        switch error as? WalletError {
        case let .OutcomeUnknown(failure), let .NeedsUser(failure), let .RetryLater(failure), let .NotSent(failure), let .Permanent(failure),
             let .Recovery(failure):
            failure
        default:
            nil
        }
    }

    /// Another phone took over. This one pays, sends and backs up nothing more, and doesn't ask the user to. What the wallet
    /// holds stays readable.
    private static func standStill(_ wallet: NativeWallet) async {
        Logger.warn("Another phone took over the Paykit wallet, paused here", context: context)
        // That one starts the account again where it has to.
        PaykitAccountLoss.shared.found(.none, at: PaykitAccountLoss.shared.version)
        PaykitAccountLoss.shared.signerFound(isStopped: false, at: PaykitAccountLoss.shared.version)
        PaykitAutomaticPayments.shared.stop()
        PaykitStoreBackups.shared.closed()
        await PaykitContactLists.shared.takenOver()
        await forgetReminders()
        do {
            try await acknowledgeHandled(wallet.unacknowledgedEvents(), wallet: wallet)
        } catch {
            Logger.warn("Paykit events of a paused wallet not acknowledged: \(describe(error))", context: context)
        }
        PaykitWalletReads.shared.expire()
        NotificationCenter.default.post(name: PaykitWalletRequests.changedNotification, object: nil)
        NotificationCenter.default.post(name: PaykitWalletAllowances.changedNotification, object: nil)
    }

    /// Reads the feed until the wallet closes or stands still. Only what the requests need to show right comes before they show.
    /// `wasRead` gets nil after a read that left more to read at once.
    private static func followFeed(
        _ wallet: NativeWallet, attempt: PaykitOpenAttempt, passes: PaykitSendPasses, resumes: PaykitPaymentResumes,
        wasRead: (FeedRead?) -> Void
    ) async {
        do {
            try PaykitBackedUpRecords().restore()
        } catch {
            Logger.warn("The backed up Paykit records not restored: \(describe(error))", context: context)
        }
        await PaykitPublicEndpoints.shared.resume(attempt)
        guard !Task.isCancelled else { return }
        await PaykitWalletAllowances.shared.readLedgerAlarm(wallet)
        // The lists show what the wallet has before a read of the feed holds it, for longer without a good connection. Back in the app they
        // still show what they had.
        await passes.screenReads.areShown()
        // The account's generation it is over for. An account that started again reconciles anew.
        var reconciledGeneration: UInt64?
        var reconciliationPauses = ReadPauses()
        var listingPauses = ReadPauses()
        while await mayReadFeed() {
            let lossVersion = PaykitAccountLoss.shared.version
            let gone = PaykitAutomaticPayments.shared.goneAtMs
            let awaitingRead = PaykitAutomaticPayments.shared.awaitingRead
            let contactChanges = await PaykitContactLists.shared.contactChanges
            var wholeRead: Int?
            do {
                let report = try await PaykitWalletRequests.shared.reading(wallet) { onAnswer in
                    try await wallet.readFeed { report in
                        onAnswer(report)
                        if report.leavesNothing {
                            wholeRead = resumes.feedAnswered()
                        }
                    }
                }
                guard !Task.isCancelled, !PaykitWalletPause.shared.stands else { return }
                if report.stopped {
                    await lookForLoss(of: wallet, at: lossVersion)
                    guard !Task.isCancelled else { return }
                } else {
                    await accountRuns(at: lossVersion)
                }
                if reconciledGeneration != report.generation {
                    PaykitAutomaticPayments.shared.awaitReconciliation()
                }
                let end = PaykitFeedReadEnd(report)
                if report.recordsUnlisted == nil {
                    listingPauses.reset()
                }
                for event in report.events {
                    Logger.debug("Paykit event \(eventName(event.data))", context: context)
                }
                // Before anything tells the lists of it, or their reads come between a request and its payment.
                PaykitAutomaticPayments.shared.requestsCame(from: PaykitWalletRequests.requestSenders(in: report.events))
                // Paykit calls don't stop for cancellation, so a feed that teardown cancelled meanwhile handles nothing more.
                let pending = try await wallet.unacknowledgedEvents()
                guard !Task.isCancelled else { return }
                try await acknowledgeHandled(pending, wallet: wallet)
                guard !Task.isCancelled else { return }
                let step = feedStep(of: report)
                var earlyRead: Task<Void, Error>?
                defer { earlyRead?.cancel() }
                if step != .readAgain {
                    // Also once it is over: a payment record whose key comes later is reconciled only then.
                    let isOver = reconciledGeneration == report.generation
                    let finish = await finishReconciliation(wallet, at: report.generation, isOver: isOver)
                    guard !Task.isCancelled else { return }
                    if !isOver || finish?.hadNothing != true {
                        // It only queues what it has for contacts, also when it isn't over yet.
                        passes.askAfterRead()
                    }
                    switch finish {
                    case .done:
                        reconciledGeneration = report.generation
                    case .later:
                        // Only the wallet's next reads are missing, and it pays nothing until then.
                        earlyRead = Task { [pause = reconciliationPauses.next()] in
                            try await Task.sleep(for: pause)
                            feedWaker.wake()
                        }
                    case nil:
                        break
                    }
                    await PaykitWalletRequests.shared.showRead(of: wallet)
                    guard !Task.isCancelled else { return }
                    feedReads.read()
                    NotificationCenter.default.post(name: feedReadNotification, object: nil)
                    let isReconciled = reconciledGeneration == report.generation
                    wasRead(FeedRead(
                        end: end, generation: report.generation, isReconciled: isReconciled,
                        reconciliationVersion: PaykitAutomaticPayments.shared.reconciliationVersion, isWhole: step == .waitForMore,
                        wholeRead: wholeRead, showsWhatWasDone: report.showsWhatWasDone, keepsBatches: report.keepsBatches, gone: gone,
                        awaitingRead: awaitingRead
                    ))
                } else {
                    wasRead(nil)
                }
                if report.showsWhatWasDone {
                    await PaykitContactLists.shared.afterReceive(wallet, asOf: contactChanges)
                    guard !Task.isCancelled else { return }
                }
                // An alarm raised while the app was closed, or by an `AccountEvent.alarm` this read handed over.
                await PaykitWalletAllowances.shared.readLedgerAlarm(wallet)
                guard !Task.isCancelled else { return }
                let cursor = PaykitStoreBackup.Cursor(generation: report.generation, sequence: report.sequence)
                passes.feedWasRead(to: cursor)
                if step == .readAgain {
                    // A listing that failed reports the same as one with more to read, so it isn't retried at once.
                    if !report.more {
                        feedReads.endsLater()
                        try await Task.sleep(for: listingPauses.next())
                    }
                    continue
                }
                if step == .backOff {
                    Logger.warn("Paykit feed stopped at an event it needs handled", context: context)
                    feedReads.ended()
                    try await pauseBeforeRetry()
                    continue
                }
                guard !Task.isCancelled else { return }
                try await PaykitStoreBackups.shared.received(wallet, cursor: cursor)
                // Another one ends with `noteFirstRead`.
                if !report.showsWhatWasDone {
                    feedReads.ended()
                }
                switch try await feedWaker.wait({ try await wallet.feedWait(seconds: feedWaitSeconds) }) {
                case nil, .ready, .quiet, .readNow:
                    continue
                case .readLater, .other:
                    try await Task.sleep(for: retryDelay)
                }
            } catch {
                // The next read brings it again, but maybe with a message that waits for long, and Paykit can tell of the payments by now.
                if let wholeRead {
                    resumes.feedWasRead(wholeRead)
                }
                // Also where the feed ended meanwhile, as the wallet can come back before that time.
                feedReads.askedToWait(for: pauseAsked(by: error))
                guard !Task.isCancelled, !PaykitWalletPause.shared.isTold(by: error) else { return }
                Logger.warn("Paykit feed failed: \(describe(error))", context: context)
                passes.askAfterRead()
                if isRemoved(error), await removalEndsFeed(of: wallet) {
                    return
                }
                readFailed(with: error, in: attempt)
                await lookForLoss(of: wallet, after: error, at: lossVersion)
                try? await pauseBeforeRetry()
            }
        }
    }

    /// Returns once the feed is to be read, and false once it isn't any more. No read begins before the time a server asked for, whoever
    /// asks for one, and each is for all who asked before it.
    private static func mayReadFeed() async -> Bool {
        // Looks now and then, as another phone can take over meanwhile.
        while !PaykitWalletPause.shared.stands, let wait = feedReads.askedWait {
            guard await (try? Task.sleep(for: min(wait, retryDelay))) != nil else { return false }
        }
        guard !Task.isCancelled, !PaykitWalletPause.shared.stands else { return false }
        feedWaker.forgetWake()
        retryWaker.forgetWake()
        feedReads.begins()
        return true
    }

    private static func pauseBeforeRetry() async throws {
        _ = try await retryWaker.wait { try await Task.sleep(for: retryDelay) }
    }

    /// Notes whether a read of the feed that stopped, or failed with `error`, did so as the server lost the account. The wallet
    /// tells that from what it keeps, without asking anybody.
    private static func lookForLoss(of wallet: NativeWallet, after error: Error? = nil, at version: Int) async {
        do {
            if let loss = try await wallet.accountLoss() {
                await PaykitAccountLoss.shared.found(state(of: loss), at: version)
            } else if let error {
                // Any other failure, as without a connection, tells nothing of the account.
                if isAccountUnknown(error) {
                    await PaykitAccountLoss.shared.found(state(of: nil), at: version)
                }
            } else {
                PaykitAccountLoss.shared.found(.none, at: version)
            }
        } catch {
            Logger.warn("Not read whether the Paykit account is lost: \(describe(error))", context: context)
        }
        if PaykitAccountLoss.shared.state != .none {
            PaykitAutomaticPayments.shared.awaitReconciliation()
        }
    }

    @MainActor static func state(of loss: AccountLoss?) -> PaykitAccountLoss.State {
        AdoptedPubkyReference.current != nil || PubkyProfileManager.isManagedByRing(publicKey: heldIdentity()) ? .inRing(loss) : .lost(loss)
    }

    /// Whether the server answered that it doesn't know the account.
    private static func isAccountUnknown(_ error: Error) -> Bool {
        guard case let WalletError.Permanent(failure) = error else { return false }
        return failure.code() == "dispatch_not_found"
    }

    /// Ends what a restore from a backup leaves open, until when Paykit pays nothing. There is nothing to end otherwise. Once that
    /// `isOver`, an answer with nothing in it changes nothing here. Nil when it failed.
    private static func finishReconciliation(_ wallet: NativeWallet, at generation: UInt64, isOver: Bool) async -> ReconciliationFinish? {
        do {
            let finish = try await wallet.finishReconciliation()
            if isOver, finish.hadNothing {
                return finish
            }
            PaykitWalletReads.shared.expire()
            if case .done = finish {
                PaykitWalletRequests.shared.walletReconciled()
            }
            if case let .done(report?) = finish {
                // `paymentOutcomes` has the same ones, which are handled after this read.
                Logger.info("Reconciled a restored Paykit wallet, resolved=\(report.resolved.count)", context: context)
                // Paykit reports one only once it listed the records.
                PaykitAccountLoss.shared.accountWasReconciled(at: generation)
                PaykitStoreBackups.shared.changed()
                // The next read asks the contacts to send again what the restored wallet lacks.
                feedWaker.wake()
            }
            return finish
        } catch {
            PaykitWalletReads.shared.expire()
            Logger.warn("Paykit reconciliation not finished: \(describe(error))", context: context)
            return nil
        }
    }

    /// A removed app has nothing more to read. False only while its removal couldn't be kept, which the next read tries again.
    private static func removalEndsFeed(of wallet: NativeWallet) async -> Bool {
        do {
            if try await !keepRemoval(of: wallet.appId()) {
                Logger.warn("This app was removed from its identity, feed ended", context: context)
            }
            return true
        } catch {
            Logger.warn("The removal of this app not kept: \(describe(error))", context: context)
            return false
        }
    }

    /// Keeps that Pubky Ring removed this app, closes the wallet, whose feed ends with this, and ends the session Ring granted.
    /// A pubky made in Bitkit, which signs for it itself, gets a new app at once instead. While the Dispatch may still list the app,
    /// `mayBeListed`, what it sent can be paid and stays open. A sign-in that still brings the app ends too, unless `endsSignIn` is false,
    /// as where that one asks. `adopted` stands in for the pubky that is linked now.
    static func keepRemoval(
        of appId: Data, mayBeListed: Bool = false, endsSignIn: Bool = true, adopted: (sourceApp: String, pubky: String)? = nil,
        close: (PaykitEnrollmentState) -> Void = PaykitWalletService.closeRemoved
    ) async throws -> Bool {
        if endsSignIn {
            await shared.ringSignIn.end(appId: appId)
        }
        let adopted = adopted ?? AdoptedPubkyReference.current
        PaykitWalletRequests.shared.appWasRemoved(appId, endsSent: !mayBeListed)
        if !mayBeListed, adopted == nil {
            let store = KeychainPaykitEnrollmentStateStore()
            let (isAnew, ringSession) = try store.changing {
                let ringSession = try store.load()?.ringSession
                return try (store.enrollAnew(insteadOf: appId), ringSession)
            }
            guard isAnew else { return false }
            // The next app's marker doesn't carry it, so nothing else would end it.
            endGivenUpSession(ringSession)
            Logger.warn("This app was removed from its identity, enrolling a new one", context: context)
            await PaykitActionsUnderWay.shared.reset()
            // Not awaited: the close waits for the feed.
            Task.detached {
                await shared.lifecycle.shutdown()
                await shared.start()
            }
            return true
        }
        let store = KeychainPaykitEnrollmentStateStore()
        let removed = try store.changing {
            let marker = try store.load()
            return try PaykitRingRemoval.keep(appId: appId, adopted: adopted, store: store) ? marker : nil
        }
        guard let removed else { return false }
        Logger.warn("Pubky Ring removed this app, wallet closed", context: context)
        // Not only once the pubky is disconnected, which waits for a new approval that is under way.
        await PaykitActionsUnderWay.shared.reset()
        close(removed)
        return true
    }

    /// Keeps that Pubky Ring removed the app of a restored wallet, which is closed already. No shutdown follows, as that would end the
    /// opening that asks here, before it says why the wallet stays closed.
    static func keepRestoredRemoval(of appId: Data, adopted: (sourceApp: String, pubky: String)) async throws -> Bool {
        guard try await keepRemoval(of: appId, adopted: adopted, close: { _ in }) else { return false }
        await forgetIdentityState()
        return true
    }

    /// Keeps that the homeserver ended Bitkit's session of a pubky that Pubky Ring manages, which was that of the app `asked` names. That
    /// is a removal too, also while the Dispatch still lists the app, as when Ring couldn't reach it. An app Ring approved meanwhile stays.
    static func keepEndedSession(
        of asked: PaykitEnrollmentState, endsSignIn: Bool = true, adopted: (sourceApp: String, pubky: String)? = nil,
        close: (PaykitEnrollmentState) -> Void = PaykitWalletService.closeRemoved
    ) async throws {
        let store = KeychainPaykitEnrollmentStateStore()
        if asked.replaced != nil {
            // An opening may be bringing the next app just now. It isn't waited for, as it may be what asks here.
            await shared.lifecycle.endStarts { (try? store.load())?.reference == asked.reference }
        }
        guard let marker = try store.load(), marker.reference == asked.reference else { return }
        if let appId = marker.appId {
            _ = try await keepRemoval(of: appId, mayBeListed: true, endsSignIn: endsSignIn, adopted: adopted, close: close)
            return
        }
        let isKept = try store.changing {
            guard let marker = try store.load(), marker.reference == asked.reference else { return false }
            guard let replaced = marker.replaced else {
                return try PaykitRingRemoval.keepWithoutApp(adopted: adopted ?? AdoptedPubkyReference.current, store: store)
            }
            // The store that can't be read stays where it is, as after any removal. The next approval hands on what Bitkit keeps in it.
            // One that an opening began to set aside goes all the way, as only this marker names where it went.
            if PaykitUnreadableStore.isSetAside(for: marker) {
                try PaykitUnreadableStore.setAside(for: marker)
            }
            // Only now the requests it sent are surely back.
            PaykitWalletRequests.shared.appWasRemoved(replaced.appId, endsSent: false)
            return try store.waitForRing()
        }
        guard isKept else { return }
        Logger.warn("Pubky Ring took back Bitkit's access, wallet closed", context: context)
        await PaykitActionsUnderWay.shared.reset()
        close(marker)
    }

    /// Keeps that Pubky Ring took back Bitkit's access to `pubky`, as the homeserver said of an approval that waited here. The app before
    /// it ended with that too, also where nobody is signed in now.
    static func keepEndedApproval(for pubky: String, close: (PaykitEnrollmentState) -> Void = PaykitWalletService.closeRemoved) async throws {
        // Bitkit keeps its own pubky whatever Ring takes back.
        guard !PubkyProfileManager.isOwnPubky(pubky),
              let marker = try KeychainPaykitEnrollmentStateStore().load(), !marker.isRemoved,
              PubkyPublicKeyFormat.matches(marker.identity, pubky)
        else { return }
        // The sign-in that asks goes on to end by itself.
        try await keepEndedSession(of: marker, endsSignIn: false, adopted: (SharedPubkyKeychain.ringSourceApp, pubky), close: close)
    }

    /// Tells that the removal of the app `removed` named is kept, closes its wallet and ends the session Ring granted it.
    static func closeRemoved(_ removed: PaykitEnrollmentState) {
        NotificationCenter.default.post(name: PaykitRingRemoval.removedNotification, object: nil)
        // Not awaited: the close waits for the feed. Only the wallet, since a sign-in through Ring may be under way. Once the app of that
        // is in, the wallet is its.
        let revoke = revokeRingSession
        Task.detached {
            await shared.lifecycle.shutdown(while: {
                guard let marker = try? KeychainPaykitEnrollmentStateStore().load() else { return false }
                return marker.isRemoved && marker.reference == removed.reference
            }, then: { await forgetIdentityState() })
            if let session = removed.ringSession {
                await endOnServer(session, revoke)
            }
        }
    }

    /// How long the feed waits before it reads again while the records stay unlisted, or a reconciliation needs more reads: twice as
    /// long each time, up to `retryDelay`, so what keeps failing isn't asked for every second.
    struct ReadPauses {
        private static let first: Duration = .seconds(1)
        private var pause = first

        mutating func next() -> Duration {
            defer { pause = min(pause * 2, PaykitWalletService.retryDelay) }
            return pause
        }

        mutating func reset() {
            pause = Self.first
        }
    }

    enum FeedStep: Equatable {
        case backOff, readAgain, waitForMore
    }

    /// A feed stopped at an event nothing here handles backs off: reading again at once would only spin, even with more
    /// events waiting behind it. The records may still be listed once the feed is read, as right after enrollment, and
    /// the wallet can't resume payments or show requests until they are.
    static func feedStep(stopped: Bool, more: Bool, recordsUnlisted: Bool) -> FeedStep {
        if stopped {
            return .backOff
        }
        return more || recordsUnlisted ? .readAgain : .waitForMore
    }

    private static func feedStep(of report: WalletReceiveReport) -> FeedStep {
        feedStep(stopped: report.stopped, more: report.more, recordsUnlisted: report.recordsUnlisted != nil)
    }

    /// Acknowledges through the last of the leading events this layer handles, so the rest stay in
    /// `unacknowledgedEvents` for the flows that act on them.
    static func acknowledgeHandled(_ events: [WalletEvent], wallet: NativeWallet) async throws {
        guard let through = lastHandledId(events) else { return }
        try await wallet.acknowledgeEvents(through: through)
    }

    static func lastHandledId(_ events: [WalletEvent]) -> Data? {
        var through: Data?
        for (index, event) in events.enumerated() {
            guard isHandled(event.data) || hasEnded(event.data, in: events[(index + 1)...]) else { break }
            through = event.id ?? through
        }
        return through
    }

    /// Whether `event` is an alarm that `later` tells the end of.
    private static func hasEnded(_ event: WalletEventData, in later: ArraySlice<WalletEvent>) -> Bool {
        guard case let .account(.alarm(alarm)) = event else { return false }
        return later.contains {
            guard case let .account(.alarmEnded(ended, _)) = $0.data else { return false }
            return ended == alarm
        }
    }

    static func isHandled(_ data: WalletEventData) -> Bool {
        switch data {
        case let .account(event): account(event).handled
        case .inbox, .delivery, .record, .key, .recovery: false
        case .other: true
        }
    }

    static func eventName(_ data: WalletEventData) -> String {
        switch data {
        case .inbox: "inbox"
        case .delivery: "delivery"
        case .record: "record"
        case .key: "key"
        case let .account(event): "account.\(account(event).name)"
        case .recovery: "recovery"
        case .other: "other"
        }
    }

    /// Account events that only inform are handled here; those the user must see wait for the flows that show them.
    static func account(_ event: AccountEvent) -> (name: String, handled: Bool) {
        switch event {
        case .alarm: ("alarm", false)
        // The notice goes as soon as the read that told of it asks for the alarm again.
        case .alarmEnded: ("alarm_ended", true)
        // The restored copy is told of it too, and goes on. The one left behind shows that it stands still.
        case .registeredElsewhere: ("registered_elsewhere", true)
        case .identityUpdated: ("identity_updated", true)
        case .renewalSeen: ("renewal_seen", true)
        case .certificateTaken: ("certificate_taken", true)
        case .memberDropped: ("member_dropped", true)
        case .memberChanged: ("member_changed", true)
        case .certificateRefused: ("certificate_refused", false)
        case .recordPublishFailed: ("record_publish_failed", true)
        case .recordEditsHeld: ("record_edits_held", false)
        // A change of the public endpoints waits for a later read by itself.
        case .recordBaseUnread: ("record_base_unread", true)
        case .ownRecordConflict: ("own_record_conflict", false)
        case .removed: ("removed", false)
        case .left: ("left", false)
        case .accountGone: ("account_gone", false)
        case .accountBack: ("account_back", true)
        case .clockSkew: ("clock_skew", false)
        case .peerEquivocation: ("peer_equivocation", false)
        case .denyListChangeRefused: ("deny_list_change_refused", false)
        case let .listsUnverified(kept, replies, contributed, leftOut):
            ("lists_unverified kept=\(kept) replies=\(replies) contributed=\(contributed) left_out=\(leftOut)", true)
        case let .listsDiffer(added, unverifiedKeptPeers, withdrawnCodes):
            ("lists_differ added=\(added) unverified_kept_peers=\(unverifiedKeptPeers) withdrawn_codes=\(withdrawnCodes)", true)
        case .other: ("other", false)
        }
    }

    static func noticeName(_ kind: WalletNoticeKind) -> String {
        switch kind {
        case .paidAfterFailed: "paid_after_failed"
        case .heldWithoutPay: "held_without_pay"
        case .messageGivenUp: "message_given_up"
        case .allowancePlacementExpired: "allowance_placement_expired"
        case .allowanceAcceptanceBeforeLoss: "allowance_acceptance_before_loss"
        case .allowanceWithdrawalConfirmed: "allowance_withdrawal_confirmed"
        case .possiblyDelivered: "possibly_delivered"
        case .listDeliveryUnknown: "list_delivery_unknown"
        case .blockedMessagesLost: "blocked_messages_lost"
        case .settlementBucketFull: "settlement_bucket_full"
        case .creditNeedsUser: "credit_needs_user"
        case .settlementMarksChanged: "settlement_marks_changed"
        case .settlementCreditedTwice: "settlement_credited_twice"
        case .settlementCreditedElsewhere: "settlement_credited_elsewhere"
        case .duplicatePaymentProof: "duplicate_payment_proof"
        case .droppedMessagesLost: "dropped_messages_lost"
        case .floorRaiseWaiting: "floor_raise_waiting"
        case .stopNotRecorded: "stop_not_recorded"
        case .publicEndpointChangeNotPublished: "public_endpoint_change_not_published"
        case .requestsNotRecorded: "requests_not_recorded"
        case .other: "other"
        }
    }

    static func subjectName(_ subject: NoticeSubject?) -> String {
        switch subject {
        case .none: "none"
        case .bucket: "bucket"
        case .changed: "changed"
        case .conflicting: "conflicting"
        case .tag: "tag"
        case .requestedProof: "requested_proof"
        case .creditedElsewhere: "credited_elsewhere"
        case .duplicateProof: "duplicate_proof"
        case .other: "other"
        }
    }

    static func refusalName(_ kind: DispatchRefusalKind) -> String {
        switch kind {
        case .stopped: "stopped"
        case .left: "left"
        case .gone: "gone"
        case .recoveryRequired: "recovery_required"
        case .approval: "approval"
        case .notJoined: "not_joined"
        case .paused: "paused"
        case .backupNamingKey: "backup_naming_key"
        case .notNow: "not_now"
        case .usage: "usage"
        case .certificate: "certificate"
        case .carriedTooLarge: "carried_too_large"
        case .pastReplayWindow: "past_replay_window"
        case .deliveryGivenUp: "delivery_given_up"
        case .deliveryTooLarge: "delivery_too_large"
        case .keptBatchesAhead: "kept_batches_ahead"
        case .dutiesTooLarge: "duties_too_large"
        case .denyListFull: "deny_list_full"
        case .unknown: "unknown"
        }
    }

    /// A loggable description: Paykit's fixed codes and context, never what a service, a record or the store said.
    static func describe(_ error: Error) -> String {
        guard let error = error as? WalletError else {
            if let error = error as? StorageError {
                return "storage \(error)"
            }
            if let error = error as? HomeserverError {
                return "homeserver \(error)"
            }
            if let error = error as? DispatchApprovalError {
                return "dispatch_approval \(error)"
            }
            return String(describing: type(of: error))
        }
        switch error {
        case let .InvalidInput(field): return "invalid_input field=\(field)"
        case .NotJoined: return "not_joined"
        case .EnrollmentUnavailable: return "enrollment_unavailable"
        case .EnrollmentConflict: return "enrollment_conflict"
        case .SignerRestoreRequired: return "signer_restore_required"
        case .UpdateRequired: return "update_required"
        case .NotSigner: return "not_signer"
        case .ApprovalRefused: return "approval_refused"
        case .RandomUnavailable: return "random_unavailable"
        case let .Storage(failure): return "storage \(failure)"
        case .Closed: return "closed"
        case .Reentrant: return "reentrant"
        case .PaymentMethodWithoutLookup: return "payment_method_without_lookup"
        case .RuntimeUnavailable: return "runtime_unavailable"
        case let .NeedsUser(failure): return describe("needs_user", failure)
        case let .RetryLater(failure): return describe("retry_later", failure)
        case let .OutcomeUnknown(failure): return describe("outcome_unknown", failure)
        case let .NotSent(failure): return describe("not_sent", failure)
        case let .Permanent(failure): return describe("permanent", failure)
        case let .Recovery(failure): return describe("recovery", failure)
        }
    }

    private static func describe(_ name: String, _ failure: WalletFailure) -> String {
        let refusal = failure.dispatchRefusal().map { " dispatch_refusal=\(refusalName($0.kind()))" } ?? ""
        return "\(name) code=\(failure.code()) context=\(failure.context())\(refusal)"
    }
}

/// The identity the open wallet opened under, the identity of its feed's last complete read, and the identity the feed was
/// last woken for.
final class PaykitFeedReads: @unchecked Sendable {
    private let lock = NSLock()
    private var walletIdentity: String?
    private var lastRead: String?
    private var missesSession = false
    private var waitsUntil = ContinuousClock.now
    private var isFeedRunning = false
    private var isUnderWay = false
    /// How many began, which numbers them.
    private var begun = 0
    private var waiting: [AsyncStream<Void>.Continuation] = []
    /// The read that `endsLater`, and who still waits for that.
    private var lateRead: Int?
    private var waitingOn: [AsyncStream<Void>.Continuation] = []

    var lastReadIdentity: String? {
        lock.withLock { lastRead }
    }

    var openIdentity: String? {
        lock.withLock { walletIdentity }
    }

    /// A wallet opened under `identity`: an earlier wallet's reads count for nothing. How long a server asked to wait counts on for one
    /// that comes back.
    func opened(identity: String) {
        lock.withLock {
            if walletIdentity != identity {
                waitsUntil = .now
            }
            walletIdentity = identity
            lastRead = nil
            missesSession = false
        }
    }

    func closed() {
        lock.withLock {
            walletIdentity = nil
            lastRead = nil
        }
        ended()
    }

    /// The wallet closed for the background: it comes back with the same identity, whose requests it hasn't read again yet.
    func away() {
        lock.withLock {
            lastRead = nil
        }
    }

    /// The open wallet's feed made a complete read.
    func read() {
        lock.withLock { lastRead = walletIdentity }
    }

    /// How long a server still asks the open wallet to wait before it is asked again, if it does.
    var askedWait: Duration? {
        let wait = ContinuousClock.now.duration(to: lock.withLock { waitsUntil })
        return wait > .zero ? wait : nil
    }

    func askedToWait(for pause: Duration) {
        lock.withLock { waitsUntil = max(waitsUntil, .now + pause) }
    }

    func feedStarted() {
        lock.withLock { isFeedRunning = true }
    }

    /// No read follows until the next feed.
    func feedEnded() {
        lock.withLock { isFeedRunning = false }
        ended()
    }

    func begins() {
        lock.withLock {
            begun += 1
            isUnderWay = true
        }
    }

    /// Ends with the read of the feed that is under way, or else the next one, and at once when none follows.
    func nextEnd() -> (stream: AsyncStream<Void>, isUnderWay: Bool) {
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        let (isFeedRunning, isUnderWay) = lock.withLock {
            if self.isFeedRunning {
                waiting.append(continuation)
            }
            return (self.isFeedRunning, self.isUnderWay)
        }
        if !isFeedRunning {
            continuation.finish()
        }
        return (stream, isUnderWay)
    }

    /// A read of the feed ended, but the lists don't show all yet: whom the user blocked isn't known, or the records couldn't be listed.
    /// Who has waited for that since the read before waits no longer, however long it takes. Returns the read's number, for `ended`.
    @discardableResult
    func endsLater() -> Int {
        let (over, read) = lock.withLock {
            defer { (lateRead, waitingOn, waiting) = (begun, waiting, []) }
            return (waitingOn, begun)
        }
        for wait in over {
            wait.finish()
        }
        return read
    }

    /// A read of the feed ended, however it did, with what follows it before the lists show all. `late` is the number of one that
    /// `endsLater`: who asked since a newer one began goes on waiting for that one.
    func ended(late read: Int? = nil) {
        let over: [AsyncStream<Void>.Continuation] = lock.withLock {
            guard read == nil || read == lateRead else { return [] }
            defer { (lateRead, waitingOn) = (nil, []) }
            guard read == nil || read == begun else { return waitingOn }
            isUnderWay = false
            defer { waiting = [] }
            return waitingOn + waiting
        }
        for wait in over {
            wait.finish()
        }
    }

    func sessionMissing() {
        lock.withLock { missesSession = true }
    }

    func takeMissingSession() -> Bool {
        lock.withLock {
            defer { missesSession = false }
            return missesSession
        }
    }
}

/// The reads of the feed for what follows them, which can also follow the last one again.
final class PaykitLastReads<Read: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var last: Read?
    private var reads: AsyncStream<Read>.Continuation?

    /// The reads of a feed that starts now, without those of an earlier one.
    func start() -> AsyncStream<Read> {
        let (stream, continuation) = AsyncStream<Read>.makeStream(bufferingPolicy: .bufferingNewest(1))
        lock.withLock {
            last = nil
            reads = continuation
        }
        return stream
    }

    func ended(_ read: Read) {
        lock.withLock { last = read }
        followAgain()
    }

    /// Before the first read ended there is none to follow, and what follows that one is what this asks for.
    func followAgain() {
        lock.withLock {
            guard let last else { return }
            reads?.yield(last)
        }
    }
}

/// Lets the feed stop waiting early. A wallet call can't be cancelled from here, so a wake leaves the wait it ended
/// running, and the next wait joins it rather than holding two on the feed at once; a wake with no wait running ends the
/// next one at once.
final class PaykitFeedWaker<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var isWakePending = false
    private var waiting: (id: UInt64, end: () -> Void)?
    private var running: Task<T, Error>?
    private var nextId: UInt64 = 0

    /// The wallet closed: no wake is pending, the wait in progress ends, and the next wait starts its own.
    func reset() {
        let end: (() -> Void)? = lock.withLock {
            isWakePending = false
            running = nil
            defer { waiting = nil }
            return waiting?.end
        }
        end?()
    }

    func wake() {
        let end: (() -> Void)? = lock.withLock {
            guard let waiting else {
                isWakePending = true
                return nil
            }
            self.waiting = nil
            return waiting.end
        }
        end?()
    }

    /// What wakes were for so far is about to be done.
    func forgetWake() {
        lock.withLock { isWakePending = false }
    }

    /// The result of `wait`, or of the one a wake ended that still runs; nil when a wake or the task's cancellation ended
    /// it first.
    func wait(_ wait: @escaping @Sendable () async throws -> T) async throws -> T? {
        let cancellation = Cancellation()
        return try await withTaskCancellationHandler {
            try await start(wait, cancellation: cancellation)
        } onCancel: {
            cancellation.cancel()
        }
    }

    private func start(_ wait: @escaping @Sendable () async throws -> T, cancellation: Cancellation) async throws -> T? {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<T?, Error>) in
            let finish = Once(continuation)
            let started: (id: UInt64, task: Task<T, Error>)? = lock.withLock {
                // Cancelled before here ends at once; after, the cancellation handler ends it.
                guard !Task.isCancelled else { return nil }
                guard !isWakePending else {
                    isWakePending = false
                    return nil
                }
                nextId += 1
                waiting = (nextId, { finish.resume(.success(nil)) })
                let task = running ?? Task { try await wait() }
                running = task
                return (nextId, task)
            }
            guard let started else {
                finish.resume(.success(nil))
                return
            }
            cancellation.install { [weak self] in
                self?.lock.withLock {
                    if self?.waiting?.id == started.id {
                        self?.waiting = nil
                    }
                }
                finish.resume(.success(nil))
            }
            Task {
                let result = await started.task.result
                lock.withLock {
                    if running == started.task {
                        running = nil
                    }
                    if waiting?.id == started.id {
                        waiting = nil
                    }
                }
                finish.resume(result.map { $0 })
            }
        }
    }

    /// Runs the handler a wait installs once its task is cancelled, at once if it already was.
    private final class Cancellation: @unchecked Sendable {
        private let lock = NSLock()
        private var isCancelled = false
        private var handler: (() -> Void)?

        func install(_ handler: @escaping () -> Void) {
            let runNow = lock.withLock {
                if isCancelled {
                    return true
                }
                self.handler = handler
                return false
            }
            if runNow {
                handler()
            }
        }

        func cancel() {
            let handler: (() -> Void)? = lock.withLock {
                isCancelled = true
                defer { self.handler = nil }
                return self.handler
            }
            handler?()
        }
    }

    private final class Once<Value>: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Value, Error>?

        init(_ continuation: CheckedContinuation<Value, Error>) {
            self.continuation = continuation
        }

        func resume(_ result: Result<Value, Error>) {
            let continuation = lock.withLock {
                defer { self.continuation = nil }
                return self.continuation
            }
            continuation?.resume(with: result)
        }
    }
}

private extension ReconciliationFinish {
    /// Whether it is over without anything reconciled.
    var hadNothing: Bool {
        if case .done(report: nil) = self {
            return true
        }
        return false
    }
}
