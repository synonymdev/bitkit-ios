import BitkitCore
import Foundation
import SwiftUI

/// Single source of truth for on-chain fee estimates (fast/mid/slow). Fetches and caches
/// When the dev "override fees" setting is on, returns fixed rates for UI work without hitting the backend.
@MainActor
final class FeeEstimatesManager: ObservableObject {
    @Published private(set) var estimates: FeeRates?

    /// Dev setting: use hardcoded fee rates for UI development. Toggle is in Dev settings (regtest).
    @AppStorage("devOverrideFeeEstimates") var devOverrideFeeEstimates = false

    /// The rates asked for ahead, and when.
    private var prepared: (at: Date, rates: Task<FeeRates?, Never>)?
    /// How long, in seconds, rates asked for ahead count as fresh.
    private static let preparedLifetime: TimeInterval = 10

    private let fetch: (_ refresh: Bool) async throws -> FeeRates?
    private let now: () -> Date

    init(
        fetch: @escaping (_ refresh: Bool) async throws -> FeeRates? = { try await CoreService.shared.blocktank.fees(refresh: $0) },
        now: @escaping () -> Date = { Date() }
    ) {
        self.fetch = fetch
        self.now = now
    }

    /// Asks for fresh rates ahead, for a payment that is about to open: the next refresh takes the answer, if there is one.
    func prepareRefresh() {
        prepared = (now(), Task { await load(refresh: true) })
    }

    /// Fetches fee rates and updates the cache.
    /// - Parameter refresh: If true, forces a fresh fetch; otherwise may use backend cache.
    /// - Returns: Current fee rates, or nil if unavailable.
    @discardableResult
    func getEstimates(refresh: Bool = false) async -> FeeRates? {
        if refresh, let prepared {
            self.prepared = nil
            if now().timeIntervalSince(prepared.at) < Self.preparedLifetime {
                let rates = await prepared.rates.value
                // One that took this long to fail ran into its time limit, which asking again would only wait for once more
                if rates != nil || now().timeIntervalSince(prepared.at) >= Self.preparedLifetime {
                    return rates
                }
            }
        }
        return await load(refresh: refresh)
    }

    private func load(refresh: Bool) async -> FeeRates? {
        if devOverrideFeeEstimates {
            let rates = FeeRates(fast: 10, mid: 7, slow: 3)
            estimates = rates
            return rates
        }

        do {
            let rates = try await fetch(refresh)
            estimates = rates
            return rates
        } catch {
            Logger.error("Failed to get fee estimates: \(error)", context: "FeeEstimatesManager")
            return nil
        }
    }
}
