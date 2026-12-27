@testable import Bitkit
import XCTest

/// The unit tests run inside the app, on a simulator that can hold a wallet somebody uses.
@MainActor
final class OnchainLiveWalletGuardTests: XCTestCase {
    func testAUnitTestNeverOpensTheRealWallet() async {
        XCTAssertTrue(WipeCoordinator.shared.allowsWalletWork, "only the guard can refuse here")
        XCTAssertFalse(OnchainWalletEnvironment.live.allowsOpen())
        do {
            _ = try await OnchainWalletService.shared.open(walletIndex: 0)
            XCTFail("Opened the wallet of the simulator")
        } catch {
            XCTAssertEqual(error as? OnchainWalletOpenError, .wipePending)
        }
        let walletIndex = await OnchainWalletService.shared.openWalletIndex
        XCTAssertNil(walletIndex)

        XCTAssertFalse(OnchainWalletStarterEnvironment.live.allowsWork())
    }

    /// The host app connects the wallet at launch, but a test never opens the one on this phone.
    func testTheHostAppNeverOpensTheWallet() async {
        await OnchainWalletStarter.shared.retry()
        XCTAssertFalse(OnchainWalletStarter.shared.readiness.isOpen)
        let index = await OnchainWalletService.shared.openWalletIndex
        XCTAssertNil(index)
    }

    func testTheAppUsesTheOnchainWalletForWatchOnlyAccounts() {
        _ = OnchainWalletWiring.shared
        XCTAssertTrue(Bitkit.WatchOnlyAccountManager.shared.tracker is OnchainWatchOnlyAccounts)
    }
}
