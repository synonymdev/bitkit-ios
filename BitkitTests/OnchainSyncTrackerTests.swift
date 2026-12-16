@testable import Bitkit
import LDKNode
import XCTest

final class OnchainSyncTrackerTests: XCTestCase {
    func testWalletSyncIsEnoughWithoutExtraWallets() {
        var tracker = OnchainSyncTracker()

        tracker.record(.onchainWallet, height: 100, hasAdditionalWallets: false)

        XCTAssertEqual(tracker.allWalletsSyncedHeight, 100)
    }

    func testExtraWalletsMustSyncTooAndTheLowerHeightCounts() {
        var tracker = OnchainSyncTracker()

        tracker.record(.onchainWallet, height: 100, hasAdditionalWallets: true)
        XCTAssertNil(tracker.allWalletsSyncedHeight)

        tracker.record(.additionalOnchainWallets, height: 98, hasAdditionalWallets: true)
        XCTAssertEqual(tracker.allWalletsSyncedHeight, 98)
    }

    func testAnExtraWalletAddedAfterTheWalletSyncedWaitsForItsPass() {
        var tracker = OnchainSyncTracker()

        tracker.record(.onchainWallet, height: 100, hasAdditionalWallets: false)
        XCTAssertEqual(tracker.allWalletsSyncedHeight, 100)

        tracker.record(.onchainWallet, height: 101, hasAdditionalWallets: true)
        XCTAssertNil(tracker.allWalletsSyncedHeight)

        tracker.record(.additionalOnchainWallets, height: 101, hasAdditionalWallets: true)
        XCTAssertEqual(tracker.allWalletsSyncedHeight, 101)
    }

    func testExtraWalletsReAddedAfterRemovalWaitForANewPass() {
        var tracker = OnchainSyncTracker()
        tracker.record(.onchainWallet, height: 100, hasAdditionalWallets: true)
        tracker.record(.additionalOnchainWallets, height: 100, hasAdditionalWallets: true)

        tracker.record(.onchainWallet, height: 101, hasAdditionalWallets: false)
        XCTAssertEqual(tracker.allWalletsSyncedHeight, 101)

        tracker.record(.onchainWallet, height: 102, hasAdditionalWallets: true)
        XCTAssertNil(tracker.allWalletsSyncedHeight)
    }

    func testOtherSyncTypesAndANodeRestartDoNotCount() {
        var tracker = OnchainSyncTracker()

        tracker.record(.lightningWallet, height: 100, hasAdditionalWallets: false)
        XCTAssertNil(tracker.allWalletsSyncedHeight)

        tracker.record(.onchainWallet, height: 100, hasAdditionalWallets: false)
        tracker.reset()
        XCTAssertNil(tracker.allWalletsSyncedHeight)
    }
}
