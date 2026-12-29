import Foundation
import LDKNode

/// Whether Spark alone pays while the node is off, which a wallet without channels needs no node for. Only what this
/// install knows counts: where it can't tell, the payment waits for the node.
extension LightningService {
    /// The node is off, has published for this wallet that it has no channel, and listed its payments once, and Spark is
    /// ready and can send `amountSats` with its fee.
    func sparkAloneCovers(amountSats: UInt64) -> Bool {
        guard !isRunning, amountSats > 0, let sendable = channelFreeRail?.readySendableSats, sendable >= amountSats else { return false }
        return !ScanPaymentState.mayHaveChannels(publishedChannels: nil, storedChannelCount: storedChannelCount())
            && hasSeededLdkAttempts
    }

    /// The same for one BOLT11 invoice: also none of its sends went over the node, as only the node tells how that ended.
    /// `amountSats` is the invoice's own where nil.
    func sparkAlonePays(bolt11: String, amountSats: UInt64?) -> Bool {
        // Asked first: the kept hashes are read after the node was seen off.
        guard let amountSats = Self.paymentAmountSats(bolt11: bolt11, sats: amountSats), sparkAloneCovers(amountSats: amountSats),
              PaykitLivePaymentRails.invoiceRefusal(bolt11: bolt11, amountMsats: nil, now: now()) == nil,
              let invoice = try? Bolt11Invoice.fromStr(invoiceStr: bolt11)
        else { return false }
        return !hasLdkAttempt(paymentHash: String(invoice.paymentHash()))
    }
}
