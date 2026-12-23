import Foundation

/// The limits picked in USD on the Set Allowance sheet. The Allowance's terms have them in bitcoin alone.
struct PaykitAllowanceLimits: Hashable {
    let perPaymentUsd: Decimal
    let monthlyUsd: Decimal

    static let perPaymentStopsUsd: [Decimal] = [1, 5, 10, 20, 50]
    static let monthlyStopsUsd: [Decimal] = [10, 50, 100, 200, 500]
}

extension PaykitAllowanceLimits {
    /// Reads what `json` wrote; nil for limits this version doesn't know.
    init?(json: JSONValue) {
        guard case let .int(perPaymentUsd) = json.object?["perPaymentUsd"], case let .int(monthlyUsd) = json.object?["monthlyUsd"]
        else { return nil }
        self.init(perPaymentUsd: Decimal(perPaymentUsd), monthlyUsd: Decimal(monthlyUsd))
    }

    /// As the wallet backup has them, in the whole dollars the stops are.
    var json: JSONValue {
        .object([
            "perPaymentUsd": .int(NSDecimalNumber(decimal: perPaymentUsd).int64Value),
            "monthlyUsd": .int(NSDecimalNumber(decimal: monthlyUsd).int64Value),
        ])
    }
}

/// What this device alone keeps about the identity's Allowances beside Paykit's own records.
struct PaykitAllowanceState: PaykitStoredState {
    /// Offers this wallet accepted by itself, by record, that the user hasn't been told about yet.
    var unannouncedOffers: Set<String> = []
}

extension PaykitStateFile where State == PaykitAllowanceState {
    static var live: Self {
        Self(url: Env.paykitStorage.appendingPathComponent("allowances.json"))
    }
}
