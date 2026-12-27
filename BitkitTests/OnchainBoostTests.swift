@testable import Bitkit
import BitkitCore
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
        let backend = ObservingBackend()
        let outcome = OnchainSendOutcome.accepted(txid: replacementTxid)
        backend.boost = { outcome }
        let service = activity, id = originalTxid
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
        let result = try await ActivityListViewModel.boost(activityId: id, feeRate: 25, wallet: backend, activities: activity)
        XCTAssertEqual(result, outcome)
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
