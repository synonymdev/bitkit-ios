@testable import Bitkit
import BreezSdkSpark
import Combine
import XCTest

/// When a Spark withdrawal to a contact counts as sent, as never sent, or as still open.
@MainActor
final class SparkContactWithdrawalTests: XCTestCase {
    private let address = "bcrt1q6rhpng9evdsfnn833a4f4vej0asu6dk5srld6x"

    override func setUp() async throws {
        try await super.setUp()
        snapshotAppDefaultsDomain()
        SparkManager.pendingContactWithdrawal = nil
        SparkManager.contactWithdrawalTxIds = []
    }

    // MARK: Which payment is the withdrawal's

    func testJournaledWithdrawalMatchesOnlyItsOwnAttempt() {
        let other = payment(id: "other", to: "bcrt1qother", timestamp: 1001)
        let earlier = payment(id: "earlier", timestamp: 2000)
        let sent = payment(id: "sent", timestamp: 1001)
        var pending = SparkContactWithdrawal(
            address: address, amountSats: 20000, contact: "contact", startedAt: 1000,
            earlierPaymentIds: SparkManager.withdrawalIds(to: address, amountSats: 20000, in: [other, earlier])
        )

        XCTAssertEqual(pending.earlierPaymentIds, ["earlier"])
        XCTAssertEqual(SparkManager.matchingWithdrawal(pending, in: [other, earlier, sent])?.id, "sent")
        XCTAssertNil(
            SparkManager.matchingWithdrawal(pending, in: [other, earlier]),
            "An earlier withdrawal to the same address is never this attempt"
        )

        pending.paymentId = "sent"
        XCTAssertNil(SparkManager.matchingWithdrawal(pending, in: [other, earlier]), "Once Spark returned the attempt, only that payment settles it")
        XCTAssertEqual(SparkManager.matchingWithdrawal(pending, in: [earlier, sent])?.id, "sent")
    }

    func testAWithdrawalSparkListsWithoutDetailsIsMatchedByItsKeyAndKeptOpen() {
        let pending = withdrawal(key: "key")
        var listed = payment(id: "key", timestamp: 1001)
        listed.status = .pending
        listed.details = nil
        let past = 1000 + SparkManager.contactWithdrawalExpirySecs * 10

        let matched = SparkManager.matchingWithdrawal(pending, in: [listed])
        XCTAssertEqual(matched?.id, "key", "Spark keeps the send's idempotency key as the payment's id")
        XCTAssertFalse(
            SparkManager.canCloseUnlisted(pending, listed: matched, now: past),
            "A withdrawal Spark lists without its details may still pay out, so its journal stays open"
        )

        listed.status = .failed
        XCTAssertTrue(
            SparkManager.canCloseUnlisted(pending, listed: SparkManager.matchingWithdrawal(pending, in: [listed]), now: past),
            "One Spark failed before it had withdrawal details never pays out"
        )
    }

    // MARK: When it counts as never sent

    func testUnlistedWithdrawalIsDroppedOnlyAfterTheExpiry() {
        var pending = withdrawal()
        let expiry = SparkManager.contactWithdrawalExpirySecs

        XCTAssertFalse(SparkManager.canCloseUnlisted(pending, now: 1001), "A sync right after the send may not list the withdrawal yet")
        XCTAssertTrue(SparkManager.canCloseUnlisted(pending, now: 1000 + expiry))

        pending.paymentId = "sent"
        XCTAssertFalse(
            SparkManager.canCloseUnlisted(pending, now: 1000 + expiry * 10),
            "A withdrawal Spark returned went out and is never dropped as unsent"
        )
    }

    func testAFailedWithdrawalStaysOpenAfterASyncThatNeverReachedSpark() async {
        var allowedClears: [Bool] = []
        // The sync call returns, but Spark keeps its failed sync in `lastSyncError`, so it never synced after the failure.
        await SparkManager.settleAfterFailedWithdrawal(
            failedAt: 1000,
            syncWallet: {},
            hasSynced: { _ in false },
            settle: { allowedClears.append($0) }
        )
        XCTAssertEqual(allowedClears, [false], "A sync that never reached Spark can't show the withdrawal was never sent")

        var syncedAfter: UInt64?
        await SparkManager.settleAfterFailedWithdrawal(
            failedAt: 1000,
            syncWallet: {},
            hasSynced: { syncedAfter = $0; return true },
            settle: { allowedClears.append($0) }
        )
        XCTAssertEqual(syncedAfter, 1000)
        XCTAssertEqual(allowedClears, [false, true])

        // Spark's `.synced` event also follows a sync that never reached it.
        await SparkManager.settleAfterSync(since: 900, hasSynced: { syncedAfter = $0; return false }, settle: { allowedClears.append($0) })
        XCTAssertEqual(syncedAfter, 900)
        XCTAssertEqual(allowedClears, [false, true, false], "A synced event alone can't show the withdrawal was never sent")
    }

    func testADefiniteSparkRefusalClosesTheWithdrawalAtOnce() async {
        var steps: [String] = []
        let refused = await SparkManager.withdrawalSendFailure(
            SdkError.InsufficientFunds(tokenIdentifier: nil),
            closeUnsent: { steps.append("closed") },
            settleLater: { steps.append("settle later") }
        )
        XCTAssertTrue(refused is SparkWithdrawalNotSent, "Spark picks leaves before anything reaches the operators")
        XCTAssertEqual(steps, ["closed"], "A refusal releases the journal at once instead of after the expiry")

        steps = []
        let feeRose = await SparkManager.withdrawalSendFailure(
            SdkError.InvalidInput(
                "The onchain fee rose to 900 sats at the slowest speed, above the 500 sats quoted for this payment. Please re-prepare the payment."
            ),
            closeUnsent: { steps.append("closed") },
            settleLater: { steps.append("settle later") }
        )
        XCTAssertTrue(feeRose is SparkWithdrawalNotSent, "Spark checks a refreshed quote's fee before it withdraws")
        XCTAssertEqual(steps, ["closed"])

        steps = []
        let unknown = await SparkManager.withdrawalSendFailure(
            SdkError.SparkError("operators"),
            closeUnsent: { steps.append("closed") },
            settleLater: { steps.append("settle later") }
        )
        XCTAssertFalse(unknown is SparkWithdrawalNotSent)
        XCTAssertEqual(steps, ["settle later"], "An outcome that may have sent it settles from the sync after it")
    }

    func testAContactWithdrawalIsRefusedOnceAnExitHoldsSpark() async {
        let spends = SparkSpends { true }
        var steps: [String] = []
        do {
            _ = try await SparkManager.sendJournaledWithdrawal(
                spends: spends,
                send: { steps.append("sent") },
                closeUnsent: { steps.append("closed") },
                settleLater: { steps.append("settle later") }
            )
            XCTFail("A contact withdrawal went out while an exit held Spark")
        } catch {
            XCTAssertTrue(error is SparkWithdrawalNotSent, "Nothing left, so the payment fails instead of staying unknown")
        }
        XCTAssertEqual(steps, ["closed"], "The exit's leaves stay unspent and the journal closes at once")
        XCTAssertEqual(spends.inFlight, 0)
    }

    // MARK: What Spark returned

    func testAWithdrawalSparkReturnsAsFailedEndsAsARefusal() throws {
        let sent = payment(id: "sent", timestamp: 1001)
        XCTAssertEqual(try SparkManager.sentWithdrawalId(sent), "tx-sent")

        var failed = sent
        failed.status = .failed
        XCTAssertThrowsError(try SparkManager.sentWithdrawalId(failed), "A failed withdrawal paid nothing, so it never shows success") {
            XCTAssertTrue($0 is SparkWithdrawalNotSent)
            XCTAssertNotNil(PaykitLivePaymentRails.sparkRefusal($0), "The payment ends as not sent")
        }
    }

    func testAPendingWithdrawalSendIsHeldUntilItsJournalSettles() {
        var pending = payment(id: "sent", timestamp: 1001)
        pending.status = .pending

        XCTAssertThrowsError(try SparkManager.sentWithdrawalId(pending), "A pending withdrawal can still fail, so it never shows success") {
            XCTAssertFalse($0 is SparkWithdrawalNotSent)
            XCTAssertNil(PaykitLivePaymentRails.sparkRefusal($0), "It may still pay, so its payment stays open")
        }
    }

    func testAPendingWithdrawalStaysOpenUntilSparkAcceptsItsPayout() {
        XCTAssertEqual(
            SparkManager.settlement(of: .pending),
            .wait,
            "Spark keeps a withdrawal pending until the provider accepts its payout, and it can still fail"
        )
        XCTAssertEqual(SparkManager.settlement(of: .completed), .record)
        XCTAssertEqual(SparkManager.settlement(of: .failed), .closeUnsent)
    }

    // MARK: The journal

    func testAWithdrawalsJournalIsWrittenBeforeItsLastCheck() async {
        struct Refused: Error {}
        var steps: [String] = []

        try? await SparkManager.startJournaledWithdrawal(
            writeJournal: { steps.append("journal") },
            beforeSend: { steps.append("checked") },
            closeUnsent: { steps.append("closed") }
        )
        XCTAssertEqual(steps, ["journal", "checked"], "A kill after the check leaves a journal that says a withdrawal began")

        steps = []
        do {
            try await SparkManager.startJournaledWithdrawal(
                writeJournal: { steps.append("journal") },
                beforeSend: { steps.append("checked"); throw Refused() },
                closeUnsent: { steps.append("closed") }
            )
            XCTFail("A refusal before the send must reach the caller")
        } catch {
            XCTAssertTrue(error is SparkWithdrawalNotSent)
        }
        XCTAssertEqual(steps, ["journal", "checked", "closed"], "A refusal closes the journal")
    }

    func testASecondContactWithdrawalIsRefusedWhileTheFirstPrepares() throws {
        let spark = SparkManager.shared
        try spark.claimContactWithdrawal()
        defer { spark.releaseContactWithdrawalClaim() }

        XCTAssertThrowsError(try spark.claimContactWithdrawal(), "A second send must never overwrite the first one's journal")
        spark.releaseContactWithdrawalClaim()
        XCTAssertNoThrow(try spark.claimContactWithdrawal())
    }

    func testJournalStaysOpenUntilEveryLocalRecordIsSaved() async {
        let saved = await SparkManager.recordWithdrawalLocally(saveActivity: { true }, saveTags: { true })
        XCTAssertTrue(saved)

        var tagsTried = false
        let activityFailed = await SparkManager.recordWithdrawalLocally(
            saveActivity: { false },
            saveTags: { tagsTried = true; return true }
        )
        XCTAssertFalse(activityFailed, "A failed activity write keeps the journal for a retry")
        XCTAssertFalse(tagsTried, "Tags wait for the activity they belong to")

        let tagsFailed = await SparkManager.recordWithdrawalLocally(saveActivity: { true }, saveTags: { false })
        XCTAssertFalse(tagsFailed)
    }

    func testAClosedJournalTellsThePendingScreenAndThePaymentHowItsWithdrawalEnded() throws {
        let pending = withdrawal(key: "key")
        SparkManager.pendingContactWithdrawal = pending
        let sends = PaykitRailOnchainSends.shared
        try sends.save("attempt-1", PaykitRailOnchainSend(route: .spark, address: address, sats: 20000, startedAt: 1000, withdrawalKey: "key"))
        var resolutions: [SparkContactWithdrawalResolution] = []
        let subscription = SparkManager.contactWithdrawalResolutionPublisher.sink { resolutions.append($0) }
        defer { subscription.cancel() }

        SparkManager.closeUnsentWithdrawal(pending)

        XCTAssertNil(SparkManager.pendingContactWithdrawal)
        let unsent = try XCTUnwrap(resolutions.first)
        XCTAssertEqual(resolutions.count, 1)
        XCTAssertEqual(unsent.attempt, pending.attempt)
        XCTAssertNil(unsent.txId)
        XCTAssertEqual(SparkManager.lastContactWithdrawalResolution, unsent, "A screen that opens later still learns it")
        XCTAssertEqual(sends.send("attempt-1")?.notSent, true, "Its payment then reads as never sent")
        guard case .failure = SendPendingScreen.sparkWithdrawalRoute(for: unsent, attempt: pending.attempt) else {
            return XCTFail("A withdrawal that never went out can be tried again")
        }
        XCTAssertEqual(
            SendPendingScreen.sparkWithdrawalRoute(
                for: SparkContactWithdrawalResolution(attempt: pending.attempt, txId: "txid"),
                attempt: pending.attempt
            ),
            .success(paymentId: "txid")
        )
        let other = SparkWithdrawalAttempt(address: address, amountSats: 30000)
        XCTAssertNil(SendPendingScreen.sparkWithdrawalRoute(for: unsent, attempt: other), "Another withdrawal's close leaves the screen")
    }

    /// The app can stop between the two writes, and a payment whose journal went first would stay pending for good.
    func testAPaymentKnowsHowItsWithdrawalEndedBeforeTheJournalGoes() throws {
        let pending = withdrawal(key: "key")
        let sends = PaykitRailOnchainSends.shared
        for txId in [nil, "txid"] {
            try sends.save("attempt-1", PaykitRailOnchainSend(route: .spark, address: address, sats: 20000, startedAt: 1000, withdrawalKey: "key"))
            SparkManager.pendingContactWithdrawal = pending
            var kept: [PaykitRailOnchainSend?] = []
            let watch = JournalWatch { kept.append(sends.send("attempt-1")) }

            SparkManager.closeJournal(pending, txId: txId)
            watch.stop()

            XCTAssertNil(SparkManager.pendingContactWithdrawal)
            XCTAssertEqual(kept.count, 1)
            XCTAssertEqual(kept.first??.txid, txId)
            XCTAssertEqual(kept.first??.notSent, txId == nil ? true : nil)

            // Stopped there, the app finds the journal at its next launch and closes it again.
            SparkManager.pendingContactWithdrawal = pending
            SparkManager.closeJournal(pending, txId: txId)
            XCTAssertNil(SparkManager.pendingContactWithdrawal)
            XCTAssertEqual(sends.send("attempt-1"), kept.first)
        }
    }

    /// Tells each change of the withdrawal journal in the app's defaults, right as it is made.
    private final class JournalWatch: NSObject {
        private static let key = "sparkPendingContactWithdrawal"
        private let onChange: () -> Void

        init(_ onChange: @escaping () -> Void) {
            self.onChange = onChange
            super.init()
            UserDefaults.standard.addObserver(self, forKeyPath: Self.key, options: [], context: nil)
        }

        func stop() {
            UserDefaults.standard.removeObserver(self, forKeyPath: Self.key)
        }

        override func observeValue(forKeyPath _: String?, of _: Any?, change _: [NSKeyValueChangeKey: Any]?, context _: UnsafeMutableRawPointer?) {
            onChange()
        }
    }

    func testAStaleRecoveryNeverClearsANewerWithdrawalsJournal() {
        let older = withdrawal(key: "older")
        let newer = SparkContactWithdrawal(address: address, amountSats: 30000, contact: "contact", startedAt: 2000, idempotencyKey: "newer")
        // A recovery captured the older withdrawal; another one closed it and the newer withdrawal wrote its journal.
        SparkManager.pendingContactWithdrawal = newer

        SparkManager.closeUnsentWithdrawal(older)

        XCTAssertEqual(SparkManager.pendingContactWithdrawal, newer, "Losing the newer journal could pay it twice")
    }

    func testAStaleCloseNeverTellsTheNewerWithdrawalsScreenItEnded() {
        // The same address and amount tried again, so both share one attempt.
        let older = withdrawal(key: "older")
        let newer = SparkContactWithdrawal(address: address, amountSats: 20000, contact: "contact", startedAt: 2000, idempotencyKey: "newer")
        XCTAssertEqual(older.attempt, newer.attempt)
        SparkManager.pendingContactWithdrawal = newer
        var resolutions: [SparkContactWithdrawalResolution] = []
        let subscription = SparkManager.contactWithdrawalResolutionPublisher.sink { resolutions.append($0) }
        defer { subscription.cancel() }

        SparkManager.closeUnsentWithdrawal(older)

        XCTAssertEqual(SparkManager.pendingContactWithdrawal, newer)
        XCTAssertEqual(resolutions, [], "An unsent resolution for the newer send's attempt would offer Try Again while it is in flight")
    }

    // MARK: How it shows

    func testAPendingSparkSendNeverAdoptsTheNodesOnchainAttempt() {
        let attempt = SparkWithdrawalAttempt(address: address, amountSats: 20000)

        XCTAssertFalse(
            SendPendingScreen.readsNodeOnchainAttempts(sparkWithdrawal: attempt),
            "A Spark withdrawal never creates a node on-chain attempt, so an unrelated one must not show as this send"
        )
        XCTAssertTrue(SendPendingScreen.readsNodeOnchainAttempts(sparkWithdrawal: nil))
    }

    func testSparkLegDebitsTheL1BroadcastFeeToo() {
        let fee = SendOnchainSpeedFeeQuote(userFeeSat: 750, l1BroadcastFeeSat: 1440)

        XCTAssertEqual(SparkManager.withdrawalDebitSats(amountSats: 2000, fee: fee), 4190, "Confirm and the fee check use 2,190, not 750")
        XCTAssertThrowsError(try SparkManager.checkWithdrawalFee(2190, shownFeeSats: 750))
    }

    // MARK: Which addresses withdrawals paid

    func testAWithdrawalFromBeforeARestoreStaysKnownOnceSparkIsOut() async throws {
        var failed = payment(id: "failed", to: "bcrt1qfailed", timestamp: 1)
        failed.status = .failed
        try await readList([payment(id: "sent", timestamp: 1), failed])

        let isKnown = await SparkManager.shared.hasWithdrawn(to: address)
        XCTAssertEqual(isKnown, true)
        let isFailedKnown = await SparkManager.shared.hasWithdrawn(to: "bcrt1qfailed")
        XCTAssertNil(isFailedKnown, "A failed withdrawal paid nothing")
    }

    func testAPendingWithdrawalCountsUntilItFails() async throws {
        var pending = payment(id: "sent", timestamp: 1)
        pending.status = .pending
        try await readList([pending])
        var isKnown = await SparkManager.shared.hasWithdrawn(to: address)
        XCTAssertEqual(isKnown, true, "It may still pay")

        pending.status = .failed
        try await readList([pending])
        isKnown = await SparkManager.shared.hasWithdrawn(to: address)
        XCTAssertNil(isKnown)
    }

    func testEveryWithdrawalStaysKnownNotOnlyTheLatest() async throws {
        try await readList([payment(id: "oldest", timestamp: 1)])
        try await readList((1 ... 30).map { payment(id: "later-\($0)", to: "bcrt1qlater\($0)", timestamp: 2) })

        let isKnown = await SparkManager.shared.hasWithdrawn(to: address)
        XCTAssertEqual(isKnown, true)
    }

    func testAnOpenWithdrawalCountsWhileSparkIsOut() async {
        SparkManager.pendingContactWithdrawal = withdrawal(key: "key")

        let isKnown = await SparkManager.shared.hasWithdrawn(to: address)
        XCTAssertEqual(isKnown, true)
    }

    func testAListWhoseWithdrawalsCantBeKeptCountsAsNotRead() async {
        let sdk = SparkManager.shared.sdk
        defer { SparkManager.shared.sdk = sdk }
        SparkManager.shared.sdk = ListingSdk(payments: [payment(id: "sent", timestamp: 1)]) {
            await MainActor.run { SparkManager.shared.sdk = nil }
        }

        do {
            _ = try await SparkManager.shared.lightningPayments()
            XCTFail("A restored wallet would stop waiting for the list")
        } catch {}
    }

    /// Lets the wallet read `payments` as Spark's list, as it does after each sync, and disconnects Spark again.
    private func readList(_ payments: [Payment]) async throws {
        let sdk = SparkManager.shared.sdk
        defer { SparkManager.shared.sdk = sdk }
        SparkManager.shared.sdk = ListingSdk(payments: payments)
        _ = try await SparkManager.shared.lightningPayments()
    }

    /// A Spark SDK that only lists payments.
    private final class ListingSdk: BreezSdk, @unchecked Sendable {
        private let payments: [Payment]
        private let whileListing: @Sendable () async -> Void

        init(payments: [Payment], whileListing: @escaping @Sendable () async -> Void = {}) {
            self.payments = payments
            self.whileListing = whileListing
            super.init(noPointer: NoPointer())
        }

        @available(*, unavailable)
        required init(unsafeFromRawPointer _: UnsafeMutableRawPointer) {
            fatalError("init(unsafeFromRawPointer:) has not been implemented")
        }

        override func listPayments(request _: ListPaymentsRequest) async throws -> ListPaymentsResponse {
            await whileListing()
            return ListPaymentsResponse(payments: payments)
        }
    }

    func testContactWithdrawalStaysASendNotATransfer() {
        let transfers = SparkManager.savingsTransferTxIds(
            unclaimed: [], payments: [payment(id: "contact", timestamp: 1), savingsPayment], contactWithdrawals: ["tx-contact"]
        )

        XCTAssertEqual(transfers, ["tx-savings"])
    }

    func testSparkScreenWithdrawalsLeaveOutContactPayments() {
        SparkManager.contactWithdrawalTxIds = ["tx-contact"]

        XCTAssertEqual(
            SparkManager.withdrawals([payment(id: "contact", timestamp: 1), savingsPayment]).map(\.txid),
            ["tx-savings"],
            "A contact payment is not a transfer to savings"
        )
    }

    func testSparkScreenWithdrawalsLeaveOutAPendingContactPayment() {
        var toContact = payment(id: "contact", timestamp: 1)
        toContact.status = .pending
        var journal = SparkContactWithdrawal(address: address, amountSats: 20000, contact: "contact", startedAt: 1)
        SparkManager.pendingContactWithdrawal = journal

        XCTAssertEqual(
            SparkManager.withdrawals([toContact, savingsPayment]).map(\.txid),
            ["tx-savings"],
            "Before Spark returns it, the open journal's address and amount tell the contact payment apart"
        )
        journal.paymentId = "contact"
        SparkManager.pendingContactWithdrawal = journal
        XCTAssertEqual(
            SparkManager.withdrawals([toContact, savingsPayment]).map(\.txid),
            ["tx-savings"],
            "A contact payment Spark keeps pending is not a transfer to savings"
        )
    }

    // MARK: Helpers

    private func withdrawal(key: String? = nil) -> SparkContactWithdrawal {
        SparkContactWithdrawal(address: address, amountSats: 20000, contact: "contact", startedAt: 1000, idempotencyKey: key)
    }

    private var savingsPayment: Payment {
        payment(id: "savings", to: "bcrt1qsavings", amountSats: 5000, timestamp: 1)
    }

    private func payment(id: String, to destination: String? = nil, amountSats: UInt64 = 20000, timestamp: UInt64) -> Payment {
        Payment(
            id: id,
            paymentType: .send,
            status: .completed,
            amount: U128(amountSats),
            fees: 300,
            timestamp: timestamp,
            method: .withdraw,
            details: .withdraw(txId: "tx-\(id)", vout: 0, destinationAddress: destination ?? address),
            conversionDetails: nil
        )
    }
}
