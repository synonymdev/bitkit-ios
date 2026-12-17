@testable import Bitkit
import VssRustClientFfi
import XCTest

final class BackupWalletMergeTests: XCTestCase {
    private let identity = "pubkyidentity"

    func testTwoPhonesKeepEachOthersTransfersAndAllowanceSpends() throws {
        let phoneA = try wallet(transfer: "a", spend: "spend-a", sdkState: "sdk-a")
        let phoneB = try wallet(transfer: "b", spend: "spend-b", sdkState: "sdk-b")

        let merged = try vssMergeJson(category: "WALLET", local: phoneA, stored: phoneB)
        let payload = try JSONDecoder().decode(WalletBackupV1.self, from: merged)
        XCTAssertEqual(payload.transfers.map(\.id), ["a", "b"])
        XCTAssertEqual(payload.paykitPaymentState?.allowances?.byIdentity[identity]?.automaticSpends?.map(\.attemptId), ["spend-a", "spend-b"])

        let additions = try BackupMerge.walletAdditions(merged: merged, local: phoneA)
        XCTAssertEqual(additions.transfers.map(\.id), ["b"])
        XCTAssertEqual(additions.allowanceChecks[identity]?.automaticSpends.map(\.attemptId), ["spend-a", "spend-b"])
        XCTAssertEqual(additions.allowanceChecks[identity]?.journal.count, 0)
    }

    func testTheOtherPhonesSdkStateAndUsdtExportAreNeverApplied() async throws {
        let local = try wallet(transfer: "a", spend: "spend-a", sdkState: "sdk-mine", usdtWallet: nil)
        let stored = try wallet(transfer: "a", spend: "spend-a", sdkState: "sdk-theirs", usdtWallet: "usdt-theirs")
        let writes = WrittenCopies()
        let putMerged: BackupService.PutMerged = { _, _, merge, build in
            try await merge(stored)
            return try await writes.add(build())
        }
        let service = try BackupService(defaults: makeIsolatedDefaults(), backupData: { _ in local }, putMerged: putMerged)

        let outcome = await service.triggerBackup(category: .wallet)

        XCTAssertTrue(outcome == .completed)
        let copies = await writes.copies
        let written = try JSONDecoder().decode(WalletBackupV1.self, from: XCTUnwrap(copies.first))
        XCTAssertEqual(written.paykitSdkBackupState, "sdk-mine")
        // Carried for a restore, as the only copy of it, but never applied on this phone.
        XCTAssertEqual(written.usdtWallet, "usdt-theirs")
        let merged = try vssMergeJson(category: "WALLET", local: local, stored: stored)
        XCTAssertTrue(try BackupMerge.walletAdditions(merged: merged, local: local).isEmpty)
    }

    func testAnUndecodableStoredCopyIsWrittenOver() async throws {
        let local = try wallet(transfer: "a", spend: "spend-a", sdkState: "sdk-mine")
        let writes = WrittenCopies()
        let putMerged: BackupService.PutMerged = { _, _, merge, build in
            do {
                try await merge(Data("[1]".utf8))
                XCTFail("A copy that is not a JSON object must not merge")
            } catch {
                guard case .Undecodable = VssMergeBridge.handlerError(for: error, isMerge: true) else {
                    XCTFail("Expected an undecodable copy, got \(error)")
                    throw error
                }
            }
            return try await writes.add(build())
        }
        let defaults = try makeIsolatedDefaults()
        let service = BackupService(defaults: defaults, backupData: { _ in local }, putMerged: putMerged)

        let outcome = await service.triggerBackup(category: .wallet)

        XCTAssertTrue(outcome == .completed)
        let copies = await writes.copies
        XCTAssertEqual(copies, [local])
        let restarted = BackupService(defaults: defaults, backupData: { _ in local }, putMerged: { _, seen, _, _ in
            XCTAssertEqual(seen, Bitkit.MergedCopy.of(local, version: 1))
            return seen
        })
        _ = await restarted.triggerBackup(category: .wallet)
    }

    func testAnAllowanceStateAnotherBuildWritesStillMergesItsChecks() throws {
        let local = try wallet(transfer: "a", spend: "spend-a", sdkState: "sdk-mine")
        let spend = ["attemptId": "spend-b", "counterparty": "pubkypayee", "allowanceId": "allowance", "amountSats": 5,
                     "admittedAt": "1970-01-01T00:00:01Z"] as [String: Any]
        let stored = try JSONSerialization.data(withJSONObject: [
            "version": 1,
            "createdAt": 1,
            "transfers": [["id": "unreadable"]],
            "paykitPaymentState": ["allowances": [identity: [
                "groups": "a shape this build doesn't know",
                "journal": [["stage": 9]],
                "ledgerRevisionFloor": 7,
                "automaticSpends": [spend, ["attemptId": "no-date"]],
                "endedAllowanceIds": ["ended"],
            ]]],
        ])

        let merged = try vssMergeJson(category: "WALLET", local: local, stored: stored)
        let additions = try BackupMerge.walletAdditions(merged: merged, local: local)

        XCTAssertTrue(additions.transfers.isEmpty)
        let checks = try XCTUnwrap(additions.allowanceChecks[identity])
        XCTAssertEqual(checks.automaticSpends.map(\.attemptId), ["spend-a", "spend-b"])
        XCTAssertEqual(checks.ledgerRevisionFloor, 7)
        XCTAssertEqual(checks.endedAllowanceIds, ["ended"])
        XCTAssertTrue(checks.groups.isEmpty && checks.journal.isEmpty)
    }

    func testAMetadataCopyTheRulesCantMergeCountsAsUnreadable() {
        XCTAssertThrowsError(try BackupService.mergedCacheAndNames(local: Data("{}".utf8), stored: Data("[1]".utf8))) { error in
            // The app's own types: the test bundle compiles its own copy of the file that declares them.
            XCTAssertTrue(error is Bitkit.UnreadableStoredCopy)
            guard case .Undecodable = Bitkit.VssMergeBridge.handlerError(for: error, isMerge: true) else {
                return XCTFail("Expected an undecodable copy, got \(error)")
            }
        }
    }

    func testARestoredWalletCopyIsNotMergedBackAsAnotherPhones() async throws {
        let restored = try wallet(transfer: "a", spend: "spend-a", sdkState: "sdk-mine")
        let seen = WrittenCopies()
        let service = try BackupService(defaults: makeIsolatedDefaults(), backupData: { _ in restored }, putMerged: { _, copy, _, build in
            XCTAssertEqual(copy, Bitkit.MergedCopy.of(restored, version: 0))
            return try await seen.add(build())
        })

        service.recordRestoredCopy(restored, version: nil, category: .wallet)
        let outcome = await service.triggerBackup(category: .wallet)

        XCTAssertTrue(outcome == .completed)
        let copies = await seen.copies
        XCTAssertEqual(copies.count, 1)
    }

    func testReservedIndexesOnlyRiseAndAnUnchangedMergeKeepsTheReceiveAddress() async throws {
        let defaults = try makeIsolatedDefaults()
        let store = PrivatePaykitAddressReservationStore(defaults: defaults)
        defaults.set("bcrt1qcached", forKey: "onchainAddress")

        await store.mergeBackup(["nativeSegwit": 5], legacyPublicAddresses: ["bcrt1qlegacy"])
        let raised = await store.backupSnapshot()
        let legacy = await store.legacyPublicAddressesSnapshot()
        XCTAssertEqual(raised, ["nativeSegwit": 5])
        XCTAssertEqual(legacy, ["bcrt1qlegacy"])
        XCTAssertNil(defaults.string(forKey: "onchainAddress"))

        defaults.set("bcrt1qcurrent", forKey: "onchainAddress")
        await store.mergeBackup(["nativeSegwit": 3], legacyPublicAddresses: ["bcrt1qlegacy"])
        let unchanged = await store.backupSnapshot()
        XCTAssertEqual(unchanged, ["nativeSegwit": 5])
        XCTAssertEqual(defaults.string(forKey: "onchainAddress"), "bcrt1qcurrent")
    }

    func testWatchOnlyAccountIndexesRiseByTheRestoresKeyRules() throws {
        let defaults = try makeIsolatedDefaults()
        try WatchOnlyAccountStore.raiseHighestAccountIndexes(["1": 4, "01": 6, "-1": 9, "x": 9, "2": 0], defaults: defaults)
        XCTAssertEqual(try WatchOnlyAccountStore.backupSnapshot(defaults: defaults).allocationState.highestAccountIndexByWallet, ["1": 6])

        try WatchOnlyAccountStore.raiseHighestAccountIndexes(["1": 5], defaults: defaults)
        XCTAssertEqual(try WatchOnlyAccountStore.backupSnapshot(defaults: defaults).allocationState.highestAccountIndexByWallet, ["1": 6])
    }

    func testARaisedSparkExitFundingIndexMarksItsRecoveryPending() throws {
        let defaults = try makeIsolatedDefaults()
        let merged = ["regtest/wallet0": 3, "regtest/wallet-1": 5, "bad": 7, "regtest/wallet1": -2]

        XCTAssertTrue(SparkExitFundingIndexes.raise(merged, into: defaults))
        XCTAssertEqual(SparkExitFundingIndexes.backup(defaults), ["regtest/wallet0": 3])
        XCTAssertTrue(defaults.bool(forKey: SparkExitFundingIndexes.recoveryPendingKey(network: "regtest", walletIndex: 0)))
        XCTAssertFalse(defaults.bool(forKey: SparkExitFundingIndexes.recoveryPendingKey(network: "regtest", walletIndex: 1)))
        XCTAssertFalse(SparkExitFundingIndexes.raise(merged, into: defaults))
    }

    private func wallet(transfer: String, spend: String, sdkState: String, usdtWallet: String? = nil) throws -> Data {
        var allowance = PaykitAllowanceLocalState()
        allowance.automaticSpends = [PaykitAllowanceLocalState.AutomaticSpend(
            attemptId: spend, counterparty: "pubkypayee", allowanceId: "allowance", amountSats: 100, admittedAt: Date(timeIntervalSince1970: 1)
        )]
        let paymentState = PaykitPaymentStateBackup(
            subscriptions: [:],
            pendingProofs: [],
            allowances: PaykitAllowanceStateBackups([identity: PaykitAllowanceStateBackup(allowance)])
        )
        return try JSONEncoder().encode(WalletBackupV1(
            version: 1,
            createdAt: 1,
            transfers: [Bitkit.Transfer(id: transfer, type: .toSpending, amountSats: 1000, createdAt: 1)],
            privatePaykitHighestReservedReceiveIndexByAddressType: nil,
            paykitSdkBackupState: sdkState,
            watchOnlyAccounts: nil,
            watchOnlyAccountAllocationState: nil,
            usdtWallet: usdtWallet,
            paykitPaymentState: paymentState
        ))
    }
}

/// The bytes each merged write was handed to store, answered with the next version.
private actor WrittenCopies {
    var copies: [Data] = []

    func add(_ data: Data) -> Bitkit.MergedCopy {
        copies.append(data)
        return Bitkit.MergedCopy.of(data, version: Int64(copies.count))
    }
}
