@testable import Bitkit
import BitkitCore
import os
import Paykit
import XCTest

/// Changes of a user who stays signed in.
extension PaykitContactsHost {
    func saveContact(publicKey: String) async throws {
        try await saveContact(publicKey: publicKey) { true }
    }

    func removeContact(publicKey: String) async throws {
        try await removeContact(publicKey: publicKey, isStillCurrent: { true }, willRemove: {})
    }
}

final class PaykitWalletContactsTests: XCTestCase {
    private enum Call: Equatable {
        case allowList, keep(Data), removeKept(Data), removeReply(Data), block(Data), unblock(Data), withdrawList(Data)
        case keepMany([Data]), removeMany([Data])
    }

    private actor FakeWallet: PaykitContactsWallet {
        var list: AllowList
        private(set) var calls: [Call] = []

        init(peers: [AllowedPeer] = [], deny: [Data] = []) {
            list = AllowList(peers: peers, deny: deny, flagged: [], inviteCodes: [])
        }

        private var whileListing: (@Sendable () async -> Void)?

        /// `change` happens before the next list arrives, which doesn't show it.
        func setWhileListing(_ change: @escaping @Sendable () async -> Void) {
            whileListing = change
        }

        func allowList() async throws -> AllowList {
            calls.append(.allowList)
            let (list, change) = (list, whileListing)
            whileListing = nil
            await change?()
            return list
        }

        private var removeManyError: WalletError?

        func set(removeManyError: WalletError) {
            self.removeManyError = removeManyError
        }

        func removePeers(peers: [Data]) async throws -> [PeerAnswer] {
            calls.append(.removeMany(peers))
            return peers.map { PeerAnswer(peer: $0, error: removeManyError) }
        }

        private var saveDelay: Duration?

        func set(saveDelay: Duration) {
            self.saveDelay = saveDelay
        }

        func keepPeer(peer: Data) async throws {
            if let saveDelay {
                try await Task.sleep(for: saveDelay)
            }
            calls.append(.keep(peer))
        }

        func keepPeers(peers: [Data]) async throws -> [PeerAnswer] {
            calls.append(.keepMany(peers))
            return peers.map { PeerAnswer(peer: $0, error: nil) }
        }

        private var removalError: Error?

        func set(removalError: Error) {
            self.removalError = removalError
        }

        func removeKeptPeer(peer: Data) async throws {
            calls.append(.removeKept(peer))
            if let removalError {
                throw removalError
            }
        }

        func removeReply(peer: Data) async throws {
            calls.append(.removeReply(peer))
        }

        func block(peer: Data) async throws {
            calls.append(.block(peer))
            if let removalError {
                throw removalError
            }
        }

        private var unblockError: Error?

        func set(unblockError: Error?) {
            self.unblockError = unblockError
        }

        func unblock(peer: Data) async throws {
            calls.append(.unblock(peer))
            if let unblockError {
                throw unblockError
            }
        }

        func withdrawListFrom(recipient: Data) async throws {
            calls.append(.withdrawList(recipient))
        }
    }

    private struct Key {
        let publicKey: String
        let bytes: Data
    }

    override func setUpWithError() throws {
        try super.setUpWithError()
        try isolatePaykitStorage()
    }

    /// Real keys, derived from secrets, since not every 32 bytes are a valid Pubky public key.
    private func key(_ seed: UInt8) throws -> Key {
        let raw = try BitkitCore.pubkyPublicKeyFromSecret(secretKeyHex: String(repeating: String(format: "%02x", seed), count: 32))
        let publicKey = try BitkitCore.normalizePubkyPublicKey(value: raw)
        return try Key(publicKey: publicKey, bytes: BitkitCore.pubkyPublicKeyToBytes(value: publicKey))
    }

    private func contacts(_ wallet: some PaykitContactsWallet, subscriptionEnds: [Date?] = []) -> PaykitWalletContacts {
        PaykitWalletContacts(wallet: { wallet }, subscriptionEnds: { _ in subscriptionEnds })
    }

    private let reply = ReplyGrant(origin: .app(appId: Data(repeating: 1, count: 16)), atMs: 1, lastUsedMs: nil)

    func testTheBackgroundWaitsForAContactBeingSaved() async throws {
        let wallet = FakeWallet()
        await wallet.set(saveDelay: .milliseconds(100))
        let (contacts, contact) = try (contacts(wallet), key(3))
        let saving = Task { try await contacts.saveContact(publicKey: contact.publicKey) }
        try await Task.sleep(for: .milliseconds(30))

        await contacts.changesEnded()

        let calls = await wallet.calls
        XCTAssertTrue(calls.contains(.keep(contact.bytes)))
        try await saving.value
    }

    /// It could note the contact in a file that a wipe removed meanwhile.
    func testAWalletThatClosesWaitsForAContactBeingSaved() async throws {
        let wallet = ListsWallet()
        let (contacts, contact) = try (contacts(wallet), key(3))
        let keeping = expectation(description: "The contact is being kept")
        await wallet.holdNextKeep { keeping.fulfill() }
        let saving = Task { try await contacts.saveContact(publicKey: contact.publicKey) }
        await fulfillment(of: [keeping], timeout: 5)

        let isKept = OSAllocatedUnfairLock(initialState: false)
        let closing = Task {
            await PaykitWalletService.drain(contacts: contacts)
            return isKept.withLock { $0 }
        }
        try await Task.sleep(for: .milliseconds(50))
        isKept.withLock { $0 = true }
        await wallet.releaseKeep()

        let waited = await closing.value
        XCTAssertTrue(waited)
        try await saving.value
    }

    /// Paykit may have removed them all the same, and a second removal finds nothing left to remove.
    func testARemovalWithoutAnAnswerIsNotedAndARefusedOneIsNot() async throws {
        let (removed, blocked) = try (key(1), key(2))
        let wallet = FakeWallet(peers: [removed, blocked].map { AllowedPeer(pubky: $0.bytes, kept: true, reply: nil) })
        let gone = OSAllocatedUnfairLock(initialState: [Data]())
        let contacts = PaykitWalletContacts(
            wallet: { wallet }, subscriptionEnds: { _ in [] }, contactGone: { peer, isUnsent in
                XCTAssertTrue(isUnsent)
                gone.withLock { $0.append(peer) }
            }
        )
        func removeBoth(failing error: WalletError) async {
            await wallet.set(removalError: error)
            do {
                try await contacts.removeContact(publicKey: removed.publicKey)
                XCTFail("The removal failed")
            } catch {}
            do {
                try await contacts.blockContact(publicKey: blocked.publicKey, evenIfSaved: { true }, isStillCurrent: { true })
                XCTFail("The block failed")
            } catch {}
        }

        await removeBoth(failing: .RetryLater(failure: PaykitFakeFailure(code: "transport_offline")))
        XCTAssertEqual(gone.withLock { $0 }, [])

        for error in [
            WalletError.OutcomeUnknown(failure: PaykitFakeFailure(code: "transport_no_answer")),
            .RetryLater(failure: PaykitFakeFailure(code: "transport_offline", keptBatch: Data([1]))),
        ] {
            gone.withLock { $0 = [] }
            await removeBoth(failing: error)
            XCTAssertEqual(gone.withLock { $0 }, [removed.bytes, blocked.bytes], "\(error)")
        }
    }

    func testTheAutomaticPaymentsAreToldOfWhoIsRemovedAndSaved() async throws {
        let (contact, answered) = try (key(1), key(2))
        // Nothing is left of the second but the grant to answer what was sent to them.
        let wallet = FakeWallet(peers: [
            AllowedPeer(pubky: contact.bytes, kept: true, reply: nil), AllowedPeer(pubky: answered.bytes, kept: false, reply: reply),
        ])
        let told = OSAllocatedUnfairLock(initialState: [String]())
        let contacts = PaykitWalletContacts(
            wallet: { wallet }, subscriptionEnds: { _ in [] },
            contactGone: { peer, isUnsent in
                XCTAssertFalse(isUnsent)
                told.withLock { $0.append("gone \(peer.hex)") }
            },
            contactKept: { peer in told.withLock { $0.append("kept \(peer.hex)") } },
            requestsLeft: { publicKey in
                let calls = await wallet.calls
                XCTAssertFalse(calls.contains { $0 != .allowList }, "Before anything is removed")
                told.withLock { $0.append("left \(publicKey)") }
            }
        )

        try await contacts.removeContact(publicKey: answered.publicKey)
        let gone = "gone \(answered.bytes.hex)"
        XCTAssertEqual(told.withLock { $0 }, ["left \(answered.publicKey)", gone, gone], "Once the grant went, and at the end")

        told.withLock { $0 = [] }
        try await contacts.saveContact(publicKey: answered.publicKey)
        XCTAssertEqual(told.withLock { $0 }, ["gone \(answered.bytes.hex)", "kept \(answered.bytes.hex)"], "They weren't a contact")

        told.withLock { $0 = [] }
        try await contacts.saveContact(publicKey: contact.publicKey)
        _ = try await contacts.saveContactUnlessBlocked(publicKey: contact.publicKey, isDeleted: { false }, isStillCurrent: { true })
        XCTAssertEqual(told.withLock { $0 }, ["kept \(contact.bytes.hex)", "kept \(contact.bytes.hex)"], "They were one all along")
    }

    func testManyAreRemovedInOneCallWithOnlyThoseTheWalletKeeps() async throws {
        let (contact, answered, gone) = try (key(1), key(2), key(3))
        let wallet = FakeWallet(peers: [
            AllowedPeer(pubky: contact.bytes, kept: true, reply: nil), AllowedPeer(pubky: answered.bytes, kept: false, reply: reply),
        ])
        let contacts = PaykitWalletContacts(wallet: { wallet }, subscriptionEnds: { _ in [] })

        let failures = await contacts.removeContacts(
            publicKeys: [contact, answered, gone].map(\.publicKey), isStillCurrent: { true }, willRemove: { _ in }
        )

        XCTAssertTrue(failures.isEmpty)
        let calls = await wallet.calls
        let changes = calls.filter { call in
            if case .withdrawList = call {
                return false
            }
            return true
        }
        XCTAssertEqual(changes, [.allowList, .removeMany([contact.bytes, answered.bytes])], "One call, and none for who is gone")
    }

    /// Of many, more errors leave open whether the contact was removed than of one.
    func testARemovalOfManyIsNotedAlsoWhereTheWalletCouldNotTell() async throws {
        let contact = try key(1)
        let wallet = FakeWallet(peers: [AllowedPeer(pubky: contact.bytes, kept: true, reply: nil)])
        let gone = OSAllocatedUnfairLock(initialState: [Data]())
        let contacts = PaykitWalletContacts(
            wallet: { wallet }, subscriptionEnds: { _ in [] }, contactGone: { peer, isUnsent in
                XCTAssertTrue(isUnsent)
                gone.withLock { $0.append(peer) }
            }
        )
        let failure = PaykitFakeFailure(code: "transport_no_answer")
        let cases: [(WalletError, Bool)] = [
            (.OutcomeUnknown(failure: failure), true), (.Storage(failure: .Unknown), true), (.Recovery(failure: failure), true),
            (.Closed, true), (.RetryLater(failure: failure), false),
        ]
        for (error, mayBeRemoved) in cases {
            gone.withLock { $0 = [] }
            await wallet.set(removeManyError: error)

            let failures = await contacts.removeContacts(
                publicKeys: [contact.publicKey], isStillCurrent: { true }, willRemove: { _ in }
            )

            XCTAssertEqual(failures.count, 1)
            XCTAssertEqual(gone.withLock { $0 }, mayBeRemoved ? [contact.bytes] : [], "\(error)")
        }
    }

    func testSaveKeepsThePeerThenUnblocksOnlyADeniedOne() async throws {
        let denied = try key(1)
        let other = try key(2)
        let wallet = FakeWallet(deny: [denied.bytes])

        try await contacts(wallet).saveContact(publicKey: denied.publicKey)
        try await contacts(wallet).saveContact(publicKey: other.publicKey)

        let calls = await wallet.calls
        XCTAssertEqual(calls, [
            .allowList, .keep(denied.bytes), .unblock(denied.bytes),
            .allowList, .keep(other.bytes),
        ])
    }

    func testARunThatSavesManyReadsTheListOnceForThoseItDidNotList() async throws {
        let (contact, blocked, first, second) = try (key(1), key(2), key(3), key(4))
        let wallet = FakeWallet(peers: [AllowedPeer(pubky: contact.bytes, kept: true, reply: nil)], deny: [blocked.bytes])
        let told = OSAllocatedUnfairLock(initialState: [String]())
        let contacts = PaykitWalletContacts(
            wallet: { wallet }, subscriptionEnds: { _ in [] },
            contactGone: { peer, _ in told.withLock { $0.append("gone \(peer.hex)") } },
            contactKept: { _ in }
        )

        let listed = try await contacts.keptOrBlocked()
        XCTAssertEqual(listed, [contact.publicKey, blocked.publicKey])
        for new in [first, second] {
            try await contacts.saveNewContact(publicKey: new.publicKey) { true }
        }
        try await contacts.saveContact(publicKey: blocked.publicKey)

        let calls = await wallet.calls
        XCTAssertEqual(calls, [
            .allowList, .keep(first.bytes), .keep(second.bytes),
            .allowList, .keep(blocked.bytes), .unblock(blocked.bytes),
        ])
        XCTAssertEqual(told.withLock { $0 }, [first, second, blocked].map { "gone \($0.bytes.hex)" })

        // Many at once: one call keeps all, and none is removed again.
        let people = try (11 ... 19).map { try key($0) }
        let failures = await contacts.saveContacts(publicKeys: people.map(\.publicKey), new: Set(people.map(\.publicKey))) { true }
        XCTAssertTrue(failures.isEmpty)
        let later = await wallet.calls.dropFirst(calls.count)
        XCTAssertEqual(Array(later), [.keepMany(people.map(\.bytes))])

        // A new one the list says is blocked was blocked since the run began, and stays blocked.
        let before = await wallet.calls.count
        let mixed = try [key(20), blocked]
        let kept = await contacts.saveContacts(publicKeys: mixed.map(\.publicKey), new: Set(mixed.map(\.publicKey).suffix(1))) { true }
        XCTAssertTrue(kept.isEmpty)
        let last = await wallet.calls.dropFirst(before)
        XCTAssertEqual(Array(last), [.allowList, .keepMany(mixed.map(\.bytes))])
    }

    func testABlockedPeerPaykitCantUnblockNowIsUnblockedByTheNextSave() async throws {
        let denied = try key(1)
        let wallet = FakeWallet(peers: [AllowedPeer(pubky: denied.bytes, kept: true, reply: nil)], deny: [denied.bytes])
        await wallet.set(unblockError: WalletError.RetryLater(failure: PaykitFakeFailure(code: "floor_unreadable")))
        let contacts = contacts(wallet)

        do {
            try await contacts.saveContact(publicKey: denied.publicKey)
            XCTFail("They are blocked still")
        } catch {
            XCTAssertEqual(LocalizationHelper.inEnglish { AppViewModel.toastDescription(for: error) }, "Please try again.")
        }
        let listed = try await contacts.contacts()
        XCTAssertEqual(listed, [])

        await wallet.set(unblockError: nil)
        try await contacts.saveContact(publicKey: denied.publicKey)
        let unblocks = await wallet.calls.filter { $0 == .unblock(denied.bytes) }
        XCTAssertEqual(unblocks.count, 2)
    }

    func testASaveOrRemovalOverASignOutTouchesNoOtherWallet() async throws {
        let peer = try key(1)
        let other = FakeWallet(peers: [AllowedPeer(pubky: peer.bytes, kept: true, reply: reply)])
        let isSignedIn = OSAllocatedUnfairLock(initialState: true)
        let host = PaykitWalletContacts(wallet: {
            isSignedIn.withLock { $0 = false }
            return other
        })

        for change in [
            { try await host.saveContact(publicKey: peer.publicKey) { isSignedIn.withLock { $0 } } },
            { try await host.removeContact(publicKey: peer.publicKey) { isSignedIn.withLock { $0 } } },
        ] {
            isSignedIn.withLock { $0 = true }
            do {
                try await change()
                XCTFail("Another identity's wallet opened meanwhile")
            } catch PubkyServiceError.identityChanged {}
        }

        let calls = await other.calls
        XCTAssertEqual(calls, [])
    }

    func testASaveTheUserDidNotPickLeavesABlockedPeerBlocked() async throws {
        let denied = try key(1)
        let other = try key(2)
        let wallet = FakeWallet(deny: [denied.bytes])

        let savedDenied = try await contacts(wallet).saveContactUnlessBlocked(
            publicKey: denied.publicKey,
            isDeleted: { false },
            isStillCurrent: { true }
        )
        let savedOther = try await contacts(wallet).saveContactUnlessBlocked(
            publicKey: other.publicKey,
            isDeleted: { false },
            isStillCurrent: { true }
        )

        XCTAssertFalse(savedDenied)
        XCTAssertTrue(savedOther)
        let calls = await wallet.calls
        XCTAssertEqual(calls, [.allowList, .allowList, .keep(other.bytes)])
    }

    /// Applies each write to its lists and admits a sender as Dispatch does: a kept peer or a reply grant admits, and a
    /// block overrides both. Fails the first keep with `failsFirstKeep`, as a dropped connection would, and the next
    /// removal after `failNextRemoval`.
    private actor ListsWallet: PaykitContactsWallet {
        struct Failed: Error {}
        private var failsNextKeep: Bool
        private var failsNextRemoval = false
        private var onKeep: (() -> Void)?
        private var heldKeep: CheckedContinuation<Void, Never>?
        private var onRemoval: (() -> Void)?
        private var heldRemoval: CheckedContinuation<Void, Never>?
        private var kept: Set<Data>
        private var granted: Set<Data> = []
        private var denied: Set<Data>

        init(kept: Set<Data> = [], denied: Set<Data> = [], failsFirstKeep: Bool = false) {
            self.kept = kept
            self.denied = denied
            failsNextKeep = failsFirstKeep
        }

        /// Holds the next keep, which calls `onKeep`, until `releaseKeep`.
        func holdNextKeep(onKeep: @escaping @Sendable () -> Void) {
            self.onKeep = onKeep
        }

        func releaseKeep() {
            heldKeep?.resume()
            heldKeep = nil
        }

        /// Holds the next removal, which calls `onRemoval`, until `releaseRemoval`.
        func holdNextRemoval(onRemoval: @escaping @Sendable () -> Void) {
            self.onRemoval = onRemoval
        }

        func releaseRemoval() {
            heldRemoval?.resume()
            heldRemoval = nil
        }

        func failNextRemoval() {
            failsNextRemoval = true
        }

        /// A message to the peer grants it replies, as Dispatch adds with the send.
        func send(to peer: Data) {
            granted.insert(peer)
        }

        func admits(_ peer: Data) -> Bool {
            (kept.contains(peer) || granted.contains(peer)) && !denied.contains(peer)
        }

        func allowList() async throws -> AllowList {
            let peers = kept.union(granted).map { peer in
                AllowedPeer(
                    pubky: peer,
                    kept: kept.contains(peer),
                    reply: granted.contains(peer) ? ReplyGrant(origin: .app(appId: Data(repeating: 1, count: 16)), atMs: 1, lastUsedMs: nil) : nil
                )
            }
            return AllowList(peers: peers, deny: Array(denied), flagged: [], inviteCodes: [])
        }

        func keepPeer(peer: Data) async throws {
            if failsNextKeep {
                failsNextKeep = false
                throw Failed()
            }
            if let onKeep {
                self.onKeep = nil
                await withCheckedContinuation {
                    heldKeep = $0
                    onKeep()
                }
            }
            kept.insert(peer)
        }

        func removeKeptPeer(peer: Data) async throws {
            if failsNextRemoval {
                failsNextRemoval = false
                throw Failed()
            }
            if let onRemoval {
                self.onRemoval = nil
                await withCheckedContinuation {
                    heldRemoval = $0
                    onRemoval()
                }
            }
            kept.remove(peer)
        }

        func removeReply(peer: Data) async throws {
            granted.remove(peer)
        }

        func block(peer: Data) async throws {
            denied.insert(peer)
        }

        func unblock(peer: Data) async throws {
            denied.remove(peer)
        }

        func withdrawListFrom(recipient _: Data) async throws {}
    }

    private func assertContact(
        _ peer: Key,
        isListedAndAdmitted expected: Bool,
        in wallet: ListsWallet,
        _ message: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let isListed = try await contacts(wallet).contacts().contains { $0.publicKey == peer.publicKey }
        let isAdmitted = await wallet.admits(peer.bytes)
        XCTAssertEqual(isListed, expected, "listed: \(message)", file: file, line: line)
        XCTAssertEqual(isAdmitted, expected, "admitted: \(message)", file: file, line: line)
    }

    func testAContactIsAdmittedWheneverItIsListed() async throws {
        let peer = try key(1)
        let wallet = ListsWallet()
        let host = contacts(wallet)

        try await host.saveContact(publicKey: peer.publicKey)
        try await assertContact(peer, isListedAndAdmitted: true, in: wallet, "saved")
        try await host.removeContact(publicKey: peer.publicKey)
        try await assertContact(peer, isListedAndAdmitted: false, in: wallet, "deleted")
        try await host.saveContact(publicKey: peer.publicKey)
        try await assertContact(peer, isListedAndAdmitted: true, in: wallet, "added again")
    }

    func testABlockedPeerIsNeitherListedNorAdmittedUntilTheUserAddsIt() async throws {
        let peer = try key(1)
        let wallet = ListsWallet(denied: [peer.bytes])

        let saved = try await contacts(wallet).saveContactUnlessBlocked(
            publicKey: peer.publicKey,
            isDeleted: { false },
            isStillCurrent: { true }
        )
        XCTAssertFalse(saved)
        try await assertContact(peer, isListedAndAdmitted: false, in: wallet, "blocked")

        try await contacts(wallet).saveContact(publicKey: peer.publicKey)
        try await assertContact(peer, isListedAndAdmitted: true, in: wallet, "added")
    }

    func testAContactWithoutAReplyGrantAsAfterARestoreIsAdmitted() async throws {
        let peer = try key(1)

        try await assertContact(peer, isListedAndAdmitted: true, in: ListsWallet(kept: [peer.bytes]), "kept by an earlier installation")
    }

    func testAContactSavedWithoutTheWalletIsNotListedSoItCanBeAddedLater() async throws {
        let peer = try key(1)
        let wallet = ListsWallet()

        do {
            try await PaykitWalletContacts(wallet: { nil }).saveContact(publicKey: peer.publicKey)
            XCTFail("expected walletUnavailable")
        } catch {
            XCTAssertEqual(error as? PaykitContactsError, .walletUnavailable)
        }
        try await assertContact(peer, isListedAndAdmitted: false, in: wallet, "saved before the wallet opened")

        try await contacts(wallet).saveContact(publicKey: peer.publicKey)
        try await assertContact(peer, isListedAndAdmitted: true, in: wallet, "added once it opened")
    }

    func testASaveCutShortListsNoContactUntilItsRetryFinishesIt() async throws {
        let peer = try key(1)
        let wallet = ListsWallet(failsFirstKeep: true)
        let host = contacts(wallet)

        do {
            try await host.saveContact(publicKey: peer.publicKey)
            XCTFail("The failed keep is reported")
        } catch is ListsWallet.Failed {}
        try await assertContact(peer, isListedAndAdmitted: false, in: wallet, "A listed contact can't be added again, and an import skips it")

        try await host.saveContact(publicKey: peer.publicKey)
        try await assertContact(peer, isListedAndAdmitted: true, in: wallet, "saved again")
    }

    func testABlockedPeerStaysBlockedWhenSavingItFails() async throws {
        let peer = try key(1)
        let wallet = ListsWallet(denied: [peer.bytes], failsFirstKeep: true)
        let host = PaykitWalletContacts(wallet: { wallet })

        do {
            try await host.saveContact(publicKey: peer.publicKey)
            XCTFail("The failed keep is reported")
        } catch is ListsWallet.Failed {}
        let denied = try await wallet.allowList().deny
        XCTAssertEqual(denied, [peer.bytes])

        try await host.saveContact(publicKey: peer.publicKey)
        try await assertContact(peer, isListedAndAdmitted: true, in: wallet, "saved again")
    }

    func testTheDeletedContactsAreKnownByThePeerPaykitListsToo() throws {
        let (contact, other, owner) = try (key(1), key(2), key(3))
        let deleted = try DeletedContacts(defaults: makeIsolatedDefaults())
        try deleted.add(contact.publicKey, of: owner.publicKey)

        XCTAssertTrue(deleted.contains(contact.bytes, of: owner.publicKey))
        XCTAssertFalse(deleted.contains(other.bytes, of: owner.publicKey))
        XCTAssertFalse(deleted.contains(contact.bytes, of: other.publicKey), "Another identity's")
    }

    func testASellerDeletedWhileTheShopImportSavesItIsRemovedByThatDelete() async throws {
        let (seller, owner) = try (key(1), key(2))
        for failsRemoval in [false, true] {
            let wallet = ListsWallet()
            let host = contacts(wallet)
            let deleted = try DeletedContacts(defaults: makeIsolatedDefaults())
            let saving = expectation(description: "import saves the seller")
            await wallet.holdNextKeep { saving.fulfill() }
            let save = ShopContactImporter.saveContacts(to: host, deleted: deleted, readDeletions: {})
            let importing = Task { try await save([seller.publicKey], owner.publicKey) { true } }
            await fulfillment(of: [saving], timeout: 5)

            // The user added the seller meanwhile and deletes it.
            try deleted.add(seller.publicKey, of: owner.publicKey)
            let removal = Task { try await host.removeContact(publicKey: seller.publicKey) }
            try await Task.sleep(for: .milliseconds(100))
            if failsRemoval {
                await wallet.failNextRemoval()
            }
            await wallet.releaseKeep()
            _ = await importing.result

            do {
                try await removal.value
                XCTAssertFalse(failsRemoval, "A seller that stays is a delete that failed, which the user can repeat")
            } catch is ListsWallet.Failed {
                XCTAssertTrue(failsRemoval)
                try await assertContact(seller, isListedAndAdmitted: true, in: wallet, "delete failed")
                try await host.removeContact(publicKey: seller.publicKey)
            }
            try await assertContact(seller, isListedAndAdmitted: false, in: wallet, "deleted")
        }
    }

    func testAContactAddedWhileTheirRemovalRunsIsAContactOnceBothEnded() async throws {
        let peer = try key(1)
        let wallet = ListsWallet(kept: [peer.bytes])
        let host = contacts(wallet)
        let removing = expectation(description: "The removal reached the wallet")
        await wallet.holdNextRemoval { removing.fulfill() }
        let removal = Task { try await host.removeContact(publicKey: peer.publicKey) }
        await fulfillment(of: [removing], timeout: 5)

        let save = Task { try await host.saveContact(publicKey: peer.publicKey) }
        try await Task.sleep(for: .milliseconds(100))
        await wallet.releaseRemoval()
        try await removal.value
        try await save.value

        try await assertContact(peer, isListedAndAdmitted: true, in: wallet, "added after the removal began")
    }

    func testADeletedContactTheUserPaidCannotWriteAnyMore() async throws {
        let peer = try key(1)
        let wallet = ListsWallet()
        let host = contacts(wallet)
        try await host.saveContact(publicKey: peer.publicKey)
        await wallet.send(to: peer.bytes)

        try await host.removeContact(publicKey: peer.publicKey)
        try await assertContact(peer, isListedAndAdmitted: false, in: wallet, "Neither the kept reason nor the reply grant is left")
    }

    func testActiveSubscriptionPreventsDeletionUntilItEnds() async throws {
        let peer = try key(1)
        let early = Date(timeIntervalSince1970: 4_070_908_800)
        let late = early.addingTimeInterval(86400)
        let cases: [(ends: [Date?], expected: Date?)] = [
            ([nil], nil), ([late], late), ([early, nil], nil), ([early, late], late),
        ]
        for testCase in cases {
            let wallet = FakeWallet(peers: [AllowedPeer(pubky: peer.bytes, kept: true, reply: reply)])
            do {
                try await contacts(wallet, subscriptionEnds: testCase.ends).removeContact(publicKey: peer.publicKey)
                XCTFail("Expected active subscription to prevent deletion")
            } catch {
                XCTAssertEqual(error as? PaykitContactsError, .activeSubscription(endsAt: testCase.expected), "The date needs every end")
            }
            let refused = await wallet.calls
            XCTAssertTrue(refused.isEmpty, "The contact is left as it is")

            try await contacts(wallet).removeContact(publicKey: peer.publicKey)
            let calls = await wallet.calls
            XCTAssertEqual(calls, [.withdrawList(peer.bytes), .allowList, .removeReply(peer.bytes), .removeKept(peer.bytes)])
        }
    }

    func testRemoveTakesTheListBackThenDropsTheReplyAndTheKeptPeerLastAndBlocksNobody() async throws {
        let peer = try key(1)
        let wallet = FakeWallet(peers: [AllowedPeer(pubky: peer.bytes, kept: true, reply: reply)])

        try await contacts(wallet).removeContact(publicKey: peer.publicKey)

        let calls = await wallet.calls
        XCTAssertEqual(calls, [.withdrawList(peer.bytes), .allowList, .removeReply(peer.bytes), .removeKept(peer.bytes)])
    }

    func testRemoveCallsOnlyWhatThePeerHolds() async throws {
        let kept = try key(1)
        let blocked = try key(2)
        let wallet = FakeWallet(peers: [AllowedPeer(pubky: kept.bytes, kept: true, reply: nil)], deny: [blocked.bytes])

        try await contacts(wallet).removeContact(publicKey: kept.publicKey)
        try await contacts(wallet).removeContact(publicKey: blocked.publicKey)

        let calls = await wallet.calls
        XCTAssertEqual(calls, [
            .withdrawList(kept.bytes), .allowList, .removeKept(kept.bytes), .withdrawList(blocked.bytes), .allowList,
        ])
    }

    func testOnlyAPersonNeitherBlockedNorSavedByTheUserIsBlocked() async throws {
        let (blocked, saved, replyOnly, unknown) = try (key(1), key(2), key(3), key(4))
        let wallet = FakeWallet(
            peers: [AllowedPeer(pubky: saved.bytes, kept: true, reply: nil), AllowedPeer(pubky: replyOnly.bytes, kept: false, reply: reply)],
            deny: [blocked.bytes]
        )
        let changes = OSAllocatedUnfairLock(initialState: 0)
        let host = PaykitWalletContacts(wallet: { wallet }, denyListChanged: { changes.withLock { $0 += 1 } })

        for person in [blocked, saved, replyOnly, unknown] {
            try await host.blockContact(publicKey: person.publicKey, evenIfSaved: { false }, isStillCurrent: { true })
        }
        try await host.blockContact(publicKey: saved.publicKey, evenIfSaved: { true }, isStillCurrent: { true })

        let calls = await wallet.calls
        XCTAssertEqual(
            calls.filter { $0 != .allowList },
            [.block(replyOnly.bytes), .block(unknown.bytes), .withdrawList(saved.bytes), .block(saved.bytes)],
            "Somebody saved may hold a payment list, which is taken back first"
        )
        XCTAssertEqual(changes.withLock { $0 }, 3, "The request lists follow each block at once")
    }

    /// Fails `removeReply`, as a dropped connection would.
    private actor FailingReplyRemovalWallet: PaykitContactsWallet {
        struct Failed: Error {}
        var list: AllowList

        init(peer: AllowedPeer) {
            list = AllowList(peers: [peer], deny: [], flagged: [], inviteCodes: [])
        }

        func allowList() async throws -> AllowList {
            list
        }

        func keepPeer(peer _: Data) async throws {}
        func block(peer _: Data) async throws {}
        func unblock(peer _: Data) async throws {}
        func withdrawListFrom(recipient _: Data) async throws {}

        func removeKeptPeer(peer: Data) async throws {
            list.peers.removeAll { $0.pubky == peer }
        }

        func removeReply(peer _: Data) async throws {
            throw Failed()
        }
    }

    func testARemovalThatFailsPartwayKeepsThePeerListedForAnotherDelete() async throws {
        let peer = try key(1)
        let wallet = FailingReplyRemovalWallet(peer: AllowedPeer(pubky: peer.bytes, kept: true, reply: reply))

        do {
            try await contacts(wallet).removeContact(publicKey: peer.publicKey)
            XCTFail("The failed reply removal is reported")
        } catch is FailingReplyRemovalWallet.Failed {}

        let listed = try await contacts(wallet).contacts().contains { $0.publicKey == peer.publicKey }
        XCTAssertTrue(listed, "The peer stays listed, so the delete can run again")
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

        let told = OSAllocatedUnfairLock(initialState: [Set<Data>]())
        let contacts = PaykitWalletContacts(
            wallet: { wallet }, subscriptionEnds: { _ in [] }, contactsRead: { peers in told.withLock { $0.append(peers) } }
        )

        let entries = try await contacts.contacts()

        XCTAssertEqual(entries, [
            PaykitContactEntry(publicKey: first.publicKey, hasReplyGrant: false),
            PaykitContactEntry(publicKey: last.publicKey, hasReplyGrant: true),
        ])
        XCTAssertEqual(told.withLock { $0 }, [[first.bytes, last.bytes]], "The automatic payments are told of the same")
        XCTAssertTrue(first.publicKey.hasPrefix("pubky"))
    }

    func testTheAutomaticPaymentsAreToldOnlyOfTheContactsThatAreThereNow() async throws {
        let (contact, other) = try (key(1), key(2))
        for isClosed in [false, true] {
            let peers = [contact, other].map { AllowedPeer(pubky: $0.bytes, kept: true, reply: nil) }
            let (wallet, next) = (FakeWallet(peers: peers), FakeWallet())
            let open = OSAllocatedUnfairLock(initialState: wallet)
            let told = OSAllocatedUnfairLock(initialState: [Set<Data>]())
            let contacts = PaykitWalletContacts(
                wallet: { open.withLock { $0 } }, subscriptionEnds: { _ in [] }, contactGone: { _, _ in },
                contactsRead: { peers in told.withLock { $0.append(peers) } }, requestsLeft: { _ in }
            )
            await wallet.setWhileListing {
                if isClosed {
                    open.withLock { $0 = next }
                } else {
                    try? await contacts.removeContact(publicKey: contact.publicKey)
                }
            }

            let entries = try await contacts.contacts()

            XCTAssertEqual(entries.count, 2)
            XCTAssertEqual(told.withLock { $0 }, [], "closed: \(isClosed)")
            _ = try await contacts.contacts()
            XCTAssertEqual(told.withLock { $0.count }, 1, "closed: \(isClosed)")
        }
    }

    func testEveryCallNeedsTheOpenWallet() async throws {
        let unavailable = PaykitWalletContacts(wallet: { nil })
        let publicKey = try key(1).publicKey
        let calls: [() async throws -> Void] = [
            { _ = try await unavailable.contacts() },
            { try await unavailable.saveContact(publicKey: publicKey) },
            { try await unavailable.removeContact(publicKey: publicKey) },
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
