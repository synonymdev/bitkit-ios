import BitkitCore
import Foundation
import Paykit

/// Paykit v0.2's `WalletHomeserver` on the one Pubky grant session whose secret `sessionSecret` gives, read at each call
/// and never restored here: the app passes `PubkySessionService`'s, the notification extension its own. The signed-in
/// identity's files go through that session; other identities' `/pub/` files are read publicly by their `pubky://` address,
/// and so are its own without a session or once the homeserver refuses it: Paykit learns from them that this app was removed.
/// All else takes a session, and `restoredSessionSecret` may wait for one that is being restored.
///
/// Paykit reads `Unavailable` and `Refused` as "nothing was sent", so a write that may have applied answers `Timeout`. It asks again
/// after `Unavailable`, as for a session that has to be opened again, but not after `Refused`: that is only for a path the user's
/// approval doesn't cover, whose files Paykit decides without.
/// It starts another write to a path once the call for the earlier one returned, so no call returns before its request is
/// over: bitkit-core's requests run on when the app stops waiting, and the older write could land last.
final class PaykitHomeserver: WalletHomeserver, @unchecked Sendable {
    static let maxReadBytes: UInt64 = 5 * 1024 * 1024
    /// Paykit waits 10 seconds for a call, so one that takes longer ends here first instead of going on behind the next.
    static let lookupTimeoutMs: UInt64 = 8000

    private let sessionSecret: (String) async -> String?
    private let restoredSessionSecret: (String) async -> String?
    private let deleteOwnFile: (_ secret: String, _ path: String) async throws -> Void
    private let getOwnFile: (_ secret: String, _ path: String, _ timeoutMs: UInt64?) async throws -> Data?
    private let getPublicFile: (_ uri: String, _ timeoutMs: UInt64) async throws -> Data?
    private let listOwnFiles: (_ secret: String, _ folder: String, _ timeoutMs: UInt64) async throws -> [String]
    private let isSessionCurrent: (_ secret: String, _ timeoutMs: UInt64) async throws -> Bool
    private let now: () -> ContinuousClock.Instant

    init(
        sessionSecret: @escaping (String) async -> String?,
        restoredSessionSecret: ((String) async -> String?)? = nil,
        deleteOwnFile: @escaping (_ secret: String, _ path: String) async throws -> Void = {
            try await pubkySessionDelete(sessionSecret: $0, path: $1)
        },
        getOwnFile: @escaping (_ secret: String, _ path: String, _ timeoutMs: UInt64?) async throws -> Data? = {
            try await pubkySessionGet(sessionSecret: $0, path: $1, maxBytes: PaykitHomeserver.maxReadBytes, timeoutMs: $2)
        },
        getPublicFile: @escaping (_ uri: String, _ timeoutMs: UInt64) async throws -> Data? = {
            try await fetchPubkyFileBounded(uri: $0, maxBytes: PaykitHomeserver.maxReadBytes, timeoutMs: $1)
        },
        listOwnFiles: @escaping (_ secret: String, _ folder: String, _ timeoutMs: UInt64) async throws -> [String] = {
            try await pubkySessionListFiles(sessionSecret: $0, dirPath: $1, timeoutMs: $2)
        },
        isSessionCurrent: @escaping (_ secret: String, _ timeoutMs: UInt64) async throws -> Bool = {
            try await pubkySessionIsCurrent(sessionSecret: $0, timeoutMs: $1)
        },
        now: @escaping () -> ContinuousClock.Instant = { .now }
    ) {
        self.sessionSecret = sessionSecret
        self.restoredSessionSecret = restoredSessionSecret ?? sessionSecret
        self.deleteOwnFile = deleteOwnFile
        self.getOwnFile = getOwnFile
        self.getPublicFile = getPublicFile
        self.listOwnFiles = listOwnFiles
        self.isSessionCurrent = isSessionCurrent
        self.now = now
    }

    /// Paykit gives the call up after `limitMs`, so all its reads together take no longer.
    func get(identity: Data, path: String, limitMs: UInt64) async throws -> Data? {
        let started = now()
        func leftMs() -> UInt64 {
            self.leftMs(of: limitMs, since: started)
        }
        let publicKey = try Self.publicKey(identity)
        let isPublic = path.hasPrefix("/pub/")
        do {
            if let secret = try await isPublic ? sessionSecret(publicKey) : restoredSecret(publicKey, within: leftMs()) {
                do {
                    return try await getOwnFile(secret, path, leftMs())
                } catch let error as PubkyError where isPublic && Self.isSessionRefused(error) {
                    // Read publicly below.
                }
            }
            guard isPublic else { throw HomeserverError.Unavailable }
            return try await getPublicFile("pubky://\(publicKey)\(path)", leftMs())
        } catch let error as HomeserverError {
            throw error
        } catch {
            throw Self.readError(error)
        }
    }

    func put(identity: Data, path: String, bytes: Data) async throws {
        let secret = try await ownSessionSecret(identity)
        do {
            try await pubkySessionPut(sessionSecret: secret, path: path, content: bytes)
        } catch {
            throw Self.writeError(error)
        }
    }

    func delete(identity: Data, path: String) async throws {
        let secret = try await ownSessionSecret(identity)
        do {
            try await deleteOwnFile(secret, path)
        } catch {
            // A refusal or a cancellation is the answer, whether or not the file is there.
            let failure = Self.writeError(error)
            guard failure == .Timeout, !(error is CancellationError), !Task.isCancelled else { throw failure }
            // bitkit-core fails a delete of a file that isn't there; Paykit asks that one to succeed.
            let remaining: Data?
            do {
                remaining = try await getOwnFile(secret, path, nil)
            } catch _ {
                throw failure
            }
            guard remaining == nil else { throw failure }
        }
    }

    /// Every file directly in the folder or an error, never a shorter list: Paykit would take it that no payment was ever moved there.
    func list(identity: Data, folder: String) async throws -> [String] {
        let (secret, leftMs) = try await lookupSession(identity)
        do {
            return try await listOwnFiles(secret, folder, leftMs)
        } catch let PubkyError.Identity(reason) {
            throw Self.refusal(reason)
        } catch {
            throw HomeserverError.Unavailable
        }
    }

    func sessionIsCurrent(identity: Data) async throws -> Bool {
        let (secret, leftMs) = try await lookupSession(identity)
        do {
            return try await isSessionCurrent(secret, leftMs)
        } catch {
            throw HomeserverError.Unavailable
        }
    }

    private func ownSessionSecret(_ identity: Data) async throws -> String {
        guard let secret = try await restoredSessionSecret(Self.publicKey(identity)) else { throw HomeserverError.Unavailable }
        return secret
    }

    /// The own session for a lookup, and what is left of its limit after the wait for it.
    private func lookupSession(_ identity: Data) async throws -> (secret: String, leftMs: UInt64) {
        let started = now()
        let publicKey = try Self.publicKey(identity)
        guard let secret = try? await restoredSecret(publicKey, within: Self.lookupTimeoutMs) else { throw HomeserverError.Unavailable }
        return (secret, leftMs(of: Self.lookupTimeoutMs, since: started))
    }

    /// At least one, as bitkit-core takes no limit of zero.
    private func leftMs(of limitMs: UInt64, since started: ContinuousClock.Instant) -> UInt64 {
        let passed = UInt64(started.duration(to: now()) / .milliseconds(1))
        return limitMs > passed ? limitMs - passed : 1
    }

    /// As `restoredSessionSecret`, waiting no longer than `limitMs` for a session that is being restored.
    private func restoredSecret(_ publicKey: String, within limitMs: UInt64) async throws -> String? {
        let restored = restoredSessionSecret
        guard let secret = await withDeadline(.milliseconds(limitMs), { await restored(publicKey) }) else { throw HomeserverError.Timeout }
        return secret
    }

    private static func publicKey(_ identity: Data) throws -> String {
        do {
            return try pubkyPublicKeyFromBytes(bytes: identity)
        } catch {
            throw HomeserverError.Unavailable
        }
    }

    /// bitkit-core answers `Identity` when the homeserver refuses the session, and `AuthFailed` when it also refuses to
    /// restore it, as after its grant was revoked.
    private static func isSessionRefused(_ error: PubkyError) -> Bool {
        switch error {
        case .Identity, .AuthFailed:
            return true
        case .Refused, .InvalidInput, .InvalidCapabilities, .NoActiveFlow, .ResolutionFailed, .FetchFailed, .ProfileNotFound,
             .ProfileParseFailed, .KeyError, .WriteFailed, .SignupCodeRejected, .Transport, .ConcurrentUpdate:
            return false
        }
    }

    /// bitkit-core names the homeserver's status only in the reason.
    private static func refusal(_ reason: String) -> HomeserverError {
        reason == "Pubky session rejected (HTTP 403)" ? .Refused : .Unavailable
    }

    static func readError(_ error: Error) -> HomeserverError {
        switch error as? PubkyError {
        case let .Identity(reason):
            return refusal(reason)
        // bitkit-core reports a body over the read limit as invalid input that "exceeds ... bytes".
        case let .InvalidInput(reason) where reason.contains(" exceeds ") && reason.hasSuffix(" bytes"):
            return .TooLarge(limit: maxReadBytes)
        // It reports a read that ended at its own limit as any other lost connection.
        case let .Transport(reason) where reason.contains(" exceeded its time limit of "):
            return .Timeout
        default:
            return .Unavailable
        }
    }

    /// Only a refusal proves the write did not take effect; anything else may have applied.
    static func writeError(_ error: Error) -> HomeserverError {
        guard let error = error as? PubkyError else { return .Timeout }
        switch error {
        case let .Identity(reason):
            return refusal(reason)
        case .AuthFailed, .Refused:
            return .Unavailable
        case .InvalidCapabilities, .NoActiveFlow, .ResolutionFailed, .FetchFailed, .ProfileNotFound, .ProfileParseFailed, .KeyError,
             .WriteFailed, .InvalidInput, .SignupCodeRejected, .Transport, .ConcurrentUpdate:
            return .Timeout
        }
    }
}
