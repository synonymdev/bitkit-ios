import CryptoKit
import Foundation
import VssRustClientFfi

/// Actor to coordinate VSS client setup (ensures only one setup runs at a time)
private actor VssSetupCoordinator {
    private enum SetupState {
        case idle
        case inProgress(Task<Void, Error>)
        case completed
    }

    private var state: SetupState = .idle

    func awaitSetup(setupAction: @escaping () async throws -> Void) async throws {
        switch state {
        case .completed:
            Logger.debug("VssSetupCoordinator: already completed, returning", context: "VssBackupClient")
            return

        case let .inProgress(existingTask):
            Logger.debug("VssSetupCoordinator: setup in progress, waiting for existing task", context: "VssBackupClient")
            try await existingTask.value
            Logger.debug("VssSetupCoordinator: existing task completed", context: "VssBackupClient")
            return

        case .idle:
            Logger.debug("VssSetupCoordinator: idle, starting new setup", context: "VssBackupClient")
            let task = Task {
                try await setupAction()
            }
            state = .inProgress(task)

            do {
                try await task.value
                state = .completed
                Logger.debug("VssSetupCoordinator: setup completed successfully", context: "VssBackupClient")
            } catch {
                // Reset on any error to allow retry attempts
                state = .idle
                Logger.debug("VssSetupCoordinator: setup failed, resetting to idle", context: "VssBackupClient")
                throw error
            }
        }
    }

    func reset() {
        Logger.debug("VssSetupCoordinator: reset called", context: "VssBackupClient")
        if case let .inProgress(task) = state {
            task.cancel()
        }
        state = .idle
    }
}

struct VssMergeConflict: LocalizedError {
    let key: String

    var errorDescription: String? {
        "VSS '\(key)' kept changing while merging"
    }
}

class VssBackupClient {
    private static let mergeQueue = DispatchQueue(label: "vss-merge", qos: .userInitiated, attributes: .concurrent)

    static let shared = VssBackupClient()

    private let setupCoordinator = VssSetupCoordinator()
    private let ldkSetupCoordinator = VssSetupCoordinator()

    private init() {}

    func reset() async {
        await setupCoordinator.reset()
        await ldkSetupCoordinator.reset()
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
        } catch {
            Logger.error("VSS client setup error: \(error)", context: "VssBackupClient")
            throw error
        }
    }

    /// Lazily initializes the LDK VSS client (used only by the debug screen). Only runs when lnurl auth is configured.
    private func setupLdk(walletIndex: Int = 0) async throws {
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
                Logger.info("VSS LDK client setup with server: '\(params.vssUrl)'", context: "VssBackupClient")
            }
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
    func markSeen(key: String, value: Data) {
        do {
            try vssMarkSeen(key: key, value: value)
        } catch {
            Logger.warn("VSS 'markSeen' error for '\(key)': \(error)", context: "VssBackupClient")
        }
    }

    /// Runs a blocking merge call on its own thread, never on the cooperative pool its handler's closures run on. The
    /// merge queue is concurrent: a handler may start another merge (the metadata merge backs up activities).
    private func runBlocking<T>(key: String, handler: VssMergeBridge, _ call: @escaping () throws -> T) async throws -> T {
        try await awaitSetup()
        // A task cancelled already starts no network call.
        try Task.checkCancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                Self.mergeQueue.async {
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

    // MARK: - LDK namespace keys (for debug; requires FFI with LdkNamespace support)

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

    /// A caller that gave up cancels this, so each delete is preceded by a cancellation check: a reset that timed out
    /// does not go on to delete under the node started after it. A delete already sent when the reset timed out can
    /// still land after the caller released its lock; the reset reports a failure either way.
    func deleteLdkScorerCache() async throws {
        try await awaitLdkSetup()
        try Task.checkCancellation()
        _ = try await deleteObjectLdk(key: "scorer", namespace: .default)
        try Task.checkCancellation()
        _ = try await deleteObjectLdk(key: "external_pathfinding_scores_cache", namespace: .default)
        Logger.info("Cleared LDK scorer cache from VSS", context: "VssBackupClient")
    }

    private func awaitSetup() async throws {
        try await setupCoordinator.awaitSetup { [self] in
            try await setup()
        }
    }

    /// Lazily sets up the LDK client when first needed (debug screen). Independent of the app client.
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

/// Runs a merge's async closures for the client's blocking merge loop, which calls it from a thread outside the
/// cooperative pool. Keeps the last error a closure threw, so the caller sees that error rather than the client's.
final class VssMergeBridge: VssMergeHandler, @unchecked Sendable {
    private let key: String
    private let mergeClosure: (Data) async throws -> Void
    private let buildClosure: (() async throws -> Data)?
    private let lock = NSLock()
    private var isCancelled = false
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

    func cancel() {
        lock.withLock {
            isCancelled = true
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
            guard !isCancelled else {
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
