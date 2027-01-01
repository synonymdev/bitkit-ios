@testable import Bitkit
import BitkitCore
import CryptoKit
import Paykit
import XCTest

@MainActor
final class PaykitReceiptServiceTests: XCTestCase {
    private nonisolated static let buyer = "pubky7don8zi885feihpjsyx7t53srod6z1n4xjiyaaxucpqarm6sh85o"
    private static let otherBuyer = "pubkya3mduedw686dysw8ndr5c1dyry5h8k6i8hzbbmx9gf9k43zq4s9o"
    private static let seller = "pubkyc3mduedw686dysw8ndr5c1dyry5h8k6i8hzbbmx9gf9k43zq4s9o"
    private static let address = "bcrt1qfn50lqawrce0evh66qrnlt8j447lwmeyqp5gmd"
    private static let onchainMethod = PublicPaykitService.MethodId.regtestOnchainP2wpkh.rawValue
    private static let taprootMethod = PublicPaykitService.MethodId.regtestOnchainP2tr.rawValue
    private static let bolt11Method = PublicPaykitService.MethodId.bitcoinLightningBolt11.rawValue
    private nonisolated static let requestId = "4f1c2a3b-1d2e-4f5a-8b6c-7d8e9f0a1b2c"
    private static let preimage = String(repeating: "11", count: 32)
    private static let hash = Data(SHA256.hash(data: Data(repeating: 0x11, count: 32))).hex
    private static let txid = String(repeating: "cd", count: 32)

    // MARK: - Matcher

    func testLightningProofWithRecordedReceiveReceiptsWhatArrived() throws {
        let request = try payeeRequest(proofs: [proof(type: "bitcoin-bolt11-preimage", data: Self.preimage, endpoint: Self.bolt11Method)])
        let partial = PaykitRecordedReceive.bitcoin(Self.hash, rail: .lightning, sats: 1000)

        let candidates = match([request], lightning: [partial])

        XCTAssertEqual(candidates.count, 1)
        let candidate = try XCTUnwrap(candidates.first)
        XCTAssertEqual(candidate.paymentRequestId, Self.requestId)
        XCTAssertEqual(candidate.paymentReference, "order-42")
        XCTAssertEqual(candidate.paymentEndpointIdentifier, Self.bolt11Method)
        XCTAssertEqual(candidate.receive.amount.value, "0.00001")
        XCTAssertEqual(candidate.metadataJson, "{\"payment_hash\":\"\(Self.hash)\"}")
    }

    func testProofWithoutRecordedReceiveIssuesNothing() throws {
        let request = try payeeRequest(proofs: [proof(type: "bitcoin-bolt11-preimage", data: Self.preimage, endpoint: Self.bolt11Method)])

        XCTAssertTrue(match([request]).isEmpty)
    }

    func testBareTxidProofFromAnotherPaykitAppIsMatchedToTheRecordedReceive() throws {
        let request = try payeeRequest(proofs: [proof(json: "{\"txid\":\"\(Self.txid)\"}", endpoint: Self.onchainMethod, eventId: "event-1")])

        let candidates = match([request], onchain: [Self.onchainReceive(sats: 10000, contact: Self.buyer)])

        XCTAssertEqual(candidates.map(\.metadataJson), ["{\"txid\":\"\(Self.txid)\"}"])
    }

    func testRequestsTheWalletPaysAreNeverReceipted() throws {
        let request = try payeeRequest(
            role: .payer,
            proofs: [proof(type: "bitcoin-onchain-txid", data: Self.txid, endpoint: Self.onchainMethod)]
        )

        XCTAssertTrue(match([request], onchain: [Self.onchainReceive(sats: 15000)]).isEmpty)
    }

    func testMarketRequestReceiptsAnOverpaymentToItsOwnAddressWithoutAProof() throws {
        let request = try payeeRequest(endpoints: [Self.onchainMethod: "{\"value\":\"\(Self.address)\"}"])
        let overpaid = Self.onchainReceive(sats: 20000, address: Self.address)

        let candidate = try XCTUnwrap(match([request], onchain: [overpaid]).first)

        XCTAssertEqual(candidate.paymentEndpointIdentifier, Self.onchainMethod)
        XCTAssertEqual(candidate.receive.amount.value, "0.0002")
        XCTAssertEqual(candidate.metadataJson, "{\"txid\":\"\(Self.txid)\"}")
    }

    func testPaymentTwoRequestsClaimIsLeftAlone() throws {
        let claim = try proof(type: "bitcoin-onchain-txid", data: Self.txid, endpoint: Self.onchainMethod)
        let first = try payeeRequest(proofs: [claim])
        let second = try payeeRequest(requestId: "5f1c2a3b-1d2e-4f5a-8b6c-7d8e9f0a1b2c", proofs: [claim])
        let receive = Self.onchainReceive(sats: 1, contact: Self.buyer)

        XCTAssertTrue(match([first, second], onchain: [receive]).isEmpty)
    }

    func testOnchainProofForAReceiveNotAttributedToThePayerIsIgnored() throws {
        let request = try payeeRequest(proofs: [proof(type: "bitcoin-onchain-txid", data: Self.txid, endpoint: Self.onchainMethod)])
        let unattributed = Self.onchainReceive(sats: 50000, address: Self.address)

        XCTAssertTrue(match([request], onchain: [unattributed]).isEmpty)
    }

    func testReceiveRecordedWellBeforeTheRequestWasProposedIsNotReceipted() throws {
        let request = try payeeRequest(
            proofs: [proof(type: "bitcoin-onchain-txid", data: Self.txid, endpoint: Self.onchainMethod)],
            proposedAt: "2026-11-14T12:00:00.123456789+00:00"
        )
        let unreadable = try payeeRequest(
            proofs: [proof(type: "bitcoin-onchain-txid", data: Self.txid, endpoint: Self.onchainMethod)],
            proposedAt: "yesterday"
        )
        let earlier = Self.onchainReceive(sats: 1000, receivedAt: 1_763_100_000, contact: Self.buyer)
        let later = Self.onchainReceive(sats: 1000, receivedAt: 1_794_657_600, contact: Self.buyer)

        XCTAssertTrue(match([request], onchain: [earlier]).isEmpty)
        XCTAssertEqual(match([request], onchain: [later]).count, 1)
        XCTAssertTrue(match([unreadable], onchain: [later]).isEmpty)
    }

    func testOnchainReceiptCountsOnlyWhatWasPaidToTheRequest() throws {
        let request = try payeeRequest(endpoints: [Self.onchainMethod: "{\"value\":\"\(Self.address)\"}"])
        let batch = Self.onchainReceive(sats: 5000, outputs: [Self.address.lowercased(): 3000, "bcrt1qother": 2000])

        let candidate = try XCTUnwrap(match([request], onchain: [batch]).first)

        XCTAssertEqual(candidate.receive.amount.atomic, 3000)
    }

    func testOnchainProofCountsOnlyWhatWasPaidToTheRequestsOwnAddress() throws {
        let request = try payeeRequest(
            proofs: [proof(type: "bitcoin-onchain-txid", data: Self.txid, endpoint: Self.onchainMethod)],
            endpoints: [Self.onchainMethod: "{\"value\":\"\(Self.address)\"}"]
        )
        let batch = Self.onchainReceive(
            sats: 40000, address: "bcrt1qother", contact: Self.buyer,
            outputs: ["bcrt1qother": 30000, Self.address.lowercased(): 10000]
        )

        let candidate = try XCTUnwrap(match([request], onchain: [batch]).first)

        XCTAssertEqual(candidate.receive.amount.atomic, 10000)
    }

    func testOneTransactionPayingTwoRequestsReceiptsEach() throws {
        let claim = try proof(type: "bitcoin-onchain-txid", data: Self.txid, endpoint: Self.onchainMethod)
        let first = try payeeRequest(proofs: [claim], endpoints: [Self.onchainMethod: "{\"value\":\"\(Self.address)\"}"])
        let second = try payeeRequest(
            requestId: "9a8b7c6d-1d2e-4f5a-8b6c-7d8e9f0a1b2c", proofs: [claim],
            endpoints: [Self.onchainMethod: "{\"value\":\"bcrt1qsecond\"}"]
        )
        let overlapping = try payeeRequest(
            requestId: "8a8b7c6d-1d2e-4f5a-8b6c-7d8e9f0a1b2c", proofs: [claim],
            endpoints: [Self.onchainMethod: "{\"value\":\"\(Self.address)\"}"]
        )
        let batch = Self.onchainReceive(
            sats: 40000, contact: Self.buyer, outputs: [Self.address.lowercased(): 10000, "bcrt1qsecond": 30000]
        )

        let amounts = match([first, second], onchain: [batch]).map(\.receive.amount.atomic).sorted()

        XCTAssertEqual(amounts, [10000, 30000])
        XCTAssertEqual(match([first, overlapping], onchain: [batch]).count, 0)
    }

    func testEndpointOnlyRequestPaidInABatchShownUnderAnotherAddressIsReceipted() throws {
        let request = try payeeRequest(endpoints: [Self.onchainMethod: "{\"value\":\"\(Self.address)\"}"])
        let batch = Self.onchainReceive(
            sats: 40000, address: "bcrt1qother", outputs: ["bcrt1qother": 30000, Self.address.lowercased(): 10000]
        )

        let candidate = try XCTUnwrap(match([request], onchain: [batch]).first)

        XCTAssertEqual(candidate.receive.amount.atomic, 10000)
    }

    func testOneTransactionPayingTwoOfARequestsAddressesIsReceiptedInFull() throws {
        let request = try payeeRequest(endpoints: [
            Self.onchainMethod: "{\"value\":\"\(Self.address)\"}",
            Self.taprootMethod: "{\"value\":\"bcrt1psecond\"}",
        ])
        let receive = Self.onchainReceive(sats: 10000, outputs: [Self.address.lowercased(): 6000, "bcrt1psecond": 4000])

        let candidates = match([request], onchain: [receive])

        XCTAssertEqual(candidates.map(\.receive.amount.atomic), [10000])
    }

    func testOnchainReceiptIsWithheldWhenItsOutputsAreUnknown() throws {
        let request = try payeeRequest(endpoints: [Self.onchainMethod: "{\"value\":\"\(Self.address)\"}"])
        var unknown = Self.onchainReceive(sats: 5000)
        unknown.outputs = nil

        XCTAssertTrue(match([request], onchain: [unknown]).isEmpty)
    }

    func testLightningProofForAReceiveFromBeforeTheRequestIsNotReceipted() throws {
        let request = try payeeRequest(
            proofs: [proof(type: "bitcoin-bolt11-preimage", data: Self.preimage, endpoint: Self.bolt11Method)],
            proposedAt: "2026-11-14T12:00:00.123456789+00:00"
        )
        let earlier = PaykitRecordedReceive.bitcoin(Self.hash, rail: .lightning, sats: 1, receivedAt: 1_794_657_600 - 3600)
        let later = PaykitRecordedReceive.bitcoin(Self.hash, rail: .lightning, sats: 1, receivedAt: 1_794_657_600 + 60)

        XCTAssertTrue(match([request], lightning: [earlier]).isEmpty)
        XCTAssertEqual(match([request], lightning: [later]).count, 1)
    }

    func testLightningReceiveInTheSameSecondAsTheRequestIsReceipted() throws {
        let request = try payeeRequest(
            proofs: [proof(type: "bitcoin-bolt11-preimage", data: Self.preimage, endpoint: Self.bolt11Method)],
            proposedAt: "2026-11-14T12:00:00.123456789+00:00"
        )
        let sameSecond = PaykitRecordedReceive.bitcoin(Self.hash, rail: .lightning, sats: 1, receivedAt: 1_794_657_600)
        let secondBefore = PaykitRecordedReceive.bitcoin(Self.hash, rail: .lightning, sats: 1, receivedAt: 1_794_657_599)

        XCTAssertEqual(match([request], lightning: [sameSecond]).count, 1)
        XCTAssertTrue(match([request], lightning: [secondBefore]).isEmpty)
    }

    func testClaimOnAPaymentTheWalletAttributesToAnotherContactIsIgnored() throws {
        let claim = try proof(type: "bitcoin-onchain-txid", data: Self.txid, endpoint: Self.onchainMethod)
        let payer = try payeeRequest(proofs: [claim])
        let claimant = try payeeRequest(counterparty: Self.otherBuyer, requestId: "5f1c2a3b-1d2e-4f5a-8b6c-7d8e9f0a1b2c", proofs: [claim])
        let receive = Self.onchainReceive(sats: 1000, contact: Self.buyer)

        let candidates = match([payer, claimant], onchain: [receive])

        XCTAssertEqual(candidates.map(\.counterparty), [Self.buyer])
    }

    private func usdtProof(_ eventId: String) throws -> PaymentProofRecord {
        try proof(
            json: "{\"type\":\"erc20-transfer-eip712\",\"transaction_hash\":\"0xABC\"}",
            endpoint: PublicPaykitService.MethodId.usdtArbitrum.rawValue,
            eventId: eventId
        )
    }

    private func usdtReceive(_ requestId: String, _ eventId: String, _ transferId: String) -> PaykitVerifiedUsdtReceive {
        PaykitVerifiedUsdtReceive(
            requestId: PaykitPaymentRequest.ID(paymentRequestId: requestId, counterparty: Self.buyer),
            proofEventId: eventId,
            transferId: transferId,
            amount: PaykitAmount(asset: .usdt, atomic: 9_000_000)
        )
    }

    func testUsdtReceiptNamesTheProofTransactionAndKeysStatusByTransfer() throws {
        let request = try payeeRequest(proofs: [usdtProof("usdt-event")])

        let candidate = try XCTUnwrap(match([request], usdt: [usdtReceive(Self.requestId, "usdt-event", "Transfer-1")]).first)

        XCTAssertEqual(candidate.receive.paymentId, "transfer-1")
        XCTAssertEqual(candidate.receive.statusKey, "transfer-1")
        XCTAssertEqual(candidate.receive.amount.value, "9")
        XCTAssertEqual(candidate.metadataJson, "{\"txid\":\"0xabc\"}")
    }

    func testTwoUsdtTransfersInOneTransactionEachGetAReceipt() throws {
        let second = "5f1c2a3b-1d2e-4f5a-8b6c-7d8e9f0a1b2c"
        let first = try payeeRequest(proofs: [usdtProof("event-a")])
        let other = try payeeRequest(requestId: second, proofs: [usdtProof("event-b")])

        let candidates = match(
            [first, other],
            usdt: [usdtReceive(Self.requestId, "event-a", "transfer-a"), usdtReceive(second, "event-b", "transfer-b")]
        )

        XCTAssertEqual(Set(candidates.map(\.receive.statusKey)), ["transfer-a", "transfer-b"])
    }

    func testReceiptIdIsAStableUuidV4PerRequestAndPayment() throws {
        let id = PaykitReceiptMatcher.receiptId(
            counterparty: Self.buyer, paymentRequestId: Self.requestId, billingPeriodStartsAt: nil, paymentId: Self.hash
        )
        let other = PaykitReceiptMatcher.receiptId(
            counterparty: Self.buyer, paymentRequestId: Self.requestId, billingPeriodStartsAt: nil, paymentId: Self.txid
        )

        XCTAssertEqual(id, PaykitReceiptMatcher.receiptId(
            counterparty: Self.buyer, paymentRequestId: Self.requestId, billingPeriodStartsAt: nil, paymentId: Self.hash
        ))
        XCTAssertNotEqual(id, other)
        let uuid = try XCTUnwrap(UUID(uuidString: id))
        XCTAssertEqual(uuid.uuid.6 >> 4, 4)
        XCTAssertEqual(uuid.uuid.8 >> 6, 2)
    }

    // MARK: - Service

    func testAReconcileStoppedByAWipeKeepsNothing() async throws {
        let sdk = try FakeReceiptSdk(requests: [lightningPaidRequest()])
        let service = makeService(sdk)
        let sessions = Bitkit.WalletSessions()
        sdk.onDrain = { sessions.end() }

        try await sessions.bound {
            await service.reconcile()
        }

        XCTAssertEqual(sdk.drainedCounterparties, [Self.buyer])
        XCTAssertEqual(service.statuses, [:], "The next wallet must not show the wiped one's receipts")
    }

    func testAReconcileOfAWipedWalletIssuesNothing() async throws {
        let sdk = try FakeReceiptSdk(requests: [lightningPaidRequest()])
        let service = makeService(sdk)
        let sessions = Bitkit.WalletSessions()

        try await sessions.bound {
            sessions.end()
            await service.reconcile()
        }

        XCTAssertEqual(sdk.issuedCount, 0)
    }

    func testPaymentRecordedWhileClosedGetsItsReceiptAndAccessOnTheNextOpen() async throws {
        let sdk = try FakeReceiptSdk(requests: [lightningPaidRequest()])
        let service = makeService(sdk)

        await service.reconcile()

        XCTAssertEqual(sdk.issuedCount, 1)
        XCTAssertEqual(sdk.drainedCounterparties, [Self.buyer])
        XCTAssertEqual(service.statuses, [Self.hash: .sent])
    }

    func testFailedReceiptWaitsForRetryThenSends() async throws {
        let sdk = try FakeReceiptSdk(requests: [lightningPaidRequest()])
        sdk.issueFails = true
        let service = makeService(sdk)

        await service.reconcile()
        await service.reconcile()

        XCTAssertEqual(sdk.issuedCount, 1)
        XCTAssertEqual(service.statuses, [Self.hash: .failed])

        sdk.issueFails = false
        await service.retry(paymentId: Self.hash.uppercased())

        XCTAssertEqual(sdk.issuedCount, 2)
        XCTAssertEqual(service.statuses, [Self.hash: .sent])
    }

    func testReceiptQueuedOnAnEarlierLaunchIsNotIssuedAgain() async throws {
        let sdk = try FakeReceiptSdk(requests: [lightningPaidRequest()])
        await makeService(sdk).reconcile()

        let restarted = makeService(sdk)
        await restarted.reconcile()

        XCTAssertEqual(sdk.issuedCount, 1)
        XCTAssertEqual(restarted.statuses, [Self.hash: .sent])
    }

    func testReceiptStaysSendingWhileItsAccessIsQueued() async throws {
        let sdk = try FakeReceiptSdk(requests: [lightningPaidRequest()])
        sdk.drainOutcome = .none
        let service = makeService(sdk)

        await service.reconcile()

        XCTAssertEqual(service.statuses, [Self.hash: .sending])
    }

    func testReceiptFailsWhenTheSdkReportsItsAccessFailed() async throws {
        let sdk = try FakeReceiptSdk(requests: [lightningPaidRequest()])
        sdk.drainOutcome = .failed
        let service = makeService(sdk)

        await service.reconcile()

        XCTAssertEqual(service.statuses, [Self.hash: .failed])
    }

    func testReceiptFailsWhenItsLastSendAttemptFailed() async throws {
        let sdk = try FakeReceiptSdk(requests: [lightningPaidRequest()])
        sdk.drainOutcome = .retryable
        let service = makeService(sdk)

        await service.reconcile()

        XCTAssertEqual(service.statuses, [Self.hash: .failed])
    }

    func testReceiptFailsWhenItsCounterpartyCannotBeReached() async throws {
        let sdk = try FakeReceiptSdk(requests: [lightningPaidRequest()])
        sdk.drainOutcome = .unreachable
        let service = makeService(sdk)

        await service.reconcile()

        XCTAssertEqual(service.statuses, [Self.hash: .failed])
    }

    func testReceiptSentByAnotherDrainCountsAsSent() async throws {
        let sdk = try FakeReceiptSdk(requests: [lightningPaidRequest()])
        sdk.drainOutcome = .none
        let service = makeService(sdk)
        await service.reconcile()

        sdk.deliverAll(.accessSent)
        await service.reconcile()

        XCTAssertEqual(service.statuses, [Self.hash: .sent])
        XCTAssertTrue(try delivery.isSent(identity: Self.seller, receiptId: XCTUnwrap(sdk.issued.keys.first)))
    }

    func testSentReceiptIsNotIssuedAgain() async throws {
        let sdk = try FakeReceiptSdk(requests: [lightningPaidRequest()])
        await makeService(sdk).reconcile()

        await makeService(sdk).reconcile()

        XCTAssertEqual(sdk.issuedCount, 1)
    }

    func testRestoredReceiptTheBackupMarksSentStaysSentWithoutADrain() async throws {
        let sdk = try FakeReceiptSdk(requests: [lightningPaidRequest()])
        sdk.drainOutcome = .none
        await makeService(sdk).reconcile()
        try delivery.markSent(identity: Self.seller, receiptId: XCTUnwrap(sdk.issued.keys.first))
        sdk.drainedCounterparties = []

        let restored = makeService(sdk)
        await restored.reconcile()

        XCTAssertEqual(restored.statuses, [Self.hash: .sent])
        XCTAssertEqual(sdk.drainedCounterparties, [])
    }

    func testPassInterruptedByAWipeWritesNothingAfterIt() async throws {
        let sdk = try FakeReceiptSdk(requests: [lightningPaidRequest()])
        let service = makeService(sdk)
        sdk.onDrain = { service.resetForWipe() }

        await service.reconcile()

        XCTAssertEqual(service.statuses, [:])
        XCTAssertNil(delivery.backupSnapshot())
    }

    func testRetryThatCannotReadIssuedReceiptsFails() async throws {
        let sdk = try FakeReceiptSdk(requests: [lightningPaidRequest()])
        sdk.issueFails = true
        let service = makeService(sdk)
        await service.reconcile()
        XCTAssertEqual(service.statuses, [Self.hash: .failed])

        sdk.readFails = true
        await service.retry(paymentId: Self.hash)

        XCTAssertEqual(service.statuses, [Self.hash: .failed])
    }

    func testDeliveryIsKeptPerIdentity() {
        delivery.markSent(identity: Self.seller, receiptId: "receipt-1")

        XCTAssertTrue(delivery.isSent(identity: Self.seller, receiptId: "receipt-1"))
        XCTAssertFalse(delivery.isSent(identity: Self.otherBuyer, receiptId: "receipt-1"))
    }

    func testSentReceiptsComeBackFromTheWalletBackup() throws {
        delivery.markSent(identity: Self.seller, receiptId: "receipt-1")
        let backup = try XCTUnwrap(delivery.backupSnapshot())

        delivery.reset()
        XCTAssertFalse(delivery.isSent(identity: Self.seller, receiptId: "receipt-1"))
        delivery.restoreBackup(backup)

        XCTAssertTrue(delivery.isSent(identity: Self.seller, receiptId: "receipt-1"))
        XCTAssertFalse(delivery.isSent(identity: Self.otherBuyer, receiptId: "receipt-1"))
    }

    func testReceiptIsIssuedForTheIdentityThatMatchedIt() async throws {
        let sdk = try FakeReceiptSdk(requests: [lightningPaidRequest()])
        let service = makeService(sdk)

        await service.reconcile()

        XCTAssertEqual(sdk.issuedIdentities, [Self.seller])
    }

    func testNothingIsIssuedBeforeThePaymentIsRecorded() async throws {
        let sdk = try FakeReceiptSdk(requests: [lightningPaidRequest()])
        let service = makeService(sdk, received: false)

        await service.reconcile()

        XCTAssertEqual(sdk.issuedCount, 0)
        XCTAssertTrue(service.statuses.isEmpty)
    }

    // MARK: - Fixtures

    private var delivery: PaykitOutboundDeliveryLog!

    override func setUp() {
        super.setUp()
        let suite = "PaykitReceiptServiceTests.\(UUID().uuidString)"
        delivery = PaykitOutboundDeliveryLog(defaults: UserDefaults(suiteName: suite)!)
    }

    private func match(
        _ records: [PaymentRequestRecord],
        lightning: [PaykitRecordedReceive] = [],
        onchain: [PaykitRecordedReceive] = [],
        usdt: [PaykitVerifiedUsdtReceive] = []
    ) -> [PaykitReceiptCandidate] {
        PaykitReceiptMatcher.candidates(
            records: records,
            lightningReceives: Dictionary(uniqueKeysWithValues: lightning.map { ($0.paymentId, $0) }),
            onchainReceives: onchain,
            usdtReceives: usdt,
            network: .regtest
        )
    }

    /// An on-chain receive of `sats`, all paid to `address` unless `outputs` says otherwise.
    private static func onchainReceive(
        sats: UInt64,
        address: String? = nil,
        receivedAt: UInt64? = nil,
        contact: String? = nil,
        outputs: [String: UInt64]? = nil
    ) -> PaykitRecordedReceive {
        let address = address ?? Self.address
        return .bitcoin(
            txid, rail: .onchain, sats: sats, address: address, receivedAt: receivedAt, contact: contact,
            outputs: outputs ?? [address.lowercased(): sats]
        )
    }

    private func makeService(_ sdk: FakeReceiptSdk, received: Bool = true) -> PaykitReceiptService {
        let activity = Activity.lightning(LightningActivity(
            walletId: WalletScope.default, id: Self.hash, txType: .received, status: .succeeded, value: 15000, fee: 0,
            invoice: "invoice", message: "", timestamp: 1, preimage: nil, contact: nil,
            createdAt: nil, updatedAt: nil, seenAt: nil
        ))
        return PaykitReceiptService(sdk: sdk, delivery: delivery, activities: { received ? [activity] : [] }, usdtReceipts: { [] })
    }

    private func lightningPaidRequest() throws -> PaymentRequestRecord {
        try payeeRequest(proofs: [proof(type: "bitcoin-bolt11-preimage", data: Self.preimage, endpoint: Self.bolt11Method)])
    }

    private func proof(type: String, data: String, endpoint: String) throws -> PaymentProofRecord {
        try proof(json: "{\"data\":\"\(data)\",\"type\":\"\(type)\"}", endpoint: endpoint, eventId: "event-1")
    }

    private func proof(json: String, endpoint: String, eventId: String) throws -> PaymentProofRecord {
        try PaymentProofRecord(
            eventId: eventId, outboundMessageId: nil, outboundStatus: nil, streamItemId: 2,
            paymentReference: PaymentReference(text: "order-42"), billingPeriod: nil, paymentAppId: "bitkit",
            paymentEndpointIdentifier: endpoint, allowanceId: nil, conversionQuoteId: nil,
            proof: PrivateJsonObject(text: json), recordedAt: "2027-01-15T08:01:00Z"
        )
    }

    private func payeeRequest(
        counterparty: String = buyer,
        requestId: String = requestId,
        role: PaymentRequestLocalRole = .payee,
        proofs: [PaymentProofRecord] = [],
        endpoints: [String: String]? = nil,
        proposedAt: String? = nil
    ) throws -> PaymentRequestRecord {
        try PaymentRequestRecord(
            counterparty: counterparty,
            paymentRequestId: requestId,
            localRole: role,
            state: .proofSubmitted,
            proposalStreamItemId: 1,
            proposalOutboundMessageId: nil,
            proposalOutboundStatus: nil,
            proposalEventId: "650e8400-e29b-41d4-a716-446655440000",
            proposalAppId: "bitkit",
            proposalRecordedAt: proposedAt,
            payerAppId: nil,
            executionClaimAppId: nil,
            terms: PaymentRequestTerms(
                amount: PaymentRequestAmount(value: "0.00015", asset: "btc"),
                paymentReference: PaymentReference(text: "order-42"),
                proposalExpiresAt: nil,
                recurrence: nil,
                acceptedPaymentEndpointIdentifiers: [Self.onchainMethod, Self.taprootMethod, Self.bolt11Method],
                paymentEndpoints: endpoints,
                requiredAppId: "bitkit",
                conversion: nil,
                paymentDeadline: nil,
                metadata: PrivateJsonObject(text: "{}")
            ),
            acceptedEventId: nil,
            acceptedOutboundStatus: nil,
            acceptanceRecordedAt: nil,
            rejectedEventId: nil,
            rejectedOutboundStatus: nil,
            canceledEventId: nil,
            canceledOutboundStatus: nil,
            conversionQuotes: [],
            paymentProofs: proofs,
            lastStreamItemId: 1,
            lastOutboundMessageId: nil,
            lastOutboundStatus: nil,
            lastEventAt: "2027-01-15T08:00:00Z",
            invalidReason: nil
        )
    }
}

private final class FakeReceiptSdk: PaykitReceiptSdk, @unchecked Sendable {
    private let requests: [PaymentRequestRecord]
    var issued: [String: ReceiptIssuanceView] = [:]
    enum DrainOutcome { case sent, failed, retryable, none, unreachable }

    var issueFails = false
    var readFails = false
    var drainOutcome = DrainOutcome.sent
    private(set) var issuedCount = 0
    private(set) var issuedIdentities: [String] = []
    var drainedCounterparties: [String] = []
    var onDrain: (@MainActor () -> Void)?

    init(requests: [PaymentRequestRecord]) {
        self.requests = requests
    }

    func identityStatus(priority _: PaykitSdkOperationLock.Priority) async throws -> IdentityStatus? {
        IdentityStatus(
            publicKey: "pubkyc3mduedw686dysw8ndr5c1dyry5h8k6i8hzbbmx9gf9k43zq4s9o",
            capability: .privateLinkCapable
        )
    }

    func sharedPaymentRequests(priority _: PaykitSdkOperationLock.Priority) async throws -> [PaymentRequestRecord] {
        requests
    }

    func issueReceipt(
        counterparty: String,
        draft: ReceiptDraft,
        expectedIdentity: String,
        priority _: PaykitSdkOperationLock.Priority
    ) async throws -> ReceiptIssuanceView {
        issuedCount += 1
        issuedIdentities.append(expectedIdentity)
        if issueFails {
            throw URLError(.notConnectedToInternet)
        }
        let receiptId = try XCTUnwrap(draft.receiptId)
        let view = ReceiptIssuanceView(
            counterparty: counterparty, appId: "bitkit", receiptId: receiptId, receiptAccessEventId: "access-1",
            paymentReference: draft.paymentReference, paymentRequestId: draft.paymentRequestId, billingPeriod: draft.billingPeriod,
            paymentEndpointIdentifier: draft.paymentEndpointIdentifier, amount: draft.amount, status: .accessQueued,
            outboundMessageId: 7, createdAt: "2027-01-15T08:02:00Z", updatedAt: "2027-01-15T08:02:00Z",
            storedAt: "2027-01-15T08:02:00Z", accessQueuedAt: "2027-01-15T08:02:00Z", lastError: nil
        )
        if issued[receiptId] == nil {
            issued[receiptId] = view
        }
        return view
    }

    func deliverAll(_ status: ReceiptIssuanceStatus) {
        for (id, view) in issued where view.status == .accessQueued {
            issued[id]?.status = status
        }
    }

    func issuedReceipts(priority _: PaykitSdkOperationLock.Priority) async throws -> [ReceiptIssuanceView] {
        if readFails {
            throw URLError(.notConnectedToInternet)
        }
        return Array(issued.values)
    }

    func processOutboundPrivateMessages(
        counterparty: String,
        priority _: PaykitSdkOperationLock.Priority,
        expectedIdentity _: String?
    ) async throws -> OutboundPrivateSendReport {
        drainedCounterparties.append(counterparty)
        if drainOutcome == .unreachable {
            throw URLError(.cannotConnectToHost)
        }
        switch drainOutcome {
        case .sent: deliverAll(.accessSent)
        case .failed: deliverAll(.accessFailed)
        case .retryable:
            for (id, view) in issued where view.status == .accessQueued {
                issued[id]?.lastError = "peer unreachable"
            }
        case .none, .unreachable: break
        }
        if let onDrain {
            await onDrain()
        }
        let failure = OutboundPrivateSendFailure(outboundMessageId: 7, error: PrivateOperationError(noPointer: .init()))
        return OutboundPrivateSendReport(
            attempted: drainOutcome == .none ? [] : [7],
            sent: drainOutcome == .sent ? [7] : [],
            failed: [.failed, .retryable].contains(drainOutcome) ? [failure] : [],
            reservationCleanupFailures: [],
            recoveryMarkerFailures: []
        )
    }
}
