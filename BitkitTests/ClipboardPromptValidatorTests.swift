@testable import Bitkit
import BitkitCore
import Network
import os
import XCTest

final class ClipboardPromptValidatorTests: XCTestCase {
    func testUsdtLinksAreValidatedLocallyWhenEnabled() async {
        let uri = "ethereum:\(PaykitUsdt.token)@42161/transfer?address=0x1111111111111111111111111111111111111111"
        for (input, enabled, expected) in [
            (uri, true, true),
            (" \(uri)&uint256=10001\n", true, true),
            (uri.replacingOccurrences(of: "ethereum:", with: "ETHEREUM:"), true, true),
            (uri, false, false),
            (uri.replacingOccurrences(of: "@42161", with: "@1"), true, false),
            (uri.replacingOccurrences(of: PaykitUsdt.token, with: "0x2222222222222222222222222222222222222222"), true, false),
            ("ethereum:invalid", true, false),
        ] {
            let supported = await ClipboardPromptValidator.isSupportedURI(
                input, ownPublicKey: nil, contacts: [], isUsdtEnabled: enabled
            ) { _ in
                XCTFail("USDT clipboard links must be validated locally: '\(input)'")
                return false
            }
            XCTAssertEqual(supported, expected, "\(input), enabled: \(enabled)")
        }
    }

    func testDisabledUsdtAddressesAreIgnoredWithoutDecoding() async {
        for value in ["0x1111111111111111111111111111111111111111", " 0x1111111111111111111111111111111111111111\n"] {
            let supported = await ClipboardPromptValidator.isSupportedURI(
                value, ownPublicKey: nil, contacts: [], isUsdtEnabled: false
            ) { _ in
                XCTFail("Disabled USDT addresses must not trigger a clipboard prompt or a decoder")
                return true
            }
            XCTAssertFalse(supported)
        }
    }

    func testLightningAddressCandidatesDoNotInvokeNetworkDecoder() async {
        for uri in [
            "alice@corp.example",
            "lightning:alice@corp.example",
            "LIGHTNING:alice@corp.example",
            "lnurlp:alice@corp.example",
            "bitkit://alice@corp.example",
            "bitkit://lightning:alice@corp.example",
            "bitkit://lightning:bitkit://alice@corp.example",
            "Lightning:alice@corp.example",
            "bitkit://LIGHTNING:alice@corp.example",
        ] {
            let supported = await ClipboardPromptValidator.isSupportedURI(uri, ownPublicKey: nil, contacts: [], isUsdtEnabled: false) { _ in
                XCTFail("Must not decode a network-resolved clipboard candidate before confirmation: '\(uri)'")
                return false
            }
            XCTAssertTrue(supported, uri)
        }
    }

    func testWrappedLnurlCandidatesDoNotInvokeNetworkDecoder() async {
        let lnurl = ClipboardLnurlEncoder.encode("http://127.0.0.1/lnurlp")
        for uri in wrappedLnurls(lnurl) {
            let supported = await ClipboardPromptValidator.isSupportedURI(uri, ownPublicKey: nil, contacts: [], isUsdtEnabled: false) { _ in
                XCTFail("Must not decode a network-resolved clipboard candidate before confirmation: '\(uri)'")
                return false
            }
            XCTAssertTrue(supported, uri)
        }
    }

    func testNativeInspectionDoesNotConnectToEncodedLnurlEndpoints() async throws {
        let probe = try ClipboardConnectionProbe()
        defer { probe.stop() }
        let ready = expectation(description: "loopback listener ready")
        probe.start(ready: ready)
        await fulfillment(of: [ready], timeout: 5)
        let port = try XCTUnwrap(probe.port)
        let lnurl = ClipboardLnurlEncoder.encode("http://127.0.0.1:\(port)/lnurlp")

        for uri in wrappedLnurls(lnurl) {
            let supported = await ClipboardPromptValidator.isSupportedURI(uri, ownPublicKey: nil, contacts: [], isUsdtEnabled: false)
            XCTAssertTrue(supported, uri)
        }
        XCTAssertEqual(probe.connections, 0, "Automatic inspection must not contact clipboard-derived endpoints")
    }

    func testExplicitNativeDecodingStillConnectsToEncodedLnurlEndpoints() async throws {
        let probe = try ClipboardConnectionProbe()
        defer { probe.stop() }
        let ready = expectation(description: "loopback listener ready")
        probe.start(ready: ready)
        await fulfillment(of: [ready], timeout: 5)
        let port = try XCTUnwrap(probe.port)
        let lnurl = ClipboardLnurlEncoder.encode("http://127.0.0.1:\(port)/lnurlp")

        let inputs = [lnurl, "https://example.com/pay?lightning=\(lnurl)", "bitkit://\(lnurl)"]
            + ["\r", "\u{0085}", "\u{2028}", "\u{2029}"].map { "https://example.com/\($0)?lightning=\(lnurl)" }
        for uri in inputs {
            // The probe returns 404; a decoding failure is expected, but the request proves the fixture is valid.
            let decoded = try? await decode(invoice: uri)
            XCTAssertNil(decoded)
        }
        XCTAssertEqual(probe.connections, inputs.count)
    }

    func testLocalPaymentFormatsRemainSupported() async {
        let address = "mipcBbFg9gMiCh81Kj8tqqdgoZub1ZJRfn"
        for uri in [address, "bitcoin:\(address)?amount=0.001", "LIGHTNING:\(address)", "bitkit://\(address)"] {
            let supported = await ClipboardPromptValidator.isSupportedURI(uri, ownPublicKey: nil, contacts: [], isUsdtEnabled: false)
            XCTAssertTrue(supported, uri)
        }
    }

    func testBolt11InvoiceRemainsLocallyValidated() async {
        let invoice =
            "lnbcrt200n1p5hn4c8dqqnp4qwrgh4a03djj2sl34465uwnxhva0gtpjm4u8kvzgc5jergrkm9syypp55lwcgfpkdwuknmekjgted72n0ddl5qtaha7knk7c9n7yrjr4auassp5jgqw0a9w33e2ta4j7gyjrvsvu0lv844w895305nd8spnknq3f2hq9qyysgqcqzp2xqyz5vqrzjq29gjy9sqjrrp48tz7hj2e5vm4l2dukc4csf2mn6qm32u3hted5leapyqqqqqqqtcsqqqqlgqqqqqqgq2qd2gk64eg2kfxtdaryrlh98hvu97jdaxz2ma7aeyuy2uy9vkn9x5qft47p9taju297xnrehva20xcfml7wacuv737xv3xjjzyrtplcxqpfpu9dt"
        let supported = await ClipboardPromptValidator.isSupportedURI(invoice, ownPublicKey: nil, contacts: [], isUsdtEnabled: false)
        XCTAssertTrue(supported)
    }

    func testOrdinaryUnsupportedContentRemainsRejected() async {
        for uri in [
            "",
            "ordinary clipboard text",
            "https://example.com",
            "alice+invalid@corp.example",
            "Alice@corp.example",
            "lnurl1invalid",
            "bitkit://gift-test-1000",
        ] {
            let supported = await ClipboardPromptValidator.isSupportedURI(uri, ownPublicKey: nil, contacts: [], isUsdtEnabled: false)
            XCTAssertFalse(supported, uri)
        }
    }

    func testBip21ValidationUsesDecoderResult() async {
        let uri = "bitcoin:mipcBbFg9gMiCh81Kj8tqqdgoZub1ZJRfn?message=bitcoin:donation"
        for decoderResult in [false, true] {
            var decodeCount = 0
            let supported = await ClipboardPromptValidator.isSupportedURI(uri, ownPublicKey: nil, contacts: []) {
                decodeCount += 1
                XCTAssertEqual($0, uri)
                return decoderResult
            }
            XCTAssertEqual(decodeCount, 1)
            XCTAssertEqual(supported, decoderResult)
        }
    }

    func testDuplicateBip21IsRejectedByCoreDecoder() async {
        let first = "bitcoin:bcrt1qr289x0fhg62672e8urudfnxnsr8tcax64xk2vk?amount=0.0000002&message=Bitkit"
        let second = "bitcoin:bcrt1qr289x0fhg62672e8urudfnxnsr8tcax64xk2vk?amount=0.0000003&message=Bitkit"
        let supported = await ClipboardPromptValidator.isSupportedURI(
            first + second, ownPublicKey: nil, contacts: []
        )
        XCTAssertFalse(supported)
    }

    func testHttpWrapperTerminatorsRemainOfflineBeforeConsent() async throws {
        let probe = try ClipboardConnectionProbe()
        defer { probe.stop() }
        let ready = expectation(description: "loopback listener ready")
        probe.start(ready: ready)
        await fulfillment(of: [ready], timeout: 5)
        let port = try XCTUnwrap(probe.port)
        let lnurl = ClipboardLnurlEncoder.encode("http://127.0.0.1:\(port)/lnurlp")
        for terminator in ["\r", "\u{0085}", "\u{2028}", "\u{2029}"] {
            for prefix in ["", "bitkit://", "lightning:bitkit://"] {
                let input = "\(prefix)https://example.com/\(terminator)?lightning=\(lnurl)"
                let supported = await ClipboardPromptValidator.isSupportedURI(input, ownPublicKey: nil, contacts: [])
                XCTAssertTrue(supported, input)
            }
        }
        let unsupported = await ClipboardPromptValidator.isSupportedURI(
            "https://example.com/\n?lightning=\(lnurl)", ownPublicKey: nil, contacts: []
        )
        XCTAssertFalse(unsupported, "Core does not match HTTP wrappers across LF")
        XCTAssertEqual(probe.connections, 0, "Interior terminators must not bypass pre-consent inspection")
    }

    func testNormalizedLnurlInspectionDoesNotContactEndpoints() async throws {
        let probe = try ClipboardConnectionProbe()
        defer { probe.stop() }
        let ready = expectation(description: "loopback listener ready")
        probe.start(ready: ready)
        await fulfillment(of: [ready], timeout: 5)
        let port = try XCTUnwrap(probe.port)
        let lnurl = ClipboardLnurlEncoder.encode("http://127.0.0.1:\(port)/lnurlp")
        for input in ["\u{0085}\(lnurl)", "bitkit://lightning: \(lnurl)", "bitkit://bitkbitkit://it://\(lnurl)"] {
            let supported = await ClipboardPromptValidator.isSupportedURI(input, ownPublicKey: nil, contacts: [])
            XCTAssertTrue(supported, input)
        }
        XCTAssertEqual(probe.connections, 0, "Normalized candidates must not contact endpoints before confirmation")
    }

    func testBip21WithLnurlMetadataIsValidatedWithoutNetworkRequests() async throws {
        let probe = try ClipboardConnectionProbe()
        defer { probe.stop() }
        let ready = expectation(description: "loopback listener ready")
        probe.start(ready: ready)
        await fulfillment(of: [ready], timeout: 5)
        let port = try XCTUnwrap(probe.port)
        let lnurl = ClipboardLnurlEncoder.encode("http://127.0.0.1:\(port)/lnurlp")
        let address = "bcrt1qr289x0fhg62672e8urudfnxnsr8tcax64xk2vk"
        let valid = "bitcoin:\(address)?message=bitcoin:donation&lightning=\(lnurl)"
        let doubled = "bitcoin:\(address)?amount=0.0000002bitcoin:\(address)?amount=0.0000003&lightning=\(lnurl)"

        for prefix in ["", "bitkit://", "bitkit://lightning:"] {
            for (uri, expected) in [(valid, true), (doubled, false)] {
                let supported = await ClipboardPromptValidator.isSupportedURI(prefix + uri, ownPublicKey: nil, contacts: [])
                XCTAssertEqual(supported, expected, prefix + uri)
            }
        }
        XCTAssertEqual(probe.connections, 0, "BIP21 inspection must not fetch optional LNURL metadata before consent")
    }

    func testAddresslessBip21WithLnurlIsOfferedWithoutNetworkRequests() async throws {
        let probe = try ClipboardConnectionProbe()
        defer { probe.stop() }
        let ready = expectation(description: "loopback listener ready")
        probe.start(ready: ready)
        await fulfillment(of: [ready], timeout: 5)
        let port = try XCTUnwrap(probe.port)
        let lnurl = ClipboardLnurlEncoder.encode("http://127.0.0.1:\(port)/lnurlp")

        let prefixes = [
            "", "BITCOIN", "bitkit://", "lightning:", "bitkit://lightning:",
            "LIGHTNING:", "lnurl:", "lightning:lightning:", "lightning: bitkit://",
        ]
        for prefix in prefixes {
            let uri = prefix == "BITCOIN" ? "BITCOIN:?lightning=\(lnurl)" : "\(prefix)bitcoin:?lightning=\(lnurl)"
            let supported = await ClipboardPromptValidator.isSupportedURI(uri, ownPublicKey: nil, contacts: [])
            XCTAssertTrue(supported, uri)
        }
        // An empty key holds the rest of its field, so `=bc=x` is no segwit fallback.
        let emptyKey = await ClipboardPromptValidator.isSupportedURI(
            "bitcoin:?=bc=x&lightning=\(lnurl)", ownPublicKey: nil, contacts: []
        )
        XCTAssertTrue(emptyKey)
        // bitkit-core reads the first of two Lightning values, so the request is offered too.
        let twoLnurls = await ClipboardPromptValidator.isSupportedURI(
            "bitcoin:?lightning=\(lnurl)&lightning=\(lnurl)", ownPublicKey: nil, contacts: []
        )
        XCTAssertTrue(twoLnurls)
        XCTAssertEqual(probe.connections, 0, "An address-less LNURL request must not be resolved before consent")
    }

    func testAddresslessLnurlIsOfferedOnlyWithFieldsTheDecoderAccepts() async throws {
        let probe = try ClipboardConnectionProbe()
        defer { probe.stop() }
        let ready = expectation(description: "loopback listener ready")
        probe.start(ready: ready)
        await fulfillment(of: [ready], timeout: 5)
        let port = try XCTUnwrap(probe.port)
        let lnurl = ClipboardLnurlEncoder.encode("http://127.0.0.1:\(port)/lnurlp")
        let address = "bcrt1qr289x0fhg62672e8urudfnxnsr8tcax64xk2vk"

        for fields in [
            "req-pop=callback", "REQ-other", "label=a&label=b", "message=a&MESSAGE=b", "pop=a&pop=b", "label&label=b",
            "amount=0.00002&amount=0.00002", "amount=&amount=1", "amount=0", "amount=0.000", "amount=.", "amount=1e3",
            "amount=-1", "amount=0,5", "amount=0.000000000001", "amount=0.00002&message=bitcoin:?amount=1",
            "label=bitcoin:\(address)?amount=1", "bitcoin:?amount=1",
        ] {
            for uri in ["bitcoin:?lightning=\(lnurl)&\(fields)", "bitcoin:?\(fields)&lightning=\(lnurl)"] {
                let isSupported = await ClipboardPromptValidator.isSupportedURI(uri, ownPublicKey: nil, contacts: [])
                XCTAssertFalse(isSupported, uri)
            }
        }
        for fields in [
            "amount=0.00002", "amount=.5", "amount=5.", "amount=0000000001.5", "amount=0.000020000000000",
            "amount=0.00000000001", "amount=", "amount", "label=a&message=b&pop=c", "message=bitcoin:coffee",
            "other=a&other=b",
        ] {
            let uri = "bitcoin:?\(fields)&lightning=\(lnurl)"
            let isSupported = await ClipboardPromptValidator.isSupportedURI(uri, ownPublicKey: nil, contacts: [])
            XCTAssertTrue(isSupported, uri)
        }
        XCTAssertEqual(probe.connections, 0, "An LNURL must not be resolved before consent")
    }

    func testNestedWrapperRequestsTheDecoderReadsDifferentlyAreNotOffered() async throws {
        let probe = try ClipboardConnectionProbe()
        defer { probe.stop() }
        let ready = expectation(description: "loopback listener ready")
        probe.start(ready: ready)
        await fulfillment(of: [ready], timeout: 5)
        let port = try XCTUnwrap(probe.port)
        let lnurl = ClipboardLnurlEncoder.encode("http://127.0.0.1:\(port)/lnurlp")
        let address = "bcrt1qr289x0fhg62672e8urudfnxnsr8tcax64xk2vk"

        for uri in [
            // A space after the inner scheme sends the decoder to its LNURL fallback.
            "lightning:lightning: bitcoin:\(address)?lightning=\(lnurl)",
            "lightning:lightning: bitcoin:?bcrt=\(address)&lightning=\(lnurl)",
            "lightning:lightning: bitcoin:\(address)?lightning=\(lnurl)&req-pop=callback",
            // The decoder refuses a required parameter, so OK could not open it.
            "bitcoin:?req-pop=callback&lightning=\(lnurl)",
            // The decoder strips fewer schemes than this request nests, so OK could not open it.
            "lightning:lightning:lightning:bitcoin:?lightning=\(lnurl)",
            "lightning:lightning:lightning:\(lnurl)",
        ] {
            let supported = await ClipboardPromptValidator.isSupportedURI(uri, ownPublicKey: nil, contacts: [])
            XCTAssertFalse(supported, uri)
        }
        XCTAssertEqual(probe.connections, 0, "A request the decoder reads differently must not be resolved before consent")
    }

    func testScannerRefusesRequestsTheDecoderReadsOnlyThroughItsLnurlFallback() {
        let address = "bcrt1qr289x0fhg62672e8urudfnxnsr8tcax64xk2vk"
        let request = "bitcoin:\(address)?lightning=lnurl1example&req-pop=callback"
        XCTAssertTrue(ScannedPaymentRequest.isRefused("lightning: \(request)"))
        XCTAssertTrue(ScannedPaymentRequest.isRefused("bitkit://lightning: \(request)"))
        XCTAssertFalse(ScannedPaymentRequest.reachesLnurlFallback(" \(request)"))
        XCTAssertFalse(ScannedPaymentRequest.reachesLnurlFallback("lightning:\(request)"))
    }

    func testNonNetworkDecodeKeepsOriginalNormalizedPayload() async {
        let supported = await ClipboardPromptValidator.isSupportedURI("  LIGHTNING:lnbc-invalid  ", ownPublicKey: nil, contacts: []) {
            XCTAssertEqual($0, "lnbc-invalid")
            return false
        }
        XCTAssertFalse(supported)
    }

    @MainActor
    func testExistingSetupAndContactCandidatesDoNotInvokeDecoder() async {
        snapshotAppDefaults(PaykitFeatureFlags.uiEnabledKey)
        UserDefaults.standard.set(true, forKey: PaykitFeatureFlags.uiEnabledKey)
        let key = "pubky3rsduhcxpw74snwyct86m38c63j3pq8x4ycqikxg64roik8yw5xg"
        for uri in [
            key,
            "https://btcpay.example/plugins/store123/samrock/protocol?setup=btc-chain&otp=abc123",
        ] {
            let supported = await ClipboardPromptValidator.isSupportedURI(uri, ownPublicKey: nil, contacts: [], isUsdtEnabled: false) { _ in
                XCTFail("Existing locally parsed candidates must not invoke the decoder")
                return false
            }
            XCTAssertTrue(supported, uri)
        }
    }

    private func wrappedLnurls(_ lnurl: String) -> [String] {
        [
            lnurl,
            lnurl.uppercased(),
            "  \(lnurl)  ",
            "lightning:\(lnurl)",
            "LNURL:\(lnurl.uppercased())",
            "lnurlp:\(lnurl)",
            "lnurlw:\(lnurl)",
            "lnurlc:\(lnurl)",
            "https://example.com/pay?lightning=\(lnurl)",
            "https://example.com/pay?amount=1&lightning=\(lnurl)",
            "HTTPS://EXAMPLE.COM/PAY?LIGHTNING=\(lnurl.uppercased())",
            "bitkit://\(lnurl)",
            "bitkit://lightning:\(lnurl)",
            "bitkit://bitkit://\(lnurl)",
            "bitkit://https://example.com/pay?lightning=\(lnurl)",
        ]
    }
}

private final class ClipboardConnectionProbe {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "ClipboardConnectionProbe")
    private let hits = OSAllocatedUnfairLock(initialState: 0)

    var port: UInt16? {
        listener.port?.rawValue
    }

    var connections: Int {
        hits.withLock { $0 }
    }

    init() throws {
        listener = try NWListener(using: .tcp, on: .any)
    }

    func start(ready: XCTestExpectation) {
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready: ready.fulfill()
            case let .failed(error):
                XCTFail("Loopback listener failed: \(error)")
                ready.fulfill()
            default: break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            hits.withLock { $0 += 1 }
            connection.start(queue: queue)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { _, _, _, _ in
                let response = Data("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
                connection.send(content: response, completion: .contentProcessed { _ in connection.cancel() })
            }
        }
        listener.start(queue: queue)
    }

    func stop() {
        listener.cancel()
    }
}

private enum ClipboardLnurlEncoder {
    private static let charset = Array("qpzry9x8gf2tvdw0s3jn54khce6mua7l")
    private static let generators: [UInt32] = [0x3B6A_57B2, 0x2650_8E6D, 0x1EA1_19FA, 0x3D42_33DD, 0x2A14_62B3]

    static func encode(_ url: String) -> String {
        var accumulator = 0
        var bits = 0
        var values: [UInt8] = []
        for byte in url.utf8 {
            accumulator = ((accumulator << 8) | Int(byte)) & 0xFFF
            bits += 8
            while bits >= 5 {
                bits -= 5
                values.append(UInt8((accumulator >> bits) & 31))
            }
        }
        if bits > 0 {
            values.append(UInt8((accumulator << (5 - bits)) & 31))
        }
        let hrp = Array("lnurl".utf8)
        let expanded = hrp.map { $0 >> 5 } + [0] + hrp.map { $0 & 31 }
        var checksum: UInt32 = 1
        for value in expanded + values + Array(repeating: 0, count: 6) {
            let top = checksum >> 25
            checksum = ((checksum & 0x1FFFFFF) << 5) ^ UInt32(value)
            for index in 0 ..< 5 where (top >> index) & 1 != 0 {
                checksum ^= generators[index]
            }
        }
        checksum ^= 1
        let checkValues = (0 ..< 6).map { UInt8((checksum >> (5 * (5 - $0))) & 31) }
        return "lnurl1" + (values + checkValues).map { String(charset[Int($0)]) }.joined()
    }
}
