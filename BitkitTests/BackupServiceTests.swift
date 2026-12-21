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

    func testARequestPaymentNewerThanTheBackupGoesUpWithItsLocalProofAsThreeTwoRestoresIt() async throws {
        let payer = try PubkyProfileManager.publicKeyFromSecretKey(String(repeating: "01", count: 32))

        let updated = try await retained(remote: masterBackup, proofs: [localProof(payer: payer)])
        let read = try readByThreeTwo(updated.paymentState(activeOnchainAttempt: requestAttempt(payer: payer)))

        XCTAssertEqual(read.pendingProofs.map(\.requestId.paymentRequestId), ["older", "r"], "The older remote proof stays")
        XCTAssertTrue(try read.restoresItsAttempt())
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
        XCTAssertEqual(read.pendingProofs.map(\.billingPeriod?.startsAt), [nil, "2026-11-01T00:00:00Z", startsAt])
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

private final class MemoryLegacyStorage: @unchecked Sendable {
    var data: Data?
    var proofs: Data?
    var usdtPayments: Data?

    var storage: LegacyPaykitWalletBackup.Storage {
        LegacyPaykitWalletBackup.Storage(
            load: { self.data }, save: { self.data = $0 }, loadProofs: { self.proofs }, loadUsdtPayments: { self.usdtPayments }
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

    let subscriptions: [String: Subscription]
    let pendingProofs: [Proof]
    let activeOnchainAttempt: Attempt?
    let usdt: Usdt?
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
                proof.onchainAmountSats.map(String.init) == attempt.amountSats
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
