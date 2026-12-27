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
        /// The wallet has not looked everywhere it can have been paid once, so it sends nothing.
        case catchingUp
        case ready
        case unavailable(Unavailable)
    }

    var state = State.catchingUp
    /// The wallet's own balance can be shown.
    var syncedOnce = false
    /// Earlier payments may still be found.
    var scanOwed = false
    var scanRunning = false
    var importOwed = false
    /// An index of an account rose, and it hands out no address before the next sync.
    var syncOwed = false
    /// False until the first look at the opened wallet: what it owes is not known.
    var isOpen = false
    var isOffline = false
    var lastSyncAt: Date?
    var lastSyncFailed = false
    var lastScanFailed = false

    /// Nothing is owed. What screens read as long as the app's on-chain wallet is ldk-node's.
    static let ready = OnchainReadiness(state: .ready, syncedOnce: true, isOpen: true)

    /// The number shown is not final.
    var isSyncing: Bool {
        guard case .unavailable = state else { return state == .catchingUp || scanOwed }
        return false
    }
}
