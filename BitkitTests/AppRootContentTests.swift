@testable import Bitkit
import XCTest

final class AppRootContentTests: XCTestCase {
    func testWipeGateWinsOverEveryOtherRootState() {
        for flags in 0 ..< 16 {
            let content = AppRootContent.resolve(
                isWipeGateUp: true,
                isTrezorEmulatorTesting: flags & 1 != 0,
                isRecoveryShown: flags & 2 != 0,
                hasCriticalUpdate: flags & 4 != 0,
                isProfileRecoveryBlocking: flags & 8 != 0
            )
            XCTAssertEqual(content, .wipeGate, "flags: \(flags)")
        }
    }

    func testWithoutTheGateTheRootKeepsItsOrder() {
        func resolve(trezor: Bool = false, recovery: Bool = false, update: Bool = false,
                     profile: Bool = false) -> AppRootContent
        {
            AppRootContent.resolve(
                isWipeGateUp: false,
                isTrezorEmulatorTesting: trezor,
                isRecoveryShown: recovery,
                hasCriticalUpdate: update,
                isProfileRecoveryBlocking: profile
            )
        }

        XCTAssertEqual(resolve(trezor: true, recovery: true, update: true), .trezorEmulatorTest)
        XCTAssertEqual(resolve(recovery: true, update: true), .recovery)
        XCTAssertEqual(resolve(update: true), .criticalUpdate)
        XCTAssertEqual(resolve(profile: true), .profileRecovery)
        XCTAssertEqual(resolve(update: true, profile: true), .criticalUpdate)
        XCTAssertEqual(resolve(), .wallet)
    }
}
