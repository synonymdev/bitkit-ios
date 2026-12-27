import Foundation
import os.log
import UserNotifications

/// Encrypted wakes are acknowledged here and delivered unchanged. A Paykit alert can name a local request.
/// Neither path starts the node.
class NotificationService: UNNotificationServiceExtension {
    private let delivery = NotificationDelivery()

    private lazy var logger: OSLog = {
        let bundleID = Bundle.main.bundleIdentifier ?? "to.bitkit.notification"
        return OSLog(subsystem: bundleID, category: "NotificationService")
    }()

    override func didReceive(_ request: UNNotificationRequest, withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void) {
        os_log("🔔 Push received: %{public}@", log: logger, type: .info, request.identifier)

        delivery.prepare(content: request.content, contentHandler: contentHandler)
        let info = request.content.userInfo
        if let pushJson = WakePush.json(from: info) {
            Task { [delivery] in
                _ = await WakeReceiver(handlers: .notificationExtension).receive(pushJson: pushJson)
                delivery.deliver()
            }
        } else if PaykitPushWake.isRelayAlert(info), let context = PaykitPushContext.load() {
            delivery.start(PaykitPushWake(context: context))
        } else {
            delivery.deliver()
        }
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
    private var wakeTask: Task<Void, Never>?
    private var store: PaykitNotificationStore?

    func prepare(content: UNNotificationContent, contentHandler: @escaping (UNNotificationContent) -> Void) {
        lock.withLock {
            self.content = content.mutableCopy() as? UNMutableNotificationContent ?? content
            self.contentHandler = contentHandler
        }
    }

    func start(_ wake: PaykitPushWake) {
        let started = lock.withLock {
            guard let content = content as? UNMutableNotificationContent else { return false }
            // Without the filtering entitlement, the relay's generic alert must still be delivered.
            content.sound = nil
            content.interruptionLevel = .passive
            store = wake.store
            wakeTask = Task {
                let requests = await wake.read()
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
