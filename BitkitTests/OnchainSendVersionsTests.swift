@testable import Bitkit
import CryptoKit
import XCTest

/// What each version of a payment pays and spends: in the journal, and in the backup both apps read. The Android app
/// reads the same file.
final class OnchainSendVersionsTests: XCTestCase {
    private typealias Wire = PaykitPaymentStateBackup.ActiveOnchainAttempt

    private let coinA = OnchainOutpoint(txid: String(repeating: "11", count: 32), vout: 0)
    private let coinB = OnchainOutpoint(txid: String(repeating: "22", count: 32), vout: 1)
    private let first = String(repeating: "ab", count: 32)
    private let smaller = String(repeating: "cd", count: 32)

    // MARK: - Backup

    private func golden() throws -> Data {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/active-onchain-attempt-versions-golden.json")
        let data = try Data(contentsOf: url)
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(digest, "9f004c1b5c9a7166da25b07c8da0e6add6140e9ae49188c9f58a19f2f74ca667")
        return data
    }

    /// The attempt of the shared file, read as part of the whole backup, with `fields` changed and `removed` taken out.
    private func wire(_ fields: [String: Any] = [:], without removed: [String] = []) throws -> Wire {
        var root = try XCTUnwrap(JSONSerialization.jsonObject(with: golden()) as? [String: Any])
        var state = try XCTUnwrap(root["paykitPaymentState"] as? [String: Any])
        var attempt = try XCTUnwrap(state["activeOnchainAttempt"] as? [String: Any])
        for (name, value) in fields {
            attempt[name] = value
        }
        for name in removed {
            attempt[name] = nil
        }
        state["activeOnchainAttempt"] = attempt
        root["paykitPaymentState"] = state
        let backup = try JSONDecoder().decode(WalletBackupV1.self, from: JSONSerialization.data(withJSONObject: root))
        return try XCTUnwrap(backup.paykitPaymentState?.activeOnchainAttempt)
    }

    private func restored(_ fields: [String: Any] = [:], without removed: [String] = []) throws -> OnchainSendAttempt {
        let wire = try wire(fields, without: removed)
        return try wire.restored(wallet: wire.wallet, proofs: []).0
    }

    private func json(_ text: String) throws -> Any {
        try JSONSerialization.jsonObject(with: Data(text.utf8), options: .fragmentsAllowed)
    }

    func testTheSharedFileKeepsWhatEachVersionPaysAndSpends() throws {
        let attempt = try restored()
        XCTAssertFalse(attempt.hasFixedAmount)
        XCTAssertEqual(attempt.amountSats, 100_000)
        XCTAssertEqual(attempt.amount(of: first), 100_000)
        XCTAssertEqual(attempt.amount(of: smaller), 99000)
        XCTAssertEqual(attempt.newestAmountSats, 99000)
        XCTAssertEqual(attempt.settledAmountSats, 99000)
        XCTAssertEqual(attempt.inputs(of: first), [coinA, coinB])
        XCTAssertEqual(attempt.inputs(of: smaller), [coinA])

        let written = try JSONSerialization.jsonObject(with: JSONEncoder().encode(Wire(attempt, wallet: wire().wallet))) as? [String: Any]
        let shared = try JSONSerialization.jsonObject(with: golden()) as? [String: Any]
        let expected = try XCTUnwrap((shared?["paykitPaymentState"] as? [String: Any])?["activeOnchainAttempt"] as? [String: Any])
        for name in ["isAmountFixed", "candidateAmounts", "candidateInputs", "candidateTxids", "amountSats", "originalInputs", "version"] {
            XCTAssertNotNil(expected[name], name)
            XCTAssertEqual(written?[name] as? NSObject, expected[name] as? NSObject, name)
        }
    }

    /// The fields of version 3.2.1, which knows nothing of the versions.
    private struct ReleasedAttempt: Decodable {
        let version: Int
        let amountSats: String
        let feeRateSatsPerVByte: String
        let originalInputs: [PaykitPaymentStateBackup.ActiveOnchainAttempt.Input]?
        let candidateTxids: [String]
        let candidateFeeRates: [String: String]?
        let candidateMiningFees: [String: String]?
    }

    func testVersion321ReadsTheRecordAndFindsARateForEveryLaterVersion() throws {
        let old = try JSONDecoder().decode(ReleasedAttempt.self, from: JSONEncoder().encode(wire()))
        XCTAssertEqual(old.version, 1)
        XCTAssertTrue(old.candidateTxids.dropFirst().allSatisfy { old.candidateFeeRates?[$0] != nil })
        XCTAssertEqual(old.candidateFeeRates?[first], old.feeRateSatsPerVByte)
        XCTAssertEqual(old.candidateMiningFees?[smaller], "440")
        XCTAssertEqual(old.amountSats, "100000")
        XCTAssertEqual(old.originalInputs?.count, 2)
    }

    func testAnAttemptOfAnOlderAppPaysOneAmountAndSpendsEveryOriginalCoin() throws {
        let attempt = try restored(without: ["isAmountFixed", "candidateAmounts", "candidateInputs"])
        XCTAssertEqual(attempt.amount(of: smaller), 100_000)
        XCTAssertEqual(attempt.newestAmountSats, 100_000)
        XCTAssertEqual(attempt.inputs(of: smaller), [coinA, coinB])
        XCTAssertNil(attempt.amount(of: String(repeating: "ef", count: 32)), "A transaction that is no version of the payment")
        XCTAssertFalse(attempt.hasFixedAmount)
        let again = try Wire(attempt, wallet: wire().wallet)
        XCTAssertNil(again.candidateAmounts)
        XCTAssertNil(again.candidateInputs)
        XCTAssertNil(again.isAmountFixed)
    }

    func testAWrongAmountMakesOnlyThatVersionUnknown() throws {
        let wrong = [
            "7", "[]", "null", "{}", "{\"\(smaller)\": \"0\"}", "{\"\(smaller)\": \"100001\"}", "{\"\(smaller)\": 99000}",
            "{\"\(smaller)\": null}", "{\"\(smaller)\": \"-1\"}", "{\"\(smaller)\": \"099\"}", "{\"\(smaller)\": {}}",
        ]
        for text in wrong {
            let attempt = try restored(["candidateAmounts": json(text)])
            XCTAssertNil(attempt.amount(of: smaller), text)
            XCTAssertEqual(attempt.inputs(of: smaller), [coinA], text)
        }
        let other = String(repeating: "ef", count: 32)
        let attempt = try restored(["candidateAmounts": [other: "5", smaller: "99000"]])
        XCTAssertNil(attempt.amount(of: other))
        XCTAssertEqual(attempt.amount(of: smaller), 99000)
    }

    func testWrongInputsMakeOnlyThatVersionUnknown() throws {
        let coin = "{\"txid\": \"\(coinA.txid)\", \"vout\": \"0\"}"
        let wrong = [
            "7", "[]", "null", "{}", "{\"\(smaller)\": []}", "{\"\(smaller)\": [\(coin), \(coin)]}", "{\"\(smaller)\": \(coin)}",
            "{\"\(smaller)\": [{\"txid\": \"\(coinA.txid)\", \"vout\": 0}]}", "{\"\(smaller)\": [{\"txid\": \"\(coinA.txid)\"}]}",
            "{\"\(smaller)\": [{\"txid\": \"xy\", \"vout\": \"0\"}]}",
            "{\"\(smaller)\": [{\"txid\": \"\(coinA.txid)\", \"vout\": \"4294967296\"}]}",
        ]
        for text in wrong {
            let attempt = try restored(["candidateInputs": json(text)])
            XCTAssertNil(attempt.inputs(of: smaller), text)
            XCTAssertEqual(attempt.amount(of: smaller), 99000, text)
        }
    }

    func testVersionsThatCouldNotBeReadStayUnknownInTheNextBackup() throws {
        let wallet = try wire().wallet
        let attempt = try restored(["candidateInputs": [String: Any]()], without: ["isAmountFixed", "candidateAmounts"])
        let again = try Wire(attempt, wallet: wallet).restored(wallet: wallet, proofs: []).0
        XCTAssertNil(again.inputs(of: smaller))
        XCTAssertNil(again.amount(of: smaller))
        XCTAssertEqual(again, attempt)
    }

    func testAFixedAmountThatCannotBeReadCountsAsFixed() throws {
        for text in ["\"false\"", "0", "{}", "[]", "true"] {
            XCTAssertTrue(try restored(["isAmountFixed": json(text)]).hasFixedAmount, text)
        }
        XCTAssertFalse(try restored(["isAmountFixed": false]).hasFixedAmount)
        XCTAssertFalse(try restored(["isAmountFixed": NSNull()]).hasFixedAmount)
    }

    // MARK: - Journal

    private func attempt(isMaxAmount: Bool = true, versions: [String]? = nil) -> OnchainSendAttempt {
        let versions = versions ?? [first]
        var attempt = OnchainSendAttempt(
            id: UUID(), walletId: OnchainSendAttemptService.walletId(index: 0), requestId: nil, orderId: nil, address: "bcrt1qoriginal",
            amountSats: 100_000, isMaxAmount: isMaxAmount, status: .unknown, txid: versions.last
        )
        attempt.recoveryContext = OnchainSendRecoveryContext(
            inputs: [coinA, coinB], satsPerVbyte: 2, paymentIdentity: nil, candidateTxids: versions,
            candidateFeeRates: Dictionary(uniqueKeysWithValues: versions.map { ($0, 2) })
        )
        return attempt
    }

    private func version(_ txid: String, sats: UInt64, inputs: [OnchainOutpoint]) -> Bitkit.PreparedOnchainSend {
        Bitkit.PreparedOnchainSend(txid: txid, inputs: inputs, recipientAmountSats: sats, broadcast: { .unknown(txid: txid) })
    }

    func testOnlyAPaymentOfEverythingIsNotFixed() {
        var old = attempt()
        XCTAssertFalse(old.hasFixedAmount)
        old.sparkFunding = true
        XCTAssertTrue(old.hasFixedAmount, "A transfer to Spending never gets smaller")
        XCTAssertTrue(attempt(isMaxAmount: false).hasFixedAmount)
        var marked = attempt()
        marked.isAmountFixed = true
        XCTAssertTrue(marked.hasFixedAmount)
        let request = PaykitPaymentRequest.ID(paymentRequestId: "request", counterparty: "merchant", billingPeriodStartsAt: nil)
        for (requestId, orderId) in [(request, nil), (nil, "order")] as [(PaykitPaymentRequest.ID?, String?)] {
            var other = OnchainSendAttempt(
                id: UUID(), walletId: old.walletId, requestId: requestId, orderId: orderId, address: old.address, amountSats: 1,
                isMaxAmount: true, status: .unknown
            )
            other.isAmountFixed = false
            XCTAssertTrue(other.hasFixedAmount)
        }
    }

    func testTheFirstVersionKeptInAnOlderAttemptLeavesOnlyLaterInputsUnknown() {
        let third = String(repeating: "ef", count: 32)
        var old = attempt(versions: [first, smaller])
        old.keepVersion(version(third, sats: 90000, inputs: [coinA]))
        old.recoveryContext?.candidateTxids.append(third)
        XCTAssertEqual([first, smaller, third].map { old.amount(of: $0) }, [100_000, 100_000, 90000])
        XCTAssertEqual(old.inputs(of: first), [coinA, coinB])
        XCTAssertNil(old.inputs(of: smaller), "A bump of an older app may have added a coin")
        XCTAssertEqual(old.inputs(of: smaller, stored: [coinA, coinB]), [coinA, coinB])
        XCTAssertEqual(old.inputs(of: third), [coinA])
        XCTAssertEqual(old.newestAmountSats, 90000)
    }

    func testInputsThatDifferFromTheWalletsAreUnknown() {
        var kept = attempt()
        kept.recoveryContext?.candidateInputs = [first: [coinA]]
        XCTAssertEqual(kept.inputs(of: first, stored: [coinA]), [coinA])
        XCTAssertEqual(kept.inputs(of: first, stored: []), [coinA])
        XCTAssertNil(kept.inputs(of: first, stored: [coinA, coinB]))
        XCTAssertEqual(attempt().inputs(of: first, stored: [coinB]), [coinB], "The wallet's own record goes before the assumption")
    }

    func testOnlyAPaymentOfEverythingCanHaveANewestVersionOfUnknownAmount() {
        for isMaxAmount in [true, false] {
            var kept = attempt(isMaxAmount: isMaxAmount, versions: [first, smaller])
            kept.recoveryContext?.candidateAmounts = [first: 100_000]
            XCTAssertEqual(kept.newestAmountSats, isMaxAmount ? nil : 100_000)
        }
    }

    func testASendKeepsWhatItPaysAndSpendsAndWhetherItsAmountIsFixed() async throws {
        for isMaxAmount in [true, false] {
            let store = MemoryAttemptStore()
            let node = PreparedAttemptNodeMock()
            node.inputs = [coinA]
            _ = try await OnchainSendAttemptService(store: store).send(
                using: node, address: "bcrt1qoriginal", amountSats: 1234, satsPerVbyte: 2, utxosToSpend: nil, isMaxAmount: isMaxAmount
            )
            let saved = try XCTUnwrap(store.snapshot().first)
            XCTAssertEqual(saved.isAmountFixed, !isMaxAmount)
            XCTAssertEqual(saved.recoveryContext?.candidateAmounts, [node.txid: 1234])
            XCTAssertEqual(saved.recoveryContext?.candidateInputs, [node.txid: [coinA]])
        }
        let request = PaykitPaymentRequest.ID(paymentRequestId: "request", counterparty: "merchant", billingPeriodStartsAt: nil)
        for (requestId, orderId, isFunding) in [(request, nil, false), (nil, "order", false), (nil, nil, true)]
            as [(PaykitPaymentRequest.ID?, String?, Bool)]
        {
            let store = MemoryAttemptStore()
            _ = try await OnchainSendAttemptService(store: store).admit(
                walletId: OnchainSendAttemptService.walletId(index: 0), requestId: requestId, orderId: orderId, address: "a", amountSats: 1,
                isMaxAmount: true, isSparkFunding: isFunding
            )
            XCTAssertEqual(store.snapshot().first?.isAmountFixed, true)
        }
    }

    func testARetryIsKeptAsAVersionAndACancelledOneLeavesTheAttemptAsItWas() async throws {
        let old = attempt(isMaxAmount: false)
        let context = OnchainSendPendingContext(attemptId: old.id, walletId: old.walletId, txid: old.txid)
        for isCancelled in [true, false] {
            let store = MemoryAttemptStore()
            try store.save([old])
            let node = PreparedAttemptNodeMock()
            node.txid = smaller
            node.amount = 100_000
            node.inputs = [coinA, coinB]
            let service = OnchainSendAttemptService(store: store)
            _ = try? await service.retrySamePayment(using: node, context: context, satsPerVbyte: 4) { _, _ in
                if isCancelled {
                    throw CancellationError()
                }
            }
            let saved = try XCTUnwrap(store.snapshot().first)
            XCTAssertEqual(node.broadcasts, isCancelled ? 0 : 1)
            XCTAssertEqual(saved.recoveryContext?.candidateAmounts, isCancelled ? nil : [first: 100_000, smaller: 100_000])
            XCTAssertEqual(saved.recoveryContext?.candidateInputs, isCancelled ? nil : [first: [coinA, coinB], smaller: [coinA, coinB]])
        }
    }

    func testALiveAttemptIsTheSameAsItsBackupOfAnOlderApp() async throws {
        let store = MemoryAttemptStore()
        var live = attempt()
        live.isAmountFixed = false
        live.recoveryContext?.candidateAmounts = [first: 100_000]
        live.recoveryContext?.candidateInputs = [first: [coinA, coinB]]
        try store.save([live])
        var incoming = live
        incoming.forgetVersionDetails()
        try await OnchainSendAttemptService(store: store).restoreBackup(incoming)
        XCTAssertEqual(store.snapshot(), [live], "The live attempt keeps its details")
    }
}
