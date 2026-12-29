import BitkitCore
import Foundation
import Paykit
import UserNotifications

/// A relay alert only asks the extension to read the wallet. All details come from the local installation.
struct PaykitPushWake: Sendable {
    /// What the identifiers of all payment reminders start with, which the app plans for its subscriptions.
    static let reminderIdPrefix = "paykit-subscription-"

    let context: PaykitPushContext
    let store = PaykitNotificationStore()

    /// The relay currently has no topic key. Don't repurpose any other alert, including an encrypted wake.
    static func isRelayAlert(_ info: [AnyHashable: Any]) -> Bool {
        guard info.count == 1, let aps = info["aps"] as? [String: Any], aps.count == 2,
              aps["mutable-content"] as? Int == 1, let alert = aps["alert"] as? [String: String]
        else { return false }
        return alert == ["title": "New notification", "body": "Open the app to view."]
    }

    private func isCurrent() -> Bool {
        guard !Task.isCancelled, PaykitFeatureFlags.isUIAvailable, Env.paykitDispatchOrigin != nil,
              PaykitPushContext.load() == context, let state = try? KeychainPaykitEnrollmentStateStore().load()
        else { return false }
        return matches(state, localIdentity: PaykitWalletWake.storedIdentity)
    }

    func matches(_ state: PaykitEnrollmentState, localIdentity: () -> String?) -> Bool {
        guard state.appId == context.appId, PubkyPublicKeyFormat.matches(state.identity, context.identity),
              !state.isRemoved, state.isRestoring != true, state.awaitsStore != true,
              state.awaitsFirstRead != true, state.awaitsReconciliation != true,
              !state.waitsForRingAfterRefusal else { return false }
        if let session = state.ringSession {
            return state.ringSessionEnded != true && !session.isEmpty
        }
        // After signing in again with its own key the app can have a Ring-managed enrollment but no Ring session. So can one with the key
        // that Ring shares, for which only the app can tell: it takes the context away before that identity leaves.
        return context.isLinkedFromRing || PubkyPublicKeyFormat.matches(localIdentity(), context.identity)
    }

    func read() async -> [PaykitIncomingRequest]? {
        guard isCurrent() else { return nil }
        if let host = Env.pubkyLocalTestnetHost {
            var config = BitkitCore.defaultPubkyClientConfig()
            config.localTestnetHost = host
            do {
                try await BitkitCore.pubkyConfigureClient(config: config)
            } catch {
                return nil
            }
        }
        // Peer records are public. Leave grant restoration, uploads and any payment to the app.
        var wake = PaykitWalletWake(
            homeserver: { PaykitHomeserver(sessionSecret: { _ in nil }) },
            includesUsdt: context.includesUsdt, notificationStore: store
        )
        wake.identity = { context.identity }
        // The app's switch lives in its own defaults. Only an enabled app writes the shared context.
        wake.isEnabled = isCurrent
        let load = wake.load
        wake.load = { directory, appId in
            guard appId == context.appId else { throw CancellationError() }
            return try await Self.waitForStore(isCurrent: isCurrent) { try await load(directory, appId) }
        }
        guard let requests = await wake.openForWake(isCurrent: { isCurrent() }), isCurrent() else { return nil }
        await Self.clearSettled(PaykitPushContext.settledIDs(requests), of: context, isCurrent: isCurrent)
        return requests
    }

    /// The foreground app can still be closing the store. No other error is retried.
    static func waitForStore<T>(
        until deadline: ContinuousClock.Instant = .now.advanced(by: .seconds(10)),
        isCurrent: () -> Bool, load: () async throws -> T
    ) async throws -> T {
        while !Task.isCancelled, isCurrent() {
            do {
                return try await load()
            } catch {
                let next = ContinuousClock.now.advanced(by: .milliseconds(250))
                guard PaykitWalletWake.isInUse(error), next <= deadline else { throw error }
                try await Task.sleep(until: next, clock: .continuous)
                guard ContinuousClock.now <= deadline else { throw error }
            }
        }
        throw CancellationError()
    }

    /// A sign-out clears all request shortcuts. A block removes only that peer's alerts for the same identity.
    static func shouldClear(_ info: [AnyHashable: Any], identity: String?, blocked: Set<Data>) -> Bool {
        guard let text = info[PaykitPushContext.requestKey] as? String,
              let owner = info[PaykitPushContext.identityKey] as? String else { return false }
        guard let identity else { return true }
        guard PubkyPublicKeyFormat.matches(owner, identity), let id = PaykitShownRequests.requestId(text) else { return false }
        return blocked.contains(id.request.payee)
    }

    static func clearDelivered(for identity: String? = nil, blocked: Set<Data> = []) async {
        guard Env.paykitPushRelayOrigin != nil, identity == nil || !blocked.isEmpty else { return }
        let center = UNUserNotificationCenter.current()
        let delivered = await center.deliveredNotifications()
        let ids = delivered.compactMap { notification -> String? in
            let request = notification.request
            return shouldClear(request.content.userInfo, identity: identity, blocked: blocked) ? request.identifier : nil
        }
        if !ids.isEmpty {
            center.removeDeliveredNotifications(withIdentifiers: ids)
        }
    }

    /// Takes the alerts of requests that were paid or ended away, in the extension and while the app shows its list.
    static func clearSettled(
        _ settled: Set<PaykitIncomingRequest.ID>, of context: PaykitPushContext, isCurrent: () -> Bool = { true }
    ) async {
        guard !settled.isEmpty else { return }
        let center = UNUserNotificationCenter.current()
        let delivered = await center.deliveredNotifications()
        guard isCurrent() else { return }
        let identifiers = delivered.map(\.request).filter { isAlert($0.content.userInfo, of: settled, for: context.identity) }.map(\.identifier)
        center.removeDeliveredNotifications(withIdentifiers: identifiers)
        context.forgetNotified(settled)
    }

    /// Those of the `planned` reminders whose subscription asks for no more payments, as once the contact cancelled it. The app plans
    /// them for days ahead and may not open before.
    static func endedReminders(_ planned: [String], subscriptions: [RecurringRequest]) -> [String] {
        let ended = subscriptions.filter { !$0.asksForPeriods }.map { "\(reminderIdPrefix)\($0.id.requestHash.hex)-" }
        return planned.filter { reminder in ended.contains { reminder.hasPrefix($0) } }
    }

    static func isAlert(_ info: [AnyHashable: Any], of settled: Set<PaykitIncomingRequest.ID>, for identity: String) -> Bool {
        guard info[PaykitPushContext.identityKey] as? String == identity, let text = info[PaykitPushContext.requestKey] as? String,
              let id = PaykitShownRequests.requestId(text) else { return false }
        return settled.contains(id)
    }

    /// Called only if expiry hasn't already handed the fallback to iOS.
    func present(_ requests: [PaykitIncomingRequest], in content: UNMutableNotificationContent) {
        guard isCurrent(), let shown = try? PaykitShownRequests.shown(for: context.identity) else { return }
        present(requests, in: content, shown: shown, now: Date(), claim: context.claimFirst)
    }

    func present(
        _ requests: [PaykitIncomingRequest], in content: UNMutableNotificationContent,
        shown: Set<PaykitIncomingRequest.ID>, now: Date,
        claim: ([PaykitIncomingRequest.ID]) -> PaykitIncomingRequest.ID?
    ) {
        let eligible = requests.filter {
            $0.period == nil && $0.status == .payable && $0.isAskedFor && !$0.mayBeBehind && !$0.isExpired(at: now)
                && !$0.awaitsAutomaticPayment && !$0.isBeingPaidAutomatically && !shown.contains($0.id)
                && ($0.sats != nil || (context.includesUsdt && $0.usdtUnits != nil))
        }.sorted { $0.createdAt > $1.createdAt }
        guard !eligible.isEmpty, let id = claim(eligible.map(\.id)), let request = eligible.first(where: { $0.id == id }) else { return }
        let contact = PubkyPublicKeyFormat.normalized(request.payee).flatMap { context.names[$0] }?.trimmingCharacters(in: .whitespacesAndNewlines)
        let name: String = if let contact, !contact.isEmpty, contact.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil {
            String(contact.prefix(64))
        } else {
            PubkyPublicKeyFormat.displayTruncated(request.payee)
        }
        content.title = context.title
        content.body = context.body.replacingOccurrences(of: "{name}", with: name)
        content.userInfo[PaykitPushContext.identityKey] = context.identity
        content.userInfo[PaykitPushContext.requestKey] = PaykitShownRequests.text(id)
        content.interruptionLevel = .active
        content.sound = .default
    }
}

/// Hands the content to the system once, whichever of the wake work and the expiry warning comes first.
final class NotificationDelivery {
    private let lock = NSLock()
    private var contentHandler: ((UNNotificationContent) -> Void)?
    private var content: UNNotificationContent?
    private var wakeTask: Task<Void, Never>?
    private var store: PaykitNotificationStore?

    func prepare(content: UNNotificationContent, contentHandler: @escaping (UNNotificationContent) -> Void) {
        lock.withLock {
            self.content = content.mutableCopy() as? UNMutableNotificationContent ?? content
            self.contentHandler = contentHandler
        }
    }

    func start(
        _ wake: PaykitPushWake?,
        read: @escaping @Sendable (PaykitPushWake) async -> [PaykitIncomingRequest]? = { await $0.read() }
    ) {
        let started = lock.withLock {
            guard let content = content as? UNMutableNotificationContent else { return false }
            // Without the filtering entitlement, the relay's generic alert must still be delivered.
            content.sound = nil
            content.interruptionLevel = .passive
            // An alert can still arrive after sign-out or while withdrawal is offline.
            guard let wake else { return false }
            store = wake.store
            wakeTask = Task {
                let requests = await read(wake)
                self.deliver { content in
                    if let requests {
                        wake.present(requests, in: content)
                    }
                }
            }
            return true
        }
        if !started {
            deliver()
        }
    }

    func deliver(_ update: ((UNMutableNotificationContent) -> Void)? = nil) {
        var cancel: Task<Void, Never>?
        var closing: PaykitNotificationStore?
        let pending: (handler: (UNNotificationContent) -> Void, content: UNNotificationContent)? = lock.withLock {
            defer {
                contentHandler = nil
                content = nil
                if update == nil {
                    cancel = wakeTask
                }
                wakeTask = nil
                closing = store
                store = nil
            }
            guard let contentHandler, let content else { return nil }
            return (contentHandler, content)
        }
        cancel?.cancel()
        closing?.end()
        if let pending {
            if let content = pending.content as? UNMutableNotificationContent {
                update?(content)
            }
            pending.handler(pending.content)
        }
    }
}
