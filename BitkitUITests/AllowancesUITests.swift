import XCTest

final class AllowancesUITests: XCTestCase {
    private var app: XCUIApplication!
    /// On CI one accessibility snapshot can take over 4 s right after a tap, so a 5 s wait ends before its first answer.
    private let uiTimeout: TimeInterval = 30

    override func setUpWithError() throws {
        try super.setUpWithError()
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchArguments = ["-allowances-ui-test"]
    }

    override func tearDownWithError() throws {
        app.terminate()
        app = nil
        try super.tearDownWithError()
    }

    /// The journeys in `journeys/allowances` read a row's status line by its own identifier, and tap the row by its own.
    func testARowKeepsItsStatusLineQueryableAndOpensWhenTapped() {
        app.launch()
        let row = app.descendants(matching: .any)["AllowanceRow-01"]
        XCTAssertTrue(row.waitForExistence(timeout: uiTimeout))
        let status = row.descendants(matching: .any)["AllowanceRowStatus"]
        XCTAssertTrue(status.exists, "The status line stays its own element inside the row")
        XCTAssertEqual(status.label, "Waiting for an answer")

        row.tap()

        let selected = app.descendants(matching: .any)["AllowancesFixtureSelected"]
        wait(for: [expectation(for: NSPredicate(format: "label == %@", "Selected 01"), evaluatedWith: selected)], timeout: uiTimeout)
    }

    func testResumingAfterARestoreSaysThatSomeAllowancesMayHaveEnded() {
        app.launchArguments.append("-allowances-restored")
        app.launch()

        let notice = app.descendants(matching: .any)["AllowancesPaused"]
        XCTAssertTrue(notice.waitForExistence(timeout: uiTimeout))
        let ended = "You may have ended some allowances after this backup. Check the list before you resume."
        XCTAssertTrue(notice.staticTexts[ended].exists)
        XCTAssertTrue(notice.buttons["AllowancesResume"].exists)
    }

    func testAPauseShowsAlsoWithoutAnAllowance() {
        app.launchArguments.append("-allowances-alarm")
        app.launch()

        XCTAssertTrue(app.descendants(matching: .any)["AllowancesEmpty"].waitForExistence(timeout: uiTimeout))
        XCTAssertTrue(app.descendants(matching: .any)["AllowancesPaused"].exists)
    }
}
