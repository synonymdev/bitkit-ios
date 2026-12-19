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

    func begin() {
        count += 1
    }

    /// Ends a start after the main run loop has delivered what it already queued, such as the wallet-opened notification,
    /// so a screen waiting on it starts its reload before the start counts as over.
    nonisolated func end() {
        Self.endAfterQueuedWork { self }
    }

    /// Runs `body`, a start of the wallet, counted from before it begins until after it ends. The user's answers are
    /// counted in the same main-actor hop that begins it, and `body` runs with them as `answerCountsAtStart`.
    nonisolated func counting(_ body: @Sendable () async -> Void) async {
        let counts = await PaykitWalletService.beginCountingAnswers(starts: self)
        await PaykitWalletService.$answerCountsAtStart.withValue(counts) { await body() }
        end()
    }

    /// `counting(_:)` on the app's one counter, which every start of the wallet goes through.
    nonisolated static func counting(_ body: @Sendable () async -> Void) async {
        await shared.counting(body)
    }

    private nonisolated static func endAfterQueuedWork(of starts: @escaping @MainActor () -> PaykitWalletStarts) {
        RunLoop.main.perform {
            MainActor.assumeIsolated {
                starts().count -= 1
            }
        }
    }
}

extension PaykitHomeserver {
    /// The homeserver on the app's own grant session.
    static func app() -> PaykitHomeserver {
        PaykitHomeserver(sessionSecret: { await PubkySessionService.shared.sessionSecret(for: $0) })
    }
}

/// Paykit v0.2's wallet on this device: it enrolls the user's own identity (or reopens the installed app), resumes the
/// payments a restart cut short and reads the feed. Off while `PaykitFeatureFlags` is off.
final class PaykitWalletService: Sendable {
    static let shared = PaykitWalletService()

    private static let context = "PaykitWalletService"
    private static let feedWaitSeconds: UInt32 = 60
    private static let retryDelay: Duration = .seconds(30)
    /// Within the 30 seconds a wipe gives the wallet's shutdown, with time left to close it.
    private static let teardownDeadline: Duration = .seconds(15)
    private static let backupNamingKey = "backup_naming_key"

    private let lifecycle: PaykitWalletLifecycle<NativeWallet>
    private let scene: PaykitSceneSteps

    private init() {
        let lifecycle = PaykitWalletLifecycle(operations: PaykitWalletService.operations)
        self.lifecycle = lifecycle
        scene = PaykitSceneSteps(
            // Counted like every start, so screens show the wallet opening on launch, return and retry.
            start: { await PaykitWalletStarts.counting { await lifecycle.start() } },
            shutdown: { await lifecycle.shutdown() },
            isNodeRunning: { await MainActor.run { LightningService.shared.status?.isRunning == true } }
        )
    }

    /// The open wallet, for hosts that call it directly (paykit-wake).
    var nativeWallet: NativeWallet? {
        get async { await lifecycle.wallet }
    }

    /// Posted when a start opens the wallet, so screens that needed it load again.
    static let walletOpenedNotification = Notification.Name("PaykitWalletOpened")

    /// Posted when the wallet may hold something its last backup doesn't, as v0.2 has no backup counter.
    static let backupChangedNotification = Notification.Name("PaykitWalletBackupChanged")

    /// A change to what the wallet holds: the next wallet backup takes it.
    static func markBackupChanged() {
        NotificationCenter.default.post(name: backupChangedNotification, object: nil)
    }

    static var walletOpenedPublisher: AnyPublisher<Void, Never> {
        NotificationCenter.default.publisher(for: walletOpenedNotification).map { _ in }.receive(on: RunLoop.main).eraseToAnyPublisher()
    }

    /// Posted after each feed read the open wallet handled to the end, with nothing more waiting to be read at once.
    static let feedReadNotification = Notification.Name("PaykitFeedRead")

    static var feedReadPublisher: AnyPublisher<Void, Never> {
        NotificationCenter.default.publisher(for: feedReadNotification).map { _ in }.receive(on: RunLoop.main).eraseToAnyPublisher()
    }

    private static let feedWaker = PaykitFeedWaker<FeedWake>()
    private static let feedReads = PaykitFeedReads()

    /// The identity the open wallet made its last complete feed read under, whatever the screen showed meanwhile; nil
    /// from a feed's start until its first.
    static var lastFeedReadIdentity: String? {
        feedReads.lastReadIdentity
    }

    /// The identity the open wallet opened under, whose requests it lists; nil while none is open.
    static var openWalletIdentity: String? {
        feedReads.openIdentity
    }

    /// A wake push the open app got: the feed's wait for new events ends, and the feed reads at once.
    static func wakeFeed() {
        feedWaker.wake()
    }

    /// A session for `identity` went active: with no read under it yet, the feed ends its wait and reads at once, once per
    /// identity.
    static func sessionActivated(identity: String) {
        if feedReads.takeWake(identity: identity) {
            feedWaker.wake()
        }
    }

    /// The payable requests for a push wake, read by a wallet opened for the wake alone (`PaykitWalletWake`), which pays
    /// nothing and shuts down before this returns. Nil while the app holds the wallet (its own feed reads them), or when
    /// the wallet is off, not installed, in use by another process or fails to open.
    /// The wake runs in turn with start, shutdown and wipe, so they wait for it.
    func openForWake() async -> [PaykitIncomingRequest]? {
        await lifecycle.whileClosed { attempt in
            // Checked in turn, as `openWallet` does: a wipe or sign-out queued before the wake has ended by now.
            guard await Self.allowsOpen(), PaykitFeatureFlags.isUIEnabled, Env.paykitDispatchOrigin != nil,
                  let secretKeyHex = Self.heldSecretKeyHex(), let identity = try? PubkyProfileManager.publicKeyFromSecretKey(secretKeyHex)
            else { return nil }
            var wake = PaykitWalletWake(homeserver: { PaykitHomeserver.app() }, includesUsdt: Env.isUsdtEnabled)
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
            return await wake.openForWake(isCurrent: { attempt.isCurrent })
        }
    }

    func start() async {
        await PaykitWalletStarts.counting { [lifecycle] in await lifecycle.start() }
    }

    /// The user's answers counted when a start was asked for, so a no or Later given while that start still waits behind
    /// another one answers it too (`openWallet`).
    struct AnswerCounts: Sendable, Equatable {
        let declines: Int
        let namingKeyDismissals: Int
    }

    @TaskLocal static var answerCountsAtStart: AnswerCounts?

    @MainActor
    static func answerCounts(restore: PaykitWalletRestore, takeover: PaykitSignerTakeover) -> AnswerCounts {
        AnswerCounts(declines: takeover.declines, namingKeyDismissals: restore.namingKeyDismissals)
    }

    /// Begins a start and counts the answers in the same main-actor hop; the start runs with them as
    /// `answerCountsAtStart`, so the open it queues reads them however long it waits.
    @MainActor
    static func beginCountingAnswers(
        starts: PaykitWalletStarts,
        restore: PaykitWalletRestore,
        takeover: PaykitSignerTakeover
    ) -> AnswerCounts {
        starts.begin()
        return answerCounts(restore: restore, takeover: takeover)
    }

    @MainActor
    static func beginCountingAnswers(starts: PaykitWalletStarts) -> AnswerCounts {
        beginCountingAnswers(starts: starts, restore: .shared, takeover: .shared)
    }

    /// Ends the feed and releases the store's writer, so another handle can open it. A takeover question or yes belongs
    /// to the identity signing out, so it goes too. A discarded sign-up keeps a restore that waits for its identity.
    func shutdown(forgetting: Forgetting = .everything) async {
        // The questions go first, so an answer given while the shutdown runs acts on nothing.
        await Self.resetQuestions()
        await Self.shutdown(lifecycle, takeover: PaykitSignerTakeover.shared) { wallet in
            // Side by side under one deadline, so the whole shutdown fits the bound a wipe gives it.
            async let withdrawn = Self.withdrawPublicEndpoints(wallet, from: .shared, deadline: Self.teardownDeadline)
            async let unregistered = withDeadline(Self.teardownDeadline) { await PaykitPush.shared.unregister(wallet) }
            _ = await (withdrawn, unregistered)
        }
        switch forgetting {
        case .everything: await Self.forgetIdentityState()
        case .allButPendingRestore: await Self.forgetIdentityState(keepingPendingRestore: true)
        case .nothing:
            // A question the closing wallet raised while it shut down goes too, a credit question included.
            await Self.resetQuestions()
        }
    }

    /// What a shutdown takes of the identity's local Paykit state.
    enum Forgetting {
        case everything
        /// An abandoned sign-up: a restore that waits belongs to the identity it names.
        case allButPendingRestore
        /// A sign-out, which forgets it once the session is gone, so a sign-out that fails keeps it.
        case nothing
    }

    /// The identity's local Paykit state goes, once a sign-out ended its session.
    func forgetIdentity() async {
        await Self.forgetIdentityState()
    }

    /// Releases the wallet when the app leaves the foreground and opens it again on return, in the order the scene
    /// changed. The app opens it on return only while the node runs; the node starting opens it otherwise.
    func sceneChanged(isActive: Bool) {
        scene.changed(isActive: isActive)
    }

    /// Opens the wallet after the scene's steps, while the app is in the foreground; in the background the return opens it.
    func startInForeground() {
        scene.startInForeground()
    }

    /// Credits a payment the user accepted the risk of, as a step of the wallet's own, so a sign-out or wipe waits for it
    /// and one already called leaves it nothing. Only the wallet of `identity`, open when the user answered, credits it; a
    /// credit left undone is asked again at a later receive.
    func creditAccepted(_ record: Data, identity: String?) async {
        await lifecycle.runStep { wallet, attempt in
            guard let wallet, attempt != nil, let identity, Self.openWalletIdentity == identity else { return }
            await PaykitWalletRequests.shared.creditAccepted(record, wallet: wallet)
        }
    }

    enum OnceResult: Equatable {
        case done
        /// Another process, such as the app while a wake runs in the extension, holds the store.
        case inUse
        /// Nothing enrolled to load, or it failed to load.
        case notOpened
    }

    /// Runs `body` on the open wallet, or, while it is closed, on the enrolled wallet loaded for the call and shut down
    /// after it. It never enrolls or restores: a wake check uses it. It runs as a step of the wallet's own, so a sign-out
    /// or wipe waits for it, and one already called leaves it nothing to run on.
    func runOnce(_ body: @escaping @Sendable (NativeWallet) async -> Void) async -> OnceResult {
        let result = OSAllocatedUnfairLock(initialState: OnceResult.notOpened)
        await lifecycle.runStep { wallet, attempt in
            // The lifecycle's attempt, read in the step that found no shutdown called, so one called later ends the load.
            guard let attempt else { return }
            if let wallet {
                await body(wallet)
                result.withLock { $0 = .done }
                return
            }
            let loaded = await Self.loadOnce(
                body, attempt: attempt, open: { try await Self.openWallet($0, loadOnly: true) }, close: Self.closeLoaded
            )
            result.withLock { $0 = loaded }
        }
        return result.withLock { $0 }
    }

    /// Loads the enrolled wallet within `attempt`, runs `body` on it unless the attempt ended meanwhile, and shuts it down.
    static func loadOnce<Wallet: Sendable>(
        _ body: @Sendable (Wallet) async -> Void,
        attempt: PaykitOpenAttempt,
        open: (PaykitOpenAttempt) async throws -> Wallet?,
        close: (Wallet) async -> Void
    ) async -> OnceResult {
        do {
            guard let wallet = try await open(attempt) else { return .notOpened }
            guard attempt.isCurrent else {
                await close(wallet)
                return .notOpened
            }
            await body(wallet)
            await close(wallet)
            return .done
        } catch WalletError.Storage(failure: .InUse) {
            return .inUse
        } catch {
            if attempt.isCurrent {
                Logger.warn("Paykit wallet not loaded for a single run: \(describe(error))", context: context)
            }
            return .notOpened
        }
    }

    /// The questions belong to the identity leaving, so an answer given meanwhile acts on nothing.
    private static func resetQuestions() async {
        await PaykitWalletRestore.shared.reset()
        await MainActor.run { PaykitCreditQuestions.shared.reset() }
    }

    /// The identity's reminders and the allowance state kept in memory go with it; the requests screens, the header's
    /// count and the allowances reload, and show none once the wallet is gone.
    private static func forgetIdentityState(keepingPendingRestore: Bool = false) async {
        await PaykitSubscriptionReminders.removeAll()
        await MainActor.run { PaykitSubscriptionReminders.Tap.shared.opensSubscriptions = false }
        PaykitWalletAllowances.shared.reset()
        PaykitWalletRequests.shared.forgetAcceptances()
        await resetQuestions()
        // The backup kept here is the identity's: the next one never restores or uploads it as its own.
        do {
            try PaykitWalletBackupRecord.forget(keepingPendingRestore: keepingPendingRestore)
        } catch {
            Logger.warn("Paykit wallet backup not forgotten: \(describe(error))", context: context)
        }
        await PaykitPush.shared.forget()
        await PaykitReceipts.shared.forget()
        NotificationCenter.default.post(name: PaykitWalletRequests.changedNotification, object: nil)
    }

    /// The open wallet's backup, or nil while it is closed, when the last one is carried instead. A failure throws, so the
    /// upload fails and is tried again rather than carrying an older backup.
    func backup() async throws -> PaykitWalletBackup? {
        // Only a wallet whose start is current: one a sign-out or wipe is closing has no backup to keep.
        guard let (wallet, attempt) = await lifecycle.openWallet() else { return nil }
        let backup: PaykitWalletBackup
        do {
            backup = try await PaykitWalletBackup(
                appId: wallet.appId().hex,
                state: wallet.backup().base64EncodedString(),
                outcomes: PaykitWalletRequests.shared.outcomeLedger(),
                identity: KeychainPaykitEnrollmentStateStore().load()?.identity
            )
        } catch {
            // The wallet closing under the read (WalletError.Closed) is the same as finding it closed.
            guard attempt.isCurrent else { return nil }
            throw error
        }
        return attempt.isCurrent ? backup : nil
    }

    /// The user's answer to who has the device a restored backup came from. A device lost, stolen or not known to be
    /// wiped can't have its wallet restored here (Dispatch spec 12.4): the backup is dropped and this device enrolls anew.
    /// `generation` is the restore questions' when the user answered: a sign-out or wipe since leaves the answer nothing.
    /// Returns false when the answer's open failed, so the question is asked again.
    @discardableResult
    func answerRestoreDevice(_ device: BackupDevice, generation: Int) async -> Bool {
        let attempt = await lifecycle.currentAttempt()
        guard await PaykitWalletRestore.shared.answer(device, attempt: attempt, generation: generation) else { return true }
        // A start like any other, so screens show the wallet opening rather than its load error.
        await PaykitWalletStarts.counting { await lifecycle.start(in: attempt) }
        await PaykitWalletRestore.shared.dropAnswer(for: attempt)
        // An open that failed, offline or refused, leaves the restore waiting: its question comes back to try again.
        if await lifecycle.openWallet() == nil, attempt.isCurrent, (try? PaykitWalletBackupRecord.load())?.restorePending == true {
            await PaykitWalletRestore.shared.askDeviceAgain(generation: generation)
            return false
        }
        return true
    }

    /// Runs a restore question's answer on the open wallet; the resolved outcomes it brings go through the ledger.
    /// Only on a wallet whose start is current, and only while the questions are those of `generation`: a closing wallet
    /// or another identity's never takes an answer given before a sign-out or wipe.
    func answerRestore(
        generation: Int,
        _ action: @MainActor @Sendable (PaykitWalletRestore, NativeWallet) async throws -> Void
    ) async throws {
        guard let (wallet, attempt) = await lifecycle.openWallet(), attempt.isCurrent else { throw WalletError.Closed }
        try await Self.answering(generation: generation, restore: .shared) { try await action($0, wallet) }
    }

    /// Runs `action` only while `restore`'s questions are still those of `generation`.
    @MainActor
    static func answering(
        generation: Int,
        restore: PaykitWalletRestore,
        _ action: @MainActor (PaykitWalletRestore) async throws -> Void
    ) async throws {
        guard restore.generation == generation else { throw CancellationError() }
        try await action(restore)
    }

    static func handleResolved(_ wallet: NativeWallet) -> @Sendable ([PaymentOutcome]) async throws -> Void {
        { try await PaykitWalletRequests.shared.handleOutcomes($0, wallet: wallet) }
    }

    /// The wallet wipe: the enrollment marker goes with the keychain wipe. The endpoints were withdrawn when the wipe
    /// stopped the wallet, while the session was still there.
    func wipe() async throws {
        await Self.resetQuestions()
        try await Self.wipe(lifecycle, takeover: PaykitSignerTakeover.shared)
        await Self.forgetIdentityState()
    }

    /// The user agreed that this device takes over signing from the identity's other signer: enrollment runs again with
    /// that yes, once.
    func confirmSignerTakeover() async {
        await PaykitWalletStarts.counting { await Self.confirmSignerTakeover(lifecycle, takeover: PaykitSignerTakeover.shared) }
    }

    /// Publishes the public endpoints now, after something they show changed, rather than at the next `receive`.
    func syncPublicEndpoints() async {
        await PaykitPublicEndpoints.shared.markStale()
        guard let (wallet, attempt) = await lifecycle.openWallet() else { return }
        await PaykitPublicEndpoints.shared.sync(wallet, in: attempt)
    }

    /// A sign-out or wipe takes the identity's endpoints down first, as 3.2.0 did, since payers could otherwise keep
    /// paying them. It signs with the Pubky session, so it runs before the session goes, and once no start can open
    /// another wallet. A homeserver that does not answer must not hold a sign-out or wipe. True when the withdrawal finished in time.
    @discardableResult
    static func withdrawPublicEndpoints(
        _ wallet: PaykitPublicEndpointsWallet,
        from endpoints: PaykitPublicEndpoints,
        deadline: Duration = .seconds(15)
    ) async -> Bool {
        guard await withDeadline(deadline, { await endpoints.withdraw(wallet) }) == nil else { return true }
        Logger.warn("Public Paykit endpoints withdrawal timed out", context: context)
        return false
    }

    func declineSignerTakeover() async {
        await PaykitSignerTakeover.shared.decline()
    }

    static func shutdown<Wallet: Sendable>(
        _ lifecycle: PaykitWalletLifecycle<Wallet>,
        takeover: PaykitSignerTakeover,
        teardown: PaykitWalletLifecycle<Wallet>.Teardown? = nil
    ) async {
        // The question goes first, so a yes given while the shutdown runs starts nothing.
        await takeover.decline()
        await lifecycle.shutdown(teardown: teardown)
        await takeover.decline()
    }

    static func wipe(_ lifecycle: PaykitWalletLifecycle<some Sendable>, takeover: PaykitSignerTakeover) async throws {
        // The question goes first, so a yes given while the wipe runs starts nothing.
        await takeover.decline()
        do {
            try await lifecycle.wipe()
        } catch {
            await takeover.decline()
            throw error
        }
        // As at a shutdown, a question an open already under way asked goes too.
        await takeover.decline()
    }

    /// The yes holds for the asking identity within the start it triggers; a yes that start did not use is dropped. A
    /// shutdown or wipe before that start ends its attempt, so the yes opens nothing after them, and a yes with no
    /// question open, as after either, starts nothing.
    static func confirmSignerTakeover(_ lifecycle: PaykitWalletLifecycle<some Sendable>, takeover: PaykitSignerTakeover) async {
        let attempt = await lifecycle.currentAttempt()
        guard await takeover.approve(attempt: attempt) else { return }
        await lifecycle.start(in: attempt)
        await takeover.dropApproval(for: attempt)
    }

    private static func shutDown(_ wallet: NativeWallet) async {
        do {
            try await wallet.shutdown()
        } catch {
            Logger.warn("Paykit wallet shutdown failed: \(describe(error))", context: context)
        }
    }

    /// Shuts down a wallet loaded for one call. It is no close of the app's wallet: no payment waits on it, and its reads
    /// end with it.
    private static func closeLoaded(_ wallet: NativeWallet) async {
        await shutDown(wallet)
        feedReads.closed()
    }

    private static let operations = PaykitWalletLifecycle<NativeWallet>.Operations(
        open: { try await PaykitWalletService.openWaitingForRelease($0) },
        close: { wallet in
            // Until the drain ends: a payment still waiting for its Lightning outcome stops waiting, so the close isn't held.
            PaykitPaymentWaits.setClosing(true)
            await PaykitWalletService.shutDown(wallet)
        },
        feed: { await PaykitWalletService.runFeed($0, attempt: $1) },
        removeStore: {
            if FileManager.default.fileExists(atPath: Env.paykitStorage.path) {
                try FileManager.default.removeItem(at: Env.paykitStorage)
            }
        },
        opened: {
            // An open wallet has nothing left to take over, whatever question an earlier start left open.
            Task { @MainActor in PaykitSignerTakeover.shared.clearQuestion() }
            NotificationCenter.default.post(name: PaykitWalletService.walletOpenedNotification, object: nil)
            // The stored requests are readable now, even before a receive brings anything new.
            NotificationCenter.default.post(name: PaykitWalletRequests.changedNotification, object: nil)
        },
        endFeedWait: { feedWaker.reset() },
        // A closed or wiped wallet's reads count for nothing.
        feedEnded: { feedReads.closed() },
        drain: {
            await PaykitWalletRequests.shared.outcomesHandled()
            await PaykitWalletRequests.shared.ordersSettled()
            PaykitPaymentWaits.setClosing(false)
        }
    )

    /// What opening must clear before it enrolls anew.
    struct StoreReset: Equatable {
        var removeStore = false
        var dropMarker = false
    }

    static func storeReset(
        state: PaykitEnrollmentState?,
        identity: String,
        scopes: String = PaykitSdkEnrollmentSteps.scopes.recordKey,
        storeExists: Bool,
        databaseExists: Bool
    ) -> StoreReset {
        guard let state else {
            // No marker on this device: the store was copied or restored, so it never goes live.
            return StoreReset(removeStore: storeExists)
        }
        if !state.matches(identity: identity, scopes: scopes) {
            // Another identity's wallet, one enrolled with other scopes, or a marker saved before either was recorded.
            return StoreReset(removeStore: storeExists, dropMarker: true)
        }
        if state.appId != nil, !databaseExists {
            // The marker came back without its store (a device backup restored here, or a reinstall); files left beside
            // the missing database go too.
            return StoreReset(removeStore: storeExists, dropMarker: true)
        }
        return StoreReset()
    }

    /// The one gate every start passes: a sign-out, reset, wipe or profile deletion is taking the identity's keys and
    /// session away, so a start meanwhile opens nothing. A wipe that failed part way keeps its gate up until it is
    /// retried, though its session hold has ended.
    static func allowsOpen() async -> Bool {
        guard await !PubkySessionService.shared.isTeardownRunning else { return false }
        return await MainActor.run { WipeCoordinator.shared.allowsWalletWork && !PubkyProfileManager.isProfileDeletionInFlight }
    }

    /// The key of the identity the wallet opens for. A pubky linked from Pubky Ring is Ring's: Bitkit enrolls only an identity
    /// whose key it holds itself.
    static func heldSecretKeyHex(
        isLinkedFromRing: Bool = AdoptedPubkyReference.current != nil,
        storedKey: () -> String? = { try? Keychain.loadString(key: .pubkySecretKey) }
    ) -> String? {
        guard !isLinkedFromRing, let key = storedKey(), !key.isEmpty else { return nil }
        return key
    }

    /// A wake in the notification extension holds the store for up to 30 seconds; the app opens it once that ends.
    private static func openWaitingForRelease(_ attempt: PaykitOpenAttempt) async throws -> NativeWallet? {
        let deadline = ContinuousClock.now + .seconds(30)
        while true {
            do {
                return try await openWallet(attempt)
            } catch WalletError.Storage(failure: .InUse) where ContinuousClock.now < deadline {
                try await Task.sleep(for: .seconds(2))
                try attempt.check()
            }
        }
    }

    private static func openWallet(_ attempt: PaykitOpenAttempt, loadOnly: Bool = false) async throws -> NativeWallet? {
        // Counted when the start was asked for, or else now, before the session check, so a no or Later the user gives
        // meanwhile answers this open too.
        var counts = answerCountsAtStart
        if counts == nil {
            counts = await MainActor.run { answerCounts(restore: .shared, takeover: .shared) }
        }
        let declinesAtStart = counts?.declines
        let namingKeyDismissalsAtStart = counts?.namingKeyDismissals
        guard await allowsOpen(),
              PaykitFeatureFlags.isUIEnabled,
              let dispatchOrigin = Env.paykitDispatchOrigin,
              let secretKeyHex = heldSecretKeyHex()
        else { return nil }
        let identity = try PubkyProfileManager.publicKeyFromSecretKey(secretKeyHex)
        let stateStore = PaykitAttemptStateStore(base: KeychainPaykitEnrollmentStateStore(), attempt: attempt)
        var state = try stateStore.load()
        let fileManager = FileManager.default
        let reset = storeReset(
            state: state,
            identity: identity,
            storeExists: fileManager.fileExists(atPath: Env.paykitStorage.path),
            databaseExists: fileManager.fileExists(atPath: PaykitWalletStore.databaseUrl(in: Env.paykitStorage).path)
        )
        if reset != StoreReset() {
            guard !loadOnly else { return nil }
            try attempt.write {
                if reset.removeStore {
                    try fileManager.removeItem(at: Env.paykitStorage)
                }
                if reset.dropMarker {
                    try Keychain.delete(key: .paykitEnrollment)
                }
            }
            state = nil
        }
        try attempt.check()
        try await PubkySessionService.shared.ensureDispatchSession(secretKeyHex: secretKeyHex)
        try attempt.check()

        let store = try PaykitWalletStore(directory: Env.paykitStorage)
        let host = try WalletHost(
            store: store,
            homeserver: PaykitHomeserver.app(),
            method: PaykitWalletPaymentMethod(rails: PaykitLivePaymentRails.shared),
            declaration: PaykitWalletPaymentMethod.declaration,
            endpoints: PaykitWalletPaymentMethod.endpoints,
            // Public endpoints are signed into the app record, which only a publishing app keeps on the Homeserver.
            config: WalletConfig(publishesRecord: true)
        )
        if let appId = state?.appId {
            let wallet = try await host.load(appId: appId)
            // A restore stopped between its marker and clearing its backup's pending mark has the backup cleared now, as
            // has another identity's that this identity's enrollment committed over.
            let record = try? PaykitWalletBackupRecord.load()
            if let record, record.restorePending,
               record.backup.appId.hexaData == appId || record.backup.identity.map({ PubkyPublicKeyFormat.matches($0, identity) }) == false
            {
                try? attempt.write { try PaykitWalletBackupRecord(backup: record.backup).save() }
            }
            // No backup of this wallet kept here, as after signing out and back in, an upgrade or a crash before the last
            // one: the backup takes it now rather than at its next change.
            if record?.restorePending != false || record?.backup.appId.hexaData != appId {
                Self.markBackupChanged()
            }
            feedReads.opened(identity: identity)
            return wallet
        }
        guard !loadOnly else { return nil }
        // Another identity's wallet never installs under this one: it enrolls anew. Its restore waits until that enrollment
        // commits, so a sign-up abandoned before keeps it for the identity it names.
        var otherIdentityRestore: PaykitWalletBackupRecord?
        if let record = try PaykitWalletBackupRecord.load(), record.restorePending {
            if record.backup.identity.map({ PubkyPublicKeyFormat.matches($0, identity) }) == false {
                otherIdentityRestore = record
            } else {
                // Never waits for the user here: the question stops this start, and the answer starts again.
                guard let device = await PaykitWalletRestore.shared.takeDevice(attempt: attempt) else {
                    try attempt.check()
                    await PaykitWalletRestore.shared.askDevice(unlessDismissedSince: namingKeyDismissalsAtStart)
                    return nil
                }
                if device != .unaccountedFor {
                    let wallet = try await restore(
                        record,
                        open: { try await host.restore(appId: $0, bytes: $1, sourceDevice: device) },
                        close: { await PaykitSdkEnrollmentSteps.close($0) },
                        stateStore: stateStore,
                        identity: identity,
                        attempt: attempt
                    )
                    feedReads.opened(identity: identity)
                    return wallet
                }
                try attempt.write { try PaykitWalletBackupRecord(backup: record.backup).save() }
            }
        }

        var identitySecret = secretKeyHex.hexaData
        defer { identitySecret.resetBytes(in: 0 ..< identitySecret.count) }
        let flow = PaykitEnrollmentFlow(
            steps: PaykitSdkEnrollmentSteps(enrollment: WalletEnrollment(store: store), host: host),
            stateStore: stateStore,
            clientId: PubkySessionService.clientID,
            identity: identity
        )
        let wallet = try await enroll(
            flow, identitySecret: identitySecret, dispatchOrigin: dispatchOrigin, attempt: attempt, takeover: PaykitSignerTakeover.shared,
            declinesAtStart: declinesAtStart
        )
        // A new App ID, which the backup names.
        if let wallet {
            if let otherIdentityRestore {
                do {
                    try attempt.write { try PaykitWalletBackupRecord(backup: otherIdentityRestore.backup).save() }
                } catch {
                    // The caller only closes a wallet it gets back, so one that never reaches it shuts down here.
                    await PaykitSdkEnrollmentSteps.close(wallet)
                    throw error
                }
            }
            markBackupChanged()
            feedReads.opened(identity: identity)
        }
        return wallet
    }

    /// `open` restores the backup's app from its App ID and bytes; a wallet opened that this restore can't hand back is
    /// passed to `close`.
    static func restore<Wallet>(
        _ record: PaykitWalletBackupRecord,
        open: (Data, Data) async throws -> Wallet,
        close: (Wallet) async -> Void,
        stateStore: PaykitEnrollmentStateStore,
        identity: String,
        attempt: PaykitOpenAttempt,
        restoreLedger: ([String: PaykitOutcomeRank]) async throws -> Void = { try await PaykitWalletRequests.shared.restoreOutcomeLedger($0) },
        recordStorage: PaykitWalletBackupRecord.Storage = .keychain,
        questions: PaykitWalletRestore? = nil
    ) async throws -> Wallet {
        guard let bytes = Data(base64Encoded: record.backup.state) else { throw WalletError.InvalidInput(field: "backup") }
        let appId = record.backup.appId.hexaData
        try attempt.check()
        let wallet: Wallet
        do {
            wallet = try await open(appId, bytes)
        } catch let WalletError.Recovery(failure) where failure.code() == backupNamingKey {
            if attempt.isCurrent {
                if let questions {
                    await questions.refuseNamingKey()
                } else {
                    await PaykitWalletRestore.shared.refuseNamingKey()
                }
            }
            throw WalletError.Recovery(failure: failure)
        }
        do {
            try attempt.check()
            // Outcomes the restore brings back act once: the feed that handles them starts after this returns.
            try await restoreLedger(record.backup.outcomes)
            // The marker makes the next start load the restored app, as after an enrollment on this device.
            var state = try PaykitEnrollmentState.fresh(identity: identity, scopes: PaykitSdkEnrollmentSteps.scopes.recordKey)
            state.appId = appId
            try stateStore.save(state)
            try attempt.write { try PaykitWalletBackupRecord(backup: record.backup).save(to: recordStorage) }
        } catch {
            // The caller only closes a wallet it gets back, so one that never reaches it shuts down here.
            await close(wallet)
            throw error
        }
        Logger.info("Restored Paykit wallet from backup", context: context)
        markBackupChanged()
        return wallet
    }

    /// `restoreOwnSigner` needs the user's yes (Paykit FFI README). Without one, enrollment stops and the takeover waits for
    /// the user's answer; a yes counts for one enrollment of the identity and attempt it was given for.
    static func enroll<Steps: PaykitEnrollmentSteps>(
        _ flow: PaykitEnrollmentFlow<Steps>,
        identitySecret: Data,
        dispatchOrigin: String,
        attempt: PaykitOpenAttempt,
        takeover: PaykitSignerTakeover,
        declinesAtStart: Int? = nil
    ) async throws -> Steps.Wallet? {
        let approved = await takeover.takeApproval(identity: flow.identity, attempt: attempt)
        var declines = declinesAtStart
        if declines == nil {
            declines = await takeover.declines
        }
        do {
            return try await flow.enroll(identitySecret: identitySecret, dispatchOrigin: dispatchOrigin, confirmSignerTakeover: { approved })
        } catch WalletError.SignerRestoreRequired {
            try attempt.check()
            Logger.info("Paykit enrollment waits for the user to confirm the signer takeover", context: context)
            // A no given while this enrollment ran answers it too, so the question doesn't come back at once.
            await takeover.ask(identity: flow.identity, unlessDeclinedSince: declines)
            return nil
        }
    }

    // MARK: - Feed

    private static func runFeed(_ wallet: NativeWallet, attempt: PaykitOpenAttempt) async {
        await PaykitPublicEndpoints.shared.resume(attempt)
        // Push calls can wait out several timeouts, so they never hold the feed (paykit-rs#840).
        Task.detached { await PaykitPush.shared.sync(wallet) }
        guard !Task.isCancelled else { return }
        await PaykitWalletAllowances.shared.showLedgerAlarm(wallet)
        guard !Task.isCancelled else { return }
        do {
            let outcomes = try await wallet.resumePayments()
            // Paykit calls don't stop for cancellation, so a feed that teardown cancelled meanwhile handles nothing more.
            guard !Task.isCancelled else { return }
            Logger.info("Resumed Paykit payments, outcomes=\(outcomes.count)", context: context)
            try await PaykitWalletRequests.shared.handleOutcomes(outcomes, wallet: wallet)
        } catch {
            guard !Task.isCancelled else { return }
            Logger.warn("Paykit payments did not resume: \(describe(error))", context: context)
        }
        while !Task.isCancelled {
            do {
                // This receive reads what a wake push that came before it announced.
                PaykitFeedNudge.shared.clear()
                let report = try await wallet.receive()
                guard !Task.isCancelled else { return }
                for event in report.events {
                    Logger.debug("Paykit event \(eventName(event.data))", context: context)
                }
                if report.events.contains(where: isPushRemoved) {
                    // Removed with its service or by a later App ID; registers again while push is still wanted.
                    Task.detached { await PaykitPush.shared.sync(wallet) }
                } else {
                    Task.detached { await PaykitPush.shared.afterReceive(wallet) }
                }
                if !report.events.isEmpty {
                    markBackupChanged()
                }
                let pending = try await wallet.unacknowledgedEvents()
                guard !Task.isCancelled else { return }
                let conflicts = pending.filter(isOwnRecordConflict).map { $0.id ?? Data() }
                if !conflicts.isEmpty {
                    await PaykitWalletRestore.shared.raiseOwnRecordConflict(conflicts)
                }
                try await acknowledgeHandled(pending, wallet: wallet)
                guard !Task.isCancelled else { return }
                await PaykitWalletRequests.shared.afterReceive(wallet)
                guard !Task.isCancelled else { return }
                await PaykitPublicEndpoints.shared.afterReceive(wallet, in: attempt)
                guard !Task.isCancelled else { return }
                await PaykitWalletAllowances.shared.afterReceive(wallet)
                guard !Task.isCancelled else { return }
                // An alarm raised while the app was closed, or by an `AccountEvent.alarm` this read handed over.
                await PaykitWalletAllowances.shared.showLedgerAlarm(wallet)
                guard !Task.isCancelled else { return }
                do {
                    try await PaykitWalletRestore.shared.afterReceive(wallet, handle: handleResolved(wallet))
                } catch {
                    Logger.warn("Paykit restore not followed up: \(describe(error))", context: context)
                }
                guard !Task.isCancelled else { return }
                await PaykitSubscriptionReminders.refresh { try? await PaykitWalletRequests.shared.incomingRequests() }
                guard !Task.isCancelled else { return }
                try await wallet.flush()
                guard !Task.isCancelled else { return }
                // A receipt the flush sent shows as sent now, not after the next wait.
                await PaykitWalletRequests.shared.refreshReceipts(wallet)
                guard !Task.isCancelled else { return }
                let notices = try await wallet.notices()
                guard !Task.isCancelled else { return }
                for notice in notices {
                    Logger.info("Paykit notice \(noticeName(notice.kind)) subject=\(subjectName(notice.settlement))", context: context)
                }
                let step = feedStep(stopped: report.stopped, more: report.more)
                // A read with more right behind it has not caught up yet.
                if step != .readAgain, !Task.isCancelled {
                    feedReads.read()
                    NotificationCenter.default.post(name: feedReadNotification, object: nil)
                }
                switch step {
                case .backOff:
                    Logger.warn("Paykit feed stopped at an event it needs handled", context: context)
                    try await Task.sleep(for: retryDelay)
                    continue
                case .readAgain:
                    continue
                case .waitForMore:
                    break
                }
                guard !Task.isCancelled else { return }
                switch try await feedWaker.wait({ try await wallet.feedWait(seconds: feedWaitSeconds) }) {
                case nil, .ready, .quiet, .readNow:
                    continue
                case .readLater, .other:
                    // A wake push while the app is open reads at once.
                    try await PaykitFeedNudge.shared.wait(upTo: retryDelay)
                }
            } catch {
                guard !Task.isCancelled else { return }
                Logger.warn("Paykit feed failed: \(describe(error))", context: context)
                try? await PaykitFeedNudge.shared.wait(upTo: retryDelay)
            }
        }
    }

    enum FeedStep: Equatable {
        case backOff, readAgain, waitForMore
    }

    /// A feed stopped at an event nothing here handles backs off: reading again at once would only spin, even with more
    /// events waiting behind it.
    static func feedStep(stopped: Bool, more: Bool) -> FeedStep {
        if stopped {
            return .backOff
        }
        return more ? .readAgain : .waitForMore
    }

    /// Acknowledges through the last of the leading events this layer handles, so the rest stay in
    /// `unacknowledgedEvents` for the flows that act on them.
    static func acknowledgeHandled(_ events: [WalletEvent], wallet: NativeWallet) async throws {
        guard let through = lastHandledId(events) else { return }
        try await wallet.acknowledgeEvents(through: through)
    }

    static func lastHandledId(_ events: [WalletEvent]) -> Data? {
        var through: Data?
        for event in events {
            guard isHandled(event.data) else { break }
            through = event.id ?? through
        }
        return through
    }

    static func isPushRemoved(_ event: WalletEvent) -> Bool {
        if case .delivery(event: .pushRemoved) = event.data {
            return true
        }
        return false
    }

    static func isOwnRecordConflict(_ event: WalletEvent) -> Bool {
        if case .account(.ownRecordConflict(_)) = event.data {
            return true
        }
        return false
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
        case .identityUpdated: ("identity_updated", true)
        case .renewalSeen: ("renewal_seen", true)
        case .certificateTaken: ("certificate_taken", true)
        case .memberDropped: ("member_dropped", true)
        case .memberChanged: ("member_changed", true)
        case .certificateRefused: ("certificate_refused", false)
        case .recordPublishFailed: ("record_publish_failed", true)
        case .recordEditsHeld: ("record_edits_held", false)
        case .recordBaseUnread: ("record_base_unread", false)
        // Raised as a notice: nothing to confirm, as a later record ends it.
        case .ownRecordConflict: ("own_record_conflict", true)
        case .removed: ("removed", false)
        case .left: ("left", false)
        case .accountGone: ("account_gone", false)
        case .accountBack: ("account_back", true)
        case .clockSkew: ("clock_skew", false)
        case .peerEquivocation: ("peer_equivocation", false)
        case .denyListChangeRefused: ("deny_list_change_refused", false)
        case .listsUnverified: ("lists_unverified", false)
        case .listsDiffer: ("lists_differ", false)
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
        case .droppedMessagesLost: "dropped_messages_lost"
        case .blockFloorHeld: "block_floor_held"
        case .floorRaiseWaiting: "floor_raise_waiting"
        case .automaticPaymentsHeld: "automatic_payments_held"
        case .stopNotRecorded: "stop_not_recorded"
        case .publicEndpointChangeNotPublished: "public_endpoint_change_not_published"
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
        case .restoreQuestionOpen: "restore_question_open"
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
            return String(describing: type(of: error))
        }
        switch error {
        case let .InvalidInput(field): return "invalid_input field=\(field)"
        case .SourceDeviceUnaccountedFor: return "source_device_unaccounted_for"
        case .NotJoined: return "not_joined"
        case .RestoreQuestionOpen: return "restore_question_open"
        case .EnrollmentUnavailable: return "enrollment_unavailable"
        case .EnrollmentConflict: return "enrollment_conflict"
        case .SignerRestoreRequired: return "signer_restore_required"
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
    private var woken: String?

    var lastReadIdentity: String? {
        lock.withLock { lastRead }
    }

    var openIdentity: String? {
        lock.withLock { walletIdentity }
    }

    /// A wallet opened under `identity`: an earlier wallet's reads count for nothing.
    func opened(identity: String) {
        lock.withLock {
            walletIdentity = identity
            lastRead = nil
            woken = nil
        }
    }

    func closed() {
        lock.withLock {
            walletIdentity = nil
            lastRead = nil
            woken = nil
        }
    }

    /// The open wallet's feed made a complete read.
    func read() {
        lock.withLock { lastRead = walletIdentity }
    }

    /// True once per identity while no read under it counted.
    func takeWake(identity: String) -> Bool {
        lock.withLock {
            guard !PubkyPublicKeyFormat.matches(lastRead, identity), !PubkyPublicKeyFormat.matches(woken, identity) else { return false }
            woken = identity
            return true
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

/// The wallet's steps for the scene, in the order it changed: the background releases the store, so a wake in the
/// notification extension can open it and iOS doesn't end a suspended app that holds a lock in the shared container,
/// and the foreground opens it again while the node runs.
final class PaykitSceneSteps: Sendable {
    /// The scene's last state and its count of changes, with the steps that follow them.
    private struct State {
        var tail: Task<Void, Never>?
        var isActive = true
        var changes = 0
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let start: @Sendable () async -> Void
    private let shutdown: @Sendable () async -> Void
    private let isNodeRunning: @Sendable () async -> Bool
    private let backgroundTime: @Sendable (@Sendable () async -> Void) async -> Void

    init(
        start: @escaping @Sendable () async -> Void,
        shutdown: @escaping @Sendable () async -> Void,
        isNodeRunning: @escaping @Sendable () async -> Bool,
        backgroundTime: @escaping @Sendable (@Sendable () async -> Void) async -> Void = { body in
            await BackgroundTime.during("Release the Paykit wallet") { await body() }
        }
    ) {
        self.start = start
        self.shutdown = shutdown
        self.isNodeRunning = isNodeRunning
        self.backgroundTime = backgroundTime
    }

    /// The step this change queued, which runs after those before it.
    @discardableResult
    func changed(isActive: Bool) -> Task<Void, Never> {
        state.withLock { state in
            state.isActive = isActive
            state.changes += 1
            let previous = state.tail
            let change = state.changes
            let step = Task.detached {
                if isActive {
                    await previous?.value
                    // Read when the step runs: the node stopping meanwhile leaves the wallet to its next start.
                    guard await self.isNodeRunning() else { return }
                    await self.startIfCurrent(change)
                } else {
                    await self.release(after: previous)
                }
            }
            state.tail = step
            return step
        }
    }

    /// Nil in the background, where the return opens it.
    @discardableResult
    func startInForeground() -> Task<Void, Never>? {
        state.withLock { state in
            guard state.isActive else { return nil }
            let previous = state.tail
            let change = state.changes
            let step = Task.detached {
                await previous?.value
                await self.startIfCurrent(change)
            }
            state.tail = step
            return step
        }
    }

    /// A start a later scene change overtook opens nothing: that change's own step decides.
    private func startIfCurrent(_ change: Int) async {
        guard state.withLock({ $0.isActive && $0.changes == change }) else { return }
        await start()
    }

    /// An open under way stops at once, and the background time starts with it; a start that had not begun yet is
    /// closed once it ends. The next start opens it again, keeping everything the identity holds.
    private func release(after previous: Task<Void, Never>?) async {
        await backgroundTime {
            await self.shutdown()
            guard let previous else { return }
            await previous.value
            await self.shutdown()
        }
    }
}
