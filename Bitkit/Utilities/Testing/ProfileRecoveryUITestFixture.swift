#if DEBUG
    import SwiftUI

    struct ProfileRecoveryUITestFixture: View {
        @StateObject private var profile = ProfileRecoveryTestManager()
        @StateObject private var app = AppViewModel()
        @StateObject private var navigation = NavigationViewModel()
        @StateObject private var contacts = ContactsManager()
        @State private var clipboard = ""
        @State private var clipboardEvents: [String] = []

        var body: some View {
            VStack(spacing: 8) {
                HStack {
                    Button("Restore") { profile.restoreSession() }
                        .accessibilityIdentifier("ProfileFixtureRestore")
                        .accessibilityValue(profile.currentSession == nil ? "Unavailable" : "Restored")
                    Button("Fail") { profile.finish(success: false) }
                        .accessibilityIdentifier("ProfileFixtureFail")
                    Button("Load") { profile.finish(success: true) }
                        .accessibilityIdentifier("ProfileFixtureLoad")
                    PasteButton(payloadType: String.self) { values in
                        clipboard = values.first ?? ""
                        let kind = clipboard == "not-copied" ? "sentinel" :
                            clipboard == ProfileRecoveryTestManager.savedProfile.publicKey ? "profile" : "other"
                        recordClipboard("paste \(kind); change=\(UIPasteboard.general.changeCount)")
                    }
                    .accessibilityIdentifier("ProfileFixtureClipboard")
                    Button("Reset copy") {
                        UIPasteboard.general.string = "not-copied"
                        clipboard = ""
                        recordClipboard("reset; change=\(UIPasteboard.general.changeCount)")
                    }
                    .accessibilityIdentifier("ProfileFixtureResetClipboard")
                }
                CaptionText(clipboard)
                    .accessibilityIdentifier("ProfileFixtureClipboardValue")
                    .accessibilityValue(clipboardEvents.joined(separator: "\n"))
                CaptionText(profile.isLoadingProfile ? "Loading" : profile.isDisconnectPending ? "Disconnecting" : "Idle")
                    .accessibilityIdentifier("ProfileFixtureStatus")
                    .accessibilityValue(profile.events.joined(separator: "\n"))
                NavigationStack(path: $navigation.path) {
                    ProfileDestinationView(hasSeenIntro: true)
                        .navigationDestination(for: Route.self) { route in
                            if route == .editProfile {
                                CaptionText("Edit profile")
                                    .accessibilityIdentifier("ProfileFixtureEditing")
                            }
                        }
                }
            }
            .environmentObject(profile as PubkyProfileManager)
            .environmentObject(app)
            .environmentObject(navigation)
            .environmentObject(contacts)
            .environment(\.copiedPopupDuration, .seconds(120))
            .preferredColorScheme(.dark)
            .task { await profile.restoreUnderAlert() }
            .onReceive(ToastWindowManager.shared.$currentToast) { toast in
                guard toast != nil else { return }
                // Holds each toast until the test drags it away, since one query on CI can outlast its auto-hide.
                Task { @MainActor in ToastWindowManager.shared.pauseAutoHide() }
            }
            .onReceive(NotificationCenter.default.publisher(for: UIPasteboard.changedNotification)) { _ in
                recordClipboard("changed; change=\(UIPasteboard.general.changeCount)")
            }
        }

        private func recordClipboard(_ event: String) {
            clipboardEvents.append(event)
            if clipboardEvents.count > 40 {
                clipboardEvents.removeFirst()
            }
        }
    }

    @MainActor
    private final class ProfileRecoveryTestManager: PubkyProfileManager {
        static let savedProfile = PubkyProfile(
            publicKey: "profile-recovery-fixture", name: "Saved public profile", bio: "Public biography",
            imageUrl: nil, links: [], tags: ["public-tag"], status: nil
        )

        @Published private(set) var isDisconnectPending = false
        @Published private(set) var events: [String] = []
        private var nextOperation = 0
        private var pendingOperation: String?
        private var hasLoaded = false
        private var pendingResult: CheckedContinuation<Bool, Never>?

        override var hasExistingIdentity: Bool {
            true
        }

        /// Shows the cached name until the session is back, and brings it back while the Disconnect alert is open.
        private let restoresUnderAlert = ProcessInfo.processInfo.arguments.contains("-profile-restore-under-alert")

        override var cachedProfilePreview: PubkyProfile? {
            restoresUnderAlert ? Self.savedProfile : nil
        }

        override var profileForDisplay: PubkyProfile? {
            profile ?? (restoresUnderAlert ? nil : Self.savedProfile)
        }

        override var publicKeyForDisplay: String? {
            Self.savedProfile.publicKey
        }

        override func restoreSessionIfNeeded(
            hasStoredIdentity: () throws -> Bool,
            initializeSession: @escaping @Sendable () async throws -> SessionInitializationResult
        ) async {}

        override func loadProfile() async {
            guard !restoresUnderAlert else { return }
            let operation = beginOperation("load")
            guard hasLoaded else {
                record("\(operation) skipped initial load")
                hasLoaded = true
                return
            }
            isLoadingProfile = true
            let success = await withCheckedContinuation {
                record("\(operation) installed; previous=\(pendingOperation ?? "none")")
                pendingOperation = operation
                pendingResult = $0
            }
            record("\(operation) resumed success=\(success)")
            if success {
                profile = Self.savedProfile
            }
            isLoadingProfile = false
            record("\(operation) ended")
        }

        override func signOut() async throws {
            let operation = beginOperation("disconnect")
            isDisconnectPending = true
            _ = await withCheckedContinuation {
                record("\(operation) installed; previous=\(pendingOperation ?? "none")")
                pendingOperation = operation
                pendingResult = $0
            }
            record("\(operation) resumed")
            isDisconnectPending = false
            record("\(operation) ended")
            throw PubkyServiceError.sessionNotActive
        }

        func restoreUnderAlert() async {
            guard restoresUnderAlert else { return }
            while !Self.isAlertOpen {
                guard await (try? Task.sleep(for: .milliseconds(200))) != nil else { return }
            }
            guard await (try? Task.sleep(for: .seconds(2))) != nil else { return }
            restoreSession()
            profile = Self.savedProfile
        }

        private static var isAlertOpen: Bool {
            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows).contains { window in
                var controller = window.rootViewController
                while let presented = controller?.presentedViewController {
                    controller = presented
                }
                return controller is UIAlertController
            }
        }

        func restoreSession() {
            record("restore action")
            publicKey = Self.savedProfile.publicKey
            authState = .authenticated
        }

        func finish(success: Bool) {
            record("finish action success=\(success); pending=\(pendingOperation ?? "none")")
            let result = pendingResult
            pendingResult = nil
            pendingOperation = nil
            result?.resume(returning: success)
            record("finish returned; resumed=\(result != nil)")
        }

        private func beginOperation(_ name: String) -> String {
            nextOperation += 1
            let operation = "\(name)#\(nextOperation)"
            record("\(operation) entered")
            return operation
        }

        private func record(_ event: String) {
            events.append(event)
            if events.count > 40 {
                events.removeFirst()
            }
        }
    }
#endif
