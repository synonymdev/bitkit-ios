import Foundation

/// Represents the calculated balance state including pending transfers
struct BalanceState {
    /// Total on-chain balance in satoshis
    let totalOnchainSats: UInt64

    /// What the on-chain wallet could send at the read `totalOnchainSats` comes from
    let spendableOnchainSats: UInt64

    /// Total Lightning balance in satoshis (excluding pending transfers)
    let totalLightningSats: UInt64

    /// Maximum amount that can be sent via Lightning (outbound capacity)
    let maxSendLightningSats: UInt64

    /// Amount currently being transferred to savings (on-chain)
    let balanceInTransferToSavings: UInt64

    /// Amount currently being transferred to spending (Lightning)
    let balanceInTransferToSpending: UInt64

    /// Whether part of what is in transfer to savings is an emergency exit's
    let countsSparkExit: Bool

    /// `LightningService.lastSparkMove` from before the node's balances were read
    let sparkMove: String?

    /// `LightningService.balancesReadAt` of the node's balances
    let balancesReadAt: ContinuousClock.Instant

    /// Total balance combining on-chain, Lightning, and in-transit funds
    var totalBalanceSats: UInt64 {
        return totalOnchainSats + totalLightningSats + balanceInTransferToSpending + balanceInTransferToSavings
    }

    init(
        totalOnchainSats: UInt64 = 0,
        spendableOnchainSats: UInt64 = 0,
        totalLightningSats: UInt64 = 0,
        maxSendLightningSats: UInt64 = 0,
        balanceInTransferToSavings: UInt64 = 0,
        balanceInTransferToSpending: UInt64 = 0,
        countsSparkExit: Bool = false,
        sparkMove: String? = nil,
        balancesReadAt: ContinuousClock.Instant = .now
    ) {
        self.totalOnchainSats = totalOnchainSats
        self.spendableOnchainSats = spendableOnchainSats
        self.totalLightningSats = totalLightningSats
        self.maxSendLightningSats = maxSendLightningSats
        self.balanceInTransferToSavings = balanceInTransferToSavings
        self.balanceInTransferToSpending = balanceInTransferToSpending
        self.countsSparkExit = countsSparkExit
        self.sparkMove = sparkMove
        self.balancesReadAt = balancesReadAt
    }
}
