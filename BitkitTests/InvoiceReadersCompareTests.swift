@testable import Bitkit
import BitkitCore
import LDKNode
import XCTest

/// Compares ldk-node's reader of BOLT 11 invoices with what can take its place: the app's check of the text, bitkit-core's
/// `decode`, and the amount in the invoice's prefix. The invoices are signed with throwaway keys.
final class InvoiceReadersCompareTests: XCTestCase {
    func testBothReadersReadEveryInvoiceAsItWasMade() async throws {
        let invoices = try Self.fixture().valid
        XCTAssertGreaterThan(invoices.count, 150)
        for invoice in invoices {
            for text in [invoice.invoice, invoice.invoice.uppercased()] {
                let expected = Reading(
                    paymentHash: invoice.paymentHash, amountMsat: invoice.amountMsat, network: invoice.network, timestamp: invoice.timestamp,
                    expiry: invoice.expiry, payee: invoice.payee
                )
                XCTAssertEqual(try? Self.readWithLdkNode(text), expected, "ldk-node: \(invoice.name)")
                let reading = try? await Self.readWithCore(text)
                XCTAssertEqual(reading?.reading, expected, "core: \(invoice.name)")
                XCTAssertEqual(reading?.isExpired, try? Bolt11Invoice.fromStr(invoiceStr: text).isExpired(), "expired: \(invoice.name)")
                let msat = invoice.amountMsat ?? 0
                XCTAssertEqual(reading?.roundedSats, msat / 1000 + (msat % 1000 == 0 ? 0 : 1), "rounded sats: \(invoice.name)")
            }
        }
    }

    /// Text that is no invoice, or an unusual one. An answer of core where ldk-node refuses would be a weaker check.
    func testCoreAcceptsNothingThatLdkNodeRefuses() async throws {
        var onlyLdkNode: Set<String> = []
        for text in try Self.fixture().other {
            let ldkNode = try? Self.readWithLdkNode(text.text)
            let core = try? await Self.readWithCore(text.text).reading
            if ldkNode != nil, core == nil {
                onlyLdkNode.insert(text.name)
            } else {
                XCTAssertEqual(core, ldkNode, text.name)
            }
        }
        // Bitkit has no simnet
        XCTAssertEqual(onlyLdkNode, ["simnet"])
    }

    // MARK: - The two readers

    private struct Reading: Equatable {
        let paymentHash: String
        let amountMsat: UInt64?
        let network: String
        let timestamp: UInt64
        let expiry: UInt64
        let payee: String
    }

    private static func readWithLdkNode(_ text: String) throws -> Reading {
        let invoice = try Bolt11Invoice.fromStr(invoiceStr: text)
        let network = switch invoice.currency() {
        case .bitcoin: "bitcoin"
        case .bitcoinTestnet: "testnet"
        case .signet: "signet"
        case .regtest: "regtest"
        case .simnet: "simnet"
        }
        return Reading(
            paymentHash: String(invoice.paymentHash()), amountMsat: invoice.amountMilliSatoshis(), network: network,
            timestamp: invoice.secondsSinceEpoch(), expiry: invoice.expiryTimeSeconds(), payee: String(invoice.recoverPayeePubKey())
        )
    }

    private struct NoInvoice: Error {}

    private static func readWithCore(_ text: String) async throws -> (reading: Reading, roundedSats: UInt64, isExpired: Bool) {
        // Keeps a URI, an LNURL and a Lightning address away from `decode`, which would read or fetch them
        guard text == text.lowercased() || text == text.uppercased(), ScannedPaymentRequest.isBolt11Invoice(text) else { throw NoInvoice() }
        let bare = text.lowercased()
        guard case let .lightning(invoice) = try await decode(invoice: bare) else { throw NoInvoice() }
        let network = switch invoice.networkType {
        case .bitcoin: "bitcoin"
        case .testnet: "testnet"
        case .signet: "signet"
        case .regtest: "regtest"
        }
        let reading = try Reading(
            paymentHash: invoice.paymentHash.hex, amountMsat: amountMsat(ofBareInvoice: bare), network: network,
            timestamp: invoice.timestampSeconds, expiry: invoice.expirySeconds, payee: XCTUnwrap(invoice.payeeNodeId).hex
        )
        return (reading, invoice.amountSatoshis, invoice.isExpired)
    }

    /// The amount before the last "1" of an invoice: a number and what it is a part of a bitcoin. Nil without one.
    private static func amountMsat(ofBareInvoice invoice: String) throws -> UInt64? {
        guard let separator = invoice.lastIndex(of: "1"),
              let network = ["lnbcrt", "lntbs", "lnbc", "lntb"].first(where: { invoice[..<separator].hasPrefix($0) })
        else { throw NoInvoice() }
        let amount = invoice[..<separator].dropFirst(network.count)
        guard let last = amount.last else { return nil }
        // Tenths of a millisatoshi, the size of a pico-bitcoin
        let units: [Character: UInt64] = ["m": 1_000_000_000, "u": 1_000_000, "n": 1000, "p": 1]
        guard let number = UInt64(units[last] == nil ? amount : amount.dropLast()) else { throw NoInvoice() }
        let (tenths, overflow) = number.multipliedReportingOverflow(by: units[last] ?? 1_000_000_000_000)
        guard !overflow, tenths % 10 == 0 else { throw NoInvoice() }
        return tenths / 10
    }

    // MARK: - Invoices

    private struct Fixture: Decodable {
        struct Valid: Decodable {
            let name: String
            let invoice: String
            let paymentHash: String
            let amountMsat: UInt64?
            let network: String
            let timestamp: UInt64
            let expiry: UInt64
            let payee: String
        }

        struct Other: Decodable {
            let name: String
            let text: String
        }

        let valid: [Valid]
        let other: [Other]
    }

    private static func fixture() throws -> Fixture {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/bolt11-invoices.json")
        let data = try Data(contentsOf: Bundle(for: self).url(forResource: "bolt11-invoices", withExtension: "json") ?? file)
        return try JSONDecoder().decode(Fixture.self, from: data)
    }
}
