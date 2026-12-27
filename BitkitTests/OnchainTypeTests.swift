@testable import Bitkit
import LDKNode
import XCTest

/// The app's on-chain types as they are stored, and the address types of ldk-node.
final class OnchainTypeTests: XCTestCase {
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

    // MARK: - Errors

    /// Without a node every call fails as `LightningService` fails it: an `AppError` over `CustomServiceError.nodeNotSetup`.
    func testCallsWithoutANodeFailAsLightningServiceDoes() async throws {
        try XCTSkipIf(Bitkit.LightningService.shared.hasNode, "The host app built a node")
        let types = LdkAddressTypes.shared
        let calls: [(String, () async throws -> Void)] = [
            ("setPrimaryAddressType", { try await types.setPrimaryAddressType(.taproot) }),
            ("addMonitoredAddressType", { try await types.addMonitoredAddressType(.taproot) }),
            ("removeMonitoredAddressType", { try await types.removeMonitoredAddressType(.taproot) }),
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
        let types = try await LdkAddressTypes.shared.monitoredAddressTypes()
        XCTAssertEqual(types, [])
    }
}
