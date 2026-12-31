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
        to address: String = "bcrt1qother", contact: String? = nil, covers: @escaping ([OnchainOutpoint]?) -> Bool = { _ in true }
    ) async throws -> [OnchainOutpoint]? {
        var answered: [OnchainOutpoint]?
        _ = try await OnchainCoinPicker(wallet: backend, openPayments: payments)
            .pick(for: OnchainNewPayment(address: address, contact: contact)) { from in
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
        let picked = try await pick(to: "BCRT1QFIRST")
        XCTAssertNil(picked)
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
            _ = try await OnchainCoinPicker(wallet: backend, openPayments: payments).pick(for: OnchainNewPayment()) { from in
                XCTAssertNotNil(from)
                throw CancellationError()
            }
            XCTFail("picked")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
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
