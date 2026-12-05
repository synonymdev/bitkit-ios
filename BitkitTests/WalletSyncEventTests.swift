@testable import Bitkit
import LDKNode
import XCTest

/// ldk-node syncs the extra wallets in their own background pass, which reports their lowest tip.
@MainActor
final class WalletSyncEventTests: XCTestCase {
    private func makeWallet() -> WalletViewModel {
        WalletViewModel(
            transferService: Bitkit.TransferService(lightningService: .shared),
            sheetViewModel: SheetViewModel(),
            feeEstimatesManager: FeeEstimatesManager()
        )
    }

    func testTheExtraWalletsPassLeavesTheSyncFlagAndChainTipAlone() {
        let wallet = makeWallet()

        wallet.applySyncProgress(.onchainWallet, blockHeight: 100)
        XCTAssertTrue(wallet.isSyncingWallet)
        wallet.applySyncCompleted(.onchainWallet, blockHeight: 100)
        XCTAssertFalse(wallet.isSyncingWallet)

        wallet.applySyncProgress(.additionalOnchainWallets, blockHeight: 98)
        XCTAssertFalse(wallet.isSyncingWallet)
        wallet.applySyncCompleted(.additionalOnchainWallets, blockHeight: 98)
        XCTAssertEqual(wallet.currentBlockHeight, 100)
    }

    func testTheExtraWalletsPassDoesNotEndAWalletSyncInProgress() {
        let wallet = makeWallet()

        wallet.applySyncProgress(.onchainWallet, blockHeight: 100)
        wallet.applySyncCompleted(.additionalOnchainWallets, blockHeight: 98)

        XCTAssertTrue(wallet.isSyncingWallet)
    }

    func testAManualSyncKeepsTheFlagUntilItReturns() {
        let wallet = makeWallet()
        wallet.isSyncingWallet = true
        wallet.isManualSyncInFlight = true

        wallet.applySyncCompleted(.onchainWallet, blockHeight: 100)

        XCTAssertTrue(wallet.isSyncingWallet)
        XCTAssertEqual(wallet.currentBlockHeight, 100)
    }
}
