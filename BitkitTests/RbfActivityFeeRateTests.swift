@testable import Bitkit
import BitkitCore
import LDKNode
import XCTest

final class RbfActivityFeeRateTests: XCTestCase {
    private let testDbPath = FileManager.default.temporaryDirectory
        .appendingPathComponent("RbfActivityFeeRateTests-\(UUID().uuidString)", isDirectory: true)
    private let activity = Bitkit.CoreService.shared.activity
    private let originalTxid = String(repeating: "1", count: 64)
    private let replacementTxid = String(repeating: "2", count: 64)
    private let timestamp = UInt64(Date().timeIntervalSince1970) + 100

    override func setUp() async throws {
        try await super.setUp()
        await drainCoreServiceQueue()
        try FileManager.default.createDirectory(at: testDbPath, withIntermediateDirectories: true)
        _ = try initDb(basePath: testDbPath.path)
        try await activity.insert(.onchain(onchain(txid: originalTxid)))
    }

    override func tearDown() async throws {
        await drainCoreServiceQueue()
        await repointCoreToAppStorage()
        try FileManager.default.removeItem(at: testDbPath)
        try await super.tearDown()
    }

    func testBoostBeforeReplacementArrivesPersistsRateThroughSyncAndConfirmation() async throws {
        let service = makeService()
        _ = try await service.boostOnchainTransaction(activityId: originalTxid, feeRate: 25)

        let pending = try await service.getPreActivityMetadata(searchKey: replacementTxid)
        XCTAssertEqual(pending?.feeRate, 25, "The fee rate must be keyed by the replacement txid, not just stored on the original")
        XCTAssertEqual(pending?.txId, replacementTxid)

        try await service.syncLdkNodePayments([payment(txid: replacementTxid)])
        try await assertReplacement(service, rate: 25)
        let consumed = try await service.getPreActivityMetadata(searchKey: replacementTxid)
        XCTAssertNil(consumed, "Core should consume the pending fee metadata when it creates the replacement")

        let newService = makeService()
        try await newService.syncLdkNodePayments([payment(txid: replacementTxid, confirmed: true)])
        try await assertReplacement(newService, rate: 25)
        let stored = try await newService.getOnchainActivityByTxId(txid: replacementTxid)
        XCTAssertEqual(stored?.confirmed, true)
    }

    func testReplacementArrivingBeforeBoostReturnsIsCorrectedWithoutLosingMetadata() async throws {
        let service = makeService { _, _ in
            var replacement = self.onchain(txid: self.replacementTxid, fee: 2500)
            replacement.id = "replacement-payment-id"
            replacement.contact = "saved-contact"
            replacement.seenAt = self.timestamp
            replacement.isBoosted = true
            replacement.boostTxIds = [self.originalTxid]
            try await self.activity.insert(.onchain(replacement))
            await self.activity.markActivityAsSeen(id: replacement.id, seenAt: self.timestamp)
            try await self.activity.appendTags(toActivity: replacement.id, ["saved-tag"])
            return self.replacementTxid
        }

        _ = try await service.boostOnchainTransaction(activityId: originalTxid, feeRate: 25)
        try await assertReplacement(service, rate: 25)
        let stored = try await service.getOnchainActivityByTxId(txid: replacementTxid)
        let replacement = try XCTUnwrap(stored)
        XCTAssertEqual(replacement.id, "replacement-payment-id")
        XCTAssertEqual(replacement.contact, "saved-contact")
        XCTAssertEqual(replacement.seenAt, timestamp)
        XCTAssertEqual(replacement.boostTxIds, [originalTxid])
        let tags = try await service.tags(forActivity: replacement.id)
        XCTAssertEqual(tags, ["saved-tag"])
    }

    func testReplacementEventBeforeBoostReturnsDoesNotResurrectOriginal() async throws {
        let service = makeService { _, _ in
            try await self.activity.insert(.onchain(self.onchain(txid: self.replacementTxid, fee: 2500)))
            try await self.activity.handleOnchainTransactionReplaced(txid: self.originalTxid, conflicts: [self.replacementTxid])
            return self.replacementTxid
        }

        _ = try await service.boostOnchainTransaction(activityId: originalTxid, feeRate: 25)
        try await assertReplacement(service, rate: 25)
        let original = try await service.getOnchainActivityByTxId(txid: originalTxid)
        XCTAssertEqual(original?.doesExist, false)
        XCTAssertEqual(original?.isBoosted, false)
    }

    func testPendingReplacementMetadataKeepsExistingTags() async throws {
        let service = makeService()
        let metadata = PreActivityMetadata(
            walletId: Bitkit.WalletScope.default, paymentId: replacementTxid, tags: ["pending-tag"], paymentHash: nil,
            txId: replacementTxid, address: "bcrt1qrecipient", isReceive: false, feeRate: 1,
            isTransfer: false, channelId: nil, createdAt: timestamp
        )
        try await service.addPreActivityMetadata(metadata)
        _ = try await service.boostOnchainTransaction(activityId: originalTxid, feeRate: 25)
        try await service.syncLdkNodePayments([payment(txid: replacementTxid)])

        try await assertReplacement(service, rate: 25)
        let stored = try await service.getOnchainActivityByTxId(txid: replacementTxid)
        let replacement = try XCTUnwrap(stored)
        let tags = try await service.tags(forActivity: replacement.id)
        XCTAssertEqual(tags, ["pending-tag"])
    }

    func testRepeatedBoostRecordsEachReplacementRateSeparately() async throws {
        let nextTxid = String(repeating: "3", count: 64)
        let service = makeService { txid, _ in txid == self.originalTxid ? self.replacementTxid : nextTxid }
        _ = try await service.boostOnchainTransaction(activityId: originalTxid, feeRate: 25)
        try await service.syncLdkNodePayments([payment(txid: replacementTxid)])
        let stored = try await service.getOnchainActivityByTxId(txid: replacementTxid)
        let replacement = try XCTUnwrap(stored)

        _ = try await service.boostOnchainTransaction(activityId: replacement.id, feeRate: 40)
        try await service.syncLdkNodePayments([payment(txid: nextTxid, fee: 4000)])
        let next = try await service.getOnchainActivityByTxId(txid: nextTxid)
        XCTAssertEqual(next?.feeRate, 40)
        XCTAssertEqual(next?.fee, 4000)
        let first = try await service.getOnchainActivityByTxId(txid: replacementTxid)
        XCTAssertEqual(first?.feeRate, 25, "A later boost must not overwrite the earlier replacement's rate")
    }

    func testRecordFailureAfterBroadcastStillReportsBoostSuccess() async throws {
        let service = makeService { _, _ in
            _ = try await self.activity.delete(id: self.originalTxid)
            return self.replacementTxid
        }

        let txid = try await service.boostOnchainTransaction(activityId: originalTxid, feeRate: 25)
        XCTAssertEqual(txid, replacementTxid)
        let metadata = try await service.getPreActivityMetadata(searchKey: replacementTxid)
        XCTAssertNil(metadata, "Core rejects the record when the original is gone, so nothing is stored")
    }

    func testReplacedAndReorgEventsAfterBoostKeepBoostedRate() async throws {
        let service = makeService()
        _ = try await service.boostOnchainTransaction(activityId: originalTxid, feeRate: 25)
        try await service.syncLdkNodePayments([payment(txid: replacementTxid)])

        try await service.handleOnchainTransactionReplaced(txid: originalTxid, conflicts: [replacementTxid])
        try await assertReplacement(service, rate: 25)
        let replaced = try await service.getOnchainActivityByTxId(txid: replacementTxid)
        XCTAssertEqual(replaced?.boostTxIds, [originalTxid])
        let original = try await service.getOnchainActivityByTxId(txid: originalTxid)
        XCTAssertEqual(original?.doesExist, false)

        try await service.syncLdkNodePayments([payment(txid: replacementTxid, confirmed: true)])
        try await service.handleOnchainTransactionReorged(txid: replacementTxid)
        try await assertReplacement(service, rate: 25)
        let reorged = try await service.getOnchainActivityByTxId(txid: replacementTxid)
        XCTAssertEqual(reorged?.confirmed, false)
    }

    func testFailedBoostDoesNotRecordReplacementMetadata() async throws {
        let service = makeService { _, _ in throw TestError.bumpFailed }
        do {
            _ = try await service.boostOnchainTransaction(activityId: originalTxid, feeRate: 25)
            XCTFail("Expected a failed boost")
        } catch {
            let wrapped = try XCTUnwrap(error as? Bitkit.AppError)
            XCTAssertTrue(wrapped.underlyingError is TestError)
        }
        let metadata = try await service.getPreActivityMetadata(searchKey: replacementTxid)
        XCTAssertNil(metadata)
        let original = try await service.getOnchainActivityByTxId(txid: originalTxid)
        XCTAssertEqual(original?.feeRate, 1)
        XCTAssertEqual(original?.isBoosted, false)
    }

    func testStaleEventSnapshotCannotOverwriteCorrectedRate() async throws {
        let service = makeService()
        let stale = onchain(txid: replacementTxid, fee: 2500)
        try await service.insert(.onchain(stale))
        _ = try await service.boostOnchainTransaction(activityId: originalTxid, feeRate: 25)

        try await service.upsertOnchainActivityPreservingFeeRate(stale)
        try await assertReplacement(service, rate: 25)
    }

    func testSameTxidInHardwareWalletIsNotModifiedByNativeBoost() async throws {
        let service = makeService()
        var hardware = onchain(txid: replacementTxid, fee: 2500)
        hardware.walletId = "trezor:test"
        hardware.feeRate = 7
        try await service.insert(.onchain(hardware))
        _ = try await service.boostOnchainTransaction(activityId: originalTxid, feeRate: 25)
        try await service.syncLdkNodePayments([payment(txid: replacementTxid)])
        try await assertReplacement(service, rate: 25)

        let stored = try await service.getOnchainActivityByTxId(txid: replacementTxid, walletId: hardware.walletId)
        XCTAssertEqual(stored?.feeRate, 7)
    }

    /// A replacement of the same amount gets no sheet of its own, so the first one's has to open.
    @MainActor
    func testAReplacedPaymentStillShowsAsReceivedAndADroppedOneDoesNot() async throws {
        enum Wait: CaseIterable { case activity, anotherSheet, deleteProfile }
        for wait in Wait.allCases {
            for replacementValue in [10000, 12000, nil] as [UInt64?] {
                let (first, second) = (UUID().uuidString, UUID().uuidString)
                let sheets = SheetViewModel()
                let app = AppViewModel(sheetViewModel: sheets, navigationViewModel: NavigationViewModel())
                var shown: [String?] = []
                let watch = sheets.$activeSheetConfiguration.sink {
                    guard let details = $0?.data as? ReceivedTxSheetDetails else { return }
                    shown.append(details.receiptPayment)
                }
                defer { watch.cancel() }
                if wait == .anotherSheet {
                    sheets.showSheet(.receive)
                }
                sheets.isProfileDeletionOpen = wait == .deleteProfile
                try await activity.insert(.onchain(received(txid: first)))
                let showing = app.presentReceivedSheetForOnchainTransaction(txid: first, amountSats: 10000)
                if wait != .activity {
                    await showing?.value
                }

                // As LDK reports it: the replacement first, and a replaced transaction as evicted too.
                var showingReplacement: Task<Void, Never>?
                if let replacementValue {
                    try await activity.insert(.onchain(received(txid: second, value: replacementValue)))
                    if wait != .activity {
                        showingReplacement = app.presentReceivedSheetForOnchainTransaction(txid: second, amountSats: Int64(replacementValue))
                    }
                    app.handleLdkNodeEvent(.onchainTransactionReplaced(txid: first, conflicts: [second]))
                }
                app.handleLdkNodeEvent(.onchainTransactionEvicted(txid: first))
                if replacementValue != nil {
                    try await activity.handleOnchainTransactionReplaced(txid: first, conflicts: [second])
                }
                try await activity.handleOnchainTransactionEvicted(txid: first)
                await showing?.value
                // Two sheets that wait for their activity have no order between them, so this one is asked for after the first opened.
                if let replacementValue, wait == .activity {
                    showingReplacement = app.presentReceivedSheetForOnchainTransaction(txid: second, amountSats: Int64(replacementValue))
                }
                await showingReplacement?.value
                sheets.isProfileDeletionOpen = false
                while sheets.isReplacingSheet || sheets.replacingSheetID != nil {
                    try await Task.sleep(for: .milliseconds(20))
                }

                let expected: [String?] = switch (replacementValue, wait) {
                case (nil, _): []
                case (10000, _): [first]
                case (_, .activity): [first, second]
                case (_, .anotherSheet): [first, second]
                case (_, .deleteProfile): [second]
                }
                let message = "waits for \(wait), replaced by \(replacementValue ?? 0)"
                // A sheet that waits for the closing one and a replacement's own have no order between them.
                if wait == .anotherSheet {
                    XCTAssertEqual(shown.count, expected.count, message)
                    XCTAssertEqual(Set(shown), Set(expected), message)
                } else {
                    XCTAssertEqual(shown, expected, message)
                }
            }
        }
    }

    @MainActor
    func testAPaymentDroppedBeforeItCountsAsSeenShowsOnceItIsBack() async throws {
        let sheets = SheetViewModel()
        let app = AppViewModel(sheetViewModel: sheets, navigationViewModel: NavigationViewModel())
        let txid = UUID().uuidString
        try await activity.insert(.onchain(received(txid: txid)))
        let showing = app.presentReceivedSheetForOnchainTransaction(txid: txid, amountSats: 10000)
        app.handleLdkNodeEvent(.onchainTransactionEvicted(txid: txid))
        await showing?.value
        XCTAssertNil(sheets.activeSheetConfiguration)

        await app.presentReceivedSheetForOnchainTransaction(txid: txid, amountSats: 10000)?.value

        XCTAssertEqual(sheets.receivedTxSheetItem?.details.receiptPayment, txid)
    }

    private func makeService(
        bump: ((String, UInt32) async throws -> String)? = nil
    ) -> Bitkit.ActivityService {
        Bitkit.ActivityService(
            coreService: .shared,
            channelLookup: { _, _, _ in nil },
            nodeTransactionLookup: { _ in nil },
            bumpFeeByRbf: bump ?? { _, _ in self.replacementTxid }
        )
    }

    private func assertReplacement(_ service: Bitkit.ActivityService, rate: UInt64) async throws {
        let stored = try await service.getOnchainActivityByTxId(txid: replacementTxid)
        let replacement = try XCTUnwrap(stored)
        XCTAssertEqual(replacement.feeRate, rate)
        XCTAssertEqual(replacement.fee, 2500, "The replacement's real total fee must not be copied from its parent")
        XCTAssertEqual(
            TransactionSpeed.feeTierKeyComponent(for: replacement.feeRate, feeEstimates: FeeRates(fast: 20, mid: 10, slow: 5)),
            "fast"
        )
    }

    private func payment(txid: String, fee: UInt64 = 2500, confirmed: Bool = false) -> PaymentDetails {
        PaymentDetails(
            id: "payment-\(txid)",
            kind: .onchain(
                txid: txid,
                status: confirmed ? .confirmed(blockHash: String(repeating: "0", count: 64), height: 100, timestamp: timestamp) : .unconfirmed
            ),
            amountMsat: 10000 * 1000, feePaidMsat: fee * 1000, direction: .outbound, status: .pending,
            latestUpdateTimestamp: timestamp + (confirmed ? 100 : 0)
        )
    }

    private func onchain(txid: String, fee: UInt64 = 100) -> OnchainActivity {
        OnchainActivity(
            walletId: Bitkit.WalletScope.default, id: txid, txType: .sent, txId: txid, value: 10000, fee: fee, feeRate: 1,
            address: "bcrt1qrecipient", confirmed: false, timestamp: timestamp, isBoosted: false, boostTxIds: [],
            isTransfer: false, doesExist: true, confirmTimestamp: nil, channelId: nil, transferTxId: nil, contact: nil,
            createdAt: timestamp, updatedAt: timestamp, seenAt: nil
        )
    }

    private func received(txid: String, value: UInt64 = 10000) -> OnchainActivity {
        var received = onchain(txid: txid)
        received.txType = .received
        received.value = value
        return received
    }

    private enum TestError: Error {
        case bumpFailed
    }
}
