@testable import Bitkit
import CryptoKit
import Foundation
import LDKNode
import Paykit
import XCTest

final class PaykitBitcoinTests: XCTestCase {
    private func btc(_ value: String) -> Amount {
        Amount(asset: PaykitBitcoin.asset, value: value)
    }

    // MARK: Amounts

    func testSatsBecomeAnExactBitcoinAmountAndReadBack() {
        let cases: [(UInt64, String)] = [
            (0, "0"), (1, "0.00000001"), (1000, "0.00001"), (100_000_000, "1"), (150_000_000, "1.5"),
            (2_100_000_000_000_000, "21000000"),
        ]
        for (sats, value) in cases {
            let amount = PaykitBitcoin.amount(sats: sats)
            XCTAssertEqual(amount, btc(value))
            XCTAssertEqual(PaykitBitcoin.sats(amount), sats)
            XCTAssertEqual(PaykitBitcoin.msats(amount), sats * 1000)
        }
    }

    func testMsatsReadEveryFractionDigitLightningCarries() {
        XCTAssertEqual(PaykitBitcoin.msats(btc("0.00000000001")), 1)
        XCTAssertEqual(PaykitBitcoin.msats(btc("0.000000001")), 100)
        XCTAssertEqual(PaykitBitcoin.msats(btc("1")), 100_000_000_000)
        XCTAssertEqual(PaykitBitcoin.msats(btc("0.000000000010")), 1, "zeros past the last digit change nothing")
        XCTAssertEqual(PaykitBitcoin.msats(btc("007")), 700_000_000_000)
    }

    func testAFractionOfASatIsNoWholeSatsButRoundsUpForAWholeSatRail() {
        XCTAssertNil(PaykitBitcoin.sats(btc("0.00000000001")))
        XCTAssertNil(PaykitBitcoin.sats(btc("0.00000001001")))
        XCTAssertEqual(PaykitBitcoin.satsRoundedUp(btc("0.00000000001")), 1)
        XCTAssertEqual(PaykitBitcoin.satsRoundedUp(btc("0.00000001")), 1)
        XCTAssertEqual(PaykitBitcoin.satsRoundedUp(btc("0.00000001001")), 2)
        XCTAssertEqual(PaykitBitcoin.satsRoundedUp(btc("1")), 100_000_000)
    }

    func testMalformedAndForeignAmountsReadNothing() {
        XCTAssertNil(PaykitBitcoin.msats(Amount(asset: "usdt", value: "1")))
        for value in ["", ".", "1.", ".5", "-1", "+1", "1e3", "1,5", "0x10", " 1", "1 ", "1.2.3", "\u{0661}", "0.000000000001"] {
            XCTAssertNil(PaykitBitcoin.msats(btc(value)), value)
            XCTAssertNil(PaykitBitcoin.satsRoundedUp(btc(value)), value)
        }
    }

    func testAmountsBeyondUInt64ReadNothing() {
        XCTAssertEqual(PaykitBitcoin.units("184467440.73709551615", digits: 11), UInt64.max)
        XCTAssertNil(PaykitBitcoin.units("184467440.73709551616", digits: 11))
        XCTAssertNil(PaykitBitcoin.units("184467441", digits: 11))
        XCTAssertNil(PaykitBitcoin.units("99999999999999999999999", digits: 0))
        XCTAssertEqual(PaykitBitcoin.units("184467440737.09551615", digits: 8), UInt64.max)
        XCTAssertNil(PaykitBitcoin.units("184467440737.09551616", digits: 8))
    }

    func testDecimalStringRoundTripsExactly() {
        for digits in [0, 8, 11] {
            for units: UInt64 in [0, 1, 999, 1000, 123_456_789, UInt64.max] {
                let text = PaykitBitcoin.decimalString(units: units, digits: digits)
                XCTAssertEqual(PaykitBitcoin.units(text, digits: digits), units, text)
                XCTAssertFalse(text.hasSuffix("."), text)
                XCTAssertFalse(text.contains(".") && text.hasSuffix("0"), text)
            }
        }
        XCTAssertEqual(PaykitBitcoin.decimalString(units: 1, digits: 11), "0.00000000001")
    }

    // MARK: Identifiers

    func testOnchainIdentifiersNameEachNetworkInTheWalletsOrder() {
        let networks: [(LDKNode.Network, String)] = [(.bitcoin, "bitcoin"), (.testnet, "testnet"), (.signet, "signet"), (.regtest, "regtest")]
        for (network, segment) in networks {
            let identifiers = PaykitBitcoin.onchainIdentifiers(network: network)
            XCTAssertEqual(identifiers, ["p2wpkh", "p2tr", "p2sh", "p2pkh"].map { "btc-\(segment)-\($0)" })
            for identifier in identifiers {
                XCTAssertTrue(PaykitBitcoin.isOnchain(identifier, network: network))
                XCTAssertFalse(PaykitBitcoin.isLightning(identifier))
            }
        }
        XCTAssertFalse(PaykitBitcoin.isOnchain("btc-bitcoin-p2wpkh", network: .regtest), "another network's address is never paid")
    }

    func testLightningIdentifiersAreTheSameOnEveryNetwork() {
        XCTAssertTrue(PaykitBitcoin.isLightning("btc-lightning-bolt11"))
        XCTAssertTrue(PaykitBitcoin.isLightning("btc-lightning-lnurl"))
        XCTAssertFalse(PaykitBitcoin.isLightning("btc-lightning-bolt12"))
        XCTAssertFalse(PaykitBitcoin.isOnchain("btc-lightning-bolt11", network: .bitcoin))
    }

    func testEndpointSupportCarriesEachRailsFractionDigits() {
        let support = PaykitBitcoin.endpointSupport(network: .regtest)
        XCTAssertEqual(support.map(\.identifier), [
            "btc-lightning-bolt11", "btc-lightning-lnurl",
            "btc-regtest-p2wpkh", "btc-regtest-p2tr", "btc-regtest-p2sh", "btc-regtest-p2pkh",
        ])
        XCTAssertEqual(support.map(\.fractionDigits), [11, 11, 8, 8, 8, 8])
    }

    func testOnchainAddressPrefixNamesItsIdentifier() {
        let cases: [(String, LDKNode.Network, String?)] = [
            ("bcrt1qxyz", .regtest, "btc-regtest-p2wpkh"),
            ("bcrt1pxyz", .regtest, "btc-regtest-p2tr"),
            ("2N1xyz", .regtest, "btc-regtest-p2sh"),
            ("mxyz", .regtest, "btc-regtest-p2pkh"),
            ("nxyz", .regtest, "btc-regtest-p2pkh"),
            ("bc1qxyz", .bitcoin, "btc-bitcoin-p2wpkh"),
            ("BC1QXYZ", .bitcoin, "btc-bitcoin-p2wpkh"),
            ("bc1pxyz", .bitcoin, "btc-bitcoin-p2tr"),
            ("3xyz", .bitcoin, "btc-bitcoin-p2sh"),
            ("1xyz", .bitcoin, "btc-bitcoin-p2pkh"),
            ("tb1qxyz", .testnet, "btc-testnet-p2wpkh"),
            ("lnbc1xyz", .bitcoin, nil),
        ]
        for (address, network, expected) in cases {
            XCTAssertEqual(PaykitBitcoin.onchainIdentifier(address: address, network: network), expected, address)
        }
    }

    func testAContactsPublicOnchainEndpointIsOfferedOnlyWithAnAddressOfItsKind() {
        let valid = PaykitPublicEndpoint(appId: Data(), identifier: "btc-regtest-p2wpkh", payload: "bcrt1q6rhpng9evdsfnn833a4f4vej0asu6dk5srld6x")
        let wrongKind = PaykitPublicEndpoint(
            appId: Data(), identifier: "btc-regtest-p2wpkh", payload: "bcrt1qqqqsyqcyq5rqwzqfpg9scrgwpugpzysnzs23v9ccrydpk8qarc0scjhmyt"
        )
        let wrongNetwork = PaykitPublicEndpoint(
            appId: Data(),
            identifier: "btc-regtest-p2wpkh",
            payload: "tb1q6rhpng9evdsfnn833a4f4vej0asu6dk5j2xqd0"
        )

        XCTAssertEqual(ContactPaymentRefusal.payable([wrongKind, valid, wrongNetwork], network: .regtest), [valid])
        let testnet = PaykitPublicEndpoint(appId: Data(), identifier: "btc-testnet-p2wpkh", payload: "tb1q6rhpng9evdsfnn833a4f4vej0asu6dk5j2xqd0")
        XCTAssertEqual(
            ContactPaymentRefusal.payable([valid, testnet], network: .testnet), [testnet], "The network asked for decides, not the build's"
        )
    }

    func testAContactWhoseDetailsCantBeCheckedHasItsOwnText() {
        let other = "wallet__contact_pay_refused"
        XCTAssertEqual(PaymentRequestDisplay.refusalKey("identity_unconfirmed", otherwise: other), "wallet__payment_request_identity_unconfirmed")
        XCTAssertEqual(PaymentRequestDisplay.refusalKey("identity_unavailable", otherwise: other), other)
    }

    func testAPayloadMustBeAnAddressOfExactlyTheKindAndNetworkItsEndpointNames() {
        let p2wpkh = "bcrt1q6rhpng9evdsfnn833a4f4vej0asu6dk5srld6x"
        XCTAssertTrue(PaykitBitcoin.isAddress(p2wpkh, of: "btc-regtest-p2wpkh", network: .regtest))
        XCTAssertFalse(
            PaykitBitcoin.isAddress("bcrt1qqqqsyqcyq5rqwzqfpg9scrgwpugpzysnzs23v9ccrydpk8qarc0scjhmyt", of: "btc-regtest-p2wpkh", network: .regtest),
            "A P2WSH address is no P2WPKH one, though both start bcrt1q"
        )
        XCTAssertFalse(
            PaykitBitcoin.isAddress("bcrt1qqqqsyqcyq5rqwzqfpg9scrgwpugpzysnzs23v9ccrydpk8qarc0scjhmyt", of: "btc-regtest-", network: .regtest),
            "An address of no endpoint kind matches no identifier"
        )
        XCTAssertFalse(
            PaykitBitcoin.isAddress("tb1q6rhpng9evdsfnn833a4f4vej0asu6dk5j2xqd0", of: "btc-regtest-p2wpkh", network: .regtest),
            "A testnet bech32 address is not a regtest one"
        )
        XCTAssertTrue(
            PaykitBitcoin.isAddress("tb1q6rhpng9evdsfnn833a4f4vej0asu6dk5j2xqd0", of: "btc-signet-p2wpkh", network: .signet),
            "Signet shares testnet's addresses"
        )
    }

    // MARK: Proofs

    func testProofJsonRoundTripsWithLowercaseHex() {
        let preimage = String(repeating: "AB", count: 32)
        let lightning = PaykitBitcoin.Proof.lightning(preimage: preimage)
        XCTAssertEqual(lightning.data, preimage.lowercased())
        XCTAssertEqual(
            String(data: lightning.json, encoding: .utf8),
            "{\"data\":\"\(preimage.lowercased())\",\"type\":\"bitcoin-bolt11-preimage\"}"
        )
        XCTAssertEqual(PaykitBitcoin.Proof(json: lightning.json), lightning)

        let txid = String(repeating: "0F", count: 32)
        let onchain = PaykitBitcoin.Proof.onchain(txid: txid)
        XCTAssertEqual(String(data: onchain.json, encoding: .utf8), "{\"data\":\"\(txid.lowercased())\",\"type\":\"bitcoin-onchain-txid\"}")
        XCTAssertEqual(PaykitBitcoin.Proof(json: onchain.json), onchain)
    }

    func testMalformedProofJsonReadsNothing() {
        let hex = String(repeating: "ab", count: 32)
        let bodies = [
            "{\"type\":\"bitcoin-bolt12-preimage\",\"data\":\"\(hex)\"}",
            "{\"type\":\"bitcoin-onchain-txid\",\"data\":\"\(hex.dropLast())\"}",
            "{\"type\":\"bitcoin-onchain-txid\",\"data\":\"\(String(repeating: "zz", count: 32))\"}",
            "{\"type\":\"bitcoin-onchain-txid\"}",
            "not json",
        ]
        for body in bodies {
            XCTAssertNil(PaykitBitcoin.Proof(json: Data(body.utf8)), body)
        }
    }

    func testLightningSettlementIdIsTheSha256OfThePreimage() throws {
        let zero = PaykitBitcoin.Proof.lightning(preimage: String(repeating: "00", count: 32))
        XCTAssertEqual(
            try PaykitTestHex.string(XCTUnwrap(zero.settlementId)),
            "66687aadf862bd776c8fc18b8e9f8e20089714856ee233b3902a591d0d5f2925"
        )
        let preimage = Data((0 ..< 32).map { UInt8($0) })
        let proof = PaykitBitcoin.Proof.lightning(preimage: PaykitTestHex.string(preimage))
        XCTAssertEqual(proof.settlementId, Data(SHA256.hash(data: preimage)))
    }

    func testOnchainSettlementIdIsTheTxidAfterAOneByteTag() {
        let txid = Data(repeating: 0xAB, count: 32)
        let lower = PaykitBitcoin.Proof.onchain(txid: PaykitTestHex.string(txid))
        let upper = PaykitBitcoin.Proof.onchain(txid: PaykitTestHex.string(txid).uppercased())
        XCTAssertEqual(lower.settlementId, Data([0x01]) + txid)
        XCTAssertEqual(upper.settlementId, lower.settlementId, "one transaction is one settlement")
        XCTAssertNil(PaykitBitcoin.Proof(type: "other", data: PaykitTestHex.string(txid)).settlementId)
    }
}
