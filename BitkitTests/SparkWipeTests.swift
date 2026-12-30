@testable import Bitkit
import BreezSdkSpark
import XCTest

/// A Spark payment that is still being prepared when its wallet is wiped, and the wallet opened after it.
@MainActor
final class SparkWipeTests: XCTestCase {
    /// An index no wallet of the test host uses, so its wipe deletes nothing of theirs.
    private let walletIndex = 97

    override func tearDown() async throws {
        SparkManager.shared.sdk = nil
        try await super.tearDown()
    }

    func testAWithdrawalPreparedByAWipedWalletIsNotSentByTheNextOne() async throws {
        let wiped = FakeSparkWallet()
        let next = FakeSparkWallet()
        SparkManager.shared.sdk = wiped
        let withdrawal = Task { try await SparkManager.shared.withdrawAll(to: "bcrt1q-savings", maxFeeSats: 1000) }
        await wiped.waitUntilPreparing()

        try await wipeAndOpenNextWallet()
        SparkManager.shared.sdk = next
        wiped.finishPreparing()
        let result = await withdrawal.result

        XCTAssertThrowsError(try result.get())
        XCTAssertEqual(next.sends, 0, "the next wallet must not pay what the wiped one prepared")
        XCTAssertEqual(wiped.sends, 0)
    }

    private func wipeAndOpenNextWallet() async throws {
        Bitkit.WalletSessions.shared.end()
        try await SparkManager.shared.wipe(walletIndex: walletIndex)
        // Not `waitForPreviousWallet`: the check has to hold on its own, without the wait.
        Bitkit.WalletSessions.shared.open()
    }
}

private final class FakeSparkWallet: BreezSdk, @unchecked Sendable {
    private struct NotFaked: Error {}

    private let lock = NSLock()
    private var sendCount = 0
    private let (preparing, didPrepare) = AsyncStream<Void>.makeStream()
    private let (gate, release) = AsyncStream<Void>.makeStream()

    var sends: Int {
        lock.withLock { sendCount }
    }

    init() {
        super.init(noPointer: NoPointer())
    }

    required init(unsafeFromRawPointer pointer: UnsafeMutableRawPointer) {
        super.init(unsafeFromRawPointer: pointer)
    }

    func waitUntilPreparing() async {
        for await _ in preparing {
            return
        }
    }

    func finishPreparing() {
        release.finish()
    }

    override func prepareSendPayment(request _: PrepareSendPaymentRequest) async throws -> PrepareSendPaymentResponse {
        didPrepare.yield()
        for await _ in gate {}
        let fee = SendOnchainSpeedFeeQuote(userFeeSat: 100, l1BroadcastFeeSat: 100)
        return PrepareSendPaymentResponse(
            paymentMethod: .bitcoinAddress(
                address: BitcoinAddressDetails(
                    address: "bcrt1q-savings", network: .regtest, source: PaymentRequestSource(bip21Uri: nil, bip353Address: nil)
                ),
                feeQuote: SendOnchainFeeQuote(
                    id: "quote", expiresAt: 0, speedFast: fee, speedMedium: fee, speedSlow: fee, isEstimate: false
                )
            ),
            amount: 20000,
            tokenIdentifier: nil,
            conversionEstimate: nil,
            feePolicy: .feesIncluded
        )
    }

    override func sendPayment(request _: SendPaymentRequest) async throws -> SendPaymentResponse {
        lock.withLock { sendCount += 1 }
        throw NotFaked()
    }

    override func getInfo(request _: GetInfoRequest) async throws -> GetInfoResponse {
        throw NotFaked()
    }

    override func disconnect() async throws {}
}
