@testable import Bitkit
import SwiftUI
import Vision
import XCTest

@MainActor
final class AddContactViewTests: XCTestCase {
    override func setUp() {
        super.setUp()
        snapshotAppDefaultsDomain()
        PaykitFeatureFlags.uiSwitch.isOn = true
    }

    func testContactPreviewShowsAtOnceAndOffersPayOnlyOnceTheContactCanBePaid() async throws {
        let lookups: [(name: String, answer: () throws -> Bool, offersPay: Bool)] = [
            ("payable", { true }, true),
            ("not payable", { false }, false),
            ("failed", { throw URLError(.notConnectedToInternet) }, false),
        ]
        for lookup in lookups {
            let started = expectation(description: "\(lookup.name): the look-up starts")
            let finished = expectation(description: "\(lookup.name): the look-up ends")
            var pending: CheckedContinuation<Void, Never>?
            let window = try host { _ in
                started.fulfill()
                await withCheckedContinuation { pending = $0 }
                finished.fulfill()
                return try lookup.answer()
            }
            defer { close(window) }
            await fulfillment(of: [started], timeout: 3)
            try await Task.sleep(for: .milliseconds(150))
            let before = try renderedLabels(window, name: "\(lookup.name), before")
            XCTAssertFalse(before.contains(t("common__pay").lowercased()), "\(lookup.name): \(before)")

            pending?.resume()
            await fulfillment(of: [finished], timeout: 3)
            try await Task.sleep(for: .milliseconds(150))
            let after = try renderedLabels(window, name: "\(lookup.name), after")
            XCTAssertEqual(after.contains(t("common__pay").lowercased()), lookup.offersPay, "\(lookup.name): \(after)")

            for labels in [before, after] {
                XCTAssertTrue(labels.contains("alice"), "\(lookup.name), missing profile: \(labels)")
                XCTAssertTrue(labels.contains(t("common__save").lowercased()), "\(lookup.name), missing Save: \(labels)")
            }
        }
    }

    private func host(_ loadPayableEndpoint: @escaping (String) async throws -> Bool) throws -> UIWindow {
        let profile = PubkyProfileManager()
        profile.publicKey = "pubky" + String(repeating: "y", count: 52)
        let view = AddContactView(publicKey: PreviewContactsManager.publicKey, loadPayableEndpoint: loadPayableEndpoint)
            .environmentObject(AppViewModel())
            .environmentObject(CurrencyViewModel(currencyService: OfflineCurrencyService()))
            .environmentObject(NavigationViewModel())
            .environmentObject(PreviewContactsManager() as ContactsManager)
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

    override func fetchContactProfile(publicKey: String, includePlaceholder: Bool, retryTransient: Bool) async -> PubkyProfile? {
        PubkyProfile(publicKey: publicKey, name: "Alice", bio: "", imageUrl: nil, links: [], status: nil)
    }
}
