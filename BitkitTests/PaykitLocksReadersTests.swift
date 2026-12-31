@testable import Bitkit
import BitkitCore
import os
import Paykit
import XCTest

final class PaykitLocksReadersTests: XCTestCase {
    private struct Offline: Error {}

    private actor FakeWallet: PaykitIdentityWallet {
        private let seller: Data
        private let blocked: Set<Data>
        private(set) var reads = 0

        init(seller: Data, blocked: Set<Data> = []) {
            self.seller = seller
            self.blocked = blocked
        }

        func identity() async throws -> Data {
            reads += 1
            return seller
        }

        func blockedCounterparties() async throws -> [Data] {
            reads += 1
            return Array(blocked)
        }
    }

    private actor FakeContacts: PaykitContactsHost {
        private(set) var saved: [String]

        init(_ saved: [String] = []) {
            self.saved = saved
        }

        func contacts() async throws -> [PaykitContactEntry] {
            saved.map { PaykitContactEntry(publicKey: $0, hasReplyGrant: false) }
        }

        func saveContact(publicKey: String, isStillCurrent _: @escaping @Sendable () async -> Bool) async throws {
            saved.append(publicKey)
        }

        func saveContactUnlessBlocked(
            publicKey: String, isDeleted: @escaping @Sendable () -> Bool, isStillCurrent: @escaping @Sendable () async -> Bool
        ) async throws -> Bool {
            guard await isStillCurrent(), !isDeleted() else { return false }
            saved.append(publicKey)
            return true
        }

        func removeContact(
            publicKey: String, isStillCurrent _: @escaping @Sendable () async -> Bool, willRemove: @escaping @Sendable () async throws -> Void
        ) async throws {
            try await willRemove()
            saved.removeAll { $0 == publicKey }
        }
    }

    /// What the test's wallet received and pubky.app answers, and what was asked of them.
    private struct World {
        /// When the payment to each address was confirmed.
        var paidAtMs: [String: UInt64] = [:]
        var isWalletReady = true
        /// The node's last on-chain sync, by default the current one.
        var syncedAtMs: UInt64?
        var profiles: [String: Bitkit.PubkyProfile] = [:]
        var isOffline = false
        var isRestorePending = false
        var isWalletOpen = true
        var profileReads: [String] = []
        var lookedFor: [PaykitSentRequest] = []
        var now = Date(timeIntervalSince1970: 2000)
    }

    private struct Key {
        let publicKey: String
        let bytes: Data
    }

    private let deadlineMs: UInt64 = 1_500_000
    private let world = OSAllocatedUnfairLock(initialState: World())
    private let backupData = OSAllocatedUnfairLock<Data?>(initialState: nil)
    private var deleted: DeletedContacts!
    private var contacts: FakeContacts!
    private var wallet: FakeWallet!
    private var seller: Key!
    private var reader: Key!

    override func setUpWithError() throws {
        try super.setUpWithError()
        deleted = try DeletedContacts(defaults: makeIsolatedDefaults())
        contacts = FakeContacts()
        seller = try key(1)
        reader = try key(2)
        wallet = FakeWallet(seller: seller.bytes)
        world.withLock { $0.profiles[reader.publicKey] = profile(reader) }
    }

    /// Real keys, derived from secrets, since not every 32 bytes are a valid Pubky public key.
    private func key(_ seed: UInt8) throws -> Key {
        let raw = try BitkitCore.pubkyPublicKeyFromSecret(secretKeyHex: String(repeating: String(format: "%02x", seed), count: 32))
        let publicKey = try BitkitCore.normalizePubkyPublicKey(value: raw)
        return try Key(publicKey: publicKey, bytes: BitkitCore.pubkyPublicKeyToBytes(value: publicKey))
    }

    private func profile(_ key: Key) -> Bitkit.PubkyProfile {
        Bitkit.PubkyProfile(publicKey: key.publicKey, name: "Reader", bio: "", imageUrl: nil, links: [], status: nil)
    }

    private var backup: PaykitWalletBackupStore {
        PaykitWalletBackupStore(
            load: { [backupData] in backupData.withLock { $0 } },
            save: { [backupData] data in backupData.withLock { $0 = data } }
        )
    }

    /// `takenOver` is whose people of Bitkit 3.2 are in, the seller's unless told otherwise.
    private func readers(takenOver: Key?? = .none, readDeletions: @escaping @Sendable () async throws -> Void = {}) -> PaykitLocksReaders {
        let world = world
        let readers = PaykitLocksReaders(
            contacts: contacts,
            received: PaykitReceivedPayments { request in
                try world.withLock {
                    guard $0.isWalletReady else { throw Offline() }
                    $0.lookedFor.append(request)
                    return request.address.flatMap { [paid = $0.paidAtMs] in paid[$0] }.map { PaykitReceivedPayment(rail: .onchain, paidAtMs: $0) }
                }
            },
            syncedAtMs: { world.withLock { $0.syncedAtMs ?? UInt64($0.now.timeIntervalSince1970 * 1000) } },
            backup: backup,
            deleted: deleted,
            readDeletions: readDeletions,
            profile: { publicKey in
                try world.withLock {
                    $0.profileReads.append(publicKey)
                    guard !$0.isOffline else { throw Offline() }
                    return $0.profiles[publicKey]
                }
            },
            isRestorePending: { world.withLock { $0.isRestorePending } },
            whileOpen: { _, body in
                guard world.withLock({ $0.isWalletOpen }) else { throw PaykitRequestsError.walletUnavailable }
                try await body()
            },
            now: { world.withLock { $0.now } }
        )
        if let owner = takenOver ?? seller {
            _ = readers.allowSaving(for: owner.publicKey)
        }
        return readers
    }

    private func purchase(
        by payer: Key, address: String = "bcrt1qone", reference: String? = "locks-639767d3e38fe93aa1a384814d92aa2d",
        label: String? = "locks", recurring: Bool = false, identifier: String = "btc-regtest-p2wpkh", status: PayeeStatus = .requested
    ) -> PayeeRequest {
        PayeeRequest(
            record: Data(address.utf8), payer: payer.bytes, requestHash: Data(address.utf8), paymentReference: reference,
            destination: .endpoints(endpoints: [ListEndpoint(identifier: identifier, payload: address)]),
            amount: PaykitBitcoin.amount(sats: 1500), label: label, attemptId: nil, status: status, divergent: false, recurring: recurring,
            periods: [], paymentDeadlineMs: deadlineMs
        )
    }

    private func pay(_ address: String = "bcrt1qone", at paidAtMs: UInt64 = 1_000_000) {
        world.withLock { $0.paidAtMs[address] = paidAtMs }
    }

    private func check(_ records: [PayeeRequest], with readers: PaykitLocksReaders? = nil) async {
        await (readers ?? self.readers()).check(records, wallet: wallet)?.value
    }

    private func handled() throws -> Set<Data> {
        try backup.current().locksReaders(of: seller.bytes)
    }

    func testAReaderWhoPaidInFullAndInTimeBecomesAContactOnce() async throws {
        let saved = expectation(forNotification: PaykitLocksReaders.savedNotification, object: nil)
        pay()

        await check([purchase(by: reader)])

        var contacts = await contacts.saved
        XCTAssertEqual(contacts, [reader.publicKey])
        XCTAssertEqual(try handled(), [reader.bytes])
        await fulfillment(of: [saved], timeout: 30)

        // The seller deletes the contact; neither the old nor a later purchase brings it back, also after a relaunch.
        try await self.contacts.removeContact(publicKey: reader.publicKey)
        pay("bcrt1qtwo")
        await check([purchase(by: reader), purchase(by: reader, address: "bcrt1qtwo")])
        contacts = await self.contacts.saved
        XCTAssertEqual(contacts, [])
        XCTAssertEqual(world.withLock { $0.profileReads }.count, 1)
    }

    func testTheWalletIsAskedForTheRequestsOwnAddressAndPrice() async throws {
        await check([purchase(by: reader)])

        let request = try XCTUnwrap(world.withLock { $0.lookedFor }.first)
        XCTAssertEqual(request.address, "bcrt1qone")
        XCTAssertEqual(request.sats, 1500)
    }

    func testAPurchaseThatIsNotPaidOrTooLateSavesNobodyAndALaterOneCounts() async throws {
        pay("bcrt1qlate", at: deadlineMs + 1)
        let purchases = [purchase(by: reader), purchase(by: reader, address: "bcrt1qlate")]
        let readers = readers()

        await check(purchases, with: readers)

        let contacts = await contacts.saved
        XCTAssertEqual(contacts, [])
        XCTAssertEqual(try handled(), [])
        XCTAssertEqual(world.withLock { $0.profileReads }, [], "Nothing is looked up for a reference alone")

        pay("bcrt1qnext", at: deadlineMs)
        await check(purchases + [purchase(by: reader, address: "bcrt1qnext")], with: readers)
        let later = await self.contacts.saved
        XCTAssertEqual(later, [reader.publicKey])
    }

    func testAPurchaseTheServiceReceiptedCountsWhateverItWasPaidWith() async throws {
        let (other, unreceipted) = try (key(3), key(4))
        world.withLock { $0.profiles[other.publicKey] = profile(other) }
        let purchases = [
            purchase(by: reader, address: "0xone", identifier: PaykitUsdt.identifier, status: .receipted),
            purchase(by: other, address: "bcrt1qone", status: .receipted),
            purchase(by: unreceipted, address: "0xtwo", identifier: PaykitUsdt.identifier, status: .proofReceived),
        ]

        await check(purchases)

        let contacts = await contacts.saved
        XCTAssertEqual(Set(contacts), [reader.publicKey, other.publicKey])
        XCTAssertEqual(try handled(), [reader.bytes, other.bytes])
        XCTAssertFalse(world.withLock { $0.lookedFor }.contains { $0.address == "bcrt1qone" }, "The service said it already")
    }

    func testNobodyIsSavedBeforeThePeopleOf32AreIn() async throws {
        pay()
        let readers = readers(takenOver: .some(nil))
        await check([purchase(by: reader)], with: readers)
        XCTAssertTrue(try readers.allowSaving(for: key(3).publicKey))
        await check([purchase(by: reader)], with: readers)

        var contacts = await contacts.saved
        XCTAssertEqual(contacts, [])
        XCTAssertEqual(try handled(), [], "The reader isn't handled yet either")
        XCTAssertEqual(world.withLock { $0.lookedFor }, [])

        XCTAssertTrue(readers.allowSaving(for: seller.publicKey))
        XCTAssertFalse(readers.allowSaving(for: seller.publicKey))
        await check([purchase(by: reader)], with: readers)
        contacts = await self.contacts.saved
        XCTAssertEqual(contacts, [reader.publicKey])
    }

    func testWhatWasLearnedForAClosedWalletDoesNotCountForTheNextOne() async {
        let readers = readers()
        pay()
        world.withLock { $0.isOffline = true }
        await check([purchase(by: reader)], with: readers)
        XCTAssertEqual(world.withLock { $0.profileReads }.count, 1)
        world.withLock { $0.isOffline = false }

        readers.walletClosed()

        await check([purchase(by: reader)], with: readers)
        var contacts = await contacts.saved
        XCTAssertEqual(contacts, [], "The people of 3.2 may be missing in the next wallet")
        XCTAssertTrue(readers.allowSaving(for: seller.publicKey))
        await check([purchase(by: reader)], with: readers)
        contacts = await self.contacts.saved
        XCTAssertEqual(contacts, [reader.publicKey], "A look-up that failed for the closed wallet holds nobody up")
    }

    func testAPurchaseLongOverInAClosedWalletIsLookedForInTheNextOne() async {
        let readers = readers()
        world.withLock { $0.now = Date(timeIntervalSince1970: 1500 + 25 * 60 * 60) }
        await check([purchase(by: reader)], with: readers)

        readers.walletClosed()
        _ = readers.allowSaving(for: seller.publicKey)
        await check([purchase(by: reader)], with: readers)

        XCTAssertEqual(world.withLock { $0.lookedFor }.count, 2)
    }

    func testACheckOfAClosedWalletNeitherHoldsUpTheNextOnesNorSavesAnybody() async throws {
        pay()
        let started = expectation(description: "The first wallet's check is under way")
        let (held, release) = AsyncStream.makeStream(of: Void.self)
        let isFirst = OSAllocatedUnfairLock(initialState: true)
        let readers = readers(readDeletions: {
            guard isFirst.withLock({ value in defer { value = false }; return value }) else { return }
            started.fulfill()
            // Like a call that ignores the cancellation of its task.
            await Task.detached { for await _ in held {} }.value
        })
        let first = readers.check([purchase(by: reader)], wallet: wallet)
        await fulfillment(of: [started], timeout: 30)

        readers.walletClosed()
        _ = readers.allowSaving(for: seller.publicKey)
        let saved = expectation(forNotification: PaykitLocksReaders.savedNotification, object: nil)
        let second = readers.check([purchase(by: reader)], wallet: wallet)
        await fulfillment(of: [saved], timeout: 30)
        try await contacts.removeContact(publicKey: reader.publicKey)

        world.withLock { $0.isWalletOpen = false }
        release.finish()
        await first?.value
        await second?.value
        let contacts = await contacts.saved
        XCTAssertEqual(contacts, [])
    }

    func testAPurchaseLongOverIsNotLookedForAgainAndOneTheWalletCouldNotAnswerIs() async {
        let readers = readers()
        world.withLock {
            $0.now = Date(timeIntervalSince1970: 1500 + 25 * 60 * 60)
            $0.isWalletReady = false
        }
        await check([purchase(by: reader)], with: readers)

        world.withLock { $0.isWalletReady = true }
        await check([purchase(by: reader)], with: readers)
        await check([purchase(by: reader)], with: readers)

        XCTAssertEqual(world.withLock { $0.lookedFor }.count, 1)
    }

    func testAPurchaseLongOverIsLookedForUntilTheNodeSyncedAfterIt() async {
        let readers = readers()
        world.withLock {
            $0.now = Date(timeIntervalSince1970: 1500 + 25 * 60 * 60)
            // By an earlier run of the app.
            $0.syncedAtMs = deadlineMs
        }
        await check([purchase(by: reader)], with: readers)
        await check([purchase(by: reader)], with: readers)
        XCTAssertEqual(world.withLock { $0.lookedFor }.count, 2)

        world.withLock { $0.syncedAtMs = nil }
        await check([purchase(by: reader)], with: readers)
        await check([purchase(by: reader)], with: readers)
        XCTAssertEqual(world.withLock { $0.lookedFor }.count, 3)
    }

    func testOnlyAConnectedServicesLocksRequestsAreLookedAt() async {
        pay()
        await check([
            purchase(by: reader, reference: "order-1"), purchase(by: reader, reference: nil), purchase(by: reader, label: nil),
            purchase(by: reader, recurring: true),
        ])

        let (contacts, reads) = await (contacts.saved, wallet.reads)
        XCTAssertEqual(contacts, [])
        XCTAssertEqual(reads, 0)
        XCTAssertEqual(world.withLock { $0.lookedFor }, [])
        XCTAssertEqual(world.withLock { $0.profileReads }, [])
    }

    func testAReaderWithoutAProfileIsNotSavedAndNotLookedAtAgain() async throws {
        pay()
        world.withLock { $0.profiles = [:] }
        await check([purchase(by: reader)])
        world.withLock { $0.profiles[reader.publicKey] = profile(reader) }
        await check([purchase(by: reader)])

        let contacts = await contacts.saved
        XCTAssertEqual(contacts, [])
        XCTAssertEqual(try handled(), [reader.bytes])
        XCTAssertEqual(world.withLock { $0.profileReads }, [reader.publicKey])
    }

    func testAFailedProfileLookUpIsTriedAgainLaterAndHoldsNobodyElseUp() async throws {
        let other = try key(3)
        pay()
        pay("bcrt1qtwo")
        world.withLock { $0.isOffline = true }
        let readers = readers()
        let purchases = [purchase(by: reader), purchase(by: other, address: "bcrt1qtwo")]

        await check(purchases, with: readers)
        XCTAssertEqual(Set(world.withLock { $0.profileReads }), [reader.publicKey, other.publicKey])
        XCTAssertEqual(try handled(), [])

        world.withLock {
            $0.isOffline = false
            $0.now += PaykitLocksReaders.retryPause - 1
        }
        await check(purchases, with: readers)
        XCTAssertEqual(world.withLock { $0.profileReads }.count, 2, "Each receive would ask again")

        world.withLock { $0.now += 1 }
        await check(purchases, with: readers)
        let contacts = await contacts.saved
        XCTAssertEqual(contacts, [reader.publicKey])
        XCTAssertEqual(try handled(), [reader.bytes, other.bytes])
    }

    func testTheUserContactsBlockedAndDeletedPeopleAreHandledWithoutBeingSavedOrLookedUp() async throws {
        let (contact, blocked, removed) = try (key(3), key(4), key(5))
        contacts = FakeContacts([contact.publicKey])
        wallet = FakeWallet(seller: seller.bytes, blocked: [blocked.bytes])
        try deleted.add(removed.publicKey, of: seller.publicKey)
        let buyers: [Key] = [seller, contact, blocked, removed]
        for (index, buyer) in buyers.enumerated() {
            pay("bcrt1q\(index)")
            world.withLock { $0.profiles[buyer.publicKey] = profile(buyer) }
        }
        let purchases = buyers.enumerated().map { purchase(by: $1, address: "bcrt1q\($0)") }

        await check(purchases)

        let saved = await contacts.saved
        XCTAssertEqual(saved, [contact.publicKey])
        XCTAssertEqual(try handled(), Set(buyers.map(\.bytes)))
        XCTAssertEqual(world.withLock { $0.profileReads }, [])
    }

    func testAReaderWaitsUntilTheDeletionsOfTheOtherPhonesAreRead() async throws {
        pay()

        await check([purchase(by: reader)], with: readers(readDeletions: { throw Offline() }))

        let contacts = await contacts.saved
        XCTAssertEqual(contacts, [])
        XCTAssertEqual(try handled(), [])
    }

    func testAReaderDeletedOnAnotherPhoneWhileProfilesAreReadStaysAway() async throws {
        pay()

        await check([purchase(by: reader)], with: readers(readDeletions: { [deleted, reader, seller, world] in
            if !world.withLock({ $0.profileReads.isEmpty }) {
                try? deleted!.add(reader!.publicKey, of: seller!.publicKey)
            }
        }))

        let contacts = await contacts.saved
        XCTAssertEqual(contacts, [])
        XCTAssertEqual(try handled(), [reader.bytes])
    }

    func testAReaderAnotherPhoneHandledWhileProfilesAreReadIsNotSaved() async {
        pay()

        await check([purchase(by: reader)], with: readers(readDeletions: { [backup, reader, seller] in
            try backup.update { $0.addLocksReader(reader!.bytes, of: seller!.bytes) }
        }))

        let contacts = await contacts.saved
        XCTAssertEqual(contacts, [])
        XCTAssertEqual(world.withLock { $0.profileReads }, [reader.publicKey])
    }

    func testNothingHappensWhileARestoreIsPendingOrAfterTheWalletClosed() async throws {
        pay()
        world.withLock { $0.isRestorePending = true }
        await check([purchase(by: reader)])
        XCTAssertEqual(world.withLock { $0.lookedFor }, [])

        world.withLock {
            $0.isRestorePending = false
            $0.isWalletOpen = false
        }
        await check([purchase(by: reader)])
        let contacts = await contacts.saved
        XCTAssertEqual(contacts, [])
        XCTAssertEqual(try handled(), [])
    }

    func testAServicesRequestIsReadWithItsPriceInBitcoin() {
        let conversion = RequestConversion.fixed(rates: [ConversionRate(asset: "usdt", value: "1"), ConversionRate(asset: "btc", value: "0.00001")])
        let sats = { [reader] (amount: Amount, conversion: RequestConversion?) in
            PaykitSentRequest(service: PayeeRequest(
                record: Data([1]), payer: reader!.bytes, requestHash: Data([1]), destination: .endpoints(endpoints: []), amount: amount,
                label: "shop", attemptId: nil, status: .requested, divergent: false, recurring: false, periods: [], conversion: conversion
            ))?.sats
        }

        XCTAssertEqual(sats(PaykitBitcoin.amount(sats: 1500), nil), 1500)
        XCTAssertEqual(sats(Amount(asset: "usd", value: "5"), conversion), 5000)
        XCTAssertEqual(sats(Amount(asset: "usdt", value: "5"), nil), 0, "One paid in USDT alone has no bitcoin price")
    }
}
