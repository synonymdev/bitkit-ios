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
        private var failure: Error = Dropped()
        private var ownFailures: [String: Error] = [:]
        private var listFailures: [Error] = []
        private(set) var reads = 0
        /// How many contacts each call that keeps many had.
        private(set) var keepCalls: [Int] = []

        func keepPeers(peers: [Data]) async throws -> [PeerAnswer] {
            keepCalls.append(peers.count)
            var answers: [PeerAnswer] = []
            for peer in peers {
                do {
                    try await keepPeer(peer: peer)
                    answers.append(PeerAnswer(peer: peer, error: nil))
                } catch {
                    let error = error as? WalletError ?? .RetryLater(failure: PaykitFakeFailure(code: "internal"))
                    answers.append(PeerAnswer(peer: peer, error: error))
                }
            }
            return answers
        }

        private var beforeNextBlock: (@Sendable () async -> Void)?
        private var duringNextKeep: (@Sendable () async -> Void)?

        var savedAndBlocked: [Set<String>] {
            [Set(kept.filter { !denied.contains($0) }.map(key)), Set(denied.map(key))]
        }

        func fail(_ keys: Set<String>, with error: Error = Dropped()) {
            (failing, failure) = (keys, error)
        }

        /// Fails that one with an error of its own.
        func failAlso(_ key: String, with error: Error) {
            ownFailures[key] = error
        }

        func failNextList(with error: Error) {
            listFailures = [error]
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
            if let error = ownFailures[key(peer)] {
                throw error
            }
            guard !failing.contains(key(peer)) else { throw failure }
            writes.append(write)
        }

        func allowList() async throws -> AllowList {
            reads += 1
            if let error = listFailures.popLast() {
                throw error
            }
            return AllowList(peers: kept.map { AllowedPeer(pubky: $0, kept: true, reply: nil) }, deny: denied, flagged: [], inviteCodes: [])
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

        func withdrawListFrom(recipient _: Data) async throws {}
    }

    private var wallet = FakeWallet()
    private var defaults: UserDefaults!
    private let saved = OSAllocatedUnfairLock<Data?>(initialState: nil)
    private let isLocked = OSAllocatedUnfairLock(initialState: false)
    private var walletBackup: Result<LegacyPaykitWalletBackup, Error> = .success(LegacyPaykitWalletBackup())
    private var copy: Result<LegacyPaykitBackup, Error> = .failure(LegacyPaykitBackupError.InvalidBackup)
    private var state: Result<LegacyPaykitBackup?, Error> = .success(nil)
    private var received: Result<[String], Error> = .success([])
    private var activityReads = 0
    private var savedGeneration: UInt64?
    private var fetches: [UInt64] = []
    private var fetchedFor = owner
    private var duringFetch: (() -> Void)?
    private var duringActivityRead: (() -> Void)?
    private var deletionsError: Error?
    private var openIdentity: String? = "pubky\(owner)"
    private var now = Date(timeIntervalSince1970: 1_800_000_000)
    private var isSignedIn = true
    private var running: LegacyPaykitImport?
    private var reloads = 0

    override func setUpWithError() throws {
        try super.setUpWithError()
        try isolatePaykitStorage()
        defaults = try makeIsolatedDefaults()
        for key in [Self.overridesKey, RememberedContacts.key] {
            snapshotAppDefaults(key)
            UserDefaults.standard.removeObject(forKey: key)
        }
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

    private struct Period {
        var startsAt: String
        var endsAt: String

        static let june = Period(startsAt: "2026-06-22T12:00:00Z", endsAt: "2026-07-22T12:00:00Z")
        static let july = Period(startsAt: "2026-07-22T12:00:00Z", endsAt: "2026-08-22T12:00:00Z")
        /// `june` written another way.
        static let sameJune = Period(startsAt: "2026-06-22T14:00:00.000+02:00", endsAt: "2026-07-22T08:00:00-04:00")
    }

    private func attempt(
        _ id: String, for request: String, _ outcome: LegacyPaykitPaymentOutcome, period: Period? = nil, isAutomatic: Bool = false,
        note: String? = nil
    ) -> LegacyPaykitPaymentAttempt {
        LegacyPaykitPaymentAttempt(
            counterparty: Self.alex, paymentRequestId: request, periodStartsAt: period?.startsAt, periodEndsAt: period?.endsAt,
            attemptId: id, amount: "12.34", asset: "usd", admittedAt: "2026-06-22T13:00:00Z", outcome: outcome,
            isAutomatic: isAutomatic, note: note
        )
    }

    private func receipt(
        _ id: String, for request: String?, madeHere: Bool = false, period: Period? = nil, amount: String? = "0.00015", note: String? = nil
    ) -> LegacyPaykitReceipt {
        LegacyPaykitReceipt(
            counterparty: Self.alex, appId: "bitkit", receiptId: id, paymentReference: "reference", paymentRequestId: request,
            periodStartsAt: period?.startsAt, periodEndsAt: period?.endsAt, paymentEndpointIdentifier: nil, amount: amount,
            asset: amount.map { _ in "btc" }, preparedLocally: madeHere, recordedAt: "2026-06-23T08:30:00.250987Z", note: note
        )
    }

    private func old(attempts: [LegacyPaykitPaymentAttempt] = [], receipts: [LegacyPaykitReceipt] = []) -> LegacyPaykitBackup {
        LegacyPaykitBackup(contacts: [], blockedPublicKeys: [], paymentAttempts: attempts, receipts: receipts)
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
        PaykitWalletBackupStore(
            load: { [saved, isLocked] in
                guard !isLocked.withLock({ $0 }) else { throw Dropped() }
                return saved.withLock { $0 }
            },
            save: { [saved] data in saved.withLock { $0 = data } }
        )
    }

    private var contacts: PaykitWalletContacts {
        PaykitWalletContacts(wallet: { [wallet] in wallet }, subscriptionEnds: { _ in [] }, denyListChanged: {})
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
            XCTAssertEqual(publicKey, "pubky\(self.fetchedFor)")
            self.fetches.append(generation)
            self.duringFetch?()
            return try self.state.get()
        }
        source.keyGeneration = { _ in self.savedGeneration }
        source.receivedPayments = {
            self.activityReads += 1
            self.duringActivityRead?()
            return try self.received.get()
        }
        return LegacyPaykitImport(
            host: host ?? contacts, deleted: DeletedContacts(defaults: defaults),
            readDeletions: {
                if let error = self.deletionsError {
                    throw error
                }
            },
            saved: store, usdtContacts: PaykitUsdtContacts(defaults: defaults), sentReceipts: PaykitRestoredReceipts(defaults: defaults),
            source: source, openIdentity: { self.openIdentity },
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

    /// The payments taken over, by ID.
    private var payments: [String: LegacyPaykitPayment.Kind] {
        get throws {
            let payments = try store.current().legacyPayments(of: PaykitWalletContacts.peer(Self.owner))
            return Dictionary(uniqueKeysWithValues: payments.map { ($0.id, $0.kind) })
        }
    }

    /// How often the notice shows when the app is open and unlocked after `legacyImport` ran.
    private func noticesShown(_ legacyImport: LegacyPaykitImport, for publicKey: String? = nil) -> Int {
        var count = 0
        legacyImport.showDueNotice(for: publicKey ?? Self.owner) { count += 1 }
        return count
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

    func testUsdtPaymentsGetTheirContactOnceAndOnlyThisIdentitys() async throws {
        let identity = try PaykitWalletContacts.peer(Self.owner)
        try PaykitUsdtContacts(defaults: defaults, identity: { identity }).set("pubky\(Self.seller)", forTransfer: "0xhere:1")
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

        XCTAssertEqual(PaykitUsdtContacts(defaults: defaults).all(), [identity.hex: [
            "0xsent:1": "pubky\(Self.alex)", "0xreceived:1": "pubky\(Self.robin)", "0xhere:1": "pubky\(Self.seller)",
        ]], "They need neither the homeserver nor the old state")
    }

    // MARK: - The payments in the history

    func testEachPaymentOf32ComesOverOnce() async throws {
        state = .success(old(
            attempts: [
                attempt("a1", for: "r1", .succeeded), attempt("a2", for: "r2", .unresolved), attempt("a3", for: "r3", .failed),
                attempt("a4", for: "r4", .unresolved, period: .june), attempt("a5", for: "r5", .failed),
            ],
            receipts: [
                receipt("e1", for: "r1"), receipt("e3", for: "r3"), receipt("e4", for: "r4", period: .sameJune),
                receipt("e5", for: "r4", period: .july), receipt("e6", for: nil), receipt("e7", for: "r2", madeHere: true),
                receipt("e8", for: "r8", amount: nil),
            ]
        ))

        try await run(start())

        XCTAssertEqual(try payments, [
            "a1": .paid, "a2": .pending, "e3": .paid, "a4": .paid, "e5": .paid, "e6": .paid, "e7": .received,
        ], "A payee's receipt is no second payment, but tells that its attempt went through")
        let stored = try store.current().legacyPayments(of: PaykitWalletContacts.peer(Self.owner))
        XCTAssertEqual(stored.first { $0.id == "a1" }, LegacyPaykitPayment(
            id: "a1", contact: "pubky\(Self.alex)", amount: Amount(asset: "usd", value: "12.34"), at: 1_782_133_200_000, kind: .paid, paidFor: "r1"
        ))
        XCTAssertEqual(stored.first { $0.id == "e7" }, LegacyPaykitPayment(
            id: "e7", contact: "pubky\(Self.alex)", amount: Amount(asset: "btc", value: "0.00015"), at: 1_782_203_400_250, kind: .received
        ))
    }

    func testAReceiptTellsNothingOfAnUnresolvedAttemptBesideTheOneThatWentThrough() {
        for period in [nil, Period.june] {
            let payments = LegacyPaykitPayment.payments(in: old(
                attempts: [
                    attempt("automatic", for: "r", .unresolved, period: period, isAutomatic: true),
                    attempt("byHand", for: "r", .succeeded, period: period),
                ],
                receipts: [receipt("receipt", for: "r", period: period)]
            ))

            XCTAssertEqual(kinds(payments), ["automatic": .pending, "byHand": .paid])
            XCTAssertFalse(payments.contains(where: \.isAutoPaid))
        }
    }

    func testPeriodsWithOneStartAndDifferentEndsAreDifferentOnes() {
        let week = Period(startsAt: Period.june.startsAt, endsAt: "2026-06-29T12:00:00Z")
        let paid = attempt("june", for: "r", .succeeded, period: .june)
        let open = attempt("week", for: "r", .unresolved, period: week, isAutomatic: true)

        let received = old(attempts: [paid], receipts: [receipt("week", for: "r", period: week)])
        let confirmed = old(attempts: [paid, open], receipts: [receipt("receipt", for: "r", period: week)])
        let unconfirmed = old(attempts: [open], receipts: [receipt("june", for: "r", period: .june)])

        XCTAssertEqual(kinds(LegacyPaykitPayment.payments(in: received)), ["june": .paid, "week": .paid])
        XCTAssertEqual(kinds(LegacyPaykitPayment.payments(in: confirmed)), ["june": .paid, "week": .paid])
        XCTAssertEqual(kinds(LegacyPaykitPayment.payments(in: unconfirmed)), ["june": .paid, "week": .pending])
    }

    private func kinds(_ payments: [LegacyPaykitPayment]) -> [String: LegacyPaykitPayment.Kind] {
        Dictionary(uniqueKeysWithValues: payments.map { ($0.id, $0.kind) })
    }

    func testAPaymentKeepsItsNoteAndThatAnAllowanceMadeItHoweverOldItIs() async throws {
        state = .success(old(
            attempts: [
                attempt("period", for: "r1", .succeeded, period: .june, isAutomatic: true, note: "Coffee club"),
                attempt("byHand", for: "r2", .succeeded, note: "Lunch"), attempt("noMessage", for: "r3", .succeeded),
                attempt("open", for: "r4", .unresolved, isAutomatic: true),
            ],
            receipts: [receipt("received", for: "r5", madeHere: true, note: "Concert tickets")]
        ))

        try await run(start())

        let stored = try store.current().legacyPayments(of: PaykitWalletContacts.peer(Self.owner))
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: stored.map { ($0.id, $0.note) }), [
            "period": "Coffee club", "byHand": "Lunch", "noMessage": "", "open": "", "received": "Concert tickets",
        ])
        XCTAssertEqual(stored.filter(\.isAutoPaid).map(\.id), ["period"])
    }

    func testAPaymentMadeTellsWhatForARequestOrOnePeriodOfASubscriptionAlsoAPendingOne() {
        let payments = LegacyPaykitPayment.payments(in: old(
            attempts: [
                attempt("once", for: "r1", .succeeded), attempt("june", for: "r2", .succeeded, period: .june),
                attempt("confirmed", for: "r2", .unresolved, period: .july), attempt("open", for: "r3", .unresolved),
                attempt("failed", for: "r4", .failed),
            ],
            receipts: [
                receipt("receipt", for: "r2", period: .july), receipt("noAttempt", for: "r5", period: .sameJune), receipt("noRequest", for: nil),
                receipt("received", for: "r6", madeHere: true),
                receipt("noTimes", for: "r7", period: Period(startsAt: "June", endsAt: "July")),
            ]
        ))

        XCTAssertEqual(Dictionary(uniqueKeysWithValues: payments.map { ($0.id, $0.paidFor) }).filter { !$0.value.isEmpty }, [
            "once": "r1", "june": "r2|1782129600000|1784721600000", "confirmed": "r2|1784721600000|1787400000000",
            "open": "r3", "noAttempt": "r5|1782129600000|1784721600000", "noTimes": "r7|June|July",
        ])
        XCTAssertEqual(payments.count, 9)
    }

    func testAPaymentTwoCopiesHaveUnderDifferentIDsShowsOnceWhicheverCameFirst() throws {
        let identity = try PaykitWalletContacts.peer(Self.owner)
        for (period, samePeriod) in [(nil, nil), (.june, .sameJune)] as [(Period?, Period?)] {
            // In the older copy a proof or a receipt tells that the attempt went through, in the newer one it failed.
            let older = LegacyPaykitPayment.payments(in: old(attempts: [attempt("b", for: "r", .succeeded, period: period)]))
            let failed = attempt("b", for: "r", .failed, period: period)
            let withProof = old(attempts: [failed, attempt("proof", for: "r", .succeeded, period: samePeriod)])
            let withReceipt = old(attempts: [failed], receipts: [receipt("a", for: "r", period: samePeriod)])
            for newer in [withProof, withReceipt].map(LegacyPaykitPayment.payments) {
                for (first, second) in [(older, newer), (newer, older)] {
                    var (here, other) = (PaykitWalletBackup(), PaykitWalletBackup())
                    here.addLegacyPayments(first, of: identity)
                    other.addLegacyPayments(second, of: identity)
                    var joined = here
                    joined.add(other)
                    here.addLegacyPayments(second, of: identity)

                    for backup in [joined, here] {
                        XCTAssertEqual(backup.legacyPayments(of: identity).map(\.id), ["b"], "The earlier one, then the lower ID")
                        let saved = backup.parts["legacyImport"]?.object?[identity.hex]?.object?["rows"]?.object
                        XCTAssertEqual(saved.map { Set($0.keys) }, Set(newer.map(\.id)), "Both stay saved")
                    }
                }
            }
        }
    }

    func testAPendingPaymentShowsUntilAPaidOneForTheSameIsThereWhicheverCopyHasIt() throws {
        let identity = try PaykitWalletContacts.peer(Self.owner)
        func shown(_ backup: PaykitWalletBackup) -> Set<String> {
            Set(backup.legacyPayments(of: identity).map(\.id))
        }
        for period in [nil, Period.june] {
            let older = LegacyPaykitPayment.payments(in: old(attempts: ["a", "b"].map { attempt($0, for: "r", .unresolved, period: period) }))
            var otherContact = attempt("otherContact", for: "r", .succeeded, period: period)
            otherContact.counterparty = Self.robin
            let others = LegacyPaykitPayment.payments(in: old(attempts: [
                otherContact, attempt("otherRequest", for: "r2", .succeeded, period: period),
                attempt("otherPeriod", for: "r", .succeeded, period: Period(startsAt: Period.june.startsAt, endsAt: "2026-06-29T12:00:00Z")),
            ]))
            var pending = PaykitWalletBackup()
            pending.addLegacyPayments(older, of: identity)
            XCTAssertEqual(shown(pending), ["a", "b"], "Neither is known to be the other")
            pending.addLegacyPayments(others, of: identity)
            XCTAssertEqual(shown(pending), ["a", "b", "otherContact", "otherRequest", "otherPeriod"], "Only one for the same counts")

            let newer = LegacyPaykitPayment.payments(in: old(attempts: [attempt("c", for: "r", .succeeded, period: period)])) + others
            for (first, second) in [(older, newer), (newer, older)] {
                var (here, other) = (PaykitWalletBackup(), PaykitWalletBackup())
                here.addLegacyPayments(first, of: identity)
                other.addLegacyPayments(second, of: identity)
                var joined = here
                joined.add(other)
                here.addLegacyPayments(second, of: identity)

                for backup in [joined, here] {
                    XCTAssertEqual(shown(backup), ["c", "otherContact", "otherRequest", "otherPeriod"])
                    let saved = backup.parts["legacyImport"]?.object?[identity.hex]?.object?["rows"]?.object
                    XCTAssertEqual(saved?.count, 6, "All stay saved")
                }
            }
        }
    }

    func testPaymentsForSomethingElseOrNotKnownWhatForAllShow() throws {
        let identity = try PaykitWalletContacts.peer(Self.owner)
        let shorter = Period(startsAt: Period.june.startsAt, endsAt: "2026-06-29T12:00:00Z")
        var otherContact = attempt("otherContact", for: "r", .succeeded)
        otherContact.counterparty = Self.robin
        let payments = LegacyPaykitPayment.payments(in: old(
            attempts: [
                attempt("june", for: "r", .succeeded, period: .june), attempt("july", for: "r", .succeeded, period: .july),
                attempt("week", for: "r", .succeeded, period: shorter), attempt("once", for: "r", .succeeded),
                attempt("otherRequest", for: "r2", .succeeded), otherContact,
            ],
            receipts: [receipt("received", for: "r", madeHere: true, period: .june)]
        ))
        // As a build before this one saved them.
        let earlier = ["x", "y"].map {
            LegacyPaykitPayment(
                id: $0, contact: "pubky\(Self.alex)", amount: Amount(asset: "usd", value: "12.34"), at: 1_782_133_200_000, kind: .paid
            )
        }
        var backup = PaykitWalletBackup()

        backup.addLegacyPayments(payments + earlier, of: identity)

        XCTAssertEqual(Set(backup.legacyPayments(of: identity).map(\.id)), Set((payments + earlier).map(\.id)))
        XCTAssertEqual(payments.count, 7)
    }

    /// The IDs are those 3.2.1 made for these payments of Alex.
    func testAPaymentWhoseReceiptWasSentOn32StillSaysSo() async throws {
        let (lightning, onchain, unsent) = (
            String(repeating: "a1", count: 32), String(repeating: "b2", count: 32), String(repeating: "c3", count: 32)
        )
        let ids = (
            lightning: "6f54dde8-aa4d-4f14-8f52-4bf3f0f19b67", onchain: "f7d75f37-f355-477f-aac2-79438646e4bc",
            usdt: "b7ebc051-e71b-41ad-8fe6-9f6d8332980b", unsent: "cad1a392-2929-4eac-b6fc-e52574c4e869"
        )
        state = .success(old(receipts: [
            receipt(ids.lightning, for: "4f1c2a3b-1d2e-4f5a-8b6c-7d8e9f0a1b2c", madeHere: true),
            receipt(ids.onchain, for: "5a1c2a3b-1d2e-4f5a-8b6c-7d8e9f0a1b2c", madeHere: true, period: .june),
            receipt(ids.usdt, for: "6b1c2a3b-1d2e-4f5a-8b6c-7d8e9f0a1b2c", madeHere: true),
            receipt(ids.unsent, for: "7c1c2a3b-1d2e-4f5a-8b6c-7d8e9f0a1b2c", madeHere: true),
        ]))
        walletBackup = backupWithCopy([
            "sentReceipts": .object([
                "pubky\(Self.owner)": .array([ids.lightning, ids.onchain, ids.usdt].map(JSONValue.string)),
                "pubky\(Self.robin)": .array([.string(ids.unsent)]),
            ]),
            "usdt": .object(["receipts": .array([.object([
                "transferId": .string("0xReceived:1"), "identity": .string("pubky\(Self.owner)"),
                "requestId": .object(["paymentRequestId": .string("r"), "counterparty": .string("pubky\(Self.alex)")]),
            ])])]),
        ])
        received = .failure(Dropped())
        try await run(start())
        XCTAssertTrue(try isDone, "Nothing else waits for the activity")
        XCTAssertEqual(PaykitRestoredReceipts(defaults: defaults).load(), ["0xreceived:1"])

        received = .success([lightning.uppercased(), onchain, unsent, String(repeating: "d4", count: 32)])
        try await run(start())

        XCTAssertEqual(PaykitRestoredReceipts(defaults: defaults).load(), ["0xreceived:1", lightning, onchain])
    }

    /// As when Pubky Ring holds the key the homeserver's state is read with.
    func testAReceiptSentOn32ComesFromTheBackupsCopyWithoutTheHomeserver() async throws {
        let id = "6f54dde8-aa4d-4f14-8f52-4bf3f0f19b67"
        state = .failure(LegacyPaykitBackupError.StateUnavailable)
        copy = .success(old(receipts: [receipt(id, for: "4f1c2a3b-1d2e-4f5a-8b6c-7d8e9f0a1b2c", madeHere: true)]))
        walletBackup = backupWithCopy(["sentReceipts": .object(["pubky\(Self.owner)": .array([.string(id)])])])
        received = .success([String(repeating: "a1", count: 32)])

        try await run(start())

        XCTAssertEqual(PaykitRestoredReceipts(defaults: defaults).load(), [String(repeating: "a1", count: 32)])
    }

    func testAReceiptSentOn32WaitsForItsPaymentAfterTheImportIsDoneWithoutTheHomeserver() async throws {
        receiveOn32()

        // Right after a restore the activity can still be empty, or hold a part.
        received = .success([])
        let firstStart = start()
        try await run(firstStart)
        XCTAssertTrue(try isDone)
        await assertLists(saved: [Self.alex], blocked: [])
        received = .success([Self.lightning])
        now += 61
        try await run(firstStart)
        XCTAssertEqual(PaykitRestoredReceipts(defaults: defaults).load(), [], "Only another start looks again")

        state = .failure(LegacyPaykitBackupError.StateUnavailable)
        walletBackup = .failure(Dropped())
        try await wallet.removeKeptPeer(peer: PaykitWalletContacts.peer(Self.alex))
        try await run(start())
        XCTAssertEqual(PaykitRestoredReceipts(defaults: defaults).load(), [Self.lightning])

        received = .success([Self.lightning, Self.onchain])
        try await run(start())
        XCTAssertEqual(PaykitRestoredReceipts(defaults: defaults).load(), [Self.lightning, Self.onchain])

        let reads = activityReads
        try await run(start())
        XCTAssertEqual(activityReads, reads, "Nothing is left to look for")
        XCTAssertEqual(fetches.count, 1)
        await assertLists(saved: [], blocked: [], "Whom the user deleted since doesn't come back")
    }

    func testAReceiptSentOn32HasItsWholeDayFromTheFirstLookAlsoAfterAnImportCutShort() async throws {
        receiveOn32()
        await wallet.fail([Self.alex])
        await assertRunFails(start())

        now += 24 * 3600
        await wallet.fail([])
        state = .failure(LegacyPaykitBackupError.StateUnavailable)
        received = .success([])
        try await run(start())
        received = .success([Self.lightning, Self.onchain])
        try await run(start())

        XCTAssertEqual(PaykitRestoredReceipts(defaults: defaults).load(), [Self.lightning, Self.onchain])
    }

    func testReceiptsOf32ThatAnotherPhonesBackupBringsMeanwhileAreKept() async throws {
        let identity = try PaykitWalletContacts.peer(Self.owner)
        var left: Set<String> {
            get throws { try Set(store.current().legacyReceipts(of: identity).keys) }
        }
        receiveOn32()
        received = .success([Self.lightning])
        duringFetch = { self.bring("during the read") }
        duringActivityRead = { self.bring("during the look") }

        try await run(start())
        XCTAssertEqual(try left, ["during the read", "during the look", "f7d75f37-f355-477f-aac2-79438646e4bc"])

        now += 24 * 3600
        duringActivityRead = { self.bring("during the last look") }
        try await run(start())
        XCTAssertEqual(try left, ["during the last look"])
    }

    func testAReceiptSentOn32WaitsADayForItsPaymentFromTheFirstLookForIt() async throws {
        receiveOn32()
        let readable = state
        state = .failure(LegacyPaykitBackupError.StateUnavailable)
        await assertRunFails(start())

        // The import alone took a day.
        now += 24 * 3600
        state = readable
        try await run(start())

        now += 23 * 3600
        received = .success([Self.lightning])
        try await run(start())

        // Also when the activity can't be read then.
        now += 3600
        received = .failure(Dropped())
        try await run(start())

        received = .success([Self.lightning, Self.onchain])
        try await run(start())
        XCTAssertEqual(PaykitRestoredReceipts(defaults: defaults).load(), [Self.lightning])
        XCTAssertTrue(try isDone)
    }

    private static let lightning = String(repeating: "a1", count: 32)
    private static let onchain = String(repeating: "b2", count: 32)

    /// Adds another phone's backup, which waits for the payment of the receipt with this ID.
    private func bring(_ id: String) {
        let receipts = #"{"since":\#(Int(now.timeIntervalSince1970 * 1000)),"occasions":{"\#(id)":"payer|request|"}}"#
        do {
            let identity = try PaykitWalletContacts.peer(Self.owner).hex
            let backup = Data(#"{"legacyImport":{"\#(identity)":{"receipts":\#(receipts)}}}"#.utf8)
            let other = try JSONDecoder().decode(PaykitWalletBackup.self, from: backup)
            try store.update { $0.add(other) }
        } catch {
            XCTFail("\(error)")
        }
    }

    /// Two payments of Alex, `lightning` and `onchain`, for which 3.2.1 sent a receipt with these IDs.
    private func receiveOn32() {
        let ids = ["6f54dde8-aa4d-4f14-8f52-4bf3f0f19b67", "f7d75f37-f355-477f-aac2-79438646e4bc"]
        state = .success(LegacyPaykitBackup(contacts: [contact(Self.alex, "Alex")], blockedPublicKeys: [], paymentAttempts: [], receipts: [
            receipt(ids[0], for: "4f1c2a3b-1d2e-4f5a-8b6c-7d8e9f0a1b2c", madeHere: true),
            receipt(ids[1], for: "5a1c2a3b-1d2e-4f5a-8b6c-7d8e9f0a1b2c", madeHere: true, period: .june),
        ]))
        walletBackup = backupWithCopy(["sentReceipts": .object(["pubky\(Self.owner)": .array(ids.map(JSONValue.string))])])
    }

    func testAPaymentPendingInTheBackupsCopyGoesOnceTheHomeserverSaysItFailed() async throws {
        walletBackup = backupWithCopy()
        copy = .success(old(attempts: [attempt("a1", for: "r1", .unresolved)]))
        state = .failure(LegacyPaykitBackupError.StateUnavailable)
        try await run(start())
        XCTAssertEqual(try payments, ["a1": .pending])

        // The wallet backup can't be read this time, so the import isn't done and runs again.
        state = .success(old(attempts: [attempt("a1", for: "r1", .failed), attempt("a2", for: "r1", .succeeded)]))
        walletBackup = .failure(Dropped())
        try await run(start())
        XCTAssertEqual(try payments, ["a2": .paid], "The payment made again isn't listed twice")
        XCTAssertFalse(try isDone)

        state = .failure(LegacyPaykitBackupError.StateUnavailable)
        walletBackup = backupWithCopy()
        try await run(start())
        XCTAssertEqual(try payments, ["a2": .paid], "The older copy still says it is pending")
    }

    func testAPaymentThatWasStillPendingInTheBackupsCopyIsPaidOnceTheHomeserverSaysSo() async throws {
        walletBackup = backupWithCopy()
        copy = .success(old(attempts: [attempt("a1", for: "r1", .unresolved), attempt("a2", for: "r2", .succeeded)]))
        state = .failure(LegacyPaykitBackupError.StateUnavailable)
        try await run(start())
        XCTAssertEqual(try payments, ["a1": .pending, "a2": .paid])

        state = .success(old(attempts: [attempt("a1", for: "r1", .succeeded)]))
        try await run(start())

        XCTAssertEqual(try payments, ["a1": .paid, "a2": .paid])
        XCTAssertTrue(try isDone)
    }

    /// What an updated wallet backs up, with the encoders and decoders of a backup and a restore, on a phone with no records.
    func testAWalletRestoredAfterTheUpdateShowsTheHistoryOnceAndStartsNothing() async throws {
        let activity = Bitkit.CoreService.shared.activity
        let databases = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        func openDatabase(_ name: String) throws {
            let directory = databases.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            _ = try initDb(basePath: directory.path)
        }
        await drainCoreServiceQueue()
        addTeardownBlock {
            await self.drainCoreServiceQueue()
            await self.repointCoreToAppStorage()
            try? FileManager.default.removeItem(at: databases)
        }
        let alex = JSONValue.string("pubky\(Self.alex)")
        walletBackup = backupWithCopy(["allowances": .object(["pubky\(Self.owner)": .object([
            "groups": .array([.object([
                "id": .string("g"), "counterparty": alex, "allowanceIds": .array([.string("ended"), .string("active")]),
            ])]),
            "automaticSpends": .array([]), "endedAllowanceIds": .array([.string("pubky\(Self.alex)/ended")]),
        ])])])
        state = .success(old(attempts: [
            attempt("a1", for: "plan", .succeeded, period: .june, note: "Coffee plan"),
            attempt("a2", for: "beans", .succeeded, note: "Coffee beans"),
            attempt("a3", for: "plan", .succeeded, period: .july, note: "Coffee plan"),
        ]))

        try openDatabase("updated")
        try await activity.upsertList(["a1", "a2", "a3"].map { id in
            .lightning(LightningActivity(
                walletId: WalletScope.default, id: "payment-\(id)", txType: .sent, status: .succeeded, value: 1700, fee: nil, invoice: "lnbc1",
                message: "", timestamp: 1, preimage: nil, contact: nil, createdAt: nil, updatedAt: nil, seenAt: nil
            ))
        })
        try await activity.appendTags(toActivity: "payment-a2", ["before-the-restore"], walletId: WalletScope.default)
        let updated = start()
        try await run(updated)
        XCTAssertEqual(noticesShown(updated), 1)
        let identity = try PaykitWalletContacts.peer(Self.owner)
        let history = try store.current().legacyPayments(of: identity)
        XCTAssertEqual(history.map(\.id), ["a1", "a2", "a3"])
        XCTAssertEqual(history.map(\.note), ["Coffee plan", "Coffee beans", "Coffee plan"])
        XCTAssertEqual(Set(history.map(\.kind)), [.paid])

        let records = PaykitBackedUpRecords(
            saved: store, usdtContacts: PaykitUsdtContacts(defaults: defaults), receipts: PaykitRestoredReceipts(defaults: defaults),
            identity: { nil }, restoreRequests: { _, _ in }
        )
        let kept = try walletBackup.get()
        let backedUpWallet = try JSONEncoder().encode(WalletBackupV1(
            version: 1, createdAt: 1, transfers: [], watchOnlyAccounts: nil, watchOnlyAccountAllocationState: nil,
            paykitSdkBackupState: kept.paykitSdkBackupState, paykitPaymentState: kept.paymentState(activeOnchainAttempt: nil),
            paykitWallet: records.snapshot()
        ))
        let before = try await activity.activityBackupSnapshot()
        let backedUpActivity = try JSONEncoder().encode(ActivityBackupV1(
            version: 1, createdAt: 1, activities: before.activities, activityTags: before.tags, closedChannels: before.closedChannels
        ))

        try openDatabase("restored")
        saved.withLock { $0 = nil }
        defaults = try makeIsolatedDefaults()
        await wallet.forgetWrites()
        let restoredWallet = try JSONDecoder().decode(WalletBackupV1.self, from: backedUpWallet)
        walletBackup = .success(LegacyPaykitWalletBackup(restoredWallet, recoveredUsdtPayments: []))
        let restoredRecords = try XCTUnwrap(restoredWallet.paykitWallet)
        try store.update { $0.add(restoredRecords) }
        let migration = BackupFieldMigration.apply(backedUpActivity, fieldMigrations: [
            "activities": migrateBackupActivitiesJson, "activityTags": migrateBackupActivityTagsJson,
        ])
        let restoredActivity = try JSONDecoder().decode(ActivityBackupV1.self, from: AndroidBackupJson.normalized(migration.data))
        try await activity.upsertList(restoredActivity.activities)
        try await activity.upsertTags(restoredActivity.activityTags)

        for _ in 1 ... 2 {
            let opened = start()
            let isIn = try await run(opened)
            XCTAssertTrue(isIn)
            XCTAssertEqual(try store.current().legacyPayments(of: identity), history)
            XCTAssertEqual(noticesShown(opened), 0, "The user was told on the phone before")
            let after = try await activity.activityBackupSnapshot()
            XCTAssertEqual(after.activities.map(\.activityId).sorted(), ["payment-a1", "payment-a2", "payment-a3"])
            XCTAssertEqual(after.tags.map(\.activityId), ["payment-a2"])
            XCTAssertEqual(after.tags.map(\.tags), [["before-the-restore"]])
        }
        XCTAssertEqual(fetches, [1], "What 3.2 left is not read again")
        let writes = await wallet.writes
        XCTAssertEqual(writes, [], "Nothing is accepted, paid or changed")
    }

    // MARK: - The notice

    /// The allowances `identity` granted alex, those that paid alex by themselves, those whose proposal it answered, such as one
    /// it received, and those that ended by their contact and ID, as both apps' 3.2 wrote them.
    private func allowances(
        _ identity: String, ids: [String] = [], paid: [String] = [], answered: [String] = [], ended: [(contact: String, id: String)]?
    ) -> JSONValue {
        let group = JSONValue.object([
            "id": .string("group"), "counterparty": .string("pubky\(Self.alex)"), "createdAt": .string("2026-06-22T12:00:00.000Z"),
            "allowanceIds": .array(ids.map { .string($0) }),
        ])
        let spends = paid.map { id in
            JSONValue.object([
                "attemptId": .string("attempt-\(id)"), "counterparty": .string("pubky\(Self.alex)"), "allowanceId": .string(id),
                "amountSats": .int(1500), "admittedAt": .string("2026-08-01T12:00:00.000Z"),
            ])
        }
        return .object([identity: .object([
            "groups": .array(ids.isEmpty ? [] : [group]),
            "automaticSpends": .array(spends),
            "presentedProposalIds": .array(answered.map { .string("pubky\(Self.alex)/\($0)") }),
            "endedAllowanceIds": ended.map { .array($0.map { .string("pubky\($0.contact)/\($0.id)") }) } ?? .null,
        ])])
    }

    func testOnlyWhoHadARunningSubscriptionOrAllowanceIsTold() async throws {
        let owner = "pubky\(Self.owner)"
        now = try XCTUnwrap(BackupTimestamp.date("2026-08-20T12:00:00Z"))
        let oneTime = old(attempts: [attempt("a", for: "r", .unresolved)], receipts: [receipt("e", for: "s"), receipt("m", for: "t", madeHere: true)])
        let request = JSONValue.object(["paymentRequestId": .string("r"), "counterparty": .string(Self.alex)])
        let openRequests: [String: JSONValue] = [
            "acceptedOneTimeRequests": .object([owner: .array([request])]), "pendingProofs": .array([request]),
            "subscriptions": .object([owner: .object(["acceptances": .array([]), "presentedProposalIds": .array([request])])]),
        ]
        func accepted(by identity: String) -> [String: JSONValue] {
            ["subscriptions": .object([identity: .object([
                "acceptances": .array([.object(["id": request, "acceptedAt": .string("2026-01-19T12:00:00Z")])]),
                "presentedProposalIds": .array([]),
            ])])]
        }
        let cases: [(String, LegacyPaykitBackup, [String: JSONValue], Bool)] = [
            ("nothing", old(), [:], false),
            ("open requests, and an open proposal of a subscription", oneTime, openRequests, false),
            ("an accepted subscription whose periods were paid by hand", oneTime, accepted(by: owner), true),
            ("one another identity accepted", old(), accepted(by: "pubky\(Self.robin)"), false),
            ("a running allowance", old(), ["allowances": allowances(owner, ids: ["1", "2"], ended: [(Self.alex, "1")])], true),
            ("a running allowance without a list of ended ones", old(), ["allowances": allowances(owner, ids: ["1"], ended: nil)], true),
            ("an ended allowance", old(), ["allowances": allowances(owner, ids: ["1", "2"], ended: [(Self.alex, "2"), (Self.alex, "1")])], false),
            ("a running one whose ID ended with another contact", old(),
             ["allowances": allowances(owner, ids: ["1"], ended: [(Self.robin, "1")])], true),
            ("one the payee asked for, known only by its payment", old(), ["allowances": allowances(owner, paid: ["1"], ended: [])], true),
            ("an ended one the payee asked for", old(), ["allowances": allowances(owner, paid: ["1"], ended: [(Self.alex, "1")])], false),
            ("another identity's allowance", old(), ["allowances": allowances("pubky\(Self.robin)", ids: ["1"], ended: [])], false),
            ("a received allowance", old(), ["allowances": allowances(owner, answered: ["1"], ended: [])], true),
            ("an ended received allowance", old(), ["allowances": allowances(owner, answered: ["1"], ended: [(Self.alex, "1")])], false),
            ("one another identity received", old(), ["allowances": allowances("pubky\(Self.robin)", answered: ["1"], ended: [])], false),
            ("a paid subscription", old(attempts: [attempt("a", for: "r", .succeeded, period: .july)]), [:], true),
            ("one whose next payment is late", old(attempts: [attempt("a", for: "r", .succeeded, period: .june)]), [:], true),
            ("one whose payment failed", old(attempts: [attempt("a", for: "r", .failed, period: .july)]), [:], false),
            ("one only a receipt tells of", old(receipts: [receipt("e", for: "r", period: .july)]), [:], true),
            ("the user's own", old(receipts: [receipt("e", for: "r", madeHere: true, period: .july)]), [:], true),
        ]
        for (name, old, paymentState, isTold) in cases {
            saved.withLock { $0 = nil }
            state = .success(old)
            walletBackup = backupWithCopy(paymentState)
            let legacyImport = start()

            try await run(legacyImport)

            XCTAssertEqual(noticesShown(legacyImport), isTold ? 1 : 0, name)
            XCTAssertTrue(try isDone, name)
        }

        saved.withLock { $0 = nil }
        now = try XCTUnwrap(BackupTimestamp.date("2026-08-21T12:00:01Z"))
        state = .success(old(attempts: [attempt("a", for: "r", .succeeded, period: .june)]))
        let legacyImport = start()
        try await run(legacyImport)
        XCTAssertEqual(noticesShown(legacyImport), 0, "A whole period went by without a payment")
    }

    func testAnAppClosedBehindThePinScreenStillShowsTheNoticeOnceAtTheNextStart() async throws {
        walletBackup = backupWithCopy(["allowances": allowances(Self.owner, ids: ["1"], ended: [])])
        state = .success(current)

        let isIn = try await run(start())

        XCTAssertTrue(isIn, "The Shop's sellers don't wait for the notice")
        XCTAssertFalse(try isDone)

        let nextStart = start()
        try await run(nextStart)
        XCTAssertEqual(noticesShown(nextStart, for: Self.robin), 0, "Not to another identity")
        XCTAssertEqual(noticesShown(nextStart), 1)
        XCTAssertEqual(noticesShown(nextStart), 0)
        XCTAssertTrue(try isDone)
        await assertLists(saved: [Self.alex], blocked: [Self.robin, Self.blocked])

        let laterStart = start()
        try await run(laterStart)
        XCTAssertEqual(noticesShown(laterStart), 0)
        XCTAssertEqual(fetches.count, 2)
    }

    func testTheNoticeShownFromTheBackupsCopyIsNotShownAgainFromTheHomeserver() async throws {
        walletBackup = backupWithCopy(["allowances": allowances(Self.owner, ids: ["1"], ended: [])])
        copy = .success(uploaded)
        state = .failure(LegacyPaykitBackupError.StateUnavailable)
        let offline = start()
        try await run(offline)
        XCTAssertEqual(noticesShown(offline), 1)
        XCTAssertFalse(try isDone, "The homeserver is still to be asked")

        state = .success(current)
        let online = start()
        try await run(online)

        XCTAssertEqual(noticesShown(online), 0)
        XCTAssertTrue(try isDone)
    }

    func testANoticeTheUsersOtherPhoneShowedMeanwhileIsNotShownAgain() async throws {
        walletBackup = backupWithCopy(["allowances": allowances(Self.owner, ids: ["1"], ended: [])])
        state = .success(current)
        let legacyImport = start()
        try await run(legacyImport)
        let identity = try PaykitWalletContacts.peer(Self.owner)
        try store.update { $0.setLegacyNoticeShown(of: identity) }

        XCTAssertEqual(noticesShown(legacyImport), 0)
        XCTAssertTrue(try isDone)
    }

    func testANoticeStaysDueWhileItCannotBeReadWhetherItWasShown() async throws {
        walletBackup = backupWithCopy(["allowances": allowances(Self.owner, ids: ["1"], ended: [])])
        state = .success(current)
        let legacyImport = start()
        try await run(legacyImport)

        isLocked.withLock { $0 = true }
        XCTAssertEqual(noticesShown(legacyImport), 0, "The user's other phone may have shown it")

        isLocked.withLock { $0 = false }
        XCTAssertEqual(noticesShown(legacyImport), 1)
        XCTAssertTrue(try isDone)
    }

    func testANoticeNotShownYetGoesWithASignOut() async throws {
        walletBackup = backupWithCopy(["allowances": allowances(Self.owner, ids: ["1"], ended: [])])
        state = .success(current)
        let legacyImport = start()
        try await run(legacyImport)

        legacyImport.reset()

        XCTAssertEqual(noticesShown(legacyImport), 0)
        try await run(legacyImport)
        XCTAssertEqual(noticesShown(legacyImport), 1)
    }

    func testANoticeThatWaitsOverTheEndOfThePeriodStaysDue() async throws {
        state = .success(old(attempts: [attempt("a", for: "r", .succeeded, period: .june)]))
        now = try XCTUnwrap(BackupTimestamp.date("2026-08-20T12:00:00Z"))
        try await run(start())

        now = try XCTUnwrap(BackupTimestamp.date("2026-08-21T12:00:01Z"))
        let nextStart = start()
        try await run(nextStart)
        XCTAssertEqual(noticesShown(nextStart), 1)
        XCTAssertTrue(try isDone)
    }

    /// What waits behind it can say why the identity left.
    func testTheNoticeOnScreenGoesWithItsIdentityButNoOtherToast() async throws {
        let toasts = ToastWindowManager.shared
        await hideToasts()
        walletBackup = backupWithCopy(["allowances": allowances(Self.owner, ids: ["1"], ended: [])])
        state = .success(current)
        let legacyImport = start()
        try await run(legacyImport)
        legacyImport.showDueNotice(for: Self.owner) {
            toasts.showToast(Bitkit.Toast(
                type: .info, title: "Ended", autoHide: false, accessibilityIdentifier: LegacyPaykitImport.noticeIdentifier,
                interruptible: false
            ))
        }
        toasts.showToast(Bitkit.Toast(type: .error, title: "Session expired"))
        XCTAssertEqual(toasts.currentToast?.title, "Ended")

        legacyImport.reset()
        XCTAssertNil(toasts.currentToast)
        XCTAssertTrue(try isDone, "It was shown")
        let shown = await hideToasts()
        XCTAssertEqual(shown.map(\.title), ["Session expired"])

        toasts.showToast(Bitkit.Toast(type: .success, title: "Signed out"))
        legacyImport.reset()
        let shownNext = await hideToasts()
        XCTAssertEqual(shownNext.map(\.title), ["Signed out"])
    }

    func testANoticeCountsAsShownOnlyOnceNoOtherToastIsInFrontOfIt() async throws {
        let toasts = ToastWindowManager.shared
        addTeardownBlock { @MainActor in toasts.hideToast() }
        let identity = try PaykitWalletContacts.peer(Self.owner)
        walletBackup = backupWithCopy(["allowances": allowances(Self.owner, ids: ["1"], ended: [])])
        state = .success(current)
        let signedOut = start()
        try await run(signedOut)
        toasts.showToast(Bitkit.Toast(type: .error, title: "Update your profile", autoHide: false, interruptible: false))
        toasts.showToast(Bitkit.Toast(type: .success, title: "Back online", visibilityTime: 0.1))
        XCTAssertEqual(noticesShown(signedOut), 0)
        XCTAssertFalse(try store.current().isLegacyNoticeShown(of: identity))
        signedOut.reset()

        // The app was killed meanwhile, so the next start finds it due again.
        let nextStart = start()
        try await run(nextStart)
        XCTAssertEqual(noticesShown(nextStart), 0)
        let isFree = expectation(description: "Both toasts are gone")
        let subscription = toasts.becameFree.sink {
            XCTAssertEqual(self.noticesShown(signedOut), 0)
            XCTAssertEqual(self.noticesShown(nextStart), 1)
            isFree.fulfill()
        }
        defer { subscription.cancel() }
        toasts.hideToast()
        await fulfillment(of: [isFree], timeout: 10)
        XCTAssertTrue(try store.current().isLegacyNoticeShown(of: identity))
        XCTAssertTrue(try isDone)

        let laterStart = start()
        try await run(laterStart)
        XCTAssertEqual(noticesShown(laterStart), 0)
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
        XCTAssertEqual(try names, [:])
        XCTAssertEqual(fetches.count, 5, "A failed run waits before the next one")
    }

    /// An empty list says that nothing was paid only once it is over, and waits for no payments that can't come.
    func testItTellsWhetherPaymentsCanStillCome() async throws {
        let news = expectation(forNotification: PaykitWalletRequests.changedNotification, object: nil)
        state = .failure(LegacyPaykitBackupError.StateUnavailable)
        var legacyImport = start()
        XCTAssertEqual(legacyImport.progress(), .due)
        await assertRunFails(legacyImport)
        XCTAssertEqual(legacyImport.progress(), .unreached)
        await fulfillment(of: [news], timeout: 1)

        now += 61
        state = .success(current)
        duringFetch = { XCTAssertEqual(legacyImport.progress(), .unreached, "While it is tried again") }
        try await run(legacyImport)
        XCTAssertEqual(legacyImport.progress(), .over)
        XCTAssertEqual(start().progress(), .over, "Once done, a later start waits for nothing")
        duringFetch = nil

        openIdentity = nil
        saved.withLock { $0 = nil }
        XCTAssertEqual(start().progress(), .over, "Without a wallet nothing comes")
        openIdentity = "pubky\(Self.owner)"

        for (error, backup, progress) in [
            (LegacyPaykitBackupError.InvalidBackup as Error, Result.success(LegacyPaykitWalletBackup()), .over),
            (LegacyPaykitImport.KeyNotHeld(), .success(LegacyPaykitWalletBackup()), .over),
            (LegacyPaykitBackupError.InvalidBackup, .failure(Dropped()), .unreached),
            (LegacyPaykitBackupError.StateUnavailable, .success(LegacyPaykitWalletBackup(paykitSdkBackupState: "damaged")), .unreached),
        ] as [(Error, Result<LegacyPaykitWalletBackup, Error>, LegacyPaykitImport.Progress)] {
            saved.withLock { $0 = nil }
            (state, walletBackup) = (.failure(error), backup)
            legacyImport = start()
            await assertRunFails(legacyImport)
            XCTAssertEqual(legacyImport.progress(), progress, "\(error), \(backup)")
        }

        now += 24 * 3600
        XCTAssertEqual(legacyImport.progress(), .over, "It is waited for no longer than a day")

        saved.withLock { $0 = nil }
        (state, walletBackup) = (.success(nil), .success(LegacyPaykitWalletBackup(paykitSdkBackupState: "damaged")))
        legacyImport = start()
        await assertRunFails(legacyImport)
        XCTAssertEqual(legacyImport.progress(), .over, "The backup's copy stays damaged")
    }

    func testItIsWaitedForNoLongerThanADayWhateverKeepsThePaymentsOut() async throws {
        state = .success(current)
        deletionsError = Dropped()
        let legacyImport = start()
        for _ in 1 ... 2 {
            await assertRunFails(legacyImport)
            XCTAssertEqual(legacyImport.progress(), .unreached)
            now += 12 * 3600
        }
        XCTAssertEqual(legacyImport.progress(), .over)
        let news = expectation(forNotification: PaykitWalletRequests.changedNotification, object: nil)
        await assertRunFails(legacyImport)
        await fulfillment(of: [news], timeout: 1)
        XCTAssertEqual(legacyImport.progress(), .over)

        deletionsError = nil
        now += 61
        let payments = expectation(forNotification: PaykitWalletRequests.changedNotification, object: nil)
        try await run(legacyImport)
        XCTAssertTrue(try isDone, "It is still tried")
        await fulfillment(of: [payments], timeout: 1)
    }

    /// As without a connection, where no later try tells it.
    func testAListThatWaitsIsReadAgainOnceTheDayIsOver() async {
        state = .failure(LegacyPaykitBackupError.StateUnavailable)
        await assertRunFails(start())
        let legacyImport = start()
        now += 24 * 3600 - 0.3
        XCTAssertEqual(legacyImport.progress(), .due, "After a start of the app")
        isLocked.withLock { $0 = true }
        XCTAssertEqual(legacyImport.progress(), .unreached, "The keychain can't be read for a moment")
        isLocked.withLock { $0 = false }

        let news = expectation(forNotification: PaykitWalletRequests.changedNotification, object: nil)
        await fulfillment(of: [news], timeout: 2)
        now += 0.3
        XCTAssertEqual(legacyImport.progress(), .over)
    }

    /// The backup's copy can name someone the user added back since, so it blocks nobody.
    func testWithoutTheKeyFromRingNoOtherPaymentsComeThanTheBackups() async throws {
        (state, walletBackup, copy) = (.failure(LegacyPaykitImport.KeyNotHeld()), backupWithCopy(), .success(uploaded))
        let legacyImport = start()
        let isIn = try await run(legacyImport)
        XCTAssertFalse(isIn, "The Shop's sellers wait")
        XCTAssertEqual(legacyImport.progress(), .over)
        await assertLists(saved: [Self.robin, Self.alex], blocked: [])

        now += 61
        state = .failure(LegacyPaykitBackupError.StateUnavailable)
        try await run(legacyImport)
        XCTAssertEqual(legacyImport.progress(), .over)
    }

    func testWhatItSavedThatCantBeReadNowSaysNothingOfThePayments() async throws {
        try await run(start())
        let legacyImport = start()
        isLocked.withLock { $0 = true }
        XCTAssertEqual(legacyImport.progress(), .unreached)
        isLocked.withLock { $0 = false }
        XCTAssertEqual(legacyImport.progress(), .over)

        saved.withLock { $0 = Data("damaged".utf8) }
        XCTAssertEqual(start().progress(), .over, "No later try reads it")
    }

    func testWithoutAConnectionItSaysSoUntilItRan() async throws {
        let legacyImport = start()
        legacyImport.waitForConnection()
        XCTAssertEqual(legacyImport.progress(), .unreached)

        try await run(legacyImport)
        XCTAssertEqual(legacyImport.progress(), .over)
        legacyImport.waitForConnection()
        XCTAssertEqual(legacyImport.progress(), .over)
    }

    func testATapOnTryAgainStartsTheNextTryWithoutAWait() async throws {
        state = .failure(LegacyPaykitBackupError.StateUnavailable)
        let legacyImport = start()
        await assertRunFails(legacyImport)
        state = .success(current)
        try await run(legacyImport)
        XCTAssertEqual(fetches.count, 1, "A failed run waits before the next one")

        let ended = expectation(description: "The run it started ended")
        legacyImport.retryNow {
            Task {
                _ = try? await self.run(legacyImport)
                ended.fulfill()
            }
        }
        await fulfillment(of: [ended], timeout: 2)
        XCTAssertEqual(fetches.count, 2)
        XCTAssertEqual(legacyImport.progress(), .over)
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

    func testAHomeserverStateUnreadableForADayIsWaitedForNoLongerAndTheBackupsCopyCounts() async throws {
        walletBackup = backupWithCopy()
        copy = .success(uploaded)
        state = .failure(LegacyPaykitBackupError.StateUnavailable)
        var isIn = try await run(start())
        XCTAssertFalse(isIn)

        now += 23 * 3600
        isIn = try await run(start())
        XCTAssertFalse(isIn, "The first try is what counts, also after a new start")
        await assertLists(saved: [Self.robin, Self.alex], blocked: [])

        now += 3600
        let legacyImport = start()
        for _ in 0 ..< 2 {
            isIn = try await run(legacyImport)
            XCTAssertTrue(isIn, "The Shop's sellers may come")
        }
        await assertLists(saved: [Self.robin, Self.alex], blocked: [Self.blocked])
        XCTAssertEqual(fetches.count, 3, "Not asked again in this start")
        XCTAssertFalse(try isDone, "The next start tries again")

        state = .success(current)
        try await run(start())
        await assertLists(saved: [Self.alex], blocked: [Self.robin, Self.blocked])
        XCTAssertTrue(try isDone)
    }

    func testAWalletBackupUnreadableForADayIsWaitedForNoLongerWhateverTheHomeserverSays() async throws {
        for error in [LegacyPaykitBackupError.StateUnavailable, .InvalidBackup] {
            saved.withLock { $0 = nil }
            wallet = FakeWallet()
            walletBackup = .failure(Dropped())
            state = .failure(error)
            await assertRunFails(start())

            now += 24 * 3600
            var isIn = try await run(start())
            XCTAssertTrue(isIn)
            await assertLists(saved: [], blocked: [])
            XCTAssertFalse(try isDone)

            state = .success(current)
            isIn = try await run(start())
            XCTAssertTrue(isIn)
            await assertLists(saved: [Self.alex], blocked: [Self.robin, Self.blocked])
            XCTAssertFalse(try isDone, "The backup's part is still missing")

            walletBackup = .success(LegacyPaykitWalletBackup())
            try await run(start())
            XCTAssertTrue(try isDone)
        }
    }

    func testACopyThatIsDamagedForADayIsWaitedForNoLonger() async throws {
        walletBackup = .success(LegacyPaykitWalletBackup(paykitSdkBackupState: "damaged"))
        await assertRunFails(start())

        now += 24 * 3600
        let isIn = try await run(start())

        XCTAssertTrue(isIn)
        XCTAssertFalse(try isDone)
    }

    func testOnlyATryThatCouldHaveReadSomethingCountsForTheDayOfWaiting() async throws {
        state = .failure(LegacyPaykitBackupError.StateUnavailable)
        duringFetch = { self.isSignedIn = false }
        await assertRunFails(start())
        XCTAssertTrue(try store.current().isEmpty, "Offline before the answer came")

        now += 48 * 3600
        isSignedIn = true
        duringFetch = nil
        await assertRunFails(start())
        XCTAssertFalse(try store.current().isEmpty)
        await assertRunFails(start())
    }

    func testOnceTheHomeserverWasReadTheBackupsOlderCopyNeverCountsAgain() async throws {
        // Since that copy the user unblocked one person, deleted Robin, and paid for a subscription.
        let read = LegacyPaykitBackup(
            contacts: [contact(Self.alex, "Alex work"), contact(Self.blocked, "Back")], blockedPublicKeys: [Self.robin],
            paymentAttempts: [attempt("a1", for: "r", .succeeded, period: .july)], receipts: []
        )
        let laterAnswers: [Result<LegacyPaykitBackup?, Error>] = [
            .failure(LegacyPaykitBackupError.StateUnavailable), .failure(LegacyPaykitBackupError.InvalidBackup), .success(nil),
        ]
        walletBackup = backupWithCopy()
        copy = .success(uploaded)
        for stop in [Self.robin, Self.blocked] {
            for answer in laterAnswers {
                saved.withLock { $0 = nil }
                wallet = FakeWallet()
                now = try XCTUnwrap(BackupTimestamp.date("2026-08-20T12:00:00Z"))
                state = .failure(LegacyPaykitBackupError.StateUnavailable)
                try await run(start())

                state = .success(read)
                await wallet.fail([stop])
                await assertRunFails(start())

                await wallet.fail([])
                state = answer
                now += 48 * 3600
                let legacyImport = start()
                let isIn = try await run(legacyImport)

                XCTAssertTrue(isIn)
                await assertLists(saved: [Self.alex, Self.blocked], blocked: [Self.robin], "Stopped at \(stop), then \(answer)")
                XCTAssertEqual(try payments, ["a1": .paid])
                XCTAssertEqual(noticesShown(legacyImport), 1)
                XCTAssertFalse(try isDone, "The next start asks the homeserver again")

                state = .success(read)
                try await run(start())
                XCTAssertTrue(try isDone)
                XCTAssertNil(try readState, "Not needed any more")
            }
        }
    }

    func testWhatTheUsersOtherPhoneReadOnTheHomeserverCountsHereUntilThisOneReadIt() async throws {
        // As both apps write it.
        let payment = #"{"contact":"pubky\#(Self.alex)","value":"12.34","asset":"usd","at":1782133200000,"kind":"paid","#
            + #""paidFor":"r|1784721600000|1787400000000"}"#
        let read = #"{"contacts":{"pubky\#(Self.alex)":"Alex","pubky\#(Self.blocked)":""},"blocked":["pubky\#(Self.robin)"],"#
            + #""payments":{"a1":\#(payment)},"hadSubscription":true}"#
        let identity = try PaykitWalletContacts.peer(Self.owner).hex
        let otherPhones = try JSONDecoder().decode(PaykitWalletBackup.self, from: JSONEncoder().encode(
            ["legacyImport": [identity: ["state": read]]]
        ))
        walletBackup = backupWithCopy()
        copy = .success(uploaded)
        state = .failure(LegacyPaykitBackupError.StateUnavailable)
        try store.update { $0.add(otherPhones) }

        try await run(start())

        await assertLists(saved: [Self.alex, Self.blocked], blocked: [Self.robin])
        XCTAssertEqual(try payments, ["a1": .paid])

        saved.withLock { $0 = nil }
        wallet = FakeWallet()
        state = .success(LegacyPaykitBackup(
            contacts: [contact(Self.alex, "Alex"), contact(Self.blocked, nil)], blockedPublicKeys: [Self.robin],
            paymentAttempts: [attempt("a1", for: "r", .succeeded, period: .july)], receipts: []
        ))
        now = try XCTUnwrap(BackupTimestamp.date("2026-08-20T12:00:00Z"))
        await wallet.fail([Self.robin])
        await assertRunFails(start())
        XCTAssertEqual(try readState, try JSONDecoder().decode(JSONValue.self, from: Data(read.utf8)))

        saved.withLock { $0 = nil }
        wallet = FakeWallet()
        state = .success(uploaded)
        await wallet.fail([Self.blocked])
        await assertRunFails(start())
        try store.update { $0.add(otherPhones) }
        state = .failure(LegacyPaykitBackupError.StateUnavailable)
        await wallet.fail([])
        try await run(start())
        await assertLists(saved: [Self.robin, Self.alex], blocked: [Self.blocked], "This phone's own, and none of the other's")
    }

    /// What the wallet backup holds of the homeserver's state.
    private var readState: JSONValue? {
        get throws {
            let backup = try saved.withLock { $0 }.map { try JSONDecoder().decode(JSONValue.self, from: $0) }
            let imports = try backup?.object?["legacyImport"]?.object?[PaykitWalletContacts.peer(Self.owner).hex]?.object
            return try imports?["state"]?.string.map { try JSONDecoder().decode(JSONValue.self, from: Data($0.utf8)) }
        }
    }

    func testAFailedTryHoldsUpOnlyItsOwnIdentity() async throws {
        state = .failure(LegacyPaykitBackupError.StateUnavailable)
        let legacyImport = start()
        await assertRunFails(legacyImport)

        fetchedFor = Self.seller
        openIdentity = Self.seller
        state = .success(nil)
        let isIn = try await legacyImport.run(for: Self.seller) { true }

        XCTAssertTrue(isIn)
        XCTAssertEqual(fetches.count, 2)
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
        XCTAssertEqual(reloads, 1, "Robin, saved before the failure, shows at once")
        var keepCalls = await wallet.keepCalls
        XCTAssertEqual(keepCalls, [2], "One call keeps both, and each counts by its own answer")

        await wallet.fail([])
        deletionsError = Dropped()
        await assertRunFails(start())
        await assertLists(saved: [Self.robin], blocked: [Self.blocked], "What another phone deleted isn't known")

        deletionsError = nil
        try await run(start())
        let writes = await wallet.writes
        XCTAssertEqual(writes, [.block(Self.blocked), .keep(Self.robin), .keep(Self.alex)], "Nobody twice")
        keepCalls = await wallet.keepCalls
        XCTAssertEqual(keepCalls, [2, 1], "Only the one who wasn't kept is tried again")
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
            }, denyListChanged: {})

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
        try DeletedContacts(defaults: defaults).add(Self.alex, of: Self.owner)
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

    func testAPauseAskedForBesideAnotherContactsFailureStopsTheImport() async throws {
        // Real keys, derived from secrets, since not every 32 bytes are a valid Pubky public key. The owner's is one of them.
        let people = try (1 ... 42).map { seed in
            let raw = try BitkitCore.pubkyPublicKeyFromSecret(secretKeyHex: String(repeating: String(format: "%02x", seed), count: 32))
            return try String(BitkitCore.normalizePubkyPublicKey(value: raw).dropFirst(5))
        }.filter { $0 != Self.owner }.sorted()
        let pause = WalletError.RetryLater(failure: PaykitFakeFailure(code: "rate_limited", retryAfterMs: 1000))
        state = .success(old(people.map { contact($0, nil) }))
        // In a group after the one whose contact failed, and in the same one. A group goes in one call, so its others are saved.
        for (paused, added) in [(20, Set(people[1 ..< 40]).subtracting([people[20]])), (1, Set(people[2 ..< 20]))] {
            wallet = FakeWallet()
            saved.withLock { $0 = nil }
            await wallet.fail([people[0]], with: WalletError.Storage(failure: .Unknown))
            await wallet.failAlso(people[paused], with: pause)

            do {
                try await run(start())
                XCTFail("The failure is reported")
            } catch {
                guard case WalletError.Storage = error else { return XCTFail("The first one: \(error)") }
            }

            await assertLists(saved: added, blocked: [], "paused at \(paused)")
        }
    }

    func testAContactWhoseSaveInAGroupAnswersWithAStorageErrorStaysTheUsersOwn() async throws {
        let identity = try PaykitWalletContacts.peer(Self.owner)
        try store.update { $0.addLegacyContacts(["pubky\(Self.robin)": "Robin"], except: [], of: identity) }
        await wallet.fail([Self.robin], with: WalletError.Storage(failure: .Unknown))
        let picked = [Self.robin, Self.alex].map { PubkyContact(publicKey: "pubky\($0)", profile: profile($0, name: "Public")) }
        let manager = manager()

        do {
            try await manager.importContacts(contacts: picked)
            XCTFail("The failed contact is reported")
        } catch {}
        await assertLists(saved: [Self.alex], blocked: [])
        XCTAssertEqual(try names, [:])

        // The save took effect after all, and shows once the wallet has caught up.
        await wallet.fail([])
        try await wallet.keepPeer(peer: PaykitWalletContacts.peer(Self.robin))
        state = .success(old([], blocked: [Self.robin]))
        try await manager.importSavedContacts(for: Self.owner) { true }

        await assertLists(saved: [Self.robin, Self.alex], blocked: [])
    }

    func testAContactWhoseSaveMayStillGoThroughStaysTheUsersOwn() async throws {
        let identity = try PaykitWalletContacts.peer(Self.owner)
        let noAnswer = WalletError.OutcomeUnknown(failure: PaykitFakeFailure(code: "transport_no_answer"))
        let kept = WalletError.RetryLater(failure: PaykitFakeFailure(code: "transport_offline", keptBatch: Data([1])))
        let ends: [(save: Error?, read: Error?, names: [String: String], reads: Int)] = [
            (noAnswer, nil, [:], 1),
            (kept, nil, [:], 1),
            // Nothing was sent yet, so the wallet's next answer tells that they aren't saved.
            (nil, noAnswer, [Self.robin: "Robin"], 2),
        ]
        for (save, read, names, reads) in ends {
            let name = "save: \(String(describing: save)), read: \(String(describing: read))"
            wallet = FakeWallet()
            saved.withLock { $0 = nil }
            try store.update { $0.addLegacyContacts(["pubky\(Self.robin)": "Robin"], except: [], of: identity) }
            if let save {
                await wallet.fail([Self.robin], with: save)
            }
            if let read {
                await wallet.failNextList(with: read)
            }

            do {
                try await manager().addContact(publicKey: Self.robin, ownPublicKey: Self.owner)
                XCTFail("\(name): the failure is reported")
            } catch {}

            XCTAssertEqual(try self.names, names, name)
            let asked = await wallet.reads
            XCTAssertEqual(asked, reads, name)
        }
    }

    func testAContactThatFailsAsAWipeBeginsIsNotedNowhere() async throws {
        let identity = try PaykitWalletContacts.peer(Self.owner)
        try store.update { $0.addLegacyContacts(["pubky\(Self.robin)": "Robin"], except: [], of: identity) }
        let manager = manager()
        await wallet.fail([Self.robin])
        await wallet.duringNextKeep { [saved] in
            await manager.reset()
            saved.withLock { $0 = nil }
        }

        do {
            try await manager.addContact(publicKey: Self.robin, ownPublicKey: Self.owner)
            XCTFail("The reset ends it")
        } catch is CancellationError {}

        XCTAssertTrue(try store.current().isEmpty)
    }

    func testAContactIsNotedAsTheUsersOwnBeforeItIsSaved() async throws {
        let identity = try PaykitWalletContacts.peer(Self.owner)
        try store.update { $0.addLegacyContacts(["pubky\(Self.robin)": "Robin"], except: [], of: identity) }
        let manager = manager()
        let namesDuringSave = OSAllocatedUnfairLock<[String: String]?>(initialState: nil)
        await wallet.duringNextKeep { [store] in
            let names = try? store.current().legacyContactNames(of: identity)
            namesDuringSave.withLock { $0 = names }
        }

        try await manager.addContact(publicKey: Self.robin, ownPublicKey: Self.owner)

        XCTAssertEqual(namesDuringSave.withLock { $0 }, [:], "A sign-out or a crash right after the save leaves nobody to block")
    }

    /// The next run would block Robin again.
    func testAContactIsNotAddedWhileItCantBeNotedAsTheUsersOwn() async throws {
        let manager = manager()
        isLocked.withLock { $0 = true }
        do {
            try await manager.addContact(publicKey: Self.robin, ownPublicKey: Self.owner)
            XCTFail("The user can try again")
        } catch is Dropped {}
        await assertLists(saved: [], blocked: [])

        isLocked.withLock { $0 = false }
        try await manager.addContact(publicKey: Self.robin, ownPublicKey: Self.owner)
        await assertLists(saved: [Self.robin], blocked: [])

        saved.withLock { $0 = Data("damaged".utf8) }
        try await manager.addContact(publicKey: Self.alex, ownPublicKey: Self.owner)
        await assertLists(saved: [Self.robin, Self.alex], blocked: [])
    }

    func testAnotherPhonesCopyDoesNotMakeWhomTheUserAddedAContactOf32Again() async throws {
        walletBackup = backupWithCopy()
        copy = .success(uploaded)
        state = .failure(LegacyPaykitBackupError.StateUnavailable)
        try await run(start())
        let otherPhones = try store.current()
        try start().forget(Self.robin, of: Self.owner)
        try store.update { $0.add(otherPhones) }
        XCTAssertEqual(try names, [Self.alex: "Alex"])

        state = .success(current)
        try await run(start())

        await assertLists(saved: [Self.robin, Self.alex], blocked: [Self.blocked])
    }

    func testOnceTheImportIsDoneOnlyWhomItTookOverIsNotedAsTheUsersOwn() async throws {
        state = .success(current)
        try await run(start())
        let done = try store.current()

        try start().forget(Self.seller, of: Self.owner)
        XCTAssertEqual(try store.current(), done)

        try start().forget(Self.alex, of: Self.owner)
        XCTAssertEqual(try names, [:])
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
        }, denyListChanged: {})
        let legacyImport = start(host: host)
        running = legacyImport

        try await run(legacyImport)

        await assertLists(saved: [Self.robin, Self.alex], blocked: [Self.blocked])
        XCTAssertEqual(try names, [Self.alex: "Alex"])
    }

    private func addBack(_ contact: String) async {
        try? running?.forget(contact, of: Self.owner)
        try? await contacts.saveContact(publicKey: contact) { true }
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
        shop: ShopContactImporter? = nil, takenOver: @escaping (String) async -> Void = { _ in }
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
            legacyPaykitImport: start(), legacyContactsTakenOver: takenOver, isPaykitUIEnabled: { false }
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

    func testAnOldNameThatComesAfterABlankPublicNameWasShownIsShown() async throws {
        try await contacts.saveContact(publicKey: Self.alex)
        try await contacts.saveContact(publicKey: Self.robin)
        let held = Task<Void, Never> { try? await Task.sleep(for: .seconds(60)) }
        defer { held.cancel() }
        let manager = manager(["pubky\(Self.alex)": profile(Self.alex, name: " ")], waitingFor: ("pubky\(Self.robin)", held))
        let shown = { manager.contacts.first { $0.publicKey == "pubky\(Self.alex)" } }
        try await manager.refreshContacts(for: Self.owner)
        for _ in 0 ..< 500 where shown()?.profile.bio != "Bio" {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(shown()?.profile.bio, "Bio", "The public profile isn't shown yet")

        let identity = try PaykitWalletContacts.peer(Self.owner)
        try store.update { $0.addLegacyContacts(["pubky\(Self.alex)": "Alex"], except: [], of: identity) }
        try await manager.refreshContacts(for: Self.owner)

        XCTAssertEqual(shown()?.displayName, "Alex")
        XCTAssertEqual(shown()?.profile.bio, "Bio")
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

    func testTheShopsSellersAndLocksReadersWaitForTheBlocks() async throws {
        var pages = 0
        var takenOver: [String] = []
        let shop = ShopContactImporter(
            listPage: { _, _, _ in
                pages += 1
                return []
            }, fetchFile: { _, _ in Data() }, saveContacts: { _, _, _ in false }
        )
        state = .success(current)
        await wallet.fail([Self.blocked])
        let manager = manager(shop: shop, takenOver: { takenOver.append($0) })

        do {
            try await manager.importSavedContacts(for: Self.owner) { true }
            XCTFail("The failed block is reported")
        } catch {}
        try await manager.importSavedContacts(for: Self.owner) { true }
        XCTAssertEqual(pages, 0)
        XCTAssertEqual(takenOver, [])

        await wallet.fail([])
        now += 61
        try await manager.importSavedContacts(for: Self.owner) { true }
        XCTAssertEqual(pages, 1)
        XCTAssertEqual(takenOver, [Self.owner])
    }

    func testAnImportWhoseSignInEndedLetsNoLocksReadersBeSaved() async throws {
        state = .success(current)
        try await run(start())
        var takenOver: [String] = []
        let manager = manager(takenOver: { takenOver.append($0) })

        try? await manager.importSavedContacts(for: Self.owner) { false }
        XCTAssertEqual(takenOver, [])

        try await manager.importSavedContacts(for: Self.owner) { true }
        XCTAssertEqual(takenOver, [Self.owner])
    }
}
