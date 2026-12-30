import BitkitCore
import Foundation
import LDKNode

/// Whether Spark alone pays, which a wallet without channels needs no node for. Only what this install knows counts: where
/// it can't tell, the payment waits for the node. The caller asks only while the node is off or the app hasn't seen it run;
/// this doesn't ask, so the answer stays the same while the node comes up.
extension LightningService {
    /// The node has published for this wallet that it has no channel, and listed its payments once, and Spark is ready and
    /// can send `amountSats` with its fee.
    func sparkAloneCovers(amountSats: UInt64) -> Bool {
        guard amountSats > 0, let sendable = channelFreeRail?.readySendableSats, sendable >= amountSats else { return false }
        return !ScanPaymentState.mayHaveChannels(publishedChannels: nil, storedChannelCount: storedChannelCount())
            && hasCompleteLdkAttempts
    }

    /// Whether Spark surely can't send `amountSats` of a wallet without channels, so the node's start wouldn't change that. Not
    /// where a send of `bolt11` may have gone over the node, as that one may have paid it.
    func sparkAloneCannotPay(amountSats: UInt64, bolt11: String?) -> Bool {
        guard let sendable = channelFreeRail?.readySendableSats, sendable < amountSats,
              !ScanPaymentState.mayHaveChannels(publishedChannels: nil, storedChannelCount: storedChannelCount()),
              hasCompleteLdkAttempts
        else { return false }
        guard let bolt11 else { return true }
        guard let invoice = try? Bolt11Invoice.fromStr(invoiceStr: bolt11),
              PaykitLivePaymentRails.invoiceRefusal(bolt11: bolt11, amountMsats: nil, now: now()) == nil
        else { return false }
        return keptLdkAttempt(paymentHash: String(invoice.paymentHash()), asksNode: false) == .clear
    }

    /// The same for one BOLT11 invoice: also none of its sends went over the node, as only the node tells how that ended.
    /// `amountSats` is the invoice's own where nil.
    func sparkAlonePays(bolt11: String, amountSats: UInt64?) -> Bool {
        guard let amountSats = Self.paymentAmountSats(bolt11: bolt11, sats: amountSats), sparkAloneCovers(amountSats: amountSats),
              PaykitLivePaymentRails.invoiceRefusal(bolt11: bolt11, amountMsats: nil, now: now()) == nil,
              let invoice = try? Bolt11Invoice.fromStr(invoiceStr: bolt11)
        else { return false }
        return keptLdkAttempt(paymentHash: String(invoice.paymentHash()), asksNode: false) == .clear
    }

    /// `sparkAlonePays` for a send of an ordinary invoice, which also waits for the node where a Lightning payment of its
    /// hash was sent before: the kept hashes of a node send go once its invoice expired, while its activity stays.
    @MainActor
    func sparkAlonePaysOrdinarySend(
        bolt11: String,
        amountSats: UInt64?,
        activity: (String) async throws -> Activity? = { try await CoreService.shared.activity.getActivity(id: $0) }
    ) async -> Bool {
        guard let invoice = try? Bolt11Invoice.fromStr(invoiceStr: bolt11) else { return false }
        do {
            if case let .lightning(earlier) = try await activity(String(invoice.paymentHash())), earlier.txType == .sent {
                return false
            }
        } catch {
            Logger.warn("An earlier send of the invoice not read: \(error)", context: "LightningService")
            return false
        }
        // Asked after the read, so it counts what is known now.
        return sparkAlonePays(bolt11: bolt11, amountSats: amountSats)
    }
}
