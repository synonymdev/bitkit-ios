@testable import Bitkit
import SwiftUI
import XCTest

/// Real presentations: the late dismissal of a sheet closes only that sheet.
@MainActor
final class SheetPresentationTests: XCTestCase {
    private struct Host: View {
        @ObservedObject var sheets: SheetViewModel
        let onDismiss: () -> Void

        var body: some View {
            Color.black.appSheet(
                sheets, item: $sheets.receivedTxSheetItem,
                onDismiss: {
                    sheets.hideDismissedSheet(reason: "Received transaction sheet dismissed")
                    onDismiss()
                }
            ) { item in
                Text(item.details.paymentId ?? "")
            }
        }
    }

    private var window: UIWindow!

    override func tearDown() async throws {
        window?.rootViewController?.dismiss(animated: false)
        window?.isHidden = true
        window = nil
    }

    private func wait(_ seconds: Double = 10, until condition: () -> Bool) async throws {
        let end = Date().addingTimeInterval(seconds)
        while !condition(), Date() < end {
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private func show(_ sheets: SheetViewModel, _ id: String) {
        sheets.showSheet(.receivedTx, data: ReceivedTxSheetDetails(type: .onchain, sats: 1000, paymentId: id))
    }

    /// Two payments less than a second apart: SwiftUI reports the first sheet as dismissed after the second was asked for.
    func testTheSheetOfASecondPaymentStaysWhenTheFirstOneIsGone() async throws {
        let sheets = SheetViewModel()
        var dismissals = 0
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: Host(sheets: sheets) { dismissals += 1 })
        window.makeKeyAndVisible()

        for delay in [100, 300, 500, 800] {
            let before = dismissals
            show(sheets, "first")
            try await Task.sleep(for: .milliseconds(delay))
            show(sheets, "second")
            let second = sheets.shownOrPendingSheet?.presentationID
            try await wait { dismissals > before }
            XCTAssertEqual(dismissals, before + 1, "\(delay) ms")
            try await Task.sleep(for: .seconds(1.5))

            XCTAssertEqual(sheets.activeSheetConfiguration?.presentationID, second, "\(delay) ms")
            XCTAssertNotNil(window.rootViewController?.presentedViewController, "\(delay) ms")
            XCTAssertEqual(dismissals, before + 1, "\(delay) ms")

            sheets.hideSheet()
            try await wait { dismissals == before + 2 }
            XCTAssertNil(sheets.activeSheetConfiguration)
            try await wait { window.rootViewController?.presentedViewController == nil }
        }
    }

    /// The order of the callbacks when the second sheet is there before the first one is reported as gone.
    func testALateDismissalOfAReceivedSheetLeavesTheNextOne() throws {
        let sheets = SheetViewModel()
        show(sheets, "first")
        let first = try XCTUnwrap(sheets.receivedTxSheetItem)
        sheets.markSheetShown(presentationID: first.id)
        sheets.hideSheet()
        show(sheets, "second")
        let second = try XCTUnwrap(sheets.receivedTxSheetItem)
        XCTAssertNotEqual(first.id, second.id)
        sheets.markSheetShown(presentationID: second.id)

        sheets.hideDismissedSheet()
        XCTAssertEqual(sheets.receivedTxSheetItem?.details.paymentId, "second")
        sheets.hideDismissedSheet()
        XCTAssertNil(sheets.receivedTxSheetItem)
    }
}
