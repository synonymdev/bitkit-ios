import Foundation
import Observation
import os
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

    /// "Monthly Subscription", or "Every 3 months" when its periods are longer than one unit.
    static func title(_ recurrence: Recurrence) -> String {
        guard recurrence.every == 1 else { return cadence(recurrence) }
        switch recurrence.unit {
        case .day: return t("subscriptions__daily_subscription")
        case .week: return t("subscriptions__weekly_subscription")
        case .month: return t("subscriptions__monthly_subscription")
        case .year: return t("subscriptions__yearly_subscription")
        case .minute, .hour: return cadence(recurrence)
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

/// Nothing pays a subscription by itself, so its next Billing Periods each get a local notification as they start, and a tap
/// opens the payment due. The schedule follows the subscriptions after each `receive`.
enum PaykitSubscriptionReminders {
    static let action = "paykit_subscription_due"
    static let idPrefix = PaykitPushWake.reminderIdPrefix
    /// iOS keeps 64 pending notifications an app; the rest stay for the others.
    static let maximumReminders = 32

    /// A tapped reminder, kept until the wallet is unlocked: a cold launch or the PIN lock would otherwise drop it.
    @Observable @MainActor
    final class Tap {
        static let shared = Tap()
        /// The payment it reminds of.
        var due: Reminder?
    }

    /// One Billing Period of a subscription, due as it starts.
    struct Reminder: Equatable {
        private static let requestHashKey = "request_hash"
        private static let periodStartKey = "period_start"

        let requestHash: Data
        /// The period's start in milliseconds.
        let periodStart: UInt64

        init(requestHash: Data, periodStart: UInt64) {
            self.requestHash = requestHash
            self.periodStart = periodStart
        }

        init?(userInfo: [AnyHashable: Any]) {
            guard let hash = userInfo[Self.requestHashKey] as? String, let start = (userInfo[Self.periodStartKey] as? String).flatMap(UInt64.init)
            else { return nil }
            self.init(requestHash: hash.hexaData, periodStart: start)
        }

        var userInfo: [String: String] {
            ["bitkit_action": action, Self.requestHashKey: requestHash.hex, Self.periodStartKey: String(periodStart)]
        }

        var id: String {
            "\(idPrefix)\(requestHash.hex)-\(periodStart)"
        }

        var date: Date {
            Date(paykitMs: periodStart)
        }

        func isFor(_ request: PaykitIncomingRequest) -> Bool {
            request.requestId.requestHash == requestHash && request.id.periodStart == periodStart
        }
    }

    /// The soonest periods that start after now, of all subscriptions the user pays, so later ones get a reminder too while
    /// the app stays closed. One already paid, as when the user accepted before it started, gets none.
    static func reminders(_ subscriptions: [PaykitSubscription], now: Date) -> [Reminder] {
        let reminders = subscriptions.flatMap { subscription -> [Reminder] in
            guard case let .incoming(request) = subscription.id, subscription.isActive(at: now), subscription.recurrence.unit.isSupported
            else { return [] }
            return unpaidPeriods(subscription, after: now).map { Reminder(requestHash: request.requestHash, periodStart: $0.startsAt) }
        }
        return Array(reminders.sorted { $0.periodStart < $1.periodStart }.prefix(maximumReminders))
    }

    private static func unpaidPeriods(_ subscription: PaykitSubscription, after now: Date) -> [BillingPeriod] {
        var periods: [BillingPeriod] = []
        var next = subscription.recurrence.nextPeriod(after: now)
        while let period = next, periods.count < maximumReminders {
            if !subscription.paidPeriods.contains(period) {
                periods.append(period)
            }
            next = try? billingPeriodAt(recurrence: subscription.recurrence, atMs: period.endsAt)
        }
        return periods
    }

    /// Counts the removals and refreshes, so a schedule whose requests were read before a later one adds nothing after
    /// it. Refreshes and removals run one at a time.
    actor Generation {
        /// That of the identity signed in. One that left keeps its own, so the next one waits for nothing iOS doesn't answer for it.
        static var shared: Generation {
            current.withLock { $0 }
        }

        private static let current = OSAllocatedUnfairLock(initialState: Generation())
        private(set) var value = 0
        private var tail: Task<Void, Never>?
        /// The IDs of the reminders its present schedule gave to iOS.
        private(set) var scheduled = Set<String>()

        static func identityLeft() {
            current.withLock { $0 = Generation() }
        }

        /// Notes the reminder before iOS gets it. False once something came after `started`.
        func schedules(_ id: String, at started: Int) -> Bool {
            guard value == started else { return false }
            scheduled.insert(id)
            return true
        }

        /// Notes that the reminder isn't needed, or none is.
        func drops(_ id: String? = nil) {
            scheduled = id.map { scheduled.subtracting([$0]) } ?? []
        }

        /// Counts one more and runs `operation` with that count after every earlier one, in one step, so nothing counted
        /// later runs first. Returns while it still runs when iOS takes its time to answer, as a wallet that opens or closes waits for
        /// this.
        func next(_ operation: @escaping @Sendable (Int) async -> Void) async {
            value += 1
            let started = value
            let previous = tail
            let task = Task {
                await previous?.value
                await operation(started)
            }
            tail = task
            _ = await withDeadline(PaykitAllowanceNotifier.waitLimit) { await task.value }
        }
    }

    @MainActor private static var screenTail: Task<Void, Never>?

    /// The screens' refreshes and removals, such as the notification toggle's, enter in the order they were asked, so a
    /// quick off then on never removes the reminders the later refresh scheduled.
    @MainActor
    @discardableResult
    static func fromScreen(refresh isRefresh: Bool) -> Task<Void, Never> {
        inOrder {
            if isRefresh {
                await refresh { try? await PaykitWalletRequests.shared.incomingSubscriptions() }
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

    /// A sign-out, a wipe, a start with Paykit off or turning notifications off takes the identity's reminders with it, after
    /// any schedule still in flight stops, so it adds none back.
    static func removeAll(
        in generation: Generation = .shared,
        removePending: (@Sendable () async -> Void)? = nil
    ) async {
        let removePending = removePending ?? { await Self.removePending(center: UNUserNotificationCenter.current(), in: generation) }
        // Always removes: a newer refresh runs after it and schedules its own, and one that reads no requests adds none.
        await generation.next { _ in await removePending() }
    }

    /// Reads the subscriptions and schedules their reminders after any earlier refresh ends. Only the newest refresh
    /// schedules, and none once a removal came after it began.
    static func refresh(
        in generation: Generation = .shared,
        from subscriptions: @escaping @Sendable () async -> [PaykitSubscription]?,
        schedule: (@Sendable ([PaykitSubscription], Int) async -> Void)? = nil
    ) async {
        let schedule = schedule ?? { await Self.schedule($0, generation: $1, in: generation) }
        await generation.next { started in
            guard await isCurrent(started, in: generation), let subscriptions = await subscriptions(),
                  await isCurrent(started, in: generation)
            else { return }
            await schedule(subscriptions, started)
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

    static func removePending(center: PaykitNoticeCenter, in generation: Generation) async {
        await generation.drops()
        await remove(center.pendingIds().filter { $0.hasPrefix(idPrefix) }, from: center, in: generation)
    }

    /// iOS can answer only once the next identity has reminders of its own, which stay.
    private static func remove(_ ids: [String], from center: PaykitNoticeCenter, in generation: Generation) async {
        let next = Generation.shared
        let others = await next === generation ? [] : next.scheduled
        center.removePendingNotificationRequests(withIdentifiers: ids.filter { !others.contains($0) })
    }

    /// Replaces the pending subscription reminders with `subscriptions`' ones, when the user allows notifications in iOS and in
    /// Bitkit's settings.
    private static func schedule(
        _ subscriptions: [PaykitSubscription],
        generation started: Int,
        in generation: Generation,
        center: UNUserNotificationCenter = .current(),
        now: Date = Date()
    ) async {
        guard await isCurrent(started, in: generation) else { return }
        await removePending(center: center, in: generation)
        let settings = await center.notificationSettings()
        guard PaykitFeatureFlags.isUIEnabled, UserDefaults.standard.bool(forKey: "enableNotifications"),
              [.authorized, .provisional].contains(settings.authorizationStatus)
        else { return }
        for reminder in reminders(subscriptions, now: now) where reminder.date > now {
            guard await add(reminder, to: center, at: started, in: generation) else { return }
        }
    }

    /// False once a removal or another refresh came after `started`.
    static func add(_ reminder: Reminder, to center: PaykitNoticeCenter, at started: Int, in generation: Generation) async -> Bool {
        guard await generation.schedules(reminder.id, at: started) else { return false }
        let content = UNMutableNotificationContent()
        content.title = t("subscriptions__payment_due_title")
        content.body = t("subscriptions__payment_due_description")
        content.sound = .default
        content.userInfo = reminder.userInfo
        let trigger = Self.trigger(at: reminder.date)
        do {
            try await center.add(UNNotificationRequest(identifier: reminder.id, content: content, trigger: trigger))
            // A removal that ran while it was added takes it back out.
            if await !isCurrent(started, in: generation) {
                await generation.drops(reminder.id)
                await remove([reminder.id], from: center, in: generation)
                return false
            }
        } catch {
            await generation.drops(reminder.id)
            // An earlier sign-in's can have come meanwhile, which stayed for this one.
            await remove([reminder.id], from: center, in: generation)
            Logger.warn("Subscription reminder not scheduled: \(error)", context: "PaykitSubscriptionReminders")
        }
        return true
    }
}
