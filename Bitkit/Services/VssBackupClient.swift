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
    /// Admission is closed by `withSuspendedClients`, whose operation may itself reset the client.
    private var suspended = false
    /// How many times admission was closed, so the clients set up before were retired.
    private(set) var resets = 0
    private var idleWaiters: [CheckedContinuation<Void, Never>] = []
    private var resetWaiters: [CheckedContinuation<Void, Never>] = []

    func withClient<T>(
        domain: Domain,
        setup: @escaping () async throws -> Void,
        operation: () async throws -> T
    ) async throws -> T {
        try Task.checkCancellation()
        // A reset in progress retires whatever this call would set up or reach; the call is made again after it.
        guard !resetting else { throw VssSetupSupersededError() }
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
        // Inside a suspension admission is already closed and nothing admitted runs, so there is nothing to wait for:
        // waiting for the suspension to end would never return, as it ends only once its operation, this reset's
        // caller, does.
        if suspended {
            shutdown()
            resets += 1
            return
        }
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
        suspended = true
        defer {
            suspended = false
            reopenAdmission()
        }
        return try await operation()
    }

    private func closeAdmission() async {
        resetting = true
        resets += 1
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
            guard !resetting, generation == owner else { throw VssSetupSupersededError() }
            if setups[domain]?.id == setup.id {
                ready.insert(domain)
                setups[domain] = nil
            }
        } catch {
            // A reset cancels the setup, which then fails with a cancellation the caller would not retry.
            guard !resetting, generation == owner else { throw VssSetupSupersededError() }
            if setups[domain]?.id == setup.id {
                setups[domain] = nil
            }
            throw error
        }
    }

    private func validate(_ owner: UUID) throws {
        try Task.checkCancellation()
        guard !resetting, generation == owner else { throw VssSetupSupersededError() }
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

/// The key is not one of `VssBackupClient.deletableAppKeys`, so nothing was deleted.
struct VssKeyNotDeletableError: LocalizedError {
    let key: String

    var errorDescription: String? {
        "VSS '\(key)' is not a backup the app may delete"
    }
}

class VssBackupClient {
    struct SetupTimeout: Error {}

    private static let mergeQueue = DispatchQueue(label: "vss-merge", qos: .userInitiated, attributes: .concurrent)

    static let shared = VssBackupClient()

    /// The only keys the app deletes from its store. ldk-node's data has the same store id. `SPARK_EXIT`,
    /// `SPARK_EXIT_REJECTED_…` and `USDT_RECOVERY_…` can be needed to get money back: while a Spark exit runs, its data is
    /// not uploaded again, so the stored copy can be the only one. `BLOCKTANK` is an old backup.
    static let deletableAppKeys = ["ACTIVITY", "WALLET", "SETTINGS", "WIDGETS", "METADATA", "BLOCKTANK"]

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

    private init() {}

    /// How many times the app client was reset.
    var setupGeneration: Int {
        get async { await coordinator.resets }
    }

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
        } catch is CancellationError {
            Logger.debug("VSS LDK client setup cancelled", context: "VssBackupClient")
            throw CancellationError()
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

    /// Uploads `key` only over the stored copy it has just read, so a copy another device on the same wallet stored in
    /// the meantime is never replaced unseen. The client reads the stored copy and, unless this device holds it (`seen`
    /// is the copy it last wrote or merged, whose digest tells it from another device's copy at the same version),
    /// hands it to `merge` to fold into local state first; then it stores what `build` returns over that copy's version,
    /// retrying on a concurrent write. A copy this build cannot read or decode is written over, so it never blocks the
    /// upload. Returns the copy stored, to save as the next `seen`.
    func putMerged(
        key: String,
        seen: MergedCopy,
        merge: @escaping (Data) async throws -> Void,
        build: @escaping () async throws -> Data
    ) async throws -> MergedCopy {
        let handler = VssMergeBridge(key: key, merge: merge, build: build)
        let stored = try await runBlocking(key: key, handler: handler) {
            try vssPutMerged(key: key, seenVersion: seen.version, seenDigest: seen.digest, handler: handler)
        }
        Logger.debug("VSS 'putMerged' success for '\(key)' at version: \(stored.version)", context: "VssBackupClient")
        return MergedCopy(version: stored.version, digest: stored.digest)
    }

    /// Hands a stored copy of `key` this device does not hold to `merge`, without writing. Returns the stored copy to
    /// save as the next `seen`, or nil when nothing new is stored.
    func mergeStored(key: String, seen: MergedCopy, merge: @escaping (Data) async throws -> Void) async throws -> MergedCopy? {
        let handler = VssMergeBridge(key: key, merge: merge, build: nil)
        let stored = try await runBlocking(key: key, handler: handler) {
            try vssMergeStored(key: key, seenVersion: seen.version, seenDigest: seen.digest, handler: handler)
        }
        return stored.map { MergedCopy(version: $0.version, digest: $0.digest) }
    }

    /// Records `value` as a copy of `key` this device holds, such as one it restored, so later merges skip it.
    func markSeen(key: String, value: Data) async {
        do {
            try await coordinator.withClient(domain: .app, setup: { [self] in try await setup() }) {
                try vssMarkSeen(key: key, value: value)
            }
        } catch {
            Logger.warn("VSS 'markSeen' error for '\(key)': \(error)", context: "VssBackupClient")
        }
    }

    /// Runs a blocking merge call on its own thread, never on the cooperative pool its handler's closures run on. The
    /// merge queue is concurrent: a handler may start another merge (the metadata merge backs up activities).
    private func runBlocking<T>(key: String, handler: VssMergeBridge, _ call: @escaping () throws -> T) async throws -> T {
        try await coordinator.withClient(domain: .app, setup: { [self] in try await setup() }) {
            // A task cancelled already starts no network call.
            try Task.checkCancellation()
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    Self.mergeQueue.async {
                        // Cancelled while queued: the call never starts.
                        guard !handler.isCancelled else {
                            continuation.resume(throwing: CancellationError())
                            return
                        }
                        do {
                            try continuation.resume(returning: call())
                        } catch let error as VssMergeError {
                            continuation.resume(throwing: Self.mergeFailure(error, key: key, handlerFailure: handler.failure))
                        } catch {
                            continuation.resume(throwing: error)
                        }
                    }
                }
            } onCancel: {
                handler.cancel()
            }
        }
    }

    /// The error a merge call reports to its caller: the handler's own error when the handler stopped it, so callers
    /// classify it as they would the error itself.
    static func mergeFailure(_ error: VssMergeError, key: String, handlerFailure: Error?) -> Error {
        switch error {
        case .Handler:
            handlerFailure ?? error
        case .Conflict:
            VssMergeConflict(key: key)
        default:
            error
        }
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

    /// Deletes one of `deletableAppKeys`. Any other key is refused before the client is asked.
    func deleteKey(_ key: String) async throws -> Bool {
        guard Self.deletableAppKeys.contains(key) else { throw VssKeyNotDeletableError(key: key) }
        return try await coordinator.withClient(domain: .app, setup: { [self] in try await setup() }) {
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

    /// Deletes `deletableAppKeys` by name. It never lists: a list could hold ldk-node's keys.
    func deleteAllKeys() async throws {
        try await coordinator.withClient(domain: .app, setup: { [self] in try await setup() }) {
            try await Self.deleteAllAppKeys { try await vssDelete(key: $0) }
        }
    }

    static func deleteAllAppKeys(delete: (String) async throws -> Bool) async throws {
        for key in deletableAppKeys {
            _ = try await delete(key)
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

    /// Reads the last address indexes ldk-node revealed for the accounts named by `storageSuffixes`, from the wallet
    /// data ldk-node keeps in its store. It writes nothing and needs no node. `mnemonic` and `passphrase` must be the
    /// ones of the wallet the LDK client was set up for; the call fails for any other. The answer has one record for each
    /// suffix, with its state: read, absent or unreadable. A failure of the whole read throws. The indexes are not
    /// logged.
    func ldkOnchainRevealIndexes(storageSuffixes: [String], mnemonic: String, passphrase: String?) async throws -> [LdkOnchainRevealIndex] {
        try await coordinator.withClient(domain: .ldk, setup: { [self] in try await setupLdk() }) {
            Logger.debug("VSS 'ldkOnchainRevealIndexes' call for \(storageSuffixes.count) account(s)", context: "VssBackupClient")
            do {
                let indexes = try await vssLdkOnchainRevealIndexes(storageSuffixes: storageSuffixes, mnemonic: mnemonic, passphrase: passphrase)
                Logger.debug("VSS 'ldkOnchainRevealIndexes' success: \(indexes.count) account(s)", context: "VssBackupClient")
                return indexes
            } catch {
                Logger.debug("VSS 'ldkOnchainRevealIndexes' error: \(error)", context: "VssBackupClient")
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

/// Runs a merge's async closures for the client's blocking merge loop, which calls it from a thread outside the
/// cooperative pool. Keeps the last error a closure threw, so the caller sees that error rather than the client's.
final class VssMergeBridge: VssMergeHandler, @unchecked Sendable {
    private let key: String
    private let mergeClosure: (Data) async throws -> Void
    private let buildClosure: (() async throws -> Data)?
    private let lock = NSLock()
    private var cancelled = false
    private var running: Task<Void, Never>?
    private var lastFailure: Error?

    init(key: String, merge: @escaping (Data) async throws -> Void, build: (() async throws -> Data)?) {
        self.key = key
        mergeClosure = merge
        buildClosure = build
    }

    var failure: Error? {
        lock.withLock { lastFailure }
    }

    var isCancelled: Bool {
        lock.withLock { cancelled }
    }

    func cancel() {
        lock.withLock {
            cancelled = true
            running?.cancel()
        }
    }

    func merge(stored: Data) throws {
        do {
            try run { [mergeClosure] in try await mergeClosure(stored) }
        } catch {
            let handlerError = Self.handlerError(for: error, isMerge: true)
            if case .Undecodable = handlerError {
                Logger.warn("This build cannot decode stored '\(key)'", context: "VssBackupClient")
            }
            throw handlerError
        }
    }

    func build() throws -> Data {
        do {
            guard let buildClosure else {
                throw remember(VssMergeHandlerError.Failed(reason: "Nothing to build for '\(key)'"))
            }
            return try run(buildClosure)
        } catch {
            throw Self.handlerError(for: error, isMerge: false)
        }
    }

    /// A merge that fails to decode the stored copy means this build cannot read it, so the client writes over it; any
    /// other failure stops the write.
    static func handlerError(for error: Error, isMerge: Bool) -> VssMergeHandlerError {
        if let error = error as? VssMergeHandlerError {
            return error
        }
        if isMerge, error is Swift.DecodingError || error is UnreadableStoredCopy {
            return .Undecodable(reason: String(describing: error))
        }
        return .Failed(reason: String(describing: error))
    }

    /// Runs `operation` in a task and waits for it; the caller's thread is the client's, not one from the pool.
    private func run<T>(_ operation: @escaping () async throws -> T) throws -> T {
        let result = ResultBox<T>()
        let done = DispatchSemaphore(value: 0)
        try lock.withLock {
            guard !cancelled else {
                lastFailure = CancellationError()
                throw CancellationError()
            }
            running = Task {
                do {
                    try await result.set(.success(operation()))
                } catch {
                    result.set(.failure(error))
                }
                done.signal()
            }
        }
        done.wait()
        lock.withLock { running = nil }
        switch result.value {
        case let .success(value):
            return value
        case let .failure(error):
            throw remember(error)
        case nil:
            throw remember(VssMergeHandlerError.Failed(reason: "No result for '\(key)'"))
        }
    }

    @discardableResult
    private func remember(_ error: Error) -> Error {
        lock.withLock { lastFailure = error }
        return error
    }
}

private final class ResultBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Result<T, Error>?

    var value: Result<T, Error>? {
        lock.withLock { stored }
    }

    func set(_ result: Result<T, Error>) {
        lock.withLock { stored = result }
    }
}

/// A stored copy of a key this device holds: its VSS version and the SHA-256 digest of its bytes, nil when unknown, as
/// before the first write that saves it.
struct MergedCopy: Equatable {
    let version: Int64
    let digest: Data?

    static func of(_ value: Data, version: Int64) -> MergedCopy {
        MergedCopy(version: version, digest: Data(SHA256.hash(data: value)))
    }
}

/// A stored copy this build can't decode, which reads the same on every retry.
struct UnreadableStoredCopy: Error, CustomStringConvertible {
    let underlying: Error
    var description: String {
        "\(underlying)"
    }
}
