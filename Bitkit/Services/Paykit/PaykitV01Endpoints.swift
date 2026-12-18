import BitkitCore
import Foundation

/// The public endpoint files Paykit v0.1 published, which older payers still read and pay: one file per method, under
/// Bitkit's app folder since 2.6.0 and directly under `/pub/paykit/v0/` before. Every other v0.1 file under
/// `/pub/paykit/` stays: the registry and shared state beside the old files, the profile copy, and what the backup
/// migration reads.
enum PaykitV01Endpoints {
    /// Each folder whose own files are endpoints, but for the ones it keeps; the same set Bitkit for Android removes, plus
    /// the app folder.
    static let folders: [(path: String, keeps: Set<String>)] = [
        ("/pub/paykit/v0/apps/bitkit/endpoints/", []),
        ("/pub/paykit/v0/", ["app-registry.json", "shared-state.bin"]),
    ]
    private static let context = "PaykitV01Endpoints"

    /// The session calls the removal makes, so a test can stand in for the homeserver.
    struct Session: Sendable {
        var list: @Sendable (_ dirPath: String) async throws -> [String]
        var delete: @Sendable (_ path: String) async throws -> Void
    }

    /// Deletes the endpoint files under `identity`'s session, stopping once `isCurrent` turns false.
    static func remove(identity: String, isCurrent: @escaping @Sendable () -> Bool) async throws {
        try Task.checkCancellation()
        guard isCurrent() else { throw CancellationError() }
        let secret = try await PubkySessionService.shared.requireSessionSecret(expectedIdentity: identity)
        try await remove(
            session: Session(
                list: { try await pubkySessionList(sessionSecret: secret, dirPath: $0) },
                delete: { try await pubkySessionDelete(sessionSecret: secret, path: $0) }
            ),
            isCurrent: isCurrent
        )
    }

    static func remove(session: Session, isCurrent: @escaping @Sendable () -> Bool) async throws {
        func check() throws {
            try Task.checkCancellation()
            guard isCurrent() else { throw CancellationError() }
        }
        // One file or folder that fails doesn't keep the others; the first failure is reported once every one was tried.
        var firstFailure: Error?
        for folder in folders {
            try check()
            let files: [String]
            do {
                files = try await session.list(folder.path)
            } catch let PubkyError.FetchFailed(reason) where reason.contains("404") {
                continue
            } catch {
                try check()
                firstFailure = firstFailure ?? error
                continue
            }
            for url in files {
                // A listing reaches into subfolders; only the folder's own files are endpoints.
                guard let range = url.range(of: folder.path) else { continue }
                let name = url[range.upperBound...]
                guard !name.isEmpty, !name.contains("/"), !folder.keeps.contains(String(name)) else { continue }
                try check()
                do {
                    try await session.delete(String(url[range.lowerBound...]))
                } catch let PubkyError.WriteFailed(reason) where reason.contains("404") {
                    // Already gone: bitkit-core reports a delete of a missing file as a failed write.
                } catch {
                    try check()
                    firstFailure = firstFailure ?? error
                }
            }
        }
        if let firstFailure {
            throw firstFailure
        }
    }

    /// For a wallet wipe, a sign-out or a profile deletion, while the session still holds `/pub/paykit/`: the identity's
    /// v0.1 endpoints go first, so 3.2.0 contacts stop paying addresses this wallet may no longer hold. Best effort, within
    /// `timeout`: a failure only logs.
    static func removeBeforeSessionEnds(timeout: Duration = .seconds(10)) async {
        guard let identity = await PubkyService.currentPublicKey() else { return }
        let removed = await withDeadline(timeout) { () -> Bool in
            do {
                try await remove(identity: identity, isCurrent: { true })
                return true
            } catch {
                Logger.warn("Paykit v0.1 endpoints not removed: \(error)", context: context)
                return false
            }
        }
        if removed == nil {
            Logger.warn("Paykit v0.1 endpoint removal timed out", context: context)
        }
    }
}
