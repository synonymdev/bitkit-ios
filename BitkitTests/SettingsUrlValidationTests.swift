@testable import Bitkit
import XCTest

/// Regression + correctness tests for Electrum server URL validation.
/// The long-dotless-host case guards against catastrophic regex backtracking (ReDoS)
/// that previously froze the settings screen.
final class SettingsUrlValidationTests: XCTestCase {
    @MainActor
    func testElectrumUrlValidationRejectsLongDotlessHostQuickly() {
        let settings = SettingsViewModel.shared
        let longHost = String(repeating: "a", count: 40)

        let start = Date()
        let isValid = settings.isValidElectrumURL(longHost)
        let elapsed = Date().timeIntervalSince(start)

        XCTAssertFalse(isValid)
        XCTAssertLessThan(elapsed, 0.1, "Electrum validation must not catastrophically backtrack")
    }

    @MainActor
    func testElectrumUrlValidationAcceptsValidHosts() {
        let settings = SettingsViewModel.shared

        XCTAssertTrue(settings.isValidElectrumURL("electrum.blockstream.info"))
        XCTAssertTrue(settings.isValidElectrumURL("1.2.3.4"))
        XCTAssertTrue(settings.isValidElectrumURL("myhost.local"))
    }

    @MainActor
    func testElectrumUrlValidationRejectsBareDotlessHost() {
        let settings = SettingsViewModel.shared

        XCTAssertFalse(settings.isValidElectrumURL("foobar"))
    }
}
