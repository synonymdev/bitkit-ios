import Foundation

// This file must stay out of the notification extension target, see `OnchainWalletService`.

/// What a change of the address types works on, so that a test can stand in for it. See `SettingsViewModel.setMonitoring`.
struct OnchainAddressTypeWork {
    var wallet: () -> any OnchainBackend = { OnchainWallets.sending }
    /// ldk-node, which follows the on-chain wallet: it pays closed channels to its own addresses.
    var node: any OnchainAddressTypeWallet = LdkAddressTypes.shared
    var hasNode: @MainActor () -> Bool = { LightningService.shared.hasNode }
    /// The node may have read the setting already and does not take a change yet.
    var isNodeStarting: @MainActor () -> Bool = { LightningService.shared.isStarting }
    /// How long the removal of a type waits for a node that began to start during it.
    var nodeStartLimit: Duration = .seconds(30)
    /// The wallet has found every payment from before this moment. See `OnchainReadiness.isHistoryComplete`.
    var isHistoryComplete: () async throws -> Bool = {
        let facts = try await OnchainWalletService.shared.facts()
        return facts.syncedOnce && facts.completeOnce && !facts.scanOwed && !facts.importOwed
    }

    /// The wallet looks for payments to the new type, and hands out no address of it before that.
    var accountAdded: @MainActor () -> Void = { OnchainWalletStarter.shared.accountAdded() }
}

/// The address types cannot change while the Lightning node starts.
struct AddressTypeNodeStarting: LocalizedError {
    var errorDescription: String? {
        t("settings__adv__addr_type_node_starting")
    }
}
