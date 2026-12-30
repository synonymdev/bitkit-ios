import BitkitCore
import Foundation
import Paykit

/// A new token can arrive while a previous one is being sent. Run writes in order, including the last withdrawal,
/// without making a feed read or another notification service wait for them.
@MainActor
final class PaykitPushRegistration {
    static let shared = PaykitPushRegistration()
    /// The first pause after a push call that failed, and the longest.
    static let retryPauses = (first: Duration.seconds(30), longest: Duration.seconds(3600))

    /// How long a registration counts. The relay can drop one, and nobody tells the app.
    static let registrationLife: TimeInterval = 24 * 3600

    private let store: PaykitPushContext.Store
    private let now: () -> ContinuousClock.Instant
    private let date: () -> Date
    private var pending: Task<Void, Never>?
    private var registered: (registration: Registration, at: Date)?
    private var active: PaykitPushContext.Installation?
    private var selection = UUID()
    /// Set while push calls of an installation fail, until the user opts out or the identity leaves.
    private var retry: (installation: PaykitPushContext.Installation, pause: Duration, at: ContinuousClock.Instant)?

    private struct Registration: Equatable {
        let installation: PaykitPushContext.Installation
        let token: String
    }

    init(
        store: PaykitPushContext.Store = .live, now: @escaping () -> ContinuousClock.Instant = { .now },
        date: @escaping () -> Date = { Date() }
    ) {
        self.store = store
        self.now = now
        self.date = date
    }

    func refresh(inputs: WakeRegistrationInputs, signedIn: String?, contacts: ContactsManager) async {
        guard let origin = Env.paykitPushRelayOrigin else { return }
        let paykitEnabled = PaykitFeatureFlags.isUIEnabled
        let disabled = applyPreferences(inputs, paykitEnabled: paykitEnabled)
        let current = UUID()
        selection = current
        if disabled {
            await PaykitPushWake.clearDelivered()
        }
        guard selection == current, paykitEnabled,
              let signedIn, let identity = PubkyPublicKeyFormat.normalized(signedIn),
              PubkyPublicKeyFormat.matches(identity, PaykitWalletService.lastFeedReadIdentity),
              let (wallet, attempt) = await PaykitWalletService.shared.lifecycle.openWallet(),
              selection == current, attempt.isCurrent, !Task.isCancelled,
              PubkyPublicKeyFormat.matches(identity, PaykitWalletService.lastFeedReadIdentity)
        else { return }

        do {
            let appId = try await wallet.appId()
            guard selection == current, attempt.isCurrent, !Task.isCancelled, !PaykitWalletPause.shared.stands,
                  PaykitWalletService.enrollment(of: identity)?.appId == appId else { return }
            // Only a normal opening of this installation may finish a withdrawal. It needs no new APNs token.
            let installation = PaykitPushContext.Installation(identity: identity, appId: appId)
            let ready = await finishWithdrawal(installation) {
                try await Self.callPushAfterPayments(of: wallet, isCurrent: { attempt.isCurrent }) { try await wallet.unregisterPush() }
            }
            guard ready, selection == current, attempt.isCurrent, !Task.isCancelled,
                  WakeRegistrationPolicy.allowsRegistration(
                      authorizationStatus: inputs.authorizationStatus, notificationsEnabled: inputs.notificationsEnabled
                  ), let token = inputs.pushToken, !token.isEmpty else { return }
            let context = PaykitPushContext(
                identity: identity, appId: appId, includesUsdt: Env.isUsdtEnabled,
                names: contacts.pushNames(of: identity),
                request: PaykitPushContext.Text(
                    title: t("notification__payment_request__title"), body: t("notification__payment_request__body")
                ),
                subscription: PaykitPushContext.Text(
                    title: t("notification__subscription_offer__title"), body: t("notification__subscription_offer__body")
                ),
                allowance: PaykitFeatureFlags.areAllowancesEnabled ? PaykitPushContext.Text(
                    title: t("notification__allowance_offer__title"), body: t("notification__allowance_offer__body")
                ) : nil,
                isLinkedFromRing: PubkyPublicKeyFormat.matches(AdoptedPubkyReference.current?.pubky, identity)
            )
            try await register(context, token: token, attempt: attempt) {
                try await Self.registerOrRotate(wallet, at: Self.relay(at: origin), token: token) {
                    try await Self.callPushAfterPayments(of: wallet, isCurrent: { attempt.isCurrent && self.selection == current }, $0)
                }
            }
        } catch {
            Logger.warn("Could not prepare request notifications", context: "PaykitPush")
        }
    }

    func register(_ context: PaykitPushContext, token: String, attempt: PaykitOpenAttempt, send: @escaping () async throws -> Void) async throws {
        let installation = context.installation
        let registration = Registration(installation: installation, token: token)
        // As at most reads of the feed.
        guard !isRegistered(registration) || store.load() != context else { return }
        try attempt.write { try store.save(context) }
        active = installation
        let task = Task { [pending] in
            await pending?.value
            guard attempt.isCurrent, !isRegistered(registration), active == installation, !waitsToRetry(installation) else { return }
            registered = nil
            do {
                try await makeCall(for: installation, send)
                if attempt.isCurrent, active == installation {
                    registered = (registration, date())
                }
            } catch {
                // Turned off meanwhile, so the withdrawal that follows doesn't wait for the pause of this one.
                if active != installation, retry?.installation == installation {
                    retry = nil
                }
                Logger.warn("Request notification registration did not complete", context: "PaykitPush")
            }
        }
        pending = task
        await task.value
    }

    private func isRegistered(_ registration: Registration) -> Bool {
        guard let registered, registered.registration == registration else { return false }
        // The clock can have been set back since.
        return (0 ..< Self.registrationLife).contains(date().timeIntervalSince(registered.at))
    }

    /// Stop the extension immediately, even if there is no open wallet to unregister with. Without Allowances it names none from now on.
    func applyPreferences(
        _ inputs: WakeRegistrationInputs, paykitEnabled: Bool, allowancesEnabled: Bool = PaykitFeatureFlags.areAllowancesEnabled
    ) -> Bool {
        if !paykitEnabled || !inputs.notificationsEnabled || inputs.authorizationStatus == .denied {
            suspend()
            return true
        }
        if !allowancesEnabled {
            try? store.leaveOutAllowances()
        }
        return false
    }

    func suspend() {
        selection = UUID()
        // Only as they are turned off: while they stay off, each read of the feed comes here, and a withdrawal that failed keeps its pause.
        if active != nil {
            retry = nil
        }
        active = nil
        registered = nil
        if let installation = store.load()?.installation {
            try? store.suspend(installation)
        }
    }

    /// The registration went, or is another phone's since this one last had the wallet. So the next refresh registers this phone again.
    func forgetRegistration() {
        registered = nil
        retry = nil
    }

    /// Whether the registration ended by what these events of a read tell, as after the identity moved to another server, and no newer one
    /// followed.
    nonisolated static func hasEnded(in events: [WalletEvent]) -> Bool {
        events.reduce(false) { hasEnded, event in
            switch event.data {
            case .delivery(.pushRemoved): true
            case .delivery(.pushRegistered): false
            default: hasEnded
            }
        }
    }

    func finishWithdrawal(_ installation: PaykitPushContext.Installation, send: @escaping () async throws -> Void) async -> Bool {
        guard store.owesWithdrawal(installation) else { return true }
        guard !waitsToRetry(installation) else { return false }
        await withdraw(installation) {
            // The call before it can have failed meanwhile.
            guard !self.waitsToRetry(installation) else { throw CancellationError() }
            try await send()
        }
        return !store.owesWithdrawal(installation)
    }

    /// A wallet restored on another phone shares the registration. A phone that knows it lost ownership leaves it alone.
    func leave(wallet: NativeWallet) async {
        guard Env.paykitPushRelayOrigin != nil,
              let key = try? await pubkyPublicKeyFromBytes(bytes: wallet.identity()),
              let identity = PubkyPublicKeyFormat.normalized(key), let appId = try? await wallet.appId() else { return }
        let installation = PaykitPushContext.Installation(identity: identity, appId: appId)
        guard store.mayBeRegistered(installation) else { return }
        selection = UUID()
        retry = nil
        await withdraw(installation) {
            try await Self.callPush(of: wallet) { try await wallet.unregisterPush() }
        }
    }

    /// Apple issued the token for the environment that the other wakes register with too.
    static func relay(at origin: String, environment: WakeEnvironment = WakeConfig.environment) -> WalletPushRelay {
        WalletPushRelay(origin: origin, platform: .apns(env: environment == .sandbox ? .sandbox : .production))
    }

    /// `call` makes each push call, or throws when none may be made now.
    static func registerOrRotate(
        _ wallet: NativeWallet, at relay: WalletPushRelay, token: String, call: (() async throws -> Void) async throws -> Void
    ) async throws {
        do {
            try await call { _ = try await wallet.registerPush(relay: relay, relayUrl: relay.origin + "/v1/hook", deviceToken: token) }
        } catch let WalletError.NeedsUser(failure) where failure.code() == "push_relay_quota_exceeded" {
            // The relay takes no more devices under the push key. A new key registers this phone with it.
            try await call { _ = try await wallet.rotatePushKey(relay: relay) }
        }
    }

    private func waitsToRetry(_ installation: PaykitPushContext.Installation) -> Bool {
        retry.map { $0.installation == installation && now() < $0.at } ?? false
    }

    /// The wallet answers nothing else during a push call, which can take long where a server doesn't answer. So the reads of the feed,
    /// which come every minute, try one that failed again only after a pause that grows.
    private func makeCall(for installation: PaykitPushContext.Installation, _ send: () async throws -> Void) async throws {
        do {
            try await send()
            retry = nil
        } catch {
            switch error {
            // No call was made, or the wallet closed under it.
            case is CancellationError, WalletError.Closed: break
            default:
                let earlier = retry?.installation == installation ? retry?.pause : nil
                let pause = earlier.map { min($0 * 2, Self.retryPauses.longest) } ?? Self.retryPauses.first
                retry = (installation, pause, now().advanced(by: max(pause, PaykitWalletService.pauseAsked(by: error))))
            }
            throw error
        }
    }

    /// As `callPush`, for a call that can wait: it comes after the payments an Allowance is about to make. While those take longer than that
    /// wait, or the user pays, none is made until the next read of the feed.
    static func callPushAfterPayments(
        of wallet: NativeWallet, payments: PaykitAutomaticPayments = .shared,
        isUserPaying: () -> Bool = { PaykitStoreBackups.shared.isPayScreenOpen }, isCurrent: () -> Bool, _ call: () async throws -> Void
    ) async throws {
        await payments.areMade()
        guard isCurrent(), !isUserPaying(), !payments.isAnyAwaited else { throw CancellationError() }
        try await callPush(of: wallet, payments: payments, isCurrent: { isCurrent() && !isUserPaying() && !payments.isAnyAwaited }, call)
    }

    /// Makes a push call of `wallet`, before which Paykit can read the feed by itself, as before an edit of its own record. None once
    /// another phone took over the wallet, as the registration is that one's.
    static func callPush(
        of wallet: NativeWallet, payments: PaykitAutomaticPayments = .shared, isCurrent: () -> Bool = { true }, _ call: () async throws -> Void
    ) async throws {
        // Looked at before the edit too, as that counts as a read of the feed whether it makes the call or not.
        guard try await wallet.paused() == nil, isCurrent() else { throw CancellationError() }
        try await payments.editingRecord(of: wallet) {
            guard isCurrent() else { throw CancellationError() }
            try await call()
        }
    }

    /// Keep the marker until Dispatch has answered, including when the caller's deadline ends first.
    func withdraw(_ installation: PaykitPushContext.Installation, send: @escaping () async throws -> Void) async {
        if active == installation {
            active = nil
            registered = nil
        }
        try? store.suspend(installation)
        let task = Task { [pending] in
            await pending?.value
            guard store.owesWithdrawal(installation) else { return }
            do {
                try await makeCall(for: installation, send)
                try store.withdrawn(installation)
            } catch {
                Logger.warn("Could not withdraw request notifications", context: "PaykitPush")
            }
        }
        pending = task
        await task.value
    }
}
