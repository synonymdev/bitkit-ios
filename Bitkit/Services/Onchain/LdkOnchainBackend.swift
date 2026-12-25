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

    func sendAllFee(address: String, satsPerVByte: UInt64) async throws -> UInt64 {
        try await lightning.estimateSendAllFee(address: address, satsPerVByte: Self.ldkFeeRate(satsPerVByte))
    }

    func cpfpFeeRate(parentTxid: String, urgent: Bool) async throws -> UInt64 {
        try await lightning.calculateCpfpFeeRate(parentTxid: parentTxid, urgent: urgent).toSatPerVbCeil()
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

extension LdkOnchainBackend: OnchainSending {
    var currentWalletIndex: Int {
        lightning.currentWalletIndex
    }

    var onchainDispatchNode: AnyObject? {
        lightning.onchainDispatchNode
    }

    func spendableOnchainInputs() async throws -> Set<OnchainOutpoint>? {
        try await lightning.spendableOnchainInputs()
    }

    func beforeOnchainNodeStops(_ action: @escaping () async -> Void) {
        lightning.beforeOnchainNodeStops(action)
    }

    func prepareOnchainSend(
        address: String, sats: UInt64, satsPerVbyte: UInt32,
        utxosToSpend: [OnchainOutpoint]?, isMaxAmount: Bool,
        expectedWalletIndex: Int, expectedNode: AnyObject?, paymentDeadline: PaykitPreciseInstant?
    ) async throws -> PreparedOnchainSend {
        try await lightning.prepareOnchainSend(
            address: address, sats: sats, satsPerVbyte: satsPerVbyte,
            utxosToSpend: utxosToSpend, isMaxAmount: isMaxAmount,
            expectedWalletIndex: expectedWalletIndex, expectedNode: expectedNode, paymentDeadline: paymentDeadline
        )
    }
}

extension LdkOnchainBackend: OnchainReleasing {
    func onchainCandidatesNeverReachedNetwork(_ attempt: OnchainSendAttempt) async throws -> Bool {
        try await lightning.onchainCandidatesNeverReachedNetwork(attempt)
    }

    func walletKnowsTransaction(_ txid: String) async -> Bool {
        await lightning.walletKnowsTransaction(txid)
    }

    func originalCoinSpentElsewhere(_ attempt: OnchainSendAttempt) async throws -> Bool {
        try await lightning.originalCoinSpentElsewhere(attempt)
    }

    func prepareRelease(_ attempt: OnchainSendAttempt) async throws -> PreparedOnchainSend {
        try await lightning.prepareRelease(attempt)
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
