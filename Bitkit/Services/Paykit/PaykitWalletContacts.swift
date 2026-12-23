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
}

extension NativeWallet: PaykitContactsWallet {}

/// `PaykitContactsHost` on the open Paykit wallet's Dispatch allow and deny lists.
struct PaykitWalletContacts: PaykitContactsHost, LegacyPaykitImportHost {
    static let shared = PaykitWalletContacts()

    private let wallet: @Sendable () async -> PaykitContactsWallet?
    /// Told each deny list read here, so the request lists follow an unblock at once.
    private let denyListRead: @Sendable (Set<Data>, AnyObject) -> Void
    private let turns = Turns()

    init(
        wallet: @escaping @Sendable () async -> PaykitContactsWallet? = { await PaykitWalletService.shared.nativeWallet },
        denyListRead: @escaping @Sendable (Set<Data>, AnyObject) -> Void = { PaykitWalletRequests.shared.keepDenyList($0, of: $1) }
    ) {
        self.wallet = wallet
        self.denyListRead = denyListRead
    }

    func contacts() async throws -> [PaykitContactEntry] {
        let list = try await allowList(openWallet())
        let denied = Set(list.deny)
        return try list.peers
            .filter { $0.kept && !denied.contains($0.pubky) }
            .map { try PaykitContactEntry(publicKey: Self.publicKey($0.pubky), hasReplyGrant: $0.reply != nil) }
    }

    func saveContact(publicKey: String, isStillCurrent: @escaping @Sendable () async -> Bool) async throws {
        let peer = try Self.peer(publicKey)
        let wallet = try await openWallet(while: isStillCurrent)
        try await turns.run {
            let denied = try await allowList(wallet).deny
            if denied.contains(peer) {
                try await wallet.unblock(peer: peer)
                denyListRead(Set(denied).subtracting([peer]), wallet as AnyObject)
            }
            try await wallet.keepPeer(peer: peer)
        }
    }

    func saveContactUnlessBlocked(
        publicKey: String, isDeleted: @escaping @Sendable () -> Bool, isStillCurrent: @escaping @Sendable () async -> Bool
    ) async throws -> Bool {
        let peer = try Self.peer(publicKey)
        let wallet = try await openWallet(while: isStillCurrent)
        return try await turns.run {
            guard !isDeleted(), try await !allowList(wallet).deny.contains(peer) else { return false }
            try await wallet.keepPeer(peer: peer)
            return true
        }
    }

    func savedAndBlocked() async throws -> (saved: Set<String>, blocked: Set<String>) {
        let list = try await allowList(openWallet())
        let denied = Set(list.deny)
        let saved = try list.peers.filter { $0.kept && !denied.contains($0.pubky) }.map { try Self.publicKey($0.pubky) }
        return (Set(saved), Set(denied.compactMap { try? Self.publicKey($0) }))
    }

    func blockContact(
        publicKey: String, evenIfSaved: @escaping @Sendable () throws -> Bool, isStillCurrent: @escaping @Sendable () async -> Bool
    ) async throws {
        let peer = try Self.peer(publicKey)
        let wallet = try await openWallet(while: isStillCurrent)
        try await turns.run {
            let list = try await allowList(wallet)
            let isSaved = list.peers.contains { $0.pubky == peer && $0.kept }
            guard !list.deny.contains(peer), try !isSaved || evenIfSaved() else { return }
            try await wallet.block(peer: peer)
            denyListRead(Set(list.deny).union([peer]), wallet as AnyObject)
        }
    }

    /// Removes the reply grant and, last, the kept peer, each only when it applies: a delete cut short leaves the contact
    /// listed, so deleting it again finishes it.
    func removeContact(publicKey: String, isStillCurrent: @escaping @Sendable () async -> Bool) async throws {
        let peer = try Self.peer(publicKey)
        let wallet = try await openWallet(while: isStillCurrent)
        try await turns.run {
            let allowed = try await allowList(wallet).peers.first { $0.pubky == peer }
            if allowed?.reply != nil {
                try await wallet.removeReply(peer: peer)
            }
            if allowed?.kept == true {
                try await wallet.removeKeptPeer(peer: peer)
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
