@testable import Bitkit
import BitkitCore
import os
import Paykit
import XCTest

final class PaykitContactListsTests: XCTestCase {
    private typealias Invoice = PaykitContactListRecords.Invoice

    private struct Published: Equatable {
        let recipient: Data
        let endpoints: [PrivateListEndpoint]

        func payload(_ identifier: String) -> String? {
            endpoints.first { $0.identifier == identifier }?.payload
        }

        var address: String? {
            endpoints.first { PaykitBitcoin.isOnchain($0.identifier) }?.payload
        }

        var invoice: String? {
            payload(PaykitBitcoin.lightningBolt11)
        }
    }

    private struct Offline: Error {}

    private actor FakeWallet: PaykitListsWallet {
        private let ownIdentity: Data
        private let ownAppId: Data
        private var kept: [Data]
        private var denied: [Data] = []
        private var waiting: [ListWaitingForEndpoints] = []
        private var failures: [Error] = []
        private var readFailures: [Error] = []
        private var isPaused = false
        private var duringWithdrawal: (@Sendable () -> Void)?
        private var held: [PrivateListEndpoint]?
        private var withdrawalFailures: [Error] = []
        private var onPublish: (() -> Void)?
        private var heldPublish: CheckedContinuation<Void, Never>?
        private var duringKeep: (@Sendable () async throws -> Void)?
        private var afterRemoval: (@Sendable () throws -> Void)?
        private var removalFailures: [Error] = []
        private var blockFailures: [Error] = []
        private var standings: [Data: KeptPeer] = [:]
        private var standingFailures: [Error] = []
        private(set) var allowListReads = 0
        private(set) var waitingListReads = 0
        private(set) var tries: [Published] = []
        private(set) var published: [Published] = []
        private(set) var withdrawn: [Data] = []

        init(identity: Data, appId: Data = Data([1]), contacts: [Data]) {
            ownIdentity = identity
            ownAppId = appId
            kept = contacts
        }

        func set(contacts: [Data], denied: [Data] = []) {
            kept = contacts
            self.denied = denied
        }

        func set(waiting: [ListWaitingForEndpoints]) {
            self.waiting = waiting
        }

        func failNextPublishes(_ failures: [Error]) {
            self.failures = failures
        }

        /// Paykit kept this list although it can't send it: it refuses another with the same address or invoice.
        func hold(_ endpoints: [PrivateListEndpoint]?) {
            held = endpoints
        }

        func failNextWithdrawals(_ failures: [Error]) {
            withdrawalFailures = failures
        }

        /// Holds the next publish, which calls `onPublish`, until `releasePublish`.
        func holdNextPublish(onPublish: @escaping @Sendable () -> Void) {
            self.onPublish = onPublish
        }

        /// Runs once, before the next peer is kept, who isn't when it throws.
        func duringNextKeep(_ run: @escaping @Sendable () async throws -> Void) {
            duringKeep = run
        }

        /// Runs once, after the next peer was removed.
        func afterNextRemoval(_ run: @escaping @Sendable () throws -> Void) {
            afterRemoval = run
        }

        /// The next peers aren't removed.
        func failNextRemovals(_ failures: [Error]) {
            removalFailures = failures
        }

        func failNextReads(_ failures: [Error]) {
            readFailures = failures
        }

        /// What Paykit says of the peer, where the contacts don't tell.
        func set(standing: KeptPeer?, of peer: Data) {
            standings[peer] = standing
        }

        func failNextStandings(_ failures: [Error]) {
            standingFailures = failures
        }

        /// Whom Paykit was asked about.
        private(set) var askedStandings: [Data] = []

        private var duringStanding: (@Sendable () async -> Void)?

        /// Runs once, while the next peer is asked about.
        func duringNextStanding(_ run: @escaping @Sendable () async -> Void) {
            duringStanding = run
        }

        func keptPeer(peer: Data) async throws -> KeptPeer {
            askedStandings.append(peer)
            let run = duringStanding
            duringStanding = nil
            await run?()
            if !standingFailures.isEmpty {
                throw standingFailures.removeFirst()
            }
            return standings[peer] ?? (denied.contains(peer) ? .blocked : kept.contains(peer) ? .kept : .notKept)
        }

        func failNextBlocks(_ failures: [Error]) {
            blockFailures = failures
        }

        private var onWithdrawal: (@Sendable () -> Void)?
        private var heldWithdrawal: CheckedContinuation<Void, Never>?

        /// Holds the next withdrawal, which calls `onWithdrawal`, until `releaseWithdrawal`.
        func holdNextWithdrawal(onWithdrawal: @escaping @Sendable () -> Void) {
            self.onWithdrawal = onWithdrawal
        }

        func releaseWithdrawal() {
            heldWithdrawal?.resume()
            heldWithdrawal = nil
        }

        private var queuesWithdrawals = false
        private var queuedWithdrawals: [CheckedContinuation<Void, Never>] = []

        func queueWithdrawalsBehindAHeldPublish() {
            queuesWithdrawals = true
        }

        func releasePublish() {
            heldPublish?.resume()
            heldPublish = nil
            queuedWithdrawals.forEach { $0.resume() }
            queuedWithdrawals = []
        }

        func identity() async throws -> Data {
            ownIdentity
        }

        func appId() async throws -> Data {
            ownAppId
        }

        func allowList() async throws -> AllowList {
            allowListReads += 1
            if !readFailures.isEmpty {
                throw readFailures.removeFirst()
            }
            return AllowList(peers: kept.map { AllowedPeer(pubky: $0, kept: true, reply: nil) }, deny: denied, flagged: [], inviteCodes: [])
        }

        /// How many lists each call for many had.
        private(set) var listCalls: [Int] = []
        private var leavesAnAnswerOut = false

        /// The next call for many answers one fewer than it was asked.
        func leaveAnAnswerOut() {
            leavesAnAnswerOut = true
        }

        func queueLists(calls: [ListCall]) async throws -> [ListAnswer] {
            listCalls.append(calls.count)
            var answers: [ListAnswer] = []
            for call in calls {
                let recipient: Data
                var failure: Error?
                do {
                    switch call {
                    case let .publish(to, endpoints):
                        recipient = to
                        try await publishListTo(recipient: to, endpoints: endpoints)
                    case let .withdraw(from):
                        recipient = from
                        try await withdrawListFrom(recipient: from)
                    }
                } catch {
                    failure = error
                }
                let error = failure.map { $0 as? WalletError ?? .RetryLater(failure: PaykitFakeFailure(code: "transport")) }
                answers.append(ListAnswer(recipient: recipient, msgId: nil, error: error))
            }
            if leavesAnAnswerOut {
                leavesAnAnswerOut = false
                return Array(answers.dropLast())
            }
            return answers
        }

        func publishListTo(recipient: Data, endpoints: [PrivateListEndpoint]) async throws {
            tries.append(Published(recipient: recipient, endpoints: endpoints))
            if let onPublish {
                self.onPublish = nil
                await withCheckedContinuation {
                    heldPublish = $0
                    onPublish()
                }
            }
            guard failures.isEmpty else { throw failures.removeFirst() }
            if let held {
                guard endpoints != held else { throw Offline() }
                guard !endpoints.contains(where: held.contains) else {
                    throw WalletError.NotSent(failure: PaykitFakeFailure(code: "endpoint_reused"))
                }
            }
            published.append(Published(recipient: recipient, endpoints: endpoints))
            waiting.removeAll { $0.recipient == recipient }
        }

        func standStill() {
            isPaused = true
        }

        private var pause: WalletPause?

        /// What the wallet says when asked, which the app may not have heard of yet.
        func set(pause: WalletPause) {
            self.pause = pause
        }

        func paused() async throws -> WalletPause? {
            pause
        }

        func set(duringWithdrawal: @escaping @Sendable () -> Void) {
            self.duringWithdrawal = duringWithdrawal
        }

        private var withdrawalDelay: Duration?

        func set(withdrawalDelay: Duration) {
            self.withdrawalDelay = withdrawalDelay
        }

        func withdrawListFrom(recipient: Data) async throws {
            if queuesWithdrawals, heldPublish != nil {
                await withCheckedContinuation { queuedWithdrawals.append($0) }
            }
            if let withdrawalDelay {
                try await Task.sleep(for: withdrawalDelay)
            }
            withdrawn.append(recipient)
            duringWithdrawal?()
            if let onWithdrawal {
                self.onWithdrawal = nil
                await withCheckedContinuation {
                    heldWithdrawal = $0
                    onWithdrawal()
                }
            }
            if isPaused {
                throw WalletError.Recovery(failure: PaykitFakeFailure(code: "paused"))
            }
            guard withdrawalFailures.isEmpty else { throw withdrawalFailures.removeFirst() }
            // Paykit waits for no list of one it took the list back from.
            waiting.removeAll { $0.recipient == recipient }
        }

        private var flushError: Error?
        /// How many lists were withdrawn before each flush.
        private(set) var flushes: [Int] = []

        func failFlushes(with error: Error?) {
            flushError = error
        }

        private var unreachable: Data?
        /// Whom a flush sent their withdrawal.
        private(set) var sent: Set<Data> = []

        /// As Paykit does: the contact is looked up beside the messages to the others, and the flush waits for all.
        func set(unreachable: Data) {
            self.unreachable = unreachable
        }

        private var flushDelay: Duration?

        func set(flushDelay: Duration) {
            self.flushDelay = flushDelay
        }

        func flush() async throws {
            flushes.append(withdrawn.count)
            if let flushError {
                throw flushError
            }
            if let flushDelay {
                try await Task.sleep(for: flushDelay)
            }
            sent.formUnion(withdrawn.filter { $0 != unreachable })
            if let unreachable, withdrawn.contains(unreachable) {
                try await Task.sleep(for: .seconds(60))
            }
        }

        func listsWaitingForEndpoints() async throws -> [ListWaitingForEndpoints] {
            waitingListReads += 1
            return waiting
        }

        func keepPeer(peer: Data) async throws {
            let run = duringKeep
            duringKeep = nil
            try await run?()
            guard !kept.contains(peer) else { return }
            kept.append(peer)
        }

        func removeKeptPeer(peer: Data) async throws {
            guard removalFailures.isEmpty else { throw removalFailures.removeFirst() }
            kept.removeAll { $0 == peer }
            let run = afterRemoval
            afterRemoval = nil
            try run?()
        }

        func removeReply(peer _: Data) async throws {}
        func block(peer: Data) async throws {
            guard blockFailures.isEmpty else { throw blockFailures.removeFirst() }
            denied.append(peer)
        }

        func unblock(peer: Data) async throws {
            denied.removeAll { $0 == peer }
        }
    }

    /// The Bitcoin wallet the lists are made from: every address and invoice it gives is new.
    private final class FakeSources: @unchecked Sendable {
        struct State {
            var enrollment: PaykitEnrollmentState?
            var isReady = true
            var isReadToEnd = true
            var rails = PaykitContactLists.Rails(lightning: .ready, openChannels: [7])
            var hasRouteHints = true
            var failsInvoices = false
            var isRail = false
            var usdtAddress: String?
            var paid: Set<String> = []
            var failsUsedAddresses = false
            /// Runs once, while the payments are read.
            var duringUsedAddresses: (@Sendable () async -> Void)?
            var unreadHashes: Set<Bool> = []
            /// Those the server says hold money, and each it was asked about.
            var funded: Set<String> = []
            var asked: [String] = []
            var failsAsk = false
            /// When the node last synced, which it does all the time while the server answers. Nil if it never did.
            var lastSync: @Sendable (_ now: UInt64) -> UInt64? = { $0 }
            /// Runs once, the next time that is read.
            var duringLastSync: (@Sendable () async -> Void)?
            /// Runs once, during the next request.
            var duringAsk: (@Sendable () async -> Void)?
            var unwatched: Set<String> = []
            var now: UInt64 = 1_800_000_000
            var addresses: [String] = []
            /// The read of the transaction history each new address was checked with.
            var histories: [Bitkit.PaidOutputsRead?] = []
            var storedTransactions = 0
            /// How many addresses each check of the transaction history was asked about.
            var usedAddressChecks: [Int] = []
            var invoices = 0
            var invoiceCalls = 0
            /// The call for an invoice that fails, and the one that never answers, counted from the first.
            var failingInvoiceCall: Int?
            var hangingInvoiceCall: Int?
            /// One, so the invoices and addresses of the contacts are numbered in their order.
            var invoicesAtOnce = 1
            var invoiceLimit: Duration = .seconds(10)
            var duringInvoice: (@Sendable () async -> Void)?
            var backups = 0
            var failsBackup = false
            var duringBackup: (@Sendable () async -> Void)?
            var taken: Set<String> = []
            var sendingsStarted = 0
            var takenAfterSendingStarts: Set<String>?
            /// An address a transaction pays once that many sendings have started.
            var paidAfterSendings: (count: Int, address: String)?
            /// How many sendings had started as each invoice was asked for.
            var sendingsAtInvoices: [Int] = []
            /// How often the feed was asked to send.
            var sends = 0
        }

        private let lock = NSLock()
        private var state = State()

        func update<T>(_ change: (inout State) -> T) -> T {
            lock.withLock { change(&state) }
        }

        var sources: PaykitContactLists.Sources {
            PaykitContactLists.Sources(
                enrollment: { self.update { $0.enrollment } },
                isReady: { self.update { $0.isReady } },
                rails: { self.update { $0.rails } },
                newInvoice: {
                    let call = self.update { state -> Int in
                        state.invoiceCalls += 1
                        return state.invoiceCalls
                    }
                    if self.update({ $0.hangingInvoiceCall == call }) {
                        // Like a call to the rail's server, which can't be cancelled.
                        await Task.detached { try? await Task.sleep(for: .seconds(60)) }.value
                    }
                    await self.update { $0.duringInvoice }?()
                    return try self.update { state in
                        Result<Invoice?, Error> {
                            if state.failsInvoices || state.failingInvoiceCall == call {
                                throw Offline()
                            }
                            state.invoices += 1
                            guard state.hasRouteHints else { return nil }
                            return Invoice(
                                bolt11: "lnbcrt\(state.invoices)", paymentHash: "hash\(state.invoices)",
                                expiresAt: state.now + UInt64(PaykitContactLists.invoiceExpirySecs), isRail: state.isRail, hintChannels: [7]
                            )
                        }
                    }.get()
                },
                newAddress: { _, _ in
                    self.update { state in
                        state.histories.append(Bitkit.PaidOutputsRead.current)
                        let address = "bcrt1qlist\(state.addresses.count + 1)"
                        state.addresses.append(address)
                        return address
                    }
                },
                usdtAddress: { self.update { $0.usdtAddress } },
                usedAddresses: { addresses in
                    self.update { $0.usedAddressChecks.append(addresses.count) }
                    await self.update { state in
                        defer { state.duringUsedAddresses = nil }
                        return state.duringUsedAddresses
                    }?()
                    guard !self.update({ $0.failsUsedAddresses }) else { throw Offline() }
                    return self.update { addresses.intersection($0.paid) }
                },
                isFunded: { address in
                    await self.update { state in
                        defer { state.duringAsk = nil }
                        state.asked.append(address)
                        return state.duringAsk
                    }?()
                    guard !self.update({ $0.failsAsk }) else { throw Offline() }
                    return self.update { $0.funded.contains(address) }
                },
                lastSync: {
                    await self.update { state in
                        defer { state.duringLastSync = nil }
                        return state.duringLastSync
                    }?()
                    return self.update { $0.lastSync($0.now) }
                },
                receivedPaymentHashes: { onRail in self.update { $0.unreadHashes.contains(onRail) ? nil : $0.paid } },
                isWatched: { address in self.update { !$0.unwatched.contains(address) } },
                isTheirsAlone: { address, _, isBackedUp in self.update { isBackedUp || !$0.taken.contains(address) } },
                startSending: { sendings in
                    self.update { state in
                        state.sendingsStarted += sendings.count
                        if let payment = state.paidAfterSendings, state.sendingsStarted >= payment.count {
                            state.paid.insert(payment.address)
                            state.storedTransactions += 1
                            state.paidAfterSendings = nil
                        }
                        let answers = sendings.map { $0.isBackedUp || !state.taken.contains($0.address) }
                        // Another claim that comes right after this one.
                        if let taken = state.takenAfterSendingStarts {
                            state.taken.formUnion(taken)
                        }
                        return answers
                    }
                },
                backUp: {
                    await self.update { $0.duringBackup }?()
                    return self.update { state in
                        state.backups += 1
                        return !state.failsBackup
                    }
                },
                wasReadToEnd: { _ in self.update { $0.isReadToEnd } },
                sendQueued: { self.update { $0.sends += 1 } },
                now: { self.update { $0.now } },
                storedTransactions: { self.update { $0.storedTransactions } },
                invoiceLimit: update { $0.invoiceLimit },
                invoicesAtOnce: update { $0.invoicesAtOnce }
            )
        }
    }

    private struct Key {
        let publicKey: String
        let bytes: Data
    }

    private var file: URL!
    private let source = FakeSources()

    override func setUpWithError() throws {
        try super.setUpWithError()
        try isolatePaykitStorage()
        file = FileManager.default.temporaryDirectory.appendingPathComponent("contact-lists-\(UUID().uuidString).json")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: file)
        super.tearDown()
    }

    /// Real keys, derived from secrets, since not every 32 bytes are a valid Pubky public key.
    private func key(_ seed: UInt8) throws -> Key {
        let raw = try BitkitCore.pubkyPublicKeyFromSecret(secretKeyHex: String(repeating: String(format: "%02x", seed), count: 32))
        let publicKey = try BitkitCore.normalizePubkyPublicKey(value: raw)
        return try Key(publicKey: publicKey, bytes: BitkitCore.pubkyPublicKeyToBytes(value: publicKey))
    }

    /// As after a relaunch, when called again: what it knows comes from the file.
    private func makeLists() -> PaykitContactLists {
        PaykitContactLists(sources: source.sources, file: PaykitContactListFile(url: file))
    }

    private func receive(_ lists: PaykitContactLists, _ wallet: FakeWallet) async {
        await lists.afterReceive(wallet)
        await lists.passEnded()
    }

    private func makeWallet(_ contacts: [Key]) throws -> FakeWallet {
        try FakeWallet(identity: key(99).bytes, contacts: contacts.map(\.bytes))
    }

    // MARK: - Deletion

    func testADeletionSendsEveryContactOneWithdrawalBeforeTheStoreGoes() async throws {
        let people = try (1 ... 60).map { try key(UInt8($0)) }
        let wallet = try makeWallet(people)
        let lists = makeLists()
        await receive(lists, wallet)
        // Removed before: their withdrawals are queued, and nothing has sent them.
        for person in people.prefix(5) {
            await lists.contactRemoved(person.publicKey, wallet: wallet)
            try await wallet.removeKeptPeer(peer: person.bytes)
        }

        let isSent = await lists.takeBackForDeletion(wallet, within: .seconds(30))
        for person in people.dropFirst(5) {
            await lists.contactRemoved(person.publicKey, wallet: wallet)
        }

        XCTAssertTrue(isSent)
        let sent = await wallet.sent
        XCTAssertEqual(sent, Set(people.map(\.bytes)), "Every contact got the withdrawal")
        let withdrawn = await wallet.withdrawn
        XCTAssertEqual(withdrawn.count, 60, "One each")
        let listCalls = await wallet.listCalls
        XCTAssertEqual(
            listCalls, [8, 8, 8, 8, 8, 8, 8, 4, 8, 8, 8, 8, 8, 8, 7], "Eight in each call, of the lists and of those still to take back"
        )
        await receive(lists, wallet)
        let published = await wallet.published
        XCTAssertEqual(published.count, 60, "No list goes out any more")
    }

    func testASendThatDoesNotEndInTimeLetsTheDeletionGoOn() async throws {
        let (alice, bob) = try (key(1), key(2))
        let wallet = try makeWallet([alice, bob])
        let lists = makeLists()
        await receive(lists, wallet)

        await wallet.set(unreachable: bob.bytes)
        let isSent = await lists.takeBackForDeletion(wallet, within: .milliseconds(200))

        XCTAssertTrue(isSent, "A silent contact holds up no deletion")
        let sent = await wallet.sent
        XCTAssertEqual(sent, [alice.bytes])
    }

    func testADeletionWaitsThreeSecondsAtMostForTheWithdrawalsToGoOut() async throws {
        let alice = try key(1)
        for isReached in [false, true] {
            // Each round starts without the lists of the one before.
            try? FileManager.default.removeItem(at: file)
            let wallet = try makeWallet([alice])
            let lists = makeLists()
            await receive(lists, wallet)
            if isReached {
                await wallet.set(flushDelay: .seconds(2))
            } else {
                await wallet.set(unreachable: alice.bytes)
            }

            let start = ContinuousClock.now
            try await PaykitWalletService.takeBackListsBeforeProfileDeletion(
                lists: lists, wallet: { wallet }, hasWallet: { true }, isAccountLost: { false }
            )
            let waited = ContinuousClock.now - start

            let sent = await wallet.sent
            XCTAssertEqual(sent, isReached ? [alice.bytes] : [])
            XCTAssertGreaterThanOrEqual(waited, .seconds(isReached ? 2 : 3))
            XCTAssertLessThan(waited, .seconds(isReached ? 3 : 10), "Reached: \(isReached)")
            guard !isReached else { continue }

            // The app closed the wallet meanwhile: the deletion's sign-out still waits only for what is left of the time.
            await lists.walletClosed()
            let signOut = ContinuousClock.now
            await lists.withdrawAll(wallet, endsDeletion: true)
            XCTAssertLessThan(ContinuousClock.now - signOut, .seconds(1))
        }
    }

    func testADeletionTakesBackFromTheContactsTheWalletKeepsWithoutAFile() async throws {
        let alice = try key(1)
        let wallet = try makeWallet([alice])

        // As on a restored phone: nothing is noted here yet.
        var isSent = await makeLists().takeBackForDeletion(wallet, within: .seconds(5))
        XCTAssertTrue(isSent)
        let sent = await wallet.sent
        XCTAssertEqual(sent, [alice.bytes])

        await wallet.failNextReads([WalletError.RetryLater(failure: PaykitFakeFailure(code: "rate_limited"))])
        let lists = makeLists()
        isSent = await lists.takeBackForDeletion(wallet, within: .seconds(5))
        XCTAssertFalse(isSent, "Whom the wallet keeps isn't known")
        await lists.passEnded()

        // The same read gets this answer every time, so the deletion goes by what is kept here.
        await wallet.failNextReads([WalletError.OutcomeUnknown(failure: PaykitFakeFailure(code: "transport_answer_too_large"))])
        isSent = await makeLists().takeBackForDeletion(wallet, within: .seconds(5))
        XCTAssertTrue(isSent)
    }

    func testADeletionFailsWhereTheFileCantBeReadOrWritten() async throws {
        let alice = try key(1)
        let wallet = try makeWallet([alice])
        let folder = try XCTUnwrap(file)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        // A folder stands where the file should.
        let unread = makeLists()
        var isSent = await unread.takeBackForDeletion(wallet, within: .seconds(5))
        XCTAssertFalse(isSent, "Not read")
        await unread.passEnded()

        let lists = PaykitContactLists(sources: source.sources, file: PaykitContactListFile(url: folder.appendingPathComponent("lists.json")))
        await receive(lists, wallet)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path) }
        isSent = await lists.takeBackForDeletion(wallet, within: .seconds(5))
        XCTAssertFalse(isSent, "Not written")
        await lists.passEnded()
        let withdrawn = await wallet.withdrawn
        XCTAssertEqual(withdrawn, [])
    }

    func testADeletionAsksTheWalletWhetherAnotherPhoneTookOver() async throws {
        defer { PaykitWalletPause.shared.set(false) }
        let alice = try key(1)
        let wallet = try makeWallet([alice])
        let lists = makeLists()
        await receive(lists, wallet)

        await wallet.set(pause: WalletPause(n: 2, seenAtMs: 1))
        do {
            try await PaykitWalletService.takeBackListsBeforeProfileDeletion(
                lists: lists, wallet: { wallet }, hasWallet: { true }, isAccountLost: { false }
            )
            XCTFail("The profile stays")
        } catch {
            XCTAssertEqual(error as? PaykitRequestsError, .walletPaused)
        }
        XCTAssertTrue(PaykitWalletPause.shared.stands)
    }

    func testADeletionFailsWithoutAnAnswerFromItsOwnServerAndTheContactsGetListsAgain() async throws {
        let (alice, bob) = try (key(1), key(2))
        let wallet = try makeWallet([alice, bob])
        let lists = makeLists()
        await receive(lists, wallet)

        await wallet.failFlushes(with: WalletError.RetryLater(failure: PaykitFakeFailure(code: "transport")))
        var isSent = await lists.takeBackForDeletion(wallet, within: .seconds(5))
        XCTAssertFalse(isSent)
        await lists.passEnded()
        var published = await wallet.published
        XCTAssertEqual(published.count, 4)

        await wallet.failFlushes(with: nil)
        await wallet.set(withdrawalDelay: .seconds(60))
        isSent = await lists.takeBackForDeletion(wallet, within: .milliseconds(200))
        XCTAssertFalse(isSent, "No withdrawal is queued")
        await lists.passEnded()
        published = await wallet.published
        XCTAssertEqual(published.count, 6)
    }

    func testADeletionFailsForAWithdrawalThatCanPassOnly() async throws {
        let alice = try key(1)
        let wallet = try makeWallet([alice])
        let lists = makeLists()
        await receive(lists, wallet)

        let passing: [WalletError] = [
            .RetryLater(failure: PaykitFakeFailure(code: "rate_limited")),
            .NotSent(failure: PaykitFakeFailure(code: "dispatch_stale_epoch")),
            .NotSent(failure: PaykitFakeFailure(code: "dispatch_stale_generation")),
            .NotSent(failure: PaykitFakeFailure(code: "dispatch_stale_key")),
            .NotSent(failure: PaykitFakeFailure(code: "dispatch_stale_identity")),
            .NotSent(failure: PaykitFakeFailure(code: "dispatch_unavailable")),
            .NotSent(failure: PaykitFakeFailure(code: "dispatch_identity_needed")),
            .NotSent(failure: PaykitFakeFailure(code: "conflict")),
            .Recovery(failure: PaykitFakeFailure(code: "gone")),
        ]
        for (index, error) in passing.enumerated() {
            await wallet.failNextWithdrawals([error])
            let isSent = await lists.takeBackForDeletion(wallet, within: .seconds(5))
            XCTAssertFalse(isSent, "Passing answer \(index)")
            await lists.passEnded()
        }

        let staying: [WalletError] = [
            .NotSent(failure: PaykitFakeFailure(code: "usage")),
            .NotSent(failure: PaykitFakeFailure(code: "client_usage")),
            .NotSent(failure: PaykitFakeFailure(code: "invalid_input")),
            .NotSent(failure: PaykitFakeFailure(code: "dispatch_not_admitted")),
            .NotSent(failure: PaykitFakeFailure(code: "message_too_large")),
            .NotSent(failure: PaykitFakeFailure(code: "body_over_cap")),
            .NotSent(failure: PaykitFakeFailure(code: "dispatch_too_large")),
            .NotSent(failure: PaykitFakeFailure(code: "transport_invalid_request")),
            .NeedsUser(failure: PaykitFakeFailure(code: "held_unresolved")),
            .NeedsUser(failure: PaykitFakeFailure(code: "dispatch_quota_full")),
            .NeedsUser(failure: PaykitFakeFailure(code: "publication_conflict")),
            .NeedsUser(failure: PaykitFakeFailure(code: "list_delivery_unknown")),
            .NeedsUser(failure: PaykitFakeFailure(code: "app_removed")),
            .Permanent(failure: PaykitFakeFailure(code: "rejected")),
            .Recovery(failure: PaykitFakeFailure(code: "left")),
        ]
        for (index, error) in staying.enumerated() {
            let before = await wallet.withdrawn.count
            await wallet.failNextWithdrawals([error])
            let isSent = await lists.takeBackForDeletion(wallet, within: .seconds(5))
            XCTAssertTrue(isSent, "Staying answer \(index) holds up no deletion")
            let after = await wallet.withdrawn.count
            XCTAssertGreaterThan(after, before, "Staying answer \(index) was given")
            // A new list, so that the next round has one to take back.
            await lists.giveListsAgain(wallet)
            await lists.passEnded()
        }
    }

    func testAContactWhosePublicationIsHeldHoldsUpNoDeletion() async throws {
        let people = try [key(1), key(2), key(3)]
        let wallet = try makeWallet(people)
        let lists = makeLists()
        await receive(lists, wallet)

        await wallet.failNextWithdrawals([WalletError.NeedsUser(failure: PaykitFakeFailure(code: "held_unresolved"))])
        let isSent = await lists.takeBackForDeletion(wallet, within: .seconds(5))

        XCTAssertTrue(isSent)
        let withdrawn = await wallet.withdrawn
        XCTAssertEqual(Set(withdrawn), Set(people.map(\.bytes)), "The others are withdrawn all the same")
    }

    func testADeletionTakesAsLongAsItsStepsGoOn() async throws {
        let people = try (1 ... 24).map { try key(UInt8($0)) }
        let wallet = try makeWallet(people)
        let lists = makeLists()
        await receive(lists, wallet)

        await wallet.set(withdrawalDelay: .milliseconds(100))
        let isSent = await lists.takeBackForDeletion(wallet, within: .milliseconds(1500))

        XCTAssertTrue(isSent, "Longer than the limit in all, never that long without a step")
        let sent = await wallet.sent
        XCTAssertEqual(sent.count, 24)
    }

    func testADeletionFailsWhenTheSendCantRun() async throws {
        let alice = try key(1)
        let wallet = try makeWallet([alice])
        let lists = makeLists()
        await receive(lists, wallet)

        await wallet.failFlushes(with: WalletError.RuntimeUnavailable)
        let isSent = await lists.takeBackForDeletion(wallet, within: .seconds(5))

        XCTAssertFalse(isSent)
    }

    func testADeletionTakesBackAfterAListUnderWayAndSendsNoOther() async throws {
        let (alice, bob) = try (key(1), key(2))
        let wallet = try makeWallet([alice, bob])
        let lists = makeLists()
        let isPublishing = expectation(description: "A list is on its way out")
        await wallet.holdNextPublish { isPublishing.fulfill() }
        await lists.afterReceive(wallet)
        await fulfillment(of: [isPublishing], timeout: 5)

        let deletion = Task { await lists.takeBackForDeletion(wallet, within: .seconds(5)) }
        try await Task.sleep(for: .milliseconds(100))
        var withdrawn = await wallet.withdrawn
        XCTAssertTrue(withdrawn.isEmpty, "Not before the list under way is out")
        await wallet.releasePublish()

        let isSent = await deletion.value
        XCTAssertTrue(isSent)
        withdrawn = await wallet.withdrawn
        XCTAssertEqual(Set(withdrawn), [alice.bytes, bob.bytes])
        let published = await wallet.published
        XCTAssertEqual(published.map(\.recipient), [alice.bytes, bob.bytes], "Both were in the call under way")
    }

    func testTheAddressesOfEightListsShareOneReadOfTheHistory() async throws {
        let people = try (1 ... 10).map { try key(UInt8($0)) }
        let wallet = try makeWallet(people)

        await receive(makeLists(), wallet)
        await eventually("all lists went out") { await wallet.published.count == 10 }

        let histories = source.update { $0.histories }.compactMap { $0.map(ObjectIdentifier.init) }
        XCTAssertEqual(histories.count, 10)
        XCTAssertEqual(Set(histories[..<8]).count, 1)
        XCTAssertEqual(Set(histories[8...]).count, 1)
        XCTAssertNotEqual(histories[0], histories[8])
    }

    /// A transaction can arrive between the check of an address and the send of its list.
    func testAnAddressPaidAfterItsCheckDoesNotGoOut() async throws {
        let (alice, bob) = try (key(1), key(2))
        let wallet = try makeWallet([alice, bob])
        let source = source
        source.update { state in
            state.duringBackup = {
                source.update {
                    $0.paid = ["bcrt1qlist1"]
                    $0.storedTransactions = 1
                    $0.duringBackup = nil
                }
            }
        }

        await receive(makeLists(), wallet)
        await eventually("both contacts got a list") { await wallet.published.count == 2 }

        let published = await wallet.published
        XCTAssertEqual(published.compactMap(\.address).sorted(), ["bcrt1qlist2", "bcrt1qlist3"], "A new one takes the paid one's place")
    }

    func testAnAddressPaidDuringTheCallBeforeDoesNotGoOut() async throws {
        let people = try (1 ... 17).map { try key(UInt8($0)) }
        let wallet = try makeWallet([])
        // Paid while the first call of the second group is under way, before the call for the seventeenth contact.
        source.update { $0.paidAfterSendings = (16, "bcrt1qlist17") }

        await saveMany(people, in: wallet, into: makeLists())
        await eventually("each contact got a list") { await wallet.published.count == 17 }

        let addresses = await wallet.published.compactMap(\.address)
        XCTAssertFalse(addresses.contains("bcrt1qlist17"), "A new one takes the paid one's place")
        XCTAssertTrue(addresses.contains("bcrt1qlist18"))
    }

    /// Paykit refuses the fresh invoice, and the list it holds would go out again as it was.
    func testAnAddressPaidBeforeAListGoesOutAgainDoesNotGoOut() async throws {
        let wallet = try makeWallet([key(1)])
        await wallet.failNextPublishes([Offline()])
        let lists = makeLists()
        await receive(lists, wallet)
        let first = await wallet.tries.first
        await wallet.hold(first?.endpoints)
        source.update { $0.now += 24 * 60 * 60 + 1 }
        let isPublishing = expectation(description: "The list with the fresh invoice is on its way out")
        await wallet.holdNextPublish { isPublishing.fulfill() }
        await lists.afterReceive(wallet)
        await fulfillment(of: [isPublishing], timeout: 5)

        source.update {
            $0.paid = ["bcrt1qlist1"]
            $0.storedTransactions = 1
        }
        await wallet.releasePublish()
        await eventually("a new list went out") { await wallet.published.count == 1 }

        let published = await wallet.published
        XCTAssertEqual(published.map(\.address), ["bcrt1qlist2"])
        let tries = await wallet.tries.compactMap(\.address)
        XCTAssertEqual(tries.filter { $0 == "bcrt1qlist1" }.count, 2, "Not a third time, as it was")
    }

    func testAHistoryThatCantBeReadBeforeAListGoesOutAgainKeepsWhatElseWentOut() async throws {
        let (alice, bob) = try (key(1), key(2))
        let wallet = try makeWallet([alice, bob])
        await wallet.failNextPublishes([Offline(), Offline()])
        let lists = makeLists()
        await receive(lists, wallet)
        let tries = await wallet.tries
        let held = try XCTUnwrap(tries.first)
        await wallet.hold(held.endpoints)
        source.update { $0.now += 24 * 60 * 60 + 1 }
        let isPublishing = expectation(description: "The lists with fresh invoices are on their way out")
        await wallet.holdNextPublish { isPublishing.fulfill() }
        await lists.afterReceive(wallet)
        await fulfillment(of: [isPublishing], timeout: 5)

        source.update {
            $0.storedTransactions = 1
            $0.failsUsedAddresses = true
        }
        await wallet.releasePublish()
        await lists.passEnded()
        source.update {
            $0.failsUsedAddresses = false
            $0.now += 60 * 60
        }
        await receive(lists, wallet)

        let recipients = await wallet.published.map(\.recipient)
        XCTAssertEqual(recipients.filter { $0 != held.recipient }.count, 1, "Not again, as it went out")
        XCTAssertEqual(recipients.filter { $0 == held.recipient }.count, 1, "The held one's contact gets a list later")
    }

    /// Without a wallet nothing takes the lists back, so they go on.
    func testTheListsGoOnWhereTheCheckBeforeADeletionFindsNoWallet() async throws {
        let people = try (1 ... 9).map { try key(UInt8($0)) }
        for isAnswered in [true, false] {
            // Each round starts without the lists of the one before.
            try? FileManager.default.removeItem(at: file)
            let wallet = try makeWallet(people)
            let lists = makeLists()
            let isPublishing = expectation(description: "A list is on its way out")
            await wallet.holdNextPublish { isPublishing.fulfill() }
            await lists.afterReceive(wallet)
            await fulfillment(of: [isPublishing], timeout: 5)

            let check = Task {
                try await PaykitWalletService.requireDeletableProfile(
                    endsSubscriptions: false,
                    found: {
                        guard isAnswered else { throw PaykitRequestsError.walletUnavailable }
                        return nil
                    },
                    lists: lists
                )
            }
            try await Task.sleep(for: .milliseconds(100))
            await wallet.releasePublish()
            do {
                try await check.value
                XCTAssertTrue(isAnswered)
            } catch {
                XCTAssertFalse(isAnswered, "\(error)")
            }

            await eventually("the ninth contact got a list") {
                await Set(wallet.published.map(\.recipient)) == Set(people.map(\.bytes))
            }
        }
    }

    /// As at a check before a profile deletion that is cancelled.
    func testAContactRemovedDuringACallWhoseAttemptEndedKeepsTheListGivenWhenAddedAgain() async throws {
        let alice = try key(1)
        let wallet = try makeWallet([alice])
        let lists = makeLists()
        let isPublishing = expectation(description: "A list is on its way out")
        await wallet.holdNextPublish { isPublishing.fulfill() }
        await lists.afterReceive(wallet)
        await fulfillment(of: [isPublishing], timeout: 5)

        await lists.contactRemoved(alice.publicKey, wallet: wallet)
        try await wallet.removeKeptPeer(peer: alice.bytes)
        await lists.removalEnded(alice.publicKey)
        let room = Task { await lists.makeRoom(within: .seconds(5)) }
        try await Task.sleep(for: .milliseconds(100))
        await wallet.releasePublish()
        await room.value
        await lists.endMakingRoom()
        await lists.passEnded()
        let takenBack = await wallet.withdrawn.count
        XCTAssertEqual(takenBack, 2, "The list that went out after the removal is taken back too")

        await wallet.set(contacts: [alice.bytes])
        await lists.contactSaved(alice.publicKey, in: wallet)
        await eventually("added again, they got a list") { await wallet.published.count == 2 }
        await lists.passEnded()

        let withdrawn = await wallet.withdrawn
        XCTAssertEqual(withdrawn.count, 2, "Their new list stays")
    }

    func testADeletionGoesBeforeTheNextEightLists() async throws {
        let people = try (1 ... 9).map { try key(UInt8($0)) }
        let wallet = try makeWallet(people)
        let lists = makeLists()
        let isPublishing = expectation(description: "A list is on its way out")
        await wallet.holdNextPublish { isPublishing.fulfill() }
        await lists.afterReceive(wallet)
        await fulfillment(of: [isPublishing], timeout: 5)

        let deletion = Task { await lists.takeBackForDeletion(wallet, within: .seconds(5)) }
        try await Task.sleep(for: .milliseconds(100))
        await wallet.releasePublish()

        let isSent = await deletion.value
        XCTAssertTrue(isSent)
        let published = await wallet.published
        XCTAssertEqual(published.count, 8, "The ninth list doesn't go out any more")
        let withdrawn = await wallet.withdrawn
        XCTAssertEqual(Set(withdrawn), Set(people.map(\.bytes)))
    }

    func testTheCheckBeforeADeletionIsNotReadBehindTheListsStillToGoOut() async throws {
        let (alice, bob) = try (key(1), key(2))
        let wallet = try makeWallet([alice, bob])
        let lists = makeLists()
        let isPublishing = expectation(description: "A list is on its way out")
        await wallet.holdNextPublish { isPublishing.fulfill() }
        await lists.afterReceive(wallet)
        await fulfillment(of: [isPublishing], timeout: 5)

        let publishedBeforeRead = OSAllocatedUnfairLock<Int?>(initialState: nil)
        let check = Task {
            try await PaykitWalletService.requireDeletableProfile(
                endsSubscriptions: false,
                found: {
                    let count = await wallet.published.count
                    publishedBeforeRead.withLock { $0 = count }
                    return PaykitBeforeProfileDeletion(running: PaykitRunningSubscriptions(subscriptions: [], isWhole: true), canEnd: true)
                },
                lists: lists
            )
        }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(publishedBeforeRead.withLock { $0 }, "Not behind the call under way")
        await wallet.releasePublish()
        try await check.value

        XCTAssertEqual(publishedBeforeRead.withLock { $0 }, 2, "Once the call under way is through")
        await lists.passEnded()
        var published = await wallet.published
        XCTAssertEqual(published.map(\.recipient), [alice.bytes, bob.bytes], "Nor between the check and the take-back")

        let isSent = await lists.takeBackForDeletion(wallet, within: .seconds(5))
        XCTAssertTrue(isSent)
        published = await wallet.published
        XCTAssertEqual(published.map(\.recipient), [alice.bytes, bob.bytes])
        await lists.giveListsAgain(wallet)
        await lists.passEnded()
        published = await wallet.published
        XCTAssertGreaterThan(published.count, 2, "The contacts get their lists after a failed deletion")
    }

    func testListsGoOutAgainAfterADeletionThatStoppedBeforeTheTakeBack() async throws {
        let people = try (1 ... 9).map { try key(UInt8($0)) }
        let wallet = try makeWallet(people)
        let lists = makeLists()
        let isPublishing = expectation(description: "A list is on its way out")
        await wallet.holdNextPublish { isPublishing.fulfill() }
        await lists.afterReceive(wallet)
        await fulfillment(of: [isPublishing], timeout: 5)
        let check = Task {
            try await PaykitWalletService.requireDeletableProfile(
                endsSubscriptions: false,
                found: {
                    PaykitBeforeProfileDeletion(running: PaykitRunningSubscriptions(subscriptions: [], isWhole: true), canEnd: true)
                },
                lists: lists
            )
        }
        try await Task.sleep(for: .milliseconds(100))
        await wallet.releasePublish()
        try await check.value
        await lists.passEnded()
        var published = await wallet.published
        XCTAssertLessThan(published.count, 9, "The check stops the pass")

        await PaykitWalletService.giveListsAgainAfterFailedDeletion(lists: lists, wallet: { wallet })
        await lists.passEnded()

        published = await wallet.published
        XCTAssertEqual(Set(published.map(\.recipient)), Set(people.map(\.bytes)))
    }

    func testTheContactsGetListsAgainAlsoWhenAPassEndsAfterTheLimit() async throws {
        let (alice, bob) = try (key(1), key(2))
        let wallet = try makeWallet([alice, bob])
        let lists = makeLists()
        let isPublishing = expectation(description: "A list is on its way out")
        await wallet.holdNextPublish { isPublishing.fulfill() }
        await lists.afterReceive(wallet)
        await fulfillment(of: [isPublishing], timeout: 5)

        let isSent = await lists.takeBackForDeletion(wallet, within: .milliseconds(200))
        XCTAssertFalse(isSent)
        await wallet.releasePublish()
        await lists.passEnded()
        await lists.passEnded()

        let published = await wallet.published
        XCTAssertEqual(published.map(\.recipient), [alice.bytes, bob.bytes, alice.bytes, bob.bytes])
    }

    func testADeletionGoesOnWhereNothingGoesOutAgainAndWaitsBehindKeptWrites() async throws {
        let alice = try key(1)
        let wallet = try makeWallet([alice])
        let lists = makeLists()
        await receive(lists, wallet)

        await wallet.failNextWithdrawals([WalletError.NotSent(failure: PaykitFakeFailure.behindKept(code: "usage"))])
        var isSent = await lists.takeBackForDeletion(wallet, within: .seconds(5))
        XCTAssertFalse(isSent, "Nothing was queued")
        await lists.passEnded()

        await wallet.failFlushes(with: WalletError.Recovery(failure: PaykitFakeFailure(code: "gone")))
        isSent = await lists.takeBackForDeletion(wallet, within: .seconds(5))
        XCTAssertFalse(isSent, "No proof of a lost account")
        await lists.passEnded()
        await wallet.failFlushes(with: WalletError.Recovery(failure: PaykitFakeFailure(code: "left")))
        isSent = await lists.takeBackForDeletion(wallet, within: .seconds(5))
        XCTAssertTrue(isSent)
    }

    func testAWipeDuringADeletionGivesNoListsAgain() async throws {
        let alice = try key(1)
        let wallet = try makeWallet([alice])
        let lists = makeLists()
        await receive(lists, wallet)
        let isWithdrawing = expectation(description: "A withdrawal is under way")
        await wallet.holdNextWithdrawal { isWithdrawing.fulfill() }

        let deletion = Task { await lists.takeBackForDeletion(wallet, within: .seconds(5)) }
        await fulfillment(of: [isWithdrawing], timeout: 5)
        await lists.walletClosed()
        try FileManager.default.removeItem(at: file)
        await wallet.failNextWithdrawals([WalletError.RuntimeUnavailable])
        await wallet.releaseWithdrawal()

        let isSent = await deletion.value
        XCTAssertFalse(isSent)
        await lists.passEnded()
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path), "Nothing is written after the wipe")
        let published = await wallet.published
        XCTAssertEqual(published.count, 1)
    }

    func testAWalletThatClosedSinceItWasLookedUpIsNotTakenBackFrom() async throws {
        let alice = try key(1)
        let wallet = try makeWallet([alice])
        let lists = makeLists()
        await receive(lists, wallet)
        let records = try XCTUnwrap(file)

        do {
            try await PaykitWalletService.takeBackListsBeforeProfileDeletion(
                lists: lists,
                wallet: {
                    await lists.walletClosed()
                    try? FileManager.default.removeItem(at: records)
                    return wallet
                },
                hasWallet: { true },
                isAccountLost: { false }
            )
            XCTFail("The profile stays")
        } catch {}
        await lists.passEnded()

        XCTAssertFalse(FileManager.default.fileExists(atPath: records.path), "Nothing is written after the wipe")
        let withdrawn = await wallet.withdrawn
        XCTAssertEqual(withdrawn, [])
    }

    func testADeletionThatFailsAfterASignOutBeganGivesNoListsAgain() async throws {
        let alice = try key(1)
        let wallet = try makeWallet([alice])
        let lists = makeLists()
        await receive(lists, wallet)
        let isWithdrawing = expectation(description: "A withdrawal is under way")
        await wallet.holdNextWithdrawal { isWithdrawing.fulfill() }

        let deletion = Task { await lists.takeBackForDeletion(wallet, within: .seconds(5)) }
        await fulfillment(of: [isWithdrawing], timeout: 5)
        await lists.withdrawAll(wallet)
        await wallet.failNextWithdrawals([WalletError.RetryLater(failure: PaykitFakeFailure(code: "rate_limited"))])
        await wallet.releaseWithdrawal()

        let isSent = await deletion.value
        XCTAssertFalse(isSent)
        await lists.passEnded()
        let published = await wallet.published
        XCTAssertEqual(published.count, 1)
    }

    func testADeletionCancelledBeforeItBeganTakesNothingBack() async throws {
        let alice = try key(1)
        let wallet = try makeWallet([alice])
        let lists = makeLists()
        await receive(lists, wallet)

        let deletion = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await lists.takeBackForDeletion(wallet, within: .seconds(5))
        }
        let isSent = await deletion.value
        try await Task.sleep(for: .milliseconds(100))
        await lists.passEnded()

        XCTAssertFalse(isSent)
        let records = try PaykitContactListFile(url: file).load()
        XCTAssertEqual(records.lists.count, 1)
        XCTAssertEqual(records.withdrawing, [])
    }

    func testNoListGoesOutBesideTheWithdrawalOfACancelledDeletion() async throws {
        let alice = try key(1)
        let wallet = try makeWallet([alice])
        let lists = makeLists()
        await receive(lists, wallet)
        let isWithdrawing = expectation(description: "A withdrawal is under way")
        await wallet.holdNextWithdrawal { isWithdrawing.fulfill() }

        let isAnswered = expectation(description: "The deletion answers while the withdrawal is held")
        let deletion = Task {
            let isSent = await lists.takeBackForDeletion(wallet, within: .seconds(5))
            isAnswered.fulfill()
            return isSent
        }
        await fulfillment(of: [isWithdrawing], timeout: 5)
        deletion.cancel()
        await fulfillment(of: [isAnswered], timeout: 2)
        try await Task.sleep(for: .milliseconds(200))
        var published = await wallet.published
        XCTAssertEqual(published.count, 1)

        await wallet.releaseWithdrawal()
        let isSent = await deletion.value
        XCTAssertFalse(isSent)
        await lists.passEnded()
        published = await wallet.published
        XCTAssertEqual(published.count, 2, "The contact gets a list again afterwards")
    }

    func testAWalletThatStandsStillGivesNoListsAgainAndADeletionThatFailsAsksNoMore() async throws {
        defer { PaykitWalletPause.shared.set(false) }
        // Nine take two calls.
        let people = try (1 ... 9).map { try key(UInt8($0)) }
        let wallet = try makeWallet(people)
        let lists = makeLists()
        await receive(lists, wallet)

        await wallet.failNextWithdrawals([WalletError.RetryLater(failure: PaykitFakeFailure(code: "rate_limited"))])
        var isSent = await lists.takeBackForDeletion(wallet, within: .seconds(5))
        XCTAssertFalse(isSent)
        let withdrawn = await wallet.withdrawn
        XCTAssertEqual(withdrawn.count, 8, "No call after the one that failed")
        await lists.passEnded()

        let before = await wallet.published.count
        await wallet.failFlushes(with: WalletError.Recovery(failure: PaykitFakeFailure(code: "paused")))
        isSent = await lists.takeBackForDeletion(wallet, within: .seconds(5))
        XCTAssertFalse(isSent)
        XCTAssertTrue(PaykitWalletPause.shared.stands)
        await lists.passEnded()
        let published = await wallet.published
        XCTAssertEqual(published.count, before)
    }

    func testADeletionWithoutItsWalletFailsUnlessThereIsNoneOrItsAccountIsLost() async throws {
        do {
            try await PaykitWalletService.takeBackListsBeforeProfileDeletion(
                lists: makeLists(), wallet: { nil }, hasWallet: { true }, isAccountLost: { false }
            )
            XCTFail("The queued withdrawals would go with the store")
        } catch {}
        try await PaykitWalletService.takeBackListsBeforeProfileDeletion(
            lists: makeLists(), wallet: { nil }, hasWallet: { false }, isAccountLost: { false }
        )
        try await PaykitWalletService.takeBackListsBeforeProfileDeletion(
            lists: makeLists(), wallet: { nil }, hasWallet: { true }, isAccountLost: { true }
        )
    }

    // MARK: - Lists

    func testEachContactGetsAnAddressAndAnInvoiceOfTheirOwnAndNothingMoreWhileTheyAreUnused() async throws {
        let (alice, bob) = try (key(1), key(2))
        let wallet = try makeWallet([alice, bob])
        let lists = makeLists()

        await receive(lists, wallet)
        await receive(lists, wallet)

        let published = await wallet.published
        XCTAssertEqual(published.map(\.recipient), [alice.bytes, bob.bytes])
        XCTAssertEqual(published.map(\.address), ["bcrt1qlist1", "bcrt1qlist2"])
        XCTAssertEqual(published.map(\.invoice), ["lnbcrt1", "lnbcrt2"])
        XCTAssertTrue(published.flatMap(\.endpoints).allSatisfy(\.singleUse), "Each can be paid once, by this contact alone")
        XCTAssertEqual(source.update { $0.backups }, 1, "One backup for all the lists of a pass")
        var listCalls = await wallet.listCalls
        XCTAssertEqual(listCalls, [2], "One call for all the lists of a pass")

        // Also more than one request of Paykit's holds. Another wallet, without the records of the one before, whose contacts
        // it would else take the lists back from.
        try FileManager.default.removeItem(at: file)
        let nine = try makeWallet((11 ... 19).map { try key($0) })
        await receive(makeLists(), nine)
        listCalls = await nine.listCalls
        XCTAssertEqual(listCalls, [8, 1], "Eight in each call")
    }

    /// Saves them as an import does: their lists are held back until the last is saved.
    private func saveMany(_ people: [Key], in wallet: FakeWallet, into lists: PaykitContactLists) async {
        await receive(lists, wallet)
        let hold = await lists.beginSavingMany()
        await wallet.set(contacts: people.map(\.bytes))
        for person in people {
            await lists.contactSaved(person.publicKey, in: wallet)
        }
        await lists.endSavingMany(hold)
    }

    func testTheFirstGroupGoesOutBeforeTheNinthListIsMade() async throws {
        let people = try (1 ... 40).map { try key(UInt8($0)) }
        let wallet = try makeWallet([])
        source.update {
            $0.invoicesAtOnce = 4
            $0.rails.goesToSpark = true
            $0.isRail = true
            // So each group's addresses are checked again before they go out.
            $0.duringBackup = { [source] in source.update { $0.storedTransactions += 1 } }
        }
        let lists = makeLists()
        let isPublishing = expectation(description: "A list is on its way out")
        await wallet.holdNextPublish { isPublishing.fulfill() }

        await saveMany(people, in: wallet, into: lists)
        await fulfillment(of: [isPublishing], timeout: 5)
        XCTAssertEqual(source.update { $0.addresses.count }, 8)

        await wallet.releasePublish()
        await lists.passEnded()
        let published = await wallet.published
        XCTAssertEqual(Set(published.map(\.recipient)), Set(people.map(\.bytes)))
        XCTAssertEqual(Set(published.compactMap(\.address)).count, 40)
        XCTAssertEqual(source.update { $0.backups }, 3, "A backup for each group of 8, 24 and 8")
        let listCalls = await wallet.listCalls
        XCTAssertEqual(listCalls, [8, 8, 8, 8, 8], "Eight in each call, so a sign-out waits for one at most")
        XCTAssertEqual(source.update { Array($0.usedAddressChecks.prefix(4)) }, [8, 8, 8, 8], "The history is read before each call")
    }

    func testAContactRemovedElsewhereBeforeTheirGroupGetsNoFirstList() async throws {
        let people = try (1 ... 12).map { try key(UInt8($0)) }.sorted { $0.publicKey < $1.publicKey }
        let (removed, blocked, unclear) = (people[8], people[9], people[10])
        let wallet = try makeWallet([])
        let lists = makeLists()
        let isPublishing = expectation(description: "A list is on its way out")
        await wallet.holdNextPublish { isPublishing.fulfill() }
        await saveMany(people, in: wallet, into: lists)
        await fulfillment(of: [isPublishing], timeout: 5)

        // Another device, before the second group.
        await wallet.set(contacts: people.map(\.bytes).filter { $0 != removed.bytes }, denied: [blocked.bytes])
        await wallet.set(standing: .unknown, of: unclear.bytes)
        await wallet.releasePublish()
        await lists.passEnded()

        var published = await wallet.published
        let others = people.map(\.bytes).filter { ![removed.bytes, blocked.bytes, unclear.bytes].contains($0) }
        XCTAssertEqual(Set(published.map(\.recipient)), Set(others))

        await wallet.set(standing: nil, of: unclear.bytes)
        await receive(lists, wallet)

        published = await wallet.published
        XCTAssertEqual(Set(published.map(\.recipient)), Set(others + [unclear.bytes]), "The next pass makes that one's")
    }

    func testAContactRemovedElsewhereGetsNoListFromTheContactsReadBeforeTheGroups() async throws {
        let people = try (1 ... 12).map { try key(UInt8($0)) }.sorted { $0.publicKey < $1.publicKey }
        let (removed, blocked) = (people[8], people[9])
        let wallet = try makeWallet([])
        let lists = makeLists()
        let contacts = PaykitWalletContacts(wallet: { wallet }, denyListChanged: {}, lists: lists)
        let isPublishing = expectation(description: "A list is on its way out")
        await wallet.holdNextPublish { isPublishing.fulfill() }
        await receive(lists, wallet)
        let hold = await lists.beginSavingMany()
        await wallet.set(contacts: people.map(\.bytes))
        for person in people {
            await lists.contactSaved(person.publicKey, in: wallet)
        }
        // As an import reads them once all are saved.
        _ = try await contacts.contacts()
        await lists.endSavingMany(hold)
        await fulfillment(of: [isPublishing], timeout: 5)

        await wallet.set(contacts: people.map(\.bytes).filter { $0 != removed.bytes }, denied: [blocked.bytes])
        await wallet.releasePublish()
        await lists.passEnded()

        let published = await wallet.published
        let others = people.map(\.bytes).filter { ![removed.bytes, blocked.bytes].contains($0) }
        XCTAssertEqual(Set(published.map(\.recipient)), Set(others))
    }

    func testAContactPaykitCantTellOfHoldsUpNoOtherNewList() async throws {
        let (old, unclear) = try (key(1), key(2))
        let wallet = try makeWallet([old])
        let lists = makeLists()
        await receive(lists, wallet)
        source.update { $0.paid = ["bcrt1qlist1"] }
        await wallet.set(contacts: [old.bytes, unclear.bytes])
        await wallet.set(standing: .unknown, of: unclear.bytes)

        await lists.contactSaved(unclear.publicKey, in: wallet)
        await receive(lists, wallet)

        let published = await wallet.published
        XCTAssertEqual(published.map(\.recipient), [old.bytes, old.bytes], "The paid list is replaced")
    }

    func testAContactAddedByHandGoesFirstInTheNextGroup() async throws {
        let sorted = try (1 ... 41).map { try key(UInt8($0)) }.sorted { $0.publicKey < $1.publicKey }
        let (imported, byHand) = (Array(sorted.dropLast()), sorted[40])
        let wallet = try makeWallet([])
        let lists = makeLists()
        let contacts = PaykitWalletContacts(wallet: { wallet }, denyListChanged: {}, lists: lists)
        let isPublishing = expectation(description: "A list is on its way out")
        await wallet.holdNextPublish { isPublishing.fulfill() }
        // Saved as an import saves them, all in one call.
        await receive(lists, wallet)
        let hold = await lists.beginSavingMany()
        await wallet.set(contacts: imported.map(\.bytes))
        let publicKeys = imported.map(\.publicKey)
        let failures = await contacts.saveContacts(publicKeys: publicKeys, new: Set(publicKeys)) { true }
        XCTAssertTrue(failures.isEmpty)
        await lists.endSavingMany(hold)
        await fulfillment(of: [isPublishing], timeout: 5)

        try await contacts.saveContact(publicKey: byHand.publicKey)
        await wallet.releasePublish()
        await lists.passEnded()

        let published = await wallet.published
        XCTAssertEqual(published.count, 41)
        XCTAssertEqual(published.dropFirst(8).first?.recipient, byHand.bytes)
    }

    func testAnInvoiceThatFailsKeepsTheOtherListsAndAsksForNoMoreInThatPass() async throws {
        let people = try (1 ... 20).map { try key(UInt8($0)) }
        let wallet = try makeWallet([])
        source.update {
            $0.invoicesAtOnce = 4
            $0.rails.goesToSpark = true
            $0.isRail = true
            $0.failingInvoiceCall = 2
        }
        let lists = makeLists()

        await saveMany(people, in: wallet, into: lists)
        await lists.passEnded()

        let published = await wallet.published
        let asked = source.update { $0.invoiceCalls }
        XCTAssertLessThan(asked, 20, "No more are asked for after the failed one")
        XCTAssertEqual(published.count, asked - 1, "Every other one that was asked for went out")
        XCTAssertEqual(source.update { $0.addresses.count }, asked - 1)

        await receive(lists, wallet)
        let later = await wallet.published
        XCTAssertEqual(Set(later.map(\.recipient)), Set(people.map(\.bytes)), "The next pass makes the rest")
    }

    func testAnInvoiceThatNeverAnswersHoldsUpNoOtherList() async throws {
        let people = try (1 ... 4).map { try key(UInt8($0)) }
        let wallet = try makeWallet([])
        source.update {
            $0.invoicesAtOnce = 4
            $0.rails.goesToSpark = true
            $0.isRail = true
            $0.invoiceLimit = .milliseconds(300)
            $0.hangingInvoiceCall = 2
        }
        let lists = makeLists()

        await saveMany(people, in: wallet, into: lists)
        await lists.passEnded()

        let published = await wallet.published
        XCTAssertEqual(published.count, 3)
    }

    func testTheNodesInvoicesAreAskedForOneAtATime() async throws {
        let people = try (1 ... 4).map { try key(UInt8($0)) }
        let wallet = try makeWallet([])
        source.update {
            $0.invoicesAtOnce = 4
            $0.rails.goesToSpark = false
            $0.hangingInvoiceCall = 1
        }
        let lists = makeLists()
        let source = source
        await saveMany(people, in: wallet, into: lists)
        await eventually("an invoice was asked for") { source.update { $0.invoiceCalls } > 0 }
        try await Task.sleep(for: .milliseconds(300))

        XCTAssertEqual(source.update { $0.invoiceCalls }, 1)
        await lists.takenOver()
    }

    func testAnEndingPassDoesNotWaitForOpenInvoices() async throws {
        let people = try (1 ... 4).map { try key(UInt8($0)) }
        let wallet = try makeWallet([])
        source.update {
            $0.invoicesAtOnce = 4
            $0.rails.goesToSpark = true
            $0.isRail = true
            $0.hangingInvoiceCall = 1
        }
        let lists = makeLists()
        let source = source
        await saveMany(people, in: wallet, into: lists)
        await eventually("the other three lists were made") { source.update { $0.addresses.count } == 3 }

        let start = ContinuousClock.now
        await lists.takenOver()

        XCTAssertLessThan(start.duration(to: .now), .seconds(3))
    }

    func testADeletionBetweenTwoGroupsMakesNoFurtherList() async throws {
        let people = try (1 ... 20).map { try key(UInt8($0)) }
        let wallet = try makeWallet([])
        let lists = makeLists()
        let isPublishing = expectation(description: "A list is on its way out")
        await wallet.holdNextPublish { isPublishing.fulfill() }
        await saveMany(people, in: wallet, into: lists)
        await fulfillment(of: [isPublishing], timeout: 5)

        let deletion = Task { await lists.takeBackForDeletion(wallet, within: .seconds(5)) }
        try await Task.sleep(for: .milliseconds(100))
        await wallet.releasePublish()

        let isSent = await deletion.value
        XCTAssertTrue(isSent)
        XCTAssertEqual(source.update { $0.addresses.count }, 8)
    }

    func testContactsSavedInOneRunGetTheirListsInOnePassAfterTheLast() async throws {
        let people = try [key(1), key(2), key(3)]
        let wallet = try makeWallet([])
        let lists = makeLists()
        await receive(lists, wallet)

        let hold = await lists.beginSavingMany()
        await wallet.set(contacts: people.map(\.bytes))
        for person in people {
            await lists.contactSaving(person.publicKey, in: wallet)
            await lists.contactSaved(person.publicKey, in: wallet)
        }
        await receive(lists, wallet)

        var published = await wallet.published
        XCTAssertTrue(published.isEmpty, "Nothing is sent while contacts are saved")
        XCTAssertEqual(source.update { $0.backups }, 0)
        XCTAssertEqual(source.update { $0.addresses }, [])

        await lists.endSavingMany(hold)
        await lists.passEnded()

        published = await wallet.published
        XCTAssertEqual(Set(published.map(\.recipient)), Set(people.map(\.bytes)))
        XCTAssertEqual(source.update { $0.backups }, 1)
    }

    func testAPassUnderWayGivesWayToARunThatSavesMany() async throws {
        let people = try [key(1), key(2), key(3)]
        let wallet = try makeWallet(people)
        let lists = makeLists()
        let hold = OSAllocatedUnfairLock<UUID?>(initialState: nil)
        // The run begins while the pass readies the lists, which it then gives to no call.
        source.update {
            $0.duringBackup = {
                let taken = await lists.beginSavingMany()
                hold.withLock { $0 = taken }
            }
        }

        await receive(lists, wallet)

        var published = await wallet.published
        XCTAssertEqual(published.count, 0, "No list goes out while contacts are saved")

        source.update { $0.duringBackup = nil }
        try await lists.endSavingMany(XCTUnwrap(hold.withLock { $0 }))
        await lists.passEnded()

        published = await wallet.published
        XCTAssertEqual(Set(published.map(\.recipient)), Set(people.map(\.bytes)))
    }

    func testContactsSavedInARunTheAppWasClosedInGetTheirListsAfterTheNextStart() async throws {
        let (alice, bob) = try (key(1), key(2))
        let lists = makeLists()
        _ = await lists.beginSavingMany()
        let before = try makeWallet([alice])
        await receive(lists, before)
        await lists.contactSaved(alice.publicKey, in: before)

        // The next start: nothing of the run is left but what the wallet holds.
        let wallet = try makeWallet([alice, bob])
        await receive(makeLists(), wallet)

        let published = await wallet.published
        XCTAssertEqual(Set(published.map(\.recipient)), [alice.bytes, bob.bytes])
    }

    func testASavedKeyThatIsNoContactAfterTheRunGetsNoList() async throws {
        let (alice, bob) = try (key(1), key(2))
        let wallet = try makeWallet([])
        let lists = makeLists()
        await receive(lists, wallet)

        let hold = await lists.beginSavingMany()
        for person in [alice, bob] {
            await lists.contactSaving(person.publicKey, in: wallet)
            await lists.contactSaved(person.publicKey, in: wallet)
        }
        await wallet.set(contacts: [alice.bytes])
        await lists.endSavingMany(hold, leaving: [bob.publicKey])
        await lists.passEnded()

        let published = await wallet.published
        XCTAssertEqual(published.map(\.recipient), [alice.bytes])
    }

    func testAClosedWalletDropsTheHoldOfARun() async throws {
        let alice = try key(1)
        let lists = makeLists()
        let hold = await lists.beginSavingMany()
        await lists.walletClosed()

        let wallet = try makeWallet([alice])
        await receive(lists, wallet)

        // Before the run ends, which would drop its hold anyway.
        let published = await wallet.published
        XCTAssertEqual(published.map(\.recipient), [alice.bytes])
        await lists.endSavingMany(hold)
        await lists.passEnded()
    }

    func testTheHoldOfAClosedWalletDropsNoContactAddedSince() async throws {
        let alice = try key(1)
        let lists = makeLists()
        let old = await lists.beginSavingMany()
        await lists.walletClosed()

        let wallet = try makeWallet([])
        await receive(lists, wallet)
        let hold = await lists.beginSavingMany()
        await wallet.set(contacts: [alice.bytes])
        await lists.contactSaving(alice.publicKey, in: wallet)
        await lists.contactSaved(alice.publicKey, in: wallet)
        await lists.endSavingMany(old, leaving: [alice.publicKey])
        await lists.endSavingMany(hold)
        await lists.passEnded()

        let published = await wallet.published
        XCTAssertEqual(published.map(\.recipient), [alice.bytes])
    }

    func testAListIsKeptAndBackedUpBeforeItIsSent() async throws {
        let alice = try key(1)
        let wallet = try makeWallet([alice])
        let lists = makeLists()
        let sending = expectation(description: "Sending")
        await wallet.holdNextPublish { sending.fulfill() }

        await lists.afterReceive(wallet)
        await fulfillment(of: [sending], timeout: 5)

        let kept = try PaykitContactListFile(url: file).load().lists[alice.publicKey]
        XCTAssertEqual(kept?.address, "bcrt1qlist1")
        XCTAssertEqual(kept?.isSent, false)
        XCTAssertEqual(source.update { $0.backups }, 1)
        await wallet.releasePublish()
        await lists.passEnded()
        XCTAssertEqual(try PaykitContactListFile(url: file).load().lists[alice.publicKey]?.isSent, true)
    }

    func testEveryReasonGivesANewAddressAndANewInvoice() async throws {
        let reasons: [(name: String, change: (inout FakeSources.State) -> Void)] = [
            ("address paid", { $0.paid = ["bcrt1qlist1"] }),
            ("invoice paid, also while the app was closed", { $0.paid = ["hash1"] }),
            ("the invoice's channel closed", { $0.rails.openChannels = [8] }),
            ("the invoice ran out", { $0.now += UInt64(PaykitContactLists.invoiceExpirySecs) }),
            ("address type no longer watched", { $0.unwatched = ["bcrt1qlist1"] }),
            ("USDT switched on", { $0.usdtAddress = "0xabc" }),
        ]
        let alice = try key(1)
        for reason in reasons {
            try? FileManager.default.removeItem(at: file)
            source.update { $0 = FakeSources.State() }
            let wallet = try makeWallet([alice])
            await receive(makeLists(), wallet)

            source.update(reason.change)
            let lists = makeLists()
            await receive(lists, wallet)
            source.update { $0.rails.openChannels = [7] }
            await receive(lists, wallet)

            let published = await wallet.published
            XCTAssertEqual(published.map(\.address), ["bcrt1qlist1", "bcrt1qlist2"], reason.name)
            XCTAssertEqual(published.map(\.invoice), ["lnbcrt1", "lnbcrt2"], reason.name)
        }
    }

    func testAnUnsentListThatCantBeUsedAnyMoreWaitsForTheNewOne() async throws {
        let reasons: [(name: String, change: (inout FakeSources.State) -> Void)] = [
            ("address paid", { $0.paid = ["bcrt1qlist1"] }),
            ("invoice paid", { $0.paid = ["hash1"] }),
            ("the invoice's channel closed", { $0.rails.openChannels = [8] }),
            ("the invoice ran out", { $0.now += UInt64(PaykitContactLists.invoiceExpirySecs) }),
            ("address type no longer watched", { $0.unwatched = ["bcrt1qlist1"] }),
            ("USDT switched on", { $0.usdtAddress = "0xabc" }),
        ]
        let obstacles: [(name: String, change: (inout FakeSources.State) -> Void)] = [
            ("Spark still connects", { $0.rails.lightning = .connecting }),
            ("no invoice can be made", { $0.failsInvoices = true }),
        ]
        for reason in reasons {
            for obstacle in obstacles {
                let name = "\(reason.name), \(obstacle.name)"
                try? FileManager.default.removeItem(at: file)
                source.update { $0 = FakeSources.State() }
                let wallet = try makeWallet([key(1)])
                await wallet.failNextPublishes([Offline()])
                let lists = makeLists()
                await receive(lists, wallet)

                source.update {
                    reason.change(&$0)
                    obstacle.change(&$0)
                    $0.now += 60
                }
                await receive(lists, wallet)
                let tries = await wallet.tries
                XCTAssertEqual(tries.count, 1, name)

                source.update {
                    $0.rails.lightning = .ready
                    $0.failsInvoices = false
                }
                await receive(lists, wallet)
                let published = await wallet.published
                XCTAssertEqual(published.map(\.address), ["bcrt1qlist2"], name)
                XCTAssertEqual(published.map(\.invoice), ["lnbcrt2"], name)
            }
        }
    }

    func testAnUnsentListWithoutLightningGoesOutWhileNoInvoiceCanBeMade() async throws {
        source.update { $0.rails.lightning = .unavailable }
        let wallet = try makeWallet([key(1)])
        await wallet.failNextPublishes([Offline()])
        let lists = makeLists()
        await receive(lists, wallet)

        source.update {
            $0.rails.lightning = .ready
            $0.failsInvoices = true
            $0.now += 60
        }
        await receive(lists, wallet)

        let published = await wallet.published
        XCTAssertEqual(published.map(\.address), ["bcrt1qlist1"])
    }

    func testAnUnsentListWithoutLightningThatCantBeUsedAnyMoreIsNotSentForWantOfAnInvoice() async throws {
        let reasons: [(name: String, change: (inout FakeSources.State) -> Void)] = [
            ("address type no longer watched", { $0.unwatched = ["bcrt1qlist1"] }),
            ("USDT switched on", { $0.usdtAddress = "0xabc" }),
        ]
        let obstacles: [(name: String, change: (inout FakeSources.State) -> Void, sent: [String])] = [
            ("no invoice can be made", { $0.failsInvoices = true }, []),
            ("the invoice names no way to this wallet", { $0.hasRouteHints = false }, ["bcrt1qlist2"]),
        ]
        for reason in reasons {
            for obstacle in obstacles {
                let name = "\(reason.name), \(obstacle.name)"
                try? FileManager.default.removeItem(at: file)
                source.update {
                    $0 = FakeSources.State()
                    $0.rails.lightning = .unavailable
                }
                let wallet = try makeWallet([key(1)])
                await wallet.failNextPublishes([Offline()])
                let lists = makeLists()
                await receive(lists, wallet)

                source.update {
                    reason.change(&$0)
                    obstacle.change(&$0)
                    $0.rails.lightning = .ready
                    $0.now += 60
                }
                await receive(lists, wallet)

                let published = await wallet.published
                XCTAssertEqual(published.map(\.address), obstacle.sent, name)
            }
        }
    }

    func testASparkInvoiceIsReplacedOnlyWhenAnExitTakesSparkOffLightning() async throws {
        let wallet = try makeWallet([key(1)])
        let lists = makeLists()
        source.update { $0.isRail = true }
        await receive(lists, wallet)

        source.update { $0.rails.openChannels = [] }
        await receive(lists, wallet)
        var published = await wallet.published
        XCTAssertEqual(published.count, 1, "A closed channel doesn't matter to it")

        source.update { $0.rails = PaykitContactLists.Rails(lightning: .unavailable, isSparkLeaving: true, openChannels: []) }
        await receive(lists, wallet)
        published = await wallet.published
        XCTAssertEqual(published.map(\.address), ["bcrt1qlist1", "bcrt1qlist2"])
        XCTAssertEqual(published.map(\.invoice), ["lnbcrt1", nil])
    }

    /// From here on invoices are made on Spark, or on the channels, as the rule for them says.
    private func makeInvoices(onSpark: Bool, ready: Set<String>) {
        source.update {
            $0.isRail = onSpark
            $0.rails.goesToSpark = onSpark
            $0.rails.ready = ready
        }
    }

    func testASparkInvoiceIsReplacedAtOnceWhenAChannelCameThatTakesItAndStillNamesItsContact() async throws {
        let alice = try key(1)
        let wallet = try makeWallet([alice])
        let lists = makeLists()
        makeInvoices(onSpark: true, ready: ["spark"])
        await receive(lists, wallet)

        source.update { $0.rails.ready = ["spark", "channel"] }
        await receive(lists, wallet)
        var published = await wallet.published
        XCTAssertEqual(published.count, 1, "Its inbound is too small")

        makeInvoices(onSpark: false, ready: ["spark", "channel"])
        await receive(lists, wallet)
        await receive(lists, wallet)
        published = await wallet.published
        XCTAssertEqual(published.map(\.address), ["bcrt1qlist1", "bcrt1qlist2"])
        XCTAssertEqual(published.map(\.invoice), ["lnbcrt1", "lnbcrt2"])
        XCTAssertEqual(["hash1", "hash2"].map(lists.contact), [alice.publicKey, alice.publicKey])
    }

    func testAnInvoiceOfTheChannelsIsReplacedAtOnceWhenSparkBecameReadyToTakeIt() async throws {
        let wallet = try makeWallet([key(1)])
        let lists = makeLists()
        source.update { $0.rails.ready = ["channel"] }
        await receive(lists, wallet)

        makeInvoices(onSpark: true, ready: ["spark", "channel"])
        await receive(lists, wallet)
        await receive(lists, wallet)

        let published = await wallet.published
        XCTAssertEqual(published.map(\.address), ["bcrt1qlist1", "bcrt1qlist2"])
    }

    /// The invoice names no way in through a channel that came later, and the first one can be out of inbound.
    func testAnInvoiceOfTheChannelsIsReplacedOnceWhenAnotherChannelBecameReady() async throws {
        let wallet = try makeWallet([key(1)])
        let lists = makeLists()
        makeInvoices(onSpark: false, ready: ["channel"])
        await receive(lists, wallet)

        var counts: [Int] = []
        for ready in [["channel", "spark"], ["channel", "spark", "channel2"], ["channel2"], ["channel", "channel2"]] as [Set<String>] {
            makeInvoices(onSpark: false, ready: ready)
            await receive(lists, wallet)
            await receive(lists, wallet)
            await counts.append(wallet.published.count)
        }

        XCTAssertEqual(counts, [1, 2, 2, 2])
    }

    /// Only the invoice that was being made may name no way in through it.
    func testAChannelThatBecomesReadyDuringAPassReplacesNoInvoiceMadeAfterIt() async throws {
        let (alice, bob) = try (key(1), key(2))
        let wallet = try makeWallet([alice, bob])
        let lists = makeLists()
        makeInvoices(onSpark: false, ready: ["channel"])
        source.update {
            $0.duringInvoice = { [source] in
                source.update {
                    $0.duringInvoice = nil
                    $0.rails.ready = ["channel", "channel2"]
                }
                await lists.railsChanged()
            }
        }

        await receive(lists, wallet)

        let published = await wallet.published
        XCTAssertEqual(published.map(\.recipient), [alice.bytes, bob.bytes, alice.bytes])
    }

    func testAnInboundThatMovesAroundTheLimitReplacesAListAtMostOnceADay() async throws {
        let wallet = try makeWallet([key(1)])
        let lists = makeLists()
        let ready: Set = ["spark", "channel"]
        makeInvoices(onSpark: false, ready: ready)
        await receive(lists, wallet)

        var counts: [Int] = []
        for onSpark in [true, false] {
            makeInvoices(onSpark: onSpark, ready: ready)
            for step in [PaykitContactLists.railPauseSecs - 1, 1] {
                source.update { $0.now += step }
                await receive(lists, wallet)
                await counts.append(wallet.published.count)
            }
        }

        XCTAssertEqual(counts, [1, 2, 2, 3])
    }

    func testAListStillUnsentGetsTheOtherInvoiceAndKeepsItsAddress() async throws {
        let wallet = try makeWallet([key(1)])
        await wallet.failNextPublishes([Offline()])
        let lists = makeLists()
        makeInvoices(onSpark: true, ready: ["spark"])
        await receive(lists, wallet)

        makeInvoices(onSpark: false, ready: ["spark", "channel"])
        source.update { $0.now += 60 }
        await receive(lists, wallet)

        let published = await wallet.published
        XCTAssertEqual(published.map(\.address), ["bcrt1qlist1"])
        XCTAssertEqual(published.map(\.invoice), ["lnbcrt2"])
        XCTAssertEqual(source.update { $0.backups }, 1, "The backup holds its address already")
    }

    func testASparkInvoiceStaysWhileTheChannelThatIsToTakeItNamesNoWayToIt() async throws {
        let wallet = try makeWallet([key(1)])
        let lists = makeLists()
        makeInvoices(onSpark: true, ready: ["spark"])
        await receive(lists, wallet)

        makeInvoices(onSpark: false, ready: ["spark", "channel"])
        source.update { $0.hasRouteHints = false }
        await receive(lists, wallet)
        await receive(lists, wallet)

        let published = await wallet.published
        XCTAssertEqual(published.map(\.address), ["bcrt1qlist1"])
        XCTAssertEqual(source.update { $0.invoices }, 2)
        XCTAssertEqual(source.update { $0.addresses.count }, 1)
    }

    func testListsKeptWithoutWhatWasReadyStayAndStillNameTheirContactUntilTheirInvoiceMoves() async throws {
        let alice = try key(1)
        let wallet = try makeWallet([alice])
        makeInvoices(onSpark: true, ready: ["spark"])
        await receive(makeLists(), wallet)
        let kept = try XCTUnwrap(String(data: Data(contentsOf: file), encoding: .utf8))
        let earlier = kept.replacingOccurrences(of: #","readyRails":\["spark"\]|"readyRails":\["spark"\],"#, with: "", options: .regularExpression)
        XCTAssertNotEqual(earlier, kept)
        try Data(earlier.utf8).write(to: file)

        let lists = makeLists()
        await receive(lists, wallet)
        var published = await wallet.published
        XCTAssertEqual(published.count, 1)
        XCTAssertEqual(lists.contact(forPaymentHash: "hash1"), alice.publicKey)

        makeInvoices(onSpark: false, ready: ["spark", "channel"])
        await receive(lists, wallet)
        published = await wallet.published
        XCTAssertEqual(published.map(\.address), ["bcrt1qlist1", "bcrt1qlist2"])
        XCTAssertEqual(["hash1", "hash2"].map(lists.contact), [alice.publicKey, alice.publicKey])
    }

    func testTheUsdtAddressIsEverybodysAndTheRestIsNot() async throws {
        source.update { $0.usdtAddress = "0xabc" }
        let wallet = try makeWallet([key(1), key(2)])

        await receive(makeLists(), wallet)

        let published = await wallet.published
        XCTAssertEqual(published.map { $0.payload(PaykitUsdt.identifier) }, ["0xabc", "0xabc"])
        XCTAssertEqual(published.flatMap(\.endpoints).filter { !$0.singleUse }.map(\.identifier), [PaykitUsdt.identifier, PaykitUsdt.identifier])
    }

    // MARK: - Lightning

    func testAFailedInvoiceUsesNoAddressAndKeepsTheListUntilOneCanBeMade() async throws {
        let wallet = try makeWallet([key(1)])
        let lists = makeLists()
        await receive(lists, wallet)
        source.update {
            $0.paid = ["bcrt1qlist1"]
            $0.failsInvoices = true
        }

        await receive(lists, wallet)
        XCTAssertEqual(source.update { $0.addresses.count }, 1)
        XCTAssertEqual(try PaykitContactListFile(url: file).load().lists.values.map(\.address), ["bcrt1qlist1"])

        source.update { $0.failsInvoices = false }
        await receive(lists, wallet)
        let published = await wallet.published
        XCTAssertEqual(published.map(\.address), ["bcrt1qlist1", "bcrt1qlist2"])
    }

    func testAnInvoiceWithoutRouteHintsIsLeftOutAndNotMadeAgainUntilTheRailsChange() async throws {
        source.update { $0.hasRouteHints = false }
        let wallet = try makeWallet([key(1), key(2)])
        let lists = makeLists()

        await receive(lists, wallet)
        await receive(lists, wallet)
        var published = await wallet.published
        XCTAssertEqual(published.map(\.invoice), [nil, nil])
        XCTAssertEqual(source.update { $0.invoices }, 1)

        source.update { $0.hasRouteHints = true }
        await lists.railsChanged()
        await lists.passEnded()
        published = await wallet.published
        XCTAssertEqual(published.map(\.address), ["bcrt1qlist1", "bcrt1qlist2", "bcrt1qlist3", "bcrt1qlist4"])
        XCTAssertEqual(published.suffix(2).map(\.invoice), ["lnbcrt2", "lnbcrt3"])
    }

    func testAnAnswerFromBeforeTheRailsChangedLeavesNoListWithoutLightning() async throws {
        let wallet = try makeWallet([key(1)])
        let lists = makeLists()
        source.update { [source] in
            $0.hasRouteHints = false
            $0.duringInvoice = {
                // This invoice still names no way to the wallet, the next one does.
                source.update { $0.duringInvoice = { source.update { $0.hasRouteHints = true } } }
                await lists.railsChanged()
            }
        }

        await receive(lists, wallet)

        let published = await wallet.published
        XCTAssertEqual(published.map(\.address), ["bcrt1qlist1"])
        XCTAssertEqual(published.map(\.invoice), ["lnbcrt2"])
    }

    func testAListIsNotMadeWithoutLightningWhileSparkConnects() async throws {
        source.update { $0.rails.lightning = .connecting }
        let wallet = try makeWallet([key(1)])
        let lists = makeLists()
        await receive(lists, wallet)
        XCTAssertEqual(source.update { $0.addresses }, [])

        source.update { $0.rails.lightning = .ready }
        await lists.railsChanged()
        await lists.passEnded()
        let published = await wallet.published
        XCTAssertEqual(published.map(\.invoice), ["lnbcrt1"])
    }

    // MARK: - Sending

    func testAListWhoseSendWasCutOffGoesOutUnchangedAfterARelaunch() async throws {
        let wallet = try makeWallet([key(1)])
        await wallet.failNextPublishes([Offline()])
        await receive(makeLists(), wallet)

        await receive(makeLists(), wallet)

        let (tries, published) = await (wallet.tries, wallet.published)
        XCTAssertEqual(tries.count, 2)
        XCTAssertEqual(tries.first, published.first)
        XCTAssertEqual(source.update { $0.addresses }, ["bcrt1qlist1"])
        XCTAssertEqual(source.update { $0.invoices }, 1)
    }

    func testAListLeftBetweenItsRecordAndItsBackupIsBackedUpBeforeItGoesOut() async throws {
        let wallet = try makeWallet([key(1)])
        let closing = makeLists()
        source.update { $0.duringBackup = { await closing.walletClosed() } }
        await receive(closing, wallet)
        let tries = await wallet.tries
        XCTAssertEqual(tries.count, 0)

        source.update { $0.duringBackup = nil }
        await receive(makeLists(), wallet)

        let published = await wallet.published
        XCTAssertEqual(published.map(\.address), ["bcrt1qlist1"])
        XCTAssertEqual(source.update { $0.backups }, 2, "Nothing says that the first backup was completed")
    }

    func testAListIsBackedUpBeforeEachTryUntilOneBackupHoldsIt() async throws {
        source.update { $0.failsBackup = true }
        let wallet = try makeWallet([key(1)])
        await wallet.failNextPublishes([Offline(), Offline()])
        let lists = makeLists()
        await receive(lists, wallet)
        var tries = await wallet.tries
        XCTAssertEqual(tries.count, 1, "It goes out all the same while the backup server can't be reached")
        XCTAssertEqual(source.update { $0.backups }, 1)

        source.update {
            $0.failsBackup = false
            $0.now += 60
        }
        await receive(lists, wallet)
        XCTAssertEqual(source.update { $0.backups }, 2)

        source.update { $0.now += 120 }
        await receive(lists, wallet)
        tries = await wallet.tries
        XCTAssertEqual(tries.count, 3)
        XCTAssertEqual(source.update { $0.backups }, 2, "One completed backup is enough")
    }

    func testAnAddressTheBackupShowsToBeTheOtherPhonesNeverGoesOut() async throws {
        let (alice, bob) = try (key(1), key(2))
        source.update { $0.duringBackup = { [source] in source.update { $0.taken = ["bcrt1qlist1"] } } }
        let wallet = try makeWallet([alice, bob])

        await receive(makeLists(), wallet)

        let tries = await wallet.tries
        XCTAssertEqual(tries.map(\.recipient), [bob.bytes, alice.bytes])
        XCTAssertEqual(tries.map(\.address), ["bcrt1qlist2", "bcrt1qlist3"])
        XCTAssertEqual(tries.map(\.invoice), ["lnbcrt2", "lnbcrt3"])
        XCTAssertEqual(source.update { $0.backups }, 2, "The new list is backed up before it goes out too")
    }

    func testAListThatCantBeDroppedIsTriedOnceAPassAndNeverGoesOut() async throws {
        let file: URL = file
        source.update {
            $0.taken = ["bcrt1qlist1"]
            $0.duringBackup = { [source] in
                // The record can't be written from the first backup on, and can again at the third.
                let backups = source.update { $0.backups }
                if backups == 0 {
                    try? FileManager.default.removeItem(at: file)
                    try? FileManager.default.createDirectory(at: file.appendingPathComponent("full"), withIntermediateDirectories: true)
                } else if backups == 2 {
                    try? FileManager.default.removeItem(at: file)
                }
            }
        }
        let wallet = try makeWallet([key(1)])
        let lists = makeLists()

        await receive(lists, wallet)
        XCTAssertEqual(source.update { $0.backups }, 1)
        await receive(lists, wallet)
        await receive(lists, wallet)

        let tries = await wallet.tries
        XCTAssertEqual(tries.map(\.address), ["bcrt1qlist2"])
    }

    func testNeitherAContactsAddressNorOneOfTheWalletsOwnMoneyFromTheOtherPhoneGoesOut() async throws {
        let (alice, bob) = try (key(1), key(2))
        let given = PaykitGivenAddress(addressType: "nativeSegwit", receiveIndex: 0, address: "bcrt1qindex0")
        let copies: [(name: String, ceilings: [String: UInt32], given: [String: [PaykitGivenAddress]])] = [
            ("Bob's", ["nativeSegwit": 0], [bob.publicKey: [given]]),
            ("the wallet's own money", ["nativeSegwit": 0], [:]),
        ]
        for copy in copies {
            try? FileManager.default.removeItem(at: file)
            let store = try makeReservations()
            var sources = sources(store)
            sources.backUp = {
                await store.mergeBackup(copy.ceilings, givenAddresses: copy.given, legacyPublicAddresses: [])
                return true
            }
            let wallet = try makeWallet([alice])

            await receive(PaykitContactLists(sources: sources, file: PaykitContactListFile(url: file)), wallet)

            let tries = await wallet.tries
            XCTAssertEqual(tries.map(\.address), ["bcrt1qindex1"], copy.name)
            let holder = await store.contact(forAddresses: ["bcrt1qindex0"])
            XCTAssertEqual(holder, copy.given.keys.first, "\(copy.name): a payment shows who got the address, never Alice")
        }
    }

    func testAnAddressStaysTheContactsOnceItsListStartedToGoOut() async throws {
        let alice = try key(1)
        let store = try makeReservations()
        let wallet = try makeWallet([alice])
        let sending = expectation(description: "Sending")
        await wallet.holdNextPublish { sending.fulfill() }
        let lists = PaykitContactLists(sources: sources(store), file: PaykitContactListFile(url: file))
        await lists.afterReceive(wallet)
        await fulfillment(of: [sending], timeout: 5)

        await store.mergeBackup(["nativeSegwit": 0], legacyPublicAddresses: [])

        let holder = await store.contact(forAddresses: ["bcrt1qindex0"])
        XCTAssertEqual(holder, alice.publicKey)
        await wallet.releasePublish()
        await lists.passEnded()
    }

    func testABackedUpListIsReplacedBeforeItsNextTryOnlyOnceTheOtherPhoneGaveItsAddressToAnother() async throws {
        let (alice, bob) = try (key(1), key(2))
        let given = PaykitGivenAddress(addressType: "nativeSegwit", receiveIndex: 0, address: "bcrt1qindex0")
        let copies: [(name: String, given: [String: [PaykitGivenAddress]], secondTry: String)] = [
            ("Bob's", [bob.publicKey: [given]], "bcrt1qindex1"),
            ("this phone's own, joined by the other", [alice.publicKey: [given]], "bcrt1qindex0"),
        ]
        for copy in copies {
            try? FileManager.default.removeItem(at: file)
            let store = try makeReservations()
            let lists = PaykitContactLists(sources: sources(store), file: PaykitContactListFile(url: file))
            let wallet = try makeWallet([alice])
            await wallet.failNextPublishes([Offline()])
            await receive(lists, wallet)

            await store.mergeBackup(["nativeSegwit": 0], givenAddresses: copy.given, legacyPublicAddresses: [])
            source.update { $0.now += 60 }
            await receive(lists, wallet)

            let tries = await wallet.tries
            XCTAssertEqual(tries.map(\.address), ["bcrt1qindex0", copy.secondTry], copy.name)
        }
    }

    /// The app's own reservations, over a node that gives one address after the other.
    private func makeReservations() throws -> ReceiveAddressReservationStore {
        let nextIndex = OSAllocatedUnfairLock<UInt32>(initialState: 0)
        return try ReceiveAddressReservationStore(defaults: makeIsolatedDefaults(), operations: .init(
            resolve: { _, index in "bcrt1qindex\(index)" },
            reveal: { _, index, _ in nextIndex.withLock { $0 = max($0, index + 1) } },
            derive: { _, _ in
                let index = nextIndex.withLock { next in
                    defer { next += 1 }
                    return next
                }
                return .init(address: "bcrt1qindex\(index)", index: index)
            }
        ))
    }

    private func sources(_ store: ReceiveAddressReservationStore) -> PaykitContactLists.Sources {
        var sources = source.sources
        sources.newAddress = { try await store.newAddress(for: $0, isForList: true, isCurrent: $1) }
        sources.isTheirsAlone = { await store.isHeld($0, onlyBy: $1, isBackedUp: $2) }
        sources.startSending = { await store.startSending($0) }
        return sources
    }

    private func makeIsolatedDefaults() throws -> UserDefaults {
        let suite = "PaykitContactListsTests.\(UUID().uuidString)"
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        return try XCTUnwrap(UserDefaults(suiteName: suite))
    }

    func testAFailedSendIsTriedAgainWithTheSameListAfterAGrowingPause() async throws {
        let wallet = try makeWallet([key(1)])
        await wallet.failNextPublishes([Offline(), Offline()])
        let lists = makeLists()
        var tries: [Int] = []
        for step: UInt64 in [0, 59, 1, 119, 1, 3600] {
            source.update { $0.now += step }
            await receive(lists, wallet)
            await tries.append(wallet.tries.count)
        }

        XCTAssertEqual(tries, [1, 1, 2, 2, 3, 3])
        let published = await wallet.published
        XCTAssertEqual(published.map(\.address), ["bcrt1qlist1"])
        XCTAssertEqual(source.update { $0.addresses.count }, 1)
    }

    func testACallAnsweredShortCountsNoListAsSent() async throws {
        let wallet = try makeWallet([key(1), key(2)])
        await wallet.leaveAnAnswerOut()
        let lists = makeLists()
        await receive(lists, wallet)
        XCTAssertEqual(try PaykitContactListFile(url: file).load().lists.values.map(\.isSent), [false, false])

        source.update { $0.now += 60 }
        await receive(lists, wallet)

        XCTAssertEqual(try PaykitContactListFile(url: file).load().lists.values.map(\.isSent), [true, true])
    }

    /// Paykit counts the 30 days of a list from when it takes it.
    func testAListThatWaitedMoreThanADayGoesOutWithAFreshInvoice() async throws {
        let alice = try key(1)
        let wallet = try makeWallet([alice])
        await wallet.failNextPublishes([Offline(), Offline()])
        await receive(makeLists(), wallet)
        source.update { $0.now += 24 * 60 * 60 }
        await receive(makeLists(), wallet)
        source.update { $0.now += 1 }

        let lists = makeLists()
        await receive(lists, wallet)

        let tries = await wallet.tries
        XCTAssertEqual(tries.map(\.address), Array(repeating: "bcrt1qlist1", count: 3))
        XCTAssertEqual(tries.map(\.invoice), ["lnbcrt1", "lnbcrt1", "lnbcrt2"])
        XCTAssertEqual(source.update { $0.backups }, 1, "A backup holds the address already")
        XCTAssertNil(lists.contact(forPaymentHash: "hash1"), "Paykit never held it")
        XCTAssertEqual(lists.contact(forPaymentHash: "hash2"), alice.publicKey)
        source.update { $0.paid = ["hash2"] }
        await receive(lists, wallet)
        let published = await wallet.published
        XCTAssertEqual(published.map(\.address), ["bcrt1qlist1", "bcrt1qlist2"], "A payment to the fresh invoice counts")
    }

    /// Another phone could reserve an address whose sending had started while the invoice of the next contact is made.
    func testNoSendingStartsUntilTheListsOfTheCallHaveTheirFreshInvoices() async throws {
        let (alice, bob) = try (key(1), key(2))
        let wallet = try makeWallet([alice, bob])
        await wallet.failNextPublishes([Offline(), Offline()])
        await receive(makeLists(), wallet)
        source.update {
            $0.now += 24 * 60 * 60 + 1
            $0.sendingsStarted = 0
            $0.sendingsAtInvoices = []
            $0.duringInvoice = { [source] in source.update { $0.sendingsAtInvoices.append($0.sendingsStarted) } }
        }

        await receive(makeLists(), wallet)

        XCTAssertEqual(source.update { $0.sendingsAtInvoices }, [0, 0])
        XCTAssertEqual(source.update { $0.sendingsStarted }, 2)
        let published = await wallet.published
        XCTAssertEqual(Set(published.map(\.recipient)), [alice.bytes, bob.bytes])
    }

    func testNoOtherClaimComesBetweenTheAddressesOfOneCall() async throws {
        let (alice, bob) = try (key(1), key(2))
        let wallet = try makeWallet([alice, bob])
        source.update {
            // Without a backup of the addresses, another phone's claim counts.
            $0.failsBackup = true
            $0.takenAfterSendingStarts = ["bcrt1qlist1", "bcrt1qlist2"]
        }

        await receive(makeLists(), wallet)

        let published = await wallet.published
        XCTAssertEqual(Set(published.map(\.address)), ["bcrt1qlist1", "bcrt1qlist2"])
    }

    func testAnInvoiceSentBeforeStillNamesTheContactHoweverLongTheNextListCantBeSent() async throws {
        let alice = try key(1)
        let wallet = try makeWallet([alice])
        let lists = makeLists()
        await receive(lists, wallet)
        source.update { $0.paid = ["bcrt1qlist1"] }

        for _ in 0 ..< 29 * 24 {
            await wallet.failNextPublishes([Offline()])
            source.update { $0.now += 60 * 60 + 1 }
            await receive(lists, wallet)
        }

        let published = await wallet.published
        XCTAssertEqual(published.map(\.invoice), ["lnbcrt1"])
        XCTAssertEqual(lists.contact(forPaymentHash: "hash1"), alice.publicKey)
        XCTAssertEqual(lists.contact(forPaymentHash: "hash2"), alice.publicKey, "Paykit may hold it although the call failed")
    }

    /// It kept the list although the call failed. It takes a changed one only with another address, and this one unchanged.
    func testAListPaykitHoldsAlreadyGoesOutUnchangedHoweverLongItWaited() async throws {
        let wallet = try makeWallet([key(1)])
        await wallet.failNextPublishes([Offline(), WalletError.NotSent(failure: PaykitFakeFailure(code: "endpoint_reused"))])
        let lists = makeLists()
        await receive(lists, wallet)
        source.update { $0.now += 24 * 60 * 60 + 1 }

        await receive(lists, wallet)
        await receive(lists, wallet)

        let published = await wallet.published
        XCTAssertEqual(published.map(\.address), ["bcrt1qlist1"])
        XCTAssertEqual(published.map(\.invoice), ["lnbcrt1"])
        XCTAssertEqual(source.update { $0.addresses.count }, 1)
    }

    /// The contact can get it from Paykit at any time. An invoice more at each try would push its own out of the record.
    func testAPaymentToAListPaykitHoldsStillNamesTheContactHoweverOftenItWasTried() async throws {
        let alice = try key(1)
        let wallet = try makeWallet([alice])
        await wallet.failNextPublishes([Offline()])
        let lists = makeLists()
        await receive(lists, wallet)
        let first = await wallet.tries.first
        await wallet.hold(first?.endpoints)

        for _ in 0 ..< 101 {
            source.update { $0.now += 60 * 60 + 1 }
            await receive(lists, wallet)
        }

        XCTAssertEqual(lists.contact(forPaymentHash: "hash1"), alice.publicKey)
        let invoices = await Set(wallet.tries.map(\.invoice))
        XCTAssertEqual(invoices, ["lnbcrt1", "lnbcrt2"])
        await wallet.hold(nil)
        source.update { $0.now += 60 * 60 }
        await receive(lists, wallet)
        let published = await wallet.published
        XCTAssertEqual(published.map(\.invoice), ["lnbcrt1"])
    }

    func testAListWhoseFreshInvoicePaykitRefusesOnlyAfterARelaunchIsReplacedAndStillNamesTheContact() async throws {
        let alice = try key(1)
        let wallet = try makeWallet([alice])
        await wallet.failNextPublishes([Offline(), Offline()])
        await receive(makeLists(), wallet)
        source.update { $0.now += 24 * 60 * 60 + 1 }
        // The app ends before Paykit answers.
        await receive(makeLists(), wallet)
        let first = await wallet.tries.first
        await wallet.hold(first?.endpoints)

        let lists = makeLists()
        await receive(lists, wallet)
        source.update { $0.now += 60 }
        await receive(lists, wallet)

        let published = await wallet.published
        XCTAssertEqual(published.map(\.address), ["bcrt1qlist2"])
        XCTAssertEqual(published.map(\.invoice), ["lnbcrt3"])
        for hash in ["hash1", "hash2", "hash3"] {
            XCTAssertEqual(lists.contact(forPaymentHash: hash), alice.publicKey)
        }
    }

    func testAListThatWaitedGoesOutAsItIsWhenNoInvoiceCanBeMade() async throws {
        let withoutInvoice: [(inout FakeSources.State) -> Void] = [
            { $0.failsInvoices = true }, { $0.hasRouteHints = false }, { $0.rails.lightning = .unavailable },
        ]
        for (index, change) in withoutInvoice.enumerated() {
            try? FileManager.default.removeItem(at: file)
            source.update { $0 = FakeSources.State() }
            let wallet = try makeWallet([key(1)])
            await wallet.failNextPublishes([Offline()])
            await receive(makeLists(), wallet)
            source.update {
                $0.now += 24 * 60 * 60 + 1
                change(&$0)
            }

            await receive(makeLists(), wallet)

            let published = await wallet.published
            XCTAssertEqual(published.map(\.address), ["bcrt1qlist1"], "\(index)")
            XCTAssertEqual(published.map(\.invoice), ["lnbcrt1"], "\(index)")
        }
    }

    /// The record has the fresh invoice by then, so a list that waits for the saves would no longer match one Paykit kept.
    func testAListGoesOutWhenSavesOfManyBeginWhileItsFreshInvoiceIsMade() async throws {
        let wallet = try makeWallet([key(1)])
        await wallet.failNextPublishes([Offline()])
        let lists = makeLists()
        await receive(lists, wallet)
        source.update {
            $0.now += 24 * 60 * 60 + 1
            $0.duringInvoice = { _ = await lists.beginSavingMany() }
        }

        await receive(lists, wallet)

        let published = await wallet.published
        XCTAssertEqual(published.map(\.address), ["bcrt1qlist1"])
        XCTAssertEqual(published.map(\.invoice), ["lnbcrt2"])
    }

    func testAListPaykitRefusesAsReusedIsMadeAnew() async throws {
        let alice = try key(1)
        let wallet = try makeWallet([alice])
        await wallet.failNextPublishes([WalletError.NotSent(failure: PaykitFakeFailure(code: "endpoint_reused"))])
        let lists = makeLists()
        await receive(lists, wallet)
        source.update { $0.now += 60 }

        await receive(lists, wallet)

        let published = await wallet.published
        XCTAssertEqual(published.map(\.address), ["bcrt1qlist2"])
        XCTAssertEqual(published.map(\.invoice), ["lnbcrt2"])
    }

    func testAContactStillKeptKeepsTheirListAfterARefusedOneAndASignOutTakesItBack() async throws {
        let alice = try key(1)
        let wallet = try makeWallet([alice])
        let lists = makeLists()
        await receive(lists, wallet)
        await wallet.set(waiting: [ListWaitingForEndpoints(recipient: alice.bytes, reason: .used)])
        await wallet.failNextPublishes([WalletError.NotSent(failure: PaykitFakeFailure(code: "endpoint_reused"))])
        await receive(lists, wallet)

        // The read of the contacts doesn't name them, and Paykit keeps them.
        await wallet.set(contacts: [])
        await wallet.set(standing: .kept, of: alice.bytes)
        source.update { $0.now += PaykitContactLists.contactsReadPauseSecs + 60 }
        await receive(lists, wallet)

        var withdrawn = await wallet.withdrawn
        XCTAssertEqual(withdrawn, [], "The list they have stays")

        await lists.withdrawAll(wallet)

        withdrawn = await wallet.withdrawn
        XCTAssertEqual(withdrawn, [alice.bytes])
    }

    // MARK: - What Paykit asks for

    func testAListPaykitSaysIsWaitingIsReplacedOnce() async throws {
        let (alice, bob) = try (key(1), key(2))
        let wallet = try makeWallet([alice, bob])
        let lists = makeLists()
        await receive(lists, wallet)

        let reasons: [ListWaitReason] = [.used, .expiring, .requested, .other]
        for reason in reasons {
            await wallet.set(waiting: [ListWaitingForEndpoints(recipient: bob.bytes, reason: reason)])
            await receive(lists, wallet)
            await receive(lists, wallet)
        }

        let published = await wallet.published
        XCTAssertEqual(published.map(\.recipient), [alice.bytes] + Array(repeating: bob.bytes, count: 1 + reasons.count))
        XCTAssertEqual(published.map(\.address), (1 ... 6).map { "bcrt1qlist\($0)" })
        XCTAssertEqual(published.map(\.invoice), (1 ... 6).map { "lnbcrt\($0)" })
    }

    func testAListStillToBeSentIsNotReplacedAgainForWhatPaykitSaysOfTheOneBefore() async throws {
        let alice = try key(1)
        let wallet = try makeWallet([alice])
        let lists = makeLists()
        await receive(lists, wallet)
        await wallet.set(waiting: [ListWaitingForEndpoints(recipient: alice.bytes, reason: .used)])
        await wallet.failNextPublishes([Offline()])

        await receive(lists, wallet)
        await receive(lists, wallet)

        XCTAssertEqual(source.update { $0.addresses.count }, 2)
    }

    func testAListThatDidNotArriveIsReplacedOnceADay() async throws {
        let alice = try key(1)
        let wallet = try makeWallet([alice])
        let lists = makeLists()
        await receive(lists, wallet)
        await wallet.set(waiting: [ListWaitingForEndpoints(recipient: alice.bytes, reason: .notDelivered)])

        source.update { $0.now += 24 * 60 * 60 - 1 }
        await receive(lists, wallet)
        XCTAssertEqual(source.update { $0.addresses.count }, 1)

        source.update { $0.now += 1 }
        await receive(lists, wallet)
        XCTAssertEqual(source.update { $0.addresses.count }, 2)
    }

    // MARK: - When

    func testNothingIsGivenOutBeforeTheNodeSynced() async throws {
        source.update { $0.isReady = false }
        let wallet = try makeWallet([key(1)])
        let lists = makeLists()
        await receive(lists, wallet)
        XCTAssertEqual(source.update { $0.addresses }, [])

        source.update { $0.isReady = true }
        lists.nodeSynced(true)
        try await waitForPublished(1, by: wallet)
    }

    func testAPaymentToAListGivesANewOneAtOnceAndAnotherPaymentDoesNot() async throws {
        let wallet = try makeWallet([key(1)])
        let lists = makeLists()
        await receive(lists, wallet)

        source.update { $0.paid = ["another"] }
        await lists.paymentsChanged()
        await lists.passEnded()
        XCTAssertEqual(source.update { $0.addresses.count }, 1)

        source.update { $0.paid = ["another", "hash1"] }
        await lists.paymentsChanged()
        await lists.passEnded()
        let published = await wallet.published
        XCTAssertEqual(published.map(\.address), ["bcrt1qlist1", "bcrt1qlist2"])
    }

    func testAListWhosePaymentsCantBeReadIsNotSentUntilTheyCan() async throws {
        let unread: [(name: String, isRail: Bool, fail: (inout FakeSources.State) -> Void)] = [
            ("the addresses", false, { $0.failsUsedAddresses = true }),
            ("the node's payments", false, { $0.unreadHashes = [false] }),
            ("Spark's payments", true, { $0.unreadHashes = [true] }),
        ]
        for (name, isRail, fail) in unread {
            for isPaid in [true, false] {
                try? FileManager.default.removeItem(at: file)
                source.update {
                    $0 = FakeSources.State()
                    $0.isRail = isRail
                }
                let wallet = try makeWallet([key(1)])
                await wallet.failNextPublishes([Offline()])
                let lists = makeLists()
                await receive(lists, wallet)

                source.update {
                    $0.now += 60
                    fail(&$0)
                }
                await receive(lists, wallet)
                var tries = await wallet.tries
                XCTAssertEqual(tries.count, 1, name)

                source.update {
                    $0.failsUsedAddresses = false
                    $0.unreadHashes = []
                    $0.paid = isPaid ? ["bcrt1qlist1", "hash1"] : []
                }
                await receive(lists, wallet)
                tries = await wallet.tries
                XCTAssertEqual(tries.map(\.address), ["bcrt1qlist1", isPaid ? "bcrt1qlist2" : "bcrt1qlist1"], name)
            }
        }
    }

    func testAnUnreadPaymentKeepsNoNewListBack() async throws {
        let wallet = try makeWallet([key(1), key(2)])
        await wallet.failNextPublishes([Offline(), Offline()])
        let lists = makeLists()
        await receive(lists, wallet)

        // The second contact's list is replaced for another reason; Spark's payments don't matter to the node's invoices.
        source.update {
            $0.now += 60
            $0.failsUsedAddresses = true
            $0.unreadHashes = [true]
            $0.unwatched = ["bcrt1qlist2"]
        }
        await receive(lists, wallet)

        let published = await wallet.published
        XCTAssertEqual(published.map(\.address), ["bcrt1qlist3"])
        XCTAssertFalse(source.update { $0.asked }.contains("bcrt1qlist2"), "The server isn't asked about a list that is replaced anyway")
    }

    func testAPaymentTheActivitiesMissIsFoundOnceTheAppStartsAgain() async throws {
        let wallet = try makeWallet([key(1)])
        let lists = makeLists()
        await receive(lists, wallet)
        await receive(lists, wallet)
        await lists.walletClosed()
        source.update { $0.funded = ["bcrt1qlist1"] }

        await receive(makeLists(), wallet)

        let published = await wallet.published
        XCTAssertEqual(published.map(\.address), ["bcrt1qlist1", "bcrt1qlist2"])
    }

    func testTheServerIsAskedAboutAnUnpaidAddressOnceADayAndNotAtEverySync() async throws {
        let wallet = try makeWallet([key(1), key(2)])
        let lists = makeLists()
        await receive(lists, wallet)
        for _ in 0 ..< 5 {
            await lists.paymentsChanged()
            await receive(lists, wallet)
            // As whenever the app goes to the background.
            await lists.walletClosed()
        }
        await receive(lists, wallet)
        XCTAssertEqual(source.update { $0.asked }.sorted(), ["bcrt1qlist1", "bcrt1qlist2"])

        source.update {
            $0.asked = []
            $0.now += PaykitContactLists.balanceMaxAgeSecs
            $0.funded = ["bcrt1qlist2"]
        }
        await lists.paymentsChanged()
        await lists.passEnded()

        XCTAssertEqual(source.update { Set($0.asked) }, ["bcrt1qlist1", "bcrt1qlist2"])
        let published = await wallet.published
        XCTAssertEqual(published.map(\.address), ["bcrt1qlist1", "bcrt1qlist2", "bcrt1qlist3"])

        source.update {
            $0.asked = []
            $0.now -= PaykitContactLists.balanceMaxAgeSecs
        }
        await lists.paymentsChanged()
        XCTAssertTrue(source.update { $0.asked }.contains("bcrt1qlist1"), "A clock set back doesn't put the next request off")
    }

    /// The node says "no money" when the server doesn't answer, after a wait that holds up its other calls.
    func testNoAddressIsAskedAboutWhileTheNodeDoesNotSyncAndEachOnceItDoesAgain() async throws {
        let wallet = try makeWallet([key(1), key(2)])
        let lists = makeLists()
        await receive(lists, wallet)
        for lastSync in [{ $0 - PaykitContactLists.syncMaxAgeSecs - 1 }, { _ in nil }] as [@Sendable (UInt64) -> UInt64?] {
            source.update { $0.lastSync = lastSync }
            await receive(lists, wallet)
            await lists.paymentsChanged()
        }
        XCTAssertEqual(source.update { $0.asked }, [])
        source.update { $0.lastSync = { $0 } }

        await receive(lists, wallet)

        XCTAssertEqual(source.update { $0.asked }.sorted(), ["bcrt1qlist1", "bcrt1qlist2"])
    }

    func testAnAddressAskedAboutWhenTheServerJustWentAwayIsAskedAboutAgainOnceItAnswers() async throws {
        let wallet = try makeWallet([key(1), key(2)])
        let lists = makeLists()
        await receive(lists, wallet)
        source.update { [source] in
            let syncedAt = $0.now
            $0.lastSync = { _ in syncedAt }
            $0.now += PaykitContactLists.syncMaxAgeSecs - 5
            $0.duringAsk = { source.update { $0.now += 10 } }
        }
        await receive(lists, wallet)
        XCTAssertEqual(source.update { $0.asked }.count, 1)
        source.update {
            $0.asked = []
            $0.lastSync = { $0 }
            $0.funded = ["bcrt1qlist1", "bcrt1qlist2"]
        }

        await receive(lists, wallet)

        XCTAssertEqual(source.update { $0.asked }.sorted(), ["bcrt1qlist1", "bcrt1qlist2"])
        let published = await wallet.published
        XCTAssertEqual(published.map(\.address), ["bcrt1qlist1", "bcrt1qlist2", "bcrt1qlist3", "bcrt1qlist4"])
    }

    func testASyncFromBeforeTheClockWasSetBackDoesNotCount() async throws {
        let wallet = try makeWallet([key(1)])
        let lists = makeLists()
        await receive(lists, wallet)
        source.update { $0.lastSync = { $0 + 1 } }
        await receive(lists, wallet)
        source.update {
            $0.lastSync = { $0 }
            $0.funded = ["bcrt1qlist1"]
        }

        await receive(lists, wallet)

        let published = await wallet.published
        XCTAssertEqual(published.map(\.address), ["bcrt1qlist1", "bcrt1qlist2"])
    }

    func testAnAddressTheServerCouldNotBeAskedAboutIsAskedAboutAtTheNextSync() async throws {
        let wallet = try makeWallet([key(1)])
        let lists = makeLists()
        await receive(lists, wallet)
        source.update {
            $0.funded = ["bcrt1qlist1"]
            $0.failsAsk = true
        }
        await receive(lists, wallet)
        source.update { $0.failsAsk = false }

        await receive(lists, wallet)

        let published = await wallet.published
        XCTAssertEqual(published.map(\.address), ["bcrt1qlist1", "bcrt1qlist2"])
    }

    func testAnUnsentListDoesNotGoOutWhileTheServerIsStillAskedAboutItsAddress() async throws {
        let wallet = try makeWallet([key(1)])
        await wallet.failNextPublishes([Offline()])
        let lists = makeLists()
        await receive(lists, wallet)
        source.update {
            $0.now += 60
            $0.funded = ["bcrt1qlist1"]
            $0.duringAsk = {
                await lists.afterReceive(wallet)
                await lists.passEnded()
            }
        }

        await lists.paymentsChanged()
        await lists.passEnded()

        let published = await wallet.published
        XCTAssertEqual(published.map(\.address), ["bcrt1qlist2"])
    }

    func testAPaymentTheServerShowedOnceCountsAlsoAfterItWasSpent() async throws {
        let wallet = try makeWallet([key(1)])
        let lists = makeLists()
        await receive(lists, wallet)
        source.update {
            $0.funded = ["bcrt1qlist1"]
            $0.isReady = false
        }
        await lists.paymentsChanged()
        await lists.passEnded()
        source.update {
            $0.funded = []
            $0.isReady = true
        }

        await receive(lists, wallet)

        let published = await wallet.published
        XCTAssertEqual(published.map(\.address), ["bcrt1qlist1", "bcrt1qlist2"])
    }

    func testAnAnswerForAClosedWalletSaysNothingAboutTheNextOne() async throws {
        let contacts = try [key(1), key(2)]
        let (wallet, next) = try (makeWallet(contacts), makeWallet(contacts))
        let lists = makeLists()
        await receive(lists, wallet)
        source.update { [source] in
            $0.duringAsk = {
                source.update { $0.isReady = false }
                await lists.walletClosed()
                await lists.afterReceive(next)
            }
        }

        await lists.paymentsChanged()
        XCTAssertEqual(source.update { $0.asked.count }, 1, "No more is asked for the closed wallet")

        source.update {
            $0.asked = []
            $0.isReady = true
        }
        await receive(lists, next)
        XCTAssertEqual(source.update { $0.asked }.sorted(), ["bcrt1qlist1", "bcrt1qlist2"], "The next one asks about each itself")
    }

    func testPaymentsReadForAClosedWalletAskNothingAboutTheNextOnesLists() async throws {
        let contacts = try [key(1), key(2)]
        let (wallet, next) = try (makeWallet(contacts), makeWallet(contacts))
        let lists = makeLists()
        await receive(lists, wallet)
        source.update { [source] in
            $0.asked = []
            $0.duringUsedAddresses = {
                source.update { $0.isReady = false }
                await lists.walletClosed()
                await lists.afterReceive(next)
            }
        }

        await lists.paymentsChanged()

        XCTAssertEqual(source.update { $0.asked }, [])
    }

    func testAnAddressOnlyTheServerKnowsAsPaidStaysDueUntilItsListIsReplaced() async throws {
        let wallet = try makeWallet([key(1)])
        let lists = makeLists()
        await receive(lists, wallet)
        source.update {
            $0.funded = ["bcrt1qlist1"]
            $0.failsInvoices = true
        }
        for _ in 0 ..< 3 {
            await receive(lists, wallet)
        }
        source.update { $0.failsInvoices = false }

        await receive(lists, wallet)

        let published = await wallet.published
        XCTAssertEqual(published.map(\.address), ["bcrt1qlist1", "bcrt1qlist2"])
    }

    func testAClosedWalletAsksTheServerAboutNoMoreAddresses() async throws {
        let wallet = try makeWallet([key(1), key(2), key(3)])
        let lists = makeLists()
        await receive(lists, wallet)
        source.update { $0.duringAsk = { await lists.walletClosed() } }

        await receive(lists, wallet)

        XCTAssertEqual(source.update { $0.asked.count }, 1)
    }

    func testAWalletThatClosesWhileTheLastSyncIsReadAsksTheServerNothing() async throws {
        let wallet = try makeWallet([key(1), key(2)])
        let lists = makeLists()
        await receive(lists, wallet)
        source.update { $0.duringLastSync = { await lists.walletClosed() } }

        await receive(lists, wallet)

        XCTAssertEqual(source.update { $0.asked }, [])
    }

    private func waitForPublished(_ count: Int, by wallet: FakeWallet) async throws {
        for _ in 0 ..< 500 {
            if await wallet.published.count >= count {
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Not published")
    }

    // MARK: - Contacts

    func testABlockedContactWaitsUntilTheyAreUnblocked() async throws {
        let alice = try key(1)
        let wallet = try makeWallet([alice])
        await wallet.set(contacts: [alice.bytes], denied: [alice.bytes])
        let lists = makeLists()
        await receive(lists, wallet)
        XCTAssertEqual(source.update { $0.addresses }, [])

        await wallet.set(contacts: [alice.bytes])
        source.update { $0.now += PaykitContactLists.contactsReadPauseSecs }
        await receive(lists, wallet)
        let published = await wallet.published
        XCTAssertEqual(published.map(\.recipient), [alice.bytes])
    }

    func testAPassWithNothingToDoAsksTheServerForNothing() async throws {
        let (alice, bob) = try (key(1), key(2))
        let wallet = try makeWallet([alice])
        let lists = makeLists()
        let contacts = PaykitWalletContacts(wallet: { wallet }, subscriptionEnds: { _ in [] }, denyListChanged: {}, lists: lists)
        await receive(lists, wallet)
        for _ in 0 ..< 3 {
            source.update { $0.now += 60 }
            await receive(lists, wallet)
        }
        var reads = await wallet.allowListReads
        XCTAssertEqual(reads, 1, "The contacts are read at the first pass only")

        // Saved by another app of the identity, then listed here by the contacts screen.
        await wallet.set(contacts: [alice.bytes, bob.bytes])
        _ = try await contacts.contacts()
        await receive(lists, wallet)
        reads = await wallet.allowListReads
        XCTAssertEqual(reads, 2, "The screen's read is the pass's too")
        let published = await wallet.published
        XCTAssertEqual(published.map(\.recipient), [alice.bytes, bob.bytes])

        source.update { $0.now += PaykitContactLists.contactsReadPauseSecs - 1 }
        await receive(lists, wallet)
        reads = await wallet.allowListReads
        XCTAssertEqual(reads, 2)
        source.update { $0.now += 1 }
        await receive(lists, wallet)
        reads = await wallet.allowListReads
        XCTAssertEqual(reads, 3)
    }

    func testWhetherAContactIsSavedTakesAReadOnlyAfterAChangeHere() async throws {
        let (alice, bob) = try (key(1), key(2))
        let wallet = try makeWallet([alice])
        let lists = makeLists()
        await receive(lists, wallet)

        var isContact = try await lists.isContact(bob.publicKey, in: wallet)
        XCTAssertFalse(isContact)
        var reads = await wallet.allowListReads
        XCTAssertEqual(reads, 1, "The pass read them")

        await wallet.set(contacts: [alice.bytes, bob.bytes])
        await lists.contactSaved(bob.publicKey, in: wallet)
        isContact = try await lists.isContact(bob.publicKey, in: wallet)
        XCTAssertTrue(isContact)
        reads = await wallet.allowListReads
        XCTAssertEqual(reads, 2)
    }

    func testTheWalletIsNotAskedForAContactNobodyWaitsForAnyMore() async throws {
        let alice = try key(1)
        let wallet = try makeWallet([alice])
        let lists = makeLists()
        let lookup = Task {
            // As when the wallet opened only after that.
            while !Task.isCancelled {
                await Task.yield()
            }
            return try await lists.isContact(alice.publicKey, in: wallet)
        }
        lookup.cancel()

        do {
            let isContact = try await lookup.value
            XCTFail("Nobody waits for it: \(isContact)")
        } catch is CancellationError {}

        let reads = await wallet.allowListReads
        XCTAssertEqual(reads, 0)
    }

    func testAReadFromBeforeAContactWasSavedDoesNotHideThem() async throws {
        let (alice, bob) = try (key(1), key(2))
        let wallet = try makeWallet([alice])
        let lists = makeLists()
        await receive(lists, wallet)
        let changes = await lists.contactChanges
        let entries = try await PaykitWalletContacts.contacts(in: wallet.allowList())

        try await wallet.keepPeer(peer: bob.bytes)
        await lists.contactSaved(bob.publicKey, in: wallet)
        await lists.contactsRead(entries, of: wallet, asOf: changes)
        await lists.passEnded()
        await receive(lists, wallet)

        let published = await wallet.published
        XCTAssertEqual(published.map(\.recipient), [alice.bytes, bob.bytes])
    }

    func testASavedContactGetsAListAtOnce() async throws {
        let alice = try key(1)
        let wallet = try makeWallet([])
        let lists = makeLists()
        await receive(lists, wallet)

        try await PaykitWalletContacts(wallet: { wallet }, denyListChanged: {}, lists: lists).saveContact(publicKey: alice.publicKey)
        await lists.passEnded()

        let published = await wallet.published
        XCTAssertEqual(published.map(\.recipient), [alice.bytes])
    }

    func testASavedContactsListIsMadeBesideTheSaveAndGoesOutOnceThatEnded() async throws {
        let alice = try key(1)
        let wallet = try makeWallet([])
        let lists = makeLists()
        let contacts = PaykitWalletContacts(wallet: { wallet }, denyListChanged: {}, lists: lists)
        await receive(lists, wallet)
        await wallet.duringNextKeep { [source] in
            await lists.passEnded()
            let tries = await wallet.tries
            XCTAssertEqual(source.update { $0.addresses }, ["bcrt1qlist1"])
            XCTAssertEqual(source.update { $0.backups }, 1)
            XCTAssertEqual(tries, [], "Not a contact yet")
        }

        try await contacts.saveContact(publicKey: alice.publicKey)
        await lists.passEnded()
        await receive(lists, wallet)

        let published = await wallet.published
        XCTAssertEqual(published.map(\.recipient), [alice.bytes])
        XCTAssertEqual(published.map(\.address), ["bcrt1qlist1"])
        XCTAssertEqual(source.update { $0.backups }, 1)
    }

    func testNothingElseIsDoneBetweenMakingASavedContactsListAndTheEndOfTheSave() async throws {
        let (alice, bob) = try (key(1), key(2))
        let wallet = try makeWallet([alice])
        let lists = makeLists()
        let contacts = PaykitWalletContacts(wallet: { wallet }, denyListChanged: {}, lists: lists)
        await receive(lists, wallet)
        let readsDuringTheSave = OSAllocatedUnfairLock(initialState: 0)
        await wallet.duringNextKeep { [source] in
            await lists.passEnded()
            XCTAssertEqual(source.update { $0.addresses }, ["bcrt1qlist1", "bcrt1qlist2"])
            let reads = await wallet.waitingListReads
            readsDuringTheSave.withLock { $0 = reads }
        }

        try await contacts.saveContact(publicKey: bob.publicKey)
        await lists.passEnded()

        XCTAssertEqual(readsDuringTheSave.withLock { $0 }, 1, "Only that of the first pass, as his list would wait for the rest of this one")
        let (reads, published) = await (wallet.waitingListReads, wallet.published)
        XCTAssertGreaterThan(reads, 1, "The pass after the save does the rest")
        XCTAssertEqual(published.map(\.recipient), [alice.bytes, bob.bytes])
    }

    func testASavedContactsListGoesOutBeforeTheContactsAreReadAgain() async throws {
        let alice = try key(1)
        let wallet = try makeWallet([])
        let lists = makeLists()
        await receive(lists, wallet)
        let sending = expectation(description: "Sending")
        await wallet.holdNextPublish { sending.fulfill() }

        try await wallet.keepPeer(peer: alice.bytes)
        await lists.contactSaved(alice.publicKey, in: wallet)
        await fulfillment(of: [sending], timeout: 5)

        let reads = await wallet.allowListReads
        XCTAssertEqual(reads, 1, "Only that of the first pass")
        await wallet.releasePublish()
        await lists.passEnded()
        let published = await wallet.published
        XCTAssertEqual(published.map(\.recipient), [alice.bytes])
    }

    func testASaveThatFailsSendsNothingAndLeavesItsListForTheNext() async throws {
        let alice = try key(1)
        let wallet = try makeWallet([])
        let lists = makeLists()
        let contacts = PaykitWalletContacts(wallet: { wallet }, denyListChanged: {}, lists: lists)
        await receive(lists, wallet)
        await wallet.duringNextKeep {
            await lists.passEnded()
            throw Offline()
        }

        do {
            try await contacts.saveContact(publicKey: alice.publicKey)
            XCTFail("The save must fail")
        } catch is Offline {}
        await receive(lists, wallet)
        let (tries, withdrawn) = await (wallet.tries, wallet.withdrawn)
        XCTAssertEqual(tries, [])
        XCTAssertEqual(withdrawn, [], "They got none to take back")

        try await contacts.saveContact(publicKey: alice.publicKey)
        await lists.passEnded()

        let published = await wallet.published
        XCTAssertEqual(published.map(\.address), ["bcrt1qlist1"])
        XCTAssertEqual(source.update { $0.addresses.count }, 1)
    }

    func testASaveThatFailsWhileItsListIsMadeUsesNoAddress() async throws {
        let alice = try key(1)
        let wallet = try makeWallet([])
        let lists = makeLists()
        await receive(lists, wallet)
        source.update {
            $0.duringInvoice = { [source] in
                source.update { $0.duringInvoice = nil }
                await lists.contactNotSaved(alice.publicKey)
            }
        }

        await lists.contactSaving(alice.publicKey, in: wallet)
        await lists.passEnded()

        XCTAssertEqual(source.update { $0.invoices }, 1)
        XCTAssertEqual(source.update { $0.addresses }, [])
        XCTAssertEqual(try PaykitContactListFile(url: file).load().lists, [:])
    }

    func testASaveThatFailsLeavesAWithdrawalStillOwedToBeTriedAgain() async throws {
        let alice = try key(1)
        let wallet = try makeWallet([alice])
        let lists = makeLists()
        let contacts = PaykitWalletContacts(wallet: { wallet }, subscriptionEnds: { _ in [] }, denyListChanged: {}, lists: lists)
        await receive(lists, wallet)
        await wallet.failNextWithdrawals([Offline(), Offline()])
        try await contacts.removeContact(publicKey: alice.publicKey)
        await receive(lists, wallet)
        // The next try is due while she is being saved.
        source.update { $0.now += 60 }
        let withdrawnDuringTheSave = OSAllocatedUnfairLock(initialState: 0)
        await wallet.duringNextKeep {
            await lists.passEnded()
            let withdrawn = await wallet.withdrawn.count
            withdrawnDuringTheSave.withLock { $0 = withdrawn }
            throw Offline()
        }

        do {
            try await contacts.saveContact(publicKey: alice.publicKey)
            XCTFail("The save must fail")
        } catch is Offline {}
        await receive(lists, wallet)

        XCTAssertEqual(source.update { $0.addresses.count }, 2, "Her next list is made beside the save")
        XCTAssertEqual(withdrawnDuringTheSave.withLock { $0 }, 2, "Both tries from before it")
        let withdrawn = await wallet.withdrawn.count
        XCTAssertEqual(withdrawn, 3, "She still holds the list sent before")

        try await contacts.saveContact(publicKey: alice.publicKey)
        await lists.passEnded()
        let published = await wallet.published
        XCTAssertEqual(published.map(\.address), ["bcrt1qlist1", "bcrt1qlist2"])
    }

    func testAContactWhoseSaveLostOnlyItsAnswerGetsAList() async throws {
        let alice = try key(1)
        let saves: [(name: String, run: @Sendable (PaykitWalletContacts) async throws -> Void)] = [
            ("by the user", { try await $0.saveContact(publicKey: alice.publicKey) }),
            ("by the app", {
                _ = try await $0.saveContactUnlessBlocked(publicKey: alice.publicKey, isDeleted: { false }, isStillCurrent: { true })
            }),
        ]
        for save in saves {
            try? FileManager.default.removeItem(at: file)
            let wallet = try makeWallet([])
            let lists = makeLists()
            await receive(lists, wallet)
            await wallet.duringNextKeep {
                await wallet.set(contacts: [alice.bytes])
                throw Offline()
            }

            do {
                try await save.run(PaykitWalletContacts(wallet: { wallet }, denyListChanged: {}, lists: lists))
                XCTFail("The save must fail")
            } catch is Offline {}
            await lists.passEnded()

            let published = await wallet.published
            XCTAssertEqual(published.map(\.recipient), [alice.bytes], save.name)
            let isContact = try await lists.isContact(alice.publicKey, in: wallet)
            XCTAssertTrue(isContact, save.name)
        }
    }

    func testAContactRemovedOrBlockedRightAfterTheirSaveGetsNoList() async throws {
        let alice = try key(1)
        let endings: [@Sendable (PaykitWalletContacts) async throws -> Void] = [
            { try await $0.removeContact(publicKey: alice.publicKey) },
            { try await $0.blockContact(publicKey: alice.publicKey, evenIfSaved: { true }, isStillCurrent: { true }) },
        ]
        for end in endings {
            let wallet = try makeWallet([])
            let lists = makeLists()
            let contacts = PaykitWalletContacts(wallet: { wallet }, subscriptionEnds: { _ in [] }, denyListChanged: {}, lists: lists)
            await receive(lists, wallet)
            let (answer, release) = AsyncStream<Void>.makeStream()
            source.update { $0.duringBackup = { for await _ in answer {} } }

            try await contacts.saveContact(publicKey: alice.publicKey)
            try await end(contacts)
            release.finish()
            await lists.passEnded()
            await receive(lists, wallet)

            let (tries, withdrawn) = await (wallet.tries, wallet.withdrawn)
            XCTAssertEqual(tries, [])
            XCTAssertEqual(withdrawn, [alice.bytes])
            XCTAssertEqual(try PaykitContactListFile(url: file).load().lists, [:])
        }
    }

    func testContactsSavedOneAfterTheOtherEachGetTheirOwnList() async throws {
        let (alice, bob) = try (key(1), key(2))
        let wallet = try makeWallet([])
        let lists = makeLists()
        let contacts = PaykitWalletContacts(wallet: { wallet }, denyListChanged: {}, lists: lists)
        await receive(lists, wallet)
        let (answer, release) = AsyncStream<Void>.makeStream()
        source.update { $0.duringBackup = { for await _ in answer {} } }

        try await contacts.saveContact(publicKey: alice.publicKey)
        try await contacts.saveContact(publicKey: bob.publicKey)
        release.finish()
        await lists.passEnded()
        await receive(lists, wallet)

        let published = await wallet.published
        // One pass can send both, in the order of their keys.
        XCTAssertEqual(published.count, 2)
        XCTAssertEqual(Set(published.map(\.recipient)), [alice.bytes, bob.bytes])
        XCTAssertEqual(Set(published.map(\.address)), ["bcrt1qlist1", "bcrt1qlist2"])
    }

    func testAContactAddedWhileTheOthersGetNewListsGoesAfterTheCallUnderWay() async throws {
        let (alice, bob, carol) = try (key(1), key(2), key(3))
        let wallet = try makeWallet([alice, bob])
        let lists = makeLists()
        let contacts = PaykitWalletContacts(wallet: { wallet }, denyListChanged: {}, lists: lists)
        await receive(lists, wallet)
        let first = await wallet.published.map(\.recipient)

        source.update { $0.rails.openChannels = [] }
        let isSending = expectation(description: "the first of them is sent")
        await wallet.holdNextPublish { isSending.fulfill() }
        await lists.afterReceive(wallet)
        await fulfillment(of: [isSending], timeout: 5)
        source.update { $0.rails.openChannels = [7] }
        try await contacts.saveContact(publicKey: carol.publicKey)
        await wallet.releasePublish()
        await lists.passEnded()

        let published = await wallet.published
        XCTAssertEqual(published.dropFirst(2).map(\.recipient), [first[0], first[1], carol.bytes])
    }

    func testASavedContactsListGoesOutWithoutABackupServer() async throws {
        let alice = try key(1)
        let wallet = try makeWallet([])
        let lists = makeLists()
        await receive(lists, wallet)
        source.update { $0.failsBackup = true }

        try await PaykitWalletContacts(wallet: { wallet }, denyListChanged: {}, lists: lists).saveContact(publicKey: alice.publicKey)
        await lists.passEnded()

        let published = await wallet.published
        XCTAssertEqual(published.map(\.recipient), [alice.bytes])
        XCTAssertEqual(try PaykitContactListFile(url: file).load().lists[alice.publicKey]?.isBackedUp, false)
    }

    func testASaveThatEndsAfterItsWalletClosedGivesNothingOutInTheNextOne() async throws {
        let alice = try key(1)
        let wallet = try makeWallet([])
        let next = try FakeWallet(identity: key(98).bytes, contacts: [])
        let lists = makeLists()
        await receive(lists, wallet)
        await wallet.duringNextKeep { [self] in
            await lists.walletClosed()
            await lists.passEnded()
            await receive(lists, next)
        }

        try await PaykitWalletContacts(wallet: { wallet }, denyListChanged: {}, lists: lists).saveContact(publicKey: alice.publicKey)
        await lists.passEnded()

        let (tries, nextTries) = await (wallet.tries, next.tries)
        XCTAssertEqual(tries, [])
        XCTAssertEqual(nextTries, [])
    }

    func testAContactWhoseRemovalLostOnlyItsAnswerGetsNoNewList() async throws {
        let alice = try key(1)
        let wallet = try makeWallet([alice])
        let lists = makeLists()
        await receive(lists, wallet)
        await wallet.afterNextRemoval { throw Offline() }

        let contacts = PaykitWalletContacts(wallet: { wallet }, subscriptionEnds: { _ in [] }, denyListChanged: {}, lists: lists)
        do {
            try await contacts.removeContact(publicKey: alice.publicKey)
            XCTFail("The removal must fail")
        } catch is Offline {}
        await lists.passEnded()

        let tries = await wallet.tries
        XCTAssertEqual(tries.count, 1, "Only the list from before")
    }

    func testAContactWhoseRemovalNeverBeganGetsTheirListBackAtOnce() async throws {
        let alice = try key(1)
        let wallet = try makeWallet([alice])
        let lists = makeLists()
        await receive(lists, wallet)
        await wallet.failNextReads([WalletError.OutcomeUnknown(failure: PaykitFakeFailure(code: "transport_no_answer"))])

        let contacts = PaykitWalletContacts(wallet: { wallet }, subscriptionEnds: { _ in [] }, denyListChanged: {}, lists: lists)
        do {
            try await contacts.removeContact(publicKey: alice.publicKey)
            XCTFail("The removal must fail")
        } catch is WalletError {}
        await lists.passEnded()

        let recipients = await wallet.tries.map(\.recipient)
        XCTAssertEqual(recipients, [alice.bytes, alice.bytes], "The one from before was taken back")
    }

    /// Paykit sends the removal it kept right before a new list, which would then let them write to this identity again.
    func testAContactWhoseRemovalMayStillArriveGetsNoListUntilAReadFindsThemKept() async throws {
        let (alice, bob) = try (key(1), key(2))
        let kept = WalletError.OutcomeUnknown(failure: PaykitFakeFailure(code: "transport_no_answer", keptBatch: Data([1])))
        let failures: [(name: String, errors: [WalletError])] = [
            ("kept", [kept]),
            ("no answer", [.OutcomeUnknown(failure: PaykitFakeFailure(code: "transport_no_answer"))]),
            ("kept by a stopped wallet", [.Recovery(failure: PaykitFakeFailure(code: "recovery_required", keptBatch: Data([1])))]),
            ("kept, the next try not sent for it", [kept, .NotSent(failure: PaykitFakeFailure(code: "transport_no_answer"))]),
        ]
        for (failure, errors) in failures {
            for (end, stays) in [("it arrived", false), ("it failed, or another phone saved them again", true)] {
                let name = "\(failure), \(end)"
                try? FileManager.default.removeItem(at: file)
                let wallet = try makeWallet([alice, bob])
                let lists = makeLists()
                let contacts = PaykitWalletContacts(wallet: { wallet }, subscriptionEnds: { _ in [] }, denyListChanged: {}, lists: lists)
                await receive(lists, wallet)

                await wallet.failNextRemovals(errors)
                for _ in errors {
                    do {
                        try await contacts.removeContact(publicKey: alice.publicKey)
                        XCTFail("\(name): the removal must fail")
                    } catch is WalletError {}
                    await lists.passEnded()
                }
                // The server has them until the removal arrives.
                _ = try await contacts.contacts()
                await lists.railsChanged()
                await lists.passEnded()
                var recipients = await wallet.tries.map(\.recipient)
                XCTAssertEqual(Set(recipients), [alice.bytes, bob.bytes], name)
                XCTAssertEqual(recipients.count, 2, "\(name): only the lists from before")

                if !stays {
                    await wallet.set(contacts: [bob.bytes])
                }
                for _ in 0 ..< 2 {
                    await receive(lists, wallet)
                }
                recipients = await Array(wallet.tries.map(\.recipient).dropFirst(2))
                XCTAssertEqual(recipients, stays ? [alice.bytes] : [], name)
            }
        }
    }

    func testAReadThatBeganBeforeARemovalFailedDoesntTellWhetherItArrived() async throws {
        let alice = try key(1)
        let wallet = try makeWallet([alice])
        let lists = makeLists()
        await receive(lists, wallet)
        let before = await lists.contactChanges
        await wallet.failNextRemovals([
            WalletError.OutcomeUnknown(failure: PaykitFakeFailure(code: "transport_no_answer", keptBatch: Data([1]))),
        ])
        _ = try? await PaykitWalletContacts(wallet: { wallet }, subscriptionEnds: { _ in [] }, denyListChanged: {}, lists: lists)
            .removeContact(publicKey: alice.publicKey)
        await lists.passEnded()
        let after = await lists.contactChanges

        for (changes, count) in [(before, 1), (after, 2)] {
            await lists.afterReceive(wallet, asOf: changes)
            await lists.passEnded()
            let published = await wallet.published
            XCTAssertEqual(published.count, count)
        }
    }

    func testAContactSavedAgainWhileTheirRemovalMayStillArriveGetsAListAtOnce() async throws {
        let alice = try key(1)
        let wallet = try makeWallet([alice])
        let lists = makeLists()
        let contacts = PaykitWalletContacts(wallet: { wallet }, subscriptionEnds: { _ in [] }, denyListChanged: {}, lists: lists)
        await receive(lists, wallet)
        await wallet.failNextRemovals([
            WalletError.OutcomeUnknown(failure: PaykitFakeFailure(code: "transport_no_answer", keptBatch: Data([1]))),
        ])
        _ = try? await contacts.removeContact(publicKey: alice.publicKey)
        await lists.passEnded()

        try await contacts.saveContact(publicKey: alice.publicKey)
        await lists.passEnded()
        // Another reason for a list, before the next read.
        source.update { $0.paid = ["bcrt1qlist2"] }
        await lists.railsChanged()
        await lists.passEnded()

        let published = await wallet.published
        XCTAssertEqual(published.map(\.address), ["bcrt1qlist1", "bcrt1qlist2", "bcrt1qlist3"])
    }

    func testARemovedContactsListIsTakenBackAfterASendUnderWayAndNoneFollows() async throws {
        let alice = try key(1)
        let wallet = try makeWallet([alice])
        let lists = makeLists()
        let sending = expectation(description: "Sending")
        await wallet.holdNextPublish { sending.fulfill() }
        await lists.afterReceive(wallet)
        await fulfillment(of: [sending], timeout: 5)

        let contacts = PaykitWalletContacts(wallet: { wallet }, subscriptionEnds: { _ in [] }, denyListChanged: {}, lists: lists)
        let removal = Task { try await contacts.removeContact(publicKey: alice.publicKey) }
        try await Task.sleep(for: .milliseconds(50))
        let withdrawnWhileSending = await wallet.withdrawn
        XCTAssertEqual(withdrawnWhileSending, [alice.bytes], "The removal waits for no list on its way")
        await wallet.releasePublish()
        try await removal.value
        await lists.passEnded()
        await receive(lists, wallet)

        let (tries, withdrawn) = await (wallet.tries, wallet.withdrawn)
        XCTAssertEqual(tries.count, 1)
        XCTAssertEqual(withdrawn, [alice.bytes, alice.bytes], "Again once the list is out, which may have followed the first")
        XCTAssertEqual(try PaykitContactListFile(url: file).load().lists, [:])
        XCTAssertEqual(lists.contact(forPaymentHash: "hash1"), alice.publicKey, "A late payment still shows as theirs")
    }

    func testAContactSavedAgainGetsANewList() async throws {
        let alice = try key(1)
        let wallet = try makeWallet([alice])
        let lists = makeLists()
        let contacts = PaykitWalletContacts(wallet: { wallet }, subscriptionEnds: { _ in [] }, denyListChanged: {}, lists: lists)
        await receive(lists, wallet)

        try await contacts.removeContact(publicKey: alice.publicKey)
        try await contacts.saveContact(publicKey: alice.publicKey)
        await lists.passEnded()

        let published = await wallet.published
        XCTAssertEqual(published.map(\.address), ["bcrt1qlist1", "bcrt1qlist2"])
    }

    func testAWithdrawalThatFailsAtARemovalIsRepeatedUntilPaykitKeptIt() async throws {
        let refusals = ["transport", "transport", "transport", "list_delivery_unknown"]
        let alice = try key(1)
        let wallet = try makeWallet([alice])
        let lists = makeLists()
        await receive(lists, wallet)
        await wallet.failNextWithdrawals(refusals.map { WalletError.RetryLater(failure: PaykitFakeFailure(code: $0)) })
        try await PaykitWalletContacts(wallet: { wallet }, subscriptionEnds: { _ in [] }, denyListChanged: {}, lists: lists)
            .removeContact(publicKey: alice.publicKey)
        var withdrawals = await wallet.withdrawn.count
        XCTAssertEqual(withdrawals, 1)

        for expected in [2, 2] {
            await receive(lists, wallet)
            withdrawals = await wallet.withdrawn.count
            XCTAssertEqual(withdrawals, expected, "Once more, then only after a pause")
        }

        // Also after a relaunch.
        let identity = try key(99).publicKey
        XCTAssertTrue(try PaykitContactListFile(url: file).load().hasListsToWithdraw(of: identity, appId: Data([1])))
        let relaunched = makeLists()
        for expected in [3, 3] {
            await receive(relaunched, wallet)
            withdrawals = await wallet.withdrawn.count
            XCTAssertEqual(withdrawals, expected)
        }
        for expected in [4, 4] {
            source.update { $0.now += 60 }
            await receive(relaunched, wallet)
            withdrawals = await wallet.withdrawn.count
            XCTAssertEqual(withdrawals, expected, "Nothing more once Paykit kept it")
        }
        XCTAssertFalse(try PaykitContactListFile(url: file).load().hasListsToWithdraw(of: identity, appId: Data([1])))
        let published = await wallet.published
        XCTAssertEqual(published.count, 1)
    }

    func testAContactSavedAgainAfterAFailedWithdrawalGetsAListAndNothingIsWithdrawnAnyMore() async throws {
        let alice = try key(1)
        let wallet = try makeWallet([alice])
        let lists = makeLists()
        let contacts = PaykitWalletContacts(wallet: { wallet }, subscriptionEnds: { _ in [] }, denyListChanged: {}, lists: lists)
        await receive(lists, wallet)
        await wallet.failNextWithdrawals([Offline(), Offline()])
        try await contacts.removeContact(publicKey: alice.publicKey)
        await receive(lists, wallet)

        try await contacts.saveContact(publicKey: alice.publicKey)
        await lists.passEnded()
        for _ in 0 ..< 2 {
            source.update { $0.now += 60 }
            await receive(lists, wallet)
        }
        let beforeRemoval = await wallet.withdrawn
        XCTAssertEqual(beforeRemoval.count, 2)
        XCTAssertEqual(try PaykitContactListFile(url: file).load().withdrawing, [])
        // Removed in another app of the identity since, which takes the new list back.
        await wallet.set(contacts: [])
        source.update { $0.now += PaykitContactLists.contactsReadPauseSecs }
        await receive(lists, wallet)

        let (published, withdrawn) = await (wallet.published, wallet.withdrawn)
        XCTAssertEqual(published.map(\.address), ["bcrt1qlist1", "bcrt1qlist2"])
        XCTAssertEqual(withdrawn.count, 3)
    }

    func testARemovalFromAWalletThatIsClosedByItsTurnLeavesTheNextOnesList() async throws {
        let (alice, bob) = try (key(1), key(2))
        let (closed, next) = try (makeWallet([alice, bob]), makeWallet([alice, bob]))
        let open = OSAllocatedUnfairLock<FakeWallet>(uncheckedState: closed)
        let lists = makeLists()
        let contacts = PaykitWalletContacts(
            wallet: { open.withLockUnchecked { $0 } }, subscriptionEnds: { _ in [] }, denyListChanged: {}, lists: lists
        )
        let sending = expectation(description: "Sending")
        await closed.holdNextPublish { sending.fulfill() }
        // As Paykit runs one call after the other.
        await closed.queueWithdrawalsBehindAHeldPublish()
        await lists.afterReceive(closed)
        await fulfillment(of: [sending], timeout: 5)
        // The first removal waits for its withdrawal, behind the send, and the second for its turn.
        let first = Task { try? await contacts.removeContact(publicKey: alice.publicKey) }
        try await Task.sleep(for: .milliseconds(50))
        let second = Task { try await contacts.removeContact(publicKey: bob.publicKey) }
        try await Task.sleep(for: .milliseconds(50))

        await lists.walletClosed()
        open.withLockUnchecked { $0 = next }
        await closed.releasePublish()
        await first.value
        await assertThrows { try await second.value }

        let withdrawn = await closed.withdrawn
        XCTAssertEqual(withdrawn, [alice.bytes], "Only the removal made before the close")
        await receive(lists, next)
        let published = await next.published
        let bobs = published.filter { $0.recipient == bob.bytes }.map(\.address)
        XCTAssertEqual(bobs, ["bcrt1qlist2"], "The list he had, sent by the next wallet")
    }

    private func assertThrows(_ operation: () async throws -> Void) async {
        do {
            try await operation()
            XCTFail("Not refused")
        } catch {}
    }

    func testAContactRemovedHereAndAddedInAnotherAppBeforeTheNextReadGetsANewList() async throws {
        let alice = try key(1)
        let wallet = try makeWallet([alice])
        let lists = makeLists()
        await receive(lists, wallet)
        try await PaykitWalletContacts(wallet: { wallet }, subscriptionEnds: { _ in [] }, denyListChanged: {}, lists: lists)
            .removeContact(publicKey: alice.publicKey)
        // In another app, before this one read the contacts again.
        try await wallet.keepPeer(peer: alice.bytes)
        await receive(lists, wallet)

        let published = await wallet.published
        XCTAssertEqual(published.map(\.address), ["bcrt1qlist1", "bcrt1qlist2"])
    }

    func testAContactWhoseBlockFailedGetsANewList() async throws {
        let alice = try key(1)
        let wallet = try makeWallet([alice])
        await wallet.failNextBlocks([Offline()])
        let lists = makeLists()
        await receive(lists, wallet)

        let contacts = PaykitWalletContacts(wallet: { wallet }, subscriptionEnds: { _ in [] }, denyListChanged: {}, lists: lists)
        do {
            try await contacts.blockContact(publicKey: alice.publicKey, evenIfSaved: { true }, isStillCurrent: { true })
            XCTFail("The block must fail")
        } catch is Offline {}
        await lists.passEnded()

        let (published, withdrawn) = await (wallet.published, wallet.withdrawn)
        XCTAssertEqual(withdrawn, [alice.bytes])
        XCTAssertEqual(published.map(\.address), ["bcrt1qlist1", "bcrt1qlist2"])
    }

    func testAContactBlockedHereAndUnblockedInAnotherAppGetsANewList() async throws {
        let alice = try key(1)
        let wallet = try makeWallet([alice])
        let lists = makeLists()
        await receive(lists, wallet)
        let contacts = PaykitWalletContacts(wallet: { wallet }, subscriptionEnds: { _ in [] }, denyListChanged: {}, lists: lists)
        try await contacts.blockContact(publicKey: alice.publicKey, evenIfSaved: { true }, isStillCurrent: { true })
        await receive(lists, wallet)
        try await wallet.unblock(peer: alice.bytes)
        source.update { $0.now += PaykitContactLists.contactsReadPauseSecs }
        await receive(lists, wallet)

        let published = await wallet.published
        XCTAssertEqual(published.map(\.address), ["bcrt1qlist1", "bcrt1qlist2"])
    }

    func testTheListOfAContactRemovedOrBlockedOnAnotherDeviceIsTakenBack() async throws {
        let (alice, bob) = try (key(1), key(2))
        // Dropped: this phone keeps no list for them any more, and they may still hold the one it gave them.
        for (isBlocked, isDropped) in [(false, false), (true, false), (false, true), (true, true)] {
            let message = "isBlocked=\(isBlocked) isDropped=\(isDropped)"
            try? FileManager.default.removeItem(at: file)
            let wallet = try makeWallet([alice, bob])
            var lists = makeLists()
            await receive(lists, wallet)
            await wallet.set(contacts: isBlocked ? [alice.bytes, bob.bytes] : [bob.bytes], denied: isBlocked ? [alice.bytes] : [])
            source.update { $0.now += PaykitContactLists.contactsReadPauseSecs }
            if isDropped {
                try PaykitContactListFile(url: file).update { $0.lists[alice.publicKey] = nil }
                lists = makeLists()
            }

            await receive(lists, wallet)
            await receive(lists, wallet)

            let (tries, withdrawn) = await (wallet.tries, wallet.withdrawn)
            XCTAssertEqual(withdrawn, [alice.bytes], message)
            XCTAssertEqual(tries.count, 2, message)
        }
    }

    func testAListStaysWhileItCantBeToldThatItsContactIsGone() async throws {
        let alice = try key(1)
        let wallet = try makeWallet([alice])
        let lists = makeLists()
        await receive(lists, wallet)
        await wallet.set(contacts: [])
        source.update { $0.now += PaykitContactLists.contactsReadPauseSecs }

        source.update { $0.isReadToEnd = false }
        await receive(lists, wallet)
        var asked = await wallet.askedStandings
        XCTAssertEqual(asked, [], "A read of the feed left more of it")
        source.update {
            $0.isReadToEnd = true
            $0.now += PaykitContactLists.contactsReadPauseSecs
        }
        await wallet.set(standing: .unknown, of: alice.bytes)
        await receive(lists, wallet)
        asked = await wallet.askedStandings
        XCTAssertEqual(asked, [alice.bytes])
        await wallet.set(standing: nil, of: alice.bytes)
        await wallet.failNextStandings([Offline()])
        await receive(lists, wallet)
        source.update { $0.now += PaykitContactLists.contactsReadPauseSecs }
        await wallet.failNextReads([Offline()])
        await receive(lists, wallet)
        var withdrawn = await wallet.withdrawn
        XCTAssertEqual(withdrawn, [])

        await receive(lists, wallet)
        withdrawn = await wallet.withdrawn
        XCTAssertEqual(withdrawn, [alice.bytes])
    }

    func testAContactAddedElsewhereSinceTheContactsWereReadKeepsTheirList() async throws {
        let alice = try key(1)
        let wallet = try makeWallet([alice])
        let lists = makeLists()
        await receive(lists, wallet)
        // The read of the contacts doesn't name them, as one from before they were added again, and Paykit does.
        await wallet.set(contacts: [])
        await wallet.set(standing: .kept, of: alice.bytes)
        source.update { $0.now += PaykitContactLists.contactsReadPauseSecs }
        await receive(lists, wallet)

        let withdrawn = await wallet.withdrawn
        XCTAssertEqual(withdrawn, [])
    }

    func testAContactRemovedElsewhereGetsNoNewListWhenOneIsWaitedFor() async throws {
        let alice = try key(1)
        let wallet = try makeWallet([alice])
        let lists = makeLists()
        await receive(lists, wallet)
        // The contacts as read before still name them.
        let changes = await lists.contactChanges
        let older = try await PaykitWalletContacts.contacts(in: wallet.allowList())
        await wallet.set(contacts: [])
        await wallet.set(waiting: [ListWaitingForEndpoints(recipient: alice.bytes, reason: .used)])

        await receive(lists, wallet)
        // A read that began before the removal ends only now.
        await lists.contactsRead(older, of: wallet, asOf: changes)
        await receive(lists, wallet)

        let (tries, withdrawn, asked) = await (wallet.tries, wallet.withdrawn, wallet.askedStandings)
        XCTAssertEqual(asked, [alice.bytes])
        XCTAssertEqual(tries.count, 1)
        XCTAssertEqual(withdrawn, [alice.bytes])
    }

    func testAContactTheReadDoesntNameGetsNoNewListWhilePaykitCantTell() async throws {
        let alice = try key(1)
        for fails in [false, true] {
            try? FileManager.default.removeItem(at: file)
            let wallet = try makeWallet([alice])
            let lists = makeLists()
            await receive(lists, wallet)
            let given = try PaykitContactListFile(url: file).load().lists
            XCTAssertEqual(given.count, 1)
            // The contacts as read before still name them.
            await wallet.set(contacts: [])
            await wallet.set(waiting: [ListWaitingForEndpoints(recipient: alice.bytes, reason: .used)])
            if fails {
                await wallet.failNextStandings([Offline()])
            } else {
                await wallet.set(standing: .unknown, of: alice.bytes)
            }

            await receive(lists, wallet)

            let (tries, withdrawn, asked) = await (wallet.tries, wallet.withdrawn, wallet.askedStandings)
            XCTAssertEqual(asked, [alice.bytes], "fails=\(fails)")
            XCTAssertEqual(tries.count, 1, "fails=\(fails)")
            XCTAssertEqual(withdrawn, [], "fails=\(fails)")
            XCTAssertEqual(try PaykitContactListFile(url: file).load().lists, given, "fails=\(fails)")
        }
    }

    func testAContactWhoseEndingAnswerCameAsAnotherOneChangedIsAskedAboutAgainBeforeAnyNewList() async throws {
        let (alice, bob) = try (key(1), key(2))
        let wallet = try makeWallet([alice])
        let lists = makeLists()
        await receive(lists, wallet)
        await wallet.set(standing: .notKept, of: alice.bytes)
        await wallet.set(waiting: [ListWaitingForEndpoints(recipient: alice.bytes, reason: .used)])
        // A removal that ends owes no pass by itself.
        await wallet.duringNextStanding { await lists.removalEnded(bob.publicKey) }

        await receive(lists, wallet)

        let (tries, withdrawn, asked) = await (wallet.tries, wallet.withdrawn, wallet.askedStandings)
        XCTAssertEqual(asked, [alice.bytes, alice.bytes])
        XCTAssertEqual(tries.count, 1)
        XCTAssertEqual(withdrawn, [alice.bytes])
    }

    func testAContactEndedWhileTheReadStillNamedThemGetsNoNewListAfterwards() async throws {
        let alice = try key(1)
        let wallet = try makeWallet([alice])
        let lists = makeLists()
        await receive(lists, wallet)
        // The removal arrives between the read of the contacts and Paykit's answer.
        await wallet.set(standing: .notKept, of: alice.bytes)
        await wallet.set(waiting: [ListWaitingForEndpoints(recipient: alice.bytes, reason: .used)])
        await receive(lists, wallet)
        await wallet.set(contacts: [])
        await receive(lists, wallet)

        let (tries, withdrawn) = await (wallet.tries, wallet.withdrawn)
        XCTAssertEqual(withdrawn, [alice.bytes])
        XCTAssertEqual(tries.count, 1)
    }

    func testAPassThatReadTheContactsBeforeARemovalEndedGivesTheRemovedOneNoList() async throws {
        let (alice, bob) = try (key(1), key(2))
        for losesAnswer in [false, true] {
            try? FileManager.default.removeItem(at: file)
            let wallet = try makeWallet([bob, alice])
            if losesAnswer {
                await wallet.afterNextRemoval { throw Offline() }
            }
            let lists = makeLists()
            let contacts = PaykitWalletContacts(wallet: { wallet }, subscriptionEnds: { _ in [] }, denyListChanged: {}, lists: lists)
            source.update {
                $0.duringInvoice = { [source] in
                    source.update { $0.duringInvoice = nil }
                    try? await contacts.removeContact(publicKey: alice.publicKey)
                }
            }

            await receive(lists, wallet)
            await receive(lists, wallet)

            let (tries, withdrawn) = await (wallet.tries, wallet.withdrawn)
            XCTAssertEqual(withdrawn, [alice.bytes], "losesAnswer=\(losesAnswer)")
            XCTAssertEqual(tries.map(\.recipient), [bob.bytes], "losesAnswer=\(losesAnswer)")
        }
    }

    func testAContactRemovedInOneWalletGetsAListFromTheNext() async throws {
        let alice = try key(1)
        let nextWallets: [(name: String, identity: UInt8, isClosed: Bool)] = [
            ("the same identity again", 99, true), ("another identity", 98, true), ("another identity, not told of the close", 98, false),
        ]
        for next in nextWallets {
            try? FileManager.default.removeItem(at: file)
            let wallet = try makeWallet([alice])
            let lists = makeLists()
            await receive(lists, wallet)
            // No check of the contacts follows the removal.
            try await PaykitWalletContacts(wallet: { wallet }, subscriptionEnds: { _ in [] }, denyListChanged: {}, lists: lists)
                .removeContact(publicKey: alice.publicKey)
            if next.isClosed {
                await lists.walletClosed()
            }

            let opened = try FakeWallet(identity: key(next.identity).bytes, contacts: [alice.bytes])
            await receive(lists, opened)

            let published = await opened.published
            XCTAssertEqual(published.map(\.recipient), [alice.bytes], next.name)
        }
    }

    func testAContactWhoseRemovalIsUnderWayAtTheFirstPassGetsNoList() async throws {
        let (alice, bob) = try (key(1), key(2))
        let before: [(name: String, identity: UInt8?)] = [("no lists kept yet", nil), ("another identity's lists kept", 98)]
        for (name, identity) in before {
            try? FileManager.default.removeItem(at: file)
            if let identity {
                try await receive(makeLists(), FakeWallet(identity: key(identity).bytes, contacts: []))
            }
            let wallet = try makeWallet([alice, bob])
            let lists = makeLists()

            await lists.contactRemoved(alice.publicKey, wallet: wallet)
            // Paykit still keeps them.
            await receive(lists, wallet)

            var published = await wallet.published
            XCTAssertEqual(published.map(\.recipient), [bob.bytes], name)

            await lists.removalEnded(alice.publicKey)
            // Added again in another app of the identity.
            await receive(lists, wallet)
            published = await wallet.published
            XCTAssertEqual(published.map(\.recipient), [bob.bytes, alice.bytes], name)
        }
    }

    // MARK: - Closing

    func testAWalletThatOnlyClosesLeavesTheListsWithTheContacts() async throws {
        let (alice, bob) = try (key(1), key(2))
        let wallet = try makeWallet([alice, bob])
        let lists = makeLists()
        let sending = expectation(description: "Sending")
        await wallet.holdNextPublish { sending.fulfill() }
        await lists.afterReceive(wallet)
        await fulfillment(of: [sending], timeout: 5)

        await lists.walletClosed()
        await lists.contactSaved(alice.publicKey, in: wallet)
        await wallet.releasePublish()
        await lists.passEnded()

        let (withdrawn, tries) = await (wallet.withdrawn, wallet.tries)
        XCTAssertEqual(withdrawn, [])
        XCTAssertEqual(tries.count, 2, "Only those of the call under way when it closed")

        let reopened = try makeWallet([alice, bob])
        await receive(lists, reopened)
        await receive(lists, reopened)
        let published = await reopened.published
        XCTAssertEqual(published.map(\.address), ["bcrt1qlist1", "bcrt1qlist2"], "The same lists, not new ones")
        XCTAssertEqual(source.update { $0.addresses.count }, 2)
    }

    // MARK: - Leaving

    func testLeavingTakesEveryListBackAndNothingGoesOutUntilTheNextWallet() async throws {
        let (alice, bob) = try (key(1), key(2))
        let wallet = try makeWallet([alice, bob])
        let lists = makeLists()
        await receive(lists, wallet)
        let given = try PaykitContactListFile(url: file).load()
        XCTAssertTrue(try given.hasListsToWithdraw(of: key(99).publicKey, appId: Data([1])))
        XCTAssertFalse(try given.hasListsToWithdraw(of: key(98).publicKey, appId: Data([1])), "Another identity's lists")

        await lists.withdrawAll(wallet)
        XCTAssertFalse(try PaykitContactListFile(url: file).load().hasListsToWithdraw(of: key(99).publicKey, appId: Data([1])))
        await lists.contactSaved(alice.publicKey, in: wallet)
        await lists.railsChanged()
        lists.nodeSynced(true)
        let closingFeed = Task {
            while !Task.isCancelled {
                await Task.yield()
            }
            await lists.afterReceive(wallet)
        }
        closingFeed.cancel()
        await closingFeed.value
        await lists.passEnded()

        let withdrawn = await wallet.withdrawn
        XCTAssertEqual(Set(withdrawn), [alice.bytes, bob.bytes])
        let published = await wallet.published
        XCTAssertEqual(published.count, 2)

        let reopened = try makeWallet([alice])
        await receive(lists, reopened)
        let republished = await reopened.published
        XCTAssertEqual(republished.map(\.address), ["bcrt1qlist3"], "Signing in again never gives an earlier address")
    }

    /// Paykit only queues a withdrawal, and the feed that has it sent ended.
    func testLeavingSendsTheWithdrawalsOncePaykitHasThemAll() async throws {
        for error in [nil, Offline()] {
            try? FileManager.default.removeItem(at: file)
            let wallet = try makeWallet([key(1), key(2)])
            let lists = makeLists()
            await receive(lists, wallet)
            if let error {
                await wallet.failFlushes(with: error)
            }

            await lists.withdrawAll(wallet)

            var flushes = await wallet.flushes
            XCTAssertEqual(flushes, [2])
            let kept = try PaykitContactListFile(url: file).load()
            XCTAssertFalse(try kept.hasListsToWithdraw(of: key(99).publicKey, appId: Data([1])), "Paykit keeps them")

            await lists.withdrawAll(wallet)
            flushes = await wallet.flushes
            XCTAssertEqual(flushes, [2, 2], "Nothing to withdraw, but a payment or a request can have left something to send")
        }
    }

    /// The feed was asked to send it, and ended before it did.
    func testLeavingTakesBackFromAContactWhoseNewerListWasDroppedHere() async throws {
        let alice = try key(1)
        let wallet = try makeWallet([alice])
        let lists = makeLists()
        await receive(lists, wallet)
        await wallet.set(waiting: [ListWaitingForEndpoints(recipient: alice.bytes, reason: .used)])
        await wallet.failNextPublishes([WalletError.NotSent(failure: PaykitFakeFailure(code: "endpoint_reused"))])
        await receive(lists, wallet)
        let identity = try key(99).publicKey
        XCTAssertEqual(try PaykitContactListFile(url: file).load().lists, [:])
        XCTAssertTrue(try PaykitContactListFile(url: file).load().hasListsToWithdraw(of: identity, appId: Data([1])))

        await lists.withdrawAll(wallet)

        let withdrawn = await wallet.withdrawn
        XCTAssertEqual(withdrawn, [alice.bytes])
        XCTAssertFalse(try PaykitContactListFile(url: file).load().hasListsToWithdraw(of: identity, appId: Data([1])))
    }

    func testLeavingSendsTheWithdrawalOfAContactRemovedJustBefore() async throws {
        let bob = try key(2)
        let wallet = try makeWallet([bob])
        let lists = makeLists()
        await receive(lists, wallet)
        await lists.contactRemoved(bob.publicKey, wallet: wallet)

        await lists.withdrawAll(wallet)

        let (withdrawn, sent) = await (wallet.withdrawn, wallet.sent)
        XCTAssertEqual(withdrawn, [bob.bytes], "Only the removal withdrew it")
        XCTAssertEqual(sent, [bob.bytes])
    }

    func testAContactWhoCantBeReachedKeepsNoWithdrawalFromTheOthers() async throws {
        let contacts = try [key(1), key(2), key(3)]
        for unreachable in contacts {
            try? FileManager.default.removeItem(at: file)
            let wallet = try makeWallet(contacts)
            let lists = makeLists()
            await receive(lists, wallet)
            await wallet.set(unreachable: unreachable.bytes)

            let ended: Void? = await withDeadline(.milliseconds(300)) { await lists.withdrawAll(wallet) }

            XCTAssertNil(ended, "The sign-out goes on without them")
            let sent = await wallet.sent
            XCTAssertEqual(sent, Set(contacts.map(\.bytes)).subtracting([unreachable.bytes]))
        }
    }

    func testWhatAPassOrARemovalQueuedIsSentOnceEach() async throws {
        let (alice, bob, carol) = try (key(1), key(2), key(3))
        let wallet = try makeWallet([alice, bob])
        let lists = makeLists()
        func sends(_ count: Int, _ name: String, _ change: () async -> Void) async {
            await change()
            await lists.passEnded()
            XCTAssertEqual(source.update { $0.sends }, count, name)
        }

        await sends(1, "Once for both lists") { await lists.afterReceive(wallet) }
        await sends(1, "Nothing was queued") { await lists.afterReceive(wallet) }
        await wallet.set(contacts: [alice.bytes, bob.bytes, carol.bytes])
        await sends(2, "A new contact's list") { await lists.contactSaved(carol.publicKey, in: wallet) }
        await sends(3, "A withdrawal") { await lists.contactRemoved(bob.publicKey, wallet: wallet) }
        await sends(3, "The end of the removal") { await lists.removalEnded(bob.publicKey) }
    }

    func testAWalletAnotherPhoneTookOverTakesNoListBack() async throws {
        defer { PaykitWalletPause.shared.set(false) }
        // More than one call takes back.
        let wallet = try makeWallet((11 ... 19).map { try key($0) })
        let lists = makeLists()
        await receive(lists, wallet)
        await wallet.standStill()

        await lists.withdrawAll(wallet)
        let (asked, calls, flushes) = await (wallet.withdrawn, wallet.listCalls, wallet.flushes)
        XCTAssertEqual(calls, [8, 1, 8], "The first refusal ends it")
        XCTAssertEqual(asked.count, 8)
        XCTAssertEqual(flushes, [])
    }

    func testAWithdrawalThatOutlivesItsWalletPausesNothing() async throws {
        defer { PaykitWalletPause.shared.set(false) }
        let wallet = try makeWallet([key(1)])
        let lists = makeLists()
        await receive(lists, wallet)
        await wallet.standStill()
        // The sign-out no longer waited, and the wallet of the next sign-in opens.
        await wallet.set(duringWithdrawal: { PaykitWalletPause.shared.set(false) })

        await lists.withdrawAll(wallet)

        XCTAssertFalse(PaykitWalletPause.shared.stands)
    }

    func testAContactGetsANewListOnceThisPhoneCarriesOnAgain() async throws {
        let alice = try key(1)
        let wallet = try makeWallet([alice])
        let lists = makeLists()
        await receive(lists, wallet)

        await lists.takenOver()
        let withdrawn = await wallet.withdrawn
        XCTAssertEqual(withdrawn, [])
        XCTAssertNotNil(lists.contact(forPaymentHash: "hash1"), "A payment to the earlier list is still named")

        let reopened = try makeWallet([alice])
        await receive(lists, reopened)
        let published = await reopened.published
        XCTAssertEqual(published.map(\.address), ["bcrt1qlist2"], "Alice holds the other phone's list by then")
    }

    func testLeavingDuringASendDropsTheListsAndSendsNoMore() async throws {
        let (alice, bob) = try (key(1), key(2))
        let wallet = try makeWallet([alice, bob])
        let lists = makeLists()
        let sending = expectation(description: "Sending")
        await wallet.holdNextPublish { sending.fulfill() }
        await lists.afterReceive(wallet)
        await fulfillment(of: [sending], timeout: 5)

        let leaving = Task { _ = await lists.withdrawAll(wallet) }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(try PaykitContactListFile(url: file).load().lists, [:], "Dropped even when the withdrawals don't go out in time")
        await wallet.releasePublish()
        await leaving.value

        let (tries, withdrawn) = await (wallet.tries, wallet.withdrawn)
        XCTAssertEqual(tries.map(\.recipient), [alice.bytes, bob.bytes], "Both were in the call under way")
        XCTAssertEqual(Set(withdrawn), [alice.bytes, bob.bytes])
        XCTAssertEqual(try PaykitContactListFile(url: file).load().lists, [:])
    }

    func testAListNotWithdrawnWhenTheIdentityLeftIsWithdrawnOnceItSignsInAgain() async throws {
        let (alice, bob) = try (key(1), key(2))
        let wallet = try makeWallet([alice, bob])
        let lists = makeLists()
        await receive(lists, wallet)
        await wallet.failNextWithdrawals([Offline(), Offline()])
        await lists.withdrawAll(wallet)
        XCTAssertTrue(try PaykitContactListFile(url: file).load().hasListsToWithdraw(of: key(99).publicKey, appId: Data([1])))

        // Bob was removed elsewhere meanwhile. Alice's new list takes the place of hers.
        let reopened = try makeWallet([alice])
        await receive(lists, reopened)
        let (published, withdrawn) = await (reopened.published, reopened.withdrawn)
        XCTAssertEqual(published.map(\.address), ["bcrt1qlist3"])
        XCTAssertEqual(withdrawn, [bob.bytes])
    }

    func testAnotherIdentityStartsWithoutTheListsAndNamesOfTheOneBefore() async throws {
        let (alice, bob) = try (key(1), key(2))
        try await receive(makeLists(), makeWallet([alice]))

        let lists = makeLists()
        let wallet = try FakeWallet(identity: key(98).bytes, contacts: [alice.bytes, bob.bytes])
        await receive(lists, wallet)

        let published = await wallet.published
        XCTAssertEqual(published.map(\.address), ["bcrt1qlist2", "bcrt1qlist3"])
        XCTAssertNil(lists.contact(forPaymentHash: "hash1"))
    }

    func testANewAppOfTheIdentityGivesEachContactANewList() async throws {
        let (alice, bob) = try (key(1), key(2))
        let wallet = try makeWallet([alice, bob])
        let lists = makeLists()
        await receive(lists, wallet)
        await wallet.failNextWithdrawals([Offline()])
        await lists.contactRemoved(bob.publicKey, wallet: wallet)

        // The one before was removed. Payers take nothing more from its lists.
        let next = try FakeWallet(identity: key(99).bytes, appId: Data([2]), contacts: [alice.bytes])
        await lists.walletClosed()
        await receive(lists, next)

        let (published, withdrawn) = await (next.published, next.withdrawn)
        XCTAssertEqual(published.map(\.address), ["bcrt1qlist3"])
        XCTAssertEqual(withdrawn, [], "The new app gave Bob none")
        XCTAssertNotNil(lists.contact(forPaymentHash: "hash1"), "A payment to the earlier list is still named")
        await receive(lists, next)
        let publishedInAll = await next.published.count
        XCTAssertEqual(publishedInAll, 1)
    }

    func testANewAppThatLeavesBeforeItsFirstPassTakesNoListOfTheOneBeforeBack() async throws {
        let (alice, bob) = try (key(1), key(2))
        let identity = try key(99)
        let cases: [(enrolled: Key, withdrawn: Set<Data>)] = try [(key(99), []), (key(98), [alice.bytes, bob.bytes])]
        for (enrolled, withdrawn) in cases {
            try? FileManager.default.removeItem(at: file)
            source.update { $0.isReady = true }
            let wallet = try makeWallet([alice, bob])
            let lists = makeLists()
            await receive(lists, wallet)
            await wallet.failNextWithdrawals([Offline()])
            await lists.contactRemoved(bob.publicKey, wallet: wallet)
            await lists.walletClosed()

            var enrollment = try PaykitEnrollmentState.fresh(identity: enrolled.publicKey, scopes: "")
            enrollment.appId = Data([2])
            source.update { [enrollment] in
                $0.enrollment = enrollment
                $0.isReady = false
            }
            let next = FakeWallet(identity: identity.bytes, appId: Data([2]), contacts: [alice.bytes])
            await receive(lists, next)
            await lists.withdrawAll(next)

            let taken = await next.withdrawn
            XCTAssertEqual(Set(taken), withdrawn)
        }
    }

    func testWhoEverSentThisAppAListIsRememberedUntilAnotherAppOrIdentityTakesOver() async throws {
        let (alice, bob, carol) = try (key(1), key(2), key(3))
        func senders(_ lists: PaykitContactLists) -> [Bool] {
            [alice, bob, carol].map { lists.hasSentList($0.publicKey) }
        }
        func enroll(_ identity: Key, appId: UInt8) throws {
            var enrollment = try PaykitEnrollmentState.fresh(identity: identity.publicKey, scopes: "")
            enrollment.appId = Data([appId])
            source.update { $0.enrollment = enrollment }
        }
        let wallet = try makeWallet([alice, bob])
        let lists = makeLists()
        await receive(lists, wallet)
        lists.listsReceived(from: [alice.bytes])
        XCTAssertEqual(senders(lists), [false, false, false], "No app is installed")

        try enroll(key(99), appId: 1)
        lists.listsReceived(from: [alice.bytes])
        lists.listsReceived(from: [bob.bytes])
        XCTAssertEqual(try PaykitContactListFile(url: file).load().lists.count, 2, "Those given to them stay")
        await lists.contactRemoved(bob.publicKey, wallet: wallet)
        await lists.withdrawAll(wallet)
        await lists.takenOver()
        XCTAssertEqual(senders(makeLists()), [true, true, false], "Also once the app starts again")

        try enroll(key(99), appId: 2)
        XCTAssertEqual(senders(lists), [false, false, false], "This app got none yet")
        lists.listsReceived(from: [carol.bytes])
        XCTAssertEqual(senders(lists), [false, false, true])

        try enroll(key(98), appId: 2)
        lists.listsReceived(from: [bob.bytes])
        XCTAssertEqual(senders(lists), [false, true, false])
    }

    func testAnUnreadableFileCountsAsNoListsAndADeletedStoreForgetsThem() async throws {
        let alice = try key(1)
        try Data("not json".utf8).write(to: file)
        let kept = PaykitContactListFile(url: file)
        let lists = PaykitContactLists(sources: source.sources, file: kept)
        let wallet = try makeWallet([alice])
        await receive(lists, wallet)
        XCTAssertEqual(try kept.load().lists.count, 1)

        try FileManager.default.removeItem(at: file)
        kept.removed()
        XCTAssertEqual(try kept.load(), PaykitContactListRecords())
    }

    // MARK: - Names

    func testAPaymentToAnEarlierInvoiceStillNamesTheContactForTheLastHundred() throws {
        let alice = try key(1)
        var records = PaykitContactListRecords()
        for index in 0 ... PaykitContactListRecords.keptPaymentHashes {
            let invoice = Invoice(bolt11: "ln\(index)", paymentHash: "hash\(index)", expiresAt: 0, isRail: false, hintChannels: [])
            records.give(.init(address: "a\(index)", invoice: invoice, usdtAddress: nil, madeAt: 0), to: alice.publicKey)
        }
        let kept = PaykitContactListFile(url: file)
        try kept.update { $0 = records }
        let lists = PaykitContactLists(sources: source.sources, file: PaykitContactListFile(url: file))

        XCTAssertNil(lists.contact(forPaymentHash: "hash0"))
        XCTAssertEqual(lists.contact(forPaymentHash: "HASH1"), alice.publicKey)
        XCTAssertEqual(lists.contact(forPaymentHash: "hash100"), alice.publicKey)
        XCTAssertNil(lists.contact(forPaymentHash: "another"))
    }
}
