import BitkitCore
import Foundation

/// What became of the Lightning payment of an invoice. A failed one counts as none.
enum EarlierLightningPayment {
    case unsent
    /// It can still go through, as far as is known.
    case pending
    case paid
}

/// Why a hardware wallet's Send doesn't pay a code: its invoice was paid over Lightning, or still may be.
struct HardwareCodeRefusal: Equatable {
    let id = UUID()
    /// The Send that read the code, which alone shows it.
    let presentationID: UUID?
    let earlier: EarlierLightningPayment
}

@MainActor
extension LightningService {
    /// Whether a Lightning payment of `bolt11` went through or still can, nil where that can't be told.
    func wasSent(
        bolt11: String,
        paymentHash: String,
        activity: (String) async throws -> Activity? = { try await CoreService.shared.activity.getActivity(id: $0) }
    ) async -> Bool? {
        await earlierPayment(bolt11: bolt11, paymentHash: paymentHash, activity: activity).map { $0 != .unsent }
    }

    /// The Lightning payment of `bolt11` that went through or still can: by its activity, and by what a send of it asks first.
    /// Nil where neither knows of one, but one of them can't tell.
    func earlierPayment(
        bolt11: String,
        paymentHash: String,
        activity: (String) async throws -> Activity? = { try await CoreService.shared.activity.getActivity(id: $0) }
    ) async -> EarlierLightningPayment? {
        var isActivityRead = true
        do {
            if case let .lightning(earlier) = try await activity(paymentHash), earlier.txType == .sent, earlier.status != .failed {
                return earlier.status == .succeeded ? .paid : .pending
            }
        } catch {
            Logger.info("The activity of an invoice wasn't read: \(error)", context: "LightningService")
            isActivityRead = false
        }
        do {
            if try await earlierSend(bolt11: bolt11) != nil {
                return .paid
            }
        } catch {
            if PaykitLivePaymentRails.isDuplicatePayment(error) {
                return .pending
            }
            Logger.info("It can't be told whether an invoice was sent: \(error)", context: "LightningService")
            return nil
        }
        return isActivityRead ? .unsent : nil
    }
}
