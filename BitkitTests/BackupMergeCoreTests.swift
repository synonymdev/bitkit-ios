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

        let wrote = try await activity.mergePreActivityMetadata { local in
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
