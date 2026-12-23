import BitkitCore
import Combine
import Foundation
import os
import Paykit

enum PaykitAppApprovalError: Error {
    /// The Paykit wallet didn't open, so this device has no app of its own at the Dispatch and signs for none.
    case walletUnavailable
    /// The approval ended without a grant, so its link is of no use anymore.
    case dropped
    /// The app is approved, though nothing tells whether its sign-in went through.
    case unconfirmed
    /// Another connected app asks for payments under the same label.
    case labelTaken
}

/// The `WalletHost` calls about the identity's other apps, so they can run against a fake.
protocol PaykitAppApprovalHost: Sendable {
    func reviewApp(identitySecret: Data, link: String) async throws -> ReviewedApp
    func resumeAppApprovals(identitySecret: Data, grants: GrantApprover) async throws -> ResumedAppApprovals
    func apps(identitySecret: Data) async throws -> [AppSummaryView]
    func revokeApp(identitySecret: Data, appId: Data) async throws -> RevokedApp
}

extension WalletHost: PaykitAppApprovalHost {}

/// One opening of the Paykit wallet, for the calls its identity's key signs. From its close on none starts. The close waits a
/// little for those that run and then takes the store from them, so the key signs nothing new after a sign-out or a wipe.
final class PaykitSigningWallet: Sendable {
    typealias Sign = @Sendable (_ label: String, _ fields: [Data]) async throws -> SignedStatement

    /// Without a connection a call can take minutes.
    private static let closeLimit: Duration = .seconds(3)

    private struct State {
        /// Until when the close waits for the calls that run; nil while the wallet is open.
        var closesAt: ContinuousClock.Instant?
        var running = 0
        var waiting: [CheckedContinuation<Void, Never>] = []
    }

    /// The identity the wallet opened with.
    let publicKey: String
    /// The answers made for shops while the wallet is open, so none outlasts a sign-out or a wipe.
    let shopAnswers = OSAllocatedUnfairLock(initialState: [PaykitShopAnswer.Key: PaykitShopAnswer]())
    let progress = PaykitAppApprovalProgress()
    /// Whether a run goes on with the disconnects that were cut short.
    let isFinishingDisconnects = OSAllocatedUnfairLock(initialState: false)
    private let host: PaykitAppApprovalHost
    private let sign: Sign
    private let revokeStore: @Sendable () -> Void
    private let state = OSAllocatedUnfairLock(initialState: State())

    /// - Parameters:
    ///   - sign: Signs a statement with the wallet's own app.
    ///   - revokeStore: Takes the wallet's store from the calls that still run.
    init(host: PaykitAppApprovalHost, publicKey: String, sign: @escaping Sign, revokeStore: @escaping @Sendable () -> Void) {
        self.host = host
        self.publicKey = publicKey
        self.sign = sign
        self.revokeStore = revokeStore
    }

    /// Throws once the wallet closes, without making the call.
    func run<T>(_ call: (PaykitAppApprovalHost) async throws -> T) async throws -> T {
        let isOpen = state.withLock {
            guard $0.closesAt == nil else { return false }
            $0.running += 1
            return true
        }
        guard isOpen else { throw PaykitAppApprovalError.walletUnavailable }
        defer { callEnded() }
        return try await call(host)
    }

    func signStatement(label: String, fields: [Data]) async throws -> SignedStatement {
        try await run { _ in try await sign(label, fields) }
    }

    /// Lets no call start anymore, and answers until when the close waits for those that run.
    @discardableResult
    func close() -> ContinuousClock.Instant {
        state.withLock {
            let closesAt = $0.closesAt ?? .now.advanced(by: Self.closeLimit)
            $0.closesAt = closesAt
            return closesAt
        }
    }

    /// Closes the wallet and returns once no call runs, or a few seconds after its close. A call that runs on has lost the
    /// store by then: Paykit sends nothing it couldn't save, and gives the call no key once a save was refused.
    func callsEnded() async {
        _ = await withDeadline(close()) { await self.waitForCalls() }
        revokeStore()
    }

    private func waitForCalls() async {
        await withCheckedContinuation { continuation in
            let isIdle = state.withLock {
                guard $0.running > 0 else { return true }
                $0.waiting.append(continuation)
                return false
            }
            if isIdle {
                continuation.resume()
            }
        }
    }

    private func callEnded() {
        let waiting = state.withLock { state -> [CheckedContinuation<Void, Never>] in
            state.running -= 1
            guard state.running == 0 else { return [] }
            defer { state.waiting = [] }
            return state.waiting
        }
        waiting.forEach { $0.resume() }
    }
}

/// The key of the identity with the open wallet it signs in. The key is kept for one use only.
struct PaykitAppSigner {
    let secretKeyHex: String
    let wallet: PaykitSigningWallet
}

/// What is known of the approvals of one open wallet: how each last stood, and when they were last gone on with.
final class PaykitAppApprovalProgress: Sendable {
    /// The time Paykit wants between two resumes.
    private static let interval: TimeInterval = 60 * 60
    /// The time between two resumes of a pending approval while the app stays open.
    private static let pendingInterval: TimeInterval = 60

    private struct State {
        var outcomes: [Data: AppApprovalOutcome] = [:]
        var resumedAt: Date?
        /// Whether something may be left that no outcome tells.
        var isUnfinished = false
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    /// Whether to resume now. A pending approval stands for an hour from the user's yes, so it doesn't wait for the interval.
    /// With `onlyPending` nothing else is due than that and what a failure may have left.
    func beginResume(now: Date, onlyPending: Bool) -> Bool {
        state.withLock {
            let isPending = $0.outcomes.values.contains(.pending)
            guard isPending || $0.isUnfinished || !onlyPending else { return false }
            let wait: TimeInterval = if onlyPending {
                Self.pendingInterval
            } else if isPending || $0.isUnfinished {
                0
            } else {
                Self.interval
            }
            if let resumedAt = $0.resumedAt, now < resumedAt + wait {
                return false
            }
            $0.resumedAt = now
            $0.isUnfinished = false
            return true
        }
    }

    /// Something may be left to finish, so the next resume doesn't wait.
    func resumeSoon() {
        state.withLock { $0.isUnfinished = true }
    }

    /// The user approves the app anew, so how it stood before no longer counts.
    func beginApproval(_ appId: Data) {
        state.withLock { $0.outcomes[appId] = nil }
    }

    /// Keeps how the app's approval stood when its call ended, and answers how it stands: a resume can have ended it by then.
    func endApproval(_ appId: Data, _ outcome: AppApprovalOutcome) -> AppApprovalOutcome {
        state.withLock {
            if outcome == .pending, let resumed = $0.outcomes[appId] {
                return resumed
            }
            $0.outcomes[appId] = outcome
            return outcome
        }
    }

    var pending: Set<Data> {
        state.withLock { Set($0.outcomes.filter { $0.value == .pending }.keys) }
    }

    /// Keeps how the approvals stand after a resume, and answers those that stood differently before. One that was `pending`
    /// when it began and isn't named anymore ended in a call that failed, so nobody can say how.
    func endResume(_ resumed: [ResumedAppApproval], pending: Set<Data>) -> [ResumedAppApproval] {
        state.withLock { state in
            let unnamed = pending.subtracting(resumed.map(\.appId)).filter { state.outcomes[$0] == .pending }
            return (resumed + unnamed.map { ResumedAppApproval(appId: $0, outcome: .unconfirmed) }).filter {
                state.outcomes.updateValue($0.outcome, forKey: $0.appId) != $0.outcome
            }
        }
    }

    /// Keeps how an app's approval stands, and answers whether it stood differently before.
    @discardableResult
    func update(_ appId: Data, _ outcome: AppApprovalOutcome) -> Bool {
        state.withLock { $0.outcomes.updateValue(outcome, forKey: appId) != outcome }
    }
}

/// Approves the shops that ask to join the identity Bitkit holds, and finishes approvals that were cut short.
struct PaykitAppApproval: Sendable {
    private static let context = "PaykitAppApproval"
    /// Sent on the main thread for each approval that ended after its own call did.
    static let ended = PassthroughSubject<ResumedAppApproval, Never>()

    /// The key the Paykit wallet opens with: Bitkit's own, or the one Pubky Ring shares for a pubky linked from it.
    var secretKeyHex: @Sendable () -> String? = { PaykitWalletService.heldSecretKeyHex() }
    /// The open Paykit wallet; nil while none is open.
    var wallet: @Sendable () async -> PaykitSigningWallet? = { await PaykitWalletService.shared.signingWallet }
    /// Opens the Paykit wallet, which enrolls this identity's own Bitkit the first time, and answers with what kept it closed.
    var openWallet: @Sendable () async -> Error? = { await PaykitWalletService.shared.start() }
    /// What a grant needs first, done before Paykit asks for one: the grant itself has less than a minute.
    var prepareGrants: @Sendable (_ secretKeyHex: String) async throws -> Void = { secretKeyHex in
        try await PubkyService.configureClient()
        try await PubkyIdentityRepublisher.shared.republishBeforeApproval(
            publicKey: PubkyService.pubkyPublicKeyFromSecret(secretKeyHex: secretKeyHex)
        )
    }

    var approveReviewed: @Sendable (ReviewedApp, _ identitySecret: Data, GrantApprover) async throws -> AppApprovalOutcome = {
        try await $0.approve(identitySecret: $1, grants: $2)
    }

    var approveGrant: PaykitGrantApprover.Approval = PaykitGrantApprover.approveWithCore
    /// Told of a shop whose approval completed after a stop.
    var onResumed: @Sendable (WatchOnlyAccountShop) async throws -> Void = { try await WatchOnlyAccountManager.shared.finishSetup(shop: $0) }
    var now: @Sendable () -> Date = { Date() }

    /// What signs for `link`, with the Paykit wallet open; throws when the link names another pubky, or the screen showed one.
    func open(link: String, shownPublicKey: String?) async throws -> PaykitAppSigner {
        try await open { publicKey in
            try PubkyAuthRequest.requireExpectedSigner(authUrl: link) { publicKey }
            guard PubkyPublicKeyFormat.matches(publicKey, shownPublicKey) else { throw PaykitAppApprovalError.walletUnavailable }
        }
    }

    /// What signs for the identity, with the Paykit wallet open.
    func open(checking check: (_ publicKey: String) throws -> Void = { _ in }) async throws -> PaykitAppSigner {
        guard let secretKeyHex = secretKeyHex() else { throw PaykitAppApprovalError.walletUnavailable }
        try check(PubkyService.pubkyPublicKeyFromSecret(secretKeyHex: secretKeyHex))
        if let signer = await openSigner(secretKeyHex) {
            return signer
        }
        let failure = await openWallet()
        guard let signer = await openSigner(secretKeyHex) else {
            throw PaykitWalletService.isManagedElsewhere(failure) ? WalletError.NotSigner : PaykitAppApprovalError.walletUnavailable
        }
        return signer
    }

    /// Nil while no wallet of the key's identity is open.
    func openSigner(_ secretKeyHex: String) async -> PaykitAppSigner? {
        guard let wallet = await wallet(),
              let publicKey = try? PubkyService.pubkyPublicKeyFromSecret(secretKeyHex: secretKeyHex),
              PubkyPublicKeyFormat.matches(wallet.publicKey, publicKey)
        else { return nil }
        return PaykitAppSigner(secretKeyHex: secretKeyHex, wallet: wallet)
    }

    /// Paykit's own check of the request in `link`. Nothing is signed or sent for it. One that asks for the user's files too is
    /// refused: the screen names a shop's rights alone.
    func review(link: String, signer: PaykitAppSigner) async throws -> ReviewedApp {
        let app = try await callSigner(signer) { try await $0.reviewApp(identitySecret: $1, link: link) }
        guard app.summary().grantPaths.isEmpty else { throw PubkyAuthRequestError.unsupportedAppRequest }
        return app
    }

    /// Refuses a shop that would share its label with another connected app: nothing would tell their payment requests apart.
    func requireFreeLabel(for shop: PaykitShopRequest, signer: PaykitAppSigner) async throws {
        let apps = try await callSigner(signer) { try await $0.apps(identitySecret: $1) }
        let scope = AppScope.requestLabel(label: shop.label)
        guard !apps.contains(where: { $0.standing == .listed && $0.appId != shop.appId && $0.scopes?.contains(scope) == true })
        else { throw PaykitAppApprovalError.labelTaken }
    }

    /// Approves the shop the user accepted. A review is approved once: another try needs a new review and the user's next yes.
    func approve(_ app: ReviewedApp, of shop: PaykitShopRequest, signer: PaykitAppSigner) async throws -> AppApprovalOutcome {
        try await prepareGrants(signer.secretKeyHex)
        signer.wallet.progress.beginApproval(shop.appId)
        let grants = grants(signer)
        let outcome: AppApprovalOutcome
        do {
            outcome = try await callSigner(signer) { try await approveReviewed(app, $1, grants) }
        } catch let error as WalletError {
            // Only after a storage error can Paykit have kept the approval, and then resuming tells how it ended.
            guard case .Storage = error, let kept = await keptOutcome(of: shop, signer: signer) else { throw error }
            Logger.warn("Resumed an app's approval after \(PaykitWalletService.describe(error))", context: Self.context)
            outcome = kept
        }
        return signer.wallet.progress.endApproval(shop.appId, outcome)
    }

    /// Goes on with the approvals that were cut short, for the app's start and its return to the front. It asks nothing, and
    /// what fails is tried again the next time. Answers those whose outcome is new.
    /// - Parameter onlyPending: For an app that just stays open: goes on with a pending approval, at most once a minute. Paykit
    ///   ends one that stays pending.
    @discardableResult
    func resume(onlyPending: Bool = false) async -> [ResumedAppApproval] {
        // Asked before the key is read: the feed resumes after each of its reads.
        guard let progress = await wallet()?.progress, progress.beginResume(now: now(), onlyPending: onlyPending) else { return [] }
        guard let secretKeyHex = secretKeyHex(), let signer = await openSigner(secretKeyHex) else {
            progress.resumeSoon()
            return []
        }
        let pending = progress.pending
        do {
            try await prepareGrants(secretKeyHex)
            return try await progress.endResume(finishApprovals(signer), pending: pending)
        } catch WalletError.NotSigner {
            return []
        } catch {
            Logger.warn("App approvals did not resume: \(PaykitWalletService.describe(error))", context: Self.context)
            progress.resumeSoon()
            return []
        }
    }

    /// How the approval of `shop` stands after its call failed; nil when Paykit kept none.
    private func keptOutcome(of shop: PaykitShopRequest, signer: PaykitAppSigner) async -> AppApprovalOutcome? {
        let progress = signer.wallet.progress
        do {
            let approvals = try await finishApprovals(signer)
            let others = approvals.filter { $0.appId != shop.appId && progress.update($0.appId, $0.outcome) }
            await Self.tell(others)
            return approvals.first { $0.appId == shop.appId }?.outcome
        } catch {
            Logger.warn("A failed app approval did not resume: \(PaykitWalletService.describe(error))", context: Self.context)
            progress.resumeSoon()
            return nil
        }
    }

    /// Tells the screens of the approvals that ended.
    @MainActor
    static func tell(_ approvals: [ResumedAppApproval]) {
        for approval in approvals where approval.outcome != .pending {
            ended.send(approval)
            NotificationCenter.default.post(name: PaykitAuthorizedApps.changedNotification, object: nil)
        }
    }

    private func finishApprovals(_ signer: PaykitAppSigner) async throws -> [ResumedAppApproval] {
        let grants = grants(signer)
        let resumed = try await callSigner(signer) { try await $0.resumeAppApprovals(identitySecret: $1, grants: grants) }
        if let error = resumed.periodicWorkError {
            Logger.warn("Paykit signer work stopped: \(PaykitWalletService.describe(error))", context: Self.context)
            signer.wallet.progress.resumeSoon()
        }
        for approval in resumed.approvals {
            Logger.info("Resumed an app's approval: \(approval.outcome)", context: Self.context)
            if approval.outcome == .completed {
                await finishSetup(appId: approval.appId, secretKeyHex: signer.secretKeyHex)
            }
        }
        return resumed.approvals
    }

    private func grants(_ signer: PaykitAppSigner) -> PaykitGrantApprover {
        PaykitGrantApprover(secretKeyHex: signer.secretKeyHex) { [approveGrant] link, capabilities, clientId, secretKeyHex in
            try await signer.wallet.run { _ in try await approveGrant(link, capabilities, clientId, secretKeyHex) }
        }
    }

    /// The shop has joined either way, and its next link goes on with an account whose setup didn't finish.
    private func finishSetup(appId: Data, secretKeyHex: String) async {
        do {
            try await onResumed(PaykitShopConnection.Seller(secretKeyHex: secretKeyHex).shop(appId: appId))
        } catch {
            Logger.error("Failed to finish the setup of a shop's account: \(error)", context: Self.context)
        }
    }

    /// The signer does one call at a time and answers `InUse` while another one runs. It hasn't started then, so the call is made
    /// again after a second, for as long as the wallet stays open.
    func callSigner<T>(
        _ signer: PaykitAppSigner, _ call: (_ host: PaykitAppApprovalHost, _ identitySecret: Data) async throws -> T
    ) async throws -> T {
        var identitySecret = signer.secretKeyHex.hexaData
        defer { identitySecret.resetBytes(in: 0 ..< identitySecret.count) }
        while true {
            do {
                return try await signer.wallet.run { try await call($0, identitySecret) }
            } catch WalletError.Storage(failure: .InUse) {
                try await Task.sleep(for: .seconds(1))
            }
        }
    }
}

/// Makes the homeserver grant of an app Paykit approved, signed with the identity's key.
final class PaykitGrantApprover: GrantApprover {
    typealias Approval = @Sendable (_ link: String, _ capabilities: String, _ clientId: String, _ secretKeyHex: String) async throws -> Void

    static let approveWithCore: Approval = { link, capabilities, clientId, secretKeyHex in
        try await BitkitCore.pubkyApproveGrantAuth(
            authUrl: link, expectedCapabilities: capabilities, clientId: clientId, secretKeyHex: secretKeyHex
        )
    }

    private let secretKeyHex: String
    private let timeLimit: Duration
    private let approve: Approval

    /// Paykit waits for less than a minute. bitkit-core limits each of its requests, but not all of them together.
    init(secretKeyHex: String, timeLimit: Duration = .seconds(30), approve: @escaping Approval) {
        self.secretKeyHex = secretKeyHex
        self.timeLimit = timeLimit
        self.approve = approve
    }

    /// A grant that isn't answered in time still goes on to its end, so its outcome is unknown.
    func approveGrant(link: String, clientId: String, capabilities: String) async throws {
        let answer = FirstResult<Result<Void, GrantError>>()
        let limit = Task {
            try await Task.sleep(for: timeLimit)
            Logger.warn("App grant took too long", context: "PaykitGrantApprover")
            answer.resume(.failure(.Unknown))
        }
        defer { limit.cancel() }
        Task { await answer.resume(grant(link: link, clientId: clientId, capabilities: capabilities)) }
        try await answer.value().get()
    }

    /// `NotSent` lets Paykit ask for the grant again, so it only answers failures that come before anything is sent.
    private func grant(link: String, clientId: String, capabilities: String) async -> Result<Void, GrantError> {
        do {
            try await approve(link, capabilities, clientId, secretKeyHex)
            return .success(())
        } catch let error as PubkyError {
            // The case alone: the reason may quote the link, which holds the sign-in secret.
            Logger.warn("App grant failed: \(String(describing: error).prefix { $0 != "(" })", context: "PaykitGrantApprover")
            return .failure(Self.isBeforeSending(error) ? .NotSent : .Unknown)
        } catch PaykitAppApprovalError.walletUnavailable {
            return .failure(.NotSent)
        } catch {
            Logger.warn("App grant failed: \(type(of: error))", context: "PaykitGrantApprover")
            return .failure(.Unknown)
        }
    }

    private static func isBeforeSending(_ error: PubkyError) -> Bool {
        switch error {
        case .InvalidInput, .Refused, .InvalidCapabilities, .AuthFailed, .KeyError: true
        default: false
        }
    }
}
