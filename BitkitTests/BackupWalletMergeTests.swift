@testable import Bitkit
import Combine
import os
import VssRustClientFfi
import XCTest

final class BackupWalletMergeTests: XCTestCase {
    private let identity = "pubkyidentity"

    override func setUp() async throws {
        try await super.setUp()
        try Keychain.delete(key: .paykitImportedAllowanceHistory)
    }

    override func tearDown() async throws {
        // A restored copy is marked seen on the shared client.
        await Bitkit.VssBackupClient.shared.reset()
        try Keychain.delete(key: .paykitImportedAllowanceHistory)
        try await super.tearDown()
    }

    func testTwoPhonesKeepEachOthersTransfersAndAllowanceSpends() throws {
        let phoneA = try wallet(transfer: "a", spend: "spend-a", sdkState: "sdk-a")
        let phoneB = try wallet(transfer: "b", spend: "spend-b", sdkState: "sdk-b")

        let merged = try vssMergeJson(category: "WALLET", local: phoneA, stored: phoneB)
        let payload = try JSONDecoder().decode(WalletBackupV1.self, from: merged)
        XCTAssertEqual(payload.transfers.map(\.id), ["a", "b"])
        XCTAssertEqual(payload.paykitPaymentState?.allowances?.byIdentity[identity]?.automaticSpends?.map(\.attemptId), ["spend-a", "spend-b"])

        let additions = try BackupMerge.walletAdditions(merged: merged, local: phoneA, stored: phoneB)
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
        XCTAssertTrue(try BackupMerge.walletAdditions(merged: merged, local: local, stored: stored).isEmpty)
    }

    func testAnUploadKeepsThisPhonesAttemptProofsAndSdkStateOverTheOtherCopys() async throws {
        let request = ["paymentRequestId": "finished", "counterparty": "pubkypayee"]
        let ownProof: [String: Any] = ["identity": identity, "requestId": request, "kind": "onchain", "paymentStarted": true, "proofData": "verified"]
        var localJson = try XCTUnwrap(JSONSerialization.jsonObject(with: wallet(transfer: "a", spend: "spend-a", sdkState: nil)) as? [String: Any])
        var localState = try XCTUnwrap(localJson["paykitPaymentState"] as? [String: Any])
        localState["pendingProofs"] = [ownProof]
        localJson["paykitPaymentState"] = localState
        let local = try JSONSerialization.data(withJSONObject: localJson)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: wallet(
            transfer: "a",
            spend: "spend-a",
            sdkState: "sdk-theirs"
        )) as? [String: Any])
        var state = try XCTUnwrap(json["paykitPaymentState"] as? [String: Any])
        // This phone's own attempt, finished here since, still in the other phone's copy with its proof.
        state["activeOnchainAttempt"] = ["requestId": request, "payerIdentity": identity, "txid": "tx"]
        state["pendingProofs"] = [["identity": identity, "requestId": request, "kind": "onchain"]]
        json["paykitPaymentState"] = state
        let stored = try JSONSerialization.data(withJSONObject: json)
        let merged = try vssMergeJson(category: "WALLET", local: local, stored: stored)
        let handedOver = try XCTUnwrap(JSONSerialization.jsonObject(with: merged) as? [String: Any])
        XCTAssertNotNil((handedOver["paykitPaymentState"] as? [String: Any])?["activeOnchainAttempt"])
        let writes = WrittenCopies()
        let service = try BackupService(defaults: makeIsolatedDefaults(), backupData: { _ in local }, putMerged: { _, _, merge, build in
            try await merge(stored)
            return try await writes.add(build())
        })

        let outcome = await service.triggerBackup(category: .wallet)

        XCTAssertTrue(outcome == .completed)
        let copies = await writes.copies
        let written = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(copies.first)) as? [String: Any])
        let writtenState = try XCTUnwrap(written["paykitPaymentState"] as? [String: Any])
        XCTAssertNil(writtenState["activeOnchainAttempt"])
        let proofs = try XCTUnwrap(writtenState["pendingProofs"] as? [[String: Any]])
        XCTAssertEqual(proofs.map { $0["proofData"] as? String }, ["verified"])
        XCTAssertNil(written["paykitSdkBackupState"])
    }

    func testAMetadataUploadKeepsThisPhonesSignedOutStateOverTheOtherCopysSession() throws {
        let local = try JSONSerialization.data(withJSONObject: ["version": 1, "createdAt": 1, "tagMetadata": []])
        let stored = try JSONSerialization.data(withJSONObject: [
            "version": 1, "createdAt": 2, "tagMetadata": [],
            "pubkySession": ["secret": "theirs"],
            "pubkyContactProfileOverrides": ["pubkycontact": ["name": "Theirs"]],
        ])
        let merged = try vssMergeJson(category: "METADATA", local: local, stored: stored)
        XCTAssertNotNil(try (JSONSerialization.jsonObject(with: merged) as? [String: Any])?["pubkySession"])

        let upload = try BackupMerge.keepingOwnMetadataState(merged: merged, local: local)

        let written = try XCTUnwrap(JSONSerialization.jsonObject(with: upload) as? [String: Any])
        XCTAssertNil(written["pubkySession"])
        XCTAssertNil(written["pubkyContactProfileOverrides"])
    }

    func testAnotherPhonesSparkExitInProgressTravelsButIsNotAppliedHere() throws {
        let local = try wallet(transfer: "a", spend: "spend-a", sdkState: "sdk-mine")
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: local) as? [String: Any])
        let transfers = [
            Bitkit.Transfer(id: "exit-open", type: .sparkExit, amountSats: 5000, createdAt: 2),
            Bitkit.Transfer(id: "exit-done", type: .sparkExit, amountSats: 6000, isSettled: true, createdAt: 3, settledAt: 4),
        ]
        json["transfers"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(transfers))
        let stored = try JSONSerialization.data(withJSONObject: json)

        let merged = try vssMergeJson(category: "WALLET", local: local, stored: stored)

        XCTAssertEqual(try JSONDecoder().decode(WalletBackupV1.self, from: merged).transfers.map(\.id), ["a", "exit-open", "exit-done"])
        XCTAssertEqual(try BackupMerge.walletAdditions(merged: merged, local: local, stored: stored).transfers.map(\.id), ["exit-done"])
    }

    func testAStartupWalletMergeRaisesTheReservedIndexesAndTheNextWriteStillCarriesTheOtherCopy() async throws {
        let local = try wallet(transfer: "a", spend: "spend-a", sdkState: "sdk-mine")
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: wallet(
            transfer: "a", spend: "spend-a", sdkState: "sdk-mine", usdtWallet: "usdt-theirs"
        )) as? [String: Any])
        json["privatePaykitHighestReservedReceiveIndexByAddressType"] = ["nativeSegwit": 7]
        let exit = Bitkit.Transfer(id: "exit-open", type: .sparkExit, amountSats: 5000, createdAt: 2)
        var transfers = try XCTUnwrap(json["transfers"] as? [Any])
        try transfers.append(JSONSerialization.jsonObject(with: JSONEncoder().encode(exit)))
        json["transfers"] = transfers
        let stored = try JSONSerialization.data(withJSONObject: json)
        let defaults = try makeIsolatedDefaults()
        let reservations = PrivatePaykitAddressReservationStore(defaults: defaults)
        let writes = WrittenCopies()
        let service = makeStartupService(defaults: defaults, local: local, stored: stored, reservations: reservations, writes: writes)

        let merged = await service.mergeStoredCopies(generation: 0)
        let ceilings = await reservations.backupSnapshot()
        let outcome = await service.triggerBackup(category: .wallet)

        XCTAssertTrue(merged)
        XCTAssertEqual(ceilings, ["nativeSegwit": 7])
        XCTAssertTrue(outcome == .completed)
        let copies = await writes.copies
        let written = try JSONDecoder().decode(WalletBackupV1.self, from: XCTUnwrap(copies.last))
        XCTAssertEqual(written.usdtWallet, "usdt-theirs")
        XCTAssertEqual(written.transfers.map(\.id), ["a", "exit-open"])
    }

    func testAStartupWalletMergeSkipsTheCopyThisPhoneRestored() async throws {
        let local = try wallet(transfer: "a", spend: "spend-a", sdkState: "sdk-mine")
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: local) as? [String: Any])
        json["privatePaykitHighestReservedReceiveIndexByAddressType"] = ["nativeSegwit": 7]
        let stored = try JSONSerialization.data(withJSONObject: json)
        let defaults = try makeIsolatedDefaults()
        let reservations = PrivatePaykitAddressReservationStore(defaults: defaults)
        let service = makeStartupService(defaults: defaults, local: local, stored: stored, reservations: reservations, writes: WrittenCopies())

        try await service.recordRestoredCopy(stored, version: 1, category: .wallet)
        let merged = await service.mergeStoredCopies(generation: 0)

        XCTAssertTrue(merged)
        let ceilings = await reservations.backupSnapshot()
        XCTAssertNil(ceilings)
    }

    func testAStartupWalletMergeWaitsForAPendingRestore() async throws {
        let local = try wallet(transfer: "a", spend: "spend-a", sdkState: "sdk-mine")
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: local) as? [String: Any])
        json["privatePaykitHighestReservedReceiveIndexByAddressType"] = ["nativeSegwit": 7]
        let defaults = try makeIsolatedDefaults()
        let reservations = PrivatePaykitAddressReservationStore(defaults: defaults)
        let pending = WalletBackupRestoreGate(load: { Data() }, store: { _ in }, clear: {})
        let service = try makeStartupService(
            defaults: defaults, local: local, stored: JSONSerialization.data(withJSONObject: json), reservations: reservations,
            writes: WrittenCopies(), restoreGate: pending
        )

        let merged = await service.mergeStoredCopies(generation: 0)

        XCTAssertTrue(merged)
        let ceilings = await reservations.backupSnapshot()
        XCTAssertNil(ceilings)
    }

    func testAPendingRestoreKeepsAFailedActivityMergeForRetry() async throws {
        let local = try wallet(transfer: "a", spend: "spend-a", sdkState: "sdk-mine")
        let defaults = try makeIsolatedDefaults()
        let pending = WalletBackupRestoreGate(load: { Data() }, store: { _ in }, clear: {})
        let service = makeStartupService(
            defaults: defaults, local: local, stored: local, reservations: PrivatePaykitAddressReservationStore(defaults: defaults),
            writes: WrittenCopies(), restoreGate: pending, mergeStoredCopy: { _, _, _ in throw URLError(.timedOut) }
        )

        let merged = await service.mergeStoredCopies(generation: 0)

        XCTAssertFalse(merged, "A pending wallet restore must not drop the failed activity merge's retry")
    }

    func testAMergeRetiresTheShownAddressTheOtherPhoneReservedBelowThisPhonesOwnReservation() async throws {
        let defaults = try makeIsolatedDefaults()
        let nextIndex = OSAllocatedUnfairLock(initialState: UInt32(12))
        let prefix = Env.network == .bitcoin ? "bc1qindex" : "bcrt1qindex"
        let reservations = PrivatePaykitAddressReservationStore(defaults: defaults, operations: .init(
            next: { _, _ in
                let index = nextIndex.withLock { next in
                    defer { next += 1 }
                    return next
                }
                return .init(address: "\(prefix)\(index)", index: index, keychain: .receive)
            },
            resolve: { _, index in "\(prefix)\(index)" },
            reveal: { _, index, _ in nextIndex.withLock { $0 = max($0, index + 1) } },
            isUsed: { _ in false }
        ))
        // Receive shows index 12 here, then a contact takes index 13.
        let shown = try await reservations.nextNonReservedReceiveAddress(addressType: .nativeSegwit)
        defaults.set(shown, forKey: "onchainAddress")
        let contact = try await reservations.currentOrRotatedAddress(for: "pubky3rsduhcxpw74snwyct86m38c63j3pq8x4ycqikxg64roik8yw5xg")
        XCTAssertEqual(shown, "\(prefix)12")
        XCTAssertEqual(contact, "\(prefix)13")
        XCTAssertEqual(defaults.string(forKey: "onchainAddress"), shown)
        // The other phone gave index 12 to a contact of its own and backed up.
        var json = try XCTUnwrap(
            JSONSerialization.jsonObject(with: wallet(transfer: "a", spend: "spend-a", sdkState: "sdk-mine")) as? [String: Any]
        )
        json["privatePaykitHighestReservedReceiveIndexByAddressType"] = ["nativeSegwit": 13]
        let local = try JSONSerialization.data(withJSONObject: json)
        json["privatePaykitHighestReservedReceiveIndexByAddressType"] = ["nativeSegwit": 12]
        let stored = try JSONSerialization.data(withJSONObject: json)
        let service = makeStartupService(defaults: defaults, local: local, stored: stored, reservations: reservations, writes: WrittenCopies())

        let merged = await service.mergeStoredCopies(generation: 0)
        let outcome = await service.triggerBackup(category: .wallet)

        XCTAssertTrue(merged)
        XCTAssertTrue(outcome == .completed)
        XCTAssertNotEqual(
            defaults.string(forKey: "onchainAddress"), shown, "Receive still shows index 12, which the other phone reserved for a contact"
        )
        let next = try await reservations.nextNonReservedReceiveAddress(addressType: .nativeSegwit)
        XCTAssertEqual(next, "\(prefix)14")
    }

    func testAStartupWalletMergeStillRunsWhenTheActivityMergeFails() async throws {
        let local = try wallet(transfer: "a", spend: "spend-a", sdkState: "sdk-mine")
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: local) as? [String: Any])
        json["privatePaykitHighestReservedReceiveIndexByAddressType"] = ["nativeSegwit": 7]
        let stored = try JSONSerialization.data(withJSONObject: json)
        let defaults = try makeIsolatedDefaults()
        let reservations = PrivatePaykitAddressReservationStore(defaults: defaults)
        let service = makeStartupService(
            defaults: defaults, local: local, stored: stored, reservations: reservations, writes: WrittenCopies(),
            mergeStoredCopy: { _, _, _ in throw URLError(.timedOut) }
        )

        let merged = await service.mergeStoredCopies(generation: 0)

        XCTAssertFalse(merged, "The failed activity merge must still be retried")
        let ceilings = await reservations.backupSnapshot()
        XCTAssertEqual(ceilings, ["nativeSegwit": 7], "A failed activity merge hid the index the other phone reserved")
    }

    func testAStartupWalletMergeWaitsForAWalletUploadInFlight() async throws {
        let local = try wallet(transfer: "a", spend: "spend-a", sdkState: "sdk-mine")
        let stored = try wallet(transfer: "b", spend: "spend-b", sdkState: "sdk-theirs")
        let events = WriteEvents()
        let uploading = expectation(description: "Wallet upload started")
        let (uploadGate, releaseUpload) = AsyncStream<Void>.makeStream()
        defer { releaseUpload.finish() }
        let service = try BackupService(
            defaults: makeIsolatedDefaults(),
            backupData: { _ in local },
            putMerged: { _, _, _, build in
                await events.record("upload")
                uploading.fulfill()
                for await _ in uploadGate {}
                await events.record("upload done")
                return try await Bitkit.MergedCopy.of(build(), version: 1)
            },
            applyWalletAdditions: { _ in },
            fetchBackup: { key in
                if key == BackupCategory.wallet.rawValue {
                    await events.record("startup read")
                }
                return key == BackupCategory.wallet.rawValue ? stored : nil
            }
        )

        let upload = Task { await service.triggerBackup(category: .wallet) }
        await fulfillment(of: [uploading], timeout: 2)
        let startup = Task { await service.mergeStoredCopies(generation: 0) }
        try await Task.sleep(nanoseconds: 200_000_000)
        releaseUpload.finish()
        _ = await upload.value
        _ = await startup.value

        let recorded = await events.names
        XCTAssertEqual(recorded, ["upload", "upload done", "startup read"])
    }

    private func makeStartupService(
        defaults: UserDefaults, local: Data, stored: Data, reservations: PrivatePaykitAddressReservationStore, writes: WrittenCopies,
        restoreGate: WalletBackupRestoreGate = WalletBackupRestoreGate(load: { nil }, store: { _ in }, clear: {}),
        mergeStoredCopy: @escaping BackupService.MergeStored = { _, _, _ in nil }
    ) -> BackupService {
        let storedCopy = Bitkit.MergedCopy.of(stored, version: 1)
        return BackupService(
            defaults: defaults,
            walletRestoreGate: restoreGate,
            backupData: { _ in local },
            putMerged: { _, seen, merge, build in
                if seen != storedCopy {
                    try await merge(stored)
                }
                return try await writes.add(build())
            },
            mergeStoredCopy: mergeStoredCopy,
            applyWalletAdditions: { additions in
                try await BackupService.applyMergedWallet(additions, reservations: reservations, defaults: defaults)
            },
            fetchBackup: { $0 == BackupCategory.wallet.rawValue ? stored : nil }
        )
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

    func testThisPhonesUnreadableStateFailsTheWriteInsteadOfWritingOver() async throws {
        let stored = try wallet(transfer: "b", spend: "spend-b", sdkState: "sdk-theirs")
        let writes = WrittenCopies()
        let putMerged: BackupService.PutMerged = { _, _, merge, build in
            do {
                try await merge(stored)
                XCTFail("This phone's unreadable state must not merge")
            } catch {
                guard case .Failed = Bitkit.VssMergeBridge.handlerError(for: error, isMerge: true) else {
                    XCTFail("Expected a failed write, got \(error)")
                    throw error
                }
                throw error
            }
            return try await writes.add(build())
        }
        let unreadable = DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "local allowance state"))
        let service = try BackupService(
            defaults: makeIsolatedDefaults(),
            backupData: { _ in throw unreadable },
            putMerged: putMerged,
            waitForBackupDelay: { throw CancellationError() }
        )

        let outcome = await service.triggerBackup(category: .wallet)

        XCTAssertFalse(outcome == .completed)
        let copies = await writes.copies
        XCTAssertTrue(copies.isEmpty)
    }

    func testTheReservedCeilingsAreTheStoredCopysEvenBelowThisPhonesOwn() throws {
        var localJson = try XCTUnwrap(JSONSerialization.jsonObject(with: wallet(
            transfer: "a",
            spend: "spend-a",
            sdkState: "sdk-mine"
        )) as? [String: Any])
        localJson["privatePaykitHighestReservedReceiveIndexByAddressType"] = ["nativeSegwit": 13]
        let local = try JSONSerialization.data(withJSONObject: localJson)
        var storedJson = localJson
        storedJson["privatePaykitHighestReservedReceiveIndexByAddressType"] = ["nativeSegwit": 12]
        let stored = try JSONSerialization.data(withJSONObject: storedJson)

        let merged = try vssMergeJson(category: "WALLET", local: local, stored: stored)
        let additions = try BackupMerge.walletAdditions(merged: merged, local: local, stored: stored)

        XCTAssertEqual(additions.reservedReceiveIndexCeilings, ["nativeSegwit": 12], "The other phone's ceiling, not the merged maximum")
    }

    /// One phone's upload: it merges the other's `stored` copy, and returns what is stored then. `paid` is the highest index
    /// that received coins, which v3.2.1 does not write.
    private func upload(
        paid: UInt32?, reservations: PrivatePaykitAddressReservationStore, defaults: UserDefaults, stored: Data?
    ) async throws -> Data {
        let base = try wallet(transfer: "a", spend: "spend-a", sdkState: "sdk")
        let build: @Sendable () async throws -> Data = {
            var reserved = await reservations.backupSnapshot() ?? [:]
            if let paid {
                reserved["nativeSegwit"] = max(reserved["nativeSegwit"] ?? 0, paid)
            }
            var json = try XCTUnwrap(JSONSerialization.jsonObject(with: base) as? [String: Any])
            json["privatePaykitHighestReservedReceiveIndexByAddressType"] = reserved.isEmpty ? nil : reserved
            return try JSONSerialization.data(withJSONObject: json)
        }
        let writes = WrittenCopies()
        let service = BackupService(
            defaults: defaults,
            backupData: { _ in try await build() },
            putMerged: { _, _, merge, build in
                if let stored {
                    try await merge(stored)
                }
                return try await writes.add(build())
            },
            applyWalletAdditions: { try await BackupService.applyMergedWallet($0, reservations: reservations, defaults: defaults) }
        )
        let outcome = await service.triggerBackup(category: .wallet)
        XCTAssertTrue(outcome == .completed)
        let copies = await writes.copies
        return try XCTUnwrap(copies.last)
    }

    /// The first phone has this version and the second one v3.2.1.
    func testTwoPhonesOnOneSeedDoNotChangeEachOthersReceiveAddressWithoutEnd() async throws {
        let phones = try [makeIsolatedDefaults(), makeIsolatedDefaults()]
        let stores = phones.map { PrivatePaykitAddressReservationStore(defaults: $0) }
        var stored: Data?
        var changes = [0, 0]
        func takeTurns(_ count: Int, paid: UInt32?) async throws {
            for turn in 0 ..< count {
                let phone = turn % 2
                phones[phone].set("bcrt1qshown", forKey: "onchainAddress")
                stored = try await upload(paid: phone == 0 ? paid : nil, reservations: stores[phone], defaults: phones[phone], stored: stored)
                changes[phone] += phones[phone].string(forKey: "onchainAddress") == nil ? 1 : 0
            }
        }

        try await takeTurns(6, paid: nil)
        XCTAssertEqual(changes, [0, 0], "nothing was paid")
        try await takeTurns(10, paid: 8)
        XCTAssertEqual(changes, [1, 1], "once for the payment")
        let last = try JSONDecoder().decode(WalletBackupV1.self, from: XCTUnwrap(stored))
        XCTAssertEqual(last.privatePaykitHighestReservedReceiveIndexByAddressType, ["nativeSegwit": 8])
    }

    func testAReservedIndexZeroCountsWhenThisPhoneHasNone() async throws {
        let local = try wallet(transfer: "a", spend: "spend-a", sdkState: "sdk-mine")
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: local) as? [String: Any])
        json["privatePaykitHighestReservedReceiveIndexByAddressType"] = ["nativeSegwit": 0]
        let stored = try JSONSerialization.data(withJSONObject: json)

        let merged = try vssMergeJson(category: "WALLET", local: local, stored: stored)
        let additions = try BackupMerge.walletAdditions(merged: merged, local: local, stored: stored)
        XCTAssertEqual(additions.reservedReceiveIndexCeilings, ["nativeSegwit": 0])

        let store = try PrivatePaykitAddressReservationStore(defaults: makeIsolatedDefaults())
        await store.mergeBackup(["nativeSegwit": 0], legacyPublicAddresses: [])
        let snapshot = await store.backupSnapshot()
        XCTAssertEqual(snapshot, ["nativeSegwit": 0])
    }

    func testATransferTheOtherPhoneSettledSettlesThePendingOneHeldHere() throws {
        let local = try wallet(transfer: "a", spend: "spend-a", sdkState: "sdk-mine")
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: local) as? [String: Any])
        let pending = try XCTUnwrap(JSONDecoder().decode(WalletBackupV1.self, from: local).transfers.first)
        let settled = Bitkit.Transfer(
            id: pending.id, type: pending.type, amountSats: pending.amountSats, isSettled: true, createdAt: pending.createdAt, settledAt: 9
        )
        json["transfers"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode([settled]))
        let stored = try JSONSerialization.data(withJSONObject: json)

        let merged = try vssMergeJson(category: "WALLET", local: local, stored: stored)
        let additions = try BackupMerge.walletAdditions(merged: merged, local: local, stored: stored)

        XCTAssertEqual(additions.transfers.map(\.isSettled), [true])
        let transfers = try Bitkit.TransferStorage(defaults: makeIsolatedDefaults())
        let detailed = Bitkit.Transfer(
            id: pending.id, type: pending.type, amountSats: pending.amountSats, channelId: "mine", createdAt: pending.createdAt
        )
        try transfers.insert(detailed)
        try transfers.insertMissingOrSettled(additions.transfers)
        XCTAssertEqual(try transfers.getAll().map(\.isSettled), [true])
        // Only the settled fields change: this phone's details stay.
        XCTAssertEqual(try transfers.getAll().first?.channelId, "mine")
        XCTAssertEqual(try transfers.getAll().first?.settledAt, 9)
        // A replay, or the pending copy coming back, leaves the settled one.
        try transfers.insertMissingOrSettled([pending, settled])
        XCTAssertEqual(try transfers.getAll().map(\.isSettled), [true])
    }

    func testAForceCloseThisNodeStillSweepsStaysPendingWhenTheOtherPhoneCallsItSettled() throws {
        let transfers = try Bitkit.TransferStorage(defaults: makeIsolatedDefaults())
        let mine = Bitkit.Transfer(id: "fc", type: .forceClose, amountSats: 75000, channelId: "chan-x", createdAt: 1)
        try transfers.insert(mine)
        // The other phone's node has no balance for chan-x, so its sync settled the imported row.
        let theirs = Bitkit.Transfer(
            id: "fc", type: .forceClose, amountSats: 75000, channelId: "chan-x", isSettled: true, createdAt: 1, settledAt: 9
        )

        // This node still holds chan-x's pending sweep.
        try transfers.insertMissingOrSettled([theirs], claimedChannelIds: ["chan-x"])

        XCTAssertEqual(try transfers.getAll().map(\.isSettled), [false])
    }

    func testAChannelTransferStaysPendingWhileThisNodesBalancesAreUnknown() throws {
        let transfers = try Bitkit.TransferStorage(defaults: makeIsolatedDefaults())
        let mine = Bitkit.Transfer(id: "cc", type: .coopClose, amountSats: 50000, channelId: "chan-y", createdAt: 1)
        try transfers.insert(mine)
        let theirs = Bitkit.Transfer(
            id: "cc", type: .coopClose, amountSats: 50000, channelId: "chan-y", isSettled: true, createdAt: 1, settledAt: 9
        )

        try transfers.insertMissingOrSettled([theirs], claimedChannelIds: nil)

        XCTAssertEqual(try transfers.getAll().map(\.isSettled), [false])
    }

    func testASparkExitRunningHereStaysPendingWhenTheOtherPhoneCallsItSettled() throws {
        let local = try wallet(transfer: "a", spend: "spend-a", sdkState: "sdk-mine")
        var localJson = try XCTUnwrap(JSONSerialization.jsonObject(with: local) as? [String: Any])
        let exit = Bitkit.Transfer(id: "exit", type: .sparkExit, amountSats: 1000, createdAt: 1)
        localJson["transfers"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode([exit]))
        let mine = try JSONSerialization.data(withJSONObject: localJson)
        let settled = Bitkit.Transfer(id: "exit", type: .sparkExit, amountSats: 1000, isSettled: true, createdAt: 1, settledAt: 9)
        localJson["transfers"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode([settled]))
        let stored = try JSONSerialization.data(withJSONObject: localJson)

        let merged = try vssMergeJson(category: "WALLET", local: mine, stored: stored)
        let additions = try BackupMerge.walletAdditions(merged: merged, local: mine, stored: stored)

        XCTAssertEqual(additions.transfers.map(\.id), [])
    }

    func testAppliedWalletAdditionsInsertOnlyMissingTransfersAndMergeChecksThroughTheExecutor() async throws {
        let defaults = try makeIsolatedDefaults()
        let transfers = Bitkit.TransferStorage(defaults: defaults)
        let mine = Bitkit.Transfer(id: "a", type: .toSpending, amountSats: 1000, createdAt: 1)
        try transfers.insert(mine)
        let allowances = AllowanceStore()
        var own = PaykitAllowanceLocalState()
        own.ledgerRevisionFloor = 3
        try allowances.save(own, identity: identity)
        var theirs = PaykitAllowanceLocalState()
        theirs.ledgerRevisionFloor = 7
        theirs.endedAllowanceIds = ["ended"]
        theirs.automaticSpends = [PaykitAllowanceLocalState.AutomaticSpend(
            attemptId: "spend-b", counterparty: "pubkypayee", allowanceId: "allowance", amountSats: 5, admittedAt: Date(timeIntervalSince1970: 1)
        )]
        var additions = BackupMerge.WalletAdditions()
        additions.transfers = [
            Bitkit.Transfer(id: "a", type: .toSavings, amountSats: 1, createdAt: 2),
            Bitkit.Transfer(id: "b", type: .toSpending, amountSats: 2000, createdAt: 3),
        ]
        additions.reservedReceiveIndexCeilings = ["nativeSegwit": 4]
        additions.highestWatchOnlyAccountIndexes = ["1": 2]
        additions.allowanceChecks = [identity: theirs]
        additions.sentReceipts = [identity: ["receipt"]]
        let reservations = PrivatePaykitAddressReservationStore(defaults: defaults)
        let receipts = PaykitOutboundDeliveryLog(defaults: defaults)

        try await BackupService.applyMergedWallet(
            additions,
            transfers: transfers,
            reservations: reservations,
            allowances: PaykitAllowanceExecutor(store: allowances),
            receipts: receipts,
            defaults: defaults
        )

        let stored = try transfers.getAll()
        XCTAssertEqual(stored.map(\.id), ["a", "b"])
        XCTAssertEqual(stored.first?.type, mine.type)
        let ceilings = await reservations.backupSnapshot()
        XCTAssertEqual(ceilings, ["nativeSegwit": 4])
        XCTAssertEqual(try WatchOnlyAccountStore.backupSnapshot(defaults: defaults).allocationState.highestAccountIndexByWallet, ["1": 2])
        let checks = try allowances.load(identity: identity)
        XCTAssertEqual(checks.ledgerRevisionFloor, 7)
        XCTAssertEqual(checks.endedAllowanceIds, ["ended"])
        XCTAssertEqual(checks.automaticSpends.map(\.attemptId), ["spend-b"])
        XCTAssertTrue(receipts.isSent(identity: identity, receiptId: "receipt"))
    }

    @MainActor
    func testTheMetadataCacheAndWalletNamesMergeByTheirRules() throws {
        let cache = try JSONSerialization.jsonObject(with: JSONEncoder().encode(SettingsViewModel.shared.getAppCacheData())) as? [String: Any]
        var mine = try XCTUnwrap(cache)
        mine["hasSeenShopIntro"] = false
        mine["backupIgnoreTimestamp"] = 10.0
        mine["dismissedSuggestions"] = ["backup"]
        mine["onchainAddress"] = "bcrt1qmine"
        var theirs = mine
        theirs["hasSeenShopIntro"] = true
        theirs["backupIgnoreTimestamp"] = 20.0
        theirs["dismissedSuggestions"] = ["pin"]
        theirs["onchainAddress"] = "bcrt1qtheirs"
        let local = try JSONSerialization.data(withJSONObject: ["cache": mine, "hwWalletNames": ["jade-1": "Mine"]])
        let stored = try JSONSerialization.data(withJSONObject: ["cache": theirs, "hwWalletNames": ["jade-1": "Theirs", "jade-2": "Other"]])

        let merged = try BackupService.mergedCacheAndNames(local: local, stored: stored)

        let mergedCache = try XCTUnwrap(merged.cache)
        XCTAssertTrue(mergedCache.hasSeenShopIntro)
        XCTAssertEqual(mergedCache.backupIgnoreTimestamp, 20)
        XCTAssertEqual(Set(mergedCache.dismissedSuggestions), ["backup", "pin"])
        XCTAssertEqual(merged.hwWalletNames, ["jade-1": "Mine", "jade-2": "Other"])
    }

    func testTheNewestRenameOfAWalletBothPhonesHoldWinsTheMerge() throws {
        let local = try JSONSerialization.data(withJSONObject: [
            "hwWalletNames": ["jade-1": "Mine"],
            "hwWalletRenames": ["jade-1": ["name": "Mine", "updatedAt": 10]],
        ])
        let stored = try JSONSerialization.data(withJSONObject: [
            "hwWalletNames": ["jade-1": "Theirs"],
            "hwWalletRenames": ["jade-1": ["name": "Theirs", "updatedAt": 20]],
        ])

        let merged = try BackupService.mergedCacheAndNames(local: local, stored: stored)

        XCTAssertEqual(merged.hwWalletRenames, ["jade-1": HwWalletRename(name: "Theirs", updatedAt: 20)])
        XCTAssertEqual(merged.hwWalletNames, ["jade-1": "Theirs"])
    }

    @MainActor
    func testAMergedCacheRaisesOnlyItsRuleFieldsAndReloadsTheDismissedSuggestions() async throws {
        snapshotAppDefaultsDomain()
        let defaults = UserDefaults.standard
        defaults.set(false, forKey: "hasSeenShopIntro")
        defaults.set(30.0, forKey: "backupIgnoreTimestamp")
        defaults.set(["backup"], forKey: "dismissedSuggestions")
        let suggestions = SuggestionsManager()
        var cache = try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(SettingsViewModel.shared.getAppCacheData())) as? [String: Any]
        )
        cache["hasSeenShopIntro"] = true
        cache["backupIgnoreTimestamp"] = 20.0
        cache["dismissedSuggestions"] = ["backup", "pin"]
        let merged = try JSONDecoder().decode(AppCacheData.self, from: JSONSerialization.data(withJSONObject: cache))
        let reloaded = expectation(description: "dismissed suggestions reloaded")
        let subscription = suggestions.$dismissedIds.dropFirst().sink {
            if $0.contains("pin") {
                reloaded.fulfill()
            }
        }

        XCTAssertTrue(SettingsViewModel.shared.mergeAppCacheData(merged))

        await fulfillment(of: [reloaded], timeout: 2)
        subscription.cancel()
        XCTAssertTrue(defaults.bool(forKey: "hasSeenShopIntro"))
        XCTAssertEqual(defaults.double(forKey: "backupIgnoreTimestamp"), 30)
        XCTAssertEqual(defaults.stringArray(forKey: "dismissedSuggestions"), ["backup", "pin"])
        XCTAssertFalse(SettingsViewModel.shared.mergeAppCacheData(merged))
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
        let additions = try BackupMerge.walletAdditions(merged: merged, local: local, stored: stored)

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

        try await service.recordRestoredCopy(restored, version: nil, category: .wallet)
        let outcome = await service.triggerBackup(category: .wallet)

        XCTAssertTrue(outcome == .completed)
        let copies = await seen.copies
        XCTAssertEqual(copies.count, 1)
    }

    func testReservedIndexesOnlyRiseAndAnUnchangedMergeKeepsTheReceiveAddress() async throws {
        let defaults = try makeIsolatedDefaults()
        let store = PrivatePaykitAddressReservationStore(defaults: defaults)
        defaults.set("bcrt1qcached", forKey: "onchainAddress")
        defaults.set("bitcoin:bcrt1qcached", forKey: "bip21")
        let invalidated = expectation(description: "receive address invalidated")
        let subscription = PrivatePaykitAddressReservationStore.receiveAddressInvalidatedPublisher
            .filter { $0.store == ObjectIdentifier(store) }
            .sink { cleared in
                // The request as it was cached, for its tags.
                XCTAssertEqual(cleared.address, "bcrt1qcached")
                XCTAssertEqual(cleared.bip21, "bitcoin:bcrt1qcached")
                invalidated.fulfill()
            }

        await store.mergeBackup(["nativeSegwit": 5], legacyPublicAddresses: ["bcrt1qlegacy"])
        await fulfillment(of: [invalidated], timeout: 1)
        subscription.cancel()
        XCTAssertNil(defaults.string(forKey: "bip21"))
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

    private func wallet(transfer: String, spend: String, sdkState: String?, usdtWallet: String? = nil) throws -> Data {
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

/// Allowance state in memory, for an executor that merges into it.
private final class AllowanceStore: PaykitAllowanceStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var states: [String: PaykitAllowanceLocalState] = [:]

    func load(identity: String) throws -> PaykitAllowanceLocalState {
        lock.withLock { states[identity] ?? PaykitAllowanceLocalState() }
    }

    func save(_ state: PaykitAllowanceLocalState, identity: String) throws {
        lock.withLock { states[identity] = state }
    }

    func isPausedAfterRestore() throws -> Bool {
        false
    }

    func setPausedAfterRestore(_: Bool) throws {}
}

/// The bytes each merged write was handed to store, answered with the next version.
private actor WrittenCopies {
    var copies: [Data] = []

    func add(_ data: Data) -> Bitkit.MergedCopy {
        copies.append(data)
        return Bitkit.MergedCopy.of(data, version: Int64(copies.count))
    }
}

private actor WriteEvents {
    var names: [String] = []

    func record(_ name: String) {
        names.append(name)
    }
}
