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

/// What this run of the app knows of its approvals: how each last stood, and when they were last gone on with.
final class PaykitAppApprovalProgress: Sendable {
    static let shared = PaykitAppApprovalProgress()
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
    /// With `onlyPending` nothing else is due.
    func beginResume(now: Date, onlyPending: Bool) -> Bool {
        state.withLock {
            let isPending = $0.outcomes.values.contains(.pending)
            guard isPending || !onlyPending else { return false }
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
    /// The host of the open Paykit wallet; nil while none is open.
    var host: @Sendable () async -> PaykitAppApprovalHost? = { await PaykitWalletService.shared.host }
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
    var progress = PaykitAppApprovalProgress.shared
    var now: @Sendable () -> Date = { Date() }

    /// The key that signs for `link`, with the Paykit wallet open; throws when the link names another pubky.
    func open(link: String) async throws -> String {
        try await open { secretKeyHex in
            try PubkyAuthRequest.requireExpectedSigner(authUrl: link) { try PubkyService.pubkyPublicKeyFromSecret(secretKeyHex: secretKeyHex) }
        }
    }

    /// The identity's key, with the Paykit wallet open.
    func open(checking check: (_ secretKeyHex: String) throws -> Void = { _ in }) async throws -> String {
        guard let secretKeyHex = secretKeyHex() else { throw PaykitAppApprovalError.walletUnavailable }
        try check(secretKeyHex)
        guard await host() == nil else { return secretKeyHex }
        let failure = await openWallet()
        guard await host() != nil else {
            throw PaykitWalletService.isManagedElsewhere(failure) ? WalletError.NotSigner : PaykitAppApprovalError.walletUnavailable
        }
        return secretKeyHex
    }

    /// Paykit's own check of the request in `link`. Nothing is signed or sent for it.
    func review(link: String, secretKeyHex: String) async throws -> ReviewedApp {
        try await callSigner(secretKeyHex) { try await $0.reviewApp(identitySecret: $1, link: link) }
    }

    /// Refuses a shop that would share its label with another connected app: nothing would tell their payment requests apart.
    func requireFreeLabel(for shop: PaykitShopRequest, secretKeyHex: String) async throws {
        let apps = try await callSigner(secretKeyHex) { try await $0.apps(identitySecret: $1) }
        let scope = AppScope.requestLabel(label: shop.label)
        guard !apps.contains(where: { $0.standing == .listed && $0.appId != shop.appId && $0.scopes?.contains(scope) == true })
        else { throw PaykitAppApprovalError.labelTaken }
    }

    /// Approves the shop the user accepted. A review is approved once: another try needs a new review and the user's next yes.
    func approve(_ app: ReviewedApp, of shop: PaykitShopRequest, secretKeyHex: String) async throws -> AppApprovalOutcome {
        try await prepareGrants(secretKeyHex)
        guard await host() != nil else { throw PaykitAppApprovalError.walletUnavailable }
        var identitySecret = secretKeyHex.hexaData
        defer { identitySecret.resetBytes(in: 0 ..< identitySecret.count) }
        let outcome: AppApprovalOutcome
        do {
            outcome = try await approveReviewed(app, identitySecret, grants(secretKeyHex))
        } catch let error as WalletError {
            // Only after a storage error can Paykit have kept the approval, and then resuming tells how it ended.
            guard case .Storage = error, let kept = await keptOutcome(of: shop, secretKeyHex: secretKeyHex) else { throw error }
            Logger.warn("Resumed an app's approval after \(PaykitWalletService.describe(error))", context: Self.context)
            outcome = kept
        }
        progress.update(shop.appId, outcome)
        return outcome
    }

    /// Goes on with the approvals that were cut short, for the app's start and its return to the front. It asks nothing, and
    /// what fails is tried again the next time. Answers those whose outcome is new.
    /// - Parameter onlyPending: For an app that just stays open: goes on with a pending approval, at most once a minute. Paykit
    ///   ends one that stays pending.
    @discardableResult
    func resume(onlyPending: Bool = false) async -> [ResumedAppApproval] {
        guard let secretKeyHex = secretKeyHex(), await host() != nil, progress.beginResume(now: now(), onlyPending: onlyPending)
        else { return [] }
        do {
            try await prepareGrants(secretKeyHex)
            return try await finishApprovals(secretKeyHex).filter { progress.update($0.appId, $0.outcome) }
        } catch WalletError.NotSigner {
            return []
        } catch {
            Logger.warn("App approvals did not resume: \(PaykitWalletService.describe(error))", context: Self.context)
            progress.resumeSoon()
            return []
        }
    }

    /// How the approval of `shop` stands after its call failed; nil when Paykit kept none.
    private func keptOutcome(of shop: PaykitShopRequest, secretKeyHex: String) async -> AppApprovalOutcome? {
        do {
            let approvals = try await finishApprovals(secretKeyHex)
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
        }
    }

    private func finishApprovals(_ secretKeyHex: String) async throws -> [ResumedAppApproval] {
        let grants = grants(secretKeyHex)
        let resumed = try await callSigner(secretKeyHex) { try await $0.resumeAppApprovals(identitySecret: $1, grants: grants) }
        if let error = resumed.periodicWorkError {
            Logger.warn("Paykit signer work stopped: \(PaykitWalletService.describe(error))", context: Self.context)
            progress.resumeSoon()
        }
        for approval in resumed.approvals {
            Logger.info("Resumed an app's approval: \(approval.outcome)", context: Self.context)
            if approval.outcome == .completed {
                await finishSetup(appId: approval.appId, secretKeyHex: secretKeyHex)
            }
        }
        return resumed.approvals
    }

    private func grants(_ secretKeyHex: String) -> PaykitGrantApprover {
        PaykitGrantApprover(secretKeyHex: secretKeyHex, approve: approveGrant)
    }

    /// The shop has joined either way, and its next link goes on with an account whose setup didn't finish.
    private func finishSetup(appId: Data, secretKeyHex: String) async {
        do {
            try await onResumed(PaykitShopConnection.Seller(secretKeyHex: secretKeyHex).shop(appId: appId))
        } catch {
            Logger.error("Failed to finish the setup of a shop's account: \(error)", context: Self.context)
        }
    }

    /// The signer does one call at a time. Paykit waits a few seconds for the one before to end and then answers `InUse`, so
    /// the call is made again, for as long as the wallet stays open. Not for `ReviewedApp.approve`, which works once.
    func callSigner<T>(
        _ secretKeyHex: String, _ call: (_ host: PaykitAppApprovalHost, _ identitySecret: Data) async throws -> T
    ) async throws -> T {
        var identitySecret = secretKeyHex.hexaData
        defer { identitySecret.resetBytes(in: 0 ..< identitySecret.count) }
        while true {
            guard let host = await host() else { throw PaykitAppApprovalError.walletUnavailable }
            do {
                return try await call(host, identitySecret)
            } catch WalletError.Storage(failure: .InUse) {
                try Task.checkCancellation()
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
