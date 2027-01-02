import Foundation
import os
import Paykit

/// Runs start, shutdown and wipe one at a time, in call order. Shutdown and wipe end the current start's attempt when
/// called, so a start they overtake writes nothing more and shuts down whatever it opened.
///
/// While the app is in the background the wallet is closed, from `pause` to `resume`. That is no shutdown: the wallet opens
/// again as it was, and so does one whose start the background interrupted.
actor PaykitWalletLifecycle<Wallet: Sendable> {
    struct Operations: Sendable {
        /// Opens the wallet, or returns nil when there is nothing to open; its keychain and file writes go through the attempt.
        var open: @Sendable (PaykitOpenAttempt) async throws -> Wallet?
        var close: @Sendable (Wallet) async -> Void
        /// Called in place of `close` at a profile deletion: the app leaves the identity for good, which closes the wallet too.
        var leave: @Sendable (Wallet) async -> Void = { _ in }
        /// Called before `close` when the wallet's identity leaves this device: at a sign-out, a profile deletion or a wipe.
        var identityLeaves: @Sendable (Wallet) async -> Void = { _ in }
        /// Called in place of `identityLeaves` at a profile deletion, when set.
        var deletedProfileLeaves: (@Sendable (Wallet) async -> Void)?
        /// Called as soon as such a close is asked for, as it can wait for one before it.
        var leaveAsked: @Sendable () -> Void = {}
        /// Called at such a close as soon as nobody gets the wallet any more, also when none is open: what the close still does can
        /// wait for a server.
        var leaving: @Sendable () -> Void = {}
        /// Whether the open wallet is another identity's than the one signed in now. The next start closes that one first.
        var isOfAnother: @Sendable () -> Bool = { false }
        /// The identity signed in now, whose wallet a start opens.
        var identity: @Sendable () -> String? = { nil }
        /// Makes the last calls on that one before it closes.
        var otherLeaves: @Sendable (Wallet) async -> Void = { _ in }
        /// Awaited once that one closed, before the start opens the next.
        var otherClosed: @Sendable () async -> Void = {}
        /// Runs while the wallet is open; the attempt it opened in ends once a shutdown or wipe begins.
        var feed: @Sendable (Wallet, PaykitOpenAttempt) async -> Void
        var removeStore: @Sendable () throws -> Void
        /// Called once a start's wallet is open and current, before its feed runs, which lets the lists read first.
        var opened: @Sendable () -> Void = {}
        /// Called with true once a start failed as something couldn't be reached, and with false once the wallet is open after that or
        /// won't open by itself any more.
        var unreached: @Sendable (Bool) -> Void = { _ in }
        /// Awaited when a start finds nothing to open: Paykit is off, nobody is signed in, or another installation signs for
        /// the identity.
        var nothingToOpen: @Sendable () async -> Void = {}
        /// Ends a wait the feed is in at a close, so the close never waits it out.
        var endFeedWait: @Sendable () -> Void = {}
        /// Called at a close once the closed wallet's feed, if any, ended, and when a wallet that closed for the background doesn't
        /// come back, as when Paykit is off by then.
        var feedEnded: @Sendable () -> Void = {}
        /// Awaited at a close after the feed: work the wallet started outside its feed, such as a payment's outcome, ends
        /// before the close does, so none of it writes after a wipe.
        var drain: @Sendable () async -> Void = {}
        /// Called in place of `feedEnded` when the wallet closed only while the app is in the background, so it comes back with
        /// the same identity.
        var away: @Sendable () -> Void = {}
    }

    private enum Step {
        case open(PaykitOpenAttempt)
        case close(identityLeaves: Bool, appLeaves: Bool, Teardown?, onlyTeardown: Bool, Installed, then: @Sendable () async throws -> Void)
        case pause
    }

    typealias Teardown = @Sendable (Wallet) async -> Void
    /// Opens the installed wallet for a teardown that finds none open; nil when there is nothing to tear down.
    typealias Installed = @Sendable () async -> Wallet?

    private let operations: Operations
    private(set) var wallet: Wallet?
    /// The attempt `wallet` opened in, which a shutdown or wipe ends; the next start's may already be a new one.
    private var walletAttempt: PaykitOpenAttempt?
    private var feedTask: Task<Void, Never>?
    private var attempt: PaykitOpenAttempt?
    private var tail: Task<Void, Never>?

    /// How long whoever asks for a wallet that opens again waits for it.
    private static var openingLimit: Duration {
        .seconds(10)
    }

    private static var longestRetryPause: Duration {
        .seconds(30)
    }

    private var isPaused = false
    private var waitingForReturn: [CheckedContinuation<Void, Never>] = []
    private let away = OSAllocatedUnfairLock(initialState: false)
    /// Opens the wallet again after a return or a start that failed, and tries again while that fails.
    private var reopening: Task<Void, Never>?
    private var isUnreached = false {
        didSet {
            if !isUnreached {
                tapWait?.cancel()
            }
            if isUnreached != oldValue {
                operations.unreached(isUnreached)
            }
        }
    }

    /// What a server that asked an identity to wait refused its last start with, and until when it asked, by the identity.
    private var asked: [String?: (failure: Error, until: ContinuousClock.Instant)] = [:]
    /// The wait of a tap for that time.
    private var tapWait: Task<Void, Never>?

    private var isOpening = false
    private var waitingForOpening: [CheckedContinuation<Void, Never>] = []
    /// The check of the wallet that `attempt` opened, while it runs.
    private var checking: (attempt: PaykitOpenAttempt, task: Task<Error?, Never>)?

    init(operations: Operations) {
        self.operations = operations
    }

    /// Answers with what kept the wallet closed, which is logged already: nil when it is open, when there is nothing to open,
    /// or when a shutdown or wipe overtook the start. In the background it opens nothing and answers only after the return.
    /// One that couldn't reach something is made again by itself, as nothing else may tell once that can be reached.
    @discardableResult
    func start() async -> Error? {
        var attempt = currentAttempt()
        while true {
            if isPaused {
                await withCheckedContinuation { waitingForReturn.append($0) }
            }
            do {
                try await run(.open(attempt))
            } catch {
                if attempt.isCurrent {
                    if !mayOpenLater(after: error) {
                        endReopening()
                    } else if reopening == nil {
                        reopening = Task { await reopen(after: error) }
                    }
                }
                return error
            }
            guard let next = attempt.next else { return nil }
            attempt = next
        }
    }

    /// `start` on the user's tap, which doesn't wait for the next own try, but for as long as a server asked for by then.
    func startOnTap() async {
        let attempt = currentAttempt()
        if let until = serverWait?.until {
            let wait = Task { _ = try? await Task.sleep(until: until, clock: .continuous) }
            tapWait = wait
            await wait.value
        }
        guard attempt.isCurrent else { return }
        await start()
    }

    /// What a start now would be refused with, and until when. None reaches the server before.
    private var serverWait: (failure: Error, until: ContinuousClock.Instant)? {
        guard let asked = asked[operations.identity()], asked.until > .now else { return nil }
        return asked
    }

    /// The open wallet with the attempt it opened in, so a caller can tell when a shutdown or wipe ended it.
    func openWallet() -> (Wallet, PaykitOpenAttempt)? {
        guard let wallet, let walletAttempt else { return nil }
        return (wallet, walletAttempt)
    }

    /// The attempt the next start runs in, until shutdown or wipe ends it.
    func currentAttempt() -> PaykitOpenAttempt {
        let current = attempt ?? PaykitOpenAttempt()
        attempt = current
        return current
    }

    /// Ends the feed and releases the store's writer, so another handle can open it. The attempt ends first, so a start
    /// still under way opens nothing; `teardown` then makes its last calls on the open wallet before it closes, or on
    /// the one `installed` opens when none is open. Shutdowns run one at a time, so only the first finds the wallet
    /// open and an overlapping one waits for it.
    func shutdown(identityLeaves: Bool = false, teardown: Teardown? = nil, installed: @escaping Installed = { nil }) async {
        try? await shutdown(identityLeaves: identityLeaves, teardown: teardown, installed: installed, then: {})
    }

    /// Shuts down, then runs `body` while nothing uses the store and before a later start opens it. With `appLeaves` the app
    /// leaves its identity for good. With `onlyTeardown` nothing but `teardown` takes back what the identity shares.
    func shutdown(
        identityLeaves: Bool = false,
        appLeaves: Bool = false,
        teardown: Teardown? = nil,
        onlyTeardown: Bool = false,
        installed: @escaping Installed = { nil },
        then body: @escaping @Sendable () async throws -> Void
    ) async throws {
        comesBack(false)
        isUnreached = false
        attempt?.end(identityLeaves: identityLeaves, appLeaves: appLeaves, takesBack: !onlyTeardown)
        attempt = nil
        if identityLeaves {
            operations.leaveAsked()
        }
        try await run(.close(
            identityLeaves: identityLeaves, appLeaves: appLeaves, teardown, onlyTeardown: onlyTeardown, installed, then: body
        ))
    }

    /// Shuts down as the app was removed, then runs `body`, unless `stands` says that another one took its place. Asked and put in line in
    /// one turn, so a start of that one always comes after it.
    func shutdown(while stands: @Sendable () -> Bool, then body: @escaping @Sendable () async -> Void) async {
        guard stands() else { return }
        try? await shutdown(then: body)
    }

    /// Ends the starts under way, so nothing they still do is saved, without waiting for them, unless `stands` says that another app took
    /// the place of theirs. A shutdown has to follow.
    func endStarts(while stands: @Sendable () -> Bool) {
        guard stands() else { return }
        comesBack(false)
        isUnreached = false
        attempt?.end()
        attempt = nil
    }

    /// Runs `check` beside the open wallet, and shuts it down with what that throws, unless it was closed meanwhile. Whoever asks
    /// while one runs for that wallet gets its answer.
    func check(_ check: @escaping @Sendable () async throws -> Void) async -> Error? {
        guard wallet != nil, let opened = walletAttempt else { return nil }
        if let checking, checking.attempt === opened {
            return await checking.task.value
        }
        let task = Task {
            let failure = await failure(of: check, in: opened)
            if checking?.attempt === opened {
                checking = nil
            }
            return failure
        }
        checking = (opened, task)
        return await task.value
    }

    private func failure(of check: @Sendable () async throws -> Void, in opened: PaykitOpenAttempt) async -> Error? {
        do {
            try await check()
            return nil
        } catch {
            guard opened.isCurrent else { return nil }
            Logger.warn("Paykit wallet closes: \(PaykitWalletService.describe(error))", context: "PaykitWalletService")
            await shutdown()
            return error
        }
    }

    /// Shuts down, then deletes the store; throws when it could not be deleted. How long a server asked an identity to wait goes too, also
    /// where it did so to a start that this ended.
    func wipe() async throws {
        try await shutdown(identityLeaves: true) { [operations] in
            await self.forgetWaits()
            try operations.removeStore()
        }
    }

    private func forgetWaits() {
        asked = [:]
    }

    // MARK: In the background

    /// Whether the wallet is closed only for the background: from the pause until it is open again or won't be.
    nonisolated var isAway: Bool {
        away.withLock { $0 }
    }

    /// The app is in the background: closes the wallet and opens none until `resume`.
    func pause() async {
        guard !isPaused else { return }
        isPaused = true
        tapWait?.cancel()
        reopening?.cancel()
        reopening = nil
        if walletAttempt?.isCurrent == true {
            away.withLock { $0 = true }
        }
        attempt = attempt?.interrupted()
        try? await run(.pause)
    }

    /// The app is back: opens the wallet that `pause` closed, and lets the starts that waited go on.
    func resume() {
        guard isPaused else { return }
        isPaused = false
        let waiting = waitingForReturn
        waitingForReturn = []
        waiting.forEach { $0.resume() }
        if isAway {
            reopening = Task { await reopen() }
        }
    }

    /// Tries again as long as `mayOpenLater` says that this can help.
    private func reopen(after failure: Error? = nil) async {
        defer {
            if !Task.isCancelled {
                reopening = nil
            }
        }
        let start = ContinuousClock.now
        var pause = Duration.seconds(1)
        var failure = failure
        while !Task.isCancelled {
            if let failure {
                guard mayOpenLater(after: failure) else {
                    endReopening()
                    return
                }
                try? await Task.sleep(for: pause)
                pause = min(pause * 2, Self.longestRetryPause)
            }
            while !Task.isCancelled, let until = serverWait?.until {
                try? await Task.sleep(until: until, clock: .continuous)
            }
            guard !Task.isCancelled else { return }
            do {
                try await run(.open(currentAttempt()))
                if wallet != nil {
                    Logger.info("Paykit wallet open again after \(start.duration(to: .now))", context: "PaykitWalletService")
                }
                return
            } catch {
                failure = error
            }
        }
    }

    /// After a return unless another installation signs, another phone goes on with it or only a newer Bitkit can open it, after a
    /// start only while something can't be reached or the notification extension reads a push.
    private func mayOpenLater(after failure: Error) -> Bool {
        guard isAway else { return PaykitWalletService.couldNotReach(failure) || PaykitWalletWake.isInUse(failure) }
        if case WalletError.UpdateRequired = failure {
            return false
        }
        return !PaykitWalletService.isManagedElsewhere(failure) && !PaykitWalletPause.isRefusal(failure)
    }

    private func comesBack(_ isAway: Bool) {
        away.withLock { $0 = isAway }
        if !isAway {
            reopening?.cancel()
            reopening = nil
        }
    }

    /// A wallet that was away counts as any other closed one from now on.
    private func staysClosed() {
        guard isAway else { return }
        comesBack(false)
        operations.feedEnded()
    }

    /// As `staysClosed`, and a start that failed before isn't made again by itself either.
    private func endReopening() {
        staysClosed()
        comesBack(false)
        isUnreached = false
    }

    /// Returns once no start, shutdown or wipe runs or waits for one that does.
    func stepsEnded() async {
        while let last = tail {
            await last.value
            guard last != tail else { return }
        }
    }

    /// The open wallet. While one opens again after the app's return, this waits for it: the user may have tapped already. Not
    /// before its opening began, as the close may wait for whoever asks.
    func openedWallet() async -> Wallet? {
        if isAway, isOpening {
            _ = await withDeadline(Self.openingLimit) { await self.openingEnded() }
        }
        return wallet
    }

    private func openingEnded() async {
        guard isOpening else { return }
        await withCheckedContinuation { waitingForOpening.append($0) }
    }

    /// Runs `body` in turn with start, shutdown and wipe while no wallet is open, so each waits for it rather than finding
    /// the store in use or deleting it under `body`. Nil when the wallet is open or the attempt ended; a shutdown or wipe
    /// ends `body`'s attempt at once, so it can stop early.
    func whileClosed<T: Sendable>(_ body: @escaping @Sendable (PaykitOpenAttempt) async -> T?) async -> T? {
        let attempt = currentAttempt()
        let previous = tail
        let task = Task { () -> T? in
            await previous?.value
            guard attempt.isCurrent, isClosed else { return nil }
            return await body(attempt)
        }
        tail = Task { _ = await task.value }
        return await task.value
    }

    private var isClosed: Bool {
        wallet == nil
    }

    private func run(_ step: Step) async throws {
        let previous = tail
        let task = Task {
            await previous?.value
            try await perform(step)
        }
        tail = Task { _ = await task.result }
        try await task.value
    }

    private func perform(_ step: Step) async throws {
        switch step {
        case let .open(attempt):
            try await open(attempt)
        case let .close(identityLeaves, appLeaves, teardown, onlyTeardown, installed, body):
            if identityLeaves, wallet == nil {
                operations.leaving()
            }
            if wallet == nil, let teardown, let opened = await installed() {
                // Closed again within this step, so the store never has two.
                await takeBack(from: opened, identityLeaves: identityLeaves && !onlyTeardown, appLeaves: appLeaves, teardown: teardown)
                await appLeaves ? operations.leave(opened) : operations.close(opened)
            }
            await close(identityLeaves: identityLeaves, appLeaves: appLeaves, teardown: teardown, onlyTeardown: onlyTeardown)
            try await body()
        case .pause:
            await close(identityLeaves: false, appLeaves: false, teardown: nil)
        }
    }

    private func open(_ attempt: PaykitOpenAttempt) async throws {
        guard attempt.isCurrent else { return }
        guard wallet == nil else {
            if operations.isOfAnother() {
                // The starts that wait in this attempt go on with the next one, a sign-in of its own.
                self.attempt = attempt.replaced()
                await close(identityLeaves: true, appLeaves: false, teardown: operations.otherLeaves)
                await operations.otherClosed()
            }
            return
        }
        if let serverWait {
            // Also after a sign-out or a refusal that came as the app left the screen, which told nobody.
            isUnreached = true
            throw serverWait.failure
        }
        let identity = operations.identity()
        isOpening = true
        defer {
            isOpening = false
            let waiting = waitingForOpening
            waitingForOpening = []
            waiting.forEach { $0.resume() }
        }
        do {
            guard let opened = try await operations.open(attempt) else {
                if attempt.isCurrent {
                    endReopening()
                }
                await operations.nothingToOpen()
                return
            }
            guard attempt.isCurrent else {
                if attempt.takesBack {
                    await operations.identityLeaves(opened)
                }
                await attempt.appLeft ? operations.leave(opened) : operations.close(opened)
                return
            }
            wallet = opened
            walletAttempt = attempt
            comesBack(false)
            operations.opened()
            isUnreached = false
            let feed = operations.feed
            feedTask = Task.detached { await feed(opened, attempt) }
        } catch {
            // Also of a start that ended meanwhile, as when the app left the screen.
            let pause = PaykitWalletService.pauseAsked(by: error)
            if pause > .zero {
                asked = asked.filter { $0.value.until > .now }
                asked[identity] = (error, .now.advanced(by: pause))
            }
            guard attempt.isCurrent else { return }
            if PaykitWalletService.couldNotReach(error) {
                isUnreached = true
            }
            Logger.error("Paykit wallet did not open: \(PaykitWalletService.describe(error))", context: "PaykitWalletService")
            if PaykitWalletService.isManagedElsewhere(error) {
                await operations.nothingToOpen()
            }
            throw error
        }
    }

    /// Both at once: each has its own time limit, and a sign-out waits for neither to the end.
    private func takeBack(from wallet: Wallet, identityLeaves: Bool, appLeaves: Bool, teardown: Teardown?) async {
        let leaves = appLeaves ? operations.deletedProfileLeaves ?? operations.identityLeaves : operations.identityLeaves
        async let left: Void? = identityLeaves ? leaves(wallet) : nil
        async let tornDown: Void? = teardown?(wallet)
        _ = await (left, tornDown)
    }

    /// The wallet shuts down before the feed is awaited: Paykit's calls ignore task cancellation, and a closed wallet ends
    /// a feed call in progress sooner than its wait would.
    private func close(identityLeaves: Bool, appLeaves: Bool, teardown: Teardown?, onlyTeardown: Bool = false) async {
        let feed = feedTask
        feed?.cancel()
        feedTask = nil
        walletAttempt = nil
        if let wallet {
            self.wallet = nil
            if identityLeaves {
                operations.leaving()
            }
            await takeBack(from: wallet, identityLeaves: identityLeaves && !onlyTeardown, appLeaves: appLeaves, teardown: teardown)
            await appLeaves ? operations.leave(wallet) : operations.close(wallet)
        }
        // Also with no feed: a wake asked for meanwhile, or reads an open counted, belong to the closed wallet.
        operations.endFeedWait()
        await feed?.value
        await operations.drain()
        if isAway {
            operations.away()
        } else {
            operations.feedEnded()
        }
    }
}

/// The one signer restore of a launch or a sign-in ran already, which says nothing about who signs for the identity.
struct PaykitSignerRestoreUsed: Error {}

/// One generation of starts. Shutdown and wipe end it; from then on its writes are refused, and `end` waits for a write
/// in progress, so none lands after. The background ends it too, as does the sign-in of another identity, and then the next one goes on in
/// its place.
final class PaykitOpenAttempt: @unchecked Sendable {
    /// Recursive, as what a write does can save the enrollment marker, which is a write of its own.
    private let lock = NSRecursiveLock()
    private var ended = false
    private var endedByLeaving = false
    private var endedByAppLeaving = false
    private var endedTakingBack = false
    private var following: PaykitOpenAttempt?
    /// Shared with the attempts that go on in the place of this one: a return from the background is no new sign-in.
    private let mayRestoreSigner: OSAllocatedUnfairLock<Bool>

    init() {
        mayRestoreSigner = OSAllocatedUnfairLock(initialState: true)
    }

    private init(after interrupted: PaykitOpenAttempt) {
        mayRestoreSigner = interrupted.mayRestoreSigner
    }

    /// The attempt that goes on after the background interrupted this one or another identity signed in; nil when neither did.
    var next: PaykitOpenAttempt? {
        lock.withLock { following }
    }

    /// Ends it for the background and answers the one that goes on in its place.
    func interrupted() -> PaykitOpenAttempt {
        let next = PaykitOpenAttempt(after: self)
        lock.withLock {
            ended = true
            following = next
        }
        return next
    }

    /// Ends it as its wallet was another identity's, and answers the one that goes on for the identity signed in now.
    func replaced() -> PaykitOpenAttempt {
        let next = PaykitOpenAttempt()
        lock.withLock {
            ended = true
            following = next
        }
        return next
    }

    var isCurrent: Bool {
        lock.withLock { !ended }
    }

    /// Whether it ended because the wallet's identity leaves this device.
    var identityLeft: Bool {
        lock.withLock { endedByLeaving }
    }

    /// Whether it ended because the wallet's app leaves its identity for good.
    var appLeft: Bool {
        lock.withLock { endedByAppLeaving }
    }

    /// Whether a wallet that still opened in it takes back what the identity shares before it closes. A wipe does that on its own.
    var takesBack: Bool {
        lock.withLock { endedTakingBack }
    }

    func end(identityLeaves: Bool = false, appLeaves: Bool = false, takesBack: Bool = true) {
        lock.withLock {
            ended = true
            endedByLeaving = identityLeaves
            endedByAppLeaving = appLeaves
            endedTakingBack = identityLeaves && takesBack
        }
    }

    func check() throws {
        guard isCurrent else { throw CancellationError() }
    }

    /// Runs `restore` as the one signer restore of a launch or a sign-in, and none once the attempt ended. Every start until
    /// then shares it, a tap on Retry too, so none takes signing back from a device that took it over since.
    ///
    /// After `NotSent`, `RetryLater` and `NotSigner` the next start may run it again, as after a signer that was busy and didn't
    /// start on it. `NotSigner` changed nothing, and comes again while another installation signs. The other two can come after
    /// the restore took effect, but that left its records on this phone: the next start finishes it without a second one, or
    /// gets `NotSigner` if another installation took over.
    func restoringSigner(_ restore: () async throws -> Data) async throws -> Data {
        try lock.withLock {
            guard !ended else { throw CancellationError() }
            try mayRestoreSigner.withLock {
                guard $0 else { throw PaykitSignerRestoreUsed() }
                $0 = false
            }
        }
        do {
            return try await restore()
        } catch {
            switch error as? WalletError {
            case .NotSent, .RetryLater, .NotSigner, .Storage(failure: .InUse): mayRestoreSigner.withLock { $0 = true }
            default: break
            }
            throw error
        }
    }

    func write(_ body: () throws -> Void) throws {
        try lock.withLock {
            guard !ended else { throw CancellationError() }
            try body()
        }
    }

    /// Runs `body` while the attempt neither ends nor writes anything else.
    func holding<T>(_ body: () throws -> T) rethrows -> T {
        try lock.withLock(body)
    }
}

/// The enrollment marker as one start sees it: saves stop once the start's attempt ended.
struct PaykitAttemptStateStore: PaykitEnrollmentStateStore {
    let base: PaykitEnrollmentStateStore
    let attempt: PaykitOpenAttempt
    /// Once an app doesn't come back: the identity still lists it, so what it sent can be paid.
    var onReplaced: (PaykitEnrollmentState.ReplacedApp) -> Void = {
        PaykitWalletRequests.shared.appWasRemoved($0.appId, endsSent: false)
    }

    func load() throws -> PaykitEnrollmentState? {
        try base.load()
    }

    func save(_ state: PaykitEnrollmentState) throws {
        // While the marker still names the app, as Bitkit can be closed in between.
        if let replaced = try base.load()?.replaced, state.hasReplaced(replaced) {
            try attempt.check()
            onReplaced(replaced)
        }
        try attempt.write { try base.save(state) }
    }

    /// The attempt's lock first, as in a write that changes the marker.
    func changing<T>(_ change: () throws -> T) throws -> T {
        try attempt.holding { try base.changing(change) }
    }
}

/// Which signer of one identity this wallet is, as its wallet backup keeps it, so a restored wallet still knows.
struct PaykitSignerIdStore {
    /// Nil when nothing tells.
    var load: () throws -> Data?
    var save: (Data) throws -> Void

    /// The one of `identity`, never another's. Saves stop once `attempt` ended.
    static func backedUp(
        _ attempt: PaykitOpenAttempt, identity: Data, in backup: PaykitWalletBackupStore = .keychain
    ) -> PaykitSignerIdStore {
        PaykitSignerIdStore(
            load: { try backup.current().signerId(of: identity) },
            save: { signerId in try attempt.write { try backup.update { $0.setSignerId(signerId, of: identity) } } }
        )
    }
}
