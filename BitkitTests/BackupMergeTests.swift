@testable import Bitkit
import BitkitCore
import XCTest

/// Covers how a backup copy another device on the same wallet stored merges into this device's data.
final class BackupMergeTests: XCTestCase {
    func testTagMetadataAddsMissingEntriesAndTheOtherDevicesTags() throws {
        let other = metadata(paymentId: "p2", tags: ["rent"])

        let merged = try BackupMerge.mergedTagMetadata(
            stored: [metadata(paymentId: "p1", tags: ["tag2"]), other],
            local: [metadata(paymentId: "p1", tags: ["tag1"])]
        )

        XCTAssertEqual(merged, [metadata(paymentId: "p1", tags: ["tag1", "tag2"]), other])
    }

    func testTagMetadataChangesNothingWhenTheStoredTagsAreHere() throws {
        let merged = try BackupMerge.mergedTagMetadata(
            stored: [metadata(paymentId: "p1", tags: ["tag1"])],
            local: [metadata(paymentId: "p1", tags: ["tag1", "tag2"])]
        )

        XCTAssertTrue(merged.isEmpty)
    }

    func testTagMetadataForTheSameReceiveAddressAddsToTheLocalRow() throws {
        let merged = try BackupMerge.mergedTagMetadata(
            stored: [metadata(paymentId: "their-invoice", tags: ["rent"], address: "bcrt1qsame")],
            local: [metadata(paymentId: "my-invoice", tags: ["food"], address: "bcrt1qsame")]
        )

        XCTAssertEqual(merged, [metadata(paymentId: "my-invoice", tags: ["food", "rent"], address: "bcrt1qsame")])
    }

    func testTagMetadataForOneReceiveAddressGoesInAsOneRowWithEveryTag() throws {
        let merged = try BackupMerge.mergedTagMetadata(
            stored: [
                metadata(paymentId: "hw-1", tags: ["a"], address: "bcrt1qreused"),
                metadata(paymentId: "hw-2", tags: ["b"], address: "bcrt1qreused"),
            ],
            local: []
        )

        XCTAssertEqual(merged, [metadata(paymentId: "hw-1", tags: ["a", "b"], address: "bcrt1qreused")])
    }

    func testTagMetadataKeepsHardwareRowsForOneReceiveAddressApart() throws {
        let first = metadata(paymentId: "hw-1", tags: ["a"], address: "bcrt1qreused", walletId: "hw")
        let second = metadata(paymentId: "hw-2", tags: ["b"], address: "bcrt1qreused", walletId: "hw")

        let merged = try BackupMerge.mergedTagMetadata(stored: [second], local: [first])

        XCTAssertEqual(merged, [second])
    }

    func testTagMetadataDoesNotAddBackARowThisDeviceAlreadyMovedOntoItsActivity() throws {
        let used = metadata(paymentId: "bcrt1qpaid", tags: ["rent"], address: "bcrt1qpaid")

        let merged = BackupMerge.mergedTagMetadata(stored: [used], local: [], applyToActivity: { $0 == used })

        XCTAssertTrue(merged.isEmpty)
    }

    func testTagMetadataPutsARowWhosePaymentArrivedOntoItEvenWhenALocalRowHoldsItsAddress() throws {
        let paid = metadata(paymentId: "their-invoice", tags: ["rent"], address: "bcrt1qsame")

        let merged = BackupMerge.mergedTagMetadata(
            stored: [paid],
            local: [metadata(paymentId: "my-invoice", tags: [], address: "bcrt1qsame")],
            applyToActivity: { $0 == paid }
        )

        XCTAssertTrue(merged.isEmpty)
    }

    func testMissingTagsKeepsOnlyEntriesWithATagNotHere() {
        let stored = [
            ActivityTags(walletId: "w", activityId: "a1", tags: ["food", "rent"]),
            ActivityTags(walletId: "w", activityId: "a2", tags: ["food"]),
        ]
        let local = [
            ActivityTags(walletId: "w", activityId: "a1", tags: ["food"]),
            ActivityTags(walletId: "w", activityId: "a2", tags: ["food"]),
        ]

        XCTAssertEqual(BackupMerge.missingTags(stored: stored, local: local), [stored[0]])
    }

    func testNotedActivitiesTakeTheStoredNoteOnlyWithoutOneHere() {
        let stored = [lightning(id: "ln1", message: "lunch"), lightning(id: "ln2", message: "coffee")]
        let local = [lightning(id: "ln1", message: ""), lightning(id: "ln2", message: "tea")]

        XCTAssertEqual(BackupMerge.notedActivities(stored: stored, local: local), [lightning(id: "ln1", message: "lunch")])
    }

    func testStoredNoteReplacesOnlyAnEmptyMessageOrADescriptionHash() {
        let hash = String(repeating: "a", count: 64)

        XCTAssertTrue(ActivityService.takesStoredNote("lunch", over: ""))
        XCTAssertTrue(ActivityService.takesStoredNote("lunch", over: hash))
        XCTAssertFalse(ActivityService.takesStoredNote("lunch", over: "tea"))
        XCTAssertFalse(ActivityService.takesStoredNote(hash, over: ""))
    }

    private func metadata(
        paymentId: String,
        tags: [String],
        address: String? = nil,
        walletId: String = WalletScope.default
    ) -> PreActivityMetadata {
        PreActivityMetadata(
            walletId: walletId,
            paymentId: paymentId,
            tags: tags,
            paymentHash: nil,
            txId: nil,
            address: address,
            isReceive: address != nil,
            feeRate: 0,
            isTransfer: false,
            channelId: nil,
            createdAt: 0
        )
    }

    private func lightning(id: String, message: String) -> Activity {
        .lightning(LightningActivity(
            walletId: WalletScope.default,
            id: id,
            txType: .received,
            status: .succeeded,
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
