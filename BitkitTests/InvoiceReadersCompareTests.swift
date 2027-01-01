@testable import Bitkit
import BitkitCore
import LDKNode
import XCTest

/// Compares ldk-node's reader of BOLT 11 invoices with `Bolt11`, which takes its place. The invoices are signed with
/// throwaway keys. No test here connects Spark, and no text that would make bitkit-core ask the network reaches it.
final class InvoiceReadersCompareTests: XCTestCase {
    /// How the readers differ on the invoices of one list, by name.
    private struct Differences {
        /// Both read it alike, but ldk-node finds another payee.
        var otherPayee: Set<String> = []
        var onlyCore: Set<String> = []
        var onlyLdkNode: Set<String> = []
        /// Anything else, with what was read.
        var unexpected: [String] = []

        mutating func compare(_ name: String, core: Reading?, ldkNode: Reading?) {
            guard core != ldkNode else { return }
            guard let core else {
                onlyLdkNode.insert(name)
                return
            }
            if ldkNode == nil {
                onlyCore.insert(name)
            } else if ldkNode?.with(payee: core.payee) == core {
                otherPayee.insert(name)
            } else {
                unexpected.append("\(name): core \(core), ldk-node \(String(describing: ldkNode))")
            }
        }
    }

    /// ldk-node checks the signature over the invoice as it would write it itself, core over the text as it was signed. The
    /// two differ when a number in the text has a zero digit in front. ldk-node then finds a payee who did not sign, and
    /// refuses the invoice when it names its payee.
    func testBothReadersReadEveryInvoiceAsItWasMade() async throws {
        let invoices = try Self.fixture().valid
        XCTAssertGreaterThan(invoices.count, 150)
        var differences = Differences()
        for invoice in invoices {
            let expected = Reading(
                paymentHash: invoice.paymentHash, amountMsat: invoice.amountMsat, network: invoice.network,
                createdAt: invoice.timestamp, expiresAt: Self.expiresAt(invoice.timestamp, invoice.expiry), payee: invoice.payee
            )
            for text in [invoice.invoice, invoice.invoice.uppercased()] {
                let core = try? await Self.readWithCore(text)
                if core != expected {
                    differences.unexpected.append("\(invoice.name): core \(String(describing: core))")
                }
                differences.compare(invoice.name, core: expected, ldkNode: Self.ldkNodeReading(text))
            }
        }
        let withZeroInFront: Set = ["zero expiry", "expiry with a zero digit in front", "final CLTV delta with a zero digit in front"]
        XCTAssertEqual(differences.unexpected, [])
        XCTAssertEqual(differences.otherPayee, withZeroInFront)
        XCTAssertEqual(differences.onlyCore, Set(withZeroInFront.map { "\($0), payee named" }))
    }

    /// Text that is no invoice, or an unusual one.
    func testTheReadersDifferOnlyOnTheseUnusualTexts() async throws {
        let fixture = try Self.fixture()
        let signer = try XCTUnwrap(fixture.valid.first?.payee)
        var differences = Differences()
        for text in fixture.other {
            let core = try? await Self.readWithCore(text.text)
            if let core, core.payee != signer {
                differences.unexpected.append("\(text.name): core finds another payee, \(core)")
            }
            differences.compare(text.name, core: core, ldkNode: Self.ldkNodeReading(text.text))
        }
        XCTAssertEqual(differences.unexpected, [])
        XCTAssertEqual(differences.otherPayee, ["leading zeros"])
        XCTAssertEqual(differences.onlyCore, ["leading zeros, payee named"])
        // Bitkit has no simnet, and core gives an amount of zero as no amount. Core also verifies the payee that it finds, and
        // refuses a signature with a high S. ldk-node does so only for a payee that the invoice names.
        XCTAssertEqual(differences.onlyLdkNode, ["simnet", "zero amount", "zero with multiplier", "high S"])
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
    func testBothReadersReadAnInvoiceOfSpark() async throws {
        let invoice = "lnbcrt10110n1p4nvvfmdqqnp4qfkv45nk9h6gv46n77kuge9vmwu6u3gf6repp9ufhyv5rnlqueexzpp578qak5y6xfr0gn28ekt78hvv7kr2" +
            "5akqr09wwh3hx86ca6k5yftssp5lryqfglxlsrsh0tsrhtczjvw6qcevdff2atzvs3pnlmejahcz9es9qyysgqcqzp2xqyz5vqrzjqvf7u49nu" +
            "d0w6dmjfryruacqf9e28qr67ey2yt4paz5aythchxs3cqqqqyqqtssqquqqqqlgqqqqqqqqfqeuy4d8wmga3vc7xk702f7wggaq5m8yq4t3xk8" +
            "3nze77melpm9cq5wj0uka7kqjg0aykm602wjz2phxkcvj5xguevs9w32cjz5ce90nsqn303r0"
        let ldkNode = try Self.readWithLdkNode(invoice)
        let core = try await Self.readWithCore(invoice)
        XCTAssertEqual(core, ldkNode)
        XCTAssertEqual(core.amountMsat, 1_011_000)
        XCTAssertEqual(core.network, "regtest")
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

    // MARK: - The two readers

    private struct Reading: Equatable {
        let paymentHash: String
        let amountMsat: UInt64?
        let network: String
        let createdAt: UInt64
        let expiresAt: Int
        let payee: String?

        func with(payee: String?) -> Reading {
            Reading(
                paymentHash: paymentHash, amountMsat: amountMsat, network: network, createdAt: createdAt, expiresAt: expiresAt, payee: payee
            )
        }
    }

    private static func expiresAt(_ timestamp: UInt64, _ expiry: UInt64) -> Int {
        let (sum, overflow) = timestamp.addingReportingOverflow(expiry)
        return overflow ? .max : Int(clamping: sum)
    }

    private static func ldkNodeReading(_ text: String) -> Reading? {
        try? readWithLdkNode(text)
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
            createdAt: invoice.secondsSinceEpoch(), expiresAt: expiresAt(invoice.secondsSinceEpoch(), invoice.expiryTimeSeconds()),
            payee: invoice.recoverPayeePubKey()
        )
    }

    private static func readWithCore(_ text: String) async throws -> Reading {
        let invoice = try await Bolt11.parse(text)
        // The app does not use the payee. Here it shows over which text core checked the signature.
        var payee: String?
        if case let .lightning(decoded) = try await decode(invoice: text.lowercased()) {
            payee = decoded.payeeNodeId?.hex
        }
        let network = switch invoice.network {
        case .bitcoin: "bitcoin"
        case .testnet: "testnet"
        case .signet: "signet"
        case .regtest: "regtest"
        }
        return Reading(
            paymentHash: invoice.paymentHash, amountMsat: invoice.amountMsat, network: network, createdAt: invoice.createdAt,
            expiresAt: invoice.expiresAt, payee: payee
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
