import BitkitCore
import Foundation

/// The contact calls the import from Bitkit 3.2 makes.
protocol LegacyPaykitImportHost: Sendable {
    func savedAndBlocked() async throws -> (saved: Set<String>, blocked: Set<String>)
    /// Blocks someone the user deleted on 3.2. A saved contact stays one, as the user added it here, unless `evenIfSaved`,
    /// which is asked while no other save or removal can come in between.
    func blockContact(
        publicKey: String, evenIfSaved: @escaping @Sendable () throws -> Bool, isStillCurrent: @escaping @Sendable () async -> Bool
    ) async throws
    func saveContactUnlessBlocked(
        publicKey: String, isDeleted: @escaping @Sendable () -> Bool, isStillCurrent: @escaping @Sendable () async -> Bool
    ) async throws -> Bool
    /// `saveContactUnlessBlocked` of many at once. Answers with why each that failed did; one holds up no other, and what
    /// refuses all is every one's failure.
    func saveContactsUnlessBlocked(
        publicKeys: [String], isDeleted: @escaping @Sendable (String) -> Bool, isStillCurrent: @escaping @Sendable () async -> Bool
    ) async -> [String: Error]
}

extension LegacyPaykitImportHost {
    /// One after the other, for a host without a call for many.
    func saveContactsUnlessBlocked(
        publicKeys: [String], isDeleted: @escaping @Sendable (String) -> Bool, isStillCurrent: @escaping @Sendable () async -> Bool
    ) async -> [String: Error] {
        var failures: [String: Error] = [:]
        for (index, publicKey) in publicKeys.enumerated() {
            do {
                try Task.checkCancellation()
                _ = try await saveContactUnlessBlocked(
                    publicKey: publicKey, isDeleted: { isDeleted(publicKey) }, isStillCurrent: isStillCurrent
                )
            } catch {
                failures[publicKey] = error
                guard ContactsManager.endsImport(error) else { continue }
                for later in publicKeys.dropFirst(index + 1) {
                    failures[later] = error
                }
                break
            }
        }
        return failures
    }
}

/// Takes over, once for each identity, what Bitkit 3.2 kept in Paykit v0.1: the people the user deleted there, which blocked
/// them, the contacts with their names, the payments for the requests' history, those whose receipt was sent, and whom each
/// USDT payment went to or came from. What the user did here since stands. It only reads the old data, and sends, accepts and
/// pays nothing. What still can't be read `waitLimit` after the first try is left to the next start, and what is there counts,
/// so nothing waits for it for ever.
/// What the homeserver held is kept until all is in, so the wallet backup's older copy never counts once that was read.
@MainActor
final class LegacyPaykitImport {
    /// Of the toast that `showDueNotice` shows.
    static let noticeIdentifier = "SubscriptionsEndedToast"
    private nonisolated static let context = "LegacyPaykitImport"
    private static let retryDelay: TimeInterval = 60
    private static let waitLimit: TimeInterval = 24 * 3600
    private static let reloadsEvery = 20

    /// How far the import is for the identity whose wallet is open.
    enum Progress {
        /// It can still bring payments: it runs, or does so once the user is signed in.
        case due
        /// The last try couldn't reach what it needs. It stays so while that is tried again.
        case unreached
        /// Its payments are in, or no later try brings any.
        case over
    }

    /// The key that reads the homeserver's state isn't on this device, as Pubky Ring doesn't share it.
    struct KeyNotHeld: Error {}

    /// No later try reads what 3.2 left either.
    private struct Unreadable: Error {
        let reason: Error
    }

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
            guard let secretKeyHex = try PaykitWalletService.readSecretKeyHex() else { throw KeyNotHeld() }
            return try await fetchLegacyPaykitState(
                expectedPublicKey: publicKey, secretKeyHex: secretKeyHex, minimumGeneration: generation
            )
        }

        /// The key generation 3.2 saved on this device, nil after a restore.
        var keyGeneration: (String) throws -> UInt64? = {
            try Keychain.load(key: .paykitKeyGeneration(publicKey: $0)).map { try JSONDecoder().decode(UInt64.self, from: $0) }
        }

        /// The Bitcoin payments received here, by payment hash or transaction ID.
        var receivedPayments: () async throws -> [String] = {
            try await CoreService.shared.activity.get(txType: .received).map {
                switch $0 {
                case let .lightning(activity): activity.id
                case let .onchain(activity): activity.txId
                }
            }
        }
    }

    /// What 3.2 left, as far as it could be read.
    private struct Old {
        var state = LegacyPaykitImportState()
        /// None with what the homeserver had when it was last read.
        var receipts: [LegacyPaykitReceipt] = []
        /// Read on the homeserver just now.
        var isNew = false
        /// The wallet backup's copy while the homeserver doesn't answer. Whom the user added back on 3.2 after that copy was made
        /// would stay blocked for good, so it blocks nobody. Also nothing at all, while the homeserver has no state and the
        /// backup, which can still name someone, couldn't be read.
        var isOutdated = false
        /// Surely all there is.
        var isAll = false
        /// Ring doesn't share the key, so no later try brings other payments.
        var lacksKey = false
    }

    private let host: any LegacyPaykitImportHost
    private let deleted: DeletedContacts
    private let readDeletions: () async throws -> Void
    private let saved: PaykitWalletBackupStore
    private let usdtContacts: PaykitUsdtContacts
    private let sentReceipts: PaykitRestoredReceipts
    private let source: Source
    private let openIdentity: () -> String?
    private let currentDate: () -> Date
    /// Identities whose blocks and names are in, and those with nothing left to take over before the next start.
    private var blocksIn: Set<String> = []
    private var finished: Set<String> = []
    private var retryAt: [String: Date] = [:]
    /// What the last try that left the payments out says of the next one.
    private var afterFailure: [String: Progress] = [:]
    private var endOfWait: Task<Void, Never>?
    /// Whom to tell that the update ended their subscriptions and allowances, and whether everything else is in.
    private var dueNotice: (publicKey: String, identity: Data, isAll: Bool)?

    /// `readDeletions` adds what the user deleted on another device.
    init(
        host: any LegacyPaykitImportHost = PaykitWalletContacts.shared,
        deleted: DeletedContacts = DeletedContacts(),
        readDeletions: @escaping () async throws -> Void = { try await BackupService.shared.mergeStoredDeletedContacts() },
        saved: PaykitWalletBackupStore = .keychain,
        usdtContacts: PaykitUsdtContacts = .live,
        sentReceipts: PaykitRestoredReceipts = PaykitRestoredReceipts(),
        source: Source = Source(),
        openIdentity: @escaping () -> String? = { PaykitWalletService.openWalletIdentity },
        currentDate: @escaping () -> Date = { Date() }
    ) {
        self.host = host
        self.deleted = deleted
        self.readDeletions = readDeletions
        self.saved = saved
        self.usdtContacts = usdtContacts
        self.sentReceipts = sentReceipts
        self.source = source
        self.openIdentity = openIdentity
        self.currentDate = currentDate
    }

    func reset() {
        blocksIn = []
        finished = []
        retryAt = [:]
        afterFailure = [:]
        endOfWait?.cancel()
        dueNotice = nil
        // Also one on screen, which would tell the next identity.
        ToastWindowManager.shared.removeToast(Self.noticeIdentifier)
    }

    /// An empty list of payments says that there were none only once this is `over`. It is told to ask again when the wait ends.
    func progress() -> Progress {
        guard let publicKey = openIdentity().flatMap(PubkyPublicKeyFormat.normalized), !blocksIn.contains(publicKey), !finished.contains(publicKey),
              let identity = try? PaykitWalletContacts.peer(publicKey)
        else { return .over }
        let backup: PaykitWalletBackup
        do {
            backup = try saved.current()
        } catch {
            // Damaged, no later try reads it. The keychain can be read again soon.
            return error is Swift.DecodingError ? .over : .unreached
        }
        endOfWait?.cancel()
        if backup.isLegacyImportDone(of: identity) {
            blocksIn.insert(publicKey)
            return .over
        }
        guard !isWaitOver(for: identity, in: backup) else { return .over }
        if let since = backup.legacyImportWaitingSince(of: identity) {
            tellEnd(ofWaitSince: since)
        }
        return afterFailure[publicKey] ?? .due
    }

    /// Without a connection no later try tells a list that is open by then.
    private func tellEnd(ofWaitSince since: Date) {
        let left = Self.waitLimit - currentDate().timeIntervalSince(since)
        endOfWait = Task {
            try? await Task.sleep(for: .seconds(left))
            guard !Task.isCancelled else { return }
            NotificationCenter.default.post(name: PaykitWalletRequests.changedNotification, object: nil)
        }
    }

    /// The user asked to try again, so what `start` runs doesn't wait.
    func retryNow(_ start: () -> Void) {
        retryAt = [:]
        start()
    }

    /// It can't run before there is a connection.
    func waitForConnection() {
        guard progress() == .due, let publicKey = openIdentity().flatMap(PubkyPublicKeyFormat.normalized) else { return }
        noteFailure(.unreached, for: publicKey)
    }

    /// Has the lists of payments read again when what they say of the import changes.
    private func noteFailure(_ progress: Progress, for publicKey: String) {
        // The wait can have ended by now, also on a screen that is open since.
        let isOver = openIdentity().flatMap(PubkyPublicKeyFormat.normalized) == publicKey && self.progress() == .over
        let progress = isOver ? .over : progress
        // Once nothing more can come, no later failure changes that.
        guard afterFailure[publicKey] != .over, afterFailure.updateValue(progress, forKey: publicKey) != progress else { return }
        NotificationCenter.default.post(name: PaykitWalletRequests.changedNotification, object: nil)
    }

    private func isWaitOver(for identity: Data, in backup: PaykitWalletBackup) -> Bool {
        backup.legacyImportWaitingSince(of: identity).map { currentDate().timeIntervalSince($0) >= Self.waitLimit } ?? false
    }

    /// The names 3.2 had for `publicKey`'s contacts, by their public keys.
    func contactNames(of publicKey: String) -> [String: String] {
        guard let identity = try? PaykitWalletContacts.peer(publicKey), let backup = try? saved.current() else { return [:] }
        return backup.legacyContactNames(of: identity).filter { !$0.value.isEmpty }
    }

    /// Calls `show` once for each identity whose subscriptions or allowances the update ended, but not while the notice would
    /// have to wait behind another toast. The import isn't done before, so when the app closes meanwhile or behind the PIN
    /// screen, the next start finds the notice still due.
    func showDueNotice(for publicKey: String, _ show: () -> Void) {
        guard let notice = dueNotice, PubkyPublicKeyFormat.matches(notice.publicKey, publicKey), ToastWindowManager.shared.canShowNow
        else { return }
        do {
            // The user's other phone may have shown it since, which its backup says. While that can't be read, it stays due.
            let isShown = try saved.current().isLegacyNoticeShown(of: notice.identity)
            dueNotice = nil
            if !isShown {
                show()
            }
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

    /// The user adds `contact` to `publicKey`'s contacts, so it is no longer one taken over, which a later run could still
    /// block. Called before it is saved, which only goes on once this is kept.
    func forget(_ contact: String, of publicKey: String) throws {
        try changeAdded(contact, of: publicKey) { saved, contact, identity in
            guard !saved.isLegacyImportDone(of: identity) || saved.legacyContactNames(of: identity)[contact] != nil else { return }
            saved.setLegacyAdded([contact], of: identity)
        }
    }

    /// `contact`, which the user was adding, could not be saved, so it stays what it was on 3.2.
    func remember(_ contact: String, of publicKey: String) {
        do {
            try changeAdded(contact, of: publicKey) { saved, contact, identity in
                saved.removeLegacyAdded([contact], of: identity)
            }
        } catch {
            Logger.warn("Whom the user couldn't add is not saved: \(PaykitWalletService.describe(error))", context: Self.context)
        }
    }

    private func changeAdded(_ contact: String, of publicKey: String, _ change: (inout PaykitWalletBackup, String, Data) -> Void) throws {
        guard let contact = PubkyPublicKeyFormat.normalized(contact) else { return }
        let identity = try PaykitWalletContacts.peer(publicKey)
        do {
            try saved.update { change(&$0, contact, identity) }
        } catch is Swift.DecodingError {
            // Damaged, so no run gets to block anyone either.
            Logger.warn("Whom the user adds is not saved, as what is saved can't be read", context: Self.context)
        }
    }

    /// Takes over what is still missing for `publicKey`. Returns whether everyone the user deleted on 3.2 is blocked and the
    /// contacts' names are saved, so that others may save contacts too: false while the wallet is closed, a failed run waits,
    /// the homeserver doesn't answer, or it has no state and the wallet backup can't be read, until the wait for them is over.
    /// Whatever a run cut short did stays, and the next one goes on from there.
    func run(
        for publicKey: String, contactsSaved: () async -> Void = {}, isStillCurrent: @escaping @MainActor @Sendable () -> Bool
    ) async throws -> Bool {
        guard let publicKey = PubkyPublicKeyFormat.normalized(publicKey) else { throw PubkyServiceError.identityChanged }
        if finished.contains(publicKey) {
            return true
        }
        let identity = try PaykitWalletContacts.peer(publicKey)
        let isCurrent: @MainActor @Sendable () -> Bool = { [openIdentity] in
            isStillCurrent() && PubkyPublicKeyFormat.matches(publicKey, openIdentity())
        }
        if try saved.current().isLegacyImportDone(of: identity) {
            guard isCurrent() else { return true }
            try await findReceiptedPayments(of: identity, check: { try Self.check(isCurrent) })
            finished.insert(publicKey)
            return true
        }
        guard isCurrent() else { return false }
        guard retryAt[publicKey].map({ $0 <= currentDate() }) ?? true else { return blocksIn.contains(publicKey) }
        do {
            if try await takeOver(publicKey, identity: identity, contactsSaved: contactsSaved, isCurrent: isCurrent) {
                finished.insert(publicKey)
            } else {
                retryAt[publicKey] = currentDate().addingTimeInterval(Self.retryDelay)
            }
            if !blocksIn.contains(publicKey) {
                noteFailure(.unreached, for: publicKey)
            }
            return blocksIn.contains(publicKey)
        } catch {
            if isCurrent(), !Task.isCancelled {
                if !blocksIn.contains(publicKey) {
                    try? saved.update { $0.setLegacyImportWaiting(since: currentDate(), of: identity) }
                }
                retryAt[publicKey] = currentDate().addingTimeInterval(Self.retryDelay)
                noteFailure(error is Unreadable ? .over : .unreached, for: publicKey)
            }
            throw error
        }
    }

    private static func check(_ isCurrent: @MainActor () -> Bool) throws {
        try Task.checkCancellation()
        guard isCurrent() else { throw PubkyServiceError.identityChanged }
    }

    /// Returns whether another try in this start can't bring more.
    private func takeOver(
        _ publicKey: String, identity: Data, contactsSaved: () async -> Void, isCurrent: @escaping @MainActor @Sendable () -> Bool
    ) async throws -> Bool {
        func check() throws {
            try Self.check(isCurrent)
        }
        let backup = await walletBackup()
        try check()
        let paymentState = backup?.paykitPaymentState ?? [:]
        let usdtPayments = Self.usdtContacts(in: paymentState, of: publicKey)
        usdtContacts.restore([identity.hex: usdtPayments])
        let isOver = try isWaitOver(for: identity, in: saved.current())
        let old: Old
        do {
            old = try await read(publicKey, identity: identity, backup: backup, isOver: isOver)
        } catch {
            try check()
            throw backup != nil && Self.isFinal(error) ? Unreadable(reason: error) : error
        }
        try check()
        let receipts = Self.sentReceipts(old.receipts, in: paymentState, of: publicKey)
        if old.isNew {
            try saved.update {
                try $0.setLegacyState(old.state, of: identity)
                $0.addLegacyReceipts(receipts, of: identity)
            }
        }
        let isMissing = old.isOutdated || backup == nil
        if isMissing, !isOver {
            try saved.update { $0.setLegacyImportWaiting(since: currentDate(), of: identity) }
        }

        // Blocks first, so no import saves someone the user deleted on 3.2.
        var toBlock: [String] = []
        if !old.isOutdated {
            let blocked = try await host.savedAndBlocked().blocked
            toBlock = old.state.blocked.filter { $0 != publicKey && !blocked.contains($0) }
            for person in toBlock {
                try check()
                let isTakenOver: @Sendable () throws -> Bool = { [saved] in
                    try saved.current().legacyContactNames(of: identity)[person] != nil
                }
                try await host.blockContact(publicKey: person, evenIfSaved: isTakenOver, isStillCurrent: isCurrent)
            }
            try check()
        }

        try await readDeletions()
        let here = try await host.savedAndBlocked()
        try check()
        let taken = try saved.current().legacyContactNames(of: identity)
        let names = old.state.contacts.filter { $0.key != publicKey }
        let new = names.keys.filter { !here.saved.contains($0) && !here.blocked.contains($0) && !deleted.contains($0, of: publicKey) }.sorted()
        // Without those the user added here: a later run could take them for contacts of 3.2 and block them.
        try saved.update {
            $0.addLegacyContacts(names.filter { new.contains($0.key) || taken[$0.key] != nil }, except: here.blocked, of: identity)
            $0.addLegacyPayments(old.state.payments.compactMap { LegacyPaykitPayment(id: $0.key, json: $0.value) }, of: identity)
        }
        NotificationCenter.default.post(name: PaykitWalletRequests.changedNotification, object: nil)
        if !old.isOutdated {
            blocksIn.insert(publicKey)
        } else if old.lacksKey {
            noteFailure(.over, for: publicKey)
        }
        if new.isEmpty, !toBlock.isEmpty {
            await contactsSaved()
        }
        var failure: Error?
        for start in stride(from: 0, to: new.count, by: Self.reloadsEvery) {
            try check()
            let some = Array(new[start ..< min(start + Self.reloadsEvery, new.count)])
            let failures = await host.saveContactsUnlessBlocked(
                publicKeys: some, isDeleted: { [deleted] in deleted.contains($0, of: publicKey) }, isStillCurrent: isCurrent
            )
            // Those saved show, also beside one that failed.
            await contactsSaved()
            failure = failure ?? some.lazy.compactMap { failures[$0] }.first
            // Any of them, as one that ends it can come after another's own failure.
            if failures.values.contains(where: ContactsManager.endsImport) {
                break
            }
        }
        // Not all are in, so a later try goes on with those who aren't.
        if let failure {
            throw failure
        }
        try check()

        try await findReceiptedPayments(of: identity, sent: receipts, transfers: Array(usdtPayments.keys), check: check)

        let hadPlans = Self.hadAllowance(in: paymentState, of: publicKey)
            || Self.hasAcceptedSubscription(in: paymentState, of: publicKey) || old.state.hadSubscription
        if try hadPlans && !saved.current().isLegacyNoticeShown(of: identity) {
            dueNotice = (publicKey, identity, old.isAll)
        } else if old.isAll {
            try saved.update { $0.setLegacyImportDone(of: identity) }
        }
        Logger.info("Took over what Paykit v0.1 left, all: \(old.isAll)", context: Self.context)
        return isOver || !isMissing
    }

    /// Shows that a receipt was sent at the payments `identity` sent one for on 3.2: those in the activity and the USDT
    /// `transfers`. After a restore the activity can still be empty, so each start looks for the rest, `sent` and those left,
    /// until `waitLimit` after the first look. This needs nothing else of 3.2, and no import waits for it.
    private func findReceiptedPayments(
        of identity: Data, sent: [String: String] = [:], transfers: [String] = [], check: () throws -> Void
    ) async throws {
        let record = try saved.current()
        let receipts = record.legacyReceipts(of: identity).merging(sent) { $1 }
        guard !receipts.isEmpty else { return }
        var received = Set(transfers)
        do {
            try await received.formUnion(source.receivedPayments())
        } catch {
            Logger.warn("The payments with a receipt of 3.2 not read: \(PaykitWalletService.describe(error))", context: Self.context)
        }
        let payments = await Task.detached { [received] in LegacyPaykitPayment.payments(in: received, with: receipts) }.value
        try check()
        sentReceipts.restore(Array(payments.values))
        let now = currentDate()
        let isOver = record.legacyReceiptsSince(of: identity).map { now.timeIntervalSince($0) >= Self.waitLimit } ?? false
        try saved.update {
            $0.addLegacyReceipts(sent, of: identity)
            $0.endLookForLegacyReceipts(without: Set(isOver ? receipts.keys : payments.keys), at: now, of: identity)
        }
    }

    /// Whether `publicKey` had granted or received an allowance that hadn't ended. 3.2 kept those the user proposed in groups and
    /// named one accepted at a payee's request only in its payments, and one received only among the proposals it had answered or
    /// shown. It kept the latter and the ended ones as `<contact>/<allowance ID>`.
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
                || strings(allowances.object?["presentedProposalIds"]).contains { !ended.contains($0) }
        }
    }

    /// Whether `publicKey` had accepted a subscription, which no payment tells of before the first one. 3.2 also kept the acceptance
    /// after a cancellation: better one notice too many than a subscription that ends unnoticed.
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
            Logger.warn("Paykit v0.1 fields of the wallet backup not read: \(PaykitWalletService.describe(error))", context: Self.context)
            return nil
        }
    }

    /// The homeserver's state, else the one it had when it was last read, else the older copy in the wallet backup. That isn't
    /// all there is while either couldn't be read, or when 3.2 was used but its state is missing. Once the wait `isOver`, what
    /// can't be read counts as nothing.
    private func read(_ publicKey: String, identity: Data, backup: LegacyPaykitWalletBackup?, isOver: Bool) async throws -> Old {
        let generation = try source.keyGeneration(publicKey)
        let lastRead = try saved.current().legacyState(of: identity)
        let state: LegacyPaykitBackup?
        do {
            state = try await source.fetchState(publicKey, generation ?? 1)
        } catch {
            guard !Task.isCancelled else { throw error }
            if let lastRead {
                return Old(state: lastRead)
            }
            if isOver {
                return await (try? copy(in: backup, of: publicKey)) ?? Old()
            }
            // Whether a later try can read it is up to the homeserver then, not to a damaged copy.
            guard var copy = try? await copy(in: backup, of: publicKey) else { throw error }
            copy.isOutdated = !Self.isUnreadable(error)
            copy.lacksKey = error is KeyNotHeld
            return copy
        }
        if let state {
            var read = try legacyState(in: state)
            // A notice that was due stays due, however long it waited.
            read.hadSubscription = read.hadSubscription || lastRead?.hadSubscription == true
            return Old(state: read, receipts: state.receipts, isNew: true, isAll: backup != nil)
        }
        if let lastRead {
            return Old(state: lastRead)
        }
        do {
            if let copy = try await copy(in: backup, of: publicKey) {
                return copy
            }
        } catch {
            guard isOver, !Task.isCancelled else { throw error }
            return Old()
        }
        return Old(isOutdated: backup == nil && !isOver, isAll: backup != nil && generation == nil)
    }

    /// The homeserver answered with a state no later try reads.
    private static func isUnreadable(_ error: Error) -> Bool {
        switch error as? LegacyPaykitBackupError {
        case .InvalidBackup, .IdentityMismatch, .UnsupportedVersion: true
        case .StateUnavailable, nil: false
        }
    }

    /// A later try ends with `error` too.
    private static func isFinal(_ error: Error) -> Bool {
        error is KeyNotHeld || error is Swift.DecodingError || isUnreadable(error)
    }

    /// Nil when the wallet backup has no copy, or another identity's.
    private func copy(in backup: LegacyPaykitWalletBackup?, of publicKey: String) async throws -> Old? {
        struct Fields: Decodable {
            let sdkState: String?
        }
        guard let fields = backup?.paykitSdkBackupState,
              let state = try JSONDecoder().decode(Fields.self, from: Data(fields.utf8)).sdkState
        else { return nil }
        do {
            let copy = try await source.readCopy(state, publicKey)
            return try Old(state: legacyState(in: copy), receipts: copy.receipts)
        } catch LegacyPaykitBackupError.IdentityMismatch {
            return nil
        }
    }

    private func legacyState(in old: LegacyPaykitBackup) throws -> LegacyPaykitImportState {
        try LegacyPaykitImportState(
            contacts: Dictionary(old.contacts.map { try (Self.contactKey($0.publicKey), Self.name(of: $0)) }) { first, _ in first },
            blocked: old.blockedPublicKeys.map(Self.contactKey),
            payments: Dictionary(LegacyPaykitPayment.payments(in: old).map { ($0.id, $0.json) }) { first, _ in first },
            hadSubscription: Self.hadSubscription(in: old, at: currentDate())
        )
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

    /// Those of `receipts` that `publicKey` sent on 3.2, each with its `LegacyPaykitPayment.occasionKey` by its ID.
    private static func sentReceipts(
        _ receipts: [LegacyPaykitReceipt], in state: [String: JSONValue], of publicKey: String
    ) -> [String: String] {
        let sent = sentReceiptIds(in: state, of: publicKey)
        return Dictionary(receipts.filter { $0.preparedLocally && sent.contains($0.receiptId) }.map {
            ($0.receiptId, LegacyPaykitPayment.occasionKey(of: $0))
        }) { first, _ in first }
    }

    /// The receipts 3.2 saw sent for `publicKey`.
    private static func sentReceiptIds(in state: [String: JSONValue], of publicKey: String) -> Set<String> {
        let sent = (state["sentReceipts"]?.object ?? [:]).filter { PubkyPublicKeyFormat.matches(publicKey, $0.key) }
        return Set(sent.values.flatMap { $0.array ?? [] }.compactMap(\.string))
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
                + contacts("receipts", transfer: "transferId") { $0["requestId"]?.object?["counterparty"]?.string }.map { ($0.lowercased(), $1) },
            uniquingKeysWith: { first, _ in first }
        )
    }
}
