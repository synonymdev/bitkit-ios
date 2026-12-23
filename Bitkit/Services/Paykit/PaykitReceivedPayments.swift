import Foundation
import LDKNode

/// When the money for a sent request arrived, read from this wallet's own payments. A request's invoice and address
/// belong to it alone, so it was paid whoever paid it: another wallet or an exchange sends no Paykit proof.
struct PaykitReceivedPayments: Sendable {
    /// In Unix milliseconds, nil while the full amount isn't confirmed or settled. Throws when the wallet can't say.
    var paidAt: @Sendable (PaykitSentRequest) async throws -> UInt64?

    static let live = PaykitReceivedPayments(rails: PaykitLivePaymentRails(onchainReads: .keepingOutputs(.live(.shared))))

    init(paidAt: @escaping @Sendable (PaykitSentRequest) async throws -> UInt64?) {
        self.paidAt = paidAt
    }

    init(rails: PaykitPaymentRails) {
        self.init { order in
            // Only one that takes bitcoin: every request names the same USDT address, so a payment there doesn't say which
            // one it was for.
            guard order.sats > 0 else { return nil }
            // As Paykit, a late payment doesn't pay a request at its fixed rate.
            func inTime(_ atMs: UInt64?) -> UInt64? {
                atMs.flatMap { order.isPastDeadline($0) ? nil : $0 }
            }
            var unanswered: Error?
            do {
                if let hash = order.paymentHash, let at = try await inTime(rails.receivedLightning(paymentHash: hash, msats: order.sats * 1000)) {
                    return at
                }
            } catch {
                unanswered = error
            }
            if let address = order.address, let payment = try await rails.receivedOnchain(address: address, sats: order.sats) {
                return inTime(payment.confirmedAtMs)
            }
            if let unanswered {
                throw unanswered
            }
            return nil
        }
    }
}

private extension PaykitOnchainReads {
    /// Reads a transaction's outputs once: only confirmed ones are read, and theirs never change.
    static func keepingOutputs(_ reads: PaykitOnchainReads) -> PaykitOnchainReads {
        let kept = KeptOutputs()
        return PaykitOnchainReads(payments: reads.payments, outputs: { await kept.outputs(of: $0, read: reads.outputs) })
    }

    actor KeptOutputs {
        private var byTxid: [String: [LDKNode.TxOutput]] = [:]

        func outputs(of txid: String, read: @Sendable (String) async -> [LDKNode.TxOutput]?) async -> [LDKNode.TxOutput]? {
            if let kept = byTxid[txid] {
                return kept
            }
            let outputs = await read(txid)
            byTxid[txid] = outputs
            return outputs
        }
    }
}
