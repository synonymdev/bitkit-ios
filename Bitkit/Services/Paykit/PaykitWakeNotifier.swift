import Foundation
import Paykit
import UserNotifications

/// Finds the payment requests a Paykit push wake brought and turns each new one into a notification. A wake pays
/// nothing: an Allowance pays at the next start in the app. Compiled by the app and the notification extension.
struct PaykitWakeNotifier {
    /// The notification request identifier of a Paykit push relay wake: the relay sends its alerts with this collapse ID.
    static let relayWakeIdentifier = "pubky-dispatch-wake"

    private static let notifiedKeyPrefix = "paykitNotifiedRequests."

    var openForWake: () async -> [PaykitIncomingRequest]?
    var shown: (_ identity: String) -> Set<RequestId>
    var defaults: UserDefaults? = UserDefaults(suiteName: "group.bitkit")

    /// The payable requests neither shown in the app nor notified yet. The ones it returns count as notified from now on.
    func newRequests(identity: String) async -> [PaykitIncomingRequest] {
        guard let incoming = await openForWake() else { return [] }
        let key = Self.notifiedKeyPrefix + identity
        let notified = Set(defaults?.stringArray(forKey: key) ?? [])
        let fresh = Self.fresh(incoming, shown: shown(identity), notified: notified)
        let listed = Set(incoming.map { Self.key($0.id) })
        defaults?.set(Array(notified.intersection(listed).union(fresh.map { Self.key($0.id) })).sorted(), forKey: key)
        return fresh
    }

    static func fresh(_ incoming: [PaykitIncomingRequest], shown: Set<RequestId>, notified: Set<String>) -> [PaykitIncomingRequest] {
        incoming.filter { $0.status == .payable && !shown.contains($0.id) && !notified.contains(key($0.id)) }
    }

    static func content(for request: PaykitIncomingRequest, base: UNNotificationContent) -> UNNotificationContent {
        let content = base.mutableCopy() as? UNMutableNotificationContent ?? UNMutableNotificationContent()
        content.title = t("wallet__payment_request_notification_title")
        content.body = t(
            "wallet__payment_request_notification_text",
            variables: ["name": PubkyPublicKeyFormat.displayTruncated(request.payee)]
        )
        content.threadIdentifier = relayWakeIdentifier
        return content
    }

    static func key(_ id: RequestId) -> String {
        "\(id.payee.hex):\(id.requestHash.hex)"
    }
}
