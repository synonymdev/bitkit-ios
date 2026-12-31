import Foundation
import LDKNode
import UIKit

// This file must stay out of the notification extension target, see `OnchainWalletService`.

/// What a change of the address types works on, so that a test can stand in for it. See `SettingsViewModel.setMonitoring`.
struct OnchainAddressTypeWork {
    var wallet: () -> any OnchainBackend = { OnchainWallets.sending }
    /// ldk-node, which follows the on-chain wallet: it pays closed channels to its own addresses.
    var node: any OnchainAddressTypeWallet = LdkAddressTypes.shared
    var hasNode: @MainActor () -> Bool = { LightningService.shared.hasNode }
    /// The node pays a closed channel to an address of the type that was selected when the channel was opened, and a restore
    /// does not tell which one that was. True when it has no channel and no money of a closed one on its way.
    var isDoneWithChannels: @MainActor () -> Bool = {
        OnchainAddressTypeWork.isDoneWithChannels(LightningService.shared.channels, LightningService.shared.balances)
    }

    /// The node may have read the setting already and does not take a change yet.
    var isNodeStarting: @MainActor () -> Bool = { LightningService.shared.isStarting }
    /// How long the removal of a type waits for a node that began to start during it.
    var nodeStartLimit: Duration = .seconds(30)
    /// The wallet has found every payment from before this moment, also at the types that were off. See
    /// `OnchainReadiness.isHistoryComplete`.
    var isHistoryComplete: () async throws -> Bool = {
        let facts = try await OnchainWalletService.shared.facts()
        return facts.syncedOnce && facts.completeOnce && !facts.scanOwed && !facts.offTypesLookOwed
    }

    /// What the wallet's own records say its unconfirmed payments spend. Throws when it cannot be read.
    var recordedSpentTypes: (any OnchainBackend) async throws -> OnchainSpentTypes = { wallet in
        let live = OnchainOpenPaymentsEnvironment.live
        return try await OnchainSpentTypes.read(attempt: live.attempt, entries: wallet.pendingBroadcasts, details: live.details)
    }

    /// The same of every unconfirmed payment the wallet lists, whoever sent it: whether a type may be switched off. Reads
    /// the whole list, so it is not for each sync.
    var spentTypes: (any OnchainBackend) async throws -> OnchainSpentTypes = { wallet in
        let live = OnchainOpenPaymentsEnvironment.live
        let service = OnchainWalletService.shared
        return try await OnchainSpentTypes.read(
            listed: service.transactions, areEventsApplied: { try await !service.hasUnappliedEvents() },
            attempt: live.attempt, entries: wallet.pendingBroadcasts, details: live.details
        )
    }

    /// The types that are off and loaded to be looked at, and the end of that look. See `SettingsViewModel.lookAtOffTypes`.
    var offTypesLook: () async throws -> OnchainOffTypesLook? = { try await OnchainWalletService.shared.offTypesLook() }
    var endOffTypesLook: () async throws -> Void = { try await OnchainWalletService.shared.endOffTypesLook() }

    /// Somebody sees a toast now. A sync can end in the background.
    var showsToasts: @MainActor () -> Bool = {
        UIApplication.shared.applicationState == .active && !ToastWindowManager.areToastsDisabled()
    }

    /// Tells the user that a type is looked at again.
    var tellTypeReturned: @MainActor (AddressType) -> Void = { type in
        ToastWindowManager.shared.showToast(Toast(
            type: .info, title: t("settings__adv__addr_type_monitored_updated_title"),
            description: t("settings__adv__addr_type_returned_desc", variables: ["type": type.localizedTitle]),
            accessibilityIdentifier: "AddressTypeReturnedToast"
        ))
    }

    /// The same for the types that the look after an update found in use.
    var tellTypesFound: @MainActor ([AddressType]) -> Void = { types in
        ToastWindowManager.shared.showToast(Toast(
            type: .info, title: t("settings__adv__addr_type_monitored_updated_title"),
            description: t(
                "settings__adv__addr_types_on_look", variables: ["types": types.map(\.localizedTitle).joined(separator: ", ")]
            ),
            accessibilityIdentifier: "AddressTypesOnLookToast"
        ))
    }

    /// Called when a change begins. The answer tells whether the app still has the wallet of that moment.
    var sameWallet: @MainActor () -> @Sendable () -> Bool = { WipeCoordinator.shared.notWipedSinceNow() }

    /// The receive address after the selected type changed.
    var newAddress: (AddressType, @escaping @Sendable () -> Bool) async throws -> String = {
        try await PrivatePaykitAddressReservationStore.shared.nextNonReservedReceiveAddress(addressType: $0, isCurrent: $1)
    }

    /// The contacts and the public profile are given no address of a type that is no longer looked at.
    var refreshContacts: @MainActor (WalletViewModel) async -> Void = {
        await PrivatePaykitService.shared.refreshKnownSavedContactEndpoints(wallet: $0, reason: "address type monitoring changed")
    }

    var refreshPublicAddress: @MainActor (WalletViewModel) async -> Void = { await $0.refreshPublicPaykitAddressIfNeeded() }

    /// The wallet looks for payments to the new type, and hands out no address of it before that.
    var accountAdded: @MainActor () -> Void = { OnchainWalletStarter.shared.accountAdded() }

    /// False also while the node does not tell.
    static func isDoneWithChannels(_ channels: [ChannelDetails]?, _ balances: BalanceDetails?) -> Bool {
        guard let channels, let balances else { return false }
        return channels.isEmpty && balances.lightningBalances.isEmpty && balances.pendingBalancesFromChannelClosures.isEmpty
    }
}

/// How a change of the address types ended.
enum AddressTypeChange {
    case done
    /// Refused or failed, see `SettingsViewModel.lastAddressTypeError`.
    case failed
    /// A wipe began meanwhile. There is nothing to tell the user: the wallet of the change is gone.
    case stopped
}

/// One change of the address types at a time.
struct AddressTypeChangeRunning: Error {}

/// An unconfirmed payment spends coins of the type.
struct AddressTypeInUse: LocalizedError {
    var errorDescription: String? {
        t("settings__adv__addr_type_in_use")
    }
}

/// An unconfirmed payment spends a coin whose type is not known, so it may be of any.
struct AddressTypeUnverified: LocalizedError {
    var errorDescription: String? {
        t("settings__adv__addr_type_unverified")
    }
}

/// The address types cannot change while the Lightning node starts.
struct AddressTypeNodeStarting: LocalizedError {
    var errorDescription: String? {
        t("settings__adv__addr_type_node_starting")
    }
}
