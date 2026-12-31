@testable import Bitkit
import BitkitCore
import XCTest

@MainActor
final class BoostFeeTests: XCTestCase {
    private let txid = String(repeating: "a", count: 64)
    private let wallet = ObservingBackend()
    private var made: [Made] = []
    private var feeAt: (UInt64) -> UInt64? = { $0 * 141 }
    private var amountAt: (UInt64) -> UInt64 = { _ in 100_000 }
    private var refusal: (UInt64) -> Error? = { _ in nil }
    private var whilePreparing: () async -> Void = {}
    private var time = ContinuousClock.now
    private var isSameWallet = true

    /// A prepared boost, with what became of it.
    private final class Made {
        let rate: UInt64
        var releases = 0

        init(rate: UInt64) {
            self.rate = rate
        }
    }

    override func setUp() async throws {
        try await super.setUp()
        let readiness = OnchainReadinessSource.shared.current
        addTeardownBlock { @MainActor in OnchainReadinessSource.shared.current = readiness }
        OnchainReadinessSource.shared.current = .ready
        wallet.onPrepareBoost = { @MainActor [unowned self] asked, rate in
            XCTAssertEqual(asked, txid)
            XCTAssertTrue(made.allSatisfy { $0.releases > 0 }, "The coins of the one before are still held")
            await whilePreparing()
            if let error = refusal(rate) {
                throw error
            }
            let boost = Made(rate: rate)
            made.append(boost)
            return PreparedOnchainSend(
                txid: String(format: "%064d", made.count), inputs: [], recipientAmountSats: amountAt(rate), miningFeeSats: feeAt(rate),
                broadcast: { .accepted(txid: "") }, release: { @MainActor in boost.releases += 1 }
            )
        }
    }

    // MARK: - The fee

    func testTheSheetShowsTheFeeOfWhatTheSwipeSends() async {
        let fee = makeFee(paid: 141)
        await fee.open { 5 }
        XCTAssertEqual(wallet.boosts, ["bump 5"])
        XCTAssertEqual(fee.rate, 5)
        XCTAssertEqual(fee.totalSats, 705)
        XCTAssertEqual(fee.addedSats, 564, "What the replacement pays more than the payment")
        XCTAssertNil(fee.note)
        XCTAssertTrue(fee.isReady)

        let swiped = await fee.swiped()
        XCTAssertEqual(swiped?.miningFeeSats, 705)
        XCTAssertEqual(wallet.boosts.count, 1, "Nothing is made after the swipe")
        fee.close()
        await settle()
        XCTAssertEqual(made.map(\.releases), [0], "The swipe has it")
        let second = await fee.swiped()
        XCTAssertNil(second)
    }

    func testTheRateIsRecommended() async throws {
        // At least 2 sat/vB more than the original
        let sent = makeFee(rate: 8)
        await sent.open { 4 }
        XCTAssertEqual(sent.rate, 10)
        XCTAssertFalse(sent.canLower)
        sent.close()
        await settle()

        let withoutRate = try await BoostFee.recommendation(for: activity(.sent), fastRate: nil, wallet: wallet)
        XCTAssertEqual(withoutRate, 10)

        wallet.cpfpRate = { _, own in
            XCTAssertEqual(own, 4)
            return 140
        }
        let received = makeFee(.received)
        await received.open { 4 }
        XCTAssertEqual(received.rate, 140, "A large, cheap parent needs a high rate")
        XCTAssertEqual(wallet.boosts.last, "child 140")
        XCTAssertNil(received.addedSats)
    }

    func testTheFeeFollowsTheLastTap() async {
        let fee = makeFee()
        await fee.open { 5 }
        fee.edit()
        fee.raise()
        fee.raise()
        fee.raise()
        fee.lower()
        XCTAssertEqual(fee.rate, 7, "The rate follows each tap")
        XCTAssertNil(fee.totalSats)
        XCTAssertFalse(fee.isReady)
        let early = await fee.swiped()
        XCTAssertNil(early)
        await settle()
        XCTAssertEqual(wallet.boosts, ["bump 5", "bump 7"])
        XCTAssertEqual(fee.totalSats, 987)
        XCTAssertTrue(fee.isReady)
        XCTAssertEqual(made.map(\.releases), [1, 0])

        fee.useRecommended()
        await settle()
        XCTAssertFalse(fee.isEditing)
        XCTAssertEqual(fee.rate, 5)
        XCTAssertEqual(made.map(\.releases), [1, 1, 0])
    }

    func testClosingTheSheetFreesTheCoins() async {
        let fee = makeFee()
        await fee.open { 5 }
        fee.close()
        await settle()
        XCTAssertEqual(made.map(\.releases), [1])

        // Closed while the wallet prepares
        let late = makeFee()
        whilePreparing = { @MainActor in late.close() }
        await late.open { 5 }
        await settle()
        XCTAssertEqual(made.map(\.releases), [1, 1])
        XCTAssertFalse(late.isReady)
    }

    // MARK: - Limits

    func testTheAmountOfThePaymentLimitsNoFee() async {
        wallet.cpfpRate = { _, _ in 9 }
        for type in [PaymentType.sent, .received] {
            let fee = makeFee(type, value: 1000)
            await fee.open { 9 }
            XCTAssertEqual(fee.totalSats, 1269)
            XCTAssertTrue(fee.isReady && fee.canRaise)
            XCTAssertNil(fee.note)
            fee.close()
            await settle()
        }
    }

    func testTheRateHasALimit() async {
        let sent = makeFee(value: 10_000_000)
        await sent.open { 600 }
        XCTAssertEqual(sent.rate, 500)
        XCTAssertFalse(sent.canRaise)
        sent.close()
        await settle()

        wallet.cpfpRate = { _, _ in 1200 }
        let received = makeFee(.received, value: 10_000_000)
        await received.open { 600 }
        XCTAssertEqual(received.rate, 1000)
        XCTAssertFalse(received.canRaise)
        received.close()
        await settle()

        // A lowest rate above it is the one rate that can be chosen
        refusal = { $0 < 700 ? OnchainWalletError.ReplacementFeeTooLow(minSatPerKwu: 175_000) : nil }
        let named = makeFee(value: 10_000_000)
        await named.open { 600 }
        XCTAssertEqual(named.rate, 700)
        XCTAssertTrue(named.isReady)
        XCTAssertFalse(named.canRaise || named.canLower)
    }

    // MARK: - Refusals

    func testALowestRateThatTheWalletNamesIsPrepared() async {
        refusal = { $0 < 9 ? OnchainWalletError.ReplacementFeeTooLow(minSatPerKwu: 2250) : nil }
        let fee = makeFee()
        await fee.open { 5 }
        XCTAssertEqual(wallet.boosts, ["bump 5", "bump 9"])
        XCTAssertEqual(fee.rate, 9)
        XCTAssertTrue(fee.isReady)
        XCTAssertNil(fee.note, "The recommendation was not the user's choice")
        XCTAssertFalse(fee.canLower)

        // The user's own choice is told why it changed
        fee.raise()
        await settle()
        refusal = { $0 < 12 ? OnchainWalletError.ReplacementFeeTooLow(minSatPerKwu: 3000) : nil }
        fee.raise()
        await settle()
        XCTAssertEqual(fee.rate, 12)
        XCTAssertTrue(fee.isReady)
        XCTAssertEqual(fee.note, t("wallet__send_fee_minimum", variables: ["rate": "12"]))
    }

    func testAWalletThatKeepsNamingHigherRatesIsNotAskedForEver() async {
        refusal = { OnchainWalletError.ReplacementFeeTooLow(minSatPerKwu: ($0 + 1) * 250) }
        let fee = makeFee()
        await fee.open { 5 }
        XCTAssertEqual(wallet.boosts, ["bump 5", "bump 6", "bump 7"])
        XCTAssertFalse(fee.isReady)
        XCTAssertNotNil(fee.note)
    }

    func testARefusalIsToldInTheSheet() async {
        let refusals: [(OnchainWalletError, String)] = [
            (.TransactionMayFundChannel, "wallet__boost_error_fee_fixed"),
            (.TransactionNotReplaceable, "wallet__boost_error_fee_fixed"),
            (.NoChangeOutput, "wallet__boost_error_no_change"),
            (.TransactionHasDescendant(descendantTxid: txid), "wallet__boost_error_descendant"),
            (.UneconomicalOutputs, "wallet__send_error_coins_not_worth_fee"),
            (.TooManyUnconfirmedAncestors, "wallet__send_error_unconfirmed_chain"),
            (.Timeout, "wallet__boost_fee_error"),
        ]
        for (error, key) in refusals {
            refusal = { _ in error }
            let fee = makeFee()
            await fee.open { 5 }
            XCTAssertEqual(fee.note, t(key), "\(error)")
            XCTAssertFalse(fee.isReady)
            let swiped = await fee.swiped()
            XCTAssertNil(swiped)
        }
        XCTAssertTrue(made.isEmpty)
    }

    func testWithoutARateNothingIsPrepared() async {
        let fee = makeFee()
        await fee.open { throw OnchainWalletError.FeeEstimateUnavailable }
        XCTAssertEqual(fee.note, t("wallet__boost_fee_error"))
        XCTAssertFalse(fee.isReady || fee.canRaise || fee.canLower)
        XCTAssertTrue(wallet.boosts.isEmpty)

        // Savings that are not ready are the reason then
        OnchainReadinessSource.shared.current = OnchainReadiness(state: .catchingUp)
        let early = makeFee()
        await early.open { throw OnchainWalletError.FeeEstimateUnavailable }
        XCTAssertEqual(early.note, OnchainReadiness.catchingUpText)
    }

    func testABoostThatNamesNoFeeIsFreedAndCannotBeSwiped() async {
        for sats in [nil, UInt64(0)] {
            feeAt = { _ in sats }
            let fee = makeFee()
            await fee.open { 5 }
            XCTAssertFalse(fee.isReady)
            XCTAssertNil(fee.totalSats)
            XCTAssertEqual(made.last?.releases, 1)
        }
    }

    // MARK: - An old boost

    func testAnOldBoostIsPreparedAgainAndGoesOutWhenItCostsNoMore() async {
        for renewedFee in [UInt64(705), 600] {
            let fee = makeFee()
            feeAt = { _ in 705 }
            await fee.open { 5 }
            time += BoostFee.lifetime
            feeAt = { _ in renewedFee }
            let swiped = await fee.swiped()
            XCTAssertEqual(swiped?.miningFeeSats, renewedFee)
            XCTAssertEqual(made.suffix(2).map(\.releases), [1, 0])
            made.last?.releases = 1
        }
    }

    func testAnOldBoostThatChangedWaitsForAnotherSwipe() async {
        for change in 0 ..< 2 {
            feeAt = { _ in 705 }
            amountAt = { _ in 100_000 }
            let fee = makeFee()
            await fee.open { 5 }
            time += BoostFee.lifetime
            if change == 0 {
                feeAt = { _ in 706 }
            } else {
                amountAt = { _ in 99999 }
            }
            let first = await fee.swiped()
            XCTAssertNil(first)
            XCTAssertEqual(fee.note, t("wallet__boost_fee_changed"))
            XCTAssertTrue(fee.isReady)
            let second = await fee.swiped()
            XCTAssertNotNil(second, "The new fee was shown")
            made.last?.releases = 1
        }
    }

    func testAnOldBoostThatCannotBeMadeAgainSendsNothing() async {
        let fee = makeFee()
        await fee.open { 5 }
        time += BoostFee.lifetime
        refusal = { _ in OnchainWalletError.TransactionMayFundChannel }
        let swiped = await fee.swiped()
        XCTAssertNil(swiped)
        XCTAssertEqual(fee.note, t("wallet__boost_error_fee_fixed"))
        XCTAssertFalse(fee.isReady || fee.isSending)
    }

    func testAnotherWalletSendsNothingAndClosesTheSheet() async {
        let fee = makeFee()
        await fee.open { 5 }
        isSameWallet = false
        let swiped = await fee.swiped()
        XCTAssertNil(swiped)
        XCTAssertTrue(fee.isObsolete)
        await settle()
        XCTAssertEqual(made.map(\.releases), [1])

        // It changed while the boost was prepared again
        isSameWallet = true
        let late = makeFee()
        await late.open { 5 }
        time += BoostFee.lifetime
        whilePreparing = { @MainActor [unowned self] in isSameWallet = false }
        let renewed = await late.swiped()
        XCTAssertNil(renewed)
        XCTAssertTrue(late.isObsolete)
        await settle()
        XCTAssertTrue(made.allSatisfy { $0.releases == 1 })
    }

    func testAfterAFailedSendTheBoostIsPreparedAgain() async {
        let fee = makeFee()
        await fee.open { 5 }
        _ = await fee.swiped()
        XCTAssertTrue(fee.isSending)
        XCTAssertFalse(fee.canRaise || fee.canLower)
        made.last?.releases = 1
        fee.sendFailed()
        await settle()
        XCTAssertTrue(fee.isReady)
        XCTAssertEqual(wallet.boosts, ["bump 5", "bump 5"])
    }

    // MARK: - Helpers

    /// Lets the work that a tap or closing the sheet began come to its end.
    private func settle() async {
        for _ in 0 ..< 200 {
            await Task.yield()
            try? await Task.sleep(for: .microseconds(100))
        }
    }

    private func makeFee(_ type: PaymentType = .sent, value: UInt64 = 1_000_000, paid: UInt64 = 100, rate: UInt64 = 1) -> BoostFee {
        BoostFee(
            activity: activity(type, value: value, paid: paid, rate: rate), wallet: wallet,
            attempts: OnchainSendAttemptService(store: MemoryAttemptStore()),
            sameWallet: { [unowned self] in { [unowned self] in isSameWallet } },
            now: { [unowned self] in time }, delay: { _ in }
        )
    }

    private func activity(_ type: PaymentType, value: UInt64 = 1000, paid: UInt64 = 100, rate: UInt64 = 1) -> OnchainActivity {
        OnchainActivity(
            walletId: WalletScope.default, id: "id", txType: type, txId: txid, value: value, fee: paid, feeRate: rate,
            address: "bcrt1qaddress", confirmed: false, timestamp: 1, isBoosted: false, boostTxIds: [],
            isTransfer: false, doesExist: true, confirmTimestamp: nil, channelId: nil, transferTxId: nil, contact: nil,
            createdAt: 1, updatedAt: 1, seenAt: nil
        )
    }
}
