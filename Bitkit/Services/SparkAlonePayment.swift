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
        return isPayable(bolt11: bolt11)
    }

    /// The same for one BOLT11 invoice: also none of its sends went over the node, as only the node tells how that ended.
    /// `amountSats` is the invoice's own where nil.
    func sparkAlonePays(bolt11: String, amountSats: UInt64?) -> Bool {
        guard let amountSats = Self.paymentAmountSats(bolt11: bolt11, sats: amountSats), sparkAloneCovers(amountSats: amountSats)
        else { return false }
        return isPayable(bolt11: bolt11)
    }

    /// The invoice can still be paid, and the node never sent it, as its kept hashes tell once they are complete.
    private func isPayable(bolt11: String) -> Bool {
        guard PaykitLivePaymentRails.invoiceRefusal(bolt11: bolt11, amountMsats: nil, now: now()) == nil,
              let invoice = try? Bolt11Invoice.fromStr(invoiceStr: bolt11)
        else { return false }
        return keptLdkAttempt(paymentHash: String(invoice.paymentHash()), asksNode: false) == .clear
    }

    /// Whether `sparkAlonePays` only lacks Spark's first sync of this run: the balance it kept covers the payment.
    @MainActor
    private func sparkAlonePaysOnceSynced(bolt11: String, amountSats: UInt64?) -> Bool {
        guard let rail = channelFreeRail, rail.isReady, rail.readySendableSats == nil,
              let amountSats = Self.paymentAmountSats(bolt11: bolt11, sats: amountSats), amountSats > 0, rail.sendableSats >= amountSats,
              !ScanPaymentState.mayHaveChannels(publishedChannels: nil, storedChannelCount: storedChannelCount())
        else { return false }
        return isPayable(bolt11: bolt11)
    }

    /// `sparkAlonePays` for a send of an ordinary invoice, which also waits for the node where a Lightning payment of its
    /// hash was sent before: the kept hashes of a node send go once its invoice expired, while its activity stays. Where only
    /// Spark's first sync is missing it waits for that, for up to `timeout`. Throws when cancelled meanwhile, so nothing is sent.
    @MainActor
    func sparkAlonePaysOrdinarySend(
        bolt11: String,
        amountSats: UInt64?,
        waitingAtMost timeout: Duration = .seconds(5),
        activity: (String) async throws -> Activity? = { try await CoreService.shared.activity.getActivity(id: $0) }
    ) async throws -> Bool {
        guard let invoice = try? Bolt11Invoice.fromStr(invoiceStr: bolt11) else { return false }
        let hash = String(invoice.paymentHash())
        func mayHaveBeenSent() async throws -> Bool {
            var isSent = false
            do {
                if case let .lightning(earlier) = try await activity(hash) {
                    isSent = earlier.txType == .sent
                }
            } catch let error as CancellationError {
                throw error
            } catch {
                Logger.warn("An earlier send of the invoice not read: \(error)", context: "LightningService")
                isSent = true
            }
            // The read itself doesn't end with a cancelled send.
            try Task.checkCancellation()
            return isSent
        }
        guard try await !mayHaveBeenSent() else { return false }
        if sparkAlonePaysOnceSynced(bolt11: bolt11, amountSats: amountSats) {
            let deadline = ContinuousClock.now + timeout
            while true {
                try await Task.sleep(for: .milliseconds(50))
                guard ContinuousClock.now < deadline, sparkAlonePaysOnceSynced(bolt11: bolt11, amountSats: amountSats) else { break }
            }
            guard try await !mayHaveBeenSent() else { return false }
        }
        // Asked after the read, so it counts what is known now.
        return sparkAlonePays(bolt11: bolt11, amountSats: amountSats)
    }
}
