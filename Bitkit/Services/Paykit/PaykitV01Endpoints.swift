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
    /// Set once by the update from a version that held a Pubky session, so v0.1 may have published that identity's
    /// endpoints from this device; cleared once they are removed.
    static let owedKey = "paykitV01EndpointsRemovalOwed"
    /// The identity the first restore after the update named, which the owed removal is for from then on.
    static let owedIdentityKey = "paykitV01EndpointsRemovalOwedIdentity"
    static let pageSize: UInt16 = 100

    /// The calls the removal makes, so a test can stand in for the homeserver: a page of a folder's listing after
    /// `cursor`, and a delete through the session.
    struct Session: Sendable {
        var list: @Sendable (_ dirPath: String, _ cursor: String?) async throws -> [String]
        var delete: @Sendable (_ path: String) async throws -> Void
    }

    /// For the session the launch restores: removes its identity's endpoints while the update still owes it, that is for
    /// the identity this device held on v0.1, and never for one signed in, created, adopted or restored from a backup since,
    /// which may still be live on a device with v0.1. The first restore after the update names that identity; a later
    /// restore of another one removes nothing. A failure only logs, so the next launch tries again.
    static func removeOnce(
        identity: String,
        defaults: UserDefaults = .standard,
        remove: @Sendable (String) async throws -> Void = { try await PaykitV01Endpoints.remove(identity: $0, isCurrent: { true }) }
    ) async {
        guard let identity = claimOwedRemoval(identity: identity, defaults: defaults) else { return }
        await removeClaimed(identity: identity, defaults: defaults, remove: remove)
    }

    /// Names `identity` as the one the owed removal is for, when no restore named one yet; returns it while the removal is
    /// owed for it, else nil. Synchronous, so the restore names it before any session change can drop the owed removal.
    static func claimOwedRemoval(identity: String, defaults: UserDefaults = .standard) -> String? {
        guard defaults.bool(forKey: owedKey), let identity = PubkyPublicKeyFormat.normalized(identity) else { return nil }
        if let owedIdentity = defaults.string(forKey: owedIdentityKey) {
            return owedIdentity == identity ? identity : nil
        }
        defaults.set(identity, forKey: owedIdentityKey)
        return identity
    }

    /// Removes the endpoints of the identity `claimOwedRemoval` named; the owed removal ends once they are gone.
    static func removeClaimed(
        identity: String,
        defaults: UserDefaults = .standard,
        remove: @Sendable (String) async throws -> Void = { try await PaykitV01Endpoints.remove(identity: $0, isCurrent: { true }) }
    ) async {
        do {
            try await remove(identity)
            defaults.removeObject(forKey: owedKey)
            defaults.removeObject(forKey: owedIdentityKey)
        } catch {
            Logger.warn("Paykit v0.1 endpoints not removed: \(error)", context: context)
        }
    }

    /// Ends the owed removal once `identity`'s endpoints are gone some other way, such as before a sign-out, so a later
    /// session of the same identity, perhaps live on a device with v0.1 by then, removes nothing.
    static func settleOwedRemoval(removedFor identity: String, defaults: UserDefaults = .standard) {
        guard let owed = defaults.string(forKey: owedIdentityKey), owed == PubkyPublicKeyFormat.normalized(identity) else { return }
        defaults.removeObject(forKey: owedKey)
        defaults.removeObject(forKey: owedIdentityKey)
    }

    /// The identity left this device, by a sign-out, a disconnect or a cleared adoption, whether or not its removal ran: a
    /// removal still owed ends, so signing it in again later, maybe live on a v0.1 device by then, deletes nothing.
    static func endOwedRemoval(defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: owedKey)
        defaults.removeObject(forKey: owedIdentityKey)
    }

    /// The session is about to change, by a sign-out, sign-in, creation, adoption or backup restore, before any restore
    /// after the update named the v0.1 identity: no removal is owed then, as the next session may hold another identity. Once
    /// named, the removal stays owed for that identity only, so a change that fails or keeps it does not lose it.
    static func dropUnnamedOwedRemoval(defaults: UserDefaults = .standard) {
        guard defaults.string(forKey: owedIdentityKey) == nil else { return }
        defaults.removeObject(forKey: owedKey)
    }

    /// Deletes the endpoint files under `identity`'s session, stopping once `isCurrent` turns false.
    static func remove(identity: String, isCurrent: @escaping @Sendable () -> Bool) async throws {
        try Task.checkCancellation()
        guard isCurrent() else { throw CancellationError() }
        let secret = try await PubkySessionService.shared.requireSessionSecret(expectedIdentity: identity)
        try await remove(identity: identity, sessionSecret: secret, isCurrent: isCurrent)
    }

    private static func remove(identity: String, sessionSecret secret: String, isCurrent: @escaping @Sendable () -> Bool) async throws {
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
            // Page by page: a folder can hold more files than one listing returns. A page that fails ends the listing, and
            // what the pages before listed is still deleted; a missing folder or page is the end of it.
            var cursor: String?
            repeat {
                let page: [String]
                do {
                    page = try await session.list(folder.path, cursor)
                } catch let PubkyError.FetchFailed(reason) where reason.contains("404") {
                    break
                } catch {
                    try check()
                    firstFailure = firstFailure ?? error
                    break
                }
                try check()
                files += page
                // A cursor that doesn't move would list the same page forever.
                cursor = page.count < pageSize || page.last == cursor ? nil : page.last
            } while cursor != nil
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
    /// v0.1 endpoints go first, so 3.2.0 contacts stop paying addresses this wallet may no longer hold. A wipe before this
    /// launch restored the session, as from the PIN screen, uses the stored one. Best effort, by `deadline`: a failure only
    /// logs.
    static func removeBeforeSessionEnds(
        by deadline: ContinuousClock.Instant,
        service: PubkySessionService = .shared,
        remove: @escaping @Sendable (PubkyGrantSession) async throws -> Void = { session in
            try await PaykitV01Endpoints.remove(identity: session.publicKey, sessionSecret: session.sessionSecret, isCurrent: { true })
        }
    ) async {
        let removed = await withDeadline(deadline) { () -> Bool in
            do {
                guard let session = try await service.currentOrStoredSession() else { return true }
                try await remove(session)
                settleOwedRemoval(removedFor: session.publicKey)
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
