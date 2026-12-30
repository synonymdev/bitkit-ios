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
        } else if Env.paykitPushRelayOrigin != nil, PaykitPushWake.isRelayAlert(info) {
            delivery.start(PaykitPushContext.load().map { PaykitPushWake(context: $0) })
        } else {
            delivery.deliver()
        }
    }

    override func serviceExtensionTimeWillExpire() {
        // Called just before the extension will be terminated by the system.
        delivery.deliver()
    }
}
