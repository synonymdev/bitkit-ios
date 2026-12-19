import BitkitCore
import Foundation
import Paykit

/// The `NativeWallet` calls the contacts host makes, so the mapping can run against a fake.
protocol PaykitContactsWallet: Sendable {
    func allowList() async throws -> AllowList
    func keepPeer(peer: Data) async throws
    func allowConnect(payee: Data) async throws
    func removeKeptPeer(peer: Data) async throws
    func removeReply(peer: Data) async throws
    func block(peer: Data) async throws
    func unblock(peer: Data) async throws
}

extension NativeWallet: PaykitContactsWallet {}

/// `PaykitContactsHost` on the open Paykit wallet's Dispatch allow and deny lists.
struct PaykitWalletContacts: PaykitContactsHost {
    static let shared = PaykitWalletContacts()

    private let wallet: @Sendable () async -> PaykitContactsWallet?

    init(wallet: @escaping @Sendable () async -> PaykitContactsWallet? = { await PaykitWalletService.shared.nativeWallet }) {
        self.wallet = wallet
    }

    func contacts() async throws -> [PaykitContactEntry] {
        let list = try await openWallet().allowList()
        let denied = Set(list.deny)
        return try list.peers
            .filter { $0.kept && !denied.contains($0.pubky) }
            .map { try PaykitContactEntry(publicKey: Self.publicKey($0.pubky), hasReplyGrant: $0.reply != nil) }
    }

    func keptPeers() async throws -> [String] {
        try await openWallet().allowList().peers.filter(\.kept).map { try Self.publicKey($0.pubky) }
    }

    func blocked() async throws -> [String] {
        try await openWallet().allowList().deny.map(Self.publicKey)
    }

    func saveContact(publicKey: String) async throws {
        let peer = try Self.peer(publicKey)
        let wallet = try await openWallet()
        // A save cut short has still changed the wallet.
        defer { PaykitWalletService.markBackupChanged() }
        try await Self.unblockIfDenied(peer, in: wallet)
        try await wallet.keepPeer(peer: peer)
        try await wallet.allowConnect(payee: peer)
    }

    /// Removes the reply admission, blocks the peer, and drops it from the kept peers last, each only when it applies. A
    /// delete cut short keeps the peer kept, so deleting all contacts finishes it, as Bitkit for Android does.
    func removeContact(publicKey: String) async throws {
        let peer = try Self.peer(publicKey)
        let wallet = try await openWallet()
        let list = try await wallet.allowList()
        let allowed = list.peers.first { $0.pubky == peer }
        // A delete cut short has still changed the wallet.
        defer { PaykitWalletService.markBackupChanged() }
        if allowed?.reply != nil {
            try await wallet.removeReply(peer: peer)
        }
        if !list.deny.contains(peer) {
            try await wallet.block(peer: peer)
        }
        if allowed?.kept == true {
            try await wallet.removeKeptPeer(peer: peer)
        }
    }

    func block(publicKey: String) async throws {
        let peer = try Self.peer(publicKey)
        try await openWallet().block(peer: peer)
        PaykitWalletService.markBackupChanged()
    }

    func unblock(publicKey: String) async throws {
        let peer = try Self.peer(publicKey)
        try await Self.unblockIfDenied(peer, in: openWallet())
        PaykitWalletService.markBackupChanged()
    }

    private func openWallet() async throws -> PaykitContactsWallet {
        guard let wallet = await wallet() else { throw PaykitContactsError.walletUnavailable }
        return wallet
    }

    private static func unblockIfDenied(_ peer: Data, in wallet: PaykitContactsWallet) async throws {
        guard try await wallet.allowList().deny.contains(peer) else { return }
        try await wallet.unblock(peer: peer)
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
