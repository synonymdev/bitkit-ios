import Foundation
import Observation
import Paykit
import UserNotifications

/// How often a subscription Bitkit proposes asks for a payment.
enum SubscriptionFrequency: String, Codable, CaseIterable, CustomStringConvertible, Identifiable {
    case daily, weekly, monthly, yearly

    var id: String {
        rawValue
    }

    var description: String {
        switch self {
        case .daily: t("subscriptions__daily")
        case .weekly: t("subscriptions__weekly")
        case .monthly: t("subscriptions__monthly")
        case .yearly: t("subscriptions__yearly")
        }
    }

    var unit: RecurrenceUnit {
        switch self {
        case .daily: .day
        case .weekly: .week
        case .monthly: .month
        case .yearly: .year
        }
    }

    /// Periods of one unit, the first starting at `start`.
    func recurrence(startingAt start: Date) -> Recurrence {
        let ms = UInt64(max(0, start.timeIntervalSince1970 * 1000))
        return Recurrence(every: 1, unit: unit, anchor: ms, startsAt: ms, endsAt: nil)
    }

    /// "Per month" or "Every 3 months", as 3.2.0's detail header read.
    static func cadence(_ recurrence: Recurrence) -> String {
        let count = ["count": String(recurrence.every)]
        let singular = recurrence.every == 1
        switch recurrence.unit {
        case .day: return singular ? t("subscriptions__per_day") : t("subscriptions__every_days", variables: count)
        case .week: return singular ? t("subscriptions__per_week") : t("subscriptions__every_weeks", variables: count)
        case .month: return singular ? t("subscriptions__per_month") : t("subscriptions__every_months", variables: count)
        case .year: return singular ? t("subscriptions__per_year") : t("subscriptions__every_years", variables: count)
        case .minute, .hour: return t("subscriptions__unsupported_frequency")
        }
    }

    /// "Monthly Subscription", or "Subscription" when its periods are longer than one unit.
    static func title(_ recurrence: Recurrence) -> String {
        guard recurrence.every == 1 else { return t("subscriptions__subscription") }
        switch recurrence.unit {
        case .day: return t("subscriptions__daily_subscription")
        case .week: return t("subscriptions__weekly_subscription")
        case .month: return t("subscriptions__monthly_subscription")
        case .year: return t("subscriptions__yearly_subscription")
        case .minute, .hour: return t("subscriptions__subscription")
        }
    }

    static func describe(_ recurrence: Recurrence) -> String {
        if recurrence.every == 1, let frequency = allCases.first(where: { $0.unit == recurrence.unit }) {
            return frequency.description
        }
        let count = ["count": String(recurrence.every)]
        switch recurrence.unit {
        case .day: return t("subscriptions__every_days", variables: count)
        case .week: return t("subscriptions__every_weeks", variables: count)
        case .month: return t("subscriptions__every_months", variables: count)
        case .year: return t("subscriptions__every_years", variables: count)
        case .minute, .hour: return t("subscriptions__unsupported_frequency")
        }
    }
}

/// Nothing pays a subscription by itself, so each subscribed request gets a local notification when its next Billing
/// Period starts, and a tap opens the subscriptions. The schedule follows the requests after each `receive`.
enum PaykitSubscriptionReminders {
    static let action = "paykit_subscription_due"
    static let idPrefix = "paykit-subscription-"

    /// A tapped reminder, kept until the wallet is unlocked: a cold launch or the PIN lock would otherwise drop it.
    @Observable @MainActor
    final class Tap {
        static let shared = Tap()
        var opensSubscriptions = false
    }

    struct Reminder: Equatable {
        let id: String
        let date: Date
    }

    /// One reminder per subscribed request, at the start of the first period after now that isn't paid yet: a first
    /// period paid when the user accepted, before it started, gets none.
    static func reminders(_ requests: [PaykitIncomingRequest], now: Date) -> [Reminder] {
        requests.compactMap { request in
            guard request.isSubscribed, let next = nextUnpaidPeriod(request, now: now) else { return nil }
            return Reminder(id: idPrefix + request.id.requestHash.hex, date: Date(timeIntervalSince1970: TimeInterval(next.startsAt) / 1000))
        }
    }

    /// The first period starting after now that isn't paid. The recurrence's start can fall inside its first period,
    /// whose boundary comes from the anchor: that period counts as started once its boundary passed.
    static func nextUnpaidPeriod(_ request: PaykitIncomingRequest, now: Date) -> BillingPeriod? {
        guard let recurrence = request.recurrence else { return nil }
        let nowMs = UInt64(max(0, now.timeIntervalSince1970 * 1000))
        let current = try? billingPeriodAt(recurrence: recurrence, atMs: max(nowMs, recurrence.startsAt))
        var next = current.flatMap { period in
            period.startsAt > nowMs ? period : try? billingPeriodAt(recurrence: recurrence, atMs: period.endsAt)
        }
        while let period = next, request.paidPeriods.contains(period) {
            next = try? billingPeriodAt(recurrence: recurrence, atMs: period.endsAt)
        }
        return next
    }

    /// Counts the removals and refreshes, so a schedule whose requests were read before a later one adds nothing after
    /// it. Refreshes and removals run one at a time.
    actor Generation {
        static let shared = Generation()
        private(set) var value = 0
        private var tail: Task<Void, Never>?

        /// Counts one more and runs `operation` with that count after every earlier one, in one step, so nothing counted
        /// later runs first.
        func next(_ operation: @escaping @Sendable (Int) async -> Void) async {
            value += 1
            let started = value
            let previous = tail
            let task = Task {
                await previous?.value
                await operation(started)
            }
            tail = task
            await task.value
        }
    }

    /// A sign-out, a wipe or turning notifications off takes the identity's reminders with it, after any schedule still in
    /// flight stops, so it adds none back.
    @MainActor private static var screenTail: Task<Void, Never>?

    /// The screens' refreshes and removals, such as the notification toggle's, enter in the order they were asked, so a
    /// quick off then on never removes the reminders the later refresh scheduled.
    @MainActor
    @discardableResult
    static func fromScreen(refresh isRefresh: Bool) -> Task<Void, Never> {
        inOrder {
            if isRefresh {
                await refresh { try? await PaykitWalletRequests.shared.incomingRequests() }
            } else {
                await removeAll()
            }
        }
    }

    /// Runs `step` after every step asked before it.
    @MainActor
    @discardableResult
    static func inOrder(_ step: @escaping @Sendable () async -> Void) -> Task<Void, Never> {
        let previous = screenTail
        let task = Task {
            await previous?.value
            await step()
        }
        screenTail = task
        return task
    }

    static func removeAll(
        in generation: Generation = .shared,
        removePending: @escaping @Sendable () async -> Void = { await removePending(center: .current()) }
    ) async {
        // Always removes: a newer refresh runs after it and schedules its own, and one that reads no requests adds none.
        await generation.next { _ in await removePending() }
    }

    /// Reads the requests and schedules their reminders after any earlier refresh ends. Only the newest refresh
    /// schedules, and none once a removal came after it began.
    static func refresh(
        in generation: Generation = .shared,
        from requests: @escaping @Sendable () async -> [PaykitIncomingRequest]?,
        schedule: (@Sendable ([PaykitIncomingRequest], Int) async -> Void)? = nil
    ) async {
        let schedule = schedule ?? { await Self.schedule($0, generation: $1, in: generation) }
        await generation.next { started in
            guard await isCurrent(started, in: generation), let requests = await requests(),
                  await isCurrent(started, in: generation)
            else { return }
            await schedule(requests, started)
        }
    }

    /// Whether no removal came since `started` was read.
    static func isCurrent(_ started: Int, in generation: Generation = .shared) async -> Bool {
        await generation.value == started
    }

    /// Fires at `date` on the wall clock in UTC, as the billing boundary is, so a clock moved back after scheduling still
    /// holds the reminder until the boundary. A boundary with milliseconds fires at the next whole second, never early,
    /// and so never at a second already past.
    static func trigger(at date: Date) -> UNCalendarNotificationTrigger {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? .gmt
        let fires = Date(timeIntervalSince1970: date.timeIntervalSince1970.rounded(.up))
        var components = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: fires)
        components.calendar = calendar
        components.timeZone = calendar.timeZone
        return UNCalendarNotificationTrigger(dateMatching: components, repeats: false)
    }

    private static func removePending(center: UNUserNotificationCenter) async {
        let pending = await center.pendingNotificationRequests().map(\.identifier).filter { $0.hasPrefix(idPrefix) }
        center.removePendingNotificationRequests(withIdentifiers: pending)
    }

    /// Replaces the pending subscription reminders with `requests`' ones, when the user allows notifications in iOS and in
    /// Bitkit's settings.
    private static func schedule(
        _ requests: [PaykitIncomingRequest],
        generation started: Int,
        in generation: Generation,
        center: UNUserNotificationCenter = .current(),
        now: Date = Date()
    ) async {
        guard await isCurrent(started, in: generation) else { return }
        await removePending(center: center)
        let settings = await center.notificationSettings()
        guard PaykitFeatureFlags.isUIEnabled, UserDefaults.standard.bool(forKey: "enableNotifications"),
              [.authorized, .provisional].contains(settings.authorizationStatus)
        else { return }
        for reminder in reminders(requests, now: now) where reminder.date > now {
            guard await isCurrent(started, in: generation) else { return }
            let content = UNMutableNotificationContent()
            content.title = t("subscriptions__payment_due_title")
            content.body = t("subscriptions__payment_due_description")
            content.sound = .default
            content.userInfo = ["bitkit_action": action]
            let trigger = Self.trigger(at: reminder.date)
            do {
                try await center.add(UNNotificationRequest(identifier: reminder.id, content: content, trigger: trigger))
                // A removal that ran while it was added takes it back out.
                if await !isCurrent(started, in: generation) {
                    center.removePendingNotificationRequests(withIdentifiers: [reminder.id])
                    return
                }
            } catch {
                Logger.warn("Subscription reminder not scheduled: \(error)", context: "PaykitSubscriptionReminders")
            }
        }
    }
}

/// Paykit v0.1 subscriptions and Allowances don't carry over to v0.2, so a wallet that had any tells the user once. Read
/// from the v0.1 backup fields kept on this device, never fetched for it.
enum PaykitV01SubscriptionsNotice {
    static let dismissedKey = "paykitV01SubscriptionsNoticeDismissed"

    static func shouldShow(storage: LegacyPaykitWalletBackup.Storage = .keychain, defaults: UserDefaults = .standard) -> Bool {
        guard !defaults.bool(forKey: dismissedKey) else { return false }
        let backup = (try? storage.load()).flatMap { $0 }.flatMap { try? JSONDecoder().decode(LegacyPaykitWalletBackup.self, from: $0) }
        return hadSubscriptionsOrAllowances(backup?.paykitPaymentState)
    }

    static func dismiss(defaults: UserDefaults = .standard) {
        defaults.set(true, forKey: dismissedKey)
    }

    /// `subscriptions` is always written, possibly empty, and `allowances` can hold identities without a grant, so only
    /// an entry counts.
    static func hadSubscriptionsOrAllowances(_ state: [String: JSONValue]?) -> Bool {
        if case let .object(subscriptions) = state?["subscriptions"], !subscriptions.isEmpty {
            return true
        }
        guard case let .object(byIdentity) = state?["allowances"] else { return false }
        return byIdentity.values.contains { identity in
            if case let .object(fields) = identity, case let .array(groups) = fields["groups"] {
                return !groups.isEmpty
            }
            return false
        }
    }
}
