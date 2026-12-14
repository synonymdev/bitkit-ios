import CryptoKit
import Foundation
import VssRustClientFfi

/// A setup was still running when the client was reset. Whether it then finished, failed, or was cancelled by the reset,
/// what it set up belongs to the wallet before the reset, and the call is to be made again.
struct VssSetupSupersededError: LocalizedError {
    var errorDescription: String? {
        "VSS client was reset during its setup"
    }
}

/// Actor to coordinate VSS client setup (ensures only one setup runs at a time)
actor VssSetupCoordinator {
    private enum SetupState {
        case idle
        case inProgress(Task<Void, Error>)
        case completed
    }

    private var state: SetupState = .idle
    /// Raised by every reset. A setup counts only if this is unchanged since it began.
    private(set) var generation = 0

    func awaitSetup(setupAction: @escaping () async throws -> Void) async throws {
        switch state {
        case .completed:
            Logger.debug("VssSetupCoordinator: already completed, returning", context: "VssBackupClient")
            return

        case let .inProgress(existingTask):
            Logger.debug("VssSetupCoordinator: setup in progress, waiting for existing task", context: "VssBackupClient")
            let startGeneration = generation
            do {
                try await existingTask.value
            } catch {
                // A reset cancels the setup, which then fails with a cancellation the caller would not retry.
                guard generation == startGeneration else { throw VssSetupSupersededError() }
                throw error
            }
            guard generation == startGeneration else { throw VssSetupSupersededError() }
            Logger.debug("VssSetupCoordinator: existing task completed", context: "VssBackupClient")
            return

        case .idle:
            Logger.debug("VssSetupCoordinator: idle, starting new setup", context: "VssBackupClient")
            let task = Task {
                try await setupAction()
            }
            state = .inProgress(task)
            let startGeneration = generation

            do {
                try await task.value
            } catch {
                // A reset already made way for a newer setup. It cancelled this one, which fails with a cancellation
                // the caller would not retry.
                guard generation == startGeneration else {
                    Logger.debug("VssSetupCoordinator: setup failed after a reset, state left as is", context: "VssBackupClient")
                    throw VssSetupSupersededError()
                }
                // Reset on any error to allow retry attempts
                state = .idle
                Logger.debug("VssSetupCoordinator: setup failed, resetting to idle", context: "VssBackupClient")
                throw error
            }
            // Reset while it ran: what it set up is the previous wallet's client, so it is not marked as set up and
            // the caller's request is not sent through it.
            guard generation == startGeneration else {
                Logger.debug("VssSetupCoordinator: setup finished after a reset, not marking completed", context: "VssBackupClient")
                throw VssSetupSupersededError()
            }
            state = .completed
            Logger.debug("VssSetupCoordinator: setup completed successfully", context: "VssBackupClient")
        }
    }

    func reset() {
        Logger.debug("VssSetupCoordinator: reset called", context: "VssBackupClient")
        if case let .inProgress(task) = state {
            task.cancel()
        }
        generation += 1
        state = .idle
    }
}

/// Tells whether the LDK VSS client installed last belongs to the wallet in use.
///
/// The client is one per process and a setup cannot be stopped once it called into the library, so a setup begun for a
/// wallet since wiped can finish late and install that wallet's client over the current one. Every reset raises the
/// generation; a client counts as current only when the setup that installed it began in the current generation.
final class LdkVssClientGeneration: @unchecked Sendable {
    private let lock = NSLock()
    private var generation = 0
    private var installedBy: Int?

    /// Call when a setup begins, before it reads the wallet's secrets.
    func beginSetup() -> Int {
        lock.withLock { generation }
    }

    /// Call when the setup begun at `setupGeneration` has installed its client.
    func didInstallClient(setupGeneration: Int) {
        lock.withLock { installedBy = setupGeneration }
    }

    func reset() {
        lock.withLock { generation += 1 }
    }

    var isInstalledClientCurrent: Bool {
        lock.withLock { installedBy == generation }
    }
}

struct VssMergeConflict: LocalizedError {
    let key: String

    var errorDescription: String? {
        "VSS '\(key)' kept changing while merging"
    }
}

class VssBackupClient {
    private static let mergeAttempts = 5
    /// The version an unconditional write resets a key to. An app version from before conditional writes stores that way,
    /// so a copy at this version may hold another device's data even when this device last saw it.
    static let legacyVersion: Int64 = 1

    static let shared = VssBackupClient()

    private let setupCoordinator = VssSetupCoordinator()
    private let ldkSetupCoordinator = VssSetupCoordinator()
    private let ldkClientGeneration = LdkVssClientGeneration()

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

    /// How many times the app client was reset.
    var setupGeneration: Int {
        get async { await setupCoordinator.generation }
    }

    func reset() async {
        await setupCoordinator.reset()
        await ldkSetupCoordinator.reset()
        ldkClientGeneration.reset()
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
        let storeId = try await VssStoreIdProvider.shared.getVssStoreId(walletIndex: walletIndex)
        return (Env.vssServerUrl, storeId, mnemonic, passphrase, lnurlAuthServerUrl)
    }

    private func setup(walletIndex: Int = 0) async throws {
        do {
            try await withTimeout(seconds: 30) { [self] in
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
        } catch is CancellationError {
            Logger.debug("VSS client setup cancelled", context: "VssBackupClient")
            throw CancellationError()
        } catch {
            Logger.error("VSS client setup error: \(error)", context: "VssBackupClient")
            throw error
        }
    }

    /// Lazily initializes the LDK VSS client, which the routing data deletes and the debug screen use. Only runs when
    /// lnurl auth is configured.
    private func setupLdk(walletIndex: Int = 0) async throws {
        let setupGeneration = ldkClientGeneration.beginSetup()
        let startedAt = Date()
        guard let params = try await getLnurlAuthParams(walletIndex: walletIndex) else {
            throw CustomServiceError.vssAuthRequired
        }
        do {
            try await withTimeout(seconds: 30) {
                Logger.debug("VSS LDK client setting up…", context: "VssBackupClient")
                try await vssNewLdkClientWithLnurlAuth(
                    baseUrl: params.vssUrl,
                    storeId: params.storeId,
                    mnemonic: params.mnemonic,
                    passphrase: params.passphrase,
                    lnurlAuthServerUrl: params.lnurlAuthServerUrl,
                    keyDomain: Env.lnurlAuthKeyDomain
                )
                self.ldkClientGeneration.didInstallClient(setupGeneration: setupGeneration)
                let elapsedMs = Int(Date().timeIntervalSince(startedAt) * 1000)
                Logger.info("VSS LDK client setup with server: '\(params.vssUrl)' in \(elapsedMs) ms", context: "VssBackupClient")
            }
        } catch is CancellationError {
            Logger.debug("VSS LDK client setup cancelled", context: "VssBackupClient")
            throw CancellationError()
        } catch {
            Logger.error("VSS LDK client setup error: \(error)", context: "VssBackupClient")
            throw error
        }
    }

    func putObject(key: String, data: Data) async throws -> VssItem {
        try await awaitSetup()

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
        try await awaitSetup()
        for attempt in 1 ... Self.mergeAttempts {
            let listed = try await storedVersion(key: key)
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
        try await awaitSetup()
        return try await vssListKeys(prefix: key).first { $0.key == key }?.version
    }

    /// Whether a copy stored at `stored` may hold changes this device has not seen at `seen`.
    static func isNewVersion(_ stored: Int64, seen: Int64) -> Bool {
        stored != seen || stored == legacyVersion
    }

    func getObject(key: String) async throws -> VssItem? {
        try await awaitSetup()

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

    func listKeys() async throws -> [String] {
        let versions = try await listKeyVersions()
        return versions.map(\.key)
    }

    /// Returns app-level keys with version info (for debug UI).
    func listKeyVersions() async throws -> [KeyVersion] {
        try await awaitSetup()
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

    /// Deletes a single app-level key.
    func deleteKey(_ key: String) async throws -> Bool {
        try await awaitSetup()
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

    /// Deletes all app-level keys (lists then deletes each).
    func deleteAllKeys() async throws {
        let versions = try await listKeyVersions()
        for kv in versions {
            _ = try await deleteKey(kv.key)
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
        try await awaitLdkSetup()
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

    /// Gets a single LDK key value by key and namespace.
    func getObjectLdk(key: String, namespace: LdkNamespace) async throws -> VssItem? {
        try await awaitLdkSetup()
        Logger.debug("VSS 'getObjectLdk' call for '\(key)'", context: "VssBackupClient")
        do {
            return try await vssLdkGet(key: key, namespace: namespace)
        } catch {
            Logger.debug("VSS 'getObjectLdk' error for '\(key)': \(error)", context: "VssBackupClient")
            throw error
        }
    }

    /// Deletes a single LDK key by key and namespace.
    func deleteObjectLdk(key: String, namespace: LdkNamespace) async throws -> Bool {
        try await awaitLdkSetup()
        try await requireCurrentLdkClient()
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

    private func requireCurrentLdkClient() async throws {
        guard !ldkClientGeneration.isInstalledClientCurrent else { return }
        await ldkSetupCoordinator.reset()
        throw AppError(message: "VSS client changed", debugMessage: "The LDK VSS client belongs to a wallet since reset")
    }

    /// Deletes `keys` of ldk-node's default namespace in order, and nothing else. A caller that gave up cancels this, so
    /// each delete is preceded by a cancellation check.
    static func deleteLdkDefaultKeys(_ keys: [String], delete: (String, LdkNamespace) async throws -> Bool) async throws {
        for key in keys {
            try Task.checkCancellation()
            _ = try await delete(key, .default)
        }
    }

    private func deleteLdkDefaultKeys(_ keys: [String]) async throws {
        try await awaitLdkSetup()
        try await Self.deleteLdkDefaultKeys(keys) { [self] key, namespace in
            try await deleteObjectLdk(key: key, namespace: namespace)
        }
        // Checked again: a client replaced by another wallet's meanwhile may have taken the deletes to the other store,
        // and the caller must not count them as done.
        try await requireCurrentLdkClient()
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
        try await awaitLdkSetup()
        try await requireCurrentLdkClient()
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

    private func awaitSetup() async throws {
        try await setupCoordinator.awaitSetup { [self] in
            try await setup()
        }
    }

    /// Lazily sets up the LDK client when first needed. Independent of the app client.
    private func awaitLdkSetup() async throws {
        try await ldkSetupCoordinator.awaitSetup { [self] in
            try await setupLdk()
        }
    }

    private func withTimeout<T>(seconds: TimeInterval, operation: @escaping () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask {
                try await operation()
            }

            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                throw AppError(message: "Operation timed out", debugMessage: "Timeout after \(seconds) seconds")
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
