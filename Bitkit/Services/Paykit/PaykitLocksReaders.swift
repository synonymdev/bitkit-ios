import Combine
import Foundation
import Paykit

/// Saves the readers who paid for the user's locked posts as private contacts. A connected Locks service sends the requests,
/// and the service's receipt or this wallet's own payments tell which ones were paid. Each reader is looked at once for good,
/// whether or not they were saved, so one the user deletes or unblocks never comes back with an old or a later purchase.
final class PaykitLocksReaders: @unchecked Sendable {
    static let shared = PaykitLocksReaders()

    /// Posted when readers were saved, so the contacts are read again.
    static let savedNotification = Notification.Name("PaykitLocksReadersSaved")

    /// One publisher for good, as `PaykitWalletService.walletOpenedPublisher`.
    static let savedPublisher: AnyPublisher<Void, Never> =
        NotificationCenter.default.publisher(for: savedNotification).map { _ in }.receive(on: RunLoop.main).eraseToAnyPublisher()

    /// What a Locks service's Payment References start with; a shop's never do.
    static let referencePrefix = "locks-"
    /// How long a reader whose profile couldn't be read waits for the next try.
    static let retryPause: TimeInterval = 10 * 60
    /// How long after its deadline, in milliseconds, the node has to have synced before a request's payment isn't looked for
    /// again.
    private static let lateBlocks: Double = 24 * 60 * 60 * 1000

    private static let context = "PaykitLocksReaders"

    private let contacts: PaykitContactsHost
    private let received: PaykitReceivedPayments
    /// When the node last synced its on-chain wallet, in Unix milliseconds.
    private let syncedAtMs: @Sendable () async -> UInt64?
    private let backup: PaykitWalletBackupStore
    private let deleted: DeletedContacts
    private let readDeletions: @Sendable () async throws -> Void
    private let profile: @Sendable (String) async throws -> PubkyProfile?
    /// Until the wallet backup is restored, nothing tells which readers were handled.
    private let isRestorePending: @Sendable () -> Bool
    private let whileOpen: @Sendable (PaykitIdentityWallet, () async throws -> Void) async throws -> Void
    private let now: @Sendable () -> Date

    /// What counts for one open wallet only. A check that outlasts its wallet goes on with the state of that one.
    private final class State: @unchecked Sendable {
        /// Whose people from Bitkit 3.2 are in, those the user deleted there blocked. Nobody is saved for another.
        var allowedSeller: String?
        var running: Task<Void, Never>?
        var next: (records: [PayeeRequest], wallet: PaykitIdentityWallet)?
        /// Requests that were still unpaid long after their deadline, by request hash.
        var overAndChecked: Set<Data> = []
        /// When a reader's profile couldn't be read.
        var failedAt: [Data: Date] = [:]
    }

    /// Guards `state` and what is in each.
    private let lock = NSLock()
    private var state = State()

    init(
        contacts: PaykitContactsHost = PaykitWalletContacts.shared,
        received: PaykitReceivedPayments = .live,
        syncedAtMs: @escaping @Sendable () async -> UInt64? = { await LightningService.shared.lastOnchainSync().map { $0 * 1000 } },
        backup: PaykitWalletBackupStore = .keychain,
        deleted: DeletedContacts = DeletedContacts(),
        readDeletions: @escaping @Sendable () async throws -> Void = { try await BackupService.shared.mergeStoredDeletedContacts() },
        profile: @escaping @Sendable (String) async throws -> PubkyProfile? = { try await ContactsManager.remoteContactProfile(publicKey: $0) },
        isRestorePending: @escaping @Sendable () -> Bool = { BackupService.shared.hasPendingWalletRestore() },
        whileOpen: @escaping @Sendable (PaykitIdentityWallet, () async throws -> Void) async throws -> Void = {
            try await PaykitWalletRequests.shared.whileOpen($0, $1)
        },
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.contacts = contacts
        self.received = received
        self.syncedAtMs = syncedAtMs
        self.backup = backup
        self.deleted = deleted
        self.readDeletions = readDeletions
        self.profile = profile
        self.isRestorePending = isRestorePending
        self.whileOpen = whileOpen
        self.now = now
    }

    /// The people that Bitkit 3.2 left `seller` are in, so readers may become contacts too. Returns whether that is new.
    func allowSaving(for seller: String) -> Bool {
        lock.withLock {
            guard !PubkyPublicKeyFormat.matches(seller, state.allowedSeller) else { return false }
            state.allowedSeller = seller
            return true
        }
    }

    /// The wallet closed. The next one may be another pubky's or a restored one, so it starts anew.
    func walletClosed() {
        let ended = lock.withLock {
            defer { state = State() }
            return state.running
        }
        ended?.cancel()
    }

    /// Looks for new paying readers in what the connected services sold, and returns at once. Without a Locks request it does
    /// nothing. A check asked for while one runs follows it, with the newest records.
    @discardableResult
    func check(_ records: [PayeeRequest], wallet: PaykitIdentityWallet) -> Task<Void, Never>? {
        let requests = records.filter { record in
            record.label != nil && !record.recurring && record.paymentReference?.hasPrefix(Self.referencePrefix) == true
        }
        return lock.withLock {
            guard !requests.isEmpty else { return state.running }
            state.next = (requests, wallet)
            state.running = state.running ?? Task { [state] in await runChecks(state) }
            return state.running
        }
    }

    private func runChecks(_ state: State) async {
        while let (requests, wallet) = nextCheck(state) {
            do {
                try await saveNewReaders(requests, wallet, state)
            } catch {
                Logger.warn("Locks readers not checked: \(PaykitWalletService.describe(error))", context: Self.context)
            }
        }
    }

    private func nextCheck(_ state: State) -> (records: [PayeeRequest], wallet: PaykitIdentityWallet)? {
        lock.withLock {
            defer { state.next = nil }
            if state.next == nil {
                state.running = nil
            }
            return state.next
        }
    }

    private func saveNewReaders(_ requests: [PayeeRequest], _ wallet: PaykitIdentityWallet, _ state: State) async throws {
        guard !isRestorePending() else { return }
        let seller = try await wallet.identity()
        let owner = try PaykitWalletContacts.publicKey(seller)
        guard PubkyPublicKeyFormat.matches(owner, lock.withLock { state.allowedSeller }) else { return }
        let handled = try backup.current().locksReaders(of: seller)
        let waiting = lock.withLock { state.failedAt.filter { (0 ..< Self.retryPause).contains(now().timeIntervalSince($0.value)) } }
        let requests = requests.filter { !handled.contains($0.payer) && waiting[$0.payer] == nil }
        var paid: [Data] = []
        for (reader, requests) in Dictionary(grouping: requests, by: \.payer) where await hasPaid(requests, state) {
            paid.append(reader)
        }
        var hasSaved = false
        defer {
            if hasSaved {
                NotificationCenter.default.post(name: Self.savedNotification, object: nil)
            }
        }
        for reader in paid {
            try Task.checkCancellation()
            let publicKey = try PaykitWalletContacts.publicKey(reader)
            let isDeleted: @Sendable () -> Bool = { [deleted] in deleted.contains(publicKey, of: owner) }
            var hasProfile = false
            if reader != seller, !isDeleted(), try await isNew(reader, publicKey, wallet) {
                do {
                    hasProfile = try await profile(publicKey) != nil
                } catch {
                    lock.withLock { state.failedAt[reader] = now() }
                    Logger.warn("A Locks reader's profile not read: \(error)", context: Self.context)
                    continue
                }
            }
            if hasProfile {
                // Right before each save: the user can delete someone on another phone while the profiles are read.
                try await readDeletions()
            }
            try await whileOpen(wallet) {
                // Another phone's mark can have come in with its backup meanwhile.
                guard try !backup.current().locksReaders(of: seller).contains(reader) else { return }
                if hasProfile, try await contacts.saveContactUnlessBlocked(publicKey: publicKey, isDeleted: isDeleted, isStillCurrent: { true }) {
                    hasSaved = true
                }
                try backup.update { $0.addLocksReader(reader, of: seller) }
            }
        }
    }

    /// Neither blocked nor a contact already.
    private func isNew(_ reader: Data, _ publicKey: String, _ wallet: PaykitIdentityWallet) async throws -> Bool {
        if try await wallet.blockedCounterparties().contains(reader) {
            return false
        }
        return try await !contacts.contacts().contains { PubkyPublicKeyFormat.matches($0.publicKey, publicKey) }
    }

    /// Whether one of `requests` was paid in full and in time: its service sent the receipt, which it does for nothing less and
    /// whatever it was paid with, or this wallet received the amount at its own address, in a block no later than its payment
    /// deadline.
    private func hasPaid(_ requests: [PayeeRequest], _ state: State) async -> Bool {
        if requests.contains(where: { $0.status == .receipted }) {
            return true
        }
        // Read before the payments, which a sync completes.
        let syncedAtMs = await syncedAtMs()
        for record in requests {
            guard let request = PaykitSentRequest(service: record), let hash = request.requestHash,
                  !lock.withLock({ state.overAndChecked.contains(hash) })
            else { continue }
            let deadline = record.paymentDeadlineMs ?? .max
            do {
                if let payment = try await received.payment(request), payment.paidAtMs <= deadline {
                    return true
                }
            } catch {
                // The wallet can't say now; the next receive asks again.
                continue
            }
            // The wallet can learn of a block some time after it was mined.
            if let syncedAtMs, Double(syncedAtMs) > Double(deadline) + Self.lateBlocks {
                lock.withLock { _ = state.overAndChecked.insert(hash) }
            }
        }
        return false
    }
}
