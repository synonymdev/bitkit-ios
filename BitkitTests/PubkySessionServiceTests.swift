@testable import Bitkit
import enum BitkitCore.PubkyError
import struct BitkitCore.PubkyGrantSession
import os
import Paykit
import XCTest

final class PubkySessionServiceTests: XCTestCase {
    private static let rawPublicKey = "3rsduhcxpw74snwyct86m38c63j3pq8x4ycqikxg64roik8yw5xg"
    private static let storedKeys: [KeychainEntryType] = [
        .paykitSession, .pubkySecretKey, .paykitEnrollment, .paykitWalletBackup, .paykitDeletedProfileBackups,
    ]

    // The service writes the device's own keychain entries, so the ones there before a test come back after it.
    private var savedKeychain: [(KeychainEntryType, Data?)] = []
    private var savedAdoptedReference: (sourceApp: String, pubky: String)?

    override func setUpWithError() throws {
        try super.setUpWithError()
        savedKeychain = try Self.storedKeys.map { try ($0, Keychain.load(key: $0)) }
        for key in Self.storedKeys {
            try Keychain.delete(key: key)
        }
        savedAdoptedReference = AdoptedPubkyReference.current
        AdoptedPubkyReference.current = nil
    }

    override func tearDownWithError() throws {
        for (key, saved) in savedKeychain {
            if let data = saved {
                try Keychain.upsert(key: key, data: data)
            } else {
                try Keychain.delete(key: key)
            }
        }
        AdoptedPubkyReference.current = savedAdoptedReference
        try super.tearDownWithError()
    }

    func testRestoredSessionPublicKeyHasPubkyPrefix() async throws {
        try Keychain.upsert(key: .paykitSession, data: Data("saved-secret".utf8))
        let service = PubkySessionService(backend: .stub(importSession: { secret, _ in Self.grantSession(secret: secret) }))
        var isUnopened = await service.isSessionUnopened()
        XCTAssertTrue(isUnopened)

        let result = try await service.restorePersistedSession()

        isUnopened = await service.isSessionUnopened()
        XCTAssertFalse(isUnopened)
        XCTAssertEqual(result, .restored(publicKey: "pubky\(Self.rawPublicKey)"))
        let publicKey = await service.publicKey
        XCTAssertEqual(publicKey, "pubky\(Self.rawPublicKey)")
    }

    /// What needs the session waits for it, and all else goes without it.
    func testTheWalletOpensWhileTheSessionIsRestoredAtLaunch() async throws {
        try Keychain.upsert(key: .paykitSession, data: Data("saved-secret".utf8))
        let gate = Gate()
        let starts = Count()
        let service = PubkySessionService(backend: .stub(
            importSession: { secret, _ in
                await gate.pass()
                return Self.grantSession(secret: secret)
            },
            startEnrolledPaykitWallet: { starts.add() }
        ))

        let restore = Task { try await service.restorePersistedSession() }
        await gate.waitUntilEntered()
        XCTAssertEqual(starts.value, 1)
        let isRunning = await service.isFirstRestoreRunning
        XCTAssertTrue(isRunning)
        let write = Task { await service.restoredSessionSecret(for: Self.rawPublicKey, while: { true }) }
        let now = await service.sessionSecret(for: Self.rawPublicKey)
        XCTAssertNil(now)
        gate.open()

        let secret = await write.value
        XCTAssertEqual(secret, "saved-secret")
        _ = try await restore.value
        let isStillRunning = await service.isFirstRestoreRunning
        XCTAssertFalse(isStillRunning)
    }

    func testTheWalletWaitsForTheAnswerToALaterRestoreOrToOneWithoutASession() async throws {
        let starts = Count()
        let backend = PubkySessionService.Backend.stub(
            importSession: { _, _ in throw PubkyError.Transport(reason: "offline") }, startEnrolledPaykitWallet: { starts.add() }
        )
        try Keychain.delete(key: .paykitSession)
        _ = try await PubkySessionService(backend: backend).restorePersistedSession()
        XCTAssertEqual(starts.value, 0, "Nobody was signed in")

        try Keychain.upsert(key: .paykitSession, data: Data("saved-secret".utf8))
        let service = PubkySessionService(backend: backend)
        for _ in 0 ..< 2 {
            let result = try await service.restorePersistedSession()
            XCTAssertEqual(result, .restorationDeferred)
            let secret = await service.restoredSessionSecret(for: Self.rawPublicKey, while: { true })
            XCTAssertNil(secret)
        }
        XCTAssertEqual(starts.value, 1)
    }

    func testARestoreNeitherUsesTheSessionNorSignsInWhileARemovalByRingStands() async throws {
        try Keychain.upsert(key: .paykitSession, data: Data("saved-secret".utf8))
        AdoptedPubkyReference.current = (SharedPubkyKeychain.ringSourceApp, Self.rawPublicKey)
        var marker = PaykitEnrollmentState(
            reference: Data([1]), clientKey: Data([2]), authSecret: Data([3]), appId: Data([4]), identity: "pubky\(Self.rawPublicKey)"
        )
        let service = PubkySessionService(backend: .stub(importSession: { secret, _ in Self.grantSession(secret: secret) }))
        let removing = PubkySessionService(backend: .stub(
            importSession: { _, _ in
                XCTFail("The saved session stays unused")
                throw CancellationError()
            },
            signIn: { _ in
                XCTFail("Bitkit may not sign in by itself")
                throw CancellationError()
            }
        ))

        marker.removedAppId = marker.appId
        try KeychainPaykitEnrollmentStateStore().save(marker)
        let removed = try await removing.restorePersistedSession()
        XCTAssertEqual(removed, .removedByRing(isNew: false))
        XCTAssertNil(try Keychain.loadString(key: .paykitSession), "The removal was kept without a connection")

        marker.appId = Data([5])
        try KeychainPaykitEnrollmentStateStore().save(marker)
        try Keychain.upsert(key: .paykitSession, data: Data("next-secret".utf8))
        let approved = try await service.restorePersistedSession()
        XCTAssertEqual(approved, .restored(publicKey: "pubky\(Self.rawPublicKey)"), "Ring approved Bitkit again")
    }

    // MARK: Access that Pubky Ring took back

    /// The homeserver as one start of the app after the other finds it.
    private final class Homeserver: @unchecked Sendable {
        /// The session Bitkit stored last.
        var stored = "saved-secret"
        /// What it refuses that one with, if it does.
        var refusal: PubkyError?
        /// Why ending that session fails, if it does.
        var endFailure: PubkyError?
        /// Why signing in fails, if it does.
        var signInFailure: PubkyError?
        /// Runs while it ends that session.
        var onEnd: () throws -> Void = {}
        private(set) var ends = 0
        private(set) var signIns = 0
        /// How often it was asked for the stored session.
        private(set) var asks = 0

        /// One for each start.
        func service() -> PubkySessionService {
            PubkySessionService(backend: .stub(
                importSession: { secret, _ in
                    if secret == self.stored {
                        self.asks += 1
                        if let refusal = self.refusal {
                            throw refusal
                        }
                    }
                    return PubkySessionServiceTests.ringSession(secret)
                },
                signIn: { _ in
                    if let signInFailure = self.signInFailure {
                        throw signInFailure
                    }
                    self.signIns += 1
                    return PubkySessionServiceTests.ringSession("new-secret")
                },
                revoke: { secret in
                    XCTAssertEqual(secret, self.stored)
                    self.ends += 1
                    try self.onEnd()
                    if let endFailure = self.endFailure {
                        throw endFailure
                    }
                }
            ))
        }
    }

    private static let ringSecret = String(repeating: "0c", count: 32)
    /// What Core answers for a session the homeserver ended, and for any session of a phone whose clock is wrong.
    private static let refused = PubkyError.Identity(reason: "restore Pubky grant session (HTTP 401)")

    private static func ringSession(_ secret: String) -> PubkyGrantSession {
        let publicKey = try? SharedPubkyKeychain.derivedPubky(fromSecretKeyHex: ringSecret)
        return PubkyGrantSession(sessionSecret: secret, publicKey: publicKey ?? "", clientId: "", capabilities: "")
    }

    /// A pubky linked from Pubky Ring, which shares its key, with the stored session and an enrollment marker as `change` leaves it.
    private func linkFromRing(session: String? = "saved-secret", _ change: (inout PaykitEnrollmentState) -> Void) throws -> String {
        let pubky = try SharedPubkyKeychain.derivedPubky(fromSecretKeyHex: Self.ringSecret)
        let record: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: SharedPubkyKeychain.service,
            kSecAttrAccessGroup as String: Env.sharedKeychainGroup,
            kSecAttrAccount as String: "\(SharedPubkyKeychain.ringSourceApp):\(pubky)",
        ]
        SecItemDelete(record as CFDictionary)
        let shared = record.merging([kSecValueData as String: Data(Self.ringSecret.utf8)]) { $1 }
        XCTAssertEqual(SecItemAdd(shared as CFDictionary, nil), errSecSuccess)
        let revoke = PaykitWalletService.revokeRingSession
        addTeardownBlock {
            SecItemDelete(record as CFDictionary)
            PaykitWalletService.revokeRingSession = revoke
        }
        PaykitWalletService.revokeRingSession = { _ in }
        AdoptedPubkyReference.current = (SharedPubkyKeychain.ringSourceApp, pubky)
        if let session {
            try Keychain.upsert(key: .paykitSession, data: Data(session.utf8))
        } else {
            try Keychain.delete(key: .paykitSession)
        }
        var marker = try PaykitEnrollmentState.fresh(identity: "pubky\(pubky)", scopes: PaykitSdkEnrollmentSteps.scopes.recordKey)
        change(&marker)
        try KeychainPaykitEnrollmentStateStore().save(marker)
        return "pubky\(pubky)"
    }

    private func assertRemoved(_ line: UInt = #line, _ call: () async throws -> Void) async {
        do {
            try await call()
            XCTFail("Only the user's approval in Ring signs in again", line: line)
        } catch is PaykitRingRemoval.RemovedByRing {
        } catch {
            XCTFail("\(error)", line: line)
        }
    }

    func testAPubkyRingManagesStaysOutOverRestartsOnceItsSessionEnded() async throws {
        try isolatePaykitStorage()
        let markers: [(String, (inout PaykitEnrollmentState) -> Void)] = [
            ("Bitkit never had an app", { $0.isSignedElsewhere = true }),
            ("Ring took over from Bitkit's own app", { $0.appId = Data([4]); $0.isSignedElsewhere = true }),
            ("Ring approved the app, which the Dispatch still lists", { $0.appId = Data([4]); $0.ringSession = "ring" }),
            ("Its session ended at an earlier sign-out", { $0.appId = Data([4]); $0.ringSessionEnded = true }),
        ]
        for (name, change) in markers {
            // Without an app only Ring's approval signs in, whether there is a session or not.
            for session in ["saved-secret", nil] where name == markers[0].0 || session != nil {
                let identity = try linkFromRing(session: session, change)
                let homeserver = Homeserver()
                homeserver.refusal = Self.refused

                let first = try await homeserver.service().restorePersistedSession()
                XCTAssertEqual(first, .removedByRing(isNew: true), name)
                XCTAssertNil(try Keychain.loadString(key: .paykitSession), name)
                XCTAssertEqual(homeserver.ends, session == nil ? 0 : 1, name)

                for _ in 0 ..< 2 {
                    let service = homeserver.service()
                    let next = try await service.restorePersistedSession()
                    XCTAssertEqual(next, .removedByRing(isNew: false), name)
                    // The wallet's start, and saving a profile that was being made.
                    await assertRemoved { try await service.ensureDispatchSession(secretKeyHex: Self.ringSecret) }
                    await assertRemoved { _ = try await service.signIn(secretKeyHex: Self.ringSecret) }
                }
                XCTAssertEqual(homeserver.signIns, 0, name)
                XCTAssertEqual(homeserver.ends, session == nil ? 0 : 1, name)

                var approved = try PaykitEnrollmentState.fresh(identity: identity, scopes: PaykitSdkEnrollmentSteps.scopes.recordKey)
                approved.appId = Data([5])
                approved.ringSession = "ring"
                try KeychainPaykitEnrollmentStateStore().save(approved)
                _ = try await homeserver.service().signIn(secretKeyHex: Self.ringSecret)
                let connected = try await homeserver.service().restorePersistedSession()
                XCTAssertEqual(connected, .restored(publicKey: identity), name)
            }
        }
    }

    /// Ring's approval tells that another installation signs, so Bitkit stays out after the next Revoke too.
    func testBitkitStaysOutAlsoAfterASecondRevoke() async throws {
        try isolatePaykitStorage()
        for hadApp in [false, true] {
            let identity = try linkFromRing {
                $0.isSignedElsewhere = true
                $0.appId = hadApp ? Data([4]) : nil
            }
            let homeserver = Homeserver()
            homeserver.refusal = Self.refused
            let first = try await homeserver.service().restorePersistedSession()
            XCTAssertEqual(first, .removedByRing(isNew: true))

            var approved = try PaykitEnrollmentState.fresh(identity: identity, scopes: PaykitSdkEnrollmentSteps.scopes.recordKey)
            approved.appId = Data([5])
            approved.ringSession = "ring"
            try PaykitRingSignInCalls.live(closeWallet: { _ in }).saveEnrollment(approved)
            _ = try await homeserver.service().signIn(secretKeyHex: Self.ringSecret)
            homeserver.stored = "new-secret"

            let second = try await homeserver.service().restorePersistedSession()
            XCTAssertEqual(second, .removedByRing(isNew: true))
            for _ in 0 ..< 2 {
                let next = try await homeserver.service().restorePersistedSession()
                XCTAssertEqual(next, .removedByRing(isNew: false))
            }
            XCTAssertEqual(homeserver.signIns, 1, "Only after the approval")
            XCTAssertEqual(homeserver.ends, 2)
        }
    }

    /// Nothing was revoked: Ring isn't asked again, and whoever has a request can still pay it.
    @MainActor
    func testSigningInAgainAfterASignOutGoesOnWithTheAppRingApproved() async throws {
        try isolatePaykitStorage()
        let identity = try linkFromRing { $0.appId = Data([4]); $0.ringSession = "ring" }
        try PaykitSentRequestFile.live.save([PaykitSentRequest(
            id: UUID(), payer: "a", sats: 1500, note: "", createdAt: Date(), expiresAt: nil, invoice: nil, address: nil,
            requestHash: Data([1]), status: .requested, appId: Data([4])
        )])
        let homeserver = Homeserver()
        let service = homeserver.service()
        _ = try await service.restorePersistedSession()
        await PaykitWalletService.shared.shutdown(identityLeaves: true)
        try await service.signOut()
        let left = try XCTUnwrap(KeychainPaykitEnrollmentStateStore().load())
        XCTAssertNil(left.ringSession)

        _ = try await PubkyProfileManager().signInWithRingIdentity(
            pubky: identity,
            askRing: { _ in
                XCTFail("Ring approved the app already")
                return .failed
            },
            adopt: { _ in
                _ = try await service.signIn(secretKeyHex: Self.ringSecret)
                return nil
            }
        )

        XCTAssertEqual(homeserver.signIns, 1)
        XCTAssertEqual(try KeychainPaykitEnrollmentStateStore().load(), left)
        XCTAssertEqual(try PaykitSentRequestFile.live.load().map(\.status), [.requested])
        let restored = try await homeserver.service().restorePersistedSession()
        XCTAssertEqual(restored, .restored(publicKey: identity))
    }

    /// Bitkit had no approved app when it was signed out. Paykit's answer could come too late to undo a sign-in with the shared key.
    @MainActor
    func testSigningInAgainAsksRingFirstWhereItApprovedNoApp() async throws {
        let identity = try linkFromRing(session: nil) { $0.isSignedElsewhere = true }
        for ending in [PaykitRingSignIn.Ending.cancelled, .signedIn] {
            var steps: [String] = []

            _ = try? await PubkyProfileManager().signInWithRingIdentity(
                pubky: identity,
                askRing: { _ in
                    steps.append("ask")
                    return ending
                },
                adopt: { _ in
                    steps.append("sign in")
                    return nil
                }
            )

            XCTAssertEqual(steps, ending == .signedIn ? ["ask", "sign in"] : ["ask"])
        }
    }

    /// Else its request could be paid once more.
    func testAPaymentMadeBeforeTheAccessWasTakenBackIsKnownAfterTheNextApproval() async throws {
        try isolatePaykitStorage()
        let identity = try linkFromRing { $0.appId = Data([4]); $0.ringSession = "ring" }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("paykit-refused-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let next = root.appendingPathComponent("paykit-ring")
        try FileManager.default.createDirectory(at: next, withIntermediateDirectories: true)
        let paid = PaykitMethodAttempt(
            attemptId: "paid", endpoint: "bolt11", payload: "invoice", amountValue: "1500", rail: .lightning, createdAtMs: 1, state: .paid
        )
        try PaykitMethodJournalFile.live.save([paid])
        let homeserver = Homeserver()
        homeserver.refusal = Self.refused
        _ = try await homeserver.service().restorePersistedSession()

        try PaykitRingRemoval.setStoreAside(
            of: KeychainPaykitEnrollmentStateStore().load(), for: (identity, next), ended: root.appendingPathComponent("ended")
        )

        let journal = PaykitMethodJournalFile(url: next.appendingPathComponent(PaykitMethodJournalFile.live.url.lastPathComponent))
        XCTAssertEqual(try journal.load(), [paid])
    }

    /// The Dispatch may still list the app, so whoever has a request can pay it.
    func testWhatBitkitSentBeforeTheAccessWasTakenBackStaysOpen() async throws {
        try isolatePaykitStorage()
        _ = try linkFromRing { $0.appId = Data([4]); $0.ringSession = "ring" }
        try PaykitSentRequestFile.live.save([PaykitSentRequest(
            id: UUID(), payer: "a", sats: 1500, note: "", createdAt: Date(), expiresAt: nil, invoice: nil, address: nil,
            requestHash: Data([1]), status: .requested, appId: Data([4])
        )])
        let homeserver = Homeserver()
        homeserver.refusal = Self.refused

        let result = try await homeserver.service().restorePersistedSession()

        XCTAssertEqual(result, .removedByRing(isNew: true))
        XCTAssertEqual(try PaykitSentRequestFile.live.load().map(\.status), [.requested])
    }

    /// Bitkit was closed after a sign-out ended the session, or before a sign-in had one. Nobody revoked anything.
    func testAnAppWithoutASessionGoesOnAsAfterASignOut() async throws {
        try isolatePaykitStorage()
        for change in [
            { $0.isSignedElsewhere = true }, { $0.ringSessionEnded = true }, { $0.ringSessionEnded = true; $0.isSignedElsewhere = true },
        ] as [(inout PaykitEnrollmentState) -> Void] {
            let identity = try linkFromRing(session: nil) {
                $0.appId = Data([4])
                change(&$0)
            }
            let marker = try KeychainPaykitEnrollmentStateStore().load()
            let homeserver = Homeserver()

            let restored = try await homeserver.service().restorePersistedSession()

            XCTAssertEqual(restored, .restored(publicKey: identity))
            XCTAssertEqual(homeserver.signIns, 1)
            XCTAssertEqual(homeserver.ends, 0)
            XCTAssertEqual(try KeychainPaykitEnrollmentStateStore().load(), marker)
        }
    }

    /// The approval is in, but Bitkit was closed before it signed in. The homeserver answers for the session Ring granted with it.
    func testAnApprovalByRingThatWasCutOffIsFinishedOnlyWhileItStands() async throws {
        try isolatePaykitStorage()
        let unproven = PubkyError.Identity(reason: "restore Pubky grant before revocation (HTTP 401)")
        for (refusal, endFailure, result) in [
            (nil, nil, nil), (.Transport(reason: "offline"), nil, .restorationDeferred), (Self.refused, unproven, .restorationFailed),
            (Self.refused, nil, .removedByRing(isNew: true)),
        ] as [(PubkyError?, PubkyError?, PubkyProfileManager.SessionInitializationResult?)] {
            let identity = try linkFromRing(session: nil) { $0.appId = Data([4]); $0.ringSession = "ring" }
            let homeserver = Homeserver()
            homeserver.stored = "ring"
            (homeserver.refusal, homeserver.endFailure) = (refusal, endFailure)

            let restored = try await homeserver.service().restorePersistedSession()

            XCTAssertEqual(restored, result ?? .restored(publicKey: identity))
            XCTAssertEqual(homeserver.signIns, refusal == nil ? 1 : 0, "\(restored)")
            let marker = try KeychainPaykitEnrollmentStateStore().load()
            XCTAssertEqual(marker?.isRemoved, result == .removedByRing(isNew: true))
        }
    }

    /// The first sign-in after the approval failed, or Bitkit was closed before it. The next one uses the key Ring shares again, and until
    /// then the user can have taken the approval back.
    func testTheFirstSignInAfterAnApprovalAsksOnceWhetherItStands() async throws {
        try isolatePaykitStorage()
        let unproven = PubkyError.Identity(reason: "restore Pubky grant before revocation (HTTP 401)")
        for (name, refusal, endFailure, asks, isRemoved) in [
            ("it stands", nil, nil, 1, false), ("no connection", .Transport(reason: "offline"), nil, 1, false),
            ("a refusal without proof", Self.refused, unproven, 1, false), ("taken back", Self.refused, nil, 1, true),
        ] as [(String, PubkyError?, PubkyError?, Int, Bool)] {
            _ = try linkFromRing(session: nil) { $0.appId = Data([4]); $0.ringSession = "ring" }
            let homeserver = Homeserver()
            homeserver.stored = "ring"
            (homeserver.refusal, homeserver.endFailure) = (refusal, endFailure)
            var failure: Error?

            do {
                _ = try await homeserver.service().signIn(secretKeyHex: Self.ringSecret)
            } catch {
                failure = error
            }

            XCTAssertEqual(failure == nil, refusal == nil, name)
            XCTAssertEqual(failure is PaykitRingRemoval.RemovedByRing, isRemoved, name)
            XCTAssertEqual(homeserver.asks, asks, name)
            XCTAssertEqual(homeserver.signIns, refusal == nil ? 1 : 0, name)
            XCTAssertEqual(try KeychainPaykitEnrollmentStateStore().load()?.isRemoved, isRemoved, name)
        }
    }

    /// Each tap may ask whether the session ended, as at a restore.
    func testEverySignInMayFindOutThatTheApprovalWasTakenBack() async throws {
        try isolatePaykitStorage()
        _ = try linkFromRing(session: nil) { $0.appId = Data([4]); $0.ringSession = "ring" }
        let homeserver = Homeserver()
        homeserver.stored = "ring"
        (homeserver.refusal, homeserver.endFailure) = (Self.refused, .Transport(reason: "offline"))
        let service = homeserver.service()
        for tap in 1 ... 2 {
            let session = try? await service.signIn(secretKeyHex: Self.ringSecret)
            XCTAssertNil(session)
            XCTAssertEqual(homeserver.ends, tap)
        }
        homeserver.endFailure = nil

        await assertRemoved { _ = try await service.signIn(secretKeyHex: Self.ringSecret) }
    }

    func testASignInAsksNothingAboutAPubkyThatRingDoesNotManageOrThatWasSignedOut() async throws {
        for (name, isLinked, change) in [
            ("made in Bitkit", false, { $0.appId = Data([4]); $0.isSignedElsewhere = true }), ("not managed", true, { $0.appId = Data([4]) }),
            ("signed out before", true, { $0.appId = Data([4]); $0.ringSessionEnded = true }),
        ] as [(String, Bool, (inout PaykitEnrollmentState) -> Void)] {
            _ = try linkFromRing(session: nil, change)
            if !isLinked {
                AdoptedPubkyReference.current = nil
            }
            let homeserver = Homeserver()
            homeserver.refusal = Self.refused

            _ = try await homeserver.service().signIn(secretKeyHex: Self.ringSecret)

            XCTAssertEqual(homeserver.asks, 0, name)
            XCTAssertEqual(homeserver.signIns, 1, name)
        }
    }

    /// The removal was kept without a connection, or Ring approved Bitkit while the pubky was signed in.
    func testASessionFromBeforeAnApprovalSaysNothingAboutTheAppRingApproved() async throws {
        try isolatePaykitStorage()
        for isRemoved in [true, false] {
            let identity = try linkFromRing {
                $0.appId = Data([4])
                $0.ringSession = "ring"
                $0.removedAppId = isRemoved ? Data([4]) : nil
            }
            var approved = try PaykitEnrollmentState.fresh(identity: identity, scopes: PaykitSdkEnrollmentSteps.scopes.recordKey)
            approved.appId = Data([5])
            approved.ringSession = "next-ring"
            try PaykitRingSignInCalls.live(closeWallet: { _ in }).saveEnrollment(approved)
            let homeserver = Homeserver()
            homeserver.refusal = Self.refused

            let restored = try await homeserver.service().restorePersistedSession()

            XCTAssertEqual(restored, .restored(publicKey: identity))
            XCTAssertEqual(try KeychainPaykitEnrollmentStateStore().load(), approved)
            try? FileManager.default.removeItem(at: PaykitRingWallet.pendingStorage)
        }
    }

    /// Ring approved Bitkit again while the homeserver was asked.
    func testAnEndedSessionMarksOnlyTheAppItBelongedToAsRemoved() async throws {
        try isolatePaykitStorage()
        let identity = try linkFromRing { $0.appId = Data([4]); $0.ringSession = "ring" }
        var approved = try PaykitEnrollmentState.fresh(identity: identity, scopes: PaykitSdkEnrollmentSteps.scopes.recordKey)
        approved.appId = Data([5])
        approved.ringSession = "next-ring"
        let homeserver = Homeserver()
        homeserver.refusal = Self.refused
        homeserver.onEnd = { try KeychainPaykitEnrollmentStateStore().save(approved) }

        let result = try await homeserver.service().restorePersistedSession()

        XCTAssertNotEqual(result, .removedByRing(isNew: true))
        XCTAssertEqual(try KeychainPaykitEnrollmentStateStore().load(), approved)
        XCTAssertEqual(homeserver.signIns, 0)
    }

    /// A phone whose clock was wrong got no proof once. The next session is another one.
    func testANewSessionIsAskedForItselfInTheSameStart() async throws {
        try isolatePaykitStorage()
        for signsOut in [false, true] {
            let identity = try linkFromRing { $0.appId = Data([4]); $0.ringSession = "ring" }
            let homeserver = Homeserver()
            (homeserver.refusal, homeserver.endFailure) = (Self.refused, .Identity(reason: "restore Pubky grant before revocation (HTTP 401)"))
            let service = homeserver.service()
            let unproven = try await service.restorePersistedSession()
            XCTAssertEqual(unproven, .restorationFailed)

            if signsOut {
                try await service.signOut()
                try Keychain.upsert(key: .paykitSession, data: Data("saved-secret".utf8))
            } else {
                homeserver.refusal = nil
                _ = try await service.signIn(secretKeyHex: Self.ringSecret)
                (homeserver.stored, homeserver.refusal) = ("new-secret", Self.refused)
            }
            homeserver.endFailure = nil

            await assertRemoved {
                if signsOut {
                    guard case .removedByRing = try await service.restorePersistedSession() else { return }
                    throw PaykitRingRemoval.RemovedByRing()
                }
                _ = try await service.reauthenticate(expectedIdentity: identity)
            }
            XCTAssertEqual(homeserver.ends, 2)
        }
    }

    /// The pubky stays signed in after a refusal nobody could prove. Then its session is accepted once more, or Ring approves a new app.
    func testARefusalWithoutProofHidesNoLaterRevoke() async throws {
        try isolatePaykitStorage()
        for isApprovedAnew in [false, true] {
            let identity = try linkFromRing { $0.appId = Data([4]); $0.ringSession = "ring" }
            let homeserver = Homeserver()
            let service = homeserver.service()
            _ = try await service.restorePersistedSession()
            func assertNotSignedIn(ends: Int, _ line: UInt = #line) async {
                do {
                    _ = try await service.reauthenticate(expectedIdentity: identity)
                    XCTFail("Nothing is proven", line: line)
                } catch {
                    XCTAssertTrue(error is PubkyError, "\(error)", line: line)
                }
                XCTAssertEqual(homeserver.ends, ends, line: line)
            }
            (homeserver.refusal, homeserver.endFailure) = (Self.refused, .Identity(reason: "restore Pubky grant before revocation (HTTP 401)"))
            await assertNotSignedIn(ends: 1)
            await assertNotSignedIn(ends: 1)

            if isApprovedAnew {
                var approved = try PaykitEnrollmentState.fresh(identity: identity, scopes: PaykitSdkEnrollmentSteps.scopes.recordKey)
                approved.appId = Data([5])
                approved.ringSession = "next-ring"
                try PaykitRingSignInCalls.live(closeWallet: { _ in }).saveEnrollment(approved)
                homeserver.stored = "next-ring"
            } else {
                (homeserver.refusal, homeserver.signInFailure) = (nil, .Transport(reason: "offline"))
                await assertNotSignedIn(ends: 1)
            }

            (homeserver.refusal, homeserver.endFailure) = (Self.refused, nil)
            await assertRemoved { _ = try await service.reauthenticate(expectedIdentity: identity) }
            XCTAssertEqual(homeserver.ends, 2)
            XCTAssertEqual(homeserver.signIns, 0)
        }
    }

    func testAStartAsksTheHomeserverOnlyOnceForTheStoredSession() async throws {
        try isolatePaykitStorage()
        for endFailure in [nil, PubkyError.Transport(reason: "offline")] {
            _ = try linkFromRing { $0.appId = Data([4]); $0.ringSession = "ring" }
            let homeserver = Homeserver()
            (homeserver.refusal, homeserver.endFailure) = (Self.refused, endFailure)

            let result = try await homeserver.service().restorePersistedSession()

            XCTAssertEqual(result, endFailure == nil ? .removedByRing(isNew: true) : .restorationDeferred)
            XCTAssertEqual(homeserver.asks, 1)
        }
    }

    func testASignOutUnderWayAsksNothingMoreAboutTheSession() async throws {
        try isolatePaykitStorage()
        _ = try linkFromRing { $0.appId = Data([4]); $0.ringSession = "ring" }
        let (gate, asks) = (Gate(), Count())
        let (queued, queue) = AsyncStream.makeStream(of: Void.self)
        let service = PubkySessionService(backend: .stub(
            importSession: { secret, _ in
                asks.add()
                if asks.value == 1 {
                    await gate.pass()
                }
                return Self.ringSession(secret)
            },
            queuedSignInChange: { queue.yield() }
        ))
        let restore = Task { try await service.restorePersistedSession() }
        await gate.waitUntilEntered()
        let signOut = Task { try await service.signOut() }
        await Self.first(queued)
        gate.open()

        _ = try await restore.value
        try await signOut.value

        XCTAssertEqual(asks.value, 1)
        XCTAssertEqual(try KeychainPaykitEnrollmentStateStore().load()?.isRemoved, false)
    }

    /// The app that was to come in the place of one whose store can't be read never came. An opening under way may still use the store.
    func testAnEndedSessionLeavesAnUnreadableStoreToTheNextApproval() async throws {
        try isolatePaykitStorage()
        let identity = try linkFromRing {
            $0.replaced = .init(reference: Data(repeating: 9, count: 16), appId: Data([4]))
            $0.isSignedElsewhere = true
        }
        try FileManager.default.createDirectory(at: Env.paykitStorage, withIntermediateDirectories: true)
        let database = PaykitWalletStore.databaseUrl(in: Env.paykitStorage)
        try Data("damaged".utf8).write(to: database)
        var unfinished = PaykitMethodAttempt(
            attemptId: "unfinished", endpoint: "bolt11", payload: "invoice", amountValue: "1500", rail: .lightning, createdAtMs: 1,
            state: .submitting
        )
        unfinished.paysFor = PaykitIncomingRequest.ID(request: RequestId(payee: Data([1]), requestHash: Data([0xAB]))).journalKey
        try PaykitMethodJournalFile.live.save([unfinished])
        let homeserver = Homeserver()
        homeserver.refusal = Self.refused

        let result = try await homeserver.service().restorePersistedSession()

        XCTAssertEqual(result, .removedByRing(isNew: true))
        let marker = try KeychainPaykitEnrollmentStateStore().load()
        XCTAssertEqual(marker?.isRemoved, true)
        XCTAssertEqual(marker?.appId, Data([4]))
        XCTAssertEqual(try? Data(contentsOf: database), Data("damaged".utf8), "It stays where it is")

        var approved = try PaykitEnrollmentState.fresh(identity: identity, scopes: PaykitSdkEnrollmentSteps.scopes.recordKey)
        approved.appId = Data([5])
        approved.ringSession = "next-ring"
        try PaykitRingSignInCalls.live(closeWallet: { _ in }).saveEnrollment(approved)
        let checks = PaykitRingWallet.pendingStorage.appendingPathComponent(PaykitPaymentChecks.live.url.lastPathComponent)
        XCTAssertEqual(try PaykitPaymentChecks(url: checks).stored().map(\.attemptId), ["unfinished"])
    }

    /// Bitkit was closed after that store moved, before what goes on with it was copied back.
    func testAnEndedSessionLosesNothingOfAnUnreadableStoreWhoseMoveWasCutShort() async throws {
        try isolatePaykitStorage()
        let replaced = PaykitEnrollmentState.ReplacedApp(reference: Data(repeating: 9, count: 16), appId: Data([4]))
        let identity = try linkFromRing {
            $0.replaced = replaced
            $0.isSignedElsewhere = true
        }
        var unfinished = PaykitMethodAttempt(
            attemptId: "unfinished", endpoint: "bolt11", payload: "invoice", amountValue: "1500", rail: .lightning, createdAtMs: 1,
            state: .submitting
        )
        unfinished.paysFor = PaykitIncomingRequest.ID(request: RequestId(payee: Data([1]), requestHash: Data([0xAB]))).journalKey
        try PaykitMethodJournalFile.live.save([unfinished])
        try PaykitSentRequestFile.live.save([PaykitSentRequest(
            id: UUID(), payer: "a", sats: 1500, note: "", createdAt: Date(), expiresAt: nil, invoice: nil, address: nil,
            requestHash: Data([1]), status: .requested, appId: replaced.appId
        )])
        try FileManager.default.createDirectory(at: PaykitRingRemoval.endedStorage, withIntermediateDirectories: true)
        let old = PaykitRingRemoval.endedStorage.appendingPathComponent(replaced.reference.hex)
        try? FileManager.default.removeItem(at: old)
        try FileManager.default.moveItem(at: Env.paykitStorage, to: old)
        let homeserver = Homeserver()
        homeserver.refusal = Self.refused

        let result = try await homeserver.service().restorePersistedSession()

        XCTAssertEqual(result, .removedByRing(isNew: true))
        var approved = try PaykitEnrollmentState.fresh(identity: identity, scopes: PaykitSdkEnrollmentSteps.scopes.recordKey)
        approved.appId = Data([5])
        approved.ringSession = "next-ring"
        try PaykitRingSignInCalls.live(closeWallet: { _ in }).saveEnrollment(approved)
        let checks = PaykitRingWallet.pendingStorage.appendingPathComponent(PaykitPaymentChecks.live.url.lastPathComponent)
        XCTAssertEqual(try PaykitPaymentChecks(url: checks).stored().map(\.attemptId), ["unfinished"])
        // Its payer can still pay it, and the next app ends those that name an app before it.
        let sent = PaykitRingWallet.pendingStorage.appendingPathComponent(PaykitSentRequestFile.live.url.lastPathComponent)
        let requests = try PaykitSentRequestFile(url: sent).load()
        XCTAssertEqual(requests.map(\.status), [.requested])
        XCTAssertEqual(requests.map(\.appId), [nil])
    }

    func testOnlyAProvenRefusalSaysThatAnApprovalEnded() async {
        let unproven = PubkyError.Identity(reason: "restore Pubky grant before revocation (HTTP 401)")
        for (refusal, endFailure, isStanding, ends) in [
            (nil, nil, true, 0), (Self.refused, nil, false, 1), (Self.refused, unproven, nil, 1),
            (.Transport(reason: "offline"), nil, nil, 0), (.Identity(reason: "restore Pubky grant session (HTTP 404)"), nil, nil, 0),
        ] as [(PubkyError?, PubkyError?, Bool?, Int)] {
            let homeserver = Homeserver()
            homeserver.stored = "ring"
            (homeserver.refusal, homeserver.endFailure) = (refusal, endFailure)

            let answer = try? await homeserver.service().isRingSessionStanding("ring", appId: Data([4]))

            XCTAssertEqual(answer, isStanding, "\(String(describing: refusal))")
            XCTAssertEqual(homeserver.ends, ends, "\(String(describing: refusal))")
        }
    }

    /// Ring takes back the access of every app at once, so also of the one an approval that waited was meant to replace.
    func testAnApprovalRingTookBackEndsTheAccessToItsPubky() async throws {
        try isolatePaykitStorage()
        let other = try PubkyProfileManager.publicKeyFromSecretKey(String(repeating: "0a", count: 32))
        for isSignedIn in [true, false] {
            for change in [
                { $0.appId = Data([4]); $0.ringSession = "ring" }, { $0.appId = Data([4]); $0.isSignedElsewhere = true },
                { $0.isSignedElsewhere = true }, { $0.appId = Data([4]); $0.removedAppId = Data([4]) },
            ] as [(inout PaykitEnrollmentState) -> Void] {
                let identity = try linkFromRing(change)
                if !isSignedIn {
                    AdoptedPubkyReference.current = nil
                }
                let marker = try KeychainPaykitEnrollmentStateStore().load()

                try await PaykitWalletService.keepEndedApproval(for: other) { _ in }
                XCTAssertEqual(try KeychainPaykitEnrollmentStateStore().load(), marker, "Another pubky's")

                try await PaykitWalletService.keepEndedApproval(for: identity) { _ in }
                XCTAssertTrue(try PaykitRingRemoval.needsApproval(for: identity))
                let kept = try KeychainPaykitEnrollmentStateStore().load()
                XCTAssertEqual(kept?.isRemoved, true)
                XCTAssertNil(kept?.ringSession)
                if marker?.isRemoved == true {
                    XCTAssertEqual(kept, marker)
                }
            }
        }
        try Keychain.delete(key: .paykitEnrollment)
        try await PaykitWalletService.keepEndedApproval(for: "pubky\(SharedPubkyKeychain.derivedPubky(fromSecretKeyHex: Self.ringSecret))") {
            _ in XCTFail("Nothing to close")
        }
        XCTAssertNil(try KeychainPaykitEnrollmentStateStore().load())
    }

    /// The sign-in that found it ended goes by itself, as nothing can wait for its own end.
    func testAnApprovalThatEndedLeavesItsSignInToItself() async throws {
        try isolatePaykitStorage()
        try isolateKeychain(.paykitRingSignIn)
        let identity = try linkFromRing { $0.appId = Data([4]); $0.ringSession = "ring" }
        let signIn = PaykitRingSignInState(
            pubky: identity, reference: Data([1]), appId: Data([4]), returnNonce: "n", openedAt: Date(), capabilities: "", clientKey: Data(),
            clientSecretKey: "", authSecret: Data(), link: ""
        )
        try Keychain.upsert(key: .paykitRingSignIn, data: JSONEncoder().encode(signIn))

        try await PaykitWalletService.keepEndedApproval(for: identity) { _ in }

        XCTAssertEqual(try KeychainPaykitEnrollmentStateStore().load()?.isRemoved, true)
        XCTAssertTrue(try Keychain.exists(key: .paykitRingSignIn))
    }

    /// As without a connection, or on a phone whose clock is wrong: that one is refused like an ended session, and so is ending it.
    func testWithoutProofThatTheSessionEndedItStaysAndNothingSignsIn() async throws {
        let unproven = PubkyError.Identity(reason: "restore Pubky grant before revocation (HTTP 401)")
        for (refusal, endFailure, result, ends) in [
            (Self.refused, unproven, .restorationFailed, 1),
            (Self.refused, .Transport(reason: "offline"), .restorationDeferred, 1),
            (.Identity(reason: "restore Pubky grant session (authentication failure)"), nil, .restorationFailed, 0),
            (.Identity(reason: "restore Pubky grant session (HTTP 404)"), nil, .restorationFailed, 0),
            (.Transport(reason: "restore Pubky grant session (HTTP 503)"), nil, .restorationDeferred, 0),
        ] as [(PubkyError, PubkyError?, PubkyProfileManager.SessionInitializationResult, Int)] {
            let identity = try linkFromRing { $0.appId = Data([4]); $0.ringSession = "ring" }
            let marker = try KeychainPaykitEnrollmentStateStore().load()
            let homeserver = Homeserver()
            (homeserver.refusal, homeserver.endFailure) = (refusal, endFailure)

            for start in 1 ... 2 {
                let service = homeserver.service()
                let restored = try await service.restorePersistedSession()
                XCTAssertEqual(restored, result, "\(refusal)")
                let again = try await service.restorePersistedSession()
                XCTAssertNotEqual(again, .restored(publicKey: identity), "\(refusal)")
                do {
                    try await service.ensureDispatchSession(secretKeyHex: Self.ringSecret)
                    XCTFail("Nothing signs in: \(refusal)")
                } catch is PubkyError {}
                XCTAssertEqual(homeserver.ends, ends * start, "Once in each start: \(refusal)")
            }

            XCTAssertEqual(homeserver.signIns, 0, "\(refusal)")
            XCTAssertEqual(try Keychain.loadString(key: .paykitSession), "saved-secret", "\(refusal)")
            XCTAssertEqual(try KeychainPaykitEnrollmentStateStore().load(), marker, "\(refusal)")
            homeserver.refusal = nil
            let restored = try await homeserver.service().restorePersistedSession()
            XCTAssertEqual(restored, .restored(publicKey: identity), "The clock is right again, or the connection is back")
        }
    }

    /// "Reconnect" asks the homeserver once more in the same start of the app, and Ring only once that proves the end.
    func testATapAsksAgainWhetherTheSessionEnded() async throws {
        try isolatePaykitStorage()
        _ = try linkFromRing { $0.appId = Data([4]); $0.ringSession = "ring" }
        let homeserver = Homeserver()
        (homeserver.refusal, homeserver.endFailure) = (Self.refused, .Identity(reason: "restore Pubky grant before revocation (HTTP 401)"))
        let service = homeserver.service()

        for (isAsked, ends) in [(false, 1), (false, 1), (true, 2), (false, 2), (true, 3)] {
            let unproven = try await service.restorePersistedSession(isAsked: isAsked)
            XCTAssertEqual(unproven, .restorationFailed)
            XCTAssertEqual(homeserver.ends, ends)
        }
        homeserver.refusal = .Transport(reason: "offline")
        let offline = try await service.restorePersistedSession(isAsked: true)
        XCTAssertEqual(offline, .restorationDeferred)
        XCTAssertEqual(homeserver.ends, 3, "Nothing was refused")
        XCTAssertEqual(try Keychain.loadString(key: .paykitSession), "saved-secret")

        (homeserver.refusal, homeserver.endFailure) = (Self.refused, nil)
        let proven = try await service.restorePersistedSession(isAsked: true)
        XCTAssertEqual(proven, .removedByRing(isNew: false), "Ring opens, so there is nothing to tell")
        XCTAssertEqual(homeserver.signIns, 0)
        XCTAssertNil(try Keychain.loadString(key: .paykitSession))
    }

    func testAPubkyRingDoesNotManageSignsInAgainByItself() async throws {
        for isLinked in [true, false] {
            let identity = try linkFromRing {
                // Of a pubky Bitkit signs for itself, another phone may do it by now.
                $0.isSignedElsewhere = isLinked ? nil : true
            }
            if !isLinked {
                AdoptedPubkyReference.current = nil
                try Keychain.upsert(key: .pubkySecretKey, data: Data(Self.ringSecret.utf8))
            }
            let homeserver = Homeserver()
            homeserver.refusal = Self.refused

            let restored = try await homeserver.service().restorePersistedSession()

            XCTAssertEqual(restored, .restored(publicKey: identity))
            XCTAssertEqual(homeserver.signIns, 1)
            XCTAssertEqual(homeserver.ends, 0, "It could end a good session")
            XCTAssertEqual(try KeychainPaykitEnrollmentStateStore().load()?.isRemoved, false)
        }
    }

    /// The marker is that of the pubky before.
    func testAnotherPubkyThanTheOneRingManagesSignsInAgainByItself() async throws {
        let identity = try linkFromRing {
            $0.identity = "pubky\(Self.rawPublicKey)"
            $0.isSignedElsewhere = true
        }
        let homeserver = Homeserver()
        homeserver.refusal = Self.refused

        let restored = try await homeserver.service().restorePersistedSession()

        XCTAssertEqual(restored, .restored(publicKey: identity))
        XCTAssertEqual(homeserver.ends, 0)
    }

    /// A profile that is saved signs in again when the homeserver refuses it.
    func testAWriteThatWasRefusedSignsInAgainOnlyWhileTheSessionStands() async throws {
        try isolatePaykitStorage()
        let identity = try linkFromRing { $0.isSignedElsewhere = true }
        let homeserver = Homeserver()
        let service = homeserver.service()
        _ = try await service.restorePersistedSession()

        homeserver.refusal = .Transport(reason: "offline")
        do {
            _ = try await service.reauthenticate(expectedIdentity: identity)
            XCTFail("There is no connection")
        } catch PubkyError.Transport {}
        XCTAssertEqual(homeserver.signIns, 0)

        homeserver.refusal = Self.refused
        await assertRemoved { _ = try await service.reauthenticate(expectedIdentity: identity) }
        XCTAssertEqual(homeserver.signIns, 0)
        let session = await service.session
        XCTAssertNil(session)
        let next = try await homeserver.service().restorePersistedSession()
        XCTAssertEqual(next, .removedByRing(isNew: false))
    }

    /// It lacks a scope of a newer Bitkit.
    func testAStandingSessionOfAPubkyRingManagesIsReplaced() async throws {
        let identity = try linkFromRing { $0.isSignedElsewhere = true }
        let homeserver = Homeserver()
        let service = homeserver.service()
        _ = try await service.restorePersistedSession()

        let session = try await service.reauthenticate(expectedIdentity: identity)

        XCTAssertEqual(session.sessionSecret, "new-secret")
        XCTAssertEqual(homeserver.signIns, 1)
        XCTAssertEqual(homeserver.ends, 1, "The one it replaced")
    }

    /// The secret has the grant's private key.
    func testNoSessionSecretStaysInMemoryAfterAWipe() async throws {
        try Keychain.upsert(key: .paykitSession, data: Data("saved-secret".utf8))
        let service = PubkySessionService(backend: .stub(importSession: { secret, _ in Self.grantSession(secret: secret) }))
        _ = try await service.restorePersistedSession()

        await service.resetForWalletWipe()

        var held = ""
        dump(service, to: &held)
        XCTAssertTrue(held.contains("teardownEpoch"), "Its properties are in there")
        XCTAssertFalse(held.contains("saved-secret"))
    }

    func testSignOutDuringRestoreDoesNotPersistSession() async throws {
        try Keychain.upsert(key: .paykitSession, data: Data("saved-secret".utf8))
        let gate = Gate()
        let (queued, queue) = AsyncStream.makeStream(of: Void.self)
        let service = PubkySessionService(backend: .stub(
            importSession: { secret, _ in
                await gate.pass()
                return Self.grantSession(secret: secret)
            },
            queuedSignInChange: { queue.yield() }
        ))

        let restore = Task { try await service.restorePersistedSession() }
        await gate.waitUntilEntered()
        // The sign-out voids the restore at once and waits for its turn.
        let signOut = Task { try await service.signOut() }
        await Self.first(queued)
        gate.open()

        let result = try await restore.value
        try await signOut.value
        XCTAssertEqual(result, .restorationFailed)
        XCTAssertNil(try Keychain.loadString(key: .paykitSession))
        let session = await service.session
        XCTAssertNil(session)
    }

    func testWalletWipeDuringSignInDoesNotPersistSession() async throws {
        let gate = Gate()
        let service = PubkySessionService(backend: .stub(signIn: { _ in
            await gate.pass()
            return Self.grantSession(secret: "new-secret")
        }))

        let signIn = Task { try await service.signIn(secretKeyHex: "secret-key") }
        await gate.waitUntilEntered()
        await service.resetForWalletWipe()
        gate.open()

        do {
            _ = try await signIn.value
            XCTFail("A sign-in that a wipe overtook must not activate")
        } catch PubkyServiceError.identityChanged {}
        XCTAssertNil(try Keychain.loadString(key: .paykitSession))
        XCTAssertNil(try Keychain.loadString(key: .pubkySecretKey))
        let session = await service.session
        XCTAssertNil(session)
    }

    func testNothingSignsInOrPersistsDuringAProfileTeardown() async throws {
        let gate = Gate()
        let service = PubkySessionService(backend: .stub(signIn: { _ in
            await gate.pass()
            return Self.grantSession(secret: "new-secret")
        }))

        let racing = Task { try await service.signIn(secretKeyHex: "secret-key") }
        await gate.waitUntilEntered()
        await service.beginProfileTeardown()
        gate.open()
        do {
            _ = try await racing.value
            XCTFail("A sign-in a teardown overtook must not activate")
        } catch PubkyServiceError.identityChanged {}

        do {
            try await service.ensureDispatchSession(secretKeyHex: "secret-key")
            XCTFail("A wallet start during a teardown must not sign in")
        } catch PubkyServiceError.identityChanged {}
        let isRunning = await service.isTeardownRunning
        XCTAssertTrue(isRunning, "The Paykit wallet opens nothing while it runs")
        XCTAssertNil(try Keychain.loadString(key: .paykitSession))
        XCTAssertNil(try Keychain.loadString(key: .pubkySecretKey))
        let session = await service.session
        XCTAssertNil(session)

        await service.endProfileTeardown()
        gate.open()
        try Keychain.upsert(key: .pubkySecretKey, data: Data("secret-key".utf8))
        try await service.ensureDispatchSession(secretKeyHex: "secret-key")
        XCTAssertEqual(try Keychain.loadString(key: .paykitSession), "new-secret")
    }

    func testSignInStartedWhileAWipeRunsDoesNotPersistSession() async throws {
        let service = PubkySessionService(backend: .stub(signIn: { _ in Self.grantSession(secret: "new-secret") }))
        await service.resetForWalletWipe(isWiping: true)

        do {
            _ = try await service.signIn(secretKeyHex: "secret-key")
            XCTFail("A sign-in during a wipe must not activate")
        } catch PubkyServiceError.identityChanged {}
        XCTAssertNil(try Keychain.loadString(key: .paykitSession))
        XCTAssertNil(try Keychain.loadString(key: .pubkySecretKey))
        let isWiping = await service.isTeardownRunning
        XCTAssertTrue(isWiping, "The Paykit wallet opens nothing during a wipe")

        await service.resetForWalletWipe()
        let isDone = await service.isTeardownRunning
        XCTAssertFalse(isDone)
        _ = try await service.signIn(secretKeyHex: "secret-key")
        XCTAssertEqual(try Keychain.loadString(key: .paykitSession), "new-secret")
    }

    @MainActor
    func testTryAgainOpensTheWalletOfAProfileThatCouldntBeSignedIn() async throws {
        final class Profile: PubkyProfileManager {
            let service: PubkySessionService

            init(_ service: PubkySessionService) {
                self.service = service
                super.init()
            }

            override func restoreSessionIfNeeded(
                hasStoredIdentity _: () throws -> Bool, initializeSession _: @escaping @Sendable () async throws -> SessionInitializationResult
            ) async {
                await super.restoreSessionIfNeeded(
                    hasStoredIdentity: { true }, initializeSession: { [service] in try await service.restorePersistedSession() }
                )
            }

            override func loadProfile() async {}
        }
        let (isOnline, starts) = (OSAllocatedUnfairLock(initialState: false), Count())
        let service = PubkySessionService(backend: .stub(
            importSession: { secret, _ in
                guard isOnline.withLock({ $0 }) else { throw PubkyError.Transport(reason: "offline") }
                return Self.grantSession(secret: secret)
            },
            startPaykitWallet: { starts.add() }
        ))
        try Keychain.upsert(key: .paykitSession, data: Data("saved-secret".utf8))
        let profile = Profile(service)
        await profile.initialize { try await service.restorePersistedSession() }
        XCTAssertTrue(profile.isProfileSignInDeferred)
        XCTAssertEqual(starts.value, 0)

        isOnline.withLock { $0 = true }
        await profile.openUnreachedWallet { XCTFail("Without the sign-in this may not open it") }

        XCTAssertFalse(profile.isProfileSignInDeferred)
        XCTAssertEqual(starts.value, 1)
    }

    @MainActor
    func testSignInStartsThePaykitWalletWhetherOrNotTheNodeRuns() async throws {
        let savedStart = PubkyProfileManager.startPaykitWallet
        defer { PubkyProfileManager.startPaykitWallet = savedStart }
        var starts = 0
        PubkyProfileManager.startPaykitWallet = { starts += 1 }
        XCTAssertFalse(LightningService.shared.isRunning)
        let service = PubkySessionService(backend: .stub(
            signIn: { _ in Self.grantSession(secret: "new-secret") },
            startPaykitWallet: { await PubkyProfileManager.startPaykitWallet() }
        ))

        _ = try await service.signIn(secretKeyHex: "secret-key")

        XCTAssertEqual(starts, 1)

        _ = try await service.signIn(secretKeyHex: "secret-key", startsPaykitWallet: false)
        XCTAssertEqual(starts, 1, "Its caller starts the wallet and waits for the answer")
    }

    func testASignOutDuringTheHopToTheMainActorFailsTheSignIn() async throws {
        let gate = Gate()
        let calls = CallLog()
        let (queued, queue) = AsyncStream.makeStream(of: Void.self)
        let service = PubkySessionService(backend: .stub(
            signIn: { _ in Self.grantSession(secret: "new-secret") },
            activateCachedIdentity: { _, _ in await gate.pass() },
            startPaykitWallet: { await calls.record("start") },
            queuedSignInChange: { queue.yield() }
        ))

        let signIn = Task { try await service.signIn(secretKeyHex: "secret-key") }
        await gate.waitUntilEntered()
        let signOut = Task { try await service.signOut() }
        await Self.first(queued)
        gate.open()

        do {
            _ = try await signIn.value
            XCTFail("A sign-in that a sign-out overtook must not report an active session")
        } catch PubkyServiceError.identityChanged {}
        try await signOut.value
        let session = await service.session
        XCTAssertNil(session)
        XCTAssertNil(try Keychain.loadString(key: .paykitSession))
        let recorded = await calls.entries
        XCTAssertEqual(recorded, [])
    }

    func testASignOutDuringTheDispatchSignInNeitherActivatesNorStartsPaykit() async throws {
        let gate = Gate()
        let calls = CallLog()
        let service = PubkySessionService(backend: .stub(
            signIn: { _ in
                await gate.pass()
                return Self.grantSession(secret: "new-secret")
            },
            startPaykitWallet: { await calls.record("start") }
        ))

        try Keychain.upsert(key: .pubkySecretKey, data: Data("secret-key".utf8))
        let ensure = Task { try await service.ensureDispatchSession(secretKeyHex: "secret-key") }
        await gate.waitUntilEntered()
        // What a sign-out does before it shuts the Paykit wallet down.
        await service.invalidatePendingWork()
        gate.open()

        do {
            try await ensure.value
            XCTFail("A dispatch sign-in that a sign-out overtook must not activate")
        } catch PubkyServiceError.identityChanged {}
        let session = await service.session
        XCTAssertNil(session)
        XCTAssertNil(try Keychain.loadString(key: .paykitSession))
        let recorded = await calls.entries
        XCTAssertEqual(recorded, [])
    }

    func testTheDispatchSessionIsKeptOnlyForItsOwnIdentityHoldingEveryDispatchScope() async throws {
        let secretKeyHex = String(repeating: "01", count: 32)
        let ownKey = try PubkyProfileManager.publicKeyFromSecretKey(secretKeyHex)
        let scopes = PubkySessionService.dispatchCapabilities.split(separator: ",")
        let reordered = scopes.reversed().joined(separator: ",")
        let signIns = CallLog()
        let service = PubkySessionService(backend: .stub(signIn: { _ in
            let count = await signIns.entries.count
            await signIns.record("signIn")
            // The first session lacks one Dispatch scope; the next holds them all, reordered among others.
            let capabilities = count == 0 ? String(scopes[0]) : "/pub/other/:rw,\(reordered)"
            return PubkyGrantSession(sessionSecret: "new-secret", publicKey: ownKey, clientId: "", capabilities: capabilities)
        }))

        _ = try await service.signIn(secretKeyHex: secretKeyHex)
        try await service.ensureDispatchSession(secretKeyHex: secretKeyHex)
        let afterMissingScope = await signIns.entries
        XCTAssertEqual(afterMissingScope.count, 2, "Its own identity's session missing a Dispatch scope is replaced")

        try await service.ensureDispatchSession(secretKeyHex: secretKeyHex)
        let afterOwn = await signIns.entries
        XCTAssertEqual(afterOwn.count, 2, "Its own identity's session holding every Dispatch scope, in any order, is kept")

        do {
            try await service.ensureDispatchSession(secretKeyHex: String(repeating: "02", count: 32))
            XCTFail("Another identity's session is never replaced")
        } catch PubkyServiceError.identityChanged {}
        let afterOther = await signIns.entries
        XCTAssertEqual(afterOther.count, 2, "Another identity's session is never replaced")
    }

    func testADispatchSignInRevokesTheGrantItReplaces() async throws {
        let secretKeyHex = String(repeating: "01", count: 32)
        let ownKey = try PubkyProfileManager.publicKeyFromSecretKey(secretKeyHex)
        let calls = CallLog()
        let service = PubkySessionService(backend: .stub(signIn: { _ in
            let count = await calls.entries.filter { $0.hasPrefix("signIn") }.count
            await calls.record("signIn \(count)")
            let capabilities = count == 0 ? "" : PubkySessionService.dispatchCapabilities
            return PubkyGrantSession(sessionSecret: "secret-\(count)", publicKey: ownKey, clientId: "", capabilities: capabilities)
        }, revoke: { secret in
            await calls.record("revoke \(secret)")
        }))

        _ = try await service.signIn(secretKeyHex: secretKeyHex)
        try await service.ensureDispatchSession(secretKeyHex: secretKeyHex)

        let entries = await calls.entries
        XCTAssertEqual(entries, ["signIn 0", "signIn 1", "revoke secret-0"], "The replaced grant is revoked once the new one is current")
    }

    /// A service whose second sign-in replaces the first one's grant, with a hook in that sign-in and in the revoke.
    private func replacingService(
        calls: CallLog, revokeFails: Bool = false, onSecondSignIn: @escaping @Sendable (PubkySessionService) async -> Void = { _ in },
        onRevoke: @escaping @Sendable (PubkySessionService) async -> Void = { _ in }
    ) async throws -> (PubkySessionService, String) {
        let secretKeyHex = String(repeating: "01", count: 32)
        let ownKey = try PubkyProfileManager.publicKeyFromSecretKey(secretKeyHex)
        let holder = ServiceHolder()
        let service = PubkySessionService(backend: .stub(signIn: { _ in
            let count = await calls.entries.filter { $0.hasPrefix("signIn") }.count
            await calls.record("signIn \(count)")
            if count == 1, let service = await holder.service {
                await onSecondSignIn(service)
            }
            let capabilities = count == 0 ? "" : PubkySessionService.dispatchCapabilities
            return PubkyGrantSession(sessionSecret: "secret-\(count)", publicKey: ownKey, clientId: "", capabilities: capabilities)
        }, revoke: { secret in
            await calls.record("revoke \(secret)")
            if let service = await holder.service {
                await onRevoke(service)
            }
            if revokeFails {
                throw CancellationError()
            }
        }))
        await holder.set(service)
        return (service, secretKeyHex)
    }

    func testAFailedRevokeLeavesTheNewDispatchSessionCurrent() async throws {
        let calls = CallLog()
        let (service, secretKeyHex) = try await replacingService(calls: calls, revokeFails: true)
        _ = try await service.signIn(secretKeyHex: secretKeyHex)

        try await service.ensureDispatchSession(secretKeyHex: secretKeyHex)

        let session = await service.session
        XCTAssertEqual(session?.sessionSecret, "secret-1")
        let entries = await calls.entries
        XCTAssertEqual(entries, ["signIn 0", "signIn 1", "revoke secret-0"])
    }

    func testATeardownDuringTheRevokeFailsTheSignInButTheReplacedGrantIsStillRevoked() async throws {
        let calls = CallLog()
        let (service, secretKeyHex) = try await replacingService(calls: calls, onRevoke: { await $0.holdForWalletWipe() })
        _ = try await service.signIn(secretKeyHex: secretKeyHex)

        do {
            try await service.ensureDispatchSession(secretKeyHex: secretKeyHex)
            XCTFail("A teardown during the revoke owns the state")
        } catch PubkyServiceError.identityChanged {}

        let entries = await calls.entries
        XCTAssertEqual(entries, ["signIn 0", "signIn 1", "revoke secret-0"])
        await service.resetForWalletWipe()
    }

    func testASignInATeardownStopsBeforeItsSessionTakesOverRevokesNothing() async throws {
        let calls = CallLog()
        let (service, secretKeyHex) = try await replacingService(calls: calls, onSecondSignIn: { await $0.holdForWalletWipe() })
        _ = try await service.signIn(secretKeyHex: secretKeyHex)

        do {
            try await service.ensureDispatchSession(secretKeyHex: secretKeyHex)
            XCTFail("A teardown before activation stops the sign-in")
        } catch PubkyServiceError.identityChanged {}

        let entries = await calls.entries
        XCTAssertEqual(entries, ["signIn 0", "signIn 1"], "The old grant was never replaced, so it is not revoked")
        await service.resetForWalletWipe()
    }

    func testARestoreAsksOnlyForThePaykitScopeEveryV01SessionHolds() {
        XCTAssertEqual(PubkySessionService.restoreCapabilities, "/pub/paykit/:rw")
        XCTAssertTrue(PubkySessionService.sessionCapabilities.hasPrefix("/pub/paykit/:rw,"), "Sessions Bitkit creates still restore")
    }

    func testAQueuedDispatchSignInNeverOverwritesANewerIdentity() async throws {
        let ownKey = String(repeating: "01", count: 32)
        let newerKey = String(repeating: "02", count: 32)
        let newerIdentity = try PubkyProfileManager.publicKeyFromSecretKey(newerKey)
        let gate = Gate()
        let signIns = CallLog()
        let (queued, queue) = AsyncStream.makeStream(of: Void.self)
        let service = PubkySessionService(backend: .stub(
            signIn: { key in
                await signIns.record(key)
                await gate.pass()
                let publicKey = try PubkyProfileManager.publicKeyFromSecretKey(key)
                return PubkyGrantSession(sessionSecret: "\(key)-secret", publicKey: publicKey, clientId: "", capabilities: "")
            },
            queuedSignInChange: { queue.yield() }
        ))

        let newer = Task { try await service.signIn(secretKeyHex: newerKey) }
        await gate.waitUntilEntered()
        let ensure = Task { try await service.ensureDispatchSession(secretKeyHex: ownKey) }
        await Self.first(queued)
        gate.open()
        _ = try await newer.value

        do {
            try await ensure.value
            XCTFail("A Dispatch sign-in asked for another identity must not replace the newer one")
        } catch PubkyServiceError.identityChanged {}
        let session = await service.session
        XCTAssertTrue(PubkyPublicKeyFormat.matches(session?.publicKey, newerIdentity))
        XCTAssertEqual(try Keychain.loadString(key: .paykitSession), "\(newerKey)-secret")
        let recorded = await signIns.entries
        XCTAssertEqual(recorded, [newerKey], "The voided change called no backend")
    }

    func testAReauthenticationOutlivesAnActivationOfTheSameIdentity() async throws {
        let key = String(repeating: "01", count: 32)
        let identity = try PubkyProfileManager.publicKeyFromSecretKey(key)
        let gate = Gate()
        let signIns = CallLog()
        let (queued, queue) = AsyncStream.makeStream(of: Void.self)
        let service = PubkySessionService(backend: .stub(
            signIn: { _ in
                let count = await signIns.entries.count
                await signIns.record("signIn")
                if count == 1 {
                    await gate.pass()
                }
                return PubkyGrantSession(sessionSecret: "secret-\(count)", publicKey: identity, clientId: "", capabilities: "")
            },
            queuedSignInChange: { queue.yield() }
        ))
        _ = try await service.signIn(secretKeyHex: key)

        let activation = Task { try await service.signIn(secretKeyHex: key) }
        await gate.waitUntilEntered()
        let reauthentication = Task { try await service.reauthenticate(expectedIdentity: identity, secretKeyHex: { key }) }
        // The activation queued behind the first sign-in's finished turn, then the reauthentication behind it.
        await Self.first(queued)
        await Self.first(queued)
        gate.open()
        _ = try await activation.value

        let session = try await reauthentication.value
        XCTAssertEqual(session.sessionSecret, "secret-2", "The same identity's activation leaves it to run")
        XCTAssertEqual(try Keychain.loadString(key: .paykitSession), "secret-2")
    }

    func testARestoreQueuedDuringATeardownNeverReportsRestored() async throws {
        let gate = Gate()
        let (queued, queue) = AsyncStream.makeStream(of: Void.self)
        let service = PubkySessionService(backend: .stub(
            signIn: { _ in
                await gate.pass()
                return Self.grantSession(secret: "saved-secret")
            },
            queuedSignInChange: { queue.yield() }
        ))
        let signIn = Task { try await service.signIn(secretKeyHex: "secret-key") }
        await gate.waitUntilEntered()
        let restore = Task { try await service.restorePersistedSession() }
        await Self.first(queued)
        await service.beginProfileTeardown()
        gate.open()
        _ = try? await signIn.value

        do {
            let result = try await restore.value
            XCTFail("A restore that a teardown overtook reported \(result)")
        } catch PubkyServiceError.identityChanged {}
    }

    func testARestoreDuringATeardownNeverTakesItsFastPath() async throws {
        let service = PubkySessionService(backend: .stub(signIn: { _ in Self.grantSession(secret: "saved-secret") }))
        _ = try await service.signIn(secretKeyHex: "secret-key")
        await service.beginProfileTeardown()

        do {
            let result = try await service.restorePersistedSession()
            XCTFail("A restore during a teardown reported \(result)")
        } catch PubkyServiceError.identityChanged {}
    }

    func testADispatchSignInWithNoSessionNeedsTheStoredKey() async throws {
        let calls = CallLog()
        let service = PubkySessionService(backend: .stub(signIn: { _ in
            await calls.record("signIn")
            return Self.grantSession(secret: "new-secret")
        }))

        for stored in [nil, "other-key"] {
            if let stored {
                try Keychain.upsert(key: .pubkySecretKey, data: Data(stored.utf8))
            }
            do {
                try await service.ensureDispatchSession(secretKeyHex: "secret-key")
                XCTFail("A Dispatch sign-in for a key Bitkit doesn't hold must not sign in")
            } catch PubkyServiceError.identityChanged {}
        }
        try Keychain.upsert(key: .pubkySecretKey, data: Data("secret-key".utf8))
        AdoptedPubkyReference.current = (sourceApp: "ring", pubky: Self.rawPublicKey)
        do {
            try await service.ensureDispatchSession(secretKeyHex: "secret-key")
            XCTFail("The key of an identity held before the link must not sign in")
        } catch PubkyServiceError.identityChanged {}
        AdoptedPubkyReference.current = nil
        let recorded = await calls.entries
        XCTAssertEqual(recorded, [])
    }

    /// A close waits for the wallet's calls, and one that needs the session may wait for the restore at that moment.
    func testASignOutAWipeAndTheBackgroundCloseTheWalletWhileTheRestoreNeverAnswers() async throws {
        let identity = try PaykitWalletContacts.peer("pubky\(Self.rawPublicKey)")
        for close in ["sign-out", "wipe", "background"] {
            try Keychain.upsert(key: .paykitSession, data: Data("saved-secret".utf8))
            let gate = Gate()
            let service = PubkySessionService(backend: .stub(importSession: { secret, _ in
                await gate.pass()
                return Self.grantSession(secret: secret)
            }))
            let restore = Task { try? await service.restorePersistedSession() }
            await gate.waitUntilEntered()
            let refused = CallLog()
            let write: @Sendable (PaykitHomeserver) async -> Void = {
                do {
                    try await $0.put(identity: identity, path: "/pub/file", bytes: Data())
                } catch {
                    await refused.record("\(error)")
                }
            }
            let lifecycle = PaykitWalletLifecycle<PaykitHomeserver>(operations: .init(
                open: { .app(service, of: $0) },
                close: { _ in },
                identityLeaves: { await write($0) },
                feed: { homeserver, _ in await write(homeserver) },
                removeStore: {}
            ))
            await lifecycle.start()
            try await Task.sleep(for: .milliseconds(200))
            let early = await refused.entries
            XCTAssertEqual(early, [], "The write waits for the session")

            // A sign-out and a wipe give the stored session as long as they give the server to end it.
            let closed: Void? = await withDeadline(PubkySessionService.signOutDeadline() + .seconds(3)) {
                switch close {
                case "sign-out":
                    await service.beginProfileTeardown()
                    await service.invalidatePendingWork()
                    await lifecycle.shutdown(identityLeaves: true)
                    try? await service.signOut(by: .now.advanced(by: .milliseconds(200)))
                    await service.endProfileTeardown()
                case "wipe": try? await lifecycle.wipe()
                default: await lifecycle.pause()
                }
            }

            XCTAssertNotNil(closed, close)
            let writes = await refused.entries
            XCTAssertEqual(writes.count, close == "background" ? 1 : 2, close)
            gate.open()
            _ = await restore.value
        }
    }

    /// Only what the wallet of an identity that leaves still takes back, as its public payment details.
    func testTheLastCallsOfAnIdentityThatLeavesBeforeTheRestoreUseTheStoredSession() async throws {
        for close in ["sign-out", "wipe", "background"] {
            try Keychain.upsert(key: .paykitSession, data: Data("saved-secret".utf8))
            let gate = Gate()
            let imports = Count()
            let service = PubkySessionService(backend: .stub(importSession: { secret, _ in
                imports.add()
                // The restore never answers.
                if imports.value == 1 {
                    await gate.pass()
                }
                return Self.grantSession(secret: secret)
            }))
            let restore = Task { try? await service.restorePersistedSession() }
            await gate.waitUntilEntered()
            let secrets = CallLog()
            let ask: @Sendable (PaykitWalletSession) async -> Void = {
                await secrets.record($0.secret(for: Self.rawPublicKey) ?? "none")
            }
            let lifecycle = PaykitWalletLifecycle<PaykitWalletSession>(operations: .init(
                open: { PaykitWalletSession(service, of: $0) },
                close: { await ask($0) },
                feed: { _, _ in },
                removeStore: {}
            ))
            await lifecycle.start()

            switch close {
            case "sign-out":
                await service.beginProfileTeardown()
                await lifecycle.shutdown(identityLeaves: true, teardown: ask)
                await service.endProfileTeardown()
            case "wipe": try await lifecycle.wipe()
            default: await lifecycle.pause()
            }

            let used = await secrets.entries
            XCTAssertEqual(Set(used), [close == "background" ? "none" : "saved-secret"], close)
            XCTAssertEqual(imports.value, close == "background" ? 1 : 2, "Opened once for all of them: \(close)")
            gate.open()
            _ = await restore.value
        }
    }

    /// A sign-out first voids the sign-in changes, and can be one itself, before the wallet closes.
    func testNothingWaitsForTheSessionDuringATeardown() async throws {
        try Keychain.upsert(key: .paykitSession, data: Data("saved-secret".utf8))
        let gate = Gate()
        let service = PubkySessionService(backend: .stub(importSession: { secret, _ in
            await gate.pass()
            return Self.grantSession(secret: secret)
        }))
        let restore = Task { try? await service.restorePersistedSession() }
        await gate.waitUntilEntered()

        let before = Task { await service.restoredSessionSecret(for: Self.rawPublicKey, while: { true }) }
        try await Task.sleep(for: .milliseconds(100))
        await service.beginProfileTeardown()
        for wait in [before, Task { await service.restoredSessionSecret(for: Self.rawPublicKey, while: { true }) }] {
            let ended: Void? = await withDeadline(.seconds(3)) {
                let secret = await wait.value
                XCTAssertNil(secret)
            }
            XCTAssertNotNil(ended)
        }
        gate.open()
        _ = await restore.value
    }

    /// Without an answer, or while a sign-out runs, which closes the wallet itself, an open wallet learns nothing about its session.
    func testTheSessionOfAnOpenWalletIsAskedForOnlyOnceTheRestoreHadAnAnswer() async throws {
        try Keychain.upsert(key: .pubkySecretKey, data: Data("secret-key".utf8))
        try Keychain.upsert(key: .paykitSession, data: Data("saved-secret".utf8))
        let calls = CallLog()
        let isOnline = OSAllocatedUnfairLock(initialState: false)
        let service = PubkySessionService(backend: .stub(
            importSession: { _, _ in
                guard isOnline.withLock({ $0 }) else { throw PubkyError.Transport(reason: "offline") }
                throw PubkyError.AuthFailed(reason: "signed out")
            },
            signIn: { _ in
                await calls.record("signIn")
                throw PubkyError.AuthFailed(reason: "refused")
            }
        ))

        let deferred = try await service.restorePersistedSession()
        XCTAssertEqual(deferred, .restorationDeferred)
        do {
            try await service.ensureSessionOfOpenWallet(secretKeyHex: "secret-key")
            XCTFail("The stored session wasn't asked for yet")
        } catch is CancellationError {}
        var recorded = await calls.entries
        XCTAssertEqual(recorded, [])

        isOnline.withLock { $0 = true }
        let failed = try await service.restorePersistedSession()
        XCTAssertEqual(failed, .restorationFailed)
        do {
            try await service.ensureSessionOfOpenWallet(secretKeyHex: "secret-key")
            XCTFail("There is no session")
        } catch PubkyError.AuthFailed {}
        recorded = await calls.entries
        XCTAssertEqual(recorded, ["signIn", "signIn"])

        await service.beginProfileTeardown()
        do {
            try await service.ensureSessionOfOpenWallet(secretKeyHex: "secret-key")
            XCTFail("The sign-out runs")
        } catch is CancellationError {}
    }

    func testTheSessionOfAnOpenWalletNeedsTheDispatchPathsAfterTheSignInToo() async throws {
        try Keychain.upsert(key: .pubkySecretKey, data: Data("secret-key".utf8))
        let service = PubkySessionService(backend: .stub(signIn: { _ in Self.grantSession(secret: "new-secret") }))
        do {
            try await service.ensureSessionOfOpenWallet(secretKeyHex: "secret-key")
            XCTFail("The new session lacks them")
        } catch PubkyError.InvalidCapabilities {}
    }

    func testADispatchSignInForALinkedPubkyUsesTheSharedKeyAndKeepsNoCopy() async throws {
        let secretKeyHex = String(repeating: "01", count: 32)
        let pubky = try SharedPubkyKeychain.derivedPubky(fromSecretKeyHex: secretKeyHex)
        let service = PubkySessionService(backend: .stub(signIn: { _ in Self.grantSession(secret: "new-secret") }))
        // Under Bitkit's own source, the only one a test can write.
        SharedPubkyKeychain.publishOwn(pubky: pubky, secretKeyHex: secretKeyHex)
        AdoptedPubkyReference.current = (SharedPubkyKeychain.ownSourceApp, pubky)
        defer { SharedPubkyKeychain.removeOwn(pubky: pubky) }

        try await service.ensureDispatchSession(secretKeyHex: secretKeyHex)

        XCTAssertEqual(try Keychain.loadString(key: .paykitSession), "new-secret")
        XCTAssertNil(try Keychain.loadString(key: .pubkySecretKey))
    }

    /// Once a sign-out ended the session Ring granted, the app opens as every other enrolled one: only an answer that there is no
    /// session keeps it closed. The same answer closes the open wallet, see `PaykitWalletLifecycleTests`.
    func testAnAppRingApprovedOpensWithoutItsSessionUntilTheAnswerIsThatThereIsNone() async throws {
        let secretKeyHex = String(repeating: "01", count: 32)
        let pubky = try SharedPubkyKeychain.derivedPubky(fromSecretKeyHex: secretKeyHex)
        // Under Bitkit's own source, the only one a test can write.
        SharedPubkyKeychain.publishOwn(pubky: pubky, secretKeyHex: secretKeyHex)
        AdoptedPubkyReference.current = (SharedPubkyKeychain.ownSourceApp, pubky)
        defer { SharedPubkyKeychain.removeOwn(pubky: pubky) }
        try Keychain.upsert(key: .paykitSession, data: Data("saved-secret".utf8))
        let gate = Gate()
        let isOnline = OSAllocatedUnfairLock(initialState: false)
        let service = PubkySessionService(backend: .stub(
            importSession: { _, _ in
                await gate.pass()
                guard isOnline.withLock({ $0 }) else { throw PubkyError.Transport(reason: "offline") }
                throw PubkyError.AuthFailed(reason: "signed out")
            },
            signIn: { _ in throw PubkyError.AuthFailed(reason: "refused") }
        ))

        let launch = Task { try await service.restorePersistedSession() }
        await gate.waitUntilEntered()
        // Doesn't wait for the restore.
        try await PaykitWalletService.askForSession(secretKeyHex: secretKeyHex, service)
        gate.open()
        let deferred = try await launch.value
        XCTAssertEqual(deferred, .restorationDeferred)
        try await PaykitWalletService.askForSession(secretKeyHex: secretKeyHex, service)

        isOnline.withLock { $0 = true }
        let failed = try await service.restorePersistedSession()
        XCTAssertEqual(failed, .restorationFailed)
        do {
            try await PaykitWalletService.askForSession(secretKeyHex: secretKeyHex, service)
            XCTFail("There is no session")
        } catch PubkyError.AuthFailed {}
    }

    /// As when the node comes up while the sign-in with a pubky picked from Ring is failing.
    @MainActor
    func testAWalletStartBehindAFailedRingSignInKeepsNoCopyOfRingsKey() async throws {
        TeardownSeams.stub()
        defer { TeardownSeams.restore() }
        let secretKeyHex = String(repeating: "01", count: 32)
        let pubky = try SharedPubkyKeychain.derivedPubky(fromSecretKeyHex: secretKeyHex)
        let ringRecord: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: SharedPubkyKeychain.service,
            kSecAttrAccessGroup as String: Env.sharedKeychainGroup,
            kSecAttrAccount as String: "\(SharedPubkyKeychain.ringSourceApp):\(pubky)",
        ]
        SecItemDelete(ringRecord as CFDictionary)
        defer { SecItemDelete(ringRecord as CFDictionary) }
        let added = SecItemAdd(ringRecord.merging([kSecValueData as String: Data(secretKeyHex.utf8)]) { $1 } as CFDictionary, nil)
        XCTAssertEqual(added, errSecSuccess)
        let (ringSignIn, startSignIn, calls) = (Gate(), Gate(), CallLog())
        let (queued, queue) = AsyncStream.makeStream(of: Void.self)
        let service = PubkySessionService(backend: .stub(
            signIn: { _ in
                await calls.record("signIn")
                if await calls.entries.count == 1 {
                    await ringSignIn.pass()
                    throw URLError(.timedOut)
                }
                await startSignIn.pass()
                return Self.grantSession(secret: "new-secret")
            },
            revoke: { await calls.record("revoke \($0)") },
            queuedSignInChange: { queue.yield() }
        ))

        let adoption = Task {
            try await PubkyProfileManager().adoptRingIdentity(pubky: pubky, signIn: { key in
                do {
                    _ = try await service.signIn(secretKeyHex: key)
                } catch {
                    // `signInWithRingKey` looks up the identity record before it gives up; the queued start goes on meanwhile.
                    await startSignIn.waitUntilEntered()
                    throw error
                }
            })
        }
        await ringSignIn.waitUntilEntered()
        let start = Task { try await service.ensureDispatchSession(secretKeyHex: secretKeyHex) }
        await Self.first(queued)
        ringSignIn.open()
        let adopted = try? await adoption.value
        XCTAssertNil(adopted)
        XCTAssertNil(AdoptedPubkyReference.current, "The user sees a failed sign-in")
        startSignIn.open()
        _ = try? await start.value

        XCTAssertNil(try Keychain.loadString(key: .pubkySecretKey), "Ring's key is never kept as Bitkit's own")
        XCTAssertNil(try Keychain.loadString(key: .paykitSession))
        let recorded = await calls.entries
        XCTAssertEqual(recorded, ["signIn", "signIn", "revoke new-secret"], "No grant of a pubky nobody signed in with stays")
    }

    func testARingSignInThatEndsDuringTheClientSetupKeepsNoCopyOfRingsKey() async throws {
        let secretKeyHex = String(repeating: "01", count: 32)
        let pubky = try SharedPubkyKeychain.derivedPubky(fromSecretKeyHex: secretKeyHex)
        let gate = Gate()
        let service = PubkySessionService(backend: .stub(
            configureClient: { await gate.pass() },
            signIn: { _ in Self.grantSession(secret: "new-secret") },
            revoke: { _ in }
        ))
        // Under Bitkit's own source, the only one a test can write.
        SharedPubkyKeychain.publishOwn(pubky: pubky, secretKeyHex: secretKeyHex)
        AdoptedPubkyReference.current = (SharedPubkyKeychain.ownSourceApp, pubky)
        defer { SharedPubkyKeychain.removeOwn(pubky: pubky) }

        let start = Task { try await service.ensureDispatchSession(secretKeyHex: secretKeyHex) }
        await gate.waitUntilEntered()
        AdoptedPubkyReference.current = nil
        gate.open()

        do {
            try await start.value
            XCTFail("A sign-in whose reference is gone must not go on")
        } catch PubkyServiceError.identityChanged {}
        XCTAssertNil(try Keychain.loadString(key: .pubkySecretKey))
        XCTAssertNil(try Keychain.loadString(key: .paykitSession))
    }

    func testASignInCalledDuringAFailingSignOutIsRefused() async throws {
        let gate = Gate()
        let calls = CallLog()
        let service = PubkySessionService(backend: .stub(
            signIn: { key in
                await calls.record(key)
                return Self.grantSession(secret: "\(key)-secret")
            },
            revoke: { _ in
                await gate.pass()
                throw CancellationError()
            }
        ))
        _ = try await service.signIn(secretKeyHex: "first-key")
        let signOut = Task { try await service.signOut() }
        await gate.waitUntilEntered()

        do {
            _ = try await service.signIn(secretKeyHex: "during-key")
            XCTFail("A sign-in called while a sign-out runs must be refused")
        } catch PubkyServiceError.identityChanged {}
        gate.open()
        _ = try? await signOut.value

        let recorded = await calls.entries
        XCTAssertEqual(recorded, ["first-key"], "The refused sign-in never reached the homeserver")
    }

    func testARestoreAndAUserSignInQueuedBehindItBothComplete() async throws {
        try Keychain.upsert(key: .paykitSession, data: Data("saved-secret".utf8))
        let gate = Gate()
        let (queued, queue) = AsyncStream.makeStream(of: Void.self)
        let service = PubkySessionService(backend: .stub(
            importSession: { secret, _ in
                await gate.pass()
                return Self.grantSession(secret: secret)
            },
            signIn: { _ in Self.grantSession(secret: "sign-in-secret") },
            queuedSignInChange: { queue.yield() }
        ))
        let restore = Task { try await service.restorePersistedSession() }
        await gate.waitUntilEntered()
        let signIn = Task { try await service.signIn(secretKeyHex: "secret-key") }
        await Self.first(queued)
        gate.open()

        let restored = try await restore.value
        XCTAssertEqual(restored, try .restored(publicKey: XCTUnwrap(PubkyPublicKeyFormat.normalized(Self.rawPublicKey))))
        let session = try await signIn.value
        XCTAssertEqual(session.sessionSecret, "sign-in-secret", "The restore's activation never voids the sign-in after it")
        XCTAssertEqual(try Keychain.loadString(key: .paykitSession), "sign-in-secret", "The last activation wins")
    }

    func testATeardownDuringClientSetupStopsTheSignIn() async throws {
        let gate = Gate()
        let calls = CallLog()
        let service = PubkySessionService(backend: .stub(
            configureClient: { await gate.pass() },
            signIn: { _ in
                await calls.record("signIn")
                return Self.grantSession(secret: "new-secret")
            }
        ))
        let signIn = Task { try await service.signIn(secretKeyHex: "secret-key") }
        await gate.waitUntilEntered()
        await service.beginProfileTeardown()
        gate.open()

        do {
            _ = try await signIn.value
            XCTFail("A sign-in a teardown overtook during client setup must not reach the homeserver")
        } catch PubkyServiceError.identityChanged {}
        let recorded = await calls.entries
        XCTAssertEqual(recorded, [])
    }

    func testARegisteredSignUpActivatesAfterAnotherSignInAndTheLastWins() async throws {
        let service = PubkySessionService(backend: .stub(
            signIn: { _ in Self.grantSession(secret: "sign-in-secret") },
            signUp: { _, _, _ in Self.grantSession(secret: "signup-secret") }
        ))
        let identity = try await service.registerIdentity(secretKeyHex: "secret-key", homeserverPublicKey: Self.rawPublicKey, signupCode: nil)
        _ = try await service.signIn(secretKeyHex: "other-key")

        try await service.activateRegisteredIdentity(identity)
        XCTAssertEqual(try Keychain.loadString(key: .paykitSession), "signup-secret")
    }

    func testASignUpVoidedWhileItWaitedNeverReachesTheHomeserver() async throws {
        let gate = Gate()
        let calls = CallLog()
        let (queued, queue) = AsyncStream.makeStream(of: Void.self)
        let service = PubkySessionService(backend: .stub(
            signIn: { _ in
                await gate.pass()
                return Self.grantSession(secret: "sign-in-secret")
            },
            signUp: { _, _, _ in
                await calls.record("signUp")
                return Self.grantSession(secret: "signup-secret")
            },
            queuedSignInChange: { queue.yield() }
        ))
        let signIn = Task { try await service.signIn(secretKeyHex: "secret-key") }
        await gate.waitUntilEntered()
        let signUp = Task { try await service.signUp(secretKeyHex: "secret-key", homeserverPublicKey: Self.rawPublicKey, signupCode: "code") }
        await Self.first(queued)
        await service.beginProfileTeardown()
        gate.open()
        _ = try? await signIn.value

        do {
            _ = try await signUp.value
            XCTFail("A sign-up a teardown overtook must not activate")
        } catch PubkyServiceError.identityChanged {}
        let recorded = await calls.entries
        XCTAssertEqual(recorded, [], "Its signup code is never spent")
    }

    func testALaunchRestoreNeverReplacesTheDispatchSessionAskedWhileItRuns() async throws {
        try Keychain.upsert(key: .paykitSession, data: Data("saved-secret".utf8))
        let secretKeyHex = String(repeating: "01", count: 32)
        let ownKey = try PubkyProfileManager.publicKeyFromSecretKey(secretKeyHex)
        let gate = Gate()
        // The Dispatch sign-in either starts at once or waits for the restore; the test opens the restore after either.
        let (arrivals, arrived) = AsyncStream.makeStream(of: Void.self)
        let service = PubkySessionService(backend: .stub(
            importSession: { secret, _ in
                await gate.pass()
                // The saved session predates the Dispatch scopes.
                return PubkyGrantSession(sessionSecret: secret, publicKey: ownKey, clientId: "", capabilities: "/pub/bitkit.to/:rw")
            },
            signIn: { _ in
                arrived.yield()
                return PubkyGrantSession(
                    sessionSecret: "dispatch-secret", publicKey: ownKey, clientId: "", capabilities: PubkySessionService.dispatchCapabilities
                )
            },
            queuedSignInChange: { arrived.yield() }
        ))

        let restore = Task { try await service.restorePersistedSession() }
        await gate.waitUntilEntered()
        let ensure = Task { try await service.ensureDispatchSession(secretKeyHex: secretKeyHex) }
        for await _ in arrivals {
            break
        }
        gate.open()
        _ = try await restore.value
        try await ensure.value

        let session = await service.session
        XCTAssertEqual(session?.sessionSecret, "dispatch-secret", "The older session never replaces the Dispatch one")
        XCTAssertEqual(try Keychain.loadString(key: .paykitSession), "dispatch-secret")
    }

    func testTheDispatchSignInNeverStartsPaykitAgain() async throws {
        let calls = CallLog()
        let service = PubkySessionService(backend: .stub(
            signIn: { _ in Self.grantSession(secret: "new-secret") },
            startPaykitWallet: { await calls.record("start") }
        ))

        try Keychain.upsert(key: .pubkySecretKey, data: Data("secret-key".utf8))
        try await service.ensureDispatchSession(secretKeyHex: "secret-key")
        XCTAssertEqual(try Keychain.loadString(key: .paykitSession), "new-secret")
        let afterDispatch = await calls.entries
        XCTAssertEqual(afterDispatch, [], "The Paykit open that asked for the session is what starts the wallet")

        _ = try await service.signIn(secretKeyHex: "secret-key")
        let afterSignIn = await calls.entries
        XCTAssertEqual(afterSignIn, ["start"])
    }

    @MainActor
    func testASignInRightAfterTheWipeScopeReturnsSucceeds() async throws {
        let service = PubkySessionService(backend: .stub(signIn: { _ in Self.grantSession(secret: "new-secret") }))

        let events = TeardownEvents()
        try await AppReset.withPubkySessionsHeld(service, contacts: nil, stopPaykitWallet: {
            let isHeld = await service.isTeardownRunning
            events.record(isHeld ? "stop while held" : "stop")
        }) {
            events.record("body")
            do {
                _ = try await service.signIn(secretKeyHex: "secret-key")
                XCTFail("A sign-in during a wipe must not activate")
            } catch PubkyServiceError.identityChanged {}
        }
        XCTAssertEqual(events.take(), ["stop while held", "body"], "The Paykit wallet stops inside the hold, before any step")
        _ = try await service.signIn(secretKeyHex: "secret-key")
        XCTAssertEqual(try Keychain.loadString(key: .paykitSession), "new-secret")

        do {
            try await AppReset.withPubkySessionsHeld(service, contacts: nil, stopPaykitWallet: {}) { throw CancellationError() }
            XCTFail("expected the wipe attempt to fail")
        } catch is CancellationError {}

        _ = try await service.signIn(secretKeyHex: "secret-key")
        let session = await service.session
        XCTAssertEqual(session?.sessionSecret, "new-secret")

        do {
            try await AppReset.withPubkySessionsHeld(service, contacts: nil, stopPaykitWallet: {
                try? await Task.sleep(for: .seconds(60))
            }, timeout: .milliseconds(20)) {
                events.record("body")
            }
            XCTFail("A Paykit wallet that doesn't stop in time fails the attempt")
        } catch is WipeWaitTimeoutError {}
        XCTAssertEqual(events.take(), [], "No step runs after a stop that ran out")
        _ = try await service.signIn(secretKeyHex: "secret-key")
        let afterTimeout = await service.session
        XCTAssertEqual(afterTimeout?.sessionSecret, "new-secret", "A stop that ran out releases the hold too")
    }

    @MainActor
    func testTheWipeStopsSwapWorkAfterTheWalletAndASwapThatHangsFailsTheAttempt() async throws {
        let service = PubkySessionService(backend: .stub(signIn: { _ in Self.grantSession(secret: "session-secret") }))
        let events = TeardownEvents()

        try await AppReset.withPubkySessionsHeld(
            service, contacts: nil, stopPaykitWallet: { events.record("stop wallet") }, stopSwapWork: { events.record("stop swaps") }
        ) {
            events.record("body")
        }
        XCTAssertEqual(events.take(), ["stop wallet", "stop swaps", "body"], "Swap work stops before any step")

        do {
            try await AppReset.withPubkySessionsHeld(service, contacts: nil, stopPaykitWallet: {}, stopSwapWork: {
                try? await Task.sleep(for: .seconds(60))
            }, timeout: .milliseconds(20)) {
                events.record("body")
            }
            XCTFail("Swap work that doesn't stop in time fails the attempt")
        } catch is WipeWaitTimeoutError {}
        XCTAssertEqual(events.take(), [], "No step runs after a stop that ran out")
    }

    @MainActor
    func testTheWipeRemovesTheV01EndpointsWhileTheSessionStillExists() async throws {
        let service = PubkySessionService(backend: .stub(signIn: { _ in Self.grantSession(secret: "session-secret") }))
        _ = try await service.signIn(secretKeyHex: "secret-key")
        let events = TeardownEvents()

        try await AppReset.withPubkySessionsHeld(service, contacts: nil, removeV01Endpoints: {
            let session = await service.session
            let isHeld = await service.isTeardownRunning
            events.record("remove held=\(isHeld) session=\(session != nil)")
        }, stopPaykitWallet: {
            events.record("stop")
        }) {
            let session = await service.session
            events.record("body session=\(session != nil)")
        }

        XCTAssertEqual(
            events.take(), ["stop", "remove held=true session=true", "body session=false"],
            "The wallet stops first, then the endpoints go while the session exists, and the wipe clears it after"
        )
        let session = await service.session
        XCTAssertNil(session)
    }

    @MainActor
    func testAWalletStopThatRunsOutStillRemovesTheV01EndpointsBeforeTheSessionEnds() async throws {
        let service = PubkySessionService(backend: .stub(signIn: { _ in Self.grantSession(secret: "session-secret") }))
        _ = try await service.signIn(secretKeyHex: "secret-key")
        let events = TeardownEvents()

        do {
            try await AppReset.withPubkySessionsHeld(service, contacts: nil, removeV01Endpoints: {
                let session = await service.session
                events.record("remove session=\(session != nil)")
            }, stopPaykitWallet: {
                try? await Task.sleep(for: .seconds(60))
            }, timeout: .milliseconds(20)) {
                events.record("body")
            }
            XCTFail("A Paykit wallet that doesn't stop in time fails the attempt")
        } catch is WipeWaitTimeoutError {}

        XCTAssertEqual(events.take(), ["remove session=true"], "The session exists only until the attempt fails")
    }

    /// 3.2 withdrew the endpoints with the session it had stored, also on a reset from the PIN screen.
    @MainActor
    func testAWipeBeforeTheSessionIsRestoredRemovesTheV01EndpointsWithTheStoredOne() async throws {
        try Keychain.upsert(key: .paykitSession, data: Data("stored-secret".utf8))
        let service = PubkySessionService(backend: .stub(importSession: { secret, _ in Self.grantSession(secret: secret) }))
        let events = TeardownEvents()

        try await AppReset.withPubkySessionsHeld(service, contacts: nil, removeV01Endpoints: {
            await PaykitV01Endpoints.removeBeforeSessionEnds(by: .now.advanced(by: .seconds(5)), service: service) { session in
                events.record("remove \(session.publicKey) with \(session.sessionSecret)")
            }
        }, stopPaykitWallet: {}) {
            let session = await service.session
            events.record("body session=\(session != nil)")
        }

        XCTAssertEqual(events.take(), ["remove \(Self.rawPublicKey) with stored-secret", "body session=false"])
    }

    func testAnIdentityWithNoStoredSessionHasNoV01EndpointsToRemove() async {
        let service = PubkySessionService(backend: .stub())

        await PaykitV01Endpoints.removeBeforeSessionEnds(by: .now.advanced(by: .seconds(5)), service: service) { _ in
            XCTFail("There is no session to remove them with")
        }
    }

    func testV01EndpointsADisconnectCouldNotRemoveGoAtTheIdentitysNextSignInHere() async throws {
        let identity = "pubky\(Self.rawPublicKey)"
        let other = "pubky" + String(repeating: "b", count: 52)
        let removals: [(name: String, isOwed: Bool, run: @Sendable () async throws -> Void)] = [
            ("fails", true, { throw URLError(.notConnectedToInternet) }),
            ("times out", true, { try await Task.sleep(for: .seconds(60)) }),
            ("is done", false, {}),
        ]
        for removal in removals {
            nonisolated(unsafe) let defaults = try makeIsolatedDefaults("\(#function) \(removal.name)")
            let service = PubkySessionService(backend: .stub(signIn: { _ in Self.grantSession(secret: "secret") }))
            _ = try await service.signIn(secretKeyHex: "secret-key")
            defaults.set(true, forKey: PaykitV01Endpoints.owedKey)
            XCTAssertNil(
                PaykitV01Endpoints.claimOwedRemoval(identity: identity, isPaykitAvailable: false, defaults: defaults),
                "The update's own removal waits for a Paykit wallet"
            )

            await PaykitV01Endpoints.removeBeforeSessionEnds(
                by: .now.advanced(by: .milliseconds(200)), service: service, defaults: defaults
            ) { _ in
                XCTAssertEqual(
                    PaykitV01Endpoints.claimOwedRemoval(identity: identity, isPaykitAvailable: false, defaults: defaults), identity,
                    "Owed also when the app ends here"
                )
                try await removal.run()
            }

            XCTAssertNil(PaykitV01Endpoints.claimOwedRemoval(identity: other, isPaykitAvailable: true, defaults: defaults), removal.name)
            let removed = TeardownEvents()
            for isPaykitAvailable in [false, true] {
                await PaykitV01Endpoints.removeOnce(identity: identity, isPaykitAvailable: isPaykitAvailable, defaults: defaults) {
                    removed.record("\($0) \(isPaykitAvailable)")
                }
            }
            XCTAssertEqual(removed.take(), removal.isOwed ? ["\(identity) false"] : [], "A Disconnect whose removal \(removal.name)")
        }
    }

    @MainActor
    func testAWipeStopsThePaykitWalletWhileHeldAndBeforeTheSessionGoes() async throws {
        let service = PubkySessionService(backend: .stub(signIn: { _ in Self.grantSession(secret: "new-secret") }))
        _ = try await service.signIn(secretKeyHex: "secret-key")

        let events = TeardownEvents()
        try await AppReset.withPubkySessionsHeld(service, contacts: nil, stopPaykitWallet: {
            // Stopping withdraws the public endpoints, which signs with the session.
            let session = await service.session
            let isHeld = await service.isTeardownRunning
            events.record("stop held=\(isHeld) session=\(session != nil)")
        }) {
            let session = await service.session
            events.record("body session=\(session != nil)")
        }

        XCTAssertEqual(events.take(), ["stop held=true session=true", "body session=false"])
    }

    func testAnInstalledWalletWritesWithTheSessionRingGrantedItElseWithTheIdentitysOwn() async throws {
        let service = PubkySessionService(backend: .stub(signIn: { _ in Self.grantSession(secret: "own") }))
        // An enrollment keeps the prefixed key, a session the raw one.
        var state = try PaykitEnrollmentState.fresh(identity: "pubky\(Self.rawPublicKey)", scopes: "scopes")
        let signedOut = await PaykitWalletService.homeserverSession(of: state, service)
        XCTAssertNil(signedOut)

        _ = try await service.signIn(secretKeyHex: "secret-key")
        let own = await PaykitWalletService.homeserverSession(of: state, service)
        XCTAssertEqual(own, "own")

        state.identity = "pubky\(String(repeating: "b", count: 52))"
        let another = await PaykitWalletService.homeserverSession(of: state, service)
        XCTAssertNil(another)

        state.ringSession = "ring"
        let ring = await PaykitWalletService.homeserverSession(of: state, service)
        XCTAssertEqual(ring, "ring")
    }

    func testAnInstalledWalletWritesWithTheStoredSessionBeforeItIsRestored() async throws {
        try Keychain.upsert(key: .paykitSession, data: Data("stored-secret".utf8))
        let service = PubkySessionService(backend: .stub(
            importSession: { secret, _ in Self.grantSession(secret: secret) }
        ))
        let state = try PaykitEnrollmentState.fresh(identity: "pubky\(Self.rawPublicKey)", scopes: "scopes")

        let stored = await PaykitWalletService.homeserverSession(of: state, service)
        XCTAssertEqual(stored, "stored-secret")
        let session = await service.session
        XCTAssertNil(session, "It stays inactive")
    }

    /// A sign-out leaves the store and its enrollment here. The next identity's sign-out or wipe can come before its
    /// own wallet opens and replaces them.
    func testATeardownWithNoWalletOpenTouchesOnlyTheIdentityThatLeaves() throws {
        let (keyA, keyB) = (String(repeating: "0a", count: 32), String(repeating: "0b", count: 32))
        let a = try PubkyProfileManager.publicKeyFromSecretKey(keyA)
        let b = try PubkyProfileManager.publicKeyFromSecretKey(keyB)
        let scopes = PaykitSdkEnrollmentSteps.scopes.recordKey
        let signIns: [(name: String, signIn: (_ secretKeyHex: String, _ pubky: String) throws -> Void)] = [
            ("made in Bitkit", { secretKeyHex, _ in
                try Keychain.upsert(key: .pubkySecretKey, data: Data(secretKeyHex.utf8))
            }),
            ("from Pubky Ring", { _, pubky in
                AdoptedPubkyReference.current = (SharedPubkyKeychain.ringSourceApp, pubky)
            }),
        ]
        func leaving() -> PaykitEnrollmentState? {
            PaykitWalletService.heldIdentity().flatMap { PaykitWalletService.enrollment(of: $0) }
        }
        for ringSession in [nil, "ring"] {
            var kept = try PaykitEnrollmentState.fresh(identity: a, scopes: scopes)
            kept.ringSession = ringSession
            try KeychainPaykitEnrollmentStateStore().save(kept)
            for (name, signIn) in signIns {
                try signIn(keyA, a)
                XCTAssertEqual(leaving(), kept, "\(name): its own")
                try signOutLocally()
                XCTAssertNil(leaving(), "\(name): a wipe with nobody signed in")
                try signIn(keyB, b)
                XCTAssertNil(leaving(), "\(name): another identity's")
                try signOutLocally()
            }
        }
    }

    func testAWalletIsRestoredOnlyWhileItIsStillTheOneTheBackupWasReadFor() async throws {
        let (keyA, keyB) = (String(repeating: "0a", count: 32), String(repeating: "0b", count: 32))
        let identity = try PubkyProfileManager.publicKeyFromSecretKey(keyA)
        let scopes = PaykitSdkEnrollmentSteps.scopes.recordKey
        let enrollment = try PaykitEnrollmentState.fresh(identity: identity, scopes: scopes)
        let marker = KeychainPaykitEnrollmentStateStore()
        func mayRestore() async -> Bool {
            await PaykitWalletService.mayRestore(identity, enrollment)
        }
        try Keychain.upsert(key: .pubkySecretKey, data: Data(keyA.utf8))
        try marker.save(enrollment)
        var isAllowed = await mayRestore()
        XCTAssertTrue(isAllowed)

        await PubkySessionService.shared.beginProfileTeardown()
        isAllowed = await mayRestore()
        await PubkySessionService.shared.endProfileTeardown()
        XCTAssertFalse(isAllowed, "The profile is being torn down")

        try marker.save(PaykitEnrollmentState.fresh(identity: identity, scopes: scopes))
        isAllowed = await mayRestore()
        XCTAssertFalse(isAllowed, "The identity enrolled anew")

        try Keychain.delete(key: .paykitEnrollment)
        isAllowed = await mayRestore()
        XCTAssertFalse(isAllowed, "A wipe took the enrollment")

        // A sign-out leaves the enrollment here.
        try marker.save(enrollment)
        try signOutLocally()
        isAllowed = await mayRestore()
        XCTAssertFalse(isAllowed, "Nobody is signed in")
        try Keychain.upsert(key: .pubkySecretKey, data: Data(keyB.utf8))
        isAllowed = await mayRestore()
        XCTAssertFalse(isAllowed, "Another identity is signed in")
    }

    /// The deleted profile's wallet may never have opened, and what is here is then another identity's.
    func testADeletedProfileTakesOnlyItsOwnPaykitStoreWithIt() async throws {
        let (keyA, keyB) = (String(repeating: "0a", count: 32), String(repeating: "0b", count: 32))
        let file = Env.paykitStorage.appendingPathComponent("file")
        try FileManager.default.createDirectory(at: Env.paykitStorage, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: Env.paykitStorage) }
        try Data().write(to: file)
        try backedUp(appId: Data([4]), sequence: 7)
        var kept = try PaykitEnrollmentState.fresh(
            identity: PubkyProfileManager.publicKeyFromSecretKey(keyA), scopes: PaykitSdkEnrollmentSteps.scopes.recordKey
        )
        kept.appId = Data([4])
        let marker = KeychainPaykitEnrollmentStateStore()
        try marker.save(kept)
        var backupsRemoved: [RemovedBackup] = []

        for held in [keyB, nil] {
            try signOutLocally()
            if let held {
                try Keychain.upsert(key: .pubkySecretKey, data: Data(held.utf8))
            }
            await PaykitWalletService.shared.deleteApp { appId, _, cursor in backupsRemoved.append(.init(appId: appId, readTo: cursor)) }

            XCTAssertEqual(try marker.load(), kept, held ?? "none")
            XCTAssertTrue(FileManager.default.fileExists(atPath: file.path), held ?? "none")
            XCTAssertEqual(backupsRemoved, [], held ?? "none")
        }

        try Keychain.upsert(key: .pubkySecretKey, data: Data(keyA.utf8))
        let removed = RemovedBackup(appId: Data([4]), readTo: .init(generation: 1, sequence: 7))
        // The copy stays when the wallet never opened, so Paykit didn't say that the app left, and when nothing here tells how
        // far this phone got: it can be of another phone that took over.
        let deletions: [(name: String, hasLeft: Bool, isPositionKnown: Bool, removed: [RemovedBackup])] = [
            ("never opened", false, true, []), ("left", true, true, [removed]), ("left at an unknown position", true, false, []),
        ]
        for (name, hasLeft, isPositionKnown, removed) in deletions {
            backupsRemoved = []
            try marker.save(kept)
            if isPositionKnown {
                try FileManager.default.createDirectory(at: Env.paykitStorage, withIntermediateDirectories: true)
                try backedUp(appId: Data([4]), sequence: 7)
            }
            if hasLeft {
                await PaykitWalletService.operations.leave(PaykitWalletPauseTests.LeavingWallet(pause: .success(nil)))
            }

            await PaykitWalletService.shared.deleteApp { appId, _, cursor in backupsRemoved.append(.init(appId: appId, readTo: cursor)) }

            XCTAssertNil(try marker.load(), name)
            XCTAssertFalse(FileManager.default.fileExists(atPath: Env.paykitStorage.path), name)
            XCTAssertEqual(backupsRemoved, removed, name)
        }
    }

    /// The same pubky can make a profile again, whose wallet backup brings its requests back without the app that sent them. Until
    /// that app left, a payer can still pay what it sent. What was still being sent went with the store.
    func testTheRequestsADeletedProfileSentEndOnlyOnceItsAppLeft() async throws {
        try isolatePaykitStorage()
        defer {
            PaykitWalletPause.shared.set(false)
            PaykitPaymentWaits.setClosing(false)
        }
        let key = String(repeating: "0a", count: 32)
        let identity = try PubkyProfileManager.publicKeyFromSecretKey(key)
        let other = try PubkyProfileManager.publicKeyFromSecretKey(String(repeating: "0b", count: 32))
        try Keychain.upsert(key: .pubkySecretKey, data: Data(key.utf8))
        let marker = KeychainPaykitEnrollmentStateStore()
        func enroll(_ identity: String, appId: UInt8) throws {
            var state = try PaykitEnrollmentState.fresh(identity: identity, scopes: PaykitSdkEnrollmentSteps.scopes.recordKey)
            state.appId = Data([appId])
            try marker.save(state)
        }
        // Nil for a wallet that never opened, so its app was never asked to leave.
        let leaves: [(name: String, answer: Result<LeaveOutcome, Error>?, sent: PaykitSentRequest.Status, sending: PaykitSentRequest.Status)] = [
            ("left", .success(.left), .cancelled, .cancelled),
            ("pending", .success(.pending), .requested, .sending),
            ("failed", .failure(WalletError.Closed), .requested, .sending),
            ("never opened", nil, .requested, .sending),
            ("taken over", .success(.takenOver), .requested, .sending),
        ]
        for (name, answer, sent, sending) in leaves {
            try Keychain.delete(key: .paykitWalletBackup)
            try enroll(identity, appId: 4)
            // The app of one that came back from the wallet backup isn't known.
            let kinds: [(status: PaykitSentRequest.Status, appId: Data?)] = [
                (.requested, Data([4])), (.requested, nil), (.sending, Data([4])), (.sending, nil),
            ]
            let requests = kinds.enumerated().map { index, kind in
                PaykitSentRequest(
                    id: UUID(), payer: "a", sats: 1500, note: "", createdAt: Date(), expiresAt: nil, invoice: nil, address: nil,
                    requestHash: Data([UInt8(index)]), status: kind.status, msgId: "m\(index)", appId: kind.appId
                )
            }
            try PaykitSentRequestFile.live.save(requests)
            if let answer {
                await PaykitWalletService.operations.leave(PaykitWalletPauseTests.LeavingWallet(pause: .success(nil), outcome: answer))
            }

            await PaykitWalletService.shared.deleteApp { _, _, _ in }

            XCTAssertNil(try marker.load(), name)
            try enroll(other, appId: 5)
            try PaykitBackedUpRecords().restore()
            XCTAssertEqual(try PaykitSentRequestFile.live.load(), [], "\(name): another pubky")
            try enroll(identity, appId: 5)
            try PaykitBackedUpRecords().restore()
            let restored = try PaykitSentRequestFile.live.load()
            XCTAssertEqual(
                requests.map { request in restored.first { $0.id == request.id }?.status }, [sent, sent, sending, sending], name
            )
            try FileManager.default.removeItem(at: Env.paykitStorage)
        }
    }

    /// The same pubky made again then gets a new app here. A lost account starts again only from its app.
    func testADeletedProfilesAppNeverComesBackHereUnlessAnotherPhoneHasItOrItsAccountWasLost() async throws {
        try isolatePaykitStorage()
        defer {
            PaykitWalletPause.shared.set(false)
            PaykitAccountLoss.shared.reset()
            PaykitPaymentWaits.setClosing(false)
        }
        PaykitAccountLoss.shared.reset()
        let key = String(repeating: "0a", count: 32)
        let identity = try PubkyProfileManager.publicKeyFromSecretKey(key)
        try Keychain.upsert(key: .pubkySecretKey, data: Data(key.utf8))
        let copy = PaykitStoreBackup.Store(appId: Data([4]), cursor: .init(generation: 1, sequence: 7), data: Data([5]))
        let loss = AccountLoss(dispatchOrigin: "https://lost.example", generation: 1, reason: .dataLost)
        func lose(_ find: (Int) -> Void) {
            find(PaykitAccountLoss.shared.version)
        }
        typealias Wallet = PaykitWalletPauseTests.LeavingWallet
        // Nil for a wallet that never opened, so its app was never asked to leave.
        let cases: [(name: String, wallet: Wallet?, before: () -> Void, isOver: Bool)] = [
            ("pending", Wallet(pause: .success(nil), outcome: .success(.pending)), {}, true),
            ("left", Wallet(pause: .success(nil)), {}, true),
            ("failed", Wallet(pause: .success(nil), outcome: .failure(WalletError.Closed)), {}, true),
            ("never opened", nil, {}, true),
            ("taken over", Wallet(pause: .success(nil), outcome: .success(.takenOver)), {}, false),
            ("paused", nil, { PaykitWalletPause.shared.set(true) }, false),
            ("lost", nil, { lose { PaykitAccountLoss.shared.found(.lost(nil), at: $0) } }, false),
            ("its signer stopped", nil, { lose { PaykitAccountLoss.shared.signerFound(isStopped: true, at: $0) } }, false),
            ("lost, as only its store tells", Wallet(pause: .success(nil), outcome: .success(.pending), loss: loss), {}, false),
            ("pending after a lost one", Wallet(pause: .success(nil), outcome: .success(.pending)), {}, true),
        ]
        for (name, wallet, before, isOver) in cases {
            try Keychain.delete(key: .paykitDeletedProfileBackups)
            var state = try PaykitEnrollmentState.fresh(identity: identity, scopes: PaykitSdkEnrollmentSteps.scopes.recordKey)
            state.appId = Data([4])
            try KeychainPaykitEnrollmentStateStore().save(state)
            try FileManager.default.createDirectory(at: Env.paykitStorage, withIntermediateDirectories: true)
            PaykitStoreBackups(directory: Env.paykitStorage).restored(copy)
            before()
            if let wallet {
                await PaykitWalletService.operations.leave(wallet)
            }

            await PaykitWalletService.shared.deleteApp { _, _, _ in }

            XCTAssertFalse(FileManager.default.fileExists(atPath: Env.paykitStorage.path), name)
            let restored = try await PaykitWalletService.restorableBackup(of: PaykitWalletContacts.peer(identity)) { _ in copy }
            XCTAssertEqual(restored, isOver ? nil : copy, name)
        }
    }

    /// A sign-out, a wipe or the background can end the start while Paykit still tells that the app is gone.
    func testAStartThatEndedLeavesTheRequestsOfARemovedApp() throws {
        try isolatePaykitStorage()
        let identity = try PubkyProfileManager.publicKeyFromSecretKey(String(repeating: "0a", count: 32))
        var state = try PaykitEnrollmentState.fresh(identity: identity, scopes: PaykitSdkEnrollmentSteps.scopes.recordKey)
        state.appId = Data([4])
        try KeychainPaykitEnrollmentStateStore().save(state)
        let request = PaykitSentRequest(
            id: UUID(), payer: "a", sats: 1500, note: "", createdAt: Date(), expiresAt: nil, invoice: nil, address: nil,
            status: .requested, appId: Data([4])
        )
        try PaykitSentRequestFile.live.save([request])
        try Data("old".utf8).write(to: PaykitWalletStore.databaseUrl(in: Env.paykitStorage))
        let reset = PaykitWalletService.StoreReset(removeStore: true, dropMarker: true, enrollsAnew: true)
        let ended = PaykitOpenAttempt()
        ended.end(identityLeaves: true)

        XCTAssertThrowsError(try PaykitWalletService.clear(reset, of: state, endedApp: Data([4]), attempt: ended)) {
            XCTAssertTrue($0 is CancellationError)
        }

        XCTAssertEqual(try PaykitSentRequestFile.live.load().map(\.status), [.requested])
        XCTAssertNotNil(try KeychainPaykitEnrollmentStateStore().load())

        try PaykitWalletService.clear(reset, of: state, endedApp: Data([4]), attempt: PaykitOpenAttempt())

        let kept = try PaykitWalletBackupStore.keychain.current().sentRequests(of: PaykitWalletContacts.peer(identity))
        XCTAssertEqual(kept[request.id.uuidString.lowercased()]?.object?["status"], .string("cancelled"))
        // The next app of the pubky goes on with what Bitkit itself keeps.
        XCTAssertFalse(FileManager.default.fileExists(atPath: PaykitWalletStore.databaseUrl(in: Env.paykitStorage).path))
        XCTAssertEqual(try PaykitSentRequestFile.live.load().map(\.status), [.cancelled])
        let next = try KeychainPaykitEnrollmentStateStore().load()
        XCTAssertEqual(next?.identity, identity)
        XCTAssertNil(next?.appId)
        XCTAssertNotEqual(next?.reference, state.reference)
    }

    private struct RemovedBackup: Equatable {
        let appId: Data
        let readTo: PaykitStoreBackup.Cursor
    }

    /// Notes the state backed up last, as `PaykitStoreBackups` does.
    private func backedUp(appId: Data, sequence: UInt64) throws {
        struct Saved: Encodable {
            let appId: Data
            let cursor: PaykitStoreBackup.Cursor
        }
        let saved = Saved(appId: appId, cursor: .init(generation: 1, sequence: sequence))
        try JSONEncoder().encode(saved).write(to: PaykitWalletStore.backedUpUrl(in: Env.paykitStorage))
    }

    /// The next sign-in opens the same app, with the identity's own session and without asking Ring.
    func testOnlyASignOutEndsTheSessionPubkyRingGranted() async throws {
        let identity = try PubkyProfileManager.publicKeyFromSecretKey(String(repeating: "0a", count: 32))
        let (marker, kept) = try ringMarker(of: identity)
        AdoptedPubkyReference.current = (SharedPubkyKeychain.ringSourceApp, identity)
        let isServerTold = expectation(description: "The server ends the session")
        PaykitWalletService.revokeRingSession = { session in
            XCTAssertEqual(session, "ring")
            isServerTold.fulfill()
        }

        await PaykitWalletService.shared.shutdown(identityLeaves: false)
        XCTAssertEqual(try marker.load(), kept)

        await PaykitWalletService.shared.shutdown(identityLeaves: true)
        await fulfillment(of: [isServerTold], timeout: 5)
        let left = try marker.load()
        XCTAssertNil(left?.ringSession)
        let opens = try XCTUnwrap(PaykitRingWallet.enrollment(of: identity, marker: left, databaseExists: true))
        XCTAssertEqual(opens.appId, Data([4]))
    }

    /// The profile is still the other phone's while Paykit is switched off here, and the next pubky's is its own.
    func testAPauseOutlastsPaykitsSwitchButNotTheSignIn() async throws {
        try isolatePaykitStorage()
        defer { PaykitWalletPause.shared.set(false) }
        PaykitWalletPause.shared.set(true)

        await PaykitWalletService.shared.shutdown(identityLeaves: true, keepsPause: true)
        XCTAssertTrue(PaykitWalletPause.shared.stands)

        await PaykitWalletService.shared.shutdown(identityLeaves: true)
        XCTAssertFalse(PaykitWalletPause.shared.stands)
    }

    /// A new approval can come before the pubky is disconnected, and a button of its app waits for nothing of the removed one.
    @MainActor
    func testNothingOfAnAppPubkyRingRemovedStaysUnderWay() async throws {
        let identity = try PubkyProfileManager.publicKeyFromSecretKey(String(repeating: "0a", count: 32))
        let (marker, approved) = try ringMarker(of: identity)
        var unapproved = approved
        unapproved.appId = nil
        unapproved.isSignedElsewhere = true
        AdoptedPubkyReference.current = (SharedPubkyKeychain.ringSourceApp, identity)
        let (underWay, subject) = (PaykitActionsUnderWay.shared, PaykitActionsUnderWay.Subject.allowance(Data([1])))
        defer { underWay.reset() }
        let removals: [(name: String, marker: PaykitEnrollmentState, call: () async throws -> Void)] = [
            ("removed", approved, { _ = try await PaykitWalletService.keepRemoval(of: Data([4])) { _ in } }),
            ("found removed after a restore", approved, {
                _ = try await PaykitWalletService.keepRestoredRemoval(of: Data([4]), adopted: (SharedPubkyKeychain.ringSourceApp, identity))
            }),
            ("session ended", approved, { try await PaykitWalletService.keepEndedSession(of: approved) { _ in } }),
            ("session ended without an app", unapproved, { try await PaykitWalletService.keepEndedSession(of: unapproved) { _ in } }),
        ]
        for (name, state, remove) in removals {
            try marker.save(state)
            try await underWay.run(.accept, on: subject) {} isListed: { false }
            let isEarlierKept = try await PaykitWalletService.keepRemoval(of: Data([3])) { _ in }
            XCTAssertFalse(isEarlierKept, name)
            XCTAssertEqual(underWay.action(on: subject), .accept, "\(name): it is of the app Ring approved since")

            try await remove()

            XCTAssertNil(underWay.action(on: subject), name)
        }
    }

    func testAnAppPubkyRingRemovedLeavesNoSessionBehind() async throws {
        let identity = try PubkyProfileManager.publicKeyFromSecretKey(String(repeating: "0a", count: 32))
        let (marker, kept) = try ringMarker(of: identity)
        AdoptedPubkyReference.current = (SharedPubkyKeychain.ringSourceApp, identity)
        let isServerTold = expectation(description: "The server ends the session")
        PaykitWalletService.revokeRingSession = { session in
            XCTAssertEqual(session, "ring")
            isServerTold.fulfill()
        }

        let isEarlierKept = try await PaykitWalletService.keepRemoval(of: Data([3]))
        XCTAssertFalse(isEarlierKept, "Ring approved another one since")
        XCTAssertEqual(try marker.load(), kept)

        let isKept = try await PaykitWalletService.keepRemoval(of: Data([4]))

        XCTAssertTrue(isKept)
        await fulfillment(of: [isServerTold], timeout: 5)
        let left = try marker.load()
        XCTAssertNil(left?.ringSession)
        XCTAssertEqual(left?.isRemoved, true)
    }

    /// A slow sign-out can get to the session once another pubky signed in, and a sign-out leaves its marker here.
    func testASignOutLeavesTheRingSessionOfAnotherPubky() async throws {
        let (marker, kept) = try ringMarker(of: PubkyProfileManager.publicKeyFromSecretKey(String(repeating: "0a", count: 32)))
        PaykitWalletService.revokeRingSession = { _ in XCTFail("The other pubky's session goes on") }

        for held in [String(repeating: "0b", count: 32), nil] {
            try signOutLocally()
            if let held {
                try Keychain.upsert(key: .pubkySecretKey, data: Data(held.utf8))
            }
            await PaykitWalletService.shared.shutdown(identityLeaves: true)
            XCTAssertEqual(try marker.load(), kept, held ?? "none")
        }
    }

    /// The marker of an app Pubky Ring approved for `identity`, with nobody signed in, no store and no server to end its session.
    private func ringMarker(of identity: String) throws -> (KeychainPaykitEnrollmentStateStore, PaykitEnrollmentState) {
        try isolatePaykitStorage()
        let revoke = PaykitWalletService.revokeRingSession
        addTeardownBlock { PaykitWalletService.revokeRingSession = revoke }
        var state = try PaykitEnrollmentState.fresh(identity: identity, scopes: PaykitSdkEnrollmentSteps.scopes.recordKey)
        state.appId = Data([4])
        state.ringSession = "ring"
        let marker = KeychainPaykitEnrollmentStateStore()
        try marker.save(state)
        try signOutLocally()
        return (marker, state)
    }

    private func signOutLocally() throws {
        for key in [KeychainEntryType.paykitSession, .pubkySecretKey] {
            try Keychain.delete(key: key)
        }
        AdoptedPubkyReference.current = nil
    }

    func testASignOutEndsOnThisPhoneWhenTheServerCannotEndTheSession() async throws {
        let service = PubkySessionService(backend: .stub(
            signIn: { _ in Self.grantSession(secret: "secret") },
            revoke: { _ in throw URLError(.notConnectedToInternet) }
        ))
        _ = try await service.signIn(secretKeyHex: "secret-key")

        try await service.signOut()

        try await assertSignedOut(service)
    }

    func testASignOutEndsOnThisPhoneWhenTheServerNeverAnswers() async throws {
        let gate = Gate()
        let service = PubkySessionService(backend: .stub(
            signIn: { _ in Self.grantSession(secret: "secret") },
            // Detached, as a call that ignores cancellation.
            revoke: { _ in await Task.detached { await gate.pass() }.value }
        ))
        _ = try await service.signIn(secretKeyHex: "secret-key")
        let isSignedOut = expectation(description: "Signed out while the server still doesn't answer")

        let signOut = Task {
            try await service.signOut(by: .now.advanced(by: .milliseconds(50)))
            isSignedOut.fulfill()
        }
        await fulfillment(of: [isSignedOut], timeout: 5)
        gate.open()
        try await signOut.value

        try await assertSignedOut(service)
    }

    func testAForgottenSessionDoesNotWaitForARestoreTheServerNeverAnswers() async throws {
        try Keychain.upsert(key: .paykitSession, data: Data("saved-secret".utf8))
        let gate = Gate()
        let service = PubkySessionService(backend: .stub(importSession: { secret, _ in
            await Task.detached { await gate.pass() }.value
            return Self.grantSession(secret: secret)
        }))
        let restore = Task { try await service.restorePersistedSession() }
        await gate.waitUntilEntered()
        let isForgotten = expectation(description: "Forgotten while the restore still waits for the server")

        let forget = Task {
            try await service.forgetSessionAccess(by: .now.advanced(by: .milliseconds(50)))
            isForgotten.fulfill()
        }
        await fulfillment(of: [isForgotten], timeout: 5)
        gate.open()
        try await forget.value
        _ = try? await restore.value

        try await assertSignedOut(service)
    }

    private func assertSignedOut(_ service: PubkySessionService, file: StaticString = #filePath, line: UInt = #line) async throws {
        let session = await service.session
        XCTAssertNil(session, file: file, line: line)
        XCTAssertNil(try Keychain.loadString(key: .paykitSession), file: file, line: line)
        XCTAssertNil(try Keychain.loadString(key: .pubkySecretKey), file: file, line: line)
    }

    /// The wipe comes and ends while the homeserver is looked up.
    func testASignUpThatAWipeOvertookStoresNothing() async throws {
        let calls = CallLog()
        let service = PubkySessionService(backend: .stub(signUp: { _, _, _ in
            await calls.record("signUp")
            return Self.grantSession(secret: "signup-secret")
        }))
        let signUp = PubkySignUp(
            checkEpoch: { _ = try await service.admit($0) },
            findHomeserver: {
                await service.holdForWalletWipe()
                await service.resetForWalletWipe()
                await calls.record("wipe")
                return PubkySignUp.Homeserver(publicKey: Self.rawPublicKey, signupCode: nil)
            },
            register: { _ = try await service.signUp(secretKeyHex: $0, homeserverPublicKey: $1.publicKey, signupCode: nil, epoch: $2) },
            signIn: { _, _ in XCTFail("The wipe ended the sign-up") }
        )

        do {
            try await signUp.signUpOrSignIn(secretKeyHex: "secret-key", epoch: service.admit())
            XCTFail("The wipe ended the sign-up")
        } catch PubkyServiceError.identityChanged {}

        let recorded = await calls.entries
        XCTAssertEqual(recorded, ["wipe"])
        try await assertSignedOut(service)
    }

    /// The wipe comes and ends while the sign-up is out. That one fails, so a sign-in follows.
    func testASignInAfterAFailedSignUpThatAWipeOvertookStoresNothing() async throws {
        let calls = CallLog()
        let service = PubkySessionService(backend: .stub(signIn: { _ in
            await calls.record("signIn")
            return Self.grantSession(secret: "sign-in-secret")
        }))
        let signUp = PubkySignUp(
            checkEpoch: { _ = try await service.admit($0) },
            findHomeserver: { PubkySignUp.Homeserver(publicKey: Self.rawPublicKey, signupCode: nil) },
            register: { _, _, _ in
                await service.holdForWalletWipe()
                await service.resetForWalletWipe()
                await calls.record("wipe")
                throw PubkyError.Refused(reason: "another homeserver")
            },
            signIn: { key, epoch in
                do {
                    _ = try await service.signIn(secretKeyHex: key, epoch: epoch)
                } catch PubkyServiceError.identityChanged {
                    await calls.record("identityChanged")
                    throw PubkyServiceError.identityChanged
                }
            }
        )

        do {
            try await signUp.signUpOrSignIn(secretKeyHex: "secret-key", epoch: service.admit())
            XCTFail("Neither worked")
        } catch PubkyError.Refused {}

        let recorded = await calls.entries
        XCTAssertEqual(recorded, ["wipe", "identityChanged"])
        try await assertSignedOut(service)
    }

    /// The wipe comes and ends once the key is read.
    func testARegistrationThatAWipeOvertookAsksNoHomeserver() async throws {
        let calls = CallLog()
        let service = PubkySessionService(backend: .stub(signUp: { _, _, _ in
            await calls.record("signUp")
            return Self.grantSession(secret: "signup-secret")
        }))
        let epoch = try await service.admit()
        await service.holdForWalletWipe()
        await service.resetForWalletWipe()

        do {
            _ = try await service.registerIdentity(
                secretKeyHex: "secret-key", homeserverPublicKey: Self.rawPublicKey, signupCode: nil, epoch: epoch
            )
            XCTFail("The wipe ended the sign-up")
        } catch PubkyServiceError.identityChanged {}

        let recorded = await calls.entries
        XCTAssertEqual(recorded, [])
    }

    /// The session stays until the wallet stopped, so a write made later than its sign-in asks with that sign-in's epoch.
    func testTheSessionSecretIsRefusedToASignInThatAWipeOvertook() async throws {
        let service = PubkySessionService(backend: .stub(signUp: { _, _, _ in Self.grantSession(secret: "signup-secret") }))
        _ = try await service.signUp(
            secretKeyHex: "secret-key", homeserverPublicKey: Self.rawPublicKey, signupCode: nil, epoch: service.admit()
        )
        let identity = "pubky\(Self.rawPublicKey)"
        let epoch = try await service.admit()
        let secret = try await service.requireSessionSecret(expectedIdentity: identity, epoch: epoch)
        XCTAssertEqual(secret, "signup-secret")

        await service.holdForWalletWipe()

        do {
            _ = try await service.requireSessionSecret(expectedIdentity: identity, epoch: epoch)
            XCTFail("The wipe ended that sign-in")
        } catch PubkyServiceError.identityChanged {}
        let held = try await service.requireSessionSecret(expectedIdentity: identity)
        XCTAssertEqual(held, "signup-secret")
    }

    func testSignOutVoidsRegisteredIdentity() async throws {
        let service = PubkySessionService(backend: .stub(signUp: { _, _, _ in Self.grantSession(secret: "signup-secret") }))
        let identity = try await service.registerIdentity(secretKeyHex: "secret-key", homeserverPublicKey: Self.rawPublicKey, signupCode: nil)

        try await service.signOut()

        do {
            try await service.activateRegisteredIdentity(identity)
            XCTFail("A sign-up registered before a sign-out must not activate")
        } catch PubkyServiceError.identityChanged {}
        XCTAssertNil(try Keychain.loadString(key: .paykitSession))
    }

    func testATeardownDuringARegisteringSignUpVoidsTheIdentity() async throws {
        let gate = Gate()
        let service = PubkySessionService(backend: .stub(signUp: { _, _, _ in
            await gate.pass()
            return Self.grantSession(secret: "signup-secret")
        }))
        let registering = Task {
            try await service.registerIdentity(secretKeyHex: "secret-key", homeserverPublicKey: Self.rawPublicKey, signupCode: nil)
        }
        await gate.waitUntilEntered()

        await service.beginProfileTeardown()
        gate.open()

        do {
            _ = try await registering.value
            XCTFail("A sign-up a teardown overtook registers nothing")
        } catch PubkyServiceError.identityChanged {}
        XCTAssertNil(try Keychain.loadString(key: .paykitSession))
    }

    func testAVoidedRegisteredIdentityIsRefusedBeforeItQueues() async throws {
        let gate = Gate()
        let queued = Count()
        let service = PubkySessionService(backend: .stub(
            signIn: { _ in
                await gate.pass()
                return Self.grantSession(secret: "sign-in-secret")
            },
            signUp: { _, _, _ in Self.grantSession(secret: "signup-secret") },
            queuedSignInChange: { queued.add() }
        ))
        let identity = try await service.registerIdentity(secretKeyHex: "secret-key", homeserverPublicKey: Self.rawPublicKey, signupCode: nil)
        try await service.signOut()
        let signIn = Task { try await service.signIn(secretKeyHex: "secret-key") }
        await gate.waitUntilEntered()
        let queuedBefore = queued.value

        do {
            try await service.activateRegisteredIdentity(identity)
            XCTFail("A sign-up a sign-out voided must not activate")
        } catch PubkyServiceError.identityChanged {}
        XCTAssertEqual(queued.value, queuedBefore, "It is refused before it waits behind the sign-in under way")
        gate.open()
        _ = try? await signIn.value
    }

    func testATeardownWhileTheWalletStartsFailsTheSignIn() async throws {
        let gate = Gate()
        let service = PubkySessionService(backend: .stub(
            signIn: { _ in Self.grantSession(secret: "sign-in-secret") },
            startPaykitWallet: { await gate.pass() }
        ))
        let signIn = Task { try await service.signIn(secretKeyHex: "secret-key") }
        await gate.waitUntilEntered()

        await service.beginProfileTeardown()
        gate.open()

        do {
            _ = try await signIn.value
            XCTFail("A sign-in a teardown overtook while its wallet started never reports done")
        } catch PubkyServiceError.identityChanged {}
    }

    func testARegisteredIdentityStoresTheKeyItSignedUpWithWhenItActivates() async throws {
        let service = PubkySessionService(backend: .stub(signUp: { _, _, _ in Self.grantSession(secret: "signup-secret") }))
        let identity = try await service.registerIdentity(secretKeyHex: "secret-key", homeserverPublicKey: Self.rawPublicKey, signupCode: nil)
        XCTAssertNil(try Keychain.loadString(key: .pubkySecretKey), "Nothing stores the key before the sign-up activates")

        try await service.activateRegisteredIdentity(identity)

        XCTAssertEqual(try Keychain.loadString(key: .pubkySecretKey), "secret-key")
        XCTAssertEqual(try Keychain.loadString(key: .paykitSession), "signup-secret")
    }

    func testASignInWhoseKeyCannotBeStoredLeavesTheSessionThatWasThere() async throws {
        var backend = PubkySessionService.Backend.stub(signUp: { _, _, _ in Self.grantSession(secret: "signup-secret") })
        backend.saveSecretKey = { _ in throw CocoaError(.fileWriteNoPermission) }
        let service = PubkySessionService(backend: backend)

        for previous in [nil, "previous-secret"] {
            if let previous {
                try Keychain.upsert(key: .paykitSession, data: Data(previous.utf8))
            }
            let identity = try await service.registerIdentity(
                secretKeyHex: "secret-key", homeserverPublicKey: Self.rawPublicKey, signupCode: nil
            )

            do {
                try await service.activateRegisteredIdentity(identity)
                XCTFail("The sign-in must fail")
            } catch {
                XCTAssertEqual((error as? CocoaError)?.code, .fileWriteNoPermission)
            }

            XCTAssertEqual(try Keychain.loadString(key: .paykitSession), previous, "A session without its key would count as signed in")
            XCTAssertNil(try Keychain.loadString(key: .pubkySecretKey))
        }
    }

    func testSignUpAndRegisterIdentityConfigureClientFirst() async {
        for useRegisterIdentity in [false, true] {
            let calls = CallLog()
            let service = PubkySessionService(backend: .stub(
                configureClient: { await calls.record("configure") },
                signUp: { _, _, _ in
                    await calls.record("signUp")
                    throw CancellationError()
                }
            ))

            if useRegisterIdentity {
                _ = try? await service.registerIdentity(secretKeyHex: "secret-key", homeserverPublicKey: Self.rawPublicKey, signupCode: nil)
            } else {
                _ = try? await service.signUp(secretKeyHex: "secret-key", homeserverPublicKey: Self.rawPublicKey, signupCode: nil)
            }

            let recorded = await calls.entries
            XCTAssertEqual(recorded, ["configure", "signUp"], "registerIdentity: \(useRegisterIdentity)")
        }
    }

    func testCallersThatOverlapShareOneClientSetup() async throws {
        let calls = CallLog()
        let gate = Gate()
        // Each caller either enters the backend or joins the setup under way; the test waits for both before releasing.
        let (arrivals, arrived) = AsyncStream.makeStream(of: String.self)
        let service = PubkySessionService(backend: .stub(
            configureClient: {
                await calls.record("configure")
                arrived.yield("configure")
                await gate.pass()
            },
            joinedClientSetup: { arrived.yield("joined") }
        ))

        let first = Task { try await service.configureClient() }
        let second = Task { try await service.configureClient() }
        var seen: [String] = []
        for await arrival in arrivals {
            seen.append(arrival)
            if seen.count == 2 {
                break
            }
        }
        gate.open()
        arrived.finish()
        try await first.value
        try await second.value
        try await service.configureClient()

        XCTAssertEqual(seen.sorted(), ["configure", "joined"], "The second caller joined the setup under way")
        let recorded = await calls.entries
        XCTAssertEqual(recorded, ["configure"])
    }

    private static func first(_ stream: AsyncStream<Void>) async {
        for await _ in stream {
            return
        }
    }

    private static func grantSession(secret: String) -> PubkyGrantSession {
        PubkyGrantSession(sessionSecret: secret, publicKey: rawPublicKey, clientId: "", capabilities: "")
    }
}

extension PubkySessionService.Backend {
    static func stub(
        configureClient: @escaping @Sendable () async throws -> Void = {},
        importSession: @escaping @Sendable (String, String?) async throws -> PubkyGrantSession = { _, _ in throw CancellationError() },
        signIn: @escaping @Sendable (String) async throws -> PubkyGrantSession = { _ in throw CancellationError() },
        signUp: @escaping @Sendable (String, String, String?) async throws -> PubkyGrantSession = { _, _, _ in throw CancellationError() },
        revoke: @escaping @Sendable (String) async throws -> Void = { _ in },
        activateCachedIdentity: @escaping @Sendable (String, String?) async -> Void = { _, _ in },
        startPaykitWallet: @escaping @Sendable () async -> Void = {},
        startEnrolledPaykitWallet: @escaping @Sendable () async -> Void = {},
        joinedClientSetup: @escaping @Sendable () -> Void = {},
        queuedSignInChange: @escaping @Sendable () -> Void = {}
    ) -> Self {
        // The cached profile metadata and the Paykit wallet are the app's own; tests that need them pass them in.
        Self(
            configureClient: configureClient,
            importSession: importSession,
            signIn: signIn,
            signUp: signUp,
            revoke: revoke,
            startRepublish: { _ in },
            activateCachedIdentity: activateCachedIdentity,
            startPaykitWallet: startPaykitWallet,
            startEnrolledPaykitWallet: startEnrolledPaykitWallet,
            askForRingSession: { secret, _ in _ = try await importSession(secret, nil) },
            // Closing the wallet of a removed app isn't waited for, so it would go on after the test.
            keepEndedSession: { try await PaykitWalletService.keepEndedSession(of: $0) { _ in } },
            joinedClientSetup: joinedClientSetup,
            queuedSignInChange: queuedSignInChange
        )
    }
}

private final class Count: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var value: Int {
        lock.withLock { count }
    }

    func add() {
        lock.withLock { count += 1 }
    }
}

/// Holds a backend call until the test opens it, after signalling that the call has started.
private final class Gate: @unchecked Sendable {
    private let entered = AsyncStream<Void>.makeStream()
    private let release = AsyncStream<Void>.makeStream()

    func pass() async {
        entered.continuation.yield()
        for await _ in release.stream {}
    }

    func waitUntilEntered() async {
        for await _ in entered.stream {
            return
        }
    }

    func open() {
        release.continuation.finish()
    }
}

private actor ServiceHolder {
    private(set) var service: PubkySessionService?

    func set(_ service: PubkySessionService) {
        self.service = service
    }
}

private actor CallLog {
    private(set) var entries: [String] = []

    func record(_ entry: String) {
        entries.append(entry)
    }
}
