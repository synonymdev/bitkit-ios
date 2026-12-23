import BitkitCore
import Foundation

/// The contact calls the import from Bitkit 3.2 makes.
protocol LegacyPaykitImportHost: Sendable {
    func savedAndBlocked() async throws -> (saved: Set<String>, blocked: Set<String>)
    /// Blocks someone the user deleted on 3.2. A saved contact stays one, as the user added it here, unless `evenIfSaved`.
    func blockContact(publicKey: String, evenIfSaved: Bool) async throws
    func saveContactUnlessBlocked(publicKey: String, isDeleted: @escaping @Sendable () -> Bool) async throws -> Bool
}

/// Takes over, once for each identity, what Bitkit 3.2 kept in Paykit v0.1: the people the user deleted there, which blocked
/// them, the contacts with their names, the payments for the requests' history, and whom each USDT payment went to or came
/// from. What the user did here since stands. It only reads the old data, and sends, accepts and pays nothing.
@MainActor
final class LegacyPaykitImport {
    private nonisolated static let context = "LegacyPaykitImport"
    private static let retryDelay: TimeInterval = 60
    private static let reloadsEvery = 20

    /// Where the old data comes from, so a test can stand in for it.
    struct Source {
        /// The fields of 3.2 the wallet backup carries on.
        var walletBackup: () async throws -> LegacyPaykitWalletBackup = { try await BackupService.shared.legacyPaykitWalletBackup() }
        /// Reads the backup's copy: its state in hex, and whose it must be.
        var readCopy: (String, String) async throws -> LegacyPaykitBackup = { state, publicKey in
            try await ServiceQueue.background(.core, wrapErrors: false) {
                try readLegacyPaykitBackup(sdkStateHex: state, expectedPublicKey: publicKey)
            }
        }

        /// Fetches the homeserver's state, nil when there is none: whose it is, and the lowest key generation to accept.
        var fetchState: (String, UInt64) async throws -> LegacyPaykitBackup? = { publicKey, generation in
            guard let secretKeyHex = PaykitWalletService.heldSecretKeyHex() else { throw LegacyPaykitBackupError.StateUnavailable }
            return try await fetchLegacyPaykitState(
                expectedPublicKey: publicKey, secretKeyHex: secretKeyHex, minimumGeneration: generation
            )
        }

        /// The key generation 3.2 saved on this device, nil after a restore.
        var keyGeneration: (String) throws -> UInt64? = {
            try Keychain.load(key: .paykitKeyGeneration(publicKey: $0)).map { try JSONDecoder().decode(UInt64.self, from: $0) }
        }
    }

    private let host: any LegacyPaykitImportHost
    private let deleted: DeletedContacts
    private let readDeletions: () async throws -> Void
    private let saved: PaykitWalletBackupStore
    private let usdtContacts: PaykitUsdtContacts
    private let source: Source
    private let openIdentity: () -> String?
    private let currentDate: () -> Date
    /// Identities with nothing left to take over before the next start.
    private var finished: Set<String> = []
    private var retryAt: Date?
    /// Whom to tell that the update ended their subscriptions and allowances, and whether everything else is in.
    private var dueNotice: (publicKey: String, identity: Data, isAll: Bool)?

    /// `readDeletions` adds what the user deleted on another device.
    init(
        host: any LegacyPaykitImportHost = PaykitWalletContacts.shared,
        deleted: DeletedContacts = DeletedContacts(),
        readDeletions: @escaping () async throws -> Void = { try await BackupService.shared.mergeStoredDeletedContacts() },
        saved: PaykitWalletBackupStore = .keychain,
        usdtContacts: PaykitUsdtContacts = .live,
        source: Source = Source(),
        openIdentity: @escaping () -> String? = { PaykitWalletService.openWalletIdentity },
        currentDate: @escaping () -> Date = { Date() }
    ) {
        self.host = host
        self.deleted = deleted
        self.readDeletions = readDeletions
        self.saved = saved
        self.usdtContacts = usdtContacts
        self.source = source
        self.openIdentity = openIdentity
        self.currentDate = currentDate
    }

    func reset() {
        finished = []
        retryAt = nil
        dueNotice = nil
    }

    /// The names 3.2 had for `publicKey`'s contacts, by their public keys.
    func contactNames(of publicKey: String) -> [String: String] {
        guard let identity = try? PaykitWalletContacts.peer(publicKey), let backup = try? saved.current() else { return [:] }
        return backup.legacyContactNames(of: identity).filter { !$0.value.isEmpty }
    }

    /// Calls `show` once for each identity whose subscriptions or allowances the update ended. The import isn't done before,
    /// so when the app closes behind the PIN screen, the next start finds the notice still due.
    func showDueNotice(for publicKey: String, _ show: () -> Void) {
        guard let notice = dueNotice, PubkyPublicKeyFormat.matches(notice.publicKey, publicKey) else { return }
        dueNotice = nil
        show()
        do {
            try saved.update {
                $0.setLegacyNoticeShown(of: notice.identity)
                if notice.isAll {
                    $0.setLegacyImportDone(of: notice.identity)
                }
            }
        } catch {
            Logger.warn("The notice about Paykit v0.1 not saved as shown: \(PaykitWalletService.describe(error))", context: Self.context)
        }
    }

    /// Takes over what is still missing for `publicKey`. Returns whether all that can be read now is in, so that others may
    /// save contacts too: false while the wallet is closed or a failed run waits. Whatever a run cut short did stays, and
    /// the next one goes on from there.
    func run(
        for publicKey: String, contactsSaved: () async -> Void = {}, isStillCurrent: @escaping @MainActor @Sendable () -> Bool
    ) async throws -> Bool {
        guard let publicKey = PubkyPublicKeyFormat.normalized(publicKey) else { throw PubkyServiceError.identityChanged }
        if finished.contains(publicKey) {
            return true
        }
        let identity = try PaykitWalletContacts.peer(publicKey)
        if try saved.current().isLegacyImportDone(of: identity) {
            finished.insert(publicKey)
            return true
        }
        let isCurrent: @MainActor @Sendable () -> Bool = { [openIdentity] in
            isStillCurrent() && PubkyPublicKeyFormat.matches(publicKey, openIdentity())
        }
        guard isCurrent(), retryAt.map({ $0 <= currentDate() }) ?? true else { return false }
        do {
            try await takeOver(publicKey, identity: identity, contactsSaved: contactsSaved, isCurrent: isCurrent)
            finished.insert(publicKey)
            return true
        } catch {
            if isCurrent(), !Task.isCancelled {
                retryAt = currentDate().addingTimeInterval(Self.retryDelay)
            }
            throw error
        }
    }

    private func takeOver(
        _ publicKey: String, identity: Data, contactsSaved: () async -> Void, isCurrent: @escaping @MainActor @Sendable () -> Bool
    ) async throws {
        func check() throws {
            try Task.checkCancellation()
            guard isCurrent() else { throw PubkyServiceError.identityChanged }
        }
        let backup = await walletBackup()
        try check()
        usdtContacts.restore(Self.usdtContacts(in: backup?.paykitPaymentState ?? [:], of: publicKey))
        let (old, isAll) = try await read(publicKey, backup: backup)
        try check()

        // Blocks first, so no import saves someone the user deleted on 3.2.
        let taken = try saved.current().legacyContactNames(of: identity)
        let blocked = try await host.savedAndBlocked().blocked
        for person in try old.blockedPublicKeys.map(Self.contactKey) where !blocked.contains(person) {
            try check()
            try await host.blockContact(publicKey: person, evenIfSaved: taken[person] != nil)
        }

        try await readDeletions()
        let here = try await host.savedAndBlocked()
        try check()
        let names = try Dictionary(old.contacts.map { try (Self.contactKey($0.publicKey), Self.name(of: $0)) }) { first, _ in first }
        let new = names.keys.filter { !here.saved.contains($0) && !here.blocked.contains($0) && !deleted.contains($0, of: publicKey) }.sorted()
        // Without those the user added here: a later run could take them for contacts of 3.2 and block them.
        try saved.update {
            $0.addLegacyContacts(names.filter { new.contains($0.key) || taken[$0.key] != nil }, blocked: here.blocked, of: identity)
            $0.addLegacyPayments(
                LegacyPaykitPayment.payments(in: old), failed: Set(old.paymentAttempts.filter { $0.outcome == .failed }.map(\.attemptId)),
                of: identity
            )
        }
        NotificationCenter.default.post(name: PaykitWalletRequests.changedNotification, object: nil)
        for (index, contact) in new.enumerated() {
            try check()
            _ = try await host.saveContactUnlessBlocked(publicKey: contact, isDeleted: { [deleted] in deleted.contains(contact, of: publicKey) })
            if index + 1 == new.count || (index + 1).isMultiple(of: Self.reloadsEvery) {
                await contactsSaved()
            }
        }
        try check()

        let paymentState = backup?.paykitPaymentState ?? [:]
        let hadPlans = Self.hadAllowance(in: paymentState, of: publicKey)
            || Self.hasAcceptedSubscription(in: paymentState, of: publicKey) || Self.hadSubscription(in: old, at: currentDate())
        if try hadPlans && !saved.current().isLegacyNoticeShown(of: identity) {
            dueNotice = (publicKey, identity, isAll)
        } else if isAll {
            try saved.update { $0.setLegacyImportDone(of: identity) }
        }
        Logger.info("Took over what Paykit v0.1 left, all: \(isAll)", context: Self.context)
    }

    /// Whether `publicKey` had granted an allowance that hadn't ended. 3.2 kept those the user proposed in groups and named one
    /// accepted at a payee's request only in its payments, and the ended ones as `<contact>/<allowance ID>`.
    private static func hadAllowance(in state: [String: JSONValue], of publicKey: String) -> Bool {
        func strings(_ list: JSONValue?) -> [String] {
            (list?.array ?? []).compactMap(\.string)
        }
        return (state["allowances"]?.object ?? [:]).contains { identity, allowances in
            guard PubkyPublicKeyFormat.matches(publicKey, identity) else { return false }
            let ended = Set(strings(allowances.object?["endedAllowanceIds"]))
            func records(_ key: String) -> [[String: JSONValue]] {
                (allowances.object?[key]?.array ?? []).compactMap(\.object)
            }
            func isRunning(_ id: String, in record: [String: JSONValue]) -> Bool {
                let contact = record["counterparty"]?.string.map { PubkyPublicKeyFormat.normalized($0) ?? $0 } ?? ""
                return !ended.contains("\(contact)/\(id)")
            }
            return records("groups").contains { group in strings(group["allowanceIds"]).contains { isRunning($0, in: group) } }
                || records("automaticSpends").contains { spend in spend["allowanceId"]?.string.map { isRunning($0, in: spend) } == true }
        }
    }

    /// Whether `publicKey` had accepted a subscription. 3.2 kept no payment of a period that was paid by hand, and it kept the
    /// acceptance after a cancellation: better one notice too many than a subscription that ends unnoticed.
    private static func hasAcceptedSubscription(in state: [String: JSONValue], of publicKey: String) -> Bool {
        (state["subscriptions"]?.object ?? [:]).contains { identity, subscriptions in
            PubkyPublicKeyFormat.matches(publicKey, identity) && subscriptions.object?["acceptances"]?.array?.isEmpty == false
        }
    }

    /// Whether a subscription, the user's own or one they paid, was still running at `date`. The old state doesn't tell, so
    /// one counts until a whole period went by without a payment.
    private static func hadSubscription(in old: LegacyPaykitBackup, at date: Date) -> Bool {
        let paid = old.paymentAttempts.filter { $0.outcome != .failed }.map { ($0.periodStartsAt, $0.periodEndsAt) }
            + old.receipts.map { ($0.periodStartsAt, $0.periodEndsAt) }
        return paid.contains { start, end in
            guard let start = start.flatMap(BackupTimestamp.date), let end = end.flatMap(BackupTimestamp.date) else { return false }
            return end.addingTimeInterval(end.timeIntervalSince(start)) > date
        }
    }

    private func walletBackup() async -> LegacyPaykitWalletBackup? {
        do {
            return try await source.walletBackup()
        } catch {
            Logger.warn("Paykit v0.1 fields of the wallet backup not read: \(error)", context: Self.context)
            return nil
        }
    }

    /// The homeserver's state, or the older copy in the wallet backup, and whether that is surely all there is. It isn't while
    /// either couldn't be read, or when 3.2 was used but its state is missing.
    private func read(_ publicKey: String, backup: LegacyPaykitWalletBackup?) async throws -> (LegacyPaykitBackup, isAll: Bool) {
        let generation = try source.keyGeneration(publicKey)
        let state: LegacyPaykitBackup?
        do {
            state = try await source.fetchState(publicKey, generation ?? 1)
        } catch {
            guard !Task.isCancelled, let copy = try await copy(in: backup, of: publicKey) else { throw error }
            return (copy, false)
        }
        if let state {
            return (state, backup != nil)
        }
        if let copy = try await copy(in: backup, of: publicKey) {
            return (copy, false)
        }
        let nothing = LegacyPaykitBackup(contacts: [], blockedPublicKeys: [], paymentAttempts: [], receipts: [])
        return (nothing, backup != nil && generation == nil)
    }

    /// Nil when the wallet backup has no copy, or another identity's.
    private func copy(in backup: LegacyPaykitWalletBackup?, of publicKey: String) async throws -> LegacyPaykitBackup? {
        struct Fields: Decodable {
            let sdkState: String?
        }
        guard let fields = backup?.paykitSdkBackupState,
              let state = try JSONDecoder().decode(Fields.self, from: Data(fields.utf8)).sdkState
        else { return nil }
        do {
            return try await source.readCopy(state, publicKey)
        } catch LegacyPaykitBackupError.IdentityMismatch {
            return nil
        }
    }

    private static func contactKey(_ publicKey: String) throws -> String {
        guard let key = PubkyPublicKeyFormat.normalized(publicKey) else { throw LegacyPaykitBackupError.InvalidBackup }
        return key
    }

    /// The name the user gave, else the public one, empty for none.
    private static func name(of contact: LegacyPaykitContact) -> String {
        [contact.label, contact.displayName].compactMap(\.self)
            .first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? ""
    }

    /// The other side of each USDT payment 3.2 recorded for `publicKey`, by transfer ID.
    private static func usdtContacts(in state: [String: JSONValue], of publicKey: String) -> [String: String] {
        let usdt = state["usdt"]?.object
        func contacts(_ list: String, transfer: String, contact: ([String: JSONValue]) -> String?) -> [(String, String)] {
            (usdt?[list]?.array ?? []).compactMap(\.object).compactMap { payment in
                guard PubkyPublicKeyFormat.matches(publicKey, payment["identity"]?.string),
                      let transferId = payment[transfer]?.string,
                      let contact = contact(payment).flatMap(PubkyPublicKeyFormat.normalized)
                else { return nil }
                return (transferId, contact)
            }
        }
        return Dictionary(
            contacts("attempts", transfer: "quoteId") { $0["contact"]?.string }
                + contacts("receipts", transfer: "transferId") { $0["requestId"]?.object?["counterparty"]?.string },
            uniquingKeysWith: { first, _ in first }
        )
    }
}
