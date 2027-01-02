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
    /// endpoints from this device; cleared once the first restore named the identity.
    static let owedKey = "paykitV01EndpointsRemovalOwed"
    /// The identities whose removal waits until a Paykit wallet can open: the one the first restore after the update named.
    static let owedIdentitiesKey = "paykitV01EndpointsRemovalOwedIdentities"
    /// The identities whose removal the user asked for, which waits for no wallet: one whose sharing was switched off in 3.2,
    /// and each one that left this device before its removal was done.
    static let askedIdentitiesKey = "paykitV01EndpointsRemovalAskedIdentities"
    static let pageSize: UInt16 = 100
    private static let lock = NSLock()

    /// The calls the removal makes, so a test can stand in for the homeserver: a page of a folder's listing after
    /// `cursor`, and a delete through the session.
    struct Session: Sendable {
        var list: @Sendable (_ dirPath: String, _ cursor: String?) async throws -> [String]
        var delete: @Sendable (_ path: String) async throws -> Void
    }

    /// For a session that was restored or signed in: removes its identity's endpoints while that is owed. That is so for the
    /// identity this device held on v0.1, which the first restore after the update names, and for one a sign-out left before
    /// they were gone; never for another one, which may still be live on a device with v0.1. A failure only logs, so the
    /// next launch or sign-in tries again.
    static func removeOnce(
        identity: String,
        isPaykitAvailable: Bool = PaykitFeatureFlags.isUIAvailable,
        defaults: UserDefaults = .standard,
        remove: @Sendable (String) async throws -> Void = { try await PaykitV01Endpoints.remove(identity: $0, isCurrent: { true }) }
    ) async {
        guard let identity = claimOwedRemoval(identity: identity, isPaykitAvailable: isPaykitAvailable, defaults: defaults) else { return }
        await removeClaimed(identity: identity, defaults: defaults, remove: remove)
    }

    /// Names `identity` as the one the update's removal is for, when no restore named one yet; returns it while a removal is
    /// owed for it, else nil. Synchronous, so the restore names it before any session change can drop the owed removal.
    /// Where no Paykit wallet can open nothing would take the endpoints' place: they stay, and their removal stays owed, unless
    /// the user asked for it.
    static func claimOwedRemoval(
        identity: String,
        isPaykitAvailable: Bool = PaykitFeatureFlags.isUIAvailable,
        defaults: UserDefaults = .standard
    ) -> String? {
        guard let identity = PubkyPublicKeyFormat.normalized(identity) else { return nil }
        if defaults.bool(forKey: owedKey) {
            let isAskedFor = defaults.bool(forKey: AppDataMigrations.publicPaykitCleanupPendingKey)
            oweRemoval(for: identity, in: isAskedFor ? askedIdentitiesKey : owedIdentitiesKey, defaults: defaults)
            dropUnnamedOwedRemoval(defaults: defaults)
        }
        let isOwed = identities(in: askedIdentitiesKey, defaults).contains(identity) ||
            (isPaykitAvailable && identities(in: owedIdentitiesKey, defaults).contains(identity))
        return isOwed ? identity : nil
    }

    private static func identities(in key: String, _ defaults: UserDefaults) -> [String] {
        defaults.stringArray(forKey: key) ?? []
    }

    /// Reads and writes the list in one step.
    private static func updateIdentities(in key: String, _ defaults: UserDefaults, _ change: ([String]) -> [String]) {
        lock.withLock {
            let changed = change(identities(in: key, defaults))
            defaults.set(changed.isEmpty ? nil : changed, forKey: key)
        }
    }

    /// For a wallet wipe: clears the preferences but for the identities whose removal was asked for, so each one's next sign-in
    /// still does it. In one write, so a wipe cut off around it and continued keeps them, and under the lock, so a removal that
    /// ends meanwhile isn't owed again.
    static func clearPreferences(_ defaults: UserDefaults = .standard, domain: String) {
        lock.withLock {
            if let asked = defaults.stringArray(forKey: askedIdentitiesKey) {
                defaults.setPersistentDomain([askedIdentitiesKey: asked], forName: domain)
            } else {
                defaults.removePersistentDomain(forName: domain)
            }
        }
    }

    /// Whether the preferences in `domain` reached the disk as they are, read under the lock, so a removal that ends meanwhile
    /// doesn't change them in between.
    static func arePreferencesSaved(_ defaults: UserDefaults = .standard, domain: String) -> Bool {
        lock.withLock {
            guard let expected = defaults.persistentDomain(forName: domain),
                  defaults.synchronize(),
                  let saved = defaults.persistentDomain(forName: domain)
            else { return false }
            return NSDictionary(dictionary: expected).isEqual(to: saved)
        }
    }

    private static func oweRemoval(for identity: String, in key: String, defaults: UserDefaults) {
        guard let identity = PubkyPublicKeyFormat.normalized(identity) else { return }
        updateIdentities(in: key, defaults) { $0.contains(identity) ? $0 : $0 + [identity] }
    }

    /// The user has `identity` leave this device, so its removal is owed until it is done, whatever comes between.
    static func askForRemoval(identity: String, defaults: UserDefaults = .standard) {
        oweRemoval(for: identity, in: askedIdentitiesKey, defaults: defaults)
    }

    /// Removes the endpoints of the identity `claimOwedRemoval` named; the owed removal ends once they are gone.
    static func removeClaimed(
        identity: String,
        defaults: UserDefaults = .standard,
        remove: @Sendable (String) async throws -> Void = { try await PaykitV01Endpoints.remove(identity: $0, isCurrent: { true }) }
    ) async {
        do {
            try await remove(identity)
            settleOwedRemoval(removedFor: identity, defaults: defaults)
        } catch {
            Logger.warn("Paykit v0.1 endpoints not removed: \(error)", context: context)
        }
    }

    /// Ends the removal owed for `identity` once its endpoints are gone, so a later session of it, perhaps live on a device
    /// with v0.1 by then, removes nothing.
    static func settleOwedRemoval(removedFor identity: String, defaults: UserDefaults = .standard) {
        let identity = PubkyPublicKeyFormat.normalized(identity)
        for key in [owedIdentitiesKey, askedIdentitiesKey] {
            updateIdentities(in: key, defaults) { $0.filter { $0 != identity } }
        }
    }

    /// The session is about to change, by a sign-out, sign-in, creation, adoption or backup restore, before any restore
    /// after the update named the v0.1 identity: that removal is no longer owed, as the next session may hold another
    /// identity. One owed for a named identity stays, so a change that fails or keeps it does not lose it.
    static func dropUnnamedOwedRemoval(defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: owedKey)
        defaults.removeObject(forKey: AppDataMigrations.publicPaykitCleanupPendingKey)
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
    /// launch restored the session, as from the PIN screen, uses the stored one. Best effort, by `deadline`: a removal that
    /// fails, runs out of time or is cut off with the app stays owed, so the identity's next sign-in here does it.
    static func removeBeforeSessionEnds(
        by deadline: ContinuousClock.Instant,
        service: PubkySessionService = .shared,
        defaults: UserDefaults = .standard,
        remove: @escaping @Sendable (PubkyGrantSession) async throws -> Void = { session in
            try await PaykitV01Endpoints.remove(identity: session.publicKey, sessionSecret: session.sessionSecret, isCurrent: { true })
        }
    ) async {
        let removed = await withDeadline(deadline) { () -> Bool in
            do {
                guard let session = try await service.currentOrStoredSession() else { return true }
                askForRemoval(identity: session.publicKey, defaults: defaults)
                try await remove(session)
                settleOwedRemoval(removedFor: session.publicKey, defaults: defaults)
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
