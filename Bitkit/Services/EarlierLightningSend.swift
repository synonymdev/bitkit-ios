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
    /// The node and Spark are asked at once, so what one of them knows counts also while the other can't tell or takes long. A
    /// node that isn't running isn't waited for. Nil where none knows of a payment, but one of them can't tell.
    func earlierPayment(
        bolt11: String,
        paymentHash: String,
        asksNode: Bool? = nil,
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
        let asksNode = asksNode ?? isRunning
        let rails: [LightningPaymentRail] = [.ldk, .channelFree]
        let (answers, continuation) = AsyncStream<EarlierLightningPayment?>.makeStream()
        let looks = rails.map { rail in
            Task {
                await continuation.yield(earlierPayment(bolt11: bolt11, paymentHash: paymentHash, over: rail, asksNode: asksNode))
            }
        }
        defer {
            for look in looks {
                look.cancel()
            }
        }
        var unsent = 0
        for await answer in answers.prefix(rails.count) {
            switch answer {
            case .paid, .pending: return answer
            case .unsent: unsent += 1
            case nil: break
            }
        }
        // One of them can have answered before its payment went through, while the other was still looking.
        guard !wasReportedPaid(paymentHash: paymentHash) else { return .paid }
        return isActivityRead && unsent == rails.count ? .unsent : nil
    }

    /// Whether a send of an invoice is kept that can still go through, or did, for where neither the node nor Spark could tell.
    /// Spark's failed ones are dropped, while the node's stay kept until its list shows them, so one known as failed doesn't
    /// count: by what the node told of the latest one since launch, else by its activity.
    func keepsOpenSend(
        paymentHash: String,
        activity: @escaping (String) async throws -> Activity? = { try await CoreService.shared.activity.getActivity(id: $0) }
    ) async -> Bool {
        if hasRailAttempt(paymentHash: paymentHash) {
            return true
        }
        guard hasLdkAttempt(paymentHash: paymentHash) else { return false }
        if attemptRail(paymentHash: paymentHash) == .ldk {
            return nodeFailureReason(paymentHash: paymentHash) == nil
        }
        let shown: Activity? = await withDeadline(.seconds(1)) { try? await activity(paymentHash) } ?? nil
        guard case let .lightning(earlier) = shown else { return true }
        return earlier.txType != .sent || earlier.status != .failed
    }

    private func earlierPayment(
        bolt11: String, paymentHash: String, over rail: LightningPaymentRail, asksNode: Bool
    ) async -> EarlierLightningPayment? {
        do {
            return try await earlierSend(bolt11: bolt11, over: rail, asksNode: asksNode) == nil ? .unsent : .paid
        } catch let refusal as ChannelFreeRailSendRefused where refusal.restoredSendStatus != nil {
            return refusal.restoredSendStatus == .succeeded ? .paid : .pending
        } catch where PaykitLivePaymentRails.isDuplicatePayment(error) {
            // A list can still show an attempt as open whose success was already reported
            return wasReportedPaid(paymentHash: paymentHash) ? .paid : .pending
        } catch {
            Logger.info("It can't be told whether an invoice was sent over '\(rail)': \(error)", context: "LightningService")
            return nil
        }
    }
}
