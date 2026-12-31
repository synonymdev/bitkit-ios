import BitkitCore
import Foundation

/// What the app itself stored of the Lightning payments it sent: the activity rows, whose id is the payment hash, and the
/// list of sends the Lightning node made, which nothing adds to any more. A local read that waits for nothing.
struct StoredLightningPayments {
    enum Status {
        case paid(LightningActivity)
        case pending
        case failed
        case notKnown
    }

    /// What became of a send, by what the app stored and what Spark lists.
    enum Outcome: Equatable {
        case paid(preimage: String?)
        /// It may have gone out: Spark is still sending it, the node sent it, or the rows can't be read.
        case pending
        case failed
        case notKnown
        /// Spark can't list its payments, which may hold it.
        case unavailable
    }

    /// What a new send of an invoice has to respect.
    enum SendCheck {
        case paid(LightningActivity)
        /// It may have gone out, whatever Spark lists of it: the node sent it, or the rows can't be read.
        case pending
        /// Its row is pending. Spark decides when it knows the payment, as a row doesn't say who sent it.
        case pendingRow
        case clear

        var isPendingRow: Bool {
            if case .pendingRow = self {
                true
            } else {
                false
            }
        }
    }

    /// The payment hashes the node sent, as earlier versions kept them.
    static let nodeSendsKey = "ldkAttemptedPaymentHashes"
    /// Set by an earlier version once the list above held every send the node knew.
    static let nodeSendsSeededKey = "ldkAttemptedPaymentHashesSeeded"
    /// When this wallet first started in a version without the node, in seconds since 1970.
    static let firstStartKey = "firstStartWithoutNode"

    let store: UserDefaults
    let activity: (_ id: String) async throws -> Activity?

    /// Without regard to the invoice's expiry, as a payment can settle after it.
    func status(paymentHash: String) async -> Status {
        switch await row(paymentHash: paymentHash) {
        case let .success(row?) where row.status == .succeeded: .paid(row)
        case .failure: .pending
        case _ where isNodeSend(paymentHash: paymentHash): .pending
        case let .success(row): row.map { $0.status == .pending ? .pending : .failed } ?? .notKnown
        }
    }

    func noteStart(at date: Date) {
        guard store.object(forKey: Self.firstStartKey) == nil else { return }
        store.set(Int(date.timeIntervalSince1970), forKey: Self.firstStartKey)
    }

    /// Whether a send made at `date` would be on record here. No backup keeps the node's sends, and the versions before
    /// 3.2 did not list them. A send that is not on record was then not made for certain only when this is true.
    func recordsSends(madeAt date: Date) -> Bool {
        let madeAt = date.timeIntervalSince1970
        if let restoredAt = store.object(forKey: LightningService.sparkRestoredAtKey) as? Int, madeAt < Double(restoredAt) {
            return false
        }
        if store.bool(forKey: Self.nodeSendsSeededKey) {
            return true
        }
        guard let firstStart = store.object(forKey: Self.firstStartKey) as? Int else { return false }
        return madeAt >= Double(firstStart)
    }

    /// The outcome of the send of `paymentHash`, with `sparkPayments` nil while Spark can't list them. A paid row counts
    /// whoever wrote it. A payment Spark lists is judged by that list, not by its row, unless the node sent it as well. A
    /// failed row can be of an earlier try, so it decides only where a later one would be on record.
    func outcome(paymentHash: String, sparkPayments: [ChannelFreeRailPayment]?) async -> Outcome {
        let attempt = sparkPayments.flatMap { ChannelFreeRailPayment.latestOutboundAttempt($0, paymentHash: paymentHash) }
        let isPaidOnSpark = attempt?.status == .succeeded
        let row: LightningActivity?
        switch await self.row(paymentHash: paymentHash) {
        case let .success(stored): row = stored
        case .failure: return isPaidOnSpark ? .paid(preimage: attempt?.preimage) : .pending
        }
        if isPaidOnSpark || row?.status == .succeeded {
            return .paid(preimage: attempt?.preimage ?? row?.preimage)
        }
        if isNodeSend(paymentHash: paymentHash) {
            return .pending
        }
        if let attempt {
            return attempt.status == .pending ? .pending : .failed
        }
        if row?.status == .pending {
            return .pending
        }
        guard sparkPayments != nil else { return .unavailable }
        guard let row, recordsSends(madeAt: Date(timeIntervalSince1970: TimeInterval(row.timestamp))) else { return .notKnown }
        return .failed
    }

    /// Whether the stored rows show that an invoice of this wallet was paid. Rows that can't be read show nothing.
    func isReceived(paymentHash: String) async -> Bool {
        guard case let .lightning(row) = try? await activity(paymentHash.lowercased()) else { return false }
        return row.txType == .received && row.status == .succeeded
    }

    /// A payment that may have gone out holds the invoice only until it expires (`expiresAt`, in seconds since 1970), as
    /// nobody can pay it then.
    func sendCheck(paymentHash: String, expiresAt: Int?, now: Int) async -> SendCheck {
        let row = await row(paymentHash: paymentHash)
        if case let .success(row?) = row, row.status == .succeeded {
            return .paid(row)
        }
        if let expiresAt, expiresAt <= now {
            return .clear
        }
        switch row {
        case .failure: return .pending
        case _ where isNodeSend(paymentHash: paymentHash): return .pending
        case let .success(row): return row?.status == .pending ? .pendingRow : .clear
        }
    }

    private func row(paymentHash: String) async -> Result<LightningActivity?, Error> {
        do {
            guard case let .lightning(row) = try await activity(paymentHash.lowercased()), row.txType == .sent else { return .success(nil) }
            return .success(row)
        } catch {
            Logger.warn("Failed to read the stored payment '\(paymentHash)': \(error)", context: "StoredLightningPayments")
            return .failure(error)
        }
    }

    /// A list that can't be read counts as holding the payment.
    func isNodeSend(paymentHash: String) -> Bool {
        guard let stored = store.object(forKey: Self.nodeSendsKey) else { return false }
        guard let hashes = stored as? [String] else { return true }
        return hashes.contains(paymentHash.lowercased())
    }
}
