#if DEBUG
    import SwiftUI

    /// The contact import screens on their own, for `ContactImportUITests`: a pending import of two follows whose first
    /// save waits until the test finishes it.
    struct ContactImportUITestFixture: View {
        @StateObject private var manager = PendingContactImportManager()
        @StateObject private var app = AppViewModel()
        @StateObject private var navigation = NavigationViewModel()
        @StateObject private var profile = {
            let profile = PubkyProfileManager()
            profile.publicKey = PendingContactImportManager.ownKey
            return profile
        }()

        var body: some View {
            VStack(spacing: 8) {
                CaptionText("Imports: \(manager.importCount), saves: \(manager.savedKeys.count)")
                    .accessibilityIdentifier("ContactImportFixtureCounts")
                CaptionText(manager.hasPendingImport ? "Preview retained" : "Preview cleared")
                    .accessibilityIdentifier("ContactImportFixturePreview")
                CustomButton(title: "Finish save", size: .small) {
                    manager.finishSave()
                }
                .disabled(!manager.isSavePending)
                .accessibilityIdentifier("ContactImportFixtureFinishSave")

                NavigationStack(path: $navigation.path) {
                    Color.clear
                        .navigationDestination(for: Route.self) { route in
                            switch route {
                            case .contactImportOverview:
                                ContactImportOverviewView(profile: manager.fixtureProfile, contacts: manager.fixtureContacts)
                            case .contactImportSelect:
                                ContactImportSelectView(contacts: manager.fixtureContacts)
                            // Where a finished import goes once payment requests are in.
                            case .payContacts:
                                CaptionText(manager.savedKeys.joined(separator: ","))
                                    .accessibilityIdentifier("ContactImportFixtureCompleted")
                            default:
                                EmptyView()
                            }
                        }
                }
            }
            .discardsPendingImportOnLeaving(route: navigation.currentRoute, contactsManager: manager)
            .onAppear { navigation.path = [.contactImportOverview] }
            .environmentObject(manager as ContactsManager)
            .environmentObject(app)
            .environmentObject(navigation)
            .environmentObject(profile)
            .preferredColorScheme(.dark)
        }
    }

    /// The Paykit wallet's contact calls, answered by the fixture: each save goes through the manager's held save.
    @MainActor
    private final class PendingContactImportHost: PaykitContactsHost {
        weak var manager: PendingContactImportManager?

        func contacts() async throws -> [PaykitContactEntry] {
            []
        }

        func saveContact(publicKey: String, isStillCurrent _: @escaping @Sendable () async -> Bool) async throws {
            await manager?.save(publicKey)
        }

        func saveContactUnlessBlocked(
            publicKey _: String, isDeleted _: @escaping @Sendable () -> Bool, isStillCurrent _: @escaping @Sendable () async -> Bool
        ) async throws -> Bool {
            false
        }

        func removeContact(
            publicKey _: String, isStillCurrent _: @escaping @Sendable () async -> Bool, willRemove _: @escaping @Sendable () async throws -> Void
        ) async throws {}
    }

    @MainActor
    private final class PendingContactImportManager: ContactsManager {
        /// Keys of the form a Paykit save takes; the UI test names them the same way.
        static let aliceKey = "pubky" + String(repeating: "a", count: 52)
        static let bobKey = "pubky" + String(repeating: "b", count: 52)
        static let ownKey = "pubky" + String(repeating: "y", count: 52)

        @Published private(set) var importCount = 0
        @Published private(set) var savedKeys: [String] = []
        @Published private(set) var isSavePending = false
        private var pendingSave: CheckedContinuation<Void, Never>?

        let fixtureProfile = PubkyProfile(publicKey: "pubky-fixture", name: "Fixture", bio: "", imageUrl: nil, links: [], status: nil)
        let fixtureContacts = [("Alice", PendingContactImportManager.aliceKey), ("Bob", PendingContactImportManager.bobKey)].map { name, key in
            PubkyContact(publicKey: key, profile: PubkyProfile(publicKey: key, name: name, bio: "", imageUrl: nil, links: [], status: nil))
        }

        init() {
            let host = PendingContactImportHost()
            super.init(contactsHost: host, isPaykitUIEnabled: { false })
            host.manager = self
            pendingImportProfile = fixtureProfile
            pendingImportContacts = fixtureContacts
        }

        override func importContacts(contacts selected: [PubkyContact]) async throws {
            importCount += 1
            try await super.importContacts(contacts: selected)
        }

        /// The first save waits until the test finishes it; the rest follow at once.
        func save(_ publicKey: String) async {
            if savedKeys.isEmpty {
                await withCheckedContinuation { continuation in
                    pendingSave = continuation
                    isSavePending = true
                }
            }
            savedKeys.append(publicKey)
        }

        func finishSave() {
            let continuation = pendingSave
            pendingSave = nil
            isSavePending = false
            continuation?.resume()
        }
    }
#endif
