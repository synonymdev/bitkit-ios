@testable import Bitkit
import BitkitCore
import Combine
import os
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
        for pendingReadFails in [false, true] {
            let admission = WalletOperationAdmission()
            admission.beginWipe()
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
            let service = BackupService(defaults: defaults, walletAdmission: admission, walletRestoreGate: gate)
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
                    XCTFail("Restore started while the wallet is being wiped")
                } catch is WalletOperationAdmission.WalletWipingError {}
            }
            do {
                try await Bitkit.MigrationsService.shared.restoreFromRNRemoteBackup(mnemonic: "unused", passphrase: nil) {
                    try await admission.withWalletRestore($0)
                }
                XCTFail("Legacy restore started while the wallet is being wiped")
            } catch is WalletOperationAdmission.WalletWipingError {}
            XCTAssertEqual(reads, readsBeforeRetry, "Admission must precede restore payload access")
            XCTAssertTrue(service.hasPendingWalletRestore())
        }
    }

    func testWipeDrainsRestoreTailAndRejectsItsCompletionBeforeReplacement() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        for cancelled in [false, true] {
            let storage = directory.appendingPathComponent(UUID().uuidString)
            let admission = WalletOperationAdmission()
            let entered = expectation(description: "Restore reached its local write")
            let gate = BackupDelayGate()
            var pending: Data?
            let restoreGate = WalletBackupRestoreGate(load: { pending }, store: { pending = $0 }, clear: { pending = nil })
            var didStart = false
            let restoring = Task {
                try await admission.withWalletRestore {
                    _ = try await restoreGate.performRestore { _ in
                        try restoreGate.retain(Data("retained-wallet".utf8))
                        await gate.wait(started: entered)
                        try Data("original-wallet".utf8).write(to: storage)
                        return true
                    }
                }
                didStart = true
            }
            await fulfillment(of: [entered], timeout: 3)
            admission.beginWipe()
            if cancelled {
                restoring.cancel()
            }
            let wiping = Task {
                await admission.drain()
                try FileManager.default.removeItem(at: storage)
            }
            await gate.release()
            do {
                try await restoring.value
                XCTFail("Invalidated restore reported success")
            } catch is CancellationError {
                XCTAssertTrue(cancelled)
            } catch is WalletOperationAdmission.WalletWipingError {
                XCTAssertFalse(cancelled)
            }
            try await wiping.value
            XCTAssertFalse(didStart)
            XCTAssertFalse(FileManager.default.fileExists(atPath: storage.path))
            XCTAssertNil(pending)
            admission.endWipe()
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

    func testReleasedVssConnectionErrorIsTemporaryWithoutBroadUnknownRetry() {
        XCTAssertTrue(BackupService.isTemporaryBackupFailure(
            VssError.UnknownError(errorDetails: "error sending request for url (http://127.0.0.1:1/putObjects)")
        ))
        XCTAssertTrue(BackupService.isTemporaryBackupFailure(
            VssError.UnknownError(errorDetails: "error sending request for url (https://backup.example/vss/putObjects)")
        ))
        for path in ["getObject", "listKeyVersions", "deleteObject"] {
            XCTAssertTrue(BackupService.isTemporaryBackupFailure(
                VssError.UnknownError(errorDetails: "error sending request for url (https://backup.example/vss/\(path))")
            ))
        }
        for details in ["invalid ciphertext", "permission denied", "HTTP status client error (401 Unauthorized)",
                        "error sending request for url (not a URL)", "prefix error sending request for url (https://example.com)",
                        "error sending request for url (https://example.com/other)",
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
        await fulfillment(of: [completed], timeout: 3)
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

    func testAnAddressIsBackedUpBeforeItGoesOut() async throws {
        let defaults = try makeIsolatedDefaults()
        let uploads = Uploads()
        let service = BackupService(defaults: defaults, backupData: { _ in Data("recorded".utf8) }, uploadBackup: { key, data in
            await uploads.add(key, data)
        })

        let isBackedUp = await service.backUpWalletBeforeSending(within: .seconds(60))

        XCTAssertTrue(isBackedUp)
        let keys = await uploads.keys
        XCTAssertEqual(keys, [BackupCategory.wallet.rawValue])
        XCTAssertFalse(service.getBackupStatus(category: .wallet).isRequired)
        service.setWiping(true)
        await service.stopObservingBackups()
    }

    func testABackupAlreadyRunningIsFollowedByOneThatHoldsTheAddress() async throws {
        let defaults = try makeIsolatedDefaults()
        let started = expectation(description: "An earlier backup is under way")
        let (gate, release) = AsyncStream<Void>.makeStream()
        let uploads = Uploads()
        let state = OSAllocatedUnfairLock(initialState: "before")
        let service = BackupService(defaults: defaults, backupData: { _ in Data(state.withLock { $0 }.utf8) }, uploadBackup: { key, data in
            await uploads.add(key, data)
            if data == Data("before".utf8) {
                started.fulfill()
                for await _ in gate {}
            }
        })
        let earlier = Task { await service.triggerBackup(category: .wallet) }
        await fulfillment(of: [started], timeout: 5)

        state.withLock { $0 = "recorded" }
        let sending = Task { await service.backUpWalletBeforeSending(within: .seconds(60)) }
        // Time for it to join the earlier upload, which read the wallet before the address was recorded.
        try await Task.sleep(for: .milliseconds(300))
        release.finish()
        _ = await earlier.value
        let isBackedUp = await sending.value

        XCTAssertTrue(isBackedUp)
        let all = await uploads.all
        XCTAssertEqual(all, [Data("before".utf8), Data("recorded".utf8)])
        XCTAssertFalse(service.getBackupStatus(category: .wallet).isRequired)
        service.setWiping(true)
        await service.stopObservingBackups()
    }

    func testAChangeWhileAnAddressIsBackedUpIsNotWaitedFor() async throws {
        let uploads = Uploads()
        let running = OSAllocatedUnfairLock<BackupService?>(initialState: nil)
        let service = try BackupService(defaults: makeIsolatedDefaults(), backupData: { _ in Data("recorded".utf8) }, uploadBackup: { key, data in
            await uploads.add(key, data)
            running.withLock { $0 }?.markBackupRequired(category: .wallet)
        })
        running.withLock { $0 = service }

        let isBackedUp = await service.backUpWalletBeforeSending(within: .seconds(60))

        XCTAssertTrue(isBackedUp)
        let keys = await uploads.keys
        XCTAssertEqual(keys, [BackupCategory.wallet.rawValue])
        XCTAssertTrue(service.getBackupStatus(category: .wallet).isRequired, "The change is backed up later")
        service.setWiping(true)
        await service.stopObservingBackups()
    }

    func testAnEarlierBackupWithoutAnAnswerHoldsNoAddressBack() async throws {
        let started = expectation(description: "An earlier backup is under way")
        let (answer, release) = AsyncStream<Void>.makeStream()
        let service = try BackupService(defaults: makeIsolatedDefaults(), backupData: { _ in Data("before".utf8) }, uploadBackup: { _, _ in
            started.fulfill()
            for await _ in answer {}
        })
        let earlier = Task { await service.triggerBackup(category: .wallet) }
        await fulfillment(of: [started], timeout: 5)

        let isBackedUp = await service.backUpWalletBeforeSending(within: .milliseconds(200))

        XCTAssertFalse(isBackedUp)
        XCTAssertTrue(service.getBackupStatus(category: .wallet).isRequired)
        service.setWiping(true)
        release.finish()
        _ = await earlier.value
        await service.stopObservingBackups()
    }

    func testAnAddressGoesOutWithoutTheBackupServerAndItsBackupStaysDue() async throws {
        for isUnreachable in [true, false] {
            let (answer, release) = AsyncStream<Void>.makeStream()
            let service = try BackupService(defaults: makeIsolatedDefaults(), backupData: { _ in Data("recorded".utf8) }, uploadBackup: { _, _ in
                if isUnreachable {
                    throw URLError(.notConnectedToInternet)
                }
                for await _ in answer {}
            })

            // Returns while the server still hasn't answered, or this test never ends.
            let isBackedUp = await service.backUpWalletBeforeSending(within: .milliseconds(200))

            XCTAssertFalse(isBackedUp)
            XCTAssertTrue(service.getBackupStatus(category: .wallet).isRequired, isUnreachable ? "unreachable" : "no answer")
            service.setWiping(true)
            release.finish()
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
        // Paykit's store goes into the stored copy instead, see `PaykitStoreUploadTests`.
        for category in BackupCategory.allCases where category != .lightningConnections && category != .paykitStore {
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
                throw PubkyError.ConcurrentUpdate(reason: "lock held")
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

    func testTemporaryFailureRemainsPendingAcrossServiceRestart() async throws {
        for category in [BackupCategory.wallet, .usdt] {
            // Its own suite per category: a stopped service's jobs can still rewrite the statuses of the suite it used
            let defaults = try makeIsolatedDefaults("\(#function).\(category)")
            let unavailable = BackupService(defaults: defaults, backupData: { _ in
                throw PubkyError.Transport(reason: "pending reconciliation")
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
                throw PubkyError.ConcurrentUpdate(reason: "lock held")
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
        for category in [BackupCategory.wallet, .settings] {
            for failure in 0 ..< 3 {
                let defaults = try makeIsolatedDefaults()
                let gate = BackupDelayGate()
                let waiting = expectation(description: "Scheduled \(category) backup for failure \(failure)")
                var attempts = 0
                var uploads = 0
                let backupData: (BackupCategory) async throws -> Data = { _ in
                    attempts += 1
                    if failure == 0 {
                        throw PubkyServiceError.identityChanged
                    }
                    if failure == 1 {
                        throw OnchainSendAttemptError.unresolved
                    }
                    return Data("snapshot".utf8)
                }
                let upload: (String, Data) async throws -> Void = { _, _ in
                    uploads += 1
                    throw URLError(.notConnectedToInternet)
                }
                let delay: () async throws -> Void = {
                    guard await gate.isHeld else {
                        XCTFail("Unrelated failure scheduled another backup")
                        throw CancellationError()
                    }
                    await gate.wait(started: waiting)
                }
                let retry: (UInt64) async throws -> Void = { _ in
                    XCTFail("Unrelated failure scheduled a temporary failure retry")
                    throw CancellationError()
                }
                let service = BackupService(
                    defaults: defaults, backupData: backupData, uploadBackup: upload,
                    waitForBackupDelay: delay, waitForTemporaryFailureDelay: retry
                )
                service.markBackupRequired(category: category)

                await fulfillment(of: [waiting], timeout: 8)
                let job = await service.scheduledBackupTask(for: category)
                XCTAssertNotNil(job)
                await gate.release()
                await job?.value
                let followup = await service.scheduledBackupTask(for: category)
                XCTAssertNil(followup)
                XCTAssertEqual(attempts, 1)
                XCTAssertEqual(uploads, failure == 2 ? 1 : 0)
                XCTAssertTrue(service.getBackupStatus(category: category).isRequired)
                XCTAssertFalse(service.getBackupStatus(category: category).running)
                service.setWiping(true)
                await service.stopObservingBackups()
            }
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
            let held = expectation(description: "Failed metadata job still occupies its slot")
            // The wallet's own scheduled attempt ends before the server recovers, so it can't take the recovery's place.
            let walletFailed = expectation(description: "Scheduled wallet attempt failed")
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
                    throw PubkyError.ConcurrentUpdate(reason: "held lease")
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
        let defaults = try makeLegacyMetadataBackupDefaults()
        let remote = LegacyMetadataBackupServer()
        let service = makeLegacyMetadataBackupService(defaults: defaults, remote: remote)
        let payload = try JSONDecoder().decode(MetadataBackupV1.self, from: LegacyMetadataBackupServer.legacyMetadata)

        try await service.restoreAppCacheData(payload.cache)
        let required = service.getBackupStatus(category: .wallet)
        XCTAssertTrue(required.isRequired)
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
        // Generous, as a loaded runner can take seconds to get there. Only a hang should fail here.
        await fulfillment(of: [uploadStarted], timeout: 30)
        let payload = try JSONDecoder().decode(MetadataBackupV1.self, from: LegacyMetadataBackupServer.legacyMetadata)
        let restore = Task {
            try await service.restoreAppCacheData(payload.cache)
            importFinished.fulfill()
        }

        await fulfillment(of: [importFinished], timeout: 0.1)
        XCTAssertFalse(service.getBackupStatus(category: .wallet).isRequired)
        releaseUpload.finish()
        _ = await pendingMetadata.value
        try await restore.value
        XCTAssertTrue(requirementAfterUpload)
        XCTAssertTrue(service.getBackupStatus(category: .wallet).isRequired)
        service.setRestoring(false)
        service.setWiping(true)
        await service.stopObservingBackups()
    }

    func testStopAndCacheRestoreDrainCancelledMetadataUpload() async throws {
        snapshotAppDefaultsDomain()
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
        XCTAssertFalse(service.getBackupStatus(category: .wallet).isRequired)
        await remote.releaseMetadataUpload()
        _ = await pendingMetadata.value
        await stop.value
        try await restore.value
        XCTAssertTrue(metadataFinished)
        XCTAssertTrue(requirementAfterUpload)
        XCTAssertTrue(service.getBackupStatus(category: .wallet).isRequired)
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

private actor Uploads {
    private(set) var keys: [String] = []
    private(set) var all: [Data] = []

    func add(_ key: String, _ data: Data) {
        keys.append(key)
        all.append(data)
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

final class LegacyPaykitWalletBackupTests: XCTestCase {
    private let wallet = OnchainSendAttemptBackup.Wallet(
        kind: "software", network: "regtest", binding: String(repeating: "12", count: 32), sourceIndex: "0"
    )

    /// A wallet backup as 3.2.0 wrote it, with every Paykit v0.1 field set and an unresolved ordinary send.
    private let masterBackup = Data(#"""
    {"version":1,"createdAt":1,"transfers":[],
     "privatePaykitHighestReservedReceiveIndexByAddressType":{"nativeSegwit":7},
     "paykitSdkBackupState":"{\"sdkState\":\"opaque\",\"consumedPrivatePaymentListVersions\":{}}",
     "publicPaykitLegacyAddresses":["bcrt1qlegacy"],
     "paykitPaymentState":{
       "subscriptions":{"payer":{"acceptances":[{"id":{"paymentRequestId":"s","counterparty":"c"},"acceptedAt":"2025-01-01T00:00:00.123Z"}],
                                 "presentedProposalIds":[]}},
       "pendingProofs":[{"identity":"payer","requestId":{"paymentRequestId":"older","counterparty":"c"},"paymentAppId":"bitkit",
                         "paymentEndpointIdentifier":"btc-lightning-bolt11","kind":"bitcoin-bolt11-preimage","paymentStarted":true,
                         "paymentIdentifier":"hash","onchainMatchingTransactionIdsBeforeAttempt":[]}],
       "usdt":{"attempts":[],"receipts":[{"wallet":"42161:wallet","identity":"payer","requestId":{"paymentRequestId":"u","counterparty":"c"},
                                          "paymentId":"older","proofEventId":"e","verified":true,"transferId":"t",
                                          "amountAtomic":18446744073709551615,"receivedAtMillis":1790000000000,"underpaid":false,
                                          "afterExpiry":false,"beforeRequest":false}]},
       "acceptedOneTimeRequests":{"payer":[{"paymentRequestId":"r","counterparty":"c","billingPeriodStartsAt":null}]},
       "allowances":{"payer":{"groups":[],"journal":[],"presentedProposalIds":["p"],"unannouncedOfferIds":[],"notifiedRequestIds":[],
                              "lastTrustedTime":null,"ledgerRevisionFloor":null,"automaticSpends":[],"endedAllowanceIds":[]}},
       "sentReceipts":{"payer":["receipt"]},
       "activeOnchainAttempt":{
         "version":1,
         "wallet":{"kind":"software","network":"regtest","binding":"1212121212121212121212121212121212121212121212121212121212121212",
                   "sourceIndex":"0"},
         "attemptId":"6f1c2b5e-0d9a-4f3e-8b7a-2c1d0e9f8a7b","address":"bcrt1qoriginal","amountSats":"1000","isMaxAmount":false,
         "status":"unknown","txid":"abababababababababababababababababababababababababababababababab",
         "originalInputs":[{"txid":"cdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcd","vout":"0"}],
         "candidateTxids":["abababababababababababababababababababababababababababababababab"],"feeRateSatsPerVByte":"1",
         "candidateMiningFees":{"abababababababababababababababababababababababababababababababab":"100"},
         "followup":{"feeSats":"100","tags":[],"createdAtMillis":"123456"}
       }
     }}
    """#.utf8)

    func testRestoredPaykitFieldsGoBackUpUnchangedWithTheLiveOnchainAttempt() async throws {
        let payload = try JSONDecoder().decode(WalletBackupV1.self, from: masterBackup)
        let storage = MemoryLegacyStorage()
        // Restore: the attempt goes to the journal, the v0.1 fields to the device.
        let attempts = OnchainSendAttemptService(store: MemoryAttemptStore())
        try await attempts.restoreBackup(XCTUnwrap(payload.paykitPaymentState?.activeOnchainAttempt).restored(wallet: wallet))
        try LegacyPaykitWalletBackup(payload).save(to: storage.storage)

        // Backup: the kept fields and a fresh snapshot of the attempt.
        let retained = try await LegacyPaykitWalletBackup.retained(storage: storage.storage) {
            XCTFail("A restored wallet never reads its remote backup again")
            return nil
        }
        let attempt = try await attempts.backupSnapshot(wallet: wallet)
        let rewritten = try JSONEncoder().encode(WalletBackupV1(
            version: 1, createdAt: 2, transfers: [], watchOnlyAccounts: nil, watchOnlyAccountAllocationState: nil,
            privatePaykitHighestReservedReceiveIndexByAddressType: payload.privatePaykitHighestReservedReceiveIndexByAddressType,
            paykitSdkBackupState: retained.paykitSdkBackupState,
            paykitPaymentState: retained.paymentState(activeOnchainAttempt: attempt),
            publicPaykitLegacyAddresses: payload.publicPaykitLegacyAddresses
        ))

        let before = try JSONDecoder().decode([String: JSONValue].self, from: masterBackup)
        let after = try JSONDecoder().decode([String: JSONValue].self, from: rewritten)
        for key in ["paykitPaymentState", "paykitSdkBackupState", "privatePaykitHighestReservedReceiveIndexByAddressType",
                    "publicPaykitLegacyAddresses"]
        {
            XCTAssertEqual(after[key], before[key], key)
        }
        let readByThreeTwo = try JSONDecoder().decode(ThreeTwoWalletBackup.self, from: rewritten).paykitPaymentState
        XCTAssertEqual(readByThreeTwo, try JSONDecoder().decode(ThreeTwoWalletBackup.self, from: masterBackup).paykitPaymentState)
        XCTAssertEqual(readByThreeTwo.pendingProofs.map(\.requestId.paymentRequestId), ["older"])
        XCTAssertEqual(readByThreeTwo.activeOnchainAttempt?.amountSats, "1000")
    }

    func testAnUpdatedWalletTakesThePaykitFieldsFromItsRemoteBackupOnce() async throws {
        let storage = MemoryLegacyStorage()
        do {
            _ = try await LegacyPaykitWalletBackup.retained(storage: storage.storage) { throw URLError(.notConnectedToInternet) }
            XCTFail("An unread remote backup must defer the upload")
        } catch is URLError {}
        XCTAssertNil(storage.data, "Nothing is kept until the remote backup was read")

        var fetches = 0
        for _ in 0 ..< 2 {
            let retained = try await LegacyPaykitWalletBackup.retained(storage: storage.storage) {
                fetches += 1
                return self.masterBackup
            }
            let payload = try JSONDecoder().decode(WalletBackupV1.self, from: masterBackup)
            XCTAssertEqual(retained, LegacyPaykitWalletBackup(payload))
            XCTAssertNil(retained.paykitPaymentState?["activeOnchainAttempt"], "The attempt comes from the live journal")
        }
        XCTAssertEqual(fetches, 1)
    }

    private func recordedUsdtTransfers(_ storage: MemoryLegacyStorage, isRestorePending: Bool = false) throws -> Set<String> {
        try LegacyPaykitWalletBackup.recordedUsdtTransfers(storage: storage.storage, isRestorePending: { isRestorePending })
    }

    func testEveryUsdtTransfer32RecordedIsKnownBeforeAndAfterItsFieldsAreKept() async throws {
        let storage = MemoryLegacyStorage()
        func receipt(_ paymentId: String, _ fields: String) -> String {
            #"{"wallet":"w","identity":"payer","requestId":{"paymentRequestId":"\#(paymentId)","counterparty":"c"},"paymentId":"\#(paymentId)","#
                + #""proofEventId":"e","transferId":"t","amount":{"asset":"usdt","atomic":5},"receivedAt":1,\#(fields)}"#
        }
        let receipts = [
            receipt("42161:0xAA:0", #""verified":true,"underpaid":false,"afterExpiry":false,"beforeRequest":false"#),
            // As a restore left it.
            receipt("42161:0xbb:1", #""verified":false,"underpaid":false,"afterExpiry":false"#),
            receipt("short", #""verified":true,"underpaid":true,"afterExpiry":false"#),
            receipt("late", #""verified":true,"underpaid":false,"afterExpiry":true"#),
            receipt("early", #""verified":true,"underpaid":false,"afterExpiry":false,"beforeRequest":true"#),
            #"{"paymentId":"bare"}"#,
        ]
        let recorded: Set = ["42161:0xaa:0", "42161:0xbb:1", "short", "late", "early", "bare"]
        storage.usdtPayments = Data(#"{"attempts":[],"receipts":[\#(receipts.joined(separator: ","))]}"#.utf8)
        XCTAssertEqual(try recordedUsdtTransfers(storage), recorded, "The backup was never read")

        _ = try await LegacyPaykitWalletBackup.retained(storage: storage.storage) { self.masterBackup }

        XCTAssertEqual(try recordedUsdtTransfers(storage), recorded.union(["older"]))
    }

    func testNobodyKnowsWhichUsdtTransfersWereRecordedUntilTheRestoreIsFinished() throws {
        let storage = MemoryLegacyStorage()
        XCTAssertThrowsError(try recordedUsdtTransfers(storage, isRestorePending: true))
        XCTAssertEqual(try recordedUsdtTransfers(storage), [], "A new wallet, whose backup was never read")
    }

    func testUnreadableUsdtPaymentsOfV01AreNotReadAsNone() throws {
        let storage = MemoryLegacyStorage()
        for local in ["not json", #"{"receipts":[{"transferId":"t"}]}"#] {
            storage.usdtPayments = Data(local.utf8)
            XCTAssertThrowsError(try recordedUsdtTransfers(storage), local)
        }

        storage.data = Data(#"{"paykitPaymentState":{"usdt":null}}"#.utf8)
        XCTAssertEqual(try recordedUsdtTransfers(storage), [])

        storage.data = Data(#"{"paykitPaymentState":{"usdt":{"receipts":[{"transferId":"t"}]}}}"#.utf8)
        XCTAssertThrowsError(try recordedUsdtTransfers(storage))
    }

    func testTwoFirstReadsOfThePaykitFieldsKeepWhatWasAddedInBetween() async throws {
        let storage = MemoryLegacyStorage()
        let added: [String: JSONValue] = ["sentReceipts": .object(["payer": .array([.string("late")])])]

        let second = try await LegacyPaykitWalletBackup.retained(storage: storage.storage) {
            _ = try await LegacyPaykitWalletBackup.retained(storage: storage.storage) { nil }
            try LegacyPaykitWalletBackup.add(added, sending: nil, to: storage.storage)
            return nil
        }

        XCTAssertEqual(second.paykitPaymentState, added)
        XCTAssertEqual(try JSONDecoder().decode(LegacyPaykitWalletBackup.self, from: XCTUnwrap(storage.data)), second)
    }

    func testAWipeWhileThePaykitFieldsAreFirstReadKeepsNothing() async throws {
        let kept = MemoryLegacyStorage()
        var wipe = {}
        var storage = kept.storage
        storage.loadPaymentLists = {
            wipe()
            return nil
        }
        let service = try BackupService(
            defaults: makeIsolatedDefaults(), legacyPaykit: storage,
            walletRestoreGate: WalletBackupRestoreGate(load: { nil }, store: { _ in }, clear: {}), fetchBackup: { _ in self.masterBackup }
        )
        wipe = { service.setWiping(true) }

        do {
            _ = try await service.legacyPaykitWalletBackup()
            XCTFail("The wiped wallet's fields are given out")
        } catch is CancellationError {}

        XCTAssertNil(kept.data, "Nothing of a wiped wallet is kept for the next one")
    }

    /// The fixture's attempt as one paying a v0.1 request from `payer`.
    private func requestAttempt(payer: String, periodStartsAt: String? = nil) throws -> OnchainSendAttemptBackup {
        var attempt = try XCTUnwrap(
            JSONDecoder().decode([String: JSONValue].self, from: masterBackup)["paykitPaymentState"].flatMap {
                if case let .object(state) = $0, case let .object(attempt) = state["activeOnchainAttempt"] {
                    attempt
                } else {
                    nil
                }
            }
        )
        attempt["requestId"] = .object([
            "paymentRequestId": .string("r"), "counterparty": .string("c"),
            "billingPeriodStartsAt": periodStartsAt.map(JSONValue.string) ?? .null,
        ])
        attempt["payerIdentity"] = .string(payer)
        return try JSONDecoder().decode(OnchainSendAttemptBackup.self, from: JSONEncoder().encode(attempt))
    }

    /// A started on-chain proof as 3.2.0 stored it on the device.
    private func localProof(payer: String, address: String = "bcrt1qoriginal") -> [String: JSONValue] {
        [
            "identity": .string(payer), "requestId": .object(["paymentRequestId": .string("r"), "counterparty": .string("c")]),
            "paymentAppId": .string("bitkit"), "paymentEndpointIdentifier": .string("btc-regtest-p2wpkh"),
            "kind": .string("bitcoin-onchain-txid"), "paymentStarted": .bool(true), "onchainAddress": .string(address),
            "onchainAmountSats": .int(1000), "onchainLocalFollowupComplete": .bool(false),
        ]
    }

    /// What a wallet updated from 3.2.0 keeps: its remote backup's fields and the payments 3.2.0 stored on the device.
    private func retained(
        remote: Data?, proofs: [[String: JSONValue]] = [], usdtPayments: Data? = nil
    ) async throws -> LegacyPaykitWalletBackup {
        let storage = MemoryLegacyStorage()
        storage.proofs = try proofs.isEmpty ? nil : JSONEncoder().encode(["proofs": proofs])
        storage.usdtPayments = usdtPayments
        return try await LegacyPaykitWalletBackup.retained(storage: storage.storage) { remote }
    }

    private func readByThreeTwo(_ state: WalletBackupPaymentState?) throws -> ThreeTwoPaymentState {
        try JSONDecoder().decode(ThreeTwoPaymentState.self, from: JSONEncoder().encode(state))
    }

    func testALightningProofQueuedAfterTheLastBackupGoesUp() async throws {
        func lightningProof(_ requestId: String, proofData: String?) -> [String: JSONValue] {
            [
                "identity": .string("payer"), "requestId": .object(["paymentRequestId": .string(requestId), "counterparty": .string("c")]),
                "paymentAppId": .string("bitkit"), "paymentEndpointIdentifier": .string("btc-lightning-bolt11"),
                "kind": .string("bitcoin-bolt11-preimage"), "paymentStarted": .bool(true), "paymentIdentifier": .string("hash"),
                "proofData": proofData.map(JSONValue.string) ?? .null, "onchainLocalFollowupComplete": .bool(false),
            ]
        }
        let proofs = [lightningProof("older", proofData: "preimage-1"), lightningProof("queued", proofData: "preimage-2")]

        let updated = try await retained(remote: masterBackup, proofs: proofs)
        let state = try updated.paymentState(activeOnchainAttempt: nil)
        let read = try readByThreeTwo(state)
        XCTAssertEqual(read.pendingProofs.map(\.requestId.paymentRequestId), ["older", "queued"], "Each payment goes up once")
        XCTAssertEqual(read.pendingProofs.map(\.proofData), ["preimage-1", "preimage-2"], "The device's copy is the newer one")
        XCTAssertEqual(read.usdt?.receipts.map(\.paymentId), ["older"], "Records only the backup has stay")
        guard case let .array(backedUp) = state?.legacyPaykitState["pendingProofs"], case let .object(queued) = backedUp.last else {
            return XCTFail("The queued proof is not backed up")
        }
        XCTAssertNil(queued["onchainLocalFollowupComplete"], "Device-only fields stay on the device")

        let neverBackedUp = try await retained(remote: nil, proofs: proofs)
        XCTAssertEqual(try readByThreeTwo(neverBackedUp.paymentState(activeOnchainAttempt: nil)).pendingProofs.count, 2)
    }

    func testAUsdtReceiptAndPaymentRecordedAfterTheLastBackupGoUp() async throws {
        // As 3.2.0 encoded them: dates as seconds since 2001, amounts with their asset.
        let stored = Data(#"""
        {"attempts":[{"quoteId":"quote","wallet":"42161:wallet","identity":"payer","contact":"c",
                      "requestId":{"paymentRequestId":"paid","counterparty":"c","billingPeriodStartsAt":1},
                      "billingPeriod":{"startsAt":1,"endsAt":2,"startsAtTimestamp":"2026-12-01T00:00:00.5Z",
                                       "endsAtTimestamp":"2027-01-01T00:00:00Z"},
                      "proof":{"type":"erc20-transfer-eip712","chain_id":"42161","transaction_hash":"0x1","receipt_log_index":"0",
                               "signature":"0x2"},
                      "proofQueued":false,"paymentStarted":true}],
         "receipts":[{"wallet":"42161:wallet","identity":"payer",
                      "requestId":{"paymentRequestId":"received","counterparty":"c","billingPeriodStartsAt":0.5},
                      "paymentId":"newer","proofEventId":"event","verified":true,"transferId":"transfer",
                      "amount":{"asset":"usdt","atomic":5000000},"receivedAt":1.25,"underpaid":false,"afterExpiry":false,
                      "beforeRequest":false}]}
        """#.utf8)

        let updated = try await retained(remote: masterBackup, usdtPayments: stored)
        let usdt = try XCTUnwrap(readByThreeTwo(updated.paymentState(activeOnchainAttempt: nil)).usdt)

        XCTAssertEqual(usdt.receipts.map(\.paymentId), ["older", "newer"])
        let receipt = try XCTUnwrap(usdt.receipts.last)
        XCTAssertEqual(receipt.requestId.billingPeriodStartsAt, "2001-01-01T00:00:00.500Z")
        XCTAssertEqual(receipt.amountAtomic, 5_000_000)
        XCTAssertEqual(receipt.receivedAtMillis, 978_307_201_250)
        XCTAssertTrue(receipt.verified)
        let attempt = try XCTUnwrap(usdt.attempts.first)
        XCTAssertEqual(attempt.requestId?.billingPeriodStartsAt, "2026-12-01T00:00:00.5Z")
        XCTAssertEqual(attempt.billingPeriod?.endsAt, "2027-01-01T00:00:00Z")
        XCTAssertEqual(attempt.proof?.transaction_hash, "0x1")
    }

    /// The records of a device whose 3.2.1 never backed them up, as 3.2.1 stored them: dates as seconds since 2001, US dollar
    /// limits as numbers, and each accepted subscription's id followed by its time.
    private func neverUploadedStorage(journalStage: String = "succeeded") -> MemoryLegacyStorage {
        let storage = MemoryLegacyStorage()
        storage.subscriptions = Data(#"""
        {"subscriptionsByIdentity":{"payer":{
          "acceptedAt":[{"paymentRequestId":"new","counterparty":"c"},"2026-12-01T00:00:00.123456789Z",
                        {"paymentRequestId":"dated","counterparty":"c"},818000000.5],
          "presentedProposalIds":[{"paymentRequestId":"new","counterparty":"c"}],
          "dismissedPaymentIds":[{"paymentRequestId":"new","counterparty":"c","billingPeriodStartsAt":1}]}}}
        """#.utf8)
        storage.acceptedRequests = Data(#"{"idsByIdentity":{"payer":[{"paymentRequestId":"accepted","counterparty":"c"}]}}"#.utf8)
        storage.allowances = Data(#"""
        {"payer":{
          "groups":[{"id":"g","counterparty":"c","limits":{"perPaymentUsd":5,"monthlyUsd":12.35,"perPaymentSats":5000,"monthlySats":12000},
                     "allowanceIds":["a2"],"createdAt":818000000.25}],
          "journal":[{"attemptId":"j","isAutomatic":true,"requestId":{"paymentRequestId":"paid","counterparty":"c"},"allowanceId":"a2",
                      "amountSats":700,"paymentEndpointIdentifier":"btc-lightning-bolt11","paymentHash":"hash","stage":"\#(journalStage)",
                      "createdAt":818000001}],
          "presentedProposalIds":["p2"],"unannouncedOfferIds":[],"notifiedRequestIds":["n"],"lastTrustedTime":818000002,
          "ledgerRevisionFloor":9,"endedAllowanceIds":["c:ended"],
          "automaticSpends":[{"attemptId":"j","counterparty":"c","allowanceId":"a2","amountSats":700,"admittedAt":818000001}]}}
        """#.utf8)
        storage.sentReceipts = ["payer": ["sentReceiptIds": ["receipt", "receipt-2"]], "other": ["sentReceiptIds": [String]()]]
        return storage
    }

    func testRecordsThreeTwoNeverUploadedGoUpWithTheFirstBackup() async throws {
        let updated = try await LegacyPaykitWalletBackup.retained(storage: neverUploadedStorage().storage) { self.masterBackup }
        let state = try updated.paymentState(activeOnchainAttempt: nil)

        let read = try readByThreeTwo(state)
        let subscription = try XCTUnwrap(read.subscriptions["payer"])
        XCTAssertEqual(subscription.acceptances.map(\.id.paymentRequestId), ["s", "new", "dated"])
        XCTAssertEqual(subscription.acceptances.map(\.acceptedAt), [
            "2025-01-01T00:00:00.123Z", "2026-12-01T00:00:00.123456789Z", "2026-12-03T14:13:20.500Z",
        ])
        XCTAssertEqual(subscription.presentedProposalIds.map(\.paymentRequestId), ["new"])
        XCTAssertEqual(read.acceptedOneTimeRequests?["payer"]?.map(\.paymentRequestId), ["r", "accepted"])
        XCTAssertEqual(read.sentReceipts, ["payer": ["receipt", "receipt-2"]])

        let allowances = try XCTUnwrap(read.allowances?["payer"])
        XCTAssertEqual(allowances.groups, [.init(
            id: "g", counterparty: "c",
            limits: .init(perPaymentUsd: "5", monthlyUsd: "12.35", perPaymentSats: 5000, monthlySats: 12000),
            allowanceIds: ["a2"], createdAt: "2026-12-03T14:13:20.250Z"
        )])
        XCTAssertEqual(allowances.journal, [.init(
            attemptId: "j", isAutomatic: true, requestId: .init(paymentRequestId: "paid", counterparty: "c", billingPeriodStartsAt: nil),
            allowanceId: "a2", amountSats: 700, paymentEndpointIdentifier: "btc-lightning-bolt11", paymentHash: "hash",
            stage: "succeeded", createdAt: "2026-12-03T14:13:21.000Z"
        )])
        XCTAssertEqual(allowances.automaticSpends, [
            .init(attemptId: "j", counterparty: "c", allowanceId: "a2", amountSats: 700, admittedAt: "2026-12-03T14:13:21.000Z"),
        ])
        XCTAssertEqual(allowances.presentedProposalIds, ["p", "p2"])
        XCTAssertEqual(allowances.notifiedRequestIds, ["n"])
        XCTAssertEqual(allowances.endedAllowanceIds, ["c:ended"])
        XCTAssertEqual(allowances.ledgerRevisionFloor, 9)
        XCTAssertEqual(allowances.lastTrustedTime, "2026-12-03T14:13:22.000Z")
        XCTAssertEqual(read.pendingProofs.map(\.requestId.paymentRequestId), ["older"], "Records only the backup has stay")
    }

    func testAWalletThatNeverBackedUpItsRecordsWritesThemAll() async throws {
        let updated = try await LegacyPaykitWalletBackup.retained(storage: neverUploadedStorage().storage) { nil }

        let read = try readByThreeTwo(updated.paymentState(activeOnchainAttempt: nil))
        XCTAssertEqual(read.subscriptions["payer"]?.acceptances.map(\.id.paymentRequestId), ["new", "dated"])
        XCTAssertEqual(read.acceptedOneTimeRequests?["payer"]?.map(\.paymentRequestId), ["accepted"])
        XCTAssertEqual(read.allowances?["payer"]?.journal.map(\.attemptId), ["j"])
        XCTAssertEqual(read.sentReceipts, ["payer": ["receipt", "receipt-2"]])
    }

    func testUnreadableAllowanceRecordsStayOutOfTheBackupWithoutHoldingItUp() async throws {
        let storage = neverUploadedStorage()
        storage.allowances = Data("[]".utf8)

        let updated = try await LegacyPaykitWalletBackup.retained(storage: storage.storage) { nil }

        let read = try readByThreeTwo(updated.paymentState(activeOnchainAttempt: nil))
        XCTAssertNil(read.allowances)
        XCTAssertEqual(read.sentReceipts, ["payer": ["receipt", "receipt-2"]])
    }

    func testAllowanceRecordsTheKeychainCantReadNowDeferTheUpload() async throws {
        let storage = neverUploadedStorage()
        var locked = storage.storage
        locked.loadAllowances = { throw CocoaError(.fileReadNoPermission) }

        do {
            _ = try await LegacyPaykitWalletBackup.retained(storage: locked) { nil }
            XCTFail("The upload has to wait")
        } catch {
            XCTAssertNil(storage.data)
        }
    }

    func testARequestPaymentNewerThanTheBackupGoesUpWithItsLocalProofAsThreeTwoRestoresIt() async throws {
        let payer = try PubkyProfileManager.publicKeyFromSecretKey(String(repeating: "01", count: 32))

        let updated = try await retained(remote: masterBackup, proofs: [localProof(payer: payer)])
        let read = try readByThreeTwo(updated.paymentState(activeOnchainAttempt: requestAttempt(payer: payer)))

        XCTAssertEqual(read.pendingProofs.map(\.requestId.paymentRequestId), ["older", "r"], "The older remote proof stays")
        XCTAssertTrue(try read.restoresItsAttempt())
    }

    func testAStartedOnchainProofGoesUpOnlyWithItsAttempt() async throws {
        let payer = try PubkyProfileManager.publicKeyFromSecretKey(String(repeating: "01", count: 32))
        func proof(_ requestId: String, _ fields: [String: JSONValue] = [:]) -> [String: JSONValue] {
            localProof(payer: payer).merging(fields) { $1 }
                .merging(["requestId": .object(["paymentRequestId": .string(requestId), "counterparty": .string("c")])]) { $1 }
        }
        let storage = MemoryLegacyStorage()
        storage.proofs = try JSONEncoder().encode(["proofs": [
            proof("r"), proof("accepted", ["onchainAcceptanceVerified": .bool(true)]), proof("hardware", ["onchainWalletId": .string("trezor")]),
            proof("unstarted", ["paymentStarted": .bool(false)]),
        ]])
        let updated = try await LegacyPaykitWalletBackup.retained(storage: storage.storage) { self.masterBackup }
        let others = ["older", "accepted", "hardware", "unstarted"]

        let during = try readByThreeTwo(updated.paymentState(activeOnchainAttempt: requestAttempt(payer: payer)))
        XCTAssertEqual(Set(during.pendingProofs.map(\.requestId.paymentRequestId)), Set(others + ["r"]))
        XCTAssertTrue(try during.restoresItsAttempt())
        XCTAssertTrue(try during.canBackUpAgain())

        // The send was released, or an ordinary one took the attempt's place.
        let ordinary = try XCTUnwrap(JSONDecoder().decode(WalletBackupV1.self, from: masterBackup).paykitPaymentState?.activeOnchainAttempt)
        for attempt in [nil, ordinary] {
            let afterwards = try readByThreeTwo(updated.paymentState(activeOnchainAttempt: attempt))
            XCTAssertEqual(afterwards.pendingProofs.map(\.requestId.paymentRequestId), others)
            XCTAssertTrue(try afterwards.canBackUpAgain(), "3.2.1 would never back up this wallet again")
        }
        let kept = try await LegacyPaykitWalletBackup.retained(storage: storage.storage) { nil }
        XCTAssertEqual(kept.paykitPaymentState?["pendingProofs"]?.array?.count, 5, "The phone's own store keeps the proof")
    }

    /// The fixture as 3.2 uploads it while it pays a request: with the payer's started proof.
    private func backupPaying(payer: String) throws -> Data {
        var backup = try JSONDecoder().decode([String: JSONValue].self, from: masterBackup)
        var state = try XCTUnwrap(backup["paykitPaymentState"]?.object)
        state["pendingProofs"] = try .array(XCTUnwrap(state["pendingProofs"]?.array) + [.object(localProof(payer: payer))])
        backup["paykitPaymentState"] = .object(state)
        return try JSONEncoder().encode(backup)
    }

    func testAnAcceptedRequestSendStaysPaidForThreeTwo() async throws {
        try await finishAcceptedRequestSend(isTaken: true)
    }

    /// After an update the send can finish before the first upload takes what 3.2 kept.
    func testARequestSendAcceptedBeforeTheFirstBackupStaysPaidForThreeTwo() async throws {
        try await finishAcceptedRequestSend(isTaken: false)
    }

    private func finishAcceptedRequestSend(isTaken: Bool) async throws {
        let payer = try PubkyProfileManager.publicKeyFromSecretKey(String(repeating: "01", count: 32))
        var accepted = try requestAttempt(payer: payer).restored(wallet: wallet)
        accepted.status = .accepted
        let remote = try backupPaying(payer: payer)
        let storage = MemoryLegacyStorage()
        storage.proofs = try JSONEncoder().encode(["proofs": [localProof(payer: payer)]])
        if isTaken {
            _ = try await LegacyPaykitWalletBackup.retained(storage: storage.storage) { remote }
        }
        let attempts = OnchainSendAttemptService(store: MemoryAttemptStore(), legacyPaykit: storage.storage)
        try await attempts.restoreBackup(accepted)

        try await attempts.acknowledgeLocalFollowup(txid: XCTUnwrap(accepted.txid))

        let kept = try await LegacyPaykitWalletBackup.retained(storage: storage.storage) { remote }
        let read = try await readByThreeTwo(kept.paymentState(activeOnchainAttempt: attempts.backupSnapshot(wallet: wallet)))
        XCTAssertNil(read.activeOnchainAttempt)
        XCTAssertEqual(read.requestIdsPaidOnchain(by: payer), ["r"], "3.2.1 would offer the paid request again")
        XCTAssertTrue(try read.canBackUpAgain())

        // An app that ends before the send is completed uploads both.
        let both = try readByThreeTwo(kept.paymentState(activeOnchainAttempt: OnchainSendAttemptBackup(accepted, wallet: wallet)))
        XCTAssertTrue(try both.restoresItsAttempt())
    }

    func testAProofSettledDuringTheFirstBackupStaysSettled() async throws {
        let payer = try PubkyProfileManager.publicKeyFromSecretKey(String(repeating: "01", count: 32))
        var accepted = try requestAttempt(payer: payer).restored(wallet: wallet)
        accepted.status = .accepted
        let (settling, remote) = try (accepted, backupPaying(payer: payer))
        let memory = MemoryLegacyStorage()
        memory.proofs = try JSONEncoder().encode(["proofs": [localProof(payer: payer)]])
        let settled = expectation(description: "settled")
        var storage = memory.storage
        storage.loadProofs = {
            let read = memory.proofs
            // The send finishes right after the upload has read the proof as started. It has to wait for the upload to save.
            let finished = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
                try? LegacyPaykitWalletBackup.settleProof(of: settling, in: memory.storage)
                finished.signal()
                settled.fulfill()
            }
            _ = finished.wait(timeout: .now() + 0.3)
            return read
        }

        _ = try await LegacyPaykitWalletBackup.retained(storage: storage) { remote }
        await fulfillment(of: [settled], timeout: 5)

        let kept = try await LegacyPaykitWalletBackup.retained(storage: memory.storage) { nil }
        XCTAssertEqual(try readByThreeTwo(kept.paymentState(activeOnchainAttempt: nil)).requestIdsPaidOnchain(by: payer), ["r"])
    }

    func testASendThatFinishesWhileTheWalletIsBackedUpGoesUpAsPaid() async throws {
        let payer = try PubkyProfileManager.publicKeyFromSecretKey(String(repeating: "01", count: 32))
        var accepted = try requestAttempt(payer: payer).restored(wallet: wallet)
        accepted.status = .accepted
        let memory = MemoryLegacyStorage()
        memory.proofs = try JSONEncoder().encode(["proofs": [localProof(payer: payer)]])
        let attempts = OnchainSendAttemptService(store: MemoryAttemptStore(), legacyPaykit: memory.storage)
        try await attempts.restoreBackup(accepted)
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var uploaded: Data?
        let (wallet, txid, remote) = try (wallet, XCTUnwrap(accepted.txid), backupPaying(payer: payer))
        let service = BackupService(
            defaults: defaults,
            legacyPaykit: memory.storage,
            onchainAttempts: attempts,
            attemptWallet: {
                // The upload has begun when the send finishes, and hasn't read the send yet.
                try await attempts.acknowledgeLocalFollowup(txid: txid)
                return wallet
            },
            uploadBackup: { _, data in uploaded = data },
            walletRestoreGate: WalletBackupRestoreGate(load: { nil }, store: { _ in }, clear: {}),
            fetchBackup: { _ in remote }
        )
        let usdtWallet = await UsdtWalletManager(
            storageDirectory: FileManager.default.temporaryDirectory.appendingPathComponent(suite), rpcUrl: nil, bundlerUrl: nil,
            loadCredentials: { throw CancellationError() }
        )
        await MainActor.run { service.usdtWallet = usdtWallet }

        try await service.persistWalletBackup()

        let read = try readByThreeTwo(JSONDecoder().decode(WalletBackupV1.self, from: XCTUnwrap(uploaded)).paykitPaymentState)
        XCTAssertNil(read.activeOnchainAttempt)
        XCTAssertEqual(read.requestIdsPaidOnchain(by: payer), ["r"], "3.2.1 would offer the paid request again")
    }

    func testARequestAnotherPhonePaidCountsAsPaidOnceThisPhoneHasNoSendForItUnderWay() async throws {
        let payer = try PubkyProfileManager.publicKeyFromSecretKey(String(repeating: "01", count: 32))
        for isTaken in [true, false] {
            let kept = try await proofsOfARequestAnotherPhonePaid(payer: payer, isTaken: isTaken, sending: nil)
            XCTAssertEqual(try readByThreeTwo(kept.paymentState(activeOnchainAttempt: nil)).requestIdsPaidOnchain(by: payer), ["r"])
        }
    }

    func testTheProofOfThisPhonesSendUnderWayStaysBesideAnotherPhonesPaidOne() async throws {
        let payer = try PubkyProfileManager.publicKeyFromSecretKey(String(repeating: "01", count: 32))
        let sending = try requestAttempt(payer: payer)
        for isTaken in [true, false] {
            let kept = try await proofsOfARequestAnotherPhonePaid(payer: payer, isTaken: isTaken, sending: sending.restored(wallet: wallet))
            let read = try readByThreeTwo(kept.paymentState(activeOnchainAttempt: sending))
            XCTAssertEqual(read.requestIdsPaidOnchain(by: payer), [])
            XCTAssertTrue(try read.restoresItsAttempt())
        }
    }

    /// Another phone's paid proof can take the place of this phone's between the send's release and the drop of its proof.
    func testReleasingASendKeepsAPaidProofOfItsRequest() throws {
        let payer = try PubkyProfileManager.publicKeyFromSecretKey(String(repeating: "01", count: 32))
        let released = try requestAttempt(payer: payer).restored(wallet: wallet)
        for isTaken in [true, false] {
            let storage = MemoryLegacyStorage()
            let proofs = [paidProof(payer: payer)]
            if isTaken {
                try LegacyPaykitWalletBackup(paykitSdkBackupState: nil, paykitPaymentState: ["pendingProofs": .array(proofs.map(JSONValue.object))])
                    .save(to: storage.storage)
            } else {
                storage.proofs = try JSONEncoder().encode(["proofs": proofs])
            }

            try LegacyPaykitWalletBackup.retireProof(of: released, in: storage.storage)

            if isTaken {
                let kept = try JSONDecoder().decode(LegacyPaykitWalletBackup.self, from: XCTUnwrap(storage.data))
                XCTAssertEqual(kept.paykitPaymentState?["pendingProofs"]?.array, proofs.map(JSONValue.object))
            } else {
                XCTAssertEqual(try JSONDecoder().decode([String: [[String: JSONValue]]].self, from: XCTUnwrap(storage.proofs)), ["proofs": proofs])
            }
        }
    }

    /// An app that ends right after the send settled its proof still counts the send as under way.
    func testAProofAlreadySettledGivesWayToTheSameOneHandedOver() throws {
        let payer = try PubkyProfileManager.publicKeyFromSecretKey(String(repeating: "01", count: 32))
        let sending = try requestAttempt(payer: payer).restored(wallet: wallet)
        let settled = paidProof(payer: payer)
        let handedOver = settled.merging(["proofQueued": .bool(true)]) { $1 }

        let merged = LegacyPaykitWalletBackup.merged(
            ["pendingProofs": .array([.object(settled)])], with: ["pendingProofs": .array([.object(handedOver)])], sending: sending
        )

        XCTAssertEqual(merged["pendingProofs"], .array([.object(handedOver)]))
    }

    /// The proof of the request `localProof` names, as a phone on 3.2 has it once it paid.
    private func paidProof(payer: String) -> [String: JSONValue] {
        let txid = JSONValue.string(String(repeating: "12", count: 32))
        return localProof(payer: payer).merging([
            "paymentIdentifier": txid, "proofData": txid, "onchainAcceptanceVerified": .bool(true),
            "onchainMatchingTransactionIdsBeforeAttempt": .array([]),
        ]) { $1 }
    }

    /// What this phone keeps with its own started proof of a request, once it finds the paid one of another phone in an
    /// upload: its first, or a later one after the fields were taken.
    private func proofsOfARequestAnotherPhonePaid(
        payer: String, isTaken: Bool, sending: OnchainSendAttempt?
    ) async throws -> LegacyPaykitWalletBackup {
        let started = localProof(payer: payer)
        let theirs: [String: JSONValue] = ["pendingProofs": .array([.object(paidProof(payer: payer))])]
        let storage = MemoryLegacyStorage()
        storage.proofs = try JSONEncoder().encode(["proofs": [started]])
        let remote = try JSONEncoder().encode(["paykitPaymentState": theirs])
        if isTaken {
            _ = try await LegacyPaykitWalletBackup.retained(storage: storage.storage) { nil }
            var additions = BackupMerge.WalletAdditions()
            additions.legacyPaykitState = theirs
            let attempts = OnchainSendAttemptService(store: MemoryAttemptStore(), legacyPaykit: storage.storage)
            try await attempts.restoreBackup(sending)
            try await BackupService.applyMergedWallet(additions, attempts: attempts, legacyPaykit: storage.storage)
        }
        return try await LegacyPaykitWalletBackup.retained(storage: storage.storage, sending: sending) { remote }
    }

    /// The merge at app start and the first upload can both be reading the remote copy when the send finishes.
    func testAProofSettledBetweenTwoFirstReadsStaysSettled() async throws {
        let payer = try PubkyProfileManager.publicKeyFromSecretKey(String(repeating: "01", count: 32))
        var accepted = try requestAttempt(payer: payer).restored(wallet: wallet)
        accepted.status = .accepted
        let (settling, remote) = try (accepted, backupPaying(payer: payer))
        let memory = MemoryLegacyStorage()
        memory.proofs = try JSONEncoder().encode(["proofs": [localProof(payer: payer)]])

        let second = try await LegacyPaykitWalletBackup.retained(storage: memory.storage) {
            _ = try await LegacyPaykitWalletBackup.retained(storage: memory.storage) { remote }
            try LegacyPaykitWalletBackup.settleProof(of: settling, in: memory.storage)
            return remote
        }

        let kept = try await LegacyPaykitWalletBackup.retained(storage: memory.storage) { nil }
        for backup in [second, kept] {
            XCTAssertEqual(
                try readByThreeTwo(backup.paymentState(activeOnchainAttempt: nil)).requestIdsPaidOnchain(by: payer), ["r"],
                "3.2.1 would offer the paid request again"
            )
        }
    }

    func testAReleasedRequestSendLeavesNoProofInTheBackupOrOnThePhone() async throws {
        let payer = try PubkyProfileManager.publicKeyFromSecretKey(String(repeating: "01", count: 32))
        let storage = MemoryLegacyStorage()
        let period = "2026-12-01T00:00:00.123456789Z"
        var periodic = localProof(payer: payer)
        periodic["billingPeriod"] = .object(["startsAtTimestamp": .string(period), "endsAtTimestamp": .string("2027-01-01T00:00:00Z")])
        storage.proofs = try JSONEncoder().encode(["proofs": [periodic, localProof(payer: payer)]])
        _ = try await LegacyPaykitWalletBackup.retained(storage: storage.storage) { self.masterBackup }
        let interrupted = try requestAttempt(payer: payer, periodStartsAt: period).restored(wallet: wallet)
        let attempts = OnchainSendAttemptService(store: MemoryAttemptStore())
        try await attempts.restoreBackup(interrupted)

        try await OnchainFundingReleaseService(attemptService: attempts, legacyPaykit: storage.storage).abandonUnbroadcastOnchainPayment(
            context: OnchainSendPendingContext(attemptId: interrupted.id, walletId: interrupted.walletId, txid: interrupted.txid),
            wallet: SpentElsewhereWallet()
        ) { _ in XCTFail("The coins are spent already") }

        let kept = try await LegacyPaykitWalletBackup.retained(storage: storage.storage) { nil }
        XCTAssertEqual(kept.paykitPaymentState?["pendingProofs"]?.array?.count, 2, "Only the released period's proof goes")
        let read = try await readByThreeTwo(kept.paymentState(activeOnchainAttempt: attempts.backupSnapshot(wallet: wallet)))
        XCTAssertNil(read.activeOnchainAttempt)
        XCTAssertEqual(read.pendingProofs.map(\.requestId.paymentRequestId), ["older"])
        XCTAssertTrue(try read.canBackUpAgain())
    }

    func testAReleaseBeforeTheFirstBackupDropsTheProofThreeTwoKept() throws {
        let payer = try PubkyProfileManager.publicKeyFromSecretKey(String(repeating: "01", count: 32))
        let storage = MemoryLegacyStorage()
        storage.proofs = try JSONEncoder().encode(["proofs": [localProof(payer: payer), localProof(payer: payer, address: "bcrt1qother")]])

        try LegacyPaykitWalletBackup.retireProof(of: requestAttempt(payer: payer).restored(wallet: wallet), in: storage.storage)

        let left = try JSONDecoder().decode([String: [[String: JSONValue]]].self, from: XCTUnwrap(storage.proofs))
        XCTAssertEqual(left["proofs"]?.map { $0["onchainAddress"] }, [.string("bcrt1qother")])
    }

    /// Neither a failed save nor a lost value may come from a send with nothing to change here.
    func testASendWithoutAProofHereLeavesTheKeptFieldsAsTheyAre() throws {
        let payer = try PubkyProfileManager.publicKeyFromSecretKey(String(repeating: "01", count: 32))
        var accepted = try requestAttempt(payer: payer).restored(wallet: wallet)
        accepted.status = .accepted
        for proofs in [JSONValue.string("no list"), .array([.object(localProof(payer: payer, address: "bcrt1qother"))])] {
            for isTaken in [true, false] {
                let memory = MemoryLegacyStorage()
                if isTaken {
                    try LegacyPaykitWalletBackup(paykitSdkBackupState: nil, paykitPaymentState: ["pendingProofs": proofs]).save(to: memory.storage)
                } else {
                    memory.proofs = try JSONEncoder().encode(["proofs": proofs])
                }
                let before = (memory.data, memory.proofs)
                var locked = memory.storage
                locked.save = { memory.data = $0; throw CocoaError(.fileWriteNoPermission) }
                locked.saveProofs = { memory.proofs = $0; throw CocoaError(.fileWriteNoPermission) }

                XCTAssertNoThrow(try LegacyPaykitWalletBackup.settleProof(of: accepted, in: locked))
                XCTAssertNoThrow(try LegacyPaykitWalletBackup.retireProof(of: accepted, in: locked))

                XCTAssertEqual(memory.data, before.0)
                XCTAssertEqual(memory.proofs, before.1)
            }
        }
    }

    func testAPeriodicRequestPaymentGoesUpWithItsPeriodAsThreeTwoRestoresIt() async throws {
        let payer = try PubkyProfileManager.publicKeyFromSecretKey(String(repeating: "01", count: 32))
        let (startsAt, endsAt) = ("2026-12-01T00:00:00Z", "2027-01-01T00:00:00Z")
        func periodic(_ start: String) -> [String: JSONValue] {
            var proof = localProof(payer: payer)
            // As 3.2.0 encoded it: dates as numbers, the exact timestamps beside them.
            proof["requestId"] = .object(["paymentRequestId": .string("r"), "counterparty": .string("c"), "billingPeriodStartsAt": .int(1)])
            proof["billingPeriod"] = .object([
                "startsAt": .int(1), "endsAt": .int(2), "startsAtTimestamp": .string(start), "endsAtTimestamp": .string(endsAt),
            ])
            return proof
        }
        let attempt = try requestAttempt(payer: payer, periodStartsAt: startsAt)

        let updated = try await retained(remote: masterBackup, proofs: [periodic("2026-11-01T00:00:00Z"), periodic(startsAt)])
        let read = try readByThreeTwo(updated.paymentState(activeOnchainAttempt: attempt))
        XCTAssertEqual(read.pendingProofs.map(\.billingPeriod?.startsAt), [nil, startsAt], "Another period's proof has no attempt left")
        XCTAssertEqual(read.pendingProofs.last?.billingPeriod?.endsAt, endsAt)
        XCTAssertTrue(try read.restoresItsAttempt())

        let respelled = try await retained(remote: masterBackup, proofs: [periodic("2026-12-01T00:00:00.000Z")])
        XCTAssertNoThrow(try respelled.paymentState(activeOnchainAttempt: attempt), "The same instant spelled otherwise matches")

        let unperiodic = try await retained(remote: masterBackup, proofs: [localProof(payer: payer)])
        XCTAssertThrowsError(try unperiodic.paymentState(activeOnchainAttempt: attempt), "A proof for no period doesn't pay this one")

        var periodWithoutTimestamps = localProof(payer: payer)
        periodWithoutTimestamps["requestId"] = .object([
            "paymentRequestId": .string("r"), "counterparty": .string("c"), "billingPeriodStartsAt": .int(1),
        ])
        let periodicOnly = try await retained(remote: masterBackup, proofs: [periodWithoutTimestamps])
        XCTAssertThrowsError(
            try periodicOnly.paymentState(activeOnchainAttempt: requestAttempt(payer: payer)),
            "A periodic proof never pays a request with no period"
        )
    }

    func testAFractionalPeriodStartKeepsItsTextAndRestoresOntoTheAttemptThreeTwoSaved() async throws {
        let payer = try PubkyProfileManager.publicKeyFromSecretKey(String(repeating: "01", count: 32))
        let startsAt = "2026-12-01T00:00:00.123456789Z"
        // 3.2.0 added the fraction to the whole seconds since 1970, and its journal keeps that date.
        let savedStart = Date(timeIntervalSince1970: 1_796_083_200 + 0.123456789)
        var saved = try JSONDecoder().decode(
            [String: JSONValue].self, from: JSONEncoder().encode(requestAttempt(payer: payer).restored(wallet: wallet))
        )
        saved["requestId"] = .object([
            "paymentRequestId": .string("r"), "counterparty": .string("c"),
            "billingPeriodStartsAt": .double(savedStart.timeIntervalSinceReferenceDate),
        ])
        let attempts = OnchainSendAttemptService(store: MemoryAttemptStore())
        try await attempts.restoreBackup(JSONDecoder().decode(OnchainSendAttempt.self, from: JSONEncoder().encode(saved)))
        var proof = localProof(payer: payer)
        proof["billingPeriod"] = .object([
            "startsAt": .double(savedStart.timeIntervalSinceReferenceDate), "endsAt": .int(2),
            "startsAtTimestamp": .string(startsAt), "endsAtTimestamp": .string("2027-01-01T00:00:00Z"),
        ])

        let updated = try await retained(remote: nil, proofs: [proof])
        let snapshot = try await attempts.backupSnapshot(wallet: wallet)
        let state = try XCTUnwrap(updated.paymentState(activeOnchainAttempt: snapshot))
        XCTAssertTrue(try readByThreeTwo(state).restoresItsAttempt())

        let backedUp = try XCTUnwrap(state.activeOnchainAttempt)
        XCTAssertEqual(backedUp.requestId?.billingPeriodStartsAt, startsAt, "The attempt names its period as its proof does")
        XCTAssertEqual(try backedUp.restored(wallet: wallet).requestId?.billingPeriodStartsAt, savedStart)
        // A restore interrupted after it saved the attempt runs again over it.
        try await attempts.restoreBackup(backedUp.restored(wallet: wallet))
    }

    func testARequestPaymentWithoutAMatchingProofDefersTheUpload() async throws {
        let payer = try PubkyProfileManager.publicKeyFromSecretKey(String(repeating: "01", count: 32))

        let updated = try await retained(remote: masterBackup, proofs: [localProof(payer: payer, address: "bcrt1qother")])

        XCTAssertThrowsError(try updated.paymentState(activeOnchainAttempt: requestAttempt(payer: payer)), "3.2.0 would refuse this backup")
    }

    func testAWalletWithoutPaykitStateWritesOnlyItsAttemptInTheV01Shape() async throws {
        let storage = MemoryLegacyStorage()
        let retained = try await LegacyPaykitWalletBackup.retained(storage: storage.storage) { nil }
        XCTAssertEqual(retained, LegacyPaykitWalletBackup())
        XCTAssertNil(try retained.paymentState(activeOnchainAttempt: nil))

        let payload = try JSONDecoder().decode(WalletBackupV1.self, from: masterBackup)
        let attempt = try XCTUnwrap(payload.paykitPaymentState?.activeOnchainAttempt)
        let encoded = try JSONEncoder().encode(retained.paymentState(activeOnchainAttempt: attempt))
        let object = try JSONDecoder().decode([String: JSONValue].self, from: encoded)
        XCTAssertEqual(object["subscriptions"], .object([:]))
        XCTAssertEqual(object["pendingProofs"], .array([]))
        XCTAssertEqual(Set(object.keys), ["subscriptions", "pendingProofs", "activeOnchainAttempt"])
    }
}

/// A wallet whose interrupted send never reached the network and whose coins another transaction spent.
private struct SpentElsewhereWallet: OnchainReleasing {
    func onchainCandidatesNeverReachedNetwork(_: OnchainSendAttempt) async throws -> Bool {
        true
    }

    func walletKnowsTransaction(_: String) async -> Bool {
        false
    }

    func originalCoinSpentElsewhere(_: OnchainSendAttempt) async throws -> Bool {
        true
    }

    func prepareRelease(_: OnchainSendAttempt) async throws -> PreparedOnchainSendDispatch {
        throw OnchainSendAttemptError.unresolved
    }
}

final class MemoryLegacyStorage: @unchecked Sendable {
    var data: Data?
    var proofs: Data?
    var usdtPayments: Data?
    var subscriptions: Data?
    var acceptedRequests: Data?
    var allowances: Data?
    var sentReceipts: [String: Any]?
    var paymentLists: Data?

    var storage: LegacyPaykitWalletBackup.Storage {
        LegacyPaykitWalletBackup.Storage(
            load: { self.data }, save: { self.data = $0 }, loadProofs: { self.proofs }, saveProofs: { self.proofs = $0 },
            loadUsdtPayments: { self.usdtPayments }, loadSubscriptions: { self.subscriptions },
            loadAcceptedRequests: { self.acceptedRequests }, loadAllowances: { self.allowances },
            loadSentReceipts: { self.sentReceipts }, loadPaymentLists: { self.paymentLists }
        )
    }
}

/// The wallet backup as 3.2.0 reads it: its field names, types and required fields, apart from the readers of this version.
private struct ThreeTwoWalletBackup: Decodable {
    let version: Int
    let createdAt: UInt64
    let transfers: [Transfer]
    let paykitPaymentState: ThreeTwoPaymentState
}

private struct ThreeTwoPaymentState: Decodable, Equatable {
    struct RequestID: Decodable, Equatable {
        let paymentRequestId: String
        let counterparty: String
        let billingPeriodStartsAt: String?
    }

    struct Period: Decodable, Equatable {
        let startsAt: String
        let endsAt: String
    }

    struct Subscription: Decodable, Equatable {
        struct ID: Decodable, Hashable {
            let paymentRequestId: String
            let counterparty: String
        }

        struct Acceptance: Decodable, Equatable {
            let id: ID
            let acceptedAt: String
        }

        let acceptances: [Acceptance]
        let presentedProposalIds: Set<ID>
    }

    struct Proof: Decodable, Equatable {
        enum Kind: String, Decodable {
            case lightning = "bitcoin-bolt11-preimage"
            case onchain = "bitcoin-onchain-txid"
            case usdt = "erc20-transfer-eip712"
        }

        let identity: String
        let requestId: RequestID
        let paymentAppId: String
        let paymentEndpointIdentifier: String
        let kind: Kind
        let paymentStarted: Bool
        let paymentIdentifier: String?
        let proofData: String?
        let billingPeriod: Period?
        let onchainAddress: String?
        let onchainAmountSats: UInt64?
        let onchainWalletId: String?
        let onchainMatchingTransactionIdsBeforeAttempt: Set<String>
        let onchainAcceptanceVerified: Bool?
    }

    struct Attempt: Decodable, Equatable {
        struct Wallet: Decodable, Equatable {
            let kind: String
            let network: String
            let binding: String
            let sourceIndex: String
        }

        let version: Int
        let wallet: Wallet
        let attemptId: String
        let requestId: RequestID?
        let payerIdentity: String?
        let address: String
        let amountSats: String
        let isMaxAmount: Bool
        let status: String
        let txid: String?
        let candidateTxids: [String]
        let feeRateSatsPerVByte: String
    }

    struct Usdt: Decodable, Equatable {
        struct Attempt: Decodable, Equatable {
            struct Proof: Decodable, Equatable {
                let type: String
                let chain_id: String
                let transaction_hash: String
                let receipt_log_index: String
                let signature: String
            }

            let quoteId: String
            let wallet: String
            let identity: String
            let contact: String
            let requestId: RequestID?
            let billingPeriod: Period?
            let proof: Proof?
            let proofQueued: Bool
            let paymentStarted: Bool
        }

        struct Receipt: Decodable, Equatable {
            let wallet: String
            let identity: String
            let requestId: RequestID
            let paymentId: String
            let proofEventId: String
            let verified: Bool
            let transferId: String
            let amountAtomic: UInt64
            let receivedAtMillis: Int64
            let underpaid: Bool
            let afterExpiry: Bool
            let beforeRequest: Bool?
        }

        let attempts: [Attempt]
        let receipts: [Receipt]
    }

    struct Allowances: Decodable, Equatable {
        struct Limits: Decodable, Equatable {
            let perPaymentUsd: String
            let monthlyUsd: String
            let perPaymentSats: UInt64
            let monthlySats: UInt64
        }

        struct Group: Decodable, Equatable {
            let id: String
            let counterparty: String
            let limits: Limits
            let allowanceIds: [String]
            let createdAt: String
        }

        struct JournalEntry: Decodable, Equatable {
            let attemptId: String
            let isAutomatic: Bool
            let requestId: RequestID
            let allowanceId: String?
            let amountSats: UInt64
            let paymentEndpointIdentifier: String
            let paymentHash: String?
            let stage: String
            let createdAt: String
        }

        struct AutomaticSpend: Decodable, Equatable {
            let attemptId: String
            let counterparty: String
            let allowanceId: String
            let amountSats: UInt64
            let admittedAt: String
        }

        let groups: [Group]
        let journal: [JournalEntry]
        let presentedProposalIds: Set<String>
        let unannouncedOfferIds: Set<String>
        let notifiedRequestIds: Set<String>
        let lastTrustedTime: String?
        let ledgerRevisionFloor: UInt64?
        let automaticSpends: [AutomaticSpend]?
        let endedAllowanceIds: Set<String>?
    }

    let subscriptions: [String: Subscription]
    let pendingProofs: [Proof]
    let activeOnchainAttempt: Attempt?
    let usdt: Usdt?
    let allowances: [String: Allowances]?
    let acceptedOneTimeRequests: [String: [RequestID]]?
    let sentReceipts: [String: [String]]?

    /// Whether 3.2.0 restores the backed-up request payment: only beside its payer's started on-chain proof.
    func restoresItsAttempt() throws -> Bool {
        let attempt = try XCTUnwrap(activeOnchainAttempt)
        let request = try XCTUnwrap(attempt.requestId)
        return try pendingProofs.contains { proof in
            guard proof.requestId.paymentRequestId == request.paymentRequestId, proof.requestId.counterparty == request.counterparty,
                  try Self.date(proof.billingPeriod?.startsAt) == Self.date(request.billingPeriodStartsAt)
            else { return false }
            return proof.identity == attempt.payerIdentity && proof.kind == .onchain && proof.paymentStarted &&
                proof.onchainWalletId == nil && proof.onchainAddress == attempt.address &&
                proof.onchainAmountSats.map(String.init) == attempt.amountSats &&
                (proof.onchainAcceptanceVerified != true ||
                    attempt.status == "accepted" && proof.paymentIdentifier == attempt.txid && proof.proofData == attempt.txid)
        }
    }

    /// The requests 3.2.1 shows as paid on-chain and still reports to the seller, whose proofs name one accepted transaction.
    func requestIdsPaidOnchain(by payer: String) -> [String] {
        pendingProofs.filter {
            $0.identity == payer && $0.kind == .onchain && $0.paymentStarted && $0.onchainAcceptanceVerified == true &&
                $0.proofData?.count == 64 && $0.proofData == $0.paymentIdentifier
        }.map(\.requestId.paymentRequestId)
    }

    /// Whether 3.2.1 can back up its wallet again once it restored this: only while every started on-chain proof it hasn't
    /// seen accepted belongs to the restored attempt.
    func canBackUpAgain() throws -> Bool {
        try pendingProofs.allSatisfy { proof in
            guard proof.kind == .onchain, proof.onchainWalletId ?? WalletScope.default == WalletScope.default, proof.paymentStarted,
                  proof.onchainAcceptanceVerified != true
            else { return true }
            return try activeOnchainAttempt?.requestId?.paymentRequestId == proof.requestId.paymentRequestId && restoresItsAttempt()
        }
    }

    /// 3.2.0 adds the fraction to the whole seconds since 1970.
    static func date(_ timestamp: String?) throws -> Date? {
        guard let timestamp else { return nil }
        let parts = timestamp.dropLast().split(separator: ".")
        let whole = try XCTUnwrap(ISO8601DateFormatter().date(from: parts[0] + "Z"))
        let nanoseconds = parts.count == 2 ? Int(parts[1].padding(toLength: 9, withPad: "0", startingAt: 0)) : 0
        return try Date(timeIntervalSince1970: whole.timeIntervalSince1970 + Double(XCTUnwrap(nanoseconds)) / 1_000_000_000)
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
