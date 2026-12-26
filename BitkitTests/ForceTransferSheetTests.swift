@testable import Bitkit
import SwiftUI
import XCTest

@MainActor
final class ForceTransferSheetTests: XCTestCase {
    func testTheButtonIsBusyWhileTheTransferRuns() async throws {
        let title = t("lightning__force_button")
        XCTAssertEqual(t("lightning__force_nav_title"), title, "The header reads the same")
        for isLoading in [false, true] {
            let window = try show(ForceTransferSheet(config: ForceTransferSheetItem(), isLoading: isLoading))
            defer { close(window) }

            let shown = await recognizedTexts(once: t("common__cancel"), name: "force-transfer-\(isLoading ? "running" : "asked")") {
                window.rootViewController?.view
            }
            XCTAssertEqual(shown.count { $0 == title }, isLoading ? 1 : 2, "\(shown)")
        }
    }

    private func show(_ sheet: ForceTransferSheet) throws -> UIWindow {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousKeyWindow = scene.keyWindow
        addTeardownBlock {
            await MainActor.run { previousKeyWindow?.makeKey() }
        }
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 700)
        window.rootViewController = UIHostingController(
            rootView: sheet
                .environmentObject(AppViewModel())
                .environmentObject(SheetViewModel())
                .environmentObject(TransferViewModel())
                .environmentObject(NetworkMonitor())
                .preferredColorScheme(.dark)
        )
        window.makeKeyAndVisible()
        return window
    }

    private func close(_ window: UIWindow) {
        window.isHidden = true
        window.rootViewController = nil
    }
}
