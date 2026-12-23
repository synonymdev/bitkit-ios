import Foundation

/// Limits picked in USD on the Set Allowance sheet, converted once to whole-sat BTC terms.
struct PaykitAllowanceLimits: Codable, Hashable {
    let perPaymentUsd: Decimal
    let monthlyUsd: Decimal
    let perPaymentSats: UInt64
    let monthlySats: UInt64

    static let perPaymentStopsUsd: [Decimal] = [1, 5, 10, 20, 50]
    static let monthlyStopsUsd: [Decimal] = [10, 50, 100, 200, 500]
}

/// What this device keeps about the identity's Allowances beside Paykit's own records.
struct PaykitAllowanceState: PaykitStoredState {
    /// The dollar limits the user picked, by record. Any other Allowance shows its bitcoin terms at today's rate.
    var limits: [String: PaykitAllowanceLimits] = [:]
    /// Proposals whose review opened by itself, by record: each does once.
    var presentedProposals: Set<String> = []
    /// Offers this wallet accepted by itself, by record, that the user hasn't been told about yet.
    var unannouncedOffers: Set<String> = []
}

extension PaykitStateFile where State == PaykitAllowanceState {
    static var live: Self {
        Self(url: Env.paykitStorage.appendingPathComponent("allowances.json"))
    }
}
