@testable import Bitkit
import BitkitCore
import XCTest

final class SparkExitFundingReleaseTests: XCTestCase {
    private let fundingAddress = "bcrt1qexitfunding"
    private let candidate = String(repeating: "ab", count: 32)

    private func attempt(
        to address: String? = nil, status: OnchainSendAttempt.Status = .unknown, walletId: String = "node:regtest:default:0"
    ) -> OnchainSendAttempt {
        var attempt = OnchainSendAttempt(
            id: UUID(), walletId: walletId, requestId: nil, orderId: nil, address: address ?? fundingAddress,
            amountSats: 5000, isMaxAmount: false, status: status, txid: candidate
        )
        attempt.recoveryContext = OnchainSendRecoveryContext(
            inputs: [OnchainOutpoint(txid: String(repeating: "ef", count: 32), vout: 0)], satsPerVbyte: 2, paymentIdentity: nil,
            candidateTxids: [candidate]
        )
        return attempt
    }

    private func record(_ phase: SparkExitRecord.Phase, fundingTxid: String? = nil) -> SparkExitRecord {
        SparkExitRecord(
            network: "regtest", createdAt: Date(), phase: phase, feeRateSatPerVbyte: 2, destination: "bcrt1qdestination",
            leafIds: ["leaf-1"],
            funding: [.init(index: 0, address: fundingAddress, pubkey: "02", txid: fundingTxid, vout: fundingTxid == nil ? nil : 0,
                            valueSats: fundingTxid == nil ? nil : 5000)],
            expectedSats: 1000
        )
    }

    private func utxo(_ txid: String, value: UInt64 = 6000) -> EsploraUtxo {
        EsploraUtxo(txid: txid, vout: 0, value: value, status: EsploraTxStatus(confirmed: false))
    }

    func testSendPendingOffersNoRetryBesideTheRemovalOfAPaymentThatCanNeverConfirm() {
        let send = attempt()
        XCTAssertFalse(SendPendingScreen.offersRetry(send, isSparkExitFunding: false, releaseOffered: true, coinsSpentElsewhere: true))
        XCTAssertTrue(SendPendingScreen.offersRetry(send, isSparkExitFunding: false, releaseOffered: true), "It can still confirm")
        XCTAssertTrue(SendPendingScreen.offersRetry(send, isSparkExitFunding: false, releaseOffered: false, coinsSpentElsewhere: true),
                      "Without the removal the payment keeps a way out")
    }

    func testSendPendingRetriesAnExitFundingUntilItsReleaseIsOffered() {
        let send = attempt()
        XCTAssertTrue(SendPendingScreen.offersRetry(send, isSparkExitFunding: false, releaseOffered: false))
        XCTAssertTrue(SendPendingScreen.offersRetry(send, isSparkExitFunding: true, releaseOffered: false),
                      "An unresolved exit funding is never left without a way out")
        XCTAssertFalse(SendPendingScreen.offersRetry(send, isSparkExitFunding: true, releaseOffered: true), "The release takes its place")
        XCTAssertEqual(SendPendingScreen.abandonNoteKey(send), "wallet__onchain_abandon_exit_note")
    }

    func testARetryIsOfferedAtARateTheWalletCanBuildItAt() {
        var send = attempt()
        send.recoveryContext?.candidateFeeRates = nil
        XCTAssertEqual(SendPendingScreen.retryFeeRate(send, refusedMinimum: nil, openPayments: []), 3, "the first transaction paid 2")
        send.recoveryContext?.candidateFeeRates = ["first": 2, "second": 7]
        XCTAssertEqual(SendPendingScreen.retryFeeRate(send, refusedMinimum: nil, openPayments: []), 8)
        XCTAssertEqual(SendPendingScreen.retryFeeRate(send, refusedMinimum: 12, openPayments: []), 12, "the wallet named it")
        XCTAssertEqual(SendPendingScreen.retryFeeRate(send, refusedMinimum: 5, openPayments: []), 8, "a higher one was sent since")
        XCTAssertEqual(SendPendingScreen.retryFeeRate(send, refusedMinimum: 5000, openPayments: []), 999, "the field takes no more")
        XCTAssertEqual(SendPendingScreen.retryFeeRate(nil, refusedMinimum: nil, openPayments: []), 1)
        XCTAssertEqual(["1", "4", "999"].map(SendPendingScreen.retryRate(typed:)), [1, 4, 999], "whatever the estimates are")
        XCTAssertEqual(["", "0", "1000", "1.5", "-1"].map(SendPendingScreen.retryRate(typed:)), [nil, nil, nil, nil, nil])
    }

    private func everything(isAmountFixed: Bool) -> OnchainSendAttempt {
        var send = OnchainSendAttempt(
            id: UUID(), walletId: OnchainSendAttemptService.walletId(index: 0), requestId: nil, orderId: nil, address: "bcrt1qto",
            amountSats: 5000, isMaxAmount: true, status: .unknown, txid: candidate
        )
        send.isAmountFixed = isAmountFixed
        send.recoveryContext = OnchainSendRecoveryContext(
            inputs: [], satsPerVbyte: 4, paymentIdentity: nil, candidateTxids: [candidate], candidateFeeRates: [candidate: 4]
        )
        return send
    }

    func testAPaymentOfEverythingIsOfferedAtItsOwnRateUntilALaterVersionPaidMore() {
        var send = everything(isAmountFixed: false)
        XCTAssertEqual(SendPendingScreen.retryFeeRate(send, refusedMinimum: nil, openPayments: []), 4)
        XCTAssertEqual(SendPendingScreen.retryFeeRate(send, refusedMinimum: 9, openPayments: []), 9)
        send.recoveryContext?.candidateFeeRates?["second"] = 7
        XCTAssertEqual(SendPendingScreen.retryFeeRate(send, refusedMinimum: nil, openPayments: []), 8)
    }

    func testTheRetryTellsWhetherTheAmountCanChange() {
        let changes = t("wallet__onchain_retry_max_note"), stays = t("wallet__onchain_retry_note")
        XCTAssertNotEqual(changes, stays)
        let recipient = "\n\nbcrt1qto\n" + CurrencyFormatter.formatSats(5000)
        XCTAssertEqual(SendPendingScreen.retryNote(everything(isAmountFixed: false), isSparkExitFunding: false), changes + recipient)
        XCTAssertEqual(SendPendingScreen.retryNote(everything(isAmountFixed: false), isSparkExitFunding: true), stays + recipient)
        XCTAssertEqual(SendPendingScreen.retryNote(everything(isAmountFixed: true), isSparkExitFunding: false), stays + recipient)
    }

    func testTheRetryNamesTheEarlierRateOnlyWhenItStartsAboveIt() {
        let second = String(repeating: "cd", count: 32)
        func raised(
            _ send: OnchainSendAttempt, refusedMinimum: UInt64? = nil, _ state: OnchainOpenPayment.State? = nil
        ) -> UInt32? {
            let open = state.map { OnchainOpenPayment(txids: [candidate, second], txid: second, state: $0, source: .attempt) }
            return SendPendingScreen.raisedFeeRate(send, refusedMinimum: refusedMinimum, openPayments: [open].compactMap { $0 })
        }
        var send = attempt()
        send.recoveryContext?.candidateTxids = [candidate, second]
        send.recoveryContext?.candidateFeeRates = [candidate: 9, second: 7]
        XCTAssertEqual(raised(send), 9, "the highest one")
        XCTAssertNil(raised(send, .dropped), "it is sent again as it is")
        XCTAssertEqual(raised(send, refusedMinimum: 12, .dropped), 7)
        send.recoveryContext?.candidateFeeRates = [candidate: 999]
        XCTAssertNil(raised(send), "the field takes no more")

        var all = everything(isAmountFixed: false)
        XCTAssertNil(raised(all), "it starts from its own rate")
        XCTAssertEqual(raised(all, refusedMinimum: 6), 4)
        all.recoveryContext?.candidateFeeRates?["second"] = 7
        XCTAssertEqual(raised(all), 7)

        let note = SendPendingScreen.retryNote(send, isSparkExitFunding: false, raisedFeeRate: 9).components(separatedBy: "\n\n")
        XCTAssertEqual(note.count, 3)
        XCTAssertEqual(note[1], t("wallet__send_retry_higher_fee", variables: ["rate": "9"]))
        XCTAssertTrue(note[1].contains("9"))
    }

    func testTheCancelWithRemainingCoinsSaysThatThePaymentCanStillGoThrough() {
        XCTAssertEqual(SendPendingScreen.abandonNoteKey(attempt(), isCoinMissing: true), "wallet__onchain_cancel_left_note")
        XCTAssertEqual(
            SendPendingScreen.abandonNoteKey(attempt(), coinsSpentElsewhere: true, isCoinMissing: true), "wallet__onchain_abandon_spent_note"
        )
    }

    func testTheApprovalNamesAnAmountThatChanged() {
        var prepared = Bitkit.PreparedOnchainSend(
            txid: candidate, inputs: [], recipientAmountSats: 99000, broadcast: { throw CancellationError() }
        )
        let changed = t("wallet__send_amount_changed_title")
        func text() -> String {
            SendPendingScreen.retryApprovalText(prepared, address: "bcrt1qto", feeSats: 440)
        }
        XCTAssertEqual(text().components(separatedBy: "\n").count, 3)
        XCTAssertTrue(text().contains("440"))
        prepared.insteadOfSats = 100_000
        XCTAssertTrue(text().contains("₿ \(CurrencyFormatter.formatSats(99000))"), text())
        XCTAssertTrue(text().contains("₿ \(CurrencyFormatter.formatSats(100_000))"), text())
        XCTAssertFalse(text().contains(changed))
        prepared.insteadOfSats = nil
        prepared.isAmountUnchecked = true
        XCTAssertTrue(text().contains(changed))
    }

    func testAnAmountFromAnInvoiceIsNeverSentAsEverything() {
        let invoice = OnChainInvoice(address: "bcrt1qto", amountSatoshis: 5000, label: nil, message: nil, params: nil)
        let open = OnChainInvoice(address: "bcrt1qto", amountSatoshis: 0, label: nil, message: nil, params: nil)
        XCTAssertTrue(SendAmountView.isAskedAmount(5000, onchain: invoice, lightning: nil))
        XCTAssertFalse(SendAmountView.isAskedAmount(5001, onchain: invoice, lightning: nil))
        XCTAssertFalse(SendAmountView.isAskedAmount(5000, onchain: open, lightning: nil))
        XCTAssertFalse(SendAmountView.isAskedAmount(0, onchain: open, lightning: nil))
    }

    func testADroppedPaymentIsOfferedAtItsOwnRateSoThatItIsSentAsItIs() {
        let second = String(repeating: "cd", count: 32)
        var send = attempt()
        send.recoveryContext?.candidateTxids = [candidate, second]
        send.recoveryContext?.candidateFeeRates = [candidate: 2, second: 7]
        func offered(_ state: OnchainOpenPayment.State, txid: String, refusedMinimum: UInt64? = nil) -> UInt32 {
            let open = OnchainOpenPayment(txids: [candidate, second], txid: txid, state: state, source: .attempt)
            return SendPendingScreen.retryFeeRate(send, refusedMinimum: refusedMinimum, openPayments: [open])
        }
        XCTAssertEqual(offered(.dropped, txid: second), 7)
        XCTAssertEqual(offered(.dropped, txid: candidate), 2, "the newest one the wallet tracks")
        XCTAssertEqual(offered(.unknown, txid: second), 8)
        XCTAssertEqual(offered(.dropped, txid: second, refusedMinimum: 12), 12, "the wallet named it")
        XCTAssertEqual(offered(.dropped, txid: second, refusedMinimum: 7), 7, "a lower rate was refused")
        XCTAssertEqual(offered(.dropped, txid: String(repeating: "ee", count: 32)), 8, "a transaction whose rate is not known")

        let other = OnchainOpenPayment(txids: ["aa"], txid: "aa", state: .dropped, source: .entry)
        XCTAssertEqual(SendPendingScreen.retryFeeRate(send, refusedMinimum: nil, openPayments: [other]), 8, "another payment")
    }

    func testPayingAgainOnlyWhileTheExitStillAsks() {
        let send = attempt()
        let asking = SparkExitFundingRelease.Exit(record: record(.awaitingFunding(requiredSats: 5000)), earlier: [])
        XCTAssertTrue(SparkExitFundingRelease.mayPayAgain(send, exit: asking, utxos: []))
        XCTAssertFalse(SparkExitFundingRelease.mayPayAgain(send, exit: asking, utxos: [utxo(String(repeating: "f1", count: 32))]),
                       "Funding from another wallet covered it")
        XCTAssertTrue(SparkExitFundingRelease.mayPayAgain(send, exit: asking, utxos: [utxo(String(repeating: "f1", count: 32), value: 1000)]),
                      "A partial payment from another wallet still leaves the ask")
        XCTAssertTrue(SparkExitFundingRelease.mayPayAgain(send, exit: asking, utxos: [utxo(candidate)]), "Its own coin covers it: a bump")
        XCTAssertFalse(SparkExitFundingRelease.mayPayAgain(send, exit: asking, utxos: [utxo(candidate), utxo(String(repeating: "f1", count: 32))]),
                       "Others alone cover it")
        XCTAssertFalse(SparkExitFundingRelease.mayPayAgain(send, exit: asking, utxos: nil), "The address could not be read")

        var awaiting = record(.awaitingFunding(requiredSats: 5000))
        awaiting.fundingPaymentTxid = candidate
        XCTAssertTrue(SparkExitFundingRelease.mayPayAgain(send, exit: .init(record: awaiting, earlier: []), utxos: []))
        XCTAssertTrue(SparkExitFundingRelease.mayPayAgain(send, exit: .init(record: awaiting, earlier: []),
                                                          utxos: [utxo(String(repeating: "f1", count: 32), value: 1000)]),
                      "It waits for this payment, which a retry only re-signs")
        let covering = utxo(String(repeating: "f1", count: 32))
        XCTAssertFalse(SparkExitFundingRelease.mayPayAgain(send, exit: .init(record: awaiting, earlier: []), utxos: [covering]),
                       "Another wallet covered it")
        var otherPayment = record(.awaitingFunding(requiredSats: 5000))
        otherPayment.fundingPaymentTxid = String(repeating: "f2", count: 32)
        XCTAssertFalse(SparkExitFundingRelease.mayPayAgain(send, exit: .init(record: otherPayment, earlier: []), utxos: []),
                       "It waits for another payment")
        XCTAssertFalse(SparkExitFundingRelease.mayPayAgain(send, exit: asking, utxos: [utxo(candidate, value: 100), covering]),
                       "Others alone cover it")
        let confirmed = EsploraUtxo(txid: candidate, vout: 0, value: 6000, status: EsploraTxStatus(confirmed: true))
        XCTAssertFalse(SparkExitFundingRelease.mayPayAgain(send, exit: asking, utxos: [confirmed]), "Its own coin confirmed")
        var approved = send
        approved.releaseApproved = true
        XCTAssertFalse(SparkExitFundingRelease.mayPayAgain(approved, exit: asking, utxos: []), "Its release is Send Pending's to finish")
        XCTAssertFalse(SparkExitFundingRelease.mayPayAgain(approved, exit: .init(record: nil, earlier: []), utxos: []),
                       "Not even once the exit's record is gone")
        XCTAssertFalse(SendPendingScreen.offersRetry(approved, isSparkExitFunding: true, releaseOffered: false))
        awaiting.fundingPaymentTxid = String(repeating: "f1", count: 32)
        XCTAssertFalse(SparkExitFundingRelease.mayPayAgain(send, exit: .init(record: awaiting, earlier: []), utxos: []))

        let funded = SparkExitFundingRelease.Exit(record: record(.running, fundingTxid: String(repeating: "f1", count: 32)), earlier: [])
        XCTAssertFalse(SparkExitFundingRelease.mayPayAgain(send, exit: funded, utxos: []))
        let cancelled = SparkExitFundingRelease.Exit(
            record: nil, earlier: [.init(address: fundingAddress, path: "m/0", kind: .cancelledFunding, date: Date())]
        )
        XCTAssertFalse(SparkExitFundingRelease.mayPayAgain(send, exit: cancelled, utxos: []))
        XCTAssertTrue(SparkExitFundingRelease.mayPayAgain(attempt(to: "bcrt1qordinary"), exit: funded, utxos: nil),
                      "A send to no exit's address is not refused")
    }

    func testAnEndedExitsAddressStaysListedUntilItsReadsAreOverOrASavingsSendToItIsSettled() throws {
        let send = attempt()
        var ended = record(.done, fundingTxid: String(repeating: "f1", count: 32))
        for other in [nil, "bcrt1qordinary"] {
            let read = SparkExitManager.endedExitAddress(stored: ended, unresolvedSendAddress: other, at: Date())
            XCTAssertEqual(read?.isHiddenWhileEmpty, true, "an empty address of a replaced exit is no row")
        }
        ended.isAddressWatchOver = true
        XCTAssertNil(SparkExitManager.endedExitAddress(stored: ended, unresolvedSendAddress: nil, at: Date()))
        XCTAssertNil(SparkExitManager.endedExitAddress(stored: ended, unresolvedSendAddress: "bcrt1qordinary", at: Date()))
        XCTAssertNil(SparkExitManager.endedExitAddress(stored: record(.awaitingFunding(requiredSats: 5000)),
                                                       unresolvedSendAddress: fundingAddress, at: Date()))

        let kept = try XCTUnwrap(SparkExitManager.endedExitAddress(stored: ended, unresolvedSendAddress: fundingAddress, at: Date()))
        var next = record(.awaitingFunding(requiredSats: 5000))
        next.funding = [.init(index: 1, address: "bcrt1qnextexit", pubkey: "02")]
        let replaced = SparkExitFundingRelease.Exit(record: next, earlier: [kept])
        XCTAssertTrue(SparkExitFundingRelease.isExitFunding(send, exit: replaced))
        XCTAssertTrue(SparkExitFundingRelease.exitNoLongerNeeds(send, exit: replaced), "Released, not retried to the old address")
        XCTAssertFalse(SparkExitFundingRelease.mayPayAgain(send, exit: replaced, utxos: []))
    }

    /// A start shows the ended exit's address only over an unresolved savings send of its wallet to it. Otherwise it keeps it
    /// hidden until its reads are over. It refuses to start while the send journal can't be read.
    @MainActor func testAStartShowsAnEndedExitsAddressOnlyOverItsUnresolvedSavingsSend() async throws {
        let pending = try await listedOnStart(walletIndex: 9980, status: .pending)
        XCTAssertEqual(pending?.map(\.address), [fundingAddress])
        XCTAssertEqual(pending?.first?.kind, .cancelledFunding)
        XCTAssertEqual(pending?.map(\.isHiddenWhileEmpty), [nil])
        for isWatchOver in [false, true] {
            let hidden: [Bool?] = isWatchOver ? [] : [true]
            let accepted = try await listedOnStart(walletIndex: 9981, status: .accepted, isWatchOver: isWatchOver)
            XCTAssertEqual(accepted?.map(\.isHiddenWhileEmpty), hidden, "a payment that went out landed")
            let none = try await listedOnStart(walletIndex: 9982, status: nil, isWatchOver: isWatchOver)
            XCTAssertEqual(none?.map(\.isHiddenWhileEmpty), hidden)
            let otherWallet = try await listedOnStart(walletIndex: 9984, status: .pending, journalWallet: 0, isWatchOver: isWatchOver)
            XCTAssertEqual(otherWallet?.map(\.isHiddenWhileEmpty), hidden, "another wallet's send says nothing of this exit")
        }
        let unreadable = try await listedOnStart(walletIndex: 9983, status: .pending, isJournalUnreadable: true)
        XCTAssertNil(unreadable, "started over an unread journal")
    }

    /// The earlier addresses a start over an ended exit leaves listed, nil when it refused.
    @MainActor private func listedOnStart(
        walletIndex: Int,
        status: OnchainSendAttempt.Status?,
        journalWallet: Int? = nil,
        isJournalUnreadable: Bool = false,
        isWatchOver: Bool = false
    ) async throws -> [SparkExitEarlierAddress]? {
        let store = SparkExitStore(walletIndex: walletIndex)
        let earlier = SparkExitEarlierAddressStore(walletIndex: walletIndex)
        defer {
            try? store.deleteWithCopies()
            try? earlier.delete()
        }
        var ended = record(.done, fundingTxid: String(repeating: "f1", count: 32))
        ended.isAddressWatchOver = isWatchOver
        try store.save(ended)
        let journal = MemoryAttemptStore()
        if let status {
            try journal.save([attempt(status: status, walletId: OnchainSendAttemptService.walletId(index: journalWallet ?? walletIndex))])
        }
        journal.failLoad = isJournalUnreadable
        let exit = SparkExitManager(walletIndex: walletIndex, attempts: OnchainSendAttemptService(store: journal))
        do {
            try await exit.keepEndedExitAddress()
        } catch {
            return nil
        }
        return try earlier.load()
    }

    func testPayingAgainIsRefusedWhenTheFundingAddressCannotBeRead() async throws {
        let asking = SparkExitFundingRelease.Exit(record: record(.awaitingFunding(requiredSats: 5000)), earlier: [])
        do {
            try await SparkExitFundingRelease.authorizePayAgain(attempt(), exit: asking, chain: nil)
            XCTFail("Paid again without reading the funding address")
        } catch {}
        try await SparkExitFundingRelease.authorizePayAgain(attempt(to: "bcrt1qordinary"), exit: asking, chain: nil)
    }

    func testAnUnreadableEarlierAddressListStillReadsTheExit() throws {
        let walletIndex = LightningService.shared.currentWalletIndex
        let store = SparkExitEarlierAddressStore(walletIndex: walletIndex)
        defer { try? store.delete() }
        try FileManager.default.createDirectory(at: store.url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: store.url)
        let send = attempt(to: "bcrt1qordinary", walletId: OnchainSendAttemptService.walletId(index: walletIndex))

        let exit = try XCTUnwrap(SparkExitFundingRelease.storedExit(for: send), "An ordinary send's Retry is never refused for it")
        XCTAssertEqual(exit.earlier, [])
    }
}
