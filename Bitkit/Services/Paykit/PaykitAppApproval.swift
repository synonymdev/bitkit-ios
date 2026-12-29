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

    /// What the signer on this phone may need.
    struct SignerCare: Sendable {
        /// Restores it where Paykit finds its records damaged, once per start.
        var restore: @Sendable (_ identitySecret: Data) async throws -> Void
        /// Keeps the ID it signs by, which can have changed in a restore whose answer was lost.
        var keepId: @Sendable (Data) async throws -> Void
        /// Starts the identity's account again at a server that lost it, or only finishes a start that was cut short.
        var startAccountAgain: @Sendable (_ identitySecret: Data, AccountLoss?, _ isFinishing: Bool) async throws -> Void
        /// Keeps whether another installation signs for the identity.
        var noteSigner: @Sendable (_ isElsewhere: Bool) throws -> Void
        /// Whether an answer says that another installation signs, see `PaykitWalletService.saysSignedElsewhere`.
        var saysElsewhere: @Sendable (Error) -> Bool = { PaykitWalletService.isManagedElsewhere($0) }
        /// Signs from here on in the place of another installation, see `PaykitManageHere`.
        var takeOverSigning: @Sendable (_ identitySecret: Data) async throws -> Void = { _ in throw WalletError.NotSigner }
    }

    /// Without a connection a call can take minutes.
    private static let closeLimit: Duration = .seconds(3)

    private struct State {
        /// Until when the close waits for the calls that run; nil while the wallet is open.
        var closesAt: ContinuousClock.Instant?
        var running = 0
        var waiting: [CheckedContinuation<Void, Never>] = []
        var isTurnTaken = false
        /// Those that come after the one whose turn it is.
        var turns: [CheckedContinuation<Void, Never>] = []
    }

    /// The identity the wallet opened with.
    let publicKey: String
    /// The answers made for shops while the wallet is open, so none outlasts a sign-out or a wipe.
    let shopAnswers: OSAllocatedUnfairLock<[PaykitShopAnswer.Key: PaykitShopAnswer]>
    let progress: PaykitAppApprovalProgress
    /// Whether a run goes on with the disconnects that were cut short.
    let isFinishingDisconnects = OSAllocatedUnfairLock(initialState: false)
    /// Whether another installation signs for the identity, as noted last.
    private let isSignedElsewhere: OSAllocatedUnfairLock<Bool>
    /// Nil where Pubky Ring signs for the identity.
    private let signerCare: SignerCare?
    private let host: PaykitAppApprovalHost
    private let sign: Sign
    private let revokeStore: @Sendable () -> Void
    private let state = OSAllocatedUnfairLock(initialState: State())

    /// - Parameters:
    ///   - sign: Signs a statement with the wallet's own app.
    ///   - revokeStore: Takes the wallet's store from the calls that still run.
    ///   - earlier: The wallet that was closed while the app was in the background: that of the same identity goes on with its
    ///     answers and the progress of its approvals.
    init(
        host: PaykitAppApprovalHost, publicKey: String, signerCare: SignerCare? = nil, sign: @escaping Sign,
        revokeStore: @escaping @Sendable () -> Void, continuing earlier: PaykitSigningWallet? = nil
    ) {
        let earlier = earlier?.publicKey == publicKey ? earlier : nil
        shopAnswers = earlier?.shopAnswers ?? OSAllocatedUnfairLock(initialState: [:])
        progress = earlier?.progress ?? PaykitAppApprovalProgress()
        isSignedElsewhere = earlier?.isSignedElsewhere ?? OSAllocatedUnfairLock(initialState: false)
        self.host = host
        self.signerCare = signerCare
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

    /// Restores the signer after a call that found its records damaged.
    func restoreSigner(identitySecret: Data) async throws {
        guard let signerCare else { throw WalletError.SignerRestoreRequired }
        try await run { _ in try await signerCare.restore(identitySecret) }
    }

    /// Only the user's tap calls it, unless it finishes the start of an earlier one.
    func startAccountAgain(identitySecret: Data, _ loss: AccountLoss?, isFinishing: Bool = false) async throws {
        guard let signerCare else { throw WalletError.NotSigner }
        try await run { _ in try await signerCare.startAccountAgain(identitySecret, loss, isFinishing) }
    }

    /// Only the user's tap calls it.
    func takeOverSigning(identitySecret: Data) async throws {
        guard let signerCare else { throw WalletError.NotSigner }
        try await run { _ in try await signerCare.takeOverSigning(identitySecret) }
        // It may have apps left to take off the identity.
        progress.resumeSoon()
    }

    func keepSignerId(_ signerId: Data) async {
        do {
            try await signerCare?.keepId(signerId)
        } catch {
            Logger.warn("The ID of the Paykit signer not kept: \(PaykitWalletService.describe(error))", context: "PaykitSigningWallet")
        }
    }

    func saysElsewhere(_ error: Error) -> Bool {
        signerCare?.saysElsewhere(error) ?? PaykitWalletService.isManagedElsewhere(error)
    }

    func noteSigner(isElsewhere: Bool) {
        do {
            try signerCare?.noteSigner(isElsewhere)
        } catch {
            Logger.warn("Who signs for the Paykit identity not kept: \(PaykitWalletService.describe(error))", context: "PaykitSigningWallet")
        }
        let wasElsewhere = isSignedElsewhere.withLock { noted in
            defer { noted = isElsewhere }
            return noted
        }
        if isElsewhere != wasElsewhere {
            // An open list of the apps shows who signs.
            NotificationCenter.default.post(name: PaykitAuthorizedApps.changedNotification, object: nil)
        }
    }

    func signStatement(label: String, fields: [Data]) async throws -> SignedStatement {
        try await run { _ in try await sign(label, fields) }
    }

    /// Runs approvals and resumes one after the other, in the order they came. A resume names only the app, so while an approval
    /// runs nobody could tell whether it means that one or an earlier one.
    func takeTurn<T>(_ operation: () async throws -> T) async rethrows -> T {
        await withCheckedContinuation { continuation in
            let isNext = state.withLock {
                guard $0.isTurnTaken else {
                    $0.isTurnTaken = true
                    return true
                }
                $0.turns.append(continuation)
                return false
            }
            if isNext {
                continuation.resume()
            }
        }
        defer { turnEnded() }
        return try await operation()
    }

    private func turnEnded() {
        let next = state.withLock { state -> CheckedContinuation<Void, Never>? in
            guard !state.turns.isEmpty else {
                state.isTurnTaken = false
                return nil
            }
            return state.turns.removeFirst()
        }
        next?.resume()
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

    /// Returns once nothing has the turn and no call runs, without closing the wallet.
    func callsSettled() async {
        await takeTurn {}
        await waitForCalls()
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

/// Whether a read of the feed brought a newer version of the identity's document. Another app may sign for the identity since, which
/// only the signer's own work finds out. Kept beside the wallet, so none is lost while that closes or opens.
final class PaykitIdentityUpdates: Sendable {
    static let shared = PaykitIdentityUpdates()

    private let isNew = OSAllocatedUnfairLock(initialState: false)

    func note(in events: [WalletEvent]) {
        let isUpdated = events.contains {
            if case .account(.identityUpdated) = $0.data {
                true
            } else {
                false
            }
        }
        if isUpdated {
            isNew.withLock { $0 = true }
        }
    }

    /// Whether there was one since the last call.
    func take() -> Bool {
        isNew.withLock { isNew in
            defer { isNew = false }
            return isNew
        }
    }
}

/// What is known of the approvals of one open wallet: how each app's newest one stands, and when they were last gone on with.
/// Paykit keeps one for each link the user accepted. A resume names those of an app in that order, but none that has ended.
final class PaykitAppApprovalProgress: Sendable {
    /// The time Paykit wants between two resumes.
    private static let interval: TimeInterval = 60 * 60
    /// The time between two resumes of a pending approval while the app stays open.
    private static let pendingInterval: TimeInterval = 60

    private struct Approval {
        /// Its own link, after those before it that failed: it goes on with their account. Empty for one the wallet opened with.
        var links: [String]
        var outcome: AppApprovalOutcome

        var link: String? {
            links.last
        }

        var hasEnded: Bool {
            outcome == .completed || outcome == .dropped
        }
    }

    private struct State {
        /// By app.
        var newest: [Data: Approval] = [:]
        /// By app, the links after the newest approval, whose own approval failed or hasn't ended its call.
        var unapproved: [Data: [String]] = [:]
        /// By app, a failed approval that Paykit may have kept. The next resume settles it.
        var doubtful: [Data: Approval] = [:]
        /// By app, how many approvals Paykit names at most; nil until a resume told of those the wallet opened with.
        var open: [Data: Int]?
        var resumedAt: Date?
        /// Whether something may be left that no outcome tells.
        var isUnfinished = false

        func isOpen(_ appId: Data, link: String) -> Bool {
            [newest[appId], doubtful[appId]].contains { $0?.link == link && $0?.hasEnded == false }
        }

        func openApprovals(_ appId: Data, besides link: String) -> Int? {
            open.map { max(0, $0[appId, default: 0] - (isOpen(appId, link: link) ? 1 : 0)) }
        }

        /// Counts the approval of `link` once, also when it was open before. Before `newest` changes.
        mutating func count(_ appId: Data, link: String, isOpen: Bool) {
            guard let others = openApprovals(appId, besides: link) else { return }
            open?[appId] = others + (isOpen ? 1 : 0)
        }

        mutating func begin(_ appId: Data, link: String) {
            guard !isOpen(appId, link: link), unapproved[appId]?.last != link else { return }
            unapproved[appId, default: []].append(link)
        }
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    /// Whether to resume now. A pending approval stands for an hour from the user's yes, so it doesn't wait for the interval.
    /// With `onlyPending` nothing else is due than that and what a failure may have left.
    func beginResume(now: Date, onlyPending: Bool) -> Bool {
        state.withLock {
            let isPending = $0.newest.values.contains { $0.outcome == .pending }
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

    /// The user accepted `link`. An account that is set up for it waits for its approval, also once that failed.
    func beginApproval(_ appId: Data, link: String) {
        state.withLock { $0.begin(appId, link: link) }
    }

    /// Paykit may have kept the approval of `link`, so the next resume doesn't wait.
    func mayHaveKept(_ appId: Data, link: String) {
        state.withLock {
            $0.isUnfinished = true
            guard !$0.isOpen(appId, link: link) else { return }
            $0.count(appId, link: link, isOpen: true)
            $0.begin(appId, link: link)
            $0.doubtful[appId] = Approval(links: $0.unapproved[appId] ?? [], outcome: .pending)
        }
    }

    /// Settles the doubtful approvals before those that Paykit names count. It has kept one only if it names as many of the app as
    /// may be open. Otherwise nobody can tell whose they are, so how an earlier one ended says nothing about them.
    func settle(_ resumed: [ResumedAppApproval]) {
        state.withLock { state in
            for (appId, approval) in state.doubtful {
                if let open = state.open?[appId], resumed.filter({ $0.appId == appId }).count >= open {
                    state.newest[appId] = approval
                    state.unapproved[appId] = state.unapproved[appId].map { Array($0.dropFirst(approval.links.count)) }
                } else if let newest = state.newest[appId], newest.hasEnded {
                    state.newest[appId] = nil
                    state.unapproved[appId] = newest.links + (state.unapproved[appId] ?? [])
                }
            }
            state.doubtful = [:]
        }
    }

    /// The links whose accounts still wait when an approval of the app completes, the newest one or an earlier one.
    func waitingLinks(_ appId: Data, isNewest: Bool) -> Set<String> {
        state.withLock { Set(($0.unapproved[appId] ?? []) + (isNewest ? [] : $0.newest[appId]?.links ?? [])) }
    }

    func hasEnded(_ appId: Data) -> Bool {
        state.withLock { $0.newest[appId]?.hasEnded == true }
    }

    /// How many approvals of the app Paykit names at most, without the one of `link`; nil when nobody knows.
    func openApprovals(_ appId: Data, besides link: String) -> Int? {
        state.withLock { $0.openApprovals(appId, besides: link) }
    }

    /// How the approval of `link` stands, as long as it is the app's newest.
    func outcome(of link: String, appId: Data) -> AppApprovalOutcome? {
        state.withLock { $0.newest[appId].flatMap { $0.link == link ? $0.outcome : nil } }
    }

    /// Keeps how the user's newest approval of the app stood when its call ended. An earlier one that was pending still goes on.
    func endApproval(_ appId: Data, link: String, _ outcome: AppApprovalOutcome) {
        state.withLock {
            let earlier = $0.newest[appId]
            let links = (earlier?.link == link ? earlier?.links ?? [] : []) + ($0.unapproved[appId] ?? []) + [link]
            let approval = Approval(links: links, outcome: outcome)
            $0.count(appId, link: link, isOpen: !approval.hasEnded)
            $0.newest[appId] = approval
            $0.unapproved[appId] = nil
            $0.doubtful[appId] = nil
            if earlier?.outcome == .pending, outcome != .pending {
                $0.isUnfinished = true
            }
        }
    }

    /// Keeps how the approvals stand after a resume, and answers those that stood differently before. Only an app's newest one
    /// counts, and once that has ended, all that Paykit names are earlier ones. One that was pending and isn't named anymore
    /// ended in a call that failed, so nobody can say how. An earlier one that is pending still goes on.
    func endResume(_ resumed: [ResumedAppApproval]) -> [ResumedAppApproval] {
        state.withLock { state in
            state.open = resumed.reduce(into: [:]) { open, approval in
                if approval.outcome == .pending || approval.outcome == .unconfirmed {
                    open[approval.appId, default: 0] += 1
                }
            }
            var named = Set<Data>()
            let newest = resumed.reversed().filter { named.insert($0.appId).inserted }.reversed()
            let unnamed = state.newest.filter { $0.value.outcome == .pending && !named.contains($0.key) }.keys
            let changed = (newest + unnamed.map { ResumedAppApproval(appId: $0, outcome: .unconfirmed) }).filter {
                let known = state.newest[$0.appId]
                guard known?.hasEnded != true, known?.outcome != $0.outcome else { return false }
                state.newest[$0.appId] = Approval(links: known?.links ?? [], outcome: $0.outcome)
                return true
            }
            if resumed.contains(where: { $0.outcome == .pending && state.newest[$0.appId]?.outcome != .pending }) {
                state.isUnfinished = true
            }
            return changed
        }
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
    /// A refusal is noted for Bitkit's own pubky, so nothing goes on by itself until Ring approves again.
    var isOwnKeyHeldBack: @Sendable () -> Bool = { PaykitSessionRefusal.isNotedForOwnPubky() }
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
    var identityUpdates = PaykitIdentityUpdates.shared
    /// A deletion of the profile takes the wallet away, so nothing goes on by itself meanwhile.
    var isDeletingProfile: @Sendable () async -> Bool = { await PubkyProfileManager.isProfileDeletionInFlight }
    /// Told that the signer stopped, or goes on.
    var accountLoss = PaykitAccountLoss.shared
    /// Told of a shop whose approval completed after a stop, and of its other links, whose accounts wait for their own.
    var onResumed: @Sendable (WatchOnlyAccountShop, _ waitingLinks: Set<String>) async throws -> Void = {
        try await WatchOnlyAccountManager.shared.finishSetup(shop: $0, exceptFor: $1)
    }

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
        let publicKey = try PubkyService.pubkyPublicKeyFromSecret(secretKeyHex: secretKeyHex)
        try check(publicKey)
        var signer = await openSigner(secretKeyHex)
        var failure: Error?
        if signer == nil {
            failure = await openWallet()
            signer = await openSigner(secretKeyHex)
        }
        // While Ring's approval is missing, Ring signs for the pubky, also where the wallet is open. Nothing signs while that can't be read.
        guard let isRefused = try? PaykitSessionRefusal.knownRefusal(of: publicKey) else { throw PaykitAppApprovalError.walletUnavailable }
        guard !isRefused else { throw WalletError.NotSigner }
        guard let signer else {
            if case WalletError.UpdateRequired? = failure {
                throw WalletError.UpdateRequired
            }
            // A takeover that was cut short is finished by the same button, which another signer's screen has.
            let isElsewhere = PaykitWalletService.isManagedElsewhere(failure) || failure is PaykitSessionRefusal.Refused
                || failure.map(PaykitWalletService.isStartUnfinished) == true
            throw isElsewhere ? WalletError.NotSigner : PaykitAppApprovalError.walletUnavailable
        }
        return signer
    }

    /// Nil while no wallet of the key's identity is open.
    func openSigner(_ secretKeyHex: String) async -> PaykitAppSigner? {
        await wallet().flatMap { Self.signer(secretKeyHex, for: $0) }
    }

    /// Nil unless the key is that of the wallet's identity.
    private static func signer(_ secretKeyHex: String, for wallet: PaykitSigningWallet) -> PaykitAppSigner? {
        guard let publicKey = try? PubkyService.pubkyPublicKeyFromSecret(secretKeyHex: secretKeyHex),
              PubkyPublicKeyFormat.matches(wallet.publicKey, publicKey)
        else { return nil }
        return PaykitAppSigner(secretKeyHex: secretKeyHex, wallet: wallet)
    }

    /// Paykit's own check of the request in `link`. Nothing is signed or sent for it. One that asks for the user's files too is
    /// refused: the screen names a shop's rights alone. Paykit's own folder for a right isn't such a file, and Paykit says what
    /// that folder is for. A path without a purpose is the app's own wish.
    func review(link: String, signer: PaykitAppSigner) async throws -> ReviewedApp {
        try await callSigner(signer) { try await Self.review(link, on: $0, identitySecret: $1) }
    }

    private static func review(_ link: String, on host: PaykitAppApprovalHost, identitySecret: Data) async throws -> ReviewedApp {
        let app = try await host.reviewApp(identitySecret: identitySecret, link: link)
        guard app.summary().grantPaths.allSatisfy({ $0.purpose != nil }) else { throw PubkyAuthRequestError.unsupportedAppRequest }
        return app
    }

    /// Approves the shop the user accepted, in the wallet's turn. A review is approved once: another try needs a new review and
    /// the user's next yes. When it fails, an earlier approval of the shop stands as before.
    func approve(
        _ app: ReviewedApp, of shop: PaykitShopRequest, link: String, signer: PaykitAppSigner
    ) async throws -> AppApprovalOutcome {
        try await prepareGrants(signer.secretKeyHex)
        let grants = grants(signer)
        let outcome: AppApprovalOutcome
        do {
            // A signer that found its records damaged has used up the review, so the yes goes on with a new one.
            outcome = try await callSigner(signer, again: { host, identitySecret in
                try await approveReviewed(Self.review(link, on: host, identitySecret: identitySecret), identitySecret, grants)
            }, { try await approveReviewed(app, $1, grants) })
        } catch where PaykitWalletService.isStartUnfinished(error) {
            // Nothing was approved. Finishing that start can outlast the user's yes, so they are asked again.
            try await finishAccountStart(signer)
            throw CancellationError()
        } catch let error as WalletError {
            // Only after a storage error can Paykit have kept the approval, and then resuming tells how it ended.
            guard case .Storage = error, let kept = await keptOutcome(of: shop, link: link, signer: signer) else { throw error }
            Logger.warn("Resumed an app's approval after \(PaykitWalletService.describe(error))", context: Self.context)
            outcome = kept
        }
        signer.wallet.progress.endApproval(shop.appId, link: link, outcome)
        return outcome
    }

    /// Goes on with the approvals that were cut short, for the app's start and its return to the front. It asks nothing, and
    /// what fails is tried again the next time. Answers those whose outcome is new.
    /// - Parameter onlyPending: For an app that just stays open: goes on with a pending approval, or after a newer version of the
    ///   identity's document, at most once a minute. Paykit ends an approval that stays pending.
    @discardableResult
    func resume(onlyPending: Bool = false) async -> [ResumedAppApproval] {
        guard !isOwnKeyHeldBack(), await !isDeletingProfile(), let wallet = await wallet() else { return [] }
        return await wallet.takeTurn {
            // Again: a refusal can have been noted, or a deletion begun, while another call had its turn.
            guard !isOwnKeyHeldBack(), await !isDeletingProfile() else { return [] }
            let progress = wallet.progress
            if identityUpdates.take() {
                progress.resumeSoon()
            }
            // Asked before the key is read: the feed resumes after each of its reads.
            guard progress.beginResume(now: now(), onlyPending: onlyPending) else { return [] }
            guard let secretKeyHex = secretKeyHex(), let signer = Self.signer(secretKeyHex, for: wallet) else {
                progress.resumeSoon()
                return []
            }
            do {
                try await prepareGrants(secretKeyHex)
                let approvals = try await resumeApprovals(signer)
                await finishSetups(of: approvals, signer: signer)
                return progress.endResume(approvals)
            } catch WalletError.NotSigner {
                return []
            } catch {
                Logger.warn("App approvals did not resume: \(PaykitWalletService.describe(error))", context: Self.context)
                progress.resumeSoon()
                return []
            }
        }
    }

    /// How the approval of `link` stands after its call failed; nil when Paykit didn't keep it, or when nobody can tell.
    private func keptOutcome(of shop: PaykitShopRequest, link: String, signer: PaykitAppSigner) async -> AppApprovalOutcome? {
        let progress = signer.wallet.progress
        let earlier = progress.openApprovals(shop.appId, besides: link)
        do {
            var approvals = try await resumeApprovals(signer)
            // Those of a shop are named in their order and without a link, so only one more than before is surely the new one.
            let named = approvals.indices.filter { approvals[$0].appId == shop.appId }
            var kept: AppApprovalOutcome?
            if let earlier, let last = named.last, named.count > earlier {
                kept = approvals.remove(at: last).outcome
            }
            await finishSetups(of: approvals, besides: link, signer: signer)
            await Self.tell(progress.endResume(approvals).filter { kept == nil || $0.appId != shop.appId })
            return kept
        } catch {
            Logger.warn("A failed app approval did not resume: \(PaykitWalletService.describe(error))", context: Self.context)
            progress.mayHaveKept(shop.appId, link: link)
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

    private func resumeApprovals(_ signer: PaykitAppSigner) async throws -> [ResumedAppApproval] {
        let grants = grants(signer)
        var version = accountLoss.version
        let resume = {
            let resumed = try await callSigner(signer) { host, identitySecret in
                version = accountLoss.version
                return try await host.resumeAppApprovals(identitySecret: identitySecret, grants: grants)
            }
            switch resumed.periodicWorkError {
            case nil, .SignerRestoreRequired:
                await signer.wallet.keepSignerId(resumed.signerId)
            default:
                // As without a network, another phone may be the signer by now, whose ID the backup may hold already.
                break
            }
            return resumed
        }
        var resumed = try await resume()
        if case .SignerRestoreRequired = resumed.periodicWorkError {
            do {
                try await restoreSigner(signer)
                let ended = resumed.approvals.filter { $0.outcome == .completed || $0.outcome == .dropped }
                resumed = try await resume()
                // One that ended is named once.
                resumed.approvals.insert(contentsOf: ended, at: 0)
            } catch {
                // What the first call answered still counts.
                Logger.warn("Paykit signer not restored: \(PaykitWalletService.describe(error))", context: Self.context)
            }
        }
        if let error = resumed.periodicWorkError {
            Logger.warn("Paykit signer work stopped: \(PaykitWalletService.describe(error))", context: Self.context)
            signer.wallet.progress.resumeSoon()
            if signer.wallet.saysElsewhere(error) {
                signer.wallet.noteSigner(isElsewhere: true)
                accountLoss.signerIsElsewhere(at: version)
            } else if PaykitWalletService.isSignerStopped(error) {
                accountLoss.signerFound(isStopped: true, at: version)
            }
        } else {
            signer.wallet.noteSigner(isElsewhere: false)
            accountLoss.signerFound(isStopped: false, at: version)
        }
        for approval in resumed.approvals {
            Logger.info("Resumed an app's approval: \(approval.outcome)", context: Self.context)
        }
        return resumed.approvals
    }

    /// - Parameter link: The link whose call resumed these. None is surely its own, also when it was open before.
    private func finishSetups(of approvals: [ResumedAppApproval], besides link: String? = nil, signer: PaykitAppSigner) async {
        let progress = signer.wallet.progress
        progress.settle(approvals)
        for (index, approval) in approvals.enumerated() where approval.outcome == .completed {
            let appId = approval.appId
            let isTriedAgain = link.map { progress.outcome(of: $0, appId: appId) != nil } ?? false
            let isNewest = !isTriedAgain && !progress.hasEnded(appId) && !approvals[(index + 1)...].contains { $0.appId == appId }
            await finishSetup(
                appId: appId, waitingLinks: progress.waitingLinks(appId, isNewest: isNewest), secretKeyHex: signer.secretKeyHex
            )
            if !isNewest {
                // An earlier link of the shop. Nobody is told, but the shop has joined.
                NotificationCenter.default.post(name: PaykitAuthorizedApps.changedNotification, object: nil)
            }
        }
    }

    private func grants(_ signer: PaykitAppSigner) -> PaykitGrantApprover {
        PaykitGrantApprover(secretKeyHex: signer.secretKeyHex) { [approveGrant] link, capabilities, clientId, secretKeyHex in
            try await signer.wallet.run { _ in try await approveGrant(link, capabilities, clientId, secretKeyHex) }
        }
    }

    /// The shop has joined either way, and its next link goes on with an account whose setup didn't finish.
    private func finishSetup(appId: Data, waitingLinks: Set<String>, secretKeyHex: String) async {
        do {
            try await onResumed(PaykitShopConnection.Seller(secretKeyHex: secretKeyHex).shop(appId: appId), waitingLinks)
        } catch {
            Logger.error("Failed to finish the setup of a shop's account: \(error)", context: Self.context)
        }
    }

    typealias SignerCall<T> = (_ host: PaykitAppApprovalHost, _ identitySecret: Data) async throws -> T

    /// A call that finds a start of the account cut short is made once more after that start is finished.
    func callSigner<T>(_ signer: PaykitAppSigner, _ call: SignerCall<T>) async throws -> T {
        do {
            return try await callSigner(signer, again: call, call)
        } catch where PaykitWalletService.isStartUnfinished(error) {
            try await finishAccountStart(signer)
        }
        return try await callSigner(signer, again: call, call)
    }

    /// A call that finds the signer's records on this phone damaged is made once more after they are restored, as `again` where
    /// the first one used something up. The user hears of it only when that fails.
    private func callSigner<T>(_ signer: PaykitAppSigner, again: SignerCall<T>, _ call: SignerCall<T>) async throws -> T {
        var identitySecret = signer.secretKeyHex.hexaData
        defer { identitySecret.resetBytes(in: 0 ..< identitySecret.count) }
        func run(_ call: SignerCall<T>) async throws -> T {
            try await waitingForSigner { try await signer.wallet.run { try await call($0, identitySecret) } }
        }
        // That it goes on again only its own work tells, see `resumeApprovals`: Paykit answers some calls also while it is stopped.
        let version = accountLoss.version
        do {
            do {
                return try await run(call)
            } catch WalletError.SignerRestoreRequired {
                try await restoreSigner(signer)
                return try await run(again)
            }
        } catch where signer.wallet.saysElsewhere(error) {
            signer.wallet.noteSigner(isElsewhere: true)
            accountLoss.signerIsElsewhere(at: version)
            throw error
        } catch where PaykitWalletService.isSignerStopped(error) || PaykitWalletService.isStartUnfinished(error) {
            accountLoss.signerFound(isStopped: true, at: version)
            throw error
        }
    }

    private func restoreSigner(_ signer: PaykitAppSigner) async throws {
        var identitySecret = signer.secretKeyHex.hexaData
        defer { identitySecret.resetBytes(in: 0 ..< identitySecret.count) }
        try await waitingForSigner { try await signer.wallet.restoreSigner(identitySecret: identitySecret) }
    }

    /// Starts the identity's account again at a server that lost it, see `PaykitWalletService.startAccountAgain`.
    func startAccountAgain(_ loss: AccountLoss?) async throws {
        try await startAccountAgain(loss, isFinishing: false, signer: open())
    }

    /// Finishes a start of the account that was cut short, see `PaykitWalletService.isStartUnfinished`. The user confirmed that one
    /// already, so nobody is asked. One that can't go on stays theirs to begin again, and one that they began meanwhile goes on.
    private func finishAccountStart(_ signer: PaykitAppSigner) async throws {
        // Its wallet closes with a sign-out or wipe, which ends the call this is for.
        try await PaykitWalletService.startAccountAgain(
            accountLoss, start: { _ in try await startAccountAgain(nil, isFinishing: true, signer: signer) }, isLeaving: { false }
        )
    }

    private func startAccountAgain(_ loss: AccountLoss?, isFinishing: Bool, signer: PaykitAppSigner) async throws {
        var identitySecret = signer.secretKeyHex.hexaData
        defer { identitySecret.resetBytes(in: 0 ..< identitySecret.count) }
        try await waitingForSigner {
            try await signer.wallet.startAccountAgain(identitySecret: identitySecret, loss, isFinishing: isFinishing)
        }
        // It may have apps left to take off the identity.
        signer.wallet.progress.resumeSoon()
    }

    /// The signer does one call at a time and answers `InUse` while another one runs. It hasn't started then, so the call is made
    /// again after a second, for as long as the wallet stays open.
    private func waitingForSigner<T>(_ call: () async throws -> T) async throws -> T {
        while true {
            do {
                return try await call()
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
