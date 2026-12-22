@testable import Bitkit
import CryptoKit
import VssRustClientFfi
import XCTest

/// The unresolved on-chain send in the wallet backup, against the record Bitkit has always written on both platforms.
final class OnchainSendAttemptBackupTests: XCTestCase {
    static let activeAttemptGolden = Data(#"""
    {
      "version": 1,
      "createdAt": 1791234000000,
      "transfers": [],
      "paykitPaymentState": {
        "subscriptions": {},
        "pendingProofs": [
          {
            "identity": "pubkyzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzz",
            "requestId": {
              "paymentRequestId": "550e8400-e29b-41d4-a716-446655440000",
              "counterparty": "pubkyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyy",
              "billingPeriodStartsAt": null
            },
            "paymentEndpointIdentifier": "btc-regtest-p2wpkh",
            "paymentAppId": "bitkit",
            "kind": "bitcoin-onchain-txid",
            "paymentStarted": true,
            "paymentIdentifier": "abababababababababababababababababababababababababababababababab",
            "proofData": null,
            "billingPeriod": null,
            "onchainAddress": "bcrt1qoriginal",
            "onchainAmountSats": 1234,
            "onchainWalletId": null,
            "onchainMatchingTransactionIdsBeforeAttempt": [],
            "onchainAcceptanceVerified": false
          }
        ],
        "activeOnchainAttempt": {
          "version": 1,
          "wallet": {
            "kind": "software",
            "network": "regtest",
            "binding": "fe843546f607f38ba7b1e8fe479c3103139ebea5b83628cbaa465e41cf6cb6c0",
            "sourceIndex": "0"
          },
          "attemptId": "550e8400-e29b-41d4-a716-446655440001",
          "requestId": {
            "paymentRequestId": "550e8400-e29b-41d4-a716-446655440000",
            "counterparty": "pubkyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyy",
            "billingPeriodStartsAt": null
          },
          "orderId": null,
          "payerIdentity": "pubkyzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzz",
          "address": "bcrt1qoriginal",
          "amountSats": "1234",
          "isMaxAmount": false,
          "status": "unknown",
          "txid": "cdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcd",
          "rejectionReason": null,
          "originalInputs": [
            {
              "txid": "efefefefefefefefefefefefefefefefefefefefefefefefefefefefefefefef",
              "vout": "4294967295"
            }
          ],
          "candidateTxids": [
            "abababababababababababababababababababababababababababababababab",
            "cdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcd"
          ],
          "feeRateSatsPerVByte": "2",
          "followup": {
            "feeSats": "123",
            "tags": [
              "original tag"
            ],
            "contact": "pubkyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyy",
            "createdAtMillis": "1791234000000",
            "channelId": null
          },
          "transfer": null
        }
      }
    }
    """#.utf8) + Data([10])

    static func completeAttemptGolden() throws -> Data {
        var envelope = try XCTUnwrap(JSONSerialization.jsonObject(with: activeAttemptGolden) as? [String: Any])
        var state = try XCTUnwrap(envelope["paykitPaymentState"] as? [String: Any])
        var attempt = try XCTUnwrap(state["activeOnchainAttempt"] as? [String: Any])
        attempt["candidateFeeRates"] = [String(repeating: "ab", count: 32): "2", String(repeating: "cd", count: 32): "4"]
        state["activeOnchainAttempt"] = attempt
        envelope["paykitPaymentState"] = state
        return try JSONSerialization.data(withJSONObject: envelope)
    }

    static let goldenBinding = "fe843546f607f38ba7b1e8fe479c3103139ebea5b83628cbaa465e41cf6cb6c0"

    static func goldenWallet(index: Int = 2) -> OnchainSendAttemptBackup.Wallet {
        .init(kind: "software", network: "regtest", binding: goldenBinding, sourceIndex: String(index))
    }

    func testWalletEnvelopePreservesCoreRecoveryData() throws {
        let fixture = #"{"version":1,"createdAt":1,"transfers":[],"usdtWallet":"{\"identity\":\"42161:wallet\",\"transfers\":[]}"}"#
        let decoded = try JSONDecoder().decode(WalletBackupV1.self, from: Data(fixture.utf8))
        XCTAssertEqual(decoded.usdtWallet, #"{"identity":"42161:wallet","transfers":[]}"#)
        let encoded = try JSONEncoder().encode(decoded)
        XCTAssertEqual(try JSONDecoder().decode(WalletBackupV1.self, from: encoded).usdtWallet, decoded.usdtWallet)
        let withoutUsdt = #"{"version":1,"createdAt":1,"transfers":[]}"#
        XCTAssertNil(try JSONDecoder().decode(WalletBackupV1.self, from: Data(withoutUsdt.utf8)).usdtWallet)
    }

    func testSharedBackupBindingUsesActualVssDerivationAndNetworkNames() throws {
        let mnemonic = Array(repeating: "abandon", count: 11).joined(separator: " ") + " about"
        var bindings: [String: String] = [:]
        for network in ["bitcoin", "testnet", "signet", "regtest"] {
            let storeId = try vssDeriveStoreId(prefix: "bitkit_v1_" + network, mnemonic: mnemonic, passphrase: nil)
            let binding = SHA256.hash(data: Data(storeId.utf8)).map { String(format: "%02x", $0) }.joined()
            bindings[network] = binding
        }
        XCTAssertEqual(bindings, [
            "bitcoin": "28f258542d91310274942356e7777d8978bac6dbd3fadbfbfe5d663b19f1f6c5",
            "testnet": "0ce1e7952991cf5ce84bfa135dbc194b3d55a7f2fc69807091c4ca1d6eaac809",
            "signet": "966319adba79fb70afbf6eb1c7bde0cf93433e08d6f2f832c30467b812005fbe",
            "regtest": "fe843546f607f38ba7b1e8fe479c3103139ebea5b83628cbaa465e41cf6cb6c0",
        ])
        XCTAssertEqual(Env.vssStoreIdPrefix, "bitkit_v1_" + Env.networkName)
    }

    func testSharedGoldenRestoreRemapsOnlyOriginalWalletAndResetsLocalFollowup() throws {
        let digest = SHA256.hash(data: Self.activeAttemptGolden).map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(digest, "42bd135dbc91aa0b2004f2633f6f8b28c46dddf8da3c6f949cf2ff036c07e0a6")
        let envelope = try JSONDecoder().decode(WalletBackupV1.self, from: Self.completeAttemptGolden())
        let state = try XCTUnwrap(envelope.paykitPaymentState)
        let wire = try XCTUnwrap(state.activeOnchainAttempt)
        let restored = try wire.restored(wallet: Self.goldenWallet())
        XCTAssertEqual(restored.walletId, "node:regtest:" + WalletScope.default + ":2")
        XCTAssertEqual(restored.recoveryContext?.candidateTxids, [String(repeating: "ab", count: 32), String(repeating: "cd", count: 32)])
        XCTAssertEqual(restored.recoveryContext?.inputs.first?.vout, UInt32.max)
        XCTAssertEqual(restored.amountSats, 1234)
        XCTAssertFalse(restored.localFollowupComplete)
        XCTAssertFalse(restored.canRetrySamePayment, "A request's send is only released, never paid again")
        let remappedWire = try OnchainSendAttemptBackup(restored, wallet: Self.goldenWallet())
        let again = try remappedWire.restored(wallet: Self.goldenWallet())
        XCTAssertEqual(again, restored)
    }

    func testSharedGoldenRejectsWrongWalletNetworkAndMalformedReceipt() throws {
        let envelope = try JSONDecoder().decode(WalletBackupV1.self, from: Self.completeAttemptGolden())
        let state = try XCTUnwrap(envelope.paykitPaymentState)
        let wire = try XCTUnwrap(state.activeOnchainAttempt)
        for destination in [
            OnchainSendAttemptBackup.Wallet(
                kind: "software",
                network: "regtest",
                binding: String(repeating: "a", count: 64),
                sourceIndex: "2"
            ),
            .init(kind: "software", network: "bitcoin", binding: Self.goldenBinding, sourceIndex: "2"),
            .init(kind: "software", network: "regtest", binding: Self.goldenBinding, sourceIndex: "-1"),
        ] {
            XCTAssertThrowsError(try wire.restored(wallet: destination))
        }
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(wire)) as? [String: Any])
        for patch: [String: Any] in [
            ["amountSats": "18446744073709551616"], ["amountSats": "01"], ["feeRateSatsPerVByte": "4294967296"],
            ["candidateTxids": [String(repeating: "ab", count: 32), String(repeating: "ab", count: 32)]],
            ["txid": String(repeating: "ef", count: 32)], ["version": 2],
        ] {
            let bad = try JSONDecoder().decode(OnchainSendAttemptBackup.self,
                                               from: JSONSerialization.data(withJSONObject: object.merging(patch) { _, new in new }))
            XCTAssertThrowsError(try bad.restored(wallet: Self.goldenWallet()))
        }
    }

    func testRestoredCandidateFeesAndTransferAmountAreConsistent() throws {
        let envelope = try JSONDecoder().decode(WalletBackupV1.self, from: Self.completeAttemptGolden())
        let wire = try XCTUnwrap(envelope.paykitPaymentState?.activeOnchainAttempt)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(wire)) as? [String: Any])
        let original = try XCTUnwrap(wire.candidateTxids.first)
        let successor = try XCTUnwrap(wire.candidateTxids.last)
        let later = String(repeating: "12", count: 32)
        object["requestId"] = nil
        object["payerIdentity"] = nil
        object["txid"] = original
        object["candidateTxids"] = [original, successor, later]
        func restored(_ fields: [String: Any]) throws -> OnchainSendAttempt {
            let backup = try JSONDecoder().decode(OnchainSendAttemptBackup.self,
                                                  from: JSONSerialization.data(withJSONObject: fields))
            return try backup.restored(wallet: Self.goldenWallet())
        }
        for status in ["pending", "unknown", "rejected", "accepted"] {
            object["status"] = status
            for rates: [String: String]? in [nil, [:], [successor: "4"], [later: "5"],
                                             [original: "3", successor: "4", later: "5"]]
            {
                object["candidateFeeRates"] = rates
                XCTAssertThrowsError(try restored(object))
            }
            for rates in [[successor: "4", later: "5"], [original: "2", successor: "4", later: "5"]] {
                object["candidateFeeRates"] = rates
                let attempt = try restored(object)
                XCTAssertEqual(attempt.recoveryContext?.feeRate(for: original), 2)
                XCTAssertEqual(attempt.recoveryContext?.feeRate(for: successor), 4)
                XCTAssertEqual(attempt.recoveryContext?.feeRate(for: later), 5)
            }
        }
        object["status"] = "unknown"
        object["orderId"] = "original-order"
        object["transfer"] = ["txTotalSats": "2000", "preTransferOnchainSats": "3000",
                              "originalOrderClientBalanceSats": "900", "originalOrderFeeSats": "1000"]
        for amount in ["999", "1001", "1234"] {
            object["amountSats"] = amount
            XCTAssertThrowsError(try restored(object))
        }
        object["amountSats"] = "1000"
        var understated = object
        understated["transfer"] = ["txTotalSats": "1", "preTransferOnchainSats": "3000",
                                   "originalOrderClientBalanceSats": "900", "originalOrderFeeSats": "1000"]
        XCTAssertThrowsError(try restored(understated))
        let attempt = try restored(object)
        XCTAssertEqual(attempt.amountSats, 1000)
        XCTAssertEqual(attempt.transferContext?.originalOrderFeeSats, attempt.amountSats)
    }

    func testSendAllFundingBackupPreservesActualAmountAndOriginalOrderTerms() throws {
        let envelope = try JSONDecoder().decode(WalletBackupV1.self, from: Self.completeAttemptGolden())
        let wire = try XCTUnwrap(envelope.paykitPaymentState?.activeOnchainAttempt)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(wire)) as? [String: Any])
        object["requestId"] = nil
        object["payerIdentity"] = nil
        object["orderId"] = "original-order"
        object["isMaxAmount"] = true
        object["amountSats"] = "99500"
        object["transfer"] = ["txTotalSats": "100000", "preTransferOnchainSats": "100000",
                              "originalOrderClientBalanceSats": "97000", "originalOrderFeeSats": "99000"]
        func restored(_ fields: [String: Any]) throws -> OnchainSendAttempt {
            let backup = try JSONDecoder().decode(OnchainSendAttemptBackup.self,
                                                  from: JSONSerialization.data(withJSONObject: fields))
            return try backup.restored(wallet: Self.goldenWallet())
        }
        for status in ["pending", "unknown", "rejected", "accepted"] {
            object["status"] = status
            let attempt = try restored(object)
            XCTAssertEqual(attempt.amountSats, 99500)
            XCTAssertEqual(attempt.transferContext?.originalOrderFeeSats, 99000)
            let encoded = try OnchainSendAttemptBackup(attempt, wallet: Self.goldenWallet())
            let roundTrip = try encoded.restored(wallet: Self.goldenWallet())
            XCTAssertEqual(roundTrip.amountSats, 99500)
            XCTAssertEqual(roundTrip.transferContext, attempt.transferContext)
        }
        for amount in ["98999", "100001"] {
            object["amountSats"] = amount
            XCTAssertThrowsError(try restored(object))
        }
        object["amountSats"] = "99500"
        object["isMaxAmount"] = false
        XCTAssertThrowsError(try restored(object))
    }

    func testSparkFundingBackupKeepsItsTransferFlag() throws {
        let envelope = try JSONDecoder().decode(WalletBackupV1.self, from: Self.completeAttemptGolden())
        let wire = try XCTUnwrap(envelope.paykitPaymentState?.activeOnchainAttempt)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(wire)) as? [String: Any])
        object["requestId"] = nil
        object["payerIdentity"] = nil
        object["status"] = "pending"
        let plain = try JSONDecoder().decode(OnchainSendAttemptBackup.self,
                                             from: JSONSerialization.data(withJSONObject: object))
        var funding = try plain.restored(wallet: Self.goldenWallet())
        XCTAssertFalse(funding.isSparkFunding)
        funding.sparkFunding = true

        let backup = try OnchainSendAttemptBackup(funding, wallet: Self.goldenWallet())
        let decoded = try JSONDecoder().decode(OnchainSendAttemptBackup.self, from: JSONEncoder().encode(backup))

        XCTAssertTrue(try decoded.restored(wallet: Self.goldenWallet()).isSparkFunding)
    }

    func testAnAndroidBackupTellsWhichPaykitPaymentItsSendIs() throws {
        let envelope = try JSONDecoder().decode(WalletBackupV1.self, from: Self.completeAttemptGolden())
        let wire = try XCTUnwrap(envelope.paykitPaymentState?.activeOnchainAttempt)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(wire)) as? [String: Any])
        object["requestId"] = nil
        object["payerIdentity"] = nil
        let ordinary = try JSONDecoder().decode(OnchainSendAttemptBackup.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertNil(try ordinary.restored(wallet: Self.goldenWallet()).requestId)

        object["paykitAttemptId"] = "attempt"
        let paykit = try JSONDecoder().decode(OnchainSendAttemptBackup.self, from: JSONSerialization.data(withJSONObject: object))
        let restored = try paykit.restored(wallet: Self.goldenWallet())
        XCTAssertEqual(restored.paykitAttemptId, "attempt")
        XCTAssertEqual(try OnchainSendAttemptBackup(restored, wallet: Self.goldenWallet()).restored(wallet: Self.goldenWallet()), restored)
    }

    func testCandidateFeeRatesRoundtripAndRejectForeignOrMalformedRates() throws {
        let envelope = try JSONDecoder().decode(WalletBackupV1.self, from: Self.completeAttemptGolden())
        let state = try XCTUnwrap(envelope.paykitPaymentState)
        let wire = try XCTUnwrap(state.activeOnchainAttempt)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(wire)) as? [String: Any])
        let original = String(repeating: "ab", count: 32)
        let successor = String(repeating: "cd", count: 32)
        var patched = object
        patched["candidateFeeRates"] = [original: "2", successor: "4"]
        let current = try JSONDecoder().decode(OnchainSendAttemptBackup.self,
                                               from: JSONSerialization.data(withJSONObject: patched))
        let restored = try current.restored(wallet: Self.goldenWallet())
        XCTAssertEqual(restored.recoveryContext?.feeRate(for: original), 2)
        XCTAssertEqual(restored.recoveryContext?.feeRate(for: successor), 4)
        let again = try OnchainSendAttemptBackup(restored, wallet: Self.goldenWallet())
        XCTAssertEqual(again.candidateFeeRates, [original: "2", successor: "4"])
        let incomplete = try JSONDecoder().decode(WalletBackupV1.self, from: Self.activeAttemptGolden)
        XCTAssertThrowsError(try XCTUnwrap(incomplete.paykitPaymentState?.activeOnchainAttempt)
            .restored(wallet: Self.goldenWallet()))
        for values in [[successor: "0"], [successor: "4294967296"], [successor: "01"], [String(repeating: "ef", count: 32): "4"],
                       [successor.uppercased(): "4"]]
        {
            patched["candidateFeeRates"] = values
            let bad = try JSONDecoder().decode(OnchainSendAttemptBackup.self,
                                               from: JSONSerialization.data(withJSONObject: patched))
            XCTAssertThrowsError(try bad.restored(wallet: Self.goldenWallet()))
        }
    }

    func testAcceptedSuccessorBackupRequiresItsFeeRate() throws {
        let envelope = try JSONDecoder().decode(WalletBackupV1.self, from: Self.completeAttemptGolden())
        let state = try XCTUnwrap(envelope.paykitPaymentState)
        let wire = try XCTUnwrap(state.activeOnchainAttempt)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(wire)) as? [String: Any])
        let original = try XCTUnwrap(wire.candidateTxids.first)
        let successor = try XCTUnwrap(wire.candidateTxids.last)
        object["status"] = "accepted"
        object["txid"] = successor
        for rates: [String: String]? in [nil, [:], [original: "2"]] {
            object["candidateFeeRates"] = rates
            let backup = try JSONDecoder().decode(OnchainSendAttemptBackup.self,
                                                  from: JSONSerialization.data(withJSONObject: object))
            XCTAssertThrowsError(try backup.restored(wallet: Self.goldenWallet()))
        }
        object["candidateFeeRates"] = [successor: "4"]
        let valid = try JSONDecoder().decode(OnchainSendAttemptBackup.self,
                                             from: JSONSerialization.data(withJSONObject: object))
        XCTAssertEqual(try valid.restored(wallet: Self.goldenWallet()).recoveryContext?.feeRate(for: successor), 4)
        object["candidateFeeRates"] = [successor: "4"]
        object["txid"] = original
        let firstWinner = try JSONDecoder().decode(OnchainSendAttemptBackup.self,
                                                   from: JSONSerialization.data(withJSONObject: object))
        XCTAssertEqual(try firstWinner.restored(wallet: Self.goldenWallet()).recoveryContext?.feeRate(for: original), 2)
    }

    func testAndroidMillisecondFollowupRestoresAndPreservesWireProvenance() throws {
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: Self.completeAttemptGolden()) as? [String: Any])
        var state = try XCTUnwrap(object["paykitPaymentState"] as? [String: Any])
        var active = try XCTUnwrap(state["activeOnchainAttempt"] as? [String: Any])
        var followup = try XCTUnwrap(active["followup"] as? [String: Any])
        followup["createdAtMillis"] = "1791234000123"
        active["followup"] = followup
        state["activeOnchainAttempt"] = active
        object["paykitPaymentState"] = state
        let decoded = try JSONDecoder().decode(WalletBackupV1.self, from: JSONSerialization.data(withJSONObject: object))
        let paymentState = try XCTUnwrap(decoded.paykitPaymentState)
        let restored = try XCTUnwrap(paymentState.activeOnchainAttempt).restored(wallet: Self.goldenWallet())
        XCTAssertEqual(restored.followupContext?.createdAt, 1_791_234_000)
        XCTAssertEqual(restored.followupContext?.backupCreatedAtMillis, 1_791_234_000_123)
        let again = try OnchainSendAttemptBackup(restored, wallet: Self.goldenWallet())
        XCTAssertEqual(again.followup?.createdAtMillis, "1791234000123")
    }

    func testRestoreCannotClobberDifferentUnresolvedOriginalOperation() async throws {
        let envelope = try JSONDecoder().decode(WalletBackupV1.self, from: Self.completeAttemptGolden())
        let state = try XCTUnwrap(envelope.paykitPaymentState)
        let restored = try XCTUnwrap(state.activeOnchainAttempt).restored(
            wallet: Self.goldenWallet()
        )
        let store = MemoryAttemptStore()
        let existing = OnchainSendAttempt(id: UUID(), walletId: restored.walletId, requestId: nil, orderId: nil,
                                          address: "another original", amountSats: 9999, isMaxAmount: false, status: .unknown)
        try store.save([existing])
        let service = OnchainSendAttemptService(store: store)
        do { try await service.restoreBackup(restored); XCTFail("Restore overwrote unresolved local operation") } catch {}
        XCTAssertEqual(store.snapshot(), [existing])
        do { try await service.restoreBackup(nil); XCTFail("Absent backup guard erased unresolved local operation") } catch {}
        XCTAssertEqual(store.snapshot(), [existing])

        var local = restored
        let candidate = try XCTUnwrap(local.recoveryContext?.candidateTxids.last)
        local.recoveryContext?.candidateFeeSats = [candidate: 281]
        try store.save([local])
        let replay = OnchainSendAttemptService(store: store)
        try await replay.restoreBackup(restored)
        XCTAssertEqual(store.snapshot(), [local], "Identical backup replay must retain local fee evidence")
        var incoming = restored
        incoming.recoveryContext?.candidateFeeSats = [candidate: 999]
        try await replay.restoreBackup(incoming)
        XCTAssertEqual(store.snapshot(), [local], "Backup replay must not import fee metadata")

        var differentCandidates = restored
        differentCandidates.recoveryContext?.candidateTxids.append(String(repeating: "ef", count: 32))
        var differentProgress = restored
        differentProgress.localFollowupComplete.toggle()
        for changed in [differentCandidates, differentProgress] {
            do { try await replay.restoreBackup(changed); XCTFail("Restore replaced different candidate or progress state") } catch {}
            XCTAssertEqual(store.snapshot(), [local])
        }
    }

    func testWalletEnvelopeRetainsActiveAttemptWireAcrossDecodeAndEncode() throws {
        let receipt: [String: Any] = [
            "version": 1,
            "wallet": ["kind": "software", "network": "regtest", "binding": String(repeating: "a", count: 64), "sourceIndex": "0"],
            "attemptId": UUID().uuidString.lowercased(), "address": "bcrt1qoriginal", "amountSats": "20000",
            "isMaxAmount": true, "status": "unknown", "txid": String(repeating: "ab", count: 32),
            "originalInputs": [["txid": String(repeating: "cd", count: 32), "vout": "0"]],
            "candidateTxids": [String(repeating: "ab", count: 32)], "feeRateSatsPerVByte": "2",
            "followup": ["feeSats": "100", "tags": ["original"], "createdAtMillis": "1000"],
        ]
        let envelope: [String: Any] = ["version": 1, "createdAt": 1000, "transfers": [],
                                       "paykitPaymentState": ["subscriptions": [:], "pendingProofs": [], "activeOnchainAttempt": receipt]]
        let decoded = try JSONDecoder().decode(WalletBackupV1.self, from: JSONSerialization.data(withJSONObject: envelope))
        let encoded = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(decoded)) as? [String: Any])
        let state = try XCTUnwrap(encoded["paykitPaymentState"] as? [String: Any])
        XCTAssertNotNil(state["activeOnchainAttempt"], "Wallet backup dropped original prepared inputs/candidate identity")
    }
}
