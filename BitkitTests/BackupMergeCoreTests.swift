@testable import Bitkit
import BitkitCore
import Combine
import SQLite3
import VssRustClientFfi
import XCTest

/// Covers the core-queue steps a merge of another device's backup writes through, against a real Core database.
final class BackupMergeCoreTests: XCTestCase {
    private let database = FileManager.default.temporaryDirectory
        .appendingPathComponent("BackupMergeCoreTests-\(UUID().uuidString)", isDirectory: true)

    override func setUp() async throws {
        try await super.setUp()
        _ = Bitkit.CoreService.shared
        await drainCoreServiceQueue()
        try FileManager.default.createDirectory(at: database, withIntermediateDirectories: true)
        _ = try initDb(basePath: database.path)
    }

    override func tearDown() async throws {
        await VssBackupClient.shared.reset()
        await drainCoreServiceQueue()
        await repointCoreToAppStorage()
        try? FileManager.default.removeItem(at: database)
        try await super.tearDown()
    }

    func testAPaykitPaymentThatWasNotMadeLeavesTheEarlierPaymentsTags() async throws {
        let (activity, tags) = (Bitkit.CoreService.shared.activity, PaykitPaymentTags.live)
        let none = tags.save(["Rent"], "aa")
        XCTAssertNil(none)

        let earlier = tags.save(["Food"], "aa")
        await tags.restore(earlier, "aa")
        let kept = try await activity.getPreActivityMetadata(searchKey: "aa")
        XCTAssertEqual(kept?.tags, ["Rent"])

        await tags.restore(nil, "aa")
        let dropped = try await activity.getPreActivityMetadata(searchKey: "aa")
        XCTAssertNil(dropped)
    }

    func testPreActivityTagResetRequiresOwnershipOnTheCoreQueue() async throws {
        let activity = Bitkit.CoreService.shared.activity
        let paymentId = "receive-tag-reset"
        try await activity.addPreActivityMetadata(receive(paymentId: paymentId, address: "bc1qtest", createdAt: 1, tags: ["existing"]))

        try await activity.mutateReceiveMetadataTags(paymentId: nil, address: "bc1qtest", mutation: .reset, isCurrent: { false })
        let retained = try await activity.getPreActivityMetadata(searchKey: paymentId)
        XCTAssertEqual(retained?.tags, ["existing"])

        try await activity.mutateReceiveMetadataTags(paymentId: nil, address: "bc1qtest", mutation: .reset, isCurrent: { true })
        let reset = try await activity.getPreActivityMetadata(searchKey: paymentId)
        XCTAssertEqual(reset?.tags, [])
    }

    func testStoredNoteFillsOnlyAnEmptyNoteAndKeepsTheStatus() async throws {
        let activity = Bitkit.CoreService.shared.activity
        try await activity.insert(lightning(id: "ln1", message: "", status: .succeeded))
        try await activity.insert(lightning(id: "ln2", message: "tea", status: .succeeded))

        let storedEmpty = try await activity.setStoredNoteIfEmpty(id: "ln1", walletId: WalletScope.default, note: "lunch")
        let storedOver = try await activity.setStoredNoteIfEmpty(id: "ln2", walletId: WalletScope.default, note: "coffee")

        XCTAssertTrue(storedEmpty)
        XCTAssertFalse(storedOver)
        guard case let .lightning(first) = try await activity.getActivity(id: "ln1"),
              case let .lightning(second) = try await activity.getActivity(id: "ln2")
        else { return XCTFail("missing activities") }
        XCTAssertEqual(first.message, "lunch")
        XCTAssertEqual(first.status, .succeeded)
        XCTAssertEqual(second.message, "tea")
    }

    /// The node of this phone stores a payment the other phone made, but only that one knows whom it paid.
    func testAPaymentWithoutAContactTakesTheOneAnotherPhoneBackedUp() async throws {
        let activity = Bitkit.CoreService.shared.activity
        let removed = "ln-removed"
        defer { activity.setContactDetached(false, activityId: removed, walletId: WalletScope.default) }
        try await activity.upsertList([
            paid(lightning(id: "ln1", message: "", status: .succeeded)), paid(receipt(id: "tx1", address: "bc1q1", timestamp: 1)),
            paid(lightning(id: "ln2", message: "", status: .succeeded), contact: "pubkyown"),
            paid(lightning(id: removed, message: "", status: .succeeded)), paid(lightning(id: "ln3", message: "", status: .succeeded)),
        ])
        activity.setContactDetached(true, activityId: removed, walletId: WalletScope.default)
        let stored = ActivityBackupV1(version: 1, createdAt: 1, activities: [
            paid(lightning(id: "ln1", message: "", status: .pending), contact: "pubkya"),
            paid(receipt(id: "tx1", address: "bc1q1", timestamp: 1), id: "payment", contact: "pubkyb"),
            paid(lightning(id: "ln2", message: "", status: .succeeded), contact: "pubkyother"),
            paid(lightning(id: removed, message: "", status: .succeeded), contact: "pubkyother"),
            paid(lightning(id: "ln3", message: "", status: .succeeded)),
        ], activityTags: [], closedChannels: [])

        let hasChanged = try await BackupMerge.mergeActivities(stored, activity: activity)
        let changesAgain = try await BackupMerge.mergeActivities(stored, activity: activity)

        XCTAssertTrue(hasChanged)
        XCTAssertFalse(changesAgain)
        for (id, contact) in [("ln1", "pubkya"), ("tx1", "pubkyb"), ("ln2", "pubkyown"), (removed, nil), ("ln3", nil)] as [(String, String?)] {
            switch try await activity.getActivity(id: id) {
            case let .lightning(payment):
                XCTAssertEqual(payment.contact, contact, id)
                XCTAssertEqual(payment.status, .succeeded, id)
            case let .onchain(payment): XCTAssertEqual(payment.contact, contact, id)
            case nil: XCTFail("Missing \(id)")
            }
        }
        let count = try await activity.get().count
        XCTAssertEqual(count, 5)
    }

    func testMetadataMergeBuildsOnTheRowsReadInTheSameStep() async throws {
        let activity = Bitkit.CoreService.shared.activity
        try await activity.upsertPreActivityMetadata([metadata(paymentId: "p1", tags: ["food"])])

        let wrote = try await activity.mergePreActivityMetadata { local, _ in
            local.map { row in
                var merged = row
                merged.tags += ["rent"]
                return merged
            }
        }

        XCTAssertTrue(wrote)
        let rows = try await activity.getAllPreActivityMetadata()
        XCTAssertEqual(rows.map(\.tags), [["food", "rent"]])
    }

    func testMovingKeptJadeTagsDropsBlankTags() async throws {
        let activity = Bitkit.CoreService.shared.activity
        try await activity.insert(lightning(id: "ln1", message: "", status: .succeeded))
        var paid = metadata(paymentId: "ln1", tags: ["food", " "])
        paid.walletId = "jade:legacy"
        var pending = metadata(paymentId: "p2", tags: ["rent", ""])
        pending.walletId = "jade:legacy"
        try await activity.upsertPreActivityMetadata([paid, pending])

        try await activity.movePreActivityMetadata(fromWalletId: "jade:legacy", toWalletId: WalletScope.default)

        let activityTags = try await activity.tags(forActivity: "ln1")
        XCTAssertEqual(activityTags, ["food"])
        let rows = try await activity.getAllPreActivityMetadata()
        XCTAssertEqual(rows.map(\.walletId), [WalletScope.default])
        XCTAssertEqual(rows.map(\.tags), [["rent"]])
    }

    func testInsertMissingKeepsARowStoredMeanwhile() async throws {
        let activity = Bitkit.CoreService.shared.activity
        try await activity.insert(lightning(id: "ln1", message: "", status: .succeeded))

        try await activity.insertMissing([
            lightning(id: "ln1", message: "", status: .pending),
            lightning(id: "ln2", message: "", status: .pending),
        ])

        guard case let .lightning(kept) = try await activity.getActivity(id: "ln1"),
              case let .lightning(added) = try await activity.getActivity(id: "ln2")
        else { return XCTFail("missing activities") }
        XCTAssertEqual(kept.status, .succeeded)
        XCTAssertEqual(added.status, .pending)
    }

    func testMetadataMergePutsARowWhoseActivityIsHereOntoIt() async throws {
        let activity = Bitkit.CoreService.shared.activity
        try await activity.insert(lightning(id: "ln1", message: "", status: .succeeded))
        let rows = [metadata(paymentId: "ln1", tags: ["rent"]), metadata(paymentId: "ln2", tags: [])]
        var used: [String] = []

        let changed = try await activity.mergePreActivityMetadata { _, applyToActivity in
            used = try rows.filter(applyToActivity).map(\.paymentId)
            return []
        }

        XCTAssertFalse(changed)
        XCTAssertEqual(used, ["ln1"])
        let tags = try await activity.tags(forActivity: "ln1", walletId: WalletScope.default)
        XCTAssertEqual(tags, ["rent"])
    }

    func testARestoredRowPutsItsTagsOntoAnActivityAlreadyRestored() async throws {
        let activity = Bitkit.CoreService.shared.activity
        try await activity.insert(lightning(id: "ln1", message: "", status: .succeeded))
        try await activity.insert(lightning(id: "ln2", message: "", status: .succeeded))
        var receive = metadata(paymentId: "ln2", tags: ["salary"])
        receive.isReceive = true
        let rows = [metadata(paymentId: "ln1", tags: ["", "rent"]), receive, metadata(paymentId: "ln3", tags: ["gift"])]
        try await activity.upsertPreActivityMetadata(BackupMerge.withoutBlankTags(rows))

        try await activity.copyPreActivityTagsToActivities(BackupMerge.withoutBlankTags(rows))

        let sent = try await activity.tags(forActivity: "ln1", walletId: WalletScope.default)
        let received = try await activity.tags(forActivity: "ln2", walletId: WalletScope.default)
        XCTAssertEqual(sent, ["rent"])
        XCTAssertEqual(received, ["salary"])
        // The send's row stays for the send check, the receive's goes as Core drops it, and an unmatched row waits.
        let kept = try await activity.getAllPreActivityMetadata().map(\.paymentId).sorted()
        XCTAssertEqual(kept, ["ln1", "ln3"])
    }

    func testARestoredReceiveRowFindsTheOnlyReceiptAtItsAddress() async throws {
        let activity = Bitkit.CoreService.shared.activity
        try await activity.insert(receipt(id: "tx1", address: "bc1qone", timestamp: 20))
        try await activity.insert(receipt(id: "tx2", address: "bc1qtwo", timestamp: 20))
        try await activity.insert(receipt(id: "tx3", address: "bc1qtwo", timestamp: 30))
        // A confirmed receipt can carry its block's time, earlier than the request.
        try await activity.insert(receipt(id: "tx4", address: "bc1qblock", timestamp: 5))
        try await activity.insert(receipt(id: "tx5", address: "bc1qandroid", timestamp: 1_700_000_100))
        let rows = [
            receive(paymentId: "inv1", address: "bc1qone", createdAt: 10, tags: ["salary"]),
            receive(paymentId: "inv2", address: "bc1qtwo", createdAt: 10, tags: ["gift"]),
            receive(paymentId: "inv3", address: "bc1qblock", createdAt: 10, tags: ["rent"]),
            // Android writes a row's time in milliseconds.
            receive(paymentId: "inv4", address: "bc1qandroid", createdAt: 1_700_000_000_000, tags: ["food"]),
        ]
        try await activity.upsertPreActivityMetadata(rows)

        try await activity.copyPreActivityTagsToActivities(rows)

        for (id, tags) in [("tx1", ["salary"]), ("tx4", ["rent"]), ("tx5", ["food"])] {
            let matched = try await activity.tags(forActivity: id, walletId: WalletScope.default)
            XCTAssertEqual(matched, tags, id)
        }
        // Two receipts at one address leave the row for Core to apply.
        for id in ["tx2", "tx3"] {
            let tags = try await activity.tags(forActivity: id, walletId: WalletScope.default)
            XCTAssertEqual(tags, [], id)
        }
        let kept = try await activity.getAllPreActivityMetadata().map(\.paymentId).sorted()
        XCTAssertEqual(kept, ["inv2"])
    }

    func testAMergedReceiveRowGoesOntoTheOnlyReceiptAtItsAddress() async throws {
        let activity = Bitkit.CoreService.shared.activity
        try await activity.insert(receipt(id: "tx1", address: "bc1qone", timestamp: 20))
        try await activity.insert(receipt(id: "tx2", address: "bc1qtwo", timestamp: 20))
        try await activity.insert(receipt(id: "tx3", address: "bc1qtwo", timestamp: 30))
        // A confirmed receipt can carry its block's time, earlier than the request.
        try await activity.insert(receipt(id: "tx4", address: "bc1qblock", timestamp: 5))
        try await activity.insert(receipt(id: "tx5", address: "bc1qandroid", timestamp: 1_700_000_100))
        let rows = [
            receive(paymentId: "inv1", address: "bc1qone", createdAt: 10, tags: ["salary"]),
            receive(paymentId: "inv2", address: "bc1qtwo", createdAt: 10, tags: ["gift"]),
            receive(paymentId: "inv3", address: "bc1qblock", createdAt: 10, tags: ["rent"]),
            // Android writes a row's time in milliseconds.
            receive(paymentId: "inv4", address: "bc1qandroid", createdAt: 1_700_000_000_000, tags: ["food"]),
        ]
        var used: [String] = []

        _ = try await activity.mergePreActivityMetadata { _, applyToActivity in
            used = try rows.filter(applyToActivity).map(\.paymentId)
            return []
        }

        XCTAssertEqual(used, ["inv1", "inv3", "inv4"])
        let tags = try await activity.tags(forActivity: "tx1", walletId: WalletScope.default)
        XCTAssertEqual(tags, ["salary"])
    }

    func testAStoredReceiveRowFoldedIntoTheRowForItsAddressAddsNoActivityUpload() async throws {
        let activity = Bitkit.CoreService.shared.activity
        try await activity.upsertPreActivityMetadata([receive(paymentId: "inv-here", address: "bc1qnext", createdAt: 1, tags: ["food"])])
        let writes = WriteLog()
        let store = FakeStore(mergesCopy: false)
        let service = try mergingService(
            stored: [receive(paymentId: "inv-there", address: "bc1qnext", createdAt: 1, tags: ["rent"])],
            writes: writes,
            store: store
        )
        _ = await service.triggerBackup(category: .metadata)
        await writes.clear()
        store.mergesCopy = true

        let outcome = await service.triggerBackup(category: .metadata)

        XCTAssertTrue(outcome == .completed)
        let written = await writes.keys
        XCTAssertEqual(written, [BackupCategory.metadata.rawValue])
        let rows = try await activity.getAllPreActivityMetadata()
        XCTAssertEqual(rows.map(\.paymentId), ["inv-here"])
        XCTAssertEqual(rows.map(\.tags), [["food", "rent"]])
        service.setWiping(true)
        await service.stopObservingBackups()
    }

    func testAMetadataWriteUploadsTheActivityBackupWhenAPaymentTakesTheRowAStoredRowFoldedInto() async throws {
        let activity = Bitkit.CoreService.shared.activity
        try await activity.upsertPreActivityMetadata([receive(paymentId: "inv-here", address: "bc1qnext", createdAt: 1, tags: [])])
        let writes = WriteLog()
        let store = FakeStore(mergesCopy: false)
        let service = try mergingService(
            stored: [receive(paymentId: "inv-there", address: "bc1qnext", createdAt: 1, tags: ["rent"])],
            writes: writes,
            store: store
        )
        _ = await service.triggerBackup(category: .metadata)
        await writes.clear()
        store.mergesCopy = true
        store.beforeMetadataBuild = { [self] in
            try await activity.insert(lightning(id: "inv-here", message: "", status: .succeeded))
        }

        let outcome = await service.triggerBackup(category: .metadata)

        XCTAssertTrue(outcome == .completed)
        let written = await writes.keys
        XCTAssertEqual(written, [BackupCategory.activity.rawValue, BackupCategory.metadata.rawValue])
        service.setWiping(true)
        await service.stopObservingBackups()
    }

    func testTheStartupMergeMergesMetadataPastAnUnreadableActivityCopy() async throws {
        let activity = Bitkit.CoreService.shared.activity
        let tag = metadata(paymentId: "ln8-\(UUID().uuidString)", tags: ["rent"])
        try await activity.insert(lightning(id: tag.paymentId, message: "", status: .succeeded))
        let service = try mergingService(stored: [tag], writes: WriteLog(), getStoredBackup: { key in
            if key == BackupCategory.activity.rawValue {
                return VssItem(key: key, value: Data("not a backup".utf8), version: 1)
            }
            guard key == BackupCategory.metadata.rawValue else { return nil }
            return try VssItem(key: key, value: self.metadataCopy([tag], createdAt: 3), version: 1)
        })

        let merged = await service.mergeStoredCopies(generation: 0)

        XCTAssertFalse(merged)
        let tags = try await activity.tags(forActivity: tag.paymentId, walletId: WalletScope.default)
        XCTAssertEqual(tags, ["rent"])
        service.setWiping(true)
        await service.stopObservingBackups()
    }

    func testMetadataMergeUsesARowWhoseTagsTheActivityHasWithoutAddingThemAgain() async throws {
        let activity = Bitkit.CoreService.shared.activity
        try await activity.insert(lightning(id: "ln1", message: "", status: .succeeded))
        try await activity.appendTags(toActivity: "ln1", ["rent"], walletId: WalletScope.default)
        let rows = [metadata(paymentId: "ln1", tags: ["rent"])]
        var used: [String] = []

        _ = try await activity.mergePreActivityMetadata { _, applyToActivity in
            used = try rows.filter(applyToActivity).map(\.paymentId)
            return []
        }

        XCTAssertEqual(used, ["ln1"])
        let tags = try await activity.tags(forActivity: "ln1", walletId: WalletScope.default)
        XCTAssertEqual(tags, ["rent"])
    }

    func testMetadataMergeDropsBlankTagsWhenPuttingARowOntoItsActivity() async throws {
        let activity = Bitkit.CoreService.shared.activity
        try await activity.insert(lightning(id: "ln1", message: "", status: .succeeded))
        try await activity.insert(lightning(id: "ln2", message: "", status: .succeeded))

        _ = try await BackupMerge.mergeTagMetadata([metadata(paymentId: "ln1", tags: ["", "rent"])], activity: activity)
        _ = try await BackupMerge.mergeTagMetadata([metadata(paymentId: "ln2", tags: [" "])], activity: activity)

        let tags = try await activity.tags(forActivity: "ln1", walletId: WalletScope.default)
        let blank = try await activity.tags(forActivity: "ln2", walletId: WalletScope.default)
        XCTAssertEqual(tags, ["rent"])
        XCTAssertEqual(blank, [])
    }

    func testMetadataMergeDropsBlankTagsFromARowKeptForAPaymentStillToCome() async throws {
        let activity = Bitkit.CoreService.shared.activity

        _ = try await BackupMerge.mergeTagMetadata([metadata(paymentId: "p1", tags: ["", "rent", " "])], activity: activity)

        let rows = try await activity.getAllPreActivityMetadata()
        XCTAssertEqual(rows.map(\.tags), [["rent"]])
    }

    func testAMetadataWriteUploadsTheActivityBackupBeforeItDropsAMovedTagRow() async throws {
        let activity = Bitkit.CoreService.shared.activity
        try await activity.insert(lightning(id: "ln1", message: "", status: .succeeded))
        let writes = WriteLog()
        let store = FakeStore(mergesCopy: false)
        let service = try mergingService(stored: [metadata(paymentId: "ln1", tags: ["rent"])], writes: writes, store: store)
        _ = await service.triggerBackup(category: .metadata)
        await writes.clear()
        store.mergesCopy = true

        let outcome = await service.triggerBackup(category: .metadata)

        XCTAssertTrue(outcome == .completed)
        let written = await writes.keys
        XCTAssertEqual(written, [BackupCategory.activity.rawValue, BackupCategory.metadata.rawValue])
        service.setWiping(true)
        await service.stopObservingBackups()
    }

    func testAMetadataWriteKeepsTheStoredRowWhenTheActivityBackupFails() async throws {
        let activity = Bitkit.CoreService.shared.activity
        try await activity.insert(lightning(id: "ln1", message: "", status: .succeeded))
        let writes = WriteLog()
        let service = try mergingService(stored: [metadata(paymentId: "ln1", tags: ["rent"])], writes: writes, store: FakeStore(failActivity: true))

        let outcome = await service.triggerBackup(category: .metadata)

        XCTAssertFalse(outcome == .completed)
        let written = await writes.keys
        XCTAssertFalse(written.contains(BackupCategory.metadata.rawValue))
        service.setWiping(true)
        await service.stopObservingBackups()
    }

    func testAMetadataWriteUploadsTheActivityBackupWhenAPaymentTakesAMergedRowBeforeTheSnapshot() async throws {
        let activity = Bitkit.CoreService.shared.activity
        let writes = WriteLog()
        let store = FakeStore(mergesCopy: false)
        let service = try mergingService(stored: [metadata(paymentId: "ln1", tags: ["rent"])], writes: writes, store: store)
        _ = await service.triggerBackup(category: .metadata)
        await writes.clear()
        store.mergesCopy = true
        store.beforeMetadataBuild = { [self] in
            try await activity.insert(lightning(id: "ln1", message: "", status: .succeeded))
        }

        let outcome = await service.triggerBackup(category: .metadata)

        XCTAssertTrue(outcome == .completed)
        let written = await writes.keys
        XCTAssertEqual(written, [BackupCategory.activity.rawValue, BackupCategory.metadata.rawValue])
        let tags = try await activity.tags(forActivity: "ln1", walletId: WalletScope.default)
        XCTAssertEqual(tags, ["rent"])
        service.setWiping(true)
        await service.stopObservingBackups()
    }

    func testAMetadataWriteWithoutAMergeUploadsTheActivityBackupWhenAPaymentTookAStoredRow() async throws {
        let activity = Bitkit.CoreService.shared.activity
        try await activity.upsertPreActivityMetadata([metadata(paymentId: "ln1", tags: ["rent"])])
        let writes = WriteLog()
        let service = try mergingService(stored: [], writes: writes, store: FakeStore(mergesCopy: false))
        _ = await service.triggerBackup(category: .metadata)
        await writes.clear()
        try await activity.insert(lightning(id: "ln1", message: "", status: .succeeded))

        let outcome = await service.triggerBackup(category: .metadata)

        XCTAssertTrue(outcome == .completed)
        let written = await writes.keys
        XCTAssertEqual(written, [BackupCategory.activity.rawValue, BackupCategory.metadata.rawValue])
        service.setWiping(true)
        await service.stopObservingBackups()
    }

    func testAMetadataWriteKeepingEveryStoredRowUploadsNoActivityBackup() async throws {
        let activity = Bitkit.CoreService.shared.activity
        try await activity.upsertPreActivityMetadata([metadata(paymentId: "ln1", tags: ["rent"])])
        let writes = WriteLog()
        let service = try mergingService(stored: [], writes: writes, store: FakeStore(mergesCopy: false))
        _ = await service.triggerBackup(category: .metadata)
        await writes.clear()
        try await activity.upsertPreActivityMetadata([metadata(paymentId: "ln2", tags: ["food"])])

        let outcome = await service.triggerBackup(category: .metadata)

        XCTAssertTrue(outcome == .completed)
        let written = await writes.keys
        XCTAssertEqual(written, [BackupCategory.metadata.rawValue])
        service.setWiping(true)
        await service.stopObservingBackups()
    }

    func testTheFirstMetadataWriteUploadsTheActivityBackupWhileTheStoredRowsAreUnknown() async throws {
        let writes = WriteLog()
        let service = try mergingService(stored: [], writes: writes, store: FakeStore(mergesCopy: false))

        let outcome = await service.triggerBackup(category: .metadata)

        XCTAssertTrue(outcome == .completed)
        let written = await writes.keys
        XCTAssertEqual(written, [BackupCategory.activity.rawValue, BackupCategory.metadata.rawValue])
        service.setWiping(true)
        await service.stopObservingBackups()
    }

    func testARowAStartupMergeAddsWhileAMetadataWriteBuildsStaysHeld() async throws {
        let activity = Bitkit.CoreService.shared.activity
        let row = metadata(paymentId: "ln7-\(UUID().uuidString)", tags: ["rent"])
        let writes = WriteLog()
        let store = FakeStore(mergesCopy: false)
        let copy = try metadataCopy([row], createdAt: 3)
        let service = try mergingService(stored: [], writes: writes, store: store, getStoredBackup: { key in
            key == BackupCategory.metadata.rawValue ? VssItem(key: key, value: copy, version: 1) : nil
        })
        _ = await service.triggerBackup(category: .metadata)
        store.afterMetadataSnapshot = {
            store.afterMetadataSnapshot = {}
            _ = await service.mergeStoredCopies(generation: 0)
        }
        _ = await service.triggerBackup(category: .metadata)
        try await activity.insert(lightning(id: row.paymentId, message: "", status: .succeeded))
        await writes.clear()

        let outcome = await service.triggerBackup(category: .metadata)

        XCTAssertTrue(outcome == .completed)
        let written = await writes.keys
        XCTAssertEqual(written, [BackupCategory.activity.rawValue, BackupCategory.metadata.rawValue])
        service.setWiping(true)
        await service.stopObservingBackups()
    }

    func testAMetadataWriteStopsForAWipeThatStartsDuringItsActivityUpload() async throws {
        let writes = WriteLog()
        let store = FakeStore(mergesCopy: false)
        let service = try mergingService(stored: [], writes: writes, store: store)
        store.afterActivityUpload = { service.setWiping(true) }

        let outcome = await service.triggerBackup(category: .metadata)

        // A run a wipe stops ends as failed, without reporting a backup failure.
        XCTAssertEqual(outcome, .failed)
        let written = await writes.keys
        XCTAssertEqual(written, [BackupCategory.activity.rawValue])
        await service.stopObservingBackups()
    }

    func testAMetadataWriteStopsForASessionChangeDuringItsActivityUpload() async throws {
        let writes = WriteLog()
        let store = FakeStore(mergesCopy: false)
        let service = try mergingService(stored: [], writes: writes, store: store)
        store.afterActivityUpload = {
            try? await PubkyProfileManager.restoreSessionBackupState(
                nil, deleteKeychainValue: { _ in }, removeOwnSharedRecords: {}, forgetSessionAccess: {}
            )
        }

        let outcome = await service.triggerBackup(category: .metadata)

        XCTAssertEqual(outcome, .temporarilyUnavailable, "The write is tried again with the profile as it is then")
        let written = await writes.keys
        XCTAssertEqual(written, [BackupCategory.activity.rawValue], "The snapshot taken before the change must not be uploaded")
        await service.stopObservingBackups()
    }

    func testAMetadataWriteDuringASessionChangeWaitsForItsEnd() async throws {
        let writes = WriteLog()
        let service = try mergingService(stored: [], writes: writes, store: FakeStore(mergesCopy: false))
        let (changes, change) = AsyncStream<Void>.makeStream()
        let (starts, start) = AsyncStream<Void>.makeStream()
        let sessionChange = Task {
            try await PubkyProfileManager.restoreSessionBackupState(
                nil, deleteKeychainValue: { _ in }, removeOwnSharedRecords: {},
                forgetSessionAccess: {
                    start.finish()
                    for await _ in changes {}
                }
            )
        }
        for await _ in starts {}

        let during = await service.triggerBackup(category: .metadata)

        XCTAssertEqual(during, .temporarilyUnavailable)
        let written = await writes.keys
        XCTAssertFalse(written.contains(BackupCategory.metadata.rawValue), "The profile the change removes may still be there")

        change.finish()
        try await sessionChange.value
        let after = await service.triggerBackup(category: .metadata)
        XCTAssertEqual(after, .completed)
        service.setWiping(true)
        await service.stopObservingBackups()
    }

    func testAMetadataWriteKeepsNoTagRowsForAWipeThatEndsDuringItsActivityUpload() async throws {
        let writes = WriteLog()
        let store = FakeStore(mergesCopy: false)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "BackupMergeCoreTests-\(UUID().uuidString)"))
        let service = try mergingService(stored: [], writes: writes, store: store, defaults: defaults)
        store.afterActivityUpload = {
            service.setWiping(true)
            service.setWiping(false)
        }

        let outcome = await service.triggerBackup(category: .metadata)

        XCTAssertEqual(outcome, .failed)
        let written = await writes.keys
        XCTAssertEqual(written, [BackupCategory.activity.rawValue])
        XCTAssertNil(defaults.object(forKey: "backupStoredTagRows"), "The retiring wallet's tag rows must not be kept")
        await service.stopObservingBackups()
    }

    func testTheTagMetadataSnapshotHoldsHardwareTagsAndStoredRows() async throws {
        let activity = Bitkit.CoreService.shared.activity
        let hardware = "jade:wallet"
        try await activity.insert(.onchain(OnchainActivity(
            walletId: hardware, id: "hw1", txType: .received, txId: "hwtx1", value: 1000, fee: 1, feeRate: 1,
            address: "bc1qhw", confirmed: true, timestamp: 1, isBoosted: false, boostTxIds: [], isTransfer: false,
            doesExist: true, confirmTimestamp: nil, channelId: nil, transferTxId: nil, contact: nil, createdAt: nil,
            updatedAt: nil, seenAt: nil
        )))
        try await activity.appendTags(toActivity: "hw1", ["food"], walletId: hardware)
        try await activity.upsertPreActivityMetadata([metadata(paymentId: "ln1", tags: ["rent"])])

        let snapshot = try await activity.tagMetadataSnapshot()

        XCTAssertEqual(snapshot.hardware.map(\.paymentId), ["hw1"])
        XCTAssertEqual(snapshot.hardware.map(\.tags), [["food"]])
        XCTAssertEqual(snapshot.stored.map(\.paymentId), ["ln1"])
    }

    func testAStartupMergeHoldsTheStoredCopysRowsWhileTheHeldRowsAreUnknown() async throws {
        let row = metadata(paymentId: "ln8-\(UUID().uuidString)", tags: ["rent"])
        let writes = WriteLog()
        let copy = try metadataCopy([row], createdAt: 3)
        let service = try mergingService(stored: [], writes: writes, store: FakeStore(mergesCopy: false), getStoredBackup: { key in
            key == BackupCategory.metadata.rawValue ? VssItem(key: key, value: copy, version: 1) : nil
        })
        _ = await service.mergeStoredCopies(generation: 0)

        let outcome = await service.triggerBackup(category: .metadata)

        XCTAssertTrue(outcome == .completed)
        let written = await writes.keys
        XCTAssertEqual(written, [BackupCategory.metadata.rawValue])
        service.setWiping(true)
        await service.stopObservingBackups()
    }

    func testHardwareWalletTagRowsAreNeverHeld() {
        var hardware = metadata(paymentId: "hw1", tags: ["food"])
        hardware.walletId = "jade:wallet"

        XCTAssertEqual(BackupService.tagRowIds([metadata(paymentId: "ln1", tags: ["rent"]), hardware]), ["\(WalletScope.default)/ln1"])
    }

    func testTheActivityBackupSnapshotHoldsOnlyTheMainWallet() async throws {
        let activity = Bitkit.CoreService.shared.activity
        let hardware = "jade:wallet"
        try await activity.insert(lightning(id: "ln1", message: "", status: .succeeded))
        try await activity.insert(.lightning(LightningActivity(
            walletId: hardware, id: "ln2", txType: .received, status: .succeeded, value: 1000, fee: nil, invoice: "lnbc1",
            message: "", timestamp: 1, preimage: nil, contact: nil, createdAt: nil, updatedAt: nil, seenAt: nil
        )))
        try await activity.appendTags(toActivity: "ln1", ["rent"], walletId: WalletScope.default)
        try await activity.appendTags(toActivity: "ln2", ["food"], walletId: hardware)

        let snapshot = try await activity.activityBackupSnapshot()

        XCTAssertEqual(snapshot.activities.map(\.activityId), ["ln1"])
        XCTAssertEqual(snapshot.tags.map(\.activityId), ["ln1"])
        XCTAssertEqual(snapshot.tags.map(\.tags), [["rent"]])
    }

    func testTheStartupMergeReadsActivitiesAgainAfterTheMetadata() async throws {
        let activity = Bitkit.CoreService.shared.activity
        let run = UUID().uuidString
        let tag = metadata(paymentId: "ln9-\(run)", tags: ["rent"])
        let older = try JSONEncoder().encode(ActivityBackupV1(
            version: 1, createdAt: 1, activities: [], activityTags: [], closedChannels: []
        ))
        let newer = try JSONEncoder().encode(ActivityBackupV1(
            version: 1, createdAt: 2, activities: [lightning(id: tag.paymentId, message: "", status: .succeeded)], activityTags: [],
            closedChannels: []
        ))
        let reads = ActivityReads(copies: [older, newer])
        let service = try mergingService(stored: [tag], writes: WriteLog(), getStoredBackup: { key in
            if key == BackupCategory.activity.rawValue {
                let (value, version) = await reads.next()
                return VssItem(key: key, value: value, version: version)
            }
            guard key == BackupCategory.metadata.rawValue else { return nil }
            return try VssItem(key: key, value: self.metadataCopy([tag], createdAt: 3), version: 1)
        })

        let merged = await service.mergeStoredCopies(generation: 0)

        XCTAssertTrue(merged)
        let stored = try await activity.getActivity(id: tag.paymentId)
        XCTAssertNotNil(stored)
        let tags = try await activity.tags(forActivity: tag.paymentId, walletId: WalletScope.default)
        XCTAssertEqual(tags, ["rent"])
        service.setWiping(true)
        await service.stopObservingBackups()
    }

    func testAfterARestartAnotherPhonesCopyAtTheSameVersionIsMergedAndKept() async throws {
        let activity = Bitkit.CoreService.shared.activity
        let run = UUID().uuidString
        let defaults = try isolatedDefaults(run)
        let server = DigestStore()
        let first = digestService(defaults: defaults, server: server)
        let firstOutcome = await first.triggerBackup(category: .metadata)
        XCTAssertTrue(firstOutcome == .completed)
        first.setWiping(true)
        await first.stopObservingBackups()

        // Another phone writes its own copy, which the server holds at the version this phone saw.
        let theirs = metadata(paymentId: "ln-\(run)", tags: ["rent"])
        let theirCopy = try metadataCopy([theirs], createdAt: 5)
        await server.replaceKeepingVersion(key: BackupCategory.metadata.rawValue, value: theirCopy)
        let restarted = digestService(defaults: defaults, server: server)

        let merged = await restarted.mergeStoredCopies(generation: 0)
        XCTAssertTrue(merged)
        let rows = try await activity.getAllPreActivityMetadata()
        XCTAssertEqual(rows.first { $0.paymentId == theirs.paymentId }?.tags, ["rent"])
        let outcome = await restarted.triggerBackup(category: .metadata)
        XCTAssertTrue(outcome == .completed)
        let written = await server.value(BackupCategory.metadata.rawValue)
        let kept = try JSONDecoder().decode(MetadataBackupV1.self, from: XCTUnwrap(written)).tagMetadata
        XCTAssertEqual(kept.first { $0.paymentId == theirs.paymentId }?.tags, ["rent"])
        restarted.setWiping(true)
        await restarted.stopObservingBackups()
    }

    func testAContactDeletedOnAnotherPhoneIsKnownHereAndStaysInTheBackup() async throws {
        snapshotAppDefaults(DeletedContacts.key)
        UserDefaults.standard.removeObject(forKey: DeletedContacts.key)
        let server = DigestStore()
        let (mine, theirs) = (["pubkyme": ["pubkyalice"]], ["pubkyme": ["pubkybob"], "pubkyother": ["pubkyalice"]])
        let both = ["pubkyme": ["pubkyalice", "pubkybob"], "pubkyother": ["pubkyalice"]]
        DeletedContacts().merge(mine)
        try await server.replaceKeepingVersion(
            key: BackupCategory.metadata.rawValue, value: metadataCopy([], createdAt: 5, deletedContacts: theirs)
        )
        let service = try digestService(defaults: isolatedDefaults(UUID().uuidString), server: server, backsUpAppData: true)

        let merged = await service.mergeStoredCopies(generation: 0)

        XCTAssertTrue(merged)
        XCTAssertEqual(DeletedContacts().all, both)
        let outcome = await service.triggerBackup(category: .metadata)
        XCTAssertTrue(outcome == .completed)
        let written = await server.value(BackupCategory.metadata.rawValue)
        XCTAssertEqual(try JSONDecoder().decode(MetadataBackupV1.self, from: XCTUnwrap(written)).pubkyDeletedContacts, both)
        service.setWiping(true)
        await service.stopObservingBackups()
    }

    func testAnotherPhonesContactEditsAndRingContactsAreKnownHereAndStayInTheBackup() async throws {
        let keys = [ContactEdits.key, ContactEdits.olderKey, RingContacts.key, DeletedContacts.key, "pubky_profile_identity"]
        snapshotAppDefaults(keys)
        keys.forEach { UserDefaults.standard.removeObject(forKey: $0) }
        UserDefaults.standard.set("pubkyme", forKey: "pubky_profile_identity")
        let profile = { PubkyProfileData(name: $0, bio: "", image: nil, links: [], tags: []) }
        ContactEdits().save(profile("Mine"), of: "pubkyalice", by: "pubkyme", now: Date(timeIntervalSince1970: 1))
        let mine = try XCTUnwrap(ContactEdits().all["pubkyme"]?["pubkyalice"])
        let theirs = PubkyContactEdit(profile: profile("Theirs"), updatedAt: 5)
        let ringContacts = ["pubkyring": [RingContact(publicKey: "pubkybob", name: "Bob")]]
        let server = DigestStore()
        try await server.replaceKeepingVersion(key: BackupCategory.metadata.rawValue, value: metadataCopy(
            [], createdAt: 5, edits: ["pubkyme": ["pubkyalice": theirs], "pubkyring": ["pubkybob": theirs]], ringContacts: ringContacts
        ))
        let service = try digestService(defaults: isolatedDefaults(UUID().uuidString), server: server, backsUpAppData: true)

        // The second write no longer merges the copy the first one did.
        for _ in 0 ..< 2 {
            let outcome = await service.triggerBackup(category: .metadata)
            XCTAssertTrue(outcome == .completed)
            let value = await server.value(BackupCategory.metadata.rawValue)
            let written = try JSONDecoder().decode(MetadataBackupV1.self, from: XCTUnwrap(value))
            XCTAssertEqual(written.pubkyContactEdits, ["pubkyme": ["pubkyalice": mine], "pubkyring": ["pubkybob": theirs]])
            XCTAssertEqual(written.pubkyContactProfileOverrides, ["pubkyalice": profile("Mine")])
            XCTAssertEqual(written.pubkyRingContacts, ringContacts)
        }
        service.setWiping(true)
        await service.stopObservingBackups()
    }

    func testAContactsPhotoFollowsItsEditIntoTheBackupAndTheLaterEditOfTwoPhonesDecidesWhichOneStays() async throws {
        snapshotAppDefaults(contactPhotoKeys)
        contactPhotoKeys.forEach { UserDefaults.standard.removeObject(forKey: $0) }
        UserDefaults.standard.set("pubkyme", forKey: "pubky_profile_identity")
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let server = DigestStore()
        let photoServer = PhotoServer()
        photoServer.metadata = { await server.value(BackupCategory.metadata.rawValue) }
        let photos = photoServer.photos(directory: directory, defaults: .standard)
        let service = try digestService(
            defaults: isolatedDefaults(UUID().uuidString), server: server, backsUpAppData: true, contactPhotos: photos
        )
        let profile = { PubkyProfileData(name: "Alice", bio: "", image: $0, links: [], tags: []) }
        let mine = ContactPhotos.reference(to: Data("mine".utf8))
        try photos.save(Data("mine".utf8)) { ContactEdits().save(profile($0), of: "pubkyalice", by: "pubkyme", now: Date(timeIntervalSince1970: 1)) }

        photoServer.isDown = true
        let failed = await service.triggerBackup(category: .metadata)
        XCTAssertEqual(failed, .temporarilyUnavailable)
        XCTAssertTrue(service.getBackupStatus(category: .metadata).isRequired, "The photo is still to come")
        let written = await server.value(BackupCategory.metadata.rawValue)
        let edits = try JSONDecoder().decode(MetadataBackupV1.self, from: XCTUnwrap(written)).pubkyContactEdits
        XCTAssertEqual(edits?["pubkyme"]?["pubkyalice"]?.profile.image, mine, "The edits are backed up without waiting for it")

        photoServer.isDown = false
        let retried = await service.triggerBackup(category: .metadata)
        XCTAssertEqual(retried, .completed)
        XCTAssertEqual(photoServer.entries, [mine: Data("mine".utf8)])

        let theirs = ContactPhotos.reference(to: Data("theirs".utf8))
        photoServer.entries[theirs] = Data("theirs".utf8)
        try await server.replaceKeepingVersion(key: BackupCategory.metadata.rawValue, value: metadataCopy(
            [], createdAt: 5, edits: ["pubkyme": ["pubkyalice": PubkyContactEdit(profile: profile(theirs), updatedAt: 2000)]]
        ))
        let merged = await service.triggerBackup(category: .metadata)

        XCTAssertEqual(merged, .completed)
        XCTAssertEqual(ContactEdits().all["pubkyme"]?["pubkyalice"]?.profile.image, theirs)
        XCTAssertEqual(photoServer.entries, [theirs: Data("theirs".utf8)])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [])
        service.setWiping(true)
        await service.stopObservingBackups()
    }

    func testAPhotoOfARestoredOrMergedCopyGoesFromTheBackupWhenNoEditUsesItAnyMore() async throws {
        snapshotAppDefaults(contactPhotoKeys)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let photo = ContactPhotos.reference(to: Data("photo".utf8))
        let edits = ["pubkyme": ["pubkyalice": PubkyContactEdit(
            profile: PubkyProfileData(name: "Alice", bio: "", image: photo, links: [], tags: []), updatedAt: 5
        )]]
        let copy = try metadataCopy([], createdAt: 5, edits: edits)

        for isRestored in [true, false] {
            contactPhotoKeys.forEach { UserDefaults.standard.removeObject(forKey: $0) }
            UserDefaults.standard.set("pubkyme", forKey: "pubky_profile_identity")
            let server = DigestStore()
            await server.replaceKeepingVersion(key: BackupCategory.metadata.rawValue, value: copy)
            let photoServer = PhotoServer()
            photoServer.metadata = { await server.value(BackupCategory.metadata.rawValue) }
            photoServer.entries = [photo: Data("photo".utf8)]
            let service = try digestService(
                defaults: isolatedDefaults(UUID().uuidString), server: server, backsUpAppData: true,
                contactPhotos: photoServer.photos(directory: directory, defaults: .standard)
            )
            if isRestored {
                ContactEdits().merge(edits)
                try await service.recordRestoredCopy(copy, version: 1, category: .metadata)
                ContactEdits().remove(["pubkyalice"], of: "pubkyme")
            } else {
                // The later edit, which has no photo, stays.
                ContactEdits().save(PubkyProfileData(name: "Al", bio: "", image: nil, links: [], tags: []), of: "pubkyalice", by: "pubkyme")
            }

            let outcome = await service.triggerBackup(category: .metadata)

            XCTAssertEqual(outcome, .completed)
            XCTAssertEqual(ContactEdits().all["pubkyme"]?["pubkyalice"]?.profile.name, isRestored ? nil : "Al")
            XCTAssertEqual(photoServer.entries, [:], isRestored ? "restored" : "merged")
            service.setWiping(true)
            await service.stopObservingBackups()
        }
    }

    func testTheContactsOfBothPhonesHardwarePaymentsStayInTheBackup() async throws {
        snapshotAppDefaults(hwContactKeys)
        hwContactKeys.forEach { UserDefaults.standard.removeObject(forKey: $0) }
        let activity = Bitkit.CoreService.shared.activity
        pairHardwareWallet()
        for id in ["both", "assigned", "removed"] {
            try await activity.insert(hardwarePayment(id))
        }
        try await activity.setContact("pubkyalice", forActivity: "both", walletId: hardwareWallet)
        try await activity.setContact("pubkyalice", forActivity: "removed", walletId: hardwareWallet)
        try await activity.setContact(nil, forActivity: "removed", walletId: hardwareWallet)
        let theirs = ["both", "assigned", "removed", "waiting"].map { ("\(hardwareWallet):\($0)", "pubkybob") }
        let server = DigestStore()
        try await server.replaceKeepingVersion(key: BackupCategory.metadata.rawValue, value: metadataCopy(
            [], createdAt: 5, hwActivityContacts: Dictionary(uniqueKeysWithValues: theirs)
        ))
        let service = try digestService(defaults: isolatedDefaults(UUID().uuidString), server: server, backsUpAppData: true)

        for _ in 0 ..< 2 {
            let outcome = await service.triggerBackup(category: .metadata)
            XCTAssertTrue(outcome == .completed)
            let value = await server.value(BackupCategory.metadata.rawValue)
            let written = try JSONDecoder().decode(MetadataBackupV1.self, from: XCTUnwrap(value))
            XCTAssertEqual(written.cache.hwActivityContacts, [
                "\(hardwareWallet):both": "pubkyalice",
                "\(hardwareWallet):assigned": "pubkybob",
                "\(hardwareWallet):waiting": "pubkybob",
            ])
        }
        let shown = try await contacts(of: ["both", "assigned", "removed"])
        XCTAssertEqual(shown, ["pubkyalice", "pubkybob", nil])
        service.setWiping(true)
        await service.stopObservingBackups()
    }

    func testAContactAnotherPhoneRemovedIsKeptNoLongerButOneAPaymentShowsStays() async throws {
        snapshotAppDefaults(hwContactKeys)
        hwContactKeys.forEach { UserDefaults.standard.removeObject(forKey: $0) }
        let activity = Bitkit.CoreService.shared.activity
        pairHardwareWallet()
        try await activity.insert(hardwarePayment("shown"))
        try await activity.keepHardwareContacts(Dictionary(uniqueKeysWithValues: ["shown", "removed", "waiting"].map {
            ("\(hardwareWallet):\($0)", "pubkyalice")
        }))
        let server = DigestStore()
        try await server.replaceKeepingVersion(key: BackupCategory.metadata.rawValue, value: metadataCopy(
            [], createdAt: 5, detachedContacts: ["\(hardwareWallet):shown", "\(hardwareWallet):removed"]
        ))
        let service = try digestService(defaults: isolatedDefaults(UUID().uuidString), server: server, backsUpAppData: true)

        let outcome = await service.triggerBackup(category: .metadata)

        XCTAssertTrue(outcome == .completed)
        let value = await server.value(BackupCategory.metadata.rawValue)
        let written = try JSONDecoder().decode(MetadataBackupV1.self, from: XCTUnwrap(value))
        XCTAssertEqual(written.cache.hwActivityContacts, ["\(hardwareWallet):shown": "pubkyalice", "\(hardwareWallet):waiting": "pubkyalice"])
        let isChanged = try await activity.keepHardwareContacts([:], removed: ["\(hardwareWallet):shown"])
        XCTAssertFalse(isChanged, "One that stays needs no new backup")
        service.setWiping(true)
        await service.stopObservingBackups()
    }

    func testWithoutAHardwareWalletAMetadataBackupReadsNoPaymentsForTheirContacts() async throws {
        snapshotAppDefaults(hwContactKeys + [knownDevicesKey])
        (hwContactKeys + [knownDevicesKey]).forEach { UserDefaults.standard.removeObject(forKey: $0) }
        let activity = Bitkit.CoreService.shared.activity
        try await activity.insert(hardwarePayment("shown"))
        try await activity.setContact("pubkyalice", forActivity: "shown", walletId: hardwareWallet)
        try await activity.keepHardwareContacts(["\(hardwareWallet):waiting": "pubkybob"])

        let server = DigestStore()
        let service = try digestService(defaults: isolatedDefaults(UUID().uuidString), server: server, backsUpAppData: true)
        let written = {
            let outcome = await service.triggerBackup(category: .metadata)
            XCTAssertTrue(outcome == .completed)
            let value = await server.value(BackupCategory.metadata.rawValue)
            return try JSONDecoder().decode(MetadataBackupV1.self, from: XCTUnwrap(value)).cache.hwActivityContacts
        }

        let kept = try await written()
        XCTAssertEqual(kept, ["\(hardwareWallet):waiting": "pubkybob"])

        pairHardwareWallet()
        let withPayments = try await written()
        XCTAssertEqual(withPayments, ["\(hardwareWallet):waiting": "pubkybob", "\(hardwareWallet):shown": "pubkyalice"])
        service.setWiping(true)
        await service.stopObservingBackups()
    }

    func testAKeptContactIsSetOnceTheHardwareWalletShowsItsPayment() async throws {
        snapshotAppDefaults(hwContactKeys)
        hwContactKeys.forEach { UserDefaults.standard.removeObject(forKey: $0) }
        let activity = Bitkit.CoreService.shared.activity
        try await activity.keepHardwareContacts(["jade:older:paid": "pubkyalice", "jade:older:cleared": "pubkyalice", "jade:other:paid": "pubkybob"])
        try await activity.moveHardwareContacts(fromWalletId: "jade:older", toWalletId: hardwareWallet)
        let show = {
            try await activity.replaceHwSnapshot(
                walletId: self.hardwareWallet, activities: [self.hardwarePayment("paid"), self.hardwarePayment("cleared")],
                transactionDetails: [], pruneMissing: true
            )
        }

        try await show()
        try await activity.setContact(nil, forActivity: "cleared", walletId: hardwareWallet)
        try await show()

        let shown = try await contacts(of: ["paid", "cleared"])
        XCTAssertEqual(shown, ["pubkyalice", nil])
        let kept = try await activity.hardwareContacts()
        XCTAssertEqual(kept, ["\(hardwareWallet):paid": "pubkyalice", "jade:other:paid": "pubkybob"])

        try await activity.replaceHardwareContacts(ofWallet: hardwareWallet, with: [:])
        try await activity.deleteByWalletId(hardwareWallet)
        let left = try await activity.hardwareContacts()
        XCTAssertEqual(left, ["jade:other:paid": "pubkybob"], "Removing a wallet drops its payments' contacts")
    }

    func testAKeptContactThatCoreCouldNotStoreIsSetWhenItComesAgain() async throws {
        snapshotAppDefaults(hwContactKeys)
        hwContactKeys.forEach { UserDefaults.standard.removeObject(forKey: $0) }
        let activity = Bitkit.CoreService.shared.activity
        try await activity.insert(hardwarePayment("paid"))
        let theirs = ["\(hardwareWallet):paid": "pubkyalice"]

        try executeInCore("CREATE TRIGGER refuse BEFORE INSERT ON activities BEGIN SELECT RAISE(ABORT, 'refused'); END")
        do {
            try await activity.keepHardwareContacts(theirs)
            XCTFail("Core refuses the write")
        } catch {}
        try executeInCore("DROP TRIGGER refuse")
        let isChanged = try await activity.keepHardwareContacts(theirs)

        XCTAssertTrue(isChanged)
        let shown = try await contacts(of: ["paid"])
        XCTAssertEqual(shown, ["pubkyalice"])
    }

    func testAPaymentThatShowsAgainHasTheContactTheUserSetLast() async throws {
        snapshotAppDefaults(hwContactKeys)
        hwContactKeys.forEach { UserDefaults.standard.removeObject(forKey: $0) }
        let activity = Bitkit.CoreService.shared.activity
        let show = { (ids: [String]) in
            try await activity.replaceHwSnapshot(
                walletId: self.hardwareWallet, activities: ids.map(self.hardwarePayment), transactionDetails: [], pruneMissing: true
            )
        }
        try await activity.keepHardwareContacts(["\(hardwareWallet):kept": "pubkyalice"])
        try await show(["kept", "own"])
        for id in ["kept", "own"] {
            try await activity.setContact("pubkybob", forActivity: id, walletId: hardwareWallet)
        }
        // Another phone has someone else on the payment.
        try await activity.keepHardwareContacts(["\(hardwareWallet):own": "pubkyalice"])

        try await show([])
        try await show(["kept", "own"])

        let shown = try await contacts(of: ["kept", "own"])
        XCTAssertEqual(shown, ["pubkybob", "pubkybob"])
    }

    func testMovingContactsOntoOnesKeptAlreadyStillNeedsABackup() async throws {
        snapshotAppDefaults(hwContactKeys)
        hwContactKeys.forEach { UserDefaults.standard.removeObject(forKey: $0) }
        let activity = Bitkit.CoreService.shared.activity
        try await activity.keepHardwareContacts(["jade:older:paid": "pubkyalice", "\(hardwareWallet):paid": "pubkybob"])
        var changes = 0
        let observing = activity.metadataChangedPublisher.sink { changes += 1 }
        defer { observing.cancel() }

        try await activity.moveHardwareContacts(fromWalletId: "jade:older", toWalletId: hardwareWallet)

        let kept = try await activity.hardwareContacts()
        XCTAssertEqual(kept, ["\(hardwareWallet):paid": "pubkybob"])
        XCTAssertEqual(changes, 1)
    }

    func testAWalletRemovedWithItsDataKeepsTheContactsItShowed() async throws {
        snapshotAppDefaults(hwContactKeys)
        hwContactKeys.forEach { UserDefaults.standard.removeObject(forKey: $0) }
        let activity = Bitkit.CoreService.shared.activity
        // Another phone holds the same Jade under its newer id, with someone else on the payment.
        try await activity.keepHardwareContacts(["jade:funding:paid": "pubkybob", "\(hardwareWallet):waiting": "pubkybob"])

        try await activity.replaceHardwareContacts(ofWallet: hardwareWallet, with: ["jade:funding:paid": "pubkyalice"])

        let kept = try await activity.hardwareContacts()
        XCTAssertEqual(kept, ["jade:funding:paid": "pubkyalice"])
    }

    func testAJadesOlderIdIsFoundByAKeptContactAlone() async throws {
        snapshotAppDefaults(hwContactKeys)
        hwContactKeys.forEach { UserDefaults.standard.removeObject(forKey: $0) }

        try await Bitkit.CoreService.shared.activity.keepHardwareContacts(["jade:older:paid": "pubkyalice"])

        XCTAssertTrue(JadeKnownDeviceStore().keptWalletIds().contains("jade:older"))
    }

    func testTheShopImportReadsTheDeletionsStoredNow() async throws {
        snapshotAppDefaults(DeletedContacts.key)
        UserDefaults.standard.removeObject(forKey: DeletedContacts.key)
        let server = DigestStore()
        let service = try digestService(defaults: isolatedDefaults(UUID().uuidString), server: server)

        try await service.mergeStoredDeletedContacts()
        XCTAssertTrue(DeletedContacts().all.isEmpty, "Without a stored copy there is nothing to add")
        try await server.replaceKeepingVersion(
            key: BackupCategory.metadata.rawValue, value: metadataCopy([], createdAt: 5, deletedContacts: ["pubkyme": ["pubkybob"]])
        )
        try await service.mergeStoredDeletedContacts()

        XCTAssertEqual(DeletedContacts().all, ["pubkyme": ["pubkybob"]])
    }

    func testAWipeDuringTheReadLeavesTheStoredDeletionsOut() async throws {
        snapshotAppDefaults(DeletedContacts.key)
        UserDefaults.standard.removeObject(forKey: DeletedContacts.key)
        let copy = try metadataCopy([], createdAt: 5, deletedContacts: ["pubkyme": ["pubkybob"]])
        let fetching = expectation(description: "read under way")
        let (wiped, wipe) = AsyncStream<Void>.makeStream()
        let service = try BackupService(defaults: isolatedDefaults(UUID().uuidString), fetchBackup: { _ in
            fetching.fulfill()
            for await _ in wiped {}
            return copy
        })

        let read = Task { try await service.mergeStoredDeletedContacts() }
        await fulfillment(of: [fetching], timeout: 5)
        service.setWiping(true)
        service.setWiping(false)
        wipe.finish()

        do {
            try await read.value
            XCTFail("The read belongs to the wiped wallet")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        XCTAssertTrue(DeletedContacts().all.isEmpty)
    }

    func testAfterARestartAWriteMeetingAnotherPhonesCopyBeforeTheStartupMergeKeepsIt() async throws {
        let run = UUID().uuidString
        let defaults = try isolatedDefaults(run)
        let server = DigestStore()
        let first = digestService(defaults: defaults, server: server)
        let firstOutcome = await first.triggerBackup(category: .metadata)
        XCTAssertTrue(firstOutcome == .completed)
        first.setWiping(true)
        await first.stopObservingBackups()

        let theirs = metadata(paymentId: "ln-\(run)", tags: ["gift"])
        let theirCopy = try metadataCopy([theirs], createdAt: 5)
        await server.replaceKeepingVersion(key: BackupCategory.metadata.rawValue, value: theirCopy)
        let restarted = digestService(defaults: defaults, server: server)

        let outcome = await restarted.triggerBackup(category: .metadata)
        XCTAssertTrue(outcome == .completed)
        let written = await server.value(BackupCategory.metadata.rawValue)
        let kept = try JSONDecoder().decode(MetadataBackupV1.self, from: XCTUnwrap(written)).tagMetadata
        XCTAssertEqual(kept.first { $0.paymentId == theirs.paymentId }?.tags, ["gift"])
        restarted.setWiping(true)
        await restarted.stopObservingBackups()
    }

    func testAStartupMergeThatObservingLeftSavesNothingAndFailsNothing() async throws {
        let defaults = try isolatedDefaults(UUID().uuidString)
        let empty = try metadataCopy([], createdAt: 5)
        let seen = SeenLog()
        let step = StartupMergeStep()
        let service = BackupService(
            defaults: defaults,
            uploadBackup: { _, _ in },
            putMerged: { _, _, _, _ in Bitkit.MergedCopy(version: 1, digest: nil) },
            mergeStoredCopy: { key, copy, merge in
                guard key == BackupCategory.metadata.rawValue else { return nil }
                await seen.add(copy.version)
                try await merge(empty)
                await step.afterMerge?()
                if let failure = step.failure {
                    throw failure
                }
                return Bitkit.MergedCopy(version: step.version, digest: Data([UInt8(step.version)]))
            },
            fetchBackup: { _ in nil }
        )

        // Observing stops while the copy merges: the merge ends without saving the copy.
        step.afterMerge = { service.setWiping(true) }
        let stopped = await service.mergeStoredCopies(generation: 0)
        XCTAssertTrue(stopped)
        // A read failing once observing stopped is no failure to retry.
        service.setWiping(false)
        step.failure = URLError(.notConnectedToInternet)
        let failedAfterStop = await service.mergeStoredCopies(generation: 0)
        XCTAssertTrue(failedAfterStop)
        // The same failure while observing is current is one.
        step.afterMerge = nil
        service.setWiping(false)
        let failed = await service.mergeStoredCopies(generation: 0)
        XCTAssertFalse(failed)
        step.failure = nil
        let merged = await service.mergeStoredCopies(generation: 0)
        XCTAssertTrue(merged)
        _ = await service.mergeStoredCopies(generation: 0)
        // Observing stops while the next copy merges: that copy is not saved either.
        step.version = 9
        step.afterMerge = { await service.stopObservingBackups() }
        let stoppedObserving = await service.mergeStoredCopies(generation: 0)
        XCTAssertTrue(stoppedObserving)
        step.afterMerge = nil
        _ = await service.mergeStoredCopies(generation: 1)

        // Only the merges that finished with observing current saved their copy, so the next merge passes it back.
        let versions = await seen.versions
        XCTAssertEqual(versions, [0, 0, 0, 0, 7, 7, 7])
        service.setWiping(true)
        await service.stopObservingBackups()
    }

    /// Defaults of their own, removed when the test ends.
    private func isolatedDefaults(_ run: String) throws -> UserDefaults {
        let name = "BackupMergeCoreTests-\(run)"
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: name) }
        return try XCTUnwrap(UserDefaults(suiteName: name))
    }

    /// A service on `defaults` whose merged calls follow the VSS client's rule against `server`: a stored copy merges
    /// unless its digest is the one this phone saved, whatever its version.
    /// `backsUpAppData` writes the app's own metadata snapshot rather than one with only the tag rows.
    private func digestService(
        defaults: UserDefaults, server: DigestStore, backsUpAppData: Bool = false, contactPhotos: ContactPhotos = .shared
    ) -> BackupService {
        BackupService(
            defaults: defaults,
            backupData: backsUpAppData ? nil : { [self] category in
                guard category == .metadata else { return Data() }
                return try await metadataCopy(Bitkit.CoreService.shared.activity.getAllPreActivityMetadata(), createdAt: 2)
            },
            contactPhotos: contactPhotos,
            uploadBackup: { _, _ in },
            putMerged: { key, seen, merge, build in
                if let stored = await server.copy(key), stored.digest != seen.digest {
                    try await merge(stored.value)
                }
                return try await server.write(key: key, value: build())
            },
            mergeStoredCopy: { key, seen, merge in
                guard let stored = await server.copy(key) else { return nil }
                if stored.digest != seen.digest {
                    try await merge(stored.value)
                }
                return Bitkit.MergedCopy(version: stored.version, digest: stored.digest)
            },
            fetchBackup: { await server.copy($0)?.value }
        )
    }

    /// A service whose merged writes merge `stored` as the stored metadata copy and record each key written. Its metadata
    /// snapshot holds the tag rows in Core when built.
    private func mergingService(
        stored: [PreActivityMetadata],
        writes: WriteLog,
        store: FakeStore = FakeStore(),
        getStoredBackup: @escaping (String) async throws -> VssItem? = { _ in nil },
        defaults: UserDefaults? = nil
    ) throws -> BackupService {
        let copy = try metadataCopy(stored, createdAt: 1)
        return try BackupService(
            defaults: defaults ?? isolatedDefaults(UUID().uuidString),
            backupData: { [self] category in
                guard category == .metadata else { return Data() }
                let snapshot = try await metadataCopy(Bitkit.CoreService.shared.activity.getAllPreActivityMetadata(), createdAt: 2)
                await store.afterMetadataSnapshot()
                return snapshot
            },
            uploadBackup: { key, _ in await writes.add(key) },
            putMerged: { key, _, merge, build in
                if key == BackupCategory.activity.rawValue, store.failActivity {
                    throw ActivityUploadFailed()
                }
                if key == BackupCategory.metadata.rawValue {
                    if store.mergesCopy {
                        try await merge(copy)
                    }
                    try await store.beforeMetadataBuild()
                }
                _ = try await build()
                await writes.add(key)
                if key == BackupCategory.activity.rawValue {
                    await store.afterActivityUpload()
                }
                return .of(Data(), version: 2)
            },
            // The client's version rule: a copy merges when its version is not the one this device last merged.
            mergeStoredCopy: { key, seen, merge in
                guard let stored = try await getStoredBackup(key) else { return nil }
                if stored.version != seen.version || stored.version == 1 {
                    try await merge(stored.value)
                }
                return .of(stored.value, version: stored.version)
            },
            fetchBackup: { try await getStoredBackup($0)?.value }
        )
    }

    private func metadataCopy(
        _ rows: [PreActivityMetadata], createdAt: UInt64, deletedContacts: [String: [String]]? = nil, edits: PubkyContactEdits? = nil,
        ringContacts: [String: [RingContact]]? = nil, hwActivityContacts: [String: String] = [:], detachedContacts: [String] = []
    ) throws -> Data {
        var cache = try JSONDecoder().decode(
            AppCacheData.self, from: JSONEncoder().encode(["detachedActivityContacts": detachedContacts])
        )
        cache.hwActivityContacts = hwActivityContacts
        return try JSONEncoder().encode(MetadataBackupV1(
            version: 1, createdAt: createdAt, tagMetadata: rows, cache: cache, pubkySession: nil, pubkyContactProfileOverrides: nil,
            pubkyContactEdits: edits, pubkyRingContacts: ringContacts, pubkyDeletedContacts: deletedContacts
        ))
    }

    private let contactPhotoKeys = [
        ContactEdits.key, ContactEdits.olderKey, RingContacts.key, DeletedContacts.key, "pubky_profile_identity", "contactPhotosInBackup",
    ]
    private let hardwareWallet = "jade:wallet"
    private let hwContactKeys = ["hwActivityContacts", "activityDetachedContacts"]
    private let knownDevicesKey = "trezor.knownDevices"

    private func pairHardwareWallet() {
        snapshotAppDefaults(knownDevicesKey)
        HwKnownDeviceStorage.save(HwKnownDevice(
            id: "jade:device", name: "Jade", path: "ble:jade", transportType: "bluetooth", lastConnectedAt: Date(timeIntervalSince1970: 0),
            xpubs: ["nativeSegwit": "zpub"], walletId: hardwareWallet, vendor: .blockstream
        ))
    }

    private func hardwarePayment(_ id: String) -> Activity {
        .onchain(OnchainActivity(
            walletId: hardwareWallet, id: id, txType: .received, txId: id, value: 1000, fee: 1, feeRate: 1,
            address: "bc1qhw", confirmed: true, timestamp: 1, isBoosted: false, boostTxIds: [], isTransfer: false,
            doesExist: true, confirmTimestamp: nil, channelId: nil, transferTxId: nil, contact: nil, createdAt: nil,
            updatedAt: nil, seenAt: nil
        ))
    }

    private func executeInCore(_ statement: String) throws {
        let files = try FileManager.default.contentsOfDirectory(at: database, includingPropertiesForKeys: nil)
        let file = try XCTUnwrap(files.first { $0.lastPathComponent.hasPrefix("activity") && $0.pathExtension == "db" }, "\(files)")
        var connection: OpaquePointer?
        defer { sqlite3_close(connection) }
        XCTAssertEqual(sqlite3_open(file.path, &connection), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(connection, statement, nil, nil, nil), SQLITE_OK, String(cString: sqlite3_errmsg(connection)))
    }

    private func contacts(of hardwarePayments: [String]) async throws -> [String?] {
        var contacts: [String?] = []
        for id in hardwarePayments {
            guard case let .onchain(payment) = try await Bitkit.CoreService.shared.activity.getActivity(id: id, walletId: hardwareWallet) else {
                XCTFail("Missing payment \(id)")
                continue
            }
            contacts.append(payment.contact)
        }
        return contacts
    }

    private func metadata(paymentId: String, tags: [String]) -> PreActivityMetadata {
        PreActivityMetadata(
            walletId: WalletScope.default,
            paymentId: paymentId,
            tags: tags,
            paymentHash: nil,
            txId: nil,
            address: nil,
            isReceive: false,
            feeRate: 0,
            isTransfer: false,
            channelId: nil,
            createdAt: 0
        )
    }

    private func receive(paymentId: String, address: String, createdAt: UInt64, tags: [String]) -> PreActivityMetadata {
        var row = metadata(paymentId: paymentId, tags: tags)
        row.address = address
        row.isReceive = true
        row.createdAt = createdAt
        return row
    }

    private func receipt(id: String, address: String, timestamp: UInt64) -> Activity {
        .onchain(OnchainActivity(
            walletId: WalletScope.default, id: id, txType: .received, txId: id, value: 1000, fee: 1, feeRate: 1,
            address: address, confirmed: true, timestamp: timestamp, isBoosted: false, boostTxIds: [], isTransfer: false,
            doesExist: true, confirmTimestamp: nil, channelId: nil, transferTxId: nil, contact: nil, createdAt: nil,
            updatedAt: nil, seenAt: nil
        ))
    }

    private func paid(_ activity: Activity, id: String? = nil, contact: String? = nil) -> Activity {
        switch activity {
        case var .lightning(lightning):
            (lightning.txType, lightning.id, lightning.contact) = (.sent, id ?? lightning.id, contact)
            return .lightning(lightning)
        case var .onchain(onchain):
            (onchain.txType, onchain.id, onchain.contact) = (.sent, id ?? onchain.id, contact)
            return .onchain(onchain)
        }
    }

    private func lightning(id: String, message: String, status: PaymentState) -> Activity {
        .lightning(LightningActivity(
            walletId: WalletScope.default,
            id: id,
            txType: .received,
            status: status,
            value: 1000,
            fee: nil,
            invoice: "lnbc1",
            message: message,
            timestamp: 1,
            preimage: nil,
            contact: nil,
            createdAt: nil,
            updatedAt: nil,
            seenAt: nil
        ))
    }
}

private actor SeenLog {
    private(set) var versions: [Int64] = []

    func add(_ version: Int64) {
        versions.append(version)
    }
}

/// What a test's stored-copy merge does after merging, set between calls.
private final class StartupMergeStep: @unchecked Sendable {
    var afterMerge: (() async -> Void)?
    var failure: Error?
    var version: Int64 = 7
}

private actor WriteLog {
    private(set) var keys: [String] = []

    func add(_ key: String) {
        keys.append(key)
    }

    func clear() {
        keys = []
    }
}

/// What the fake merged write does: whether it merges the stored metadata copy, what runs between that merge and the
/// metadata snapshot, what runs once the activity upload is written, and whether the activity upload fails.
private final class FakeStore: @unchecked Sendable {
    var mergesCopy: Bool
    var beforeMetadataBuild: () async throws -> Void = {}
    var afterMetadataSnapshot: () async -> Void = {}
    var afterActivityUpload: () async -> Void = {}
    let failActivity: Bool

    init(mergesCopy: Bool = true, failActivity: Bool = false) {
        self.mergesCopy = mergesCopy
        self.failActivity = failActivity
    }
}

/// Stored activity copies a reader gets in turn, the last one from then on, each at the next version.
private actor ActivityReads {
    private var copies: [Data]
    private var version: Int64 = 0

    init(copies: [Data]) {
        self.copies = copies
    }

    func next() -> (Data, Int64) {
        version += 1
        return (copies.count > 1 ? copies.removeFirst() : copies[0], version)
    }
}

/// Stored copies by key, each at a version, as a VSS server holds them.
private actor DigestStore {
    private var copies: [String: (value: Data, version: Int64)] = [:]

    func copy(_ key: String) -> (value: Data, version: Int64, digest: Data)? {
        copies[key].map { ($0.value, $0.version, Bitkit.MergedCopy.of($0.value, version: $0.version).digest ?? Data()) }
    }

    func value(_ key: String) -> Data? {
        copies[key]?.value
    }

    func write(key: String, value: Data) -> Bitkit.MergedCopy {
        let version = (copies[key]?.version ?? 0) + 1
        copies[key] = (value, version)
        return .of(value, version: version)
    }

    func replaceKeepingVersion(key: String, value: Data) {
        copies[key] = (value, copies[key]?.version ?? 1)
    }
}

private struct ActivityUploadFailed: Error {}
