import BitkitCore
import SwiftUI

/// Runs the steps of a wallet wipe against the live app state tree. `WipeCoordinator` owns the intent, the order and the
/// retries.
@MainActor
final class AppReset: WipeStepExecutor {
    private weak static var liveApp: AppViewModel?
    private weak static var liveWallet: WalletViewModel?
    private weak static var liveSession: SessionManager?
    private weak static var hardwareWallets: HwWalletManager?

    private let app: AppViewModel
    private let wallet: WalletViewModel
    private let session: SessionManager
    private var usdtCleanupError: Error?

    private init(app: AppViewModel, wallet: WalletViewModel, session: SessionManager) {
        self.app = app
        self.wallet = wallet
        self.session = session
    }

    static func register(app: AppViewModel, wallet: WalletViewModel, session: SessionManager, hardwareWallets: HwWalletManager) {
        liveApp = app
        liveWallet = wallet
        liveSession = session
        self.hardwareWallets = hardwareWallets
    }

    static func attached() -> WipeStepExecutor? {
        guard let liveApp, let liveWallet, let liveSession else { return nil }
        return AppReset(app: liveApp, wallet: liveWallet, session: liveSession)
    }

    /// Starts a wipe the user asked for, or tells them nothing was deleted when it could not start.
    static func begin(_ reason: WipeReason, app: AppViewModel) {
        do {
            try WipeCoordinator.shared.begin(reason)
        } catch {
            Logger.error("Failed to start wallet wipe: \(error)", context: "AppReset")
            app.toast(type: .error, title: t("common__error"), description: t("security__wipe_not_started"))
        }
    }

    static func resumeWipe(
        id: UUID,
        store: ProfileRemovalStore = .shared,
        coordinator: WipeCoordinator? = nil
    ) throws {
        guard let pending = try store.pending(), pending.id == id, pending.scope == .walletWipe else {
            throw ProfileRemovalStore.StoreError.changed
        }
        try (coordinator ?? .shared).begin(.recoveryReset)
    }

    @MainActor
    static func withWipeAdmission(
        admission: ProfileOperationAdmission = .shared,
        sdkService: PaykitSdkService = .shared,
        expectedPendingID: UUID? = nil,
        permitsRemoteCleanup: Bool = true,
        acquireTimeout: Duration? = nil,
        commit: () throws -> Void = {},
        pause: ((UUID) async -> Void)? = nil,
        resume: ((UUID) async -> Void)? = nil,
        cleanup: (Bool) async throws -> Void
    ) async throws {
        let id = UUID()
        let scope = try admission.reserve(kind: .walletWipe, id: id, requiredPendingID: expectedPendingID)
        defer { admission.release(scope) }
        if let pause {
            await pause(id)
        } else {
            await PrivatePaykitService.shared.beginProfileDeletion(id: id)
        }
        @MainActor func resumeWork() async {
            if let resume {
                await resume(id)
            } else {
                await PrivatePaykitService.shared.endProfileDeletion(id: id)
            }
        }
        var completed = false
        do {
            try await admission.withScope(scope, access: .control) {
                try await admission.drain(before: scope, timeout: acquireTimeout)
                try admission.persist(scope)
                if !permitsRemoteCleanup {
                    try admission.requireLocalOnly(scope)
                }
                let mayRemoveEndpoints = try admission.permitsRemoteCleanup(scope)
                try await sdkService.withWalletWipe(acquireTimeout: acquireTimeout) {
                    try await cleanup(mayRemoveEndpoints)
                    try admission.complete(scope)
                    try commit()
                    completed = true
                }
            }
        } catch {
            await resumeWork()
            // Cancellation immediately after acknowledged completion cannot turn it into pending work.
            if completed {
                return
            }
            throw error
        }
        await resumeWork()
    }

    func withWipeScope(permitsRemoteCleanup: Bool, _ steps: () async throws -> Void) async throws {
        // Before waiting for Paykit work to drain, so nothing uploads or starts the node meanwhile.
        BackupService.shared.setWiping(true)
        wallet.closeStartAdmissionForWipe()
        // A Trezor connect that reaches its PIN or pairing prompt during the attempt is answered at once instead of shown
        TrezorUiHandler.shared.refusePinRequests()
        TrezorTransport.shared.refusePairingCodeRequests()
        defer {
            TrezorUiHandler.shared.allowPinRequests()
            TrezorTransport.shared.allowPairingCodeRequests()
        }
        try await Self.withWalletSetupStopped {
            try await Self.withConnectionRecoveryPaused(recovery: .shared) {
                try await Self.withWipeAdmission(
                    permitsRemoteCleanup: permitsRemoteCleanup,
                    acquireTimeout: Self.waitTimeout,
                    commit: { try Keychain.delete(key: .wipePending) }
                ) { _ in
                    try await steps()
                }
            }
        }
    }

    /// A create, restore or import that began before the gate went up sees it before its next step and ends. One that hangs
    /// fails the wipe before anything is deleted: beside it a wipe could leave a new seed over deleted data.
    static func withWalletSetupStopped(
        turn: WalletIdentityTurn = .shared, timeout: Duration = waitTimeout, _ operation: () async throws -> Void
    ) async throws {
        do {
            try await turn.withTurn(within: timeout, operation)
        } catch is OnchainTurnGate.TimedOut {
            Logger.warn("Wipe gave up waiting for a wallet that is being set up", context: "AppReset")
            throw WipeBlockedByWalletSetup()
        }
    }

    static func withConnectionRecoveryPaused(
        recovery: ConnectionRecoveryService,
        timeout: Duration = waitTimeout,
        operation: () async throws -> Void
    ) async throws {
        let connectionWipe = try await recovery.beginWipe(timeout: timeout)
        defer { recovery.endWipe(connectionWipe) }
        // A server switch restarts the node, so drain it before acquiring the wipe's SDK scope.
        defer { SettingsViewModel.shared.endServerSettingsWipe() }
        try await bounded("server settings") { await SettingsViewModel.shared.beginServerSettingsWipe() }
        try await operation()
    }

    func withLocalStateWipeScope(_ steps: () async throws -> Void) async throws {
        guard let scope = ProfileOperationAdmission.current else { throw ProfileRemovalStore.StoreError.changed }
        try ProfileOperationAdmission.shared.requireLocalOnly(scope)
        try await VssBackupClient.shared.withSuspendedClients(steps)
    }

    func run(_ step: WipeStep) async throws {
        switch step {
        case .quiesce:
            try await Self.bounded("backup uploads") { await BackupService.shared.stopObservingBackups() }
            try await Self.bounded("address types") { [app] in await app.stopRestorePruneForWipe() }
        case .stopNode:
            try await wallet.stopForWipe()
        case .removeRemoteEndpoints:
            guard let scope = ProfileOperationAdmission.current else { throw ProfileRemovalStore.StoreError.changed }
            guard try ProfileOperationAdmission.shared.permitsRemoteCleanup(scope) else { return }
            await Self.runRemoteCleanup {
                await PubkyProfileManager.removePublicPaykitEndpointsForWipe(context: "AppReset.wipe")
            }
            await Self.runRemoteCleanup {
                await PubkyProfileManager.removePrivatePaykitEndpointsForWipe(context: "AppReset.wipe")
            }
            // Before the keychain wipe, which deletes the device secret it needs.
            await Self.runRemoteCleanup {
                await WakeManager.shared.unregister()
            }
        case .resetLocalServices:
            VssStoreIdProvider.shared.clearCache()
            OnChainHwService.shared.stopAllWatchers()
            // Before the paired devices are wiped, so a reconnect still running cannot save one back.
            try await Self.bounded("hardware wallets") { await Self.hardwareWallets?.resetForWipe() }
            do {
                try await wallet.usdtWallet.wipe()
                usdtCleanupError = nil
            } catch {
                usdtCleanupError = error
            }
        case .wipeLightningStorage:
            try await wallet.wipe()
        case .wipeDatabases:
            // bitkit-core wipes only databases it has opened, which `CoreService` does when it is created.
            _ = CoreService.shared
            let coreWipeResult = try await BackgroundTime.during("wipeAllDatabases") { try await wipeAllDatabases() }
            ActivityService.paidAddresses.clear()
            Logger.info("Core DB wipe: \(coreWipeResult)")
        case .clearPubkyState:
            // Clear any live Pubky runtime state and cached profile images.
            try await PubkyProfileManager.clearLocalState(scope: .walletWipe)
        case .wipeKeychain:
            try await Self.wipeKeychainAndResetVssClient()
            try SharedPubkyKeychain.removeAllOwnOrThrow()
            PaykitUsdtPaymentService.shared.resetForWipe()
            PaykitReceiptService.shared.resetForWipe()
        case .resetSettings:
            if let bundleID = Bundle.main.bundleIdentifier {
                UserDefaults.standard.removePersistentDomain(forName: bundleID)
            }
            ElectrumConfigService().clearReachedServer()
            try await WatchOnlyAccountManager.shared.clear()
            OnchainOpenPayments.shared.clear()
            // Singleton retains stale @AppStorage values after removePersistentDomain
            SettingsViewModel.shared.resetToDefaults()
            // Prevent RN migration from triggering after wipe
            MigrationsService.shared.markMigrationChecked()
            MigrationsService.shared.deleteOldAppFiles()
            if Env.network == .regtest {
                try Self.wipeLogs()
            }
            guard let domain = Bundle.main.bundleIdentifier,
                  let expected = UserDefaults.standard.persistentDomain(forName: domain),
                  UserDefaults.standard.synchronize(),
                  let persisted = UserDefaults.standard.persistentDomain(forName: domain),
                  NSDictionary(dictionary: expected).isEqual(to: persisted)
            else { throw ProfileRemovalStore.StoreError.unavailable }
            try await PrivatePaykitService.shared.validateWipedState()
            try await PrivatePaykitAddressReservationStore.shared.validateWipedState()
        case .deletePin:
            try Keychain.delete(key: .securityPin)
            try Keychain.delete(key: .pinFailedAttempts)
        case .deleteInstallationMarker:
            // So the next install can detect an orphaned keychain
            try InstallationMarker.delete()
        case .commit:
            // The enclosing admission completes the profile obligation before deleting the wipe intent.
            break
        }
    }

    func finish(reason: WipeReason?) {
        BackupService.shared.setWiping(false)

        // Recreate the entire app state tree to guarantee clean defaults for all @StateObject VMs.
        // Avoid showing splash during when app is reset
        session.skipSplashOnce = true
        session.bump()

        if let usdtCleanupError {
            app.toast(type: .warning, title: t("security__wiped_title"), description: usdtCleanupError.localizedDescription)
        } else {
            app.toast(
                type: reason == .pinAttemptsExceeded ? .warning : .success,
                title: t("security__wiped_title"),
                description: t("security__wiped_message")
            )
        }
    }

    /// How long a wipe waits for work it must let finish first. A wait that runs over fails the step, so the gate offers Retry.
    nonisolated static let waitTimeout: Duration = .seconds(30)

    static func bounded(_ wait: String, timeout: Duration = waitTimeout, _ operation: @escaping () async -> Void) async throws {
        guard await withDeadline(timeout, operation) == nil else { return }
        Logger.warn("Wipe gave up waiting for \(wait)", context: "AppReset")
        throw WipeWaitTimeoutError(wait: wait)
    }

    /// A hung remote cleanup must not hold the wipe; what it leaves behind is recoverable from the seed.
    static func runRemoteCleanup(timeout: Duration = .seconds(15), _ cleanup: @escaping () async -> Void) async {
        await runRemoteCleanup(until: { try await Task.sleep(for: timeout) }, cleanup)
    }

    static func runRemoteCleanup(until deadline: @escaping () async throws -> Void, _ cleanup: @escaping () async -> Void) async {
        guard await withDeadline(until: deadline, cleanup) == nil else { return }
        Logger.warn("Remote cleanup timed out, continuing the wipe", context: "AppReset")
    }

    /// The PIN, its counter and the intent outlive the wallet data, so a relaunch until the wipe ends is gated. The Trezor
    /// pairing credentials follow the seeds, as they are saved outside the access group the keychain wipe clears, so a failure
    /// to clear them keeps the wipe pending without keeping a seed.
    static func wipeKeychain() throws {
        // While this app's seed can still be compared with the old app's. Its files go in the settings step
        MigrationsService.shared.removeImportedRNKeychain(isWipe: true)
        try Keychain.wipeEntireKeychain(retaining: [.securityPin, .pinFailedAttempts, .wipePending])
        // Again, now that the seed is gone: a read since the earlier clear cached the wiped wallet's id, which a wallet
        // restored in this process would otherwise get.
        VssStoreIdProvider.shared.clearCache()
        // With the seed, not only with the settings: a wipe that fails before the settings step must not leave the
        // wiped wallet's routing data cleanup marked done for the wallet restored next.
        UserDefaults.standard.removeObject(forKey: WalletViewModel.routingDataCleanupDoneKey(walletIndex: 0))
        UserDefaults.standard.removeObject(forKey: WalletViewModel.routingDataCleanupAttemptsKey(walletIndex: 0))
        WalletViewModel.forgetRoutingDataCleanupFailureOfThisLaunch()
        try TrezorCredentialStorage.deleteAll()
    }

    /// The keychain step also resets the VSS client again. A VSS call since the wipe's earlier reset set the client up
    /// for the wallet being wiped, and a wallet created next in this process, which resets nothing, would back up
    /// through it into the wiped wallet's store.
    static func wipeKeychainAndResetVssClient() async throws {
        try wipeKeychain()
        await VssBackupClient.shared.reset()
    }

    private static func wipeLogs() throws {
        let path = Env.logDirectory
        if FileManager.default.fileExists(atPath: path) {
            Logger.warn("Wiping entire logs directory...")
            try Logger.removeLogDirectory(atPath: path)
        } else {
            Logger.warn("No logs directory found to wipe: \(path)")
        }
    }
}
