import Foundation
import Paykit
import UserNotifications

/// Finds the payment requests a Paykit push wake brought and turns each new one into a notification. A wake pays
/// nothing: an Allowance pays at the next start in the app. Compiled by the app and the notification extension.
struct PaykitWakeNotifier {
    /// The notification request identifier of a Paykit push relay wake: the relay sends its alerts with this collapse ID.
    static let relayWakeIdentifier = "pubky-dispatch-wake"

    private static let notifiedKeyPrefix = "paykitNotifiedRequests."
    private static let includesUsdtKey = "paykitWakeIncludesUsdt"

    var openForWake: () async -> [PaykitIncomingRequest]?
    var shown: (_ identity: String) -> Set<RequestId>
    var defaults: UserDefaults? = UserDefaults(suiteName: "group.bitkit")

    /// The payable requests neither shown in the app nor notified yet, and the requests the wallet lists, nil when the
    /// wallet could not be read. Nothing counts as notified until `markNotified` records the alerts handed over.
    func newRequests(identity: String) async -> (fresh: [PaykitIncomingRequest], listed: Set<String>)? {
        guard let incoming = await openForWake() else { return nil }
        let notified = Set(defaults?.stringArray(forKey: Self.notifiedKeyPrefix + identity) ?? [])
        return (Self.fresh(incoming, shown: shown(identity), notified: notified), Set(incoming.map { Self.key($0.id) }))
    }

    /// Records the requests whose alerts were handed over, and forgets those the wallet no longer lists.
    func markNotified(_ delivered: [PaykitIncomingRequest], listed: Set<String>, identity: String) {
        let key = Self.notifiedKeyPrefix + identity
        let notified = Set(defaults?.stringArray(forKey: key) ?? [])
        defaults?.set(Array(notified.intersection(listed).union(delivered.map { Self.key($0.id) })).sorted(), forKey: key)
    }

    /// Sign-out and the wipe: forgets every identity's notified requests.
    static func forgetAll(defaults: UserDefaults? = UserDefaults(suiteName: "group.bitkit")) {
        guard let defaults else { return }
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix(notifiedKeyPrefix) {
            defaults.removeObject(forKey: key)
        }
    }

    /// The app records its own `Env.isUsdtEnabled` for the notification extension, whose bundle lacks the USDT settings.
    static func recordIncludesUsdt(_ includesUsdt: Bool, defaults: UserDefaults? = UserDefaults(suiteName: "group.bitkit")) {
        defaults?.set(includesUsdt, forKey: includesUsdtKey)
    }

    /// The app's USDT setting as last recorded, false before the app first records it.
    static func includesUsdt(defaults: UserDefaults? = UserDefaults(suiteName: "group.bitkit")) -> Bool {
        defaults?.bool(forKey: includesUsdtKey) ?? false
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
        content.sound = .default
        return content
    }

    static func key(_ id: RequestId) -> String {
        "\(id.payee.hex):\(id.requestHash.hex)"
    }
}
