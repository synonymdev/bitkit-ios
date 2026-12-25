@testable import Bitkit
import BitkitCore
import XCTest

/// Fixed invoices read by `Bolt11` and by bitkit-core, to show where a switch to core would change a value.
final class Bolt11Tests: XCTestCase {
    func testReadsEveryField() throws {
        try assertInvoice(Self.mainnet2500Sats, amountMsat: 2_500_000, network: .bitcoin)
        try assertInvoice(Self.regtest12345Msat, amountMsat: 12345, network: .regtest)
        try assertInvoice(Self.regtest1Msat, amountMsat: 1, network: .regtest)
        try assertInvoice(Self.amountless, amountMsat: nil, network: .regtest)
        try assertInvoice(Self.routeHints, amountMsat: 1000, network: .regtest, hasRouteHints: true)
        try assertInvoice(Self.testnet, amountMsat: 1000, network: .testnet)
        try assertInvoice(Self.signet, amountMsat: 1000, network: .signet)
        try assertInvoice(Self.simnet, amountMsat: 1000, network: nil)
    }

    func testReadsUpperCaseAndRejectsAnythingButABareInvoice() throws {
        let invoice = Self.regtest12345Msat
        XCTAssertEqual(try Bolt11.parse(invoice.uppercased()), try Bolt11.parse(invoice))
        for text in [Self.mixedCase, " \(invoice) ", "lightning:\(invoice)", Self.badChecksum, ""] {
            XCTAssertThrowsError(try Bolt11.parse(text), text)
        }
    }

    func testCoreAgreesOnTheHashAndNetwork() async throws {
        let invoices: [(String, NetworkType)] = [
            (Self.mainnet2500Sats, .bitcoin), (Self.testnet, .testnet), (Self.signet, .signet), (Self.regtest1Msat, .regtest),
        ]
        for (text, network) in invoices {
            let invoice = try await coreInvoice(text)
            XCTAssertEqual(invoice.paymentHash.hex, Self.paymentHash)
            XCTAssertEqual(invoice.networkType, network)
        }
    }

    func testCoreRoundsAmountsUpAndReportsNoAmountAsZero() async throws {
        let amounts: [(String, UInt64)] = [(Self.regtest12345Msat, 13), (Self.regtest1Msat, 1), (Self.amountless, 0)]
        for (text, sats) in amounts {
            let invoice = try await coreInvoice(text)
            XCTAssertEqual(invoice.amountSatoshis, sats)
        }
    }

    func testCoreAcceptsTextThisParserRejects() async throws {
        for text in [Self.mixedCase, " \(Self.regtest12345Msat) ", "lightning:\(Self.regtest12345Msat)"] {
            let invoice = try await coreInvoice(text)
            XCTAssertEqual(invoice.paymentHash.hex, Self.paymentHash, text)
        }
    }

    private func assertInvoice(
        _ text: String, amountMsat: UInt64?, network: Bitkit.Network?, hasRouteHints: Bool = false, line: UInt = #line
    ) throws {
        let expected = Bolt11(paymentHash: Self.paymentHash, amountMsat: amountMsat, network: network, hasRouteHints: hasRouteHints)
        XCTAssertEqual(try Bolt11.parse(text), expected, line: line)
    }

    private func coreInvoice(_ text: String) async throws -> LightningInvoice {
        guard case let .lightning(invoice) = try await decode(invoice: text) else {
            throw AppError(message: "Not a Lightning invoice", debugMessage: text)
        }
        return invoice
    }

    // Signed with throwaway test keys, timestamp 1700000000.
    private static let paymentHash = "4bb06f8e4e3a7715d201d573d0aa423762e55dabd61a2c02278fa56cc6d294e0"
    private static let mainnet2500Sats =
        "lnbc25u1pj48ugqdq2vdhkven9v5pp5fwcxlrjw8fm3t5sp64eap2jzxa3w2hdt6cdzcq3837jke3kjjnsqsp5pyysjzgfpyysjzgfpyysjzgf" +
        "pyysjzgfpyysjzgfpyysjzgfpyys9qyysgqcqzysxqzjclgs87rxp5vvp4t2rz97zd5ux95xx3m3kkn26hacv2fedzld9lqz3n8c5egzxhfggp" +
        "tlgzprdx7wl2aswhgn7dlt9uamly2pazd2uzncqa5s0wk"
    private static let regtest12345Msat =
        "lnbcrt123450p1pj48ugqdq8d4ekzaqpp5fwcxlrjw8fm3t5sp64eap2jzxa3w2hdt6cdzcq3837jke3kjjnsqsp5pyysjzgfpyysjzgfpyysj" +
        "zgfpyysjzgfpyysjzgfpyysjzgfpyys9qyysgqcqzyse78x6fgvncy45c6rv9rnlys4958ym9c5wwsqrcagzhzgg0mq3rsngztl34dxqwzuqw0" +
        "m7cffdcfrkxkfkqredcdcrfr8s4ngk3kqfzsqt8pd85"
    private static let regtest1Msat =
        "lnbcrt10p1pj48ugqdq8w35ku7gpp5fwcxlrjw8fm3t5sp64eap2jzxa3w2hdt6cdzcq3837jke3kjjnsqsp5pyysjzgfpyysjzgfpyysjzgfp" +
        "yysjzgfpyysjzgfpyysjzgfpyys9qyysgqcqzys2njvcvckmz0etv9xay46shxjvypswkt3y7p5uenzs8z87ft0scgxqfphy4rt9wjq6kxv9g4" +
        "zh60ccuc9cc2l6ynn5eglz4drjytjtnsplws46s"
    private static let amountless =
        "lnbcrt1pj48ugqdq9v9h8jpp5fwcxlrjw8fm3t5sp64eap2jzxa3w2hdt6cdzcq3837jke3kjjnsqsp5pyysjzgfpyysjzgfpyysjzgfpyysjz" +
        "gfpyysjzgfpyysjzgfpyys9qyysgqcqzys0q7uu402htk83ukam0cy24d3r2a3xt8rhl6hejx8ccmj0yfgymgqd36t0kytfyk5zqcewl963m50" +
        "zm3gwnhtav8vrddt2zjv2dxlnlcpk2alkg"
    private static let routeHints =
        "lnbcrt10n1pj48ugqdqqpp5fwcxlrjw8fm3t5sp64eap2jzxa3w2hdt6cdzcq3837jke3kjjnsqsp5pyysjzgfpyysjzgfpyysjzgfpyysjzgf" +
        "pyysjzgfpyysjzgfpyys9qyysgqcqzysr9yqfx5kmx3xcgr9j5m62htnkgq4fx5tk02mq9vjs3nwnz9rfe9f5rkvqqqqqqqqqqqduqqqqqpqqq" +
        "qqqsqqvp9x8lxq6qng5payu33xv38epn6eraxeq79xl56gnput0daev07xdcqqqqqqqqqqr0qqqqqqyqqqqqzqqpsrzjqdrzw7ddf2knj52xz3" +
        "635uggtuh3pcw85kf7fcpsa76msusuu4dskqqqqqqqqqqpf5qqqqqpqqqqqqsqqvpv2vwr2cjz2sdah3sh45jjrduz089kmdawrkusjxx53376" +
        "ux9qsz20j8r96htlp5avy3lyprunfswq5sqgzepu57pxtt57fkpjpucfqqx2jf5a"
    private static let testnet =
        "lntb10n1pj48ugqdqzdcpp5fwcxlrjw8fm3t5sp64eap2jzxa3w2hdt6cdzcq3837jke3kjjnsqsp5pyysjzgfpyysjzgfpyysjzgfpyysjzgf" +
        "pyysjzgfpyysjzgfpyys9qyysgqcqzyscxv5g7ne7pjj0j80m50l938sehxet2y42wyw5086zl29k340k85k94rsqsjcvdsc4hgdtzkh527yk2" +
        "re578vzd0ju2pflta596e5c2gqxpuzh5"
    private static let signet =
        "lntbs10n1pj48ugqdqzdcpp5fwcxlrjw8fm3t5sp64eap2jzxa3w2hdt6cdzcq3837jke3kjjnsqsp5pyysjzgfpyysjzgfpyysjzgfpyysjzg" +
        "fpyysjzgfpyysjzgfpyys9qyysgqcqzysurjj5qdyz062kt2r33zk9ymnemgerrcqs692whdzw2yxqlp98hv32xqaf7al5smadxsssthwdrufn" +
        "uzcs6jrydwqftzs6ek0ms9uujqqxkc6fj"
    private static let simnet =
        "lnsb10n1pj48ugqdqzdcpp5fwcxlrjw8fm3t5sp64eap2jzxa3w2hdt6cdzcq3837jke3kjjnsqsp5pyysjzgfpyysjzgfpyysjzgfpyysjzgf" +
        "pyysjzgfpyysjzgfpyys9qyysgqcqzys053g7ujkscmnngh0r6al3jat0vpyny42ykmdhqtrdnj9d3scgg09yqgx6sty0f07sygh73m9x7wmdc" +
        "syvkc4yhgg9kdjzzf7relx2gqqwt27qx"
    private static let mixedCase = String(regtest12345Msat.prefix(20)) + regtest12345Msat.dropFirst(20).uppercased()
    private static let badChecksum = String(regtest12345Msat.dropLast()) + "q"
}
