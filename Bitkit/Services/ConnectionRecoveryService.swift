import Combine
import Foundation
import VssRustClientFfi

@MainActor
final class ConnectionRecoveryService: ObservableObject {
    enum AdmissionError: Error {
        case busy
    }

    enum RetryResult: Equatable {
        /// Another admitted start holds recovery, so its own outcome stands in for this retry's.
        case notAdmitted
        case finished(failure: String?)

        /// The error the recovery screen shows, or nil while the admitted start is still running.
        func error(startFailure: String) -> String? {
            switch self {
            case .notAdmitted: nil
            case let .finished(failure): failure ?? startFailure
            }
        }
    }

    struct Owner: Codable, Equatable {
        let walletIndex: Int
        let network: String
        let binding: String
    }

    struct Record: Codable, Equatable {
        let version: Int
        let owner: Owner
        let revision: UUID
        var electrum: ElectrumServer?
    }

    struct Editor {
        let owner: Owner
        let generation: UUID
        let revision: UUID?
        let electrum: ElectrumServer
    }

    private final class Access {
        let service: ConnectionRecoveryService
        let id: UUID
        let generation: UUID
        var owner: Owner?

        init(service: ConnectionRecoveryService, id: UUID, generation: UUID) {
            self.service = service
            self.id = id
            self.generation = generation
        }
    }

    @TaskLocal private static var access: Access?

    static let shared = ConnectionRecoveryService(
        owner: {
            guard let mnemonic = try Keychain.loadString(key: .bip39Mnemonic(index: 0)) else {
                throw CustomServiceError.mnemonicNotFound
            }
            let passphrase = try Keychain.loadString(key: .bip39Passphrase(index: 0))
            let namespace = try vssDeriveStoreId(
                prefix: Env.vssStoreIdPrefix, mnemonic: mnemonic,
                passphrase: passphrase?.isEmpty == true ? nil : passphrase
            )
            return Owner(walletIndex: 0, network: Env.networkName,
                         binding: PaykitPaymentStateBackup.ActiveOnchainAttempt.Wallet.binding(storeId: namespace))
        },
        load: { try Keychain.load(key: .connectionRecovery) },
        store: { try Keychain.upsert(key: .connectionRecovery, data: $0) },
        clear: { try Keychain.delete(key: .connectionRecovery) }
    )

    @Published private(set) var isBusy = false
    var lifecycleID: UUID {
        generation
    }

    private var generation = UUID()
    private var readyGeneration: UUID?
    private var wipeID: UUID?
    private var isWiping: Bool {
        wipeID != nil
    }

    private var activeID: UUID?
    private var cancelActive: (() -> Void)?
    private var drainActive: (() async -> Void)?
    private let owner: () throws -> Owner
    private let load: () throws -> Data?
    private let store: (Data) throws -> Void
    private let clear: () throws -> Void
    private let defaults: UserDefaults

    init(
        owner: @escaping () throws -> Owner,
        load: @escaping () throws -> Data?,
        store: @escaping (Data) throws -> Void,
        clear: @escaping () throws -> Void,
        defaults: UserDefaults = .standard
    ) {
        self.owner = owner
        self.load = load
        self.store = store
        self.clear = clear
        self.defaults = defaults
    }

    func perform<T>(cancelsWithCaller: Bool = true, _ body: @escaping @MainActor () async throws -> T) async throws -> T {
        if let access = Self.access, access.service === self {
            try validate(access)
            return try await body()
        }
        try Task.checkCancellation()
        guard !isWiping, activeID == nil else { throw AdmissionError.busy }
        let access = Access(service: self, id: UUID(), generation: generation)
        activeID = access.id
        readyGeneration = nil
        isBusy = true
        let task = Task { @MainActor in
            try await Self.$access.withValue(access) {
                try self.validate(access)
                let value = try await body()
                try self.validate(access)
                return value
            }
        }
        cancelActive = { task.cancel() }
        drainActive = { _ = await task.result }
        defer {
            if activeID == access.id {
                activeID = nil
                cancelActive = nil
                drainActive = nil
                isBusy = false
            }
        }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            if cancelsWithCaller {
                task.cancel()
            }
        }
    }

    func beginWipe(timeout: Duration = .seconds(30)) async throws -> UUID {
        guard wipeID == nil else { throw AdmissionError.busy }
        let id = UUID()
        wipeID = id
        readyGeneration = nil
        generation = UUID()
        cancelActive?()
        if let drainActive, await withDeadline(timeout, { await drainActive() }) == nil {
            // The original operation still owns activeID until it really finishes. A timeout
            // releases only this wipe attempt, so Retry can wait again without admitting new work.
            endWipe(id)
            throw WipeWaitTimeoutError(wait: "connection recovery")
        }
        return id
    }

    func endWipe(_ id: UUID) {
        guard wipeID == id else { return }
        wipeID = nil
    }

    func isCurrentLifecycle(_ id: UUID) -> Bool {
        !isWiping && generation == id
    }

    func requiresRestrictedStartup(hasPendingRestore: Bool) -> Bool {
        if hasPendingRestore {
            return true
        }
        do {
            guard let data = try load() else { return false }
            return try !Self.namesNoServer(JSONDecoder().decode(Record.self, from: data))
        } catch { return true }
    }

    func canFinishInitialization(lifecycle: UUID, isRunning: Bool, hasPendingRestore: Bool, didFail: Bool) -> Bool {
        isCurrentLifecycle(lifecycle) && readyGeneration == lifecycle && !isBusy && isRunning && !hasPendingRestore && !didFail
    }

    func editor() throws -> Editor {
        guard !isWiping, !isBusy else { throw failure("Connection recovery is already in progress") }
        let currentOwner = try owner()
        let record = try read(for: currentOwner)
        return Editor(owner: currentOwner, generation: generation, revision: record?.revision,
                      electrum: record?.electrum ?? ElectrumConfigService(defaults: defaults).getCurrentServer())
    }

    func isCurrent(_ editor: Editor) -> Bool {
        !isWiping && editor.generation == generation && (try? owner()) == editor.owner
    }

    func save(
        editor: Editor,
        electrum: ElectrumServer
    ) async throws {
        try await perform {
            try self.requireCurrent(editor)
            guard try self.read(for: editor.owner)?.revision == editor.revision else {
                throw self.failure("Connection settings changed; reopen the editor")
            }
            let record = Record(version: 1, owner: editor.owner, revision: UUID(), electrum: electrum)
            let data = try JSONEncoder().encode(record)
            try self.store(data)
            guard try self.load() == data else { throw self.failure("Connection settings could not be saved") }
            try self.apply(record)
        }
    }

    func replay() throws -> UUID? {
        let access = try currentAccess()
        guard let record = try read(for: boundOwner(access)) else { return nil }
        try apply(record)
        // The on-chain wallet goes to the server the settings name now
        OnchainWalletStarter.shared.requestSync(afterChange: true)
        return record.revision
    }

    /// The server that waits for a restore is only owed to one. Any other start goes on with the server of the settings when
    /// the record cannot be read. The record stays, as the next start may read it.
    func replayForStart(isRestore: Bool) throws -> UUID? {
        do {
            return try replay()
        } catch {
            guard !isRestore else { throw error }
            try checkCurrentOperation()
            Logger.error(error, context: "Started without the saved connection recovery")
            return nil
        }
    }

    func restoreRequired(
        gate: WalletBackupRestoreGate,
        restore: @escaping (Data?) async throws -> Bool
    ) async throws -> Bool {
        try await perform {
            try await gate.performRestore { retained in
                _ = try self.replay()
                let restored = try await restore(retained)
                _ = try self.replay()
                return restored
            }
        }
    }

    func mergeRestoredSettings(_ settings: [String: Any]) throws -> [String: Any] {
        let access = try currentAccess()
        guard let record = try read(for: boundOwner(access)) else { return settings }
        var merged = settings
        if let electrum = record.electrum {
            merged["electrumServer"] = electrum.fullUrl
        }
        return merged
    }

    func complete(revision: UUID?, hasPendingRestore: Bool, isRunning: Bool, onReady: () -> Void = {}) throws {
        let access = try currentAccess()
        guard !hasPendingRestore, isRunning else { return }
        if let revision {
            guard let record = try read(for: boundOwner(access)), record.revision == revision else { return }
            try apply(record)
            try clear()
            guard try load() == nil else { throw failure("Connection recovery could not be finalized") }
        } else {
            guard try read(for: boundOwner(access)) == nil else { return }
            // One that names no server
            if try load() != nil {
                try clear()
            }
        }
        readyGeneration = generation
        onReady()
    }

    /// The user chose a server on the Electrum screen. A record that is left would undo that at the next start. One that this
    /// version cannot read goes too: a version that can read it would undo the choice, and it blocks a restore and the
    /// connection settings of the recovery screen until then. A restore that is still owed needs the record, so it stays for
    /// it. No screen offers the change then.
    func serverWasChosen(hasPendingRestore: Bool) {
        guard !hasPendingRestore else { return }
        do {
            if try load() != nil {
                try clear()
            }
        } catch {
            Logger.error(error, context: "Failed to delete the saved connection recovery")
        }
    }

    func checkCurrentOperation() throws {
        guard let access = Self.access, access.service === self else { throw failure("Connection recovery requires an active wallet operation") }
        try validate(access)
    }

    func canReportOperationFailure() -> Bool {
        guard let access = Self.access, access.service === self else { return false }
        return !isWiping && activeID == access.id && generation == access.generation
    }

    func canReportStartupFailure() -> Bool {
        canReportOperationFailure() && readyGeneration != generation
    }

    private func currentAccess() throws -> Access {
        guard let access = Self.access, access.service === self else { throw failure("Connection recovery requires an active wallet operation") }
        try validate(access)
        _ = try boundOwner(access)
        return access
    }

    private func boundOwner(_ access: Access) throws -> Owner {
        if let original = access.owner {
            return original
        }
        let original = try owner()
        access.owner = original
        return original
    }

    private func validate(_ access: Access) throws {
        try Task.checkCancellation()
        guard !isWiping, activeID == access.id, generation == access.generation else {
            throw failure("Wallet changed during connection recovery")
        }
        if let original = access.owner, try owner() != original {
            throw failure("Wallet changed during connection recovery")
        }
    }

    private func requireCurrent(_ editor: Editor) throws {
        _ = try currentAccess()
        guard isCurrent(editor) else { throw failure("Wallet changed; reopen connection settings") }
    }

    private func read(for owner: Owner) throws -> Record? {
        guard let data = try load() else { return nil }
        let record = try JSONDecoder().decode(Record.self, from: data)
        guard !Self.namesNoServer(record) else { return nil }
        guard record.version == 1, record.owner.walletIndex >= 0,
              !record.owner.network.isEmpty, !record.owner.binding.isEmpty else { throw failure("Saved connection recovery is unavailable") }
        if let server = record.electrum, server.host.isEmpty || !(1 ... 65535).contains(server.port) {
            throw failure("Saved Electrum settings are invalid")
        }
        guard record.owner == owner else { throw failure("Saved connection recovery belongs to another wallet") }
        return record
    }

    /// A version with ldk-node could save the server of its network graph alone. Such a record asks for nothing now, and
    /// must not keep the wallet from starting.
    private static func namesNoServer(_ record: Record) -> Bool {
        record.version == 1 && record.electrum == nil
    }

    private func apply(_ record: Record) throws {
        _ = try currentAccess()
        if let electrum = record.electrum {
            let data = try JSONEncoder().encode(electrum)
            defaults.set(data, forKey: "electrumServer")
            #if DEBUG
                try ConnectionRecoveryTestFault.check("preferences:readback")
            #endif
            guard defaults.data(forKey: "electrumServer") == data else { throw failure("Electrum settings could not be saved") }
        }
        #if DEBUG
            try ConnectionRecoveryTestFault.check("preferences:flush")
        #endif
        guard defaults.synchronize() else { throw failure("Connection settings could not be persisted") }
    }

    private func failure(_ message: String) -> Error {
        AppError(message: message, debugMessage: nil)
    }
}
