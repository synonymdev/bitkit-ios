import BitkitCore
import Foundation
import Paykit

/// The `NativeWallet` calls the contacts host makes, so the mapping can run against a fake.
protocol PaykitContactsWallet: Sendable {
    func allowList() async throws -> AllowList
    func keepPeer(peer: Data) async throws
    func removeKeptPeer(peer: Data) async throws
    func removeReply(peer: Data) async throws
    func unblock(peer: Data) async throws
    func withdrawListFrom(recipient: Data) async throws
}

extension NativeWallet: PaykitContactsWallet {}

/// `PaykitContactsHost` on the open Paykit wallet's Dispatch allow and deny lists.
struct PaykitWalletContacts: PaykitContactsHost {
    static let shared = PaykitWalletContacts()

    private let wallet: @Sendable () async -> PaykitContactsWallet?
    /// Told each deny list read here, so the request lists follow an unblock at once.
    private let denyListRead: @Sendable (Set<Data>, AnyObject) -> Void
    /// Told who was saved and who is being removed, so the first gets a payment list and the second's is taken back.
    private let lists: PaykitContactLists
    private let turns = Turns()

    init(
        wallet: @escaping @Sendable () async -> PaykitContactsWallet? = { await PaykitWalletService.shared.nativeWallet },
        denyListRead: @escaping @Sendable (Set<Data>, AnyObject) -> Void = { PaykitWalletRequests.shared.keepDenyList($0, of: $1) },
        lists: PaykitContactLists = .shared
    ) {
        self.wallet = wallet
        self.denyListRead = denyListRead
        self.lists = lists
    }

    func contacts() async throws -> [PaykitContactEntry] {
        let wallet = try await openWallet()
        let changes = await lists.contactChanges
        let entries = try await Self.contacts(in: allowList(wallet))
        await lists.contactsRead(entries, of: wallet, asOf: changes)
        return entries
    }

    /// The saved contacts the user didn't block.
    static func contacts(in list: AllowList) throws -> [PaykitContactEntry] {
        let denied = Set(list.deny)
        return try list.peers
            .filter { $0.kept && !denied.contains($0.pubky) }
            .map { try PaykitContactEntry(publicKey: publicKey($0.pubky), hasReplyGrant: $0.reply != nil) }
    }

    func saveContact(publicKey: String) async throws {
        let peer = try Self.peer(publicKey)
        let wallet = try await openWallet()
        let denied = try await allowList(wallet).deny
        if denied.contains(peer) {
            try await wallet.unblock(peer: peer)
            denyListRead(Set(denied).subtracting([peer]), wallet as AnyObject)
        }
        try await wallet.keepPeer(peer: peer)
        await lists.contactSaved(publicKey)
    }

    func saveContactUnlessBlocked(publicKey: String, isDeleted: @escaping @Sendable () -> Bool) async throws -> Bool {
        let peer = try Self.peer(publicKey)
        let wallet = try await openWallet()
        return try await turns.run {
            guard !isDeleted(), try await !allowList(wallet).deny.contains(peer) else { return false }
            try await wallet.keepPeer(peer: peer)
            await lists.contactSaved(publicKey)
            return true
        }
    }

    /// Takes the payment list back, then removes the reply grant and, last, the kept peer, each only when it applies: a
    /// delete cut short leaves the contact listed, so deleting it again finishes it.
    func removeContact(publicKey: String) async throws {
        let peer = try Self.peer(publicKey)
        let wallet = try await openWallet()
        try await turns.run {
            await lists.contactRemoved(publicKey, wallet: wallet)
            do {
                let allowed = try await allowList(wallet).peers.first { $0.pubky == peer }
                if allowed?.reply != nil {
                    try await wallet.removeReply(peer: peer)
                }
                if allowed?.kept == true {
                    try await wallet.removeKeptPeer(peer: peer)
                }
            } catch {
                // Still a contact, so they get a new list.
                await lists.contactSaved(publicKey)
                throw error
            }
        }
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
    }

    private func allowList(_ wallet: PaykitContactsWallet) async throws -> AllowList {
        let list = try await wallet.allowList()
        denyListRead(Set(list.deny), wallet as AnyObject)
        return list
    }

    private func openWallet() async throws -> PaykitContactsWallet {
        guard let wallet = await wallet() else { throw PaykitContactsError.walletUnavailable }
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
