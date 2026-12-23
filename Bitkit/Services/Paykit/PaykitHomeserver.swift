import BitkitCore
import Foundation
import Paykit

/// Paykit v0.2's `WalletHomeserver` on the app's one Pubky grant session (`PubkySessionService`), read at each call and
/// never restored here. The signed-in identity's files go through that session; other identities' `/pub/` files are read
/// publicly by their `pubky://` address.
///
/// Paykit reads `Unavailable` and `Refused` as "nothing was sent", so a write that may have applied answers `Timeout`.
/// It starts another write to a path once the call for the earlier one returned, so no call returns before its request is
/// over: bitkit-core's requests run on when the app stops waiting, and the older write could land last.
final class PaykitHomeserver: WalletHomeserver, @unchecked Sendable {
    static let maxReadBytes: UInt64 = 5 * 1024 * 1024

    private let sessionSecret: (String) async -> String?
    private let deleteOwnFile: (_ secret: String, _ path: String) async throws -> Void
    private let getOwnFile: (_ secret: String, _ path: String) async throws -> Data?

    init(
        sessionSecret: @escaping (String) async -> String? = PaykitHomeserver.currentSessionSecret,
        deleteOwnFile: @escaping (_ secret: String, _ path: String) async throws -> Void = {
            try await pubkySessionDelete(sessionSecret: $0, path: $1)
        },
        getOwnFile: @escaping (_ secret: String, _ path: String) async throws -> Data? = {
            try await pubkySessionGet(sessionSecret: $0, path: $1, maxBytes: PaykitHomeserver.maxReadBytes)
        }
    ) {
        self.sessionSecret = sessionSecret
        self.deleteOwnFile = deleteOwnFile
        self.getOwnFile = getOwnFile
    }

    private static func currentSessionSecret(for publicKey: String) async -> String? {
        await PubkySessionService.shared.sessionSecret(for: publicKey)
    }

    func get(identity: Data, path: String) async throws -> Data? {
        let publicKey = try Self.publicKey(identity)
        do {
            if let secret = await sessionSecret(publicKey) {
                return try await getOwnFile(secret, path)
            }
            guard path.hasPrefix("/pub/") else { throw HomeserverError.Refused }
            return try await fetchPubkyFileBounded(uri: "pubky://\(publicKey)\(path)", maxBytes: Self.maxReadBytes)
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
            guard failure != .Refused, !(error is CancellationError), !Task.isCancelled else { throw failure }
            // bitkit-core fails a delete of a file that isn't there; Paykit asks that one to succeed.
            let remaining: Data?
            do {
                remaining = try await getOwnFile(secret, path)
            } catch _ {
                throw failure
            }
            guard remaining == nil else { throw failure }
        }
    }

    private func ownSessionSecret(_ identity: Data) async throws -> String {
        guard let secret = try await sessionSecret(Self.publicKey(identity)) else { throw HomeserverError.Refused }
        return secret
    }

    private static func publicKey(_ identity: Data) throws -> String {
        do {
            return try pubkyPublicKeyFromBytes(bytes: identity)
        } catch {
            throw HomeserverError.Refused
        }
    }

    static func readError(_ error: Error) -> HomeserverError {
        guard let error = error as? PubkyError else { return .Unavailable }
        switch error {
        case .Identity, .AuthFailed, .Refused:
            return .Refused
        case let .InvalidInput(reason):
            // bitkit-core reports a body over the read limit as invalid input that "exceeds ... bytes".
            return reason.contains(" exceeds ") && reason.hasSuffix(" bytes") ? .TooLarge(limit: maxReadBytes) : .Refused
        case .InvalidCapabilities, .NoActiveFlow, .ResolutionFailed, .FetchFailed, .ProfileNotFound, .ProfileParseFailed, .KeyError,
             .WriteFailed, .SignupCodeRejected, .Transport, .ConcurrentUpdate:
            return .Unavailable
        }
    }

    /// Only a refusal proves the write did not take effect; anything else may have applied.
    static func writeError(_ error: Error) -> HomeserverError {
        guard let error = error as? PubkyError else { return .Timeout }
        switch error {
        case .Identity, .AuthFailed, .Refused:
            return .Refused
        case .InvalidCapabilities, .NoActiveFlow, .ResolutionFailed, .FetchFailed, .ProfileNotFound, .ProfileParseFailed, .KeyError,
             .WriteFailed, .InvalidInput, .SignupCodeRejected, .Transport, .ConcurrentUpdate:
            return .Timeout
        }
    }
}
