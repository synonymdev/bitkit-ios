import BitkitCore
import Foundation

@MainActor
extension LightningService {
    /// Whether a Lightning payment of `bolt11` may have gone through or still can: by its activity, and by what a send of it
    /// asks first. Also where one of them can't tell. A failed one doesn't count.
    func mayHaveSent(
        bolt11: String,
        paymentHash: String,
        activity: (String) async throws -> Activity? = { try await CoreService.shared.activity.getActivity(id: $0) }
    ) async -> Bool {
        do {
            if case let .lightning(earlier) = try await activity(paymentHash), earlier.txType == .sent, earlier.status != .failed {
                return true
            }
            return try await earlierSend(bolt11: bolt11) != nil
        } catch {
            Logger.info("An invoice may have been sent before: \(error)", context: "LightningService")
            return true
        }
    }
}
