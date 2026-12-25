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

    func testTagMetadataDoesNotAddBackARowThisDeviceAlreadyMovedOntoItsActivity() {
        let used = metadata(paymentId: "bcrt1qpaid", tags: ["rent"], address: "bcrt1qpaid")

        let merged = BackupMerge.mergedTagMetadata(stored: [used], local: [], applyToActivity: { $0 == used })

        XCTAssertTrue(merged.isEmpty)
    }

    func testTagMetadataPutsARowWhosePaymentArrivedOntoItEvenWhenALocalRowHoldsItsAddress() {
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

    func testAnInvoiceSentAgainTakesTheNewNoteUntilItIsPaid() {
        let hash = String(repeating: "a", count: 64)
        let message = { (status: BitkitCore.PaymentState, description: String, note: String) in
            ActivityService.rowMessage(description, existing: self.lightningActivity(id: "ln1", message: "lunch", status: status)) { note }
        }

        for status in [BitkitCore.PaymentState.failed, .pending] {
            XCTAssertEqual(message(status, "", "coffee"), "coffee")
            XCTAssertEqual(message(status, hash, "coffee"), "coffee")
            XCTAssertEqual(message(status, "", ""), "lunch", "Its source is gone")
            XCTAssertEqual(message(status, hash, hash), "lunch")
        }
        XCTAssertEqual(message(.succeeded, "", "coffee"), "lunch")
        XCTAssertEqual(message(.failed, "tea", "tea"), "tea", "The invoice's own description")
        XCTAssertEqual(ActivityService.rowMessage("", existing: nil) { "coffee" }, "coffee")
    }

    func testAPendingUsdtSendTakesTheSettledDeliveryAnotherDeviceStored() throws {
        let stored = usdtSend(status: .succeeded, delivery: .completed, delivered: "9800000", txHash: "0xabc")
        let local = usdtSend(status: .pending, delivery: .pending)

        let merged = try XCTUnwrap(ActivityService.settledUsdtDelivery(stored: stored, over: local))
        XCTAssertEqual(merged.status, .succeeded)
        XCTAssertEqual(merged.crossChain?.status, .completed)
        XCTAssertEqual(merged.crossChain?.deliveredAmount, "9800000")
        XCTAssertEqual(merged.crossChain?.txHash, "0xabc")
        XCTAssertEqual(BackupMerge.settledDeliveries(stored: [.lightning(stored)], local: [.lightning(local)]), [stored])
    }

    func testASettledUsdtSendNeverTakesAPendingOrOtherDelivery() {
        let settled = usdtSend(status: .succeeded, delivery: .completed, delivered: "9800000", txHash: "0xabc")
        let pending = usdtSend(status: .pending, delivery: .pending)

        XCTAssertNil(ActivityService.settledUsdtDelivery(stored: pending, over: settled))
        XCTAssertNil(ActivityService.settledUsdtDelivery(stored: settled, over: settled))
        XCTAssertNil(ActivityService.settledUsdtDelivery(stored: settled, over: usdtSend(status: .pending, delivery: .pending, orderId: "other")))
        XCTAssertEqual(BackupMerge.settledDeliveries(stored: [.lightning(pending)], local: [.lightning(settled)]), [])
    }

    func testADeliveredUsdtSendStillPendingTakesTheStoredStatusAndTheTransactionItLacks() throws {
        let stored = usdtSend(status: .succeeded, delivery: .completed, delivered: "9800000", txHash: "0xabc")
        let local = usdtSend(status: .pending, delivery: .completed, delivered: "9800000")

        let merged = try XCTUnwrap(ActivityService.settledUsdtDelivery(stored: stored, over: local))
        XCTAssertEqual(merged.status, .succeeded)
        XCTAssertEqual(merged.crossChain?.txHash, "0xabc")
        // A later read of the same settled order without its transaction keeps the one stored.
        XCTAssertEqual(ActivityService.storedCrossChain(local.crossChain, over: merged.crossChain)?.txHash, "0xabc")
    }

    func testAMissingUsdtSendOffersItsDeliveryForTheRowASyncMayHaveStored() {
        let send = usdtSend(status: .succeeded, delivery: .completed, delivered: "9800000", txHash: "0xabc")
        var plain = send
        plain.crossChain = nil

        XCTAssertEqual(BackupMerge.missingDeliveries([.lightning(send), .lightning(plain)]), [send])
    }

    private func usdtSend(
        status: PaymentState,
        delivery: CrossChainTransferStatus,
        delivered: String? = nil,
        txHash: String? = nil,
        orderId: String = "order-1"
    ) -> LightningActivity {
        var activity = LightningActivity(
            walletId: WalletScope.default,
            id: "usdt1",
            txType: .sent,
            status: status,
            value: 10000,
            fee: nil,
            invoice: "ethereum:0x1111111111111111111111111111111111111111",
            message: "",
            timestamp: 1,
            preimage: nil,
            contact: nil,
            createdAt: nil,
            updatedAt: nil,
            seenAt: nil
        )
        activity.crossChain = CrossChainTransfer(
            provider: "orchestra",
            orderId: orderId,
            quoteId: nil,
            sourcePubkey: nil,
            chain: "arbitrum",
            chainId: "42161",
            asset: "USDT",
            assetDecimals: 6,
            assetContract: nil,
            recipient: "0x1111111111111111111111111111111111111111",
            estimatedAmount: "9900000",
            deliveredAmount: delivered,
            txHash: txHash,
            status: delivery
        )
        return activity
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
        .lightning(lightningActivity(id: id, message: message))
    }

    private func lightningActivity(id: String, message: String, status: BitkitCore.PaymentState = .succeeded) -> LightningActivity {
        LightningActivity(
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
        )
    }
}
