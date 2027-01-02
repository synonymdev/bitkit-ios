import Foundation

/// The limits picked in USD on the Set Allowance sheet. The Allowance's terms have them in bitcoin alone.
struct PaykitAllowanceLimits: Hashable, Codable {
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
    /// The user's last try to set one for a contact until they were shown how that ended: it may have been sent, also as the app ended,
    /// or there was one already. By the keys of their identity and the contact in hex, as the file can stay for the next identity. Nil
    /// in a file from before this was kept.
    var openTries: [String: PaykitAllowanceTry]?

    func openTry(of identity: Data, for contact: Data) -> PaykitAllowanceTry? {
        openTries?[Self.key(identity, contact)]
    }

    mutating func setOpenTry(_ attempt: PaykitAllowanceTry?, of identity: Data, for contact: Data) {
        openTries = openTries ?? [:]
        openTries?[Self.key(identity, contact)] = attempt
    }

    private static func key(_ identity: Data, _ contact: Data) -> String {
        "\(identity.hex)/\(contact.hex)"
    }
}

/// What the user picked at a try to set an Allowance.
struct PaykitAllowanceTry: Codable, Equatable {
    /// The records the user had seen listed then, as they may not have looked at what the list shows since.
    var seen: [Data]
    let perPaymentSats: UInt64
    let monthlySats: UInt64
    /// Nil where nothing was sent, as there was one already.
    let limits: PaykitAllowanceLimits?
    /// The Allowance it set, once that is known, or the one there was already.
    var record: Data?

    /// Whether `allowance` is the one of this try: while its record isn't known, one proposed here with these limits.
    func isOf(_ allowance: PaykitAllowance) -> Bool {
        if let record {
            return record == allowance.record
        }
        return allowance.isProposedHere && allowance.perPaymentMaxSats == perPaymentSats && allowance.monthlyLimitSats == monthlySats
    }

    /// As it goes on once `allowance` was found.
    func found(_ allowance: PaykitAllowance) -> Self {
        guard isOf(allowance) else { return self }
        var found = self
        found.record = allowance.record
        return found
    }

    /// What is left of it once the user saw the Allowance `record`: nothing after its own.
    func shown(_ record: Data) -> Self? {
        guard record != self.record else { return nil }
        guard !seen.contains(record) else { return self }
        var left = self
        left.seen.append(record)
        return left
    }
}

extension PaykitStateFile where State == PaykitAllowanceState {
    static var live: Self {
        Self(url: Env.paykitStorage.appendingPathComponent("allowances.json"))
    }
}
