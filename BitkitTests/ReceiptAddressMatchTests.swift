@testable import Bitkit
import BitkitCore
import XCTest

final class ReceiptAddressMatchTests: XCTestCase {
    private let address = "bcrt1qfn50lqawrce0evh66qrnlt8j447lwmeyqp5gmd"
    private let rowTime: UInt64 = 1_765_000_000

    func testAReceiptInABlockShortlyBeforeTheRowMatches() {
        let receipt = receipt(id: "paid", timestamp: rowTime - 30 * 60)
        XCTAssertEqual(ActivityService.onlyReceiptAt(row(createdAt: rowTime), in: [receipt]), "paid")
    }

    func testAReceiptFromAnEarlierRequestAtAReusedAddressDoesNotMatch() {
        let old = receipt(id: "earlier", timestamp: rowTime - 3 * 24 * 60 * 60)
        XCTAssertNil(ActivityService.onlyReceiptAt(row(createdAt: rowTime), in: [old]))
        let new = receipt(id: "paid", timestamp: rowTime + 600)
        XCTAssertEqual(ActivityService.onlyReceiptAt(row(createdAt: rowTime), in: [old, new]), "paid")
    }

    func testAnAndroidRowInMillisecondsComparesInSeconds() {
        let receipt = receipt(id: "paid", timestamp: rowTime + 600)
        XCTAssertEqual(ActivityService.onlyReceiptAt(row(createdAt: rowTime * 1000), in: [receipt]), "paid")
        let old = self.receipt(id: "earlier", timestamp: rowTime - 3 * 24 * 60 * 60)
        XCTAssertNil(ActivityService.onlyReceiptAt(row(createdAt: rowTime * 1000), in: [old]))
    }

    func testTwoReceiptsAfterTheRowLeaveThePaymentUnknown() {
        let receipts = [receipt(id: "a", timestamp: rowTime + 60), receipt(id: "b", timestamp: rowTime + 120)]
        XCTAssertNil(ActivityService.onlyReceiptAt(row(createdAt: rowTime), in: receipts))
    }

    private func row(createdAt: UInt64) -> PreActivityMetadata {
        PreActivityMetadata(
            walletId: WalletScope.default, paymentId: "request", tags: ["rent"], paymentHash: nil, txId: nil,
            address: address, isReceive: true, feeRate: 0, isTransfer: false, channelId: nil, createdAt: createdAt
        )
    }

    private func receipt(id: String, timestamp: UInt64) -> OnchainActivity {
        OnchainActivity(
            walletId: WalletScope.default, id: id, txType: .received, txId: id, value: 15000,
            fee: 0, feeRate: 0, address: address, confirmed: true, timestamp: timestamp,
            isBoosted: false, boostTxIds: [], isTransfer: false, doesExist: true, confirmTimestamp: timestamp,
            channelId: nil, transferTxId: nil, contact: nil, createdAt: timestamp, updatedAt: timestamp, seenAt: nil
        )
    }
}
