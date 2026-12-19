@testable import Bitkit
import BitkitCore
import Combine
import VssRustClientFfi
import XCTest

@MainActor
final class BackupServiceTests: XCTestCase {
    func testATransportErrorIsATemporaryBackupFailureAndAnUnreadableCopyIsNot() {
        XCTAssertTrue(BackupService.isTemporaryBackupFailure(VssError.UnknownError(errorDetails: "timeout")))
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
        XCTAssertTrue(outcome == .failed)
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
        await fulfillment(of: [uploadStarted], timeout: 2)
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

    /// A wallet backup as Bitkit wrote it with Paykit v0.1, with every v0.1 field set and an unresolved ordinary send.
    private let masterBackup = Data(#"""
    {"version":1,"createdAt":1,"transfers":[],
     "privatePaykitHighestReservedReceiveIndexByAddressType":{"nativeSegwit":7},
     "paykitSdkBackupState":"{\"sdkState\":\"opaque\",\"consumedPrivatePaymentListVersions\":{}}",
     "publicPaykitLegacyAddresses":["bcrt1qlegacy"],
     "paykitPaymentState":{
       "subscriptions":{"sub":{"acceptances":[{"id":"a","acceptedAt":"2025-01-01T00:00:00.123Z"}],"presentedProposalIds":[]}},
       "pendingProofs":[{"identity":"payer","kind":"lightning","paymentStarted":true,"amount":18446744073709551615,"rate":0.5}],
       "usdt":{"attempts":[],"receipts":[{"amountAtomic":12,"verified":true}]},
       "acceptedOneTimeRequests":{"payer":[{"paymentRequestId":"r","counterparty":"c","billingPeriodStartsAt":null}]},
       "allowances":{"payer":{"label":"USD"}},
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
        // A v0.1 reader still decodes the payment state as it did.
        XCTAssertEqual(try JSONDecoder().decode(WalletBackupV1.self, from: rewritten).paykitPaymentState, payload.paykitPaymentState)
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

    func testARequestPaymentNewerThanTheBackupGoesUpWithItsLocalProofAsThreeTwoRestoresIt() throws {
        let payer = try PubkyProfileManager.publicKeyFromSecretKey(String(repeating: "01", count: 32))
        let remote = try LegacyPaykitWalletBackup(JSONDecoder().decode(WalletBackupV1.self, from: masterBackup))
        let attempt = try requestAttempt(payer: payer)

        let state = try XCTUnwrap(remote.paymentState(activeOnchainAttempt: attempt, localProofs: [localProof(payer: payer)]))

        guard case let .array(proofs) = state.legacyPaykitState["pendingProofs"], case let .object(added) = proofs.last else {
            return XCTFail("The local proof is not backed up")
        }
        XCTAssertEqual(proofs.count, 2, "The older remote proof stays")
        XCTAssertEqual(added["requestId"], .object([
            "paymentRequestId": .string("r"), "counterparty": .string("c"), "billingPeriodStartsAt": .null,
        ]))
        XCTAssertEqual(added["onchainMatchingTransactionIdsBeforeAttempt"], .array([]), "3.2.0 requires the field")
        XCTAssertNil(added["onchainLocalFollowupComplete"], "Device-only fields stay on the device")

        let again = try XCTUnwrap(LegacyPaykitWalletBackup(paykitPaymentState: state.legacyPaykitState)
            .paymentState(activeOnchainAttempt: attempt, localProofs: [localProof(payer: payer)]))
        XCTAssertEqual(again.legacyPaykitState, state.legacyPaykitState, "A proof already backed up is not added twice")
    }

    func testAPeriodicRequestPaymentGoesUpWithItsPeriodAsThreeTwoRestoresIt() throws {
        let payer = try PubkyProfileManager.publicKeyFromSecretKey(String(repeating: "01", count: 32))
        let remote = try LegacyPaykitWalletBackup(JSONDecoder().decode(WalletBackupV1.self, from: masterBackup))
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

        let state = try XCTUnwrap(remote.paymentState(
            activeOnchainAttempt: requestAttempt(payer: payer, periodStartsAt: startsAt),
            localProofs: [periodic("2026-11-01T00:00:00Z"), periodic(startsAt)]
        ))

        guard case let .array(proofs) = state.legacyPaykitState["pendingProofs"], case let .object(added) = proofs.last else {
            return XCTFail("The local proof is not backed up")
        }
        XCTAssertEqual(added["requestId"], .object([
            "paymentRequestId": .string("r"), "counterparty": .string("c"), "billingPeriodStartsAt": .string(startsAt),
        ]))
        XCTAssertEqual(added["billingPeriod"], .object(["startsAt": .string(startsAt), "endsAt": .string(endsAt)]))
        XCTAssertThrowsError(try remote.paymentState(
            activeOnchainAttempt: requestAttempt(payer: payer, periodStartsAt: startsAt), localProofs: [localProof(payer: payer)]
        ), "A proof for no period doesn't pay this one")

        let respelled = try XCTUnwrap(remote.paymentState(
            activeOnchainAttempt: requestAttempt(payer: payer, periodStartsAt: startsAt), localProofs: [periodic("2026-12-01T00:00:00.000Z")]
        ))
        guard case let .array(respelledProofs) = respelled.legacyPaykitState["pendingProofs"] else { return XCTFail("No proofs") }
        XCTAssertEqual(respelledProofs.count, 2, "The same instant spelled otherwise matches")
        let again = try XCTUnwrap(LegacyPaykitWalletBackup(paykitPaymentState: respelled.legacyPaykitState).paymentState(
            activeOnchainAttempt: requestAttempt(payer: payer, periodStartsAt: "2026-12-01T00:00:00.000+00:00"), localProofs: []
        ))
        XCTAssertEqual(again.legacyPaykitState, respelled.legacyPaykitState, "A backed-up proof matches however its start is spelled")

        var periodWithoutTimestamps = localProof(payer: payer)
        periodWithoutTimestamps["requestId"] = .object([
            "paymentRequestId": .string("r"), "counterparty": .string("c"), "billingPeriodStartsAt": .int(1),
        ])
        XCTAssertThrowsError(try remote.paymentState(
            activeOnchainAttempt: requestAttempt(payer: payer), localProofs: [periodWithoutTimestamps]
        ), "A periodic proof never pays a request with no period")
    }

    func testARequestPaymentWithoutAMatchingProofDefersTheUpload() throws {
        let payer = try PubkyProfileManager.publicKeyFromSecretKey(String(repeating: "01", count: 32))
        let remote = try LegacyPaykitWalletBackup(JSONDecoder().decode(WalletBackupV1.self, from: masterBackup))

        XCTAssertThrowsError(try remote.paymentState(
            activeOnchainAttempt: requestAttempt(payer: payer), localProofs: [localProof(payer: payer, address: "bcrt1qother")]
        ), "3.2.0 would refuse this backup")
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

private final class MemoryLegacyStorage: @unchecked Sendable {
    var data: Data?

    var storage: LegacyPaykitWalletBackup.Storage {
        LegacyPaykitWalletBackup.Storage(load: { self.data }, save: { self.data = $0 })
    }
}
