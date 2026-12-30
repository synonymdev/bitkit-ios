import BitkitCore
import Foundation
import LDKNode
import os
import Paykit
import UIKit

/// The `NativeWallet` calls the contact lists make, so they can run against a fake.
protocol PaykitListsWallet: PaykitContactsWallet {
    func identity() async throws -> Data
    func appId() async throws -> Data
    func publishListTo(recipient: Data, endpoints: [PrivateListEndpoint]) async throws
    /// `publishListTo` and `withdrawListFrom` of many in one call, answering for each in the order given.
    func queueLists(calls: [ListCall]) async throws -> [ListAnswer]
    /// From the wallet's own copy of the contacts, so another device's change shows once a read of the feed brought it.
    func keptPeer(peer: Data) async throws -> KeptPeer
    /// From the wallet's own copy, as Paykit knows it after a read of the feed. `used` is what the contact says and doesn't
    /// show that money arrived.
    func listsWaitingForEndpoints() async throws -> [ListWaitingForEndpoints]
    /// Sends what waits, as the calls above only queue it.
    func flush() async throws
    func paused() async throws -> WalletPause?
}

extension NativeWallet: PaykitListsWallet {}

/// The list each contact holds now, and the invoices of every list they got. On this device only: a restored wallet gives
/// every contact a new list, and who got which address is in its backup.
struct PaykitContactListRecords: Codable, Equatable {
    struct Invoice: Codable, Equatable {
        let bolt11: String
        let paymentHash: String
        let expiresAt: UInt64
        /// Made on the channel-free rail.
        let isRail: Bool
        /// The short channel ids its route hints name.
        let hintChannels: [UInt64]
        /// `Rails.ready` when it was made; nil when that wasn't kept.
        var readyRails: Set<String>?
    }

    struct List: Codable, Equatable {
        let address: String
        var invoice: Invoice?
        let usdtAddress: String?
        var madeAt: UInt64
        /// A completed wallet backup holds whose address this is.
        var isBackedUp = false
        /// Paykit kept it at a try that failed, so its invoice can't change any more.
        var isHeld = false
        /// Paykit took it, so it is out or goes out by itself.
        var isSent = false

        /// The address and the invoice are this contact's alone and can be paid once; the USDT address is everybody's.
        var endpoints: [PrivateListEndpoint] {
            var endpoints: [PrivateListEndpoint] = []
            if let invoice {
                endpoints.append(PrivateListEndpoint(identifier: PaykitBitcoin.lightningBolt11, payload: invoice.bolt11, singleUse: true))
            }
            if let identifier = PaykitBitcoin.onchainIdentifier(address: address) {
                endpoints.append(PrivateListEndpoint(identifier: identifier, payload: address, singleUse: true))
            }
            if let usdtAddress {
                endpoints.append(PrivateListEndpoint(identifier: PaykitUsdt.identifier, payload: usdtAddress, singleUse: false))
            }
            return endpoints
        }
    }

    static let keptPaymentHashes = 100

    var identity: String?
    /// Whose lists these are: another app of the identity gave its contacts none.
    var appId: Data?
    var lists: [String: List] = [:]
    /// Removed contacts whose list Paykit still has to take back, until one saved again got the next.
    var withdrawing: Set<String> = []
    /// By contact, the newest last. A list that was replaced or withdrawn can still be paid until its invoice expires.
    var paymentHashes: [String: [String]] = [:]
    /// Contacts who ever sent this app a list, also after they were removed.
    var senders: Set<String>?
    /// Contacts this app gave a list, or tried to, and hasn't taken it back from.
    var given: Set<String>?

    /// Starts anew for another identity, and without the lists of an app of it that was removed since.
    mutating func begin(for identity: String, appId: Data) {
        if self.identity != identity {
            self = PaykitContactListRecords(identity: identity)
        }
        if self.appId != appId {
            (self.appId, lists, withdrawing, senders, given) = (appId, [:], [], nil, nil)
        }
    }

    /// Drops the contact's list, which Paykit then has to take back.
    mutating func endList(of contact: String) {
        lists[contact] = nil
        given?.remove(contact)
        withdrawing.insert(contact)
    }

    mutating func give(_ list: List, to contact: String) {
        lists[contact] = list
        if let hash = list.invoice?.paymentHash {
            paymentHashes[contact] = (paymentHashes[contact, default: []] + [hash]).suffix(Self.keptPaymentHashes)
        }
    }

    /// Whether a contact may still hold a list that this app of `identity` gave them, which it takes back when it leaves this
    /// device. Older records don't name their app.
    func hasListsToWithdraw(of identity: String, appId: Data) -> Bool {
        PubkyPublicKeyFormat.matches(self.identity, identity) && (self.appId ?? appId) == appId
            && !(lists.isEmpty && withdrawing.isEmpty && given?.isEmpty != false)
    }
}

/// Keeps the records beside the Paykit store, which is deleted as a whole.
final class PaykitContactListFile: @unchecked Sendable {
    static let live = PaykitContactListFile(url: Env.paykitStorage.appendingPathComponent("contact-lists.json"))

    private let url: URL
    private let lock = NSLock()
    private var kept: PaykitContactListRecords?

    init(url: URL) {
        self.url = url
    }

    /// Records that can't be decoded count as none, so every contact gets a new list with a new address.
    func load() throws -> PaykitContactListRecords {
        try lock.withLock { try stored() }
    }

    func update(_ change: (inout PaykitContactListRecords) -> Void) throws {
        try lock.withLock {
            let stored = try stored()
            var records = stored
            change(&records)
            guard records != stored else { return }
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(records).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            kept = records
        }
    }

    /// The Paykit store was deleted, and the file with it.
    func removed() {
        lock.withLock { kept = nil }
    }

    private func stored() throws -> PaykitContactListRecords {
        if let kept {
            return kept
        }
        var records = PaykitContactListRecords()
        if FileManager.default.fileExists(atPath: url.path) {
            let data = try Data(contentsOf: url)
            records = (try? JSONDecoder().decode(PaykitContactListRecords.self, from: data)) ?? records
        }
        kept = records
        return records
    }
}

/// Every contact always holds one unused payment list of this wallet: an address and an invoice made only for them, each
/// to be paid once. A list is never changed in part: once either is paid, or the list can't be used any more, the contact
/// gets a new one with a new address and a new invoice.
actor PaykitContactLists {
    static let shared = PaykitContactLists()

    /// As long as Paykit keeps a list, which it asks to replace once half of that is over.
    static let invoiceExpirySecs: UInt32 = 30 * 24 * 60 * 60
    /// How long a list that didn't arrive stays before a new one uses up another address. It may never arrive, as when the
    /// contact doesn't add this user back, and a contact who wants to pay asks for one.
    static let undeliveredPauseSecs: UInt64 = 24 * 60 * 60
    /// How long a list still to be sent keeps its invoice. Paykit counts a list's 30 days from when it takes it. A new one at
    /// each try would push the invoices of the lists sent before out of the last `keptPaymentHashes`.
    static let unsentInvoiceMaxAgeSecs: UInt64 = 24 * 60 * 60
    /// How long an address the server showed no money on isn't asked about again.
    static let balanceMaxAgeSecs: UInt64 = 24 * 60 * 60
    /// How long after a sync the server counts as reachable. The node syncs every ten seconds.
    static let syncMaxAgeSecs: UInt64 = 60
    /// How long an invoice stays on Spark or the channels when only the channels' inbound moved past the limit.
    static let railPauseSecs: UInt64 = 24 * 60 * 60
    /// How long the contacts as last read are used, which another app of the identity may have changed since.
    static let contactsReadPauseSecs: UInt64 = 15 * 60

    struct Rails: Equatable {
        enum Lightning {
            case ready, connecting, unavailable
        }

        var lightning = Lightning.unavailable
        /// An emergency exit takes Spark off Lightning, so nothing on it can be paid any more.
        var isSparkLeaving = false
        /// The short channel ids and inbound aliases of the open channels; nil while the node hasn't read them.
        var openChannels: Set<UInt64>?
        /// Whether an invoice made for a contact now goes to Spark; nil while that can't be told.
        var goesToSpark: Bool?
        /// The ready channels, and Spark if it is ready.
        var ready: Set<String> = []

        func canPay(_ invoice: PaykitContactListRecords.Invoice) -> Bool {
            if invoice.isRail {
                return !isSparkLeaving
            }
            return openChannels.map { !$0.isDisjoint(with: invoice.hintChannels) } ?? true
        }

        /// Whether the invoice is on Spark and would now go to the channels, or the other way round. At once when one of them
        /// became ready since, else once a day, as the channels' inbound can move around the limit all the time. One of the
        /// channels also when another channel became ready since, as it names no way in through that one.
        func moved(_ invoice: PaykitContactListRecords.Invoice, madeAt: UInt64, now: UInt64) -> Bool {
            guard let goesToSpark else { return false }
            let newlyReady = ready.subtracting(invoice.readyRails ?? [])
            guard goesToSpark == invoice.isRail else {
                return !newlyReady.isEmpty || madeAt + PaykitContactLists.railPauseSecs <= now
            }
            return !invoice.isRail && invoice.readyRails != nil && newlyReady.contains { $0 != "spark" }
        }
    }

    struct Sources: Sendable {
        /// Names the open wallet's identity and app from before its first read of the feed.
        var enrollment: @Sendable () throws -> PaykitEnrollmentState?
        /// Whether the wallet can give out addresses now: its node runs and synced since it started, with the app open.
        var isReady: @Sendable () async -> Bool
        var rails: @Sendable () async -> Rails
        /// Nil when the invoice names no way to reach this wallet; throws when none could be made.
        var newInvoice: @Sendable () async throws -> PaykitContactListRecords.Invoice?
        var newAddress: @Sendable (_ contact: String, _ isCurrent: @escaping @Sendable () -> Bool) async throws -> String
        /// Nil with USDT off; throws while its wallet isn't ready.
        var usdtAddress: @Sendable () async throws -> String?
        var usedAddresses: @Sendable (_ among: Set<String>) async throws -> Set<String>
        /// Whether the server shows money on the address now, for one request. Throws when it can't be asked. The node also says
        /// no when the server doesn't answer.
        var isFunded: @Sendable (_ address: String) async throws -> Bool
        /// When the node last reached the server for a sync. Nil if it never did.
        var lastSync: @Sendable () async -> UInt64?
        /// What the node, or the channel-free rail, received over Lightning. Nil while it can't tell.
        var receivedPaymentHashes: @Sendable (_ onRail: Bool) async -> Set<String>?
        var isWatched: @Sendable (_ address: String) -> Bool
        /// Whether no other phone on this wallet may have given out the address `contact` got here.
        var isTheirsAlone: @Sendable (_ address: String, _ contact: String, _ isBackedUp: Bool) async -> Bool
        /// Asked right before a list goes out, with the same answer; from then on the address stays theirs.
        var startSending: @Sendable (_ sendings: [(address: String, contact: String, isBackedUp: Bool)]) async -> [Bool]
        /// True when a backup was completed, false while the server can't be reached.
        var backUp: @Sendable () async -> Bool
        /// Whether the last read of the wallet's feed went to its end, so Paykit knows what other devices changed by then.
        var wasReadToEnd: @Sendable (_ wallet: PaykitListsWallet) -> Bool
        /// Has the lists and withdrawals that Paykit queued sent.
        var sendQueued: @Sendable () -> Void
        var now: @Sendable () -> UInt64
        /// Grows with each transaction the wallet stores.
        var storedTransactions: @Sendable () -> Int = { PaidOutputsRead.storedCount }
        /// How long one invoice is waited for.
        var invoiceLimit: Duration = .seconds(10)
        /// The channel-free rail's invoices each take a request to its server, so a few are asked for at once. The node makes
        /// its own one after the other on the queue its payments wait in, so those are asked for one at a time.
        var invoicesAtOnce = 4
    }

    private enum Reason: Equatable, CustomStringConvertible {
        case noList, addressPaid, invoicePaid, invoiceExpired, invoiceUnpayable, lightningReady, railChanged, addressUnwatched, usdtChanged
        case waiting(ListWaitReason)

        /// The list can still be paid, so it is only replaced by one with a new invoice.
        var isStillPayable: Bool {
            self == .lightningReady || self == .railChanged
        }

        var description: String {
            switch self {
            case .noList: "no_list"
            case .addressPaid: "address_paid"
            case .invoicePaid: "invoice_paid"
            case .invoiceExpired: "invoice_expired"
            case .invoiceUnpayable: "invoice_unpayable"
            case .lightningReady: "lightning_ready"
            case .railChanged: "rail_changed"
            case .addressUnwatched: "address_unwatched"
            case .usdtChanged: "usdt_changed"
            case .waiting(.notDelivered): "waiting_not_delivered"
            case let .waiting(reason): "waiting_\(reason)"
            }
        }
    }

    /// Twice as long after each failure, so a contact who can't be reached isn't tried at every read of the feed.
    private struct Retry {
        private static let longest: UInt64 = 60 * 60
        private(set) var pause: UInt64 = 60
        private(set) var at: UInt64

        init(after previous: Retry?, now: UInt64) {
            pause = previous.map { min($0.pause * 2, Self.longest) } ?? pause
            at = now + pause
        }
    }

    private static let context = "PaykitContactLists"

    private let sources: Sources
    private nonisolated let file: PaykitContactListFile
    /// Set by a node that synced since it started, for `Sources.isReady`.
    nonisolated let isNodeSynced = OSAllocatedUnfairLock(initialState: false)
    /// The open wallet once it read its whole feed; nil before and after.
    private var wallet: PaykitListsWallet?
    private var pass: Task<Void, Never>?
    /// Ends the running pass: checked after each of its waits, before it gives out or keeps anything.
    private var attempt = PaykitOpenAttempt()
    private var isPassOwed = false
    /// The runs under way that save many contacts.
    private var holds: Set<UUID> = []
    /// The wallet of a profile being deleted, which gets no list again.
    private weak var deletedWallet: AnyObject?
    /// How often the wallet closed or all its lists were taken back, by other than a deletion.
    private(set) var closings = 0
    /// What a deletion's send left of the time it is waited for, which only the deletion's own sign-out takes over, also
    /// with a wallet opened again since.
    private var deletionSendLeft: Duration?
    /// The queueing of the last deletion, which can still run after nobody waits for it.
    private var queueing: Task<Withdrawals, Never>?
    /// No pass starts while a call the user waits for has the wallet.
    private var isMakingRoom = false
    /// Several of Paykit's requests in each, as it takes so many at once.
    static let withdrawalsPerCall = 8
    static let listsPerCall = 8
    /// Contacts just added get their lists in groups, each sent before the next is made, so the first can pay soon. The first
    /// group is small; the later ones are larger, as each costs a backup of the wallet.
    static let firstGroupOfAdded = 8
    static let laterGroupsOfAdded = 24
    /// Paykit queued a list or a withdrawal since the last time they were sent.
    private var hasQueued = false
    /// Who can get a list, as last read; nil when a contact changed here since.
    private var contacts: (keys: [String], readAt: UInt64)?
    /// Moves on when a contact is saved or removed here, so a read that began before counts for nothing.
    private(set) var contactChanges = 0
    /// Contacts being saved here, by whether the save ended, until a pass sent their list. It needn't read the contacts for that.
    private var added: [String: Bool] = [:]
    /// Those of them the user added one at a time, who go in the next group.
    private var addedByHand: Set<String> = []
    /// Those this pass found removed or blocked on another device, and those of `added` it can't tell of. Neither get a list in it.
    private var leftOut: Set<String> = []
    private var unclear: Set<String> = []
    /// Whether contacts just added still wait for their first list.
    private var isAdding: Bool {
        !added.keys.allSatisfy(unclear.contains)
    }

    /// Making a list failed in this run of the pass, so it makes no more: the next contact's would fail the same way.
    private var hasFailedToMake = false
    /// Contacts being removed from this wallet, until the first pass after that reads the contacts anew.
    private var removed: Set<String> = []
    /// Those of them whose removal ended. A pass under way may still go by contacts read before it.
    private var endedRemovals: Set<String> = []
    /// Contacts whose removal failed here but may still arrive, each with `contactChanges` from then: Paykit kept it, or only
    /// its answer was lost. Until a complete read of the feed that began after that, which sends what was kept, the server may
    /// still have them.
    private var unsettledRemovals: [String: Int] = [:]
    /// The contacts whose list is in the call to Paykit under way, and those of them removed meanwhile.
    private var listsInCall: Set<String> = []
    private var removedInCall: Set<String> = []
    private var retries: [String: Retry] = [:]
    /// What the server last said about the addresses of the current lists. Kept while the wallet is closed, as it is whenever
    /// the app is in the background.
    private var balanceChecks: [String: (isFunded: Bool, at: UInt64)] = [:]
    /// The count of stored transactions as the addresses of the lists were last checked.
    private var storedWhenChecked = 0
    /// The last invoice named no way to reach this wallet, so none is made until its rails change.
    private var isUnreachable = false
    /// Moves on when they do, so an answer from before counts for nothing.
    private var railsChanges = 0

    init(sources: Sources = .live, file: PaykitContactListFile = .live) {
        self.sources = sources
        self.file = file
    }

    // MARK: - Events

    /// After each read to the end of the feed that left nothing Paykit kept unsent, also while keys of others are awaited. `changes`
    /// is `contactChanges` from before it. Doesn't wait for the lists, so the feed goes on.
    func afterReceive(_ wallet: PaykitListsWallet, asOf changes: Int? = nil) {
        // The feed of a closing wallet is cancelled before its lists are withdrawn.
        guard !Task.isCancelled else { return }
        self.wallet = wallet
        let unsettled = unsettledRemovals.filter { $0.value > changes ?? contactChanges }
        if unsettled.count < unsettledRemovals.count {
            unsettledRemovals = unsettled
            // Those read before can still have a contact whose removal came with this read.
            contactsChanged()
        }
        startPass()
    }

    /// This wallet's payments changed.
    func paymentsChanged() async {
        // Taken first: once the payments are read, another one may be open, which asks about its lists itself.
        guard let wallet, let lists = try? file.load().lists, !lists.isEmpty else { return }
        let known = await paidLists(lists)
        guard known.paid.isEmpty else { return startPass() }
        if await !fundedAddresses(among: Set(lists.values.map(\.address)), wallet).isEmpty {
            startPass()
        }
    }

    /// A channel or Spark became ready or went away.
    func railsChanged() {
        isUnreachable = false
        railsChanges += 1
        startPass()
    }

    /// The node synced for the first time since it started, or stopped.
    nonisolated func nodeSynced(_ isSynced: Bool) {
        let wasSynced = isNodeSynced.withLock { state in
            defer { state = isSynced }
            return state
        }
        if isSynced, !wasSynced {
            Task { await startPass() }
        }
    }

    /// A contact is being saved in `wallet`: their list is made and backed up beside the save, and goes out once that ended.
    /// One saved `byHand`, not with many others, goes ahead of them.
    func contactSaving(_ publicKey: String, in wallet: PaykitContactsWallet, byHand: Bool = false) {
        guard isOpen(wallet) else { return }
        added[Self.key(publicKey)] = false
        leftOut.remove(Self.key(publicKey))
        unclear.remove(Self.key(publicKey))
        if byHand {
            addedByHand.insert(Self.key(publicKey))
        }
        startPass()
    }

    /// A list made for them stays for the next save. They may be a contact all the same, when only the answer was lost.
    func contactNotSaved(_ publicKey: String) {
        added[Self.key(publicKey)] = nil
        contactsChanged()
        startPass()
    }

    func contactSaved(_ publicKey: String, in wallet: PaykitContactsWallet) {
        if isOpen(wallet) {
            added[Self.key(publicKey)] = true
            leftOut.remove(Self.key(publicKey))
            unclear.remove(Self.key(publicKey))
        }
        removed.remove(Self.key(publicKey))
        unsettledRemovals[Self.key(publicKey)] = nil
        retries[Self.key(publicKey)] = nil
        contactsChanged()
        startPass()
    }

    /// They may still be a contact, which only a new read of the contacts tells, and get a new list then. A pass under way goes
    /// by an earlier one, so they stay removed until the next. When the removal may still arrive they get none before that is
    /// settled: Paykit sends what it kept right before a list, which would let them write to this identity again.
    func removalFailed(_ publicKey: String, with error: Error, amongMany: Bool = false) {
        retries[Self.key(publicKey)] = nil
        removalEnded(publicKey)
        if amongMany ? PaykitWalletService.mayTakeEffectAmongMany(error) : PaykitWalletService.mayTakeEffect(error) {
            unsettledRemovals[Self.key(publicKey)] = contactChanges
        }
        startPass()
    }

    /// The contacts another part of the app just read from `wallet`, so the next pass needn't. `changes` is `contactChanges`
    /// from before that read.
    func contactsRead(_ entries: [PaykitContactEntry], of wallet: PaykitContactsWallet, asOf changes: Int) {
        guard isOpen(wallet), changes == contactChanges else { return }
        contacts = (entries.map { Self.key($0.publicKey) }, sources.now())
    }

    /// Runs `body` unless a contact changed here since `contactChanges` was `changes`. None can change meanwhile.
    func ifUnchanged(since changes: Int, _ body: @Sendable () -> Void) {
        guard changes == contactChanges else { return }
        body()
    }

    private func contactsChanged() {
        contacts = nil
        contactChanges += 1
    }

    /// Takes the contact's list back before they are removed. Payments to it still show as theirs.
    func contactRemoved(_ publicKey: String, wallet: PaykitContactsWallet) async {
        let contact = Self.key(publicKey)
        removed.insert(contact)
        endedRemovals.remove(contact)
        added[contact] = nil
        contactsChanged()
        retries[contact] = nil
        // A deletion took every list back before it removes the contacts.
        guard wallet as AnyObject !== deletedWallet else { return }
        // Before the withdrawal, so a removal cut short leaves a contact without a list, who gets a new one.
        try? file.update {
            $0.endList(of: contact)
        }
        // Their list may go out after this withdrawal, and is taken back again once that call ended. Still noted as given in
        // case the app stops before, so a later pass takes it back.
        if listsInCall.contains(contact) {
            removedInCall.insert(contact)
            try? file.update { $0.given = ($0.given ?? []).union([contact]) }
        }
        await withdrawList(of: contact, wallet)
        sendQueued()
    }

    /// From here on another app of the identity may have added them again, which only a new read of the contacts tells.
    func removalEnded(_ publicKey: String) {
        endedRemovals.insert(Self.key(publicKey))
        contactsChanged()
    }

    /// Nothing is given out until a wallet read its feed again. The contacts keep their lists.
    func walletClosed() {
        forgetDeletion()
        stopLists()
    }

    /// A deletion that begins or fails leaves no sign-out the time of an earlier one.
    func forgetSendTime() {
        deletionSendLeft = nil
    }

    /// The wallet closes, or signs out or is wiped: a deletion that fails from here on gives no list again.
    func forgetDeletion() {
        deletedWallet = nil
        closings += 1
    }

    private func stopLists() {
        attempt.end()
        isMakingRoom = false
        wallet = nil
        isPassOwed = false
        added = [:]
        addedByHand = []
        leftOut = []
        unclear = []
        removed = []
        removedInCall = []
        endedRemovals = []
        unsettledRemovals = [:]
        retries = [:]
        holds = []
        isUnreachable = false
        contactsChanged()
    }

    /// While many contacts are saved no list is made or sent, so no pass takes the wallet or uploads a backup between two
    /// saves. The pass after `endSavingMany` gives all of them their lists. Ones the app or the wallet is closed before get
    /// theirs after its next read of the feed.
    func beginSavingMany() -> UUID {
        let hold = UUID()
        holds.insert(hold)
        return hold
    }

    /// `notContacts` don't get a list for having been saved. One of them who is a contact all the same gets it once the
    /// contacts are read. A hold ends once, and not at all after its wallet closed.
    func endSavingMany(_ hold: UUID, leaving notContacts: [String] = []) {
        // What a closed wallet's run leaves out is not about what was added since.
        guard holds.remove(hold) != nil else { return }
        if !notContacts.isEmpty {
            for publicKey in notContacts {
                added[Self.key(publicKey)] = nil
            }
            contactsChanged()
        }
        if holds.isEmpty {
            startPass()
        }
    }

    /// Before a profile is deleted, as what waits in its wallet's store goes with it: takes back every list still out, which
    /// the wallet gets no other after, and has what is queued sent. Answers false, and the contacts get lists again, while
    /// something of the wallet's own that can pass kept a withdrawal from being queued or the send from running, or nothing was
    /// queued for `limit`. The send is waited for `sendLimit`, or for `limit` where none is given. What became of each message
    /// holds up nothing. `seen` is `closings` from before `wallet` was looked up: nothing is done with one that closed since.
    func takeBackForDeletion(
        _ wallet: PaykitListsWallet, within limit: Duration, sendingFor sendLimit: Duration? = nil, unlessClosedSince seen: Int? = nil
    ) async -> Bool {
        if let seen, seen != closings {
            return false
        }
        deletedWallet = wallet as AnyObject
        deletionSendLeft = nil
        // This wallet gets no pass now anyway.
        isMakingRoom = false
        var isDone = await queueForDeletion(wallet, unlessStalledFor: limit)
        if isDone {
            isDone = await sendForDeletion(wallet, for: sendLimit ?? limit)
        }
        if !isDone {
            giveListsAgain(wallet)
        }
        return isDone
    }

    /// Many contacts may take far longer than `limit`, as long as one after the other is done with.
    private func queueForDeletion(_ wallet: PaykitListsWallet, unlessStalledFor limit: Duration) async -> Bool {
        let lastStep = OSAllocatedUnfairLock(initialState: ContinuousClock.now)
        guard !Task.isCancelled else { return false }
        let work = Task<Withdrawals, Never> {
            // Cancelled, or the wallet closed, before it began.
            guard !Task.isCancelled, wallet as AnyObject === deletedWallet else { return .notAllQueued }
            return await queueWithdrawals(wallet, forDeletion: true, finishedStep: { lastStep.withLock { $0 = .now } })
        }
        queueing = work
        defer { work.cancel() }
        var end = lastStep.withLock { $0 } + limit
        while ContinuousClock.now < end, !Task.isCancelled {
            if let withdrawals = await withDeadline(end, { await work.value }) {
                return withdrawals == .allQueued
            }
            end = lastStep.withLock { $0 } + limit
        }
        return false
    }

    /// The send ends once each message was tried. It isn't waited for longer than its own `limit`, so contacts whose servers stay silent
    /// hold up no deletion; a message that didn't arrive by then goes with the store.
    private func sendForDeletion(_ wallet: PaykitListsWallet, for limit: Duration) async -> Bool {
        hasQueued = false
        let start = ContinuousClock.now
        let isHeldUp = await withDeadline(limit) {
            let version = PaykitWalletPause.shared.version
            do {
                try await wallet.flush()
                return false
            } catch {
                PaykitWalletPause.shared.isTold(by: error, at: version)
                Logger.warn("What waits for contacts not sent: \(PaykitWalletService.describe(error))", context: Self.context)
                return PaykitWalletService.canPass(error)
            }
        }
        deletionSendLeft = max(.zero, limit - start.duration(to: .now))
        return isHeldUp != true
    }

    /// After a deletion that didn't happen.
    func giveListsAgain(_ wallet: PaykitListsWallet) {
        isMakingRoom = false
        forgetSendTime()
        guard wallet as AnyObject === deletedWallet else { return }
        deletedWallet = nil
        // Another phone goes on with the wallet meanwhile.
        guard !PaykitWalletPause.shared.stands else { return }
        self.wallet = wallet
        startPass()
    }

    /// Stops the pass under way once its step in hand is through and starts none until `endMakingRoom` or a deletion's
    /// take-back has the wallet, so a call the user waits for isn't behind the lists of many contacts. Those not sent yet go
    /// out with a later pass. Waits no longer than `limit`.
    func makeRoom(within limit: Duration) async {
        isMakingRoom = true
        attempt.end()
        _ = await withDeadline(limit) { await self.passEnded() }
    }

    func endMakingRoom() {
        isMakingRoom = false
        startPass()
    }

    /// Takes every list back before the identity leaves this device; one that doesn't go out can be paid until it expires. The feed
    /// that has them sent ended, so that is done here, with what a payment, a request or a removed contact left to send. `partSent`
    /// runs meanwhile, as some of it can be out long before the rest. With `end` it starts no withdrawal after that, nor once one found no
    /// connection to the wallet's server, and in a wipe, without `sendsRest`, it then asks nothing more. Answers with whether that server
    /// can be asked for more.
    @discardableResult
    func withdrawAll(
        _ wallet: PaykitListsWallet, startsUntil end: ContinuousClock.Instant? = nil, sendsRest: Bool = true,
        endsDeletion: Bool = false, partSent: @escaping @Sendable () async -> Void = {}
    ) async -> Bool {
        // Not at a later sign-out, also where the deletion was cancelled before its own.
        let sendLimit = endsDeletion ? deletionSendLeft : nil
        forgetDeletion()
        let withdrawals = await queueWithdrawals(wallet, startsUntil: end)
        let lostConnection = withdrawals == .noConnection
        guard !(lostConnection && !sendsRest), !Task.isCancelled, !PaykitWalletPause.shared.stands else { return false }
        hasQueued = false
        guard let sendLimit else { return await sendRest(wallet, lostConnection: lostConnection, partSent: partSent) }
        return await withDeadline(sendLimit) {
            await self.sendRest(wallet, lostConnection: lostConnection, partSent: partSent)
        } ?? !lostConnection
    }

    private func sendRest(
        _ wallet: PaykitListsWallet, lostConnection: Bool, partSent: @escaping @Sendable () async -> Void
    ) async -> Bool {
        do {
            try await PaykitSendPasses.sendAll(partSent: partSent) { try await wallet.flush() }
            return !lostConnection
        } catch {
            Logger.warn("What waits for contacts not sent before the wallet closes: \(PaykitWalletService.describe(error))", context: Self.context)
            return !lostConnection && !PaykitWalletService.lacksConnection(error)
        }
    }

    private enum Withdrawals {
        case allQueued
        /// One failed for a reason that can pass, or it stopped before the last.
        case notAllQueued
        /// With `end` it stops at the first that finds no connection to the wallet's server.
        case noConnection
    }

    /// Queues the withdrawal of every list, some in each call, and calls `finishedStep` after each call that has one which is
    /// done with.
    private func queueWithdrawals(
        _ wallet: PaykitListsWallet, startsUntil end: ContinuousClock.Instant? = nil, forDeletion: Bool = false,
        finishedStep: @Sendable () -> Void = {}
    ) async -> Withdrawals {
        stopLists()
        // On a restored phone the file can be empty while the wallet keeps contacts, who can hold a list from before.
        var kept: [String] = []
        if forDeletion {
            do {
                kept = try await keptContacts(of: wallet)
            } catch {
                return .notAllQueued
            }
            // The wallet may have closed meanwhile.
            guard !Task.isCancelled, wallet as AnyObject === deletedWallet else { return .notAllQueued }
            finishedStep()
        }
        let enrollment = try? sources.enrollment()
        let note: (inout PaykitContactListRecords) -> Void = {
            // Those of an app of the identity that was removed since are not for this one to take back.
            if let identity = $0.identity, PubkyPublicKeyFormat.matches(enrollment?.identity, identity),
               let appId = enrollment?.appId, let givenBy = $0.appId, givenBy != appId
            {
                $0.begin(for: identity, appId: appId)
            }
            // Also one whose list was dropped here: they can still hold the one before.
            $0.withdrawing.formUnion($0.lists.keys)
            $0.withdrawing.formUnion($0.given ?? [])
            $0.withdrawing.formUnion(kept)
            $0.lists = [:]
            $0.given = nil
        }
        var contacts: [String] = []
        do {
            try file.update(note)
            contacts = try file.load().withdrawing.sorted()
        } catch {
            Logger.warn("Payment lists not noted to be taken back: \(PaykitWalletService.describe(error))", context: Self.context)
            // A deletion can't tell who holds one. A sign-out takes back what it can.
            guard !forDeletion else { return .notAllQueued }
            contacts = (try? file.load().withdrawing.sorted()) ?? []
        }
        await passEnded()
        var isHeldUp = false
        // In several calls, so a limit takes effect between them.
        let cuts = stride(from: 0, to: contacts.count, by: Self.withdrawalsPerCall).map {
            Array(contacts[$0 ..< min($0 + Self.withdrawalsPerCall, contacts.count)])
        }
        for cut in cuts where !Task.isCancelled && !PaykitWalletPause.shared.stands && (end.map { ContinuousClock.now < $0 } ?? true) {
            let failures = await withdrawLists(of: cut, wallet)
            let heldUp = failures.values.filter(PaykitWalletService.canPass)
            isHeldUp = isHeldUp || !heldUp.isEmpty
            if heldUp.count < cut.count {
                finishedStep()
            }
            if end != nil, failures.values.contains(where: PaykitWalletService.lacksConnection) {
                return .noConnection
            }
            // The deletion fails already, and gives the lists again.
            if forDeletion, isHeldUp {
                break
            }
        }
        guard !Task.isCancelled, !PaykitWalletPause.shared.stands else { return .notAllQueued }
        return isHeldUp ? .notAllQueued : .allQueued
    }

    /// Fails only for a reason that can pass. Another answer stays, also that the contacts are too many to be read at once,
    /// and the lists kept here are all there is to go by.
    private func keptContacts(of wallet: PaykitContactsWallet) async throws -> [String] {
        let version = PaykitWalletPause.shared.version
        do {
            return try await PaykitWalletContacts.allowList(of: wallet).peers.filter(\.kept)
                .compactMap { try? Self.key(PaykitWalletContacts.publicKey($0.pubky)) }
        } catch {
            PaykitWalletPause.shared.isTold(by: error, at: version)
            Logger.warn("Contacts not read: \(PaykitWalletService.describe(error))", context: Self.context)
            var isTooLarge = false
            if case let WalletError.OutcomeUnknown(failure) = error {
                isTooLarge = failure.code() == "transport_answer_too_large"
            }
            guard isTooLarge || !PaykitWalletService.canPass(error) else { throw error }
            return []
        }
    }

    private func sendQueued() {
        guard hasQueued else { return }
        hasQueued = false
        sources.sendQueued()
    }

    /// Another phone took over, and the contacts get their lists from it. When this one carries on again, each of them gets a new
    /// one.
    func takenOver() async {
        walletClosed()
        await passEnded()
        try? file.update { $0.lists = [:] }
    }

    /// Forgets the withdrawal once Paykit kept it and delivers it by itself. Answers with why it has to be tried again.
    @discardableResult
    private func withdrawList(of contact: String, _ wallet: PaykitContactsWallet) async -> Error? {
        let version = PaykitWalletPause.shared.version
        do {
            try await wallet.withdrawListFrom(recipient: PaykitWalletContacts.peer(contact))
        } catch {
            PaykitWalletPause.shared.isTold(by: error, at: version)
            Logger.warn("Private payment list not withdrawn: \(PaykitWalletService.describe(error))", context: Self.context)
            // Kept before, and Paykit can't tell whether the contact got it.
            guard Self.refusalCode(error) == "list_delivery_unknown" else { return error }
        }
        hasQueued = true
        try? file.update { $0.withdrawing.remove(contact) }
        return nil
    }

    /// Tries again to take back the lists of removed contacts, who could pay them until they expire.
    private func repeatWithdrawals(except contacts: [String], _ wallet: PaykitListsWallet, _ attempt: PaykitOpenAttempt) async throws {
        // Not the removed or those being saved meanwhile, nor one tried a moment ago, and none while saves of many are under way.
        guard holds.isEmpty else { return }
        let due = try file.load().withdrawing.subtracting(contacts)
            .filter { added[$0] == nil && !removed.contains($0) && canTry($0) }
            .sorted()
        // Some in each call, as the other withdrawals, so a sign-out or a deletion goes before the next ones.
        for start in stride(from: 0, to: due.count, by: Self.withdrawalsPerCall) where holds.isEmpty {
            let cut = due[start ..< min(start + Self.withdrawalsPerCall, due.count)].filter { added[$0] == nil && !removed.contains($0) }
            let failures = await withdrawLists(of: cut, wallet)
            try attempt.check()
            for contact in cut {
                retries[contact] = failures[contact] == nil ? nil : Retry(after: retries[contact], now: sources.now())
            }
        }
    }

    /// `withdrawList` of many in one call. Answers with why each that has to be tried again failed.
    @discardableResult
    private func withdrawLists(of contacts: [String], _ wallet: PaykitListsWallet) async -> [String: Error] {
        let failures = await queueLists(of: contacts, wallet) { peer, _ in .withdraw(recipient: peer) }
            // Kept before, and Paykit can't tell whether the contact got it.
            .filter { Self.refusalCode($0.value) != "list_delivery_unknown" }
        for failure in failures.values {
            Logger.warn("Private payment list not withdrawn: \(PaykitWalletService.describe(failure))", context: Self.context)
        }
        let kept = contacts.filter { failures[$0] == nil }
        if !kept.isEmpty {
            hasQueued = true
            try? file.update { $0.withdrawing.subtract(kept) }
        }
        return failures
    }

    /// Puts what `call` makes for each contact to Paykit at once, and answers with why each that failed did. One holds up no
    /// other.
    private func queueLists(
        of contacts: [String], _ wallet: PaykitListsWallet, _ call: (_ peer: Data, _ contact: String) -> ListCall
    ) async -> [String: Error] {
        guard !contacts.isEmpty else { return [:] }
        let version = PaykitWalletPause.shared.version
        var failures: [String: Error] = [:]
        do {
            let calls = try contacts.map { try call(PaykitWalletContacts.peer($0), $0) }
            let answers = try await wallet.queueLists(calls: calls)
            guard answers.count == calls.count else { throw PaykitAnswersMiscounted() }
            for (contact, answer) in zip(contacts, answers) {
                failures[contact] = answer.error
            }
        } catch {
            failures = Dictionary(contacts.map { ($0, error) }) { first, _ in first }
        }
        for failure in failures.values {
            PaykitWalletPause.shared.isTold(by: failure, at: version)
        }
        return failures
    }

    private func canTry(_ contact: String) -> Bool {
        retries[contact].map { $0.at <= sources.now() } ?? true
    }

    /// Returns once no pass runs, so nothing is written after it.
    func passEnded() async {
        await pass?.value
    }

    /// The contact who got the invoice with this payment hash in a list.
    nonisolated func contact(forPaymentHash paymentHash: String) -> String? {
        let hash = paymentHash.lowercased()
        return try? file.load().paymentHashes.first { $0.value.contains(hash) }?.key
    }

    // MARK: - Pass

    private func startPass() {
        guard holds.isEmpty, let wallet, wallet as AnyObject !== deletedWallet, !isMakingRoom else { return }
        guard pass == nil else {
            isPassOwed = true
            return
        }
        let attempt = PaykitOpenAttempt()
        self.attempt = attempt
        let queueing = queueing
        pass = Task {
            // No list goes out beside a withdrawal of a deletion that was given up.
            _ = await queueing?.value
            repeat {
                isPassOwed = false
                do {
                    try await run(wallet, attempt)
                } catch {
                    if attempt.isCurrent {
                        Logger.warn("Private payment lists not updated: \(PaykitWalletService.describe(error))", context: Self.context)
                    }
                }
                // Also after one that failed part way.
                sendQueued()
            } while isPassOwed && attempt.isCurrent
            pass = nil
            // Asked for while the pass of a wallet closed meanwhile still ran.
            if isPassOwed {
                startPass()
            }
        }
    }

    private func run(_ wallet: PaykitListsWallet, _ attempt: PaykitOpenAttempt) async throws {
        guard await sources.isReady(), holds.isEmpty else { return }
        let identity = try await PaykitWalletContacts.publicKey(wallet.identity())
        let appId = try await wallet.appId()
        try attempt.check()
        try file.update { $0.begin(for: identity, appId: appId) }
        // Saves of many can have begun meanwhile.
        guard holds.isEmpty else { return }
        hasFailedToMake = false
        leftOut = []
        unclear = []
        try await sendFirstLists(wallet, attempt)
        sendQueued()
        removed.subtract(endedRemovals)
        endedRemovals = []
        // From before the contacts are read, as the removal can arrive right after that.
        let unsettled = Set(unsettledRemovals.keys)
        // The end of the save starts the pass that sends the list just made, so nothing else holds that one up. Nor do the saves of
        // many, whose end starts a pass too.
        guard !isAdding, holds.isEmpty else { return }
        var contacts = try await readContacts(wallet).filter { !unsettled.contains($0) && !leftOut.contains($0) && !unclear.contains($0) }
        let waiting = try await wallet.listsWaitingForEndpoints()
        try attempt.check()
        contacts = try await endLists(contacts, waiting: waiting, wallet, attempt)
        let outdated = try await renewLists(contacts, waiting: waiting, wallet, attempt)
        let ready = contacts.filter { !outdated.contains($0) && canTry($0) }
        try await backUpLists(of: ready, attempt)
        try await sendLists(to: ready, wallet, attempt)
        try await repeatWithdrawals(except: contacts, wallet, attempt)
    }

    /// Takes back the list of each contact who was removed or blocked on another device. Paykit is asked about those who got
    /// one and are no contact any more, and those it says wait for a new one, before they get it. Returns `contacts` without
    /// the ones it took back, and without those a new read of the contacts doesn't name: their list stays as it is until a
    /// later read tells. Paykit is asked only when the last read of the feed went to its end, and after that new read: one
    /// added elsewhere in between would otherwise lose their list.
    private func endLists(
        _ contacts: [String], waiting: [ListWaitingForEndpoints], _ wallet: PaykitListsWallet, _ attempt: PaykitOpenAttempt
    ) async throws -> [String] {
        let given = try file.load().given ?? []
        let waiting = Set(waiting.compactMap { (try? PaykitWalletContacts.publicKey($0.recipient)).map(Self.key) })
            .intersection(contacts)
        guard !given.isSubset(of: contacts) || !waiting.isEmpty else { return contacts }
        let changes = contactChanges
        let entries = try await PaykitWalletContacts.contacts(in: PaykitWalletContacts.allowList(of: wallet))
        try attempt.check()
        // Kept, so the next pass doesn't go by the older read and give an ended one a new list.
        contactsRead(entries, of: wallet, asOf: changes)
        let listed = entries.map { Self.key($0.publicKey) }
        var ended: Set<String> = []
        var asksAgain: Set<String> = []
        for contact in given.subtracting(listed).union(waiting).sorted() {
            guard sources.wasReadToEnd(wallet) else { break }
            let standing: KeptPeer
            do {
                standing = try await wallet.keptPeer(peer: PaykitWalletContacts.peer(contact))
            } catch {
                Logger.warn("Contact of a private payment list not checked: \(PaykitWalletService.describe(error))", context: Self.context)
                continue
            }
            try attempt.check()
            // Saved or removed here meanwhile.
            guard added[contact] == nil, !removed.contains(contact) else { continue }
            // Another one was, so the answer may be old. Where it would end the list, the next pass asks again and until then makes
            // none. A removal owes no pass by itself.
            guard changes == contactChanges else {
                if standing == .notKept || standing == .blocked {
                    asksAgain.insert(contact)
                    isPassOwed = true
                }
                continue
            }
            switch standing {
            case .notKept, .blocked:
                ended.insert(contact)
                if try file.load().given?.contains(contact) == true {
                    retries[contact] = nil
                    try file.update { $0.endList(of: contact) }
                }
            case .kept, .unknown:
                break
            }
        }
        // The read kept above, or one that began before and ends late, can name them: the next pass would give them a new list by it.
        if !ended.isEmpty {
            contactsChanged()
        }
        return contacts.filter { (listed.contains($0) || added[$0] != nil) && !ended.contains($0) && !asksAgain.contains($0) }
    }

    /// Gives the contacts just added here their list before anything else is read, a group at a time. One whose save hasn't
    /// ended by the time the list is backed up gets it once the save ended.
    private func sendFirstLists(_ wallet: PaykitListsWallet, _ attempt: PaykitOpenAttempt) async throws {
        var unsaved: Set<String> = []
        var size = Self.firstGroupOfAdded
        while holds.isEmpty {
            // Taken anew for each group, as contacts are added and removed meanwhile.
            let waiting = added.filter { !unclear.contains($0.key) && ($0.value || !unsaved.contains($0.key)) }.keys.sorted {
                (addedByHand.contains($0) ? 0 : 1, $0) < (addedByHand.contains($1) ? 0 : 1, $1)
            }
            let next = Array(waiting.prefix(size))
            guard !next.isEmpty else { return }
            let group = try await stillContacts(next, wallet, attempt)
            guard !group.isEmpty else { continue }
            let outdated = try await renewLists(group, areAdded: true, waiting: [], wallet, attempt)
            let ready = group.filter { !outdated.contains($0) }
            try await backUpLists(of: ready, attempt)
            guard holds.isEmpty else { return }
            let saved = group.filter { added[$0] == true }
            for contact in saved {
                added[contact] = nil
                addedByHand.remove(contact)
            }
            unsaved.formUnion(group.filter { added[$0] == false })
            try await sendLists(to: ready.filter(saved.contains), areAdded: true, wallet, attempt)
            sendQueued()
            size = Self.laterGroupsOfAdded
        }
    }

    /// Those of `contacts` who may get their list. Another device can have removed one since the save here, which this device's
    /// copy of the lists tells: they wait no longer, and the contacts read before are not gone by. One it can't tell of waits for
    /// the next pass. Those whose save is under way are not asked about, as their list only goes out once that ended.
    private func stillContacts(_ contacts: [String], _ wallet: PaykitListsWallet, _ attempt: PaykitOpenAttempt) async throws -> [String] {
        var still: [String] = []
        for contact in contacts {
            guard added[contact] == true else {
                still.append(contact)
                continue
            }
            let changes = contactChanges
            var standing = KeptPeer.unknown
            do {
                standing = try await wallet.keptPeer(peer: PaykitWalletContacts.peer(contact))
            } catch {
                Logger.warn("Contact of a private payment list not checked: \(PaykitWalletService.describe(error))", context: Self.context)
            }
            try attempt.check()
            switch standing {
            case .kept:
                still.append(contact)
            case .notKept, .blocked:
                // Where a contact changed here meanwhile, the answer may be old, so the next group asks again.
                if changes == contactChanges {
                    added[contact] = nil
                    addedByHand.remove(contact)
                    leftOut.insert(contact)
                    contactsChanged()
                }
            case .unknown:
                unclear.insert(contact)
            }
        }
        return still
    }

    /// Gives a new list to each contact who needs one and keeps it before it is sent, so one that a crash cuts off goes out
    /// unchanged at the next pass. Returns the contacts whose list can't be used any more, or may be paid already, and wasn't
    /// replaced, so it isn't sent. Once a contact is being added, those who aren't wait for the next pass, which begins with
    /// the added ones.
    private func renewLists(
        _ contacts: [String], areAdded: Bool = false, waiting: [ListWaitingForEndpoints], _ wallet: PaykitListsWallet,
        _ attempt: PaykitOpenAttempt
    ) async throws -> Set<String> {
        let rails = await sources.rails()
        let lists = try file.load().lists.filter { contacts.contains($0.key) }
        storedWhenChecked = sources.storedTransactions()
        let known = await paidLists(lists)
        let usdt = await usdtAddress()
        let waiting = Dictionary(
            waiting.compactMap { list in (try? PaykitWalletContacts.publicKey(list.recipient)).map { (Self.key($0), list.reason) } }
        ) { first, _ in first }
        try attempt.check()

        var reasons: [String: Reason] = [:]
        for contact in contacts {
            reasons[contact] = known.paid[contact] ?? reason(lists[contact], rails: rails, usdt: usdt, waiting: waiting[contact])
        }
        // The server isn't asked about a list that is replaced anyway.
        let kept = lists.filter { reasons[$0.key]?.isStillPayable != false }
        let funded = await fundedAddresses(among: Set(kept.values.map(\.address)), wallet)
        try attempt.check()
        for (contact, list) in kept where funded.contains(list.address) {
            reasons[contact] = .addressPaid
        }
        let due = contacts.compactMap { contact in reasons[contact].map { (contact, $0) } }
        var outdated = Set(due.filter { !$0.1.isStillPayable }.map(\.0)).union(known.unread)
        // Spark is about to take invoices: a list made without one would need another address right after.
        guard !due.isEmpty, rails.lightning != .connecting else { return outdated }
        let reasonsDue = Dictionary(due) { first, _ in first }
        var history = PaidOutputsRead()
        var addresses = 0
        let atOnce = rails.goesToSpark == true ? sources.invoicesAtOnce : 1
        // Each list is finished as its invoice arrives: one address at a time.
        try await withThrowingTaskGroup(of: InvoiceAnswer.self) { asked in
            var next = due.map(\.0)[...]
            var inFlight = 0
            var arrived: InvoiceAnswer?
            repeat {
                while inFlight < atOnce, !hasFailedToMake, let contact = next.popFirst() {
                    guard isStillDue(contact, areAdded: areAdded) else { continue }
                    asked.addTask { await self.invoiceAnswer(for: contact, rails, attempt) }
                    inFlight += 1
                }
                if let one = arrived, let reason = reasonsDue[one.contact], isStillDue(one.contact, areAdded: areAdded) {
                    let contact = one.contact
                    do {
                        // First, so one that fails uses up no address. Those whose invoice is on its way still get theirs.
                        let invoice = try one.answer.get()
                        if invoice != nil || !reason.isStillPayable {
                            do {
                                var list: PaykitContactListRecords.List
                                if reason == .railChanged, let unsent = lists[contact], !unsent.isSent, !unsent.isHeld {
                                    list = unsent
                                    list.invoice = invoice
                                    list.madeAt = sources.now()
                                } else {
                                    // Paykit takes no list with an address it was given before, also when nobody paid there. One
                                    // read of the transaction history serves the addresses of a few lists.
                                    if addresses % Self.listsPerCall == 0 {
                                        history = PaidOutputsRead()
                                    }
                                    addresses += 1
                                    let address = try await PaidOutputsRead.$current.withValue(history) {
                                        try await sources.newAddress(contact) { attempt.isCurrent }
                                    }
                                    list = PaykitContactListRecords.List(
                                        address: address, invoice: invoice, usdtAddress: usdt.address, madeAt: sources.now()
                                    )
                                }
                                try attempt.check()
                                if !removed.contains(contact) {
                                    try file.update { [list] in $0.give(list, to: contact) }
                                    outdated.remove(contact)
                                    Logger.info("New private payment list, reason=\(reason)", context: Self.context)
                                }
                            } catch {
                                // The next contact's would fail the same way. Each keeps the list they have until the next pass.
                                try attempt.check()
                                hasFailedToMake = true
                                Logger.warn("Private payment list not made: \(PaykitWalletService.describe(error))", context: Self.context)
                                asked.cancelAll()
                                break
                            }
                        }
                    } catch {
                        try attempt.check()
                        Logger.warn("Invoice of a private payment list not made: \(PaykitWalletService.describe(error))", context: Self.context)
                    }
                }
                arrived = try await asked.next()
                if arrived != nil {
                    inFlight -= 1
                }
                // Before the next one is asked for.
                if case .failure? = arrived?.answer {
                    hasFailedToMake = true
                }
                try attempt.check()
            } while arrived != nil
        }
        return outdated
    }

    private typealias InvoiceAnswer = (contact: String, answer: Result<PaykitContactListRecords.Invoice?, Error>)

    private func invoiceAnswer(for contact: String, _ rails: Rails, _ attempt: PaykitOpenAttempt) async -> InvoiceAnswer {
        do {
            return try await (contact, .success(newInvoice(rails, attempt)))
        } catch {
            return (contact, .failure(error))
        }
    }

    /// Whether the contact still gets a list in this pass: not once they are being removed or their save failed, nor while
    /// another one is being added, whose list goes first.
    private func isStillDue(_ contact: String, areAdded: Bool) -> Bool {
        holds.isEmpty && !removed.contains(contact) && (areAdded ? added[contact] != nil : !isAdding)
    }

    /// Nil while the wallet can't take Lightning, or payers would find no way to it.
    private func newInvoice(_ rails: Rails, _ attempt: PaykitOpenAttempt) async throws -> PaykitContactListRecords.Invoice? {
        guard rails.lightning == .ready, !isUnreachable else { return nil }
        var invoice: PaykitContactListRecords.Invoice?
        var changes: Int
        repeat {
            changes = railsChanges
            // Right before each: the invoice may name no way in through what becomes ready while it is made.
            let ready = await sources.rails().ready
            invoice = try await invoiceInTime(attempt)
            try attempt.check()
            invoice?.readyRails = ready
        } while invoice == nil && changes != railsChanges
        // Only ever set here, as several are asked for at once.
        if invoice == nil {
            isUnreachable = true
        }
        return invoice
    }

    /// Doesn't wait for one that takes too long, nor once the pass is to end, as a deletion or a sign-out waits for that. It
    /// can't be cancelled; what it makes later is dropped.
    private func invoiceInTime(_ attempt: PaykitOpenAttempt) async throws -> PaykitContactListRecords.Invoice? {
        let sources = sources
        let end = ContinuousClock.now + sources.invoiceLimit
        let answer = await withDeadline(until: {
            while attempt.isCurrent, ContinuousClock.now < end {
                try await Task.sleep(for: .milliseconds(50))
            }
        }) { () async -> Result<PaykitContactListRecords.Invoice?, Error> in
            do {
                return try await .success(sources.newInvoice())
            } catch {
                return .failure(error)
            }
        }
        guard let answer else {
            try attempt.check()
            throw AppError(message: "Invoice not made in time", debugMessage: nil)
        }
        return try answer.get()
    }

    private func reason(
        _ list: PaykitContactListRecords.List?, rails: Rails, usdt: (address: String?, isKnown: Bool), waiting: ListWaitReason?
    ) -> Reason? {
        guard let list else { return .noList }
        if let invoice = list.invoice {
            if invoice.expiresAt <= sources.now() {
                return .invoiceExpired
            }
            if !rails.canPay(invoice) {
                return .invoiceUnpayable
            }
        }
        if !sources.isWatched(list.address) {
            return .addressUnwatched
        }
        if usdt.isKnown, usdt.address != list.usdtAddress {
            return .usdtChanged
        }
        // Last of what the list itself says: such a list still goes out when no invoice can be made.
        if list.invoice == nil, rails.lightning == .ready, !isUnreachable {
            return .lightningReady
        }
        // Until Paykit took the kept list, what it says is about the one before.
        if let waiting, list.isSent, waiting != .notDelivered || list.madeAt + Self.undeliveredPauseSecs <= sources.now() {
            return .waiting(waiting)
        }
        if let invoice = list.invoice, !isUnreachable, rails.moved(invoice, madeAt: list.madeAt, now: sources.now()) {
            return .railChanged
        }
        return nil
    }

    /// Backs the wallet up before the lists that no completed backup holds go out, so a restore still knows whose each address
    /// is. While that fails they go out all the same, and one whose send fails too is backed up before the next try. The
    /// backup joins what another phone on this wallet reserved, so each address is checked against that before its list
    /// counts as backed up.
    private func backUpLists(of contacts: [String], _ attempt: PaykitOpenAttempt) async throws {
        let lists = try file.load().lists.filter { contacts.contains($0.key) && !$0.value.isSent && !$0.value.isBackedUp }
        guard !lists.isEmpty, holds.isEmpty else { return }
        let isBackedUp = await sources.backUp()
        try attempt.check()
        for (contact, list) in lists {
            let isTheirs = await sources.isTheirsAlone(list.address, contact, false)
            try attempt.check()
            guard isTheirs else {
                try drop(list, of: contact, because: "another phone reserved its address")
                continue
            }
            try file.update { records in
                if records.lists[contact] == list {
                    records.lists[contact]?.isBackedUp = isBackedUp
                }
            }
        }
    }

    /// For a list whose address may not go out any more. The pass that follows makes a new one.
    private func drop(_ list: PaykitContactListRecords.List, of contact: String, because reason: String) throws {
        Logger.info("Private payment list dropped: \(reason)", context: Self.context)
        try file.update { records in
            if records.lists[contact] == list {
                records.lists[contact] = nil
            }
        }
        isPassOwed = true
    }

    /// The list with a fresh invoice when it waited to be sent, so the invoice lasts as long as Paykit keeps the list. The
    /// address stays, as a backup knows whose it is. While no invoice can be made, the list goes out as it is.
    private func withFreshInvoice(
        _ list: PaykitContactListRecords.List, of contact: String, _ attempt: PaykitOpenAttempt
    ) async throws -> PaykitContactListRecords.List {
        guard !hasFailedToMake, let invoice = list.invoice, !list.isHeld,
              invoice.expiresAt + Self.unsentInvoiceMaxAgeSecs < sources.now() + UInt64(Self.invoiceExpirySecs)
        else { return list }
        var fresh = list
        do {
            fresh.invoice = try await newInvoice(sources.rails(), attempt) ?? invoice
        } catch {
            try attempt.check()
            hasFailedToMake = true
            Logger.warn("Unsent private payment list keeps its invoice: \(PaykitWalletService.describe(error))", context: Self.context)
        }
        guard fresh != list else { return list }
        try file.update { [fresh] records in
            if records.lists[contact] == list {
                records.give(fresh, to: contact)
            }
        }
        return fresh
    }

    /// Gives the lists still to be sent to Paykit, some in each call, so a deletion or a call the user waits for goes before
    /// the next one.
    private func sendLists(
        to contacts: [String], areAdded: Bool = false, _ wallet: PaykitListsWallet, _ attempt: PaykitOpenAttempt
    ) async throws {
        let unsent = try contacts.filter { try file.load().lists[$0]?.isSent == false }
        // A group of added contacts goes in one call: Paykit takes turns within it, and reads what it keeps of all contacts
        // once for each call.
        let size = areAdded ? max(unsent.count, 1) : Self.listsPerCall
        for start in stride(from: 0, to: unsent.count, by: size) {
            try attempt.check()
            let cut = Array(unsent[start ..< min(start + size, unsent.count)])
            try await readyAndSendLists(to: cut, areAdded: areAdded, wallet, attempt)
        }
    }

    /// Readies each contact's list, then gives them to Paykit, `listsPerCall` in each call.
    private func readyAndSendLists(
        to contacts: [String], areAdded: Bool, _ wallet: PaykitListsWallet, _ attempt: PaykitOpenAttempt
    ) async throws {
        var readied: [(contact: String, kept: PaykitContactListRecords.List, list: PaykitContactListRecords.List)] = []
        for contact in contacts where holds.isEmpty && !removed.contains(contact) && (areAdded || !isAdding) {
            guard let kept = try file.load().lists[contact], !kept.isSent else { continue }
            let list = try await withFreshInvoice(kept, of: contact, attempt)
            readied.append((contact, kept, list))
        }
        for start in stride(from: 0, to: readied.count, by: Self.listsPerCall) {
            // Looked at between the calls, so a sign-out or a run that saves many waits for one call at most. Those left are
            // sent by a later pass.
            if start > 0 {
                try attempt.check()
                guard holds.isEmpty else { return }
            }
            let part = Array(readied[start ..< min(start + Self.listsPerCall, readied.count)])
            // Before each call, as a transaction can be stored while the one before is under way.
            try await sendListsInOneCall(droppingPaid(part, attempt), wallet, attempt)
        }
    }

    /// Drops the lists whose address a transaction stored since the addresses were checked has paid, and answers with the rest.
    private func droppingPaid(
        _ readied: [(contact: String, kept: PaykitContactListRecords.List, list: PaykitContactListRecords.List)],
        _ attempt: PaykitOpenAttempt
    ) async throws -> [(contact: String, kept: PaykitContactListRecords.List, list: PaykitContactListRecords.List)] {
        guard !readied.isEmpty, sources.storedTransactions() != storedWhenChecked else { return readied }
        let used = try await sources.usedAddresses(Set(readied.map(\.list.address)))
        try attempt.check()
        for (contact, _, list) in readied where used.contains(list.address) {
            try drop(list, of: contact, because: "its address was paid")
        }
        return readied.filter { !used.contains($0.list.address) }
    }

    private func sendListsInOneCall(
        _ readied: [(contact: String, kept: PaykitContactListRecords.List, list: PaykitContactListRecords.List)],
        _ wallet: PaykitListsWallet, _ attempt: PaykitOpenAttempt
    ) async throws {
        guard !readied.isEmpty else { return }
        // Again for each send: one that failed or was cut off goes out later, and another phone's backup may have joined since. For
        // all of the call at once and with nothing slow after it, so no address can go to another contact before the call.
        let isTheirs = await sources.startSending(readied.map { (address: $0.list.address, contact: $0.contact, isBackedUp: $0.list.isBackedUp) })
        try attempt.check()
        var due: [(contact: String, kept: PaykitContactListRecords.List, list: PaykitContactListRecords.List)] = []
        for (sending, isTheirs) in zip(readied, isTheirs) {
            guard isTheirs else {
                try drop(sending.list, of: sending.contact, because: "another phone reserved its address")
                continue
            }
            due.append(sending)
        }
        // Removed while the others were readied.
        due = try due.filter {
            try file.load().lists[$0.contact] == $0.list && !removed.contains($0.contact) && wallet as AnyObject !== deletedWallet
        }
        guard !due.isEmpty else { return }
        let inCall = due.map(\.contact)
        // Before they go out, so those whose answer is lost are taken back too.
        try file.update { $0.given = ($0.given ?? []).union(inCall) }
        listsInCall.formUnion(inCall)
        defer {
            listsInCall.subtract(inCall)
            // Left where the attempt ended during the call: taken back with the other withdrawals, and never by a later call.
            let gone = removedInCall.intersection(inCall)
            removedInCall.subtract(gone)
            if !gone.isEmpty {
                try? file.update { records in gone.forEach { records.endList(of: $0) } }
            }
        }

        var lists = Dictionary(due.map { ($0.contact, $0.list) }) { first, _ in first }
        var failures = await queueLists(of: inCall, wallet) { [lists] peer, contact in
            .publish(recipient: peer, endpoints: lists[contact]?.endpoints ?? [])
        }
        try attempt.check()
        // Paykit holds such a list since an earlier try, and takes it only unchanged.
        let reused = due.filter { $0.list != $0.kept && failures[$0.contact].map(Self.isEndpointReused) == true }
        if !reused.isEmpty {
            var held: [(contact: String, kept: PaykitContactListRecords.List, list: PaykitContactListRecords.List)] = []
            do {
                held = try await droppingPaid(reused, attempt)
                let paid = Set(reused.map(\.contact)).subtracting(held.map(\.contact))
                due.removeAll { paid.contains($0.contact) }
            } catch {
                try attempt.check()
                // They stay as failed, and a later pass sends to them again. What else went out in the call is recorded below.
                Logger.warn("Held payment lists not sent again: \(PaykitWalletService.describe(error))", context: Self.context)
            }
            for (contact, kept, _) in held where !removed.contains(contact) {
                var list = kept
                list.isHeld = true
                try file.update { $0.lists[contact] = list }
                lists[contact] = list
                failures[contact] = nil
            }
            let again = held.map(\.contact).filter { !removed.contains($0) }
            let refused = await queueLists(of: again, wallet) { [lists] peer, contact in
                .publish(recipient: peer, endpoints: lists[contact]?.endpoints ?? [])
            }
            failures.merge(refused) { _, later in later }
            try attempt.check()
        }

        for (contact, kept, _) in due {
            guard let sent = lists[contact] else { continue }
            if let error = failures[contact] {
                retries[contact] = Retry(after: retries[contact], now: sources.now())
                if Self.isEndpointReused(error) {
                    // Paykit holds one of them in another list: the next pass takes new ones. It may hold their list, which stays
                    // theirs, and is taken back with the others they were given, as `given` has them since before the send.
                    try file.update { $0.lists[contact] = nil }
                }
                Logger.warn("Private payment list not sent: \(PaykitWalletService.describe(error))", context: Self.context)
                continue
            }
            hasQueued = true
            retries[contact] = nil
            try file.update { records in
                if records.lists[contact] == sent {
                    records.lists[contact]?.isSent = true
                    // Paykit replaced the one still to be taken back.
                    records.withdrawing.remove(contact)
                }
                // Paykit took the address, so it never held the list with the invoice before, which nobody can pay.
                if sent.invoice != kept.invoice, let replaced = kept.invoice?.paymentHash {
                    records.paymentHashes[contact]?.removeAll { $0 == replaced }
                }
            }
        }
        try await takeBackFromRemoved(inCall, wallet, attempt)
    }

    /// Takes the list back again from those removed while it was in the call, as it may have gone out after their withdrawal.
    private func takeBackFromRemoved(_ inCall: [String], _ wallet: PaykitListsWallet, _ attempt: PaykitOpenAttempt) async throws {
        let gone = removedInCall.intersection(inCall).sorted()
        guard !gone.isEmpty else { return }
        removedInCall.subtract(gone)
        try file.update { records in
            for contact in gone {
                records.endList(of: contact)
            }
        }
        await withdrawLists(of: gone, wallet)
        try attempt.check()
    }

    // MARK: - Reads

    /// Remembers who sent this app a list: Paykit answers the same for a used-up list as for none at all. Whose it is comes from
    /// the enrollment, since the wallet would answer only after the call that holds it.
    nonisolated func listsReceived(from senders: [Data]) {
        guard !senders.isEmpty else { return }
        do {
            guard let enrollment = try sources.enrollment(), let owner = enrollment.identity, let appId = enrollment.appId else { return }
            // Written as in a pass, which starts anew for another identity.
            let identity = try PaykitWalletContacts.publicKey(PaykitWalletContacts.peer(owner))
            let keys = try senders.map { try Self.key(PaykitWalletContacts.publicKey($0)) }
            try file.update {
                $0.begin(for: identity, appId: appId)
                $0.senders = ($0.senders ?? []).union(keys)
            }
        } catch {
            Logger.warn("Who sent a private payment list not kept: \(PaykitWalletService.describe(error))", context: Self.context)
        }
    }

    /// Whether the contact ever sent a list to this app of the identity.
    nonisolated func hasSentList(_ publicKey: String) -> Bool {
        guard let enrollment = try? sources.enrollment(), let records = try? file.load(), let appId = enrollment.appId,
              records.appId == appId, PubkyPublicKeyFormat.matches(records.identity, enrollment.identity)
        else { return false }
        return records.senders?.contains(Self.key(publicKey)) ?? false
    }

    /// Whether `wallet` has the contact, by what the lists last read of its contacts.
    func isContact(_ publicKey: String, in wallet: PaykitListsWallet) async throws -> Bool {
        // The wallet can have opened only after nobody waited any more, and its own call can't be cancelled.
        try Task.checkCancellation()
        return try await readContacts(wallet).contains(Self.key(publicKey))
    }

    private func readContacts(_ wallet: PaykitListsWallet) async throws -> [String] {
        if let contacts, (contacts.readAt ..< contacts.readAt + Self.contactsReadPauseSecs).contains(sources.now()) {
            return contacts.keys
        }
        let changes = contactChanges
        let entries = try await PaykitWalletContacts.contacts(in: PaykitWalletContacts.allowList(of: wallet))
        contactsRead(entries, of: wallet, asOf: changes)
        return entries.map { Self.key($0.publicKey) }
    }

    /// The contacts whose list this wallet received money to, and those whose list may have some that can't be read now.
    private func paidLists(_ lists: [String: PaykitContactListRecords.List]) async -> (paid: [String: Reason], unread: Set<String>) {
        guard !lists.isEmpty else { return ([:], []) }
        var used: Set<String>?
        do {
            used = try await sources.usedAddresses(Set(lists.values.map(\.address)))
        } catch {
            Logger.warn("Addresses of private payment lists not checked: \(type(of: error))", context: Self.context)
        }
        var hashes: [Bool: Set<String>] = [:]
        for onRail in Set(lists.values.compactMap { $0.invoice?.isRail }) {
            hashes[onRail] = await sources.receivedPaymentHashes(onRail)
        }
        var paid: [String: Reason] = [:]
        var unread: Set<String> = []
        for (contact, list) in lists {
            if used?.contains(list.address) == true {
                paid[contact] = .addressPaid
            } else if let invoice = list.invoice, hashes[invoice.isRail]?.contains(invoice.paymentHash) == true {
                paid[contact] = .invoicePaid
            } else if used == nil || list.invoice.map({ hashes[$0.isRail] == nil }) == true {
                unread.insert(contact)
            }
        }
        return (paid, unread)
    }

    /// The activities never show where a payment went whose event the app lost, as when it ended in that moment. The server
    /// does, with a request per address, so each is asked about once the app starts and then once a day.
    private func fundedAddresses(among addresses: Set<String>, _ wallet: PaykitListsWallet) async -> Set<String> {
        guard isOpen(wallet) else { return [] }
        if let current = try? Set(file.load().lists.values.map(\.address)) {
            balanceChecks = balanceChecks.filter { current.contains($0.key) }
        }
        let now = sources.now()
        for address in addresses {
            if let check = balanceChecks[address],
               check.isFunded || (check.at ..< check.at + Self.balanceMaxAgeSecs).contains(now)
            {
                continue
            }
            guard await askServer(about: address, wallet, now) else { break }
        }
        // The wallet closed meanwhile, and another may be open.
        guard isOpen(wallet) else { return [] }
        return addresses.filter { balanceChecks[$0]?.isFunded == true }
    }

    /// False when the server can't be reached: the node then says no for every address, after a wait that holds up its other
    /// calls. False also once the wallet closed, which waits for the pass, so nothing more is asked.
    private func askServer(about address: String, _ wallet: PaykitListsWallet, _ now: UInt64) async -> Bool {
        guard await isServerReachable(), isOpen(wallet) else { return false }
        let isFunded = try? await sources.isFunded(address)
        let isReachable = await isServerReachable()
        guard isOpen(wallet), isFunded == true || isReachable else { return false }
        if let isFunded {
            balanceChecks[address] = (isFunded, now)
        }
        return true
    }

    private func isServerReachable() async -> Bool {
        guard let lastSync = await sources.lastSync() else { return false }
        // A sync the clock shows as still to come is from before it was set back.
        return (lastSync ... lastSync + Self.syncMaxAgeSecs).contains(sources.now())
    }

    private func isOpen(_ wallet: Any) -> Bool {
        self.wallet.map { ($0 as AnyObject) === (wallet as AnyObject) } ?? false
    }

    private func usdtAddress() async -> (address: String?, isKnown: Bool) {
        do {
            return try await (sources.usdtAddress(), true)
        } catch {
            Logger.info("USDT left out of private payment lists: \(type(of: error))", context: Self.context)
            return (nil, false)
        }
    }

    private static func key(_ publicKey: String) -> String {
        PubkyPublicKeyFormat.normalized(publicKey) ?? publicKey
    }

    private static func isEndpointReused(_ error: Error) -> Bool {
        guard case WalletError.NotSent = error else { return false }
        return refusalCode(error) == "endpoint_reused"
    }

    private static func refusalCode(_ error: Error) -> String? {
        (error as? WalletError).flatMap(PaykitWalletRequests.failure)?.code()
    }
}

// MARK: - The app's wallet

extension PaykitContactLists.Sources {
    static let live = PaykitContactLists.Sources(
        enrollment: { try KeychainPaykitEnrollmentStateStore().load() },
        isReady: { await PaykitContactLists.isWalletReady() },
        rails: { await PaykitContactLists.Rails.live() },
        newInvoice: { try await PaykitContactLists.newInvoice() },
        newAddress: { try await ReceiveAddressReservationStore.shared.newAddress(for: $0, isForList: true, isCurrent: $1) },
        usdtAddress: {
            Env.isUsdtEnabled && UsdtPreference.isEnabled() ? try await PaykitUsdtLiveRail.shared.ownAddress() : nil
        },
        usedAddresses: { try await CoreService.shared.utility.usedAddresses(among: $0) },
        isFunded: { try await CoreService.shared.utility.getAddressBalance(address: $0) > 0 },
        lastSync: { await LightningService.shared.lastOnchainSync() },
        receivedPaymentHashes: { await PaykitLivePaymentRails.shared.receivedPaymentHashes(onRail: $0) },
        isWatched: { address in
            let types = LightningService.addressTypeStateFromUserDefaults()
            return ([types.selectedType] + types.monitoredTypes).contains { $0.matchesAddressFormat(address, network: Env.network) }
        },
        isTheirsAlone: { await ReceiveAddressReservationStore.shared.isHeld($0, onlyBy: $1, isBackedUp: $2) },
        startSending: { await ReceiveAddressReservationStore.shared.startSending($0) },
        backUp: { await BackupService.shared.backUpWalletBeforeSending() },
        wasReadToEnd: { PaykitWalletRequests.shared.wasReadToEnd($0) },
        sendQueued: { PaykitWalletService.sendPasses.ask() },
        now: { UInt64(Date().timeIntervalSince1970) }
    )
}

extension PaykitContactLists {
    @MainActor
    static func isWalletReady() -> Bool {
        shared.isNodeSynced.withLock { $0 } && LightningService.shared.status?.isRunning == true &&
            UIApplication.shared.applicationState == .active
    }

    static func newInvoice() async throws -> PaykitContactListRecords.Invoice? {
        let lightning = LightningService.shared
        let bolt11 = try await lightning.receive(description: "", expirySecs: invoiceExpirySecs, isPaykitEndpoint: true)
        let invoice = try Bolt11Invoice.fromStr(invoiceStr: bolt11)
        let hints = invoice.routeHints().flatMap { $0 }
        let isRail = lightning.isRailInvoice(bolt11)
        // The channel-free rail's invoice needs none; the node's private channels can't be reached without them.
        guard isRail || !hints.isEmpty else {
            Logger.info("No Lightning in private payment lists: the invoice has no route hints", context: context)
            return nil
        }
        return PaykitContactListRecords.Invoice(
            bolt11: bolt11, paymentHash: invoice.paymentHash().lowercased(),
            expiresAt: invoice.secondsSinceEpoch() + invoice.expiryTimeSeconds(),
            isRail: isRail, hintChannels: hints.map(\.shortChannelId)
        )
    }
}

@MainActor
extension PaykitContactLists.Rails {
    static func live() async -> PaykitContactLists.Rails {
        let spark = SparkManager.shared
        let lightning = LightningService.shared
        await lightning.refreshCache()
        let channels = lightning.status?.isRunning == true ? lightning.channels : nil
        let takesPayments = spark.isReceiving && lightning.channelFreeRail != nil || channels?.contains(where: \.isUsable) == true
        let isConnecting = spark.isSupported && !spark.isReady && !spark.hasStartFailed && !spark.isExiting
        return PaykitContactLists.Rails(
            lightning: takesPayments ? .ready : isConnecting ? .connecting : .unavailable,
            isSparkLeaving: spark.isExiting,
            openChannels: channels.map { Set($0.flatMap { [$0.shortChannelId, $0.inboundScidAlias].compactMap { $0 } }) },
            goesToSpark: lightning.paykitEndpointGoesToRail(),
            ready: Set((channels ?? []).filter(\.isChannelReady).map(\.channelId) + (spark.isReceiving ? ["spark"] : []))
        )
    }
}

extension ActivityService {
    /// Shows the contact on a payment received to an address or invoice only they got, also after they got a newer list. A
    /// wallet wipe waits for the payments still being stored.
    func namePayments(
        from lists: PaykitContactLists = .shared,
        reservations: ReceiveAddressReservationStore = .shared,
        admission: WalletOperationAdmission = .shared
    ) {
        setPrivatePaykitContactResolvers(
            invoice: { lists.contact(forPaymentHash: $0) },
            onchainAddresses: { await reservations.contact(forAddresses: [$0] + $1) },
            receiptOperation: { try await admission.withReceiptAttribution($0) }
        )
    }
}
