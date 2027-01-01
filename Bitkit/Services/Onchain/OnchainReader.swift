import Foundation

/// What the app reads of the on-chain wallet apart from the calls of `OnchainBackend`: the numbers the wallet's last
/// read left, which screens take without waiting for the wallet, and its balance.
/// `OnchainWallets.reading` is the one place that names where they come from.
protocol OnchainReader: Sendable {
    /// The wallet's total and spendable balance as last shown. Nil before the first.
    @MainActor var lastBalance: OnchainBalance? { get }

    /// The wallet's balance. Nil when it cannot be read now.
    func balance() async -> OnchainBalance?

    /// The height of the block each of `txids` is in, 0 while unconfirmed, from one read of the wallet's list. One the
    /// wallet does not list is left out. Nil when it has no list now.
    func confirmationHeights(txids: [String]) async -> [String: UInt32]?
}
