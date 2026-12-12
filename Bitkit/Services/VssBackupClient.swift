import CryptoKit
import Foundation
import VssRustClientFfi

/// Owns setup and calls until both native slots can be retired together.
/// Calls remain concurrent; reset closes admission and waits without holding a network lock.
actor VssClientCoordinator {
    enum Domain { case app, ldk }

    private struct Setup {
        let id = UUID()
        let task: Task<Void, Error>
    }

    private var generation = UUID()
    private var setups: [Domain: Setup] = [:]
    private var ready: Set<Domain> = []
    private var activeCalls = 0
    private var resetting = false
    private var idleWaiters: [CheckedContinuation<Void, Never>] = []
    private var resetWaiters: [CheckedContinuation<Void, Never>] = []

    func withClient<T>(
        domain: Domain,
        setup: @escaping () async throws -> Void,
        operation: () async throws -> T
    ) async throws -> T {
        try Task.checkCancellation()
        guard !resetting else { throw CancellationError() }
        let owner = generation
        activeCalls += 1
        defer { finishCall() }

        let result: Result<T, Error>
        do {
            try await awaitSetup(domain: domain, owner: owner, action: setup)
            try validate(owner)
            result = try await .success(operation())
        } catch {
            result = .failure(error)
        }
        try validate(owner)
        return try result.get()
    }

    /// Cancellation of the caller cannot abandon retirement. Native calls already
    /// admitted may finish, but their results cannot escape into the next owner.
    func reset(shutdown: () -> Void) async {
        if resetting {
            await withCheckedContinuation { resetWaiters.append($0) }
            return
        }
        await closeAdmission()
        shutdown()
        reopenAdmission()
    }

    /// Keep admission closed while the caller replaces or removes wallet credentials.
    func withSuspendedClients<T>(shutdown: () -> Void, operation: () async throws -> T) async throws -> T {
        while resetting {
            await withCheckedContinuation { resetWaiters.append($0) }
        }
        await closeAdmission()
        shutdown()
        defer { reopenAdmission() }
        return try await operation()
    }

    private func closeAdmission() async {
        resetting = true
        generation = UUID()
        setups.values.forEach { $0.task.cancel() }
        if activeCalls > 0 {
            await withCheckedContinuation { idleWaiters.append($0) }
        }
    }

    private func reopenAdmission() {
        setups.removeAll()
        ready.removeAll()
        resetting = false
        let waiters = resetWaiters
        resetWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }

    private func awaitSetup(domain: Domain, owner: UUID, action: @escaping () async throws -> Void) async throws {
        if ready.contains(domain) {
            return
        }
        let setup: Setup
        if let existing = setups[domain] {
            setup = existing
        } else {
            setup = Setup(task: Task { try await action() })
            setups[domain] = setup
        }
        do {
            try await setup.task.value
            guard !resetting, generation == owner else { throw CancellationError() }
            if setups[domain]?.id == setup.id {
                ready.insert(domain)
                setups[domain] = nil
            }
        } catch {
            if generation == owner, setups[domain]?.id == setup.id {
                setups[domain] = nil
            }
            throw error
        }
    }

    private func validate(_ owner: UUID) throws {
        try Task.checkCancellation()
        guard !resetting, generation == owner else { throw CancellationError() }
    }

    private func finishCall() {
        activeCalls -= 1
        if activeCalls == 0 {
            let waiters = idleWaiters
            idleWaiters.removeAll()
            waiters.forEach { $0.resume() }
        }
    }
}

struct VssMergeConflict: LocalizedError {
    let key: String

    var errorDescription: String? {
        "VSS '\(key)' kept changing while merging"
    }
}

class VssBackupClient {
    struct SetupTimeout: Error {}

    private static let mergeAttempts = 5
    /// The version an unconditional write resets a key to. An app version from before conditional writes stores that way,
    /// so a copy at this version may hold another device's data even when this device last saw it.
    static let legacyVersion: Int64 = 1

    static let shared = VssBackupClient()

    private let coordinator = VssClientCoordinator()

    /// ldk-node's network graph object, in its default namespace.
    static let ldkNetworkGraphKey = "network_graph"
    /// ldk-node's scorer, in its default namespace.
    static let ldkScorerKey = "scorer"
    /// The scorer and the external scores cache earlier versions stored, which the manual reset deletes. The one-time
    /// cleanup leaves the cache to ldk-node, which removes it itself after a start.
    static let ldkScorerKeys = [ldkScorerKey, "external_pathfinding_scores_cache"]
    /// Written by ldk-node to a store that uses its current (V1) key schema; a store from before has none.
    static let ldkSchemaVersionKey = "vss_schema_version"
    private let seenLock = NSLock()
    private var seenDigests: [String: Set<Data>] = [:]

    private init() {}

    func reset() async {
        await coordinator.reset { shutdownClients() }
    }

    func withSuspendedClients<T>(_ operation: () async throws -> T) async throws -> T {
        try await coordinator.withSuspendedClients(shutdown: { shutdownClients() }, operation: operation)
    }

    /// Runs while admission is closed, so no admitted call can record a copy as seen after the old wallet's are forgotten.
    private func shutdownClients() {
        vssShutdownClient()
        vssShutdownLdkClient()
        seenLock.withLock { seenDigests.removeAll() }
    }

    /// Returns LNURL-auth params when configured. Callers fail closed if this returns nil.
    private func getLnurlAuthParams(walletIndex: Int) async throws
        -> (vssUrl: String, storeId: String, mnemonic: String, passphrase: String?, lnurlAuthServerUrl: String)?
    {
        let lnurlAuthServerUrl = Env.lnurlAuthServerUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !lnurlAuthServerUrl.isEmpty else { return nil }
        guard let mnemonic = try Keychain.loadString(key: .bip39Mnemonic(index: walletIndex)) else {
            throw CustomServiceError.mnemonicNotFound
        }
        let passphraseRaw = try Keychain.loadString(key: .bip39Passphrase(index: walletIndex))
        let passphrase = passphraseRaw?.isEmpty == true ? nil : passphraseRaw
        let storeId = try vssDeriveStoreId(
            prefix: Env.vssStoreIdPrefix,
            mnemonic: mnemonic,
            passphrase: passphrase
        )
        return (Env.vssServerUrl, storeId, mnemonic, passphrase, lnurlAuthServerUrl)
    }

    private func setup(walletIndex: Int = 0) async throws {
        do {
            try await withSetupTimeout { [self] in
                Logger.debug("VSS client setting up…", context: "VssBackupClient")
                let vssUrl = Env.vssServerUrl
                Logger.debug("Building VSS client with vssUrl: '\(vssUrl)'", context: "VssBackupClient")

                guard let params = try await getLnurlAuthParams(walletIndex: walletIndex) else {
                    throw CustomServiceError.vssAuthRequired
                }
                try await vssNewClientWithLnurlAuth(
                    baseUrl: params.vssUrl,
                    storeId: params.storeId,
                    mnemonic: params.mnemonic,
                    passphrase: params.passphrase,
                    lnurlAuthServerUrl: params.lnurlAuthServerUrl,
                    keyDomain: Env.lnurlAuthKeyDomain
                )
                Logger.info("VSS client setup with server: '\(vssUrl)'", context: "VssBackupClient")
            }
        } catch {
            Logger.error("VSS client setup error: \(error)", context: "VssBackupClient")
            throw error
        }
    }

    /// Lazily initializes the LDK VSS client, which the routing data deletes and the debug screen use. Only runs when
    /// lnurl auth is configured.
    private func setupLdk(walletIndex: Int = 0) async throws {
        let startedAt = Date()
        guard let params = try await getLnurlAuthParams(walletIndex: walletIndex) else {
            throw CustomServiceError.vssAuthRequired
        }
        do {
            try await withSetupTimeout {
                Logger.debug("VSS LDK client setting up…", context: "VssBackupClient")
                try await vssNewLdkClientWithLnurlAuth(
                    baseUrl: params.vssUrl,
                    storeId: params.storeId,
                    mnemonic: params.mnemonic,
                    passphrase: params.passphrase,
                    lnurlAuthServerUrl: params.lnurlAuthServerUrl,
                    keyDomain: Env.lnurlAuthKeyDomain
                )
                let elapsedMs = Int(Date().timeIntervalSince(startedAt) * 1000)
                Logger.info("VSS LDK client setup with server: '\(params.vssUrl)' in \(elapsedMs) ms", context: "VssBackupClient")
            }
        } catch {
            Logger.error("VSS LDK client setup error: \(error)", context: "VssBackupClient")
            throw error
        }
    }

    func putObject(key: String, data: Data) async throws -> VssItem {
        try await coordinator.withClient(domain: .app, setup: { [self] in try await setup() }) {
            Logger.debug("VSS 'putObject' call for '\(key)'", context: "VssBackupClient")

            do {
                let item = try await vssStore(key: key, value: data)
                Logger.debug("VSS 'putObject' success for '\(key)' at version: \(item.version)", context: "VssBackupClient")
                return item
            } catch {
                Logger.debug("VSS 'putObject' error for '\(key)': \(error)", context: "VssBackupClient")
                throw error
            }
        }
    }

    /// Uploads `key` only over the stored copy it has just checked, so a copy another device on the same wallet stored in
    /// the meantime is never replaced unseen. Each try lists the stored version and, unless it is still at `seenVersion`
    /// (the version this device last wrote or merged), downloads the copy and hands it to `merge` to fold into local
    /// state first; then it stores what `build` returns over that version. A copy stored in between starts the next try.
    /// A copy this build cannot read or decode is written over, so it never blocks the upload. Returns the version stored.
    func putMerged(
        key: String,
        seenVersion: Int64,
        merge: (Data) async throws -> Void,
        build: () async throws -> Data
    ) async throws -> Int64 {
        try await coordinator.withClient(domain: .app, setup: { [self] in try await setup() }) {
            for attempt in 1 ... Self.mergeAttempts {
                try Task.checkCancellation()
                let listed = try await listedVersion(key: key)
                let stored = if let listed, Self.isNewVersion(listed, seen: seenVersion) {
                    try await readStored(key: key, listed: listed)
                } else {
                    listed.map { (version: $0, value: Data?.none) }
                }
                let isOwnCopy = stored?.value.map { isSeen(key: key, value: $0) } ?? false
                if let value = stored?.value, !isOwnCopy {
                    do {
                        try await merge(value)
                        markSeen(key: key, value: value)
                    } catch where error is DecodingError || error is UnreadableStoredCopy {
                        Logger.warn("Replacing stored '\(key)' that this build cannot decode", context: "VssBackupClient")
                    }
                }
                let item = try await ConditionalKeyValue(key: key, value: build(), expectedVersion: stored?.version ?? 0)
                markSeen(key: key, value: item.value)
                do {
                    let version = try await vssPutConditional(items: [item]).first?.version ?? item.expectedVersion + 1
                    Logger.debug("VSS 'putMerged' success for '\(key)' at version: \(version)", context: "VssBackupClient")
                    return version
                } catch ConditionalWriteError.Conflict {
                    Logger.debug("Retrying VSS 'putMerged' for '\(key)' after a concurrent write (\(attempt))", context: "VssBackupClient")
                }
            }
            throw VssMergeConflict(key: key)
        }
    }

    /// Whether `value` is a copy of `key` this device wrote, merged or restored since setup, so merging it again would
    /// only undo what changed here since.
    func isSeen(key: String, value: Data) -> Bool {
        let digest = Data(SHA256.hash(data: value))
        return seenLock.withLock { seenDigests[key]?.contains(digest) ?? false }
    }

    func markSeen(key: String, value: Data) {
        let digest = Data(SHA256.hash(data: value))
        _ = seenLock.withLock { seenDigests[key, default: []].insert(digest) }
    }

    /// The version to replace was listed before this read, so a copy another device writes meanwhile is either read and
    /// merged or makes the conditional write conflict, never replaced unread.
    private func readStored(key: String, listed: Int64) async throws -> (version: Int64, value: Data?)? {
        do {
            return try await vssGet(key: key).map { (version: $0.version, value: $0.value) }
        } catch VssError.GetError {
            Logger.warn("Replacing stored '\(key)' that this build cannot read", context: "VssBackupClient")
            return (version: listed, value: nil)
        }
    }

    /// The version stored for `key`, or nil when nothing is stored, without downloading the value.
    func storedVersion(key: String) async throws -> Int64? {
        try await coordinator.withClient(domain: .app, setup: { [self] in try await setup() }) {
            try await listedVersion(key: key)
        }
    }

    private func listedVersion(key: String) async throws -> Int64? {
        try await vssListKeys(prefix: key).first { $0.key == key }?.version
    }

    /// Whether a copy stored at `stored` may hold changes this device has not seen at `seen`.
    static func isNewVersion(_ stored: Int64, seen: Int64) -> Bool {
        stored != seen || stored == legacyVersion
    }

    func getObject(key: String) async throws -> VssItem? {
        try await coordinator.withClient(domain: .app, setup: { [self] in try await setup() }) {
            Logger.debug("VSS 'getObject' call for '\(key)'", context: "VssBackupClient")

            do {
                if let item = try await vssGet(key: key) {
                    Logger.debug("VSS 'getObject' success for '\(key)' at version \(item.version)", context: "VssBackupClient")
                    return item
                } else {
                    Logger.debug("VSS 'getObject' success null for '\(key)'", context: "VssBackupClient")
                    return nil
                }
            } catch {
                Logger.warn("VSS 'getObject' error for '\(key)': \(error)", context: "VssBackupClient")
                throw error
            }
        }
    }

    func listKeys() async throws -> [String] {
        let versions = try await listKeyVersions()
        return versions.map(\.key)
    }

    /// Returns app-level keys with version info (for debug UI).
    func listKeyVersions() async throws -> [KeyVersion] {
        try await coordinator.withClient(domain: .app, setup: { [self] in try await setup() }) {
            Logger.debug("VSS 'listKeyVersions' call", context: "VssBackupClient")
            do {
                let versions = try await vssListKeys(prefix: nil)
                Logger.debug("VSS 'listKeyVersions' success: \(versions.count) key(s)", context: "VssBackupClient")
                return versions
            } catch {
                Logger.debug("VSS 'listKeyVersions' error: \(error)", context: "VssBackupClient")
                throw error
            }
        }
    }

    /// Deletes a single app-level key.
    func deleteKey(_ key: String) async throws -> Bool {
        try await coordinator.withClient(domain: .app, setup: { [self] in try await setup() }) {
            Logger.debug("VSS 'deleteKey' call for '\(key)'", context: "VssBackupClient")
            do {
                let wasDeleted = try await vssDelete(key: key)
                Logger.debug("VSS 'deleteKey' success for '\(key)': \(wasDeleted)", context: "VssBackupClient")
                return wasDeleted
            } catch {
                Logger.debug("VSS 'deleteKey' error for '\(key)': \(error)", context: "VssBackupClient")
                throw error
            }
        }
    }

    /// Deletes all app-level keys (lists then deletes each).
    func deleteAllKeys() async throws {
        try await coordinator.withClient(domain: .app, setup: { [self] in try await setup() }) {
            let versions = try await vssListKeys(prefix: nil)
            for version in versions {
                _ = try await vssDelete(key: version.key)
            }
        }
    }

    // MARK: - LDK namespace keys (requires FFI with LdkNamespace support)

    private static let ldkNamespacesForList: [LdkNamespace] = [
        .default,
        .monitors,
        .archivedMonitors,
    ]

    /// Returns all LDK keys across default, monitors, and archivedMonitors namespaces.
    func listAllKeysTaggedLdk() async throws -> [(LdkNamespace, KeyVersion)] {
        try await coordinator.withClient(domain: .ldk, setup: { [self] in try await setupLdk() }) {
            Logger.debug("VSS 'listAllKeysTaggedLdk' call", context: "VssBackupClient")
            var result: [(LdkNamespace, KeyVersion)] = []
            for ns in Self.ldkNamespacesForList {
                do {
                    let keys = try await vssLdkListKeys(namespace: ns)
                    result.append(contentsOf: keys.map { (ns, $0) })
                } catch {
                    Logger.debug("VSS 'listAllKeysTaggedLdk' error for namespace \(ns): \(error)", context: "VssBackupClient")
                    throw error
                }
            }
            Logger.debug("VSS 'listAllKeysTaggedLdk' success: \(result.count) key(s)", context: "VssBackupClient")
            return result
        }
    }

    /// Gets a single LDK key value by key and namespace.
    func getObjectLdk(key: String, namespace: LdkNamespace) async throws -> VssItem? {
        try await coordinator.withClient(domain: .ldk, setup: { [self] in try await setupLdk() }) {
            Logger.debug("VSS 'getObjectLdk' call for '\(key)'", context: "VssBackupClient")
            do {
                return try await vssLdkGet(key: key, namespace: namespace)
            } catch {
                Logger.debug("VSS 'getObjectLdk' error for '\(key)': \(error)", context: "VssBackupClient")
                throw error
            }
        }
    }

    /// Deletes a single LDK key by key and namespace.
    func deleteObjectLdk(key: String, namespace: LdkNamespace) async throws -> Bool {
        try await coordinator.withClient(domain: .ldk, setup: { [self] in try await setupLdk() }) {
            Logger.debug("VSS 'deleteObjectLdk' call for '\(key)'", context: "VssBackupClient")
            do {
                let wasDeleted = try await vssLdkDelete(key: key, namespace: namespace)
                Logger.debug("VSS 'deleteObjectLdk' success for '\(key)': \(wasDeleted)", context: "VssBackupClient")
                return wasDeleted
            } catch {
                Logger.debug("VSS 'deleteObjectLdk' error for '\(key)': \(error)", context: "VssBackupClient")
                throw error
            }
        }
    }

    /// Deletes `keys` of ldk-node's default namespace in order, and nothing else. A caller that gave up cancels this, so
    /// each delete is preceded by a cancellation check.
    static func deleteLdkDefaultKeys(_ keys: [String], delete: (String, LdkNamespace) async throws -> Bool) async throws {
        for key in keys {
            try Task.checkCancellation()
            _ = try await delete(key, .default)
        }
    }

    /// One coordinated call for all keys: a wipe or wallet change in between fails it instead of sending the remaining
    /// deletes to the next wallet's store.
    private func deleteLdkDefaultKeys(_ keys: [String]) async throws {
        try await coordinator.withClient(domain: .ldk, setup: { [self] in try await setupLdk() }) {
            try await Self.deleteLdkDefaultKeys(keys) { key, namespace in
                try await vssLdkDelete(key: key, namespace: namespace)
            }
        }
    }

    /// Deletes the network graph ldk-node stored in VSS and nothing else. A key that is already missing is not an error.
    func deleteLdkNetworkGraph() async throws {
        try await deleteLdkDefaultKeys([Self.ldkNetworkGraphKey])
        Logger.info("Cleared LDK network graph from VSS", context: "VssBackupClient")
    }

    /// Whether ldk-node's store uses the key schema the LDK client addresses (V1). ldk-node writes `vss_schema_version`
    /// to such a store only; in a store from before (V0) the client's keys match nothing, so its deletes remove nothing
    /// and still report success.
    func ldkStoreUsesCurrentKeySchema() async throws -> Bool {
        try Task.checkCancellation()
        return try await getObjectLdk(key: Self.ldkSchemaVersionKey, namespace: .default) != nil
    }

    /// Deletes ldk-node's scorer in VSS and nothing else. A key that is already missing is not an error.
    func deleteLdkScorer() async throws {
        try await deleteLdkDefaultKeys([Self.ldkScorerKey])
        Logger.info("Cleared LDK scorer from VSS", context: "VssBackupClient")
    }

    /// A caller that gave up cancels this, so each delete is preceded by a cancellation check: a reset that timed out
    /// does not go on to delete under the node started after it. A delete already sent when the reset timed out can
    /// still land after the caller released its lock; the reset reports a failure either way.
    func deleteLdkScorerCache() async throws {
        try await deleteLdkDefaultKeys(Self.ldkScorerKeys)
        Logger.info("Cleared LDK scorer cache from VSS", context: "VssBackupClient")
    }

    func withSetupTimeout<T>(seconds: TimeInterval = 30, operation: @escaping () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask {
                try await operation()
            }

            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                throw AppError(message: "Operation timed out", debugMessage: "Timeout after \(seconds) seconds", underlyingError: SetupTimeout())
            }

            let result = try await group.next()!
            group.cancelAll()
            return result
        }
    }
}

/// A stored copy this build can't decode, which reads the same on every retry.
struct UnreadableStoredCopy: Error, CustomStringConvertible {
    let underlying: Error
    var description: String {
        "\(underlying)"
    }
}
