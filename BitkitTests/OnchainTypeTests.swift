@testable import Bitkit
import XCTest

/// The app's on-chain types as they are stored.
final class OnchainTypeTests: XCTestCase {
    private let txid = String(repeating: "ab", count: 32)

    // MARK: - Address types

    func testAddressTypeKeepsItsStoredNames() {
        XCTAssertEqual(
            Bitkit.AddressType.allAddressTypes.map(\.stringValue), ["legacy", "nestedSegwit", "nativeSegwit", "taproot"]
        )
        for type in Bitkit.AddressType.allAddressTypes {
            XCTAssertEqual(Bitkit.AddressType.from(string: type.stringValue), type)
        }
    }

    // MARK: - Coin selection

    func testCoinSelectionKeepsItsStoredNames() {
        let cases: [(OnchainCoinSelection, String)] = [
            (.branchAndBound, "branchAndBound"),
            (.largestFirst, "largestFirst"),
            (.oldestFirst, "oldestFirst"),
            (.singleRandomDraw, "singleRandomDraw"),
        ]
        for (app, stored) in cases {
            XCTAssertEqual(app.stringValue, stored)
            XCTAssertEqual(OnchainCoinSelection.from(stringValue: stored), app)
        }
        XCTAssertEqual(OnchainCoinSelection.from(stringValue: "unknown"), .largestFirst)
    }

    // MARK: - Coins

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
}
