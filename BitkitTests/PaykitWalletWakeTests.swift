@testable import Bitkit
import BitkitCore
import Paykit
import XCTest

final class PaykitWalletWakeTests: XCTestCase {
    private actor FakeWallet: PaykitWakeWallet {
        enum Call: Equatable {
            case receive, lookUp, requests, shutdown
        }

        private(set) var calls: [Call] = []
        private var more: [Bool]
        private let awaitsContacts: Bool
        private let listed: [OneTimeRequest]
        private let isKeyRotated: Bool

        init(more: [Bool] = [false], awaitsContacts: Bool = false, requests: [OneTimeRequest] = [], isKeyRotated: Bool = false) {
            self.more = more
            self.awaitsContacts = awaitsContacts
            listed = requests
            self.isKeyRotated = isKeyRotated
        }

        func receive() async throws -> PaykitWakeRead {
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

        func shutdown() async {
            calls.append(.shutdown)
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
        enrolledAs name: String? = nil, _ load: @escaping (URL, Data) async throws -> PaykitWakeWallet
    ) -> PaykitWalletWake {
        let state = PaykitEnrollmentState(
            reference: Data([1]), clientKey: Data([2]), authSecret: Data([3]), appId: Data([4]), identity: name ?? identity, scopes: "s"
        )
        return PaykitWalletWake(
            isEnabled: { true }, identity: { [identity] in identity }, directory: directory, enrollment: MemoryStateStore(state: state),
            load: load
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

    func testAWakeReadsTheFeedListsTheNewPayableRequestsAndShutsDown() async throws {
        let payee = try key(1)
        let wallet = FakeWallet(more: [true, false], requests: [
            oneTime(payee: payee.bytes, hash: 1, status: .open), oneTime(payee: payee.bytes, hash: 2, status: .paid),
        ])
        var appId: Data?

        let requests = await wake { _, id in
            appId = id
            return wallet
        }.openForWake()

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

    func testAWakeReadsOnceMoreAfterTheLookUpOfAContactWhoseMessageWaits() async throws {
        let payee = try key(1)
        let wallet = FakeWallet(
            more: [true, false, false], awaitsContacts: true, requests: [oneTime(payee: payee.bytes, hash: 1, status: .open)]
        )

        let requests = await wake { _, _ in wallet }.openForWake()

        XCTAssertEqual(requests?.count, 1)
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
