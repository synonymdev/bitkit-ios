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

    func read() async -> PaykitWakeList? {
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
        guard let list = await wake.openForWake(isCurrent: { isCurrent() }), isCurrent() else { return nil }
        await Self.clearSettled(list.settled(at: Date()), of: context, isCurrent: isCurrent)
        return list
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
        guard let text = (info[PaykitPushContext.requestKey] ?? info[PaykitPushContext.insufficientBalanceRequestKey]) as? String,
              let owner = info[PaykitPushContext.identityKey] as? String else { return false }
        guard let identity else { return true }
        guard PubkyPublicKeyFormat.matches(owner, identity), let subject = PaykitPushSubject(text: text) else { return false }
        return blocked.contains(subject.contact)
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

    /// Takes the alerts of requests that were paid or ended away, and of offers that were answered or ended, in the extension and while the
    /// app shows its lists. All are over, unless `over` says which.
    static func clearSettled(
        _ settled: Set<PaykitPushSubject>, over: Set<PaykitPushSubject>? = nil, of context: PaykitPushContext,
        isCurrent: () -> Bool = { true }
    ) async {
        guard !settled.isEmpty else { return }
        let center = UNUserNotificationCenter.current()
        let delivered = await center.deliveredNotifications()
        guard isCurrent() else { return }
        let identifiers = delivered.map(\.request).filter {
            subject(of: $0.content.userInfo, for: context.identity).map(settled.contains) == true
                || insufficientBalanceSubject(of: $0.content.userInfo, for: context.identity).map(settled.contains) == true
        }.map(\.identifier)
        center.removeDeliveredNotifications(withIdentifiers: identifiers)
        context.forgetNotified(over ?? settled)
    }

    /// Those of the `planned` reminders whose subscription asks for no more payments, as once the contact cancelled it. The app plans
    /// them for days ahead and may not open before.
    static func endedReminders(_ planned: [String], subscriptions: [RecurringRequest]) -> [String] {
        let ended = subscriptions.filter { !$0.asksForPeriods }.map { "\(reminderIdPrefix)\($0.id.requestHash.hex)-" }
        return planned.filter { reminder in ended.contains { reminder.hasPrefix($0) } }
    }

    /// What the alert with this `info` names, nil for another identity's and for any other alert.
    static func subject(of info: [AnyHashable: Any], for identity: String) -> PaykitPushSubject? {
        guard info[PaykitPushContext.identityKey] as? String == identity else { return nil }
        return (info[PaykitPushContext.requestKey] as? String).flatMap(PaykitPushSubject.init)
    }

    /// What a delivered insufficient-balance alert names, nil for another identity's and for any other alert.
    static func insufficientBalanceSubject(of info: [AnyHashable: Any], for identity: String) -> PaykitPushSubject? {
        guard let owner = info[PaykitPushContext.identityKey] as? String,
              PubkyPublicKeyFormat.matches(owner, identity) else { return nil }
        return (info[PaykitPushContext.insufficientBalanceRequestKey] as? String).flatMap(PaykitPushSubject.init)
    }

    /// Whether a delivered notification is an insufficient-balance alert that stays as the app opens. Before the wallet is open, the
    /// identity this device still holds says whose it has to be, so none stays after a sign-out or a wipe.
    static func keepsInsufficientBalance(
        identifier: String, info: [AnyHashable: Any], isAllowed: Bool, openIdentity: String?, heldIdentity: String?,
        settled: Set<PaykitPushSubject>
    ) -> Bool {
        guard isAllowed, identifier.hasPrefix(PaykitPushContext.insufficientBalanceIdPrefix), let expected = openIdentity ?? heldIdentity,
              let subject = insufficientBalanceSubject(of: info, for: expected)
        else { return false }
        return !settled.contains(subject)
    }

    /// Called only if expiry hasn't already handed the fallback to iOS.
    func present(_ list: PaykitWakeList, in content: UNMutableNotificationContent) {
        guard isCurrent(), let shown = try? PaykitPushShown.load(for: context.identity) else { return }
        present(list, in: content, shown: shown, now: Date(), claim: context.claimFirst)
    }

    /// Names the first request or offer that no alert named yet, the newest first and the offers last.
    func present(
        _ list: PaykitWakeList, in content: UNMutableNotificationContent, shown: PaykitPushShown, now: Date,
        claim: ([PaykitPushSubject]) -> PaykitPushSubject?
    ) {
        let requests = list.requests.filter {
            $0.period == nil && $0.status == .payable && $0.isAskedFor && !$0.mayBeBehind && !$0.isExpired(at: now)
                && !$0.awaitsAutomaticPayment && !$0.isBeingPaidAutomatically
                && PaykitAmount($0.amount) != nil && (context.includesUsdt || !$0.isUsdt)
        }.sorted { $0.createdAt > $1.createdAt }.map { (subject: PaykitPushSubject.request($0.requestId), sender: $0.payee) }
        let offers = list.offers.filter { $0.isOpen(at: now) }
            .sorted { ($0.createdAt ?? .distantPast) > ($1.createdAt ?? .distantPast) }.map { (subject: $0.subject, sender: $0.contact) }
        let eligible = (requests + offers).filter { !shown.contains($0.subject) && context.text(for: $0.subject) != nil }
        guard !eligible.isEmpty, let subject = claim(eligible.map(\.subject)), let text = context.text(for: subject),
              let sender = eligible.first(where: { $0.subject == subject })?.sender else { return }
        let contact = PubkyPublicKeyFormat.normalized(sender).flatMap { context.names[$0] }?.trimmingCharacters(in: .whitespacesAndNewlines)
        let name: String = if let contact, !contact.isEmpty, contact.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil {
            String(contact.prefix(64))
        } else {
            PubkyPublicKeyFormat.displayTruncated(sender)
        }
        content.title = text.title
        content.body = text.body.replacingOccurrences(of: "{name}", with: name)
        content.userInfo[PaykitPushContext.identityKey] = context.identity
        content.userInfo[PaykitPushContext.requestKey] = subject.text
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
        read: @escaping @Sendable (PaykitPushWake) async -> PaykitWakeList? = { await $0.read() }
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
                let list = await read(wake)
                self.deliver { content in
                    if let list {
                        wake.present(list, in: content)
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
