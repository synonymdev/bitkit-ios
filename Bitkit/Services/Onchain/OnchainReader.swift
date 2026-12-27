import BitkitCore
import Foundation
import LDKNode

/// What the app reads of the on-chain wallet apart from the calls of `OnchainBackend`: the numbers the wallet's last
/// read left, which screens take without waiting for the wallet, and the reading the balance is derived from.
/// `OnchainWallets.reading` is the one place that names where they come from.
protocol OnchainReader: Sendable {
    /// The wallet's total and spendable balance as last read. Nil before the first read.
    @MainActor var lastBalance: OnchainBalance? { get }
    /// When the wallet last synced, in seconds since 1970, as last read. Nil for a wallet that never did.
    @MainActor var lastSyncTime: UInt64? { get }
    /// The lowest height every account of the wallet has synced to since the wallet started, once each has.
    var allAccountsSyncedHeight: UInt32? { get }
    /// The height of the latest sync of the wallet's own accounts since the wallet started.
    var ownAccountsSyncedHeight: UInt32? { get }

    /// What the balance is derived from, as last read. Nil before the first read.
    func balanceReading() async -> OnchainBalanceReading?
    /// A fresh reading together with the wallet's spendable coins, in which the coins are the ones the balances
    /// count. Nil when the wallet cannot be read now.
    func balanceReadingWithOutputs() async -> OnchainBalanceReading?

    /// The transactions the wallet lists, in lower case. Nil when it has no list now.
    func walletTxids() async -> Set<String>?
    /// The height of the block each of `txids` is in, 0 while unconfirmed, from one read of the wallet's list. One the
    /// wallet does not list is left out. Nil when it has no list now.
    func confirmationHeights(txids: [String]) async -> [String: UInt32]?

    /// The inputs and outputs of a transaction of the wallet `walletIndex`, read from the wallet without the network.
    /// Nil when the wallet does not have it or is another wallet's.
    func transactionDetails(txid: String, walletIndex: Int) async -> BitkitCore.TransactionDetails?
}

/// One reading of what the app's balance is derived from. The on-chain numbers are the wallet's; Lightning and the
/// sweeps of closed channels are ldk-node's for as long as it holds channels.
/// Each half can be missing on its own: the node runs without the wallet, and the wallet without the node.
struct OnchainBalanceReading {
    let node: BalanceDetails?
    let onchain: OnchainBalance?
    /// The wallet's spendable coins. Empty in a reading taken without them.
    var outputs: [OnchainUtxo] = []
}
