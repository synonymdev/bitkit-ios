@testable import Bitkit
import struct BitkitCore.PubkyGrantSession
import XCTest

final class PubkySessionServiceTests: XCTestCase {
    private static let rawPublicKey = "3rsduhcxpw74snwyct86m38c63j3pq8x4ycqikxg64roik8yw5xg"
    private let cachedIdentityKey = "pubky_profile_identity"

    override func setUpWithError() throws {
        try super.setUpWithError()
        try clearStoredSession()
        AdoptedPubkyReference.current = nil
    }

    override func tearDownWithError() throws {
        try clearStoredSession()
        UserDefaults.standard.removeObject(forKey: cachedIdentityKey)
        try super.tearDownWithError()
    }

    func testRestoredSessionPublicKeyHasPubkyPrefix() async throws {
        try Keychain.upsert(key: .paykitSession, data: Data("saved-secret".utf8))
        let service = PubkySessionService(backend: .stub(importSession: { secret, _ in Self.grantSession(secret: secret) }))

        let result = try await service.restorePersistedSession()

        XCTAssertEqual(result, .restored(publicKey: "pubky\(Self.rawPublicKey)"))
        let publicKey = await service.publicKey
        XCTAssertEqual(publicKey, "pubky\(Self.rawPublicKey)")
    }

    func testSignOutDuringRestoreDoesNotPersistSession() async throws {
        try Keychain.upsert(key: .paykitSession, data: Data("saved-secret".utf8))
        let gate = Gate()
        let service = PubkySessionService(backend: .stub(importSession: { secret, _ in
            await gate.pass()
            return Self.grantSession(secret: secret)
        }))

        let restore = Task { try await service.restorePersistedSession() }
        await gate.waitUntilEntered()
        try await service.signOut()
        gate.open()

        let result = try await restore.value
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

    func testSignInStartedWhileAWipeRunsDoesNotPersistSession() async throws {
        let service = PubkySessionService(backend: .stub(signIn: { _ in Self.grantSession(secret: "new-secret") }))
        await service.resetForWalletWipe(isWiping: true)

        do {
            _ = try await service.signIn(secretKeyHex: "secret-key")
            XCTFail("A sign-in during a wipe must not activate")
        } catch PubkyServiceError.identityChanged {}
        XCTAssertNil(try Keychain.loadString(key: .paykitSession))
        XCTAssertNil(try Keychain.loadString(key: .pubkySecretKey))

        await service.resetForWalletWipe()
        _ = try await service.signIn(secretKeyHex: "secret-key")
        XCTAssertEqual(try Keychain.loadString(key: .paykitSession), "new-secret")
    }

    @MainActor
    func testSignInStartsThePaykitWalletOnlyWhileTheNodeRuns() async throws {
        let savedIsNodeRunning = PubkyProfileManager.isNodeRunning
        let savedStart = PubkyProfileManager.startPaykitWallet
        defer {
            PubkyProfileManager.isNodeRunning = savedIsNodeRunning
            PubkyProfileManager.startPaykitWallet = savedStart
        }
        var starts = 0
        PubkyProfileManager.startPaykitWallet = { starts += 1 }
        let service = PubkySessionService(backend: .stub(signIn: { _ in Self.grantSession(secret: "new-secret") }))

        PubkyProfileManager.isNodeRunning = { false }
        _ = try await service.signIn(secretKeyHex: "secret-key")
        XCTAssertEqual(starts, 0)

        PubkyProfileManager.isNodeRunning = { true }
        _ = try await service.signIn(secretKeyHex: "secret-key")
        XCTAssertEqual(starts, 1)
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

    private static func grantSession(secret: String) -> PubkyGrantSession {
        PubkyGrantSession(sessionSecret: secret, publicKey: rawPublicKey, clientId: "", capabilities: "")
    }

    private func clearStoredSession() throws {
        try Keychain.delete(key: .paykitSession)
        try Keychain.delete(key: .pubkySecretKey)
    }
}

private extension PubkySessionService.Backend {
    static func stub(
        configureClient: @escaping @Sendable () async throws -> Void = {},
        importSession: @escaping @Sendable (String, String?) async throws -> PubkyGrantSession = { _, _ in throw CancellationError() },
        signIn: @escaping @Sendable (String) async throws -> PubkyGrantSession = { _ in throw CancellationError() },
        signUp: @escaping @Sendable (String, String, String?) async throws -> PubkyGrantSession = { _, _, _ in throw CancellationError() }
    ) -> Self {
        Self(
            configureClient: configureClient,
            importSession: importSession,
            signIn: signIn,
            signUp: signUp,
            revoke: { _ in },
            startRepublish: { _ in }
        )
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

private actor CallLog {
    private(set) var entries: [String] = []

    func record(_ entry: String) {
        entries.append(entry)
    }
}
