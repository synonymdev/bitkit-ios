import Combine
import CryptoKit
import Foundation
import Paykit

/// Paykit's own backup of each identity's wallet, as the wallet backup keeps it under a key of its own, in the format both
/// apps share. A wallet restored from it is the same Paykit app as before, so its Allowances go on. It holds that wallet's
/// keys: it is never logged, and never saved on this device.
struct PaykitStoreBackup: Codable, Equatable {
    static let currentVersion = 2
    /// The backup server takes 20 MB in one request.
    static let maxSize = 15_000_000

    /// How far a wallet had read its feed.
    struct Cursor: Codable, Comparable {
        let generation: UInt64
        let sequence: UInt64

        static func < (one: Self, other: Self) -> Bool {
            (one.generation, one.sequence) < (other.generation, other.sequence)
        }
    }

    struct Store: Codable, Equatable {
        /// In lowercase hex, as Paykit's `restore` needs it beside the bytes.
        let appId: String
        let generation: UInt64
        let sequence: UInt64
        /// The bytes Paykit gave, which its `restore` needs exactly. They are UTF-8, so the stored copy has them as a text, which takes
        /// less room than Base64.
        let data: Data

        private enum CodingKeys: String, CodingKey {
            case appId, generation, sequence, data
        }

        init(appId: Data, cursor: Cursor, data: Data) {
            self.appId = appId.hex
            generation = cursor.generation
            sequence = cursor.sequence
            self.data = data
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            appId = try container.decode(String.self, forKey: .appId)
            generation = try container.decode(UInt64.self, forKey: .generation)
            sequence = try container.decode(UInt64.self, forKey: .sequence)
            data = try Data(container.decode(String.self, forKey: .data).utf8)
        }

        func encode(to encoder: Encoder) throws {
            let text = String(decoding: data, as: UTF8.self)
            // Other bytes would have been replaced.
            guard Data(text.utf8) == data else { throw Refusal.notText }
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(appId, forKey: .appId)
            try container.encode(generation, forKey: .generation)
            try container.encode(sequence, forKey: .sequence)
            try container.encode(text, forKey: .data)
        }

        var cursor: Cursor {
            Cursor(generation: generation, sequence: sequence)
        }
    }

    enum Refusal: Error {
        /// A later version of the app wrote the stored copy.
        case newerVersion
        /// The stored copy is of the same Paykit app, further on.
        case olderStore
        case tooLarge
        /// Paykit's bytes aren't UTF-8.
        case notText
    }

    private(set) var version = Self.currentVersion
    /// In Unix milliseconds.
    private(set) var createdAt: UInt64 = 0
    /// By the identity's public key in lowercase hex.
    private var stores: [String: Store] = [:]

    init() {}

    /// A store that can't be read is left out and those of the other identities stay.
    init(from decoder: Decoder) throws {
        struct Entry: Decodable {
            let store: Store?

            init(from decoder: Decoder) {
                store = try? Store(from: decoder)
            }
        }
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decode(Int.self, forKey: .version)
        createdAt = try container.decodeIfPresent(UInt64.self, forKey: .createdAt) ?? 0
        stores = try container.decode([String: Entry].self, forKey: .stores).compactMapValues(\.store)
    }

    /// A stored copy that can't be read counts as an empty one. Throws for one a later version of the app wrote. One of version 1, which
    /// only test builds wrote, had Base64 for `Store.data`. That stays as it is, so Paykit refuses it like the store of an older Paykit.
    init(stored: Data) throws {
        struct Version: Decodable { let version: Int }
        let decoder = JSONDecoder()
        if let version = try? decoder.decode(Version.self, from: stored).version, version > Self.currentVersion {
            throw Refusal.newerVersion
        }
        self.init()
        if let backup = try? decoder.decode(Self.self, from: stored), backup.version > 0 {
            self = backup
        }
    }

    func store(of identity: Data) -> Store? {
        stores[identity.hex]
    }

    /// Puts `store` in the place of the one `identity` has, and leaves those of other identities. A copy of version 1 goes as a whole.
    mutating func set(_ store: Store, of identity: Data, at now: Date = Date()) throws {
        if version < Self.currentVersion {
            self = Self()
        }
        if let stored = self.store(of: identity), stored.appId == store.appId, stored.cursor > store.cursor {
            throw Refusal.olderStore
        }
        stores[identity.hex] = store
        createdAt = UInt64(now.timeIntervalSince1970 * 1000)
    }

    /// Takes out what `identity` has of the app `appId`. False when it has nothing of that app, or a copy further on than
    /// `cursor`, which is of another phone that took the app over.
    mutating func remove(appId: Data, of identity: Data, readTo cursor: Cursor, at now: Date = Date()) -> Bool {
        guard let stored = store(of: identity), stored.appId == appId.hex, stored.cursor <= cursor else { return false }
        stores[identity.hex] = nil
        createdAt = UInt64(now.timeIntervalSince1970 * 1000)
        return true
    }

    func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        let data = try encoder.encode(self)
        guard data.count <= Self.maxSize else { throw Refusal.tooLarge }
        return data
    }
}

/// What a backup needs of the open wallet.
protocol PaykitBackupWallet: AnyObject, Sendable {
    func appId() async throws -> Data
    func identity() async throws -> Data
    func backup() async throws -> Data
    func unacknowledgedEvents() async throws -> [WalletEvent]
    func acknowledgeEvents(through: Data) async throws
}

extension NativeWallet: PaykitBackupWallet {
    /// Every read of the feed in the app, instead of `receive()`, so none misses what the store's backup needs, a contact's list
    /// that is waited for, that the registration for request notifications ended, nor that another phone took over: the read that finds
    /// that out still answers, and Paykit refuses those after it. A payment about to be made doesn't wait for that, as Paykit refuses it
    /// too. `onAnswer` comes before all of that.
    func readFeed(
        waitsForPause: Bool = true, identityUpdates: PaykitIdentityUpdates = .shared, onAnswer: (WalletReceiveReport) -> Void = { _ in },
        pushEnded: @MainActor () -> Void = { PaykitPushRegistration.shared.forgetRegistration() }
    ) async throws -> WalletReceiveReport {
        try await PaykitAutomaticPayments.shared.beginRead(of: self)
        defer { PaykitAutomaticPayments.shared.endRead() }
        let version = PaykitWalletPause.shared.version
        do {
            // Also a read without events can change what the wallet lists.
            let report = try await PaykitWalletReads.shared.changing {
                let report = try await receive()
                onAnswer(report)
                // Paykit pays nothing before its records are listed.
                if report.recordsUnlisted == nil {
                    PaykitAutomaticPayments.shared.noteRead()
                }
                return report
            }
            PaykitStoreBackups.shared.read(report)
            // Before whoever waits for a list hears of it.
            PaykitContactLists.shared.listsReceived(from: PaykitWalletRequests.listSenders(in: report.events))
            PaykitWalletRequests.noteLists(in: report.events)
            identityUpdates.note(in: report.events)
            if PaykitPushRegistration.hasEnded(in: report.events) {
                await pushEnded()
            }
            if waitsForPause {
                try await checkPause(at: version)
            } else {
                Task { try? await checkPause(at: version) }
            }
            return report
        } catch {
            PaykitWalletPause.shared.isTold(by: error, at: version)
            throw error
        }
    }

    /// Whether another phone took over, which Paykit knows from the store, without a request.
    func checkPause(at version: Int) async throws {
        if try await paused() != nil {
            PaykitWalletPause.shared.set(true, at: version)
        }
    }
}

/// Tells when Paykit's store needs a backup, and takes it from the open wallet.
final class PaykitStoreBackups: @unchecked Sendable {
    static let shared = PaykitStoreBackups()

    /// Taking the backup failed for now, or has to wait.
    enum Unavailable: Error {
        /// A payment would have to wait for it. The payment asks for a backup of its own.
        case payScreenOpen
        case notTaken
    }

    struct Taken {
        let identity: Data
        let store: PaykitStoreBackup.Store
        fileprivate let changes: UInt64
    }

    private struct Open {
        let wallet: any PaykitBackupWallet
        let identity: Data
        let appId: Data
        var cursor: PaykitStoreBackup.Cursor
    }

    /// Which state of which Paykit app the wallet backup holds.
    private struct Saved: Codable, Equatable {
        let appId: Data
        let cursor: PaykitStoreBackup.Cursor
    }

    /// The SHA-256 of each copy this phone may have stored last, or of the one it restored since.
    private struct Last: Codable {
        /// The App ID in hex of the app they belong to. Nil in the file of an earlier version of Bitkit, until the next copy is stored.
        var appId: String?
        var copies: [String] = []

        /// Those that can be of `appId`: none once the file names another app.
        func of(_ appId: String) -> Last {
            self.appId == appId || self.appId == nil && !copies.isEmpty ? self : Last(appId: appId)
        }
    }

    private static let context = "PaykitStoreBackups"
    /// How many copies are noted while no upload gets an answer, as without a connection.
    private static let maxCopies = 50
    /// How many of the deleted profiles are.
    private static let maxDeletedCopies = 500

    private let savedUrl: URL
    private let lastUrl: URL
    private let lock = NSLock()
    private var open: Open?
    private var changes: UInt64 = 0
    private var isPaying = false
    /// Whether the open wallet's last copy was too large for the wallet backup, and no other one was asked for since.
    private var isTooLarge = false
    /// The notices of payments Paykit credits nothing for that stand in the open wallet, by ID.
    private var noticed: Set<String> = []
    private var payScreenClosed: (@Sendable () -> Void)?
    /// The App ID in hex of the wallet read or restored here last. An upload of the one before can still end.
    private var lastApp: String?
    /// By App ID in hex, the change before which a copy was taken that the deletion of its profile stops.
    private var deletions: [String: UInt64] = [:]
    private let changedSubject = PassthroughSubject<Void, Never>()

    /// `directory` is the one of Paykit's store.
    init(directory: URL = Env.paykitStorage) {
        savedUrl = PaykitWalletStore.backedUpUrl(in: directory)
        lastUrl = PaykitWalletStore.lastBackupUrl(in: directory)
    }

    /// Asks for a backup of the store.
    var changedPublisher: AnyPublisher<Void, Never> {
        changedSubject.eraseToAnyPublisher()
    }

    /// Whether a wallet is open whose feed was read to its end, so its state is one to go back to.
    var isReady: Bool {
        lock.withLock { open != nil }
    }

    /// Whether the open wallet's state isn't the one the wallet backup holds.
    var needsBackup: Bool {
        lock.withLock { open.map { saved != Saved(appId: $0.appId, cursor: $0.cursor) } ?? false }
    }

    var isPayScreenOpen: Bool {
        get { lock.withLock { isPaying } }
        set {
            let closed: (@Sendable () -> Void)? = lock.withLock {
                isPaying = newValue
                guard !newValue else { return nil }
                defer { payScreenClosed = nil }
                return payScreenClosed
            }
            closed?()
        }
    }

    /// Whether a payment screen is open, and then `closed` runs once it isn't any more. Only the last one asked for does.
    func isPayScreenOpen(closed: @escaping @Sendable () -> Void) -> Bool {
        lock.withLock {
            if isPaying {
                payScreenClosed = closed
            }
            return isPaying
        }
    }

    /// The open wallet's feed was read to its end, up to `cursor`.
    func received(_ wallet: any PaykitBackupWallet, cursor: PaykitStoreBackup.Cursor) async throws {
        let known = lock.withLock { open }.flatMap { $0.wallet === wallet ? $0 : nil }
        var current: Open
        if let known {
            current = known
            current.cursor = cursor
        } else {
            current = try await Open(wallet: wallet, identity: wallet.identity(), appId: wallet.appId(), cursor: cursor)
        }
        lock.withLock {
            open = current
            lastApp = current.appId.hex
        }
        // Told once: a state still waiting for its backup keeps the time it waits since.
        if known?.cursor != cursor, needsBackup {
            changed()
        }
    }

    /// Any read of the feed. The backup is to hold each new receive key, which comes without moving the cursor.
    func read(_ report: WalletReceiveReport) {
        if report.isKeyRotated {
            changed()
        }
    }

    /// The `notices` that stand now. One that Paykit added as it credited nothing for a payment is backed up.
    func noticesStand(_ notices: [WalletNotice]) {
        let standing = Set(notices.filter { [.settlementCreditedElsewhere, .duplicatePaymentProof].contains($0.kind) }.map(\.id))
        let hasNew = lock.withLock {
            defer { noticed = standing }
            return !standing.isSubset(of: noticed)
        }
        if hasNew {
            changed()
        }
    }

    /// This wallet changed something itself, which its feed doesn't always tell.
    func changed() {
        lock.withLock {
            changes &+= 1
            // Kept across launches: a change whose backup the app was closed before is backed up after the next opening.
            saved = nil
            isTooLarge = false
        }
        changedSubject.send()
    }

    /// The copy taken last is too large for the wallet backup.
    func refusedAsTooLarge() {
        lock.withLock { isTooLarge = true }
    }

    /// Older payments may have left the store, so one that was too large can fit now. Any other is backed up with its next change.
    func historyMoved() {
        if lock.withLock({ isTooLarge }) {
            changed()
        }
    }

    func closed() {
        lock.withLock {
            open = nil
            isTooLarge = false
            noticed = []
        }
    }

    /// How far this phone got with the app `appId`: what the open wallet read last, or else the state it backed up last. Nil
    /// when neither is known.
    func position(of appId: Data) -> PaykitStoreBackup.Cursor? {
        lock.withLock {
            if let open, open.appId == appId {
                return open.cursor
            }
            return saved.flatMap { $0.appId == appId ? $0.cursor : nil }
        }
    }

    /// The open wallet's state now, or nil when Paykit has none to give any more.
    func take() async throws -> Taken? {
        let version = PaykitWalletPause.shared.version
        guard let (current, changes) = lock.withLock({ open.map { ($0, changes) } }) else { throw CancellationError() }
        guard !isPayScreenOpen else { throw Unavailable.payScreenOpen }
        do {
            let data = try await Self.backup(of: current.wallet)
            return Taken(
                identity: current.identity, store: .init(appId: current.appId, cursor: current.cursor, data: data), changes: changes
            )
        } catch let error as WalletError {
            Logger.warn("Paykit's store not backed up: \(PaykitWalletService.describe(error))", context: Self.context)
            PaykitWalletPause.shared.isTold(by: error, at: version)
            // The app left its identity or stopped, or another phone took over: what is backed up stays.
            if case .Recovery = error {
                return nil
            }
            throw Unavailable.notTaken
        }
    }

    /// The user deleted the profile of the app `appId`, which is over on this phone: nothing of its store is uploaded any more, and
    /// what was, also without an answer, is never restored here, see `isOfDeletedProfile`.
    func profileDeleted(appId: Data) {
        lock.withLock {
            changes &+= 1
            deletions[appId.hex] = changes
            let last = last
            guard last.appId == appId.hex, !last.copies.isEmpty else { return }
            do {
                let noted = try Self.deletedCopies()
                let copies = (noted + last.copies.filter { !noted.contains($0) }).suffix(Self.maxDeletedCopies)
                try Keychain.upsert(key: .paykitDeletedProfileBackups, data: JSONEncoder().encode(Array(copies)))
            } catch {
                // The deletion goes on without the note: the app then comes back from its backup.
                Logger.warn("The backups of a deleted profile's Paykit app not noted: \(error)", context: Self.context)
            }
        }
    }

    /// Whether this phone stored `store` before the user deleted its profile here.
    func isOfDeletedProfile(_ store: PaykitStoreBackup.Store) throws -> Bool {
        try Self.digests(of: store).contains(where: Self.deletedCopies().contains)
    }

    /// Beside the keys, so the note outlasts the store and goes with a wipe: the wallet restored then has the app back.
    private static func deletedCopies() throws -> [String] {
        try Keychain.load(key: .paykitDeletedProfileBackups).flatMap { try? JSONDecoder().decode([String].self, from: $0) } ?? []
    }

    /// `taken` is about to go to the wallet backup, which then has this copy or the one before when no answer comes. Throws once the
    /// user deleted its profile.
    func willStore(_ taken: Taken) throws {
        try lock.withLock {
            guard taken.changes >= deletions[taken.store.appId, default: 0] else { throw CancellationError() }
            guard lastApp == taken.store.appId else { return }
            let copy = Self.digest(of: taken.store.data)
            var own = last.of(taken.store.appId)
            own.copies = own.copies.filter { $0 != copy } + [copy]
            if own.copies.count > Self.maxCopies {
                // The first one is what the server is known to have.
                own.copies = own.copies.prefix(1) + own.copies.suffix(Self.maxCopies - 1)
            }
            last = own
        }
    }

    func stored(_ taken: Taken) {
        lock.withLock {
            let copy = Self.digest(of: taken.store.data)
            // Else another phone took over meanwhile, or another copy was restored here.
            guard last.copies.contains(copy) else { return }
            last = Last(appId: taken.store.appId, copies: [copy])
        }
    }

    /// Whether `store` is the copy that this phone stored last, or restored since, and no other phone goes on with the app. A cursor
    /// doesn't tell: that of another phone which does is the same until its feed brings something.
    func isLast(_ store: PaykitStoreBackup.Store) -> Bool {
        let digests = Self.digests(of: store)
        return lock.withLock { digests.contains(where: last.of(store.appId).copies.contains) }
    }

    /// This phone goes on with the app of `store`, which it restored from the wallet backup.
    func restored(_ store: PaykitStoreBackup.Store) {
        lock.withLock {
            last = Last(appId: store.appId, copies: [Self.digest(of: store.data)])
            lastApp = store.appId
        }
    }

    /// Another phone goes on with the wallet, so the stored copy is its from now on.
    func forgetLast() {
        lock.withLock { last = Last() }
    }

    /// The second is for a copy of version 1.
    private static func digests(of store: PaykitStoreBackup.Store) -> [String] {
        [store.data, Data(base64Encoded: store.data)].compactMap { $0.map(digest) }
    }

    private static func digest(of data: Data) -> String {
        Data(SHA256.hash(data: data)).hex
    }

    /// `taken` needs no further backup, unless something changed since.
    func settled(_ taken: Taken) {
        lock.withLock {
            isTooLarge = false
            guard changes == taken.changes, let appId = open?.appId, appId.hex == taken.store.appId else { return }
            saved = Saved(appId: appId, cursor: taken.store.cursor)
        }
    }

    private static func backup(of wallet: any PaykitBackupWallet) async throws -> Data {
        do {
            return try await wallet.backup()
        } catch let WalletError.NotSent(failure) where failure.code() == "duties_too_large" {
            guard let through = try await PaykitWalletService.lastHandledId(wallet.unacknowledgedEvents()) else {
                throw WalletError.NotSent(failure: failure)
            }
            try await wallet.acknowledgeEvents(through: through)
            return try await wallet.backup()
        }
    }

    /// Read and written under the lock.
    private var last: Last {
        get {
            guard let data = try? Data(contentsOf: lastUrl) else { return Last() }
            let decoder = JSONDecoder()
            // Earlier versions of Bitkit wrote only the digests.
            return (try? decoder.decode(Last.self, from: data)) ?? Last(copies: (try? decoder.decode([String].self, from: data)) ?? [])
        }
        set {
            // Without the file no copy counts as this phone's, and the user is asked.
            if !newValue.copies.isEmpty, let data = try? JSONEncoder().encode(newValue) {
                try? data.write(to: lastUrl, options: .atomic)
            } else {
                try? FileManager.default.removeItem(at: lastUrl)
            }
        }
    }

    /// Read and written under the lock.
    private var saved: Saved? {
        get { (try? Data(contentsOf: savedUrl)).flatMap { try? JSONDecoder().decode(Saved.self, from: $0) } }
        set {
            // Without the file the store is backed up again, so a failure to write it does no harm.
            if let data = newValue.flatMap({ try? JSONEncoder().encode($0) }) {
                try? data.write(to: savedUrl, options: .atomic)
            } else {
                try? FileManager.default.removeItem(at: savedUrl)
            }
        }
    }
}
