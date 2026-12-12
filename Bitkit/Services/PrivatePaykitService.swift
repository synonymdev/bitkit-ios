import Combine
import Foundation

private actor PrivatePaykitPublicationLock {
    private var isLocked = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func withLock<T>(_ operation: () async throws -> T) async throws -> T {
        await lock()
        defer { unlock() }
        return try await operation()
    }

    private func lock() async {
        if !isLocked {
            isLocked = true
            return
        }

        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    private func unlock() {
        guard !waiters.isEmpty else {
            isLocked = false
            return
        }

        waiters.removeFirst().resume()
    }
}

struct PrivatePaymentListConsumptionKey: Hashable {
    let attemptId: UUID
    let publicKey: String
}

struct PrivatePaymentListConsumption {
    let paymentListVersion: UInt64
    let previousPaymentListVersion: UInt64?
}

// MARK: - Core Actor

actor PrivatePaykitService {
    static let shared = PrivatePaykitService()

    private static let walletBackupDataChangedSubject = PassthroughSubject<Void, Never>()
    static let contactLinkCompletedSubject = PassthroughSubject<(identity: String, publicKey: String), Never>()

    nonisolated static var contactLinkCompletedPublisher: AnyPublisher<(identity: String, publicKey: String), Never> {
        contactLinkCompletedSubject.eraseToAnyPublisher()
    }

    nonisolated static var walletBackupDataChangedPublisher: AnyPublisher<Void, Never> {
        walletBackupDataChangedSubject.eraseToAnyPublisher()
    }

    static let invoiceRefreshBufferSeconds: TimeInterval = 30 * 60
    static let maxReceivedInvoicePaymentHashesPerContact = 100
    static let publishingEnabledKey = "sharesPrivatePaykitEndpoints"
    static let cleanupPendingKey = "paykitContactSharingCleanupPending"
    static let deletedContactCleanupKeysKey = "privatePaykitDeletedContactCleanupKeys"
    static let cacheStateKey = "privatePaykitCacheState"
    /// Private links can finish after a contact is added on the other device; keep draining long enough for staggered mutual adds.
    static let privateMessageDrainRetryDelays: [UInt64] = [
        1_000_000_000,
        3_000_000_000,
        8_000_000_000,
        20_000_000_000,
        45_000_000_000,
        90_000_000_000,
    ]

    var state: PrivatePaykitState
    var knownSavedContactKeys: Set<String> = []
    var savedContactsRevision = 0
    var pendingPreparationKeys: Set<String> = []
    var activePreparationKeys: Set<String> = []
    var activeLinkPreparationKeys: Set<String> = []
    var linkPreparationWaiters: [String: [UUID: AsyncStream<Void>.Continuation]] = [:]
    var preparationTask: Task<Void, Never>?
    var pendingPreparationOperation: (([String], Bool) async -> Void)?
    var preparationGeneration = 0
    var isBackgroundWorkPaused = false
    var messageSchedulingGeneration = 0
    var backgroundWorkWaiters: [UUID: AsyncStream<Void>.Continuation] = [:]
    var profileDeletionToken: UUID?
    var isDeletingProfile: Bool {
        profileDeletionToken != nil
    }

    var pendingForceRefreshLightning = false
    var unavailableLinkRetryAt: [String: Date] = [:]
    var pendingMessageDrainRetryTask: Task<Void, Never>?
    var pendingMessageDrainRetrySleep: Task<Void, Never>?
    var pendingMessageDrainRetries: [String: PrivateMessageRetry] = [:]
    var pendingMessageDrainRetryKeys: Set<String> {
        Set(pendingMessageDrainRetries.keys)
    }

    var pendingMessageDrainRetryGeneration = 0
    let messageRetryOperations: PrivateMessageRetryOperations
    // A restart makes the send outcome uncertain, so only live attempts may release a consumed list.
    var privatePaymentListConsumptions: [PrivatePaymentListConsumptionKey: PrivatePaymentListConsumption] = [:]
    var prePaymentPublicationKeys: Set<String> = []
    private let publicationLock = PrivatePaykitPublicationLock()
    let publicationOperations: EndpointPublicationOperations?
    let profileAdmission: ProfileOperationAdmission
    let contactPaymentOperations: ContactPaymentOperations

    init(
        publicationOperations: EndpointPublicationOperations? = nil,
        profileAdmission: ProfileOperationAdmission = .shared,
        messageRetryOperations: PrivateMessageRetryOperations = .init(),
        contactPaymentOperations: ContactPaymentOperations = .init()
    ) {
        self.publicationOperations = publicationOperations
        self.profileAdmission = profileAdmission
        self.messageRetryOperations = messageRetryOperations
        self.contactPaymentOperations = contactPaymentOperations
        state = UserDefaults.standard.data(forKey: Self.cacheStateKey)
            .flatMap { try? JSONDecoder().decode(PrivatePaykitState.self, from: $0) } ?? PrivatePaykitState(contacts: [:])
    }

    @discardableResult
    func profileTask(_ operation: @escaping () async -> Void) -> Task<Void, Never>? {
        let admission = profileAdmission
        guard let scope = try? admission.capture() else { return nil }
        let id = UUID()
        let task = Task {
            defer {
                admission.removeCancellationHandler(from: scope, id: id)
                admission.release(scope)
            }
            do { try await admission.withScope(scope, revokeOnCancellation: false) { await operation() } }
            catch { Logger.debug("Private profile work stopped: \(error)", context: "PrivatePaykit") }
        }
        admission.onRevocation(of: scope, id: id) { task.cancel() }
        return task
    }

    func withPublicationLock<T>(_ operation: () async throws -> T) async throws -> T {
        try await profileAdmission.withOperation {
            try await publicationLock.withLock {
                try profileAdmission.checkCurrent()
                return try await operation()
            }
        }
    }

    /// Runs `operation` with whether a private payment list was queued for `publicKey`, even one still waiting for its link,
    /// while holding the publication lock, so no list is queued for that peer meanwhile.
    func withQueuedPrivatePaymentList<T: Sendable>(
        publicKey: String,
        _ operation: @Sendable (_ hasQueuedList: Bool) async throws -> T
    ) async throws -> T {
        try await publicationLock.withLock {
            try await operation(hasQueuedPrivatePaymentList(publicKey: publicKey))
        }
    }

    func markWalletBackupDataChanged() {
        Self.walletBackupDataChangedSubject.send()
    }

    static func setContactSharingCleanupPending(_ isPending: Bool) {
        UserDefaults.standard.set(isPending, forKey: cleanupPendingKey)
    }

    static func pendingDeletedContactCleanupKeys() -> Set<String> {
        Set(UserDefaults.standard.stringArray(forKey: deletedContactCleanupKeysKey) ?? [])
    }

    static func markDeletedContactCleanupPending(_ publicKeys: [String]) {
        let normalizedKeys = publicKeys.compactMap(PubkyPublicKeyFormat.normalized)
        guard !normalizedKeys.isEmpty else { return }

        let keys = pendingDeletedContactCleanupKeys().union(normalizedKeys)
        UserDefaults.standard.set(Array(keys).sorted(), forKey: deletedContactCleanupKeysKey)
    }

    static func clearDeletedContactCleanupPending(_ publicKeys: [String]) {
        var keys = pendingDeletedContactCleanupKeys()
        keys.subtract(publicKeys.compactMap(PubkyPublicKeyFormat.normalized))
        if keys.isEmpty {
            UserDefaults.standard.removeObject(forKey: deletedContactCleanupKeysKey)
        } else {
            UserDefaults.standard.set(Array(keys).sorted(), forKey: deletedContactCleanupKeysKey)
        }
    }

    static func clearDeletedContactCleanupPending() {
        UserDefaults.standard.removeObject(forKey: deletedContactCleanupKeysKey)
    }
}
