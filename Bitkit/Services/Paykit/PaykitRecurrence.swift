import Foundation
import Paykit

// What the app and the notification extension both read of a recurring request.

/// Where a recurring request stands as a subscription.
enum PaykitSubscriptionState: Hashable {
    case proposed
    case activeRecurring
    case canceled
    case rejected
    case proposalExpired
}

extension RequestId {
    /// The request as this device's files name it.
    var key: String {
        "\(payee.hex):\(requestHash.hex)"
    }
}

extension Date {
    /// Paykit gives times in Unix milliseconds.
    init(paykitMs: UInt64) {
        self.init(timeIntervalSince1970: TimeInterval(paykitMs) / 1000)
    }

    /// Rounded, so a date made from milliseconds gives the same ones back.
    var paykitMs: UInt64 {
        UInt64(max(0, (timeIntervalSince1970 * 1000).rounded()))
    }
}

extension BillingPeriod {
    var startDate: Date {
        Date(paykitMs: startsAt)
    }

    var endDate: Date {
        Date(paykitMs: endsAt)
    }
}

extension Recurrence {
    var startDate: Date {
        Date(paykitMs: startsAt)
    }

    var endDate: Date? {
        endsAt.map(Date.init(paykitMs:))
    }

    /// The first Billing Period that starts after `date`, nil once the recurrence ended. The recurrence's start can fall inside
    /// its first period, whose boundary comes from the anchor: that period counts as started once its boundary passed.
    func nextPeriod(after date: Date) -> BillingPeriod? {
        let ms = date.paykitMs
        guard let current = try? billingPeriodAt(recurrence: self, atMs: max(ms, startsAt)) else { return nil }
        return current.startsAt > ms ? current : try? billingPeriodAt(recurrence: self, atMs: current.endsAt)
    }
}

extension RecurrenceUnit {
    /// Whether Bitkit can name how often it pays.
    var isSupported: Bool {
        switch self {
        case .day, .week, .month, .year: true
        case .minute, .hour: false
        }
    }
}
