@testable import Bitkit
import BitkitCore
import os
import XCTest

final class OnchainBoostTests: XCTestCase {
    private let testDbPath = FileManager.default.temporaryDirectory
        .appendingPathComponent("OnchainBoostTests-\(UUID().uuidString)", isDirectory: true)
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

    func testAFailedBoostChangesNothing() async throws {
        do {
            try await activity.boostOnchainTransaction(activityId: originalTxid) { _, _ in throw TestError.bumpFailed }
            XCTFail("Expected a failed boost")
        } catch {
            let wrapped = try XCTUnwrap(error as? Bitkit.AppError)
            XCTAssertTrue(wrapped.underlyingError is TestError)
        }
        let original = try await activity.getOnchainActivityByTxId(txid: originalTxid)
        XCTAssertEqual(original?.feeRate, 1)
        XCTAssertEqual(original?.isBoosted, false)
    }

    func testOnlyTheChildOfABoostIsRecordedByTheApp() throws {
        let txid = String(repeating: "cd", count: 32)
        // The wallet's events link a replacement
        XCTAssertNil(try ActivityListViewModel.boostToRecord(.accepted(txid: txid), isCpfp: false))
        XCTAssertEqual(try ActivityListViewModel.boostToRecord(.accepted(txid: txid), isCpfp: true), txid)
        // A boost that may be out is left to the events; a refused one fails
        for isCpfp in [false, true] {
            XCTAssertNil(try ActivityListViewModel.boostToRecord(.unknown(txid: txid), isCpfp: isCpfp))
            XCTAssertThrowsError(try ActivityListViewModel.boostToRecord(.rejected(txid: txid, reason: "refused"), isCpfp: isCpfp))
        }
    }

    @MainActor
    func testABoostThatWentOutIsNoFailureWhenTheRefreshAfterItFails() async throws {
        let outcome = OnchainSendOutcome.accepted(txid: replacementTxid)
        let service = activity, id = originalTxid
        let wallet = WalletViewModel(
            transferService: TransferService(lightningService: .shared),
            sheetViewModel: SheetViewModel(), feeEstimatesManager: FeeEstimatesManager()
        )
        var refreshError: Error?
        let result = try await BoostSheet.boost {
            try await ActivityListViewModel.boost(activityId: id, prepared: Self.prepared { outcome }, activities: service, handOn: Self.notFollowed)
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

        do {
            _ = try await BoostSheet.boost {
                try await ActivityListViewModel.boost(
                    activityId: id, prepared: Self.prepared { .rejected(txid: id, reason: "refused") }, activities: service, handOn: Self.notFollowed
                )
            }
            refresh: {
                XCTFail("Nothing went out")
            }
            XCTFail("A refused boost passed")
        } catch {}
    }

    /// The swipe sends the transaction whose fee the sheet shows, and no other one is made.
    @MainActor
    func testTheBoostOfAReceivedPaymentIsTheOneTheSheetShows() async throws {
        let parent = String(repeating: "4", count: 64)
        var received = onchain(txid: parent)
        received.txType = .received
        received.value = 100_000
        try await activity.insert(.onchain(received))
        let backend = ObservingBackend(), txid = replacementTxid
        let sent = OSAllocatedUnfairLock(initialState: 0)
        backend.onPrepareBoost = { _, _ in
            Self.prepared(txid: txid, feeSats: 4070) {
                sent.withLock { $0 += 1 }
                return .accepted(txid: txid)
            }
        }
        backend.cpfpRate = { asked, own in
            XCTAssertEqual(asked, parent)
            XCTAssertEqual(own, 3)
            return 37
        }

        let fee = BoostFee(activity: received, wallet: backend)
        await fee.open { 3 }
        XCTAssertEqual(fee.rate, 37)
        XCTAssertEqual(fee.totalSats, 4070)
        XCTAssertNil(fee.addedSats, "The parent's fee is not replaced")
        let swiped = await fee.swiped()
        let prepared = try XCTUnwrap(swiped)
        let outcome = try await ActivityListViewModel.boost(activityId: parent, prepared: prepared, activities: activity)
        XCTAssertEqual(outcome, .accepted(txid: txid))
        XCTAssertEqual(backend.boosts, ["child 37"])
        XCTAssertEqual(sent.withLock { $0 }, 1)
        let boosted = try await activity.getOnchainActivityByTxId(txid: parent)
        XCTAssertEqual(boosted?.boostTxIds, [txid])
    }

    /// What was prepared is freed when it was not sent, also when it did not get as far as the broadcast.
    func testABoostThatIsNotSentFreesItsCoins() async throws {
        let released = OSAllocatedUnfairLock(initialState: false)
        var prepared = Self.prepared {
            XCTFail("Nothing may be sent")
            return .accepted(txid: "")
        }
        prepared.release = { released.withLock { $0 = true } }
        do {
            _ = try await ActivityListViewModel.boost(activityId: "missing", prepared: prepared, activities: activity)
            XCTFail("There is no payment to boost")
        } catch {}
        XCTAssertTrue(released.withLock { $0 })
    }

    func testABoostThatWentOutIsNoFailureWhenItCannotBeRecorded() async throws {
        let parent = String(repeating: "3", count: 64)
        var received = onchain(txid: parent)
        received.txType = .received
        try await activity.insert(.onchain(received))
        let outcome = OnchainSendOutcome.accepted(txid: replacementTxid)
        let activity = activity, id = received.id
        let prepared = Self.prepared {
            _ = try await activity.delete(id: id)
            return outcome
        }
        let result = try await ActivityListViewModel.boost(activityId: id, prepared: prepared, activities: activity)
        XCTAssertEqual(result, outcome)
    }

    private static let notFollowed: OnchainHandOn = { _ in OnchainHandedOn() }

    private static func prepared(
        txid: String = String(repeating: "2", count: 64), feeSats: UInt64 = 500, broadcast: @escaping () async throws -> OnchainSendOutcome
    ) -> Bitkit.PreparedOnchainSend {
        Bitkit.PreparedOnchainSend(txid: txid, inputs: [], recipientAmountSats: 10000, miningFeeSats: feeSats, broadcast: broadcast)
    }

    private func onchain(txid: String) -> OnchainActivity {
        OnchainActivity(
            walletId: Bitkit.WalletScope.default, id: txid, txType: .sent, txId: txid, value: 10000, fee: 100, feeRate: 1,
            address: "bcrt1qrecipient", confirmed: false, timestamp: timestamp, isBoosted: false, boostTxIds: [],
            isTransfer: false, doesExist: true, confirmTimestamp: nil, channelId: nil, transferTxId: nil, contact: nil,
            createdAt: timestamp, updatedAt: timestamp, seenAt: nil
        )
    }

    private enum TestError: Error {
        case bumpFailed
    }
}
