@testable import Bitkit
import Paykit
import XCTest

@MainActor
final class ProfileRemovalCoordinatorTests: XCTestCase {
    private let owner = "pubky" + String(repeating: "y", count: 52)
    private var directory: URL!
    private var store: ProfileRemovalStore!
    private var admission: ProfileOperationAdmission!
    private var deleted: [(String, String)] = []
    private var steps: [String] = []
    private var nativeRevision = "confirmed-revision"
    private var profileAbsent = false
    private var pubkyAppDeletes: [String] = []
    private var failStep: String?
    private var cleanupCount = 0
    private var watermark = 42
    private var pauseID: UUID?
    private var resumeID: UUID?
    private var sourceMissing = false
    private var eligibilityChecks = 0
    private var profileReads = 0
    private var contactReads = 0
    private var contactRemovals = 0
    private var appSyncCount = 0
    private var duringLocalCleanup: (() throws -> Void)?
    private var duringEligibility: (() async throws -> Void)?
    private var duringRevocation: (() async throws -> Void)?
    private var duringPrivateWithdrawal: (() async throws -> Void)?
    private var duringPause: (() -> Void)?
    private var duringResume: (() async -> Void)?
    private var revocations: [ProfileRevocationTestDouble] = []
    private var afterRevocationCapture: ((ProfileRevocationTestDouble) -> Void)?
    private var duringRevocationValidation: (() throws -> Void)?

    override func setUpWithError() throws {
        snapshotAppDefaultsDomain()
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        store = ProfileRemovalStore(url: directory.appendingPathComponent("pending.json"))
        admission = ProfileOperationAdmission(store: store)
    }

    override func tearDownWithError() throws {
        if FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.removeItem(at: directory)
        }
    }

    private func makeManager(delete: (@Sendable (String, String) async throws -> Void)? = nil) -> PubkyProfileManager {
        let services = PubkyProfileManager.RemovalServices(
            readProfile: { [self] key in try await record(key: key) },
            deleteProfile: delete ?? { [self] key, revision in try await acknowledgeDelete(key: key, revision: revision) },
            withdrawPrivate: { [self] in try step("private"); try await duringPrivateWithdrawal?() },
            withdrawPublic: { [self] in try step("public") },
            syncApp: { [self] in
                appSyncCount += 1
                if failStep == "app" {
                    throw TestError.failure("app")
                }
            },
            validateSubscriptions: { [self] expectedOwner in
                XCTAssertEqual(expectedOwner, owner)
                eligibilityChecks += 1
                try await duringEligibility?()
            },
            captureRevocation: { [self] expectedOwner in
                XCTAssertEqual(expectedOwner, owner)
                let revocation = ProfileRevocationTestDouble(execute: { [self] in
                    try step("revoke"); try await duringRevocation?()
                }, clear: { [self] in try completeLocal() }, validate: { [self] in
                    try admission.checkCurrent()
                    try duringRevocationValidation?()
                })
                revocations.append(revocation)
                afterRevocationCapture?(revocation)
                return revocation.handle()
            },
            completeLocal: { [self] in try completeLocal() },
            completeRevokedLocal: { try await $0.clearCredentials() },
            pause: { [self] in pauseID = $0; duringPause?() }, resume: { [self] in resumeID = $0; await duringResume?() },
            deletePubkyAppProfile: { [self] owner in await MainActor.run { pubkyAppDeletes.append(owner) } }
        )
        let manager = PubkyProfileManager(remoteProfileResolver: { key in
            PubkyProfile(publicKey: key, name: "Restored", bio: "", imageUrl: nil, links: [], tags: [], status: nil)
        }, removalServices: services, removalStore: store, removalAdmission: admission,
        sourceIsMissing: { [self] _, _ in sourceMissing })
        manager.publicKey = owner
        manager.authState = .authenticated
        return manager
    }

    private func completeLocal() throws {
        try duringLocalCleanup?()
        try step("credentials")
        watermark = 0
        cleanupCount += 1
    }

    func testMissingPrivateAcknowledgementStopsRemovalAndLeavesOnlyLocalRecovery() async throws {
        for action in [PubkyProfileManager.RemovalAction.disconnect, .deleteProfile, .unlink] {
            steps = []
            watermark = 42
            let privateService = PrivatePaykitService(profileAdmission: admission)
            var withdrawals = 0
            duringPrivateWithdrawal = { [self] in
                try await privateService.removePublishedEndpoints(for: [owner], deferAppSync: true, operations: .init(
                    linkedPeers: { [self] in
                        [.init(counterparty: owner, state: .linked, lastSyncAt: nil, lastPrivateReceiveAt: nil, failureCount: 0,
                               localRecoveryAttemptId: nil, localRecoveryMarkerCreatedAt: nil, localRecoveryMarkerLastError: nil,
                               remoteRecoveryAttemptId: nil, remoteRecoveryMarkerObservedAt: nil)]
                    }, clearPaymentLists: { [self] _ in
                        withdrawals += 1
                        return .init(queued: [], cleared: [.init(counterparty: owner, outboundMessageId: 41, error: nil)],
                                     acknowledged: [], failedToQueue: [], failedToDeliver: [])
                    }, drainMessages: { _ in XCTFail("Unknown delivery must not be replayed") },
                    pendingDrainKeys: { _ in [] }, syncApp: { XCTFail("Incomplete withdrawal must stop registry cleanup") }
                ))
            }
            let manager = makeManager()
            let confirmation = try await manager.prepareRemoval(action: action, contacts: contacts())
            do {
                _ = try await manager.confirmRemoval(confirmation)
                XCTFail("Missing acknowledgement must stop removal")
            } catch PrivatePaykitError.privateUnavailable {}
            XCTAssertEqual(steps, ["private"])
            XCTAssertTrue(deleted.isEmpty)
            XCTAssertEqual(contactRemovals, 0)
            XCTAssertEqual(watermark, 42)
            XCTAssertEqual(try store.pending()?.id, confirmation.id)
            XCTAssertFalse(manager.canRetryRemoteRemoval(id: confirmation.id))
            _ = try await manager.finishPendingRemoval(id: confirmation.id)
            XCTAssertEqual(steps, ["private", "credentials"])
            XCTAssertEqual(withdrawals, 1)
            XCTAssertNil(try store.pending())
        }
    }

    func testStaleGrantBeforeTheFirstRemoteStepLeavesNoPendingRemoval() async throws {
        let manager = makeManager()
        let confirmation = try await manager.prepareRemoval(action: .disconnect)
        duringRevocationValidation = { [self] in
            if try store.pending() != nil {
                throw TestError.failure("stale-grant")
            }
        }
        do {
            _ = try await manager.confirmRemoval(confirmation)
            XCTFail("A stale grant must stop the removal")
        } catch TestError.failure("stale-grant") {}
        duringRevocationValidation = nil
        XCTAssertNil(try store.pending(), "A removal refused before any remote step leaves no pending marker")
        XCTAssertEqual(steps, [])
        _ = try await manager.prepareRemoval(action: .disconnect)
    }

    private func record(key: String) throws -> PaykitProfileRecord? {
        profileReads += 1
        if profileAbsent {
            return nil
        }
        return PaykitProfileRecord(publicKey: key, profile: PaykitProfile(displayName: "Owner", imageUri: nil, extraJson: nil),
                                   path: "/profile", revision: nativeRevision, updatedAt: "2026-10-27T00:00:00Z")
    }

    private func acknowledgeDelete(key: String, revision: String) throws {
        deleted.append((key, revision))
        try step("delete")
        guard revision == nativeRevision else { throw TestError.conflict }
    }

    private func step(_ name: String) throws {
        steps.append(name)
        if failStep == name {
            throw TestError.failure(name)
        }
    }

    private func contacts(failRemoval: Bool = false) -> ContactsManager {
        ContactsManager(contactRecords: { [self] in
            await MainActor.run { contactReads += 1 }
            return []
        }, removeContactRecords: { [self] _ in
            await MainActor.run { contactRemovals += 1 }
            if failRemoval {
                throw TestError.failure("contacts")
            }
            return []
        }, pruneUnsavedContactState: { _, _ in }, profileAdmission: admission)
    }

    func testMissingAdoptedSourceSkipsSessionActivationAndUsesLocalCleanup() async throws {
        sourceMissing = true
        AdoptedPubkyReference.current = ("ring", owner)
        let manager = makeManager()
        await manager.initialize { XCTFail("A definitely removed source cannot activate retained credentials"); return .noSession }
        XCTAssertEqual(steps, ["credentials"])
        XCTAssertEqual(cleanupCount, 1)
        XCTAssertEqual(watermark, 0)
        XCTAssertTrue(manager.adoptedSourceLost)
        XCTAssertTrue(manager.isInitialized)
        XCTAssertFalse(manager.isRestoringSession)
        XCTAssertNil(manager.publicKey)
        XCTAssertNil(try store.pending())
        XCTAssertNoThrow(try admission.snapshot())
    }

    func testMissingSourceCredentialFailureRetainsExactRecoveryForRestart() async throws {
        sourceMissing = true
        failStep = "credentials"
        AdoptedPubkyReference.current = ("ring", owner)
        let manager = makeManager()
        await manager.initialize { XCTFail("No SDK restoration is allowed"); return .noSession }
        let record = try XCTUnwrap(store.pending())
        XCTAssertEqual(record.scope, .profile)
        XCTAssertEqual(watermark, 42)
        XCTAssertFalse(manager.adoptedSourceLost)
        XCTAssertTrue(manager.isInitialized)
        XCTAssertFalse(manager.isRestoringSession)
        XCTAssertEqual(steps, ["credentials"])
        failStep = nil
        let restarted = makeManager()
        _ = try await restarted.finishPendingRemoval(id: record.id)
        XCTAssertEqual(steps, ["credentials", "credentials"])
        XCTAssertEqual(watermark, 0)
        XCTAssertNil(try store.pending())
        XCTAssertTrue(deleted.isEmpty)
    }

    func testReturningAdoptedSourceDuringPauseCancelsUnstartedCleanup() async throws {
        sourceMissing = true
        AdoptedPubkyReference.current = ("ring", owner)
        duringPause = { self.sourceMissing = false }
        let manager = makeManager()
        await manager.checkAdoptedSource()
        XCTAssertTrue(steps.isEmpty)
        XCTAssertNil(try store.pending())
        XCTAssertFalse(manager.adoptedSourceLost)
        XCTAssertEqual(manager.publicKey, owner)
        XCTAssertEqual(watermark, 42)
        XCTAssertThrowsError(try admission.snapshot(), "A known lost source remains quarantined until explicit local recovery")
        XCTAssertEqual(manager.removalRecovery, .unavailable)
    }

    func testSourceLossCompletionDoesNotNavigateAfterWipeTakesOwnership() async throws {
        sourceMissing = true
        AdoptedPubkyReference.current = ("ring", owner)
        let manager = makeManager()
        let resuming = expectation(description: "Local completion acknowledged")
        let (wait, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        duringResume = { resuming.fulfill(); for await _ in wait {} }
        let cleanup = Task { await manager.checkAdoptedSource() }
        await fulfillment(of: [resuming], timeout: 2)
        XCTAssertNil(try store.pending())
        let wipe = try admission.reserve(kind: .walletWipe, id: UUID())
        defer { admission.release(wipe) }
        release.finish()
        await cleanup.value
        XCTAssertFalse(manager.adoptedSourceLost, "The ended owner cannot navigate a replacement wipe")
    }

    func testCancelledSuccessorWipeStillInvalidatesOldRemovalPresentation() async throws {
        sourceMissing = true
        AdoptedPubkyReference.current = ("ring", owner)
        let manager = makeManager()
        let resuming = expectation(description: "Local completion acknowledged")
        let (wait, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        duringResume = { resuming.fulfill(); for await _ in wait {} }
        let cleanup = Task { await manager.checkAdoptedSource() }
        await fulfillment(of: [resuming], timeout: 2)
        XCTAssertNil(try store.pending())
        let wipe = try admission.reserve(kind: .walletWipe, id: UUID())
        admission.revoke(wipe)
        admission.release(wipe)
        XCTAssertFalse(admission.isWalletWiping)
        release.finish()
        await cleanup.value
        XCTAssertFalse(manager.adoptedSourceLost, "A canceled successor cannot restore an older completion's navigation authority")
    }

    func testFailedSourceLossMarkerDoesNotReopenIdentityAdmission() async throws {
        var failWrite = true
        store = ProfileRemovalStore(url: directory.appendingPathComponent("failed-marker.json"), write: { data, url in
            if failWrite {
                throw TestError.failure("marker")
            }
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
        })
        admission = ProfileOperationAdmission(store: store)
        sourceMissing = true
        AdoptedPubkyReference.current = ("ring", owner)
        let manager = makeManager()
        await manager.initialize { XCTFail("No retained-session activation"); return .noSession }
        XCTAssertEqual(manager.removalRecovery, .unavailable)
        XCTAssertEqual(watermark, 42)
        XCTAssertTrue(steps.isEmpty)
        XCTAssertThrowsError(try admission.snapshot())
        XCTAssertThrowsError(try admission.reserveSessionTransition())
        let sdk = PaykitSdkService(profileAdmission: admission, sdkFactory: {
            XCTFail("Quarantine must reject before SDK construction")
            throw TestError.failure("SDK")
        })
        do { _ = try await sdk.currentPublicKey(); XCTFail("Identity read reactivated a missing source") }
        catch ProfileRemovalStore.StoreError.changed {}
        failWrite = false
        manager.retryLocalRecoveryRecord()
        let pending = try XCTUnwrap(store.pending())
        XCTAssertEqual(manager.pendingProfileRemovalID, pending.id)
        XCTAssertEqual(pauseID, pending.id)
        _ = try await manager.finishPendingRemoval(id: pending.id)
        XCTAssertEqual(steps, ["credentials"])
        XCTAssertNil(try store.pending())
        XCTAssertNoThrow(try admission.snapshot())
    }

    func testMalformedMarkerRetryPreservesQuarantinedAttempt() async throws {
        let url = directory.appendingPathComponent("failed-marker.json")
        var failWrite = true
        store = ProfileRemovalStore(url: url, write: { data, url in
            if failWrite {
                throw TestError.failure("marker")
            }
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
        })
        admission = ProfileOperationAdmission(store: store)
        sourceMissing = true
        AdoptedPubkyReference.current = ("ring", owner)
        let manager = makeManager()
        await manager.initialize { XCTFail("No session activation"); return .noSession }
        let originalID = try XCTUnwrap(pauseID)
        XCTAssertEqual(manager.removalRecovery, .unavailable)
        failWrite = false
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let future = Data(#"{"version":2,"scope":"profile","id":"damaged"}"#.utf8)
        try future.write(to: url)
        manager.retryLocalRecoveryRecord()
        XCTAssertEqual(try Data(contentsOf: url), future)
        XCTAssertEqual(manager.removalRecovery, .unavailable)
        try Data(#"{"version":1,"scope":"profile","id":"damaged"}"#.utf8).write(to: url)
        manager.retryLocalRecoveryRecord()
        XCTAssertEqual(try store.pending()?.id, originalID)
        XCTAssertTrue(steps.isEmpty)
        XCTAssertEqual(watermark, 42)
        _ = try await manager.finishPendingRemoval(id: originalID)
        XCTAssertEqual(steps, ["credentials"])
        XCTAssertNil(try store.pending())
        XCTAssertNoThrow(try admission.snapshot())
    }

    func testQueuedConfirmationCannotCaptureReplacementScreenOwner() async throws {
        let manager = makeManager()
        let originalOwner = manager.removalPresentationOwner
        manager.publicKey = "pubky" + String(repeating: "z", count: 52)
        do {
            _ = try await manager.prepareRemoval(action: .deleteProfile, contacts: contacts(), expectedOwner: originalOwner)
            XCTFail("Old screen must not confirm a replacement identity")
        } catch PubkyProfileManager.RemovalError.confirmationChanged {}
        XCTAssertTrue(steps.isEmpty)
        XCTAssertNil(try store.pending())
    }

    func testWalletStartupRemainsIndependentOfProfileOnlyRecovery() throws {
        XCTAssertFalse(PubkyProfileManager.RemovalRecovery.ready.blocksWalletStartup)
        let id = UUID()
        try store.begin(id: id, scope: .profile)
        XCTAssertFalse(try PubkyProfileManager.RemovalRecovery.pending(XCTUnwrap(store.pending())).blocksWalletStartup)
        try store.begin(id: id, scope: .walletWipe)
        XCTAssertTrue(try PubkyProfileManager.RemovalRecovery.pending(XCTUnwrap(store.pending())).blocksWalletStartup)
        XCTAssertTrue(PubkyProfileManager.RemovalRecovery.unavailable.blocksWalletStartup)
    }

    func testCancelledAdoptionProfileReadKeepsPreviousSessionAndReference() async throws {
        AdoptedPubkyReference.current = ("ring", "previous-reference")
        let manager = makeManager()
        let sdk = PaykitSdkService(profileAdmission: admission, sdkFactory: {
            XCTFail("Injected sign-in and local rollback do not construct native SDK")
            throw TestError.failure("SDK")
        })
        let started = expectation(description: "Adoption profile read started")
        let (wait, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        let adoption = Task {
            try await manager.adoptRingIdentity(pubky: "new-reference", loadSecret: { _, _ in String(repeating: "02", count: 32) },
                                                signIn: { _ in }, fetchProfile: { _ in
                                                    started.fulfill()
                                                    for await _ in wait {}
                                                    return nil
                                                }, sdkService: sdk)
        }
        await fulfillment(of: [started], timeout: 2)
        XCTAssertEqual(manager.publicKey, owner, "Manager identity is not installed before the original attempt commits")
        adoption.cancel()
        do { _ = try await adoption.value; XCTFail("Cancelled adoption committed") } catch is CancellationError {}
        XCTAssertEqual(manager.publicKey, owner)
        XCTAssertEqual(manager.authState, .authenticated)
        XCTAssertEqual(AdoptedPubkyReference.current?.pubky, "previous-reference")
        XCTAssertNil(try store.pending())
        XCTAssertNoThrow(try admission.snapshot())
    }

    func testConfirmationCapturesOwnerBeforeDialogAndCannotBeConsumedTwice() async throws {
        let manager = makeManager()
        let confirmation = try await manager.prepareRemoval(action: .deleteProfile, contacts: contacts())
        let result = try await manager.confirmRemoval(confirmation)
        XCTAssertTrue(result.remoteProfileDeleted)
        XCTAssertEqual(deleted.count, 1)
        XCTAssertEqual(deleted.first?.0, owner)
        XCTAssertEqual(deleted.first?.1, "confirmed-revision")
        XCTAssertEqual(steps, ["private", "public", "delete", "revoke", "credentials"])
        XCTAssertEqual(pauseID, confirmation.id)
        XCTAssertEqual(resumeID, confirmation.id)
        XCTAssertNil(try store.pending())
        XCTAssertNil(manager.publicKey)
        do { _ = try await manager.confirmRemoval(confirmation); XCTFail("A copied confirmation cannot be replayed") }
        catch PubkyProfileManager.RemovalError.confirmationRequired {}
        XCTAssertEqual(deleted.count, 1)
    }

    func testCancelInvalidatesIssuedConfirmation() async throws {
        let manager = makeManager()
        let confirmation = try await manager.prepareRemoval(action: .disconnect)
        manager.cancelRemovalConfirmation(confirmation)
        do { _ = try await manager.confirmRemoval(confirmation); XCTFail("Cancelled intent cannot be consumed") }
        catch PubkyProfileManager.RemovalError.confirmationRequired {}
        do { try await manager.deleteProfile(); XCTFail("No-argument entry cannot reuse a cancelled alert") }
        catch PubkyProfileManager.RemovalError.confirmationRequired {}
        XCTAssertTrue(steps.isEmpty)
    }

    func testPresentationOwnerRejectsReplacementAndWipe() throws {
        let manager = makeManager()
        let original = manager.removalPresentationOwner
        XCTAssertTrue(manager.ownsRemovalPresentation(original))
        manager.publicKey = "replacement"
        XCTAssertFalse(manager.ownsRemovalPresentation(original))
        manager.publicKey = owner
        let wipe = try admission.reserve(kind: .walletWipe, id: UUID())
        defer { admission.release(wipe) }
        XCTAssertFalse(manager.ownsRemovalPresentation(original))
    }

    func testInitialPresentationRestoresItsOwnerWithoutRebindingAnIssuedConfirmation() async throws {
        let manager = makeManager()
        manager.publicKey = nil
        manager.authState = .idle
        let initialOwner = manager.removalPresentationOwner
        let oldConfirmation = try await manager.prepareRemoval(action: .disconnect, expectedOwner: initialOwner)

        await manager.restoreSessionIfNeeded(hasStoredIdentity: { true }) { [owner] in .restored(publicKey: owner) }
        XCTAssertFalse(manager.ownsRemovalPresentation(initialOwner))
        let restoredOwner = try XCTUnwrap(manager.restoredRemovalPresentationOwner(from: initialOwner))
        XCTAssertTrue(manager.ownsRemovalPresentation(restoredOwner))
        do { _ = try await manager.confirmRemoval(oldConfirmation); XCTFail("Restoration cannot rebind an issued confirmation") }
        catch let error as PubkyProfileManager.RemovalError {
            XCTAssertEqual(error, .confirmationChanged)
            XCTAssertEqual(error.localizedDescription, t("other__try_again"))
        }
        XCTAssertTrue(manager.ownsRemovalFailure(oldConfirmation, owner: initialOwner), "The screen says why Disconnect did not run")
        XCTAssertTrue(steps.isEmpty)
        XCTAssertNil(try store.pending())

        let fresh = try await manager.prepareRemoval(action: .disconnect, expectedOwner: restoredOwner)
        manager.cancelRemovalConfirmation(fresh)
        manager.publicKey = "replacement"
        XCTAssertNil(manager.restoredRemovalPresentationOwner(from: restoredOwner))
        XCTAssertFalse(manager.ownsRemovalPresentation(restoredOwner))
        manager.publicKey = owner
        let wipe = try admission.reserve(kind: .walletWipe, id: UUID())
        XCTAssertNil(manager.restoredRemovalPresentationOwner(from: initialOwner))
        admission.release(wipe)

        try await PubkyProfileManager.restoreSessionBackupState(
            nil, deleteKeychainValue: { _ in }, removeOwnSharedRecords: {}, forgetSessionAccess: {}
        )
        XCTAssertNil(manager.restoredRemovalPresentationOwner(from: initialOwner))
        XCTAssertFalse(manager.ownsRemovalPresentation(restoredOwner))
    }

    func testRefusedContactChangeNamesTheCleanupThatBlocksIt() throws {
        let manager = makeManager()
        XCTAssertNil(manager.contactChangeRefusal)

        let id = UUID()
        try store.begin(id: id, scope: .profile)
        manager.refreshRemovalRecovery()
        XCTAssertEqual(manager.contactChangeRefusal?.description, t("profile__recovery_pending"))
        try store.complete(id: id, scope: .profile)

        try store.begin(id: UUID(), scope: .walletWipe)
        manager.refreshRemovalRecovery()
        XCTAssertEqual(manager.contactChangeRefusal?.title, t("profile__recovery_title"))
        XCTAssertEqual(manager.contactChangeRefusal?.description, t("profile__recovery_wipe"))
    }

    func testSignedOutContactOffersFeedbackThenUsesTheRestoredSession() async throws {
        let manager = makeManager()
        manager.publicKey = nil
        manager.authState = .idle
        var screen = ContactScreenSession(profile: manager, admission: admission)
        var prompts = 0
        XCTAssertNil(screen.current(in: manager) { prompts += 1 })
        XCTAssertEqual(prompts, 1)

        await manager.restoreSessionIfNeeded(hasStoredIdentity: { true }) { [owner] in .restored(publicKey: owner) }
        let restored = try XCTUnwrap(screen.current(in: manager) { prompts += 1 })
        XCTAssertEqual(restored, manager.currentSession)
        XCTAssertEqual(restored.publicKey, owner)

        manager.publicKey = "replacement"
        screen.restore(in: manager)
        XCTAssertNil(screen.current(in: manager) { prompts += 1 })
        XCTAssertEqual(prompts, 1)
    }

    func testContactOpenedDuringStartupWaitsForRestorationButRejectsAnInteractiveTransition() throws {
        let manager = makeManager()
        manager.publicKey = nil
        let startup = try admission.reserveSessionTransition(backgroundInitialization: true)
        var screen = ContactScreenSession(profile: manager, admission: admission)
        XCTAssertThrowsError(try admission.capture())
        XCTAssertNil(screen.current(in: manager))
        manager.publicKey = owner
        admission.release(startup)
        XCTAssertEqual(try XCTUnwrap(screen.current(in: manager)).publicKey, owner)

        let change = try admission.reserveSessionTransition()
        var openedDuringChange = ContactScreenSession(profile: manager, admission: admission)
        admission.release(change)
        XCTAssertNil(openedDuringChange.current(in: manager))
    }

    func testContactActionsAndIssuedConfirmationsStopAsSoonAsAWipeIsRequested() throws {
        let manager = makeManager()
        let coordinator = WipeCoordinator(store: FakePinLockoutStore(), makeExecutor: { nil }, retryDelays: [])
        var screen = ContactScreenSession(profile: manager, admission: admission, wipe: coordinator)
        let session = try XCTUnwrap(screen.current(in: manager))
        try coordinator.begin(.userReset)
        XCTAssertTrue(coordinator.isGateUp)
        XCTAssertFalse(admission.isWalletWiping, "The queued executor has not taken admission yet")
        XCTAssertFalse(screen.owns(session, in: manager))
        XCTAssertNil(screen.current(in: manager))
    }

    func testContactScreenRejectsSameKeyAfterSessionReplacementAndWalletWipe() async throws {
        let manager = makeManager()
        var signedIn = ContactScreenSession(profile: manager, admission: admission)
        manager.publicKey = nil
        var waiting = ContactScreenSession(profile: manager, admission: admission)
        try await PubkyProfileManager.restoreSessionBackupState(
            nil, deleteKeychainValue: { _ in }, removeOwnSharedRecords: {}, forgetSessionAccess: {}
        )
        manager.publicKey = owner
        XCTAssertNil(waiting.current(in: manager))
        XCTAssertNil(signedIn.current(in: manager))

        var beforeWipe = ContactScreenSession(profile: manager, admission: admission)
        let wipe = try admission.reserve(kind: .walletWipe, id: UUID())
        var duringWipe = ContactScreenSession(profile: manager, admission: admission)
        XCTAssertNil(beforeWipe.current(in: manager))
        admission.release(wipe)
        XCTAssertNil(beforeWipe.current(in: manager))
        XCTAssertNil(duringWipe.current(in: manager))
        XCTAssertEqual(try XCTUnwrap(manager.currentSession).publicKey, owner)
    }

    func testNoArgumentDeletionCannotRecaptureCurrentIdentity() async throws {
        let manager = makeManager()
        do { try await manager.deleteProfile(); XCTFail("A fresh confirmation is required") }
        catch PubkyProfileManager.RemovalError.confirmationRequired {}
        XCTAssertTrue(deleted.isEmpty)
        XCTAssertTrue(steps.isEmpty)
    }

    func testConfirmationRejectsReplacementIdentityBeforeCleanup() async throws {
        let manager = makeManager()
        let confirmation = try await manager.prepareRemoval(action: .deleteProfile, contacts: contacts())
        manager.publicKey = "pubky" + String(repeating: "o", count: 52)
        do { _ = try await manager.confirmRemoval(confirmation); XCTFail("Replacement owner must remain untouched") }
        catch PubkyProfileManager.RemovalError.confirmationChanged {}
        XCTAssertTrue(steps.isEmpty)
        XCTAssertNil(try store.pending())
    }

    func testConfirmationRejectsSameKeyWithNewSessionRevision() async throws {
        let manager = makeManager()
        let confirmation = try await manager.prepareRemoval(action: .deleteProfile, contacts: contacts())
        try await PubkyProfileManager.restoreSessionBackupState(
            nil,
            deleteKeychainValue: { _ in },
            removeOwnSharedRecords: {},
            forgetSessionAccess: {}
        )
        XCTAssertEqual(manager.publicKey, owner)
        do { _ = try await manager.confirmRemoval(confirmation); XCTFail("Same key does not preserve the original session") }
        catch PubkyProfileManager.RemovalError.confirmationChanged {}
        XCTAssertTrue(steps.isEmpty)
    }

    func testFrozenProfileRevisionIsPassedToNativeConflictCheck() async throws {
        let manager = makeManager()
        let confirmation = try await manager.prepareRemoval(action: .deleteProfile, contacts: contacts())
        duringEligibility = { [self] in nativeRevision = "later-edit" }
        do { _ = try await manager.confirmRemoval(confirmation); XCTFail("A later edit must not be deleted") }
        catch TestError.conflict {}
        XCTAssertEqual(deleted.first?.1, "confirmed-revision")
        XCTAssertEqual(cleanupCount, 0)
        XCTAssertEqual(watermark, 42)
        XCTAssertEqual(try store.pending()?.id, confirmation.id)
        XCTAssertNil(manager.currentSession)
        XCTAssertEqual(manager.publicKey, owner)
    }

    func testOriginallyAbsentProfileDoesNotDeleteLaterRecord() async throws {
        profileAbsent = true
        let manager = makeManager()
        let confirmation = try await manager.prepareRemoval(action: .deleteProfile, contacts: contacts())
        duringEligibility = { [self] in profileAbsent = false }
        let result = try await manager.confirmRemoval(confirmation)
        XCTAssertFalse(result.remoteProfileDeleted)
        XCTAssertTrue(deleted.isEmpty)
    }

    func testDeleteWithoutABitkitCopyStillDeletesThePubkyAppProfile() async throws {
        profileAbsent = true
        let manager = makeManager()
        let confirmation = try await manager.prepareRemoval(action: .deleteProfile, contacts: contacts())
        _ = try await manager.confirmRemoval(confirmation)
        XCTAssertTrue(deleted.isEmpty)
        XCTAssertEqual(pubkyAppDeletes, [owner])
    }

    func testDisconnectForgetsAProfileThatNeedsAnUpdate() async throws {
        let manager = makeManager()
        manager.publicKey = nil
        manager.authState = .idle
        await manager.initialize { .restorationNeedsUpdate }
        XCTAssertTrue(manager.restorationNeedsUpdate)

        let confirmation = try await manager.prepareRemoval(action: .disconnect)
        _ = try await manager.confirmRemoval(confirmation)

        XCTAssertEqual(cleanupCount, 1, "The unrestored session is forgotten on this device")
        XCTAssertFalse(steps.contains("revoke"), "A session that never restored cannot be signed out")
        XCTAssertFalse(manager.restorationNeedsUpdate)
        XCTAssertTrue(pubkyAppDeletes.isEmpty)
    }

    func testIncompletePrivateCleanupStopsContactsProfileAndLocalCleanup() async throws {
        failStep = "private"
        let manager = makeManager()
        let confirmation = try await manager.prepareRemoval(action: .deleteProfile, contacts: contacts())
        do { _ = try await manager.confirmRemoval(confirmation); XCTFail("Cleanup failed") }
        catch TestError.failure("private") {}
        XCTAssertEqual(steps, ["private"])
        XCTAssertEqual(watermark, 42)
        XCTAssertEqual(try store.pending()?.id, confirmation.id)
        XCTAssertNil(manager.automaticPaykitSession)
        XCTAssertEqual(manager.publicKey, owner)
    }

    func testIncompleteContactCleanupStopsProfileDeletion() async throws {
        let manager = makeManager()
        let confirmation = try await manager.prepareRemoval(action: .deleteProfile, contacts: contacts(failRemoval: true))
        do { _ = try await manager.confirmRemoval(confirmation); XCTFail("Contact cleanup failed") }
        catch TestError.failure("contacts") {}
        XCTAssertTrue(deleted.isEmpty)
        XCTAssertEqual(cleanupCount, 0)
        XCTAssertNotNil(try store.pending())
    }

    func testCredentialFailureRetainsWatermarksAndRecoveryDoesNotRepeatRemoteWork() async throws {
        failStep = "credentials"
        let manager = makeManager()
        let confirmation = try await manager.prepareRemoval(action: .deleteProfile, contacts: contacts())
        do { _ = try await manager.confirmRemoval(confirmation); XCTFail("Credential failure must remain pending") }
        catch TestError.failure("credentials") {}
        XCTAssertEqual(watermark, 42)
        XCTAssertEqual(deleted.count, 1)
        failStep = nil
        let before = steps
        _ = try await manager.finishPendingRemoval(id: confirmation.id)
        XCTAssertEqual(steps, before + ["credentials"])
        XCTAssertEqual(deleted.count, 1)
        XCTAssertEqual(watermark, 0)
        XCTAssertNil(try store.pending())
    }

    func testRestartWithoutCredentialsAllowsOnlyExactIDLocalCompletion() async throws {
        let id = UUID()
        try store.begin(id: id)
        let manager = makeManager()
        manager.publicKey = nil
        manager.authState = .idle
        do { _ = try await manager.finishPendingRemoval(id: UUID()); XCTFail("Wrong UUID cannot finish another obligation") }
        catch PubkyProfileManager.RemovalError.confirmationChanged {}
        _ = try await manager.finishPendingRemoval(id: id)
        XCTAssertEqual(steps, ["credentials"])
        XCTAssertTrue(deleted.isEmpty)
        XCTAssertNil(try store.pending())
    }

    func testUnlinkDoesNotDeleteRingOwnedProfile() async throws {
        let manager = makeManager()
        let confirmation = try await manager.prepareRemoval(action: .unlink, contacts: contacts())
        _ = try await manager.confirmRemoval(confirmation)
        XCTAssertTrue(deleted.isEmpty)
        XCTAssertEqual(steps, ["private", "public", "revoke", "credentials"])
    }

    func testPreparationOpensTheConfirmationWithoutPaykitWork() async throws {
        for action in [PubkyProfileManager.RemovalAction.deleteProfile, .unlink, .disconnect] {
            let manager = makeManager()
            let before = [profileReads, contactReads, eligibilityChecks, revocations.count]
            let confirmation = try await manager.prepareRemoval(action: action, contacts: action == .disconnect ? nil : contacts())
            XCTAssertEqual([profileReads, contactReads, eligibilityChecks, revocations.count], before, "\(action) waited on Paykit before its alert")
            manager.cancelRemovalConfirmation(confirmation)
        }
    }

    func testGrantCapturedForADialogCancelledDuringConfirmationIsRevoked() async throws {
        let manager = makeManager()
        let confirmation = try await manager.prepareRemoval(action: .deleteProfile, contacts: contacts())
        afterRevocationCapture = { _ in manager.cancelRemovalConfirmation(confirmation) }
        do { _ = try await manager.confirmRemoval(confirmation); XCTFail("Cancelled dialog must not reserve removal") }
        catch PubkyProfileManager.RemovalError.confirmationChanged {}
        XCTAssertTrue(try XCTUnwrap(revocations.last).revoked)
        XCTAssertTrue(steps.isEmpty)
        XCTAssertNil(try store.pending())
    }

    func testContactsLoadFinishingDuringTheRemovalReadsDoesNotRefuseIt() async throws {
        let manager = makeManager()
        let contactsManager = contacts()
        let confirmation = try await manager.prepareRemoval(action: .deleteProfile, contacts: contactsManager)
        duringEligibility = { [owner] in
            try await contactsManager.loadContacts(for: owner, fetchContactRecords: { [] }, fetchRemoteProfile: { _ in nil })
        }
        let completion = try await manager.confirmRemoval(confirmation)
        XCTAssertTrue(contactsManager.hasLoaded)
        XCTAssertTrue(manager.ownsRemovalCompletion(completion))
    }

    func testNewDialogCannotReplaceAConfirmedRemoval() async throws {
        let manager = makeManager()
        let confirmation = try await manager.prepareRemoval(action: .deleteProfile, contacts: contacts())
        var refusals = 0
        duringEligibility = { [self] in
            guard eligibilityChecks == 1 else { return }
            do { _ = try await manager.prepareRemoval(action: .disconnect) }
            catch PubkyProfileManager.RemovalError.confirmationChanged { refusals += 1 }
            do { _ = try await manager.confirmRemoval(confirmation) }
            catch PubkyProfileManager.RemovalError.confirmationRequired { refusals += 1 }
        }
        let completion = try await manager.confirmRemoval(confirmation)
        XCTAssertEqual(refusals, 2)
        XCTAssertTrue(manager.ownsRemovalCompletion(completion))
    }

    func testRefusedConfirmationNeedsANewDialog() async throws {
        let manager = makeManager()
        let confirmation = try await manager.prepareRemoval(action: .deleteProfile, contacts: contacts())
        duringEligibility = { throw PubkyServiceError.activeSubscription(endsAt: nil) }
        do { _ = try await manager.confirmRemoval(confirmation); XCTFail("Active subscriptions prevent removal") }
        catch PubkyServiceError.activeSubscription {}
        duringEligibility = nil
        do { _ = try await manager.confirmRemoval(confirmation); XCTFail("A refused confirmation must not be replayed") }
        catch PubkyProfileManager.RemovalError.confirmationRequired {}
        XCTAssertTrue(steps.isEmpty)
    }

    func testKnownSubscriptionRefusesConfirmationWithoutBeginningCleanup() async throws {
        duringEligibility = { throw PubkyServiceError.activeSubscription(endsAt: nil) }
        for action in [PubkyProfileManager.RemovalAction.deleteProfile, .unlink] {
            let manager = makeManager()
            eligibilityChecks = 0
            let confirmation = try await manager.prepareRemoval(action: action, contacts: contacts())
            XCTAssertEqual(eligibilityChecks, 0, "The confirmation opens without waiting for Paykit")
            do { _ = try await manager.confirmRemoval(confirmation); XCTFail("Active subscriptions prevent removal") }
            catch PubkyServiceError.activeSubscription {}
            XCTAssertTrue(steps.isEmpty)
            XCTAssertNil(pauseID)
            XCTAssertNil(try store.pending())
            XCTAssertNotNil(manager.currentSession)
            XCTAssertNoThrow(try admission.snapshot())
            XCTAssertEqual(watermark, 42)
        }
    }

    func testSubscriptionAddedDuringDialogRefusesConfirmationBeforePending() async throws {
        for action in [PubkyProfileManager.RemovalAction.deleteProfile, .unlink] {
            duringEligibility = nil
            eligibilityChecks = 0
            let manager = makeManager()
            let confirmation = try await manager.prepareRemoval(action: action, contacts: contacts())
            duringEligibility = { throw PubkyServiceError.activeSubscription(endsAt: nil) }
            do { _ = try await manager.confirmRemoval(confirmation); XCTFail("Confirmation must recheck subscription eligibility") }
            catch PubkyServiceError.activeSubscription {}
            XCTAssertEqual(eligibilityChecks, 1)
            XCTAssertTrue(steps.isEmpty)
            XCTAssertNil(pauseID)
            XCTAssertNil(try store.pending())
            XCTAssertNotNil(manager.currentSession)
            XCTAssertNoThrow(try admission.snapshot())
        }
    }

    func testCancelledConfirmationDuringEligibilityCannotReserveRemoval() async throws {
        let manager = makeManager()
        let confirmation = try await manager.prepareRemoval(action: .deleteProfile, contacts: contacts())
        duringEligibility = { manager.cancelRemovalConfirmation(confirmation) }
        do { _ = try await manager.confirmRemoval(confirmation); XCTFail("Cancelled dialog must not reserve removal") }
        catch PubkyProfileManager.RemovalError.confirmationChanged {}
        XCTAssertTrue(steps.isEmpty)
        XCTAssertNil(pauseID)
        XCTAssertNil(try store.pending())
        XCTAssertNoThrow(try admission.snapshot())
    }

    func testLateSubscriptionRetainsPendingWithoutWithdrawingEndpoints() async throws {
        let manager = makeManager()
        let confirmation = try await manager.prepareRemoval(action: .deleteProfile, contacts: contacts())
        duringEligibility = { [self] in
            if eligibilityChecks == 2 {
                throw PubkyServiceError.activeSubscription(endsAt: nil)
            }
        }
        do { _ = try await manager.confirmRemoval(confirmation); XCTFail("Later remote changes remain fail-closed") }
        catch PubkyServiceError.activeSubscription {}
        XCTAssertTrue(steps.isEmpty)
        XCTAssertEqual(try store.pending()?.id, confirmation.id)
        XCTAssertEqual(watermark, 42)
    }

    func testSubscriptionRefusalAllowsSeparatelyConfirmedLocalDisconnect() async throws {
        for action in [PubkyProfileManager.RemovalAction.deleteProfile, .unlink] {
            for refuseDuringConfirmation in [false, true] {
                steps = []
                pauseID = nil
                watermark = 42
                duringEligibility = nil
                let manager = makeManager()
                let originalOwner = manager.removalPresentationOwner
                let refuse = { throw PubkyServiceError.activeSubscription(endsAt: Date().addingTimeInterval(3600)) }
                do {
                    if !refuseDuringConfirmation {
                        duringEligibility = refuse
                    }
                    let remote = try await manager.prepareRemoval(action: action, contacts: contacts(), expectedOwner: originalOwner)
                    duringEligibility = refuse
                    _ = try await manager.confirmRemoval(remote)
                    XCTFail("A future fixed term must refuse remote removal")
                } catch PubkyServiceError.activeSubscription {}
                XCTAssertTrue(steps.isEmpty)
                XCTAssertNil(pauseID)
                XCTAssertNil(try store.pending(), "Refusal cannot fabricate a failed removal")

                let readsBefore = [profileReads, contactReads, eligibilityChecks]
                let generation = try admission.snapshot()
                let cancelled = try await manager.prepareRemoval(action: .disconnectLocally, contacts: contacts(), expectedOwner: originalOwner)
                manager.cancelRemovalConfirmation(cancelled)
                do { _ = try await manager.confirmRemoval(cancelled); XCTFail("Cancel must be inert") }
                catch PubkyProfileManager.RemovalError.confirmationRequired {}
                XCTAssertNoThrow(try admission.validate(generation))
                XCTAssertTrue(steps.isEmpty)
                XCTAssertNil(pauseID)
                XCTAssertNil(try store.pending())
                XCTAssertEqual(watermark, 42)
                XCTAssertNotNil(manager.currentSession)

                let local = try await manager.prepareRemoval(action: .disconnectLocally, contacts: contacts(), expectedOwner: originalOwner)
                XCTAssertNotEqual(local.id, cancelled.id)
                do { try await manager.deleteProfile(); XCTFail("Delete cannot consume a local-only confirmation") }
                catch PubkyProfileManager.RemovalError.confirmationRequired {}
                duringLocalCleanup = { [self] in
                    XCTAssertEqual(try store.pending()?.id, local.id, "Durable intent precedes credential erasure")
                    XCTAssertEqual(pauseID, local.id)
                    XCTAssertEqual(watermark, 42)
                }
                let completion = try await manager.confirmRemoval(local)
                duringLocalCleanup = nil
                XCTAssertFalse(completion.remoteProfileDeleted)
                XCTAssertTrue(manager.ownsRemovalCompletion(completion))
                XCTAssertEqual([profileReads, contactReads, eligibilityChecks], readsBefore, "Local intent performs no SDK/contact reads")
                XCTAssertEqual(contactRemovals, 0)
                XCTAssertTrue(deleted.isEmpty)
                XCTAssertEqual(steps, ["credentials"])
                XCTAssertEqual(resumeID, local.id)
                XCTAssertEqual(watermark, 0)
                XCTAssertNil(manager.publicKey)
                XCTAssertNil(try store.pending())
                do { _ = try await manager.confirmRemoval(local); XCTFail("Local confirmation is one-use") }
                catch PubkyProfileManager.RemovalError.confirmationRequired {}
            }
        }
    }

    func testFreshLocalDisconnectRequiresOriginalPresentationOwner() async throws {
        let manager = makeManager()
        do { _ = try await manager.prepareRemoval(action: .disconnectLocally); XCTFail("Local intent must identify its screen owner") }
        catch PubkyProfileManager.RemovalError.confirmationRequired {}
        let originalOwner = manager.removalPresentationOwner
        manager.publicKey = "replacement"
        do {
            _ = try await manager.prepareRemoval(action: .disconnectLocally, expectedOwner: originalOwner)
            XCTFail("A stale screen cannot capture replacement access")
        } catch PubkyProfileManager.RemovalError.confirmationChanged {}
        manager.publicKey = owner
        try await PubkyProfileManager.restoreSessionBackupState(
            nil, deleteKeychainValue: { _ in }, removeOwnSharedRecords: {}, forgetSessionAccess: {}
        )
        do {
            _ = try await manager.prepareRemoval(action: .disconnectLocally, expectedOwner: originalOwner)
            XCTFail("A new session for the same key does not belong to the old screen")
        } catch PubkyProfileManager.RemovalError.confirmationChanged {}
        XCTAssertTrue(steps.isEmpty)
        XCTAssertNil(pauseID)
        XCTAssertNil(try store.pending())
        XCTAssertEqual(watermark, 42)
    }

    func testLocalDisconnectRejectsSupersededOwnerGenerationAndConfirmation() async throws {
        enum Replacement: CaseIterable { case identity, session, generation, confirmation, pending }
        for replacement in Replacement.allCases {
            let manager = makeManager()
            let screenOwner = manager.removalPresentationOwner
            let local = try await manager.prepareRemoval(action: .disconnectLocally, expectedOwner: screenOwner)
            var pendingID: UUID?
            switch replacement {
            case .identity:
                manager.publicKey = "replacement"
            case .session:
                try await PubkyProfileManager.restoreSessionBackupState(
                    nil, deleteKeychainValue: { _ in }, removeOwnSharedRecords: {}, forgetSessionAccess: {}
                )
            case .generation:
                let successor = try admission.reserve(kind: .localRecovery, id: UUID(), expected: admission.snapshot())
                admission.release(successor)
            case .confirmation:
                _ = try await manager.prepareRemoval(action: .disconnectLocally, expectedOwner: screenOwner)
            case .pending:
                let id = UUID()
                let successor = try admission.reserve(kind: .localRecovery, id: id, expected: admission.snapshot())
                try admission.persist(successor)
                admission.release(successor)
                pendingID = id
            }
            do { _ = try await manager.confirmRemoval(local); XCTFail("Superseded local intent must not act: \(replacement)") }
            catch PubkyProfileManager.RemovalError.confirmationRequired {}
            catch PubkyProfileManager.RemovalError.confirmationChanged {}
            catch is ProfileRemovalStore.StoreError {}
            XCTAssertTrue(steps.isEmpty)
            XCTAssertNil(pauseID)
            XCTAssertEqual(try store.pending()?.id, pendingID)
            XCTAssertEqual(watermark, 42)
            XCTAssertEqual(manager.publicKey, replacement == .identity ? "replacement" : owner)
        }
    }

    func testLocalDisconnectCredentialFailureRetainsExactAttemptForRestart() async throws {
        let manager = makeManager()
        let local = try await manager.prepareRemoval(action: .disconnectLocally, expectedOwner: manager.removalPresentationOwner)
        failStep = "credentials"
        do { _ = try await manager.confirmRemoval(local); XCTFail("Credential erasure must acknowledge") }
        catch TestError.failure("credentials") {}
        XCTAssertEqual(try store.pending()?.id, local.id)
        XCTAssertEqual(try store.pending()?.scope, .profile)
        XCTAssertEqual(watermark, 42)
        XCTAssertEqual(cleanupCount, 0)
        do {
            _ = try await manager.prepareRemoval(action: .disconnectLocally, expectedOwner: manager.removalPresentationOwner)
            XCTFail("Fresh intent cannot replace a real pending attempt")
        } catch is ProfileRemovalStore.StoreError {}
        failStep = nil
        let restarted = makeManager()
        restarted.publicKey = nil
        restarted.authState = .idle
        do { _ = try await restarted.finishPendingRemoval(id: UUID()); XCTFail("Recovery must retain the exact original attempt") }
        catch PubkyProfileManager.RemovalError.confirmationChanged {}
        let completion = try await restarted.finishPendingRemoval(id: local.id)
        XCTAssertFalse(completion.remoteProfileDeleted)
        XCTAssertEqual(steps, ["credentials", "credentials"])
        XCTAssertEqual([profileReads, contactReads, contactRemovals, eligibilityChecks], [0, 0, 0, 0])
        XCTAssertTrue(deleted.isEmpty)
        XCTAssertEqual(watermark, 0)
        XCTAssertEqual(cleanupCount, 1)
        XCTAssertNil(try store.pending())
        XCTAssertNil(restarted.currentSession)
    }

    func testOrdinaryDisconnectRevokesGrantBeforeLocalCredentials() async throws {
        let manager = makeManager()
        let confirmation = try await manager.prepareRemoval(action: .disconnect)
        _ = try await manager.confirmRemoval(confirmation)
        XCTAssertEqual(steps, ["private", "public", "revoke", "credentials"])
        XCTAssertTrue(deleted.isEmpty)
        XCTAssertNil(try store.pending())
        XCTAssertEqual(watermark, 0)
    }

    func testUncertainRevocationRetainsOriginalObligationAndLocalRecoveryNeverReplaysIt() async throws {
        failStep = "revoke"
        let manager = makeManager()
        let confirmation = try await manager.prepareRemoval(action: .disconnect)
        do { _ = try await manager.confirmRemoval(confirmation); XCTFail("Revocation was not acknowledged") }
        catch TestError.failure("revoke") {}
        XCTAssertEqual(steps, ["private", "public", "revoke"])
        XCTAssertEqual(watermark, 42)
        XCTAssertEqual(try store.pending()?.id, confirmation.id)
        XCTAssertEqual(manager.publicKey, owner)
        failStep = nil
        _ = try await manager.finishPendingRemoval(id: confirmation.id)
        XCTAssertEqual(steps, ["private", "public", "revoke", "credentials"])
        XCTAssertNil(try store.pending())
    }

    func testRevocationOwnerChangeCannotClearReplacementCredentials() async throws {
        let manager = makeManager()
        duringRevocation = { manager.publicKey = "replacement" }
        let confirmation = try await manager.prepareRemoval(action: .disconnect)
        do { _ = try await manager.confirmRemoval(confirmation); XCTFail("Original owner ended") }
        catch PubkyProfileManager.RemovalError.confirmationChanged {}
        XCTAssertEqual(steps, ["private", "public", "revoke"])
        XCTAssertEqual(cleanupCount, 0)
        XCTAssertEqual(watermark, 42)
        XCTAssertEqual(try store.pending()?.id, confirmation.id)
        XCTAssertEqual(manager.publicKey, "replacement")
    }

    func testConfirmedRetryUsesOriginalGrantAndNeverRepeatsAcknowledgedCleanup() async throws {
        let cases: [(PubkyProfileManager.RemovalAction, String)] = [
            (.disconnect, "public"), (.disconnect, "app"), (.disconnect, "revoke"),
            (.deleteProfile, "revoke"), (.unlink, "revoke"),
        ]
        for (action, failure) in cases {
            steps = []
            failStep = failure
            appSyncCount = 0
            duringRevocation = nil
            let manager = makeManager()
            let confirmation = try await manager.prepareRemoval(action: action, contacts: contacts())
            do { _ = try await manager.confirmRemoval(confirmation); XCTFail("Remote removal should fail") }
            catch let TestError.failure(step) { XCTAssertEqual(step, failure) }
            let counts = [profileReads, contactReads, contactRemovals, eligibilityChecks, deleted.count, revocations.count]
            let completed = steps
            XCTAssertEqual(appSyncCount, failure == "public" ? 0 : 1)
            XCTAssertTrue(manager.canRetryRemoteRemoval(id: confirmation.id))
            XCTAssertFalse(manager.canRetryRemoteRemoval(id: UUID()))
            let cancelled = try await manager.prepareRemoteRemovalRetry(id: confirmation.id)
            manager.cancelRemoteRemovalRetry(cancelled)
            do { _ = try await manager.confirmRemoteRemovalRetry(cancelled); XCTFail("Cancelled confirmation was accepted") }
            catch PubkyProfileManager.RemovalError.confirmationRequired {}
            let stale = try await manager.prepareRemoteRemovalRetry(id: confirmation.id)
            let fresh = try await manager.prepareRemoteRemovalRetry(id: confirmation.id)
            XCTAssertNotEqual(stale.id, fresh.id)
            XCTAssertEqual(fresh.removalID, confirmation.id)
            do { _ = try await manager.confirmRemoteRemovalRetry(stale); XCTFail("Superseded confirmation was accepted") }
            catch PubkyProfileManager.RemovalError.confirmationRequired {}
            XCTAssertEqual(steps, completed, "Preparing and cancelling a dialog cannot negotiate or execute logout")
            failStep = nil
            duringRevocation = { [self] in
                XCTAssertEqual(appSyncCount, failure == "app" ? 2 : 1, "Registry cleanup must finish before logout")
            }
            let result = try await manager.confirmRemoteRemovalRetry(fresh)
            XCTAssertEqual(result.remoteProfileDeleted, action == .deleteProfile)
            XCTAssertEqual(steps, completed + (failure == "public" ? ["public"] : []) + ["revoke", "credentials"])
            XCTAssertEqual(appSyncCount, failure == "app" ? 2 : 1)
            XCTAssertEqual([profileReads, contactReads, contactRemovals, eligibilityChecks, deleted.count, revocations.count], counts)
            XCTAssertNil(try store.pending())
            XCTAssertFalse(manager.canRetryRemoteRemoval(id: confirmation.id))
            do { _ = try await manager.confirmRemoteRemovalRetry(fresh); XCTFail("Confirmation was consumed twice") }
            catch PubkyProfileManager.RemovalError.confirmationRequired {}
        }
    }

    func testPublicCleanupFailureCannotRetryDeletionOrUnlinkAsSignOut() async throws {
        for action in [PubkyProfileManager.RemovalAction.deleteProfile, .unlink] {
            for failure in ["public", "app"] {
                steps = []
                watermark = 42
                failStep = failure
                let manager = makeManager()
                let confirmation = try await manager.prepareRemoval(action: action, contacts: contacts())
                do { _ = try await manager.confirmRemoval(confirmation); XCTFail("Public cleanup should fail") }
                catch let TestError.failure(step) { XCTAssertEqual(step, failure) }
                XCTAssertEqual(steps, ["private", "public"])
                XCTAssertTrue(deleted.isEmpty)
                XCTAssertEqual(contactRemovals, 0)
                XCTAssertEqual(watermark, 42)
                XCTAssertEqual(try store.pending()?.id, confirmation.id)
                XCTAssertFalse(manager.canRetryRemoteRemoval(id: confirmation.id))
                do { _ = try await manager.prepareRemoteRemovalRetry(id: confirmation.id); XCTFail("Destructive cleanup was not completed") }
                catch PubkyProfileManager.RemovalError.confirmationChanged {}
                _ = try await manager.finishPendingRemoval(id: confirmation.id)
                XCTAssertEqual(steps, ["private", "public", "credentials"])
                XCTAssertNil(try store.pending())
            }
        }
    }

    func testRetiredCapturedGrantStopsBeforeAnyCleanup() async throws {
        let manager = makeManager()
        let confirmation = try await manager.prepareRemoval(action: .deleteProfile, contacts: contacts())
        afterRevocationCapture = { $0.handle().revoke() }
        do { _ = try await manager.confirmRemoval(confirmation); XCTFail("Original grant admission ended") }
        catch ProfileRemovalStore.StoreError.changed {}
        XCTAssertTrue(steps.isEmpty, "Discovering a retired grant after cleanup is too late")
        XCTAssertTrue(deleted.isEmpty)
        XCTAssertEqual(contactRemovals, 0)
        XCTAssertEqual(cleanupCount, 0)
    }

    func testWipeWaitsForRemovalResumeTailBeforeCompletingDrain() async throws {
        try await assertWipeWaitsForResume(retry: false)
    }

    func testWipeWaitsForRetryResumeTailBeforeCompletingDrain() async throws {
        try await assertWipeWaitsForResume(retry: true)
    }

    private func assertWipeWaitsForResume(retry: Bool) async throws {
        failStep = "revoke"
        let manager = makeManager()
        let confirmation = try await manager.prepareRemoval(action: .disconnect)
        var retryConfirmation: PubkyProfileManager.RemoteRemovalConfirmation?
        if retry {
            do { _ = try await manager.confirmRemoval(confirmation); XCTFail("Expected unknown logout") }
            catch TestError.failure("revoke") {}
            retryConfirmation = try await manager.prepareRemoteRemovalRetry(id: confirmation.id)
        }
        let resuming = expectation(description: "Removal resume is still active")
        let barrier = NativeCompletion()
        duringResume = { await barrier.wait { resuming.fulfill() } }
        let removal = Task {
            if let retryConfirmation {
                return try await manager.confirmRemoteRemovalRetry(retryConfirmation)
            }
            return try await manager.confirmRemoval(confirmation)
        }
        await fulfillment(of: [resuming], timeout: 2)
        let wipe = try admission.reserve(kind: .walletWipe, id: UUID())
        defer { admission.release(wipe) }
        let waiting = expectation(description: "Successor wipe starts draining")
        var drained = false
        let successor = Task {
            waiting.fulfill()
            try await admission.drain(before: wipe)
            drained = true
        }
        await fulfillment(of: [waiting], timeout: 2)
        XCTAssertFalse(drained, "Resume and acknowledgement reconciliation remain part of the original operation")
        XCTAssertTrue(manager.isDeletingProfile)
        await barrier.finish()
        do { _ = try await removal.value; XCTFail("Expected original unknown result") }
        catch TestError.failure("revoke") {}
        try await successor.value
        XCTAssertTrue(drained)
        XCTAssertFalse(manager.canRetryRemoteRemoval(id: confirmation.id))
    }

    func testCapturedGrantRetirementDuringCleanupStopsFollowingStages() async throws {
        for action in [PubkyProfileManager.RemovalAction.disconnect, .deleteProfile] {
            steps = []
            cleanupCount = 0
            let manager = makeManager()
            let confirmation = try await manager.prepareRemoval(action: action, contacts: contacts())
            duringPrivateWithdrawal = { [self] in try XCTUnwrap(revocations.last).handle().revoke() }
            do { _ = try await manager.confirmRemoval(confirmation); XCTFail("Original grant admission ended during withdrawal") }
            catch ProfileRemovalStore.StoreError.changed {}
            XCTAssertEqual(steps, ["private"])
            XCTAssertTrue(deleted.isEmpty)
            XCTAssertEqual(contactRemovals, 0)
            XCTAssertEqual(cleanupCount, 0)
            XCTAssertEqual(appSyncCount, 0)
            XCTAssertFalse(manager.canRetryRemoteRemoval(id: confirmation.id))
            _ = try await manager.finishPendingRemoval(id: confirmation.id)
        }
    }

    func testUnknownRetryNeedsAnotherConfirmationAndDrainsBeforeOfferingIt() async throws {
        failStep = "public"
        let manager = makeManager()
        let initial = try await manager.prepareRemoval(action: .disconnect)
        do { _ = try await manager.confirmRemoval(initial); XCTFail("Expected public cleanup failure") }
        catch TestError.failure("public") {}
        let retry = try await manager.prepareRemoteRemovalRetry(id: initial.id)
        failStep = nil
        let entered = expectation(description: "Retry attempt entered")
        let barrier = NativeCompletion()
        duringRevocation = {
            await barrier.wait { entered.fulfill() }
            throw TestError.failure("unknown")
        }
        let operation = Task { try await manager.confirmRemoteRemovalRetry(retry) }
        await fulfillment(of: [entered], timeout: 2)
        XCTAssertFalse(manager.canRetryRemoteRemoval(id: initial.id))
        do { _ = try await manager.confirmRemoteRemovalRetry(retry); XCTFail("Duplicate tap started an overlapping attempt") }
        catch PubkyProfileManager.RemovalError.confirmationRequired {}
        do { _ = try await manager.finishPendingRemoval(id: initial.id); XCTFail("Local cleanup overtook the native tail") }
        catch PubkyProfileManager.RemovalError.confirmationChanged {}
        XCTAssertEqual(steps, ["private", "public", "public", "revoke"])
        await barrier.finish()
        do { _ = try await operation.value; XCTFail("Expected unknown retry result") }
        catch TestError.failure("unknown") {}
        XCTAssertTrue(manager.canRetryRemoteRemoval(id: initial.id))
        do { _ = try await manager.confirmRemoteRemovalRetry(retry); XCTFail("Consumed nonce confirmation was reused") }
        catch PubkyProfileManager.RemovalError.confirmationRequired {}
        let next = try await manager.prepareRemoteRemovalRetry(id: initial.id)
        XCTAssertNotEqual(next.id, retry.id)
        duringRevocation = nil
        _ = try await manager.confirmRemoteRemovalRetry(next)
        XCTAssertEqual(steps, ["private", "public", "public", "revoke", "revoke", "credentials"])
        XCTAssertEqual(appSyncCount, 1)
        XCTAssertEqual(revocations.count, 1)
    }

    func testFailedRetryValidationCannotReviveAfterTheOriginalValuesReturn() async throws {
        for confirmationOpen in [false, true] {
            steps = []
            failStep = "revoke"
            let manager = makeManager()
            let initial = try await manager.prepareRemoval(action: .disconnect)
            do { _ = try await manager.confirmRemoval(initial); XCTFail("Expected unknown logout") }
            catch TestError.failure("revoke") {}
            var retry: PubkyProfileManager.RemoteRemovalConfirmation?
            if confirmationOpen {
                retry = try await manager.prepareRemoteRemovalRetry(id: initial.id)
            }
            duringRevocationValidation = { throw TestError.failure("changed-credentials") }
            do {
                if let retry {
                    _ = try await manager.confirmRemoteRemovalRetry(retry)
                } else {
                    _ = try await manager.prepareRemoteRemovalRetry(id: initial.id)
                }
                XCTFail("Changed binding must refuse retry")
            } catch TestError.failure("changed-credentials") {}
            duringRevocationValidation = nil
            XCTAssertFalse(manager.canRetryRemoteRemoval(id: initial.id))
            XCTAssertTrue(try XCTUnwrap(revocations.last).revoked)
            XCTAssertEqual(try store.pending()?.id, initial.id)
            do { _ = try await manager.prepareRemoteRemovalRetry(id: initial.id); XCTFail("Restored values cannot revive the same removal") }
            catch PubkyProfileManager.RemovalError.confirmationChanged {}
            XCTAssertEqual(steps, ["private", "public", "revoke"])
            _ = try await manager.finishPendingRemoval(id: initial.id)
            XCTAssertEqual(steps, ["private", "public", "revoke", "credentials"])
        }
    }

    func testExecutionBindingFailureRetiresRetryBeforeAnotherPreparation() async throws {
        for retrying in [false, true] {
            steps = []
            watermark = 42
            failStep = retrying ? "revoke" : nil
            duringRevocation = nil
            duringRevocationValidation = nil
            let manager = makeManager()
            let initial = try await manager.prepareRemoval(action: .disconnect)
            var retry: PubkyProfileManager.RemoteRemovalConfirmation?
            if retrying {
                do { _ = try await manager.confirmRemoval(initial); XCTFail("Expected unknown logout") }
                catch TestError.failure("revoke") {}
                retry = try await manager.prepareRemoteRemovalRetry(id: initial.id)
            }
            failStep = nil
            duringRevocation = { [self] in
                duringRevocationValidation = { throw TestError.failure("changed-credentials") }
                throw TestError.failure("execution-binding")
            }
            do {
                if let retry {
                    _ = try await manager.confirmRemoteRemovalRetry(retry)
                } else {
                    _ = try await manager.confirmRemoval(initial)
                }
                XCTFail("Execution must reject the changed binding")
            } catch TestError.failure("execution-binding") {}
            XCTAssertFalse(manager.canRetryRemoteRemoval(id: initial.id))
            XCTAssertTrue(try XCTUnwrap(revocations.last).revoked)
            duringRevocationValidation = nil
            XCTAssertFalse(manager.canRetryRemoteRemoval(id: initial.id), "Restored values cannot revive the ended intent")
            XCTAssertEqual(try store.pending()?.id, initial.id)
            XCTAssertEqual(watermark, 42)
            XCTAssertEqual(steps, retrying ? ["private", "public", "revoke", "revoke"] : ["private", "public", "revoke"])
            duringRevocation = nil
            _ = try await manager.finishPendingRemoval(id: initial.id)
            XCTAssertEqual(steps.last, "credentials")
            XCTAssertEqual(watermark, 0)
            XCTAssertNil(try store.pending())
        }
    }

    func testAcknowledgementAfterFailedResponsePermitsOnlyLocalCompletion() async throws {
        let manager = makeManager()
        duringRevocation = { [self] in
            revocations.last?.acknowledge()
            throw TestError.failure("lost-response")
        }
        let initial = try await manager.prepareRemoval(action: .disconnect)
        do { _ = try await manager.confirmRemoval(initial); XCTFail("Response failed") }
        catch TestError.failure("lost-response") {}
        XCTAssertFalse(manager.canRetryRemoteRemoval(id: initial.id))
        XCTAssertTrue(try XCTUnwrap(revocations.last).revoked)
        do { _ = try await manager.prepareRemoteRemovalRetry(id: initial.id); XCTFail("Known logout cannot be retried") }
        catch PubkyProfileManager.RemovalError.confirmationChanged {}
        _ = try await manager.finishPendingRemoval(id: initial.id)
        XCTAssertEqual(steps, ["private", "public", "revoke", "credentials"])
    }

    func testUnknownLogoutCannotRestoreRetryFromPersistentRecordOrReplacementOwner() async throws {
        failStep = "revoke"
        let manager = makeManager()
        let initial = try await manager.prepareRemoval(action: .disconnect)
        do { _ = try await manager.confirmRemoval(initial); XCTFail("Expected unknown logout") }
        catch TestError.failure("revoke") {}
        let restarted = makeManager()
        XCTAssertFalse(restarted.canRetryRemoteRemoval(id: initial.id))
        do { _ = try await restarted.prepareRemoteRemovalRetry(id: initial.id); XCTFail("Record cannot recreate remote authority") }
        catch PubkyProfileManager.RemovalError.confirmationChanged {}
        let retry = try await manager.prepareRemoteRemovalRetry(id: initial.id)
        manager.publicKey = "replacement"
        XCTAssertFalse(manager.canRetryRemoteRemoval(id: initial.id))
        do { _ = try await manager.confirmRemoteRemovalRetry(retry); XCTFail("Old owner cannot act on replacement access") }
        catch PubkyProfileManager.RemovalError.confirmationRequired {}
        XCTAssertEqual(steps, ["private", "public", "revoke"])
        XCTAssertEqual(cleanupCount, 0)
        failStep = nil
        _ = try await manager.finishPendingRemoval(id: initial.id)
    }

    func testWipeAfterUnknownLogoutRetiresIdleIntentWithoutWaitingForAnotherConfirmation() async throws {
        failStep = "revoke"
        let manager = makeManager()
        let initial = try await manager.prepareRemoval(action: .disconnect)
        do { _ = try await manager.confirmRemoval(initial); XCTFail("Expected unknown logout") }
        catch TestError.failure("revoke") {}
        let retry = try await manager.prepareRemoteRemovalRetry(id: initial.id)
        let wipe = try admission.reserve(kind: .walletWipe, id: UUID())
        defer { admission.release(wipe) }
        try await admission.drain(before: wipe)
        XCTAssertTrue(try XCTUnwrap(revocations.last).revoked)
        XCTAssertFalse(manager.canRetryRemoteRemoval(id: initial.id))
        admission.revoke(wipe)
        do { _ = try await manager.confirmRemoteRemovalRetry(retry); XCTFail("Cancelled successor wipe cannot revive logout") }
        catch PubkyProfileManager.RemovalError.confirmationRequired {}
        XCTAssertEqual(steps, ["private", "public", "revoke"])
    }

    func testCancelledRevocationCannotEnterLocalFinalization() async throws {
        let started = expectation(description: "Original grant revocation entered")
        let barrier = NativeCompletion()
        duringRevocation = { await barrier.wait { started.fulfill() } }
        let manager = makeManager()
        let confirmation = try await manager.prepareRemoval(action: .disconnect)
        let operation = Task { try await manager.confirmRemoval(confirmation) }
        await fulfillment(of: [started], timeout: 2)
        operation.cancel()
        XCTAssertEqual(cleanupCount, 0)
        await barrier.finish()
        do { _ = try await operation.value; XCTFail("Cancellation must retain recovery") }
        catch is CancellationError {}
        XCTAssertEqual(steps, ["private", "public", "revoke"])
        XCTAssertEqual(watermark, 42)
        XCTAssertEqual(try store.pending()?.id, confirmation.id)
    }

    func testReadOnlySignOutDoesNotRequireRemoteAccess() async throws {
        let manager = makeManager()
        manager.publicKey = nil
        manager.authState = .idle
        let confirmation = try await manager.prepareRemoval(action: .disconnect)
        _ = try await manager.confirmRemoval(confirmation)
        XCTAssertEqual(steps, ["credentials"])
    }

    func testUncertain404LikeErrorNeverBecomesSuccess() async throws {
        let failure = NSError(domain: "SessionEndpoint", code: 404, userInfo: [NSLocalizedDescriptionKey: "Missing session"])
        let manager = makeManager(delete: { _, _ in throw failure })
        let confirmation = try await manager.prepareRemoval(action: .deleteProfile, contacts: contacts())
        do { _ = try await manager.confirmRemoval(confirmation); XCTFail("Missing session is not acknowledged profile deletion") }
        catch { XCTAssertEqual((error as NSError).domain, failure.domain) }
        XCTAssertEqual(watermark, 42)
        XCTAssertEqual(manager.publicKey, owner)
        XCTAssertNotNil(try store.pending())
    }

    func testCancelledAdmittedNativeWriteDrainsBeforeReleasingOwnership() async throws {
        let started = expectation(description: "Native write entered")
        let barrier = NativeCompletion()
        let manager = makeManager(delete: { _, _ in await barrier.wait { started.fulfill() } })
        let confirmation = try await manager.prepareRemoval(action: .deleteProfile, contacts: contacts())
        let operation = Task { try await manager.confirmRemoval(confirmation) }
        await fulfillment(of: [started], timeout: 2)
        operation.cancel()
        XCTAssertTrue(manager.isDeletingProfile)
        XCTAssertNil(manager.currentSession)
        XCTAssertThrowsError(try admission.snapshot())
        await barrier.finish()
        do { _ = try await operation.value; XCTFail("Cancellation cannot enter local finalization") }
        catch is CancellationError {}
        XCTAssertEqual(cleanupCount, 0)
        XCTAssertFalse(manager.isDeletingProfile)
        XCTAssertEqual(try store.pending()?.id, confirmation.id)
    }

    private enum TestError: Error { case failure(String), conflict }
    func testDisconnectOfAnUnrestoredProfileSurvivesABackgroundRestoreRetry() async throws {
        let manager = makeManager()
        manager.publicKey = nil
        manager.authState = .idle
        await manager.restoreSessionIfNeeded(hasStoredIdentity: { true }) { .restorationDeferred }
        let screenOwner = manager.removalPresentationOwner
        let confirmation = try await manager.prepareRemoval(action: .disconnect, expectedOwner: screenOwner)

        // The retry loop runs every few seconds while the homeserver is unreachable, also under the open alert.
        await manager.restoreSessionIfNeeded(hasStoredIdentity: { true }) { .restorationDeferred }
        XCTAssertTrue(manager.ownsRemovalPresentation(screenOwner), "A failed retry changes neither the session nor its owner")

        do { _ = try await manager.confirmRemoval(confirmation) }
        catch { XCTFail("Disconnect of the same unrestored profile was refused: \(error)") }
        XCTAssertEqual(cleanupCount, 1, "The unrestored session is forgotten on this device")
        XCTAssertNil(try store.pending())
    }

    func testDisconnectOfAnUnrestoredProfileWaitsForARunningRestore() async throws {
        let manager = makeManager()
        manager.publicKey = nil
        manager.authState = .idle
        let screenOwner = manager.removalPresentationOwner
        let started = expectation(description: "Background restore started")
        let barrier = NativeCompletion()
        let restore = Task {
            await manager.restoreSessionIfNeeded(hasStoredIdentity: { true }) {
                await barrier.wait { started.fulfill() }
                return .restorationDeferred
            }
        }
        await fulfillment(of: [started], timeout: 2)
        let disconnect = Task {
            let confirmation = try await manager.prepareRemoval(action: .disconnect, expectedOwner: screenOwner)
            _ = try await manager.confirmRemoval(confirmation)
        }
        await Task.yield()
        await barrier.finish()
        await restore.value
        do { try await disconnect.value }
        catch { XCTFail("Disconnect during a background restore was refused: \(error)") }
        XCTAssertEqual(cleanupCount, 1)
        XCTAssertNil(try store.pending())
    }

    func testDisconnectOfAnUnrestoredProfileSurvivesAFailedRestoreRetry() async throws {
        let manager = makeManager()
        manager.publicKey = nil
        manager.authState = .idle
        await manager.restoreSessionIfNeeded(hasStoredIdentity: { true }) { .restorationDeferred }
        let screenOwner = manager.removalPresentationOwner
        let confirmation = try await manager.prepareRemoval(action: .disconnect, expectedOwner: screenOwner)

        await manager.restoreSessionIfNeeded(hasStoredIdentity: { true }) { .restorationFailed }
        XCTAssertTrue(manager.ownsRemovalPresentation(screenOwner), "A failed retry changes neither the session nor its owner")

        do { _ = try await manager.confirmRemoval(confirmation) }
        catch { XCTFail("Disconnect after a failed restore retry was refused: \(error)") }
        XCTAssertEqual(cleanupCount, 1)
        XCTAssertNil(try store.pending())
    }

    func testDisconnectConfirmationWaitsForARestoreStartedUnderTheAlert() async throws {
        let manager = makeManager()
        manager.publicKey = nil
        manager.authState = .idle
        await manager.restoreSessionIfNeeded(hasStoredIdentity: { true }) { .restorationDeferred }
        let confirmation = try await manager.prepareRemoval(action: .disconnect, expectedOwner: manager.removalPresentationOwner)
        let started = expectation(description: "Background restore started")
        let barrier = NativeCompletion()
        let restore = Task {
            await manager.restoreSessionIfNeeded(hasStoredIdentity: { true }) {
                await barrier.wait { started.fulfill() }
                return .restorationDeferred
            }
        }
        await fulfillment(of: [started], timeout: 2)
        let confirm = Task { _ = try await manager.confirmRemoval(confirmation) }
        await Task.yield()
        XCTAssertEqual(cleanupCount, 0, "Confirmation waits for the running restore")
        await barrier.finish()
        await restore.value
        do { try await confirm.value }
        catch { XCTFail("Disconnect confirmed during a background restore was refused: \(error)") }
        XCTAssertEqual(cleanupCount, 1)
    }

    func testUnreadableCleanupRecordNamesItsRecovery() {
        XCTAssertEqual(ProfileRemovalStore.StoreError.unavailable.localizedDescription, t("profile__recovery_unavailable"))
    }

    func testContactsLoadRefusedByPendingCleanupNamesTheCleanup() async throws {
        try store.begin(id: UUID())
        let store = try XCTUnwrap(store)
        let contactsManager = ContactsManager()
        do {
            try await contactsManager.loadContacts(
                for: owner,
                fetchContactRecords: { try store.requireNoPending(); return [] },
                fetchRemoteProfile: { _ in nil }
            )
            XCTFail("A pending cleanup must refuse the load")
        } catch {
            XCTAssertEqual(error.localizedDescription, t("profile__recovery_pending"), "This text is the toast on the contacts list")
        }
        XCTAssertEqual(contactsManager.loadErrorMessage, t("profile__recovery_pending"))
    }

    private actor NativeCompletion {
        var continuation: CheckedContinuation<Void, Never>?
        func wait(started: @Sendable () -> Void) async {
            await withCheckedContinuation { continuation = $0; started() }
        }

        func finish() {
            continuation?.resume(); continuation = nil
        }
    }
}
