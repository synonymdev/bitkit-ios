@testable import Bitkit
import Combine
import os
import Paykit
import VssRustClientFfi
import XCTest

@MainActor
final class BackupServiceTests: XCTestCase {
    func testExplicitBackupsRefusePayloadCaptureDuringWipe() async throws {
        let suite = "BackupServiceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let recorder = BackupRecorder()
        let service = BackupService(defaults: defaults, backupData: { _ in
            await recorder.recordExport()
            return Data("original-wallet".utf8)
        }, uploadBackup: { key, data in
            await recorder.recordUpload(key: key, data: data)
        })
        service.setWiping(true)
        for category in [BackupCategory.settings, .widgets, .activity] {
            let outcome = await service.triggerBackup(category: category)
            XCTAssertEqual(outcome, .failed)
        }
        let exports = await recorder.exports
        let uploads = await recorder.uploads
        XCTAssertEqual(exports, 0)
        XCTAssertTrue(uploads.isEmpty)
        service.setWiping(false)
        await service.stopObservingBackups()
    }

    func testExplicitPayloadCannotUploadAfterWipeFlagReopens() async throws {
        let suite = "BackupServiceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let captured = expectation(description: "Original wallet payload capture held")
        let gate = BackupDelayGate()
        let recorder = BackupRecorder()
        let service = BackupService(defaults: defaults, backupData: { _ in
            await gate.wait(started: captured)
            return Data("original-wallet".utf8)
        }, uploadBackup: { key, data in
            await recorder.recordUpload(key: key, data: data)
        })
        let backup = Task { await service.triggerBackup(category: .settings) }
        await fulfillment(of: [captured], timeout: 2)
        service.setWiping(true)
        service.setWiping(false)
        await gate.release()
        let outcome = await backup.value
        XCTAssertEqual(outcome, .failed)
        let uploads = await recorder.uploads
        XCTAssertTrue(uploads.isEmpty)
        XCTAssertTrue(service.getBackupStatus(category: .settings).isRequired)
        XCTAssertFalse(service.getBackupStatus(category: .settings).running)
        await service.stopObservingBackups()
    }

    func testSparkExportCannotUploadDuringWipe() async throws {
        try await assertSparkExportBlocked { service, _ in service.setWiping(true) }
    }

    func testSparkExportCannotUploadAfterWipeFlagReopens() async throws {
        try await assertSparkExportBlocked { service, _ in
            service.setWiping(true)
            service.setWiping(false)
        }
    }

    func testCancelledSparkExportCannotUpload() async throws {
        try await assertSparkExportBlocked { _, backup in backup.cancel() }
    }

    func testSparkExportCannotReplaceBackupAfterExitStarts() async throws {
        var exiting = false
        try await assertSparkExportBlocked(isExiting: { exiting }) { _, _ in exiting = true }
    }

    private func assertSparkExportBlocked(
        isExiting: @escaping () -> Bool = { false },
        invalidate: (BackupService, Task<BackupService.BackupOutcome, Never>) -> Void
    ) async throws {
        let suite = "BackupServiceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let captured = expectation(description: "Spark export is held")
        let gate = BackupDelayGate()
        let recorder = BackupRecorder()
        let service = BackupService(defaults: defaults, backupData: { _ in
            await gate.wait(started: captured)
            return Data("original-exit-state".utf8)
        }, isSparkExitActive: { isExiting() }, uploadBackup: { key, data in
            await recorder.recordUpload(key: key, data: data)
        })
        let backup = Task { await service.triggerBackup(category: .sparkExit) }
        await fulfillment(of: [captured], timeout: 2)
        invalidate(service, backup)
        await gate.release()
        let outcome = await backup.value
        XCTAssertEqual(outcome, .failed)
        let uploads = await recorder.uploads
        XCTAssertTrue(uploads.isEmpty)
        XCTAssertTrue(service.getBackupStatus(category: .sparkExit).isRequired)
        XCTAssertFalse(service.getBackupStatus(category: .sparkExit).running)
        service.setWiping(false)
        await service.stopObservingBackups()
    }

    func testReleasedVssAuthTransportIsTemporaryWithoutRetryingAuthorizationFailures() {
        let requestFailure = "error sending request for url (https://backup.example/lnurl_auth/auth)"
        for details in [requestFailure, "error performing external request: \(requestFailure)",
                        "LNURL authentication timed out", "error performing external request: LNURL authentication timed out",
                        "error sending request", "error performing external request: error sending request",
                        "error sending request for url (http://127.0.0.1:1/custom/callback)",
                        "error sending request for url (http://[::1]:8080/auth?value=a%20b)",
                        "error sending request for url (https://xn--bcher-kva.example/auth)"]
        {
            XCTAssertTrue(BackupService.isTemporaryBackupFailure(VssError.AuthError(errorDetails: details)), details)
        }
        for details in [
            "permission denied",
            "invalid JWT",
            "LNURL authentication timed out after retry",
            "error sending request body",
            "prefix error sending request",
            "HTTP status client error (401 Unauthorized)",
            "error decoding response body",
            "error performing external request: permission denied",
            "error performing external request: error performing external request: \(requestFailure)",
            "prefix \(requestFailure)",
            "\(requestFailure) suffix",
            "error sending request for url (not a URL)",
            "error sending request for url (file://example.com/auth)",
            "error sending request for url (https:///auth)",
            "error sending request for url (https://backup.example/auth) trailing)",
            "error sending request for url (https://backup.example/auth path)",
            "error sending request for url (https://%20/auth)",
            "error sending request for url (https://auth%20example.com/auth)",
            "error sending request for url (https://%2F/auth)",
            "error sending request for url (https://%3A/auth)",
            "error sending request for url (https://%40/auth)",
            "error sending request for url (https://[abc]/auth)",
            "error sending request for url (https://[:::]/auth)",
            "error sending request for url (https://host:99999/auth)",
        ] {
            XCTAssertFalse(BackupService.isTemporaryBackupFailure(VssError.AuthError(errorDetails: details)), details)
        }
        XCTAssertFalse(BackupService.isTemporaryBackupFailure(VssError.UnknownError(errorDetails: requestFailure)))
    }

    func testReleasedVssAuthTransportRetriesScheduledSettingsWithoutObservation() async throws {
        let suite = "BackupServiceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let completed = expectation(description: "Settings acknowledged after auth transport recovers")
        var attempts = 0
        var delays: [UInt64] = []
        let payload = Data("settings-snapshot".utf8)
        let service = BackupService(defaults: defaults, backupData: { _ in payload }, uploadBackup: { key, data in
            XCTAssertEqual(key, BackupCategory.settings.rawValue)
            XCTAssertEqual(data, payload)
            attempts += 1
            if attempts == 1 {
                throw VssError.AuthError(errorDetails: "error performing external request: error sending request for url (http://127.0.0.1:1/auth)")
            }
        }, waitForBackupDelay: {}, waitForTemporaryFailureDelay: { delays.append($0) })
        await service.stopObservingBackups()
        let subscription = service.backupStatusesPublisher
            .filter { $0[.settings].map { !$0.isRequired && !$0.running } == true }
            .first().sink { _ in completed.fulfill() }
        service.markBackupRequired(category: .settings)
        await fulfillment(of: [completed], timeout: 3)
        subscription.cancel()
        service.setWiping(true)
        await service.stopObservingBackups()
        XCTAssertEqual(attempts, 2)
        XCTAssertEqual(delays, [10_000_000_000])
        XCTAssertFalse(service.getBackupStatus(category: .settings).isRequired)
    }

    func testScheduledBackupsRetryAfterVssSetupTimesOutWithObservationStopped() async throws {
        for category in [BackupCategory.wallet, .usdt] {
            let suite = "BackupServiceTests.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let completed = expectation(description: "\(category.rawValue) backup completed after setup recovered")
            let payload = Data(category.rawValue.utf8)
            var attempts = 0
            var retryDelays: [UInt64] = []
            let service = BackupService(defaults: defaults, backupData: { _ in payload }, uploadBackup: { key, data in
                XCTAssertEqual(key, category.rawValue)
                XCTAssertEqual(data, payload)
                attempts += 1
                if attempts == 1 {
                    try await Bitkit.VssBackupClient.shared.withSetupTimeout(seconds: 0.01) {
                        try await Task.sleep(nanoseconds: 60_000_000_000)
                    }
                }
            }, waitForBackupDelay: {}, waitForTemporaryFailureDelay: { retryDelays.append($0) })
            await service.stopObservingBackups()
            let subscription = service.backupStatusesPublisher
                .filter { $0[category].map { !$0.isRequired && !$0.running } == true }
                .first().sink { _ in completed.fulfill() }
            service.markBackupRequired(category: category)
            await fulfillment(of: [completed], timeout: 3)
            subscription.cancel()
            await service.stopObservingBackups()
            XCTAssertEqual(attempts, 2)
            XCTAssertEqual(retryDelays, [10_000_000_000])
            XCTAssertFalse(service.getBackupStatus(category: category).isRequired)
        }
        XCTAssertFalse(BackupService.isTemporaryBackupFailure(Bitkit.AppError(message: "Operation timed out", debugMessage: nil)))
    }

    func testReleasedVssAuthorizationDenialStaysPendingWithoutAutomaticRetry() async throws {
        let suite = "BackupServiceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let attempted = expectation(description: "Authorization refused")
        let retried = expectation(description: "Authorization refusal automatically retried")
        retried.isInverted = true
        var attempts = 0
        let service = BackupService(defaults: defaults, backupData: { _ in Data("settings-snapshot".utf8) }, uploadBackup: { _, _ in
            attempts += 1
            if attempts == 1 {
                attempted.fulfill()
            } else {
                retried.fulfill()
            }
            throw VssError.AuthError(errorDetails: "permission denied")
        }, waitForBackupDelay: {}, waitForTemporaryFailureDelay: { _ in retried.fulfill() })
        await service.stopObservingBackups()
        service.markBackupRequired(category: .settings)
        await fulfillment(of: [attempted], timeout: 3)
        await fulfillment(of: [retried], timeout: 0.2)
        service.setWiping(true)
        await service.stopObservingBackups()
        XCTAssertEqual(attempts, 1)
        XCTAssertTrue(service.getBackupStatus(category: .settings).isRequired)
        XCTAssertFalse(service.getBackupStatus(category: .settings).running)
    }

    func testPendingRestoreRetriesRejectWipeBeforeReadingOrChangingBackupState() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        for state in ["reserved", "persisted", "unreadable"] {
            for pendingReadFails in [false, true] {
                let marker = directory.appendingPathComponent(UUID().uuidString)
                let admission = ProfileOperationAdmission(store: ProfileRemovalStore(url: marker))
                let scope = try admission.reserve(kind: .walletWipe, id: UUID())
                defer { admission.release(scope) }
                if state != "reserved" {
                    try admission.persist(scope)
                    admission.release(scope)
                }
                if state == "unreadable" {
                    try Data("unreadable".utf8).write(to: marker)
                }
                let suite = "RestoreWipe.\(UUID().uuidString)"
                let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
                defer { defaults.removePersistentDomain(forName: suite) }
                var reads = 0
                let gate = WalletBackupRestoreGate(load: {
                    reads += 1
                    if pendingReadFails {
                        throw KeychainError.failedToLoad
                    }
                    return Data("retained-wallet".utf8)
                }, store: { _ in XCTFail("Rejected restore changed its pending payload") },
                clear: { XCTFail("Rejected restore cleared its pending gate") })
                let service = BackupService(defaults: defaults, profileAdmission: admission, walletRestoreGate: gate)
                XCTAssertTrue(service.hasPendingWalletRestore())
                XCTAssertEqual(reads, 1, "The pending restore decision must exercise its keychain read")
                let readsBeforeRetry = reads
                for legacyRecovery in [false, true] {
                    do {
                        if legacyRecovery {
                            try await service.restoreUsdtRecoveryAfterLegacyMigration()
                        } else {
                            try await service.performFullRestoreFromLatestBackup()
                        }
                        XCTFail("Restore started while wallet admission was closed: \(state)")
                    } catch is ProfileRemovalStore.StoreError {}
                }
                XCTAssertEqual(reads, readsBeforeRetry, "Admission must precede restore payload access")
                XCTAssertTrue(service.hasPendingWalletRestore())
            }
        }
    }

    func testWipeDrainsRestoreTailAndRejectsItsCompletionBeforeReplacement() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        for cancelled in [false, true] {
            let marker = directory.appendingPathComponent(UUID().uuidString)
            let storage = directory.appendingPathComponent(UUID().uuidString)
            let admission = ProfileOperationAdmission(store: ProfileRemovalStore(url: marker))
            let entered = expectation(description: "Restore reached its local write")
            let gate = BackupDelayGate()
            var pending: Data?
            let restoreGate = WalletBackupRestoreGate(load: { pending }, store: { pending = $0 }, clear: { pending = nil })
            var didStart = false
            let restoring = Task {
                try await admission.withWalletRestore {
                    _ = try await restoreGate.performRestore { _ in
                        try restoreGate.retain(Data("retained-wallet".utf8))
                        try await admission.withSessionTransition {
                            try admission.checkCurrent()
                        }
                        XCTAssertNoThrow(try admission.snapshot(), "Wallet restore must not hold profile exclusivity")
                        await gate.wait(started: entered)
                        try Data("original-wallet".utf8).write(to: storage)
                        return true
                    }
                }
                didStart = true
            }
            await fulfillment(of: [entered], timeout: 3)
            let wipe = try admission.reserve(kind: .walletWipe, id: UUID())
            defer { admission.release(wipe) }
            if cancelled {
                restoring.cancel()
            }
            XCTAssertThrowsError(try admission.persist(wipe), "Restore still owns its actual write tail")
            let wiping = Task {
                try await admission.drain(before: wipe)
                try admission.persist(wipe)
                try FileManager.default.removeItem(at: storage)
            }
            await gate.release()
            do {
                try await restoring.value
                XCTFail("Invalidated restore reported success")
            } catch is CancellationError {
                XCTAssertTrue(cancelled)
            } catch is ProfileRemovalStore.StoreError {
                XCTAssertFalse(cancelled)
            }
            try await wiping.value
            XCTAssertFalse(didStart)
            XCTAssertFalse(FileManager.default.fileExists(atPath: storage.path))
            XCTAssertNil(pending)
            try admission.complete(wipe)
            admission.release(wipe)
            try await admission.withWalletRestore {
                _ = try await restoreGate.performRestore { _ in
                    try Data("replacement-wallet".utf8).write(to: storage)
                    return true
                }
            }
            XCTAssertEqual(try Data(contentsOf: storage), Data("replacement-wallet".utf8))
            XCTAssertNoThrow(try restoreGate.requireReplacementBackupAllowed())
        }
    }

    func testAMarkIsForgottenUnlessItIsStillThere() throws {
        struct KeychainFails: Error {}
        let left = WalletBackupRestoreGate(load: { Data() }, store: { _ in }, clear: { throw KeychainFails() })
        XCTAssertThrowsError(try left.forget())
        let unreadable = WalletBackupRestoreGate(load: { throw KeychainFails() }, store: { _ in }, clear: { throw KeychainFails() })
        XCTAssertThrowsError(try unreadable.forget())
        let absent = WalletBackupRestoreGate(load: { nil }, store: { _ in }, clear: { throw KeychainFails() })
        XCTAssertNoThrow(try absent.forget())
    }

    /// Not even by hand, as after a change on the screen of the failed restore: the server has what the restore needs.
    func testNoCategoryIsUploadedWhileARestoreIsOwed() async throws {
        let suite = "BackupServiceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var mark: Data? = Data()
        var uploads: [String] = []
        let service = BackupService(
            defaults: defaults,
            walletRestoreGate: WalletBackupRestoreGate(load: { mark }, store: { mark = $0 }, clear: { mark = nil }),
            backupData: { _ in Data("{}".utf8) }, isSparkExitActive: { false },
            uploadBackup: { key, _ in uploads.append(key) },
            importStagedSparkExit: { .nothingStaged }
        )
        let plain: [BackupCategory] = [.settings, .widgets, .activity, .sparkExit]
        for category in plain + [.metadata] {
            service.markBackupRequired(category: category, schedule: false)
            let outcome = await service.triggerBackup(category: category)
            XCTAssertFalse(outcome == .completed, category.rawValue)
            XCTAssertTrue(service.getBackupStatus(category: category).isRequired, category.rawValue)
        }
        XCTAssertEqual(uploads, [])

        mark = nil
        for category in plain {
            let outcome = await service.triggerBackup(category: category)
            XCTAssertTrue(outcome == .completed, category.rawValue)
        }
        XCTAssertEqual(uploads, plain.map(\.rawValue))
    }

    func testAHeldChangeGoesUpAfterARestoreThatFoundNoCopyAndIsNotLate() throws {
        let suite = "BackupServiceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let held = BackupItemStatus(synced: 1, required: 2, running: false)
        let statuses = [BackupCategory.settings.rawValue: held, BackupCategory.widgets.rawValue: held]
        try defaults.set(JSONEncoder().encode(statuses), forKey: "backupStatuses")
        let service = BackupService(defaults: defaults)

        service.endRestore(category: .settings, hasStoredCopy: false)
        service.endRestore(category: .widgets, hasStoredCopy: true)
        let before = UInt64(Date().timeIntervalSince1970)
        service.restartAgeOfHeldBackups()

        XCTAssertTrue(service.getBackupStatus(category: .settings).isRequired)
        XCTAssertGreaterThanOrEqual(service.getBackupStatus(category: .settings).required, before)
        XCTAssertFalse(service.getBackupStatus(category: .widgets).isRequired, "The stored copy replaced the change")
        XCTAssertFalse(service.getBackupStatus(category: .activity).isRequired)
    }

    /// The upload waits for the start of the wallet, which waits for the restore.
    func testAMigratedBackupIsUploadedAfterTheRestore() throws {
        let suite = "BackupServiceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var uploads: [String] = []
        let service = BackupService(defaults: defaults, backupData: { _ in Data() }, uploadBackup: { key, _ in uploads.append(key) })
        service.markRestoreComplete(category: .activity)
        XCTAssertFalse(service.getBackupStatus(category: .activity).isRequired)
        service.requireMigratedBackups([.activity])
        XCTAssertTrue(uploads.isEmpty)
        XCTAssertTrue(service.getBackupStatus(category: .activity).isRequired)
        XCTAssertFalse(service.getBackupStatus(category: .metadata).isRequired)
        let relaunched = BackupService(defaults: defaults)
        XCTAssertTrue(relaunched.getBackupStatus(category: .activity).isRequired, "The app can end before the upload")
    }

    func testMetadataLocalFailureRetainsWalletGateAndRemoteAuthFailureCanComplete() async throws {
        for localFailure in [true, false] {
            let suite = "BackupServiceTests.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let service = BackupService(defaults: defaults)
            service.markBackupRequired(category: .metadata, schedule: false)
            let before = service.getBackupStatus(category: .metadata)
            var pending: Data?
            let gate = WalletBackupRestoreGate(load: { pending }, store: { pending = $0 }, clear: { pending = nil })
            let retainedWallet = Data("complete-wallet-sentinel".utf8)
            var credentialKeys = Set([KeychainEntryType.paykitSession.storageKey, KeychainEntryType.pubkySecretKey.storageKey])
            var overrides = 0
            var continued = false
            do {
                _ = try await gate.performRestore { _ in
                    try gate.retain(retainedWallet)
                    try await service.performRestore(category: .metadata, retainedData: Data("metadata".utf8)) { _ in
                        try await BackupService.restoreProfileMetadata {
                            try await PubkyProfileManager.restoreSessionBackupState(nil,
                                                                                    loadKeychainString: { _ in nil },
                                                                                    persistKeychainString: { _, _ in
                                                                                        XCTFail("No new key for absent profile")
                                                                                    },
                                                                                    deleteKeychainValue: { key in
                                                                                        if localFailure,
                                                                                           key.storageKey == KeychainEntryType.pubkySecretKey
                                                                                               .storageKey
                                                                                        {
                                                                                            throw KeychainError.failedToDelete
                                                                                        }
                                                                                        credentialKeys.remove(key.storageKey)
                                                                                    }, removeOwnSharedRecords: {}, forgetSessionAccess: {})
                            throw PubkyServiceError.authFailed("Remote authorization unavailable after local cleanup")
                        } installOverrides: { overrides += 1 }
                    }
                    continued = true
                    return true
                }
                XCTAssertFalse(localFailure)
            } catch is ProfileSessionRestoreLocalError { XCTAssertTrue(localFailure) }
            if localFailure {
                XCTAssertEqual(credentialKeys, [KeychainEntryType.pubkySecretKey.storageKey])
                XCTAssertEqual(overrides, 0)
                XCTAssertFalse(continued)
                XCTAssertEqual(service.getBackupStatus(category: .metadata), before)
                XCTAssertEqual(pending, retainedWallet)
                XCTAssertThrowsError(try gate.requireReplacementBackupAllowed())
                for completionStart in [false, true] {
                    XCTAssertTrue(try WalletBackupRestoreGate.blocksWalletStart(isRestoreRunning: false,
                                                                                hasPendingRestore: gate.hasPendingRestore(),
                                                                                isRestoreCompletionStart: completionStart))
                }
            } else {
                XCTAssertTrue(credentialKeys.isEmpty)
                XCTAssertEqual(overrides, 1)
                XCTAssertTrue(continued)
                XCTAssertFalse(service.getBackupStatus(category: .metadata).isRequired)
                XCTAssertNil(pending)
            }
            service.setWiping(true)
            await service.stopObservingBackups()
        }
    }

    func testReleasedVssConnectionErrorIsTemporaryWithoutBroadUnknownRetry() {
        XCTAssertTrue(BackupService.isTemporaryBackupFailure(
            VssError.UnknownError(errorDetails: "error sending request for url (http://127.0.0.1:1/putObjects)")
        ))
        XCTAssertTrue(BackupService.isTemporaryBackupFailure(
            VssError.UnknownError(errorDetails: "error sending request for url (https://backup.example/vss/putObjects)")
        ))
        for path in ["getObject", "listKeyVersions"] {
            XCTAssertTrue(BackupService.isTemporaryBackupFailure(
                VssError.UnknownError(errorDetails: "error sending request for url (https://backup.example/vss/\(path))")
            ))
        }
        for details in ["invalid ciphertext", "permission denied", "HTTP status client error (401 Unauthorized)",
                        "error sending request for url (not a URL)", "prefix error sending request for url (https://example.com)",
                        "error sending request for url (https://example.com/deleteObject)",
                        "error sending request for url (file://example.com/putObjects)",
                        "error sending request for url (https:///putObjects)",
                        "error sending request for url (https://example.com/putObjects) suffix"]
        {
            XCTAssertFalse(BackupService.isTemporaryBackupFailure(VssError.UnknownError(errorDetails: details)))
        }
        XCTAssertFalse(BackupService.isTemporaryBackupFailure(URLError(.notConnectedToInternet)))
        XCTAssertFalse(BackupService.isTemporaryBackupFailure(CancellationError()))
    }

    func testReleasedVssConnectionFailureRetriesStoppedUsdtWithBoundedBackoff() async throws {
        let suite = "BackupServiceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let completed = expectation(description: "Recovery upload acknowledged after connection resumes")
        var attempts = 0
        var delays: [UInt64] = []
        let payload = Data("same-signed-recovery".utf8)
        let service = BackupService(defaults: defaults, backupData: { _ in payload }, uploadBackup: { key, data in
            XCTAssertEqual(key, BackupCategory.usdt.rawValue)
            XCTAssertEqual(data, payload)
            attempts += 1
            if attempts <= 8 {
                throw VssError.UnknownError(errorDetails: "error sending request for url (http://127.0.0.1:1/putObjects)")
            }
        }, waitForBackupDelay: {}, waitForTemporaryFailureDelay: { delays.append($0) })
        await service.stopObservingBackups()
        let subscription = service.backupStatusesPublisher
            .filter { $0[.usdt].map { !$0.isRequired && !$0.running } == true }
            .first().sink { _ in completed.fulfill() }
        service.markBackupRequired(category: .usdt)
        await fulfillment(of: [completed], timeout: 10)
        subscription.cancel()
        service.setWiping(true)
        await service.stopObservingBackups()
        XCTAssertEqual(attempts, 9)
        XCTAssertEqual(delays, [10, 20, 40, 80, 160, 300, 300, 300].map { UInt64($0) * 1_000_000_000 })
        XCTAssertFalse(service.getBackupStatus(category: .usdt).isRequired)
    }

    func testRepeatedPendingNotificationsDoNotRewriteUnchangedDurableStatus() throws {
        let suite = "BackupServiceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(CountingBackupDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let required = UInt64(Date().timeIntervalSince1970) + 3600
        let pending = BackupItemStatus(synced: 0, required: required, running: false)
        try defaults.set(JSONEncoder().encode([BackupCategory.wallet.rawValue: pending]), forKey: "backupStatuses")
        let service = BackupService(defaults: defaults)
        let writes = defaults.backupStatusWrites
        for _ in 0 ..< 200 {
            service.markBackupRequired(category: .wallet, schedule: false)
        }
        XCTAssertEqual(defaults.backupStatusWrites, writes)
        XCTAssertEqual(service.getBackupStatus(category: .wallet), pending)
        let restarted = BackupService(defaults: defaults)
        XCTAssertEqual(restarted.getBackupStatus(category: .wallet), pending)
    }

    func testMergedUploadStopsWhenAWipeStartsDuringIt() async throws {
        let suite = "BackupServiceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let recorder = BackupRecorder()
        var service: BackupService?
        var merged = false
        var built = false
        service = BackupService(defaults: defaults, backupData: { _ in Data("activity".utf8) }, uploadBackup: { key, data in
            await recorder.recordUpload(key: key, data: data)
        }, putMerged: { _, _, merge, build in
            service?.setWiping(true)
            service?.setWiping(false)
            do {
                try await merge(Data("other-device".utf8))
                merged = true
            } catch is CancellationError {}
            _ = try await build()
            built = true
            return .of(Data("activity".utf8), version: 2)
        })
        let sut = try XCTUnwrap(service)
        let outcome = await sut.triggerBackup(category: .activity)
        XCTAssertEqual(outcome, .failed)
        XCTAssertFalse(merged)
        XCTAssertFalse(built)
        let uploads = await recorder.uploads
        XCTAssertTrue(uploads.isEmpty)
        XCTAssertNil(defaults.object(forKey: "backupMergedVersion.\(BackupCategory.activity.rawValue)"))
        XCTAssertNil(defaults.object(forKey: "backupMergedDigest.\(BackupCategory.activity.rawValue)"))
        await sut.stopObservingBackups()
    }

    func testATransportErrorIsATemporaryBackupFailureAndAnUnreadableCopyIsNot() {
        XCTAssertTrue(BackupService.isTemporaryBackupFailure(VssError.UnknownError(
            errorDetails: "error sending request for url (https://backup.example/vss/putObjects)"
        )))
        XCTAssertFalse(BackupService.isTemporaryBackupFailure(VssError.GetError(errorDetails: "undecryptable")))
    }

    func testASetupSupersededByAResetIsATemporaryBackupFailure() {
        // The app's own type, which its backup service checks; the file is also compiled into the test bundle.
        XCTAssertTrue(BackupService.isTemporaryBackupFailure(Bitkit.VssSetupSupersededError()))
    }

    func testAMergedWritePassesBackTheCopyItLastWroteAcrossARestart() async throws {
        let defaults = try makeIsolatedDefaults()
        let seen = SeenCopies()
        let putMerged: BackupService.PutMerged = { _, copy, _, build in
            let written = try await build()
            return await seen.add(copy, written: written)
        }
        // Each write carries different bytes, so a stale digest can't pass for the latest one.
        let backupData: (BackupCategory) async throws -> Data = { _ in await seen.nextBytes() }
        let service = BackupService(defaults: defaults, backupData: backupData, putMerged: putMerged)
        _ = await service.triggerBackup(category: .activity)
        _ = await service.triggerBackup(category: .activity)
        let restarted = BackupService(defaults: defaults, backupData: backupData, putMerged: putMerged)
        _ = await restarted.triggerBackup(category: .activity)

        let copies = await seen.copies
        XCTAssertEqual(copies.count, 3)
        XCTAssertEqual(copies[0], Bitkit.MergedCopy(version: 0, digest: nil))
        XCTAssertEqual(copies[1], Bitkit.MergedCopy.of(Data("activities-1".utf8), version: 1))
        XCTAssertEqual(copies[2], Bitkit.MergedCopy.of(Data("activities-2".utf8), version: 2))
    }

    func testOldBlocktankInfoOnlyFillsAnEmptyCache() {
        XCTAssertEqual(BackupService.blocktankInfoToRestore(backup: "backup", cached: nil), "backup")
        XCTAssertNil(BackupService.blocktankInfoToRestore(backup: "backup", cached: "fetched"))
        XCTAssertNil(BackupService.blocktankInfoToRestore(backup: String?.none, cached: nil))
    }

    func testTheLatestBackupTimeStillReadsTheOldBlocktankOrders() {
        XCTAssertTrue(BackupService.latestBackupTimeKeys.contains(BackupService.blocktankBackupKey), "Old backups still hold the receipts")
    }

    func testPublicAddressMigrationSchedulesWalletBackupOnStartup() async throws {
        let defaults = try makeIsolatedDefaults()
        defaults.set(3, forKey: AppDataMigrations.versionKey)
        defaults.set(true, forKey: ContactPaymentsService.confirmedPreferenceKey)
        defaults.set(true, forKey: PrivatePaykitService.publishingEnabledKey)
        defaults.set("legacy-public-address", forKey: "onchainAddress")
        let synced = BackupItemStatus(synced: 1, required: 1, running: false)
        try defaults.set(JSONEncoder().encode([
            BackupCategory.wallet.rawValue: synced,
            BackupCategory.metadata.rawValue: synced,
        ]), forKey: "backupStatuses")

        AppDataMigrations.run(defaults: defaults, hasStoredPubkyIdentity: { true })

        let reservations = PrivatePaykitAddressReservationStore(defaults: defaults)
        var uploadedAddresses: [String]?
        let service = BackupService(defaults: defaults, backupData: { category in
            guard category == .wallet else { return Data() }
            let addresses = await reservations.legacyPublicAddressesSnapshot()
            return try JSONEncoder().encode(WalletBackupV1(
                version: 1, createdAt: 1, transfers: [],
                privatePaykitHighestReservedReceiveIndexByAddressType: nil,
                paykitSdkBackupState: nil, watchOnlyAccounts: nil, watchOnlyAccountAllocationState: nil,
                publicPaykitLegacyAddresses: addresses
            ))
        }, uploadBackup: { key, data in
            guard key == BackupCategory.wallet.rawValue else { return }
            uploadedAddresses = try JSONDecoder().decode(WalletBackupV1.self, from: data).publicPaykitLegacyAddresses
        }, waitForBackupDelay: {})
        let status = service.getBackupStatus(category: .wallet)
        XCTAssertEqual(status.synced, synced.synced)
        XCTAssertTrue(status.isRequired)
        XCTAssertEqual(service.getBackupStatus(category: .metadata), synced)
        guard status.isRequired else { return }
        let completed = expectation(description: "Migrated public address backed up after observation starts")
        let subscription = service.backupStatusesPublisher
            .filter { $0[.wallet].map { !$0.isRequired && !$0.running } == true }
            .first().sink { _ in completed.fulfill() }
        defer { subscription.cancel() }

        service.startObservingBackups()
        await fulfillment(of: [completed], timeout: 5)
        service.setWiping(true)
        await service.stopObservingBackups()

        XCTAssertEqual(uploadedAddresses, ["legacy-public-address"])
        XCTAssertFalse(service.getBackupStatus(category: .wallet).isRequired)
        XCTAssertFalse(defaults.bool(forKey: PublicPaykitService.publishingEnabledKey))
        XCTAssertTrue(defaults.bool(forKey: PrivatePaykitService.publishingEnabledKey))
        XCTAssertNil(defaults.string(forKey: "onchainAddress"))
    }

    func testChangesDuringCaptureAndUploadRemainRequired() async throws {
        for changeDuringCapture in [true, false] {
            let suite = "BackupServiceTests.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            var service: BackupService!
            var shouldChange = true
            service = BackupService(
                defaults: defaults,
                backupData: { _ in
                    if changeDuringCapture, shouldChange {
                        service.markBackupRequired(category: .wallet)
                    }
                    return Data("snapshot".utf8)
                },
                uploadBackup: { _, _ in
                    if !changeDuringCapture, shouldChange {
                        service.markBackupRequired(category: .wallet)
                    }
                }
            )

            await service.triggerBackup(category: .wallet)
            XCTAssertTrue(service.getBackupStatus(category: .wallet).isRequired)
            shouldChange = false
            await service.triggerBackup(category: .wallet)
            XCTAssertFalse(service.getBackupStatus(category: .wallet).isRequired)
            service.setWiping(true)
            await service.stopObservingBackups()
        }
    }

    func testWalletCaptureDiscardsMixedStateAndRecapturesLatestValues() async throws {
        let suite = "BackupServiceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let tracker = WalletBackupChangeTracker()
        var state = 0
        var attempts = 0
        let snapshot = try await tracker.capture {
            attempts += 1
            let earlyRead = state
            if attempts == 1 {
                state = 1
                try Bitkit.WatchOnlyAccountStore.save([], defaults: defaults)
            }
            await Task.yield()
            return [earlyRead, state]
        }
        XCTAssertEqual(snapshot, [1, 1])
        XCTAssertEqual(attempts, 2)
    }

    func testScheduledBackupUploadsChangesFromEveryCategory() async throws {
        for category in BackupCategory.allCases where category != .lightningConnections {
            let suite = "BackupServiceTests.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let completed = expectation(description: "Latest \(category.rawValue) state backed up")
            var state = Data("initial".utf8)
            var uploads: [Data] = []
            var service: BackupService!
            service = BackupService(defaults: defaults, backupData: { _ in state }, uploadBackup: { key, data in
                XCTAssertEqual(key, category.rawValue)
                uploads.append(data)
                if uploads.count == 1 {
                    state = Data("updated".utf8)
                    service.markBackupRequired(category: category, schedule: false)
                }
            }, waitForBackupDelay: { await Task.yield() })
            let subscription = service.backupStatusesPublisher
                .filter { $0[category].map { !$0.isRequired && !$0.running } == true }
                .first()
                .sink { _ in completed.fulfill() }
            defer { subscription.cancel() }

            service.markBackupRequired(category: category)
            await fulfillment(of: [completed], timeout: 2)
            XCTAssertEqual(uploads, [Data("initial".utf8), Data("updated".utf8)], category.rawValue)
            XCTAssertFalse(service.getBackupStatus(category: category).isRequired, category.rawValue)
            service.setWiping(true)
            await service.stopObservingBackups()
        }
    }

    func testAutomaticBackupRetriesContentionAndChangesDuringUpload() async throws {
        let suite = "BackupServiceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let changes = PassthroughSubject<Void, Never>()
        let tracker = WalletBackupChangeTracker(changes: changes.eraseToAnyPublisher())
        let completed = expectation(description: "All wallet changes backed up")
        var captures = 0
        var uploads: [Data] = []
        var service: BackupService!
        service = BackupService(defaults: defaults, backupData: { _ in
            try await tracker.capture {
                captures += 1
                if captures <= 3 {
                    changes.send()
                }
                return Data("snapshot-\(captures)".utf8)
            }
        }, uploadBackup: { _, data in
            uploads.append(data)
            if uploads.count == 1 {
                service.markBackupRequired(category: .wallet)
            }
        })
        let subscription = service.backupStatusesPublisher
            .filter { $0[.wallet].map { !$0.isRequired && !$0.running } == true }
            .first()
            .sink { _ in completed.fulfill() }
        defer { subscription.cancel() }

        await service.triggerBackup(category: .wallet)
        XCTAssertEqual(captures, 3)
        XCTAssertTrue(uploads.isEmpty)
        XCTAssertTrue(service.getBackupStatus(category: .wallet).isRequired)
        await fulfillment(of: [completed], timeout: 15)
        XCTAssertEqual(uploads, [Data("snapshot-4".utf8), Data("snapshot-5".utf8)])
        service.setWiping(true)
        await service.stopObservingBackups()
    }

    func testWalletCaptureBoundsContentionAndDoesNotRetryOtherFailures() async {
        let changes = PassthroughSubject<Void, Never>()
        let tracker = WalletBackupChangeTracker(changes: changes.eraseToAnyPublisher())
        var attempts = 0
        do {
            try await tracker.capture {
                attempts += 1
                changes.send()
            }
            XCTFail("Expected unstable snapshot to be rejected")
        } catch WalletBackupSnapshotError.changed {
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        XCTAssertEqual(attempts, 3)

        for identityChanged in [true, false] {
            attempts = 0
            do {
                try await tracker.capture {
                    attempts += 1
                    changes.send()
                    if identityChanged {
                        throw PubkyServiceError.identityChanged
                    }
                    throw OnchainSendAttemptError.unresolved
                }
                XCTFail("Expected capture failure")
            } catch PubkyServiceError.identityChanged {
                XCTAssertTrue(identityChanged)
            } catch OnchainSendAttemptError.unresolved {
                XCTAssertFalse(identityChanged)
            } catch {
                XCTFail("Unexpected error: \(error)")
            }
            XCTAssertEqual(attempts, 1)
        }
    }

    func testStopDrainsCancelledWorkBeforeManualBackupAndRestart() async throws {
        let suite = "BackupServiceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let started = expectation(description: "Scheduled delay started")
        let cancelled = expectation(description: "Scheduled delay cancelled")
        let uploadedEarly = expectation(description: "Manual upload must wait for cleanup")
        uploadedEarly.isInverted = true
        let gate = BackupDelayGate()
        let recorder = BackupRecorder()
        let service = BackupService(defaults: defaults, backupData: { _ in Data("complete".utf8) }, uploadBackup: { key, data in
            await recorder.recordUpload(key: key, data: data)
            if await gate.isHeld {
                uploadedEarly.fulfill()
            }
        }, waitForBackupDelay: {
            try await withTaskCancellationHandler {
                await gate.wait(started: started)
                try Task.checkCancellation()
            } onCancel: { cancelled.fulfill() }
        })
        service.markBackupRequired(category: .wallet)
        await fulfillment(of: [started], timeout: 2)
        let stop = Task {
            await service.stopObservingBackups()
            await gate.recordStop()
        }
        await fulfillment(of: [cancelled], timeout: 2)
        let deferred = expectation(description: "New USDT request survives the drain")
        let deferredSubscription = service.backupStatusesPublisher
            .filter { $0[.usdt].map { !$0.isRequired && !$0.running } == true }
            .first().sink { _ in deferred.fulfill() }
        service.markBackupRequired(category: .usdt)
        let manual = Task { await service.triggerBackup(category: .activity) }
        await fulfillment(of: [uploadedEarly], timeout: 0.1)
        let stoppedBeforeDrain = await gate.didStop
        XCTAssertFalse(stoppedBeforeDrain)
        await gate.release()
        await stop.value
        let outcome = await manual.value
        await fulfillment(of: [deferred], timeout: 2)
        deferredSubscription.cancel()
        XCTAssertEqual(outcome, .completed)
        XCTAssertTrue(service.getBackupStatus(category: .wallet).isRequired)
        XCTAssertFalse(service.getBackupStatus(category: .wallet).running)
        let uploads = await recorder.uploads
        XCTAssertEqual(Set(uploads.map(\.key)), [BackupCategory.activity.rawValue, BackupCategory.usdt.rawValue])
        XCTAssertEqual(uploads.count, 2)
        await service.stopObservingBackups()

        let restarted = BackupService(defaults: defaults, backupData: { _ in Data("latest".utf8) },
                                      uploadBackup: { _, _ in }, waitForBackupDelay: {})
        let completed = expectation(description: "Restart uploads retained work")
        let subscription = restarted.backupStatusesPublisher
            .filter { $0[.wallet].map { !$0.isRequired && !$0.running } == true }
            .first().sink { _ in completed.fulfill() }
        restarted.startObservingBackups()
        await fulfillment(of: [completed], timeout: 2)
        subscription.cancel()
        await restarted.stopObservingBackups()
        XCTAssertFalse(restarted.getBackupStatus(category: .wallet).isRequired)
    }

    func testRestartRecordsWalletChangesWhilePreviousCleanupDrains() async throws {
        let suite = "BackupServiceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let started = expectation(description: "Old scheduled work started")
        let cancelled = expectation(description: "Old work entered cancellation cleanup")
        let completed = expectation(description: "Restart uploads the change made during cleanup")
        let early = expectation(description: "New upload must wait for old cleanup")
        early.isInverted = true
        let gate = BackupDelayGate()
        let recorder = BackupRecorder()
        var state = Data("initial".utf8)
        var delays = 0
        let service = BackupService(defaults: defaults, backupData: { _ in state }, uploadBackup: { key, data in
            await recorder.recordUpload(key: key, data: data)
            if data == Data("updated".utf8), await gate.isHeld {
                early.fulfill()
            }
        }, waitForBackupDelay: {
            delays += 1
            guard delays == 1 else { return }
            try await withTaskCancellationHandler {
                await gate.wait(started: started)
                try Task.checkCancellation()
            } onCancel: { cancelled.fulfill() }
        })
        await service.triggerBackup(category: .wallet)
        service.markBackupRequired(category: .settings)
        await fulfillment(of: [started], timeout: 2)
        let stop = Task { await service.stopObservingBackups() }
        await fulfillment(of: [cancelled], timeout: 2)

        service.startObservingBackups()
        state = Data("updated".utf8)
        try Bitkit.WatchOnlyAccountStore.save([], defaults: defaults)
        XCTAssertTrue(service.getBackupStatus(category: .wallet).isRequired)
        let beforeDrain = await recorder.uploads
        XCTAssertEqual(beforeDrain.map(\.data), [Data("initial".utf8)])
        let subscription = service.backupStatusesPublisher
            .filter { $0[.wallet].map { !$0.isRequired && !$0.running } == true }
            .first().sink { _ in completed.fulfill() }
        await fulfillment(of: [early], timeout: 0.1)
        await gate.release()
        await stop.value
        await fulfillment(of: [completed], timeout: 2)
        subscription.cancel()
        await service.stopObservingBackups()
        let uploads = await recorder.uploads.filter { $0.key == BackupCategory.wallet.rawValue }
        XCTAssertEqual(uploads.map(\.data), [Data("initial".utf8), Data("updated".utf8)])
    }

    func testStopRetainsEditsUntilAcknowledgedUploadDrains() async throws {
        let suite = "BackupServiceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settingsDefaults = UserDefaults.standard
        let original = settingsDefaults.object(forKey: "swipeBalanceToHide")
        defer {
            if let original {
                settingsDefaults.set(original, forKey: "swipeBalanceToHide")
            } else {
                settingsDefaults.removeObject(forKey: "swipeBalanceToHide")
            }
        }
        let entered = expectation(description: "Captured settings upload entered")
        let cancelled = expectation(description: "Stop cancelled the held upload")
        let unexpectedUpload = expectation(description: "Stopped observers cannot upload new data")
        unexpectedUpload.isInverted = true
        let gate = BackupDelayGate()
        let recorder = BackupRecorder()
        var data = Data("initial".utf8)
        var holdUpload = false
        var mayUploadLatest = false
        let service = BackupService(defaults: defaults, backupData: { _ in data }, uploadBackup: { key, bytes in
            await recorder.recordUpload(key: key, data: bytes)
            if bytes == Data("latest".utf8), !mayUploadLatest {
                unexpectedUpload.fulfill()
            }
            if holdUpload, key == BackupCategory.settings.rawValue {
                holdUpload = false
                await withTaskCancellationHandler {
                    await gate.wait(started: entered)
                } onCancel: { cancelled.fulfill() }
            }
        }, waitForBackupDelay: {})
        await service.triggerBackup(category: .settings)
        await service.triggerBackup(category: .wallet)
        service.startObservingBackups()
        holdUpload = true
        data = Data("captured".utf8)
        settingsDefaults.set(!settingsDefaults.bool(forKey: "swipeBalanceToHide"), forKey: "swipeBalanceToHide")
        await fulfillment(of: [entered], timeout: 2)
        let stop = Task { await service.stopObservingBackups() }
        await fulfillment(of: [cancelled], timeout: 2)

        data = Data("latest".utf8)
        settingsDefaults.set(!settingsDefaults.bool(forKey: "swipeBalanceToHide"), forKey: "swipeBalanceToHide")
        try Bitkit.WatchOnlyAccountStore.save([], defaults: defaults)
        XCTAssertTrue(service.getBackupStatus(category: .settings).isRequired)
        XCTAssertTrue(service.getBackupStatus(category: .wallet).isRequired)
        await gate.release()
        await stop.value
        for category in [BackupCategory.settings, .wallet] {
            XCTAssertTrue(service.getBackupStatus(category: category).isRequired)
            XCTAssertFalse(service.getBackupStatus(category: category).running)
        }
        await fulfillment(of: [unexpectedUpload], timeout: 0.1)
        let stoppedUploads = await recorder.uploads
        XCTAssertEqual(stoppedUploads.map(\.data), [Data("initial".utf8), Data("initial".utf8), Data("captured".utf8)])

        mayUploadLatest = true
        let completed = expectation(description: "Restart uploads both latest sources")
        let subscription = service.backupStatusesPublisher
            .filter { statuses in
                [BackupCategory.settings, .wallet].allSatisfy { category in
                    statuses[category].map { !$0.isRequired && !$0.running } == true
                }
            }.first().sink { _ in completed.fulfill() }
        service.startObservingBackups()
        await fulfillment(of: [completed], timeout: 2)
        subscription.cancel()
        await service.stopObservingBackups()
        let latest = await recorder.uploads.filter { $0.data == Data("latest".utf8) }
        XCTAssertEqual(Set(latest.map(\.key)), [BackupCategory.settings.rawValue, BackupCategory.wallet.rawValue])
        XCTAssertEqual(latest.count, 2)
    }

    func testStopRetainsSparkExitChangeWithoutUploadingAfterDrain() async throws {
        var snapshot = Data("initial-exit-state".utf8)
        try await assertObservedChangeSurvivesStop(category: .sparkExit, backupData: { snapshot }) {
            snapshot = Data("latest-exit-state".utf8)
            SparkManager.notifyExitStateChanged()
        }
    }

    func testStopRetainsEarlierSparkAddressBeforeDebounce() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = SparkExitEarlierAddressStore(url: directory.appendingPathComponent("earlier-addresses.json"))
        try await assertObservedChangeSurvivesStop(category: .metadata, backupData: {
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            return try encoder.encode(store.load())
        }) {
            try store.save([
                SparkExitEarlierAddress(address: "bcrt1qearlier-exit", path: "m/84'/1'/0'/0/7", kind: .keptChange,
                                        sats: 1234, date: Date(timeIntervalSince1970: 1000)),
            ])
        }
    }

    private func assertObservedChangeSurvivesStop(
        category: BackupCategory, backupData: @escaping () throws -> Data, change: () throws -> Void
    ) async throws {
        let suite = "BackupServiceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let entered = expectation(description: "Original upload is held")
        let cancelled = expectation(description: "Stop cancels the admitted upload")
        let unexpectedUpload = expectation(description: "Changed data cannot upload after stop")
        unexpectedUpload.isInverted = true
        let gate = BackupDelayGate()
        let recorder = BackupRecorder()
        var holdUpload = false
        var changed = false
        var restarted = false
        let service = BackupService(defaults: defaults, backupData: { key in
            try key == category ? backupData() : Data("unrelated".utf8)
        }, isSparkExitActive: { false }, uploadBackup: { key, bytes in
            await recorder.recordUpload(key: key, data: bytes)
            if key == category.rawValue, changed, !restarted {
                unexpectedUpload.fulfill()
            }
            if key == BackupCategory.settings.rawValue, holdUpload {
                holdUpload = false
                await withTaskCancellationHandler {
                    await gate.wait(started: entered)
                } onCancel: { cancelled.fulfill() }
            }
        }, waitForBackupDelay: {})
        await service.startObservingBackups()?.value
        holdUpload = true
        let upload = Task { await service.triggerBackup(category: .settings) }
        await fulfillment(of: [entered], timeout: 2)
        let stop = service.requestStopObservingBackups()
        await fulfillment(of: [cancelled], timeout: 2)

        changed = true
        try change()
        XCTAssertTrue(service.getBackupStatus(category: category).isRequired, "The received change must be recorded synchronously")
        await gate.release()
        _ = await upload.value
        await stop.value
        XCTAssertTrue(service.getBackupStatus(category: category).isRequired)
        XCTAssertFalse(service.getBackupStatus(category: category).running)
        await fulfillment(of: [unexpectedUpload], timeout: 0.1)
        let persisted = BackupService(defaults: defaults, backupData: { _ in Data() })
        XCTAssertTrue(persisted.getBackupStatus(category: category).isRequired, "The receipt must survive service recreation")

        let completed = expectation(description: "Restart uploads the saved change")
        let subscription = service.backupStatusesPublisher
            .filter { $0[category].map { !$0.isRequired && !$0.running } == true }
            .first().sink { _ in completed.fulfill() }
        restarted = true
        await service.startObservingBackups()?.value
        await fulfillment(of: [completed], timeout: 2)
        subscription.cancel()
        await service.stopObservingBackups()
        let latest = await recorder.uploads.last { $0.key == category.rawValue }
        XCTAssertEqual(latest?.data, try backupData())
    }

    func testCancelledUploadRetainsNewerSettingsAfterRestart() async throws {
        let suite = "BackupServiceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let entered = expectation(description: "Settings upload entered")
        let gate = BackupDelayGate()
        let service = BackupService(defaults: defaults, backupData: { _ in Data("old".utf8) }, uploadBackup: { _, _ in
            await gate.wait(started: entered)
            try Task.checkCancellation()
        })
        let upload = Task { await service.triggerBackup(category: .settings) }
        await fulfillment(of: [entered], timeout: 2)
        upload.cancel()
        service.markBackupRequired(category: .settings, schedule: false)
        await gate.release()
        let outcome = await upload.value
        XCTAssertEqual(outcome, .failed)
        XCTAssertTrue(service.getBackupStatus(category: .settings).isRequired)
        await service.stopObservingBackups()

        let uploaded = expectation(description: "Restart uploads latest settings")
        let restarted = BackupService(defaults: defaults, backupData: { _ in Data("latest".utf8) }, uploadBackup: { key, data in
            XCTAssertEqual(key, BackupCategory.settings.rawValue)
            XCTAssertEqual(data, Data("latest".utf8))
            uploaded.fulfill()
        }, waitForBackupDelay: {})
        restarted.startObservingBackups()
        await fulfillment(of: [uploaded], timeout: 2)
        await restarted.stopObservingBackups()
    }

    func testImmediateStopRetainsReceivedSettingsChange() async throws {
        let suite = "BackupServiceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settingsDefaults = UserDefaults.standard
        let original = settingsDefaults.object(forKey: "swipeBalanceToHide")
        defer {
            if let original {
                settingsDefaults.set(original, forKey: "swipeBalanceToHide")
            } else {
                settingsDefaults.removeObject(forKey: "swipeBalanceToHide")
            }
        }
        let service = BackupService(defaults: defaults, backupData: { _ in Data() }, uploadBackup: { _, _ in
            XCTFail("Immediate stop must prevent upload")
        })
        service.startObservingBackups()
        let received = expectation(description: "Settings notification received")
        let subscription = SettingsViewModel.shared.settingsPublisher.first().sink { _ in received.fulfill() }
        settingsDefaults.set(!settingsDefaults.bool(forKey: "swipeBalanceToHide"), forKey: "swipeBalanceToHide")
        await fulfillment(of: [received], timeout: 2)
        subscription.cancel()
        await service.stopObservingBackups()
        XCTAssertTrue(service.getBackupStatus(category: .settings).isRequired)
        XCTAssertFalse(service.getBackupStatus(category: .settings).running)
    }

    func testStopWaitsForFinalScheduledStatusWrite() async throws {
        let suite = "BackupServiceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let delayStarted = expectation(description: "Scheduled backup entered delay")
        let cleanupStarted = expectation(description: "Final status write entered")
        let stoppedEarly = expectation(description: "Stop must wait for final status write")
        stoppedEarly.isInverted = true
        let delayGate = BackupDelayGate()
        let cleanupGate = DispatchSemaphore(value: 0)
        let stopGate = BackupDelayGate()
        let service = BackupService(defaults: defaults, backupData: { _ in Data() },
                                    uploadBackup: { _, _ in XCTFail("Wiping must prevent upload") },
                                    waitForBackupDelay: { await delayGate.wait(started: delayStarted) })
        service.markBackupRequired(category: .wallet)
        await fulfillment(of: [delayStarted], timeout: 2)
        let subscription = service.backupStatusesPublisher
            .filter { $0[.wallet]?.running == false }
            .first().sink { _ in
                cleanupStarted.fulfill()
                cleanupGate.wait()
            }
        service.setWiping(true)
        await delayGate.release()
        await fulfillment(of: [cleanupStarted], timeout: 2)
        let stop = Task {
            await service.stopObservingBackups()
            if await stopGate.isHeld {
                stoppedEarly.fulfill()
            }
        }
        await fulfillment(of: [stoppedEarly], timeout: 0.1)
        await stopGate.release()
        cleanupGate.signal()
        await stop.value
        subscription.cancel()
        XCTAssertTrue(service.getBackupStatus(category: .wallet).isRequired)
        XCTAssertFalse(service.getBackupStatus(category: .wallet).running)
    }

    func testImmediateStartStopDoesNotObserveLaterWalletChanges() async throws {
        let suite = "BackupServiceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let service = BackupService(defaults: defaults, backupData: { _ in Data("complete".utf8) },
                                    uploadBackup: { _, _ in }, waitForBackupDelay: {})
        for _ in 0 ..< 25 {
            service.startObservingBackups()
            await service.stopObservingBackups()
            let stoppedStatus = service.getBackupStatus(category: .wallet)
            try Bitkit.WatchOnlyAccountStore.save([], defaults: defaults)
            XCTAssertEqual(service.getBackupStatus(category: .wallet), stoppedStatus)
        }
    }

    func testExplicitUsdtBackupRetriesWhileObserversRemainStopped() async throws {
        let suite = "BackupServiceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let completed = expectation(description: "USDT retry acknowledged without node observation")
        var captures = 0
        let service = BackupService(defaults: defaults, backupData: { _ in
            captures += 1
            if captures == 1 {
                throw PaykitError.SharedStateBusy(code: "shared_state_busy", context: "temporarily unavailable")
            }
            return Data("signed-recovery".utf8)
        }, uploadBackup: { _, _ in }, waitForBackupDelay: {}, waitForTemporaryFailureDelay: { _ in })
        await service.stopObservingBackups()
        let subscription = service.backupStatusesPublisher
            .filter { $0[.usdt].map { !$0.isRequired && !$0.running } == true }
            .first().sink { _ in completed.fulfill() }
        service.markBackupRequired(category: .usdt)
        await fulfillment(of: [completed], timeout: 2)
        subscription.cancel()
        await service.stopObservingBackups()
        XCTAssertEqual(captures, 2)
        XCTAssertFalse(service.getBackupStatus(category: .usdt).isRequired)
    }

    func testTransientProfileAdmissionRetriesOnlyCompleteBackupCapture() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ProfileRemovalStore(url: directory.appendingPathComponent("pending.json"))
        let gate = ProfileOperationAdmission(store: store)
        XCTAssertNoThrow(try store.requireNoPending())
        XCTAssertFalse(gate.hasUnpersistedLocalFailure)
        XCTAssertTrue(gate.isTransientBackupCaptureFailure(ProfileRemovalStore.StoreError.changed), "Raw transient admission")
        XCTAssertTrue(
            gate.isTransientBackupCaptureFailure(Bitkit.AppError(error: ProfileRemovalStore.StoreError.changed)),
            "Wrapped transient admission"
        )
        let suite = "BackupServiceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var captures = 0
        var delays: [UInt64] = []
        let completed = expectation(description: "Complete wallet capture resumed after transition")
        let service = BackupService(defaults: defaults, profileAdmission: gate, backupData: { _ in
            captures += 1
            if captures == 1 {
                throw Bitkit.AppError(error: ProfileRemovalStore.StoreError.changed)
            }
            return Data("complete-wallet".utf8)
        }, uploadBackup: { _, data in XCTAssertEqual(data, Data("complete-wallet".utf8)) },
        waitForBackupDelay: {}, waitForTemporaryFailureDelay: { delays.append($0) })
        let listener = service.backupStatusesPublisher
            .filter { $0[.wallet].map { !$0.isRequired && !$0.running } == true }
            .first().sink { _ in completed.fulfill() }
        service.markBackupRequired(category: .wallet)
        await fulfillment(of: [completed], timeout: 3)
        listener.cancel()
        await service.stopObservingBackups()
        XCTAssertEqual(captures, 2)
        XCTAssertEqual(delays, [10_000_000_000])
        XCTAssertFalse(gate.isTransientBackupCaptureFailure(ProfileRemovalStore.StoreError.pending))
        XCTAssertFalse(gate.isTransientBackupCaptureFailure(ProfileRemovalStore.StoreError.unavailable))
        try store.begin(id: UUID())
        XCTAssertFalse(gate.isTransientBackupCaptureFailure(Bitkit.AppError(error: ProfileRemovalStore.StoreError.changed)))
    }

    func testTemporaryFailureRemainsPendingAcrossServiceRestart() async throws {
        for category in [BackupCategory.wallet, .usdt] {
            // Its own suite per category: a stopped service's jobs can still rewrite the statuses of the suite it used
            let defaults = try makeIsolatedDefaults("\(#function).\(category)")
            let unavailable = BackupService(defaults: defaults, backupData: { _ in
                throw PaykitError.SharedStateBusy(code: "shared_state_busy", context: "pending reconciliation")
            }, waitForBackupDelay: { try await Task.sleep(nanoseconds: 60_000_000_000) })
            await unavailable.triggerBackup(category: category)
            unavailable.setWiping(true)
            await unavailable.stopObservingBackups()
            let restarted = BackupService(defaults: defaults, backupData: { _ in Data("complete".utf8) },
                                          uploadBackup: { _, _ in }, waitForBackupDelay: {})
            XCTAssertTrue(restarted.getBackupStatus(category: category).isRequired)
            let completed = expectation(description: "Restart resumed pending backup")
            let subscription = restarted.backupStatusesPublisher
                .filter { $0[category].map { !$0.isRequired && !$0.running } == true }
                .first().sink { _ in completed.fulfill() }
            restarted.startObservingBackups()
            await fulfillment(of: [completed], timeout: 5)
            subscription.cancel()
            XCTAssertFalse(restarted.getBackupStatus(category: category).isRequired)
            restarted.setWiping(true)
            await restarted.stopObservingBackups()
        }
    }

    func testTemporaryPubkyFailureKeepsWalletWorkAndRetriesWithBoundedBackoff() async throws {
        let suite = "BackupServiceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let completed = expectation(description: "Pending Paykit snapshot acknowledged")
        var captures = 0
        var delays: [UInt64] = []
        let service = BackupService(defaults: defaults, backupData: { _ in
            captures += 1
            if captures <= 8 {
                throw PaykitError.ConcurrentUpdate(code: "concurrent_update", context: "lock held")
            }
            return Data("complete-wallet".utf8)
        }, uploadBackup: { _, data in
            XCTAssertEqual(data, Data("complete-wallet".utf8))
        }, waitForBackupDelay: {}, waitForTemporaryFailureDelay: { delays.append($0) })
        let subscription = service.backupStatusesPublisher
            .filter { $0[.wallet].map { !$0.isRequired && !$0.running } == true }
            .first().sink { _ in completed.fulfill() }
        defer { subscription.cancel() }
        service.markBackupRequired(category: .wallet)
        await fulfillment(of: [completed], timeout: 5)
        XCTAssertEqual(captures, 9)
        XCTAssertEqual(delays, [10, 20, 40, 80, 160, 300, 300, 300].map { UInt64($0) * 1_000_000_000 })
        XCTAssertFalse(service.getBackupStatus(category: .wallet).isRequired)
        service.setWiping(true)
        await service.stopObservingBackups()
    }

    func testAutomaticBackupDoesNotRepeatUnrelatedFailures() async throws {
        let firstAttempts = expectation(description: "Scheduled backups attempted")
        firstAttempts.expectedFulfillmentCount = 6
        let repeatedAttempt = expectation(description: "Unrelated failure retried")
        repeatedAttempt.isInverted = true
        var services: [(BackupService, BackupCategory)] = []
        var suites: [(UserDefaults, String)] = []
        defer { suites.forEach { $0.0.removePersistentDomain(forName: $0.1) } }
        for category in [BackupCategory.wallet, .settings] {
            for failure in 0 ..< 3 {
                let suite = "BackupServiceTests.\(UUID().uuidString)"
                let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
                suites.append((defaults, suite))
                var attempts = 0
                let service = BackupService(defaults: defaults, backupData: { _ in
                    attempts += 1
                    if attempts == 1 {
                        firstAttempts.fulfill()
                    } else {
                        repeatedAttempt.fulfill()
                    }
                    if failure == 0 {
                        throw PubkyServiceError.identityChanged
                    }
                    if failure == 1 {
                        throw OnchainSendAttemptError.unresolved
                    }
                    return Data("snapshot".utf8)
                }, uploadBackup: { _, _ in throw URLError(.notConnectedToInternet) })
                services.append((service, category))
                service.markBackupRequired(category: category)
            }
        }

        await fulfillment(of: [firstAttempts], timeout: 8)
        await fulfillment(of: [repeatedAttempt], timeout: 6)
        for (service, category) in services {
            XCTAssertTrue(service.getBackupStatus(category: category).isRequired)
            XCTAssertFalse(service.getBackupStatus(category: category).running)
            service.setWiping(true)
            await service.stopObservingBackups()
        }
    }

    func testScheduledBackupRetainsFollowupWhileManualUploadIsBusy() async throws {
        for category in [BackupCategory.wallet, .settings] {
            let suite = "BackupServiceTests.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let manualUploadStarted = expectation(description: "Manual upload held")
            let firstDelayStarted = expectation(description: "Scheduled backup held")
            let secondDelayStarted = expectation(description: "Busy scheduled backup retained")
            let followupUploaded = expectation(description: "Newer state uploaded")
            let (manualUpload, releaseManualUpload) = AsyncStream<Void>.makeStream()
            let (firstDelay, releaseFirstDelay) = AsyncStream<Void>.makeStream()
            let (secondDelay, releaseSecondDelay) = AsyncStream<Void>.makeStream()
            defer {
                releaseManualUpload.finish()
                releaseFirstDelay.finish()
                releaseSecondDelay.finish()
            }
            var uploads = 0
            var delays = 0
            let service = BackupService(defaults: defaults, backupData: { _ in Data("snapshot".utf8) }, uploadBackup: { _, _ in
                uploads += 1
                if uploads == 1 {
                    manualUploadStarted.fulfill()
                    for await _ in manualUpload {}
                } else {
                    followupUploaded.fulfill()
                }
            }, waitForBackupDelay: {
                delays += 1
                if delays == 1 {
                    firstDelayStarted.fulfill()
                    for await _ in firstDelay {}
                } else {
                    secondDelayStarted.fulfill()
                    for await _ in secondDelay {}
                }
            })
            let manual = Task { await service.triggerBackup(category: category) }
            await fulfillment(of: [manualUploadStarted], timeout: 2)
            service.markBackupRequired(category: category)
            await fulfillment(of: [firstDelayStarted], timeout: 2)
            releaseFirstDelay.finish()
            await fulfillment(of: [secondDelayStarted], timeout: 2)
            releaseManualUpload.finish()
            _ = await manual.value
            XCTAssertTrue(service.getBackupStatus(category: category).isRequired)
            releaseSecondDelay.finish()
            await fulfillment(of: [followupUploaded], timeout: 2)
            XCTAssertEqual(uploads, 2)
            service.setWiping(true)
            await service.stopObservingBackups()
        }
    }

    func testCancellationWinsOverFinalSnapshotContention() async {
        let tracker = WalletBackupChangeTracker(changes: Empty<Void, Never>().eraseToAnyPublisher())
        let capture = Task { () in
            var attempts = 0
            try await tracker.capture {
                attempts += 1
                if attempts == 3 {
                    withUnsafeCurrentTask { $0?.cancel() }
                }
                throw WalletBackupSnapshotError.changed
            }
        }
        do {
            try await capture.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    /// A backup that meets a send under way, or the proof of one that just ended, is tried again by itself, without
    /// another change of the wallet's data.
    func testAWalletBackupDuringASendIsRepeatedUntilTheSendEnds() async throws {
        try await assertAWalletBackupIsRepeated(after: OnchainSendInProgress(), backOffs: [])
        try await assertAWalletBackupIsRepeated(after: PaymentProofsUnsettled(), backOffs: [10_000_000_000, 20_000_000_000])
    }

    private func assertAWalletBackupIsRepeated(after error: Error, backOffs: [UInt64], line: UInt = #line) async throws {
        let suite = "BackupServiceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let captures = OSAllocatedUnfairLock(initialState: 0)
        let delays = OSAllocatedUnfairLock(initialState: [UInt64]())
        let uploaded = expectation(description: "Wallet uploaded")
        let service = BackupService(
            defaults: defaults,
            backupData: { _ in
                let count = captures.withLock { $0 += 1; return $0 }
                guard count > 2 else { throw error }
                return Data("{}".utf8)
            },
            uploadBackup: { key, _ in
                if key == BackupCategory.wallet.rawValue {
                    uploaded.fulfill()
                }
            },
            waitForBackupDelay: {},
            waitForTemporaryFailureDelay: { delay in delays.withLock { $0.append(delay) } }
        )
        service.markBackupRequired(category: .wallet)
        await fulfillment(of: [uploaded], timeout: 5)
        await service.scheduledBackupTask(for: .wallet)?.value
        XCTAssertEqual(captures.withLock { $0 }, 3, line: line)
        XCTAssertEqual(delays.withLock { $0 }, backOffs, line: line)
        XCTAssertFalse(service.getBackupStatus(category: .wallet).isRequired, line: line)
    }

    func testCancelledWalletCaptureDoesNotUploadOrRetry() async throws {
        let suite = "BackupServiceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let started = expectation(description: "Wallet capture started")
        let (gate, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        let service = BackupService(defaults: defaults, backupData: { _ in
            started.fulfill()
            for await _ in gate {}
            return Data("cancelled".utf8)
        }, uploadBackup: { _, _ in XCTFail("Cancelled capture must not upload") })
        let backup = Task { await service.triggerBackup(category: .wallet) }
        await fulfillment(of: [started], timeout: 2)
        backup.cancel()
        _ = await backup.value
        XCTAssertTrue(service.getBackupStatus(category: .wallet).isRequired)
        XCTAssertFalse(service.getBackupStatus(category: .wallet).running)
        service.setWiping(true)
        await service.stopObservingBackups()
    }

    func testCancelledDeferredWalletBackupRemainsRequiredAndRetryCompletes() async throws {
        let suite = "BackupServiceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let backupStarted = expectation(description: "Wallet backup waiting for payment")
        let cancelledBackupFinished = expectation(description: "Cancelled wallet backup finished")
        let recorder = BackupRecorder()
        let sdk = WalletBackupSdk(noPointer: .init())
        sdk.onExport = { await recorder.recordExport() }
        let paykit = PaykitSdkService(sdkFactory: { sdk })
        let service = BackupService(
            defaults: defaults,
            backupData: { category in
                XCTAssertEqual(category, .wallet)
                return try await Data(paykit.exportBackupState().utf8)
            },
            uploadBackup: { key, data in await recorder.recordUpload(key: key, data: data) }
        )
        let statusSubscription = service.backupStatusesPublisher
            .filter { $0[.wallet]?.running == true }
            .first()
            .sink { _ in backupStarted.fulfill() }
        defer { statusSubscription.cancel() }
        let payment = PaykitPaymentActivity.shared.begin()
        defer { PaykitPaymentActivity.shared.end(payment) }
        let backup = Task {
            await service.triggerBackup(category: .wallet)
            cancelledBackupFinished.fulfill()
        }
        await fulfillment(of: [backupStarted], timeout: 2)
        let running = service.getBackupStatus(category: .wallet)
        XCTAssertTrue(running.running)
        XCTAssertTrue(running.isRequired)

        backup.cancel()
        await fulfillment(of: [cancelledBackupFinished], timeout: 2)
        let cancelled = service.getBackupStatus(category: .wallet)
        XCTAssertFalse(cancelled.running)
        XCTAssertTrue(cancelled.isRequired)
        XCTAssertEqual(cancelled.required, running.required)
        XCTAssertEqual(cancelled.synced, running.synced)
        let cancelledExports = await recorder.exports
        let cancelledUploads = await recorder.uploads
        XCTAssertEqual(cancelledExports, 0)
        XCTAssertTrue(cancelledUploads.isEmpty)

        PaykitPaymentActivity.shared.end(payment)
        await backup.value
        await service.triggerBackup(category: .wallet)

        let completed = service.getBackupStatus(category: .wallet)
        XCTAssertFalse(completed.running)
        XCTAssertFalse(completed.isRequired)
        XCTAssertGreaterThan(completed.synced, cancelled.synced)
        let exports = await recorder.exports
        let uploads = await recorder.uploads
        XCTAssertEqual(exports, 1)
        XCTAssertEqual(uploads.map(\.key), [BackupCategory.wallet.rawValue])
        XCTAssertEqual(uploads.map(\.data), [Data("wallet-backup".utf8)])
    }

    func testMetadataReplacementWaitsForDurableWalletExclusions() async throws {
        let firstUpload = expectation(description: "First category upload started")
        let (walletUpload, releaseWalletUpload) = AsyncStream<Void>.makeStream()
        defer { releaseWalletUpload.finish() }
        let remote = LegacyMetadataBackupServer(firstUpload: firstUpload, walletUpload: walletUpload)
        let defaults = try makeLegacyMetadataBackupDefaults()
        let service = makeLegacyMetadataBackupService(defaults: defaults, remote: remote)
        service.markBackupRequired(category: .wallet, schedule: false)

        let replacement = Task { await service.triggerBackup(category: .metadata) }
        await fulfillment(of: [firstUpload], timeout: 2)
        let heldAttempts = await remote.attemptedKeys
        let heldMetadata = await remote.metadata
        let heldWallet = await remote.wallet
        XCTAssertEqual(heldAttempts, [BackupCategory.wallet.rawValue])
        XCTAssertEqual(heldMetadata, LegacyMetadataBackupServer.legacyMetadata)
        XCTAssertEqual(heldWallet, LegacyMetadataBackupServer.legacyWallet)

        releaseWalletUpload.finish()
        let outcome = await replacement.value
        XCTAssertTrue(outcome == .completed)
        await assertWalletExclusionsPrecedeMetadataReplacement(remote)
        service.setWiping(true)
        await service.stopObservingBackups()
    }

    func testFailedWalletBackupPreservesLegacyRemoteMetadataUntilRetry() async throws {
        let remote = LegacyMetadataBackupServer(failWalletUpload: true)
        let defaults = try makeLegacyMetadataBackupDefaults()
        let service = makeLegacyMetadataBackupService(defaults: defaults, remote: remote)
        service.markBackupRequired(category: .wallet, schedule: false)

        let outcome = await service.triggerBackup(category: .metadata)
        let failedAttempts = await remote.attemptedKeys
        let metadata = await remote.metadata
        let wallet = await remote.wallet
        XCTAssertTrue(outcome == .walletDependencyFailed)
        XCTAssertFalse(outcome.canRetryPendingBackup)
        XCTAssertEqual(failedAttempts, [BackupCategory.wallet.rawValue])
        XCTAssertEqual(metadata, LegacyMetadataBackupServer.legacyMetadata)
        XCTAssertEqual(wallet, LegacyMetadataBackupServer.legacyWallet)
        XCTAssertTrue(service.getBackupStatus(category: .metadata).isRequired)
        service.setWiping(true)
        await service.stopObservingBackups()

        await remote.setWalletUploadFailure(false)
        let restarted = makeLegacyMetadataBackupService(defaults: defaults, remote: remote)
        XCTAssertTrue(restarted.getBackupStatus(category: .wallet).isRequired)
        XCTAssertTrue(restarted.getBackupStatus(category: .metadata).isRequired)
        let retried = await restarted.triggerBackup(category: .metadata)
        XCTAssertTrue(retried == .completed)
        await assertWalletExclusionsPrecedeMetadataReplacement(remote)
        restarted.setWiping(true)
        await restarted.stopObservingBackups()
    }

    func testWalletRecoveryResumesMetadataAfterFailedJobRetires() async throws {
        for stopBeforeRetirement in [false, true] {
            let remote = LegacyMetadataBackupServer(failWalletUpload: true)
            let defaults = try makeLegacyMetadataBackupDefaults()
            let pending = BackupItemStatus(synced: 1, required: 2, running: false)
            try defaults.set(JSONEncoder().encode([
                BackupCategory.wallet.rawValue: pending,
                BackupCategory.metadata.rawValue: pending,
            ]), forKey: "backupStatuses")
            let walletFailed = expectation(description: "Scheduled wallet attempt failed")
            let held = expectation(description: "Failed metadata job still occupies its slot")
            let completed = expectation(description: "Pending metadata resumes only in its active generation")
            completed.isInverted = stopBeforeRetirement
            let (retirement, releaseRetirement) = AsyncStream<Void>.makeStream()
            defer { releaseRetirement.finish() }
            let service = BackupService(
                defaults: defaults,
                backupData: { try await remote.backupData(for: $0) },
                uploadBackup: { try await remote.upload(key: $0, data: $1) },
                waitForBackupDelay: { await Task.yield() },
                waitForScheduledBackupCompletion: { category, outcome in
                    if category == .wallet, outcome == .failed {
                        walletFailed.fulfill()
                    }
                    if category == .metadata, outcome == .walletDependencyFailed {
                        held.fulfill()
                        for await _ in retirement {}
                    }
                }
            )
            let subscription = service.backupStatusesPublisher
                .filter { $0[.metadata].map { !$0.running && !$0.isRequired } == true }
                .first().sink { _ in completed.fulfill() }
            defer { subscription.cancel() }

            await service.startObservingBackups()?.value
            await fulfillment(of: [held, walletFailed], timeout: 2)
            XCTAssertEqual(service.getBackupStatus(category: .metadata).required, pending.required)
            let retainedMetadata = await remote.metadata
            XCTAssertEqual(retainedMetadata, LegacyMetadataBackupServer.legacyMetadata)

            await remote.setWalletUploadFailure(false)
            let recovered = await service.triggerBackup(category: .wallet)
            XCTAssertTrue(recovered == .completed)
            let heldUploads = await remote.successfulKeys
            XCTAssertEqual(heldUploads, [BackupCategory.wallet.rawValue])
            if stopBeforeRetirement {
                service.setWiping(true)
                let stopping = service.requestStopObservingBackups()
                releaseRetirement.finish()
                await stopping.value
            } else {
                releaseRetirement.finish()
            }
            await fulfillment(of: [completed], timeout: stopBeforeRetirement ? 0.2 : 2)
            service.setWiping(true)
            await service.stopObservingBackups()

            if stopBeforeRetirement {
                let uploads = await remote.successfulKeys
                XCTAssertEqual(uploads, [BackupCategory.wallet.rawValue])
            } else {
                await assertWalletExclusionsPrecedeMetadataReplacement(remote)
            }
            XCTAssertEqual(service.getBackupStatus(category: .metadata).required, pending.required)
            XCTAssertEqual(service.getBackupStatus(category: .metadata).isRequired, stopBeforeRetirement)
        }
    }

    func testRestartKeepsNewMetadataJobWhenOldWalletDependencyFailureRetires() async throws {
        let remote = LegacyMetadataBackupServer(failWalletUpload: true)
        let defaults = try makeLegacyMetadataBackupDefaults()
        let pending = BackupItemStatus(synced: 1, required: 2, running: false)
        try defaults.set(JSONEncoder().encode([
            BackupCategory.wallet.rawValue: pending,
            BackupCategory.metadata.rawValue: pending,
        ]), forKey: "backupStatuses")
        let held = expectation(description: "Failed metadata job is retiring")
        let cancelled = expectation(description: "Stop cancelled the retiring job")
        let walletFailed = expectation(description: "Scheduled wallet attempt failed")
        let uploading = expectation(description: "Restarted metadata upload is in flight")
        let completed = expectation(description: "Restarted metadata is synced")
        let (retirement, release) = AsyncStream<Void>.makeStream()
        // Keep the old job at retirement even when observation cancels it.
        let permissionToRetire = Task { for await _ in retirement {} }
        let (upload, releaseUpload) = AsyncStream<Void>.makeStream()
        defer {
            release.finish()
            releaseUpload.finish()
        }
        let service = BackupService(
            defaults: defaults,
            backupData: { try await remote.backupData(for: $0) },
            uploadBackup: { key, data in
                if key == BackupCategory.metadata.rawValue {
                    uploading.fulfill()
                    for await _ in upload {}
                }
                try Task.checkCancellation()
                try await remote.upload(key: key, data: data)
            },
            waitForBackupDelay: { await Task.yield() },
            waitForScheduledBackupCompletion: { category, outcome in
                if category == .wallet, outcome == .failed {
                    walletFailed.fulfill()
                }
                if category == .metadata, outcome == .walletDependencyFailed {
                    await withTaskCancellationHandler {
                        held.fulfill()
                        await permissionToRetire.value
                    } onCancel: { cancelled.fulfill() }
                }
            }
        )
        let synced = service.backupStatusesPublisher
            .filter { $0[.metadata].map { !$0.running && !$0.isRequired } == true }
            .first().sink { _ in completed.fulfill() }
        defer { synced.cancel() }

        await service.startObservingBackups()?.value
        await fulfillment(of: [held, walletFailed], timeout: 2)
        let old = await service.scheduledBackupTask(for: .metadata)
        XCTAssertNotNil(old)
        await remote.setWalletUploadFailure(false)
        let recovered = await service.triggerBackup(category: .wallet)
        XCTAssertEqual(recovered, .completed)
        let stopping = service.requestStopObservingBackups()
        await fulfillment(of: [cancelled], timeout: 2)
        let starting = service.startObservingBackups()
        let duringDrain = await service.scheduledBackupTask(for: .metadata)
        XCTAssertNil(duringDrain)
        release.finish()
        await old?.value
        await stopping.value
        await starting?.value
        await fulfillment(of: [uploading], timeout: 2)

        let replacement = await service.scheduledBackupTask(for: .metadata)
        XCTAssertNotNil(replacement)
        XCTAssertNotEqual(replacement, old)
        let registered = await service.scheduledBackupTask(for: .metadata)
        XCTAssertEqual(registered, replacement)
        XCTAssertEqual(
            service.getBackupStatus(category: .metadata),
            BackupItemStatus(synced: pending.synced, required: pending.required, running: true)
        )
        releaseUpload.finish()
        await fulfillment(of: [completed], timeout: 2)
        await assertWalletExclusionsPrecedeMetadataReplacement(remote)
        await service.stopObservingBackups()
    }

    func testStoppingDelayedBackupLeavesPendingWorkAvailableOnRestart() async throws {
        let defaults = try makeIsolatedDefaults()
        let waiting = expectation(description: "Scheduled backup is in its delay")
        let cancelled = expectation(description: "Stop cancelled the delayed backup")
        let uploaded = expectation(description: "Restart uploads the pending backup")
        let (delay, release) = AsyncStream<Void>.makeStream()
        let firstDelay = Task { for await _ in delay {} }
        defer { release.finish() }
        let service = BackupService(
            defaults: defaults,
            backupData: { _ in Data("settings".utf8) },
            uploadBackup: { key, _ in
                XCTAssertEqual(key, BackupCategory.settings.rawValue)
                uploaded.fulfill()
            },
            waitForBackupDelay: {
                await withTaskCancellationHandler {
                    waiting.fulfill()
                    await firstDelay.value
                } onCancel: { cancelled.fulfill() }
            }
        )
        // Both observation generations enter the delay. Only the first entry gates the stop.
        waiting.assertForOverFulfill = false
        await service.startObservingBackups()?.value
        service.markBackupRequired(category: .settings)
        await fulfillment(of: [waiting], timeout: 2)
        let scheduled = service.getBackupStatus(category: .settings)
        let stopping = service.requestStopObservingBackups()
        await fulfillment(of: [cancelled], timeout: 2)
        let starting = service.startObservingBackups()
        let duringDrain = await service.scheduledBackupTask(for: .settings)
        XCTAssertNil(duringDrain)
        XCTAssertTrue(scheduled.isRequired)
        XCTAssertEqual(
            service.getBackupStatus(category: .settings),
            BackupItemStatus(synced: scheduled.synced, required: scheduled.required, running: false)
        )
        release.finish()
        await stopping.value
        await starting?.value
        await fulfillment(of: [uploaded], timeout: 2)
        await service.stopObservingBackups()
    }

    func testRestartWhileCancelledMetadataReadDrainsResumesPendingBackup() async throws {
        let remote = LegacyMetadataBackupServer()
        let defaults = try makeLegacyMetadataBackupDefaults()
        let reading = expectation(description: "Metadata export is held")
        let cancelled = expectation(description: "Stop cancelled the active export")
        let completed = expectation(description: "Restarted export is synced")
        let (gate, release) = AsyncStream<Void>.makeStream()
        let held = Task { for await _ in gate {} }
        defer { release.finish() }
        var firstMetadata = true
        let service = BackupService(
            defaults: defaults,
            backupData: { category in
                if category == .metadata, firstMetadata {
                    firstMetadata = false
                    await withTaskCancellationHandler {
                        reading.fulfill()
                        await held.value
                    } onCancel: {
                        cancelled.fulfill()
                    }
                    try Task.checkCancellation()
                }
                return try await remote.backupData(for: category)
            },
            uploadBackup: { try await remote.upload(key: $0, data: $1) },
            waitForBackupDelay: { await Task.yield() }
        )
        let wallet = await service.triggerBackup(category: .wallet)
        XCTAssertEqual(wallet, .completed)
        service.markBackupRequired(category: .metadata, schedule: false)
        let subscription = service.backupStatusesPublisher
            .filter { $0[.metadata].map { !$0.running && !$0.isRequired } == true }
            .first().sink { _ in completed.fulfill() }
        defer { subscription.cancel() }

        await service.startObservingBackups()?.value
        await fulfillment(of: [reading], timeout: 2)
        let stopping = service.requestStopObservingBackups()
        await fulfillment(of: [cancelled], timeout: 2)
        let starting = service.startObservingBackups()
        XCTAssertTrue(service.getBackupStatus(category: .metadata).isRequired)
        release.finish()
        await stopping.value
        await starting?.value
        await fulfillment(of: [completed], timeout: 2)
        await assertWalletExclusionsPrecedeMetadataReplacement(remote)
        await service.stopObservingBackups()
    }

    func testTemporaryWalletFailureKeepsMetadataRetryable() async throws {
        let remote = LegacyMetadataBackupServer()
        let defaults = try makeLegacyMetadataBackupDefaults()
        let service = BackupService(
            defaults: defaults,
            backupData: { try await remote.backupData(for: $0) },
            uploadBackup: { key, data in
                if key == BackupCategory.wallet.rawValue {
                    throw PaykitError.ConcurrentUpdate(code: "concurrent_update", context: "held lease")
                }
                try await remote.upload(key: key, data: data)
            },
            waitForBackupDelay: { throw CancellationError() }
        )
        service.markBackupRequired(category: .wallet, schedule: false)

        let outcome = await service.triggerBackup(category: .metadata)
        let metadata = await remote.metadata
        XCTAssertTrue(outcome == .temporarilyUnavailable)
        XCTAssertTrue(outcome.canRetryPendingBackup)
        XCTAssertEqual(metadata, LegacyMetadataBackupServer.legacyMetadata)
        XCTAssertTrue(service.getBackupStatus(category: .wallet).isRequired)
        XCTAssertTrue(service.getBackupStatus(category: .metadata).isRequired)
        service.setWiping(true)
        await service.stopObservingBackups()
    }

    func testCancelledWalletBackupPreservesLegacyRemoteMetadataUntilRetry() async throws {
        let firstUpload = expectation(description: "First category upload started")
        let (walletUpload, releaseWalletUpload) = AsyncStream<Void>.makeStream()
        defer { releaseWalletUpload.finish() }
        let remote = LegacyMetadataBackupServer(firstUpload: firstUpload, walletUpload: walletUpload)
        let defaults = try makeLegacyMetadataBackupDefaults()
        let service = makeLegacyMetadataBackupService(defaults: defaults, remote: remote)
        service.markBackupRequired(category: .wallet, schedule: false)

        let replacement = Task { await service.triggerBackup(category: .metadata) }
        await fulfillment(of: [firstUpload], timeout: 2)
        replacement.cancel()
        let outcome = await replacement.value
        let cancelledAttempts = await remote.attemptedKeys
        let metadata = await remote.metadata
        let wallet = await remote.wallet
        XCTAssertTrue(outcome == .failed)
        XCTAssertEqual(cancelledAttempts, [BackupCategory.wallet.rawValue])
        XCTAssertEqual(metadata, LegacyMetadataBackupServer.legacyMetadata)
        XCTAssertEqual(wallet, LegacyMetadataBackupServer.legacyWallet)
        XCTAssertTrue(service.getBackupStatus(category: .metadata).isRequired)
        service.setWiping(true)
        await service.stopObservingBackups()

        releaseWalletUpload.finish()
        let restarted = makeLegacyMetadataBackupService(defaults: defaults, remote: remote)
        XCTAssertTrue(restarted.getBackupStatus(category: .wallet).isRequired)
        XCTAssertTrue(restarted.getBackupStatus(category: .metadata).isRequired)
        let retried = await restarted.triggerBackup(category: .metadata)
        XCTAssertTrue(retried == .completed)
        await assertWalletExclusionsPrecedeMetadataReplacement(remote)
        restarted.setWiping(true)
        await restarted.stopObservingBackups()
    }

    func testMetadataRewriteDuringRestorePreservesLegacyRemoteEvidence() async throws {
        let remote = LegacyMetadataBackupServer()
        let defaults = try makeLegacyMetadataBackupDefaults()
        let service = makeLegacyMetadataBackupService(defaults: defaults, remote: remote)
        service.markBackupRequired(category: .wallet, schedule: false)
        service.setRestoring(true)

        let outcome = await service.triggerBackup(category: .metadata)
        let attempts = await remote.attemptedKeys
        let metadata = await remote.metadata
        XCTAssertFalse(outcome == .completed)
        XCTAssertTrue(attempts.isEmpty)
        XCTAssertEqual(metadata, LegacyMetadataBackupServer.legacyMetadata)
        XCTAssertTrue(service.getBackupStatus(category: .wallet).isRequired)
        XCTAssertTrue(service.getBackupStatus(category: .metadata).isRequired)

        service.setRestoring(false)
        let retried = await service.triggerBackup(category: .metadata)
        XCTAssertTrue(retried == .completed)
        await assertWalletExclusionsPrecedeMetadataReplacement(remote)
        service.setWiping(true)
        await service.stopObservingBackups()
    }

    func testNewWalletChangeDuringUploadDefersMetadataReplacement() async throws {
        let defaults = try makeLegacyMetadataBackupDefaults()
        let remote = LegacyMetadataBackupServer()
        var shouldChange = true
        var service: BackupService!
        service = BackupService(
            defaults: defaults,
            backupData: { try await remote.backupData(for: $0) },
            uploadBackup: { key, data in
                try await remote.upload(key: key, data: data)
                if key == BackupCategory.wallet.rawValue, shouldChange {
                    shouldChange = false
                    await remote.setWalletSnapshot(LegacyMetadataBackupServer.newerWalletWithExclusions)
                    service.markBackupRequired(category: .wallet, schedule: false)
                }
            },
            waitForBackupDelay: { throw CancellationError() }
        )
        service.markBackupRequired(category: .wallet, schedule: false)

        let outcome = await service.triggerBackup(category: .metadata)
        let firstUploads = await remote.successfulKeys
        let retainedMetadata = await remote.metadata
        XCTAssertFalse(outcome == .completed)
        XCTAssertEqual(firstUploads, [BackupCategory.wallet.rawValue])
        XCTAssertEqual(retainedMetadata, LegacyMetadataBackupServer.legacyMetadata)
        XCTAssertTrue(service.getBackupStatus(category: .wallet).isRequired)
        XCTAssertTrue(service.getBackupStatus(category: .metadata).isRequired)

        let retried = await service.triggerBackup(category: .metadata)
        let successfulKeys = await remote.successfulKeys
        let wallet = await remote.wallet
        let metadata = await remote.metadata
        XCTAssertTrue(retried == .completed)
        XCTAssertEqual(successfulKeys, [BackupCategory.wallet.rawValue, BackupCategory.wallet.rawValue, BackupCategory.metadata.rawValue])
        XCTAssertEqual(wallet, LegacyMetadataBackupServer.newerWalletWithExclusions)
        XCTAssertEqual(metadata, LegacyMetadataBackupServer.replacementMetadata)
        service.setWiping(true)
        await service.stopObservingBackups()
    }

    func testRestoreCompletionPreservesImportedWalletBackupRequirement() async throws {
        snapshotAppDefaultsDomain()
        UserDefaults.standard.removeObject(forKey: PrivatePaykitAddressReservationStore.legacyPublicAddressesKey)
        let defaults = try makeLegacyMetadataBackupDefaults()
        let remote = LegacyMetadataBackupServer()
        let service = makeLegacyMetadataBackupService(defaults: defaults, remote: remote)
        let payload = try JSONDecoder().decode(MetadataBackupV1.self, from: LegacyMetadataBackupServer.legacyMetadata)
        var recordedBeforeImport = false
        let subscription = service.backupStatusesPublisher
            .filter { $0[.wallet]?.isRequired == true }
            .first()
            .sink { _ in
                recordedBeforeImport = UserDefaults.standard.stringArray(
                    forKey: PrivatePaykitAddressReservationStore.legacyPublicAddressesKey
                )?.contains(LegacyMetadataBackupServer.legacyAddress) != true
            }
        defer { subscription.cancel() }

        try await service.restoreAppCacheData(payload.cache)
        let required = service.getBackupStatus(category: .wallet)
        XCTAssertTrue(recordedBeforeImport)
        XCTAssertTrue(required.isRequired)
        XCTAssertEqual(
            UserDefaults.standard.stringArray(forKey: PrivatePaykitAddressReservationStore.legacyPublicAddressesKey),
            [LegacyMetadataBackupServer.legacyAddress]
        )
        service.markRestoreComplete(category: .wallet)
        XCTAssertEqual(service.getBackupStatus(category: .wallet), required)
        service.setRestoring(false)
        service.setWiping(true)
        await service.stopObservingBackups()

        let restarted = makeLegacyMetadataBackupService(defaults: defaults, remote: remote)
        XCTAssertEqual(restarted.getBackupStatus(category: .wallet), required)
        let outcome = await restarted.triggerBackup(category: .metadata)
        XCTAssertTrue(outcome == .completed)
        await assertWalletExclusionsPrecedeMetadataReplacement(remote)
        restarted.setWiping(true)
        await restarted.stopObservingBackups()
    }

    func testCacheRestoreDrainsAdmittedMetadataBeforeImport() async throws {
        snapshotAppDefaultsDomain()
        UserDefaults.standard.removeObject(forKey: PrivatePaykitAddressReservationStore.legacyPublicAddressesKey)
        let defaults = try makeLegacyMetadataBackupDefaults()
        let remote = LegacyMetadataBackupServer()
        let uploadStarted = expectation(description: "Metadata upload admitted")
        let importFinished = expectation(description: "Cache imported before admitted metadata finished")
        importFinished.isInverted = true
        let (upload, releaseUpload) = AsyncStream<Void>.makeStream()
        defer { releaseUpload.finish() }
        var metadataFinished = false
        var requirementAfterUpload = false
        let service = BackupService(
            defaults: defaults,
            backupData: { try await remote.backupData(for: $0) },
            uploadBackup: { key, data in
                if key == BackupCategory.metadata.rawValue {
                    uploadStarted.fulfill()
                    for await _ in upload {}
                }
                try await remote.upload(key: key, data: data)
                metadataFinished = true
            },
            waitForBackupDelay: { throw CancellationError() }
        )
        let subscription = service.backupStatusesPublisher
            .filter { $0[.wallet]?.isRequired == true }
            .first()
            .sink { _ in requirementAfterUpload = metadataFinished }
        defer { subscription.cancel() }
        let pendingMetadata = Task { await service.triggerBackup(category: .metadata) }
        await fulfillment(of: [uploadStarted], timeout: 2)
        let payload = try JSONDecoder().decode(MetadataBackupV1.self, from: LegacyMetadataBackupServer.legacyMetadata)
        let restore = Task {
            try await service.restoreAppCacheData(payload.cache)
            importFinished.fulfill()
        }

        await fulfillment(of: [importFinished], timeout: 0.1)
        XCTAssertNil(UserDefaults.standard.stringArray(forKey: PrivatePaykitAddressReservationStore.legacyPublicAddressesKey))
        XCTAssertFalse(service.getBackupStatus(category: .wallet).isRequired)
        releaseUpload.finish()
        _ = await pendingMetadata.value
        try await restore.value
        XCTAssertTrue(requirementAfterUpload)
        XCTAssertTrue(service.getBackupStatus(category: .wallet).isRequired)
        XCTAssertEqual(
            UserDefaults.standard.stringArray(forKey: PrivatePaykitAddressReservationStore.legacyPublicAddressesKey),
            [LegacyMetadataBackupServer.legacyAddress]
        )
        service.setRestoring(false)
        service.setWiping(true)
        await service.stopObservingBackups()
    }

    func testStopAndCacheRestoreDrainCancelledMetadataUpload() async throws {
        snapshotAppDefaultsDomain()
        UserDefaults.standard.removeObject(forKey: PrivatePaykitAddressReservationStore.legacyPublicAddressesKey)
        let defaults = try makeLegacyMetadataBackupDefaults()
        let remote = LegacyMetadataBackupServer()
        let payload = try JSONDecoder().decode(MetadataBackupV1.self, from: LegacyMetadataBackupServer.legacyMetadata)
        let uploadStarted = expectation(description: "Metadata upload admitted")
        let uploadCancelled = expectation(description: "Metadata upload cancellation requested")
        let stopFinished = expectation(description: "Backup observation stopped before admitted metadata finished")
        stopFinished.isInverted = true
        let importFinished = expectation(description: "Cache imported before admitted metadata finished")
        importFinished.isInverted = true
        var metadataFinished = false
        var requirementAfterUpload = false
        let service = BackupService(
            defaults: defaults,
            backupData: { try await remote.backupData(for: $0) },
            uploadBackup: { key, data in
                if key == BackupCategory.metadata.rawValue {
                    await withTaskCancellationHandler {
                        await remote.holdMetadataUpload(started: uploadStarted)
                    } onCancel: {
                        uploadCancelled.fulfill()
                    }
                }
                try await remote.upload(key: key, data: data)
                metadataFinished = true
            },
            waitForBackupDelay: { throw CancellationError() }
        )
        let subscription = service.backupStatusesPublisher
            .filter { $0[.wallet]?.isRequired == true }
            .first()
            .sink { _ in requirementAfterUpload = metadataFinished }
        defer { subscription.cancel() }
        let pendingMetadata = Task { await service.triggerBackup(category: .metadata) }
        await fulfillment(of: [uploadStarted], timeout: 2)
        let stop = Task {
            await service.stopObservingBackups()
            stopFinished.fulfill()
        }
        await fulfillment(of: [uploadCancelled], timeout: 2)
        let restore = Task {
            try await service.restoreAppCacheData(payload.cache)
            importFinished.fulfill()
        }

        await fulfillment(of: [stopFinished, importFinished], timeout: 0.1)
        XCTAssertFalse(metadataFinished)
        XCTAssertNil(UserDefaults.standard.stringArray(forKey: PrivatePaykitAddressReservationStore.legacyPublicAddressesKey))
        XCTAssertFalse(service.getBackupStatus(category: .wallet).isRequired)
        await remote.releaseMetadataUpload()
        _ = await pendingMetadata.value
        await stop.value
        try await restore.value
        XCTAssertTrue(metadataFinished)
        XCTAssertTrue(requirementAfterUpload)
        XCTAssertTrue(service.getBackupStatus(category: .wallet).isRequired)
        XCTAssertEqual(
            UserDefaults.standard.stringArray(forKey: PrivatePaykitAddressReservationStore.legacyPublicAddressesKey),
            [LegacyMetadataBackupServer.legacyAddress]
        )
        service.setRestoring(false)
        service.setWiping(true)
        await service.stopObservingBackups()
    }

    func testWalletChangeDuringMetadataCaptureDefersUpload() async throws {
        let defaults = try makeLegacyMetadataBackupDefaults()
        let remote = LegacyMetadataBackupServer()
        var shouldChange = true
        var service: BackupService!
        service = BackupService(
            defaults: defaults,
            backupData: { category in
                let data = try await remote.backupData(for: category)
                if category == .metadata, shouldChange {
                    shouldChange = false
                    service.markBackupRequired(category: .wallet, schedule: false)
                }
                return data
            },
            uploadBackup: { try await remote.upload(key: $0, data: $1) },
            waitForBackupDelay: { throw CancellationError() }
        )
        let deferred = await service.triggerBackup(category: .metadata)
        let attempts = await remote.attemptedKeys
        XCTAssertFalse(deferred == .completed)
        XCTAssertTrue(attempts.isEmpty)
        XCTAssertTrue(service.getBackupStatus(category: .metadata).isRequired)

        let retried = await service.triggerBackup(category: .metadata)
        XCTAssertTrue(retried == .completed)
        await assertWalletExclusionsPrecedeMetadataReplacement(remote)
        service.setWiping(true)
        await service.stopObservingBackups()
    }

    func testMetadataWaitsForExistingWalletCategoryUpload() async throws {
        let firstUpload = expectation(description: "Wallet upload started")
        let metadataFinished = expectation(description: "Metadata finished before the existing wallet upload")
        metadataFinished.isInverted = true
        let (walletUpload, releaseWalletUpload) = AsyncStream<Void>.makeStream()
        defer { releaseWalletUpload.finish() }
        let remote = LegacyMetadataBackupServer(firstUpload: firstUpload, walletUpload: walletUpload)
        let defaults = try makeLegacyMetadataBackupDefaults()
        let service = makeLegacyMetadataBackupService(defaults: defaults, remote: remote)
        service.markBackupRequired(category: .wallet, schedule: false)
        let wallet = Task { await service.triggerBackup(category: .wallet) }
        await fulfillment(of: [firstUpload], timeout: 2)
        let metadata = Task {
            let outcome = await service.triggerBackup(category: .metadata)
            metadataFinished.fulfill()
            return outcome
        }

        await fulfillment(of: [metadataFinished], timeout: 0.1)
        releaseWalletUpload.finish()
        _ = await wallet.value
        let outcome = await metadata.value
        XCTAssertTrue(outcome == .completed)
        await assertWalletExclusionsPrecedeMetadataReplacement(remote)
        service.setWiping(true)
        await service.stopObservingBackups()
    }

    func testCancellingMetadataWaitDoesNotCancelExistingWalletUpload() async throws {
        let walletStarted = expectation(description: "Wallet upload started")
        let walletCancelled = expectation(description: "Metadata waiter cancelled another owner's wallet upload")
        walletCancelled.isInverted = true
        let metadataFinished = expectation(description: "Metadata finished before the held wallet upload")
        metadataFinished.isInverted = true
        let (heldUpload, releaseUpload) = AsyncStream<Void>.makeStream()
        defer { releaseUpload.finish() }
        let defaults = try makeIsolatedDefaults()
        var uploadedKeys: [String] = []
        let service = BackupService(defaults: defaults, backupData: { _ in Data() }, uploadBackup: { key, _ in
            if key == BackupCategory.wallet.rawValue {
                await withTaskCancellationHandler {
                    walletStarted.fulfill()
                    for await _ in heldUpload {}
                } onCancel: {
                    walletCancelled.fulfill()
                }
            }
            uploadedKeys.append(key)
        }, waitForBackupDelay: { throw CancellationError() })
        service.markBackupRequired(category: .wallet, schedule: false)
        let wallet = Task { await service.triggerBackup(category: .wallet) }
        await fulfillment(of: [walletStarted], timeout: 2)
        let metadata = Task {
            let outcome = await service.triggerBackup(category: .metadata)
            metadataFinished.fulfill()
            return outcome
        }
        await fulfillment(of: [metadataFinished], timeout: 0.1)
        metadata.cancel()
        await fulfillment(of: [walletCancelled], timeout: 0.1)
        releaseUpload.finish()
        let walletOutcome = await wallet.value
        let metadataOutcome = await metadata.value
        XCTAssertTrue(walletOutcome == .completed)
        XCTAssertFalse(metadataOutcome == .completed)
        XCTAssertEqual(uploadedKeys, [BackupCategory.wallet.rawValue])
        XCTAssertTrue(service.getBackupStatus(category: .metadata).isRequired)
        service.setWiping(true)
        await service.stopObservingBackups()
    }

    private func makeLegacyMetadataBackupDefaults() throws -> UserDefaults {
        let defaults = try makeIsolatedDefaults()
        defaults.set([LegacyMetadataBackupServer.legacyAddress], forKey: PrivatePaykitAddressReservationStore.legacyPublicAddressesKey)
        let statuses = [BackupCategory.wallet.rawValue: BackupItemStatus(synced: 1, required: 1, running: false)]
        try defaults.set(JSONEncoder().encode(statuses), forKey: "backupStatuses")
        return defaults
    }

    private func makeLegacyMetadataBackupService(defaults: UserDefaults, remote: LegacyMetadataBackupServer) -> BackupService {
        return BackupService(
            defaults: defaults,
            backupData: { try await remote.backupData(for: $0) },
            uploadBackup: { try await remote.upload(key: $0, data: $1) },
            waitForBackupDelay: { throw CancellationError() }
        )
    }

    private func assertWalletExclusionsPrecedeMetadataReplacement(
        _ remote: LegacyMetadataBackupServer, file: StaticString = #filePath, line: UInt = #line
    ) async {
        let successfulKeys = await remote.successfulKeys
        let wallet = await remote.wallet
        let metadata = await remote.metadata
        XCTAssertEqual(successfulKeys, [BackupCategory.wallet.rawValue, BackupCategory.metadata.rawValue], file: file, line: line)
        XCTAssertEqual(wallet, LegacyMetadataBackupServer.walletWithExclusion, file: file, line: line)
        XCTAssertEqual(metadata, LegacyMetadataBackupServer.replacementMetadata, file: file, line: line)
    }
}

private actor LegacyMetadataBackupServer {
    static let legacyAddress = "bcrt1qlegacy-public"
    static let legacyWallet = Data(#"{"version":1,"createdAt":1,"transfers":[]}"#.utf8)
    static let legacyMetadata = Data(
        #"{"version":1,"createdAt":1,"tagMetadata":[],"cache":{"onchainAddress":"bcrt1qlegacy-public"}}"#.utf8
    )
    static let walletWithExclusion = Data(
        #"{"version":1,"createdAt":2,"transfers":[],"publicPaykitLegacyAddresses":["bcrt1qlegacy-public"]}"#.utf8
    )
    static let newerWalletWithExclusions = Data(
        #"{"version":1,"createdAt":3,"transfers":[],"publicPaykitLegacyAddresses":["bcrt1qlegacy-public","bcrt1qanother-public"]}"#.utf8
    )
    static let replacementMetadata = Data(#"{"version":1,"createdAt":2,"tagMetadata":[],"cache":{}}"#.utf8)

    private(set) var wallet = LegacyMetadataBackupServer.legacyWallet
    private(set) var metadata = LegacyMetadataBackupServer.legacyMetadata
    private(set) var attemptedKeys: [String] = []
    private(set) var successfulKeys: [String] = []
    private let firstUpload: XCTestExpectation?
    private let walletUpload: AsyncStream<Void>?
    private var failWalletUpload: Bool
    private var walletSnapshot = LegacyMetadataBackupServer.walletWithExclusion
    private var metadataUploadContinuation: CheckedContinuation<Void, Never>?

    init(firstUpload: XCTestExpectation? = nil, walletUpload: AsyncStream<Void>? = nil, failWalletUpload: Bool = false) {
        self.firstUpload = firstUpload
        self.walletUpload = walletUpload
        self.failWalletUpload = failWalletUpload
    }

    func backupData(for category: BackupCategory) throws -> Data {
        switch category {
        case .wallet: walletSnapshot
        case .metadata: Self.replacementMetadata
        default: throw URLError(.unsupportedURL)
        }
    }

    func setWalletUploadFailure(_ value: Bool) {
        failWalletUpload = value
    }

    func setWalletSnapshot(_ data: Data) {
        walletSnapshot = data
    }

    func holdMetadataUpload(started: XCTestExpectation) async {
        await withCheckedContinuation { continuation in
            metadataUploadContinuation = continuation
            started.fulfill()
        }
    }

    func releaseMetadataUpload() {
        metadataUploadContinuation?.resume()
        metadataUploadContinuation = nil
    }

    func upload(key: String, data: Data) async throws {
        attemptedKeys.append(key)
        if attemptedKeys.count == 1 {
            firstUpload?.fulfill()
        }
        if key == BackupCategory.wallet.rawValue {
            if let walletUpload {
                for await _ in walletUpload {}
            }
            try Task.checkCancellation()
            if failWalletUpload {
                throw URLError(.notConnectedToInternet)
            }
            wallet = data
        } else if key == BackupCategory.metadata.rawValue {
            metadata = data
        }
        successfulKeys.append(key)
    }
}

private actor BackupRecorder {
    private(set) var exports = 0
    private(set) var uploads: [(key: String, data: Data)] = []

    func recordExport() {
        exports += 1
    }

    func recordUpload(key: String, data: Data) {
        uploads.append((key, data))
    }
}

private final class WalletBackupSdk: PaykitSdk, @unchecked Sendable {
    var onExport: () async -> Void = {}

    override func identityStatus() async throws -> IdentityStatus? {
        IdentityStatus(publicKey: nil, capability: .privateLinkCapable)
    }

    override func exportBackupString() async throws -> String {
        await onExport()
        return "wallet-backup"
    }
}

private final class CountingBackupDefaults: UserDefaults {
    private let writeLock = NSLock()
    private var writes = 0

    var backupStatusWrites: Int {
        writeLock.withLock { writes }
    }

    override func set(_ value: Any?, forKey defaultName: String) {
        if defaultName == "backupStatuses" {
            writeLock.withLock { writes += 1 }
        }
        super.set(value, forKey: defaultName)
    }
}

private actor BackupDelayGate {
    private(set) var isHeld = true
    private(set) var didStop = false
    private var continuation: CheckedContinuation<Void, Never>?

    func wait(started: XCTestExpectation) async {
        guard isHeld else { return }
        await withCheckedContinuation { continuation in
            self.continuation = continuation
            started.fulfill()
        }
    }

    func recordStop() {
        didStop = true
    }

    func release() {
        isHeld = false
        continuation?.resume()
        continuation = nil
    }
}

/// The copies a merged write was handed, each answered with the next version of what it wrote.
private actor SeenCopies {
    var copies: [Bitkit.MergedCopy] = []
    private var built = 0

    func nextBytes() -> Data {
        built += 1
        return Data("activities-\(built)".utf8)
    }

    func add(_ copy: Bitkit.MergedCopy, written: Data) -> Bitkit.MergedCopy {
        copies.append(copy)
        return Bitkit.MergedCopy.of(written, version: Int64(copies.count))
    }
}
