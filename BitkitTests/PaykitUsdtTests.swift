@testable import Bitkit
import Paykit
import XCTest

final class PaykitUsdtTests: XCTestCase {
    private let address = "0x6813Eb9362372EEF6200f3b1dbC3f819671cBA69"
    private let txHash = "0x" + String(repeating: "1d", count: 32)
    private let signature = "0x" + String(repeating: "1c", count: 65)

    func testAnEndpointNamesItsAddressInOneCaseOrWithItsChecksum() {
        let digits = address.dropFirst(2)
        for payload in [address, "0x" + digits.lowercased(), "0x" + digits.uppercased()] {
            XCTAssertEqual(PaykitUsdt.address(payload: payload), address.lowercased(), payload)
        }
    }

    func testAnythingButABareAddressNamesNone() {
        for payload in [
            "0x6813eb9362372EEF6200f3b1dbC3f819671cBA69", "0x" + String(repeating: "0", count: 40), String(address.dropFirst(2)),
            "0X" + address.dropFirst(2).lowercased(), String(address.dropLast()), address.dropLast() + "g", " \(address) ",
            " \(address.dropLast())", #"{"chain_id":"42161","token":"0xfd086bc7cd5c481dcc9c85ebe478a1c0b69fcbb9","value":"\#(address)"}"#,
            "ethereum:0xfd086bc7cd5c481dcc9c85ebe478a1c0b69fcbb9@42161/transfer?address=\(address)",
            "", address + "0", "bc1q6rhpng9evdsfnn833a4f4vej0asu6dk5srld6x",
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

    func testASignatureNamesThePayerAndThePayeeByTheirPublicKeysAndNoRequest() throws {
        let payer = try XCTUnwrap(PaykitUsdt.pubkyId(PaykitTestIdentity.payer))
        let payee = try XCTUnwrap(PaykitUsdt.pubkyId(PaykitTestIdentity.payee))
        let binding = PaykitUsdt.binding(payer: payer, payee: payee)

        // As Paykit's USDT proof fixtures have it.
        XCTAssertEqual(binding.payer, "6frao8w9ss5cn544qd64hynikrbr97ae1s5941c7ma5e1epifhgy")
        XCTAssertEqual(binding.payee, "7p4fn44qoshcwgfndz5grt7fyyz1eycqyduxdqe8o58of1byzodo")
        XCTAssertEqual([binding.paymentAppId, binding.paymentRequestId, binding.paymentReference], Array(repeating: "paykit-v0.2", count: 3))
        XCTAssertEqual(binding.paymentEndpointIdentifier, "usdt-arbitrum-address")
        XCTAssertEqual([binding.periodStartsAt, binding.periodEndsAt, binding.conversionQuoteId], ["", "", ""])
        XCTAssertNil(PaykitUsdt.pubkyId(PaykitTestIdentity.payer.dropLast()))
    }

    func testAProofReadsOnlyAnArbitrumTransferSpelledInTheOneWayAllowed() throws {
        let proof = try XCTUnwrap(PaykitUsdt.Proof(json: proofJson()))
        XCTAssertEqual(PaykitUsdt.Proof(json: proof.json), proof, "It reads back what it writes")

        for json in [
            proofJson(type: "erc20-transfer"), proofJson(chainId: "1"), proofJson(hash: String(txHash.dropLast())),
            proofJson(hash: "0x" + String(repeating: "zz", count: 32)), proofJson(hash: "00" + txHash.dropFirst(2)),
            proofJson(hash: "0x" + txHash.dropFirst(2).uppercased()), proofJson(hash: String(txHash.dropFirst(2))),
            proofJson(logIndex: ""), proofJson(logIndex: "-1"), proofJson(logIndex: "+1"), proofJson(logIndex: "1.5"),
            proofJson(logIndex: "\u{0663}"), proofJson(logIndex: "03"), proofJson(logIndex: "4294967296"),
            proofJson(signature: ""), proofJson(signature: String(signature.dropLast(2))),
            proofJson(signature: "0x" + signature.dropFirst(2).uppercased()), Data("{}".utf8), Data("not json".utf8),
            Data(String(decoding: proofJson(), as: UTF8.self).replacingOccurrences(of: "\"3\"", with: "3").utf8),
        ] {
            XCTAssertNil(PaykitUsdt.Proof(json: json), String(decoding: json, as: UTF8.self))
        }
    }

    func testASettlementIsTheTransfersLog() throws {
        let proof = try XCTUnwrap(PaykitUsdt.Proof(json: proofJson(logIndex: "7")))

        XCTAssertEqual(proof.settlementId, Data("42161:\(txHash):7".utf8))
    }

    private func proofJson(
        type: String = PaykitUsdt.Proof.type, chainId: String = PaykitUsdt.chainId, hash: String? = nil, logIndex: String = "3",
        signature: String? = nil
    ) -> Data {
        let object = [
            "type": type, "chain_id": chainId, "transaction_hash": hash ?? txHash, "receipt_log_index": logIndex,
            "signature": signature ?? self.signature,
        ]
        return (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
    }
}
