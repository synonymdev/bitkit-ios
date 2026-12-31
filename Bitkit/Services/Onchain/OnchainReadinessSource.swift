import Foundation

/// What the screens read of the on-chain wallet's state, and what they ask of it.
///
/// `OnchainWalletWiring` lets it follow `OnchainWalletStarter`. Until then the wallet counts as not looked at and the
/// requests do nothing.
@MainActor
final class OnchainReadinessSource: ObservableObject {
    static let shared = OnchainReadinessSource()

    @Published var current = OnchainReadiness()
    var requests = Requests()

    /// The user was told in this launch that the wallet cannot be opened.
    private var didTellUnavailable = false

    struct Requests {
        /// Tries again what failed, and returns when it was tried.
        var retry: @MainActor () async -> Void = {}
        /// A screen waits for an address.
        var somebodyWaits: @MainActor () -> Void = {}
        /// Returns what gives the hold back.
        var holdScan: @MainActor (OnchainWalletStarter.Hold) -> UUID = { _ in UUID() }
        var releaseScan: @MainActor (UUID) -> Void = { _ in }
        /// See `OnchainShownAddresses.setLastShown`.
        var addressShown: @MainActor (String) -> Void = { _ in }
        /// See `OnchainWalletStarter.watchAddress`.
        var watchAddress: @MainActor (_ address: String, _ onBalance: (UInt64) async -> Void) async -> Void = { _, _ in }
        /// See `OnchainWalletStarter.isSyncLong`.
        var isSyncLong: @MainActor () -> Bool = { false }
        /// See `OnchainEventPump.tellShown`.
        var tellShown: (_ address: String, _ sats: UInt64) async -> UInt64 = { _, _ in 0 }
        /// See `OnchainShownAddresses.isTold`.
        var isTold: @MainActor (_ address: String) -> Bool = { _ in false }
    }

    /// The text to show when the wallet cannot be opened, once per launch.
    func takeUnavailableNotice() -> String? {
        guard !didTellUnavailable, let text = current.unavailableText else { return nil }
        didTellUnavailable = true
        return text
    }

    /// Title and text for a payment that savings cannot make. Savings that are not ready are not called insufficient. When
    /// they could not be opened this tries again, so that the next payment may find them.
    func insufficientSavings(_ description: @autoclosure () -> String) -> (title: String, description: String) {
        guard let refusal = current.sendRefusal else { return (t("other__pay_insufficient_savings"), description()) }
        if current.unavailableText != nil {
            Task { await requests.retry() }
        }
        return (t("wallet__savings__title"), refusal)
    }

    /// Returns when the wallet no longer catches up, however many syncs that takes, when the last sync failed, while a scan
    /// runs, which can take minutes, or when the caller's task is cancelled.
    func waitWhileCatchingUp() async {
        for await readiness in $current.values {
            guard readiness.state == .catchingUp, !readiness.lastSyncFailed, !readiness.scanRunning else { return }
        }
    }

    /// Watches the address on the receive screen until the caller's task ends. While a scan, the first sync or a long sync
    /// runs the wallet lists no payment, which can take minutes: `onReceived` then gets what arrived, once. At any other
    /// time the sync that follows announces it.
    func watchShownAddress(_ address: String, onReceived: (UInt64) -> Void) async {
        requests.addressShown(address)
        await requests.watchAddress(address) { sats in
            guard current.scanRunning || !current.syncedOnce || requests.isSyncLong() else { return }
            let untold = await requests.tellShown(address, sats)
            if untold > 0 {
                onReceived(untold)
            }
        }
    }
}

// MARK: - Texts

extension OnchainReadiness {
    /// Nil while the wallet can be opened.
    var unavailableText: String? {
        guard case let .unavailable(cause) = state else { return nil }
        return t(cause == .storage ? "wallet__onchain_unavailable_storage" : "wallet__onchain_unavailable")
    }

    /// Why nothing can be sent from savings now, nil when something can.
    var sendRefusal: String? {
        switch state {
        case .ready: nil
        case .opening, .catchingUp: hasFailedToCatchUp ? t("wallet__onchain_abandon_sync") : Self.catchingUpText
        case .unavailable: unavailableText
        }
    }

    /// The last try failed or the phone is offline, and no scan runs. The next try comes by itself, and the first one that
    /// succeeds ends this.
    var hasFailedToCatchUp: Bool {
        state == .catchingUp && !scanRunning && (isOffline || lastSyncFailed || lastScanFailed)
    }

    /// `sendRefusal` for a screen that says it without a try. Nil in the moment in which the wallet opens.
    var shownRefusal: String? {
        state == .opening ? nil : sendRefusal
    }

    /// `shownRefusal` for a screen with little room.
    var shortRefusal: String? {
        state == .catchingUp && !hasFailedToCatchUp ? t("wallet__onchain_catching_up") : shownRefusal
    }

    /// Why a send cannot be cancelled now. A cancel needs a sync, and none runs beside a scan.
    var cancelRefusal: String? {
        scanRunning ? t("wallet__onchain_cancel_wait") : sendRefusal
    }

    /// Shown with the review of a send of everything that is not everything there may be.
    var maxSendNote: String? {
        state == .ready && scanOwed ? t("wallet__send_max_still_scanning") : nil
    }

    /// Adds to a refusal that a scan runs: the wallet's view is as old as the scan, and the same try fails until it ended.
    func refusal(_ text: String) -> String {
        scanRunning ? text + "\n\n" + t("wallet__onchain_keep_open") : text
    }

    /// While the user should leave the app open. A scan or a first sync that is cut off starts from the beginning.
    var keepsScreenAwake: Bool {
        state == .catchingUp
    }

    static var catchingUpText: String {
        t("wallet__onchain_catching_up") + "\n\n" + t("wallet__onchain_keep_open")
    }

    /// The text of an error that only says that the wallet or the node is not ready, nil for any other.
    static func refusalText(of error: Error) -> String? {
        var error = error
        if case let OnchainSendAttemptError.preDispatch(reason) = error {
            error = reason
        }
        if let underlying = (error as? OnchainError)?.underlying {
            error = underlying
        }
        return error is OnchainWalletScanOwed || error is OnchainWalletNotOpen || error is AddressTypeNodeStarting
            || error is AddressTypeInUse || error is AddressTypeUnverified
            ? error.localizedDescription : nil
    }

    /// What the receive screen shows in place of an address the wallet cannot give yet.
    enum AddressWait: Equatable {
        case loading
        /// What the address waits for failed, and nothing runs that may bring it.
        case failed(String)
    }

    /// `isUnreadable`: which addresses are reserved for contacts could not be read. No sync and no scan changes that.
    func addressWait(isUnreadable: Bool = false) -> AddressWait {
        if let unavailableText {
            return .failed(unavailableText)
        }
        if isUnreadable {
            return .failed(t("wallet__refresh_error_msg"))
        }
        if isOffline, !scanRunning {
            return .failed(t("other__connection_issue_explain"))
        }
        return !scanRunning && (lastSyncFailed || lastScanFailed) ? .failed(t("wallet__refresh_error_msg")) : .loading
    }
}

// MARK: - An address that cannot be handed out

/// Why there is no on-chain address to show. Lightning and Spark receive go on without one.
enum MissingReceiveAddress: Equatable {
    /// The wallet is not open, or owes a scan or a sync first.
    case wait
    /// Which addresses are reserved for contacts cannot be read.
    case unreadable

    /// Nil for an error that is none of these.
    init?(_ error: Error) {
        switch (error as? OnchainError)?.underlying ?? error {
        case is OnchainWalletScanOwed, is OnchainWalletNotOpen: self = .wait
        case is OnchainReservedIndexesUnreadable: self = .unreadable
        default: return nil
        }
    }
}

// MARK: - Errors with these texts

extension OnchainWalletScanOwed: LocalizedError {
    var errorDescription: String? {
        refusesSends ? OnchainReadiness.catchingUpText : t("wallet__onchain_keep_open")
    }
}

extension OnchainScanRunning: LocalizedError {
    var errorDescription: String? {
        t("wallet__onchain_cancel_wait")
    }
}

extension OnchainWalletNotOpen: LocalizedError {
    var errorDescription: String? {
        t("wallet__onchain_unavailable")
    }
}
