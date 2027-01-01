@testable import Bitkit
import BitkitCore
import XCTest

extension OpenPaymentsSource {
    /// A closed payment that the network dropped. `replaces` is the version before it.
    func drop(
        _ txid: String, coins: [OnchainOutpoint], to address: String, contact: String? = nil, replaces: String? = nil, at: UInt64 = 1,
        state: OnchainBroadcastEntry.State = .dropped
    ) {
        entries = (entries ?? []) + [OnchainBroadcastEntry(
            txid: txid, state: state, kind: replaces == nil ? .send : .feeBump, feeSats: 300, replacesTxid: replaces, createdAt: at
        )]
        activities[txid] = OnchainActivity(
            walletId: WalletScope.default, id: txid, txType: .sent, txId: txid, value: 50000, fee: 300, feeRate: 2, address: address,
            confirmed: false, timestamp: 1, isBoosted: false, boostTxIds: [], isTransfer: false, doesExist: false, confirmTimestamp: nil,
            channelId: nil, transferTxId: nil, contact: contact, createdAt: nil, updatedAt: nil, seenAt: nil
        )
        details[txid] = BitkitCore.TransactionDetails(
            walletId: WalletScope.default, txId: txid, amountSats: -50300,
            inputs: coins.map { TxInput(txid: $0.txid, vout: $0.vout, scriptsig: "", witness: [], sequence: 0) },
            outputs: [TxOutput(scriptpubkey: "", scriptpubkeyType: nil, scriptpubkeyAddress: address, value: 50000, n: 0)]
        )
    }
}

/// Which coins the app names for a payment while the network has dropped another one.
final class OnchainCoinPickerTests: XCTestCase {
    private let dropped = String(repeating: "a1", count: 32)
    private let alice = String(repeating: "y", count: 52)
    private let coins = (0 ..< 4).map {
        OnchainUtxo(outpoint: OnchainOutpoint(txid: String(repeating: "c3", count: 32), vout: $0), valueSats: 20000)
    }

    private var source: OpenPaymentsSource!
    private var backend: ObservingBackend!
    private var payments: OnchainOpenPayments!

    override func setUp() {
        source = OpenPaymentsSource()
        backend = ObservingBackend()
        backend.outputs = coins
        payments = OnchainOpenPayments(environment: source.environment, defaults: MemoryDefaults())
    }

    private func outpoints(_ indices: Int...) -> [OnchainOutpoint] {
        indices.map { coins[$0].outpoint }
    }

    private func pick(
        to address: String = "bcrt1qother", contact: String? = nil, mayReplace: Bool = true,
        covers: @escaping ([OnchainOutpoint]?) -> Bool = { _ in true }
    ) async throws -> [OnchainOutpoint]? {
        var answered: [OnchainOutpoint]?
        _ = try await OnchainCoinPicker(wallet: backend, openPayments: payments)
            .pick(for: OnchainNewPayment(address: address, contact: contact, mayReplace: mayReplace), price: { _ in 300 }) { from in
                guard covers(from) else { throw OnchainWalletError.InsufficientFunds }
                answered = from
                return []
            }
        return answered
    }

    func testAPaymentToSomebodyElseLeavesTheCoinsOfADroppedOne() async throws {
        source.drop(dropped, coins: outpoints(0, 1), to: "bcrt1qfirst")
        let picked = try await pick()
        XCTAssertEqual(picked, outpoints(2, 3))
    }

    func testTheCoinsOfADroppedPaymentAreTakenWhenTheOthersDoNotReach() async throws {
        source.drop(dropped, coins: outpoints(0, 1), to: "bcrt1qfirst")
        var asked: [[OnchainOutpoint]?] = []
        let picked = try await pick { from in
            asked.append(from)
            return from == nil
        }
        XCTAssertNil(picked, "among all coins")
        XCTAssertEqual(asked, [outpoints(2, 3), nil])
    }

    /// bitkit-core refuses a payment to the address of a dropped one that spends none of its coins.
    func testNothingIsLeftOutForTheAddressOfTheDroppedPayment() async throws {
        source.drop(dropped, coins: outpoints(0, 1), to: "bcrt1qfirst")
        var asked: [[OnchainOutpoint]?] = []
        _ = try await pick(to: "BCRT1QFIRST", mayReplace: false) { from in
            asked.append(from)
            return true
        }
        XCTAssertEqual(asked, [nil])
    }

    func testNothingIsLeftOutWithoutADroppedPaymentOrWithoutItsCoins() async throws {
        var picked = try await pick()
        XCTAssertNil(picked)

        source.drop(dropped, coins: outpoints(0, 1), to: "bcrt1qfirst", state: .unknown)
        await payments.refresh()
        picked = try await pick()
        XCTAssertNil(picked, "its coins are not free")

        source.entries = []
        source.drop(dropped, coins: [], to: "bcrt1qfirst")
        await payments.refresh()
        picked = try await pick()
        XCTAssertNil(picked, "its inputs are not stored")
    }

    func testACancelledChoiceIsNotMadeAmongAllCoins() async {
        source.drop(dropped, coins: outpoints(0, 1), to: "bcrt1qfirst")
        do {
            _ = try await OnchainCoinPicker(wallet: backend, openPayments: payments).pick(for: OnchainNewPayment(), price: { _ in 300 }) { from in
                XCTAssertNotNil(from)
                throw CancellationError()
            }
            XCTFail("picked")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
    }

    // MARK: - Replacing

    /// The coins picked for a payment to the person of a dropped one, that `needs` so many coins. Nil when the wallet's own
    /// choice was asked for.
    private func replace(
        needs: Int, to address: String = "bcrt1qnew", mayReplace: Bool = true, refusal: OnchainWalletError = .InsufficientFunds
    ) async throws -> [OnchainOutpoint]? {
        var isOwnChoice = false
        let payment = OnchainNewPayment(address: address, contact: alice, mayReplace: mayReplace)
        let picked = try await OnchainCoinPicker(wallet: backend, openPayments: payments).pick(for: payment) { coins in
            guard coins.count >= needs else { throw refusal }
            return 300
        } select: { _ in
            isOwnChoice = true
            return []
        }
        return isOwnChoice ? nil : picked.map(\.outpoint)
    }

    /// Otherwise both payments could go through.
    func testAPaymentToTheSamePersonSpendsTheCoinsOfTheDroppedOneFirst() async throws {
        source.drop(dropped, coins: outpoints(1), to: "bcrt1qfirst", contact: alice)
        var picked = try await replace(needs: 1)
        XCTAssertEqual(picked, outpoints(1))
        picked = try await replace(needs: 1, mayReplace: false)
        XCTAssertNil(picked)
        picked = try await replace(needs: 1, to: "BCRT1QFIRST")
        XCTAssertEqual(picked, outpoints(1), "bitkit-core refuses other coins for the same address")
    }

    /// A node that still has the replaced payment refuses one with a new unconfirmed coin.
    func testMoreCoinsAreConfirmedOnesFirstAndTheLargestOfThem() async throws {
        source.drop(dropped, coins: outpoints(1), to: "bcrt1qfirst", contact: alice)
        backend.outputs = [
            OnchainUtxo(outpoint: coins[0].outpoint, valueSats: 90000), coins[1],
            OnchainUtxo(outpoint: coins[2].outpoint, valueSats: 1000, isConfirmed: true),
            OnchainUtxo(outpoint: coins[3].outpoint, valueSats: 2000, isConfirmed: true),
        ]
        var picked = try await replace(needs: 2)
        XCTAssertEqual(picked, outpoints(1, 3))
        picked = try await replace(needs: 4)
        XCTAssertEqual(picked, outpoints(1, 3, 2, 0))
        picked = try await replace(needs: 5)
        XCTAssertNil(picked, "all coins do not reach")
    }

    /// The rate can be raised; other coins would not change that.
    func testARateThatIsTooLowKeepsTheCoinsOfTheDroppedPayment() async throws {
        source.drop(dropped, coins: outpoints(1), to: "bcrt1qfirst", contact: alice)
        let picked = try await replace(needs: 4, refusal: .ReplacementFeeTooLow(minSatPerKwu: 3000))
        XCTAssertEqual(picked, outpoints(1))
    }

    /// It would replace nothing: the coin that is left lets the older version of the payment go through.
    func testAPaymentWithALostCoinIsReplacedOnlyWhereEveryVersionSharesTheOther() async throws {
        let bumped = String(repeating: "b2", count: 32)
        let gone = OnchainOutpoint(txid: String(repeating: "d4", count: 32), vout: 0)
        source.drop(dropped, coins: [gone], to: "bcrt1qfirst", contact: alice)
        source.drop(bumped, coins: [gone] + outpoints(1), to: "bcrt1qfirst", contact: alice, replaces: dropped, at: 2)
        var picked = try await replace(needs: 1)
        XCTAssertNil(picked)

        source.details[dropped] = nil
        picked = try await replace(needs: 1)
        XCTAssertNil(picked, "its coins are not known")

        source.entries = []
        source.drop(dropped, coins: outpoints(1), to: "bcrt1qfirst", contact: alice)
        source.drop(bumped, coins: [gone] + outpoints(1), to: "bcrt1qfirst", contact: alice, replaces: dropped, at: 2)
        await payments.refresh()
        picked = try await replace(needs: 1)
        XCTAssertEqual(picked, outpoints(1))
    }

    func testEveryDroppedPaymentToThePersonIsReplacedAtOnce() async throws {
        let second = String(repeating: "b2", count: 32)
        source.drop(dropped, coins: outpoints(0), to: "bcrt1qfirst", contact: alice)
        source.drop(second, coins: outpoints(2), to: "bcrt1qsecond", contact: alice, at: 2)
        let picked = try await replace(needs: 1)
        XCTAssertEqual(picked, outpoints(0, 2))
    }

    /// Otherwise the amount on the review goes out from fewer coins, or fails without saying why.
    @MainActor
    func testAMaximumThatShrankIsToldAndNothingElse() async throws {
        let wallet = WalletViewModel(
            onchainBackend: backend, transferService: TransferService(lightningService: .shared), sheetViewModel: SheetViewModel(),
            feeEstimatesManager: FeeEstimatesManager(), onchainAttemptService: OnchainSendAttemptService(store: MemoryAttemptStore()),
            openPayments: payments
        )
        (wallet.sendAmountSats, wallet.selectedFeeRateSatsPerVByte) = (5000, 3)
        func shrunk(to sats: UInt64) async throws -> UInt64? {
            backend.sendAllQuote = { _ in .init(feeSats: 300, recipientAmountSats: sats, leftOutInputs: 0, leftOutSats: 0) }
            return try await wallet.shrunkMaximum(address: "bcrt1qother")
        }
        var maximum = try await shrunk(to: 4000)
        XCTAssertNil(maximum, "no send of everything")

        wallet.isMaxAmountSend = true
        for (sats, expected) in [(4000, 4000), (5000, nil), (6000, nil), (0, nil)] as [(UInt64, UInt64?)] {
            maximum = try await shrunk(to: sats)
            XCTAssertEqual(maximum, expected, "\(sats)")
        }
        backend.sendAllQuote = nil
        maximum = try await wallet.shrunkMaximum(address: "bcrt1qother")
        XCTAssertNil(maximum, "cannot be read")
    }

    @MainActor
    func testACoinIsLostOnlyWhenTheWalletSaysSo() async {
        let wallet = WalletViewModel(
            onchainBackend: backend, transferService: TransferService(lightningService: .shared), sheetViewModel: SheetViewModel(),
            feeEstimatesManager: FeeEstimatesManager(), onchainAttemptService: OnchainSendAttemptService(store: MemoryAttemptStore()),
            openPayments: payments
        )
        var isLost = await wallet.hasLostCoin()
        XCTAssertFalse(isLost, "no coins are named")
        wallet.selectedUtxos = [coins[0], coins[1]]
        isLost = await wallet.hasLostCoin()
        XCTAssertFalse(isLost)
        backend.outputs = [coins[0], coins[2]]
        isLost = await wallet.hasLostCoin()
        XCTAssertTrue(isLost)
    }

    /// Without this every swipe would prepare the same coins and be refused again.
    @MainActor
    func testAPaymentThatIsDroppedMeanwhileMakesTheAppPickAgain() async throws {
        let wallet = WalletViewModel(
            onchainBackend: backend, transferService: TransferService(lightningService: .shared), sheetViewModel: SheetViewModel(),
            feeEstimatesManager: FeeEstimatesManager(), onchainAttemptService: OnchainSendAttemptService(store: MemoryAttemptStore()),
            openPayments: payments
        )
        let payment = OnchainNewPayment(address: "bcrt1qother")
        (wallet.sendAmountSats, wallet.selectedFeeRateSatsPerVByte) = (5000, 3)
        backend.coinsAtRate = { [coins] _ in [coins[0]] }
        try await wallet.setUtxoSelection(coinSelectionAlgorythm: .branchAndBound, payment: payment)
        if wallet.hasOutdatedCoins {
            try await wallet.pickAutomaticCoinsForNewRate(algorithm: .branchAndBound, payment: payment)
        }
        XCTAssertFalse(wallet.hasOutdatedCoins)
        backend.pickedFrom = []
        try await wallet.pickAutomaticCoinsForNewRate(algorithm: .branchAndBound, payment: payment)
        XCTAssertEqual(backend.pickedFrom, [], "the same rate and the same payments")

        source.drop(dropped, coins: outpoints(0, 1), to: "bcrt1qfirst")
        await payments.refresh()
        XCTAssertTrue(wallet.hasOutdatedCoins)
        // The fee screens price the coins that are sent
        _ = try await wallet.coins(atRate: 3, algorithm: .branchAndBound, payment: payment)
        try await wallet.pickAutomaticCoinsForNewRate(algorithm: .branchAndBound, payment: payment)
        XCTAssertEqual(backend.pickedFrom, [outpoints(2, 3), outpoints(2, 3)])
        XCTAssertFalse(wallet.hasOutdatedCoins)

        // The user's own choice stays
        wallet.selectedUtxos = [coins[0]]
        source.entries = []
        await payments.refresh()
        XCTAssertFalse(wallet.hasOutdatedCoins)
        try await wallet.pickAutomaticCoinsForNewRate(algorithm: .branchAndBound, payment: payment)
        XCTAssertEqual(wallet.selectedUtxos, [coins[0]])
    }
}
