@testable import Bitkit
import XCTest

final class AppRootContentTests: XCTestCase {
    func testWipeGateWinsOverEveryOtherRootState() {
        for flags in 0 ..< 16 {
            let content = AppRootContent.resolve(
                isWipeGateUp: true,
                isTrezorEmulatorTesting: flags & 1 != 0,
                isShowingMigrationLoading: flags & 2 != 0,
                isRecoveryShown: flags & 4 != 0,
                hasCriticalUpdate: flags & 8 != 0
            )
            XCTAssertEqual(content, .wipeGate, "flags: \(flags)")
        }
    }

    func testWithoutTheGateTheRootKeepsItsOrder() {
        func resolve(trezor: Bool = false, migration: Bool = false, recovery: Bool = false, update: Bool = false) -> AppRootContent {
            AppRootContent.resolve(
                isWipeGateUp: false,
                isTrezorEmulatorTesting: trezor,
                isShowingMigrationLoading: migration,
                isRecoveryShown: recovery,
                hasCriticalUpdate: update
            )
        }

        XCTAssertEqual(resolve(trezor: true, migration: true, recovery: true, update: true), .trezorEmulatorTest)
        XCTAssertEqual(resolve(migration: true, recovery: true, update: true), .migrationLoading)
        XCTAssertEqual(resolve(recovery: true, update: true), .recovery)
        XCTAssertEqual(resolve(update: true), .criticalUpdate)
        XCTAssertEqual(resolve(), .wallet)
    }

    func testAWalletShowsItsMainViewOnlyOnceNothingElseIsUp() {
        func resolve(
            editing: Bool = false, initializing: Bool = false, restoring: Bool = false, locked: Bool = false
        ) -> ExistingWalletContent {
            ExistingWalletContent.resolve(
                isEditingConnection: editing, isInitializing: initializing, isRestoringWallet: restoring, isLocked: locked
            )
        }

        XCTAssertEqual(resolve(editing: true, initializing: true, restoring: true, locked: true), .connectionRecovery)
        XCTAssertEqual(resolve(initializing: true, restoring: true, locked: true), .initializing)
        XCTAssertEqual(resolve(restoring: true, locked: true), .restoreSuccess)
        XCTAssertEqual(resolve(locked: true), .pinCheck)
        XCTAssertEqual(resolve(), .main)
    }
}
