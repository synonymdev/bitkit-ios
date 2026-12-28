import Foundation
import LDKNode

/// The on-chain wallet inside ldk-node. Every call forwards to `LightningService`, which keeps its queueing and its
/// waiting for wallet syncs, and converts between the app's types and ldk-node's.
final class LdkOnchainBackend: OnchainBackend, @unchecked Sendable {
    static let shared = LdkOnchainBackend(lightning: .shared)

    private let lightning: LightningService

    init(lightning: LightningService) {
        self.lightning = lightning
    }

    func balance(account: OnchainAccount) async throws -> OnchainBalance {
        let balance = try await lightning.getBalanceForAddressType(Self.mainAccountType(account))
        return OnchainBalance(totalSats: balance.totalSats, spendableSats: balance.spendableSats)
    }

    func addressBalanceSats(address: String) async throws -> UInt64 {
        try await lightning.getAddressBalance(address: address)
    }

    func newAddress(account: OnchainAccount?) async throws -> OnchainAddress {
        guard let account else {
            let info = try await lightning.newAddressInfo()
            return OnchainAddress(address: info.address, index: info.index, keychain: .receive)
        }
        return try await newAddress(account: account, isCurrent: { true })
    }

    /// `isCurrent` is read on the LDK queue right before the address is revealed; a stale request throws
    /// `CancellationError` there instead of using up an address.
    func newAddress(account: OnchainAccount, isCurrent: @escaping @Sendable () -> Bool) async throws -> OnchainAddress {
        let info = try await lightning.newAddressInfoForType(Self.mainAccountType(account), isCurrent: isCurrent)
        return OnchainAddress(address: info.address, index: info.index, keychain: .receive)
    }

    func addressAt(account: OnchainAccount, keychain: OnchainKeychain, index: UInt32) async throws -> OnchainAddress {
        let info = try await lightning.addressInfoForType(Self.mainAccountType(account), keychain: keychain.ldk, atIndex: index)
        return OnchainAddress(address: info.address, index: info.index, keychain: keychain)
    }

    func newContactAddress(account: OnchainAccount, isCurrent: @escaping @Sendable () -> Bool) async throws -> OnchainAddress {
        try await newAddress(account: account, isCurrent: isCurrent)
    }

    func revealReceiveAddresses(account: OnchainAccount, toIndex: UInt32) async throws {
        try await revealReceiveAddresses(account: account, toIndex: toIndex, isCurrent: { true })
    }

    /// `isCurrent` is read on the LDK queue right before the addresses are revealed, as in `newAddress`.
    func revealReceiveAddresses(account: OnchainAccount, toIndex: UInt32, isCurrent: @escaping @Sendable () -> Bool) async throws {
        try await lightning.revealReceiveAddresses(to: toIndex, forType: Self.mainAccountType(account), isCurrent: isCurrent)
    }

    func monitoredAddressTypes() async throws -> [AddressType] {
        lightning.listMonitoredAddressTypes().map(AddressType.init(ldk:))
    }

    func setPrimaryAddressType(_ type: AddressType) async throws {
        try await lightning.setPrimaryAddressType(type.ldk)
    }

    func addMonitoredAddressType(_ type: AddressType) async throws {
        try await lightning.addAddressTypeToMonitor(type.ldk)
    }

    func removeMonitoredAddressType(_ type: AddressType) async throws {
        try await lightning.removeAddressTypeFromMonitor(type.ldk)
    }

    func spendableOutputs() async throws -> [OnchainUtxo] {
        try await lightning.listSpendableOutputs().map(OnchainUtxo.init(ldk:))
    }

    func selectUtxos(
        targetSats: UInt64, satsPerVByte: UInt64, algorithm: OnchainCoinSelection, from: [OnchainOutpoint]?
    ) async throws -> [OnchainUtxo] {
        try await lightning.selectUtxosWithAlgorithm(
            targetAmountSats: targetSats,
            satsPerVbyte: Self.ldkFeeRate(satsPerVByte),
            coinSelectionAlgorythm: algorithm.ldk,
            utxos: from?.map(\.ldkUtxo)
        ).map(OnchainUtxo.init(ldk:))
    }

    func totalFee(address: String, amountSats: UInt64, satsPerVByte: UInt64, utxos: [OnchainOutpoint]?) async throws -> UInt64 {
        try await lightning.calculateTotalFee(
            address: address,
            amountSats: amountSats,
            satsPerVByte: Self.ldkFeeRate(satsPerVByte),
            utxosToSpend: utxos?.map(\.ldkUtxo)
        )
    }

    /// ldk-node names only the fee of a send of everything.
    func quoteSendAll(address: String, satsPerVByte: UInt64, utxos _: [OnchainOutpoint]?) async throws -> OnchainSendAllQuote {
        let fee = try await lightning.estimateSendAllFee(address: address, satsPerVByte: Self.ldkFeeRate(satsPerVByte))
        let spendable = await MainActor.run { lightning.balances?.spendableOnchainBalanceSats } ?? 0
        return OnchainSendAllQuote(feeSats: fee, recipientAmountSats: spendable > fee ? spendable - fee : 0, leftOutInputs: 0, leftOutSats: 0)
    }

    /// ldk-node has rates of its own for a server without an estimate.
    func cpfpFeeRate(parentTxid: String, ownSatsPerVByte _: UInt64?) async throws -> UInt64 {
        try await lightning.calculateCpfpFeeRate(parentTxid: parentTxid, urgent: true).toSatPerVbCeil()
    }

    var replacementsComeAsEvents: Bool {
        false
    }

    /// ldk-node hands the replacement over itself and returns its txid, or throws.
    func bumpFeeByRbf(txid: String, satsPerVByte: UInt64) async throws -> OnchainSendOutcome {
        try await .accepted(txid: lightning.bumpFeeByRbf(txid: txid, satsPerVbyte: Self.ldkFeeRate(satsPerVByte)))
    }

    func accelerateByCpfp(txid: String, satsPerVByte: UInt64, destination: String?) async throws -> OnchainSendOutcome {
        try await .accepted(txid: lightning.accelerateByCpfp(
            txid: txid, satsPerVbyte: Self.ldkFeeRate(satsPerVByte), destinationAddress: destination
        ))
    }

    func sync() async throws {
        try await lightning.sync()
    }

    // MARK: - Conversions

    /// `LightningService` takes fee rates as 32-bit sat/vB and turns them into ldk-node's sat/kwu itself.
    static func ldkFeeRate(_ satsPerVByte: UInt64) throws -> UInt32 {
        guard let rate = UInt32(exactly: satsPerVByte) else {
            throw AppError(message: "Fee rate out of range", debugMessage: "\(satsPerVByte) sat/vB does not fit ldk-node's fee rate")
        }
        return rate
    }

    /// The calls forwarded here address ldk-node's wallet by address type, which is account 0 of that type.
    static func mainAccountType(_ account: OnchainAccount) throws -> LDKNode.AddressType {
        guard account.accountIndex == 0 else {
            throw AppError(message: "Unsupported wallet account", debugMessage: "Account \(account.accountIndex) is not the wallet's own")
        }
        return account.addressType.ldk
    }
}

// MARK: - The send journal's wallet

extension LdkOnchainBackend {
    /// What earlier searches for a confirmed spender already read. A restored or switched wallet has other coins,
    /// and the memory starts again for other coins.
    private static let spenderMemory = OnchainSpenderMemory()

    var currentWalletIndex: Int {
        lightning.currentWalletIndex
    }

    var sendingWallet: AnyObject? {
        lightning.onchainDispatchNode
    }

    func spendableOnchainInputs() async throws -> Set<OnchainOutpoint>? {
        try await LightningService.waitForWalletSync()
        return try await Set(lightning.listSpendableOutputs().map { OnchainOutpoint(ldk: $0.outpoint) })
    }

    func beforeWalletStops(_ action: @escaping () async -> Void) {
        lightning.beforeNodeStop = action
    }

    func prepareSend(
        address: String, amountSats: UInt64, satsPerVByte: UInt64, utxos: [OnchainOutpoint]?, deadline: PaykitPreciseInstant?
    ) async throws -> PreparedOnchainSend {
        try await lightning.prepareOnchainSend(
            address: address, sats: amountSats, satsPerVbyte: Self.ldkFeeRate(satsPerVByte), utxosToSpend: utxos,
            isMaxAmount: false, paymentDeadline: deadline
        )
    }

    /// ldk-node sends everything it can spend and keeps its channel reserve; it takes no list of coins.
    func prepareSendAll(
        address: String, satsPerVByte: UInt64, utxos _: [OnchainOutpoint]?, deadline: PaykitPreciseInstant?
    ) async throws -> PreparedOnchainSend {
        try await lightning.prepareOnchainSend(
            address: address, sats: 0, satsPerVbyte: Self.ldkFeeRate(satsPerVByte), utxosToSpend: nil,
            isMaxAmount: true, paymentDeadline: deadline
        )
    }

    /// The same coins, address and amount at another rate: every version spends the original's coins, so at most one
    /// confirms.
    func prepareRetry(_ attempt: OnchainSendAttempt, satsPerVByte: UInt64, deadline: PaykitPreciseInstant?) async throws -> PreparedOnchainSend {
        guard let inputs = attempt.recoveryContext?.inputs, !inputs.isEmpty else { throw OnchainSendAttemptError.retryUnavailable }
        let prepared = try await lightning.prepareOnchainSend(
            address: attempt.address, sats: attempt.amountSats, satsPerVbyte: Self.ldkFeeRate(satsPerVByte), utxosToSpend: inputs,
            isMaxAmount: false, paymentDeadline: deadline
        )
        guard Set(prepared.inputs) == Set(inputs), prepared.inputs.count == inputs.count else {
            await prepared.release()
            throw OnchainSendAttemptError.retryConstruction
        }
        return prepared
    }

    func prepareCancel(_ attempt: OnchainSendAttempt) async throws -> PreparedOnchainSend {
        try await lightning.prepareRelease(attempt)
    }

    func broadcastStatus(txids: [String]) async throws -> OnchainBroadcastStatus {
        try await lightning.onchainBroadcastStatus(txids: txids)
    }

    func candidatesNeverReachedNetwork(_ attempt: OnchainSendAttempt) async throws -> Bool {
        try await lightning.onchainCandidatesNeverReachedNetwork(attempt, syncTimeout: .seconds(30))
    }

    func confirmedSpender(of coins: [OnchainOutpoint], notIn candidates: Set<String>) async throws -> OnchainSpender? {
        try await lightning.confirmedOnchainSpender(of: coins, notIn: candidates, memory: Self.spenderMemory)
    }
}

/// ldk-node's side of the send journal.
extension LightningService {
    func prepareOnchainSend(
        address: String, sats: UInt64, satsPerVbyte: UInt32,
        utxosToSpend: [OnchainOutpoint]?, isMaxAmount: Bool, paymentDeadline: PaykitPreciseInstant?
    ) async throws -> PreparedOnchainSend {
        guard let node = onchainDispatchNode as? Node else { throw NodeError.NotRunning(message: "Node not set up") }
        let walletIndex = currentWalletIndex
        try await Self.waitForWalletSync()
        let (prepared, txid, inputs, recipientAmountSats, miningFeeSats) = try await ServiceQueue.background(.ldk, wrapErrors: false) {
            guard self.currentWalletIndex == walletIndex, self.onchainDispatchNode === node else {
                throw NodeError.NotRunning(message: "Wallet or node changed before on-chain preparation")
            }
            try PaykitPaymentRequest.checkPaymentDeadline(paymentDeadline)
            let prepared: LDKNode.PreparedOnchainSend = if isMaxAmount {
                try node.onchainPayment().prepareSendAllToAddress(
                    address: address, retainReserves: true,
                    feeRate: .fromSatPerKwu(satKwu: max(UInt64(satsPerVbyte) * 250, 253))
                )
            } else {
                try node.onchainPayment().prepareSendToAddress(
                    address: address, amountSats: sats,
                    feeRate: .fromSatPerKwu(satKwu: max(UInt64(satsPerVbyte) * 250, 253)), utxosToSpend: utxosToSpend?.map(\.ldkUtxo)
                )
            }
            return (prepared, prepared.txid(), prepared.inputs().map(OnchainOutpoint.init(ldk:)),
                    prepared.recipientAmountSats(), prepared.miningFeeSats())
        }
        let once = OnchainBroadcastOnce()
        return PreparedOnchainSend(
            txid: txid, inputs: inputs, recipientAmountSats: recipientAmountSats, miningFeeSats: miningFeeSats,
            broadcast: {
                try await once.run {
                    try await ServiceQueue.background(.ldk, wrapErrors: false) {
                        do {
                            guard self.currentWalletIndex == walletIndex, self.onchainDispatchNode === node else {
                                throw NodeError.NotRunning(message: "Wallet or node changed before on-chain dispatch")
                            }
                            try PaykitPaymentRequest.checkPaymentDeadline(paymentDeadline)
                        } catch {
                            throw PreparedOnchainSendNotSubmitted(underlying: error)
                        }
                        return try OnchainSendOutcome(ldk: prepared.broadcast())
                    }
                }
            }
        )
    }

    /// The release pays a small fixed amount to a new wallet address; the rest of the coins return as change, so the
    /// fee comes out of the whole input value however small the payment was.
    static let releaseAmountSats: UInt64 = 1000

    /// Spends the original's coins back to the wallet at a fee above every candidate's, so the release replaces any
    /// copy of the original a node still holds, and no candidate can confirm once it does.
    func prepareRelease(_ attempt: OnchainSendAttempt) async throws -> PreparedOnchainSend {
        guard attempt.walletId == OnchainSendAttemptService.walletId(index: currentWalletIndex),
              let recovery = attempt.recoveryContext, !recovery.inputs.isEmpty
        else { throw OnchainSendAttemptError.retryUnavailable }
        let original = Set(recovery.inputs)
        let confirmedTxids = await confirmedOnchainTxids()
        let inputSets = try await OnchainSendAttemptService.releaseInputSets(
            spendable: listSpendableOutputs().map(OnchainUtxo.init(ldk:)), original: original, confirmedTxids: confirmedTxids
        )
        guard let originalCount = inputSets.first?.count else { throw OnchainSendAttemptError.retryUnavailable }
        let address = try await newAddress()
        var lastError: Error = OnchainSendAttemptError.retryConstruction
        for utxos in inputSets {
            var feeRate = max(recovery.satsPerVbyte, recovery.candidateFeeRates?.values.max() ?? 0) + 2
            for _ in 0 ..< 4 {
                let prepared: PreparedOnchainSend
                do {
                    prepared = try await prepareOnchainSend(
                        address: address, sats: Self.releaseAmountSats, satsPerVbyte: feeRate, utxosToSpend: utxos.map(\.outpoint),
                        isMaxAmount: false, paymentDeadline: nil
                    )
                } catch {
                    // These coins cannot fund the release at this fee; try the next, larger set.
                    lastError = error
                    break
                }
                // Every spendable original coin must go, so no candidate can still confirm.
                guard Set(utxos.prefix(originalCount).map(\.outpoint)).isSubset(of: prepared.inputs)
                else { throw OnchainSendAttemptError.retryConstruction }
                if OnchainSendAttemptService.releaseOutbids(prepared, attempt) {
                    return prepared
                }
                feeRate *= 2
            }
        }
        throw lastError
    }

    private func confirmedOnchainTxids() async -> Set<String> {
        await Set(listPayments()?.compactMap { payment -> String? in
            guard case let .onchain(txid, .confirmed) = payment.kind else { return nil }
            return txid
        } ?? [])
    }

    /// Syncs the on-chain wallet, then checks that the wallet knows none of the payment's transactions while it still
    /// knows the transactions its coins came from. A candidate that reached the mempool or the chain spends wallet
    /// coins, so a sync adds it to the wallet.
    func onchainCandidatesNeverReachedNetwork(_ attempt: OnchainSendAttempt, syncTimeout: Duration) async throws -> Bool {
        guard attempt.walletId == OnchainSendAttemptService.walletId(index: currentWalletIndex),
              let node = onchainDispatchNode as? Node, let inputs = attempt.recoveryContext?.inputs, !inputs.isEmpty
        else { return false }
        // The requested sync runs after any sync already in flight, one at a time, so its success proves a
        // fresh view. Failing that, an on-chain sync that finishes later than the one read here also counts.
        let previousSync = node.status().latestOnchainWalletSyncTimestamp ?? 0
        let requestedSync = RequestedSyncResult()
        Task {
            if await (try? self.sync()) != nil {
                await requestedSync.markSucceeded()
            }
        }
        let deadline = ContinuousClock.now + syncTimeout
        while true {
            let requestedSyncSucceeded = await requestedSync.succeeded
            if OnchainSendAttemptService.isOnchainSync(
                node.status().latestOnchainWalletSyncTimestamp, after: previousSync, requestedSyncSucceeded: requestedSyncSucceeded
            ) {
                break
            }
            guard ContinuousClock.now < deadline else { throw OnchainSendAbandonError.syncUnavailable }
            try await Task.sleep(for: .milliseconds(500))
        }
        // The timestamp moves before every wallet is synced, so the check waits for the sync to end.
        try await Self.waitForWalletSync()
        return try await ServiceQueue.background(.ldk, wrapErrors: false) {
            guard self.onchainDispatchNode === node,
                  attempt.candidateTxids.allSatisfy({ node.getTransactionDetails(txid: $0) == nil }) else { return false }
            return inputs.allSatisfy { node.getTransactionDetails(txid: $0.txid) != nil }
        }
    }

    /// The node knows a transaction once a sync saw it at the server or in a block. One transaction that the node
    /// knows is the payment; of several only a confirmed one is, since a queued sighting of the original can arrive
    /// after its retry replaced it.
    func onchainBroadcastStatus(txids: [String]) async throws -> OnchainBroadcastStatus {
        guard let node = onchainDispatchNode as? Node, !txids.isEmpty else { return .unlisted }
        let confirmed = await Set(confirmedOnchainTxids().map { $0.lowercased() })
        return try await ServiceQueue.background(.ldk, wrapErrors: false) {
            guard self.onchainDispatchNode === node else { return .unlisted }
            let winner = LdkOnchainBackend.winner(of: txids, confirmed: confirmed) { node.getTransactionDetails(txid: $0) != nil }
            guard let winner, let details = node.getTransactionDetails(txid: winner) else { return .unlisted }
            let fee = try? LdkOnchainBackend.exactFee(details: details, previous: { node.getTransactionDetails(txid: $0) })
            return .accepted(txid: winner, feeSats: fee ?? nil)
        }
    }

    /// Looks through the confirmed on-chain payments for one that spends a coin. Only run when a coin is no longer
    /// spendable, which every spent coin is, so a wallet whose coins are all there reads no transaction. Not read: a
    /// payment in a block below the lowest block of the coins' own transactions, and one an earlier call read and
    /// found to spend none of the coins.
    func confirmedOnchainSpender(
        of coins: [OnchainOutpoint], notIn candidates: Set<String>, memory: OnchainSpenderMemory
    ) async throws -> OnchainSpender? {
        guard let node = onchainDispatchNode as? Node, !coins.isEmpty else { return nil }
        let spendable = try await Set(listSpendableOutputs().map { OnchainOutpoint(ldk: $0.outpoint) })
        guard coins.contains(where: { !spendable.contains($0) }) else { return nil }
        let wanted = Set(coins)
        let heights = await confirmedOnchainHeights()
        let lowest = OnchainSpenderMemory.lowestSpenderHeight(of: wanted) { heights[$0.lowercased()] }
        let confirmed = LdkOnchainBackend.possibleSpenders(
            in: heights, notIn: candidates, unrelated: memory.unrelated(to: wanted), from: lowest
        )
        return try await ServiceQueue.background(.ldk, wrapErrors: false) {
            guard self.onchainDispatchNode === node else { return nil }
            var read: [String] = []
            defer { memory.add(read, unrelatedTo: wanted) }
            for txid in confirmed {
                guard let details = node.getTransactionDetails(txid: txid) else { continue }
                guard details.inputs.contains(where: { wanted.contains(OnchainOutpoint(txid: $0.txid, vout: $0.vout)) }) else {
                    read.append(txid)
                    continue
                }
                guard details.outputs.allSatisfy({ $0.value >= 0 }) else { return nil }
                let fee = try? LdkOnchainBackend.exactFee(details: details, previous: { node.getTransactionDetails(txid: $0) })
                return OnchainSpender(
                    txid: txid, feeSats: fee ?? nil,
                    outputs: details.outputs.map { .init(address: $0.scriptpubkeyAddress, sats: UInt64($0.value)) }
                )
            }
            return nil
        }
    }

    /// The confirmed on-chain payments with the height of their block, by txid in lower case.
    private func confirmedOnchainHeights() async -> [String: UInt32] {
        var heights: [String: UInt32] = [:]
        for payment in await listPayments() ?? [] {
            guard case let .onchain(txid, .confirmed(_, height, _)) = payment.kind else { continue }
            heights[txid.lowercased()] = height
        }
        return heights
    }
}

extension LdkOnchainBackend {
    /// The transaction of `txids` that is the payment: a confirmed one, or the only one once the node knows it. An
    /// unconfirmed one of several is not: a queued sighting of the original can arrive after its retry replaced it.
    /// The node is asked in lower case, as it names its transactions, and the answer is in lower case.
    static func winner(of txids: [String], confirmed: Set<String>, isKnown: (String) -> Bool) -> String? {
        let asked = txids.map { $0.lowercased() }
        return asked.first(where: confirmed.contains) ?? (asked.count == 1 ? asked.first(where: isKnown) : nil)
    }

    /// The confirmed transactions, by height with the IDs in lower case, that can be a spender: none of `candidates`,
    /// none already read and found unrelated, and none in a block below `lowest`. Newest first.
    static func possibleSpenders(
        in heights: [String: UInt32], notIn candidates: Set<String>, unrelated: Set<String>, from lowest: UInt32
    ) -> [String] {
        let excluded = unrelated.union(candidates.map { $0.lowercased() })
        return heights.filter { !excluded.contains($0.key) && $0.value >= lowest }.sorted { $0.value > $1.value }.map(\.key)
    }

    /// Inputs minus outputs, nil when the node does not know a transaction an input came from.
    static func exactFee(details: LDKNode.TransactionDetails,
                         previous: (String) -> LDKNode.TransactionDetails?) throws -> UInt64?
    {
        var inputTotal: UInt64 = 0
        var outputTotal: UInt64 = 0
        guard !details.inputs.isEmpty,
              Set(details.inputs.map { OnchainOutpoint(txid: $0.txid, vout: $0.vout) }).count == details.inputs.count
        else { throw OnchainSendAttemptError.localFollowupNotSaved }
        for input in details.inputs {
            guard let parent = previous(input.txid) else { return nil }
            let outputs = parent.outputs.filter { $0.n == input.vout }
            guard outputs.count == 1, let value = outputs.first?.value, value >= 0,
                  !inputTotal.addingReportingOverflow(UInt64(value)).overflow
            else {
                throw OnchainSendAttemptError.localFollowupNotSaved
            }
            inputTotal += UInt64(value)
        }
        for output in details.outputs {
            guard output.value >= 0, !outputTotal.addingReportingOverflow(UInt64(output.value)).overflow else {
                throw OnchainSendAttemptError.localFollowupNotSaved
            }
            outputTotal += UInt64(output.value)
        }
        guard inputTotal >= outputTotal else { throw OnchainSendAttemptError.localFollowupNotSaved }
        return inputTotal - outputTotal
    }
}

/// Records whether the sync a check requested has succeeded, so the check can stop waiting on it.
private actor RequestedSyncResult {
    private(set) var succeeded = false

    func markSucceeded() {
        succeeded = true
    }
}

// MARK: - ldk-node types

extension OnchainKeychain {
    var ldk: LDKNode.KeychainKind {
        switch self {
        case .receive: .external
        case .change: .internal
        }
    }
}

extension OnchainCoinSelection {
    var ldk: LDKNode.CoinSelectionAlgorithm {
        switch self {
        case .branchAndBound: .branchAndBound
        case .largestFirst: .largestFirst
        case .oldestFirst: .oldestFirst
        case .singleRandomDraw: .singleRandomDraw
        }
    }
}

extension OnchainOutpoint {
    init(ldk outpoint: LDKNode.OutPoint) {
        self.init(txid: outpoint.txid, vout: outpoint.vout)
    }

    /// ldk-node reads only the outpoint of a coin it is told to spend or select from, so the value is left at zero.
    var ldkUtxo: LDKNode.SpendableUtxo {
        SpendableUtxo(outpoint: OutPoint(txid: Txid(txid), vout: vout), valueSats: 0)
    }
}

extension OnchainUtxo {
    init(ldk utxo: LDKNode.SpendableUtxo) {
        self.init(outpoint: OnchainOutpoint(ldk: utxo.outpoint), valueSats: utxo.valueSats)
    }
}

extension OnchainSendOutcome {
    init(ldk result: LDKNode.OnchainSendResult) {
        switch result {
        case let .accepted(txid): self = .accepted(txid: txid)
        case let .rejected(txid, reason): self = .rejected(txid: txid, reason: reason)
        case let .unknown(txid): self = .unknown(txid: txid)
        }
    }
}
