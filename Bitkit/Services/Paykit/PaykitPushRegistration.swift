import BitkitCore
import Foundation
import Paykit

/// A new token can arrive while a previous one is being sent. Run writes in order, including the last withdrawal,
/// without making a feed read or another notification service wait for them.
@MainActor
final class PaykitPushRegistration {
    static let shared = PaykitPushRegistration()
    private let store: PaykitPushContext.Store
    private var pending: Task<Void, Never>?
    private var registered: Registration?
    private var active: PaykitPushContext.Installation?
    private var selection = UUID()

    private struct Registration: Equatable {
        let installation: PaykitPushContext.Installation
        let token: String
    }

    init(store: PaykitPushContext.Store = .live) {
        self.store = store
    }

    func refresh(inputs: WakeRegistrationInputs, signedIn: String?, contacts: ContactsManager, contactsChanged: Bool = false) async {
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
                try await Self.callPush(of: wallet, isCurrent: { attempt.isCurrent }) { try await wallet.unregisterPush() }
            }
            guard ready, selection == current, attempt.isCurrent, !Task.isCancelled,
                  WakeRegistrationPolicy.allowsRegistration(
                      authorizationStatus: inputs.authorizationStatus, notificationsEnabled: inputs.notificationsEnabled
                  ), let token = inputs.pushToken, !token.isEmpty else { return }
            if !contactsChanged, registered == Registration(installation: installation, token: token),
               let stored = store.load(), stored.installation == installation, stored.includesUsdt == Env.isUsdtEnabled
            {
                return
            }
            let context = PaykitPushContext(
                identity: identity, appId: appId, includesUsdt: Env.isUsdtEnabled,
                names: contacts.pushNames(of: identity), title: t("notification__payment_request__title"),
                body: t("notification__payment_request__body")
            )
            try await register(context, token: token, attempt: attempt) {
                try await Self.callPush(of: wallet, isCurrent: { attempt.isCurrent && self.selection == current }) {
                    let relay = WalletPushRelay(origin: origin, platform: .apns(env: .sandbox))
                    _ = try await wallet.registerPush(relay: relay, relayUrl: origin + "/v1/hook", deviceToken: token)
                }
            }
        } catch {
            Logger.warn("Could not prepare request notifications", context: "PaykitPush")
        }
    }

    func register(_ context: PaykitPushContext, token: String, attempt: PaykitOpenAttempt, send: @escaping () async throws -> Void) async throws {
        try attempt.write { try store.save(context) }
        let installation = context.installation
        active = installation
        let registration = Registration(installation: installation, token: token)
        let task = Task { [pending] in
            await pending?.value
            guard attempt.isCurrent, registered != registration, active == installation else { return }
            registered = nil
            do {
                try await send()
                if attempt.isCurrent, active == installation {
                    registered = registration
                }
            } catch {
                Logger.warn("Request notification registration did not complete", context: "PaykitPush")
            }
        }
        pending = task
        await task.value
    }

    /// Stop the extension immediately, even if there is no open wallet to unregister with.
    func applyPreferences(_ inputs: WakeRegistrationInputs, paykitEnabled: Bool) -> Bool {
        if !paykitEnabled || !inputs.notificationsEnabled || inputs.authorizationStatus == .denied {
            suspend()
            return true
        }
        return false
    }

    func suspend() {
        selection = UUID()
        active = nil
        registered = nil
        if let installation = store.load()?.installation {
            try? store.suspend(installation)
        }
    }

    /// This phone carries on with a wallet that another one had, which registered itself for the same app meanwhile. So the next refresh
    /// registers this phone again.
    func forgetRegistration() {
        registered = nil
    }

    func finishWithdrawal(_ installation: PaykitPushContext.Installation, send: @escaping () async throws -> Void) async -> Bool {
        guard store.owesWithdrawal(installation) else { return true }
        await withdraw(installation, send: send)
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
        await withdraw(installation) {
            try await Self.callPush(of: wallet) { try await wallet.unregisterPush() }
        }
    }

    /// Makes a push call of `wallet`, before which Paykit can read the feed by itself, as before an edit of its own record. None once
    /// another phone took over the wallet, as the registration is that one's.
    static func callPush(
        of wallet: NativeWallet, payments: PaykitAutomaticPayments = .shared, isCurrent: () -> Bool = { true }, _ call: () async throws -> Void
    ) async throws {
        guard try await wallet.paused() == nil else { throw CancellationError() }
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
                try await send()
                try store.withdrawn(installation)
            } catch {
                Logger.warn("Could not withdraw request notifications", context: "PaykitPush")
            }
        }
        pending = task
        await task.value
    }
}
