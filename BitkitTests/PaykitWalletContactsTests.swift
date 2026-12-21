@testable import Bitkit
import BitkitCore
import Paykit
import XCTest

final class PaykitWalletContactsTests: XCTestCase {
    private enum Call: Equatable {
        case allowList, keep(Data), removeKept(Data), removeReply(Data), block(Data), unblock(Data)
    }

    private actor FakeWallet: PaykitContactsWallet {
        var list: AllowList
        private(set) var calls: [Call] = []

        init(peers: [AllowedPeer] = [], deny: [Data] = []) {
            list = AllowList(peers: peers, deny: deny, flagged: [], inviteCodes: [])
        }

        func allowList() async throws -> AllowList {
            calls.append(.allowList)
            return list
        }

        func keepPeer(peer: Data) async throws {
            calls.append(.keep(peer))
        }

        func removeKeptPeer(peer: Data) async throws {
            calls.append(.removeKept(peer))
        }

        func removeReply(peer: Data) async throws {
            calls.append(.removeReply(peer))
        }

        func block(peer: Data) async throws {
            calls.append(.block(peer))
        }

        func unblock(peer: Data) async throws {
            calls.append(.unblock(peer))
        }

        func deny(_ peer: Data) {
            list.deny.append(peer)
        }
    }

    private struct Key {
        let publicKey: String
        let bytes: Data
    }

    /// Real keys, derived from secrets, since not every 32 bytes are a valid Pubky public key.
    private func key(_ seed: UInt8) throws -> Key {
        let raw = try BitkitCore.pubkyPublicKeyFromSecret(secretKeyHex: String(repeating: String(format: "%02x", seed), count: 32))
        let publicKey = try BitkitCore.normalizePubkyPublicKey(value: raw)
        return try Key(publicKey: publicKey, bytes: BitkitCore.pubkyPublicKeyToBytes(value: publicKey))
    }

    private func contacts(_ wallet: FakeWallet) -> PaykitWalletContacts {
        PaykitWalletContacts(wallet: { wallet })
    }

    private let reply = ReplyGrant(origin: .app(appId: Data(repeating: 1, count: 16)), atMs: 1, lastUsedMs: nil)

    func testSaveUnblocksOnlyADeniedPeerThenKeepsIt() async throws {
        let denied = try key(1)
        let other = try key(2)
        let wallet = FakeWallet(deny: [denied.bytes])

        try await contacts(wallet).saveContact(publicKey: denied.publicKey)
        try await contacts(wallet).saveContact(publicKey: other.publicKey)

        let calls = await wallet.calls
        XCTAssertEqual(calls, [
            .allowList, .unblock(denied.bytes), .keep(denied.bytes),
            .allowList, .keep(other.bytes),
        ])
    }

    func testASaveTheUserDidNotPickLeavesABlockedPeerBlocked() async throws {
        let denied = try key(1)
        let other = try key(2)
        let wallet = FakeWallet(deny: [denied.bytes])

        let savedDenied = try await contacts(wallet).saveContactUnlessBlocked(publicKey: denied.publicKey)
        let savedOther = try await contacts(wallet).saveContactUnlessBlocked(publicKey: other.publicKey)

        XCTAssertFalse(savedDenied)
        XCTAssertTrue(savedOther)
        let calls = await wallet.calls
        XCTAssertEqual(calls, [.allowList, .allowList, .keep(other.bytes)])
    }

    func testRemoveDropsTheReplyThenBlocksThenDropsTheKeptPeerLast() async throws {
        let peer = try key(1)
        let wallet = FakeWallet(peers: [AllowedPeer(pubky: peer.bytes, kept: true, reply: reply)])

        try await contacts(wallet).removeContact(publicKey: peer.publicKey)

        let calls = await wallet.calls
        XCTAssertEqual(calls, [.allowList, .removeReply(peer.bytes), .block(peer.bytes), .removeKept(peer.bytes)])
    }

    func testRemoveCallsOnlyWhatThePeerHolds() async throws {
        let kept = try key(1)
        let blocked = try key(2)
        let wallet = FakeWallet(peers: [AllowedPeer(pubky: kept.bytes, kept: true, reply: nil)], deny: [blocked.bytes])

        try await contacts(wallet).removeContact(publicKey: kept.publicKey)
        try await contacts(wallet).removeContact(publicKey: blocked.publicKey)

        let calls = await wallet.calls
        XCTAssertEqual(calls, [.allowList, .block(kept.bytes), .removeKept(kept.bytes), .allowList])
    }

    /// Applies each write to its allow list, and fails `removeReply`, or `removeKeptPeer` with `failsUnkeep`, as a dropped
    /// connection would.
    private actor FailingReplyRemovalWallet: PaykitContactsWallet {
        struct Failed: Error {}
        var list: AllowList
        let failsUnkeep: Bool

        init(peer: AllowedPeer, failsUnkeep: Bool = false) {
            list = AllowList(peers: [peer], deny: [], flagged: [], inviteCodes: [])
            self.failsUnkeep = failsUnkeep
        }

        func allowList() async throws -> AllowList {
            list
        }

        func keepPeer(peer _: Data) async throws {}
        func unblock(peer _: Data) async throws {}

        func removeKeptPeer(peer: Data) async throws {
            if failsUnkeep {
                throw Failed()
            }
            list.peers = list.peers.map { $0.pubky == peer ? AllowedPeer(pubky: peer, kept: false, reply: $0.reply) : $0 }
        }

        func removeReply(peer _: Data) async throws {
            if !failsUnkeep {
                throw Failed()
            }
        }

        func block(peer: Data) async throws {
            list.deny.append(peer)
        }
    }

    func testARemovalThatFailsPartwayKeepsThePeerListedForAnotherDelete() async throws {
        let peer = try key(1)
        let wallet = FailingReplyRemovalWallet(peer: AllowedPeer(pubky: peer.bytes, kept: true, reply: reply))

        do {
            try await PaykitWalletContacts(wallet: { wallet }).removeContact(publicKey: peer.publicKey)
            XCTFail("The failed reply removal is reported")
        } catch is FailingReplyRemovalWallet.Failed {}

        let listed = try await PaykitWalletContacts(wallet: { wallet }).contacts().contains { $0.publicKey == peer.publicKey }
        XCTAssertTrue(listed, "The peer stays listed, so the delete can run again")
    }

    func testARemovalCutShortAfterItsBlockStaysKeptForDeleteAll() async throws {
        let peer = try key(1)
        let wallet = FailingReplyRemovalWallet(peer: AllowedPeer(pubky: peer.bytes, kept: true, reply: nil), failsUnkeep: true)

        do {
            try await PaykitWalletContacts(wallet: { wallet }).removeContact(publicKey: peer.publicKey)
            XCTFail("The failed unkeep is reported")
        } catch is FailingReplyRemovalWallet.Failed {}

        let kept = try await PaykitWalletContacts(wallet: { wallet }).keptPeers()
        XCTAssertEqual(kept, [peer.publicKey], "Blocked but still kept, so deleting all contacts finishes it")
    }

    func testContactsAreKeptPeersNotDeniedInTheAllowListsOrder() async throws {
        let (first, replyOnly, denied, last) = try (key(1), key(2), key(3), key(4))
        let wallet = FakeWallet(
            peers: [
                AllowedPeer(pubky: first.bytes, kept: true, reply: nil),
                AllowedPeer(pubky: replyOnly.bytes, kept: false, reply: reply),
                AllowedPeer(pubky: denied.bytes, kept: true, reply: nil),
                AllowedPeer(pubky: last.bytes, kept: true, reply: reply),
            ],
            deny: [denied.bytes]
        )

        let entries = try await contacts(wallet).contacts()
        let blocked = try await contacts(wallet).blocked()

        XCTAssertEqual(entries, [
            PaykitContactEntry(publicKey: first.publicKey, hasReplyGrant: false),
            PaykitContactEntry(publicKey: last.publicKey, hasReplyGrant: true),
        ])
        XCTAssertTrue(first.publicKey.hasPrefix("pubky"))
        XCTAssertEqual(blocked, [denied.publicKey])
    }

    func testBlockAndUnblock() async throws {
        let peer = try key(1)
        let wallet = FakeWallet()

        try await contacts(wallet).unblock(publicKey: peer.publicKey)
        try await contacts(wallet).block(publicKey: peer.publicKey)
        await wallet.deny(peer.bytes)
        try await contacts(wallet).unblock(publicKey: peer.publicKey)

        let calls = await wallet.calls
        XCTAssertEqual(calls, [.allowList, .block(peer.bytes), .allowList, .unblock(peer.bytes)])
    }

    func testEveryCallNeedsTheOpenWallet() async throws {
        let unavailable = PaykitWalletContacts(wallet: { nil })
        let publicKey = try key(1).publicKey
        let calls: [() async throws -> Void] = [
            { _ = try await unavailable.contacts() },
            { _ = try await unavailable.blocked() },
            { try await unavailable.saveContact(publicKey: publicKey) },
            { try await unavailable.removeContact(publicKey: publicKey) },
            { try await unavailable.block(publicKey: publicKey) },
            { try await unavailable.unblock(publicKey: publicKey) },
        ]
        for call in calls {
            do {
                try await call()
                XCTFail("expected walletUnavailable")
            } catch {
                XCTAssertEqual(error as? PaykitContactsError, .walletUnavailable)
            }
        }
    }

    func testAnInvalidKeyIsRefusedBeforeTheWalletIsCalled() async {
        let wallet = FakeWallet()
        do {
            try await contacts(wallet).saveContact(publicKey: "pubkynotakey")
            XCTFail("expected invalidPublicKey")
        } catch {
            XCTAssertEqual(error as? PaykitContactsError, .invalidPublicKey)
        }
        let calls = await wallet.calls
        XCTAssertEqual(calls, [])
    }
}
