import XCTest

final class ContactImportUITests: XCTestCase {
    private var app: XCUIApplication!
    /// On CI one accessibility snapshot can take over 4 s right after a tap, so a 5 s wait ends before its first answer.
    private let uiTimeout: TimeInterval = 30
    /// The fixture's follows, keyed as a Paykit save takes them.
    private let aliceKey = "pubky" + String(repeating: "a", count: 52)
    private let bobKey = "pubky" + String(repeating: "b", count: 52)

    override func setUpWithError() throws {
        try super.setUpWithError()
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchArguments = ["-contact-import-ui-test"]
        app.launch()
    }

    override func tearDownWithError() throws {
        app.terminate()
        app = nil
        try super.tearDownWithError()
    }

    func testOverviewBlocksSelectAndRepeatedImportUntilSaveCompletes() {
        let select = app.buttons["ContactImportOverviewSelect"]
        let importAll = app.buttons["ContactImportOverviewImportAll"]
        XCTAssertTrue(importAll.waitForExistence(timeout: uiTimeout))
        XCTAssertTrue(select.isEnabled)
        XCTAssertTrue(importAll.isEnabled)

        importAll.tap()
        waitForPendingSave()
        XCTAssertFalse(select.isEnabled)
        XCTAssertFalse(importAll.isEnabled)
        select.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        importAll.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        importAll.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        assertPendingImport()
        XCTAssertTrue(select.exists)
        XCTAssertFalse(app.buttons["ContactImportSelectContinue"].exists)

        finishSave(expectedKeys: "\(aliceKey),\(bobKey)", expectedSaves: 2)
    }

    func testSelectionBlocksRepeatedImportUntilSaveCompletes() {
        let select = app.buttons["ContactImportOverviewSelect"]
        XCTAssertTrue(select.waitForExistence(timeout: uiTimeout))
        select.tap()
        let continueButton = app.buttons["ContactImportSelectContinue"]
        XCTAssertTrue(continueButton.waitForExistence(timeout: uiTimeout))
        app.buttons["ContactImportSelect_\(bobKey)"].tap()
        XCTAssertTrue(continueButton.isEnabled)

        continueButton.tap()
        waitForPendingSave()
        XCTAssertFalse(continueButton.isEnabled)
        continueButton.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        continueButton.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        assertPendingImport()

        finishSave(expectedKeys: aliceKey, expectedSaves: 1)
    }

    func testOverviewImportFinishingAfterLeavingDoesNotOpenPayContacts() {
        let importAll = app.buttons["ContactImportOverviewImportAll"]
        XCTAssertTrue(importAll.waitForExistence(timeout: uiTimeout))

        importAll.tap()
        waitForPendingSave()
        leaveImport()

        finishSaveAfterLeaving(expectedSaves: 2)
    }

    func testSelectionImportFinishingAfterLeavingDoesNotOpenPayContacts() {
        let select = app.buttons["ContactImportOverviewSelect"]
        XCTAssertTrue(select.waitForExistence(timeout: uiTimeout))
        select.tap()
        let continueButton = app.buttons["ContactImportSelectContinue"]
        XCTAssertTrue(continueButton.waitForExistence(timeout: uiTimeout))

        continueButton.tap()
        waitForPendingSave()
        app.buttons["NavigationBack"].tap()
        XCTAssertTrue(select.waitForExistence(timeout: uiTimeout))
        XCTAssertEqual(app.staticTexts["ContactImportFixturePreview"].label, "Preview retained", "The overview is still part of the import")
        leaveImport()
        XCTAssertTrue(select.waitForNonExistence(timeout: uiTimeout))

        finishSaveAfterLeaving(expectedSaves: 2)
    }

    private func waitForPendingSave() {
        let finish = app.buttons["ContactImportFixtureFinishSave"]
        let pending = XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == true"), object: finish)
        XCTAssertEqual(XCTWaiter.wait(for: [pending], timeout: uiTimeout), .completed)
    }

    private func assertPendingImport() {
        XCTAssertEqual(app.staticTexts["ContactImportFixtureCounts"].label, "Imports: 1, saves: 0")
        XCTAssertEqual(app.staticTexts["ContactImportFixturePreview"].label, "Preview retained")
        XCTAssertFalse(app.staticTexts["ContactImportFixtureCompleted"].exists)
    }

    private func finishSave(expectedKeys: String, expectedSaves: Int) {
        app.buttons["ContactImportFixtureFinishSave"].tap()
        let completed = app.staticTexts["ContactImportFixtureCompleted"]
        XCTAssertTrue(completed.waitForExistence(timeout: uiTimeout))
        XCTAssertEqual(completed.label, expectedKeys)
        XCTAssertEqual(app.staticTexts["ContactImportFixtureCounts"].label, "Imports: 1, saves: \(expectedSaves)")
        XCTAssertEqual(app.staticTexts["ContactImportFixturePreview"].label, "Preview cleared")
    }

    private func leaveImport() {
        app.buttons["NavigationBack"].tap()
        let cleared = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "label == %@", "Preview cleared"),
            object: app.staticTexts["ContactImportFixturePreview"]
        )
        XCTAssertEqual(XCTWaiter.wait(for: [cleared], timeout: uiTimeout), .completed)
    }

    private func finishSaveAfterLeaving(expectedSaves: Int) {
        app.buttons["ContactImportFixtureFinishSave"].tap()
        let saved = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "label == %@", "Imports: 1, saves: \(expectedSaves)"),
            object: app.staticTexts["ContactImportFixtureCounts"]
        )
        XCTAssertEqual(XCTWaiter.wait(for: [saved], timeout: uiTimeout), .completed)
        XCTAssertFalse(
            app.staticTexts["ContactImportFixtureCompleted"].waitForExistence(timeout: 3),
            "An import that finishes after the user left must not move on to the profile"
        )
    }
}
