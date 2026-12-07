@testable import Bitkit
import BitkitCore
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
        await drainCoreServiceQueue()
        await repointCoreToAppStorage()
        try? FileManager.default.removeItem(at: database)
        try await super.tearDown()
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

    func testATagMergeReportsTheRowsThatWentOntoActivitiesHere() async throws {
        let activity = Bitkit.CoreService.shared.activity
        try await activity.insert(lightning(id: "ln1", message: "", status: .succeeded))

        let moved = try await BackupMerge.mergeTagMetadata([metadata(paymentId: "ln1", tags: ["rent"])], activity: activity)
        let kept = try await BackupMerge.mergeTagMetadata([metadata(paymentId: "ln2", tags: ["food"])], activity: activity)

        XCTAssertTrue(moved.movedToActivity)
        XCTAssertFalse(kept.movedToActivity)
    }

    func testATagMergeReportsARowWhoseTagsTheActivityHasButNotATaglessRow() async throws {
        let activity = Bitkit.CoreService.shared.activity
        try await activity.insert(lightning(id: "ln1", message: "", status: .succeeded))
        try await activity.insert(lightning(id: "ln2", message: "", status: .succeeded))
        try await activity.appendTags(toActivity: "ln1", ["rent"], walletId: WalletScope.default)

        let retried = try await BackupMerge.mergeTagMetadata([metadata(paymentId: "ln1", tags: ["rent"])], activity: activity)
        let tagless = try await BackupMerge.mergeTagMetadata([metadata(paymentId: "ln2", tags: [])], activity: activity)

        XCTAssertTrue(retried.movedToActivity)
        XCTAssertFalse(tagless.movedToActivity)
    }

    func testMetadataMergeDropsBlankTagsWhenPuttingARowOntoItsActivity() async throws {
        let activity = Bitkit.CoreService.shared.activity
        try await activity.insert(lightning(id: "ln1", message: "", status: .succeeded))
        try await activity.insert(lightning(id: "ln2", message: "", status: .succeeded))

        _ = try await BackupMerge.mergeTagMetadata([metadata(paymentId: "ln1", tags: ["", "rent"])], activity: activity)
        let blank = try await BackupMerge.mergeTagMetadata([metadata(paymentId: "ln2", tags: [" "])], activity: activity)

        let tags = try await activity.tags(forActivity: "ln1", walletId: WalletScope.default)
        XCTAssertEqual(tags, ["rent"])
        XCTAssertFalse(blank.movedToActivity)
    }

    func testAMetadataWriteUploadsTheActivityBackupBeforeItDropsAMovedTagRow() async throws {
        let activity = Bitkit.CoreService.shared.activity
        try await activity.insert(lightning(id: "ln1", message: "", status: .succeeded))
        let writes = WriteLog()
        let service = try mergingService(stored: [metadata(paymentId: "ln1", tags: ["rent"])], writes: writes, failActivity: false)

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
        let service = try mergingService(stored: [metadata(paymentId: "ln1", tags: ["rent"])], writes: writes, failActivity: true)

        let outcome = await service.triggerBackup(category: .metadata)

        XCTAssertFalse(outcome == .completed)
        let written = await writes.keys
        XCTAssertFalse(written.contains(BackupCategory.metadata.rawValue))
        service.setWiping(true)
        await service.stopObservingBackups()
    }

    /// A service whose merged writes merge `stored` as the stored metadata copy and record each key written.
    private func mergingService(stored: [PreActivityMetadata], writes: WriteLog, failActivity: Bool) throws -> BackupService {
        let cache = try JSONDecoder().decode(AppCacheData.self, from: Data("{}".utf8))
        let copy = try JSONEncoder().encode(MetadataBackupV1(
            version: 1, createdAt: 1, tagMetadata: stored, cache: cache, pubkySession: nil, pubkyContactProfileOverrides: nil
        ))
        return try BackupService(
            defaults: XCTUnwrap(UserDefaults(suiteName: "BackupMergeCoreTests-\(UUID().uuidString)")),
            backupData: { _ in Data() },
            uploadBackup: { key, _ in await writes.add(key) },
            putMerged: { key, _, merge, build in
                if key == BackupCategory.activity.rawValue, failActivity {
                    throw ActivityUploadFailed()
                }
                if key == BackupCategory.metadata.rawValue {
                    try await merge(copy)
                }
                _ = try await build()
                await writes.add(key)
                return 2
            }
        )
    }

    func testASeenCopyIsKnownUntilReset() async {
        let client = VssBackupClient.shared
        let copy = Data("tags:a".utf8)
        client.markSeen(key: "TEST_SEEN", value: copy)

        XCTAssertTrue(client.isSeen(key: "TEST_SEEN", value: copy))
        XCTAssertFalse(client.isSeen(key: "TEST_SEEN", value: Data("tags:b".utf8)))
        XCTAssertFalse(client.isSeen(key: "OTHER", value: copy))
        await client.reset()
        XCTAssertFalse(client.isSeen(key: "TEST_SEEN", value: copy))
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

private actor WriteLog {
    private(set) var keys: [String] = []

    func add(_ key: String) {
        keys.append(key)
    }
}

private struct ActivityUploadFailed: Error {}
