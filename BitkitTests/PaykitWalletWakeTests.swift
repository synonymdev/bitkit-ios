@testable import Bitkit
import BitkitCore
import Paykit
import XCTest

final class PaykitWalletWakeTests: XCTestCase {
    private actor FakeWallet: PaykitWakeWallet {
        enum Call: Equatable {
            case receive, lookUp, reminders, requests, offers, shutdown
        }

        private(set) var calls: [Call] = []
        private var more: [Bool]
        private let awaitsContacts: Bool
        private let listed: [OneTimeRequest]
        private let offered: (subscriptions: [RecurringRequest], allowances: [AllowanceView])?
        private let isKeyRotated: Bool
        private let beforeRead: @Sendable () -> Void
        private let offersTake: Duration?
        private var offersRead: Task<Void, Never>?

        init(
            more: [Bool] = [false], awaitsContacts: Bool = false, requests: [OneTimeRequest] = [],
            offers: (subscriptions: [RecurringRequest], allowances: [AllowanceView])? = ([], []), offersTake: Duration? = nil,
            isKeyRotated: Bool = false, beforeRead: @escaping @Sendable () -> Void = {}
        ) {
            offered = offers
            self.offersTake = offersTake
            self.beforeRead = beforeRead
            self.more = more
            self.awaitsContacts = awaitsContacts
            listed = requests
            self.isKeyRotated = isKeyRotated
        }

        func receive() async throws -> PaykitWakeRead {
            beforeRead()
            calls.append(.receive)
            return PaykitWakeRead(
                more: more.isEmpty ? false : more.removeFirst(), awaitsContacts: awaitsContacts, isKeyRotated: isKeyRotated
            )
        }

        func lookUpContacts() async {
            calls.append(.lookUp)
        }

        func requests() async throws -> [OneTimeRequest] {
            calls.append(.requests)
            return listed
        }

        func removeEndedReminders() async {
            calls.append(.reminders)
        }

        func offers() async throws -> (subscriptions: [RecurringRequest], allowances: [AllowanceView]) {
            calls.append(.offers)
            if let offersTake {
                // Paykit doesn't stop for a cancellation.
                let read = Task { _ = try? await Task.sleep(for: offersTake) }
                offersRead = read
                await read.value
            }
            guard let offered else { throw CancellationError() }
            return offered
        }

        func endOffersRead() {
            offersRead?.cancel()
        }

        /// Once the call under way ended, as Paykit does.
        func shutdown() async {
            await offersRead?.value
            calls.append(.shutdown)
        }
    }

    private final class ListedWallet: NativeWallet, @unchecked Sendable {
        private let list: OneTimeRequestList
        private let pause: WalletPause?

        init(_ list: OneTimeRequestList, pause: WalletPause? = nil) {
            self.list = list
            self.pause = pause
            super.init(noPointer: NoPointer())
        }

        required init(unsafeFromRawPointer _: UnsafeMutableRawPointer) {
            fatalError("fakes have no pointer")
        }

        override func requests() async throws -> OneTimeRequestList {
            list
        }

        override func paused() async throws -> WalletPause? {
            pause
        }

        override func blockedCounterparties() async throws -> [Data] {
            []
        }

        override func allowances() async throws -> AllowanceList {
            AllowanceList(entries: [], leftOut: 0, neverOpen: 0, complete: true)
        }
    }

    private final class MemoryStateStore: PaykitEnrollmentStateStore, @unchecked Sendable {
        var state: PaykitEnrollmentState?

        init(state: PaykitEnrollmentState?) {
            self.state = state
        }

        func load() throws -> PaykitEnrollmentState? {
            state
        }

        func save(_ state: PaykitEnrollmentState) throws {
            self.state = state
        }
    }

    private var directory: URL!
    private let identity = "pubky" + String(repeating: "y", count: 52)

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: PaykitWalletStore.databaseUrl(in: directory).path, contents: Data())
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func wake(
        enrolledAs name: String? = nil, removedAppId: Data? = nil, forNotification: Bool = false,
        _ load: @escaping (URL, Data) async throws -> PaykitWakeWallet
    ) -> PaykitWalletWake {
        var state = PaykitEnrollmentState(
            reference: Data([1]), clientKey: Data([2]), authSecret: Data([3]), appId: Data([4]), identity: name ?? identity, scopes: "s"
        )
        state.removedAppId = removedAppId
        return PaykitWalletWake(
            isEnabled: { true }, identity: { [identity] in identity }, directory: directory, enrollment: MemoryStateStore(state: state),
            forNotification: forNotification, load: load
        )
    }

    private func key(_ seed: UInt8) throws -> (publicKey: String, bytes: Data) {
        let raw = try BitkitCore.pubkyPublicKeyFromSecret(secretKeyHex: String(repeating: String(format: "%02x", seed), count: 32))
        let publicKey = try BitkitCore.normalizePubkyPublicKey(value: raw)
        return try (publicKey, BitkitCore.pubkyPublicKeyToBytes(value: publicKey))
    }

    private func oneTime(payee: Data, hash: UInt8, status: OneTimeRequestStatus) -> OneTimeRequest {
        OneTimeRequest(
            id: RequestId(payee: payee, requestHash: Data(repeating: hash, count: 32)), record: Data([3]),
            amount: Amount(asset: PaykitBitcoin.asset, value: "0.000015"), paymentReference: "Coffee", label: nil,
            proposalExpiresAtMs: 1_800_000_000_000, status: status, held: nil, manualOnly: false, divergent: false, receipt: nil
        )
    }

    func testEachWakeLeavesTheMissedCheckBeforeReadingAndKeepsItThroughShutdown() async {
        let marker = PaykitWalletWake.missedAllowanceCheck(in: directory)
        for notification in [true, false] {
            let wallet = FakeWallet(more: [true, false]) {
                XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))
            }
            let result = await wake(forNotification: notification) { _, _ in wallet }.openForWake()
            XCTAssertNotNil(result)
            XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))
        }
    }

    func testFinishingAnEarlierReadCannotClearANewerWake() throws {
        let marker = PaykitWalletWake.missedAllowanceCheck(in: directory)
        try PaykitWalletWake.markWake(at: marker)
        let checked = try Data(contentsOf: marker)
        try PaykitWalletWake.markWake(at: marker)
        let newer = try Data(contentsOf: marker)
        XCTAssertNotEqual(checked, newer)
        PaykitWalletWake.clearWake(at: marker, checked: checked)
        XCTAssertEqual(try Data(contentsOf: marker), newer)
        PaykitWalletWake.clearWake(at: marker, checked: newer)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
    }

    func testAnUnwritableMarkerPreventsTheReadAndClosesTheWallet() async throws {
        let marker = PaykitWalletWake.missedAllowanceCheck(in: directory)
        try FileManager.default.createDirectory(at: marker, withIntermediateDirectories: true)
        try Data().write(to: marker.appendingPathComponent("keep"))
        let wallet = FakeWallet()
        let result = await wake(forNotification: true) { _, _ in wallet }.openForWake()
        XCTAssertNil(result)
        let calls = await wallet.calls
        XCTAssertEqual(calls, [.shutdown])
    }

    func testExpiringANotificationRevokesItsStoreBeforeTheWalletTaskReturns() throws {
        let notification = PaykitNotificationStore()
        let held = try notification.open(in: directory)
        XCTAssertTrue(try held.acquire(namespace: "ns", owner: Data([1])))
        let app = try PaykitWalletStore(directory: directory)
        XCTAssertFalse(try app.acquire(namespace: "ns", owner: Data([2])))

        notification.end()

        XCTAssertTrue(held.isRevoked)
        XCTAssertTrue(try app.acquire(namespace: "ns", owner: Data([2])))
        XCTAssertThrowsError(try notification.open(in: directory))
    }

    func testANotificationSkipsAnIncompleteFeedAndClosesTheStore() async {
        let wallet = FakeWallet(more: Array(repeating: true, count: PaykitWalletWake.maxReceives))
        let requests = await wake(forNotification: true) { _, _ in wallet }.openForWake()

        XCTAssertNil(requests)
        let calls = await wallet.calls
        XCTAssertEqual(calls, Array(repeating: .receive, count: PaykitWalletWake.maxReceives) + [.shutdown])
    }

    func testANotificationAlsoLearnsOfSettledRequestsToClearTheirAlerts() async throws {
        let payee = try key(1)
        let wallet = FakeWallet(requests: [
            oneTime(payee: payee.bytes, hash: 1, status: .open), oneTime(payee: payee.bytes, hash: 2, status: .paid),
        ])
        let list = await wake(forNotification: true) { _, _ in wallet }.openForWake()

        XCTAssertEqual(list?.requests.map(\.status), [.payable, .paid])
        let calls = await wallet.calls
        XCTAssertEqual(calls, [.receive, .reminders, .requests, .offers, .shutdown])
    }

    func testARecordThatCannotBeReadHoldsUpNoneOfTheOtherRequests() async throws {
        let payee = try key(1).bytes
        let entries = [oneTime(payee: payee, hash: 1, status: .open), oneTime(payee: payee, hash: 2, status: .paid)]
        let cases: [(isComplete: Bool, pause: WalletPause?, isRead: Bool)] = [
            (true, nil, true), (false, nil, false), (true, WalletPause(n: 2, seenAtMs: 1), false),
        ]
        for (isComplete, pause, isRead) in cases {
            let list = OneTimeRequestList(entries: entries, leftOut: 1, notLoaded: 0, complete: isComplete)
            let wallet = PaykitWakeNativeWallet(wallet: ListedWallet(list, pause: pause), notificationAppId: Data([4]))
            let requests = try? await wallet.requests()

            XCTAssertEqual(requests?.map(\.status), isRead ? [.open, .paid] : nil)
        }
    }

    func testANotificationAlsoLearnsOfTheContactsOffers() async throws {
        let contact = try key(1)
        let id = RequestId(payee: contact.bytes, requestHash: Data(repeating: 1, count: 32))
        let subscription = RecurringRequest(
            id: id, amount: PaykitBitcoin.amount(sats: 1500), paymentReference: "Gym", acceptanceCreatedAtMs: nil, status: .open,
            recurrence: Recurrence(every: 1, unit: .month, anchor: 1, startsAt: 1, endsAt: nil)
        )
        let allowance = AllowanceView(
            record: Data(repeating: 2, count: 32), counterparty: contact.bytes, role: .allower, proposedHere: false,
            terms: PaykitWalletAllowances.terms(perPaymentSats: 5000, monthlySats: 50000), status: .proposed, consented: false
        )
        let wallet = FakeWallet(offers: ([subscription], [allowance]))
        let list = await wake(forNotification: true) { _, _ in wallet }.openForWake()

        XCTAssertEqual(list?.offers.map(\.subject), [.subscription(id), .allowance(record: allowance.record, contact: contact.bytes)])
        XCTAssertEqual(list?.offers.map(\.contact), [contact.publicKey, contact.publicKey])
        XCTAssertEqual(list?.offers.map { $0.isOpen(at: Date()) }, [true, true])
    }

    func testOffersThatCannotBeReadHoldNoRequestUp() async throws {
        let wallet = try FakeWallet(requests: [oneTime(payee: key(1).bytes, hash: 1, status: .open)], offers: nil)
        let list = await wake(forNotification: true) { _, _ in wallet }.openForWake()

        XCTAssertEqual(list?.requests.count, 1)
        XCTAssertEqual(list?.offers.isEmpty, true)
        let calls = await wallet.calls
        XCTAssertEqual(calls, [.receive, .reminders, .requests, .offers, .shutdown])
    }

    func testOffersThatTakeLongHoldNoRequestUp() async throws {
        let limits: [(offers: Duration, end: Duration)] = [(.milliseconds(50), .seconds(60)), (.seconds(60), .seconds(5))]
        for limit in limits {
            let wallet = try FakeWallet(requests: [oneTime(payee: key(1).bytes, hash: 1, status: .open)], offersTake: .seconds(60))
            var wake = wake(forNotification: true) { _, _ in wallet }
            (wake.offersLimit, wake.offersEnd) = limit
            let start = ContinuousClock.now
            let list = await wake.openForWake()

            XCTAssertLessThan(ContinuousClock.now - start, .seconds(30))
            XCTAssertEqual(list?.requests.count, 1)
            XCTAssertEqual(list?.offers.isEmpty, true)
            let asked = await wallet.calls
            XCTAssertTrue(asked.contains(.offers), "The limit ran out on a read of the offers, not before it")
            await eventually("the wallet is shut down") {
                await wallet.endOffersRead()
                return await wallet.calls.last == .shutdown
            }
        }
    }

    func testAWakeThatTookLongReadsNoOffers() async throws {
        let wallet = try FakeWallet(requests: [oneTime(payee: key(1).bytes, hash: 1, status: .open)])
        var wake = wake(forNotification: true) { _, _ in
            try await Task.sleep(for: .milliseconds(100))
            return wallet
        }
        wake.offersEnd = .milliseconds(50)
        let list = await wake.openForWake()

        XCTAssertEqual(list?.requests.count, 1)
        XCTAssertEqual(list?.offers.isEmpty, true)
        let calls = await wallet.calls
        XCTAssertEqual(calls, [.receive, .reminders, .requests, .shutdown], "The reminders of ended subscriptions go all the same")
    }

    func testAWakeReadsTheFeedListsTheNewPayableRequestsAndShutsDown() async throws {
        let payee = try key(1)
        let wallet = FakeWallet(more: [true, false], requests: [
            oneTime(payee: payee.bytes, hash: 1, status: .open), oneTime(payee: payee.bytes, hash: 2, status: .paid),
        ])
        var appId: Data?

        let requests = await wake { _, id in
            appId = id
            return wallet
        }.openForWake()?.requests

        XCTAssertEqual(appId, Data([4]), "The installed App ID is loaded, never a new enrollment")
        XCTAssertEqual(requests?.map(\.requestId.requestHash), [Data(repeating: 1, count: 32)])
        XCTAssertEqual(requests?.first?.payee, payee.publicKey)
        let calls = await wallet.calls
        XCTAssertEqual(calls, [.receive, .receive, .requests, .shutdown], "No payment resumes and no Allowance pays")
    }

    /// Paykit looks a contact up again before it takes their message, which the wake was for. One who can't be reached holds up the
    /// others' requests only once.
    func testAWakeFindsTheWalletAlsoWhereTheMarkerNamesItsPubkyWithoutThePrefix() {
        for (name, appId) in [(String(identity.dropFirst(5)), Data([4])), (String(repeating: "b", count: 52), nil)] {
            XCTAssertEqual(wake(enrolledAs: name) { _, _ in throw CancellationError() }.installedAppId(), appId)
        }
    }

    /// One removed before is of no matter to the app that came after it.
    func testAWakeOpensNoWalletWhoseAppItsSignerRemoved() {
        for (removed, appId) in [(Data([4]), nil), (Data([5]), Data([4]))] {
            XCTAssertEqual(wake(removedAppId: removed) { _, _ in throw CancellationError() }.installedAppId(), appId)
        }
    }

    func testAWakeReadsOnceMoreAfterTheLookUpOfAContactWhoseMessageWaits() async throws {
        let payee = try key(1)
        let wallet = FakeWallet(
            more: [true, false, false], awaitsContacts: true, requests: [oneTime(payee: payee.bytes, hash: 1, status: .open)]
        )

        let list = await wake { _, _ in wallet }.openForWake()

        XCTAssertEqual(list?.requests.count, 1)
        let calls = await wallet.calls
        XCTAssertEqual(calls, [.receive, .receive, .lookUp, .receive, .requests, .shutdown])
    }

    /// No read would follow to take the message.
    func testAWakeLooksUpNoContactInItsLastRound() async {
        let wallet = FakeWallet(more: [true, true, true, true, false], awaitsContacts: true)

        _ = await wake { _, _ in wallet }.openForWake()

        let calls = await wallet.calls
        XCTAssertEqual(calls, [.receive, .receive, .receive, .receive, .receive, .requests, .shutdown])
    }

    func testANewReceiveKeyInTheWakeNeedsABackupAtTheNextOpening() async throws {
        let backedUp = PaykitWalletStore.backedUpUrl(in: directory)
        try Data("{}".utf8).write(to: backedUp)

        _ = await wake { _, _ in FakeWallet() }.openForWake()
        XCTAssertTrue(FileManager.default.fileExists(atPath: backedUp.path))

        _ = await wake { _, _ in FakeWallet(isKeyRotated: true) }.openForWake()
        XCTAssertFalse(FileManager.default.fileExists(atPath: backedUp.path))
    }

    func testAWalletTheAppHoldsIsInUseAndTheWakeDoesNothing() async {
        var loads = 0

        let requests = await wake { _, _ in
            loads += 1
            throw WalletError.Storage(failure: .InUse)
        }.openForWake()

        XCTAssertNil(requests)
        XCTAssertEqual(loads, 1)
        XCTAssertTrue(PaykitWalletWake.isInUse(WalletError.Storage(failure: .InUse)))
    }

    func testAWakeOpensNothingWhenPaykitIsOffOrTheWalletIsAnotherIdentitys() async {
        var loads = 0
        var off = wake { _, _ in
            loads += 1
            return FakeWallet()
        }
        off.isEnabled = { false }
        var other = off
        other.isEnabled = { true }
        other.identity = { "pubky" + String(repeating: "z", count: 52) }
        var otherScopes = off
        otherScopes.isEnabled = { true }
        otherScopes.scopes = "other"

        let offRequests = await off.openForWake()
        let otherRequests = await other.openForWake()
        let otherScopesRequests = await otherScopes.openForWake()

        XCTAssertNil(offRequests)
        XCTAssertNil(otherRequests)
        XCTAssertNil(otherScopesRequests, "A wallet enrolled with other scopes is not woken")
        XCTAssertEqual(loads, 0)
    }

    func testTheWakeMethodMakesNoPaymentAndLeavesProofsAndLookupsForTheApp() async throws {
        let method = PaykitWakePaymentMethod()
        let candidates = [EndpointCandidate(id: 1, identifier: PaykitBitcoin.lightningBolt11, payload: "lnbcrt1")]

        let selected = try method.selectEndpoints(candidates: candidates, requestedAmount: PaykitBitcoin.amount(sats: 1))
        XCTAssertEqual(selected.payable, [])
        do {
            _ = try await method.pay(payment: MethodPayment(
                endpoint: PaykitBitcoin.lightningBolt11, payload: "lnbcrt1", amount: PaykitBitcoin.amount(sats: 1), attemptId: "a",
                paymentReference: nil
            ))
            XCTFail("The wake pays nothing")
        } catch let MethodError.NotSubmitted(reason) {
            XCTAssertEqual(reason, PaykitWakePaymentMethod.reason)
        }
        do {
            _ = try await method.payment(attemptId: "a")
            XCTFail("A lookup is never answered as never paid")
        } catch MethodError.Unknown {}
        let proof = PaykitBitcoin.Proof.lightning(preimage: String(repeating: "11", count: 32)).json
        do {
            _ = try await method.paidBy(
                proof: MethodProof(
                    endpoint: PaykitUsdt.identifier, payload: nil, amount: PaykitUsdt.amount(units: 1), attemptId: "a", proofJson: proof
                ),
                sender: PaykitTestIdentity.payer
            )
            XCTFail("A proof is never dropped as another's")
        } catch MethodError.Unknown {}
        XCTAssertEqual(
            try method.settlementId(endpoint: PaykitBitcoin.lightningBolt11, proofJson: proof),
            try PaykitWalletPaymentMethod(rails: PaykitLivePaymentRails.shared).settlementId(
                endpoint: PaykitBitcoin.lightningBolt11, proofJson: proof
            ),
            "A proof keeps the settlement the app names"
        )
    }
}
