import BitkitCore
import Combine
import CryptoKit
import Foundation
import Network
import os
import VssRustClientFfi

// MARK: - BackupService

enum BackupRestoreFailurePolicy {
    static func isFatal(_ category: BackupCategory, error: Error? = nil) -> Bool {
        if category == .wallet {
            return true
        }
        var current = error
        for _ in 0 ..< 8 {
            // A read a client reset retired is cut off like a cancelled one: the restore runs again rather than skip it.
            if current is CancellationError || current is VssSetupSupersededError {
                return true
            }
            // Another profile's keys would stay beside the restored wallet.
            if category == .metadata, current is KeychainError {
                return true
            }
            guard let wrapped = current as? AppError else { break }
            current = wrapped.underlyingError
        }
        return false
    }
}

struct WalletBackupRestoreGate {
    static let keychain = WalletBackupRestoreGate(
        load: { try Keychain.load(key: .paykitPendingBackupRestore) },
        store: { try Keychain.upsert(key: .paykitPendingBackupRestore, data: $0) },
        clear: { try Keychain.delete(key: .paykitPendingBackupRestore) }
    )

    private let load: () throws -> Data?
    private let store: (Data) throws -> Void
    private let clear: () throws -> Void

    init(
        load: @escaping () throws -> Data?,
        store: @escaping (Data) throws -> Void,
        clear: @escaping () throws -> Void
    ) {
        self.load = load
        self.store = store
        self.clear = clear
    }

    /// The message a failed Try Again shows: the restore's own failure, else the offline explanation while offline, since
    /// an offline start is skipped, not failed, and the saved connection waits for the network. Nil leaves the screen's
    /// node start failure.
    static func retryFailureMessage(restoreFailure: String?, isOnline: Bool) -> String? {
        restoreFailure ?? (isOnline ? nil : t("other__connection_issue_explain"))
    }

    /// Whether a retried wallet start restores the backup first. Only an unfinished restore does: one whose pending
    /// marker is still set, or one begun in this process that has not finished. Once a restore finished, a retry starts
    /// the wallet the way it starts an existing one, with no second fetch that could fail and block the start.
    static func retryNeedsRestore(isRestoringWallet: Bool, didCompleteRestore: Bool, hasPendingRestore: Bool) -> Bool {
        hasPendingRestore || isRestoringWallet && !didCompleteRestore
    }

    static func blocksWalletStart(
        isRestoreRunning: Bool,
        hasPendingRestore: Bool,
        isRestoreCompletionStart: Bool
    ) -> Bool {
        hasPendingRestore || isRestoreRunning && !isRestoreCompletionStart
    }

    func hasPendingRestore() throws -> Bool {
        try load() != nil
    }

    func performRestore(_ restore: (Data?) async throws -> Bool) async throws -> Bool {
        let retainedPayload = try beginRestore()
        let didRestorePayload = try await restore(retainedPayload)
        if didRestorePayload {
            try completeRestore()
        } else {
            try completeRestoreWithoutPayload()
        }
        return didRestorePayload
    }

    private func beginRestore() throws -> Data? {
        guard let pendingPayload = try load() else {
            try store(Data())
            return nil
        }
        return pendingPayload.isEmpty ? nil : pendingPayload
    }

    func retain(_ payload: Data) throws {
        try store(payload)
    }

    private func completeRestore() throws {
        try clear()
    }

    private func completeRestoreWithoutPayload() throws {
        guard try load()?.isEmpty == true else {
            throw incompleteRestoreError()
        }
        try clear()
    }

    func requireReplacementBackupAllowed() throws {
        guard try load() == nil else {
            throw incompleteRestoreError()
        }
    }

    private func incompleteRestoreError() -> NSError {
        NSError(domain: "BackupService", code: -1, userInfo: [NSLocalizedDescriptionKey: "Wallet backup restore is incomplete"])
    }
}

/// The tag rows of a metadata backup, read without the rest of it.
private struct MetadataTagRows: Decodable {
    let tagMetadata: [PreActivityMetadata]
}

class BackupService {
    static let shared = BackupService(putMerged: { key, seen, merge, build in
        try await VssBackupClient.shared.putMerged(key: key, seen: seen, merge: merge, build: build)
    })

    /// Writes a category over the stored copy it merged first, see `VssBackupClient.putMerged`.
    typealias PutMerged = (String, MergedCopy, @escaping (Data) async throws -> Void, @escaping () async throws -> Data) async throws
        -> MergedCopy
    /// Merges a category's stored copy without writing, see `VssBackupClient.mergeStored`.
    typealias MergeStored = (String, MergedCopy, @escaping (Data) async throws -> Void) async throws -> MergedCopy?

    /// The categories two devices on one wallet both write and merge: tags, notes, activities and the wallet's lists and
    /// counters.
    static let mergedCategories: Set<BackupCategory> = [.metadata, .activity, .wallet]
    static let blocktankBackupKey = "BLOCKTANK"
    private static let mergedVersionKeyPrefix = "backupMergedVersion."
    private static let mergedDigestKeyPrefix = "backupMergedDigest."
    /// The tag rows the stored metadata copy holds, as `tagRowIds` gives them, kept next to its merged version. Absent
    /// while unknown: before the first metadata write after an update, and after a wipe.
    private static let storedTagRowsKey = "backupStoredTagRows"
    /// How many times observing tries to merge the other device's stored copies before waiting for the next start.
    private static let startupMergeAttempts = 4
    /// The first wait before a failed startup merge is retried, in nanoseconds; each later wait doubles it.
    private static let startupMergeRetryDelay: UInt64 = 10_000_000_000

    private enum MetadataBackupError: Error {
        case deferred
        case walletBackupFailed
        case walletTemporarilyUnavailable
        case activityBackupFailed
        case activityTemporarilyUnavailable
        case sessionChanged
    }

    enum BackupOutcome {
        case completed
        case snapshotChanged
        case busy
        case temporarilyUnavailable
        case walletDependencyFailed
        case failed

        var canRetryPendingBackup: Bool {
            self == .completed || self == .snapshotChanged || self == .busy || self == .temporarilyUnavailable
        }
    }

    private let vssBackupClient = VssBackupClient.shared
    private let walletRestoreGate: WalletBackupRestoreGate
    private let walletBackupWriter = WalletBackupWriter()
    private let usdtBackupWriter = WalletBackupWriter()
    private let usdtRecoveryBackup: UsdtRecoveryBackupStore
    private let legacyPaykitStorage: LegacyPaykitWalletBackup.Storage
    private let onchainAttempts: OnchainSendAttemptService
    private let attemptWallet: () async throws -> OnchainSendAttemptBackup.Wallet
    @MainActor weak var usdtWallet: UsdtWalletManager? {
        didSet {
            // A wallet recreated after a wipe replaces the one Paykit reads its USDT balance from.
            if let usdtWallet, usdtWallet !== oldValue {
                PaykitUsdtLiveRail.shared.track(usdtWallet)
            }
        }
    }

    private var backupJobs: [BackupCategory: Task<Void, Never>] = [:]
    private var runningBackupTasks: [BackupCategory: Task<BackupOutcome, Never>] = [:]
    @MainActor private var dataStoreListeners = Set<AnyCancellable>()
    @MainActor private var statusListeners = Set<AnyCancellable>()
    @MainActor private var periodicCheckTask: Task<Void, Never>?
    @MainActor private var observationTask: Task<Void, Never>?
    @MainActor private var isObserving = false
    private var schedulingGeneration: UInt64 = 0
    private var isStoppingBackups = false
    private var startupMergeTask: Task<Void, Never>?
    private var isRestoring = false
    private var isWiping = false
    private var wipeGeneration: UInt64 = 0
    private var backupFailureNotificationGate = BackupFailureNotificationGate()

    private let defaults: UserDefaults
    private let walletAdmission: WalletOperationAdmission
    private let fetchBackup: (String) async throws -> Data?
    /// Set while the Spark exit data restore hasn't succeeded or found no older backup, kept across launches, so a fresh
    /// export never replaces the remote backup it couldn't read yet.
    private static let sparkExitRestorePendingKey = "sparkExitRestorePending"
    private let connectionRecovery: ConnectionRecoveryService?
    @MainActor private var connectionRecoveryService: ConnectionRecoveryService {
        connectionRecovery ?? .shared
    }

    /// The prefix of the remote keys of exit data Spark rejected for good: each copy goes under this plus `_` and the first
    /// 16 hex digits of its SHA-256.
    static let sparkExitRejectedKey = "SPARK_EXIT_REJECTED"
    private let backupData: ((BackupCategory) async throws -> Data)?
    private let importStagedSparkExit: () async -> SparkStagedExitImport
    private let discardStagedSparkExit: (String) async -> Void
    private let stagedSparkExitState: () async throws -> String?
    private let restoreExitBackup: (SparkExitBackupV1) async throws -> Void
    private let isSparkExitActive: () async -> Bool
    private let paykitStores: PaykitStoreBackups
    private let contactPhotos: ContactPhotos
    private let uploadBackup: (String, Data) async throws -> Void
    private let putMerged: PutMerged?
    private let mergeStoredCopy: MergeStored
    private let applyWalletAdditions: (BackupMerge.WalletAdditions) async throws -> Void
    private let waitForBackupDelay: () async throws -> Void
    private let waitForTemporaryFailureDelay: (UInt64) async throws -> Void
    private let waitForScheduledBackupCompletion: (BackupCategory, BackupOutcome) async -> Void
    private let waitForForegroundRecoveryTimeout: () async throws -> Void
    private static let backupStatusesKey = "backupStatuses"
    private var backupVersions: [BackupCategory: UInt64] = [:]
    /// Every tag row id a merged metadata copy added while a metadata build ran, in order; on `stateQueue`. A build keeps
    /// the rows a merge added while it ran, which its snapshot may lack. Emptied once no metadata build runs.
    private var mergedTagRowLog: [String] = []
    /// Metadata builds running now; on `stateQueue`.
    private var metadataBuildsRunning = 0

    private let statusUpdateQueue = DispatchQueue(label: "backup-service-status-update", qos: .userInitiated)
    private let stateQueue = DispatchQueue(label: "backup-service-state", qos: .userInitiated)
    private var sparkExitMark = SparkExitBackupMark()
    private let backupStatusesSubject = PassthroughSubject<[BackupCategory: BackupItemStatus], Never>()

    private let backupFailureSubject = PassthroughSubject<Int, Never>()

    /// Paykit reads its feed without the node, which the observers wait for, so a change of its records is marked at any time.
    private var paykitRecordsListener: AnyCancellable?

    var backupFailurePublisher: AnyPublisher<Int, Never> {
        backupFailureSubject.eraseToAnyPublisher()
    }

    var backupStatusesPublisher: AnyPublisher<[BackupCategory: BackupItemStatus], Never> {
        backupStatusesSubject
            .removeDuplicates { old, new in
                NSDictionary(dictionary: Dictionary(uniqueKeysWithValues: old.map { ($0.key.rawValue, $0.value) }))
                    .isEqual(to: Dictionary(uniqueKeysWithValues: new.map { ($0.key.rawValue, $0.value) }))
            }
            .eraseToAnyPublisher()
    }

    init(
        defaults: UserDefaults = .standard,
        connectionRecovery: ConnectionRecoveryService? = nil,
        backupData: ((BackupCategory) async throws -> Data)? = nil,
        isSparkExitActive: @escaping () async -> Bool = { @MainActor in SparkExitManager.shared.isExiting },
        paykitStores: PaykitStoreBackups = .shared,
        contactPhotos: ContactPhotos = .shared,
        usdtRecoveryBackup: UsdtRecoveryBackupStore = UsdtRecoveryBackupStore(),
        legacyPaykit: LegacyPaykitWalletBackup.Storage = .keychain,
        onchainAttempts: OnchainSendAttemptService = .shared,
        // VssBackupClient's existing custom backup namespace is explicitly wallet index 0.
        attemptWallet: @escaping () async throws -> OnchainSendAttemptBackup.Wallet = {
            try await OnchainSendAttemptBackup.Wallet.backupNamespace(index: 0)
        },
        uploadBackup: @escaping (String, Data) async throws -> Void = { key, data in
            _ = try await VssBackupClient.shared.putObject(key: key, data: data)
        },
        putMerged: PutMerged? = nil,
        mergeStoredCopy: @escaping MergeStored = { key, seen, merge in
            try await VssBackupClient.shared.mergeStored(key: key, seen: seen, merge: merge)
        },
        applyWalletAdditions: @escaping (BackupMerge.WalletAdditions) async throws -> Void = {
            try await BackupService.applyMergedWallet($0)
        },
        walletAdmission: WalletOperationAdmission = .shared,
        walletRestoreGate: WalletBackupRestoreGate = .keychain,
        waitForBackupDelay: @escaping () async throws -> Void = {
            try await Task.sleep(nanoseconds: 5_000_000_000)
        },
        waitForTemporaryFailureDelay: @escaping (UInt64) async throws -> Void = {
            try await Task.sleep(nanoseconds: $0)
        },
        waitForScheduledBackupCompletion: @escaping (BackupCategory, BackupOutcome) async -> Void = { _, _ in },
        waitForForegroundRecoveryTimeout: @escaping () async throws -> Void = {
            try await Task.sleep(for: .seconds(BackupService.backupFailureCheckInterval))
        },
        fetchBackup: @escaping (String) async throws -> Data? = { key in
            try await VssBackupClient.shared.getObject(key: key)?.value
        },
        importStagedSparkExit: @escaping () async -> SparkStagedExitImport = { @MainActor in
            await SparkManager.shared.importStagedExitState(walletIndex: LightningService.shared.currentWalletIndex)
        },
        discardStagedSparkExit: @escaping (String) async -> Void = { @MainActor exitState in
            SparkManager.shared.discardStagedExitState(exitState, walletIndex: LightningService.shared.currentWalletIndex)
        },
        stagedSparkExitState: @escaping () async throws -> String? = { @MainActor in
            try SparkManager.shared.stagedExitState(walletIndex: LightningService.shared.currentWalletIndex)
        },
        restoreExitBackup: @escaping (SparkExitBackupV1) async throws -> Void = { @MainActor backup in
            try await SparkManager.shared.restoreExitBackup(backup, walletIndex: LightningService.shared.currentWalletIndex)
        }
    ) {
        self.defaults = defaults
        self.importStagedSparkExit = importStagedSparkExit
        self.discardStagedSparkExit = discardStagedSparkExit
        self.stagedSparkExitState = stagedSparkExitState
        self.restoreExitBackup = restoreExitBackup
        self.isSparkExitActive = isSparkExitActive
        self.paykitStores = paykitStores
        self.contactPhotos = contactPhotos
        self.putMerged = putMerged
        self.mergeStoredCopy = mergeStoredCopy
        self.applyWalletAdditions = applyWalletAdditions
        self.walletAdmission = walletAdmission
        self.walletRestoreGate = walletRestoreGate
        self.fetchBackup = fetchBackup
        self.connectionRecovery = connectionRecovery
        self.backupData = backupData
        self.usdtRecoveryBackup = usdtRecoveryBackup
        legacyPaykitStorage = legacyPaykit
        self.onchainAttempts = onchainAttempts
        self.attemptWallet = attemptWallet
        self.uploadBackup = uploadBackup
        self.waitForBackupDelay = waitForBackupDelay
        self.waitForTemporaryFailureDelay = waitForTemporaryFailureDelay
        self.waitForScheduledBackupCompletion = waitForScheduledBackupCompletion
        self.waitForForegroundRecoveryTimeout = waitForForegroundRecoveryTimeout
        let statuses = getAllBackupStatuses()
        var clearedStatuses = statuses
        for category in BackupCategory.allCases {
            if let status = clearedStatuses[category], status.running {
                clearedStatuses[category] = BackupItemStatus(
                    synced: status.synced,
                    required: status.required,
                    running: false
                )
            }
        }
        if clearedStatuses != statuses {
            saveBackupStatuses(clearedStatuses)
        }

        backupStatusesSubject.send(clearedStatuses)

        paykitRecordsListener = PaykitWalletBackupStore.walletBackupDataChangedPublisher
            .sink { @Sendable [weak self] _ in
                guard let self, !self.shouldSkipBackup() else { return }
                markObservedBackupRequired(category: .wallet)
            }
    }

    // MARK: - Constants

    private static let backupFailureCheckInterval: TimeInterval = 60.0 // 1 minute
    private static let failedBackupCheckTime: UInt64 = 30 * 60 // 30 minutes in seconds
    private static let failedBackupNotificationInterval: UInt64 = 10 * 60 // 10 minutes in seconds

    // MARK: - Public Methods

    /// Sets the wiping flag to prevent backups during wipe operations
    func setWiping(_ isWiping: Bool) {
        stateQueue.sync {
            if isWiping, !self.isWiping {
                wipeGeneration &+= 1
            }
            self.isWiping = isWiping
        }
    }

    private func captureWipeGeneration() throws -> UInt64 {
        try stateQueue.sync {
            guard !isWiping else { throw CancellationError() }
            return wipeGeneration
        }
    }

    private func requireWipeGeneration(_ generation: UInt64) throws {
        try stateQueue.sync {
            guard !isWiping, wipeGeneration == generation else { throw CancellationError() }
        }
    }

    @MainActor
    @discardableResult
    func setAppActive(_ isActive: Bool) -> Task<Void, Never>? {
        let observingAtEntry = isObserving
        let (shouldRecover, generation) = stateQueue.sync {
            backupFailureNotificationGate.setActive(isActive)
            return (isActive && backupFailureNotificationGate.beginForegroundRecovery(), schedulingGeneration)
        }

        guard shouldRecover else { return nil }
        return Task {
            await waitForForegroundRetries(generation: generation, observingAtEntry: observingAtEntry)
            self.stateQueue.sync {
                self.backupFailureNotificationGate.endForegroundRecovery()
            }
            let shouldCheck = self.stateQueue.sync {
                self.schedulingGeneration == generation && self.backupFailureNotificationGate.shouldCheckForFailedBackups(
                    isObserving: self.isObserving
                )
            }

            guard shouldCheck else { return }
            self.checkForFailedBackups()
        }
    }

    private func waitForForegroundRetries(generation: UInt64, observingAtEntry: Bool) async {
        let (settled, finish) = AsyncStream<Void>.makeStream()
        // Bound alert suppression, not the uploads: an FFI write may ignore cancellation.
        Task {
            await self.retryPendingBackups(generation: generation, observingAtEntry: observingAtEntry)
            finish.finish()
        }
        let timeout = Task {
            do {
                try await self.waitForForegroundRecoveryTimeout()
                try Task.checkCancellation()
                finish.finish()
            } catch {}
        }
        for await _ in settled {}
        timeout.cancel()
    }

    private func retryPendingBackups(generation: UInt64, observingAtEntry: Bool) async {
        let tasks = try? await ServiceQueue.background(.backup) { [self] in
            guard observingAtEntry, !isStoppingBackups, generation == currentSchedulingGeneration,
                  let wipeGeneration = try? captureWipeGeneration()
            else {
                return [Task<BackupOutcome, Never>]()
            }
            return BackupCategory.allCases.compactMap { category -> Task<BackupOutcome, Never>? in
                guard category != .lightningConnections, !shouldSkipBackup(category: category) else { return nil }
                let status = getBackupStatus(category: category)
                guard status.isRequired, !status.running,
                      backupJobs[category] == nil, runningBackupTasks[category] == nil
                else { return nil }

                let task = Task {
                    let outcome = await self.runBackup(category: category, isScheduled: true, wipeGeneration: wipeGeneration)
                    if outcome.canRetryPendingBackup, !Task.isCancelled, self.getBackupStatus(category: category).isRequired {
                        await self.scheduleBackup(category: category, generation: generation, initialOutcome: outcome)
                    }
                    return outcome
                }
                runningBackupTasks[category] = task
                return task
            }
        }
        for task in tasks ?? [] {
            _ = await task.value
        }
    }

    @MainActor
    @discardableResult
    func startObservingBackups() -> Task<Void, Never>? {
        let previous = observationTask
        let listeners = makeDataStoreListeners()
        let starting = Task {
            await previous?.value
            guard !shouldSkipBackup(), !isObserving else { return }
            isObserving = true
            Logger.debug("Start observing backup statuses and data store changes", context: "BackupService")
            dataStoreListeners.formUnion(listeners)
            startBackupStatusObservers()
            startPeriodicBackupFailureCheck()

            // Spark's exit data signals are missed while observing is stopped, as it is while the node stops and Spark
            // stays connected: mark it when the exit data changed since it was last marked, not on every restart.
            let version = SparkManager.shared.exitStateVersion
            if stateQueue.sync(execute: { sparkExitMark.claim(version: version) }) {
                markBackupRequired(category: .sparkExit)
            }
            if paykitStores.needsBackup {
                markBackupRequired(category: .paykitStore)
            }

            // Registered in the step that checks the generation, so a stop either runs first or finds the merge to wait
            // for. A new merge waits for one an earlier stop cancelled, so waiting for the latest waits for both.
            let generation = currentSchedulingGeneration
            try? await ServiceQueue.background(.backup) {
                guard !self.isStoppingBackups, self.currentSchedulingGeneration == generation else { return }
                let previous = self.startupMergeTask
                self.startupMergeTask = Task {
                    await previous?.value
                    await self.mergeStoredCopiesWithRetry(generation: generation)
                }
            }
        }
        observationTask = starting
        return starting
    }

    @MainActor
    func stopObservingBackups() async {
        await requestStopObservingBackups().value
    }

    @MainActor
    @discardableResult
    func requestStopObservingBackups() -> Task<Void, Never> {
        let previous = observationTask
        let stopping = Task {
            await previous?.value
            isObserving = false
            statusListeners.removeAll()
            periodicCheckTask?.cancel()
            periodicCheckTask = nil

            let tasks = try? await ServiceQueue.background(.backup) {
                self.stateQueue.sync { self.schedulingGeneration &+= 1 }
                self.isStoppingBackups = true
                let scheduled = Array(self.backupJobs.values)
                let running = Array(self.runningBackupTasks.values)
                for (category, job) in self.backupJobs {
                    job.cancel()
                    self.clearScheduledBackupStatus(category: category)
                }
                self.backupJobs.removeAll()
                running.forEach { $0.cancel() }
                // A merge still writing would put the old wallet's rows back after a wipe, so a stop cancels and waits for it.
                self.startupMergeTask?.cancel()
                return (scheduled, running, self.startupMergeTask)
            }
            // Cleanup uses the backup queue too, so drain outside it before a replacement starts.
            if let (scheduled, running, merge) = tasks {
                for task in scheduled {
                    await task.value
                }
                for task in running {
                    _ = await task.value
                }
                await merge?.value
            }
            await walletBackupWriter.waitUntilIdle()
            await usdtBackupWriter.waitUntilIdle()
            dataStoreListeners.removeAll()
            try? await ServiceQueue.background(.backup) {
                self.isStoppingBackups = false
            }
            Logger.debug("Stopped observing backup statuses and data store changes", context: "BackupService")
        }
        observationTask = stopping
        return stopping
    }

    @discardableResult
    func triggerBackup(category: BackupCategory) async -> BackupOutcome {
        await triggerBackup(category: category, isScheduled: false)
    }

    private func triggerBackup(category: BackupCategory, isScheduled: Bool, waitForExisting: Bool = false,
                               generation: UInt64? = nil) async -> BackupOutcome
    {
        guard let wipeGeneration = try? captureWipeGeneration() else { return .failed }
        while !Task.isCancelled {
            // The run starts on the backup queue before this caller resumes; a cancel in between must still reach it.
            let cancellation = BackupRunCancellation()
            let admission = try? await withTaskCancellationHandler {
                try await ServiceQueue.background(.backup) { [self] () -> (
                    task: Task<BackupOutcome, Never>?,
                    owned: Bool,
                    stopping: Bool
                ) in
                    try requireWipeGeneration(wipeGeneration)
                    if let generation, generation != currentSchedulingGeneration {
                        return (nil, false, false)
                    }
                    guard !isStoppingBackups else { return (nil, false, true) }
                    if let existing = runningBackupTasks[category] {
                        return (waitForExisting ? existing : nil, false, false)
                    }
                    let task = Task { await self.runBackup(category: category, isScheduled: isScheduled, wipeGeneration: wipeGeneration) }
                    runningBackupTasks[category] = task
                    cancellation.attach(task)
                    return (task, true, false)
                }
            } onCancel: {
                cancellation.cancel()
            }
            guard let admission else { return .failed }
            if admission.stopping, !isScheduled {
                await waitForObservationTransition()
                continue
            }
            guard let backupTask = admission.task else { return .busy }
            return await withTaskCancellationHandler {
                await backupTask.value
            } onCancel: {
                if admission.owned {
                    backupTask.cancel()
                }
            }
        }
        return .failed
    }

    @MainActor
    private func waitForObservationTransition() async {
        await observationTask?.value
    }

    private func runBackup(category: BackupCategory, isScheduled: Bool, wipeGeneration: UInt64) async -> BackupOutcome {
        let generation = currentSchedulingGeneration
        Logger.debug("Backup starting for: '\(category.rawValue)'", context: "BackupService")
        var outcome = BackupOutcome.failed
        var requiredAtStart: UInt64 = 0
        var versionAtStart: UInt64 = 0
        let backupTime = UInt64(Date().timeIntervalSince1970)
        updateBackupStatus(category: category) { status in
            // Retrying must not restart the age of a backup that is already overdue.
            requiredAtStart = status.isRequired ? status.required : max(status.required, status.synced + 1, backupTime)
            versionAtStart = self.backupVersions[category, default: 0]
            return BackupItemStatus(synced: status.synced, required: requiredAtStart, running: true)
        }

        do {
            try Task.checkCancellation()
            try requireWipeGeneration(wipeGeneration)
            if isScheduled, shouldSkipBackup(category: category) {
                throw CancellationError()
            }
            if category == .usdt, backupData == nil {
                try await backupUsdtRecoveryIfPresent()
            } else if category == .wallet {
                if isScheduled {
                    try await writeWalletBackup()
                } else {
                    try await persistWalletBackup()
                }
            } else if category == .sparkExit {
                // A restore that couldn't read the remote backup is tried again first, and blocks replacing it until then.
                if defaults.bool(forKey: Self.sparkExitRestorePendingKey) {
                    await restoreSparkExit()
                }
                guard !defaults.bool(forKey: Self.sparkExitRestorePendingKey) else { throw SparkExitBackupError.restorePending }
                // Restored exit data Spark couldn't import yet lives only in the remote backup, so nothing replaces it, unless
                // Spark can never import it: then a copy of it is set aside and fresh exports go up again.
                switch await importStagedSparkExit() {
                case .pending:
                    throw SparkExitBackupError.restorePending
                case .rejected:
                    var isReplacedRemotely = false
                    let staged = try await stagedSparkExitState()
                    if let staged {
                        let copy = try await rejectedSparkExitCopy(staged: staged)
                        try await setAsideRejectedSparkExit(copy.data)
                        isReplacedRemotely = copy.isReplacedRemotely
                    }
                    // Another device replaced the backup with exit data this one never read, so it is restored before
                    // anything replaces it; noted before the staged copy goes, so a stop in between still restores it.
                    if isReplacedRemotely {
                        defaults.set(true, forKey: Self.sparkExitRestorePendingKey)
                    }
                    if let staged {
                        await discardStagedSparkExit(staged)
                    }
                    if isReplacedRemotely {
                        await restoreSparkExit()
                        throw SparkExitBackupError.restorePending
                    }
                case .nothingStaged, .imported:
                    break
                }
                // An active exit defers the upload and keeps this category required; it never counts as backed up.
                guard await !isSparkExitActive() else { throw CancellationError() }
                // Nothing to back up until Spark connects, which marks this category required again.
                if let data = try await sparkExitBackupData() {
                    guard await !isSparkExitActive() else { throw CancellationError() }
                    try Task.checkCancellation()
                    try requireWipeGeneration(wipeGeneration)
                    if isScheduled, shouldSkipBackup(category: category) {
                        throw CancellationError()
                    }
                    try await uploadBackup(category.rawValue, data)
                }
            } else if category == .paykitStore {
                try await backUpPaykitStore(wipeGeneration: wipeGeneration)
            } else {
                if category == .metadata {
                    try await prepareMetadataBackup(generation: generation)
                }
                let build = { [self] () async throws -> Data in
                    let data = try await getBackupDataBytes(category: category)
                    try Task.checkCancellation()
                    try requireWipeGeneration(wipeGeneration)
                    // A scheduled write stops for a wipe or restore before the metadata check would defer and retry it.
                    if isScheduled, shouldSkipBackup(category: category) {
                        throw CancellationError()
                    }
                    if category == .metadata {
                        try requireMetadataBackupReady()
                    }
                    return data
                }
                if let putMerged, Self.mergedCategories.contains(category) {
                    let merged = MergedStoredCopy()
                    let stored = try await putMerged(category.rawValue, mergedCopy(category), { [self] in
                        try Task.checkCancellation()
                        try requireWipeGeneration(wipeGeneration)
                        if isScheduled, shouldSkipBackup(category: category) {
                            throw CancellationError()
                        }
                        _ = try await mergeStored(category: category, data: $0, wipeGeneration: wipeGeneration)
                        merged.set($0)
                    }, { [self] in
                        let mergedSince = stateQueue.sync {
                            if category == .metadata {
                                metadataBuildsRunning += 1
                            }
                            return mergedTagRowLog.count
                        }
                        defer {
                            if category == .metadata {
                                stateQueue.sync {
                                    metadataBuildsRunning -= 1
                                    if metadataBuildsRunning == 0 {
                                        mergedTagRowLog.removeAll()
                                    }
                                }
                            }
                        }
                        // Read before the snapshot, so a sign-out or profile deletion under way, or one during the activity upload
                        // below, stops the write instead of uploading the profile it removed.
                        let sessionRevision = await PubkyProfileManager.settledSessionRevision
                        if category == .metadata, sessionRevision == nil {
                            throw MetadataBackupError.sessionChanged
                        }
                        let data = try await build()
                        if category == .metadata {
                            try await keepDroppedTagRowsBackedUp(snapshot: data, mergedSince: mergedSince, wipeGeneration: wipeGeneration)
                            // The activity upload can outlast a wipe, restore or pending wallet backup starting.
                            try requireWipeGeneration(wipeGeneration)
                            if isScheduled, shouldSkipBackup(category: category) {
                                throw CancellationError()
                            }
                            guard await PubkyProfileManager.settledSessionRevision == sessionRevision else {
                                throw MetadataBackupError.sessionChanged
                            }
                            try requireMetadataBackupReady()
                            return try BackupMerge.keepingOwnMetadataState(merged: merged.applied(to: data, category: category), local: data)
                        }
                        return data
                    })
                    try setMergedCopy(stored, category: category, wipeGeneration: wipeGeneration)
                } else {
                    try await uploadBackup(category.rawValue, build())
                }
                if category == .metadata {
                    // One that fails leaves this category required, so the retry brings the photos with it.
                    try await contactPhotos.backUp {
                        try Task.checkCancellation()
                        try requireWipeGeneration(wipeGeneration)
                        if isScheduled, shouldSkipBackup(category: category) {
                            throw CancellationError()
                        }
                    }
                }
            }
            try requireWipeGeneration(wipeGeneration)
            updateBackupStatus(category: category) { status in
                let changed = self.backupVersions[category, default: 0] != versionAtStart
                return BackupItemStatus(
                    synced: changed ? min(requiredAtStart, status.required - 1) : max(requiredAtStart, backupTime),
                    required: status.required,
                    running: false
                )
            }
            outcome = .completed
            Logger.info("Backup succeeded for: '\(category.rawValue)'", context: "BackupService")
        } catch is CancellationError {
            updateBackupStatus(category: category) { status in
                BackupItemStatus(
                    synced: status.synced,
                    required: status.required,
                    running: false
                )
            }
        } catch {
            updateBackupStatus(category: category) { status in
                BackupItemStatus(synced: status.synced, required: status.required, running: false)
            }
            if case MetadataBackupError.activityTemporarilyUnavailable = error {
                outcome = .temporarilyUnavailable
                Logger.warn("Metadata backup deferred until the activity backup holds the merged tags", context: "BackupService")
            } else if case MetadataBackupError.deferred = error {
                outcome = .busy
                Logger.debug("Metadata backup deferred until wallet restoration and backup complete", context: "BackupService")
            } else if case PaykitStoreBackups.Unavailable.payScreenOpen = error {
                outcome = .busy
                Logger.debug("Paykit store backup deferred while the pay screen is open", context: "BackupService")
            } else if error is PaykitStoreBackups.Unavailable {
                outcome = .temporarilyUnavailable
            } else if error is SparkExitBackupError {
                // Backs off like an unreachable server: retrying every few seconds refetches several MB each time.
                outcome = .temporarilyUnavailable
                Logger.warn("Spark exit backup deferred until its restore reads the remote backup", context: "BackupService")
            } else if error is WalletBackupSnapshotError {
                outcome = .snapshotChanged
                Logger.warn("Wallet backup deferred after three changing snapshots", context: "BackupService")
            } else if Self.isTemporaryBackupFailure(error) {
                outcome = .temporarilyUnavailable
                Logger.warn("Backup temporarily unavailable for: '\(category.rawValue)'", context: "BackupService")
            } else {
                if case MetadataBackupError.walletBackupFailed = error {
                    outcome = .walletDependencyFailed
                }
                Logger.error("Backup failed for: '\(category.rawValue)': \(error)", context: "BackupService")
                checkForFailedBackups()
            }
        }
        _ = try? await ServiceQueue.background(.backup) { self.runningBackupTasks.removeValue(forKey: category) }
        if category == .wallet, outcome == .completed {
            await resumeMetadataAfterWalletBackup(generation: generation)
        } else if category == .metadata, outcome == .walletDependencyFailed {
            await resumeMetadataAfterWalletBackup(generation: generation)
        }
        return outcome
    }

    // MARK: - Paykit store

    /// The Paykit app the wallet backup keeps for `identity`, nil when it keeps none that can be read. Throws when the backup
    /// can't be reached, which says nothing about what it holds.
    func storedPaykitStore(of identity: Data) async throws -> PaykitStoreBackup.Store? {
        do {
            return try await readablePaykitStore(of: identity)
        } catch let refusal as PaykitStoreBackup.Refusal {
            Logger.warn("Paykit's store not read from the backup: \(refusal)", context: "BackupService")
            return nil
        }
    }

    /// As `storedPaykitStore`, but also throws for a backup that a later version of the app wrote, which this one can only read once
    /// it is updated.
    func readablePaykitStore(of identity: Data) async throws -> PaykitStoreBackup.Store? {
        try await storedPaykitStores().store(of: identity)
    }

    /// Adds what another phone keeps for Paykit in the wallet backup, such as the signer ID it carries on with.
    func addStoredPaykitRecords(to records: PaykitWalletBackupStore = .keychain) async throws {
        let wipeGeneration = try captureWipeGeneration()
        guard let stored = try await fetchBackup(BackupCategory.wallet.rawValue),
              let paykitWallet = try? JSONDecoder().decode(WalletBackupV1.self, from: stored).paykitWallet
        else { return }
        try requireWipeGeneration(wipeGeneration)
        try records.update { $0.add(paykitWallet) }
    }

    /// Puts the open wallet's store in the stored copy, which keeps those of other identities. One that must not go there
    /// leaves the stored copy as it is and isn't tried again before its next change.
    private func backUpPaykitStore(wipeGeneration: UInt64) async throws {
        guard putMerged != nil, let taken = try await paykitStores.take() else { return }
        do {
            try await changePaykitStores(storedPaykitStores(), wipeGeneration: wipeGeneration) { [paykitStores] in
                // Another phone took over meanwhile, so the stored copy is its.
                guard !PaykitWalletPause.shared.stands else { throw CancellationError() }
                try $0.set(taken.store, of: taken.identity)
                try paykitStores.willStore(taken)
            }
            paykitStores.stored(taken)
        } catch let refusal as PaykitStoreBackup.Refusal where [.newerVersion, .olderStore].contains(refusal) {
            Logger.warn("Paykit's store not backed up: \(refusal)", context: "BackupService")
        } catch PaykitStoreBackup.Refusal.tooLarge {
            paykitStores.refusedAsTooLarge()
            throw PaykitStoreBackup.Refusal.tooLarge
        }
        try requireWipeGeneration(wipeGeneration)
        paykitStores.settled(taken)
    }

    /// Takes the app of a deleted profile out of the stored copy, unless another phone backed it up further on than `cursor`.
    /// Tried once: while the server can't be reached it stays there, and a wallet restored with it finds that the app left and
    /// enrolls a new one.
    func removePaykitStore(appId: Data, of identity: Data, readTo cursor: PaykitStoreBackup.Cursor) async {
        do {
            let wipeGeneration = try captureWipeGeneration()
            // An upload still under way would put it back.
            _ = await (try? ServiceQueue.background(.backup) { self.runningBackupTasks[.paykitStore] })?.value
            var stored = try await storedPaykitStores()
            guard stored.remove(appId: appId, of: identity, readTo: cursor) else { return }
            try await changePaykitStores(stored, wipeGeneration: wipeGeneration) {
                _ = $0.remove(appId: appId, of: identity, readTo: cursor)
            }
        } catch {
            Logger.warn("The Paykit store of a deleted profile stays in the backup: \(error)", context: "BackupService")
        }
    }

    /// Writes `stored`, or the copy the server holds by then, back with `change` made to it.
    private func changePaykitStores(
        _ stored: PaykitStoreBackup, wipeGeneration: UInt64, _ change: @escaping @Sendable (inout PaykitStoreBackup) throws -> Void
    ) async throws {
        guard let putMerged else { return }
        // The server's client hands each stored copy to `merge` only once, also when nothing was written after it.
        let backup = OSAllocatedUnfairLock(initialState: stored)
        _ = try await putMerged(BackupCategory.paykitStore.rawValue, MergedCopy(version: 0, digest: nil), { stored in
            let stored = try PaykitStoreBackup(stored: stored)
            backup.withLock { $0 = stored }
        }, { [self] in
            try Task.checkCancellation()
            try requireWipeGeneration(wipeGeneration)
            return try backup.withLock {
                try change(&$0)
                return try $0.encoded()
            }
        })
    }

    /// Read from the server. A copy that doesn't decrypt counts as an empty one, as `putMerged` takes it.
    private func storedPaykitStores() async throws -> PaykitStoreBackup {
        do {
            return try await fetchBackup(BackupCategory.paykitStore.rawValue).map(PaykitStoreBackup.init(stored:)) ?? PaykitStoreBackup()
        } catch VssError.GetError {
            // The client gives this error only for a copy that doesn't decrypt.
            Logger.warn("Paykit's store in the backup can't be decrypted", context: "BackupService")
            return PaykitStoreBackup()
        }
    }

    /// For a wallet about to be deleted, while its Paykit app is still open.
    func backUpChangedPaykitStore() async {
        // An upload that ran already may be of the store before its last change.
        for _ in 0 ..< 2 where paykitStores.needsBackup {
            guard await triggerBackup(category: .paykitStore, isScheduled: false, waitForExisting: true) == .completed else { return }
        }
    }

    private func prepareMetadataBackup(generation: UInt64) async throws {
        try Task.checkCancellation()
        guard !shouldSkipBackup(), !hasPendingWalletRestore() else { throw MetadataBackupError.deferred }
        if getBackupStatus(category: .wallet).isRequired {
            let outcome = await triggerBackup(category: .wallet, isScheduled: true, waitForExisting: true, generation: generation)
            try Task.checkCancellation()
            if outcome == .temporarilyUnavailable {
                throw MetadataBackupError.walletTemporarilyUnavailable
            }
            guard outcome == .completed else {
                if outcome == .busy || outcome == .snapshotChanged {
                    throw MetadataBackupError.deferred
                }
                throw MetadataBackupError.walletBackupFailed
            }
        }
        try requireMetadataBackupReady()
    }

    private func requireMetadataBackupReady() throws {
        try Task.checkCancellation()
        guard !shouldSkipBackup(), !hasPendingWalletRestore(), !getBackupStatus(category: .wallet).isRequired else {
            throw MetadataBackupError.deferred
        }
    }

    static func isTemporaryBackupFailure(_ error: Error) -> Bool {
        switch error {
        case let error as AppError:
            return error.underlyingError is VssBackupClient.SetupTimeout
        case is VssMergeConflict, is VssSetupSupersededError,
             VssMergeError.OutcomeUnknown, VssMergeError.Unavailable, VssMergeError.ClientNotInitialized:
            return true
        case MetadataBackupError.walletTemporarilyUnavailable, MetadataBackupError.sessionChanged,
             PubkyError.ConcurrentUpdate, PubkyError.Transport,
             VssError.ConnectionError, VssError.NetworkError, VssError.StoreError, VssError.PutError:
            return true
        case let VssError.UnknownError(details):
            return isVssRequestSendFailure(details, pathSuffixes: vssBackupRequestPaths)
        case let VssError.AuthError(details):
            let prefix = "error performing external request: "
            let requestFailure = details.hasPrefix(prefix) ? String(details.dropFirst(prefix.count)) : details
            // The VSS library gives up on LNURL-auth after its deadline; the next attempt may get through. From 0.5.26-rc12
            // it cuts the signed callback URL out of a failed sign-in request, leaving "error sending request".
            return requestFailure == "LNURL authentication timed out" || requestFailure == "error sending request"
                || isVssRequestSendFailure(requestFailure)
        default:
            return false
        }
    }

    /// The VSS requests a backup upload sends: the plain store, read, list and delete calls.
    private static let vssBackupRequestPaths = ["/putObjects", "/getObject", "/listKeyVersions", "/deleteObject"]

    private static func isVssRequestSendFailure(_ details: String, pathSuffixes: [String]? = nil) -> Bool {
        let prefix = "error sending request for url ("
        let invalidHostCharacters = CharacterSet.whitespacesAndNewlines.union(.controlCharacters)
            .union(CharacterSet(charactersIn: "/%@?#\\"))
        guard details.hasPrefix(prefix), details.hasSuffix(")"),
              let url = URLComponents(string: String(details.dropFirst(prefix.count).dropLast()), encodingInvalidCharacters: false),
              url.scheme == "http" || url.scheme == "https",
              let host = url.host, !host.isEmpty, host.rangeOfCharacter(from: invalidHostCharacters) == nil,
              (0 ... 65535).contains(url.port ?? 0),
              url.url != nil
        else { return false }
        if host.hasPrefix("[") {
            guard host.hasSuffix("]"), IPv6Address(String(host.dropFirst().dropLast())) != nil else { return false }
        } else if host.contains(":") || host.contains("[") || host.contains("]") {
            return false
        }
        return pathSuffixes.map { $0.contains { url.path.hasSuffix($0) } } ?? true
    }

    func persistWalletBackup() async throws {
        do {
            try await writeWalletBackup()
        } catch {
            markBackupRequired(category: .wallet, schedule: !(error is CancellationError))
            throw error
        }
    }

    /// Backs up the wallet before an address just recorded as a contact's is sent to them, so a restore still knows whose it
    /// is. Waits no longer than `timeout`: while the backup server can't be reached the address goes out all the same, and
    /// the backup stays due. True when a backup with the address was completed in that time.
    func backUpWalletBeforeSending(within timeout: Duration = .seconds(3)) async -> Bool {
        // One already under way may have read the wallet before the address was recorded, so it is only waited for. The next
        // holds the address, whatever else changes in the wallet meanwhile.
        let earlier = try? await ServiceQueue.background(.backup) { [self] in runningBackupTasks[.wallet] }
        markBackupRequired(category: .wallet)
        let (results, end) = AsyncStream<Bool>.makeStream()
        Task {
            _ = await earlier?.value
            let outcome = await triggerBackup(category: .wallet, isScheduled: true, waitForExisting: true)
            end.yield(outcome == .completed)
            end.finish()
        }
        let deadline = Task {
            try? await Task.sleep(for: timeout)
            end.finish()
        }
        defer { deadline.cancel() }
        return await results.first { _ in true } ?? false
    }

    func persistUsdtRecoveryBackup(snapshot: String) async throws {
        markBackupRequired(category: .usdt, schedule: false)
        do {
            try await usdtBackupWriter.write {
                guard !self.isWipingOrRestoringUsdt() else { throw UsdtError.BackupUnavailable }
                let wipeGeneration = try self.captureWipeGeneration()
                try Task.checkCancellation()
                try self.requireWipeGeneration(wipeGeneration)
                try await self.usdtRecoveryBackup.persist(snapshot: snapshot)
            }
        } catch {
            markBackupRequired(category: .usdt, schedule: !(error is CancellationError))
            throw error
        }
    }

    private func isWipingOrRestoringUsdt() -> Bool {
        stateQueue.sync { isWiping } || UsdtRecoveryRestoreGate.isPending
    }

    private func backupUsdtRecoveryIfPresent() async throws {
        guard backupData == nil else { return }
        guard let wallet = await usdtWallet else { throw UsdtError.BackupUnavailable }
        try await usdtBackupWriter.write {
            guard !self.isWipingOrRestoringUsdt() else { throw UsdtError.BackupUnavailable }
            let wipeGeneration = try self.captureWipeGeneration()
            let tracker = WalletBackupChangeTracker(changes: UsdtWalletManager.walletBackupDataChangedPublisher)
            let snapshot = try await tracker.capture { try await wallet.backupSnapshot() }
            try Task.checkCancellation()
            guard !self.isWipingOrRestoringUsdt() else { throw UsdtError.BackupUnavailable }
            try self.requireWipeGeneration(wipeGeneration)
            if let snapshot {
                try await self.usdtRecoveryBackup.persist(snapshot: snapshot)
            }
        }
    }

    /// Writes the wallet backup. The scheduler calls this directly and retries by its own rules, so its failure does not
    /// schedule another attempt; `persistWalletBackup` marks the wallet required again for every other caller.
    /// Writes the wallet backup, merging another device's stored copy first. The other copy's keys this device has no
    /// value for travel only in the write that merged that copy: a later write finds it seen and uploads this device's
    /// own copy, so from there those keys follow the last writer.
    private func writeWalletBackup() async throws {
        try await walletBackupWriter.write {
            guard !self.shouldSkipBackup() else { throw UsdtError.BackupUnavailable }
            let wipeGeneration = try self.captureWipeGeneration()
            let build = { () async throws -> Data in
                let data = try await self.getBackupDataBytes(category: .wallet)
                try Task.checkCancellation()
                guard !self.shouldSkipBackup() else { throw UsdtError.BackupUnavailable }
                try self.requireWipeGeneration(wipeGeneration)
                return data
            }
            guard let putMerged = self.putMerged else {
                try await self.uploadBackup(BackupCategory.wallet.rawValue, build())
                return
            }
            let merged = MergedStoredCopy()
            let stored = try await putMerged(BackupCategory.wallet.rawValue, self.mergedCopy(.wallet), { stored in
                let local = try await LocalMergeStateUnavailable.wrapping(build)
                let mergedData = try Self.mergeJson(.wallet, local: local, stored: stored)
                try await LocalMergeStateUnavailable.wrapping {
                    try await self.applyWalletAdditions(BackupMerge.walletAdditions(merged: mergedData, local: local, stored: stored))
                }
                merged.set(stored)
            }, {
                let local = try await build()
                return try BackupMerge.keepingOwnWalletState(merged: merged.applied(to: local, category: .wallet), local: local)
            })
            try self.setMergedCopy(stored, category: .wallet, wipeGeneration: wipeGeneration)
        }
    }

    /// Merges another device's copy into this device's by the shared client's field rules. The merged copy keeps this
    /// device's value of every field the rules don't merge, and the keys only the other copy has.
    fileprivate static func mergeJson(_ category: BackupCategory, local: Data, stored: Data) throws -> Data {
        try vssMergeJson(category: category.rawValue, local: local, stored: stored)
    }

    /// Applies what another device's WALLET copy adds to the fields the merge rules merge. Each store writes, and marks
    /// the wallet for backup, only when a value changes.
    static func applyMergedWallet(
        _ additions: BackupMerge.WalletAdditions,
        transfers: TransferStorage = .shared,
        reservations: ReceiveAddressReservationStore = .shared,
        paykitWallet: PaykitWalletBackupStore = .keychain,
        attempts: OnchainSendAttemptService = .shared,
        legacyPaykit: LegacyPaykitWalletBackup.Storage = .keychain,
        defaults: UserDefaults = .standard,
        monitorOnNode: @escaping SettingsViewModel.MonitorOnNode = {
            try await LightningService.shared.addAddressTypeToMonitor($0, isCurrent: $1)
        }
    ) async throws {
        guard !additions.isEmpty else { return }
        let isCurrent = await reservations.walletCheck()
        if !additions.transfers.isEmpty {
            let claimed = await MainActor.run { () -> Set<String>? in
                guard let balances = LightningService.shared.balances else { return nil }
                return Set(balances.lightningBalances.map(\.channelIdString))
                    .union(balances.pendingBalancesFromChannelClosures.compactMap(\.sweepChannelId))
            }
            try transfers.insertMissingOrSettled(additions.transfers, claimedChannelIds: claimed)
        }
        let addressTypes = await reservations.newlyReservedAddressTypes(
            in: additions.reservedReceiveIndexCeilings, givenAddresses: additions.givenAddresses,
            legacyPublicAddresses: additions.legacyPublicAddresses
        )
        // Before the reservations are saved, so a stop in between can't leave a type unwatched for good.
        await SettingsViewModel.shared.ensureMonitoring(addressTypes)
        await reservations.mergeBackup(
            additions.reservedReceiveIndexCeilings,
            givenAddresses: additions.givenAddresses,
            legacyPublicAddresses: additions.legacyPublicAddresses
        )
        // On its own, so a node that is busy or not running never holds up the backup. A wipe doesn't wait for it.
        Task.detached {
            await SettingsViewModel.shared.monitorOnRunningNode(addressTypes, isCurrent: isCurrent, monitor: monitorOnNode)
            // This node may not have reached the addresses the other device reserved.
            await reservations.revealReserved(isCurrent: isCurrent)
        }
        if !additions.legacyPaykitState.isEmpty || additions.legacyPaykitSdkState != nil {
            try await LegacyPaykitWalletBackup.add(
                additions.legacyPaykitState, sdkState: additions.legacyPaykitSdkState, sending: attempts.blockingAttempt(), to: legacyPaykit
            )
        }
        let accountIndexes = additions.highestWatchOnlyAccountIndexes
        if !accountIndexes.isEmpty {
            // UserDefaults is thread safe; the main actor serializes this write with the account manager's own.
            nonisolated(unsafe) let watchOnlyDefaults = defaults
            try await MainActor.run { try WatchOnlyAccountStore.raiseHighestAccountIndexes(accountIndexes, defaults: watchOnlyDefaults) }
        }
        // Last, as the wallet it may open reads the rest.
        var hasNewSignerId = false
        try paykitWallet.update {
            let own = $0
            $0.add(additions.paykitWallet)
            hasNewSignerId = !$0.hasSignerIds(of: own)
        }
        try PaykitBackedUpRecords(
            saved: paykitWallet, usdtContacts: PaykitUsdtContacts(defaults: defaults), receipts: PaykitRestoredReceipts(defaults: defaults)
        ).restorePayments()
        if hasNewSignerId {
            // A second phone's first open lacks the signer ID until now. An open wallet stays as it is.
            await PubkyProfileManager.startPaykitWallet()
        }
        Logger.info("Merged another device's wallet backup: \(additions.transfers.count) transfers", context: "BackupService")
    }

    func hasPendingWalletRestore() -> Bool {
        if UsdtRecoveryRestoreGate.isPending {
            return true
        }
        do {
            return try walletRestoreGate.hasPendingRestore()
        } catch {
            Logger.error("Failed to read pending wallet restore state: \(error)", context: "BackupService")
            return true
        }
    }

    /// Performs full restore from latest backup
    func performFullRestoreFromLatestBackup() async throws {
        try await connectionRecoveryService.perform {
            try await self.walletAdmission.withWalletRestore {
                try await self.restoreLatestWalletBackup()
            }
        }
    }

    private func restoreLatestWalletBackup() async throws {
        if UsdtRecoveryRestoreGate.isPending, try !walletRestoreGate.hasPendingRestore() {
            try await restoreUsdtRecoveryAfterLegacyMigration()
            return
        }
        defer {
            setRestoring(false)
        }
        try await prepareForRestore()

        Logger.debug("Full restore starting", context: "BackupService")

        do {
            _ = try await connectionRecoveryService.restoreRequired(gate: walletRestoreGate) { [self] retainedWalletBackup in
                try UsdtRecoveryRestoreGate.begin()
                await usdtWallet?.pauseForRecoveryRestore()
                await usdtBackupWriter.waitUntilIdle()
                await walletBackupWriter.waitUntilIdle()
                VssStoreIdProvider.shared.clearCache()
                await VssBackupClient.shared.reset()
                let walletData: Data? = if let retainedWalletBackup {
                    retainedWalletBackup
                } else {
                    try await fetchBackup(BackupCategory.wallet.rawValue)
                }
                if let walletData {
                    try walletRestoreGate.retain(walletData)
                }
                let usdtPayments = try await restoreUsdtRecovery(legacyWallet: walletData)
                return try await performFullRestoreFromLatestBackup(retainedWalletBackup: walletData, legacyUsdtPayments: usdtPayments)
            }
            markRestoreComplete(category: .wallet)
            Logger.info("Full restore success", context: "BackupService")
        } catch {
            Logger.warn("Full restore error: \(error)", context: "BackupService")
            throw error
        }
    }

    private func prepareForRestore() async throws {
        let metadataTask = try await ServiceQueue.background(.backup) {
            self.setRestoring(true)
            return self.runningBackupTasks[.metadata]
        }
        // An admitted metadata upload must finish before imported exclusions can change its wallet dependency.
        _ = await metadataTask?.value
        try Task.checkCancellation()
    }

    func restoreAppCacheData(_ cache: AppCacheData) async throws {
        try await prepareForRestore()
        if let address = cache.onchainAddress, !address.isEmpty {
            markBackupRequired(category: .wallet, schedule: false)
        }
        await SettingsViewModel.shared.restoreAppCacheData(cache)
    }

    func restoreUsdtRecoveryAfterLegacyMigration() async throws {
        try await connectionRecoveryService.perform {
            try await self.walletAdmission.withWalletRestore {
                try await self.restoreLegacyUsdtRecovery()
            }
        }
    }

    private func restoreLegacyUsdtRecovery() async throws {
        let retained = try UsdtRecoveryRestoreGate.begin()
        _ = try await connectionRecoveryService.replay()
        await usdtWallet?.pauseForRecoveryRestore()
        await usdtBackupWriter.waitUntilIdle()
        await walletBackupWriter.waitUntilIdle()
        let legacyWallet: Data? = if let retained {
            retained
        } else {
            try await usdtRecoveryBackup.get(BackupCategory.wallet.rawValue)
        }
        if let legacyWallet {
            try UsdtRecoveryRestoreGate.retain(legacyWallet)
        }
        try await restoreUsdtRecovery(legacyWallet: legacyWallet)
    }

    /// Keeps the Paykit v0.1 fields of the wallet backup and the USDT payments the recovery records hold, and returns those
    /// payments for the wallet restore.
    @discardableResult
    private func restoreUsdtRecovery(legacyWallet: Data?) async throws -> [JSONValue] {
        let legacy = try legacyWallet.map { try JSONDecoder().decode(WalletBackupV1.self, from: $0) }
        let legacyPayments = try await usdtRecoveryBackup.restore(
            legacyWallet: legacy?.usdtWallet,
            restoreWallet: { snapshot in
                guard let wallet = await self.usdtWallet else { throw UsdtError.InvalidBackup }
                try await wallet.restoreBackup(snapshot)
            }
        )
        // Before the recovery counts as finished, so one that can't keep them runs again. The wallet backup can hold payments
        // no recovery record has.
        if legacyWallet != nil || !legacyPayments.isEmpty {
            try await LegacyPaykitWalletBackup.add(
                usdtPayments: legacyPayments, walletBackup: legacyWallet, sending: onchainAttempts.blockingAttempt(),
                to: legacyPaykitStorage
            )
        }
        _ = try await connectionRecoveryService.replay()
        try UsdtRecoveryRestoreGate.complete()
        await usdtWallet?.resumeAfterRecoveryRestore()
        markRestoreComplete(category: .usdt)
        return legacyPayments
    }

    private func performFullRestoreFromLatestBackup(retainedWalletBackup: Data?, legacyUsdtPayments: [JSONValue]) async throws -> Bool {
        do {
            try await performRestore(category: .settings) { dataBytes in
                let payload = try SettingsBackupV1.decode(from: dataBytes)
                let settings = try await connectionRecoveryService.mergeRestoredSettings(payload.settings)
                await SettingsViewModel.shared.restoreSettingsDictionary(settings)
            }

            _ = try await connectionRecoveryService.replay()

            try await performRestore(category: .widgets) { dataBytes in
                let payload = try WidgetsBackupV1.decode(from: dataBytes)
                let widgets = try WidgetsBackupConverter.convertFromAndroidFormat(jsonDict: payload.widgets)
                let encodedData = try JSONEncoder().encode(widgets)
                UserDefaults.standard.set(encodedData, forKey: "savedWidgets")
            }

            var didRestoreWalletBackup = false
            // The server still holds the pre-migration envelope, so without a rewrite every future
            // restore would re-run the legacy migration. Set only once core has persisted the
            // migrated rows, so a mid-restore failure can never replace a good backup with empty
            // state.
            var categoriesNeedingRewrite: Set<BackupCategory> = []

            try await performRestore(category: .wallet, retainedData: retainedWalletBackup) { dataBytes in
                try walletRestoreGate.retain(dataBytes)
                let payload = try JSONDecoder().decode(WalletBackupV1.self, from: dataBytes)
                if let paymentState = payload.paykitPaymentState {
                    let backupWallet = try await attemptWallet()
                    try await onchainAttempts.restoreBackup(paymentState.activeOnchainAttempt?.restored(wallet: backupWallet))
                }
                try LegacyPaykitWalletBackup(payload, recoveredUsdtPayments: legacyUsdtPayments).save(to: legacyPaykitStorage)
                if let paykitWallet = payload.paykitWallet {
                    try PaykitWalletBackupStore.keychain.update { $0.add(paykitWallet) }
                    try PaykitBackedUpRecords().restorePayments()
                }
                try TransferStorage.shared.upsertList(payload.transfers)
                await ReceiveAddressReservationStore.shared.restoreBackup(
                    payload.privatePaykitHighestReservedReceiveIndexByAddressType,
                    givenAddresses: payload.paykitGivenAddresses,
                    legacyPublicAddresses: payload.publicPaykitLegacyAddresses
                )
                // Before the node starts, so its first scan finds what was paid to those addresses.
                await SettingsViewModel.shared.monitorReservedAddressTypes()
                try await WatchOnlyAccountManager.shared.restore(
                    payload.watchOnlyAccounts,
                    allocationState: payload.watchOnlyAccountAllocationState
                )
                didRestoreWalletBackup = true

                Logger.debug("Restored \(payload.transfers.count) transfers", context: "BackupService")
            }

            try await performRestore(category: .activity) { dataBytes in
                let migration = BackupFieldMigration.apply(dataBytes, fieldMigrations: [
                    "activities": migrateBackupActivitiesJson,
                    "activityTags": migrateBackupActivityTagsJson,
                ])
                let payload = try JSONDecoder().decode(ActivityBackupV1.self, from: AndroidBackupJson.normalized(migration.data))

                try await CoreService.shared.activity.upsertList(payload.activities)
                try await CoreService.shared.activity.upsertTags(payload.activityTags)
                try await CoreService.shared.activity.upsertClosedChannelList(payload.closedChannels)

                if migration.changed {
                    categoriesNeedingRewrite.insert(.activity)
                }

                Logger.debug(
                    "Restored \(payload.activities.count) activities, \(payload.activityTags.count) activity tags, \(payload.closedChannels.count) closed channels",
                    context: "BackupService"
                )
            }

            try await performRestore(category: .metadata) { dataBytes in
                let migration = BackupFieldMigration.apply(dataBytes, fieldMigrations: [
                    "tagMetadata": migrateBackupPreActivityMetadataJson,
                ])
                let payload = try JSONDecoder().decode(MetadataBackupV1.self, from: migration.data)

                try await restoreAppCacheData(payload.cache)
                try await CoreService.shared.activity.keepHardwareContacts(payload.cache.hwActivityContacts)
                try await CoreService.shared.activity.upsertPreActivityMetadata(BackupMerge.withoutBlankTags(payload.tagMetadata))
                // Core and the next payment sync also apply these rows, so a failed copy leaves the rest of the restore to run.
                do {
                    try await CoreService.shared.activity.copyPreActivityTagsToActivities(BackupMerge.withoutBlankTags(payload.tagMetadata))
                } catch {
                    Logger.warn("Failed to copy restored tags to activities: \(error)", context: "BackupService")
                }
                stateQueue.sync { setStoredTagRows(Self.tagRowIds(payload.tagMetadata)) }

                if migration.changed {
                    categoriesNeedingRewrite.insert(.metadata)
                }

                do {
                    try await PubkyProfileManager.restoreSessionBackupState(payload.pubkySession)
                } catch let error where !BackupRestoreFailurePolicy.isFatal(.metadata, error: error) {
                    Logger.warn("Failed to restore pubky session backup state: \(error)", context: "BackupService")
                }
                ContactEdits().merge(Self.contactEdits(of: payload))
                RingContacts().merge(payload.pubkyRingContacts ?? [:])
                DeletedContacts().merge(payload.pubkyDeletedContacts ?? [:])

                // App-owned, so it takes no part in the core field migration above and never sets
                // needsRewrite. Restored names wait as pending ones until each wallet is paired again.
                // Renames first: the names would otherwise count as names held here and hold back a rename dated earliest.
                await MainActor.run { _ = HwKnownDeviceStorage.applyRenames(payload.hwWalletRenames ?? [:]) }
                HwKnownDeviceStorage.restoreNames(payload.hwWalletNames ?? [:])
                HwKnownDeviceStorage.restoreDroppedJadeWalletIds(payload.droppedJadeWalletIds ?? [])
                SparkExitEarlierAddressBackup.restore(payload.sparkExitEarlierAddresses, network: "\(Env.network)") {
                    SparkExitEarlierAddressStore(walletIndex: $0)
                }

                // Force address rotation by clearing onchain address
                UserDefaults.standard.set("", forKey: "onchainAddress")

                Logger.debug(
                    "Restored caches, \(payload.tagMetadata.count) pre-activity metadata, "
                        + "\(payload.hwWalletNames?.count ?? 0) hardware wallet names",
                    context: "BackupService"
                )
            }

            await restoreBlocktankOrders()

            await restoreSparkExit()
            markRestoreComplete(category: .sparkExit)

            // Always reset PIN settings after restore (PIN is never backed up for security)
            await SettingsViewModel.shared.resetPinSettings()

            // Other category rewrites can run during restore. Metadata remains required until the
            // wallet restore and any imported reservation backup complete; keep restore observers suppressed.
            await rewriteMigratedBackups(categoriesNeedingRewrite)

            return didRestoreWalletBackup
        }
    }

    // MARK: - Private Methods

    @MainActor
    private func startBackupStatusObservers() {
        for category in BackupCategory.allCases {
            let categoryPublisher = backupStatusesPublisher
                .prepend(getAllBackupStatuses())
                .map { @Sendable statuses -> BackupItemStatus in
                    statuses[category] ?? BackupItemStatus()
                }

            let distinctPublisher = categoryPublisher
                .removeDuplicates { @Sendable old, new in
                    old.synced == new.synced && old.required == new.required
                }

            distinctPublisher
                .sink { @Sendable [weak self] status in
                    guard let self, !self.shouldSkipBackup(category: category) else { return }
                    if status.isRequired && !status.running {
                        let generation = currentSchedulingGeneration
                        Task {
                            await self.scheduleBackup(category: category, generation: generation)
                        }
                    }
                }
                .store(in: &statusListeners)
        }

        Logger.debug("Started \(BackupCategory.allCases.count) backup status observers", context: "BackupService")
    }

    @MainActor
    private func makeDataStoreListeners() -> Set<AnyCancellable> {
        var listeners = Set<AnyCancellable>()
        // SETTINGS
        SettingsViewModel.shared.settingsPublisher
            .sink { @Sendable [weak self] _ in
                guard let self, !self.shouldSkipBackup() else { return }
                markObservedBackupRequired(category: .settings)
            }
            .store(in: &listeners)

        // WIDGETS
        SettingsViewModel.shared.widgetsPublisher
            .sink { @Sendable [weak self] _ in
                guard let self, !self.shouldSkipBackup() else { return }
                markObservedBackupRequired(category: .widgets)
            }
            .store(in: &listeners)

        paykitStores.changedPublisher
            .sink { @Sendable [weak self] _ in
                guard let self, !self.shouldSkipBackup() else { return }
                markObservedBackupRequired(category: .paykitStore)
            }
            .store(in: &listeners)

        SparkManager.exitStateChangedPublisher
            .sink { [weak self] _ in
                guard let self, !self.shouldSkipBackup() else { return }
                markObservedBackupRequired(category: .sparkExit)
                Task { @MainActor in
                    let version = SparkManager.shared.exitStateVersion
                    _ = self.stateQueue.sync { self.sparkExitMark.claim(version: version) }
                }
            }
            .store(in: &listeners)

        // Record requirements synchronously; the scheduled upload already has a debounce.
        WalletBackupChangeTracker.changesBesidePaykit
            .sink { @Sendable [weak self] _ in
                guard let self, !self.shouldSkipBackup() else { return }
                markObservedBackupRequired(category: .wallet)
            }
            .store(in: &listeners)

        UsdtWalletManager.walletBackupDataChangedPublisher
            .sink { @Sendable [weak self] _ in
                guard let self, !self.isWipingOrRestoringUsdt() else { return }
                markObservedBackupRequired(category: .usdt)
            }
            .store(in: &listeners)

        // ACTIVITIES
        CoreService.shared.activity.activitiesChangedPublisher
            .sink { @Sendable [weak self] _ in
                guard let self, !self.shouldSkipBackup() else { return }
                markObservedBackupRequired(category: .activity)
            }
            .store(in: &listeners)

        // METADATA (from ActivityService)
        CoreService.shared.activity.metadataChangedPublisher
            .sink { @Sendable [weak self] _ in
                guard let self, !self.shouldSkipBackup() else { return }
                markObservedBackupRequired(category: .metadata)
            }
            .store(in: &listeners)

        // METADATA (hardware wallet names and dropped Jade wallets). Scoped to those alone: the known-device store is also
        // rewritten by every connect, and reconnect traffic must not re-upload the whole envelope.
        HwKnownDeviceStorage.namesChangedPublisher
            .sink { @Sendable [weak self] _ in
                guard let self, !self.shouldSkipBackup() else { return }
                markObservedBackupRequired(category: .metadata)
            }
            .store(in: &listeners)

        // METADATA (deleted contacts)
        DeletedContacts.changedPublisher
            .sink { @Sendable [weak self] _ in
                guard let self, !self.shouldSkipBackup() else { return }
                markObservedBackupRequired(category: .metadata)
            }
            .store(in: &listeners)

        // METADATA (contact edits)
        ContactEdits.changedPublisher
            .sink { @Sendable [weak self] _ in
                guard let self, !self.shouldSkipBackup() else { return }
                markObservedBackupRequired(category: .metadata)
            }
            .store(in: &listeners)

        // METADATA (earlier Spark exit addresses)
        SparkExitEarlierAddressStore.savedPublisher
            .sink { @Sendable [weak self] _ in
                guard let self, !self.shouldSkipBackup() else { return }
                markObservedBackupRequired(category: .metadata)
            }
            .store(in: &listeners)

        // APP STATE (UserDefaults changes, etc.)
        SettingsViewModel.shared.appStatePublisher
            .sink { @Sendable [weak self] _ in
                guard let self, !self.shouldSkipBackup() else { return }
                markObservedBackupRequired(category: .metadata)
            }
            .store(in: &listeners)

        // LIGHTNING SYNC STATUS
        LightningService.shared.syncStatusChangedPublisher
            .debounce(for: .milliseconds(500), scheduler: DispatchQueue.main)
            .sink { @Sendable [weak self] lastSync in
                guard let self, !self.shouldSkipBackup() else { return }
                updateBackupStatus(category: .lightningConnections) { _ in
                    BackupItemStatus(
                        synced: lastSync,
                        required: lastSync,
                        running: false
                    )
                }
            }
            .store(in: &listeners)

        return listeners
    }

    private func markObservedBackupRequired(category: BackupCategory) {
        // Persist notifications during restart without admitting uploads before cleanup finishes.
        markBackupRequired(category: category, schedule: false)
        Task { @MainActor in
            await waitForObservationTransition()
            guard isObserving else { return }
            await scheduleBackup(category: category, generation: currentSchedulingGeneration)
        }
    }

    @MainActor
    private func startPeriodicBackupFailureCheck() {
        periodicCheckTask = Task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(Self.backupFailureCheckInterval * 1_000_000_000))
                guard !Task.isCancelled else { break }
                checkForFailedBackups()
            }
        }
    }

    func setRestoring(_ value: Bool) {
        stateQueue.sync {
            isRestoring = value
        }
    }

    private func shouldSkipBackup(category: BackupCategory? = nil) -> Bool {
        if category == .usdt {
            return isWipingOrRestoringUsdt()
        }
        if category == nil || category == .wallet, UsdtRecoveryRestoreGate.isPending {
            return true
        }
        // Its next feed read asks again.
        if category == .paykitStore, !paykitStores.isReady {
            return true
        }
        return stateQueue.sync {
            isRestoring || isWiping
        }
    }

    func markBackupRequired(category: BackupCategory, schedule: Bool = true) {
        updateBackupStatus(category: category) { status in
            self.backupVersions[category, default: 0] &+= 1
            return BackupItemStatus(
                synced: status.synced,
                required: max(status.required, status.synced + 1, UInt64(Date().timeIntervalSince1970)),
                running: status.running
            )
        }

        guard schedule else { return }
        let generation = currentSchedulingGeneration
        Task { await scheduleBackup(category: category, generation: generation) }
    }

    private var currentSchedulingGeneration: UInt64 {
        stateQueue.sync { schedulingGeneration }
    }

    private func scheduleBackup(category: BackupCategory, generation: UInt64, initialOutcome: BackupOutcome = .failed) async {
        while !Task.isCancelled {
            let waitingForStop = try? await ServiceQueue.background(.backup) { [self] in
                guard generation == currentSchedulingGeneration else { return false }
                guard !isStoppingBackups else { return true }
                enqueueBackup(category: category, generation: generation, initialOutcome: initialOutcome)
                return false
            }
            guard waitingForStop == true else { return }
            await waitForObservationTransition()
        }
    }

    #if DEBUG
        func scheduledBackupTask(for category: BackupCategory) async -> Task<Void, Never>? {
            try? await ServiceQueue.background(.backup) { self.backupJobs[category] }
        }
    #endif

    /// Called on the backup queue with admission open for this generation.
    private func enqueueBackup(category: BackupCategory, generation: UInt64, initialOutcome: BackupOutcome) {
        // A request made before a wipe or restore began can arrive after it: drop it, and clear a running flag left with no
        // job, which would otherwise keep the category from being scheduled again
        guard !shouldSkipBackup(category: category) else {
            if backupJobs[category] == nil, runningBackupTasks[category] == nil, getBackupStatus(category: category).running {
                updateBackupStatus(category: category) { status in
                    BackupItemStatus(synced: status.synced, required: status.required, running: false)
                }
            }
            return
        }
        guard backupJobs[category] == nil, getBackupStatus(category: category).isRequired else { return }
        updateBackupStatus(category: category) { status in
            BackupItemStatus(synced: status.synced, required: status.required, running: true)
        }
        backupJobs[category] = Task {
            await self.runScheduledBackup(category: category, generation: generation, initialOutcome: initialOutcome)
        }
    }

    private func clearScheduledBackupStatus(category: BackupCategory) {
        guard runningBackupTasks[category] == nil else { return }
        updateBackupStatus(category: category) { status in
            BackupItemStatus(synced: status.synced, required: status.required, running: false)
        }
    }

    /// Startup migrations run before change listeners, so their backup requirement must survive until observation starts.
    static func markWalletBackupRequiredBeforeObservation(defaults: UserDefaults) {
        var statuses = loadBackupStatuses(defaults: defaults)
        let status = statuses[.wallet] ?? BackupItemStatus()
        statuses[.wallet] = BackupItemStatus(
            synced: status.synced,
            required: max(status.required, status.synced + 1, UInt64(Date().timeIntervalSince1970)),
            running: status.running
        )
        _ = persistBackupStatuses(statuses, defaults: defaults)
    }

    private func runScheduledBackup(category: BackupCategory, generation: UInt64, initialOutcome: BackupOutcome) async {
        var outcome = initialOutcome
        var retryDelay: UInt64 = 10_000_000_000
        while !Task.isCancelled {
            do {
                if outcome == .temporarilyUnavailable {
                    try await waitForTemporaryFailureDelay(retryDelay)
                    retryDelay = min(retryDelay * 2, 300_000_000_000)
                } else {
                    retryDelay = 10_000_000_000
                    try await waitForBackupDelay()
                }
                try Task.checkCancellation()
            } catch {
                break
            }
            guard getBackupStatus(category: category).isRequired && !shouldSkipBackup(category: category) else { break }
            outcome = await triggerBackup(category: category, isScheduled: true, generation: generation)
            if !outcome.canRetryPendingBackup || !getBackupStatus(category: category).isRequired {
                break
            }
        }
        await waitForScheduledBackupCompletion(category, outcome)
        let shouldRetry = outcome.canRetryPendingBackup && !Task.isCancelled
        try? await ServiceQueue.background(.backup) { [self] in
            guard generation == currentSchedulingGeneration else { return }
            backupJobs.removeValue(forKey: category)
            clearScheduledBackupStatus(category: category)
            if shouldRetry {
                enqueueBackup(category: category, generation: generation, initialOutcome: .failed)
            }
        }
        // A wallet recovery may have arrived while this metadata job still occupied its slot.
        if category == .metadata, outcome == .walletDependencyFailed {
            await resumeMetadataAfterWalletBackup(generation: generation)
        }
    }

    @MainActor
    private func resumeMetadataAfterWalletBackup(generation: UInt64) async {
        guard !Task.isCancelled, isObserving, !getBackupStatus(category: .wallet).isRequired,
              getBackupStatus(category: .metadata).isRequired else { return }
        await scheduleBackup(category: .metadata, generation: generation)
    }

    private func checkForFailedBackups() {
        let currentTime = UInt64(Date().timeIntervalSince1970)
        if hasFailedBackups(at: currentTime) {
            showBackupFailureNotification()
        }
    }

    /// An active exit defers the SPARK_EXIT upload and keeps it required, so while one runs that category is no failure. Nor is
    /// Paykit's store while its wallet isn't open.
    private func hasFailedBackups(at currentTime: UInt64, isSparkExitActive: Bool = false) -> Bool {
        BackupCategory.allCases.contains { category in
            if category == .sparkExit, isSparkExitActive {
                return false
            }
            if category == .paykitStore, !paykitStores.isReady {
                return false
            }
            let status = getBackupStatus(category: category)
            return BackupFailureNotificationGate.hasFailedBackup(
                status,
                at: currentTime,
                failureAge: Self.failedBackupCheckTime
            )
        }
    }

    private func showBackupFailureNotification() {
        let generation = currentSchedulingGeneration
        Task { @MainActor in
            guard self.isObserving, generation == self.currentSchedulingGeneration, !self.shouldSkipBackup() else { return }
            let isSparkExitActive = await self.isSparkExitActive()
            guard self.isObserving, generation == self.currentSchedulingGeneration else { return }
            let currentTime = UInt64(Date().timeIntervalSince1970)
            guard self.statusUpdateQueue.sync(execute: {
                self.hasFailedBackups(at: currentTime, isSparkExitActive: isSparkExitActive)
            }) else { return }

            let shouldNotify = self.stateQueue.sync {
                self.backupFailureNotificationGate.shouldNotify(
                    at: currentTime,
                    notificationInterval: Self.failedBackupNotificationInterval
                )
            }
            guard shouldNotify else { return }

            let backupCheckIntervalMinutes = Int(Self.backupFailureCheckInterval / 60)
            self.backupFailureSubject.send(backupCheckIntervalMinutes)
            Logger.warn("Backup failed for more than 30 minutes", context: "BackupService")
        }
    }

    func getBackupStatus(category: BackupCategory) -> BackupItemStatus {
        let statuses = getAllBackupStatuses()
        return statuses[category] ?? BackupItemStatus()
    }

    /// The categories whose remote timestamp tells when the wallet was last backed up.
    /// The Spark exit data and Paykit's store are left out: reading their time downloads data that can reach several MB.
    static let latestBackupTimeCategories = BackupCategory.allCases.filter {
        $0 != .lightningConnections && $0 != .usdt && $0 != .sparkExit && $0 != .paykitStore
    }

    /// The remote keys read for the latest backup time. The legacy Blocktank key stays in, so a wallet whose newest backup
    /// holds its old orders still restores from VSS and gets them back.
    static let latestBackupTimeKeys = latestBackupTimeCategories.map(\.rawValue) + [blocktankBackupKey]

    func getLatestBackupTime() async -> UInt64? {
        let timestamps = await withTaskGroup(of: UInt64?.self) { group in
            for key in Self.latestBackupTimeKeys {
                group.addTask {
                    await self.getRemoteBackupTimestamp(key: key)
                }
            }

            var results: [UInt64] = []
            for await timestamp in group {
                if let ts = timestamp, ts > 0 {
                    results.append(ts)
                }
            }
            return results
        }

        return timestamps.max()
    }

    private func getRemoteBackupTimestamp(key: String) async -> UInt64? {
        do {
            guard let item = try await vssBackupClient.getObject(key: key) else {
                return nil
            }

            struct BackupWithCreatedAt: Codable {
                let createdAt: UInt64?
            }

            let backup = try JSONDecoder().decode(BackupWithCreatedAt.self, from: item.value)
            guard let createdAtMillis = backup.createdAt, createdAtMillis > 0 else {
                return nil
            }
            // Convert from milliseconds to seconds (matching Android behavior)
            return createdAtMillis / 1000
        } catch {
            Logger.warn("Failed to get remote backup timestamp for \(key): \(error)", context: "BackupService")
            return nil
        }
    }

    func scheduleFullBackup() async {
        let generation = currentSchedulingGeneration
        let currentTime = UInt64(Date().timeIntervalSince1970)
        // Paykit's store asks for its first backup itself, once there is one.
        for category in BackupCategory.allCases where category != .paykitStore {
            updateBackupStatus(category: category) { status in
                let newRequired = status.synced == 0 ? currentTime : status.required
                return BackupItemStatus(
                    synced: status.synced,
                    required: newRequired,
                    running: status.running
                )
            }
        }

        for category in BackupCategory.allCases {
            let status = getBackupStatus(category: category)
            if status.isRequired && !status.running {
                await scheduleBackup(category: category, generation: generation)
            }
        }
    }

    private func updateBackupStatus(category: BackupCategory, update: @escaping (BackupItemStatus) -> BackupItemStatus) {
        statusUpdateQueue.sync {
            var statuses = getAllBackupStatuses()
            let currentStatus = statuses[category] ?? BackupItemStatus()
            let nextStatus = update(currentStatus)
            guard statuses[category] != nextStatus else { return }
            statuses[category] = nextStatus
            saveBackupStatuses(statuses)
        }
    }

    // MARK: - Private Helpers

    func getAllBackupStatuses() -> [BackupCategory: BackupItemStatus] {
        Self.loadBackupStatuses(defaults: defaults)
    }

    private static func loadBackupStatuses(defaults: UserDefaults) -> [BackupCategory: BackupItemStatus] {
        guard let data = defaults.data(forKey: backupStatusesKey) else {
            return [:]
        }

        do {
            let decoded = try JSONDecoder().decode([String: BackupItemStatus].self, from: data)
            return Dictionary(uniqueKeysWithValues: decoded.compactMap { key, value in
                guard let category = BackupCategory(rawValue: key) else { return nil }
                return (category, value)
            })
        } catch {
            return [:]
        }
    }

    private func saveBackupStatuses(_ statuses: [BackupCategory: BackupItemStatus]) {
        if Self.persistBackupStatuses(statuses, defaults: defaults) {
            backupStatusesSubject.send(statuses)
        }
    }

    private static func persistBackupStatuses(_ statuses: [BackupCategory: BackupItemStatus], defaults: UserDefaults) -> Bool {
        let encoded = Dictionary(uniqueKeysWithValues: statuses.map { ($0.key.rawValue, $0.value) })

        do {
            let data = try JSONEncoder().encode(encoded)
            defaults.set(data, forKey: backupStatusesKey)

            return true
        } catch {
            Logger.error("Failed to encode backup statuses: \(error)", context: "BackupService")
            return false
        }
    }

    private func getBackupDataBytes(category: BackupCategory) async throws -> Data {
        if let backupData {
            return try await backupData(category)
        }
        switch category {
        case .usdt:
            throw UsdtError.BackupUnavailable
        case .settings:
            let settingsDict = await SettingsViewModel.shared.getSettingsDictionary()
            let payload = SettingsBackupV1(
                version: 1,
                createdAt: UInt64(Date().timeIntervalSince1970 * 1000),
                settings: settingsDict
            )
            return try payload.encode()

        case .widgets:
            let savedWidgets: [SavedWidget] = if let widgetsData = UserDefaults.standard.data(forKey: "savedWidgets") {
                try JSONDecoder().decode([SavedWidget].self, from: widgetsData)
            } else {
                []
            }

            let androidWidgetsDict = try WidgetsBackupConverter.convertToAndroidFormat(savedWidgets: savedWidgets)

            let payload = WidgetsBackupV1(
                version: 1,
                createdAt: UInt64(Date().timeIntervalSince1970 * 1000),
                widgets: androidWidgetsDict
            )
            let encoded = try payload.encode()
            Logger.debug("Widgets backup: \(savedWidgets.count) widgets, payload size: \(encoded.count) bytes", context: "BackupService")
            return encoded

        case .wallet:
            let changes = WalletBackupChangeTracker()
            try walletRestoreGate.requireReplacementBackupAllowed()
            let attemptWallet = try await attemptWallet()
            return try await changes.capture {
                try walletRestoreGate.requireReplacementBackupAllowed()
                let transfers = try TransferStorage.shared.getAll()
                try await ReceiveAddressReservationStore.shared.requireReadableForBackup()
                let reservedReceiveIndexes = await ReceiveAddressReservationStore.shared.backupSnapshot()
                let givenAddresses = await ReceiveAddressReservationStore.shared.givenAddressesSnapshot()
                let legacyPublicAddresses = await ReceiveAddressReservationStore.shared.legacyPublicAddressesSnapshot()
                let watchOnlyAccountSnapshot = try WatchOnlyAccountStore.backupSnapshot()
                let usdtSnapshot: String?
                if let wallet = await usdtWallet {
                    usdtSnapshot = try await wallet.backupSnapshot()
                } else {
                    guard !Env.isUsdtEnabled else { throw UsdtError.BackupUnavailable }
                    usdtSnapshot = nil
                }
                let activeOnchainAttempt = try await onchainAttempts.backupSnapshot(wallet: attemptWallet)
                // After the send: one that finishes meanwhile settles its proof first, so the backup has one or the other.
                let legacyPaykit = try await legacyPaykitWalletBackup()
                let paykitWallet = try PaykitBackedUpRecords().snapshot()
                let payload = try WalletBackupV1(
                    version: 1,
                    createdAt: UInt64(Date().timeIntervalSince1970 * 1000),
                    transfers: transfers,
                    watchOnlyAccounts: watchOnlyAccountSnapshot.accounts,
                    watchOnlyAccountAllocationState: watchOnlyAccountSnapshot.allocationState,
                    usdtWallet: usdtSnapshot,
                    privatePaykitHighestReservedReceiveIndexByAddressType: reservedReceiveIndexes,
                    paykitGivenAddresses: givenAddresses,
                    paykitSdkBackupState: legacyPaykit.paykitSdkBackupState,
                    paykitPaymentState: legacyPaykit.paymentState(activeOnchainAttempt: activeOnchainAttempt),
                    publicPaykitLegacyAddresses: legacyPublicAddresses,
                    paykitWallet: paykitWallet.isEmpty ? nil : paykitWallet
                )
                let data = try JSONEncoder().encode(payload)
                try walletRestoreGate.requireReplacementBackupAllowed()
                return data
            }

        case .metadata:
            let currentTime = UInt64(Date().timeIntervalSince1970 * 1000)
            var cache = await SettingsViewModel.shared.getAppCacheData()
            let isWalletPaired = !HwKnownDeviceStorage.loadAll().isEmpty
            cache.hwActivityContacts = try await CoreService.shared.activity.hardwareContacts(isWalletPaired: isWalletPaired)
            let pubkySession = try PubkyProfileManager.snapshotSessionBackupState()

            // Neither read may fall back to an empty list: this envelope is the only copy of the
            // tags, so uploading a partial payload would replace the stored ones. Throwing here
            // leaves the previous upload intact until a retry succeeds.
            let (hardwareTagMetadata, storedPreActivityMetadata) = try await CoreService.shared.activity.tagMetadataSnapshot()

            // Hardware-derived records first: Core swallows attach failures, so a stored row can
            // outlive the activity it was meant for and hold tags the user has since edited. Live
            // tag state wins for those keys; stored records the derived set does not cover — a
            // restore whose device has not reconnected yet — are untouched.
            //
            // Deliberately the opposite of bitkit-android's `BackupRepo.getMetadataBackupDataBytes`,
            // which concatenates stored first and so keeps the stale row. The two only differ inside
            // that attach-failure window, and preserving what the user currently sees is the safer
            // side to land on.
            let preActivityMetadata = HwActivityTagBackup.deduplicated(hardwareTagMetadata + storedPreActivityMetadata)

            // A UserDefaults read that cannot fail, so unlike the tags above there is no partial-read
            // case to guard against. Nil rather than an empty map when nothing is named, so an
            // envelope this app writes stays byte-comparable with one bitkit-android writes.
            let hwWalletNames = HwKnownDeviceStorage.backupSnapshot()
            let hwWalletRenames = HwKnownDeviceStorage.backupRenames()
            let droppedJadeWalletIds = HwKnownDeviceStorage.backedUpDroppedJadeWalletIds()
            let deletedContacts = DeletedContacts().all
            let contactEdits = ContactEdits().all
            let ringContacts = RingContacts().all

            let payload = MetadataBackupV1(
                version: 1,
                createdAt: currentTime,
                tagMetadata: preActivityMetadata,
                cache: cache,
                pubkySession: pubkySession,
                pubkyContactProfileOverrides: Self.contactProfileOverrides(
                    of: contactEdits, signedIn: UserDefaults.standard.string(forKey: PubkyProfileManager.cachedIdentityKey)
                ),
                pubkyContactEdits: contactEdits.isEmpty ? nil : contactEdits,
                pubkyRingContacts: ringContacts.isEmpty ? nil : ringContacts,
                pubkyDeletedContacts: deletedContacts.isEmpty ? nil : deletedContacts,
                hwWalletNames: hwWalletNames.isEmpty ? nil : hwWalletNames,
                hwWalletRenames: hwWalletRenames.isEmpty ? nil : hwWalletRenames,
                sparkExitEarlierAddresses: SparkExitEarlierAddressBackup.backup(
                    SparkExitEarlierAddressStore(walletIndex: LightningService.shared.currentWalletIndex),
                    walletKey: SparkExitFundingIndexes.walletKey(network: "\(Env.network)", walletIndex: LightningService.shared.currentWalletIndex)
                ),
                droppedJadeWalletIds: droppedJadeWalletIds.isEmpty ? nil : droppedJadeWalletIds.sorted()
            )
            return try JSONEncoder().encode(payload)

        case .activity:
            let (activities, activityTags, closedChannels) = try await CoreService.shared.activity.activityBackupSnapshot()

            let payload = ActivityBackupV1(
                version: 1,
                createdAt: UInt64(Date().timeIntervalSince1970 * 1000),
                activities: activities,
                activityTags: activityTags,
                closedChannels: closedChannels
            )

            return try JSONEncoder().encode(payload)

        case .lightningConnections:
            throw NSError(
                domain: "BackupService",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "LIGHTNING_CONNECTIONS backup is managed by ldk-node"]
            )

        case .sparkExit:
            guard let data = try await sparkExitBackupData() else {
                throw NSError(
                    domain: "BackupService",
                    code: -1,
                    userInfo: [NSLocalizedDescriptionKey: "SPARK_EXIT has nothing to back up while Spark is not connected"]
                )
            }
            return data
        case .paykitStore:
            // Written into the stored copy, see `backUpPaykitStore`.
            throw PaykitStoreBackups.Unavailable.notTaken
        }
    }

    /// Merges the tags, notes and activities another device on the same wallet stored since this device last wrote or
    /// merged them, and marks each category it changed for backup.
    private func mergeStoredCopiesWithRetry(generation: UInt64) async {
        for attempt in 0 ..< Self.startupMergeAttempts {
            if attempt > 0 {
                do {
                    try await Task.sleep(nanoseconds: Self.startupMergeRetryDelay << UInt64(attempt - 1))
                } catch {
                    return
                }
            }
            if await mergeStoredCopies(generation: generation) {
                return
            }
        }
    }

    /// Returns false when a category failed to merge, so the caller can try again.
    func mergeStoredCopies(generation: UInt64) async -> Bool {
        guard putMerged != nil, let wipeGeneration = try? captureWipeGeneration() else { return true }
        let isCurrent = { [self] in
            !Task.isCancelled && stateQueue.sync {
                schedulingGeneration == generation && !isWiping && self.wipeGeneration == wipeGeneration
            }
        }
        var unreadable = false
        var failed = false
        // Activities first, so a stored tag row finds its activity here, and again last: another device writes activities
        // before metadata, so a metadata copy read here may belong with activities stored after the first read.
        // The wallet last, on its own: an idle device merges it here only, so it sees what another device reserved.
        for category in [BackupCategory.activity, .metadata, .activity, .wallet] {
            if failed, category != .wallet {
                continue
            }
            // A stop keeps an earlier failure, so a wallet-only restore gate does not drop an activity merge's retry.
            guard isCurrent(), !shouldSkipBackup(category: category) else { return !unreadable && !failed }
            do {
                if category == .wallet {
                    try await mergeStoredWallet(generation: generation, wipeGeneration: wipeGeneration)
                    continue
                }
                let stored = try await mergeStoredCopy(category.rawValue, mergedCopy(category)) { [self] data in
                    guard isCurrent(), !shouldSkipBackup(category: category) else { throw StartupMergeStopped() }
                    // No activity upload here: a metadata copy's rows join the stored tag rows as it merges, so the next
                    // metadata write uploads the activities before it drops a row this moved onto one.
                    let changed = try await mergeStored(category: category, data: data, wipeGeneration: wipeGeneration)
                    guard isCurrent(), !shouldSkipBackup(category: category) else { throw StartupMergeStopped() }
                    if changed {
                        markBackupRequired(category: category)
                    }
                }
                guard let stored else { continue }
                // Observing may have moved on while the call returned, merged or not: the next merge reads the copy again.
                guard isCurrent(), !shouldSkipBackup(category: category) else { return true }
                try setMergedCopy(stored, category: category, wipeGeneration: wipeGeneration)
                Logger.info("Merged stored '\(category.rawValue)' at version \(stored.version)", context: "BackupService")
            } catch is StartupMergeStopped {
                return !unreadable && !failed
            } catch is CancellationError {
                // Observing stopped or a wipe started, which stops this merge: nothing failed.
                return true
            } catch {
                // A read that failed because observing stopped is no failure to retry.
                guard isCurrent(), !shouldSkipBackup(category: category) else { return true }
                Logger.warn("Failed to merge stored '\(category.rawValue)': \(error)", context: "BackupService")
                // A copy that can't be read or decoded stays so on every retry, so the other category merges without it;
                // otherwise metadata waits for its activities, so its tag rows find them.
                switch error {
                case is UnreadableStoredCopy, VssMergeError.Read:
                    unreadable = true
                default:
                    failed = true
                }
            }
        }
        return !unreadable && !failed
    }

    /// Applies what the stored WALLET copy adds to this device's state, as a write's merge does, without recording the
    /// copy as seen: the next write still merges it, so its upload carries the keys this device doesn't apply. Applying
    /// again adds nothing.
    /// Runs in the wallet writer's queue, as an upload's merge does, so the two never save the other device's payment
    /// history at once and an older copy's history cannot land after a newer one.
    private func mergeStoredWallet(generation: UInt64, wipeGeneration: UInt64) async throws {
        try await walletBackupWriter.write { [self] in
            try await mergeStoredWalletInQueue(generation: generation, wipeGeneration: wipeGeneration)
        }
    }

    private func mergeStoredWalletInQueue(generation: UInt64, wipeGeneration: UInt64) async throws {
        let isCurrent = { [self] in
            !Task.isCancelled && !shouldSkipBackup(category: .wallet) && !hasPendingWalletRestore()
                && stateQueue.sync { schedulingGeneration == generation && !isWiping && self.wipeGeneration == wipeGeneration }
        }
        guard isCurrent() else { throw StartupMergeStopped() }
        guard let stored = try await fetchBackup(BackupCategory.wallet.rawValue) else { return }
        // This device's own last write, or the copy it restored, which must not merge back as another device's.
        guard MergedCopy.of(stored, version: 0).digest != mergedCopy(.wallet).digest else { return }
        guard isCurrent() else { throw StartupMergeStopped() }
        let local = try await LocalMergeStateUnavailable.wrapping { try await getBackupDataBytes(category: .wallet) }
        let merged: Data
        do {
            merged = try Self.mergeJson(.wallet, local: local, stored: stored)
        } catch let error as VssMergeHandlerError {
            guard case .Undecodable = error else { throw error }
            throw UnreadableStoredCopy(underlying: error)
        }
        guard isCurrent() else { throw StartupMergeStopped() }
        try await LocalMergeStateUnavailable.wrapping {
            try await applyWalletAdditions(BackupMerge.walletAdditions(merged: merged, local: local, stored: stored))
        }
        guard isCurrent() else { throw StartupMergeStopped() }
        Logger.info("Applied stored '\(BackupCategory.wallet.rawValue)'", context: "BackupService")
    }

    /// Stops a startup merge that observing moved past, before the client counts the stored copy as merged.
    private struct StartupMergeStopped: Error {}

    /// Uploads the activity backup before a metadata write drops a tag row the stored copy holds: a payment may have
    /// taken the row's tags onto its activity, which only the activity backup then carries. A failed upload fails the
    /// write and keeps the set. The snapshot's rows then replace the set before the write: the snapshot counts as this
    /// device's own copy from here on, even when the write's reply is lost, and every row it drops is in the activity
    /// backup that just completed. Rows a merge added since `mergedSince`, the log's count before the snapshot, stay in
    /// the set, as the copy they came from may be the one this write replaces.
    /// A wipe since `wipeGeneration` stops it before it uploads or keeps the retiring wallet's rows.
    private func keepDroppedTagRowsBackedUp(snapshot: Data, mergedSince: Int, wipeGeneration: UInt64) async throws {
        let rows = try Self.tagRowIds(JSONDecoder().decode(MetadataTagRows.self, from: snapshot).tagMetadata)
        let stored = stateQueue.sync { storedTagRows() }
        if stored.map({ !$0.isSubset(of: rows) }) ?? true {
            try await backUpMovedTags(wipeGeneration: wipeGeneration)
        }
        try stateQueue.sync {
            guard !isWiping, self.wipeGeneration == wipeGeneration else { throw CancellationError() }
            setStoredTagRows(rows.union(mergedTagRowLog[mergedSince...]))
        }
    }

    /// Uploads an activity backup that starts now, so it holds every tag a payment took off a row before now.
    private func backUpMovedTags(wipeGeneration: UInt64) async throws {
        try Task.checkCancellation()
        try requireWipeGeneration(wipeGeneration)
        var outcome = await triggerBackup(category: .activity, isScheduled: true)
        // One already running may have read the tags before they moved, so a fresh one follows it.
        if outcome == .busy {
            _ = await triggerBackup(category: .activity, isScheduled: true, waitForExisting: true)
            try Task.checkCancellation()
            try requireWipeGeneration(wipeGeneration)
            outcome = await triggerBackup(category: .activity, isScheduled: true, waitForExisting: true)
        }
        try Task.checkCancellation()
        try requireWipeGeneration(wipeGeneration)
        switch outcome {
        case .completed:
            return
        case .temporarilyUnavailable, .busy, .snapshotChanged:
            throw MetadataBackupError.activityTemporarilyUnavailable
        case .failed, .walletDependencyFailed:
            // A wipe or restore stops the activity upload; the metadata write stops with it rather than report a failure.
            if shouldSkipBackup() {
                throw CancellationError()
            }
            throw MetadataBackupError.activityBackupFailed
        }
    }

    /// Merges a stored copy of `category` into local state without replacing anything here. Returns whether anything
    /// changed.
    private func mergeStored(category: BackupCategory, data: Data, wipeGeneration: UInt64) async throws -> Bool {
        switch category {
        case .metadata:
            let migration = BackupFieldMigration.apply(data, fieldMigrations: [
                "tagMetadata": migrateBackupPreActivityMetadataJson,
            ])
            let payload: MetadataBackupV1
            do {
                payload = try JSONDecoder().decode(MetadataBackupV1.self, from: migration.data)
            } catch {
                throw UnreadableStoredCopy(underlying: error)
            }
            let merged = try await BackupMerge.mergeTagMetadata(payload.tagMetadata, activity: CoreService.shared.activity)
            // Noted once the tags are here, so a build that sees a row gone uploads activities that hold its tags. A row
            // folded into this device's row for its address counts as that row, which now holds its tags.
            let rows = Self.tagRowIds(payload.tagMetadata)
            try addStoredTagRows(Set(rows.map { merged.folded[$0] ?? $0 }), wipeGeneration: wipeGeneration)
            // Another device's removal of a Jade must hold here too, and survive this device's next upload.
            let marked = HwKnownDeviceStorage.restoreDroppedJadeWalletIds(payload.droppedJadeWalletIds ?? [], notify: false)
            let deleted = DeletedContacts().merge(payload.pubkyDeletedContacts ?? [:])
            let edits = Self.contactEdits(of: payload)
            // One of no known identity isn't the wallet's own, or it would be known.
            let ownIdentity = edits[ContactEdits.unknownIdentity] == nil ? nil : try? PubkyProfileManager.walletSeedPublicKey()
            let edited = ContactEdits().merge(edits, deleted: DeletedContacts().all, ownIdentity: ownIdentity)
            contactPhotos.checkAgain(after: data)
            let ring = RingContacts().merge(
                payload.pubkyRingContacts ?? [:], deleted: DeletedContacts().all, deletedThere: payload.pubkyDeletedContacts ?? [:]
            )
            let assigned = try await CoreService.shared.activity.keepHardwareContacts(
                payload.cache.hwActivityContacts, removed: payload.cache.detachedActivityContacts, notify: false
            )
            let cached = try await mergeCacheAndWalletNames(stored: data)
            return merged.changed || marked || deleted || edited || ring || assigned || cached
        case .activity:
            let migration = BackupFieldMigration.apply(data, fieldMigrations: [
                "activities": migrateBackupActivitiesJson,
                "activityTags": migrateBackupActivityTagsJson,
            ])
            let payload: ActivityBackupV1
            do {
                payload = try JSONDecoder().decode(ActivityBackupV1.self, from: AndroidBackupJson.normalized(migration.data))
            } catch {
                throw UnreadableStoredCopy(underlying: error)
            }
            return try await BackupMerge.mergeActivities(payload, activity: CoreService.shared.activity)
        default:
            return false
        }
    }

    /// The Paykit v0.1 fields every wallet backup carries on, taken from the stored backup the first time. Throws while a wallet
    /// restore still has to finish.
    func legacyPaykitWalletBackup() async throws -> LegacyPaykitWalletBackup {
        try walletRestoreGate.requireReplacementBackupAllowed()
        let wipeGeneration = try captureWipeGeneration()
        return try await LegacyPaykitWalletBackup.retained(
            storage: legacyPaykitStorage, sending: onchainAttempts.blockingAttempt(),
            whileCurrent: { write in
                // Written together with the check, so nothing of a wiped wallet is kept for the next one.
                try self.stateQueue.sync {
                    guard !self.isWiping, self.wipeGeneration == wipeGeneration else { throw CancellationError() }
                    try write()
                }
            }
        ) {
            try await self.fetchBackup(BackupCategory.wallet.rawValue)
        }
    }

    /// Adds the contacts another device on the same wallet deleted, as its stored metadata has them now.
    func mergeStoredDeletedContacts() async throws {
        struct Stored: Decodable {
            let pubkyDeletedContacts: [String: [String]]?
        }

        let wipeGeneration = try captureWipeGeneration()
        guard let data = try await fetchBackup(BackupCategory.metadata.rawValue) else { return }
        let deleted = try JSONDecoder().decode(Stored.self, from: data).pubkyDeletedContacts ?? [:]
        // Written together with the check, so nothing of a wiped wallet comes back after the wipe.
        try stateQueue.sync {
            guard !isWiping, self.wipeGeneration == wipeGeneration else { throw CancellationError() }
            _ = DeletedContacts().merge(deleted)
        }
    }

    /// Applies the cache fields and hardware wallet names another device's metadata copy adds, by the shared client's
    /// field rules; the tag rows merge above. Returns whether anything changed.
    private func mergeCacheAndWalletNames(stored: Data) async throws -> Bool {
        let names = HwKnownDeviceStorage.backupSnapshot()
        let renames = HwKnownDeviceStorage.backupRenames()
        let local = try await JSONEncoder().encode(MetadataCacheAndNames(
            cache: SettingsViewModel.shared.getAppCacheData(),
            hwWalletNames: names.isEmpty ? nil : names,
            hwWalletRenames: renames.isEmpty ? nil : renames
        ))
        let merged = try Self.mergedCacheAndNames(local: local, stored: stored)
        var cacheChanged = false
        if let cache = merged.cache {
            cacheChanged = await SettingsViewModel.shared.mergeAppCacheData(cache)
        }
        let addedNames = (merged.hwWalletNames ?? [:]).filter { names[$0.key] == nil }
        // Quiet, as the dropped Jade marks above: the caller marks the backup required when anything changed.
        // On the main actor, where the vendor managers write the same entries.
        let namesChanged = await MainActor.run {
            let before = HwKnownDeviceStorage.backupSnapshot()
            // A newer rename from the other device names a wallet this device already holds too. Applied before the
            // names, which would otherwise count as names held here and hold back a rename dated earliest.
            let renamed = HwKnownDeviceStorage.applyRenames(merged.hwWalletRenames ?? [:], notify: false)
            HwKnownDeviceStorage.restoreNames(addedNames, notify: false)
            return renamed || HwKnownDeviceStorage.backupSnapshot() != before
        }
        return cacheChanged || namesChanged
    }

    /// A stored copy the rules can't merge counts as unreadable, as one the metadata decode refuses does.
    static func mergedCacheAndNames(local: Data, stored: Data) throws -> MetadataCacheAndNames {
        do {
            return try JSONDecoder().decode(MetadataCacheAndNames.self, from: mergeJson(.metadata, local: local, stored: stored))
        } catch let error as VssMergeHandlerError {
            guard case .Undecodable = error else { throw error }
            throw UnreadableStoredCopy(underlying: error)
        } catch let error as Swift.DecodingError {
            throw UnreadableStoredCopy(underlying: error)
        }
    }

    /// The stored copy this device last wrote or merged; its digest tells it from another device's copy at that version.
    /// Read and saved on `stateQueue`, so a write and a startup merge never leave a version with another copy's digest.
    private func mergedCopy(_ category: BackupCategory) -> MergedCopy {
        stateQueue.sync {
            MergedCopy(
                version: (defaults.object(forKey: Self.mergedVersionKeyPrefix + category.rawValue) as? NSNumber)?.int64Value ?? 0,
                digest: defaults.data(forKey: Self.mergedDigestKeyPrefix + category.rawValue)
            )
        }
    }

    /// Saves `copy` as the one this device holds. Given a `wipeGeneration`, it saves only while that wallet is still the
    /// current one, checked in the same step, so a wipe never lands between the check and the save.
    private func setMergedCopy(_ copy: MergedCopy, category: BackupCategory, wipeGeneration: UInt64? = nil) throws {
        try stateQueue.sync {
            if let wipeGeneration {
                guard !isWiping, self.wipeGeneration == wipeGeneration else { throw CancellationError() }
            }
            defaults.set(NSNumber(value: copy.version), forKey: Self.mergedVersionKeyPrefix + category.rawValue)
            defaults.set(copy.digest, forKey: Self.mergedDigestKeyPrefix + category.rawValue)
        }
    }

    /// `<walletId>/<paymentId>` of each main-wallet row with a tag, its key in Core: only a tag can move onto an activity.
    static func tagRowIds(_ rows: [PreActivityMetadata]) -> Set<String> {
        // Hardware wallet tags travel in the metadata backup itself and never in the activity backup, so none is held for it.
        Set(rows.filter { row in
            row.walletId == WalletScope.default
                && row.tags.contains { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        }
        .map { $0.walletId + "/" + $0.paymentId })
    }

    /// Call on `stateQueue`.
    private func storedTagRows() -> Set<String>? {
        defaults.stringArray(forKey: Self.storedTagRowsKey).map(Set.init)
    }

    /// Call on `stateQueue`.
    private func setStoredTagRows(_ rows: Set<String>) {
        defaults.set(rows.sorted(), forKey: Self.storedTagRowsKey)
    }

    /// Adds rows the stored metadata copy now holds, and the log keeps them for a build running meanwhile. While the set
    /// is unknown, the merged copy's rows are all the next write replaces, so they become the set.
    private func addStoredTagRows(_ rows: Set<String>, wipeGeneration: UInt64) throws {
        try stateQueue.sync {
            guard !isWiping, self.wipeGeneration == wipeGeneration else { throw CancellationError() }
            if metadataBuildsRunning > 0 {
                mergedTagRowLog.append(contentsOf: rows)
            }
            setStoredTagRows(storedTagRows()?.union(rows) ?? rows)
        }
    }

    /// Restores the Spark exit data backup. Until that succeeds, or the backup is found absent (not just unreadable), the
    /// restore stays pending and the next backup attempt tries it again before uploading.
    func restoreSparkExit() async {
        defaults.set(true, forKey: Self.sparkExitRestorePendingKey)
        do {
            if let data = try await fetchBackup(BackupCategory.sparkExit.rawValue) {
                let backup: SparkExitBackupV1
                do {
                    backup = try JSONDecoder().decode(SparkExitBackupV1.self, from: data)
                } catch let error as Swift.DecodingError {
                    // A layout this app can't read never becomes readable here, so it is kept apart for an app that can.
                    Logger.warn("Unreadable '\(BackupCategory.sparkExit.rawValue)' backup: \(error)", context: "BackupService")
                    try await setAsideRejectedSparkExit(data)
                    // Another device may have written a backup meanwhile; it is read before anything replaces it.
                    guard try await fetchBackup(BackupCategory.sparkExit.rawValue) == data else { return }
                    defaults.removeObject(forKey: Self.sparkExitRestorePendingKey)
                    return
                }
                try await restoreExitBackup(backup)
                // Spark imports it only once connected, and may still reject it then.
                Logger.info("Staged '\(BackupCategory.sparkExit.rawValue)' for Spark's import", context: "BackupService")
            } else {
                Logger.warn("Restore null for: '\(BackupCategory.sparkExit.rawValue)'", context: "BackupService")
            }
            defaults.removeObject(forKey: Self.sparkExitRestorePendingKey)
        } catch {
            Logger.warn("Restore error for: '\(BackupCategory.sparkExit.rawValue)': \(error)", context: "BackupService")
        }
    }

    /// The remote exit backup when it still holds the staged data, byte for byte as it came; otherwise, as another device
    /// may have replaced it since, the staged data in a backup of its own, and whether the remote holds other data.
    private func rejectedSparkExitCopy(staged: String) async throws -> (data: Data, isReplacedRemotely: Bool) {
        let remote = try await fetchBackup(BackupCategory.sparkExit.rawValue)
        let remoteBackup = remote.flatMap { try? JSONDecoder().decode(SparkExitBackupV1.self, from: $0) }
        if let remote, remoteBackup?.exitState == staged {
            return (remote, false)
        }
        let copy = try JSONEncoder().encode(SparkExitBackupV1(
            version: 1,
            createdAt: UInt64(Date().timeIntervalSince1970 * 1000),
            network: remoteBackup?.network ?? SparkManager.exitBackupNetworkName(Env.network),
            exitState: staged
        ))
        return (copy, remote != nil)
    }

    /// Keeps exit data Spark can never import under a key of its own, so a fresh export doesn't replace it and it stays
    /// recoverable. The key is derived from the data, so devices setting different copies aside at once never overwrite
    /// each other's. Nothing reads them back yet.
    private func setAsideRejectedSparkExit(_ data: Data) async throws {
        let key = Self.rejectedSparkExitKey(for: data)
        guard try await fetchBackup(key) == nil else { return }
        try await uploadBackup(key, data)
        Logger.warn("Set Spark exit data Spark can't import aside as '\(key)'", context: "BackupService")
    }

    static func rejectedSparkExitKey(for data: Data) -> String {
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        return sparkExitRejectedKey + "_" + digest.prefix(16)
    }

    /// Nothing while an exit runs: the operators may stop reporting a leaf once it is being exited, so a fresh export
    /// could drop the very leaf a restored wallet needs. The backup from before the exit stays.
    private func sparkExitBackupData() async throws -> Data? {
        if await isSparkExitActive() {
            return nil
        }
        if let backupData {
            return try await backupData(.sparkExit)
        }
        guard let backup = try await SparkManager.shared.exitBackup() else { return nil }
        return try JSONEncoder().encode(backup)
    }

    /// Re-upload the envelopes whose Core-owned fields the restore had to migrate, so later restores
    /// read current wallet-scoped entries instead of re-running the legacy path forever. Uploads
    /// from the rows Core just persisted, so this can only ever publish state Core accepted.
    private func rewriteMigratedBackups(_ categories: Set<BackupCategory>) async {
        guard !categories.isEmpty else { return }

        Logger.info(
            "Rewriting migrated backups for: '\(categories.map(\.rawValue).sorted().joined(separator: ", "))'",
            context: "BackupService"
        )

        for category in categories {
            await triggerBackup(category: category)
        }
    }

    private func performRestore(
        category: BackupCategory,
        retainedData: Data? = nil,
        restoreAction: (Data) async throws -> Void
    ) async throws {
        do {
            let item = retainedData == nil ? try await vssBackupClient.getObject(key: category.rawValue) : nil
            let dataBytes = retainedData ?? item?.value

            if let dataBytes {
                try await restoreAction(dataBytes)
                try await recordRestoredCopy(dataBytes, version: item?.version, category: category)
                Logger.info("Restore success for: '\(category.rawValue)'", context: "BackupService")
            } else {
                Logger.warn("Restore null for: '\(category.rawValue)'", context: "BackupService")
            }
        } catch {
            // Only a total VSS failure surfaces otherwise, so without the error every category
            // fails silently. The benign "nothing backed up yet" case takes the branch above.
            Logger.warn("Restore error for: '\(category.rawValue)': \(error)", context: "BackupService")
            if BackupRestoreFailurePolicy.isFatal(category, error: error) {
                throw error
            }
        }

        if category == .wallet, try walletRestoreGate.hasPendingRestore() {
            return
        }
        markRestoreComplete(category: category)
    }

    /// Saves a restored copy of a merged category as this device's own, so the next write never merges it back as another
    /// device's, which would bring back what the restore left out. A copy the
    /// wallet restore kept from an earlier attempt has no known version: its digest alone tells it apart.
    func recordRestoredCopy(_ data: Data, version: Int64?, category: BackupCategory) async throws {
        guard Self.mergedCategories.contains(category) else { return }
        if category == .metadata {
            contactPhotos.checkAgain(after: data)
        }
        try setMergedCopy(.of(data, version: version ?? 0), category: category)
        await vssBackupClient.markSeen(key: category.rawValue, value: data)
    }

    /// The edits `backup` holds, those from a version that kept no identity included. In a backup of the wallet's own
    /// identity they are its edits, whether or not it can sign in now; of any other one they tell nothing.
    static func contactEdits(
        of backup: MetadataBackupV1, walletIdentity: () throws -> String = PubkyProfileManager.walletSeedPublicKey
    ) -> PubkyContactEdits {
        let edits = backup.pubkyContactEdits ?? [:]
        let older = (backup.pubkyContactProfileOverrides ?? [:]).filter { contact, profile in
            !edits.values.contains { $0[contact]?.profile == profile }
        }
        guard !older.isEmpty else { return edits }
        var identity = ContactEdits.unknownIdentity
        if backup.pubkySession?.kind == .localSeed {
            do {
                identity = try walletIdentity()
            } catch {
                Logger.warn("Failed to derive the wallet's own identity: \(error)", context: "BackupService")
            }
        }
        return edits.merged(with: [identity: older.mapValues { PubkyContactEdit(profile: $0) }])
    }

    /// The edits as an older version reads them back: the signed-in identity's and those of none known.
    static func contactProfileOverrides(of edits: PubkyContactEdits, signedIn: String?) -> [String: PubkyProfileData]? {
        let own = signedIn.flatMap { edits[PubkyPublicKeyFormat.normalized($0) ?? $0] } ?? [:]
        let profiles = (edits[ContactEdits.unknownIdentity] ?? [:]).merging(own) { $1 }.mapValues(\.profile)
        return profiles.isEmpty ? nil : profiles
    }

    /// The backup's info is frozen at its last upload: it only fills an empty cache, so a fresh restore keeps fee rates when
    /// the first fetch fails, and it never replaces info already fetched.
    static func blocktankInfoToRestore<Info>(backup: Info?, cached: Info?) -> Info? {
        cached == nil ? backup : nil
    }

    /// Backups made before Blocktank stopped selling channels hold its orders, which the app no longer backs up.
    private func restoreBlocktankOrders() async {
        do {
            guard let dataBytes = try await vssBackupClient.getObject(key: Self.blocktankBackupKey)?.value else { return }
            let payload = try JSONDecoder().decode(BlocktankBackupV1.self, from: AndroidBackupJson.normalized(dataBytes))

            try await CoreService.shared.blocktank.upsertOrdersList(payload.orders)
            try await CoreService.shared.blocktank.upsertCjitEntriesList(payload.cjitEntries)

            let cachedInfo = try await CoreService.shared.blocktank.info(refresh: false)
            if let info = Self.blocktankInfoToRestore(backup: payload.info, cached: cachedInfo) {
                try await CoreService.shared.blocktank.setInfo(info)
            }

            Logger.info("Restored \(payload.orders.count) orders, \(payload.cjitEntries.count) CJITs", context: "BackupService")
        } catch {
            Logger.warn("Restore error for: '\(Self.blocktankBackupKey)': \(error)", context: "BackupService")
        }
    }

    func markRestoreComplete(category: BackupCategory) {
        let currentTime = UInt64(Date().timeIntervalSince1970)
        updateBackupStatus(category: category) { status in
            if category == .wallet, status.isRequired {
                return BackupItemStatus(synced: status.synced, required: status.required, running: false)
            }
            return BackupItemStatus(
                synced: currentTime,
                required: currentTime,
                running: false
            )
        }
    }
}

/// The cache and hardware wallet names of a metadata backup, the fields this device merges by the shared client's rules.
struct MetadataCacheAndNames: Codable {
    let cache: AppCacheData?
    let hwWalletNames: [String: String]?
    var hwWalletRenames: [String: HwWalletRename]?
}

extension MetadataCacheAndNames {
    /// Renames this build can't read are left out, as the metadata decode does, so they never fail the cache and names.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        cache = try c.decodeIfPresent(AppCacheData.self, forKey: .cache)
        hwWalletNames = try c.decodeIfPresent([String: String].self, forKey: .hwWalletNames)
        hwWalletRenames = try? c.decodeIfPresent([String: HwWalletRename].self, forKey: .hwWalletRenames)
    }
}

/// A failure reading this device's own state during a merge. The merge client takes a decode failure for a stored copy
/// it can't read and writes over that copy, so one of this device's own fails the write instead.
struct LocalMergeStateUnavailable: Error, CustomStringConvertible {
    let underlying: Error
    var description: String {
        "This device's state can't be read for the merge: \(underlying)"
    }

    static func wrapping<T>(_ operation: () async throws -> T) async throws -> T {
        do {
            return try await operation()
        } catch where error is Swift.DecodingError || error is UnreadableStoredCopy {
            throw LocalMergeStateUnavailable(underlying: error)
        }
    }
}

/// The stored copy one merged write merged, so the write carries the keys only that copy has.
private final class MergedStoredCopy: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Data?

    func set(_ stored: Data) {
        lock.withLock { self.stored = stored }
    }

    func applied(to local: Data, category: BackupCategory) throws -> Data {
        guard let stored = lock.withLock({ stored }) else { return local }
        return try BackupService.mergeJson(category, local: local, stored: stored)
    }
}

enum WalletBackupSnapshotError: Error {
    case changed
}

final class WalletBackupChangeTracker {
    static var localChanges: AnyPublisher<Void, Never> {
        changesBesidePaykit.merge(with: PaykitWalletBackupStore.walletBackupDataChangedPublisher).eraseToAnyPublisher()
    }

    static var changesBesidePaykit: AnyPublisher<Void, Never> {
        Publishers.MergeMany([
            TransferStorage.shared.transfersChangedPublisher.map { _ in () }.eraseToAnyPublisher(),
            ReceiveAddressReservationStore.walletBackupDataChangedPublisher,
            OnchainSendAttemptStore.walletBackupDataChangedPublisher,
            UsdtWalletManager.walletBackupDataChangedPublisher,
            WatchOnlyAccountStore.walletBackupDataChangedPublisher,
        ]).eraseToAnyPublisher()
    }

    private let lock = NSLock()
    private var version: UInt64 = 0
    private var subscription: AnyCancellable?

    init(changes: AnyPublisher<Void, Never> = localChanges) {
        subscription = changes.sink { [weak self] _ in
            guard let self else { return }
            lock.withLock { self.version &+= 1 }
        }
    }

    func capture<T>(_ snapshot: () async throws -> T) async throws -> T {
        for attempt in 1 ... 3 {
            try Task.checkCancellation()
            let initialVersion = lock.withLock { version }
            do {
                let result = try await snapshot()
                try Task.checkCancellation()
                guard lock.withLock({ version == initialVersion }) else { throw WalletBackupSnapshotError.changed }
                return result
            } catch WalletBackupSnapshotError.changed {
                try Task.checkCancellation()
                Logger.debug("Wallet snapshot changed during capture (attempt \(attempt)/3)", context: "BackupService")
                if attempt == 3 {
                    throw WalletBackupSnapshotError.changed
                }
            }
        }
        throw WalletBackupSnapshotError.changed
    }
}

/// The lock owns every access to subscription storage; no mutable collection escapes.
final class BackupObservationSubscriptions: @unchecked Sendable {
    private let lock = NSLock()
    private var subscriptions = Set<AnyCancellable>()

    func store(_ subscription: AnyCancellable) {
        lock.withLock { _ = subscriptions.insert(subscription) }
    }

    func cancelAll() {
        let cancelled = lock.withLock {
            let cancelled = subscriptions
            subscriptions.removeAll()
            return cancelled
        }
        // Cancellation can re-enter subscription storage; do not hold its lock across callbacks.
        cancelled.forEach { $0.cancel() }
    }
}

private extension AnyCancellable {
    func store(in subscriptions: BackupObservationSubscriptions) {
        subscriptions.store(self)
    }
}

actor WalletBackupWriter {
    private var previous: Task<Void, Error>?

    func waitUntilIdle() async {
        _ = try? await previous?.value
    }

    func write(_ operation: @escaping @Sendable () async throws -> Void) async throws {
        let preceding = previous
        let task = Task {
            _ = try? await preceding?.value
            try Task.checkCancellation()
            try await operation()
        }
        previous = task
        try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }
}

struct BackupFailureNotificationGate {
    private var isActive = false
    private var isRecovering = false
    private var lastNotificationTime: UInt64?

    mutating func setActive(_ isActive: Bool) {
        self.isActive = isActive
    }

    mutating func beginForegroundRecovery() -> Bool {
        guard !isRecovering else { return false }
        isRecovering = true
        return true
    }

    mutating func endForegroundRecovery() {
        isRecovering = false
    }

    func shouldCheckForFailedBackups(isObserving: Bool) -> Bool {
        isActive && isObserving
    }

    static func hasFailedBackup(
        _ status: BackupItemStatus,
        at currentTime: UInt64,
        failureAge: UInt64
    ) -> Bool {
        status.isRequired && !status.running && currentTime >= status.required &&
            currentTime - status.required > failureAge
    }

    mutating func shouldNotify(
        at currentTime: UInt64,
        notificationInterval: UInt64
    ) -> Bool {
        guard isActive, !isRecovering else { return false }

        if let lastNotificationTime {
            guard currentTime >= lastNotificationTime,
                  currentTime - lastNotificationTime >= notificationInterval
            else {
                return false
            }
        }

        lastNotificationTime = currentTime
        return true
    }
}

enum SparkExitBackupError: Error {
    /// The restore couldn't read the remote backup or import it yet, so a fresh export must not replace it.
    case restorePending
}

/// Which Spark exit data generation the backup was last marked for, so observing restarting on a foreground marks it
/// only when the exit data changed meanwhile.
struct SparkExitBackupMark {
    private var markedVersion: Int?

    /// True when `version` is an exit data generation not marked yet, and records it; nil while Spark is disconnected.
    mutating func claim(version: Int?) -> Bool {
        guard let version, version != markedVersion else { return false }
        markedVersion = version
        return true
    }
}

/// Cancels a backup run its caller owns, even when the cancel arrives before the caller has resumed with that run.
private final class BackupRunCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var task: Task<BackupService.BackupOutcome, Never>?
    private var isCancelled = false

    func attach(_ task: Task<BackupService.BackupOutcome, Never>) {
        let cancelled = lock.withLock {
            self.task = task
            return isCancelled
        }
        if cancelled {
            task.cancel()
        }
    }

    func cancel() {
        let task = lock.withLock {
            isCancelled = true
            return self.task
        }
        task?.cancel()
    }
}
