import Foundation
import os.log
import UserNotifications

/// Notification service extension for alert pushes. A wake in one is decrypted and acknowledged here, and the alert is
/// delivered as the gateway sent it. It never starts the node: background wakes reach the app delegate instead.
/// A Paykit push relay wake reads the new payment requests and names each in its own alert; with none new, the relay's
/// own alert shows, since dropping an alert needs the notification filtering entitlement.
class NotificationService: UNNotificationServiceExtension {
    private let delivery = NotificationDelivery()

    private lazy var logger: OSLog = {
        let bundleID = Bundle.main.bundleIdentifier ?? "to.bitkit.notification"
        return OSLog(subsystem: bundleID, category: "NotificationService")
    }()

    override func didReceive(_ request: UNNotificationRequest, withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void) {
        os_log("🔔 Push received: %{public}@", log: logger, type: .info, request.identifier)

        delivery.prepare(content: request.content, contentHandler: contentHandler)
        if request.identifier == PaykitWakeNotifier.relayWakeIdentifier {
            Task { [delivery] in
                await Self.notifyPaykitRequests(base: request.content, delivery: delivery)
                delivery.deliver()
            }
            return
        }
        guard let pushJson = WakePush.json(from: request.content.userInfo) else {
            delivery.deliver()
            return
        }

        Task { [delivery] in
            _ = await WakeReceiver(handlers: .notificationExtension).receive(pushJson: pushJson)
            delivery.deliver()
        }
    }

    private static func notifyPaykitRequests(base: UNNotificationContent, delivery: NotificationDelivery) async {
        guard let identity = PaykitWalletWake.storedIdentity() else { return }
        var wake = PaykitWalletWake(homeserver: {
            PaykitHomeserver(sessionSecret: { publicKey in
                guard PubkyPublicKeyFormat.matches(publicKey, identity) else { return nil }
                return try? Keychain.loadString(key: .paykitSession)
            })
        }, includesUsdt: PaykitWakeNotifier.includesUsdt())
        wake.identity = { identity }
        let notifier = PaykitWakeNotifier(openForWake: { await wake.openForWake() }, shown: PaykitShownRequests.keychain.load)
        guard let (requests, listed) = await notifier.newRequests(identity: identity), let first = requests.first else { return }
        var delivered: [PaykitIncomingRequest] = []
        if delivery.replace(with: PaykitWakeNotifier.content(for: first, base: base)) {
            delivered.append(first)
        }
        for request in requests.dropFirst() {
            let content = PaykitWakeNotifier.content(for: request, base: base)
            let identifier = "paykit-request-\(PaykitWakeNotifier.key(request.id))"
            do {
                try await UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: identifier, content: content, trigger: nil))
                delivered.append(request)
            } catch {
                os_log("Paykit request alert not added: %{public}@", log: .default, type: .error, String(describing: error))
            }
        }
        // Only what reached the user counts as notified, so a request whose alert the expiry cut off alerts next time.
        notifier.markNotified(delivered, listed: listed, identity: identity)
    }

    override func serviceExtensionTimeWillExpire() {
        // Called just before the extension will be terminated by the system.
        delivery.deliver()
    }
}

/// Hands the content to the system once, whichever of the wake work and the expiry warning comes first.
private final class NotificationDelivery {
    private let lock = NSLock()
    private var contentHandler: ((UNNotificationContent) -> Void)?
    private var content: UNNotificationContent?

    func prepare(content: UNNotificationContent, contentHandler: @escaping (UNNotificationContent) -> Void) {
        lock.withLock {
            self.content = content.mutableCopy() as? UNMutableNotificationContent ?? content
            self.contentHandler = contentHandler
        }
    }

    /// Puts `content` in place of the push's own, false once the content was already handed to the system.
    func replace(with content: UNNotificationContent) -> Bool {
        lock.withLock {
            guard contentHandler != nil else { return false }
            self.content = content
            return true
        }
    }

    func deliver() {
        let pending: (handler: (UNNotificationContent) -> Void, content: UNNotificationContent)? = lock.withLock {
            defer {
                contentHandler = nil
                content = nil
            }
            guard let contentHandler, let content else { return nil }
            return (contentHandler, content)
        }
        if let pending {
            pending.handler(pending.content)
        }
    }
}
