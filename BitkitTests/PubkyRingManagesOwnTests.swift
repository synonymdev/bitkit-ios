@testable import Bitkit
import enum BitkitCore.PubkyError
import struct BitkitCore.PubkyGrantSession
import os
import Paykit
import Security
import XCTest

/// A pubky made in Bitkit that the Pubky Ring on this phone manages: Bitkit goes to Ring for what needs the signer, and the pubky
/// stays one made in Bitkit.
final class PubkyRingManagesOwnTests: XCTestCase {
    private static let secretKeyHex = String(repeating: "01", count: 32)

    private var pubky = ""
    private var bare: String {
        String(pubky.dropFirst("pubky".count))
    }

    private var savedReference: (sourceApp: String, pubky: String)?
    private var savedIsInstalled: (@MainActor () -> Bool)?

    override func setUpWithError() throws {
        try super.setUpWithError()
        pubky = try PubkyProfileManager.publicKeyFromSecretKey(Self.secretKeyHex)
        savedReference = AdoptedPubkyReference.current
        AdoptedPubkyReference.current = nil
        try isolateKeychain(
            .pubkySecretKey, .paykitEnrollment, .paykitRingNote, .paykitSession, .paykitWalletBackup, .paykitDeletedProfileBackups
        )
        // What a new or dropped marker moves and keeps.
        try isolatePaykitStorage()
        snapshotAppDefaultsDomain()
        try Keychain.upsert(key: .pubkySecretKey, data: Data(Self.secretKeyHex.utf8))
        SharedRingEntry.removeAll()
        removeRingRecord()
        PaykitRingNote.remove()
        MainActor.assumeIsolated {
            savedIsInstalled = PaykitRingLink.isInstalled
            PaykitRingLink.isInstalled = { true }
        }
    }

    override func tearDownWithError() throws {
        MainActor.assumeIsolated {
            if let savedIsInstalled {
                PaykitRingLink.isInstalled = savedIsInstalled
            }
        }
        removeRingRecord()
        SharedRingEntry.removeAll()
        AdoptedPubkyReference.current = savedReference
        try super.tearDownWithError()
    }

    // MARK: The one question

    @MainActor
    func testRingManagesAPubkyMadeInBitkitOnlyWithBothTheNoteAndRingsOwnRecord() throws {
        XCTAssertFalse(PubkyProfileManager.isManagedByRing(publicKey: pubky))
        try saveMarker(isSignedElsewhere: true)
        // Another phone's Bitkit signs, and Ring here only refers to Bitkit's pubky, so it shares no record of its own.
        XCTAssertFalse(PubkyProfileManager.isManagedByRing(publicKey: pubky), "The note alone")
        try addRingRecord()
        XCTAssertTrue(PubkyProfileManager.isManagedByRing(publicKey: pubky))
        XCTAssertTrue(PubkyProfileManager.isManagedByRing(publicKey: bare))

        // Paykit answers that this phone signs again.
        try KeychainPaykitEnrollmentStateStore().noteSigner(isElsewhere: false)
        XCTAssertFalse(PubkyProfileManager.isManagedByRing(publicKey: pubky), "Ring's record alone")
    }

    @MainActor
    func testRingManagesNoOtherIdentitysNorOneWithoutItsKey() throws {
        try addRingRecord()
        try saveMarker(identity: "pubky" + String(repeating: "y", count: 52), isSignedElsewhere: true)
        XCTAssertFalse(PubkyProfileManager.isManagedByRing(publicKey: pubky))
        try saveMarker(isSignedElsewhere: true)
        try Keychain.delete(key: .pubkySecretKey)
        XCTAssertFalse(PubkyProfileManager.isManagedByRing(publicKey: pubky))
    }

    @MainActor
    func testAShopAsksRingForAPubkyMadeInBitkitThatRingManages() throws {
        let shops = PaykitRingShopApproval()
        try saveMarker(isSignedElsewhere: true)
        XCTAssertFalse(shops.isLinked(pubky))
        try addRingRecord()
        XCTAssertTrue(shops.isLinked(pubky))
        XCTAssertNil(AdoptedPubkyReference.current)
    }

    @MainActor
    func testALostAccountIsStartedInRingOnlyWhileRingManagesThePubky() throws {
        try saveMarker(isSignedElsewhere: true)
        XCTAssertEqual(PaykitWalletService.state(of: nil), .lost(nil))
        try addRingRecord()
        XCTAssertEqual(PaykitWalletService.state(of: nil), .inRing(nil))
    }

    func testRingsApprovalMayTakeTheWalletOfAPubkyMadeInBitkitOnlyWhileRingManagesIt() throws {
        try saveMarker(isSignedElsewhere: true)
        XCTAssertFalse(try PaykitRingWallet.mayTakeWallet(for: pubky))
        try addRingRecord()
        XCTAssertTrue(try PaykitRingWallet.mayTakeWallet(for: pubky))
    }

    /// A no would end the sign-in Ring approved.
    func testWhetherRingMayTakeTheWalletIsNotSaidWhileTheNoteCannotBeRead() throws {
        struct Locked: Error {}
        try addRingRecord()
        PaykitRingNote.update(pubky) { $0.isSignedElsewhere = true }
        XCTAssertTrue(try PaykitRingWallet.mayTakeWallet(for: pubky))

        try PaykitRingNote.$stored.withValue({ throw Locked() }) {
            XCTAssertThrowsError(try PaykitRingWallet.mayTakeWallet(for: pubky))
        }
    }

    // MARK: Authorized Apps

    @MainActor
    func testAuthorizedAppsOffersRingOnlyWhileTheRingOnThisPhoneManagesThePubky() throws {
        func offers(_ error: Error) -> Bool {
            AuthorizedAppsView.Content(error).offersRing()
        }
        try saveMarker(isSignedElsewhere: true)
        XCTAssertFalse(offers(WalletError.NotSigner), "Ring is absent, or only refers to the pubky")
        try addRingRecord()
        XCTAssertTrue(offers(WalletError.NotSigner))
        for error: Error in [WalletError.Closed, WalletError.UpdateRequired, PaykitAppApprovalError.walletUnavailable] {
            XCTAssertFalse(offers(error), "\(error)")
        }

        AdoptedPubkyReference.current = (SharedPubkyKeychain.ringSourceApp, pubky)
        try Keychain.delete(key: .paykitEnrollment)
        removeRingRecord()
        XCTAssertTrue(offers(WalletError.NotSigner), "Linked from Ring")
    }

    // MARK: Sharing

    func testAPubkyMadeInBitkitSharesItsSignerIdOnlyWhileBitkitSigns() async throws {
        let signerIds = PaykitSignerIdStore(load: { Data([0xAB]) }, save: { _ in })
        let attempt = PaykitOpenAttempt()
        func open(failure: Error? = nil) async -> String? {
            _ = try? await PaykitWalletService.sharingSignerId(signerIds, attempt: attempt, adopted: nil, identity: pubky) {
                if let failure {
                    throw failure
                }
                return "wallet"
            }
            return SharedRingEntry.signerId.shared(for: pubky)
        }
        try saveMarker(isSignedElsewhere: false)

        let signing = await open()
        XCTAssertEqual(signing, "ab")
        let refused = await open(failure: WalletError.NotSigner)
        XCTAssertNil(refused)

        _ = await open()
        try PaykitWalletService.noteSigner(isElsewhere: true, of: pubky, attempt: attempt)
        XCTAssertNil(SharedRingEntry.signerId.shared(for: pubky), "Taken back once noted")
        let openedWithoutSigning = await open()
        XCTAssertNil(openedWithoutSigning)

        try PaykitWalletService.noteSigner(isElsewhere: false, of: pubky, attempt: attempt)
        let signingAgain = await open()
        XCTAssertEqual(signingAgain, "ab")
    }

    func testAPubkyMadeInBitkitSharesItsApp() {
        let appId = Data([0xCD])
        PaykitWalletService.shareApp(appId, attempt: PaykitOpenAttempt(), adopted: nil, identity: pubky)
        XCTAssertEqual(SharedRingEntry.app.shared(for: pubky), "cd:\(PubkySessionService.clientID)")
    }

    // MARK: Approved while linked

    /// As linked and then unlinked: Ring approved the app, its session has ended, and nothing says who signs.
    private func saveApprovedWhileLinked() throws {
        var marker = try PaykitEnrollmentState.fresh(identity: pubky, scopes: PaykitSdkEnrollmentSteps.scopes.recordKey)
        marker.appId = Data([4])
        marker.ringSessionEnded = true
        try KeychainPaykitEnrollmentStateStore().save(marker)
    }

    /// A service whose sign-ups and sign-ins only note what the marker says as they are made, and fail.
    private func offline(
        _ saidAtCall: OSAllocatedUnfairLock<[Bool]>, readSecretKey: (@Sendable () throws -> String?)? = nil,
        enrollmentStore: PaykitEnrollmentStateStore? = nil
    ) -> PubkySessionService {
        struct Offline: Error {}
        let call: @Sendable () throws -> PubkyGrantSession = {
            let isSignedElsewhere = try KeychainPaykitEnrollmentStateStore().load()?.isSignedElsewhere == true
            saidAtCall.withLock { $0.append(isSignedElsewhere) }
            throw Offline()
        }
        var backend = PubkySessionService.Backend.stub(signIn: { _ in try call() }, signUp: { _, _, _ in try call() })
        if let readSecretKey {
            backend.readSecretKey = readSecretKey
        }
        if let enrollmentStore {
            backend.enrollmentStore = { enrollmentStore }
        }
        return PubkySessionService(backend: backend)
    }

    private func everyWayIn(_ service: PubkySessionService) -> [(String, () async throws -> Void)] {
        [
            ("sign-in", { _ = try await service.signIn(secretKeyHex: Self.secretKeyHex) }),
            ("sign-up", { _ = try await service.signUp(secretKeyHex: Self.secretKeyHex, homeserverPublicKey: "", signupCode: nil) }),
            ("registration", {
                _ = try await service.registerIdentity(secretKeyHex: Self.secretKeyHex, homeserverPublicKey: "", signupCode: nil)
            }),
        ]
    }

    func testEveryWayInWithTheOwnKeyFirstKeepsThatRingSignsForWhatItApproved() async throws {
        let saidAtCall = OSAllocatedUnfairLock(initialState: [Bool]())
        for (way, signIn) in everyWayIn(offline(saidAtCall)) {
            try Keychain.delete(key: .pubkySecretKey)
            try saveApprovedWhileLinked()
            saidAtCall.withLock { $0 = [] }

            _ = try? await signIn()

            XCTAssertEqual(saidAtCall.withLock { $0 }, [true], way)
        }
    }

    func testAnAnswerThatThisPhoneSignsStandsWhileBitkitHoldsTheKey() async throws {
        let saidAtCall = OSAllocatedUnfairLock(initialState: [Bool]())
        try saveApprovedWhileLinked()

        _ = try? await offline(saidAtCall).signIn(secretKeyHex: Self.secretKeyHex)

        XCTAssertEqual(saidAtCall.withLock { $0 }, [false])
    }

    func testNoWayInWithTheOwnKeyWhileWhatRingApprovedCantBeRead() async throws {
        struct Unreadable: PaykitEnrollmentStateStore {
            func load() throws -> PaykitEnrollmentState? {
                throw Bitkit.KeychainError.failedToLoad
            }

            func save(_: PaykitEnrollmentState) throws {}
        }
        try Keychain.delete(key: .pubkySecretKey)
        let saidAtCall = OSAllocatedUnfairLock(initialState: [Bool]())
        for (way, signIn) in everyWayIn(offline(saidAtCall, enrollmentStore: Unreadable())) {
            do {
                try await signIn()
                XCTFail(way)
            } catch {
                XCTAssertEqual(error as? Bitkit.KeychainError, .failedToLoad, way)
            }
        }
        XCTAssertEqual(saidAtCall.withLock { $0 }, [])
    }

    /// A sign-out that was cut off after it deleted the key leaves the refusal behind, and nothing but Ring would sign in.
    func testASignedOutPhoneDropsTheRefusalItStillHasOfThatPubky() async throws {
        try saveMarker(isSignedElsewhere: true)
        try addRingRecord()
        try PaykitSessionRefusal.note(of: pubky)
        try Keychain.delete(key: .pubkySecretKey)
        let saidAtCall = OSAllocatedUnfairLock(initialState: [Bool]())

        _ = try? await offline(saidAtCall).signIn(secretKeyHex: Self.secretKeyHex)

        XCTAssertEqual(saidAtCall.withLock { $0 }.count, 1)
        XCTAssertFalse(PaykitSessionRefusal.isNoted(for: pubky))
    }

    func testARefusalStaysWhereTheKeyCantBeReadAndAnothersStaysAlways() async throws {
        try saveMarker(isSignedElsewhere: true)
        try addRingRecord()
        try PaykitSessionRefusal.note(of: pubky)
        try Keychain.delete(key: .pubkySecretKey)
        let saidAtCall = OSAllocatedUnfairLock(initialState: [Bool]())

        do {
            _ = try await offline(saidAtCall, readSecretKey: { throw Bitkit.KeychainError.failedToLoad })
                .signIn(secretKeyHex: Self.secretKeyHex)
            XCTFail("The key can't be read")
        } catch {
            XCTAssertEqual(error as? Bitkit.KeychainError, .failedToLoad)
        }

        XCTAssertEqual(saidAtCall.withLock { $0 }, [])
        XCTAssertTrue(PaykitSessionRefusal.isNoted(for: pubky))

        let other = "pubky" + String(repeating: "y", count: 52)
        PaykitRingNote.update(other) { $0.isSessionRefused = true }
        try saveMarker(identity: other, isSignedElsewhere: true)

        _ = try? await offline(saidAtCall).signIn(secretKeyHex: Self.secretKeyHex)

        XCTAssertEqual(PaykitRingNote.load()?.pubky, other)
        XCTAssertEqual(PaykitRingNote.load()?.isSessionRefused, true)
    }

    // MARK: An app removed while linked

    private func saveRemovedWhileLinked() throws {
        var marker = try PaykitEnrollmentState.fresh(identity: pubky, scopes: PaykitSdkEnrollmentSteps.scopes.recordKey)
        marker.appId = Data([4])
        marker.removedAppId = Data([4])
        marker.ringSessionEnded = true
        marker.isSignedElsewhere = true
        try KeychainPaykitEnrollmentStateStore().save(marker)
    }

    func testAPubkyMadeInBitkitDoesNotLoadTheAppRemovedWhileItWasLinked() throws {
        try saveRemovedWhileLinked()

        try PaykitWalletService.replaceRemovedApp(of: pubky)

        let marker = try XCTUnwrap(KeychainPaykitEnrollmentStateStore().load())
        XCTAssertNil(marker.appId)
        XCTAssertEqual(marker.removedAppId, Data([4]))
        XCTAssertEqual(marker.isSignedElsewhere, true)
    }

    @MainActor
    func testARemovedAppLeavesThePubkyWaitingForRing() throws {
        try addRingRecord()
        try saveRemovedWhileLinked()

        XCTAssertTrue(PubkyProfileManager.needsRingApproval(publicKey: pubky))
    }

    // MARK: A refused session

    /// What the homeserver was asked, with the stored session "old".
    private final class Homeserver: @unchecked Sendable {
        var signIns = 0
        var revoked: [String] = []
        var importAnswer = PubkyError.Identity(reason: "restore Pubky grant session (HTTP 401)")
        var signInFailure: PubkyError?
        var revokeFailure: PubkyError?
        /// The sessions that still stand.
        var standing: Set<String> = []
        var walletStarts = 0
        var capabilities = ""
        /// Each session that isn't revoked, with its capabilities where they aren't `capabilities`.
        var grants: [String: String] = [:]
        var onRevoke: @Sendable () async -> Void = {}
        /// Of the sessions asked about, where it isn't this pubky.
        var otherPubky: String?
    }

    private func service(
        _ server: Homeserver, ringPubkys: (@Sendable () throws -> [String])? = nil, readSecretKey: (@Sendable () throws -> String?)? = nil
    ) -> PubkySessionService {
        let publicKey = bare
        var backend = PubkySessionService.Backend.stub(
            importSession: { secret, _ in
                guard server.standing.contains(secret) else { throw server.importAnswer }
                return PubkyGrantSession(
                    sessionSecret: secret, publicKey: server.otherPubky ?? publicKey, clientId: "",
                    capabilities: server.grants[secret] ?? server.capabilities
                )
            },
            signIn: { _ in
                if let failure = server.signInFailure {
                    throw failure
                }
                server.signIns += 1
                let secret = server.signIns == 1 ? "new" : "new \(server.signIns)"
                server.grants[secret] = server.capabilities
                return PubkyGrantSession(sessionSecret: secret, publicKey: publicKey, clientId: "", capabilities: server.capabilities)
            },
            revoke: {
                if let failure = server.revokeFailure {
                    throw failure
                }
                server.revoked.append($0)
                server.grants[$0] = nil
                await server.onRevoke()
            },
            startPaykitWallet: { server.walletStarts += 1 }
        )
        if let ringPubkys {
            backend.ringPubkys = ringPubkys
        }
        if let readSecretKey {
            backend.readSecretKey = readSecretKey
        }
        return PubkySessionService(backend: backend)
    }

    private func storedSession() throws -> String? {
        try Keychain.loadString(key: .paykitSession)
    }

    private func saveRingManaged() throws {
        try saveMarker(isSignedElsewhere: true)
        try addRingRecord()
        try Keychain.upsert(key: .paykitSession, data: Data("old".utf8))
    }

    func testARefusedSessionOfAPubkyRingManagesWaitsForRing() async throws {
        try saveRingManaged()
        let server = Homeserver()

        let first = try await service(server).restorePersistedSession()
        XCTAssertEqual(first, .awaitingRing(publicKey: pubky))
        XCTAssertEqual(server.revoked, ["old"])
        XCTAssertNil(try storedSession())
        // And after the next start, without a stored session.
        let next = service(server)
        // A new process has no answer of Paykit's in memory.
        PaykitRingNote.remove()
        let second = try await next.restorePersistedSession()
        XCTAssertEqual(second, .awaitingRing(publicKey: pubky))
        for call in [
            { try await next.ensureDispatchSession(secretKeyHex: Self.secretKeyHex) },
            { _ = try await next.signIn(secretKeyHex: Self.secretKeyHex) },
            { _ = try await next.reauthenticate(expectedIdentity: self.pubky) { Self.secretKeyHex } },
        ] {
            do {
                try await call()
                XCTFail("Only Ring brings a session")
            } catch is PaykitSessionRefusal.Refused {}
        }
        XCTAssertEqual(server.signIns, 0)
        let needsRing = await PubkyProfileManager.needsRingApproval(publicKey: pubky)
        XCTAssertTrue(needsRing)
    }

    func testARefusalKeepsAnAnswerAboutTheSignerThatWasOnlyInMemory() async throws {
        try saveRingManaged()
        try saveMarker(isSignedElsewhere: false)
        PaykitRingNote.update(pubky) { $0.isSignedElsewhere = true }
        let server = Homeserver()
        _ = try await service(server).restorePersistedSession()
        PaykitRingNote.remove()

        let result = try await service(server).restorePersistedSession()

        XCTAssertEqual(result, .awaitingRing(publicKey: pubky))
        XCTAssertEqual(server.signIns, 0)
    }

    func testTheTapToManageThePubkyHereSignsInDespiteARefusalAndEndsItsNote() async throws {
        try saveRingManaged()
        try PaykitSessionRefusal.note()
        try Keychain.delete(key: .paykitSession)
        let server = Homeserver()
        server.capabilities = PubkySessionService.dispatchCapabilities
        let sessions = service(server)
        do {
            _ = try await sessions.signIn(secretKeyHex: Self.secretKeyHex)
            XCTFail("Only Ring brings a session")
        } catch is PaykitSessionRefusal.Refused {}

        try await sessions.signInToManage(secretKeyHex: Self.secretKeyHex)

        XCTAssertEqual(server.signIns, 1)
        XCTAssertFalse(PaykitSessionRefusal.isNoted(for: pubky))
        XCTAssertEqual(try storedSession(), "new")
        // A session that serves is kept.
        server.standing = ["new"]
        try await sessions.signInToManage(secretKeyHex: Self.secretKeyHex)
        XCTAssertEqual(server.signIns, 1)
    }

    /// Ring can end the session while Bitkit runs, before anything noted it.
    func testTheTapReplacesASessionThatRingEndedMeanwhile() async throws {
        try saveRingManaged()
        try PaykitSessionRefusal.note()
        try Keychain.delete(key: .paykitSession)
        let server = Homeserver()
        server.capabilities = PubkySessionService.dispatchCapabilities
        let sessions = service(server)
        try await sessions.signInToManage(secretKeyHex: Self.secretKeyHex)
        XCTAssertEqual(server.signIns, 1)

        server.importAnswer = .Transport(reason: "offline")
        try await sessions.signInToManage(secretKeyHex: Self.secretKeyHex)
        XCTAssertEqual(server.signIns, 1, "Without an answer the session is kept")

        server.importAnswer = .Identity(reason: "restore Pubky grant session (HTTP 401)")
        try await sessions.signInToManage(secretKeyHex: Self.secretKeyHex)

        XCTAssertEqual(server.signIns, 2)
        XCTAssertEqual(server.revoked.last, "new", "As every grant a new one replaced")
        XCTAssertFalse(PaykitSessionRefusal.isNoted(for: pubky))
        XCTAssertEqual(try storedSession(), "new 2")
    }

    /// After a start without a connection the session is only stored.
    func testTheTapAsksAboutAStoredSessionThatNoStartRestored() async throws {
        let full = PubkySessionService.dispatchCapabilities
        let sessionsOf: [(answer: String, grant: String?, isReplaced: Bool)] = [
            ("serves", full, false), ("offline", full, false), ("is another pubky's", full, false),
            ("ended", nil, true), ("lacks the Dispatch paths", PubkySessionService.restoreCapabilities, true),
        ]
        for (answer, grant, isReplaced) in sessionsOf {
            try saveRingManaged()
            let server = Homeserver()
            server.capabilities = full
            server.grants["old"] = grant
            if answer == "offline" {
                server.importAnswer = .Transport(reason: "offline")
            } else if grant != nil {
                server.standing = ["old"]
            }
            let isOther = answer == "is another pubky's"
            server.otherPubky = try isOther ? PubkyProfileManager.publicKeyFromSecretKey(String(repeating: "02", count: 32)) : nil
            let sessions = service(server)

            let result = await Task { try await sessions.signInToManage(secretKeyHex: Self.secretKeyHex) }.result

            if isOther || answer == "offline" {
                XCTAssertThrowsError(try result.get(), answer)
            } else {
                XCTAssertNoThrow(try result.get(), answer)
            }
            let kept = isReplaced ? "new" : "old"
            XCTAssertEqual(server.grants, [kept: full], "\(answer): one session is left, with full access")
            XCTAssertEqual(server.signIns, isReplaced ? 1 : 0, answer)
            XCTAssertEqual(server.revoked, isReplaced ? ["old"] : [], answer)
            XCTAssertEqual(try storedSession(), kept, answer)
            let active = await sessions.session?.sessionSecret
            XCTAssertEqual(active, isOther || answer == "offline" ? nil : kept, answer)
            XCTAssertEqual(server.walletStarts, 0, "\(answer): the takeover opens the wallet itself")
        }
    }

    func testTheTapFailsWhileItCannotBeReadWhetherTheSessionWasRefused() async throws {
        struct Locked: Error {}
        try saveRingManaged()
        let server = Homeserver()
        server.capabilities = PubkySessionService.dispatchCapabilities
        server.standing = ["old"]
        let sessions = service(server)
        for isHeld in [false, true] {
            if isHeld {
                try await sessions.signInToManage(secretKeyHex: Self.secretKeyHex)
            }

            let result = await PaykitRingNote.$stored.withValue({ throw Locked() }) {
                await Task { try await sessions.signInToManage(secretKeyHex: Self.secretKeyHex) }.result
            }

            XCTAssertThrowsError(try result.get(), "held: \(isHeld)") { XCTAssertTrue($0 is Locked, "\($0)") }
            let active = await sessions.session?.sessionSecret
            XCTAssertEqual(active, isHeld ? "old" : nil)
        }
        XCTAssertEqual(server.signIns, 0)
        XCTAssertEqual(server.revoked, [])
    }

    func testASignOutWhileTheTapEndsTheStoredSessionFailsTheTap() async throws {
        try saveRingManaged()
        let server = Homeserver()
        server.capabilities = PubkySessionService.dispatchCapabilities
        let sessions = service(server)
        server.onRevoke = { await sessions.invalidatePendingWork() }

        do {
            try await sessions.signInToManage(secretKeyHex: Self.secretKeyHex)
            XCTFail("The sign-out owns the state from there")
        } catch PubkyServiceError.identityChanged {}

        XCTAssertEqual(server.revoked, ["old"])
    }

    /// Without Ring on the phone nothing else asks about the session, so the tap does.
    func testTheTapAsksAboutAHeldSessionAlsoOnceRingIsGone() async throws {
        try saveRingManaged()
        try PaykitSessionRefusal.note()
        try Keychain.delete(key: .paykitSession)
        let server = Homeserver()
        server.capabilities = PubkySessionService.dispatchCapabilities
        let sessions = service(server)
        try await sessions.signInToManage(secretKeyHex: Self.secretKeyHex)
        removeRingRecord()

        server.importAnswer = .Transport(reason: "offline")
        try await sessions.signInToManage(secretKeyHex: Self.secretKeyHex)
        XCTAssertEqual(server.signIns, 1)
        XCTAssertEqual(try storedSession(), "new")

        server.importAnswer = .Identity(reason: "restore Pubky grant session (HTTP 401)")
        try await sessions.signInToManage(secretKeyHex: Self.secretKeyHex)

        XCTAssertEqual(server.signIns, 2)
        XCTAssertEqual(try storedSession(), "new 2")
    }

    func testAReplacementThatFailsRevokesNothing() async throws {
        try saveRingManaged()
        try PaykitSessionRefusal.note()
        try Keychain.delete(key: .paykitSession)
        let server = Homeserver()
        server.capabilities = PubkySessionService.dispatchCapabilities
        let sessions = service(server)
        try await sessions.signInToManage(secretKeyHex: Self.secretKeyHex)
        let revoked = server.revoked
        server.signInFailure = .Transport(reason: "offline")

        do {
            try await sessions.signInToManage(secretKeyHex: Self.secretKeyHex)
            XCTFail("The sign-in failed")
        } catch {}

        XCTAssertEqual(server.revoked, revoked)
        XCTAssertEqual(try storedSession(), "new")
    }

    /// The button is on the screen of a pubky that another installation signs for, so the list has to say that.
    func testAfterANotedRefusalTheAppsShowAsSignedForElsewhere() async throws {
        try saveRingManaged()
        let host = FakeAppHost()
        let approval = host.approval(secretKeyHex: Self.secretKeyHex)

        // A wallet that stays closed because of the refusal, also before anything kept it.
        for isNoted in [false, true] {
            if isNoted {
                try PaykitSessionRefusal.note()
            }
            host.isOpen = false
            host.opensWith = false
            host.openFailure = PaykitSessionRefusal.Refused()
            do {
                _ = try await approval.open()
                XCTFail("expected a failure")
            } catch WalletError.NotSigner {} catch {
                XCTFail("Unexpected error \(error)")
            }
        }

        // One that is open.
        host.isOpen = true
        do {
            _ = try await approval.open()
            XCTFail("expected a failure")
        } catch WalletError.NotSigner {} catch {
            XCTFail("Unexpected error \(error)")
        }
        PaykitSessionRefusal.forget()
        _ = try await approval.open()
    }

    // MARK: A first enrollment that was refused

    /// Ring signs for the pubky before Bitkit ever enrolled it: the enrollment is dropped, and what it told has to stay.
    private func refuseFirstEnrollment() async throws {
        try addRingRecord()
        try Keychain.upsert(key: .paykitSession, data: Data("old".utf8))
        _ = await start(refused: true)
        XCTAssertNil(try KeychainPaykitEnrollmentStateStore().load())
    }

    func testAfterARefusedFirstEnrollmentARestartStillWaitsForRing() async throws {
        try await refuseFirstEnrollment()
        let server = Homeserver()

        for _ in 0 ..< 2 {
            let result = try await service(server).restorePersistedSession()
            XCTAssertEqual(result, .awaitingRing(publicKey: pubky))
        }

        XCTAssertEqual(server.signIns, 0)
        XCTAssertNil(try KeychainPaykitEnrollmentStateStore().load(), "The dropped enrollment stays dropped")
        let needsRing = await PubkyProfileManager.needsRingApproval(publicKey: pubky)
        XCTAssertTrue(needsRing)
    }

    func testRingsApprovalEndsWhatARefusedFirstEnrollmentKept() async throws {
        try await refuseFirstEnrollment()
        let server = Homeserver()
        _ = try await service(server).restorePersistedSession()
        server.standing = ["ring"]
        server.capabilities = PubkySessionService.dispatchCapabilities

        try installRingsApproval()
        _ = try await service(server).restorePersistedSession()

        XCTAssertEqual(server.signIns, 1)
        XCTAssertFalse(PaykitSessionRefusal.isNoted(for: pubky))
        let stillNeedsRing = await PubkyProfileManager.needsRingApproval(publicKey: pubky)
        XCTAssertFalse(stillNeedsRing)
    }

    /// The Subscriptions and Payment requests lists, after Ring removed Bitkit.
    func testAListThatOnlyRingOpensIsNeverShownAsEmpty() {
        XCTAssertEqual(PaykitEmptyListContent.of(isUnreached: false, needsRingApproval: true, isLoaded: true), .unreached)
        XCTAssertEqual(PaykitEmptyListContent.of(isUnreached: false, needsRingApproval: true, isLoaded: false), .unreached)
        XCTAssertEqual(PaykitEmptyListContent.of(isUnreached: false, needsRingApproval: false, isLoaded: true), .empty)
        XCTAssertEqual(PaykitEmptyListContent.of(isUnreached: false, needsRingApproval: false, isLoaded: false), .loading)
    }

    func testWithoutRingTheOwnKeyCountsAgain() async throws {
        try await refuseFirstEnrollment()
        let server = Homeserver()
        _ = try await service(server).restorePersistedSession()
        removeRingRecord()

        _ = try await service(server).restorePersistedSession()

        XCTAssertEqual(server.signIns, 1)
        XCTAssertFalse(PaykitSessionRefusal.isNoted(for: pubky))
    }

    func testSignOutAWipeAndAnotherPubkyLeaveNothingOfARefusalBehind() async throws {
        let other = "pubky" + String(repeating: "y", count: 52)
        for leave in ["sign-out", "another pubky"] {
            try await refuseFirstEnrollment()
            _ = try await service(Homeserver()).restorePersistedSession()
            XCTAssertNotNil(PaykitRingNote.load())

            if leave == "sign-out" {
                await PubkyProfileManager.clearLocalAppState()
                XCTAssertNil(PaykitRingNote.load(), leave)
                try Keychain.upsert(key: .pubkySecretKey, data: Data(Self.secretKeyHex.utf8))
                removeRingRecord()
            } else {
                PaykitRingNote.forgetOthers(than: pubky)
                XCTAssertNotNil(PaykitRingNote.load(), "Its own pubky's stays")
                PaykitRingNote.forgetOthers(than: other)
                XCTAssertNil(PaykitRingNote.load(), leave)
                removeRingRecord()
            }
        }
    }

    func testARefusalThatCannotBeSavedKeepsTheSession() async throws {
        struct Full: Error {}
        try saveRingManaged()
        PaykitRingNote.update(pubky) { $0.isSignedElsewhere = true }
        try Keychain.delete(key: .paykitEnrollment)
        try Keychain.upsert(key: .paykitSession, data: Data("old".utf8))
        let server = Homeserver()

        await PaykitRingNote.$write.withValue({ _ in throw Full() }) {
            _ = try? await self.service(server).restorePersistedSession()
        }

        XCTAssertEqual(server.signIns, 0)
        XCTAssertEqual(try storedSession(), "old")
    }

    func testTheMarkerKeepsARefusalThatTheNoteCannot() throws {
        struct Full: Error {}
        try saveRingManaged()

        try PaykitRingNote.$write.withValue({ _ in throw Full() }) {
            XCTAssertThrowsError(try PaykitSessionRefusal.note(of: pubky))
        }

        XCTAssertEqual(try KeychainPaykitEnrollmentStateStore().load()?.isSessionRefused, true)
    }

    func testANoteTheKeychainDoesNotGiveOutStaysAndGoesWithTheIdentity() throws {
        struct Locked: Error {}
        PaykitRingNote.update(pubky) { $0.isSessionRefused = true }
        let kept = PaykitRingNote.load()

        PaykitRingNote.$stored.withValue({ throw Locked() }) {
            PaykitRingNote.update(pubky) { $0.isSignedElsewhere = true }
        }
        XCTAssertEqual(PaykitRingNote.load(), kept)

        PaykitRingNote.$stored.withValue({ throw Locked() }) { PaykitRingNote.remove() }
        XCTAssertNil(try Keychain.load(key: .paykitRingNote))

        try Keychain.upsert(key: .paykitRingNote, data: Data("damaged".utf8))
        PaykitRingNote.forgetOthers(than: pubky)
        XCTAssertNil(try Keychain.load(key: .paykitRingNote))
    }

    func testAnApprovalOutweighsARefusalThatTheNoteStillHas() throws {
        try saveRingManaged()
        try PaykitSessionRefusal.note(of: pubky)
        var marker = try XCTUnwrap(KeychainPaykitEnrollmentStateStore().load())
        XCTAssertTrue(try PaykitRingKnowledge.of(pubky).waitsForRing)
        // The approval's marker was saved, and clearing the note failed.
        marker.isApprovedSinceRefusal = true
        try KeychainPaykitEnrollmentStateStore().save(marker)

        XCTAssertFalse(try PaykitRingKnowledge.of(pubky).waitsForRing)
    }

    // MARK: Nothing by the own key while refused

    func testANoteTheKeychainDoesNotGiveOutHoldsTheOwnKeyBackAndADamagedOneDoesNot() throws {
        struct Locked: Error {}
        try saveRingManaged()
        XCTAssertFalse(PaykitSessionRefusal.isNotedForOwnPubky())

        PaykitRingNote.$stored.withValue({ throw Locked() }) {
            XCTAssertTrue(PaykitSessionRefusal.isNotedForOwnPubky())
        }
        try Keychain.upsert(key: .paykitRingNote, data: Data("damaged".utf8))
        XCTAssertFalse(PaykitSessionRefusal.isNotedForOwnPubky())
    }

    func testTheGateReadsTheNoteOnce() throws {
        struct Locked: Error {}
        try saveRingManaged()
        try PaykitSessionRefusal.note()
        let refused = try Keychain.load(key: .paykitRingNote)
        try KeychainPaykitEnrollmentStateStore().save(
            .fresh(identity: pubky, scopes: PaykitSdkEnrollmentSteps.scopes.recordKey)
        )
        let reads = OSAllocatedUnfairLock(initialState: 0)

        PaykitRingNote.$stored.withValue({
            let read = reads.withLock { $0 += 1; return $0 }
            guard read == 1 else { throw Locked() }
            return refused
        }) {
            XCTAssertTrue(PaykitSessionRefusal.isNotedForOwnPubky())
        }
        XCTAssertEqual(reads.withLock { $0 }, 1)
    }

    func testAnUnreadableNoteKeepsTheOwnKeyBackWhileRingHasThePubky() async throws {
        struct Locked: Error {}
        try saveRingManaged()
        let server = Homeserver()
        let session = service(server)

        try await PaykitRingNote.$stored.withValue({ throw Locked() }) {
            let result = try await session.restorePersistedSession()
            XCTAssertEqual(result, .restorationDeferred)
            do {
                _ = try await session.signIn(secretKeyHex: Self.secretKeyHex)
                XCTFail("The own key signed in")
            } catch {
                XCTAssertTrue(error is PaykitSessionRefusal.Unread, "\(error)")
            }
        }
        XCTAssertEqual(server.signIns, 0)
        XCTAssertEqual(server.revoked, [])
        XCTAssertEqual(try storedSession(), "old")

        server.standing = ["old"]
        let next = try await service(server).restorePersistedSession()
        XCTAssertEqual(next, .restored(publicKey: pubky))
    }

    /// The note is all that is left of a first refusal, so the new approval isn't saved as if there were none.
    func testAnApprovalWaitsWhileARefusalCantBeRead() throws {
        PaykitRingNote.update(pubky) {
            $0.isSignedElsewhere = true
            $0.isSessionRefused = true
        }
        var next = try PaykitEnrollmentState.fresh(identity: pubky, scopes: PaykitSdkEnrollmentSteps.scopes.recordKey)
        next.appId = Data([4])
        next.ringSession = "granted"

        try PaykitRingNote.$stored.withValue({ throw Bitkit.KeychainError.failedToLoad }) {
            XCTAssertThrowsError(try PaykitRingSignInCalls.live(closeWallet: { _ in }).saveEnrollment(next))
        }

        XCTAssertNil(try KeychainPaykitEnrollmentStateStore().load())
        XCTAssertEqual(PaykitRingNote.load()?.isSessionRefused, true)
    }

    func testADamagedEnrollmentDoesNotHoldTheOwnKeyBack() throws {
        try Keychain.upsert(key: .paykitEnrollment, data: Data("damaged".utf8))

        XCTAssertFalse(PaykitSessionRefusal.isNotedForOwnPubky())
    }

    func testARestoreWaitsWhileRingsRecordsCantBeRead() async throws {
        try saveRingManaged()
        let session = service(Homeserver(), ringPubkys: { throw Bitkit.KeychainError.failedToLoad })

        let result = try await session.restorePersistedSession()

        XCTAssertEqual(result, .restorationDeferred)
        XCTAssertEqual(try storedSession(), "old")
    }

    func testARestoreWaitsWhileTheKeyCantBeRead() async throws {
        let server = Homeserver()
        let session = service(server, readSecretKey: { throw Bitkit.KeychainError.failedToLoad })

        let result = try await session.restorePersistedSession()

        XCTAssertEqual(result, .restorationDeferred)
        XCTAssertEqual(server.signIns, 0)
    }

    func testASavedSessionRestoresWhileTheKeyCantBeRead() async throws {
        try saveRingManaged()
        let server = Homeserver()
        server.standing = ["old"]
        let session = service(server, readSecretKey: { throw Bitkit.KeychainError.failedToLoad })

        let result = try await session.restorePersistedSession()

        XCTAssertEqual(result, .restored(publicKey: pubky))
        XCTAssertEqual(server.signIns, 0)
    }

    func testARefusedSessionWaitsWhileTheKeyCantBeRead() async throws {
        try saveRingManaged()
        let server = Homeserver()
        let session = service(server, readSecretKey: { throw Bitkit.KeychainError.failedToLoad })

        let result = try await session.restorePersistedSession()

        XCTAssertEqual(result, .restorationDeferred)
        XCTAssertEqual(server.signIns, 0)
        XCTAssertEqual(try storedSession(), "old")
    }

    /// Ring approved again, so nothing waits for it, and only its records say whether it still manages the pubky.
    func testARestoreApprovedSinceARefusalWaitsWhileRingsRecordsCantBeRead() async throws {
        try saveRingManaged()
        let store = KeychainPaykitEnrollmentStateStore()
        var marker = try XCTUnwrap(try store.load())
        marker.isSessionRefused = true
        marker.isApprovedSinceRefusal = true
        try store.save(marker)
        let server = Homeserver()
        let session = service(server, ringPubkys: { throw Bitkit.KeychainError.failedToLoad })

        let result = try await session.restorePersistedSession()

        XCTAssertEqual(result, .restorationDeferred)
        XCTAssertEqual(server.signIns, 0)
        XCTAssertEqual(try storedSession(), "old")
        XCTAssertEqual(try store.load(), marker)
    }

    /// Nothing else published changes with it, so an empty list of the wallet would stay an empty one.
    @MainActor
    func testANotedRefusalTellsTheListsOnScreen() async throws {
        try saveRingManaged()
        let store = KeychainPaykitEnrollmentStateStore()
        var marker = try XCTUnwrap(try store.load())
        marker.appId = Data([4])
        try store.save(marker)
        let manager = PubkyProfileManager()
        manager.publicKey = pubky
        XCTAssertFalse(manager.listsNeedRing)
        let told = expectation(description: "The profile published a change")
        told.assertForOverFulfill = false
        let subscription = manager.objectWillChange.sink { told.fulfill() }
        defer { subscription.cancel() }

        try PaykitSessionRefusal.note()

        await fulfillment(of: [told], timeout: 5)
        XCTAssertTrue(manager.listsNeedRing)
    }

    /// The sheet that asks for it can be open since before the refusal.
    @MainActor
    func testNoOtherAppIsApprovedWithTheOwnKeyWhileARefusalIsNoted() async throws {
        try saveRingManaged()
        try PaykitSessionRefusal.note()
        let url = ordinaryApprovalTestAuthUrl()

        do {
            try await PubkyService.approveAuthRequest(
                request: PubkyAuthRequest.parse(url: url), authUrl: url, secretKeyHex: Self.secretKeyHex,
                ordinaryApproval: { _, _, _, _ in XCTFail("Only Ring signs") }
            )
            XCTFail("Only Ring signs")
        } catch is PaykitSessionRefusal.Refused {}
    }

    /// It reads the same every time, so waiting would never end. The note still counts.
    func testADamagedEnrollmentCountsAsNoneForTheSignIn() async throws {
        try addRingRecord()
        try Keychain.upsert(key: .paykitEnrollment, data: Data("damaged".utf8))
        let server = Homeserver()

        _ = try await service(server).signIn(secretKeyHex: Self.secretKeyHex)
        XCTAssertEqual(server.signIns, 1)

        try PaykitSessionRefusal.note(of: pubky)
        XCTAssertEqual(PaykitRingNote.load(), PaykitRingNote(pubky: pubky, isSignedElsewhere: true, isSessionRefused: true))
        let stands = try await PaykitSessionRefusal.stands(for: pubky)
        XCTAssertTrue(stands)
    }

    func testWhatADroppedEnrollmentSaidIsKnownFromTheNoteItLeft() throws {
        struct Dropping: PaykitEnrollmentStateStore {
            let pubky: String

            func load() throws -> PaykitEnrollmentState? {
                try PaykitRingNote.save(pubky) { $0.isSignedElsewhere = true }
                return nil
            }

            func save(_: PaykitEnrollmentState) throws {}
        }

        XCTAssertTrue(try PaykitRingKnowledge.of(pubky, store: Dropping(pubky: pubky)).isSignedElsewhere)
    }

    func testNoReadThatFailsAfterTheFirstLetsTheOwnKeyCount() async throws {
        struct Locked: Error {}
        try saveRingManaged()
        try PaykitSessionRefusal.note()
        let refused = try Keychain.load(key: .paykitRingNote)
        try KeychainPaykitEnrollmentStateStore().save(
            .fresh(identity: pubky, scopes: PaykitSdkEnrollmentSteps.scopes.recordKey)
        )
        let reads = OSAllocatedUnfairLock(initialState: 0)

        try await PaykitRingNote.$stored.withValue({
            let read = reads.withLock { $0 += 1; return $0 }
            guard read == 1 else { throw Locked() }
            return refused
        }) {
            let stands = try await PaykitSessionRefusal.stands(for: pubky)
            XCTAssertTrue(stands)
        }
        XCTAssertEqual(reads.withLock { $0 }, 1)
    }

    func testAnUnreadableNoteDoesNotKeepTheOwnKeyFromSomebodyWithoutRing() async throws {
        struct Locked: Error {}
        // Ring shares nothing, and then it is deleted with what it shared still there.
        for isInstalled in [true, false] {
            removeRingRecord()
            if !isInstalled {
                try addRingRecord()
            }
            await MainActor.run { PaykitRingLink.isInstalled = { isInstalled } }
            let server = Homeserver()

            try await PaykitRingNote.$stored.withValue({ throw Locked() }) {
                _ = try await service(server).signIn(secretKeyHex: Self.secretKeyHex)
            }
            XCTAssertEqual(server.signIns, 1)
        }
    }

    func testAnOwnKeyTheKeychainDoesNotGiveOutHoldsItBackAndNoKeyDoesNot() {
        struct Locked: Error {}

        XCTAssertTrue(PaykitSessionRefusal.isNotedForOwnPubky(loadKey: { _ in throw Locked() }))
        XCTAssertFalse(PaykitSessionRefusal.isNotedForOwnPubky(loadKey: { _ in nil }))
    }

    func testARefusedEnrollmentThatCannotBeNotedStillKeepsTheOwnKeyFromReplacingARefusedSession() async throws {
        struct Full: Error {}
        try isolateKeychain(.paykitEnrollment, .paykitRingNote, .paykitWalletBackup, .paykitSession)
        try isolatePaykitStorage()
        let marker = try PaykitEnrollmentState.fresh(identity: pubky, scopes: PaykitSdkEnrollmentSteps.scopes.recordKey)
        try KeychainPaykitEnrollmentStateStore().save(marker)
        try addRingRecord()
        try Keychain.upsert(key: .paykitSession, data: Data("old".utf8))
        try PaykitRingNote.$write.withValue({ _ in throw Full() }) {
            XCTAssertThrowsError(try PaykitWalletService.endRefusedEnrollment(marker, attempt: PaykitOpenAttempt()))
        }
        let server = Homeserver()

        // Ring removed Bitkit before the enrollment was tried again.
        let result = try await service(server).restorePersistedSession()

        XCTAssertEqual(result, .awaitingRing(publicKey: pubky))
        XCTAssertEqual(server.signIns, 0)
    }

    func testAnOpenWalletResumesAndFinishesNothingWhileARefusalIsNoted() async throws {
        try saveRingManaged()
        try PaykitSessionRefusal.note()
        let host = FakeAppHost()
        host.apps = []
        let approval = host.approval(secretKeyHex: Self.secretKeyHex)
        let apps = PaykitAuthorizedApps(approval: approval)

        _ = await approval.resume()
        await apps.finishDisconnects()

        XCTAssertEqual(host.identitySecrets, [])
        PaykitSessionRefusal.forget()
        await apps.finishDisconnects()
        XCTAssertEqual(host.identitySecrets.count, 1)
        _ = await approval.resume()
        XCTAssertTrue(host.calls.contains("resume"))
    }

    /// Before any refusal too, records that can't be read don't say that Ring is gone.
    func testRecordsThatCannotBeReadAtTheFirstCheckSignNothing() async throws {
        struct Unreadable: Error {}
        try saveRingManaged()
        try Keychain.upsert(key: .paykitSession, data: Data("old".utf8))
        let server = Homeserver()

        _ = try? await service(server, ringPubkys: { throw Unreadable() }).restorePersistedSession()

        XCTAssertEqual(server.signIns, 0)
        XCTAssertEqual(server.revoked, [])
        XCTAssertEqual(try storedSession(), "old")
    }

    /// Where nothing says that Ring signs, records that can't be read say nothing about the sign-in.
    func testAnOwnAppSignsInThoughRingsRecordsCannotBeRead() async throws {
        struct Unreadable: Error {}
        var marker = try PaykitEnrollmentState.fresh(identity: pubky, scopes: PaykitSdkEnrollmentSteps.scopes.recordKey)
        marker.appId = Data([4])
        try KeychainPaykitEnrollmentStateStore().save(marker)
        try Keychain.upsert(key: .paykitSession, data: Data("old".utf8))
        // The stored session no longer works, so the own key has to sign in.
        let server = Homeserver()

        let result = try await service(server, ringPubkys: { throw Unreadable() }).restorePersistedSession()

        XCTAssertEqual(result, .restored(publicKey: pubky))
        XCTAssertEqual(try storedSession(), "new")
    }

    func testTheKeyIsReadOnceForTheWholeCheck() async throws {
        try saveRingManaged()
        try PaykitSessionRefusal.note()
        // Without a session to ask about, only the noted refusal can say it.
        try Keychain.delete(key: .paykitSession)
        let shared = [bare]
        // Gone after the first read, which comes before Ring's records are read: a second read would find no key of Bitkit's own.
        let server = Homeserver()
        let isRefused = await service(server, ringPubkys: {
            try Keychain.delete(key: .pubkySecretKey)
            return shared
        }).isSessionRefused()

        XCTAssertTrue(isRefused)
    }

    func testTheTapNeverSignsInWithTheKeyOfAPubkyLinkedFromRing() async throws {
        AdoptedPubkyReference.current = (SharedPubkyKeychain.ringSourceApp, pubky)
        let server = Homeserver()

        do {
            try await service(server).signInToManage(secretKeyHex: Self.secretKeyHex)
            XCTFail("expected a refusal")
        } catch PubkyServiceError.identityChanged {}

        XCTAssertEqual(server.signIns, 0)
    }

    func testRingsRecordsThatCantBeReadDontCountAsRingGone() async throws {
        struct Unreadable: Error {}
        try saveMarker(isSignedElsewhere: true)
        let unreadable: () throws -> [String] = { throw Unreadable() }
        let without = try await PaykitSessionRefusal.stands(for: pubky, ringPubkys: unreadable)
        XCTAssertFalse(without, "Nothing changes where nothing was refused")

        try PaykitSessionRefusal.note()
        let noted = try await PaykitSessionRefusal.stands(for: pubky, ringPubkys: unreadable)

        XCTAssertTrue(noted)
        try installRingsApproval()
        let approved = try await PaykitSessionRefusal.stands(for: pubky, ringPubkys: unreadable)
        XCTAssertFalse(approved, "Nothing waits once Ring approved again; the check before a sign-in still stops at unreadable records")
    }

    func testWithARefusalNotedOneReadOfRingsRecordsDecides() async throws {
        try saveMarker(isSignedElsewhere: true)
        try PaykitSessionRefusal.note()
        // Only the first read works.
        struct Unreadable: Error {}
        let shared = [bare]
        let reads = OSAllocatedUnfairLock(initialState: 0)
        let once: @Sendable () throws -> [String] = {
            let read = reads.withLock { count in
                count += 1
                return count
            }
            guard read == 1 else { throw Unreadable() }
            return shared
        }

        let stands = try await PaykitSessionRefusal.stands(for: pubky, ringPubkys: once)

        XCTAssertTrue(stands)
        XCTAssertEqual(reads.withLock { $0 }, 1)
        try installRingsApproval()
        reads.withLock { $0 = 0 }
        let server = Homeserver()
        let result = try await service(server, ringPubkys: once).restorePersistedSession()
        XCTAssertEqual(result, .awaitingRing(publicKey: pubky), "The approval's own session is checked")
        XCTAssertEqual(server.signIns, 0)
        XCTAssertEqual(reads.withLock { $0 }, 1)
    }

    func testAnApprovalWhoseGrantWentCountsNoMore() async throws {
        try saveRingManaged()
        try PaykitSessionRefusal.note()
        try installRingsApproval()

        // As a sign-out that was cut short after it dropped the grant.
        XCTAssertEqual(try KeychainPaykitEnrollmentStateStore().endRingSession(of: pubky), "ring")

        let stands = try await PaykitSessionRefusal.stands(for: pubky)
        XCTAssertTrue(stands)
    }

    func testARemovalBetweenRingsApprovalAndTheSignInWaitsForRingAgain() async throws {
        try saveRingManaged()
        let server = Homeserver()
        _ = try await service(server).restorePersistedSession()
        try installRingsApproval()

        // Closed before Bitkit signed in, and Ring removed it again. The stub's import of the approved grant is refused.
        let result = try await service(server).restorePersistedSession()

        XCTAssertEqual(result, .awaitingRing(publicKey: pubky))
        XCTAssertEqual(server.signIns, 0)
        XCTAssertEqual(server.revoked, ["old", "ring"])
    }

    /// After Ring's approval the marker carries Ring's session, and the wallet of a pubky made in Bitkit still writes with its own.
    func testTheOpenWalletOfAPubkyMadeInBitkitHasItsOwnSessionCheckedAfterRingsApproval() async throws {
        try saveRingManaged()
        let server = Homeserver()
        server.capabilities = PubkySessionService.dispatchCapabilities
        _ = try await service(server).restorePersistedSession()
        func check() async throws -> Bool {
            let state = try XCTUnwrap(KeychainPaykitEnrollmentStateStore().load())
            let sessions = service(server)
            return try await PaykitWalletService.hasSessionOfOpenWallet(state) {
                try await sessions.ensureSessionOfOpenWallet(secretKeyHex: Self.secretKeyHex)
            }
        }
        try installRingsApproval()
        try PaykitSessionRefusal.note()

        let hasRefusedSession = try await check()
        XCTAssertFalse(hasRefusedSession, "The wallet stays open without one")
        XCTAssertEqual(server.signIns, 0)

        try installRingsApproval()
        server.standing = ["ring"]
        let hasSession = try await check()

        XCTAssertTrue(hasSession)
        XCTAssertEqual(server.signIns, 1)
    }

    @MainActor
    func testAContactEditedWhileWaitingForRingIsKept() async throws {
        try saveRingManaged()
        _ = try await service(Homeserver()).restorePersistedSession()
        let contact = "pubky" + String(repeating: "y", count: 52)
        let manager = ContactsManager()
        func edit(_ name: String) async throws -> String? {
            _ = try await manager.saveContactEdit(publicKey: contact, expectedIdentity: pubky, isSessionCurrent: { true }) {
                ContactEdit(name: name, bio: "", imageUrl: nil, links: [], tags: ["friend"])
            }
            return ContactEdits().edits(of: pubky)[contact]?.profile.name
        }

        let waiting = try await edit("Renamed")
        XCTAssertEqual(waiting, "Renamed")
        XCTAssertEqual(ContactEdits().edits(of: pubky)[contact]?.profile.tags, ["friend"])
        // Ring approved, and the sign-in hasn't succeeded yet, as without a connection.
        try installRingsApproval()
        let approved = try await edit("Renamed again")
        XCTAssertEqual(approved, "Renamed again")
    }

    func testTheOwnKeyCountsAgainOnceRingIsGone() async throws {
        try saveRingManaged()
        let server = Homeserver()
        _ = try await service(server).restorePersistedSession()
        await MainActor.run { PaykitRingLink.isInstalled = { false } }

        let result = try await service(server).restorePersistedSession()

        XCTAssertEqual(result, .restored(publicKey: pubky))
        XCTAssertEqual(server.signIns, 1)
        XCTAssertFalse(PaykitSessionRefusal.isNoted(for: pubky))
    }

    func testAnotherSignerWithoutRingKeepsSigningInWithItsKey() async throws {
        try saveMarker(isSignedElsewhere: true)
        try Keychain.upsert(key: .paykitSession, data: Data("old".utf8))
        let server = Homeserver()

        let result = try await service(server).restorePersistedSession()

        XCTAssertEqual(result, .restored(publicKey: pubky))
        XCTAssertEqual(server.revoked, [])
        XCTAssertFalse(PaykitSessionRefusal.isNoted(for: pubky))
    }

    func testARevokeThatGotNoAnswerChangesNothing() async throws {
        try saveRingManaged()
        let server = Homeserver()
        server.revokeFailure = PubkyError.Transport(reason: "offline")

        let result = try await service(server).restorePersistedSession()

        XCTAssertEqual(result, .restorationDeferred)
        XCTAssertEqual(server.signIns, 0)
        XCTAssertEqual(try storedSession(), "old")
        XCTAssertFalse(PaykitSessionRefusal.isNoted(for: pubky))
    }

    func testARunningBitkitNotesTheRefusalOnTheTap() async throws {
        try saveRingManaged()
        let server = Homeserver()

        let isRefused = await service(server).isSessionRefused()

        XCTAssertTrue(isRefused)
        XCTAssertTrue(PaykitSessionRefusal.isNoted(for: pubky))
        XCTAssertNil(try storedSession())
    }

    func testAfterRingApprovedAgainTheOwnKeySignsInAndTheNoteGoes() async throws {
        try saveRingManaged()
        let server = Homeserver()
        let service = service(server)
        _ = try await service.restorePersistedSession()

        try installRingsApproval()
        server.standing = ["ring"]
        XCTAssertTrue(PaykitSessionRefusal.isNoted(for: pubky), "Until the new session is there")
        _ = try await service.reauthenticate(expectedIdentity: pubky) { Self.secretKeyHex }

        XCTAssertEqual(server.signIns, 1)
        XCTAssertEqual(try storedSession(), "new")
        XCTAssertFalse(PaykitSessionRefusal.isNoted(for: pubky))
    }

    /// Each way a marker is made or dropped after a refusal, each followed by a new start.
    func testTheRefusalOutlastsTheMarkersThatComeAfterIt() async throws {
        try saveRingManaged()
        let server = Homeserver()
        _ = try await service(server).restorePersistedSession()
        let store = KeychainPaykitEnrollmentStateStore()
        func startsWaiting(_ step: String) async throws {
            let result = try await service(server).restorePersistedSession()
            XCTAssertEqual(result, .awaitingRing(publicKey: pubky), step)
            XCTAssertEqual(server.signIns, 0, step)
            let needsRing = await PubkyProfileManager.needsRingApproval(publicKey: pubky)
            XCTAssertTrue(needsRing, step)
        }

        try PaykitWalletService.endRefusedEnrollment(XCTUnwrap(store.load()), attempt: PaykitOpenAttempt())
        try await startsWaiting("A refused enrollment")
        try PaykitWalletService.endRefusedEnrollment(XCTUnwrap(store.load()), attempt: PaykitOpenAttempt())
        try await startsWaiting("Once more")

        var enrolled = try XCTUnwrap(store.load())
        enrolled.appId = Data([4])
        try store.save(enrolled)
        let setAside = PaykitWalletService.StoreReset(dropMarker: true, enrollsAnew: true)
        try PaykitWalletService.clear(setAside, of: enrolled, attempt: PaykitOpenAttempt())
        try await startsWaiting("A store set aside")

        await MainActor.run { PaykitRingLink.isInstalled = { false } }
        let result = try await service(server).restorePersistedSession()
        XCTAssertEqual(result, .restored(publicKey: pubky))
        XCTAssertEqual(server.signIns, 1)
    }

    func testEveryNewMarkerOfAPubkyKeepsWhatIsKnownOfIt() throws {
        var old = try PaykitEnrollmentState.fresh(identity: pubky, scopes: "old")
        old.appId = Data([4])
        old.ringSession = "ring"
        old.isSessionRefused = true
        var next = try PaykitEnrollmentState.fresh(identity: bare, scopes: "new")

        next.keepWhatIsKnown(ofPubkyIn: old)

        XCTAssertEqual(next.isSignedElsewhere, true)
        XCTAssertEqual(next.isSessionRefused, true)
        XCTAssertNil(next.appId)
        var other = try PaykitEnrollmentState.fresh(identity: "pubky" + String(repeating: "y", count: 52), scopes: "new")
        other.keepWhatIsKnown(ofPubkyIn: old)
        XCTAssertNil(other.isSessionRefused)
    }

    func testTheRefusalStaysWithAPubkyThatGetsANewApp() async throws {
        try saveRingManaged()
        try PaykitSessionRefusal.note()
        try installRingsApproval()

        XCTAssertTrue(try KeychainPaykitEnrollmentStateStore().enrollAnew(insteadOf: Data([5])))

        let stands = try await PaykitSessionRefusal.stands(for: pubky)
        XCTAssertTrue(stands)

        // And with the marker that takes the place of one whose store was set aside.
        try installRingsApproval()
        let approved = try XCTUnwrap(KeychainPaykitEnrollmentStateStore().load())
        let setAside = PaykitWalletService.StoreReset(dropMarker: true, enrollsAnew: true)
        try PaykitWalletService.clear(setAside, of: approved, attempt: PaykitOpenAttempt())
        let standsAgain = try await PaykitSessionRefusal.stands(for: pubky)
        XCTAssertTrue(standsAgain)
    }

    @MainActor
    func testARetryAsksRingWhereTheSessionWasRefused() async throws {
        let savedRenew = PubkyProfileManager.renewSession
        defer { PubkyProfileManager.renewSession = savedRenew }
        PubkyProfileManager.renewSession = { _ in }
        let manager = PubkyProfileManager()
        manager.publicKey = pubky
        try saveRingManaged()
        var asked = 0

        // The open wallet starts fine.
        try await manager.retryPaykitWallet(
            start: { nil },
            askRing: { _ in
                asked += 1
                return .signedIn
            },
            isSessionRefused: { true }
        )

        XCTAssertEqual(asked, 1)
    }

    // MARK: Signing in through Ring

    @MainActor
    func testARetryAsksRingForAPubkyMadeInBitkitThatRingManagesAndItStaysBitkits() async throws {
        let savedRenew = PubkyProfileManager.renewSession
        defer { PubkyProfileManager.renewSession = savedRenew }
        var renewed: [String] = []
        PubkyProfileManager.renewSession = { renewed.append($0) }
        let manager = PubkyProfileManager()
        manager.publicKey = pubky
        try addRingRecord()
        func retry(_ failure: Error?, isNoted: Bool = true) async throws -> [String] {
            try saveMarker(isSignedElsewhere: isNoted)
            var steps: [String] = []
            try await manager.retryPaykitWallet(
                start: {
                    steps.append("start")
                    return steps.contains("ask") ? nil : failure
                },
                askRing: {
                    XCTAssertEqual($0, self.pubky)
                    steps.append("ask")
                    return .signedIn
                }
            )
            return steps
        }

        let managed = try await retry(WalletError.NotSigner)
        XCTAssertEqual(managed, ["start", "ask", "start"])
        let opened = try await retry(nil)
        XCTAssertEqual(opened, ["start"])
        let another = try await retry(WalletError.NotSigner, isNoted: false)
        XCTAssertEqual(another, ["start"])
        XCTAssertEqual(renewed, [pubky])
        XCTAssertNil(AdoptedPubkyReference.current)
        XCTAssertFalse(manager.isRingAdoptedIdentity)
    }

    /// Adopting it would turn it into a linked pubky: no key of its own, and nothing left once Ring is gone.
    @MainActor
    func testAFinishedSignInOfBitkitsOwnPubkyKeepsItBitkits() async throws {
        let (savedStart, savedRenew) = (PubkyProfileManager.startPaykitWallet, PubkyProfileManager.renewSession)
        defer { (PubkyProfileManager.startPaykitWallet, PubkyProfileManager.renewSession) = (savedStart, savedRenew) }
        var starts = 0
        PubkyProfileManager.startPaykitWallet = { starts += 1 }
        PubkyProfileManager.renewSession = { _ in }

        // Signed in, and at a launch whose session isn't restored.
        for signedIn in [pubky, nil] {
            let manager = PubkyProfileManager()
            manager.isInitialized = true
            manager.publicKey = signedIn

            let result = try await manager.resumeRingSignIn(
                resume: { (self.pubky, .signedIn) }, adopt: { _ in XCTFail("Never adopted") }
            )

            XCTAssertEqual(result, .walletOpened)
            XCTAssertEqual(manager.publicKey, signedIn)
            XCTAssertNil(AdoptedPubkyReference.current)
            XCTAssertFalse(manager.isRingAdoptedIdentity, "Delete Profile stays Delete Profile")
            XCTAssertEqual(try Keychain.loadString(key: .pubkySecretKey), Self.secretKeyHex)
        }
        XCTAssertEqual(starts, 2)
    }

    func testAnApprovalThatReplacesAnotherEndsTheSessionRingGrantedWithThatOne() async throws {
        let revoke = PaykitWalletService.revokeRingSession
        defer { PaykitWalletService.revokeRingSession = revoke }
        let ended = OSAllocatedUnfairLock(initialState: [String]())
        let first = expectation(description: "Ended")
        PaykitWalletService.revokeRingSession = { session in
            ended.withLock { $0.append(session) }
            first.fulfill()
        }
        try installRingsApproval(session: "first")

        try installRingsApproval(session: "second")
        // The same session on a newer marker stays.
        try installRingsApproval(session: "second")

        await fulfillment(of: [first], timeout: 5)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(ended.withLock { $0 }, ["first"])
    }

    @MainActor
    func testRingsApprovalOfBitkitsOwnPubkyKeepsThatRingSigns() throws {
        try isolatePaykitStorage()
        try isolateKeychain(.paykitSession, .paykitWalletBackup)
        var next = try PaykitEnrollmentState.fresh(identity: pubky, scopes: PaykitSdkEnrollmentSteps.scopes.recordKey)
        next.appId = Data([5])
        next.ringSession = "session"

        try PaykitRingSignInCalls.live(closeWallet: { _ in }).saveEnrollment(next)

        XCTAssertEqual(try KeychainPaykitEnrollmentStateStore().load()?.isSignedElsewhere, true)
        try addRingRecord()
        XCTAssertTrue(PubkyProfileManager.isManagedByRing(publicKey: pubky))
    }

    @MainActor
    func testRingsApprovalOfBitkitsOwnPubkyKeepsItsSessionUntilTheRenewedOneTookItsPlace() throws {
        try isolatePaykitStorage()
        try isolateKeychain(.paykitSession, .paykitWalletBackup)
        try Keychain.upsert(key: .paykitSession, data: Data("own".utf8))

        try installRingsApproval()

        XCTAssertEqual(try Keychain.loadString(key: .paykitSession), "own")
    }

    @MainActor
    func testAnAppThatReplacesOneOfBitkitsOwnPubkyEndsRingsSessionOfThatOne() async throws {
        try isolatePaykitStorage()
        try isolateKeychain(.paykitSession, .paykitWalletBackup)
        let revoke = PaykitWalletService.revokeRingSession
        addTeardownBlock { PaykitWalletService.revokeRingSession = revoke }
        let removed = expectation(description: "removed")
        let replaced = expectation(description: "replaced")
        PaykitWalletService.revokeRingSession = { session in
            (session == "removed" ? removed : replaced).fulfill()
        }

        // Ring removed the app.
        try installRingsApproval(session: "removed")
        let isKept = try await PaykitWalletService.keepRemoval(of: Data([5]), endsSignIn: false)
        XCTAssertTrue(isKept)
        await fulfillment(of: [removed], timeout: 10)

        // The app left, or its store can't be restored, so another one comes in its place.
        try Keychain.delete(key: .paykitEnrollment)
        try installRingsApproval(session: "replaced")
        try PaykitWalletService.clear(
            .init(dropMarker: true, enrollsAnew: true), of: KeychainPaykitEnrollmentStateStore().load(), attempt: PaykitOpenAttempt()
        )
        await fulfillment(of: [replaced], timeout: 10)
        XCTAssertNil(try KeychainPaykitEnrollmentStateStore().load()?.ringSession)

        // The marker goes without a next one, as where its store is gone.
        let dropped = expectation(description: "dropped")
        PaykitWalletService.revokeRingSession = { _ in dropped.fulfill() }
        try Keychain.delete(key: .paykitEnrollment)
        try installRingsApproval(session: "dropped")
        try PaykitWalletService.clear(
            .init(dropMarker: true), of: KeychainPaykitEnrollmentStateStore().load(), attempt: PaykitOpenAttempt()
        )
        await fulfillment(of: [dropped], timeout: 10)
    }

    /// A new or restored Bitkit: the refused enrollment leaves no marker, so only the answer itself says who signs.
    @MainActor
    func testARefusalWithoutAMarkerSendsTheRetryToRing() async throws {
        let savedRenew = PubkyProfileManager.renewSession
        defer { PubkyProfileManager.renewSession = savedRenew }
        PubkyProfileManager.renewSession = { _ in }
        let manager = PubkyProfileManager()
        manager.publicKey = pubky
        try addRingRecord()
        var asked = 0

        try await manager.retryPaykitWallet(
            start: { await self.start(refused: asked == 0) },
            askRing: { _ in
                asked += 1
                return .signedIn
            }
        )

        XCTAssertNil(try KeychainPaykitEnrollmentStateStore().load())
        XCTAssertEqual(asked, 1)
        XCTAssertFalse(PubkyProfileManager.isManagedByRing(publicKey: pubky), "Bitkit signs, as the start after it said")
    }

    @MainActor
    func testTryAgainShowsBelowTheContactsOnceRingRemovedBitkit() async throws {
        try isolatePaykitStorage()
        try isolateKeychain(.paykitSession, .paykitWalletBackup)
        let revoke = PaykitWalletService.revokeRingSession
        addTeardownBlock { PaykitWalletService.revokeRingSession = revoke }
        PaykitWalletService.revokeRingSession = { _ in }
        try addRingRecord()
        try installRingsApproval()
        XCTAssertFalse(PubkyProfileManager.needsRingApproval(publicKey: pubky), "Bitkit has its app")

        _ = try await PaykitWalletService.keepRemoval(of: Data([5]), endsSignIn: false)
        _ = await start(refused: true)

        XCTAssertTrue(PubkyProfileManager.needsRingApproval(publicKey: pubky))
        XCTAssertTrue(ContactsListView.showsOwnProfileWithError(needsRingApproval: true, isSearching: false))
        XCTAssertFalse(ContactsListView.showsOwnProfileWithError(needsRingApproval: true, isSearching: true))
        XCTAssertFalse(ContactsListView.showsOwnProfileWithError(needsRingApproval: false, isSearching: false))
        XCTAssertEqual(ContactsListView.retryTap(isRetrying: false, needsRingApproval: true), .start)
        XCTAssertEqual(ContactsListView.retryTap(isRetrying: true, needsRingApproval: true), .reopenRing)
        XCTAssertEqual(ContactsListView.retryTap(isRetrying: true, needsRingApproval: false), .ignore)

        AdoptedPubkyReference.current = (SharedPubkyKeychain.ringSourceApp, pubky)
        XCTAssertFalse(PubkyProfileManager.needsRingApproval(publicKey: pubky), "A linked pubky's screen is as before")
    }

    @MainActor
    func testPaykitsAnswerEndsWithTheIdentityAndWithItsOpening() async throws {
        func answered() -> String? {
            PaykitRingNote.load().flatMap { $0.isSignedElsewhere ? $0.pubky : nil }
        }
        let ended = PaykitOpenAttempt()
        _ = ended.interrupted()
        try PaykitWalletService.noteSigner(isElsewhere: true, of: pubky, attempt: ended)
        XCTAssertNil(answered(), "An opening that ended notes nothing")

        AdoptedPubkyReference.current = (SharedPubkyKeychain.ringSourceApp, pubky)
        try PaykitWalletService.noteSigner(isElsewhere: true, of: pubky, attempt: PaykitOpenAttempt())
        XCTAssertNil(answered(), "A linked pubky needs no answer")
        AdoptedPubkyReference.current = nil

        try PaykitWalletService.noteSigner(isElsewhere: true, of: pubky, attempt: PaykitOpenAttempt())
        XCTAssertEqual(answered(), pubky)
        await PubkyProfileManager.clearLocalAppState()
        XCTAssertNil(answered())
    }

    /// What a read said gives way once Ring no longer manages the pubky, while the user's own refused start stays in Ring.
    func testOnlyTheUsersRefusedStartStaysInRing() throws {
        let loss = AccountLoss(dispatchOrigin: "https://dispatch.example", generation: 1, reason: .dataLost)
        let lost = PaykitAccountLoss(defaults: { UserDefaults(suiteName: #function)! }, appId: { nil })

        lost.found(.inRing(loss), at: lost.version)
        lost.found(.lost(loss), at: lost.version)
        XCTAssertEqual(lost.state, .lost(loss))

        let begun = try XCTUnwrap(lost.begin())
        lost.ended(.inRing(loss), at: begun.version)
        lost.found(.lost(loss), at: lost.version)
        XCTAssertEqual(lost.state, .inRing(loss))
    }

    /// What Ring shared stays in the keychain after Ring is deleted.
    @MainActor
    func testWithoutRingOnThePhoneThereIsNoButtonAndALostAccountStartsInBitkit() throws {
        try saveMarker(isSignedElsewhere: true)
        try addRingRecord()
        PaykitRingLink.isInstalled = { false }

        XCTAssertFalse(PubkyProfileManager.isManagedByRing(publicKey: pubky))
        XCTAssertFalse(AuthorizedAppsView.Content(WalletError.NotSigner).offersRing())
        XCTAssertEqual(PaykitWalletService.state(of: nil), .lost(nil))
        XCTAssertFalse(PaykitRingShopApproval().isLinked(pubky))

        AdoptedPubkyReference.current = (SharedPubkyKeychain.ringSourceApp, pubky)
        XCTAssertTrue(PubkyProfileManager.isManagedByRing(publicKey: pubky), "A pubky linked from Ring, as before")
    }

    // MARK: Helpers

    /// The marker as Bitkit saves it for the app Ring approved.
    private func installRingsApproval(session: String = "ring") throws {
        var next = try PaykitEnrollmentState.fresh(identity: pubky, scopes: PaykitSdkEnrollmentSteps.scopes.recordKey)
        next.appId = Data([5])
        next.ringSession = session
        try PaykitRingSignInCalls.live(closeWallet: { _ in }).saveEnrollment(next)
    }

    /// A start of the wallet, as the signer ID's sharing sees Paykit's answer.
    private func start(refused: Bool) async -> Error? {
        let signerIds = PaykitSignerIdStore(load: { Data([0xAB]) }, save: { _ in })
        do {
            _ = try await PaykitWalletService.sharingSignerId(signerIds, attempt: PaykitOpenAttempt(), adopted: nil, identity: pubky) {
                if refused {
                    throw WalletError.NotSigner
                }
                return "wallet"
            }
            return nil
        } catch {
            return error
        }
    }

    private func saveMarker(identity: String? = nil, isSignedElsewhere: Bool) throws {
        var marker = try PaykitEnrollmentState.fresh(identity: identity ?? pubky, scopes: PaykitSdkEnrollmentSteps.scopes.recordKey)
        marker.appId = Data([4])
        marker.isSignedElsewhere = isSignedElsewhere ? true : nil
        try KeychainPaykitEnrollmentStateStore().save(marker)
    }

    /// The record Pubky Ring keeps of a pubky whose key it has.
    private var ringRecord: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: SharedPubkyKeychain.service,
            kSecAttrAccessGroup as String: Env.sharedKeychainGroup,
            kSecAttrAccount as String: "\(SharedPubkyKeychain.ringSourceApp):\(bare)",
        ]
    }

    private func addRingRecord() throws {
        var item = ringRecord
        item[kSecValueData as String] = Data(Self.secretKeyHex.utf8)
        let status = SecItemAdd(item as CFDictionary, nil)
        XCTAssertTrue(status == errSecSuccess || status == errSecDuplicateItem, "\(status)")
    }

    private func removeRingRecord() {
        SecItemDelete(ringRecord as CFDictionary)
    }
}
