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
        _ = try await boost(service, activityId: originalTxid, feeRate: 25)

        let pending = try await service.getPreActivityMetadata(searchKey: replacementTxid)
        XCTAssertEqual(pending?.feeRate, 25, "The fee rate must be keyed by the replacement txid, not just stored on the original")
        XCTAssertEqual(pending?.txId, replacementTxid)

        try await service.syncPaymentsAsReleased([payment(txid: replacementTxid)])
        try await assertReplacement(service, rate: 25)
        let consumed = try await service.getPreActivityMetadata(searchKey: replacementTxid)
        XCTAssertNil(consumed, "Core should consume the pending fee metadata when it creates the replacement")

        let newService = makeService()
        try await newService.syncPaymentsAsReleased([payment(txid: replacementTxid, confirmed: true)])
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

        _ = try await boost(service, activityId: originalTxid, feeRate: 25)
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

        _ = try await boost(service, activityId: originalTxid, feeRate: 25)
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
        _ = try await boost(service, activityId: originalTxid, feeRate: 25)
        try await service.syncPaymentsAsReleased([payment(txid: replacementTxid)])

        try await assertReplacement(service, rate: 25)
        let stored = try await service.getOnchainActivityByTxId(txid: replacementTxid)
        let replacement = try XCTUnwrap(stored)
        let tags = try await service.tags(forActivity: replacement.id)
        XCTAssertEqual(tags, ["pending-tag"])
    }

    func testRepeatedBoostRecordsEachReplacementRateSeparately() async throws {
        let nextTxid = String(repeating: "3", count: 64)
        let service = makeService { txid, _ in txid == self.originalTxid ? self.replacementTxid : nextTxid }
        _ = try await boost(service, activityId: originalTxid, feeRate: 25)
        try await service.syncPaymentsAsReleased([payment(txid: replacementTxid)])
        let stored = try await service.getOnchainActivityByTxId(txid: replacementTxid)
        let replacement = try XCTUnwrap(stored)

        _ = try await boost(service, activityId: replacement.id, feeRate: 40)
        try await service.syncPaymentsAsReleased([payment(txid: nextTxid, fee: 4000)])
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

        let txid = try await boost(service, activityId: originalTxid, feeRate: 25)
        XCTAssertEqual(txid, replacementTxid)
        let metadata = try await service.getPreActivityMetadata(searchKey: replacementTxid)
        XCTAssertNil(metadata, "Core rejects the record when the original is gone, so nothing is stored")
    }

    func testReplacedAndReorgEventsAfterBoostKeepBoostedRate() async throws {
        let service = makeService()
        _ = try await boost(service, activityId: originalTxid, feeRate: 25)
        try await service.syncPaymentsAsReleased([payment(txid: replacementTxid)])

        try await service.handleOnchainTransactionReplaced(txid: originalTxid, conflicts: [replacementTxid])
        try await assertReplacement(service, rate: 25)
        let replaced = try await service.getOnchainActivityByTxId(txid: replacementTxid)
        XCTAssertEqual(replaced?.boostTxIds, [originalTxid])
        let original = try await service.getOnchainActivityByTxId(txid: originalTxid)
        XCTAssertEqual(original?.doesExist, false)

        try await service.syncPaymentsAsReleased([payment(txid: replacementTxid, confirmed: true)])
        try await service.handleOnchainTransactionReorged(txid: replacementTxid)
        try await assertReplacement(service, rate: 25)
        let reorged = try await service.getOnchainActivityByTxId(txid: replacementTxid)
        XCTAssertEqual(reorged?.confirmed, false)
    }

    func testFailedBoostDoesNotRecordReplacementMetadata() async throws {
        let service = makeService { _, _ in throw TestError.bumpFailed }
        do {
            _ = try await boost(service, activityId: originalTxid, feeRate: 25)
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
        _ = try await boost(service, activityId: originalTxid, feeRate: 25)

        try await service.upsertOnchainActivityPreservingFeeRate(stale)
        try await assertReplacement(service, rate: 25)
    }

    func testAReplacementIsRecordedByTheAppOnlyForAWalletWhoseEventsDoNotLinkIt() throws {
        let txid = String(repeating: "cd", count: 32)
        // ldk-node: the app records both kinds
        XCTAssertEqual(try ActivityListViewModel.boostToRecord(.accepted(txid: txid), isCpfp: false, replacementsComeAsEvents: false), txid)
        XCTAssertEqual(try ActivityListViewModel.boostToRecord(.accepted(txid: txid), isCpfp: true, replacementsComeAsEvents: false), txid)
        // A wallet whose events link the replacement: only the child is recorded
        XCTAssertNil(try ActivityListViewModel.boostToRecord(.accepted(txid: txid), isCpfp: false, replacementsComeAsEvents: true))
        XCTAssertEqual(try ActivityListViewModel.boostToRecord(.accepted(txid: txid), isCpfp: true, replacementsComeAsEvents: true), txid)
        // A boost that may be out is left to the events; a refused one fails
        for linked in [false, true] {
            XCTAssertNil(try ActivityListViewModel.boostToRecord(.unknown(txid: txid), isCpfp: false, replacementsComeAsEvents: linked))
            XCTAssertThrowsError(
                try ActivityListViewModel.boostToRecord(.rejected(txid: txid, reason: "refused"), isCpfp: false, replacementsComeAsEvents: linked)
            )
        }
        XCTAssertFalse(LdkOnchainBackend.shared.replacementsComeAsEvents)
    }

    /// ldk-node's sync throws without a running node and at every server error.
    @MainActor
    func testABoostThatWentOutIsNoFailureWhenTheRefreshAfterItFails() async throws {
        let backend = ObservingBackend()
        let outcome = OnchainSendOutcome.accepted(txid: replacementTxid)
        backend.boost = { outcome }
        let service = makeService(), id = originalTxid
        let wallet = WalletViewModel(
            transferService: TransferService(lightningService: .shared),
            sheetViewModel: SheetViewModel(), feeEstimatesManager: FeeEstimatesManager()
        )
        var refreshError: Error?
        let result = try await BoostSheet.boost {
            try await ActivityListViewModel.boost(activityId: id, feeRate: 25, wallet: backend, activities: service)
        } refresh: {
            do {
                try await wallet.sync()
            } catch {
                refreshError = error
                throw error
            }
        }
        XCTAssertNotNil(refreshError)
        XCTAssertEqual(result, outcome)

        backend.boost = { .rejected(txid: id, reason: "refused") }
        do {
            _ = try await BoostSheet.boost {
                try await ActivityListViewModel.boost(activityId: id, feeRate: 25, wallet: backend, activities: service)
            }
            refresh: {
                XCTFail("Nothing went out")
            }
            XCTFail("A refused boost passed")
        } catch {}
    }

    /// The sheet asks for the child's rate with the app's fast rate, and what it shows is what the child is made at.
    func testABoostOfAReceivedPaymentPaysTheRateTheSheetShows() async throws {
        let parent = String(repeating: "4", count: 64)
        var received = onchain(txid: parent)
        received.txType = .received
        received.value = 100_000
        try await activity.insert(.onchain(received))
        let backend = ObservingBackend(), txid = replacementTxid
        backend.boost = { .accepted(txid: txid) }
        backend.cpfpRate = { asked, own in
            XCTAssertEqual(asked, parent)
            XCTAssertEqual(own, 3)
            return 37
        }

        var fee = BoostFee(activity: received)
        try await fee.recommend(BoostFee.recommendation(for: received, fastRate: 3, wallet: backend))
        XCTAssertEqual(fee.rate, 37)
        XCTAssertEqual(fee.totalSats, 37 * 250)
        _ = try await ActivityListViewModel.boost(activityId: parent, feeRate: fee.rate, wallet: backend, activities: activity)

        fee.edit()
        fee.raise()
        XCTAssertEqual(fee.rate, 38)
        XCTAssertEqual(fee.totalSats, 38 * 250)
        _ = try await ActivityListViewModel.boost(activityId: parent, feeRate: fee.rate, wallet: backend, activities: activity)
        XCTAssertEqual(backend.childRates, [37, 38])
    }

    func testABoostThatWentOutIsNoFailureWhenItCannotBeRecorded() async throws {
        let parent = String(repeating: "3", count: 64)
        var received = onchain(txid: parent)
        received.txType = .received
        try await activity.insert(.onchain(received))
        let backend = ObservingBackend()
        let outcome = OnchainSendOutcome.accepted(txid: replacementTxid)
        let activity = activity, id = received.id
        backend.boost = {
            _ = try await activity.delete(id: id)
            return outcome
        }
        let result = try await ActivityListViewModel.boost(activityId: id, feeRate: 25, wallet: backend, activities: makeService())
        XCTAssertEqual(result, outcome)
    }

    func testSameTxidInHardwareWalletIsNotModifiedByNativeBoost() async throws {
        let service = makeService()
        var hardware = onchain(txid: replacementTxid, fee: 2500)
        hardware.walletId = "trezor:test"
        hardware.feeRate = 7
        try await service.insert(.onchain(hardware))
        _ = try await boost(service, activityId: originalTxid, feeRate: 25)
        try await service.syncPaymentsAsReleased([payment(txid: replacementTxid)])
        try await assertReplacement(service, rate: 25)

        let stored = try await service.getOnchainActivityByTxId(txid: replacementTxid, walletId: hardware.walletId)
        XCTAssertEqual(stored?.feeRate, 7)
    }

    private var bump: (String, UInt32) async throws -> String = { _, _ in "" }

    private func makeService(
        bump: ((String, UInt32) async throws -> String)? = nil
    ) -> Bitkit.ActivityService {
        self.bump = bump ?? { _, _ in self.replacementTxid }
        return Bitkit.ActivityService(
            coreService: .shared,
            channelLookup: { _, _, _ in nil },
            nodeTransactionLookup: { _ in nil }
        )
    }

    /// Boosts with the replacement the test's wallet hands out, and returns its ID.
    @discardableResult
    private func boost(_ service: Bitkit.ActivityService, activityId: String, feeRate: UInt32) async throws -> String {
        let bump = bump
        let sent = SentBoost()
        try await service.boostOnchainTransaction(activityId: activityId, feeRate: feeRate) { txid, _ in
            let replacement = try await bump(txid, feeRate)
            sent.txid = replacement
            return replacement
        }
        return try XCTUnwrap(sent.txid)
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

    private enum TestError: Error {
        case bumpFailed
    }
}

private final class SentBoost: @unchecked Sendable {
    var txid: String?
}
