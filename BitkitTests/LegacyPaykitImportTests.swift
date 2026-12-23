@testable import Bitkit
import BitkitCore
import Foundation
import os
import Paykit
import XCTest

/// The import against the wallet's own contacts host, with the synthetic 3.2 states bitkit-core reads in its tests, as it
/// returns them.
@MainActor
final class LegacyPaykitImportTests: XCTestCase {
    private static let owner = "tkrq8zmwb8a3m9k15csu3q17qmfgqnp9dskbrg9uq1rydpyxp7qy"
    private static let alex = "orhzqdiexwmi6iidktucgud63ufa5nwtsuzdxe176a8izd6jsqky"
    private static let robin = "7ir1ttte48bcp4zjychjyscicrwi1j34mtt91ptsafdbjmr8g9eo"
    private static let blocked = "p37b3zjjsn5a9wj46uniud9x6uz1ifaspa6kphzr9x6c5ynomxao"
    private static let seller = "3kj4afafdba8diu5oxd96dz6orrqt5nfgbmi473go6ju8s64z36y"

    private static let overridesKey = "pubkyContactProfileOverrides"

    private struct Dropped: Error {}

    private enum Write: Equatable {
        case block(String), unblock(String), keep(String), removeKept(String), removeReply(String)
    }

    /// The Dispatch lists of the identity, which outlive a start and are the same on each of its phones.
    private actor FakeWallet: PaykitContactsWallet {
        private var kept: [Data] = []
        private var denied: [Data] = []
        private(set) var writes: [Write] = []
        private var failing: Set<String> = []
        private var beforeNextBlock: (@Sendable () async -> Void)?
        private var duringNextKeep: (@Sendable () async -> Void)?

        var savedAndBlocked: [Set<String>] {
            [Set(kept.filter { !denied.contains($0) }.map(key)), Set(denied.map(key))]
        }

        func fail(_ keys: Set<String>) {
            failing = keys
        }

        func beforeNextBlock(_ run: @escaping @Sendable () async -> Void) {
            beforeNextBlock = run
        }

        func duringNextKeep(_ run: @escaping @Sendable () async -> Void) {
            duringNextKeep = run
        }

        func forgetWrites() {
            writes = []
        }

        private nonisolated func key(_ peer: Data) -> String {
            (try? PaykitWalletContacts.publicKey(peer)).map { String($0.dropFirst(5)) } ?? peer.hex
        }

        private func write(_ write: Write, of peer: Data) throws {
            guard !failing.contains(key(peer)) else { throw Dropped() }
            writes.append(write)
        }

        func allowList() async throws -> AllowList {
            AllowList(peers: kept.map { AllowedPeer(pubky: $0, kept: true, reply: nil) }, deny: denied, flagged: [], inviteCodes: [])
        }

        func keepPeer(peer: Data) async throws {
            if let run = duringNextKeep {
                duringNextKeep = nil
                await run()
            }
            try write(.keep(key(peer)), of: peer)
            kept.append(peer)
        }

        func removeKeptPeer(peer: Data) async throws {
            try write(.removeKept(key(peer)), of: peer)
            kept.removeAll { $0 == peer }
        }

        func removeReply(peer: Data) async throws {
            try write(.removeReply(key(peer)), of: peer)
        }

        func block(peer: Data) async throws {
            if let run = beforeNextBlock {
                beforeNextBlock = nil
                await run()
            }
            try write(.block(key(peer)), of: peer)
            denied.append(peer)
        }

        func unblock(peer: Data) async throws {
            try write(.unblock(key(peer)), of: peer)
            denied.removeAll { $0 == peer }
        }
    }

    private var wallet = FakeWallet()
    private var defaults: UserDefaults!
    private let saved = OSAllocatedUnfairLock<Data?>(initialState: nil)
    private var walletBackup: Result<LegacyPaykitWalletBackup, Error> = .success(LegacyPaykitWalletBackup())
    private var copy: Result<LegacyPaykitBackup, Error> = .failure(LegacyPaykitBackupError.InvalidBackup)
    private var state: Result<LegacyPaykitBackup?, Error> = .success(nil)
    private var savedGeneration: UInt64?
    private var fetches: [UInt64] = []
    private var deletionsError: Error?
    private var openIdentity: String? = "pubky\(owner)"
    private var now = Date(timeIntervalSince1970: 1_800_000_000)
    private var isSignedIn = true
    private var running: LegacyPaykitImport?
    private var reloads = 0

    override func setUpWithError() throws {
        try super.setUpWithError()
        defaults = try makeIsolatedDefaults()
        snapshotAppDefaults(Self.overridesKey)
        UserDefaults.standard.removeObject(forKey: Self.overridesKey)
    }

    /// What 3.2 had uploaded, and what it had on the homeserver after the user deleted Robin and renamed Alex.
    private var uploaded: LegacyPaykitBackup {
        old([contact(Self.robin, "Robin"), contact(Self.alex, "Alex", "Alex public")], blocked: [Self.blocked])
    }

    private var current: LegacyPaykitBackup {
        old([contact(Self.alex, "Alex work", "Alex public")], blocked: [Self.robin, Self.blocked])
    }

    private func old(_ contacts: [LegacyPaykitContact], blocked: [String] = []) -> LegacyPaykitBackup {
        LegacyPaykitBackup(contacts: contacts, blockedPublicKeys: blocked, paymentAttempts: [], receipts: [])
    }

    private func contact(_ publicKey: String, _ label: String?, _ displayName: String? = nil) -> LegacyPaykitContact {
        LegacyPaykitContact(publicKey: publicKey, label: label, displayName: displayName)
    }

    private func backupWithCopy(_ paymentState: [String: JSONValue]? = nil) -> Result<LegacyPaykitWalletBackup, Error> {
        .success(LegacyPaykitWalletBackup(
            paykitSdkBackupState: #"{"consumedPrivatePaymentListOwners":{},"sdkState":"0201"}"#, paykitPaymentState: paymentState
        ))
    }

    private var store: PaykitWalletBackupStore {
        PaykitWalletBackupStore(load: { [saved] in saved.withLock { $0 } }, save: { [saved] data in saved.withLock { $0 = data } })
    }

    private var contacts: PaykitWalletContacts {
        PaykitWalletContacts(wallet: { [wallet] in wallet }, denyListRead: { _, _ in })
    }

    /// The import as a start of the app has it.
    private func start(host: PaykitWalletContacts? = nil) -> LegacyPaykitImport {
        var source = LegacyPaykitImport.Source()
        source.walletBackup = { try self.walletBackup.get() }
        source.readCopy = { state, publicKey in
            XCTAssertEqual(state, "0201")
            XCTAssertEqual(publicKey, "pubky\(Self.owner)")
            return try self.copy.get()
        }
        source.fetchState = { publicKey, generation in
            XCTAssertEqual(publicKey, "pubky\(Self.owner)")
            self.fetches.append(generation)
            return try self.state.get()
        }
        source.keyGeneration = { _ in self.savedGeneration }
        return LegacyPaykitImport(
            host: host ?? contacts, deleted: DeletedContacts(defaults: defaults),
            readDeletions: {
                if let error = self.deletionsError {
                    throw error
                }
            },
            saved: store, usdtContacts: PaykitUsdtContacts(defaults: defaults), source: source, openIdentity: { self.openIdentity },
            currentDate: { self.now }
        )
    }

    @discardableResult
    private func run(_ legacyImport: LegacyPaykitImport) async throws -> Bool {
        try await legacyImport.run(for: Self.owner, contactsSaved: { self.reloads += 1 }) { self.isSignedIn }
    }

    private func assertRunFails(_ legacyImport: LegacyPaykitImport, line: UInt = #line) async {
        do {
            try await run(legacyImport)
            XCTFail("The run reports its failure", line: line)
        } catch {}
    }

    private func assertLists(saved: Set<String>, blocked: Set<String>, _ message: String = "", line: UInt = #line) async {
        let lists = await wallet.savedAndBlocked
        XCTAssertEqual(lists, [saved, blocked], message, line: line)
    }

    private var isDone: Bool {
        get throws { try store.current().isLegacyImportDone(of: PaykitWalletContacts.peer(Self.owner)) }
    }

    private var names: [String: String] {
        get throws {
            let names = try store.current().legacyContactNames(of: PaykitWalletContacts.peer(Self.owner))
            return Dictionary(uniqueKeysWithValues: names.map { (String($0.key.dropFirst(5)), $0.value) })
        }
    }

    // MARK: - What comes over

    func testBlocksComeBeforeContactsAndItRunsOnce() async throws {
        state = .success(current)

        let isIn = try await run(start())

        XCTAssertTrue(isIn)
        let writes = await wallet.writes
        XCTAssertEqual(writes, [.block(Self.robin), .block(Self.blocked), .keep(Self.alex)])
        XCTAssertEqual(try names, [Self.alex: "Alex work"])
        XCTAssertTrue(try isDone)
        XCTAssertEqual(reloads, 1)

        let again = try await run(start())
        XCTAssertTrue(again)
        XCTAssertEqual(fetches, [1], "Once done, a later start reads nothing")
    }

    func testAnUpdatedPhoneAsksWithTheKeyGenerationItSaved() async throws {
        savedGeneration = 3
        state = .success(current)

        try await run(start())

        XCTAssertEqual(fetches, [3])
        XCTAssertTrue(try isDone)
    }

    func testTheUsersNameComesBeforeThePublicOneAndNoNameIsKeptAsEmpty() async throws {
        state = .success(old([contact(Self.alex, " ", "Alex public"), contact(Self.robin, nil, nil), contact(Self.seller, "Sal", "Sally")]))
        let legacyImport = start()

        try await run(legacyImport)

        XCTAssertEqual(try names, [Self.alex: "Alex public", Self.robin: "", Self.seller: "Sal"])
        XCTAssertEqual(
            legacyImport.contactNames(of: Self.owner), ["pubky\(Self.alex)": "Alex public", "pubky\(Self.seller)": "Sal"],
            "A contact without a name shows its key"
        )
    }

    func testTheUserIsNeitherBlockedNorAContact() async throws {
        state = .success(old([contact(Self.owner, "Me"), contact(Self.alex, "Alex")], blocked: [Self.owner, Self.blocked]))

        try await run(start())

        let writes = await wallet.writes
        XCTAssertEqual(writes, [.block(Self.blocked), .keep(Self.alex)])
        XCTAssertEqual(try names, [Self.alex: "Alex"])
        XCTAssertTrue(try isDone)
    }

    func testUsdtPaymentsGetTheirContactOnceAndOnlyThisIdentitys() async {
        PaykitUsdtContacts(defaults: defaults).set("pubky\(Self.seller)", forTransfer: "0xhere:1")
        func attempt(_ id: String, _ identity: String) -> JSONValue {
            .object(["quoteId": .string(id), "identity": .string(identity), "contact": .string("pubky\(Self.alex)")])
        }
        walletBackup = backupWithCopy(["usdt": .object([
            "attempts": .array([attempt("0xsent:1", "pubky\(Self.owner)"), attempt("0xhere:1", Self.owner), attempt("0xother:1", Self.robin)]),
            "receipts": .array([.object([
                "transferId": .string("0xReceived:1"), "identity": .string(Self.owner),
                "requestId": .object(["paymentRequestId": .string("r"), "counterparty": .string(Self.robin)]),
            ])]),
        ])])
        state = .failure(LegacyPaykitBackupError.StateUnavailable)
        copy = .failure(LegacyPaykitBackupError.StateUnavailable)

        await assertRunFails(start())

        XCTAssertEqual(PaykitUsdtContacts(defaults: defaults).all(), [
            "0xsent:1": "pubky\(Self.alex)", "0xreceived:1": "pubky\(Self.robin)", "0xhere:1": "pubky\(Self.seller)",
        ], "They need neither the homeserver nor the old state")
    }

    // MARK: - What can't be read

    func testWithoutTheHomeserverTheBackupsContactsComeInAndItIsAskedAgainBeforeAnyoneIsBlocked() async throws {
        walletBackup = backupWithCopy()
        copy = .success(uploaded)
        state = .failure(LegacyPaykitBackupError.StateUnavailable)
        let legacyImport = start()
        for _ in 0 ..< 2 {
            let isIn = try await run(legacyImport)
            XCTAssertFalse(isIn, "Whom the user deleted since that copy isn't known, so the Shop's sellers wait")
        }
        await assertLists(saved: [Self.robin, Self.alex], blocked: [], "The user can have added the blocked one back since")
        XCTAssertFalse(try isDone)
        XCTAssertEqual(fetches.count, 1)

        // 3.2 deleted Robin after that copy was uploaded, which only the homeserver tells.
        state = .success(current)
        now += 61
        reloads = 0
        let isIn = try await run(legacyImport)

        XCTAssertTrue(isIn)
        XCTAssertEqual(reloads, 1, "Robin leaves the screen")
        await assertLists(saved: [Self.alex], blocked: [Self.robin, Self.blocked])
        XCTAssertEqual(try names, [Self.alex: "Alex"])
        XCTAssertTrue(try isDone)
    }

    func testAContactAddedBackOn32AfterTheBackupsCopyComesOver() async throws {
        walletBackup = backupWithCopy()
        copy = .success(uploaded)
        state = .failure(LegacyPaykitBackupError.StateUnavailable)
        let legacyImport = start()
        try await run(legacyImport)

        state = .success(old([contact(Self.alex, "Alex"), contact(Self.robin, "Robin"), contact(Self.blocked, "Back")]))
        now += 61
        try await run(legacyImport)

        await assertLists(saved: [Self.alex, Self.robin, Self.blocked], blocked: [])
        XCTAssertTrue(try isDone)
    }

    func testAHomeserverStateNoLaterTryReadsLeavesTheBackupsCopyAsTheLastWord() async throws {
        walletBackup = backupWithCopy()
        copy = .success(uploaded)
        for error in [LegacyPaykitBackupError.InvalidBackup, .IdentityMismatch, .UnsupportedVersion] {
            state = .failure(error)
            let legacyImport = start()
            for _ in 0 ..< 2 {
                let isIn = try await run(legacyImport)
                XCTAssertTrue(isIn, "The blocks are in, so the Shop's sellers may come")
            }
            await assertLists(saved: [Self.robin, Self.alex], blocked: [Self.blocked])
            XCTAssertFalse(try isDone)
        }
        XCTAssertEqual(fetches.count, 3, "Once in each start")
    }

    func testUnreadBackupFieldsAreAskedForAgainInTheSameStart() async throws {
        state = .success(current)
        walletBackup = .failure(Dropped())
        let legacyImport = start()
        let isIn = try await run(legacyImport)
        XCTAssertTrue(isIn, "The blocks are in")
        XCTAssertFalse(try isDone)

        walletBackup = .success(LegacyPaykitWalletBackup())
        now += 61
        try await run(legacyImport)

        XCTAssertTrue(try isDone)
    }

    func testWithNothingReadableNothingChangesAndItIsTriedAgain() async throws {
        state = .failure(LegacyPaykitBackupError.StateUnavailable)
        let legacyImport = start()
        for (backup, copy) in [
            (Result.success(LegacyPaykitWalletBackup()), LegacyPaykitBackupError.InvalidBackup), (backupWithCopy(), .InvalidBackup),
            (backupWithCopy(), .IdentityMismatch), (.success(LegacyPaykitWalletBackup(paykitSdkBackupState: "damaged")), .InvalidBackup),
            (.failure(Dropped()), .InvalidBackup),
        ] {
            walletBackup = backup
            self.copy = .failure(copy)
            await assertRunFails(legacyImport)

            let isIn = try await run(legacyImport)
            XCTAssertFalse(isIn, "The Shop's sellers wait")
            now += 61
        }

        let writes = await wallet.writes
        XCTAssertEqual(writes, [])
        XCTAssertTrue(try store.current().isEmpty)
        XCTAssertEqual(fetches.count, 5, "A failed run waits before the next one")
    }

    func testNoOldDataIsDoneOnlyWhenNothingTellsOf32() async throws {
        try await run(start())
        XCTAssertTrue(try isDone)
        XCTAssertEqual(try store.current().legacyContactNames(of: PaykitWalletContacts.peer(Self.owner)), [:])

        for (generation, backup, isRead, saves) in [
            (UInt64(1), Result<LegacyPaykitWalletBackup, Error>.success(LegacyPaykitWalletBackup()), true, false),
            (nil, backupWithCopy(), true, true), (nil, .failure(Dropped()), false, false),
        ] {
            saved.withLock { $0 = nil }
            wallet = FakeWallet()
            savedGeneration = generation
            walletBackup = backup
            copy = .success(uploaded)
            let isIn = try await run(start())
            XCTAssertEqual(isIn, isRead, "Once whatever can be read is in, the Shop's sellers may come")
            XCTAssertFalse(try isDone)
            await assertLists(saved: saves ? [Self.alex, Self.robin] : [], blocked: saves ? [Self.blocked] : [])
        }
    }

    func testWithoutAStateTheShopsSellersWaitUntilTheBackupIsRead() async throws {
        for (backup, saved, blocked) in [
            (backupWithCopy(), Set([Self.alex, Self.robin]), Set([Self.blocked])),
            (.success(LegacyPaykitWalletBackup()), [], []),
        ] {
            self.saved.withLock { $0 = nil }
            wallet = FakeWallet()
            fetches = []
            walletBackup = .failure(Dropped())
            copy = .success(uploaded)
            let legacyImport = start()
            for _ in 0 ..< 2 {
                for _ in 0 ..< 2 {
                    let isIn = try await run(legacyImport)
                    XCTAssertFalse(isIn, "The backup can still name a seller the user deleted on 3.2")
                }
                now += 61
            }
            XCTAssertEqual(fetches.count, 2, "Asked again after a minute")
            XCTAssertFalse(try isDone)

            walletBackup = backup
            let isIn = try await run(legacyImport)

            XCTAssertTrue(isIn)
            await assertLists(saved: saved, blocked: blocked)
        }
    }

    // MARK: - A run cut short

    func testWithoutEveryBlockNoContactIsSaved() async throws {
        state = .success(current)
        await wallet.fail([Self.blocked])
        let legacyImport = start()

        await assertRunFails(legacyImport)

        await assertLists(saved: [], blocked: [Self.robin])
        XCTAssertEqual(try names, [:])
        var isIn = try await run(legacyImport)
        XCTAssertFalse(isIn)

        await wallet.fail([])
        now += 61
        isIn = try await run(legacyImport)
        XCTAssertTrue(isIn)
        let writes = await wallet.writes
        XCTAssertEqual(writes, [.block(Self.robin), .block(Self.blocked), .keep(Self.alex)], "It goes on where it stopped")
        XCTAssertTrue(try isDone)
    }

    func testAContactThatFailsOrUnreadDeletionsLeaveTheRestForTheNextStart() async throws {
        state = .success(uploaded)
        await wallet.fail([Self.alex])
        await assertRunFails(start())
        await assertLists(saved: [Self.robin], blocked: [Self.blocked])
        XCTAssertFalse(try isDone)

        await wallet.fail([])
        deletionsError = Dropped()
        await assertRunFails(start())
        await assertLists(saved: [Self.robin], blocked: [Self.blocked], "What another phone deleted isn't known")

        deletionsError = nil
        try await run(start())
        let writes = await wallet.writes
        XCTAssertEqual(writes, [.block(Self.blocked), .keep(Self.robin), .keep(Self.alex)], "Nobody twice")
        XCTAssertTrue(try isDone)
    }

    func testItWaitsForThisIdentitysWalletAndStopsWhenTheUserSignsOut() async throws {
        state = .success(current)
        let legacyImport = start()
        for identity in [nil, "pubky\(Self.seller)"] {
            openIdentity = identity
            let isIn = try await run(legacyImport)
            XCTAssertFalse(isIn)
        }
        XCTAssertEqual(fetches, [])

        openIdentity = Self.owner
        await wallet.beforeNextBlock { await self.signOut() }
        await assertRunFails(legacyImport)

        await assertLists(saved: [], blocked: [Self.robin], "Nothing more goes to the wallet that was open")
        XCTAssertFalse(try isDone)
    }

    private func signOut() {
        isSignedIn = false
    }

    func testAnotherIdentitysWalletThatOpensMeanwhileGetsNothing() async {
        state = .success(current)
        for call in 1 ... 4 {
            openIdentity = Self.owner
            let other = FakeWallet()
            let calls = OSAllocatedUnfairLock(initialState: 0)
            let host = PaykitWalletContacts(wallet: { [wallet] in
                let isOpen = calls.withLock { calls in
                    calls += 1
                    return calls < call
                }
                guard !isOpen else { return wallet }
                await self.open(Self.seller)
                return other
            }, denyListRead: { _, _ in })

            await assertRunFails(start(host: host))

            let writes = await other.writes
            XCTAssertEqual(writes, [], "Opened at call \(call)")
        }
        await assertLists(saved: [], blocked: [Self.robin, Self.blocked], "The last one opened when Alex was to be saved")
    }

    private func open(_ identity: String) {
        openIdentity = identity
    }

    // MARK: - What the user did here stands

    func testWhomTheUserAddedOrDeletedHereStaysSo() async throws {
        state = .success(old([contact(Self.alex, "Alex"), contact(Self.seller, "Sal")], blocked: [Self.robin, Self.blocked]))
        try await contacts.saveContact(publicKey: Self.robin)
        try await contacts.saveContact(publicKey: Self.seller)
        DeletedContacts(defaults: defaults).add(Self.alex, of: Self.owner)
        await wallet.forgetWrites()

        try await run(start())

        let writes = await wallet.writes
        XCTAssertEqual(writes, [.block(Self.blocked)])
        await assertLists(saved: [Self.robin, Self.seller], blocked: [Self.blocked])
        XCTAssertEqual(try names, [:], "Neither came over, so no later run takes them for contacts of 3.2")
        XCTAssertTrue(try isDone)
    }

    func testWhomTheUserAddsBackIsNotBlockedAgain() async throws {
        walletBackup = backupWithCopy()
        copy = .success(uploaded)
        state = .failure(LegacyPaykitBackupError.StateUnavailable)
        try await run(start())
        // The next run blocks Robin, then stops, and the user adds Robin back.
        state = .success(current)
        deletionsError = Dropped()
        await assertRunFails(start())
        deletionsError = nil
        state = .failure(LegacyPaykitBackupError.StateUnavailable)
        try await run(start())
        XCTAssertEqual(try names, [Self.alex: "Alex"], "Whoever is blocked no longer came over")
        try await contacts.saveContact(publicKey: Self.robin)

        state = .success(current)
        try await run(start())

        await assertLists(saved: [Self.robin, Self.alex], blocked: [Self.blocked])
        XCTAssertTrue(try isDone)
    }

    func testWhomTheUserAddsBackInContactsIsNotBlockedAgain() async throws {
        state = .success(uploaded)
        await wallet.fail([Self.alex])
        let manager = manager()
        do {
            try await manager.importSavedContacts(for: Self.owner) { true }
            XCTFail("The failed contact is reported")
        } catch {}
        await assertLists(saved: [Self.robin], blocked: [Self.blocked])
        // The user deletes Robin and adds Robin back, before a run got through.
        try await manager.removeContact(publicKey: Self.robin)
        try await manager.addContact(publicKey: Self.robin, ownPublicKey: Self.owner)

        await wallet.fail([])
        state = .success(current)
        now += 61
        try await manager.importSavedContacts(for: Self.owner) { true }

        await assertLists(saved: [Self.robin, Self.alex], blocked: [Self.blocked])
        XCTAssertTrue(try isDone)
    }

    func testAContactTheUserCouldNotAddStillComesOverWithItsName() async throws {
        state = .success(uploaded)
        await wallet.fail([Self.alex])
        let manager = manager()
        let picked = [Self.robin, Self.alex].map { PubkyContact(publicKey: "pubky\($0)", profile: profile($0, name: "Public")) }
        for add in [
            { try await manager.importContacts(contacts: picked) },
            { try await manager.addContact(publicKey: Self.alex, ownPublicKey: Self.owner) },
        ] {
            do {
                try await add()
                XCTFail("The failed contact is reported")
            } catch {}
        }
        await assertLists(saved: [Self.robin], blocked: [])

        await wallet.fail([])
        try await manager.importSavedContacts(for: Self.owner) { true }

        await assertLists(saved: [Self.robin, Self.alex], blocked: [Self.blocked])
        XCTAssertEqual(try names, [Self.alex: "Alex"], "Robin, saved before the failure, is the user's own")
        XCTAssertTrue(try isDone)
    }

    func testAContactSavedAsAWipeBeginsIsNotedNowhere() async throws {
        let identity = try PaykitWalletContacts.peer(Self.owner)
        try store.update { $0.addLegacyContacts(["pubky\(Self.robin)": "Robin"], except: [], of: identity) }
        let manager = manager()
        await wallet.duringNextKeep { await manager.reset() }

        do {
            try await manager.addContact(publicKey: Self.robin, ownPublicKey: Self.owner)
            XCTFail("The reset ends it")
        } catch is CancellationError {}

        XCTAssertEqual(try names, [Self.robin: "Robin"])
    }

    func testAContactAddedBackRightBeforeItWouldBeBlockedStays() async throws {
        walletBackup = backupWithCopy()
        copy = .success(uploaded)
        state = .failure(LegacyPaykitBackupError.StateUnavailable)
        try await run(start())
        await assertLists(saved: [Self.robin, Self.alex], blocked: [])
        state = .success(current)
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let host = PaykitWalletContacts(wallet: { [wallet] in
            if calls.withLock({ $0 += 1; return $0 }) == 2 {
                await self.addBack(Self.robin)
            }
            return wallet
        }, denyListRead: { _, _ in })
        let legacyImport = start(host: host)
        running = legacyImport

        try await run(legacyImport)

        await assertLists(saved: [Self.robin, Self.alex], blocked: [Self.blocked])
        XCTAssertEqual(try names, [Self.alex: "Alex"])
    }

    private func addBack(_ contact: String) async {
        try? await contacts.saveContact(publicKey: contact) { await self.forget(contact) }
    }

    private func forget(_ contact: String) {
        running?.forget(contact, of: Self.owner)
    }

    func testAContactAddedWhileItIsBeingBlockedStays() async throws {
        state = .success(old([], blocked: [Self.robin]))
        let contacts = contacts
        let added = expectation(description: "Added")
        await wallet.beforeNextBlock {
            Task {
                try? await contacts.saveContact(publicKey: Self.robin)
                added.fulfill()
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
        let legacyImport = LegacyPaykitImport(
            host: contacts, deleted: DeletedContacts(defaults: defaults), readDeletions: {}, saved: store,
            usdtContacts: PaykitUsdtContacts(defaults: defaults),
            source: .init(
                walletBackup: { LegacyPaykitWalletBackup() },
                fetchState: { _, _ in self.old([], blocked: [Self.robin]) },
                keyGeneration: { _ in
                    nil
                }
            ), openIdentity: { Self.owner }
        )

        try await run(legacyImport)
        await fulfillment(of: [added], timeout: 5)

        await assertLists(saved: [Self.robin], blocked: [])
    }

    // MARK: - The names on screen and the Shop

    private func manager(
        _ profiles: [String: Bitkit.PubkyProfile] = [:], waitingFor held: (key: String, lookup: Task<Void, Never>)? = nil,
        shop: ShopContactImporter? = nil
    ) -> ContactsManager {
        let owner = "pubky\(Self.owner)"
        return ContactsManager(
            contactsHost: contacts, deletedContacts: DeletedContacts(defaults: defaults), fetchFollows: { _ in [] },
            fetchRemoteProfile: {
                if $0 == held?.key {
                    await held?.lookup.value
                }
                return profiles[$0]
            }, hasDispatchApp: { _ in false }, currentIdentity: { owner },
            shopContactImporter: shop ?? ShopContactImporter(
                listPage: { _, _, _ in [] },
                fetchFile: { _, _ in Data() },
                saveContacts: { _, _, _ in false }
            ),
            legacyPaykitImport: start(), isPaykitUIEnabled: false
        )
    }

    private func profile(_ key: String, name: String) -> Bitkit.PubkyProfile {
        Bitkit.PubkyProfile(publicKey: "pubky\(key)", name: name, bio: "Bio", imageUrl: nil, links: [], status: nil)
    }

    func testAnOldNameThatComesWhileProfilesAreLookedUpStays() async throws {
        try await contacts.saveContact(publicKey: Self.alex)
        try await contacts.saveContact(publicKey: Self.robin)
        let held = Task<Void, Never> { try? await Task.sleep(for: .seconds(60)) }
        defer { held.cancel() }
        let manager = manager(["pubky\(Self.alex)": profile(Self.alex, name: " ")], waitingFor: ("pubky\(Self.robin)", held))
        try await manager.refreshContacts(for: Self.owner)
        try await Task.sleep(for: .milliseconds(100))

        let identity = try PaykitWalletContacts.peer(Self.owner)
        try store.update { $0.addLegacyContacts(["pubky\(Self.alex)": "Alex"], except: [], of: identity) }
        try await manager.refreshContacts(for: Self.owner)
        try await Task.sleep(for: .milliseconds(500))

        let alex = manager.contacts.first { $0.publicKey == "pubky\(Self.alex)" }
        XCTAssertEqual(alex?.displayName, "Alex")
        XCTAssertEqual(alex?.profile.bio, "Bio")
    }

    func testAContactWithoutAPublicNameShowsItsOldOne() async throws {
        state = .success(old([contact(Self.alex, "Alex"), contact(Self.robin, "Robin"), contact(Self.seller, "Sal"), contact(Self.blocked, nil)]))
        let manager = manager(["pubky\(Self.robin)": profile(Self.robin, name: " "), "pubky\(Self.seller)": profile(Self.seller, name: "Public")])

        try await manager.importSavedContacts(for: "pubky\(Self.owner)") { true }
        await manager.waitForProfileRefreshForTesting()

        let shown = Dictionary(uniqueKeysWithValues: manager.contacts.map { (String($0.publicKey.dropFirst(5)), $0.displayName) })
        XCTAssertEqual(shown, [
            Self.alex: "Alex", Self.robin: "Robin", Self.seller: "Public",
            Self.blocked: Bitkit.PubkyProfile.placeholder(publicKey: "pubky\(Self.blocked)").name,
        ])
        XCTAssertEqual(manager.contacts.first { $0.displayName == "Robin" }?.profile.bio, "Bio")
    }

    func testTheShopsSellersWaitUntilTheNamesAreSaved() async throws {
        state = .success(current)
        deletionsError = Dropped()
        let legacyImport = start()
        await assertRunFails(legacyImport)
        await assertLists(saved: [], blocked: [Self.robin, Self.blocked])

        var isIn = try await run(legacyImport)
        XCTAssertFalse(isIn, "A seller saved now would lose the name from 3.2")

        deletionsError = nil
        now += 61
        isIn = try await run(legacyImport)
        XCTAssertTrue(isIn)
        XCTAssertEqual(try names, [Self.alex: "Alex work"])
    }

    func testTheShopsSellersWaitForTheBlocks() async throws {
        var pages = 0
        let shop = ShopContactImporter(
            listPage: { _, _, _ in
                pages += 1
                return []
            }, fetchFile: { _, _ in Data() }, saveContacts: { _, _, _ in false }
        )
        state = .success(current)
        await wallet.fail([Self.blocked])
        let manager = manager(shop: shop)

        do {
            try await manager.importSavedContacts(for: Self.owner) { true }
            XCTFail("The failed block is reported")
        } catch {}
        try await manager.importSavedContacts(for: Self.owner) { true }
        XCTAssertEqual(pages, 0)

        await wallet.fail([])
        now += 61
        try await manager.importSavedContacts(for: Self.owner) { true }
        XCTAssertEqual(pages, 1)
    }
}
