@testable import Bitkit
import BitkitCore
import Combine
import Foundation
import os
import Paykit
import UserNotifications
import XCTest

final class PaykitPaymentOutcomesTests: XCTestCase {
    private enum Event: Equatable {
        case apply(PaymentOutcome)
        case acknowledge(PaymentOutcome)
    }

    private struct ApplyFailed: Error {}

    private final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var recorded: [Event] = []
        private var failing = false
        private var errors: [PaymentOutcome: Error] = [:]

        var events: [Event] {
            lock.withLock { recorded }
        }

        func failApplies(_ fail: Bool) {
            lock.withLock { failing = fail }
        }

        /// Has only `outcome` fail, with `error`.
        func fail(_ outcome: PaymentOutcome, with error: Error) {
            lock.withLock { errors[outcome] = error }
        }

        func apply(_ outcome: PaymentOutcome) throws {
            try lock.withLock {
                if let error = errors[outcome] {
                    throw error
                }
                if failing {
                    throw ApplyFailed()
                }
                recorded.append(.apply(outcome))
            }
        }

        func acknowledge(_ outcome: PaymentOutcome) {
            lock.withLock { recorded.append(.acknowledge(outcome)) }
        }
    }

    private let paid = PaymentOutcome.paid(attemptId: "a1", proofMessageId: nil)
    private let failed = PaymentOutcome.failed(attemptId: "a1", reason: "no route")
    private let pending = PaymentOutcome.pending(attemptId: "a1")

    private func outcomes(_ ledger: PaykitMemoryLedger, _ recorder: Recorder) -> PaykitPaymentOutcomes {
        PaykitPaymentOutcomes(
            ledger: ledger,
            apply: { try recorder.apply($0) },
            acknowledge: { recorder.acknowledge($0) }
        )
    }

    func testAPayeeIsRememberedUntilItsActivityTakesIt() async throws {
        let suite = "PaykitLinkContactTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let contacts = Bitkit.SentPaymentContacts(defaults: defaults)
        let payee = "pubky" + String(repeating: "p", count: 52)
        var rememberedWhileSetting: String?

        try await PaykitAppOutcomeEffects.linkWalletActivity(
            publicKey: payee, id: "hash-1", contacts: contacts,
            setContact: { _, id in rememberedWhileSetting = contacts.contact(forPayment: id) }
        )
        XCTAssertEqual(rememberedWhileSetting, payee, "Remembered before the contact is set, for a row written meanwhile")
        XCTAssertNil(contacts.contact(forPayment: "hash-1"), "Forgotten once set")

        do {
            try await PaykitAppOutcomeEffects.linkWalletActivity(
                publicKey: payee, id: "hash-2", contacts: contacts,
                setContact: { _, _ in throw URLError(.cannotFindHost) }
            )
            XCTFail("A failed link reports its error")
        } catch is URLError {}
        XCTAssertEqual(contacts.contact(forPayment: "hash-2"), payee, "Kept when setting fails, for the row written later")
    }

    func testAnOutcomeIsActedOnThenAcknowledged() async throws {
        let ledger = PaykitMemoryLedger()
        let recorder = Recorder()

        try await outcomes(ledger, recorder).handle([paid])

        XCTAssertEqual(recorder.events, [.apply(paid), .acknowledge(paid)])
        XCTAssertEqual(ledger.saved, ["a1": .paid])
    }

    func testAWeakerOrEqualRepeatIsOnlyAcknowledged() async throws {
        let ledger = PaykitMemoryLedger(["a1": .paid])
        let recorder = Recorder()
        let repeats = [failed, pending, paid, PaymentOutcome.paidUnreported(attemptId: "a1")]

        try await outcomes(ledger, recorder).handle(repeats)

        XCTAssertEqual(recorder.events, repeats.map { .acknowledge($0) })
        XCTAssertEqual(ledger.saved, ["a1": .paid])
    }

    func testPaidAfterFailedIsActedOnAndAcknowledgedAgain() async throws {
        let ledger = PaykitMemoryLedger()
        let recorder = Recorder()

        try await outcomes(ledger, recorder).handle([pending])
        try await outcomes(ledger, recorder).handle([pending, failed])
        try await outcomes(ledger, recorder).handle([paid])

        XCTAssertEqual(recorder.events, [
            .apply(pending), .acknowledge(pending),
            .acknowledge(pending), .apply(failed), .acknowledge(failed),
            .apply(paid), .acknowledge(paid),
        ])
        XCTAssertEqual(ledger.saved, ["a1": .paid])
    }

    /// Its method can know that it paid long before Paykit has written that down.
    func testAPaymentToldAsFailedIsPaidAsSoonAsItsMethodSaysSo() async throws {
        let unwritten = PaymentOutcome.paidOutcomeUnwritten(attemptId: "a1")
        let ledger = PaykitMemoryLedger()
        let recorder = Recorder()

        try await outcomes(ledger, recorder).handle([failed, unwritten, failed, paid])

        XCTAssertEqual(recorder.events, [
            .apply(failed), .acknowledge(failed), .apply(unwritten), .acknowledge(unwritten), .acknowledge(failed), .acknowledge(paid),
        ])
        XCTAssertEqual(ledger.saved, ["a1": .paid])
    }

    func testRestoredDuplicatesAreActedOnOnce() async throws {
        let ledger = PaykitMemoryLedger()
        let recorder = Recorder()
        let other = PaymentOutcome.paid(attemptId: "a2", proofMessageId: "m2")

        try await outcomes(ledger, recorder).handle([paid, paid, other])
        try await outcomes(ledger, recorder).handle([paid, other])

        XCTAssertEqual(recorder.events, [
            .apply(paid), .acknowledge(paid), .acknowledge(paid), .apply(other), .acknowledge(other),
            .acknowledge(paid), .acknowledge(other),
        ])
        XCTAssertEqual(ledger.saved, ["a1": .paid, "a2": .paid])
    }

    func testAnOutcomeWhoseEffectFailsIsNeitherAcknowledgedNorRemembered() async throws {
        let ledger = PaykitMemoryLedger()
        let recorder = Recorder()
        recorder.failApplies(true)

        do {
            try await outcomes(ledger, recorder).handle([paid])
            XCTFail("A failed effect must be told")
        } catch is ApplyFailed {}
        XCTAssertEqual(recorder.events, [])
        XCTAssertEqual(ledger.saved, [:])

        recorder.failApplies(false)
        try await outcomes(ledger, recorder).handle([paid])
        XCTAssertEqual(recorder.events, [.apply(paid), .acknowledge(paid)])
    }

    func testAnOutcomeThatCantBeHandledKeepsNoOtherBack() async throws {
        let ledger = PaykitMemoryLedger()
        let recorder = Recorder()
        let second = PaymentOutcome.failed(attemptId: "a2", reason: "expired")
        let third = PaymentOutcome.paid(attemptId: "a3", proofMessageId: nil)
        recorder.fail(pending, with: ApplyFailed())
        recorder.fail(third, with: URLError(.cannotWriteToFile))

        do {
            try await outcomes(ledger, recorder).handle([pending, second, third])
            XCTFail("A failed effect must be told")
        } catch is ApplyFailed {}

        XCTAssertEqual(recorder.events, [.apply(second), .acknowledge(second)])
        XCTAssertEqual(ledger.saved, ["a2": .failed], "Paykit names the others again")
    }

    func testAnOutcomeWhoseRankCantBeKeptStaysWithoutOneAsTheNextIsKept() async throws {
        let recorder = Recorder()
        let ledger = FullOnceLedger()
        let other = PaymentOutcome.failed(attemptId: "a2", reason: "expired")
        let handler = PaykitPaymentOutcomes(
            ledger: ledger, apply: { try recorder.apply($0) }, acknowledge: { recorder.acknowledge($0) }
        )

        do {
            try await handler.handle([paid, other])
            XCTFail("A rank that isn't kept must be told")
        } catch is URLError {}

        XCTAssertEqual(ledger.kept.saved, ["a2": .failed])
        XCTAssertEqual(recorder.events, [.apply(paid), .apply(other), .acknowledge(other)])
    }

    func testACancelledPassHandlesNothingMore() async throws {
        let ledger = PaykitMemoryLedger()
        let recorder = Recorder()
        recorder.fail(pending, with: CancellationError())

        do {
            try await outcomes(ledger, recorder).handle([pending, .paid(attemptId: "a2", proofMessageId: nil)])
            XCTFail("A cancelled pass must end")
        } catch is CancellationError {}

        XCTAssertEqual(recorder.events, [])
        XCTAssertEqual(ledger.saved, [:])
    }

    /// Its first save fails, as with a full disk.
    private final class FullOnceLedger: PaykitOutcomeLedgerStoring, @unchecked Sendable {
        let kept = PaykitMemoryLedger()
        private let isFull = OSAllocatedUnfairLock(initialState: true)

        func load() throws -> [String: PaykitOutcomeRank] {
            try kept.load()
        }

        func save(_ ranks: [String: PaykitOutcomeRank]) throws {
            let fails = isFull.withLock { isFull in
                defer { isFull = false }
                return isFull
            }
            guard !fails else { throw URLError(.cannotWriteToFile) }
            try kept.save(ranks)
        }
    }

    func testRanksOrderOpenNeedsCheckFailedPaid() {
        let cases: [(PaymentOutcome, PaykitOutcomeRank)] = [
            (paid, .paid),
            (.paidUnreported(attemptId: "a1"), .paid),
            (.paidOutcomeUnwritten(attemptId: "a1"), .paid),
            (.recordHeld(attemptId: "a1"), .paid),
            (.recordDivergent(attemptId: "a1", record: Data([1])), .needsCheck),
            (failed, .failed),
            (pending, .open),
            (.uncertain(attemptId: "a1"), .needsCheck),
            (.resolved(attemptId: "a1"), .open),
            (.other(attemptId: "a1"), .open),
        ]
        for (outcome, rank) in cases {
            XCTAssertEqual(PaykitOutcomeRank(outcome), rank)
            XCTAssertEqual(PaykitOutcomeRank.attemptId(outcome), "a1")
        }
        XCTAssertLessThan(PaykitOutcomeRank.open, .needsCheck)
        XCTAssertLessThan(PaykitOutcomeRank.needsCheck, .failed)
        XCTAssertLessThan(PaykitOutcomeRank.failed, .paid)
    }

    func testLedgerFileRoundTrips() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = PaykitOutcomeLedgerFile(url: directory.appendingPathComponent("outcomes.json"))

        XCTAssertEqual(try file.load(), [:])
        try file.save(["a1": .paid, "a2": .failed])
        XCTAssertEqual(try file.load(), ["a1": .paid, "a2": .failed])
    }

    func testAPaymentThatMayHavePaidStaysACheckUntilAConclusiveOutcome() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let checks = PaykitPaymentChecks(url: directory.appendingPathComponent("payment-checks.json"))
        let notices = NoticeRecorder()
        let effects = PaykitAppOutcomeEffects(checks: checks, linkContact: { _, _ in }, notify: { notices.record($0) })
        var attempt = PaykitMethodAttempt(
            attemptId: "a1", endpoint: PaykitBitcoin.lightningBolt11, payload: "lnbcrt1", amountValue: "0.00001", rail: .lightning, createdAtMs: 1
        )
        attempt.paymentHash = "abcd"

        try await effects.apply(.uncertain(attemptId: "a1"), payment: nil, attempt: attempt, isShown: false)
        XCTAssertEqual(checks.check(activityId: "ABCD")?.attemptId, "a1")

        try await effects.apply(.recordDivergent(attemptId: "a1", record: Data([1])), payment: nil, attempt: attempt, isShown: false)
        XCTAssertEqual(checks.check(activityId: "ABCD")?.attemptId, "a1", "Its record isn't confirmed yet")

        try await effects.apply(.paidOutcomeUnwritten(attemptId: "a1"), payment: nil, attempt: attempt, isShown: false)
        XCTAssertTrue(checks.all().isEmpty)
        XCTAssertEqual(notices.notices, [.needsCheck, .needsCheck, .contactPaid])
    }

    /// The journal can fail to give the attempt, and Paykit's record comes only later.
    func testAPaymentThatWentThroughNamesARequestOnlyWhenThereWasOne() {
        let cases: [(paysFor: String?, requestHash: Data?, notice: PaykitAppOutcomeEffects.Notice)] = [
            (nil, nil, .contactPaid), ("request", Data([1]), .paid),
        ]
        for (paysFor, requestHash, notice) in cases {
            var attempt = PaykitMethodAttempt(
                attemptId: "a1", endpoint: PaykitBitcoin.lightningBolt11, payload: "lnbcrt1", amountValue: "0.00001", rail: .lightning,
                createdAtMs: 1
            )
            attempt.paysFor = paysFor
            let payment = PaymentEntry(
                attemptId: "a1", attempt: PaykitFakeDoubtfulAttempt("a1"), obligation: Data([1]), payee: PaykitTestIdentity.payee,
                requestHash: requestHash, period: nil, allowance: nil, amount: PaykitBitcoin.amount(sats: 1000),
                endpoint: PaykitBitcoin.lightningBolt11, stage: .finished, commitPending: false, restored: false, paidByMethod: false,
                proofJson: nil, recordHeld: false, paid: nil, rate: nil, receipt: nil
            )

            XCTAssertEqual(PaykitAppOutcomeEffects.notice(for: paid, payment: payment, attempt: attempt), notice)
            XCTAssertEqual(PaykitAppOutcomeEffects.notice(for: paid, payment: payment, attempt: nil), notice)
            XCTAssertEqual(PaykitAppOutcomeEffects.notice(for: paid, attempt: attempt), notice)
        }
    }

    @MainActor
    func testTheMessageOfAContactsPaymentThatWentThroughIsntTitledAsARequest() async {
        await hideToasts()
        PaykitAppOutcomeEffects.show(.paid)
        PaykitAppOutcomeEffects.show(.contactPaid)

        let titles = await hideToasts().map(\.title)

        XCTAssertEqual(titles, [t("wallet__payment_request"), t("wallet__toast_payment_success_title")])
    }

    func testAnOpenLightningPaymentGoesIntoTheActivityAsPendingWithItsAmountAndContact() async throws {
        let checks = PaykitPaymentChecks(url: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let added = OSAllocatedUnfairLock(initialState: [LightningActivity]())
        var effects = PaykitAppOutcomeEffects(checks: checks, linkContact: { _, _ in }, notify: { _ in true })
        effects.addMissing = { activity in added.withLock { $0.append(activity) } }
        var attempt = PaykitMethodAttempt(
            attemptId: "a1", endpoint: PaykitBitcoin.lightningLnurl, payload: "lnurl1", amountValue: "0.000010001", rail: .lightning,
            createdAtMs: 5999
        )
        attempt.payee = PaykitTestIdentity.payee
        try await effects.showOpen(attempt)
        XCTAssertEqual(added.withLock { $0 }, [], "No invoice is known yet")
        attempt.bolt11 = "lnbcrt1"
        attempt.paymentHash = "abcd"

        try await effects.showOpen(attempt)

        let expected = try LightningActivity(
            walletId: WalletScope.default, id: "abcd", txType: .sent, status: .pending, value: 1001, fee: 0, invoice: "lnbcrt1", message: "",
            timestamp: 5, preimage: nil, contact: PaykitWalletContacts.publicKey(PaykitTestIdentity.payee), createdAt: 5, updatedAt: 5,
            seenAt: nil
        )
        XCTAssertEqual(added.withLock { $0 }, [expected])
    }

    /// Paykit can still doubt a payment that the app saw settle.
    @MainActor
    func testAPaymentTheAppKnowsAsPaidKeepsItsCheckWithoutTheNotice() async throws {
        let context = ContactPaymentContext(publicKey: "contact", destinations: [])
        for isPaid in [true, false, nil] as [Bool?] {
            let end = isPaid.map { SendSheetPendingResolution(paymentHash: "abcd", success: $0) }
            let checks = PaykitPaymentChecks(url: FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).json"))
            let (app, notices) = (AppViewModel(), NoticeRecorder())
            app.contactPaymentContext = context
            let effects = PaykitAppOutcomeEffects(checks: checks, linkContact: { _, _ in }, notify: { notices.record($0) })
            await app.followPendingPayment("abcd", attemptId: "a1", context: context) { end }

            try await effects.apply(.uncertain(attemptId: "a1"), payment: nil, attempt: nil, isShown: false)

            XCTAssertEqual(notices.notices, isPaid == true ? [] : [.needsCheck], "\(String(describing: isPaid))")
            XCTAssertEqual(checks.all().map(\.attemptId), ["a1"])
            XCTAssertEqual(app.consumeSendSheetPendingResolution(paymentHash: "abcd"), end, "The pending screen still finds what it had")
        }

        let checks = PaykitPaymentChecks(url: FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).json"))
        let (app, notices) = (AppViewModel(), NoticeRecorder())
        app.contactPaymentContext = context
        let effects = PaykitAppOutcomeEffects(checks: checks, linkContact: { _, _ in }, notify: { notices.record($0) })
        app.followPayment(attemptId: "a1", context: context)
        try await effects.apply(paid, payment: nil, attempt: nil, isShown: false)
        try await effects.apply(.uncertain(attemptId: "a1"), payment: nil, attempt: nil, isShown: false)
        XCTAssertEqual(notices.notices, [], "Its screen still has to show that it was paid")
    }

    func testAFailedPaymentEndsItsCheck() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let checks = PaykitPaymentChecks(url: directory.appendingPathComponent("payment-checks.json"))
        let effects = PaykitAppOutcomeEffects(checks: checks, linkContact: { _, _ in }, notify: { _ in true })

        try await effects.apply(.uncertain(attemptId: "a1"), payment: nil, attempt: nil, isShown: false)
        try await effects.apply(failed, payment: nil, attempt: nil, isShown: false)

        XCTAssertTrue(checks.all().isEmpty)
    }

    func testAFailedPaymentSaysWhyWhereTheUserCanTell() async throws {
        let checks = PaykitPaymentChecks(url: FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).json"))
        let notices = NoticeRecorder()
        let effects = PaykitAppOutcomeEffects(checks: checks, linkContact: { _, _ in }, notify: { notices.record($0) })
        var attempt = PaykitMethodAttempt(
            attemptId: "a1", endpoint: PaykitBitcoin.lightningBolt11, payload: "lnbcrt1", amountValue: "0.00001", rail: .lightning, createdAtMs: 1
        )

        attempt.paysFor = "request"
        attempt.failureReason = PaykitPaymentRefusal.invoiceAlreadyPaid.rawValue
        try await effects.apply(failed, payment: nil, attempt: attempt, isShown: false)
        attempt.failureReason = "no route"
        try await effects.apply(failed, payment: nil, attempt: attempt, isShown: false)
        attempt.failureReason = PaykitPaymentRefusal.invoiceExpired.rawValue
        try await effects.apply(failed, payment: nil, attempt: attempt, isShown: false)

        attempt.paysFor = nil
        try await effects.apply(failed, payment: nil, attempt: attempt, isShown: false)

        XCTAssertEqual(notices.notices, [.refused(.invoiceAlreadyPaid), .failed, .refused(.invoiceExpired), .contactPaymentFailed])
        XCTAssertEqual(PaykitPaymentRefusal.invoiceAlreadyPaid.messageKey, "wallet__send_quickpay__already_paid")
    }

    func testAnAutomaticPaymentIsToldWithItsAmountAndAFailedOneNotAtAll() async throws {
        let checks = PaykitPaymentChecks(url: FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).json"))
        let notices = NoticeRecorder()
        let effects = PaykitAppOutcomeEffects(checks: checks, linkContact: { _, _ in }, notify: { notices.record($0) })
        let raw = try BitkitCore.pubkyPublicKeyFromSecret(secretKeyHex: String(repeating: "05", count: 32))
        let payee = try BitkitCore.normalizePubkyPublicKey(value: raw)
        var payment = try PaymentEntry(
            attemptId: "a1", attempt: PaykitFakeDoubtfulAttempt("a1"), obligation: Data([1]),
            payee: BitkitCore.pubkyPublicKeyToBytes(value: payee), requestHash: Data([1]), period: nil,
            allowance: nil, amount: PaykitBitcoin.amount(sats: 1500), endpoint: PaykitBitcoin.lightningBolt11, stage: .finished,
            commitPending: false, restored: false, paidByMethod: true, proofJson: nil, recordHeld: false, paid: nil, rate: nil, receipt: nil
        )
        var attempt = PaykitMethodAttempt(
            attemptId: "a1", endpoint: PaykitBitcoin.lightningBolt11, payload: "lnbcrt1", amountValue: "0.000015", rail: .lightning, createdAtMs: 1
        )
        attempt.allowance = "01"

        try await effects.apply(failed, payment: payment, attempt: attempt, isShown: false)
        payment.allowance = Data([1])
        // It ended before it got to the journal.
        try await effects.apply(failed, payment: payment, attempt: nil, isShown: false)
        XCTAssertEqual(notices.notices, [], "The request opens for the user instead")

        // Also while the journal can't be read.
        for attempt in [attempt, nil] {
            let notices = NoticeRecorder()
            let effects = PaykitAppOutcomeEffects(checks: checks, linkContact: { _, _ in }, notify: { notices.record($0) })
            try await effects.apply(paid, payment: payment, attempt: attempt, isShown: false)
            XCTAssertEqual(notices.notices, [.paidAutomatically(counterparty: payee, sats: 1500)], "Read: \(attempt != nil)")
        }
    }

    func testAnAutomaticPaymentIsToldOnceAlsoWhileThatCantBeSaved() async throws {
        let (payment, attempt, notice) = try automaticPayment()
        let store = PaykitMemoryJournalStore([attempt])
        let notices = NoticeRecorder()
        let effects = effects(on: store) { notices.record($0) }
        store.breakSaves()

        effects.tellPaid(attempt, to: payment.payee, removals: ToastWindowManager.paymentToastRemovals)
        await eventually("it is told") { !notices.notices.isEmpty }
        try await effects.apply(paid, payment: payment, attempt: attempt, isShown: false)
        XCTAssertEqual(notices.notices, [notice])
        XCTAssertNil(store.saved.first?.isToldPaid)
        store.repairStore()
        try await effects.apply(paid, payment: payment, attempt: attempt, isShown: false)

        XCTAssertEqual(notices.notices, [notice])
        XCTAssertEqual(store.saved.first?.isToldPaid, true, "It is saved with the outcome")
    }

    /// Saved before it is told, nobody would tell it.
    func testAnAutomaticPaymentIsToldAgainAfterTheAppClosedBeforeThatWasSaved() async throws {
        let (payment, attempt, notice) = try automaticPayment()
        let store = PaykitMemoryJournalStore([attempt])
        let notices = NoticeRecorder()
        let closed = OSAllocatedUnfairLock(initialState: [PaykitMethodAttempt]())
        let first = effects(on: store) { notice in
            closed.withLock { $0 = store.saved }
            return notices.record(notice)
        }

        first.tellPaid(attempt, to: payment.payee, removals: ToastWindowManager.paymentToastRemovals)
        await eventually("it is told") { !notices.notices.isEmpty }
        let reopened = PaykitMemoryJournalStore(closed.withLock { $0 })
        for start in 1 ... 2 {
            let left = try XCTUnwrap(reopened.saved.first)
            try await effects(on: reopened) { notices.record($0) }.apply(paid, payment: payment, attempt: left, isShown: false)
            XCTAssertEqual(notices.notices, [notice, notice], "Start \(start)")
        }
    }

    /// It could write the payments of a store that a wipe removed meanwhile.
    func testAWalletThatClosesWaitsUntilItIsSavedThatAPaymentWasTold() async throws {
        let (payment, attempt, _) = try automaticPayment()
        var effects = effects(on: PaykitMemoryJournalStore([attempt])) { _ in true }
        let (saving, release) = (expectation(description: "It is being saved"), DispatchSemaphore(value: 0))
        effects.noteToldPaid = { _ in
            saving.fulfill()
            // Bounded, so the test can't hang a run.
            if release.wait(timeout: .now() + 10) == .timedOut {
                XCTFail("The test never ended the save")
            }
        }
        // What else a close waits for has ended before the one under test begins.
        await PaykitWalletService.drain(toldPayments: PaykitToldPayments())
        effects.tellPaid(attempt, to: payment.payee, removals: ToastWindowManager.paymentToastRemovals)
        await fulfillment(of: [saving], timeout: 5)

        let hasClosed = OSAllocatedUnfairLock(initialState: false)
        let closing = Task { [toldPayments = effects.toldPayments] in
            await PaykitWalletService.drain(toldPayments: toldPayments)
            hasClosed.withLock { $0 = true }
        }
        try? await Task.sleep(for: .milliseconds(500))
        XCTAssertFalse(hasClosed.withLock { $0 }, "The close waits for the save")

        release.signal()
        await closing.value
    }

    /// A sign-out keeps the payment, whose outcome can come once the same identity is back. Its notice counts only once iOS took it or
    /// a toast showed it.
    @MainActor
    func testAnAutomaticPaymentIsToldByItsOutcomeWhenASignOutHeldItsNoticeBack() async throws {
        let (payment, attempt, _) = try automaticPayment()
        let wasEnabled = SettingsViewModel.shared.enableNotifications
        addTeardownBlock { @MainActor in SettingsViewModel.shared.enableNotifications = wasEnabled }
        SettingsViewModel.shared.enableNotifications = true
        let cases: [(name: String, leavesAt: NoticeWay.Step?, hasScreen: Bool, status: UNAuthorizationStatus)] = [
            ("before the main thread", .main, true, .authorized), ("on its way to the screen", .screen, true, .authorized),
            ("as iOS is asked", .status, true, .authorized), ("as iOS is asked, a toast", .status, true, .denied),
            ("as iOS takes it", .taken, true, .authorized), ("without a screen", nil, false, .authorized),
            ("a notification", nil, true, .authorized), ("a toast", nil, true, .denied),
        ]
        for (name, leavesAt, hasScreen, status) in cases {
            let store = PaykitMemoryJournalStore([attempt])
            let way = NoticeWay(leavesAt: leavesAt, hasScreen: hasScreen)
            let effects = effects(on: store) { notice in
                // Before the screen gets it, which takes the main queue's next turn.
                DispatchQueue.main.async { way.reach(.screen) }
                return await PaykitAppOutcomeEffects.live.notify(notice)
            }
            let screen = PaykitWalletAllowances.eventPublisher.sink { event in
                guard way.hasScreen, case let .paidAutomatically(_, _, delivery) = event else { return }
                PaykitAllowanceNotifier.post(
                    title: "Paid", body: "Alex", delivery: delivery,
                    authorization: {
                        way.reach(.status)
                        return status
                    },
                    add: { _ in
                        way.shown += 1
                        way.reach(.taken)
                    },
                    withdraw: { _ in way.shown -= 1 }
                ) { way.shown += 1 }
            }
            defer { screen.cancel() }
            let isDropped = leavesAt != nil || !hasScreen

            effects.tellPaid(attempt, to: payment.payee, removals: ToastWindowManager.paymentToastRemovals)
            // The notice needs the main thread, which this test holds.
            way.reach(.main)
            await effects.toldPayments.settled()
            XCTAssertEqual(store.saved.first?.isToldPaid, isDropped ? nil : true, name)
            XCTAssertEqual(way.shown, isDropped ? 0 : 1, name)

            if !hasScreen {
                var error: Error?
                do {
                    try await effects.apply(paid, payment: payment, attempt: store.saved.first, isShown: false)
                } catch let untold {
                    error = untold
                }
                XCTAssertNotNil(error, "Paykit's outcome isn't handled while nobody can be told")
            }
            way.hasScreen = true
            try await effects.apply(paid, payment: payment, attempt: store.saved.first, isShown: false)
            XCTAssertEqual(way.shown, 1, name)
            XCTAssertEqual(store.saved.first?.isToldPaid, true, name)
        }
    }

    /// iOS can take its time, and the wallet of the identity that leaves closes meanwhile.
    @MainActor
    func testAWalletThatClosesDoesNotWaitForIOSToTellAnAutomaticPayment() async throws {
        let (payment, attempt, _) = try automaticPayment()
        let wasEnabled = SettingsViewModel.shared.enableNotifications
        addTeardownBlock { @MainActor in SettingsViewModel.shared.enableNotifications = wasEnabled }
        SettingsViewModel.shared.enableNotifications = true
        enum Step { case status, add }
        for (name, held, isLate) in [
            ("as iOS is asked", .status, false), ("as iOS takes it", .add, false), ("told only as the wallet closes", .status, true),
        ] as [(String, Step, Bool)] {
            let store = PaykitMemoryJournalStore([attempt])
            let effects = effects(on: store) { await PaykitAppOutcomeEffects.live.notify($0) }
            let (answers, answer) = AsyncStream<Void>.makeStream()
            defer { answer.finish() }
            var (isAsked, shown) = (false, 0)
            var post: Task<Void, Never>?
            @MainActor func ask(_ step: Step) async {
                guard step == held else { return }
                isAsked = true
                for await _ in answers {}
            }
            let screen = PaykitWalletAllowances.eventPublisher.sink { event in
                guard case let .paidAutomatically(_, _, delivery) = event else { return }
                post = PaykitAllowanceNotifier.post(
                    title: "Paid", body: "Alex", delivery: delivery,
                    authorization: {
                        await ask(.status)
                        return .authorized
                    },
                    add: { _ in
                        await ask(.add)
                        shown += 1
                    },
                    withdraw: { _ in shown -= 1 }
                ) { shown += 1 }
            }
            defer { screen.cancel() }

            if isLate {
                PaykitWalletService.operations.leaving()
            }
            effects.tellPaid(attempt, to: payment.payee, removals: ToastWindowManager.paymentToastRemovals)
            await eventually("iOS is asked, \(name)") { isAsked }
            if !isLate {
                PaykitWalletService.operations.leaving()
            }
            let drained = expectation(description: "The wallet is closed, \(name)")
            Task {
                await PaykitWalletService.drain(toldPayments: effects.toldPayments)
                drained.fulfill()
            }
            await fulfillment(of: [drained], timeout: 5)
            XCTAssertNil(store.saved.first?.isToldPaid, name)
            answer.finish()
            await post?.value
            XCTAssertEqual(shown, 0, name)

            // The same identity is back.
            try await effects.apply(paid, payment: payment, attempt: store.saved.first, isShown: false)
            XCTAssertEqual(shown, 1, name)
            XCTAssertEqual(store.saved.first?.isToldPaid, true, name)
        }
    }

    /// As when the app went to the background just before.
    @MainActor
    func testASignOutEndsAPaymentOnItsWayAlsoBehindACloseThatWaitsForIt() async {
        let (told, operations) = (PaykitToldPayments(), PaykitWalletService.operations)
        let lifecycle = PaykitWalletLifecycle<String>(operations: .init(
            open: { _ in "wallet" }, close: { _ in }, leaveAsked: operations.leaveAsked, leaving: operations.leaving, feed: { _, _ in },
            removeStore: {}, drain: { await PaykitWalletService.drain(toldPayments: told) }
        ))
        await lifecycle.start()
        let delivery = OSAllocatedUnfairLock<PaykitNoticeDelivery?>(initialState: nil)
        let telling = told.once("a1") {
            await withCheckedContinuation { waiting in delivery.withLock { $0 = PaykitNoticeDelivery(waiting) } }
        }
        await eventually("it is on its way") { delivery.withLock { $0 } != nil }
        let pause = Task { await lifecycle.pause() }
        await eventually("the wallet closes for the background") { await lifecycle.wallet == nil }

        let signedOut = expectation(description: "Signed out")
        Task {
            await lifecycle.shutdown(identityLeaves: true)
            signedOut.fulfill()
        }
        await fulfillment(of: [signedOut], timeout: 5)

        delivery.withLock { $0 }?.end(isTold: true)
        let isTold = await telling.value
        XCTAssertFalse(isTold)
        await pause.value
    }

    /// With notifications off the app itself shows it, which nobody would read behind the PIN screen. Behind another message it is
    /// only queued.
    @MainActor
    func testAnAutomaticPaymentIsToldOnlyOnceTheAppCanShowItsMessage() async throws {
        let (payment, attempt, _) = try automaticPayment()
        addTeardownBlock { await self.hideToasts() }
        for (name, isLocked) in [("behind the PIN screen", true), ("behind another message", false)] {
            await hideToasts()
            if !isLocked {
                ToastWindowManager.shared.showToast(Bitkit.Toast(type: .warning, title: "Warning", autoHide: false, interruptible: false))
            }
            let store = PaykitMemoryJournalStore([attempt])
            let effects = effects(on: store) { await PaykitAppOutcomeEffects.live.notify($0) }
            var (isUnlocked, shown, reads) = (!isLocked, 0, 0)
            let message = PaykitAllowanceMessage { reads += 1 }
            let screen = PaykitWalletAllowances.eventPublisher.sink { event in
                guard case let .paidAutomatically(_, _, delivery) = event else { return }
                PaykitAllowanceNotifier.post(title: "Paid", body: "Alex", delivery: delivery, authorization: { .denied }) {
                    message.tell(if: isUnlocked, delivery: delivery) { shown += 1 }
                }
            }
            defer { screen.cancel() }

            effects.tellPaid(attempt, to: payment.payee, removals: ToastWindowManager.paymentToastRemovals)
            // As a wallet that closes meanwhile does.
            await effects.toldPayments.settled()
            XCTAssertNil(store.saved.first?.isToldPaid, name)
            do {
                try await effects.apply(paid, payment: payment, attempt: store.saved.first, isShown: false)
                XCTFail("Paykit's outcome stays open \(name)")
            } catch {}

            message.show(if: false)
            XCTAssertEqual(reads, 0, name)
            isUnlocked = true
            await hideToasts()
            for _ in 0 ..< 2 {
                message.show(if: isUnlocked)
            }
            XCTAssertEqual(reads, 1, "Paykit names it again at once, \(name)")
            XCTAssertEqual(shown, 0, "It would come twice, \(name)")
            try await effects.apply(paid, payment: payment, attempt: store.saved.first, isShown: false)
            XCTAssertEqual(shown, 1, name)
            XCTAssertEqual(store.saved.first?.isToldPaid, true, name)
        }
    }

    private func effects(
        on store: PaykitMemoryJournalStore, notify: @escaping @MainActor @Sendable (PaykitAppOutcomeEffects.Notice) async -> Bool
    ) -> PaykitAppOutcomeEffects {
        let journal = PaykitMethodJournal(store: store)
        return PaykitAppOutcomeEffects(
            checks: PaykitPaymentChecks(url: FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).json")),
            linkContact: { _, _ in }, notify: notify, isToldByApp: { _, _ in false }, noteToldPaid: { try journal.noteToldPaid($0) }
        )
    }

    /// One under an Allowance, with what is told once it is paid.
    private func automaticPayment() throws -> (PaymentEntry, PaykitMethodAttempt, PaykitAppOutcomeEffects.Notice) {
        let raw = try BitkitCore.pubkyPublicKeyFromSecret(secretKeyHex: String(repeating: "05", count: 32))
        let payee = try BitkitCore.normalizePubkyPublicKey(value: raw)
        let payment = try PaymentEntry(
            attemptId: "a1", attempt: PaykitFakeDoubtfulAttempt("a1"), obligation: Data([1]),
            payee: BitkitCore.pubkyPublicKeyToBytes(value: payee), requestHash: Data([1]), period: nil,
            allowance: Data([1]), amount: PaykitBitcoin.amount(sats: 1500), endpoint: PaykitBitcoin.lightningBolt11, stage: .finished,
            commitPending: false, restored: false, paidByMethod: true, proofJson: nil, recordHeld: false, paid: nil, rate: nil, receipt: nil
        )
        var attempt = PaykitMethodAttempt(
            attemptId: "a1", endpoint: PaykitBitcoin.lightningBolt11, payload: "lnbcrt1", amountValue: "0.000015", rail: .lightning, createdAtMs: 1
        )
        attempt.allowance = "01"
        return (payment, attempt, .paidAutomatically(counterparty: payee, sats: 1500))
    }

    /// The next one isn't to read whom it paid, or how much.
    func testNothingIsToldOfAPaymentWhoseIdentityLeftMeanwhile() async throws {
        let raw = try BitkitCore.pubkyPublicKeyFromSecret(secretKeyHex: String(repeating: "05", count: 32))
        let payee = try BitkitCore.normalizePubkyPublicKey(value: raw)
        let payment = try PaymentEntry(
            attemptId: "a1", attempt: PaykitFakeDoubtfulAttempt("a1"), obligation: Data([1]),
            payee: BitkitCore.pubkyPublicKeyToBytes(value: payee), requestHash: Data([1]), period: nil,
            allowance: Data([1]), amount: PaykitBitcoin.amount(sats: 1500), endpoint: PaykitBitcoin.lightningBolt11, stage: .finished,
            commitPending: false, restored: false, paidByMethod: true, proofJson: nil, recordHeld: false, paid: nil, rate: nil, receipt: nil
        )
        var attempt = PaykitMethodAttempt(
            attemptId: "a1", endpoint: PaykitBitcoin.lightningBolt11, payload: "lnbcrt1", amountValue: "0.000015", rail: .lightning, createdAtMs: 1
        )
        attempt.allowance = "01"
        attempt.paymentHash = "abcd"

        for leaves in [false, true] {
            let checks = PaykitPaymentChecks(url: FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).json"))
            let notices = NoticeRecorder()
            let leave = { @Sendable in
                guard leaves else { return }
                await ToastWindowManager.shared.removePaymentToasts()
            }
            var effects = PaykitAppOutcomeEffects(
                checks: checks, linkContact: { _, _ in await leave() }, notify: { notices.record($0) }, isToldByApp: { _, _ in false }
            )

            var isHandled = true
            do {
                try await effects.apply(paid, payment: payment, attempt: attempt, isShown: false)
            } catch {
                isHandled = false
            }
            XCTAssertEqual(isHandled, !leaves, "Its identity is told once it is back")
            effects.isToldByApp = { _, _ in
                await leave()
                return false
            }
            effects.isPaidInApp = { _ in
                await leave()
                return false
            }
            try await effects.apply(failed, payment: nil, attempt: nil, isShown: false)
            try await effects.apply(.uncertain(attemptId: "a1"), payment: nil, attempt: nil, isShown: false)

            let told: [PaykitAppOutcomeEffects.Notice] = [.paidAutomatically(counterparty: payee, sats: 1500), .failed, .needsCheck]
            XCTAssertEqual(notices.notices, leaves ? [] : told)
        }
    }

    /// The restore itself tells nothing, and a payment to a contact has no request that could.
    func testAPaymentARestoreBroughtBackIsLeftToItsRequestToTell() async throws {
        let raw = try BitkitCore.pubkyPublicKeyFromSecret(secretKeyHex: String(repeating: "05", count: 32))
        let payee = try BitkitCore.pubkyPublicKeyToBytes(value: BitkitCore.normalizePubkyPublicKey(value: raw))
        let cases: [(isRestored: Bool, requestHash: Data?, told: [PaykitAppOutcomeEffects.Notice])] = [
            (true, Data([1]), []), (true, nil, [.needsCheck]), (false, Data([1]), [.needsCheck]),
        ]

        for (isRestored, requestHash, told) in cases {
            let checks = PaykitPaymentChecks(url: FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).json"))
            let notices = NoticeRecorder()
            let effects = PaykitAppOutcomeEffects(checks: checks, linkContact: { _, _ in }, notify: { notices.record($0) })
            let payment = PaymentEntry(
                attemptId: "a1", attempt: PaykitFakeDoubtfulAttempt("a1"), obligation: Data([1]), payee: payee, requestHash: requestHash,
                period: nil, allowance: nil, amount: PaykitBitcoin.amount(sats: 1500), endpoint: PaykitBitcoin.lightningBolt11,
                stage: .finished, commitPending: false, restored: isRestored, paidByMethod: false, proofJson: nil, recordHeld: false, paid: nil,
                rate: nil,
                receipt: nil
            )

            try await effects.apply(.uncertain(attemptId: "a1"), payment: payment, attempt: nil, isShown: false)

            XCTAssertEqual(notices.notices, told, "restored \(isRestored), request \(requestHash != nil)")
            XCTAssertEqual(checks.all().map(\.requestHash), [requestHash], "The request shows the check either way")
        }
    }

    func testAnUnreadableChecksFileIsNeverWrittenOver() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("payment-checks.json")
        try Data("not json".utf8).write(to: url)
        let checks = PaykitPaymentChecks(url: url)

        XCTAssertThrowsError(try checks.save(PaykitPaymentCheck(attemptId: "a1", requestHash: nil, activity: .wallet(id: "abcd"))))
        XCTAssertThrowsError(try checks.clear(attemptId: "a1"), "An outcome isn't acknowledged over a check it may still hold")
        XCTAssertEqual(try Data(contentsOf: url), Data("not json".utf8))
    }

    func testAnOnchainPaymentUsesTheRowTheActivityShowsForIt() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let checks = PaykitPaymentChecks(url: directory.appendingPathComponent("payment-checks.json"))
        var effects = PaykitAppOutcomeEffects(checks: checks, linkContact: { _, _ in }, notify: { _ in true })
        effects.onchainSend = { attemptId in
            var send = PaykitRailOnchainSend(route: attemptId == "swap" ? .swap : .savings, address: "bcrt1q", sats: 1000, startedAt: 1)
            send.holdHash = attemptId == "swap" ? "feed" : nil
            send.candidateTxid = attemptId == "swap" ? nil : "prepared"
            return send
        }
        var swap = PaykitMethodAttempt(
            attemptId: "swap", endpoint: "bitcoin-p2wpkh", payload: "bcrt1q", amountValue: "0.00001", rail: .onchain, createdAtMs: 1
        )
        swap.txid = "claim"
        var savings = PaykitMethodAttempt(
            attemptId: "savings", endpoint: "bitcoin-p2wpkh", payload: "bcrt1q", amountValue: "0.00001", rail: .onchain, createdAtMs: 1
        )
        savings.txid = "tx"

        XCTAssertEqual(effects.activity(of: swap), .wallet(id: "feed"), "The contact link goes on the row the activity shows")
        XCTAssertEqual(effects.activity(of: savings), .wallet(id: "tx"))
        try await effects.apply(.uncertain(attemptId: "swap"), payment: nil, attempt: swap, isShown: false)
        XCTAssertEqual(checks.check(activityId: "feed")?.attemptId, "swap")
        XCTAssertNil(checks.check(activityId: "claim"))

        savings.txid = nil
        try await effects.apply(.uncertain(attemptId: "savings"), payment: nil, attempt: savings, isShown: false)
        XCTAssertEqual(checks.check(activityId: "prepared")?.attemptId, "savings", "Its broadcast went unanswered, so it may be in the activity")
    }

    func testAHardwareWalletsPaymentIsShownInItsOwnActivityWithItsPayee() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let recorded = OSAllocatedUnfairLock(initialState: [(attemptId: String, publicKey: String?)]())
        let effects = PaykitAppOutcomeEffects(
            checks: PaykitPaymentChecks(url: directory.appendingPathComponent("payment-checks.json")),
            linkContact: { _, _ in XCTFail("This wallet's own activity doesn't hold it") }, notify: { _ in true },
            recordSigned: { attempt, publicKey in recorded.withLock { $0.append((attempt.attemptId, publicKey)) } }
        )
        let payee = try BitkitCore.pubkyPublicKeyFromSecret(secretKeyHex: String(repeating: "01", count: 32))
        var signed = PaykitMethodAttempt(
            attemptId: "a1", endpoint: "bitcoin-p2wpkh", payload: "bcrt1q", amountValue: "0.00001", rail: .onchain, createdAtMs: 1
        )
        signed.signedTransaction = .paying([("bcrt1q", 1000)])
        signed.txid = signed.signedTransaction?.txid
        let entry = try PaymentEntry(
            attemptId: "a1", attempt: PaykitFakeDoubtfulAttempt("a1"), obligation: Data([1]),
            payee: BitkitCore.pubkyPublicKeyToBytes(value: BitkitCore.normalizePubkyPublicKey(value: payee)), requestHash: nil, period: nil,
            allowance: nil, amount: PaykitBitcoin.amount(sats: 1000),
            endpoint: "bitcoin-p2wpkh", stage: .finished, commitPending: false, restored: false, paidByMethod: true, proofJson: nil,
            recordHeld: false,
            paid: nil, rate: nil, receipt: nil
        )

        try await effects.apply(failed, payment: entry, attempt: signed, isShown: false)
        XCTAssertTrue(recorded.withLock { $0.isEmpty })
        try await effects.apply(.paid(attemptId: "a1", proofMessageId: nil), payment: entry, attempt: signed, isShown: false)

        XCTAssertEqual(recorded.withLock { $0.map(\.attemptId) }, ["a1"])
        XCTAssertEqual(recorded.withLock { $0.first?.publicKey }, try PaykitWalletContacts.publicKey(entry.payee))
    }

    func testAHardwarePaymentMovesToItsWalletsNewId() throws {
        func attempt(_ id: String, walletId: String?) -> PaykitMethodAttempt {
            var attempt = PaykitMethodAttempt(
                attemptId: id, endpoint: "bitcoin-p2wpkh", payload: "bcrt1q", amountValue: "0.00001", rail: .onchain, createdAtMs: 1
            )
            attempt.signedTransaction = walletId.map { PaykitSignedTransaction(txid: "tx", bytes: "00", feeSats: 1, walletId: $0) }
            return attempt
        }
        let store = PaykitMemoryJournalStore([
            attempt("a1", walletId: "jade:older"), attempt("a2", walletId: "trezor:other"), attempt("a3", walletId: nil),
        ])
        let journal = PaykitMethodJournal(store: store)

        XCTAssertEqual(try journal.hardwareWalletIds(), ["jade:older", "trezor:other"])
        try journal.moveHardwarePayments(fromWalletId: "jade:older", toWalletId: "jade:current")

        XCTAssertEqual(try store.load().map(\.signedTransaction?.walletId), ["jade:current", "trezor:other", nil])
    }

    func testAUsdtPaymentLinksItsTransfer() throws {
        var attempt = PaykitMethodAttempt(
            attemptId: "a1", endpoint: PaykitUsdt.identifier, payload: "0xabc", amountValue: "1", rail: .usdt, createdAtMs: 1
        )
        attempt.usdtQuoteId = "quote-1"
        XCTAssertEqual(PaykitAppOutcomeEffects.activity(attempt), .usdt(transferId: "quote-1"))

        let suite = "PaykitUsdtContactsTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let publicKey = "pubky3rsduhcxpw74snwyct86m38c63j3pq8x4ycqikxg64roik8yw5xg"
        let identity = try PaykitWalletContacts.peer(publicKey)
        let contacts = PaykitUsdtContacts(defaults: defaults, identity: { identity })
        try contacts.set("pk1", forTransfer: "quote-1")
        XCTAssertEqual(contacts.contact(forTransfer: "quote-1", of: publicKey), "pk1")

        contacts.restore([identity.hex: ["quote-1": "pk0", "quote-2": "pk2"], "other": ["quote-1": "pk3"], "none": [:]])
        let expected = [identity.hex: ["quote-1": "pk1", "quote-2": "pk2"], "other": ["quote-1": "pk3"]]
        XCTAssertEqual(contacts.all(), expected, "A restore adds and never replaces")
        XCTAssertThrowsError(try PaykitUsdtContacts(defaults: defaults, identity: { nil }).set("pk", forTransfer: "quote-3"))
        XCTAssertEqual(contacts.all(), expected, "Nothing says whose it is")
    }

    func testContactsOfUsdtTransfersSavedAtOnceAreAllKept() throws {
        let suite = "PaykitUsdtContactsTests-\(UUID().uuidString)"
        nonisolated(unsafe) let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        DispatchQueue.concurrentPerform(iterations: 200) { index in
            let contacts = PaykitUsdtContacts(defaults: defaults, identity: { Data([4]) })
            if index.isMultiple(of: 2) {
                try? contacts.set("pk", forTransfer: "sent-\(index)")
            } else {
                contacts.restore(["04": ["restored-\(index)": "pk"]])
            }
        }

        XCTAssertEqual(PaykitUsdtContacts(defaults: defaults).all()["04"]?.count, 200)
    }
}

/// The way of a notice from a paid payment to iOS, with a sign-out at one of its steps.
@MainActor
private final class NoticeWay {
    enum Step {
        case main, screen, status, taken
    }

    private var leavesAt: Step?
    var hasScreen: Bool
    var shown = 0

    init(leavesAt: Step?, hasScreen: Bool) {
        self.leavesAt = leavesAt
        self.hasScreen = hasScreen
    }

    func reach(_ step: Step) {
        guard leavesAt == step else { return }
        leavesAt = nil
        ToastWindowManager.shared.removePaymentToasts()
    }
}

private final class NoticeRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [PaykitAppOutcomeEffects.Notice] = []

    var notices: [PaykitAppOutcomeEffects.Notice] {
        lock.withLock { recorded }
    }

    /// Answers that it was told.
    @discardableResult
    func record(_ notice: PaykitAppOutcomeEffects.Notice) -> Bool {
        lock.withLock { recorded.append(notice) }
        return true
    }
}
