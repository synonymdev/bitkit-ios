import XCTest

final class ProfileRecoveryUITests: XCTestCase {
    private var app: XCUIApplication!
    /// On CI one accessibility query can take over 4 s, so a 5 s wait can end before its first answer.
    private let uiTimeout: TimeInterval = 30

    override func setUpWithError() throws {
        try super.setUpWithError()
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchArguments = ["-profile-recovery-ui-test", "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
    }

    override func tearDownWithError() throws {
        app.terminate()
        app = nil
        try super.tearDownWithError()
    }

    func testProfileControlsStayReadOnlyUntilSessionAndProfileRecover() {
        XCTAssertTrue(app.staticTexts["ProfileViewName"].waitForExistence(timeout: uiTimeout))
        assertReadOnlyControls()

        let popup = app.descendants(matching: .any)["ProfilePubkyCopiedToast"].firstMatch
        for id in ["ProfileCopy", "ProfileQRCode"] {
            XCTAssertTrue(popup.waitForNonExistence(timeout: 5))
            scrollToTop()
            app.buttons["ProfileFixtureResetClipboard"].tap()
            app.buttons["ProfileFixtureClipboard"].tap()
            waitForClipboard("not-copied")
            let copy = app.buttons[id]
            XCTAssertTrue(copy.isEnabled)
            copy.tap()
            XCTAssertTrue(popup.waitForExistence(timeout: uiTimeout))
            popup.tap()
            XCTAssertTrue(popup.waitForNonExistence(timeout: uiTimeout))
            app.buttons["ProfileFixtureClipboard"].tap()
            waitForClipboard("profile-recovery-fixture")
        }

        app.buttons["ProfileFixtureRestore"].tap()
        XCTAssertEqual(app.buttons["ProfileFixtureRestore"].value as? String, "Restored")
        assertReadOnlyControls()

        for outcome in ["ProfileFixtureFail", "ProfileFixtureLoad"] {
            scrollToBottom()
            let retry = app.buttons["ProfileRetry"]
            XCTAssertTrue(retry.isEnabled)
            retry.tap()
            waitForStatus("Loading")
            XCTAssertFalse(retry.isEnabled)
            assertReadOnlyControls()
            app.buttons[outcome].tap()
            waitForStatus("Idle")
        }

        XCTAssertTrue(app.buttons["ProfileRetry"].waitForNonExistence(timeout: uiTimeout))
        XCTAssertFalse(app.buttons["ProfileSignOut"].exists)
        XCTAssertTrue(app.buttons["ProfileAddTag"].isEnabled)
        XCTAssertTrue(app.buttons["Tag-public-tag-delete"].exists)
        scrollToTop()
        let edit = app.buttons["ProfileEdit"]
        XCTAssertTrue(edit.isEnabled)
        edit.tap()
        XCTAssertTrue(app.staticTexts["ProfileFixtureEditing"].waitForExistence(timeout: uiTimeout))
    }

    func testRestoredProfileDisconnectReachesOriginalOwnerCleanup() {
        XCTAssertTrue(app.staticTexts["ProfileViewName"].waitForExistence(timeout: 10))
        app.buttons["ProfileFixtureRestore"].tap()
        XCTAssertEqual(app.buttons["ProfileFixtureRestore"].value as? String, "Restored")
        scrollToBottom()
        app.buttons["ProfileSignOut"].tap()
        let confirm = app.alerts.buttons["Disconnect"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        let state = app.staticTexts["ProfileFixtureLocalState"]
        XCTAssertEqual(state.label, "Credentials: present, watermark: 42, remote: 0")
        confirm.tap()
        let prepared = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "label == %@", "Credentials: present, watermark: 42, remote: 1"), object: state
        )
        XCTAssertEqual(XCTWaiter.wait(for: [prepared], timeout: 5), .completed)
        XCTAssertEqual(app.staticTexts["ProfileFixturePendingID"].label, "None")
    }

    func testDisconnectConfirmedAfterTheProfileCameBackSaysToTryAgain() {
        app.terminate()
        app.launchArguments.append("-profile-restore-under-alert")
        app.launch()
        XCTAssertTrue(app.staticTexts["ProfileCachedName"].waitForExistence(timeout: uiTimeout))
        scrollToBottom()
        app.buttons["ProfileSignOut"].tap()
        let confirm = app.alerts.buttons["Disconnect"]
        XCTAssertTrue(confirm.waitForExistence(timeout: uiTimeout))
        XCTAssertTrue(app.staticTexts["ProfileViewName"].waitForExistence(timeout: uiTimeout))
        XCTAssertTrue(confirm.exists, "The alert stays open when the profile comes back behind it")
        confirm.tap()
        XCTAssertTrue(app.staticTexts["Please try again."].waitForExistence(timeout: uiTimeout))
        XCTAssertEqual(app.staticTexts["ProfileFixtureLocalState"].label, "Credentials: present, watermark: 42, remote: 0")
        XCTAssertEqual(app.staticTexts["ProfileFixturePendingID"].label, "None")
    }

    func testFailedDisconnectRetainsSafetyStateUntilExplicitLocalCompletion() {
        XCTAssertTrue(app.staticTexts["ProfileViewName"].waitForExistence(timeout: 10))
        scrollToBottom()
        app.buttons["ProfileSignOut"].tap()
        app.alerts.buttons["Disconnect"].tap()
        waitForStatus("Disconnecting")
        let pending = app.staticTexts["ProfileFixturePendingID"].label
        XCTAssertNotEqual(pending, "None")
        XCTAssertEqual(app.staticTexts["ProfileFixtureLocalState"].label, "Credentials: present, watermark: 42, remote: 0")
        app.buttons["ProfileFixtureFail"].tap()
        waitForStatus("Idle")
        // The fixture holds the failure toast over its buttons until it is dragged away.
        waitForErrorToast("Disconnect Profile")
        let disconnect = app.buttons["ProfileRecoveryDisconnect"]
        XCTAssertTrue(disconnect.waitForExistence(timeout: 5))
        XCTAssertEqual(app.staticTexts["ProfileFixturePendingID"].label, pending)
        XCTAssertEqual(app.staticTexts["ProfileFixtureLocalState"].label, "Credentials: present, watermark: 42, remote: 0")
        XCTAssertFalse(app.staticTexts["ProfileViewName"].exists)
        app.buttons["ProfileFixtureRestore"].tap()
        XCTAssertEqual(app.buttons["ProfileFixtureRestore"].value as? String, "Unavailable")
        XCTAssertEqual(app.staticTexts["ProfileFixturePendingID"].label, pending)

        disconnect.tap()
        app.alerts.buttons["Cancel"].tap()
        XCTAssertEqual(app.staticTexts["ProfileFixturePendingID"].label, pending)
        disconnect.tap()
        app.alerts.buttons["Disconnect"].tap()
        waitForStatus("Disconnecting")
        XCTAssertEqual(app.staticTexts["ProfileFixturePendingID"].label, pending)
        app.buttons["ProfileFixtureLoad"].tap()
        waitForStatus("Idle")
        XCTAssertEqual(app.staticTexts["ProfileFixtureLocalState"].label, "Credentials: cleared, watermark: 0, remote: 0")
        XCTAssertEqual(app.staticTexts["ProfileFixturePendingID"].label, "None")
        XCTAssertFalse(disconnect.exists)
        XCTAssertTrue(app.staticTexts["ProfileFixtureCompleted"].waitForExistence(timeout: 5))
    }

    private func assertReadOnlyControls() {
        scrollToBottom()
        let edit = app.buttons["ProfileEdit"]
        XCTAssertTrue(edit.waitForExistence(timeout: uiTimeout))
        XCTAssertFalse(edit.isEnabled)
        XCTAssertTrue(app.scrollViews.firstMatch.frame.contains(edit.frame))
        edit.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        XCTAssertFalse(app.staticTexts["ProfileFixtureEditing"].exists)
        scrollToBottom()
        let addTag = app.buttons["ProfileAddTag"]
        XCTAssertTrue(addTag.exists)
        XCTAssertFalse(addTag.isEnabled)
        XCTAssertTrue(app.scrollViews.firstMatch.frame.contains(addTag.frame))
        addTag.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        XCTAssertFalse(app.textFields["AddTagInput"].exists)
        XCTAssertFalse(app.buttons["Tag-public-tag-delete"].exists)
    }

    private func waitForStatus(_ value: String) {
        let status = app.staticTexts["ProfileFixtureStatus"]
        let matches = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", value), object: status)
        let result = XCTWaiter.wait(for: [matches], timeout: uiTimeout)
        if result != .completed {
            let trace = XCTAttachment(string: "Expected: \(value)\nStatus: \(status.label)\n\(status.value as? String ?? "No fixture trace")")
            trace.name = "Profile recovery fixture events"
            trace.lifetime = .keepAlways
            add(trace)
            let hierarchy = XCTAttachment(string: app.debugDescription)
            hierarchy.name = "Profile recovery hierarchy"
            hierarchy.lifetime = .keepAlways
            add(hierarchy)
            let screenshot = XCTAttachment(screenshot: app.screenshot())
            screenshot.name = "Profile recovery screen"
            screenshot.lifetime = .keepAlways
            add(screenshot)
        }
        XCTAssertEqual(result, .completed)
    }

    /// The fixture holds the toast until it is dragged away, so a slow query still sees it and a toast that never showed fails.
    private func waitForErrorToast(_ title: String) {
        let toast = app.staticTexts[title]
        XCTAssertTrue(toast.waitForExistence(timeout: uiTimeout))
        let start = toast.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        start.press(forDuration: 0.2, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -150)))
        XCTAssertTrue(toast.waitForNonExistence(timeout: uiTimeout))
    }

    private func waitForClipboard(_ value: String) {
        let clipboard = app.staticTexts["ProfileFixtureClipboardValue"]
        let matches = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", value), object: clipboard)
        let result = XCTWaiter.wait(for: [matches], timeout: uiTimeout)
        if result != .completed {
            let trace = XCTAttachment(string: "Expected fixture value: \(value)\n\(clipboard.value as? String ?? "No clipboard trace")")
            trace.name = "Profile recovery clipboard events"
            trace.lifetime = .keepAlways
            add(trace)
        }
        XCTAssertEqual(result, .completed)
    }

    private func scrollToTop() {
        app.scrollViews.firstMatch.swipeDown()
        app.scrollViews.firstMatch.swipeDown()
    }

    private func scrollToBottom() {
        app.scrollViews.firstMatch.swipeUp()
        app.scrollViews.firstMatch.swipeUp()
    }
}
