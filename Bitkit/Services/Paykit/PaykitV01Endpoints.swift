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
    /// The identities whose endpoints were removed after the update, so a restored session removes them once for each.
    static let removedKey = "paykitV01PublicEndpointsRemoved"
    static let pageSize: UInt16 = 100

    /// The calls the removal makes, so a test can stand in for the homeserver: a page of a folder's listing after
    /// `cursor`, and a delete through the session.
    struct Session: Sendable {
        var list: @Sendable (_ dirPath: String, _ cursor: String?) async throws -> [String]
        var delete: @Sendable (_ path: String) async throws -> Void
    }

    /// For a session restored after the update from v0.1: removes the identity's endpoints unless that already succeeded
    /// for it, and remembers a removal that did. A failure only logs, so the next restore tries again.
    static func removeOnce(
        identity: String,
        defaults: UserDefaults = .standard,
        remove: @Sendable (String) async throws -> Void = { try await PaykitV01Endpoints.remove(identity: $0, isCurrent: { true }) }
    ) async {
        guard let identity = PubkyPublicKeyFormat.normalized(identity),
              !(defaults.stringArray(forKey: removedKey) ?? []).contains(identity) else { return }
        do {
            try await remove(identity)
            defaults.set(Array(Set(defaults.stringArray(forKey: removedKey) ?? []).union([identity])).sorted(), forKey: removedKey)
        } catch {
            Logger.warn("Paykit v0.1 endpoints not removed: \(error)", context: context)
        }
    }

    /// Deletes the endpoint files under `identity`'s session, stopping once `isCurrent` turns false.
    static func remove(identity: String, isCurrent: @escaping @Sendable () -> Bool) async throws {
        try Task.checkCancellation()
        guard isCurrent() else { throw CancellationError() }
        let secret = try await PubkySessionService.shared.requireSessionSecret(expectedIdentity: identity)
        let owner = PubkyPublicKeyFormat.normalized(identity).map { String($0.dropFirst("pubky".count)) } ?? identity
        try await remove(
            session: Session(
                list: { try await PubkyService.listPublicDirectoryPage(uri: "pubky://\(owner)\($0)", cursor: $1, limit: pageSize) },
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
            var files: [String] = []
            do {
                // Page by page: a folder can hold more files than one listing returns.
                var cursor: String?
                repeat {
                    let page = try await session.list(folder.path, cursor)
                    files += page
                    cursor = page.count < pageSize ? nil : page.last
                    try check()
                } while cursor != nil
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
