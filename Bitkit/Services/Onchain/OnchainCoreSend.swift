import BitkitCore
import Foundation

/// Sending through one open bitkit-core wallet: what the send journal and the boost need from it.
///
/// It decides in one place when "nothing was sent" may be said. Everything else it reports is "sent" or "not known".
struct OnchainCoreSend: Sendable {
    let wallet: any OnchainWalletHandle
    /// Whether `wallet` is still the wallet the service has open.
    let isOpen: @Sendable () async -> Bool
    /// An address of the wallet for the cancel of one attempt, the same one at every call.
    let cancelAddress: @Sendable (_ attempt: OnchainSendAttempt) async throws -> String
    /// The inputs and outputs the event pump stored for a transaction, nil when it stored none.
    let storedDetails: @Sendable (_ txid: String) async -> BitkitCore.TransactionDetails?
    /// What earlier searches for a confirmed spender already read.
    let spenderMemory: OnchainSpenderMemory
    /// Asks for a sync, without waiting for it.
    let requestSync: @Sendable () -> Void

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
    ///
    /// At its own rate a dropped one is handed over again as it is, and nothing is built: bitkit-core counts it when
    /// it asks what a replacement pays, and a payment of everything has no coin left to pay more with.
    func prepareRetry(_ attempt: OnchainSendAttempt, satsPerVByte: UInt64, deadline: PaykitPreciseInstant?) async throws -> PreparedOnchainSend {
        try PaykitPaymentRequest.checkPaymentDeadline(deadline)
        let view = try await WalletView(wallet)
        let rate = OnchainWalletService.feeRate(satsPerVByte: satsPerVByte)
        if let tracked = view.candidates(of: attempt.orderedCandidates).last(where: { view.row($0) != nil || view.transaction($0) != nil }) {
            if let row = view.row(tracked), row.state == .dropped, let recovery = attempt.recoveryContext,
               let ownRate = recovery.feeRate(for: tracked).map({ UInt64($0) }), satsPerVByte <= ownRate
            {
                guard satsPerVByte == ownRate else { throw OnchainSendAttemptError.retryFeeTooLow(minSatsPerVByte: ownRate) }
                let once = OnchainBroadcastOnce()
                return PreparedOnchainSend(
                    txid: tracked, inputs: recovery.inputs, recipientAmountSats: attempt.amountSats, miningFeeSats: row.feeSats,
                    broadcast: { try await once.run { try await broadcastAgain(tracked, deadline: deadline) } }
                )
            }
            return try await prepared(wallet.preparedBump(txid: tracked, feeRate: rate), deadline: deadline)
        }
        guard let inputs = attempt.recoveryContext?.inputs, !inputs.isEmpty else { throw OnchainSendAttemptError.retryUnavailable }
        return try await prepared(
            wallet.preparedSend(address: attempt.address, amountSats: attempt.amountSats, feeRate: rate, utxos: inputs.map(\.core)),
            deadline: deadline
        )
    }

    /// A send of the original coins, and of no other, to an address of this wallet. It shares a coin with every version of
    /// the payment, those of the journal and those bitkit-core made of them, so none can confirm once this one does. It
    /// pays more than each of them, so it replaces one a server still holds. When it does not share one, or when nothing
    /// tells what a version spends, it is refused: that version could confirm beside it.
    ///
    /// The rate starts just above the payment's highest and follows what bitkit-core answers:
    /// - `ReplacementFeeTooLow` names a rate, since bitkit-core counts every transaction it handed out on these coins
    ///   and is not in a block, a dropped one and an earlier cancel too. The cancel is built again at that rate, as
    ///   named, in sat/kwu.
    /// - A fee that is not above the best-paying transaction of the payment: again at the rate that makes it so.
    /// - `UneconomicalOutputs`: once at the lowest rate that may still replace. When a rate at or above one that was
    ///   refused this way is needed, that error is thrown and the attempt waits; the two answers are never followed
    ///   in turns.
    func prepareCancel(_ attempt: OnchainSendAttempt) async throws -> PreparedOnchainSend {
        guard let recovery = attempt.recoveryContext, !recovery.inputs.isEmpty else { throw OnchainSendAttemptError.retryUnavailable }
        let view = try await WalletView(wallet)
        let versions = view.candidates(of: attempt.orderedCandidates)
        var spentByVersions: [Set<OnchainOutpoint>] = []
        for version in versions {
            guard let spent = await inputs(of: version, in: attempt) else { throw OnchainSendAbandonError.mayStillConfirm }
            spentByVersions.append(spent)
        }
        let highestRate = UInt64(max(recovery.satsPerVbyte, recovery.candidateFeeRates?.values.max() ?? 0))
        let candidateFee = max(OnchainSendAttemptService.highestCandidateFee(attempt), versions.compactMap { view.fee(of: $0) }.max() ?? 0)
        let address = try await cancelAddress(attempt)
        // The lowest rate that may be asked, raised when bitkit-core names one
        var floor = OnchainWalletService.feeRate(satsPerVByte: highestRate + 1).satPerKwu
        var rate = OnchainWalletService.feeRate(satsPerVByte: highestRate + 2).satPerKwu
        var notWorthAt: (rate: UInt64, error: any Error)?
        for _ in 0 ..< Self.cancelRounds {
            if let notWorthAt, rate >= notWorthAt.rate {
                throw notWorthAt.error
            }
            let built: any PreparedOnchainSendProtocol
            do {
                built = try await wallet.preparedSendAll(
                    address: address, feeRate: OnchainFeeRate(satPerKwu: rate), utxos: recovery.inputs.map(\.core)
                )
            } catch {
                switch OnchainError.of(error)?.kind {
                case let .replacementFeeTooLow(_, named) where named > rate, let .feeRateTooLow(_, named) where named > rate:
                    floor = max(floor, named)
                    rate = named
                case .coinsNotWorthFee where rate > floor:
                    notWorthAt = (rate, error)
                    rate = floor
                default:
                    throw error
                }
                continue
            }
            let release = prepared(built, deadline: nil)
            let spendsOnlyOriginals = OnchainSendAttempt.coins(release.inputs).isSubset(of: attempt.originalCoins)
            let conflicts = attempt.conflicts(release.inputs, withEvery: spentByVersions)
            if spendsOnlyOriginals, conflicts, let fee = release.miningFeeSats, fee > candidateFee {
                return release
            }
            await release.release()
            guard spendsOnlyOriginals, let fee = release.miningFeeSats, fee > 0 else { break }
            // A higher rate only leaves out more coins
            guard conflicts else { throw OnchainSendAbandonError.mayStillConfirm }
            // The same transaction at the rate whose fee is just above the best-paying candidate's
            let (scaled, overflow) = (candidateFee + 1).multipliedReportingOverflow(by: rate)
            guard !overflow else { break }
            rate = max(rate + 1, scaled / fee + 1)
            floor = max(floor, rate)
        }
        throw OnchainSendAttemptError.retryConstruction
    }

    /// What the version `txid` spends, nil when neither the journal nor the wallet tells it.
    private func inputs(of txid: String, in attempt: OnchainSendAttempt) async -> Set<OnchainOutpoint>? {
        await attempt.inputs(of: txid, stored: storedInputs(txid))
    }

    private func storedInputs(_ txid: String) async -> [OnchainOutpoint]? {
        await storedDetails(txid)?.inputs.map { OnchainOutpoint(txid: $0.txid, vout: $0.vout) }
    }

    /// How often a cancel is built before it gives up. Each round follows one answer of bitkit-core.
    static let cancelRounds = 8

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
            Logger.warn("A boost has no known outcome: \(OnchainWalletService.redacted(error))", context: "OnchainCoreSend")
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
    /// - `broadcast` threw, and a read right after it, on this wallet while it is the open one before and after the
    ///   read, finds neither a broadcast record nor a transaction with the ID. bitkit-core writes both in one write before it hands the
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
            // Asked again after the read: the wallet may have been closed or replaced since
            guard await isOpen(), await walletKnowsNothing(of: txid), await isOpen() else { throw error }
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

    // MARK: - Rebroadcast

    func pendingBroadcasts() async throws -> [OnchainBroadcastEntry] {
        try await wallet.listPendingBroadcasts().map(OnchainBroadcastEntry.init(core:))
    }

    func rebroadcast(txid: String) async throws -> OnchainRebroadcastOutcome {
        defer { requestSync() }
        switch try await wallet.rebroadcastTransaction(txid: txid) {
        case .accepted: return .accepted
        case .unknown: return .unknown
        case let .refused(_, reason): return .refused(reason: String(describing: reason))
        }
    }

    /// Hands the dropped version `txid` of a payment over again.
    ///
    /// `PreparedOnchainSendNotSubmitted` means that this call handed nothing over, and says nothing about the earlier
    /// times: bitkit-core marks the entry `Unknown` before it hands the transaction over, so an entry that a read still
    /// finds `Dropped` after an error is as it was. A refusal is no such case: another node may have the transaction.
    func broadcastAgain(_ txid: String, deadline: PaykitPreciseInstant?) async throws -> OnchainSendOutcome {
        do {
            guard await isOpen() else { throw OnchainWalletNotOpen() }
            // A sync may have found it again while the retry was approved
            guard try await isDropped(txid) else {
                requestSync()
                throw OnchainSendAttemptError.retryUnavailable
            }
            try PaykitPaymentRequest.checkPaymentDeadline(deadline)
        } catch {
            throw PreparedOnchainSendNotSubmitted(underlying: error)
        }
        let outcome: OnchainRebroadcastOutcome
        do {
            outcome = try await rebroadcast(txid: txid)
        } catch {
            guard await isOpen(), await (try? isDropped(txid)) == true, await isOpen() else { throw error }
            throw PreparedOnchainSendNotSubmitted(underlying: error)
        }
        switch outcome {
        case .accepted: return .accepted(txid: txid)
        case .unknown: return .unknown(txid: txid)
        case let .refused(reason): throw OnchainSendAttemptError.retryRefused(reason: reason)
        }
    }

    private func isDropped(_ txid: String) async throws -> Bool {
        try await WalletView(wallet).row(txid)?.state == .dropped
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
    /// from must be listed, which shows that the wallet's view covers those coins. Throws
    /// when the wallet was closed or replaced during the read: the coins are given back on this answer.
    func candidatesNeverReachedNetwork(_ attempt: OnchainSendAttempt) async throws -> Bool {
        guard let inputs = attempt.recoveryContext?.inputs, !inputs.isEmpty else { return false }
        let view = try await WalletView(wallet)
        guard await isOpen() else { throw OnchainWalletNotOpen() }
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
    /// transaction without stored details is skipped, so nothing is concluded from it, and it is read again at the
    /// next call. Not read at all: a transaction in a block below the lowest block of the coins' own transactions,
    /// which cannot spend one of them, and one that an earlier call read and found to spend none.
    func confirmedSpender(of coins: [OnchainOutpoint], notIn candidates: Set<String>) async throws -> OnchainSpender? {
        guard !coins.isEmpty else { return nil }
        // A coin that a confirmed transaction spent is never spendable, so a wallet that still has every coin is not
        // read further. A coin that is missing proves nothing by itself.
        let spendable = try await Set(wallet.listSpendableOutputs().map { OnchainUtxo(core: $0).outpoint })
        guard coins.contains(where: { !spendable.contains($0) }) else { return nil }
        let wanted = Set(coins)
        let listed = try await wallet.listTransactions()
        let heights = Dictionary(listed.map { ($0.txid.lowercased(), $0.confirmationHeight) }) { first, _ in first }
        let lowest = OnchainSpenderMemory.lowestSpenderHeight(of: wanted) { heights[$0.lowercased()] ?? nil }
        let unrelated = spenderMemory.unrelated(to: wanted)
        let confirmed = listed
            .filter {
                $0.isConfirmed && !candidates.contains($0.txid.lowercased()) && !unrelated.contains($0.txid.lowercased()) &&
                    ($0.confirmationHeight ?? .max) >= lowest
            }
            .sorted { ($0.confirmationHeight ?? 0) > ($1.confirmationHeight ?? 0) }
        var read: [String] = []
        defer { spenderMemory.add(read, unrelatedTo: wanted) }
        for transaction in confirmed {
            guard let details = await storedDetails(transaction.txid) else { continue }
            guard details.inputs.contains(where: { wanted.contains(OnchainOutpoint(txid: $0.txid, vout: $0.vout)) }) else {
                read.append(transaction.txid)
                continue
            }
            guard !details.outputs.isEmpty, details.outputs.allSatisfy({ $0.value >= 0 }) else { return nil }
            return OnchainSpender(
                txid: transaction.txid, feeSats: transaction.feeSats,
                outputs: details.outputs.map { .init(address: $0.scriptpubkeyAddress, sats: UInt64($0.value)) }
            )
        }
        return nil
    }

    /// The children among the wallet's broadcast records with the transactions their inputs spend, for the link from
    /// a boosted transaction to its child. A child without stored details is left for a later call, and one
    /// that the network dropped boosts nothing any more.
    func cpfpChildren() async throws -> [(child: String, parents: Set<String>, isDropped: Bool)] {
        var children: [(child: String, parents: Set<String>, isDropped: Bool)] = []
        for row in try await wallet.listPendingBroadcasts() where row.kind == .cpfp {
            guard let details = await storedDetails(row.txid) else { continue }
            // bitkit-core builds a child from the outputs of its one parent and nothing else. A child whose inputs
            // name several transactions is not one it built that way, and is linked to none of them.
            let parents = Set(details.inputs.map { $0.txid.lowercased() })
            guard parents.count == 1 else { continue }
            children.append((row.txid, parents, row.state == .dropped))
        }
        return children
    }
}

extension OnchainBroadcastEntry {
    init(core row: OnchainPendingBroadcast) {
        let state: State = switch row.state {
        case .unknown: .unknown
        case .accepted: .accepted
        case .dropped: .dropped
        }
        let kind: Kind = switch row.kind {
        case .send: .send
        case .sendAll: .sendAll
        case .feeBump: .feeBump
        case .cpfp: .cpfp
        }
        self.init(
            txid: row.txid.lowercased(), state: state, kind: kind, feeSats: row.feeSats, replacesTxid: row.replacesTxid?.lowercased(),
            createdAt: row.createdAt
        )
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

    func fee(of txid: String) -> UInt64? {
        row(txid)?.feeSats ?? transaction(txid)?.feeSats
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
