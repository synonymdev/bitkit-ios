@testable import Bitkit
import BitkitCore
import XCTest

/// The address types of the coins that unconfirmed payments spend, from the stored details.
final class OnchainSpentTypesTests: XCTestCase {
    private struct Unreadable: Error {}

    private let payment = String(repeating: "a1", count: 32)
    private let other = String(repeating: "b2", count: 32)
    /// Has an output to an address of each type, numbered as in `types` and stored in the opposite order.
    private let funding = String(repeating: "f0", count: 32)
    private let types: [(type: AddressScriptType, address: String)] = [
        (.legacy, "mlegacy"), (.nestedSegwit, "2nested"), (.nativeSegwit, "bcrt1qnative"), (.taproot, "bcrt1ptaproot"),
    ]

    private func details(_ txid: String, spends: [UInt32] = [], of funding: String? = nil) -> BitkitCore.TransactionDetails {
        BitkitCore.TransactionDetails(
            walletId: WalletScope.default, txId: txid, amountSats: 0,
            inputs: spends.map { TxInput(txid: funding ?? self.funding, vout: $0, scriptsig: "", witness: [], sequence: 0) },
            outputs: txid != self.funding ? [] : types.enumerated().reversed().map { index, output in
                TxOutput(scriptpubkey: "", scriptpubkeyType: nil, scriptpubkeyAddress: output.address, value: 1000, n: UInt32(index))
            }
        )
    }

    private func entry(_ txid: String, _ state: OnchainBroadcastEntry.State, _ kind: OnchainBroadcastEntry.Kind = .send) -> OnchainBroadcastEntry {
        OnchainBroadcastEntry(txid: txid, state: state, kind: kind, feeSats: 1, replacesTxid: nil, createdAt: 1)
    }

    private func attempt(_ txid: String, spends vout: UInt32, status: OnchainSendAttempt.Status = .unknown) -> OnchainSendAttempt {
        var attempt = OnchainSendAttempt(
            id: UUID(), walletId: "wallet", requestId: nil, orderId: nil, address: "bcrt1qrecipient", amountSats: 1, isMaxAmount: false,
            status: status, txid: txid
        )
        attempt.recoveryContext = OnchainSendRecoveryContext(
            inputs: [OnchainOutpoint(txid: funding, vout: vout)], satsPerVbyte: 1, paymentIdentity: nil, candidateTxids: [txid]
        )
        return attempt
    }

    private func read(
        _ entries: [OnchainBroadcastEntry], attempt: OnchainSendAttempt? = nil, stored: [BitkitCore.TransactionDetails]
    ) async throws -> OnchainSpentTypes {
        let stored = Dictionary(uniqueKeysWithValues: (stored + [details(funding)]).map { ($0.txId, $0) })
        return try await OnchainSpentTypes.read(attempt: { attempt }, entries: { entries }, details: { stored[$0] })
    }

    func testAPaymentInEachStateUsesItsTypesAndOnlyADroppedOneReturnsThem() async throws {
        for state in [OnchainBroadcastEntry.State.unknown, .accepted, .dropped] {
            for kind in [OnchainBroadcastEntry.Kind.send, .sendAll, .feeBump, .cpfp] {
                let spent = try await read([entry(payment, state, kind)], stored: [details(payment, spends: [0, 3])])
                XCTAssertEqual(spent.inUse, [.legacy, .taproot], "\(state) \(kind)")
                XCTAssertEqual(spent.returned, state == .dropped ? [.legacy, .taproot] : [], "\(state) \(kind)")
                XCTAssertTrue(spent.isComplete)
                XCTAssertNotNil(spent.refusal(of: .taproot))
                XCTAssertNil(spent.refusal(of: .nestedSegwit))
            }
        }
        for (index, output) in types.enumerated() {
            let spent = try await read([entry(payment, .accepted)], stored: [details(payment, spends: [UInt32(index)])])
            XCTAssertEqual(spent.inUse, [output.type])
        }
    }

    func testAnOpenAttemptUsesItsTypesAndReturnsThemWithoutARecord() async throws {
        let open = attempt(payment, spends: 3)
        var spent = try await read([], attempt: open, stored: [])
        XCTAssertEqual(spent, OnchainSpentTypes(inUse: [.taproot], returned: [.taproot]))

        spent = try await read([entry(payment, .unknown)], attempt: open, stored: [details(payment, spends: [3])])
        XCTAssertEqual(spent, OnchainSpentTypes(inUse: [.taproot]))

        spent = try await read([], attempt: attempt(payment, spends: 3, status: .accepted), stored: [])
        XCTAssertEqual(spent, OnchainSpentTypes())
    }

    func testACoinThatCannotBeToldMayBeOfAnyType() async throws {
        let cases: [(String, [BitkitCore.TransactionDetails])] = [
            ("no details of the payment", []),
            ("no details of what paid the coin", [details(payment, spends: [0], of: other)]),
            ("no such output", [details(payment, spends: [9])]),
        ]
        for (name, stored) in cases {
            let spent = try await read([entry(payment, .dropped)], stored: stored)
            XCTAssertFalse(spent.isComplete, name)
            XCTAssertNotNil(spent.refusal(of: .taproot), name)
            XCTAssertEqual(spent.returned, [], "\(name): nothing is turned on by a guess")
        }
        var unknown = attempt(payment, spends: 0)
        unknown.recoveryContext = nil
        let spent = try await read([], attempt: unknown, stored: [])
        XCTAssertFalse(spent.isComplete)
    }

    func testTheTypesThatCanBeToldReturnBesideACoinThatCannot() async throws {
        let spent = try await read([entry(payment, .dropped)], stored: [details(payment, spends: [9, 3])])
        XCTAssertEqual(spent.returned, [.taproot])
        XCTAssertFalse(spent.isComplete)
        XCTAssertTrue(spent.refusal(of: .taproot) is AddressTypeInUse)
        XCTAssertTrue(spent.refusal(of: .legacy) is AddressTypeUnverified)
    }

    // MARK: - Payments the wallet has no record of

    /// `amounts`: what each unconfirmed payment changes the balance by.
    private func readListed(
        _ amounts: [String: Int64], confirmed: [String] = [], entries: [OnchainBroadcastEntry] = [], areEventsApplied: Bool = true,
        stored: [BitkitCore.TransactionDetails]
    ) async throws -> OnchainSpentTypes {
        let stored = Dictionary(uniqueKeysWithValues: stored.map { ($0.txId, $0) })
        let listed = (amounts.map { ($0.key, $0.value, false) } + confirmed.map { ($0, Int64(-1), true) }).map { txid, amount, isConfirmed in
            OnchainWalletTransaction(
                txid: txid, amountSats: amount, feeSats: nil, isConfirmed: isConfirmed, confirmationHeight: isConfirmed ? 100 : nil,
                confirmationBlockHash: nil, confirmationTime: nil, firstSeen: nil, lastSeen: nil
            )
        }
        return try await OnchainSpentTypes.read(
            listed: { listed }, areEventsApplied: { areEventsApplied }, attempt: { nil }, entries: { entries }, details: { stored[$0] }
        )
    }

    func testAnUnconfirmedPaymentOfAnEarlierVersionUsesItsTypesUntilItConfirms() async throws {
        let stored = [details(funding), details(payment, spends: [3])]
        // As much as the fee: a payment to an own address of another type
        var spent = try await readListed([payment: -1], confirmed: [funding], stored: stored)
        XCTAssertEqual(spent, OnchainSpentTypes(inUse: [.taproot]))
        XCTAssertEqual(spent.use(of: .taproot, totalSats: 0), .openPayment)
        XCTAssertEqual(spent.use(of: .legacy, totalSats: 0), .none)
        XCTAssertEqual(spent.use(of: .legacy, totalSats: 1), .coins, "an unconfirmed payment to the type counts in its balance")

        spent = try await readListed([:], confirmed: [funding, payment], stored: stored)
        XCTAssertEqual(spent, OnchainSpentTypes())
        // An activity whose transaction the wallet no longer lists
        spent = try await readListed([:], confirmed: [funding], stored: stored)
        XCTAssertEqual(spent, OnchainSpentTypes())
    }

    func testAPaymentWithARecordIsReadOnce() async throws {
        let spent = try await readListed(
            [payment: -5], confirmed: [funding], entries: [entry(payment, .dropped)], stored: [details(funding), details(payment, spends: [3])]
        )
        XCTAssertEqual(spent, OnchainSpentTypes(inUse: [.taproot], returned: [.taproot]))
    }

    func testAPaymentOfSomebodyElseKeepsNoTypeOn() async throws {
        var spent = try await readListed([payment: 7], stored: [details(payment, spends: [0, 1], of: other)])
        XCTAssertEqual(spent, OnchainSpentTypes())
        // The second of two in a row, from the sender's change of the first, which is listed
        spent = try await readListed([funding: 5, payment: 7], stored: [details(funding), details(payment, spends: [3])])
        XCTAssertEqual(spent, OnchainSpentTypes())
        XCTAssertEqual(spent.use(of: .taproot, totalSats: 0), .none)
        spent = try await readListed([payment: 7], stored: [])
        XCTAssertEqual(spent, OnchainSpentTypes(), "nothing of it has to be read")
    }

    /// The child pays its fee from the coin of the unconfirmed payment to this wallet.
    func testAChildOfAnIncomingPaymentUsesTheTypeItWasPaidTo() async throws {
        let spent = try await readListed([funding: 1000, payment: -200], stored: [details(funding), details(payment, spends: [2])])
        XCTAssertEqual(spent, OnchainSpentTypes(inUse: [.nativeSegwit]))
    }

    func testAListedPaymentThatCannotBeToldMayUseAnyType() async throws {
        let cases: [(String, [String], [BitkitCore.TransactionDetails])] = [
            ("no details of the payment", [], []),
            ("no listed parent", [], [details(payment, spends: [3])]),
            ("no details of a listed parent", [funding], [details(payment, spends: [3])]),
            ("no such output of a listed parent", [funding], [details(funding), details(payment, spends: [9])]),
        ]
        for (name, confirmed, stored) in cases {
            let spent = try await readListed([payment: -5], confirmed: confirmed, stored: stored)
            XCTAssertEqual(spent, OnchainSpentTypes(isComplete: false), name)
            XCTAssertEqual(spent.use(of: .taproot, totalSats: 0), .unknown, name)
        }
    }

    func testNothingCanBeToldBeforeTheEventsAreApplied() async throws {
        let spent = try await readListed([:], areEventsApplied: false, stored: [])
        XCTAssertTrue(spent.refusal(of: .taproot) is AddressTypeUnverified)
    }

    func testWhatCannotBeReadThrows() async {
        do {
            _ = try await OnchainSpentTypes.read(attempt: { throw Unreadable() }, entries: { [] }, details: { _ in nil })
            XCTFail("read without the journal")
        } catch {}
        do {
            _ = try await OnchainSpentTypes.read(attempt: { nil }, entries: { throw Unreadable() }, details: { _ in nil })
            XCTFail("read without the records")
        } catch {}
    }
}
