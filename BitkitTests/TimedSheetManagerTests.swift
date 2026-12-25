@testable import Bitkit
import Paykit
import XCTest

@MainActor
final class TimedSheetManagerTests: XCTestCase {
    private struct OtherSheet: TimedSheetItem {
        let id = SheetID.highBalance
        let priority = TimedSheetPriority.low
        let sheetItem: any SheetItem = HighBalanceSheetItem()

        func shouldShow() async -> Bool {
            true
        }

        func onShown() {}

        func onDismissed() {}
    }

    func testContactPaymentsAreOfferedToStartAgainForEachLossWhileOtherSheetsShowOnce() async throws {
        let suite = "TimedSheetManagerTests"
        UserDefaults().removePersistentDomain(forName: suite)
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        let accountLoss = PaykitAccountLoss(defaults: { UserDefaults(suiteName: suite) ?? .standard })
        func loses(at generation: UInt64) {
            let loss = AccountLoss(dispatchOrigin: "https://dispatch.example", generation: generation, reason: .dataLost)
            accountLoss.found(.lost(loss), at: accountLoss.version)
        }
        let sheets = SheetViewModel()
        let manager = TimedSheetManager(sheetViewModel: sheets, checkDelay: 0)
        manager.registerSheet(ContactRestartTimedSheet(loss: accountLoss))
        manager.registerSheet(OtherSheet())
        func nextSheet() async throws -> SheetID? {
            sheets.hideSheet()
            manager.reevaluate()
            for _ in 0 ..< 50 where !sheets.isAnySheetOpen {
                try await Task.sleep(for: .milliseconds(10))
            }
            return sheets.activeSheetConfiguration?.id
        }

        loses(at: 1)
        manager.onPrimaryScreenEntered()
        var shown = try await [nextSheet(), nextSheet(), nextSheet()]
        XCTAssertEqual(shown, [.contactRestart, .highBalance, nil], "The user was asked about this loss")

        accountLoss.found(.none, at: accountLoss.version)
        loses(at: 2)
        shown = try await [nextSheet(), nextSheet()]
        XCTAssertEqual(shown, [.contactRestart, nil])
    }
}
