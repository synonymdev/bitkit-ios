@testable import Bitkit
import SwiftUI
import Vision
import XCTest

@MainActor
final class ProfileDestinationViewTests: XCTestCase {
    func testContactsWaitsForIdentityLookupThenShowsRecovery() async throws {
        snapshotAppDefaultsDomain()
        UserDefaults.standard.removeObject(forKey: "pubky_profile_name")
        let manager = ContactsRecoveryProfileManager()
        manager.isInitialized = false
        manager.initializationErrorMessage = "offline"
        let app = AppViewModel()
        app.hasSeenContactsIntro = false
        let window = hostContacts(manager, app: app)
        defer { close(window) }

        await fulfillment(of: [manager.lookup.started], timeout: 3)
        let (_, pendingLabels) = try snapshot(window, name: "Contacts identity lookup")
        XCTAssertFalse(pendingLabels.contains(t("contacts__intro_add_contact")))
        XCTAssertFalse(pendingLabels.contains(t("profile__retry_load")))
        XCTAssertFalse(manager.didAttemptRecovery)

        manager.lookup.finish()
        await fulfillment(of: [manager.restoration.started], timeout: 3)
        try await assertLoadingScreen(window, name: "Contacts restoring saved identity")
        manager.restoration.finish()
        try await assertRetryScreen(window, name: "Contacts restoration failed")
        XCTAssertTrue(manager.didAttemptRecovery)
    }

    func testContactsPreservesAuthenticatedListAndAbsentIdentityOnboarding() async throws {
        snapshotAppDefaultsDomain()
        for authenticated in [false, true] {
            let manager = ContactsRecoveryProfileManager()
            manager.identityExists = false
            manager.authState = authenticated ? .authenticated : .idle
            manager.publicKey = authenticated ? "pubky_test_identity" : nil
            let app = AppViewModel()
            app.hasSeenContactsIntro = authenticated
            let window = hostContacts(manager, app: app)
            defer { close(window) }
            await fulfillment(of: [manager.lookup.started], timeout: 3)
            manager.lookup.finish()
            try await Task.sleep(for: .milliseconds(150))
            let (_, labels) = try snapshot(window, name: authenticated ? "Authenticated Contacts" : "Contacts onboarding")
            XCTAssertTrue(labels.contains(t(authenticated ? "common__search" : "contacts__intro_add_contact")), "\(labels)")
            XCTAssertFalse(manager.didAttemptRecovery)
        }
    }

    func testContactsIntroWaitsForLookupAndPreservesDestinations() async {
        snapshotAppDefaultsDomain()
        for (authenticated, savedIdentity, seenProfileIntro, destination) in [
            (false, true, false, Route.contacts),
            (false, true, true, .contacts),
            (true, true, true, .contacts),
            (false, false, false, .profileIntro),
            (false, false, true, .pubkyChoice),
        ] {
            let manager = ContactsRecoveryProfileManager()
            manager.identityExists = savedIdentity
            manager.authState = authenticated ? .authenticated : .idle
            manager.publicKey = authenticated ? "pubky_test_identity" : nil
            let app = AppViewModel()
            app.hasSeenContactsIntro = false
            app.hasSeenProfileIntro = seenProfileIntro
            let contacts = ContactsManager()
            let navigation = NavigationViewModel()
            navigation.path = [.contactsIntro]
            let task = Task {
                await ContactsIntroView.openContacts(app: app, navigation: navigation, pubkyProfile: manager, contactsManager: contacts)
            }
            await fulfillment(of: [manager.lookup.started], timeout: 3)
            XCTAssertEqual(navigation.path, [.contactsIntro])
            XCTAssertFalse(app.hasSeenContactsIntro)
            manager.lookup.finish()
            await task.value
            XCTAssertEqual(navigation.path, [.contactsIntro, destination])
            XCTAssertEqual(contacts.shouldOpenAddContactSheet, authenticated)
            XCTAssertTrue(app.hasSeenContactsIntro)
        }
    }

    func testContactsIntroShownUnderTheContactsRoutePushesNothing() async {
        snapshotAppDefaultsDomain()
        for authenticated in [true, false] {
            let manager = ContactsRecoveryProfileManager()
            manager.identityExists = false
            manager.authState = authenticated ? .authenticated : .idle
            manager.publicKey = authenticated ? "pubky_test_identity" : nil
            let app = AppViewModel()
            app.hasSeenContactsIntro = false
            let contacts = ContactsManager()
            let navigation = NavigationViewModel()
            navigation.path = [.contacts]
            let task = Task {
                await ContactsIntroView.openContacts(app: app, navigation: navigation, pubkyProfile: manager, contactsManager: contacts)
            }
            await fulfillment(of: [manager.lookup.started], timeout: 3)
            manager.lookup.finish()
            await task.value
            XCTAssertEqual(navigation.path, [.contacts], "The Contacts destination swaps the intro out in place")
            XCTAssertEqual(contacts.shouldOpenAddContactSheet, authenticated)
            XCTAssertTrue(app.hasSeenContactsIntro)
        }
    }

    func testContactsIntroDiscardsNavigationAfterLeavingOrCancellation() async {
        snapshotAppDefaultsDomain()
        for cancel in [false, true] {
            let manager = ContactsRecoveryProfileManager()
            let app = AppViewModel()
            app.hasSeenContactsIntro = false
            let navigation = NavigationViewModel()
            navigation.path = [.contactsIntro]
            let contacts = ContactsManager()
            let task = Task {
                await ContactsIntroView.openContacts(app: app, navigation: navigation, pubkyProfile: manager, contactsManager: contacts)
            }
            await fulfillment(of: [manager.lookup.started], timeout: 3)
            if cancel {
                task.cancel()
            } else {
                navigation.path = [.settings]
            }
            manager.lookup.finish()
            await task.value
            XCTAssertEqual(navigation.path, cancel ? [.contactsIntro] : [.settings])
            XCTAssertFalse(contacts.shouldOpenAddContactSheet)
            XCTAssertFalse(app.hasSeenContactsIntro)
        }
    }

    func testLeavingContactsDuringLookupDoesNotStartRecovery() async throws {
        snapshotAppDefaultsDomain()
        let manager = ContactsRecoveryProfileManager()
        let window = hostContacts(manager, app: AppViewModel())
        await fulfillment(of: [manager.lookup.started], timeout: 3)
        window.rootViewController = UIHostingController(rootView: Color.black)
        try await Task.sleep(for: .milliseconds(100))
        manager.lookup.finish()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(manager.didAttemptRecovery)
        close(window)
    }

    func testContactsRecoveryReturnsToOnboardingAfterIdentityIsRemoved() async throws {
        snapshotAppDefaultsDomain()
        let manager = ContactsRecoveryProfileManager()
        let app = AppViewModel()
        app.hasSeenProfileIntro = false
        let window = hostContacts(manager, app: app)
        defer { close(window) }
        await fulfillment(of: [manager.lookup.started], timeout: 3)
        manager.lookup.finish()
        await fulfillment(of: [manager.restoration.started], timeout: 3)
        manager.restoration.finish()
        try await assertRetryScreen(window, name: "Contacts before disconnect")

        manager.identityExists = false
        manager.authState = .idle
        try await Task.sleep(for: .milliseconds(100))
        let (_, labels) = try snapshot(window, name: "Contacts after disconnect")
        XCTAssertTrue(labels.contains(t("common__continue")), "\(labels)")
        XCTAssertFalse(labels.contains(t("profile__retry_load")))
    }

    func testDisconnectedSavedIdentityRendersProfileRetry() async throws {
        snapshotAppDefaultsDomain()
        let keys: [KeychainEntryType] = [.paykitSession, .pubkySecretKey]
        let savedValues = try keys.map { try Keychain.load(key: $0) }
        let savedReference = AdoptedPubkyReference.current
        let defaults = UserDefaults.standard
        defer {
            AdoptedPubkyReference.current = savedReference
            for (key, value) in zip(keys, savedValues) {
                if let value {
                    try? Keychain.upsert(key: key, data: value)
                } else {
                    try? Keychain.delete(key: key)
                }
            }
        }

        for source in ["local", "session", "ring", "cached"] {
            for key in keys {
                try Keychain.delete(key: key)
            }
            AdoptedPubkyReference.current = nil
            defaults.removeObject(forKey: "pubky_profile_name")
            switch source {
            case "local": try Keychain.upsert(key: .pubkySecretKey, data: Data("saved-key".utf8))
            case "session": try Keychain.upsert(key: .paykitSession, data: Data("saved-session".utf8))
            case "ring": AdoptedPubkyReference.current = (SharedPubkyKeychain.ringSourceApp, "saved-ring-key")
            default: defaults.set("Saved profile", forKey: "pubky_profile_name")
            }
            let manager = DisconnectedProfileManager()
            manager.isInitialized = true
            manager.sessionRestorationFailed = false
            let window = try hostProfile(manager)
            defer { close(window) }
            try await Task.sleep(for: .milliseconds(100))
            let (_, labels) = try snapshot(window, name: "Disconnected profile - \(source)")
            XCTAssertTrue(labels.contains(t("profile__retry_load")), "Missing Retry for \(source): \(labels)")
            XCTAssertTrue(labels.contains(t("profile__sign_out")), "Missing Sign Out for \(source): \(labels)")
            XCTAssertTrue(manager.didAttemptRecovery, "Profile entry should attempt recovery for \(source)")
        }
    }

    func testProfileShowsLoadingWhileRestorationOrProfileFetchIsPending() async throws {
        snapshotAppDefaultsDomain()
        let savedReference = AdoptedPubkyReference.current
        AdoptedPubkyReference.current = nil
        defer { AdoptedPubkyReference.current = savedReference }
        UserDefaults.standard.set("Saved profile", forKey: "pubky_profile_name")
        let manager = SuspendedProfileManager()
        manager.isInitialized = true
        defer {
            manager.restoration.finish()
            manager.profileFetch.finish()
        }
        let window = try hostProfile(manager)
        defer { close(window) }

        await fulfillment(of: [manager.restoration.started], timeout: 3)
        XCTAssertTrue(manager.isRestoringSession)
        try await assertLoadingScreen(window, name: "Restoring saved session")

        manager.restoration.finish()
        await fulfillment(of: [manager.profileFetch.started], timeout: 3)
        XCTAssertTrue(manager.isLoadingProfile)
        try await assertLoadingScreen(window, name: "Fetching profile")

        manager.profileFetch.finish()
        try await assertRetryScreen(window, name: "Recovery failed")
        XCTAssertFalse(manager.isRestoringSession)

        // Automatic recovery must also update an already visible Retry screen.
        manager.restoration = ProfileOperationGate(name: "Automatic restoration")
        let recovery = Task {
            await (manager as PubkyProfileManager).restoreSessionIfNeeded()
        }
        defer { recovery.cancel() }
        await fulfillment(of: [manager.restoration.started], timeout: 3)
        XCTAssertTrue(manager.isRestoringSession)
        try await assertLoadingScreen(window, name: "Automatic retry in progress")
        manager.restoration.finish()
        await recovery.value
        XCTAssertFalse(manager.isRestoringSession)
        try await assertRetryScreen(window, name: "Automatic retry failed")
    }

    func testDeferredSessionRetainsPublicProfileAcrossRecoveryFailures() async throws {
        snapshotAppDefaultsDomain()
        let keys: [KeychainEntryType] = [.pubkySecretKey, .paykitSession]
        let savedValues = try keys.map { try Keychain.load(key: $0) }
        let savedReference = AdoptedPubkyReference.current
        defer {
            AdoptedPubkyReference.current = savedReference
            for (key, value) in zip(keys, savedValues) {
                if let value {
                    try? Keychain.upsert(key: key, data: value)
                } else {
                    try? Keychain.delete(key: key)
                }
            }
        }
        AdoptedPubkyReference.current = nil
        let secret = String(repeating: "01", count: 32)
        let publicKey = try PubkyProfileManager.publicKeyFromSecretKey(secret)
        try Keychain.upsert(key: .pubkySecretKey, data: Data(secret.utf8))
        let profile = PubkyProfile(
            publicKey: publicKey,
            name: "Saved public profile",
            bio: "Public biography",
            imageUrl: nil,
            links: [],
            tags: ["public-tag"],
            status: nil
        )
        let response = ProfileResponse(profile: profile)
        let manager = DeferredProfileManager(remoteProfileResolver: { _ in try await response.resolve() })
        await manager.initialize { .restorationDeferred }
        await manager.loadProfile()
        let window = try hostProfile(manager)
        defer { close(window) }
        try await Task.sleep(for: .milliseconds(150))

        let (_, labels) = try snapshot(window, name: "Public profile while private state reconnects")
        XCTAssertTrue(labels.joined(separator: " ").contains(profile.name.uppercased()), "\(labels)")
        XCTAssertTrue(labels.contains(profile.bio), "\(labels)")
        XCTAssertFalse(labels.contains(t("profile__empty_state")), "\(labels)")

        let scroll = try XCTUnwrap(scrollView(in: XCTUnwrap(window.rootViewController?.view)))
        scroll.setContentOffset(CGPoint(x: 0, y: max(0, scroll.contentSize.height - scroll.bounds.height)), animated: false)
        try await Task.sleep(for: .milliseconds(100))
        let (_, footerLabels) = try snapshot(window, name: "Read-only profile disconnect")
        XCTAssertTrue(footerLabels.contains(t("profile__sign_out")), "\(footerLabels)")
        XCTAssertNil(manager.profile)
        XCTAssertNil(manager.publicKey)
        XCTAssertNil(manager.currentSession)

        let disconnectGate = ProfileOperationGate(name: "Read-only disconnect")
        defer { disconnectGate.finish() }
        let disconnect = Task {
            try await manager.signOut {
                disconnectGate.markStarted()
                for await _ in disconnectGate.stream {}
                throw PubkyServiceError.sessionNotActive
            }
        }
        await disconnectGate.assertReached(by: disconnect)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(manager.profileForDisplay?.name, profile.name)
        disconnectGate.finish()
        do {
            try await disconnect.value
            XCTFail("Disconnect should fail without an active session")
        } catch PubkyServiceError.sessionNotActive {}
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(manager.profileForDisplay?.name, profile.name)
        XCTAssertEqual(manager.publicKeyForDisplay, publicKey)

        await response.setProfile(nil)
        await manager.initialize { .restored(publicKey: publicKey) }
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertNotNil(manager.currentSession)
        XCTAssertNil(manager.profile)
        XCTAssertEqual(manager.profileForDisplay?.name, profile.name)

        for nextProfile in [nil, profile] {
            await response.setProfile(nextProfile)
            let retryGate = await response.holdNextRequest()
            defer { retryGate.finish() }
            let retry = Task { await manager.loadProfile() }
            await retryGate.assertReached(by: retry)
            XCTAssertTrue(manager.isLoadingProfile)
            XCTAssertEqual(manager.profileForDisplay?.name, profile.name)
            retryGate.finish()
            await retry.value
            XCTAssertFalse(manager.isLoadingProfile)
            XCTAssertEqual(manager.profile != nil, nextProfile != nil)
        }
        XCTAssertNotNil(manager.profile)
    }

    /// The profile can be made on pubky.app after the load at the start, while the screen is open.
    func testCreateProfileEndsTheSetupOnceItFindsAProfileOnPubkyApp() async throws {
        snapshotAppDefaultsDomain()
        let publish = PubkyProfileManager.publishPublicEndpoints
        defer { PubkyProfileManager.publishPublicEndpoints = publish }
        var endpointsPublished = 0
        PubkyProfileManager.publishPublicEndpoints = { endpointsPublished += 1 }

        for (revision, message) in [(nil, "Only Bitkit's own copy, which has no revision"), ("revision", "On pubky.app")] {
            UserDefaults.standard.set(true, forKey: "pubky_profile_setup_pending")
            var profile = PubkyProfile.forDisplay(publicKey: SignedInProfileManager.pubky, name: "Alice", imageUrl: nil)
            profile.revision = revision
            let response = ProfileResponse(profile: profile)
            let manager = SignedInProfileManager(remoteProfileResolver: { _ in try await response.resolve() })
            manager.publicKey = SignedInProfileManager.pubky
            let window = try hostCreateProfile(manager)
            defer { close(window) }

            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while manager.profile == nil, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertEqual(manager.profile?.name, "Alice", message)
            XCTAssertEqual(manager.isProfileSetupPending, revision == nil, message)
            XCTAssertEqual(endpointsPublished, revision == nil ? 0 : 1, message)
        }
    }

    /// A page opened with nobody signed in is for the wallet's own pubky. Another one that signs in without a profile gets an
    /// empty form of its own.
    func testCreateProfileStartsOverForAnotherPubkyThatSignsInWithoutAProfile() async throws {
        snapshotAppDefaultsDomain()
        UserDefaults.standard.set(true, forKey: "pubky_profile_setup_pending")
        let own = SignedInProfileManager.pubky
        let other = "pubky" + String(repeating: "o", count: 52)
        let lookups = ProfileLookups()
        let manager = SignedInProfileManager(remoteProfileResolver: { try await lookups.resolve($0) })
        let window = try hostCreateProfile(manager)
        defer { close(window) }
        await eventually("the page looked up the wallet's own pubky") { await lookups.keys == [own] }
        await eventually("the name field is there") { textField(in: window) != nil }
        let name = try XCTUnwrap(textField(in: window))
        name.becomeFirstResponder()
        name.insertText("Alice")
        XCTAssertEqual(name.text, "Alice")

        manager.publicKey = other

        await eventually("a form for the other pubky looked it up") { await lookups.keys.last == other }
        await eventually("its name field is empty") { textField(in: window).map { ($0.text ?? "").isEmpty } == true }
    }

    /// With a homeserver record, the profile is one there is something to lose of, so a failed read holds the form.
    func testCreateProfileHoldsTheFormWhenTheProfileBehindARecordCantBeRead() async throws {
        snapshotAppDefaultsDomain()
        UserDefaults.standard.set(false, forKey: ToastWindowManager.disableAllToastsKey)
        ToastWindowManager.shared.hideToast()
        let lookups = ProfileLookups()
        let manager = SignedInProfileManager(remoteProfileResolver: {
            _ = try? await lookups.resolve($0)
            throw URLError(.notConnectedToInternet)
        })
        // A second look would miss the record.
        var looks = 0
        let window = try hostCreateProfile(manager) { _ in
            looks += 1
            return looks > 1
        }
        defer {
            close(window)
            ToastWindowManager.shared.hideToast()
        }
        await eventually("the page said that the profile can't be read") {
            ToastWindowManager.shared.currentToast?.title == t("profile__create_error_title")
        }
        await eventually("the name field is there") { textField(in: window) != nil }

        try await requireAccessibilityTree(in: window)
        // Save reads the profile again instead of creating one, without a name and with one.
        for (reads, name) in [(2, ""), (3, "Alice")] {
            if !name.isEmpty {
                await eventually("the name field is back") { textField(in: window) != nil }
                let field = try XCTUnwrap(textField(in: window))
                field.becomeFirstResponder()
                field.insertText(name)
                XCTAssertEqual(field.text, name)
            }
            ToastWindowManager.shared.hideToast()
            // Refused while Save is disabled, so until it takes the press.
            await eventually("Save was pressed") { element("CreateProfileSave", in: window)?.accessibilityActivate() == true }
            await eventually("Save ended with a read that failed") { await lookups.keys.count == reads && hasSaveEndedOffline(in: window) }
        }
        XCTAssertEqual(manager.creations, 0)
        XCTAssertEqual(looks, 1)
    }

    func testCreateProfileReadsAProfileThatTurnedUpAtSaveWithoutAnotherLook() async throws {
        snapshotAppDefaultsDomain()
        UserDefaults.standard.set(false, forKey: ToastWindowManager.disableAllToastsKey)
        ToastWindowManager.shared.hideToast()
        let lookups = ProfileLookups()
        let manager = SignedInProfileManager(remoteProfileResolver: {
            _ = try? await lookups.resolve($0)
            // None at first, then a read that fails.
            if await lookups.keys.count > 1 {
                throw URLError(.notConnectedToInternet)
            }
            throw PubkyServiceError.profileNotFound
        })
        manager.creationError = PubkyAppProfileError.changedElsewhere
        // A second look would miss the record.
        var looks = 0
        let window = try hostCreateProfile(manager) { _ in
            looks += 1
            return looks > 1
        }
        defer {
            close(window)
            ToastWindowManager.shared.hideToast()
        }
        await eventually("the page read the profile") { await lookups.keys.count == 1 }
        await eventually("the name field is there") { textField(in: window) != nil }
        let name = try XCTUnwrap(textField(in: window))
        name.becomeFirstResponder()
        name.insertText("Alice")

        try await requireAccessibilityTree(in: window)
        // The first Save finds that a profile turned up, and reads it. The next one reads it again instead of creating one.
        for reads in 2 ... 3 {
            ToastWindowManager.shared.hideToast()
            // Refused while Save is disabled, so until it takes the press.
            await eventually("Save was pressed") { element("CreateProfileSave", in: window)?.accessibilityActivate() == true }
            await eventually("Save ended with a read that failed") { await lookups.keys.count == reads && hasSaveEndedOffline(in: window) }
            XCTAssertEqual(manager.creations, 1)
        }

        XCTAssertEqual(looks, 1)
    }

    func testCreateProfileSaysNothingOfASaveRetryThatFailsAfterThePageWasLeft() async throws {
        snapshotAppDefaultsDomain()
        UserDefaults.standard.set(false, forKey: ToastWindowManager.disableAllToastsKey)
        ToastWindowManager.shared.hideToast()
        let lookups = ProfileLookups()
        let retry = ProfileOperationGate(name: "Profile read of Save")
        let manager = SignedInProfileManager(remoteProfileResolver: {
            _ = try? await lookups.resolve($0)
            if await lookups.keys.count > 1 {
                retry.markStarted()
                // Save's task isn't cancelled when the page is left.
                for await _ in retry.stream {}
            }
            throw URLError(.notConnectedToInternet)
        })
        let window = try hostCreateProfile(manager)
        await eventually("the form is held") { ToastWindowManager.shared.currentToast != nil }
        await eventually("the name field is there") { textField(in: window) != nil }
        let name = try XCTUnwrap(textField(in: window))
        name.becomeFirstResponder()
        name.insertText("Alice")
        try await requireAccessibilityTree(in: window)
        ToastWindowManager.shared.hideToast()
        await eventually("Save was pressed") { element("CreateProfileSave", in: window)?.accessibilityActivate() == true }
        await fulfillment(of: [retry.started], timeout: 5)

        // The page disappears while its window stays.
        window.rootViewController = UIViewController()
        try await Task.sleep(for: .milliseconds(500))
        retry.finish()
        try await Task.sleep(for: .milliseconds(500))

        XCTAssertNil(ToastWindowManager.shared.currentToast)
        close(window)
    }

    func testCreateProfileShowsItsFormAsBeforeWhenNeitherTheLookNorTheReadGetsThrough() async throws {
        snapshotAppDefaultsDomain()
        ToastWindowManager.shared.hideToast()
        let lookups = ProfileLookups()
        let manager = SignedInProfileManager(remoteProfileResolver: {
            _ = try? await lookups.resolve($0)
            throw URLError(.notConnectedToInternet)
        })
        let window = try hostCreateProfile(manager, look: { _ in throw URLError(.notConnectedToInternet) })
        defer { close(window) }

        await eventually("the page tried to read the profile") { await lookups.keys == [SignedInProfileManager.pubky] }
        await eventually("the name field is there") { textField(in: window) != nil }
        XCTAssertNil(ToastWindowManager.shared.currentToast)
        try await requireAccessibilityTree(in: window)
        // Nothing holds the form, so Save creates a profile and needs a name.
        XCTAssertEqual(element("CreateProfileSave", in: window)?.accessibilityActivate(), false)
    }

    /// By default every pubky has a record here, so the page reads its profile.
    private func hostCreateProfile(
        _ manager: PubkyProfileManager,
        look: @escaping (String) async throws -> Bool = { _ in false }
    ) throws -> UIWindow {
        let view = CreateProfileView(newPubkyLook: { NewPubkyLook(setUp: {}, look: look, discard: {}) })
            .environmentObject(manager)
            .environmentObject(AppViewModel())
            .environmentObject(NavigationViewModel())
            .preferredColorScheme(.dark)
        // In a scene before the page is in it, so the page shows what changes and the name field takes what is typed.
        return try hostInScene(view)
    }

    private func hostProfile(_ manager: PubkyProfileManager) throws -> UIWindow {
        let view = ProfileDestinationView(hasSeenIntro: true)
            .environmentObject(manager)
            .environmentObject(AppViewModel())
            .environmentObject(NavigationViewModel())
            .environmentObject(ContactsManager())
            .preferredColorScheme(.dark)
        return try hostInScene(view)
    }

    /// The test's window in the app's scene, which gets its key window back when the test ends.
    private func hostInScene(_ view: some View) throws -> UIWindow {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive })
        let previousKeyWindow = scene.keyWindow
        addTeardownBlock {
            await MainActor.run { previousKeyWindow?.makeKey() }
        }
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.rootViewController = UIHostingController(rootView: view)
        window.makeKeyAndVisible()
        window.rootViewController?.view.layoutIfNeeded()
        XCTAssertTrue(window.isKeyWindow)
        return window
    }

    private func hostContacts(_ manager: PubkyProfileManager, app: AppViewModel) -> UIWindow {
        let view = ContactsDestinationView()
            .environmentObject(manager)
            .environmentObject(app)
            .environmentObject(NavigationViewModel())
            .environmentObject(ContactsViewTestManager() as ContactsManager)
            .environmentObject(SheetViewModel())
            .preferredColorScheme(.dark)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = UIHostingController(rootView: view)
        window.makeKeyAndVisible()
        window.rootViewController?.view.layoutIfNeeded()
        return window
    }

    private func close(_ window: UIWindow) {
        window.isHidden = true
        window.rootViewController = nil
        window.windowScene = nil
    }

    /// Save is found through the page's accessibility tree, which a runner may not build for a hosted page. Without any
    /// element of one the test is skipped; with a tree and no Save in it, it fails.
    private func requireAccessibilityTree(in window: UIWindow) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !hasAccessibilityElement(window), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        guard hasAccessibilityElement(window) else {
            throw XCTSkip("The hosted page gives no accessibility elements here, so Save can't be pressed")
        }
    }

    /// Whether anything but views is in the tree, as SwiftUI's accessibility elements are.
    private func hasAccessibilityElement(_ node: NSObject) -> Bool {
        guard let view = node as? UIView else { return true }
        let children = view.accessibilityElements as? [NSObject] ?? view.subviews
        return children.contains { hasAccessibilityElement($0) }
    }

    private func element(_ identifier: String, in node: NSObject) -> NSObject? {
        if node.responds(to: NSSelectorFromString("accessibilityIdentifier")),
           node.value(forKey: "accessibilityIdentifier") as? String == identifier
        {
            return node
        }
        let children = node.accessibilityElements as? [NSObject] ?? (node as? UIView)?.subviews ?? []
        return children.lazy.compactMap { self.element(identifier, in: $0) }.first
    }

    /// Whether the page told that the profile's read failed offline, and Save takes a press again.
    private func hasSaveEndedOffline(in window: UIWindow) -> Bool {
        let failure = AppViewModel.toastDescription(for: URLError(.notConnectedToInternet))
        guard ToastWindowManager.shared.currentToast?.description == failure, let save = element("CreateProfileSave", in: window) else {
            return false
        }
        return !save.accessibilityTraits.contains(.notEnabled)
    }

    private func textField(in view: UIView) -> UITextField? {
        view as? UITextField ?? view.subviews.lazy.compactMap { self.textField(in: $0) }.first
    }

    private func scrollView(in view: UIView) -> UIScrollView? {
        if let scroll = view as? UIScrollView {
            return scroll
        }
        return view.subviews.lazy.compactMap { self.scrollView(in: $0) }.first
    }

    private func snapshot(_ window: UIWindow, name: String) throws -> (UIImage, [String]) {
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
        return (image, request.results?.compactMap { $0.topCandidates(1).first?.string } ?? [])
    }

    private func assertLoadingScreen(_ window: UIWindow, name: String) async throws {
        // ActivityIndicator fades in over one second. Inspect its rendered pixels after that animation.
        try await Task.sleep(for: .milliseconds(1200))
        let (image, labels) = try snapshot(window, name: name)
        XCTAssertFalse(labels.contains(t("profile__retry_load")), "Retry visible during \(name): \(labels)")
        XCTAssertFalse(labels.contains(t("profile__sign_out")), "Disconnect visible during \(name): \(labels)")
        let cgImage = try XCTUnwrap(image.cgImage)
        // This center strip excludes navigation and contains the only content in ProfileLoading: its spinner.
        let center = CGRect(
            x: CGFloat(cgImage.width) * 0.4,
            y: CGFloat(cgImage.height) * 0.3,
            width: CGFloat(cgImage.width) * 0.2,
            height: CGFloat(cgImage.height) * 0.4
        )
        let crop = try XCTUnwrap(cgImage.cropping(to: center))
        var pixels = [UInt8](repeating: 0, count: crop.width * crop.height)
        try pixels.withUnsafeMutableBytes { buffer in
            let context = try XCTUnwrap(CGContext(
                data: buffer.baseAddress, width: crop.width, height: crop.height,
                bitsPerComponent: 8, bytesPerRow: crop.width, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0
            ))
            context.draw(crop, in: CGRect(x: 0, y: 0, width: crop.width, height: crop.height))
        }
        XCTAssertGreaterThan(pixels.filter { $0 > 64 }.count, 50, "ProfileLoading spinner missing during \(name)")
    }

    private func assertRetryScreen(_ window: UIWindow, name: String) async throws {
        try await Task.sleep(for: .milliseconds(100))
        let (_, labels) = try snapshot(window, name: name)
        XCTAssertTrue(labels.contains(t("profile__retry_load")), "Missing Retry after \(name): \(labels)")
        XCTAssertTrue(labels.contains(t("profile__sign_out")), "Missing Disconnect after \(name): \(labels)")
    }
}

@MainActor
private final class ContactsViewTestManager: ContactsManager {
    override func loadObservedContacts(for publicKey: String, while _: @MainActor () -> Bool = { true }) async throws {}
}

@MainActor
private final class ContactsRecoveryProfileManager: PubkyProfileManager {
    var identityExists = true
    var didAttemptRecovery = false
    let lookup = ProfileOperationGate(name: "Saved identity lookup")
    let restoration = ProfileOperationGate(name: "Contacts session restoration")

    override var hasExistingIdentity: Bool {
        identityExists
    }

    override func hasExistingIdentityForNavigation(hasStoredIdentity: @escaping @Sendable () throws -> Bool) async -> Bool {
        lookup.markStarted()
        for await _ in lookup.stream {}
        return identityExists
    }

    override func restoreSessionIfNeeded(
        hasStoredIdentity: () throws -> Bool,
        initializeSession: @escaping @Sendable () async throws -> SessionInitializationResult
    ) async {
        didAttemptRecovery = true
        let gate = restoration
        await super.restoreSessionIfNeeded(hasStoredIdentity: { true }) {
            gate.markStarted()
            for await _ in gate.stream {}
            return .restorationFailed
        }
    }

    override func loadProfile() async {}
}

@MainActor
private final class DeferredProfileManager: PubkyProfileManager {
    override func restoreSessionIfNeeded(
        hasStoredIdentity: () throws -> Bool,
        initializeSession: @escaping @Sendable () async throws -> SessionInitializationResult
    ) async {
        await super.restoreSessionIfNeeded(hasStoredIdentity: { true }) { .restorationDeferred }
    }
}

@MainActor
private final class DisconnectedProfileManager: PubkyProfileManager {
    var didAttemptRecovery = false

    override func restoreSessionIfNeeded(
        hasStoredIdentity: () throws -> Bool,
        initializeSession: @escaping @Sendable () async throws -> SessionInitializationResult
    ) async {
        didAttemptRecovery = true
    }

    override func loadProfile() async {}
}

private struct ProfileOperationGate {
    let started: XCTestExpectation
    let stream: AsyncStream<Void>
    private let continuation: AsyncStream<Void>.Continuation
    private let reachedEvents: AsyncStream<Bool>
    private let reachedContinuation: AsyncStream<Bool>.Continuation

    init(name: String) {
        started = XCTestExpectation(description: name)
        (stream, continuation) = AsyncStream<Void>.makeStream()
        (reachedEvents, reachedContinuation) = AsyncStream<Bool>.makeStream()
    }

    func markStarted() {
        started.fulfill()
        reachedContinuation.yield(true)
    }

    /// Waits with no time limit, as on a slow runner the operation can take seconds to reach the gate, and fails at once when
    /// `operation` ends without reaching it.
    func assertReached(by operation: Task<some Sendable, some Error>, file: StaticString = #filePath, line: UInt = #line) async {
        let events = reachedContinuation
        Task {
            _ = await operation.result
            events.yield(false)
        }
        var reached = false
        for await event in reachedEvents {
            reached = event
            break
        }
        XCTAssertTrue(reached, "\(started.expectationDescription) ended before reaching its gate", file: file, line: line)
    }

    func finish() {
        continuation.finish()
    }
}

private actor ProfileResponse {
    var profile: PubkyProfile?
    private var gate: ProfileOperationGate?

    init(profile: PubkyProfile) {
        self.profile = profile
    }

    func setProfile(_ profile: PubkyProfile?) {
        self.profile = profile
    }

    func holdNextRequest() -> ProfileOperationGate {
        let gate = ProfileOperationGate(name: "Profile retry")
        self.gate = gate
        return gate
    }

    func resolve() async throws -> PubkyProfile {
        if let gate {
            self.gate = nil
            gate.markStarted()
            for await _ in gate.stream {}
        }
        guard let profile else { throw URLError(.notConnectedToInternet) }
        return profile
    }
}

private actor ProfileLookups {
    private(set) var keys: [String] = []

    func resolve(_ publicKey: String) throws -> PubkyProfile {
        keys.append(publicKey)
        throw PubkyServiceError.profileNotFound
    }
}

@MainActor
private final class SignedInProfileManager: PubkyProfileManager {
    static let pubky = "pubky" + String(repeating: "y", count: 52)
    private(set) var creations = 0
    var creationError: Error?

    override func activePublicKey() async throws -> String {
        Self.pubky
    }

    override func createIdentity(
        name _: String,
        bio _: String,
        links _: [PubkyProfileLink],
        tags _: [String],
        existingImageUrl _: String?,
        baseRevision _: String?,
        baseTagsUnread _: Bool,
        avatarImage _: UIImage?,
        onlyFor _: String?,
        maySignIn _: Bool,
        loadStoredSecretKey _: () async throws -> String?,
        publicKeyOfSecretKey _: (String) throws -> String,
        signIn _: (String, Int) async throws -> String,
        signUp _: @escaping @Sendable (String, Int) async throws -> Void
    ) async throws {
        creations += 1
        if let creationError {
            throw creationError
        }
    }
}

@MainActor
private final class SuspendedProfileManager: PubkyProfileManager {
    var restoration = ProfileOperationGate(name: "Session restoration")
    var profileFetch = ProfileOperationGate(name: "Profile fetch")

    override func restoreSessionIfNeeded(
        hasStoredIdentity: () throws -> Bool,
        initializeSession: @escaping @Sendable () async throws -> SessionInitializationResult
    ) async {
        let gate = restoration
        await super.restoreSessionIfNeeded(hasStoredIdentity: { true }) {
            gate.markStarted()
            for await _ in gate.stream {}
            throw PubkyServiceError.authFailed("offline")
        }
    }

    override func loadProfile() async {
        isLoadingProfile = true
        defer { isLoadingProfile = false }
        let gate = profileFetch
        gate.markStarted()
        for await _ in gate.stream {}
    }
}
