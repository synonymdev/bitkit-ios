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

        let isOpen = await OnchainWalletStarter.shared.ensureOpen()
        XCTAssertFalse(isOpen)
        XCTAssertEqual(OnchainWalletStarter.shared.readiness, OnchainReadiness(), "no other try follows")
    }
}
