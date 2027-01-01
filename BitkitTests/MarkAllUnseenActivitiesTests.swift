@testable import Bitkit
import BitkitCore
import XCTest

/// After a migration, the activities that were brought along count as seen.
final class MarkAllUnseenActivitiesTests: XCTestCase {
    private let testDbPath = NSTemporaryDirectory()
    private let service = CoreService.shared.activity

    override func setUp() async throws {
        try await super.setUp()
        _ = try initDb(basePath: testDbPath)
        try await Task.sleep(nanoseconds: 1_000_000_000)
    }

    override func tearDown() async throws {
        try await super.tearDown()

        let fileManager = FileManager.default
        let dbPath = (testDbPath as NSString).appendingPathComponent("activity.db")
        if fileManager.fileExists(atPath: dbPath) {
            try fileManager.removeItem(atPath: dbPath)
        }
    }

    func testTheSweepMarksEverything() async throws {
        let id = "unseen"
        try await service.insert(onchainActivity(id: id, txId: "any", timestamp: 1_700_000_030))

        let completed = await service.markAllUnseenActivitiesAsSeen()

        let markedSeenAt = try await seenAt(of: id)

        XCTAssertTrue(completed)
        XCTAssertNotNil(markedSeenAt, "the post-migration caller expects a full sweep")
    }

    // MARK: - Helpers

    private func seenAt(of id: String) async throws -> UInt64? {
        guard case let .onchain(activity) = try await service.getActivity(id: id) else {
            XCTFail("activity \(id) was not stored as on-chain")
            return nil
        }
        return activity.seenAt
    }

    private func onchainActivity(id: String, txId: String, timestamp: UInt64) -> Activity {
        .onchain(
            OnchainActivity(
                walletId: WalletScope.default,
                id: id,
                txType: .received,
                txId: txId,
                value: 10000,
                fee: 100,
                feeRate: 1,
                address: "bc1...",
                confirmed: true,
                timestamp: timestamp,
                isBoosted: false,
                boostTxIds: [],
                isTransfer: false,
                doesExist: true,
                confirmTimestamp: nil,
                channelId: nil,
                transferTxId: nil,
                contact: nil,
                createdAt: nil,
                updatedAt: nil,
                seenAt: nil
            )
        )
    }
}
