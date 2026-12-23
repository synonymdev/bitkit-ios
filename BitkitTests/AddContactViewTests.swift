@testable import Bitkit
import SwiftUI
import Vision
import XCTest

@MainActor
final class AddContactViewTests: XCTestCase {
    override func setUp() {
        super.setUp()
        snapshotAppDefaultsDomain()
    }

    func testContactPreviewShowsProfileAndSaveWithoutPay() async throws {
        let manager = PreviewContactsManager()
        let window = try host(manager)
        defer { close(window) }
        await fulfillment(of: [manager.profileFetched], timeout: 3)
        try await Task.sleep(for: .milliseconds(150))

        let labels = try renderedLabels(window, name: "Contact preview")
        XCTAssertTrue(labels.contains("alice"), "Missing profile: \(labels)")
        XCTAssertTrue(labels.contains(t("common__save").lowercased()), "Missing Save: \(labels)")
        XCTAssertFalse(labels.contains(t("common__pay").lowercased()), "Paying a contact is not offered yet: \(labels)")
    }

    private func host(_ manager: PreviewContactsManager) throws -> UIWindow {
        let profile = PubkyProfileManager()
        profile.publicKey = "pubky" + String(repeating: "y", count: 52)
        let view = AddContactView(publicKey: PreviewContactsManager.publicKey)
            .environmentObject(AppViewModel())
            .environmentObject(CurrencyViewModel(currencyService: OfflineCurrencyService()))
            .environmentObject(NavigationViewModel())
            .environmentObject(manager as ContactsManager)
            .environmentObject(profile)
            .environmentObject(SettingsViewModel.shared)
            .environmentObject(SheetViewModel())
            .environment(HwWalletManager())
            .preferredColorScheme(.dark)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive })
        let previousKeyWindow = scene.keyWindow
        addTeardownBlock {
            await MainActor.run { previousKeyWindow?.makeKey() }
        }
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.overrideUserInterfaceStyle = .dark
        window.rootViewController = UIHostingController(rootView: view)
        window.makeKeyAndVisible()
        window.rootViewController?.view.layoutIfNeeded()
        return window
    }

    private func renderedLabels(_ window: UIWindow, name: String) throws -> [String] {
        let view = try XCTUnwrap(window.rootViewController?.view)
        let image = UIGraphicsImageRenderer(bounds: view.bounds).image { _ in
            view.drawHierarchy(in: view.bounds, afterScreenUpdates: true)
        }
        let attachment = XCTAttachment(image: image)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        try VNImageRequestHandler(cgImage: XCTUnwrap(image.cgImage)).perform([request])
        return request.results?.compactMap { $0.topCandidates(1).first?.string.lowercased() } ?? []
    }

    private func close(_ window: UIWindow) {
        window.isHidden = true
        window.rootViewController = nil
    }
}

@MainActor
private final class PreviewContactsManager: ContactsManager {
    static let publicKey = "pubky3rsduhcxpw74snwyct86m38c63j3pq8x4ycqikxg64roik8yw5xg"
    let profileFetched = XCTestExpectation(description: "Contact profile fetched")

    override func fetchContactProfile(publicKey: String, includePlaceholder: Bool, retryTransient: Bool) async -> PubkyProfile? {
        profileFetched.fulfill()
        return PubkyProfile(publicKey: publicKey, name: "Alice", bio: "", imageUrl: nil, links: [], status: nil)
    }
}
