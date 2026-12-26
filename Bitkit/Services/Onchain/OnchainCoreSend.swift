import BitkitCore
import Foundation

/// Sending through one open bitkit-core wallet: what the send journal and the boost need from it.
///
/// It decides in one place when "nothing was sent" may be said. Everything else it reports is "sent" or "not known".
struct OnchainCoreSend: Sendable {
    let wallet: any OnchainWalletHandle
    /// Whether `wallet` is still the wallet the service has open.
    let isOpen: @Sendable () async -> Bool
    /// A new address of the wallet, handed out as the service hands out every address.
    let ownAddress: @Sendable () async throws -> String
    /// The inputs and outputs the event pump stored for a transaction, nil when it stored none.
    let storedDetails: @Sendable (_ txid: String) async -> BitkitCore.TransactionDetails?

    // MARK: - Prepare

    func prepareSend(
        address: String, amountSats: UInt64, satsPerVByte: UInt64, utxos: [OnchainOutpoint]?, deadline: PaykitPreciseInstant?
    ) async throws -> PreparedOnchainSend {
        try PaykitPaymentRequest.checkPaymentDeadline(deadline)
        return try await prepared(
            wallet.preparedSend(
                address: address, amountSats: amountSats, feeRate: OnchainWalletService.feeRate(satsPerVByte: satsPerVByte),
                utxos: utxos?.map(\.core)
            ),
            deadline: deadline
        )
    }

    func prepareSendAll(
        address: String, satsPerVByte: UInt64, utxos: [OnchainOutpoint]?, deadline: PaykitPreciseInstant?
    ) async throws -> PreparedOnchainSend {
        try PaykitPaymentRequest.checkPaymentDeadline(deadline)
        return try await prepared(
            wallet.preparedSendAll(
                address: address, feeRate: OnchainWalletService.feeRate(satsPerVByte: satsPerVByte), utxos: utxos?.map(\.core)
            ),
            deadline: deadline
        )
    }

    /// A transaction that replaces the payment's at another rate. When the wallet tracks one of them, it raises the
    /// newest of those: the replacement spends its coins. When it tracks none (made by ldk-node, restored, or the app
    /// died before the hand-over), it builds the payment again from the original coins, which bitkit-core spends
    /// exactly when they are named. Either way at most one transaction of the payment confirms.
    func prepareRetry(_ attempt: OnchainSendAttempt, satsPerVByte: UInt64, deadline: PaykitPreciseInstant?) async throws -> PreparedOnchainSend {
        try PaykitPaymentRequest.checkPaymentDeadline(deadline)
        let view = try await WalletView(wallet)
        let rate = OnchainWalletService.feeRate(satsPerVByte: satsPerVByte)
        if let tracked = view.candidates(of: attempt.orderedCandidates).last(where: { view.row($0) != nil || view.transaction($0) != nil }) {
            return try await prepared(wallet.preparedBump(txid: tracked, feeRate: rate), deadline: deadline)
        }
        guard let inputs = attempt.recoveryContext?.inputs, !inputs.isEmpty else { throw OnchainSendAttemptError.retryUnavailable }
        return try await prepared(
            wallet.preparedSend(address: attempt.address, amountSats: attempt.amountSats, feeRate: rate, utxos: inputs.map(\.core)),
            deadline: deadline
        )
    }

    /// A send of the original coins, and of no other, to a new address of this wallet. Every transaction of the
    /// payment spends those coins, so none can confirm once this one does. It pays more than each of them, so it
    /// replaces one a server still holds.
    ///
    /// When the coins cost more than they hold at the first rate, the lowest rate that still replaces is tried. When
    /// bitkit-core refuses that too, its `UneconomicalOutputs` is thrown and the attempt waits.
    func prepareCancel(_ attempt: OnchainSendAttempt) async throws -> PreparedOnchainSend {
        guard let recovery = attempt.recoveryContext, !recovery.inputs.isEmpty else { throw OnchainSendAttemptError.retryUnavailable }
        let lowestRate = UInt64(max(recovery.satsPerVbyte, recovery.candidateFeeRates?.values.max() ?? 0)) + 1
        let candidateFee = OnchainSendAttemptService.highestCandidateFee(attempt)
        let address = try await ownAddress()
        var rate = lowestRate + 1
        var lowered = false
        for _ in 0 ..< 5 {
            let built: any PreparedOnchainSendProtocol
            do {
                built = try await wallet.preparedSendAll(
                    address: address, feeRate: OnchainWalletService.feeRate(satsPerVByte: rate), utxos: recovery.inputs.map(\.core)
                )
            } catch where !lowered && rate > lowestRate && OnchainError.of(error)?.kind == .coinsNotWorthFee {
                lowered = true
                rate = lowestRate
                continue
            }
            let release = prepared(built, deadline: nil)
            if OnchainSendAttemptService.releaseOutbids(release, attempt) {
                return release
            }
            await release.release()
            guard let fee = release.miningFeeSats, fee > 0 else { break }
            // The same transaction at the rate whose fee is just above the best-paying candidate's
            rate = max(rate + 1, (candidateFee + 1) * rate / fee + 1)
        }
        throw OnchainSendAttemptError.retryConstruction
    }

    // MARK: - Boost

    func bumpFeeByRbf(txid: String, satsPerVByte: UInt64) async throws -> OnchainSendOutcome {
        try await broadcastOnce(wallet.preparedBump(txid: txid, feeRate: OnchainWalletService.feeRate(satsPerVByte: satsPerVByte)))
    }

    func accelerateByCpfp(txid: String, satsPerVByte: UInt64, destination: String?) async throws -> OnchainSendOutcome {
        try await broadcastOnce(wallet.preparedChild(
            txid: txid, feeRate: OnchainWalletService.feeRate(satsPerVByte: satsPerVByte), destinationAddress: destination
        ))
    }

    /// A boost has no journal: after an error that does not say "nothing was sent" the transaction may be out, and it
    /// is reported as unknown with its ID. The wallet's events show it when it is.
    private func broadcastOnce(_ built: any PreparedOnchainSendProtocol) async throws -> OnchainSendOutcome {
        let boost = prepared(built, deadline: nil)
        do {
            return try await boost.broadcast()
        } catch let notSent as PreparedOnchainSendNotSubmitted {
            await boost.release()
            throw notSent
        } catch {
            Logger.warn("Boost \(boost.txid) has no known outcome: \(error)", context: "OnchainCoreSend")
            return .unknown(txid: boost.txid)
        }
    }

    // MARK: - Broadcast

    private func prepared(_ built: any PreparedOnchainSendProtocol, deadline: PaykitPreciseInstant?) -> PreparedOnchainSend {
        let txid = built.txid()
        let once = OnchainBroadcastOnce()
        return PreparedOnchainSend(
            txid: txid,
            inputs: built.inputs().map(OnchainOutpoint.init(core:)),
            recipientAmountSats: built.recipientAmountSats(),
            miningFeeSats: built.miningFeeSats(),
            broadcast: { try await once.run { try await broadcast(built, txid: txid, deadline: deadline) } },
            release: {
                // Dropping the object is not relied on: the coins are free when this returns.
                do {
                    try await built.cancel()
                } catch {
                    Logger.debug("Prepared send \(txid) was not cancelled: \(error)", context: "OnchainCoreSend")
                }
            }
        )
    }

    /// `PreparedOnchainSendNotSubmitted` is thrown in three cases, and only in these nothing was sent:
    /// - the call did not reach bitkit-core's `broadcast`;
    /// - bitkit-core answers `Rejected`, which it does only for the only copy it ever sent, after taking the
    ///   transaction out of the wallet;
    /// - `broadcast` threw, and a read right after it, on this wallet while it is still the open one, finds neither a
    ///   broadcast record nor a transaction with the ID. bitkit-core writes both in one write before it hands the
    ///   transaction over.
    /// Any other error leaves the outcome unknown. The error's case is never taken as proof: a read is.
    private func broadcast(
        _ built: any PreparedOnchainSendProtocol, txid: String, deadline: PaykitPreciseInstant?
    ) async throws -> OnchainSendOutcome {
        do {
            guard await isOpen() else { throw OnchainWalletNotOpen() }
            try PaykitPaymentRequest.checkPaymentDeadline(deadline)
        } catch {
            throw PreparedOnchainSendNotSubmitted(underlying: error)
        }
        let result: OnchainSendResult
        do {
            result = try await built.broadcast()
        } catch {
            // Another call on the object is still at work: its outcome is not this call's to tell.
            if case OnchainWalletError.PreparedSendAlreadyBroadcast = error {
                throw error
            }
            guard await isOpen(), await walletKnowsNothing(of: txid) else { throw error }
            throw PreparedOnchainSendNotSubmitted(underlying: error)
        }
        switch result {
        case let .accepted(txid, _):
            return .accepted(txid: txid)
        case let .unknown(txid, _):
            return .unknown(txid: txid)
        case let .rejected(_, reason):
            throw PreparedOnchainSendNotSubmitted(underlying: OnchainError(.refused(reason: String(describing: reason))))
        }
    }

    private func walletKnowsNothing(of txid: String) async -> Bool {
        guard let view = try? await WalletView(wallet) else { return false }
        return view.row(txid) == nil && view.transaction(txid) == nil
    }

    // MARK: - Status

    /// What the wallet knows of a payment's transactions.
    ///
    /// One transaction is the payment when its record says a server took it, when the wallet lists it without a
    /// record (seen at the server or in a block), or when it is confirmed. Of several only a confirmed one is: an
    /// earlier one can still be at the server after its replacement was handed over.
    func broadcastStatus(txids: [String]) async throws -> OnchainBroadcastStatus {
        let view = try await WalletView(wallet)
        let candidates = view.candidates(of: txids)
        guard !candidates.isEmpty else { return .unlisted }
        func accepted(_ txid: String) -> OnchainBroadcastStatus {
            .accepted(txid: txid, feeSats: view.transaction(txid)?.feeSats ?? view.row(txid)?.feeSats)
        }
        if let confirmed = candidates.first(where: { view.transaction($0)?.isConfirmed == true }) {
            return accepted(confirmed)
        }
        if candidates.count == 1, let only = candidates.first {
            let row = view.row(only)
            if row?.state == .accepted || (row == nil && view.transaction(only) != nil) {
                return accepted(only)
            }
        }
        if candidates.contains(where: { view.row($0)?.state == .unknown }) {
            return .unknown
        }
        if candidates.count > 1, candidates.contains(where: { view.row($0)?.state == .accepted || view.transaction($0) != nil }) {
            return .unknown
        }
        return candidates.allSatisfy { view.row($0)?.state == .dropped } ? .dropped : .unlisted
    }

    /// Whether no transaction of the payment can still be at the server, read after a sync the caller made. One with
    /// a record must be `Dropped`. One without a record must not be listed; for it the transactions its coins came
    /// from must be listed, which shows that the wallet's view covers those coins.
    func candidatesNeverReachedNetwork(_ attempt: OnchainSendAttempt) async throws -> Bool {
        guard let inputs = attempt.recoveryContext?.inputs, !inputs.isEmpty else { return false }
        let view = try await WalletView(wallet)
        var hasUntracked = false
        for txid in view.candidates(of: attempt.orderedCandidates) {
            if let row = view.row(txid) {
                guard row.state == .dropped else { return false }
            } else {
                guard view.transaction(txid) == nil else { return false }
                hasUntracked = true
            }
        }
        return !hasUntracked || inputs.allSatisfy { view.transaction($0.txid) != nil }
    }

    /// A confirmed transaction that spends one of `coins` and is none of `candidates`, with its outputs.
    ///
    /// bitkit-core's list has neither inputs nor outputs; they come from the details the event pump stored. A
    /// transaction without stored details is skipped, so nothing is concluded from it.
    func confirmedSpender(of coins: [OnchainOutpoint], notIn candidates: Set<String>) async throws -> OnchainSpender? {
        guard !coins.isEmpty else { return nil }
        // A coin that a confirmed transaction spent is never spendable, so a wallet that still has every coin is not
        // read further. A coin that is missing proves nothing by itself.
        let spendable = try await Set(wallet.listSpendableOutputs().map { OnchainUtxo(core: $0).outpoint })
        guard coins.contains(where: { !spendable.contains($0) }) else { return nil }
        let wanted = Set(coins)
        let confirmed = try await wallet.listTransactions()
            .filter { $0.isConfirmed && !candidates.contains($0.txid.lowercased()) }
            .sorted { ($0.confirmationHeight ?? 0) > ($1.confirmationHeight ?? 0) }
        for transaction in confirmed {
            guard let details = await storedDetails(transaction.txid),
                  details.inputs.contains(where: { wanted.contains(OnchainOutpoint(txid: $0.txid, vout: $0.vout)) })
            else { continue }
            guard !details.outputs.isEmpty, details.outputs.allSatisfy({ $0.value >= 0 }) else { return nil }
            return OnchainSpender(
                txid: transaction.txid, feeSats: transaction.feeSats,
                outputs: details.outputs.map { .init(address: $0.scriptpubkeyAddress, sats: UInt64($0.value)) }
            )
        }
        return nil
    }

    /// The children among the wallet's broadcast records with the transactions their inputs spend, for the link from
    /// a boosted transaction to its child. A child without stored details is left for a later call.
    func cpfpChildren() async throws -> [(child: String, parents: Set<String>)] {
        var children: [(child: String, parents: Set<String>)] = []
        for row in try await wallet.listPendingBroadcasts() where row.kind == .cpfp {
            guard let details = await storedDetails(row.txid) else { continue }
            children.append((row.txid, Set(details.inputs.map(\.txid))))
        }
        return children
    }
}

/// One read of the wallet's broadcast records and transactions.
private struct WalletView {
    private let rows: [String: OnchainPendingBroadcast]
    private let transactions: [String: OnchainWalletTransaction]

    init(_ wallet: any OnchainWalletHandle) async throws {
        rows = try await Dictionary(wallet.listPendingBroadcasts().map { ($0.txid.lowercased(), $0) }) { first, _ in first }
        transactions = try await Dictionary(wallet.listTransactions().map { ($0.txid.lowercased(), $0) }) { first, _ in first }
    }

    func row(_ txid: String) -> OnchainPendingBroadcast? {
        rows[txid.lowercased()]
    }

    func transaction(_ txid: String) -> OnchainWalletTransaction? {
        transactions[txid.lowercased()]
    }

    /// `txids` in their order, then every record that replaces one of them: a replacement the journal did not get to
    /// store is a transaction of the same payment.
    func candidates(of txids: [String]) -> [String] {
        var candidates: [String] = []
        for txid in txids.map({ $0.lowercased() }) where !candidates.contains(txid) {
            candidates.append(txid)
        }
        var grew = true
        while grew {
            grew = false
            for row in rows.values.sorted(by: { $0.createdAt < $1.createdAt }) {
                guard let replaced = row.replacesTxid?.lowercased(), candidates.contains(replaced),
                      !candidates.contains(row.txid.lowercased())
                else { continue }
                candidates.append(row.txid.lowercased())
                grew = true
            }
        }
        return candidates
    }
}
