import Combine
import Foundation

// This file must stay out of the notification extension target, see `OnchainWalletService`.

/// Connects the bitkit-core wallet with the app: the screens read what the starter knows and ask it for things, and the
/// wallet's events and rounds reach the view models. One for the life of the process, while a wipe replaces the view
/// models, which `connect` hands over.
@MainActor
final class OnchainWalletWiring {
    static let shared: OnchainWalletWiring = {
        let starter = OnchainWalletStarter.shared
        WatchOnlyAccountManager.shared.tracker = OnchainWatchOnlyAccounts(wallet: OnchainWalletService.shared) { starter.accountAdded() }
        return OnchainWalletWiring(
            starter: starter,
            source: .shared,
            tellShown: { await OnchainWalletService.shared.tellShown(address: $0, sats: $1) },
            afterSync: {
                Task {
                    await SettingsViewModel.shared.monitorReturnedTypes()
                    await SettingsViewModel.shared.lookAtOffTypes()
                }
            }
        )
    }()

    let starter: OnchainWalletStarter
    private let source: OnchainReadinessSource
    private let router: OnchainEffectsRouter
    private let target = OnchainRouterTarget()
    private var following: AnyCancellable?

    init(
        starter: OnchainWalletStarter, source: OnchainReadinessSource, defaults: UserDefaults = .standard,
        tellShown: @escaping (_ address: String, _ sats: UInt64) async -> UInt64,
        afterSync: @escaping @MainActor () -> Void = {},
        makeRouter: (OnchainEffectsRouter.Actions) -> OnchainEffectsRouter = { OnchainEffectsRouter(actions: $0) }
    ) {
        self.starter = starter
        self.source = source
        let router = makeRouter(target.actions)
        self.router = router
        // Before the first open, which applies what an earlier run of the app left
        starter.setEventEffects(router.effects)
        starter.onSyncEnded = { [weak starter] in
            if let lastSyncAt = starter?.readiness.lastSyncAt {
                CoreOnchainReader.saveSyncTime(lastSyncAt, defaults: defaults)
            }
            router.requestSettle()
            afterSync()
        }
        source.requests = OnchainReadinessSource.Requests(
            retry: { [weak starter] in await starter?.retry() },
            somebodyWaits: { [weak starter] in starter?.somebodyWaits() },
            holdScan: { [weak starter] in starter?.holdScan($0) ?? UUID() },
            releaseScan: { [weak starter] in starter?.releaseScan($0) },
            addressShown: { OnchainShownAddresses.shared.setLastShown($0) },
            watchAddress: { [weak starter] in await starter?.watchAddress($0, onBalance: $1) },
            isSyncLong: { [weak starter] in starter?.isSyncLong ?? false },
            tellShown: tellShown,
            isTold: { OnchainShownAddresses.shared.isTold($0) }
        )
        following = starter.$readiness.sink { [weak source] readiness in
            MainActor.assumeIsolated {
                guard let source, source.current != readiness else { return }
                let couldSend = source.current.sendRefusal == nil
                source.current = readiness
                // The balance that is shown may be the saved one until here
                if !couldSend, readiness.sendRefusal == nil {
                    router.requestSettle()
                }
            }
        }
    }

    /// Tries the local work of an accepted send again, which needs no server.
    func retryFollowups() {
        router.requestSettle()
    }

    /// The view models that exist now do what the wallet's events ask for.
    func connect(_ actions: OnchainEffectsRouter.Actions) {
        target.set(actions)
    }
}

/// The router outlives the view models, and its actions go to the ones connected last.
private final class OnchainRouterTarget: @unchecked Sendable {
    private let lock = NSLock()
    private var connected: OnchainEffectsRouter.Actions?

    func set(_ actions: OnchainEffectsRouter.Actions) {
        lock.withLock { connected = actions }
    }

    private var current: OnchainEffectsRouter.Actions? {
        lock.withLock { connected }
    }

    var actions: OnchainEffectsRouter.Actions {
        OnchainEffectsRouter.Actions(
            settle: { await self.current?.settle($0) },
            refreshBalance: { await self.current?.refreshBalance() },
            refreshReceiveAddress: { await self.current?.refreshReceiveAddress($0) },
            replacePaidContactAddresses: { await self.current?.replacePaidContactAddresses($0) },
            replaceUsedContactAddresses: { await self.current?.replaceUsedContactAddresses() },
            reconcilePaykit: { await self.current?.reconcilePaykit() },
            notice: { await self.current?.notice($0) }
        )
    }
}
