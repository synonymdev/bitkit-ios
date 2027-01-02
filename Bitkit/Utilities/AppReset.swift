import BitkitCore
import SwiftUI

/// Runs the steps of a wallet wipe against the live app state tree. `WipeCoordinator` owns the intent, the order and the
/// retries.
@MainActor
final class AppReset: WipeStepExecutor {
    private struct PreferencesNotSavedError: Error {}

    private weak static var liveApp: AppViewModel?
    private weak static var liveWallet: WalletViewModel?
    private weak static var liveSession: SessionManager?
    private weak static var hardwareWallets: HwWalletManager?
    private weak static var liveContacts: ContactsManager?

    private let app: AppViewModel
    private let wallet: WalletViewModel
    private let session: SessionManager
    private var usdtCleanupError: Error?
    private var remoteCleanup = RemoteCleanup(opensSession: WipeCoordinator.shared.isResumed)

    private init(app: AppViewModel, wallet: WalletViewModel, session: SessionManager) {
        self.app = app
        self.wallet = wallet
        self.session = session
    }

    static func register(
        app: AppViewModel, wallet: WalletViewModel, session: SessionManager, hardwareWallets: HwWalletManager, contacts: ContactsManager
    ) {
        liveApp = app
        liveWallet = wallet
        liveSession = session
        self.hardwareWallets = hardwareWallets
        liveContacts = contacts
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

    func withWipeScope(_ steps: () async throws -> Void) async throws {
        // As from the PIN screen right after the launch.
        if await PubkySessionService.shared.isSessionUnopened() {
            remoteCleanup = RemoteCleanup(opensSession: true)
        }
        // A restore of this wallet brings its Paykit app back as it was last.
        await remoteCleanup.run(leaving: .seconds(3)) { _ in await BackupService.shared.backUpChangedPaykitStore() }
        // Before waiting for Paykit work to drain, so nothing uploads or starts the node meanwhile.
        BackupService.shared.setWiping(true)
        WalletOperationAdmission.shared.beginWipe()
        wallet.closeStartAdmissionForWipe()
        // A Trezor connect that reaches its PIN or pairing prompt during the attempt is answered at once instead of shown
        TrezorUiHandler.shared.refusePinRequests()
        TrezorTransport.shared.refusePairingCodeRequests()
        defer {
            TrezorUiHandler.shared.allowPinRequests()
            TrezorTransport.shared.allowPairingCodeRequests()
        }
        try await Self.withConnectionRecoveryPaused(recovery: .shared) {
            // Received payments and a restore still being written, which would otherwise land in the wiped databases.
            try await Self.bounded("wallet operations") { await WalletOperationAdmission.shared.drain() }
            try await Self.withPubkySessionsHeld(
                PubkySessionService.shared, contacts: Self.liveContacts,
                removeV01Endpoints: { [remoteCleanup] in
                    // The wake unregistration still has to reach its own server.
                    await remoteCleanup.run(leaving: .seconds(2)) { await PaykitV01Endpoints.removeBeforeSessionEnds(by: $0) }
                },
                stopPaykitWallet: { [remoteCleanup] in
                    await PaykitWalletService.shared.shutdownForWipe(
                        takesBack: WipeCoordinator.shared.claimPaykitWithdrawal(), remoteCleanup: remoteCleanup
                    )
                }
            ) {
                try await steps()
            }
        }
    }

    static func withConnectionRecoveryPaused(
        recovery: ConnectionRecoveryService,
        timeout: Duration = waitTimeout,
        operation: () async throws -> Void
    ) async throws {
        let connectionWipe = try await recovery.beginWipe(timeout: timeout)
        defer { recovery.endWipe(connectionWipe) }
        // A server switch restarts the node, so one under way finishes first, and no new one starts until the wipe ends.
        defer { SettingsViewModel.shared.endServerSettingsWipe() }
        try await bounded("server settings") { await SettingsViewModel.shared.beginServerSettingsWipe() }
        try await operation()
    }

    func withLocalStateWipeScope(_ steps: () async throws -> Void) async throws {
        try await VssBackupClient.shared.withSuspendedClients(steps)
    }

    /// No Pubky session activates while `body` runs, and the hold ends before this returns, so a sign-in right after the
    /// wipe, or the next attempt's hold, never races it. As at a sign-out, the Paykit wallet stops first, so an open already
    /// under way ends too; one that doesn't stop in time fails the attempt. The session goes only once the wallet stopped,
    /// since stopping withdraws the public endpoints, which signs with it. Once it stopped, the Paykit v0.1 endpoints go
    /// under their own deadline, while the session that may delete them still exists; only the wipe passes that removal, so
    /// no test reaches a homeserver.
    static func withPubkySessionsHeld(
        _ service: PubkySessionService,
        contacts: ContactsManager?,
        removeV01Endpoints: () async -> Void = {},
        stopPaykitWallet: @escaping () async -> Void = { await PaykitWalletService.shared.shutdown(identityLeaves: true) },
        stopSwapWork: @escaping () async -> Void = { await PubkySwapsRouteService.stopBackgroundWork() },
        timeout: Duration? = nil,
        _ body: () async throws -> Void
    ) async throws {
        // At once, before the Paykit wallet shuts: contact work it interrupts ends as cancelled, not as an error over the gate.
        contacts?.reset()
        await service.holdForWalletWipe()
        do {
            // The v0.1 endpoints go while the session is still held, even when the wallet stop times out: the reset the
            // failure runs ends the session.
            let stopped: Result<Void, Error>
            do {
                try await bounded("paykit wallet", timeout: timeout ?? walletTimeout, stopPaykitWallet)
                stopped = .success(())
            } catch {
                stopped = .failure(error)
            }
            await removeV01Endpoints()
            try stopped.get()
            // No payment ends any more, and the next wallet's user isn't to read of this one's.
            ToastWindowManager.shared.removePaymentToasts()
            // As at a sign-out, swap work polling in the background stops with the wallet, before the node and the
            // databases it reaches go; a swap call that hangs fails the attempt rather than hold the wipe.
            try await bounded("swap work", timeout: timeout ?? waitTimeout, stopSwapWork)
            await service.resetForWalletWipe(isWiping: true)
            try await body()
        } catch {
            await service.resetForWalletWipe()
            throw error
        }
        await service.resetForWalletWipe()
    }

    func run(_ step: WipeStep) async throws {
        switch step {
        case .quiesce:
            try await Self.bounded("backup uploads") { await BackupService.shared.stopObservingBackups() }
            try await Self.bounded("migration sync") { [app] in await app.cancelMigrationSyncForWipe() }
        case .stopNode:
            try await wallet.stopForWipe()
        case .removeRemoteEndpoints:
            // Before the keychain wipe, which deletes the device secret it needs.
            await remoteCleanup.run { _ in await WakeManager.shared.unregister() }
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
        case .wipeKeychain:
            try await Self.wipeKeychainAndResetVssClient()
            try SharedPubkyKeychain.removeAllOwnOrThrow()
        case .wipeLightningStorage:
            try await wallet.wipe()
        case .wipeDatabases:
            // bitkit-core wipes only databases it has opened, which `CoreService` does when it is created.
            _ = CoreService.shared
            let coreWipeResult = try await BackgroundTime.during("wipeAllDatabases") { try await wipeAllDatabases() }
            Logger.info("Core DB wipe: \(coreWipeResult)")
        case .clearPubkyState:
            // Clear any live Pubky runtime state and cached profile images. The reset waits for a running sign-out, whose
            // remote revoke may stall, so the wait is bounded.
            try await Self.bounded("Pubky teardown") { await PubkyProfileManager.clearLocalState() }
            await ReceiveAddressReservationStore.shared.clear()
            try await PaykitWalletService.shared.wipe()
        case .resetSettings:
            if let bundleID = Bundle.main.bundleIdentifier {
                Self.clearPreferences(domain: bundleID)
            }
            ContactPhotos.shared.clear()
            ElectrumConfigService().clearReachedServer()
            try await WatchOnlyAccountManager.shared.clear()
            // Singleton retains stale @AppStorage values after removePersistentDomain
            SettingsViewModel.shared.resetToDefaults()
            // Prevent RN migration from triggering after wipe
            MigrationsService.shared.markMigrationChecked()
            VssExportFiles.remove()
            if Env.network == .regtest {
                try Self.wipeLogs()
            }
            try Self.requirePreferencesSaved()
        case .deletePin:
            try Keychain.delete(key: .securityPin)
            try Keychain.delete(key: .pinFailedAttempts)
        case .deleteInstallationMarker:
            // So the next install can detect an orphaned keychain
            try InstallationMarker.delete()
        case .commit:
            try Keychain.delete(key: .wipePending)
        }
    }

    func finish(reason: WipeReason?) {
        BackupService.shared.setWiping(false)
        WalletOperationAdmission.shared.endWipe()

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
    /// As `waitTimeout`, for the Paykit wallet: a call its server doesn't answer ends after 40 seconds, and it closes only then. The last
    /// one can start 11 seconds after the wipe came to the wallet.
    nonisolated static let walletTimeout: Duration = .seconds(55)

    static func bounded(_ wait: String, timeout: Duration = waitTimeout, _ operation: @escaping () async -> Void) async throws {
        guard await withDeadline(timeout, operation) == nil else { return }
        Logger.warn("Wipe gave up waiting for \(wait)", context: "AppReset")
        throw WipeWaitTimeoutError(wait: wait)
    }

    /// The PIN, its counter and the intent outlive the wallet data, so a relaunch until the wipe ends is gated. The Trezor
    /// pairing credentials follow the seeds, as they are saved outside the access group the keychain wipe clears, so a failure
    /// to clear them keeps the wipe pending without keeping a seed.
    static func wipeKeychain() throws {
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

    /// Clears the preferences but for the identities whose removal of the addresses an earlier version published was asked for,
    /// so each one's next sign-in still does it. In one write, so a wipe cut off around it and continued keeps them.
    static func clearPreferences(_ defaults: UserDefaults = .standard, domain: String) {
        let key = PaykitV01Endpoints.askedIdentitiesKey
        if let asked = defaults.stringArray(forKey: key) {
            defaults.setPersistentDomain([key: asked], forName: domain)
        } else {
            defaults.removePersistentDomain(forName: domain)
        }
    }

    /// The reset preferences are on the disk, so the app can't be killed into those of the wiped wallet.
    private static func requirePreferencesSaved() throws {
        guard let domain = Bundle.main.bundleIdentifier,
              let expected = UserDefaults.standard.persistentDomain(forName: domain),
              UserDefaults.standard.synchronize(),
              let saved = UserDefaults.standard.persistentDomain(forName: domain),
              NSDictionary(dictionary: expected).isEqual(to: saved)
        else { throw PreferencesNotSavedError() }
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

/// The time the server gets in one wipe attempt or sign-out, shared by all its remote steps, so a server that doesn't answer
/// never holds it for longer. What a step leaves behind is recoverable from the seed.
@MainActor
final class RemoteCleanup {
    private var timeLeft: Duration

    init(limit: Duration = .seconds(5)) {
        timeLeft = limit
    }

    /// The first step needs longer when it also has to start the Paykit client and restore the session, as in a resumed wipe.
    convenience init(opensSession: Bool) {
        self.init(limit: opensSession ? .seconds(17) : .seconds(5))
    }

    /// Runs `step` with the time the steps before it left, passing the moment that ends; nil once it passed. `reserve`
    /// stays for the steps after it, which may reach another server.
    @discardableResult
    func run<T>(leaving reserve: Duration = .zero, _ step: @escaping (ContinuousClock.Instant) async -> T) async -> T? {
        let started = ContinuousClock.now
        let deadline = started.advanced(by: max(timeLeft - reserve, .zero))
        let result = await withDeadline(deadline) { await step(deadline) }
        if result == nil {
            Logger.warn("Remote cleanup timed out, continuing without it", context: "AppReset")
        }
        timeLeft = max(timeLeft - (ContinuousClock.now - started), .zero)
        return result
    }
}
