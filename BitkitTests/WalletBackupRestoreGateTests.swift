@testable import Bitkit
import XCTest

private enum WalletBackupRestoreTestError: Error {
    case restoreFailed
}

@MainActor
final class WalletBackupRestoreGateTests: XCTestCase {
    override func tearDownWithError() throws {
        try Keychain.delete(key: .paykitPendingBackupRestore)
    }

    func testPendingWalletRestoreMarkerIsDetectedBeforeAndAfterPayloadDownload() throws {
        try Keychain.delete(key: .paykitPendingBackupRestore)
        XCTAssertFalse(BackupService.shared.hasPendingWalletRestore())

        try Keychain.upsert(key: .paykitPendingBackupRestore, data: Data())
        XCTAssertTrue(BackupService.shared.hasPendingWalletRestore())

        try Keychain.upsert(key: .paykitPendingBackupRestore, data: Data("wallet-backup".utf8))
        XCTAssertTrue(BackupService.shared.hasPendingWalletRestore())
    }

    func testThePaykitWalletOpensOnlyOnceAPendingWalletRestoreEnded() async throws {
        try Keychain.upsert(key: .paykitPendingBackupRestore, data: Data())
        let allowedDuring = await PaykitWalletService.allowsOpen()
        try Keychain.delete(key: .paykitPendingBackupRestore)
        let allowedAfter = await PaykitWalletService.allowsOpen()

        XCTAssertFalse(allowedDuring, "The signer the backup names may still be missing")
        XCTAssertTrue(allowedAfter)
    }

    func testWalletBackupRestoreGateBlocksStartUntilRestoreCompletion() {
        XCTAssertTrue(WalletBackupRestoreGate.blocksWalletStart(
            isRestoreRunning: true,
            hasPendingRestore: false,
            isRestoreCompletionStart: false
        ))
        XCTAssertFalse(WalletBackupRestoreGate.blocksWalletStart(
            isRestoreRunning: true,
            hasPendingRestore: false,
            isRestoreCompletionStart: true
        ))
        XCTAssertTrue(WalletBackupRestoreGate.blocksWalletStart(
            isRestoreRunning: true,
            hasPendingRestore: true,
            isRestoreCompletionStart: true
        ))
    }

    func testAnOfflineRetryExplainsItWaitsForTheNetwork() {
        XCTAssertEqual(
            WalletBackupRestoreGate.retryFailureMessage(restoreFailure: nil, isOnline: false),
            t("other__connection_issue_explain")
        )
        XCTAssertEqual(WalletBackupRestoreGate.retryFailureMessage(restoreFailure: "Restore failed", isOnline: false), "Restore failed")
        XCTAssertNil(WalletBackupRestoreGate.retryFailureMessage(restoreFailure: nil, isOnline: true))
    }

    func testARetriedStartRestoresOnlyAnUnfinishedRestore() {
        // A restore that finished leaves only the node to start, even while the wallet still shows as restoring.
        XCTAssertFalse(WalletBackupRestoreGate.retryNeedsRestore(isRestoringWallet: true, didCompleteRestore: true, hasPendingRestore: false))
        XCTAssertTrue(WalletBackupRestoreGate.retryNeedsRestore(isRestoringWallet: true, didCompleteRestore: false, hasPendingRestore: false))
        XCTAssertTrue(WalletBackupRestoreGate.retryNeedsRestore(isRestoringWallet: true, didCompleteRestore: true, hasPendingRestore: true))
        XCTAssertTrue(WalletBackupRestoreGate.retryNeedsRestore(isRestoringWallet: false, didCompleteRestore: false, hasPendingRestore: true))
        XCTAssertFalse(WalletBackupRestoreGate.retryNeedsRestore(isRestoringWallet: false, didCompleteRestore: false, hasPendingRestore: false))
    }

    func testWalletBackupRestoreGateRetainsFailuresAndReplaysPayloadUntilCompletion() async throws {
        var storedPayload: Data?
        let gate = WalletBackupRestoreGate(
            load: { storedPayload },
            store: { storedPayload = $0 },
            clear: { storedPayload = nil }
        )
        let walletBackup = Data("wallet-backup".utf8)
        var downloadCount = 0

        do {
            _ = try await gate.performRestore { retainedPayload in
                XCTAssertNil(retainedPayload)
                downloadCount += 1
                throw WalletBackupRestoreTestError.restoreFailed
            }
            XCTFail("Expected the download failure to preserve the placeholder")
        } catch WalletBackupRestoreTestError.restoreFailed {}
        XCTAssertEqual(storedPayload, Data())
        XCTAssertThrowsError(try gate.requireReplacementBackupAllowed())

        do {
            _ = try await gate.performRestore { retainedPayload in
                XCTAssertNil(retainedPayload)
                downloadCount += 1
                try gate.retain(walletBackup)
                throw WalletBackupRestoreTestError.restoreFailed
            }
            XCTFail("Expected the apply failure to preserve the downloaded payload")
        } catch WalletBackupRestoreTestError.restoreFailed {}
        XCTAssertEqual(storedPayload, walletBackup)
        XCTAssertThrowsError(try gate.requireReplacementBackupAllowed())

        let didRestore = try await gate.performRestore { retainedPayload in
            XCTAssertEqual(retainedPayload, walletBackup)
            XCTAssertEqual(downloadCount, 2)
            return true
        }

        XCTAssertTrue(didRestore)
        XCTAssertNil(storedPayload)
        XCTAssertNoThrow(try gate.requireReplacementBackupAllowed())
    }

    func testWalletBackupRestoreGateClearsPlaceholderWhenNoWalletPayloadExists() async throws {
        var storedPayload: Data?
        let gate = WalletBackupRestoreGate(
            load: { storedPayload },
            store: { storedPayload = $0 },
            clear: { storedPayload = nil }
        )

        let didRestore = try await gate.performRestore { retainedPayload in
            XCTAssertNil(retainedPayload)
            XCTAssertEqual(storedPayload, Data())
            return false
        }

        XCTAssertFalse(didRestore)
        XCTAssertNil(storedPayload)
        XCTAssertNoThrow(try gate.requireReplacementBackupAllowed())
    }

    func testOnlyWalletRestoreFailuresAreFatal() {
        XCTAssertTrue(BackupRestoreFailurePolicy.isFatal(.wallet))

        for category in BackupCategory.allCases where category != .wallet {
            XCTAssertFalse(BackupRestoreFailurePolicy.isFatal(category))
        }
    }

    func testWalletBackupWritesWaitForEarlierUploadAndRecoverAfterFailure() async throws {
        let writer = WalletBackupWriter()
        let entered = expectation(description: "upload started")
        let gate = AsyncStream<Void>.makeStream()
        let events = BackupWriteEvents()
        let first = Task {
            try await writer.write {
                entered.fulfill()
                for await _ in gate.stream {
                    break
                }
                await events.append(1)
                throw WalletBackupRestoreTestError.restoreFailed
            }
        }
        await fulfillment(of: [entered], timeout: 2)
        let second = Task { try await writer.write { await events.append(2) } }
        gate.continuation.yield(())
        gate.continuation.finish()
        do { try await first.value; XCTFail("Upload should fail") } catch {}
        try await second.value
        let recorded = await events.values
        XCTAssertEqual(recorded, [1, 2])
    }
}

private actor BackupWriteEvents {
    private(set) var values: [Int] = []
    func append(_ value: Int) {
        values.append(value)
    }
}
