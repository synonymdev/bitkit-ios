@testable import Bitkit
import Paykit
import XCTest

final class PaykitUsdtTests: XCTestCase {
    private let address = "0xd8dA6BF26964aF9D7eEd9e03E53415D37aA96045"
    private let txHash = "0x" + String(repeating: "Ab", count: 32)

    func testAnEndpointNamesItsAddressBareOrAsV01sObject() {
        XCTAssertEqual(PaykitUsdt.address(payload: " \(address)\n"), address.lowercased())
        XCTAssertEqual(PaykitUsdt.address(payload: #"{"chain_id":"42161","token":"usdt","value":"\#(address)"}"#), address.lowercased())
    }

    func testAMalformedOrForeignEndpointNamesNoAddress() {
        for payload in [
            "", "0x1234", String(address.dropLast()), address + "0", "bc1q6rhpng9evdsfnn833a4f4vej0asu6dk5srld6x",
            #"{"chain_id":"1","token":"usdt","value":"\#(address)"}"#, #"{"chain_id":"42161","token":"usdt"}"#,
            #"{"chain_id":42161,"value":"\#(address)"}"#, "{not json",
        ] {
            XCTAssertNil(PaykitUsdt.address(payload: payload), payload)
        }
    }

    func testUnitsAreExactAtomicUnitsOfUsdtOnly() {
        XCTAssertEqual(PaykitUsdt.units(PaykitUsdt.amount(units: 1_500_000)), 1_500_000)
        XCTAssertEqual(PaykitUsdt.units(Amount(asset: PaykitUsdt.asset, value: "0.000001")), 1)
        XCTAssertNil(PaykitUsdt.units(Amount(asset: PaykitUsdt.asset, value: "0.0000001")), "A fraction of a unit")
        XCTAssertNil(PaykitUsdt.units(Amount(asset: PaykitUsdt.asset, value: "abc")))
        XCTAssertNil(PaykitUsdt.units(PaykitBitcoin.amount(sats: 1500)), "Another asset")
    }

    func testAProofReadsOnlyAnArbitrumTransferWithAHashALogIndexAndASignature() throws {
        let proof = try XCTUnwrap(PaykitUsdt.Proof(json: proofJson()))
        XCTAssertEqual(PaykitUsdt.Proof(json: proof.json), proof, "It reads back what it writes")

        for json in [
            proofJson(type: "erc20-transfer"), proofJson(chainId: "1"), proofJson(hash: String(txHash.dropLast())),
            proofJson(hash: "0x" + String(repeating: "zz", count: 32)), proofJson(hash: "00" + txHash.dropFirst(2)),
            proofJson(logIndex: "-1"), proofJson(logIndex: "1.5"), proofJson(logIndex: "\u{0663}"), proofJson(signature: ""),
            Data("{}".utf8), Data("not json".utf8),
        ] {
            XCTAssertNil(PaykitUsdt.Proof(json: json), String(decoding: json, as: UTF8.self))
        }
    }

    func testASettlementIsTheTransfersLogWhateverTheHashesCase() throws {
        let proof = try XCTUnwrap(PaykitUsdt.Proof(json: proofJson(logIndex: "7")))

        XCTAssertEqual(proof.settlementId, Data("42161:\(txHash.lowercased()):7".utf8))
    }

    private func proofJson(
        type: String = PaykitUsdt.Proof.type, chainId: String = PaykitUsdt.chainId, hash: String? = nil, logIndex: String = "3",
        signature: String = "0xsig"
    ) -> Data {
        let object = [
            "type": type, "chain_id": chainId, "transaction_hash": hash ?? txHash, "receipt_log_index": logIndex, "signature": signature,
        ]
        return (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
    }
}
