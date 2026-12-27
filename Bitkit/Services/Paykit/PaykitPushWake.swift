import BitkitCore
import Foundation
import UserNotifications

/// A relay alert only asks the extension to read the wallet. All details come from the local installation.
struct PaykitPushWake: Sendable {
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
              state.awaitsFirstRead != true, state.awaitsReconciliation != true
        else { return false }
        if state.isManagedByRing {
            return state.ringSessionEnded != true && state.ringSession?.isEmpty == false
        }
        return PubkyPublicKeyFormat.matches(localIdentity(), context.identity)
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
        await clearSettled(requests)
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

    private func clearSettled(_ requests: [PaykitIncomingRequest]) async {
        let settled = Set(requests.filter { [.paid, .cancelled, .declined, .expired].contains($0.status) }.map(\.id))
        guard !settled.isEmpty else { return }
        let center = UNUserNotificationCenter.current()
        let delivered = await center.deliveredNotifications()
        guard isCurrent() else { return }
        let identifiers = delivered.compactMap { notification -> String? in
            let info = notification.request.content.userInfo
            guard info[PaykitPushContext.identityKey] as? String == context.identity,
                  let text = info[PaykitPushContext.requestKey] as? String,
                  let id = PaykitShownRequests.requestId(text), settled.contains(id)
            else { return nil }
            return notification.request.identifier
        }
        center.removeDeliveredNotifications(withIdentifiers: identifiers)
        context.forgetNotified(settled)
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
