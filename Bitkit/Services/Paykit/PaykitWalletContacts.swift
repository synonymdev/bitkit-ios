import BitkitCore
import Foundation
import Paykit

/// The `NativeWallet` calls the contacts host makes, so the mapping can run against a fake.
protocol PaykitContactsWallet: Sendable {
    func allowList() async throws -> AllowList
    func keepPeer(peer: Data) async throws
    func removeKeptPeer(peer: Data) async throws
    func removeReply(peer: Data) async throws
    func block(peer: Data) async throws
    func unblock(peer: Data) async throws
    func withdrawListFrom(recipient: Data) async throws
}

extension NativeWallet: PaykitContactsWallet {}

/// `PaykitContactsHost` on the open Paykit wallet's Dispatch allow and deny lists.
struct PaykitWalletContacts: PaykitContactsHost, LegacyPaykitImportHost {
    static let shared = PaykitWalletContacts()

    private let wallet: @Sendable () async -> PaykitContactsWallet?
    private let subscriptionEnds: @Sendable (_ publicKey: String) async throws -> [Date?]
    /// Runs after each block and unblock, so the request lists follow it at once.
    private let denyListChanged: @Sendable () -> Void
    /// Notes that a contact is deleted or blocked, so the Allowances with them start anew once they are back. `isUnsent` when Paykit
    /// may still have to send that.
    private let contactGone: @Sendable (_ peer: Data, _ isUnsent: Bool) throws -> Void
    private let contactKept: @Sendable (_ peer: Data) -> Void
    /// Told of everyone on each new list of the saved contacts.
    private let contactsRead: @Sendable (_ peers: Set<Data>) -> Void
    /// Runs before a contact is deleted, so none of their open requests opens on its own afterwards.
    private let requestsLeft: @Sendable (_ publicKey: String) async -> Void
    /// Told who is being saved and who is being removed, so the first gets a payment list and the second's is taken back.
    private let lists: PaykitContactLists
    private let turns = Turns()

    init(
        wallet: @escaping @Sendable () async -> PaykitContactsWallet? = { await PaykitWalletService.shared.nativeWallet },
        subscriptionEnds: @escaping @Sendable (_ publicKey: String) async throws -> [Date?] = {
            try await PaykitWalletRequests.shared.activeSubscriptionEnds(with: $0)
        },
        denyListChanged: @escaping @Sendable () -> Void = {
            PaykitWalletReads.shared.expire()
            PaykitWalletRequests.shared.notifyChanged()
        },
        contactGone: @escaping @Sendable (_ peer: Data, _ isUnsent: Bool) throws -> Void = {
            try PaykitAutomaticPayments.shared.noteGone($0, isUnsent: $1)
        },
        contactKept: @escaping @Sendable (_ peer: Data) -> Void = { PaykitAutomaticPayments.shared.noteKept($0) },
        contactsRead: @escaping @Sendable (_ peers: Set<Data>) -> Void = { PaykitAutomaticPayments.shared.noteContacts($0) },
        requestsLeft: @escaping @Sendable (_ publicKey: String) async -> Void = {
            await PaykitWalletRequests.shared.leaveInList(from: $0)
        },
        lists: PaykitContactLists = .shared
    ) {
        self.wallet = wallet
        self.subscriptionEnds = subscriptionEnds
        self.denyListChanged = denyListChanged
        self.contactGone = contactGone
        self.contactKept = contactKept
        self.contactsRead = contactsRead
        self.requestsLeft = requestsLeft
        self.lists = lists
    }

    func contacts() async throws -> [PaykitContactEntry] {
        let wallet = try await openWallet()
        // The Dispatch answers this one, and the request lists need nothing from it.
        await PaykitScreenReads.shared.areDone()
        let changes = await lists.contactChanges
        let list = try await Self.allowList(of: wallet)
        // One from before a contact changed here, or of a wallet that closed meanwhile, doesn't tell who is a contact now.
        if let open = await self.wallet(), (open as AnyObject) === (wallet as AnyObject) {
            await lists.ifUnchanged(since: changes) { contactsRead(Set(Self.saved(in: list).map(\.pubky))) }
        }
        let entries = try Self.contacts(in: list)
        await lists.contactsRead(entries, of: wallet, asOf: changes)
        return entries
    }

    /// The saved contacts the user didn't block.
    static func contacts(in list: AllowList) throws -> [PaykitContactEntry] {
        try saved(in: list).map { try PaykitContactEntry(publicKey: publicKey($0.pubky), hasReplyGrant: $0.reply != nil) }
    }

    private static func saved(in list: AllowList) -> [AllowedPeer] {
        let denied = Set(list.deny)
        return list.peers.filter { $0.kept && !denied.contains($0.pubky) }
    }

    func saveContact(publicKey: String, isStillCurrent: @escaping @Sendable () async -> Bool) async throws {
        try await save(publicKey, isNew: false, isStillCurrent: isStillCurrent)
    }

    /// A block since the run's read stays, and a new contact's Allowances start anew, as `noteReturn` has them. Only a save
    /// of one who was listed reads the list, since a removal since would otherwise go unnoticed.
    func saveNewContact(publicKey: String, isStillCurrent: @escaping @Sendable () async -> Bool) async throws {
        try await save(publicKey, isNew: true, isStillCurrent: isStillCurrent)
    }

    func keptOrBlocked() async throws -> Set<String>? {
        try await turns.run {
            let (saved, blocked) = try await savedAndBlocked()
            return saved.union(blocked)
        }
    }

    private func save(_ publicKey: String, isNew: Bool, isStillCurrent: @escaping @Sendable () async -> Bool) async throws {
        let peer = try Self.peer(publicKey)
        let wallet = try await openWallet(while: isStillCurrent)
        try await turns.run {
            await lists.contactSaving(publicKey, in: wallet)
            do {
                let list = isNew ? nil : try await Self.listBeforeChange(wallet)
                let isBlocked = list?.deny.contains(peer) == true
                // Another change and the read can have taken long.
                guard await isStillCurrent() else { throw PubkyServiceError.identityChanged }
                if let list {
                    try noteReturn(of: peer, in: list)
                } else {
                    try contactGone(peer, false)
                }
                // The block goes last, so a save cut short leaves it as it was.
                try await wallet.keepPeer(peer: peer)
                if isBlocked {
                    // Also after an answer that doesn't say whether it was changed.
                    defer { denyListChanged() }
                    try await wallet.unblock(peer: peer)
                }
                contactKept(peer)
            } catch {
                await lists.contactNotSaved(publicKey)
                throw error
            }
            await lists.contactSaved(publicKey, in: wallet)
        }
    }

    func beginSavingMany() async -> UUID {
        await lists.beginSavingMany()
    }

    func endSavingMany(_ hold: UUID, leaving notContacts: [String]) async {
        await lists.endSavingMany(hold, leaving: notContacts)
    }

    func saveContactUnlessBlocked(
        publicKey: String, isDeleted: @escaping @Sendable () -> Bool, isStillCurrent: @escaping @Sendable () async -> Bool
    ) async throws -> Bool {
        let peer = try Self.peer(publicKey)
        let wallet = try await openWallet(while: isStillCurrent)
        return try await turns.run {
            guard !isDeleted() else { return false }
            let list = try await Self.allowList(of: wallet)
            guard !list.deny.contains(peer) else { return false }
            do {
                try noteReturn(of: peer, in: list)
                try await wallet.keepPeer(peer: peer)
                contactKept(peer)
            } catch {
                await lists.contactNotSaved(publicKey)
                throw error
            }
            await lists.contactSaved(publicKey, in: wallet)
            return true
        }
    }

    func savedAndBlocked() async throws -> (saved: Set<String>, blocked: Set<String>) {
        let list = try await Self.allowList(of: openWallet())
        return try (Set(Self.contacts(in: list).map(\.publicKey)), Set(list.deny.compactMap { try? Self.publicKey($0) }))
    }

    func blockContact(
        publicKey: String, evenIfSaved: @escaping @Sendable () throws -> Bool, isStillCurrent: @escaping @Sendable () async -> Bool
    ) async throws {
        let peer = try Self.peer(publicKey)
        let wallet = try await openWallet(while: isStillCurrent)
        try await turns.run {
            let list = try await Self.allowList(of: wallet)
            let isSaved = list.peers.contains { $0.pubky == peer && $0.kept }
            guard !list.deny.contains(peer), try !isSaved || evenIfSaved() else { return }
            if isSaved {
                await lists.contactRemoved(publicKey, wallet: wallet)
            }
            defer { denyListChanged() }
            do {
                try await notingRemoval(of: peer) { try await wallet.block(peer: peer) }
                if Env.paykitPushRelayOrigin != nil, let wallet = wallet as? NativeWallet,
                   let identity = try? await Self.publicKey(wallet.identity())
                {
                    await PaykitPushWake.clearDelivered(for: identity, blocked: [peer])
                }
            } catch {
                if isSaved {
                    await lists.removalFailed(publicKey, with: error)
                }
                throw error
            }
            if isSaved {
                await lists.removalEnded(publicKey)
            }
        }
    }

    /// Takes the payment list back, then removes the reply grant and, last, the kept peer, each only when it applies: a
    /// delete cut short leaves the contact listed, so deleting it again finishes it. Neither side could write about a
    /// subscription that still runs, so it has to end first.
    func removeContact(
        publicKey: String, isStillCurrent: @escaping @Sendable () async -> Bool,
        willRemove: @escaping @Sendable () async throws -> Void = {}
    ) async throws {
        let peer = try Self.peer(publicKey)
        let wallet = try await openWallet(while: isStillCurrent)
        try await PaykitContactsError.requireNoActiveSubscription(subscriptionEnds(publicKey))
        try await turns.run {
            // Another may be open by its turn, and the lists kept here are then that one's.
            guard try await (openWallet() as AnyObject) === (wallet as AnyObject) else { throw PaykitContactsError.walletUnavailable }
            await requestsLeft(publicKey)
            await lists.contactRemoved(publicKey, wallet: wallet)
            do {
                let allowed = try await Self.listBeforeChange(wallet).peers.first { $0.pubky == peer }
                if allowed?.reply != nil {
                    // Noted by itself, as the next step can fail for good.
                    try await notingRemoval(of: peer) { try await wallet.removeReply(peer: peer) }
                }
                try await willRemove()
                try await notingRemoval(of: peer) {
                    if allowed?.kept == true {
                        try await wallet.removeKeptPeer(peer: peer)
                    }
                }
                await lists.removalEnded(publicKey)
            } catch {
                await lists.removalFailed(publicKey, with: error)
                throw error
            }
        }
    }

    private static func allowList(of wallet: PaykitContactsWallet) async throws -> AllowList {
        let list = try await wallet.allowList()
        PaykitWalletReads.shared.denyListRead(list.deny)
        return list
    }

    /// Of a read, an unknown outcome is a plain failure: the change wasn't begun, so it surely doesn't go through later.
    private static func listBeforeChange(_ wallet: PaykitContactsWallet) async throws -> AllowList {
        do {
            return try await allowList(of: wallet)
        } catch let WalletError.OutcomeUnknown(failure) {
            throw WalletError.RetryLater(failure: failure)
        }
    }

    /// Before `peer` is saved, unless `list` has them as a contact already. When it can't be noted they stay gone: the Allowances
    /// with them would go on, and pay what was asked for meanwhile.
    private func noteReturn(of peer: Data, in list: AllowList) throws {
        guard list.deny.contains(peer) || !list.peers.contains(where: { $0.pubky == peer && $0.kept }) else { return }
        try contactGone(peer, false)
    }

    /// Notes that `peer` is gone once `remove` ended, also after an answer that doesn't say whether it was done: the next removal
    /// may find nothing left to remove. For one who stayed, the Allowances only start anew.
    private func notingRemoval(of peer: Data, _ remove: () async throws -> Void) async throws {
        do {
            try await remove()
        } catch {
            if PaykitWalletService.mayTakeEffect(error) {
                noteRemoval(of: peer, isUnsent: true)
            }
            throw error
        }
        noteRemoval(of: peer)
    }

    /// Another app of the identity can admit `peer` again. The save here notes it once more, so nothing fails without it.
    private func noteRemoval(of peer: Data, isUnsent: Bool = false) {
        do {
            try contactGone(peer, isUnsent)
        } catch {
            Logger.warn("A removed contact not noted: \(error)", context: "PaykitWalletContacts")
        }
    }

    /// Returns once no change of a contact is under way.
    func changesEnded() async {
        await turns.ended()
    }

    /// Runs one operation after the other, in the order they came.
    private actor Turns {
        private var last: Task<Void, Never>?

        func run<T: Sendable>(_ operation: @escaping @Sendable () async throws -> T) async throws -> T {
            let previous = last
            let turn = Task {
                await previous?.value
                return try await operation()
            }
            last = Task { _ = await turn.result }
            return try await turn.value
        }

        func ended() async {
            await last?.value
        }
    }

    private func openWallet() async throws -> PaykitContactsWallet {
        guard let wallet = await wallet() else { throw PaykitContactsError.walletUnavailable }
        return wallet
    }

    /// The open wallet once `isStillCurrent` held after it was taken, so it is the caller's and not one that opened meanwhile.
    private func openWallet(while isStillCurrent: @Sendable () async -> Bool) async throws -> PaykitContactsWallet {
        let wallet = try await openWallet()
        guard await isStillCurrent() else { throw PubkyServiceError.identityChanged }
        return wallet
    }

    static func peer(_ publicKey: String) throws -> Data {
        guard let bytes = try? BitkitCore.pubkyPublicKeyToBytes(value: publicKey), bytes.count == 32 else {
            throw PaykitContactsError.invalidPublicKey
        }
        return bytes
    }

    static func publicKey(_ peer: Data) throws -> String {
        do {
            return try BitkitCore.normalizePubkyPublicKey(value: BitkitCore.pubkyPublicKeyFromBytes(bytes: peer))
        } catch {
            throw PaykitContactsError.invalidPublicKey
        }
    }
}
