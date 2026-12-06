import LDKNode

/// Tracks the on-chain sync passes since the node started: the wallet's own pass and, when the node tracks extra
/// wallets such as Paykit Server accounts, the extra wallets' pass, which ldk-node runs apart.
struct OnchainSyncTracker {
    private var syncedHeights: [SyncType: UInt32] = [:]

    /// The lowest height every on-chain wallet has synced to since the node started, once each has.
    private(set) var allWalletsSyncedHeight: UInt32?

    /// The height of the wallet's own latest pass since the node started.
    var walletSyncedHeight: UInt32? {
        syncedHeights[.onchainWallet]
    }

    static func isOnchain(_ syncType: SyncType) -> Bool {
        syncType == .onchainWallet || syncType == .additionalOnchainWallets
    }

    mutating func record(_ syncType: SyncType, height: UInt32, hasAdditionalWallets: Bool) {
        guard Self.isOnchain(syncType) else { return }
        syncedHeights[syncType] = height
        if !hasAdditionalWallets {
            // Extra wallets added later wait for their own pass, not one from before they were removed.
            syncedHeights[.additionalOnchainWallets] = nil
        }
        let primary = syncedHeights[.onchainWallet]
        let additional = hasAdditionalWallets ? syncedHeights[.additionalOnchainWallets] : primary
        if let primary, let additional {
            allWalletsSyncedHeight = min(primary, additional)
        } else {
            allWalletsSyncedHeight = nil
        }
    }

    mutating func reset() {
        self = OnchainSyncTracker()
    }
}
