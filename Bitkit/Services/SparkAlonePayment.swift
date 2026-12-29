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

    /// The same for one BOLT11 invoice: also none of its sends went over the node, as only the node tells how that ended.
    /// `amountSats` is the invoice's own where nil.
    func sparkAlonePays(bolt11: String, amountSats: UInt64?) -> Bool {
        guard let amountSats = Self.paymentAmountSats(bolt11: bolt11, sats: amountSats), sparkAloneCovers(amountSats: amountSats),
              PaykitLivePaymentRails.invoiceRefusal(bolt11: bolt11, amountMsats: nil, now: now()) == nil,
              let invoice = try? Bolt11Invoice.fromStr(invoiceStr: bolt11)
        else { return false }
        return keptLdkAttempt(paymentHash: String(invoice.paymentHash()), asksNode: false) == .clear
    }
}
