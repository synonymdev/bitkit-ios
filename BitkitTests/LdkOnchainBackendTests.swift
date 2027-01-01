@testable import Bitkit
import LDKNode
import XCTest

/// The conversions between the app's on-chain types and ldk-node's, and the errors `LdkOnchainBackend` lets through.
final class LdkOnchainBackendTests: XCTestCase {
    private let txid = String(repeating: "ab", count: 32)

    // MARK: - Address types

    func testAddressTypeConvertsToLdkAndBack() {
        let pairs: [(Bitkit.AddressType, LDKNode.AddressType)] = [
            (.legacy, .legacy), (.nestedSegwit, .nestedSegwit), (.nativeSegwit, .nativeSegwit), (.taproot, .taproot),
        ]
        XCTAssertEqual(pairs.count, Bitkit.AddressType.allAddressTypes.count)
        for (app, ldk) in pairs {
            XCTAssertEqual(app.ldk, ldk)
            XCTAssertEqual(Bitkit.AddressType(ldk: ldk), app)
        }
    }

    func testAddressTypeKeepsItsStoredNames() {
        XCTAssertEqual(
            Bitkit.AddressType.allAddressTypes.map(\.stringValue), ["legacy", "nestedSegwit", "nativeSegwit", "taproot"]
        )
        for type in Bitkit.AddressType.allAddressTypes {
            XCTAssertEqual(Bitkit.AddressType.from(string: type.stringValue), type)
        }
    }

    func testOnlyTheWalletsOwnAccountIsForwarded() throws {
        XCTAssertEqual(try LdkOnchainBackend.mainAccountType(OnchainAccount(addressType: .taproot)), .taproot)
        XCTAssertEqual(try LdkOnchainBackend.mainAccountType(OnchainAccount(addressType: .legacy, accountIndex: 0)), .legacy)
        XCTAssertThrowsError(try LdkOnchainBackend.mainAccountType(OnchainAccount(addressType: .nativeSegwit, accountIndex: 1)))
    }

    // MARK: - Keychains and coin selection

    func testKeychainConvertsToLdk() {
        XCTAssertEqual(OnchainKeychain.receive.ldk, .external)
        XCTAssertEqual(OnchainKeychain.change.ldk, .internal)
    }

    func testCoinSelectionConvertsToLdkAndKeepsItsStoredNames() {
        let cases: [(OnchainCoinSelection, LDKNode.CoinSelectionAlgorithm, String)] = [
            (.branchAndBound, .branchAndBound, "branchAndBound"),
            (.largestFirst, .largestFirst, "largestFirst"),
            (.oldestFirst, .oldestFirst, "oldestFirst"),
            (.singleRandomDraw, .singleRandomDraw, "singleRandomDraw"),
        ]
        for (app, ldk, stored) in cases {
            XCTAssertEqual(app.ldk, ldk)
            XCTAssertEqual(app.stringValue, stored)
            XCTAssertEqual(OnchainCoinSelection.from(stringValue: stored), app)
        }
        XCTAssertEqual(OnchainCoinSelection.from(stringValue: "unknown"), .largestFirst)
    }

    // MARK: - Coins

    func testOutpointKeepsTxidAndVout() {
        let outpoint = OnchainOutpoint(ldk: OutPoint(txid: txid, vout: 7))
        XCTAssertEqual(outpoint, OnchainOutpoint(txid: txid, vout: 7))
        XCTAssertEqual(outpoint.ldkUtxo.outpoint, OutPoint(txid: txid, vout: 7))
    }

    func testOutpointPassedToLdkCarriesNoValue() {
        // ldk-node finds the coin by its outpoint, as the journal's recovery inputs already relied on.
        XCTAssertEqual(OnchainOutpoint(txid: txid, vout: 0).ldkUtxo.valueSats, 0)
    }

    func testUtxoKeepsOutpointAndValue() {
        let utxo = OnchainUtxo(ldk: SpendableUtxo(outpoint: OutPoint(txid: txid, vout: 3), valueSats: 21_000_000 * 100_000_000))
        XCTAssertEqual(utxo.outpoint, OnchainOutpoint(txid: txid, vout: 3))
        XCTAssertEqual(utxo.valueSats, 2_100_000_000_000_000)
    }

    func testUtxoIdentityIsOutpointAndValueAsInLdk() {
        let ldkCoins = [
            SpendableUtxo(outpoint: OutPoint(txid: txid, vout: 0), valueSats: 1000),
            SpendableUtxo(outpoint: OutPoint(txid: txid, vout: 1), valueSats: 1000),
            SpendableUtxo(outpoint: OutPoint(txid: txid, vout: 0), valueSats: 2000),
            SpendableUtxo(outpoint: OutPoint(txid: txid, vout: 0), valueSats: 1000),
        ]
        let coins = ldkCoins.map(OnchainUtxo.init(ldk:))
        XCTAssertEqual(Set(coins).count, Set(ldkCoins).count)
        for (left, ldkLeft) in zip(coins, ldkCoins) {
            for (right, ldkRight) in zip(coins, ldkCoins) {
                XCTAssertEqual(left == right, ldkLeft == ldkRight)
            }
        }
    }

    func testOutpointIsStoredAsBefore() throws {
        // The send journal and its backup store outpoints; the type was renamed from OnchainSendInput.
        let stored = Data(#"{"txid":"\#(txid)","vout":4294967295}"#.utf8)
        let outpoint = try JSONDecoder().decode(OnchainOutpoint.self, from: stored)
        XCTAssertEqual(outpoint, OnchainOutpoint(txid: txid, vout: .max))
        let encoded = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(outpoint)) as? [String: Any])
        XCTAssertEqual(Set(encoded.keys), ["txid", "vout"])
        XCTAssertEqual(encoded["txid"] as? String, txid)
        XCTAssertEqual(encoded["vout"] as? UInt32, .max)
    }

    // MARK: - Send outcomes

    func testSendOutcomeKeepsItsCase() {
        XCTAssertEqual(OnchainSendOutcome(ldk: .accepted(txid: txid)), .accepted(txid: txid))
        XCTAssertEqual(OnchainSendOutcome(ldk: .rejected(txid: txid, reason: "min relay fee not met")),
                       .rejected(txid: txid, reason: "min relay fee not met"))
        XCTAssertEqual(OnchainSendOutcome(ldk: .unknown(txid: txid)), .unknown(txid: txid))
    }

    /// ldk-node names its transactions in lower case; a stored ID need not be.
    func testATransactionStoredInUpperCaseIsFoundInTheNode() {
        let stored = txid.uppercased()
        XCTAssertEqual(LdkOnchainBackend.winner(of: [stored], confirmed: [], isKnown: { $0 == self.txid }), txid)
        XCTAssertEqual(LdkOnchainBackend.winner(of: [stored, "cd"], confirmed: [txid], isKnown: { _ in false }), txid)

        let heights: [String: UInt32] = [txid: 100, "cd": 101, "ef": 102, "01": 99, "23": 103]
        XCTAssertEqual(
            LdkOnchainBackend.possibleSpenders(in: heights, notIn: [stored], unrelated: ["23"], from: 100), ["ef", "cd"],
            "A payment's own transaction is not taken for another one that spent its coins"
        )
    }

    // MARK: - Fee rates

    func testFeeRateFitsLdkOrIsRefused() throws {
        XCTAssertEqual(try LdkOnchainBackend.ldkFeeRate(0), 0)
        XCTAssertEqual(try LdkOnchainBackend.ldkFeeRate(1), 1)
        XCTAssertEqual(try LdkOnchainBackend.ldkFeeRate(999), 999)
        XCTAssertEqual(try LdkOnchainBackend.ldkFeeRate(UInt64(UInt32.max)), .max)
        XCTAssertThrowsError(try LdkOnchainBackend.ldkFeeRate(UInt64(UInt32.max) + 1))
        XCTAssertThrowsError(try LdkOnchainBackend.ldkFeeRate(.max))
    }

    func testSatsPerVByteBecomeSatsPerKwuWithLdkFloor() {
        // 1 vB is 4 weight units, so 1 sat/vB is 250 sat/kwu; ldk-node's floor is 253.
        let kwu = { (rate: UInt32) in Bitkit.LightningService.convertVByteToKwu(satsPerVByte: rate).toSatPerKwu() }
        XCTAssertEqual(kwu(0), 253)
        XCTAssertEqual(kwu(1), 253)
        XCTAssertEqual(kwu(2), 500)
        XCTAssertEqual(kwu(25), 6250)
        XCTAssertEqual(kwu(999), 249_750)
        XCTAssertEqual(kwu(.max), UInt64(UInt32.max) * 250)
    }

    func testCpfpRateRoundsUpToWholeSatsPerVByte() {
        XCTAssertEqual(FeeRate.fromSatPerKwu(satKwu: 250).toSatPerVbCeil(), 1)
        XCTAssertEqual(FeeRate.fromSatPerKwu(satKwu: 251).toSatPerVbCeil(), 2)
        XCTAssertEqual(FeeRate.fromSatPerKwu(satKwu: 2500).toSatPerVbCeil(), 10)
    }

    // MARK: - Errors

    /// Callers tell ldk-node's errors apart, so the backend adds no error type of its own. Without a node every
    /// forwarded call fails as `LightningService` fails it: an `AppError` over `CustomServiceError.nodeNotSetup`.
    func testCallsWithoutANodeFailAsLightningServiceDoes() async throws {
        try XCTSkipIf(Bitkit.LightningService.shared.hasNode, "The host app built a node")
        let backend = LdkOnchainBackend.shared
        let account = OnchainAccount(addressType: .nativeSegwit)
        let address = "bcrt1qw508d6qejxtdg4y5r3zarvary0c5xw7kygt080"
        let calls: [(String, () async throws -> Void)] = [
            ("balance", { _ = try await backend.balance(account: account) }),
            ("newAddress", { _ = try await backend.newAddress(account: nil) }),
            ("newAddress of a type", { _ = try await backend.newAddress(account: account) }),
            ("newAddress asked with a check", { _ = try await backend.newAddress(account: account, isCurrent: { true }) }),
            ("addressBalanceSats", { _ = try await backend.addressBalanceSats(address: address) }),
            ("addressAt", { _ = try await backend.addressAt(account: account, keychain: .receive, index: 0) }),
            ("revealReceiveAddresses", { try await backend.revealReceiveAddresses(account: account, toIndex: 1) }),
            ("revealReceiveAddresses asked with a check", {
                try await backend.revealReceiveAddresses(account: account, toIndex: 1, isCurrent: { true })
            }),
            ("setPrimaryAddressType", { try await backend.setPrimaryAddressType(.taproot) }),
            ("addMonitoredAddressType", { try await backend.addMonitoredAddressType(.taproot) }),
            ("removeMonitoredAddressType", { try await backend.removeMonitoredAddressType(.taproot) }),
            ("spendableOutputs", { _ = try await backend.spendableOutputs() }),
            ("selectUtxos", { _ = try await backend.selectUtxos(targetSats: 1000, satsPerVByte: 2, algorithm: .branchAndBound, from: nil) }),
            ("totalFee", { _ = try await backend.totalFee(address: address, amountSats: 1000, satsPerVByte: 2, utxos: nil) }),
            ("quoteSendAll", { _ = try await backend.quoteSendAll(address: address, satsPerVByte: 2, utxos: nil) }),
            ("cpfpFeeRate", { _ = try await backend.cpfpFeeRate(parentTxid: self.txid, ownSatsPerVByte: nil) }),
            ("sync", { try await backend.sync() }),
        ]
        for (name, call) in calls {
            do {
                try await call()
                XCTFail("\(name) succeeded without a node")
            } catch {
                let underlying = (error as? Bitkit.AppError)?.underlyingError as? Bitkit.CustomServiceError
                XCTAssertEqual(underlying, .nodeNotSetup, "\(name) threw \(error)")
            }
        }
    }

    func testMonitoredAddressTypesAreEmptyWithoutANode() async throws {
        try XCTSkipIf(Bitkit.LightningService.shared.hasNode, "The host app built a node")
        let types = try await LdkOnchainBackend.shared.monitoredAddressTypes()
        XCTAssertEqual(types, [])
    }

    /// The node's errors reach the caller unchanged, so that each keeps its text; `OnchainError.of` reads the reason.
    func testPrepareWithoutANodeThrowsNodeErrorNotRunning() async throws {
        try XCTSkipIf(Bitkit.LightningService.shared.hasNode, "The host app built a node")
        let backend = LdkOnchainBackend.shared
        do {
            _ = try await backend.prepareSend(
                address: "bcrt1qw508d6qejxtdg4y5r3zarvary0c5xw7kygt080", amountSats: 1000, satsPerVByte: 2, utxos: nil, deadline: nil
            )
            XCTFail("Prepared a send without a node")
        } catch NodeError.NotRunning {
            // Expected.
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testAFeeRateLdkCannotTakeIsRefusedBeforeTheNodeIsAsked() async {
        let backend = LdkOnchainBackend.shared
        do {
            _ = try await backend.quoteSendAll(
                address: "bcrt1qw508d6qejxtdg4y5r3zarvary0c5xw7kygt080", satsPerVByte: UInt64(UInt32.max) + 1, utxos: nil
            )
            XCTFail("Accepted a fee rate over 32 bits")
        } catch {
            XCTAssertNil((error as? Bitkit.AppError)?.underlyingError, "The fee rate check must come before the node: \(error)")
        }
    }
}
