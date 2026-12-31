import Foundation

/// What the app knows of bitkit-core's on-chain wallet: what a screen may show of it and let the user do.
struct OnchainReadiness: Equatable, Sendable {
    enum Unavailable: Equatable, Sendable {
        /// A newer version of the app wrote the store.
        case updateRequired
        /// The store is of another seed, also after one was moved aside.
        case otherWallet
        /// The store could not be read or written, as on a full disk.
        case storage
        case other
    }

    enum State: Equatable, Sendable {
        /// Not looked at yet, for a moment after the app started. Sends are refused as in `catchingUp`, but no screen says
        /// or marks anything by itself. After `OnchainWalletStarter.Interval.opening` it becomes `catchingUp`.
        case opening
        /// The wallet has not looked everywhere it can have been paid once, so it sends nothing.
        case catchingUp
        case ready
        case unavailable(Unavailable)
    }

    var state = State.opening
    /// The wallet's own balance can be shown.
    var syncedOnce = false
    /// Earlier payments may still be found.
    var scanOwed = false
    var scanRunning = false
    var importOwed = false
    /// An index of an account rose, and it hands out no address before the next sync.
    var syncOwed = false
    /// See `OnchainWalletFacts.isAddressUndecided`.
    var isAddressUndecided = false
    /// False until the first look at the opened wallet: what it owes is not known.
    var isOpen = false
    var isOffline = false
    var lastSyncAt: Date?
    var lastSyncFailed = false
    var lastScanFailed = false

    /// Nothing is owed.
    static let ready = OnchainReadiness(state: .ready, syncedOnce: true, isOpen: true)

    /// The wallet was looked at, and it has found everything it ever will from before this moment. Address types without
    /// money may be switched off then. False for a wallet that is not open: owing nothing is no knowledge there.
    ///
    /// An import that is still owed does not count: the scan found what was paid, and an import that can never be read
    /// would hold this back for good.
    var isHistoryComplete: Bool {
        isOpen && state == .ready && syncedOnce && !scanOwed
    }

    /// A sync of this run of the app succeeded, and none failed since. A height that was stored before a reorg can be
    /// wrong until then.
    var isViewFresh: Bool {
        isOpen && state == .ready && lastSyncAt != nil && !lastSyncFailed
    }

    /// What the wallet lists is complete, so what it does not list is not on the network as far as the server knows.
    var isViewComplete: Bool {
        isViewFresh && !scanOwed && !importOwed && !syncOwed && !scanRunning
    }

    /// The number shown is not final.
    var isSyncing: Bool {
        guard case .unavailable = state else { return state == .catchingUp || scanOwed }
        return false
    }
}
