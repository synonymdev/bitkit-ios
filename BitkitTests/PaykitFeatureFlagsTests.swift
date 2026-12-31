@testable import Bitkit
import Observation
import os
import XCTest

final class PaykitFeatureFlagsTests: XCTestCase {
    func testTheSwitchIsOnUntilTurnedOffAndKeepsTheValueOf32() throws {
        let defaults = try makeIsolatedDefaults()
        XCTAssertTrue(PaykitUISwitch(defaults: defaults).isOn)

        defaults.set(false, forKey: "paykitUiEnabled")
        XCTAssertFalse(PaykitUISwitch(defaults: defaults).isOn)

        PaykitUISwitch(defaults: defaults).isOn = true
        XCTAssertTrue(PaykitUISwitch(defaults: defaults).isOn)
    }

    func testPaykitIsThereOnlyWhereItsWalletCanOpen() {
        #if FEATURE_PAYKIT_UI_DISABLED
            let isBuiltIn = false
        #else
            let isBuiltIn = true
        #endif
        XCTAssertFalse(PaykitFeatureFlags.isUIAvailable(dispatchOrigin: nil), "Its screens would show and none of them could work")
        XCTAssertEqual(PaykitFeatureFlags.isUIAvailable(dispatchOrigin: "https://dispatch.test"), isBuiltIn)
        XCTAssertEqual(PaykitFeatureFlags.isUIAvailable, isBuiltIn, "This build has a Dispatch")
    }

    func testAContactIsPaidWithoutARequestOnlyWherePaykitIsOn() {
        XCTAssertEqual(PaykitFeatureFlags.canPayWithoutRequest, PaykitFeatureFlags.isUIEnabled)
        for origin in [nil, "https://dispatch.test"] {
            XCTAssertEqual(
                PaykitFeatureFlags.canPayWithoutRequest(dispatchOrigin: origin, isSwitchOn: true),
                PaykitFeatureFlags.isUIAvailable(dispatchOrigin: origin)
            )
            XCTAssertFalse(PaykitFeatureFlags.canPayWithoutRequest(dispatchOrigin: origin, isSwitchOn: false))
        }
        XCTAssertFalse(PaykitFeatureFlags.canPayWithoutRequest(dispatchOrigin: nil, isSwitchOn: true), "Mainnet has no Dispatch")
    }

    func testAViewThatReadsTheSwitchFollowsIt() throws {
        let paykit = try PaykitUISwitch(defaults: makeIsolatedDefaults())
        let changes = OSAllocatedUnfairLock(initialState: 0)
        withObservationTracking {
            _ = paykit.isOn
        } onChange: {
            changes.withLock { $0 += 1 }
        }

        paykit.isOn = false

        XCTAssertEqual(changes.withLock { $0 }, 1)
    }

    func testAllowancesNeedDevModeAndTheFlagToDifferFromTheDefault() {
        for defaultValue in [true, false] {
            XCTAssertEqual(PaykitFeatureFlags.areAllowancesEnabled(isDevModeEnabled: false, override: nil, default: defaultValue), defaultValue)
            XCTAssertEqual(
                PaykitFeatureFlags.areAllowancesEnabled(isDevModeEnabled: false, override: !defaultValue, default: defaultValue),
                defaultValue
            )
            XCTAssertEqual(PaykitFeatureFlags.areAllowancesEnabled(isDevModeEnabled: true, override: nil, default: defaultValue), defaultValue)
            XCTAssertTrue(PaykitFeatureFlags.areAllowancesEnabled(isDevModeEnabled: true, override: true, default: defaultValue))
            XCTAssertFalse(PaykitFeatureFlags.areAllowancesEnabled(isDevModeEnabled: true, override: false, default: defaultValue))
        }
    }

    func testTurningDevModeOffFallsBackToTheDefault() {
        let override = !PaykitFeatureFlags.allowancesEnabledByDefault
        XCTAssertEqual(PaykitFeatureFlags.areAllowancesEnabled(isDevModeEnabled: true, override: override), override)
        XCTAssertEqual(
            PaykitFeatureFlags.areAllowancesEnabled(isDevModeEnabled: false, override: override),
            PaykitFeatureFlags.allowancesEnabledByDefault
        )
    }
}
