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
}
