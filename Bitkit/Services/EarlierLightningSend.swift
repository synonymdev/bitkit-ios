import BitkitCore
import Foundation

@MainActor
extension LightningService {
    /// Whether a Lightning payment of `bolt11` went through or still can: by its activity, and by what a send of it asks first.
    /// Nil where neither knows of one, but one of them can't tell. A failed one doesn't count.
    func wasSent(
        bolt11: String,
        paymentHash: String,
        activity: (String) async throws -> Activity? = { try await CoreService.shared.activity.getActivity(id: $0) }
    ) async -> Bool? {
        var isActivityRead = true
        do {
            if case let .lightning(earlier) = try await activity(paymentHash), earlier.txType == .sent, earlier.status != .failed {
                return true
            }
        } catch {
            Logger.info("The activity of an invoice wasn't read: \(error)", context: "LightningService")
            isActivityRead = false
        }
        do {
            if try await earlierSend(bolt11: bolt11) != nil {
                return true
            }
        } catch {
            if PaykitLivePaymentRails.isDuplicatePayment(error) {
                return true
            }
            Logger.info("It can't be told whether an invoice was sent: \(error)", context: "LightningService")
            return nil
        }
        return isActivityRead ? false : nil
    }
}
