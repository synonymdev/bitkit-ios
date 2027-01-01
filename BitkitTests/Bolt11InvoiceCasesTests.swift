@testable import Bitkit
import BitkitCore
import XCTest

/// Reads invoices signed with throwaway keys, and text that is no invoice. What is expected was compared with what ldk-node,
/// which read invoices before `Bolt11` did, gave for the same text. No test here connects Spark, and no text that would make
/// bitkit-core ask the network reaches it.
final class Bolt11InvoiceCasesTests: XCTestCase {
    func testEveryInvoiceIsReadAsItWasMade() async throws {
        let invoices = try Self.fixture().valid
        XCTAssertGreaterThan(invoices.count, 150)
        for invoice in invoices {
            for text in [invoice.invoice, invoice.invoice.uppercased()] {
                let expected = Reading(
                    paymentHash: invoice.paymentHash, amountMsat: invoice.amountMsat, network: invoice.network,
                    createdAt: invoice.timestamp, expiresAt: Self.expiresAt(invoice.timestamp, invoice.expiry)
                )
                let reading = try? await Self.read(text)
                XCTAssertEqual(reading, expected, invoice.name)
            }
        }
    }

    /// Text that is no invoice, or an unusual one. Of the refused ones, ldk-node read "simnet", a network Bitkit has not,
    /// "zero amount", "zero with multiplier" and "high S". Of the others, it refused "leading zeros, payee named", which is
    /// correctly signed.
    func testOnlyTheseUnusualInvoicesAreRead() async throws {
        var read: [String: UInt64] = [:]
        for text in try Self.fixture().other {
            guard let reading = try? await Self.read(text.text) else { continue }
            read[text.name] = reading.amountMsat ?? 0
        }
        XCTAssertEqual(read, ["leading zeros": 2_500_000, "leading zeros, payee named": 2_500_000])
    }

    /// Core would look these up or read another request in them.
    func testCoreIsNotAskedAboutTextThatIsNoBareInvoice() throws {
        let names: Set = ["lightning URI", "upper case URI", "bitcoin URI", "Lightning address", "LNURL", "LNURL with scheme"]
        let texts = try Self.fixture().other.filter { names.contains($0.name) }
        XCTAssertEqual(texts.count, names.count)
        for text in texts {
            XCTAssertFalse(ScannedPaymentRequest.isBolt11Invoice(text.text), text.name)
        }
    }

    /// Made by the Spark SDK's command line wallet on a local regtest, for 1011 sats.
    func testAnInvoiceOfSparkIsRead() async throws {
        let invoice = "lnbcrt10110n1p4nvvfmdqqnp4qfkv45nk9h6gv46n77kuge9vmwu6u3gf6repp9ufhyv5rnlqueexzpp578qak5y6xfr0gn28ekt78hvv7kr2" +
            "5akqr09wwh3hx86ca6k5yftssp5lryqfglxlsrsh0tsrhtczjvw6qcevdff2atzvs3pnlmejahcz9es9qyysgqcqzp2xqyz5vqrzjqvf7u49nu" +
            "d0w6dmjfryruacqf9e28qr67ey2yt4paz5aythchxs3cqqqqyqqtssqquqqqqlgqqqqqqqqfqeuy4d8wmga3vc7xk702f7wggaq5m8yq4t3xk8" +
            "3nze77melpm9cq5wj0uka7kqjg0aykm602wjz2phxkcvj5xguevs9w32cjz5ce90nsqn303r0"
        let reading = try await Self.read(invoice)
        XCTAssertEqual(reading.amountMsat, 1_011_000)
        XCTAssertEqual(reading.network, "regtest")
    }

    func testTheAmountIsReadFromThePrefix() throws {
        let amounts: [(String, sats: UInt64, msat: UInt64?)] = [
            ("lnbc1x", 0, nil), ("lnbcrt1x", 0, nil), ("lntb1x", 0, nil), ("lntbs1x", 0, nil),
            ("lnbc21x", 200_000_000, 200_000_000_000), ("lnbc20m1x", 2_000_000, 2_000_000_000), ("lnbcrt2500u1x", 250_000, 250_000_000),
            ("lntb11n1x", 2, 1100), ("lntbs10p1x", 1, 1), ("lnbcrt9990p1x", 1, 999), ("lnbc10010p1x", 2, 1001),
            ("lnbc9678785340p1x", 967_879, 967_878_534),
        ]
        for (invoice, sats, msat) in amounts {
            XCTAssertEqual(try Bolt11.amountMsat(ofBareInvoice: invoice, roundedUpSats: sats), msat, invoice)
        }
    }

    func testAnAmountThatIsUnreadableOrNotCoresIsRefused() {
        let refused: [(String, sats: UInt64)] = [
            ("lnbcm1x", 0), ("lnbcp1x", 0), ("lnbc25k1x", 25), ("lnbc2u5u1x", 1), ("lnbc11p1x", 1), ("lnbc1p1x", 1), ("lnbc-1u1x", 100),
            ("lnbc+1u1x", 100), ("lnbc01x", 0), ("lnbc0m1x", 0), ("lnbc0p1x", 0), ("lnbc999999999991x", 1), ("lnxy25u1x", 2500), ("lnbc", 0),
            // Another amount than core's, or one where core has none, or none where core has one
            ("lnbc25u1x", 2501), ("lnbc25u1x", 2499), ("lnbc25u1x", 0), ("lnbc1x", 1), ("lnbc10010p1x", 1),
        ]
        for (invoice, sats) in refused {
            XCTAssertThrowsError(try Bolt11.amountMsat(ofBareInvoice: invoice, roundedUpSats: sats), "\(invoice) \(sats)")
        }
    }

    // MARK: - Reading

    private struct Reading: Equatable {
        let paymentHash: String
        let amountMsat: UInt64?
        let network: String
        let createdAt: UInt64
        let expiresAt: Int
    }

    private static func expiresAt(_ timestamp: UInt64, _ expiry: UInt64) -> Int {
        let (sum, overflow) = timestamp.addingReportingOverflow(expiry)
        return overflow ? .max : Int(clamping: sum)
    }

    private static func read(_ text: String) async throws -> Reading {
        let invoice = try await Bolt11.parse(text)
        let network = switch invoice.network {
        case .bitcoin: "bitcoin"
        case .testnet: "testnet"
        case .signet: "signet"
        case .regtest: "regtest"
        }
        return Reading(
            paymentHash: invoice.paymentHash, amountMsat: invoice.amountMsat, network: network, createdAt: invoice.createdAt,
            expiresAt: invoice.expiresAt
        )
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
