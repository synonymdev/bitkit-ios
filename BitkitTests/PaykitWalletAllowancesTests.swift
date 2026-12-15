@testable import Bitkit
import BitkitCore
import Foundation
import os
import Paykit
import XCTest

final class PaykitWalletAllowancesTests: XCTestCase {
    private actor FakeWallet: PaykitAllowancesWallet {
        var views: [AllowanceView] = []
        var resumeErrors: [Data: Error] = [:]
        private(set) var proposals: [(peer: Data, terms: AllowanceTerms, userConfirmed: Bool)] = []
        private(set) var calls: [String] = []
        private(set) var resumed: [Data] = []
        var alarm: DispatchAlarm?

        func set(alarm: DispatchAlarm?) {
            self.alarm = alarm
        }

        func set(views: [AllowanceView], resumeErrors: [Data: Error] = [:]) {
            self.views = views
            self.resumeErrors = resumeErrors
        }

        private var cancelsOnResume = false
        /// Calls that answer `record_read_owed` once, until a catch-up read.
        private var readOwed: Set<String> = []

        func oweRead(for calls: Set<String>) {
            readOwed = calls
        }

        private func checkRead(_ call: String) throws {
            guard readOwed.remove(call) == nil else {
                throw WalletError.RetryLater(failure: PaykitFakeFailure(code: "record_read_owed"))
            }
        }

        func cancelOnResume() {
            cancelsOnResume = true
        }

        private var holdsNextRead = false
        private var heldRead: CheckedContinuation<Void, Never>?
        private(set) var reads = 0

        func holdNextRead() {
            holdsNextRead = true
        }

        func releaseRead() {
            heldRead?.resume()
            heldRead = nil
        }

        func allowances() async throws -> [AllowanceView] {
            reads += 1
            let answer = views
            if holdsNextRead {
                holdsNextRead = false
                await withCheckedContinuation { heldRead = $0 }
            }
            return answer
        }

        func proposeExecutableAllowance(to: Data, terms: AllowanceTerms, userConfirmed: Bool) async throws -> SentAllowance {
            proposals.append((to, terms, userConfirmed))
            return SentAllowance(record: Data([1]), allowanceId: "a", msgId: "m", delivery: .kept(batchId: Data([1])))
        }

        func acceptExecutableAllowance(record: Data, userConfirmed: Bool) async throws -> String {
            calls.append("acceptExecutable \(record.hex) \(userConfirmed)")
            return "m"
        }

        func acceptAllowance(record: Data) async throws -> String {
            calls.append("accept \(record.hex)")
            return "m"
        }

        func rejectAllowance(record: Data) async throws -> String {
            calls.append("reject \(record.hex)")
            return "m"
        }

        func endAllowance(record: Data) async throws -> String {
            try checkRead("end")
            calls.append("end \(record.hex)")
            return "m"
        }

        func confirmAllowanceExecutor(hold _: AllowanceHold, userConfirmed: Bool) async throws {
            try checkRead("confirm")
            calls.append("confirm \(userConfirmed)")
        }

        func resumeAllowanceExecutor(record: Data) async throws {
            resumed.append(record)
            if cancelsOnResume {
                withUnsafeCurrentTask { $0?.cancel() }
            }
            if let error = resumeErrors[record] {
                throw error
            }
        }

        func reconcileAllowance(record _: Data) async throws -> AllowanceUsage? {
            nil
        }

        func ledgerAlarm() async throws -> DispatchAlarm? {
            alarm
        }

        func catchUp() async throws {
            calls.append("catchUp")
        }
    }

    private var wallet: FakeWallet!

    override func setUp() {
        super.setUp()
        wallet = FakeWallet()
    }

    private func host() -> PaykitWalletAllowances {
        let wallet = wallet
        return PaykitWalletAllowances(wallet: { wallet })
    }

    private func counterparty() throws -> (publicKey: String, bytes: Data) {
        let raw = try BitkitCore.pubkyPublicKeyFromSecret(secretKeyHex: String(repeating: "03", count: 32))
        let publicKey = try BitkitCore.normalizePubkyPublicKey(value: raw)
        return try (publicKey, BitkitCore.pubkyPublicKeyToBytes(value: publicKey))
    }

    private func view(
        _ record: UInt8,
        role: AllowanceRole = .allower,
        status: AllowanceStatus = .accepted,
        proposedHere: Bool = true,
        consented: Bool = false,
        confirmationNeeded: Bool = false
    ) throws -> AllowanceView {
        try AllowanceView(
            record: Data([record]), counterparty: counterparty().bytes, allowanceId: "a\(record)", role: role, proposedHere: proposedHere,
            terms: PaykitWalletAllowances.terms(perPaymentSats: 5000, monthlySats: 50000), status: status, executorAppId: nil,
            consented: consented, confirmationNeeded: confirmationNeeded, hold: AllowanceHold(noPointer: .init()), blocked: nil
        )
    }

    func testTermsCapEachPaymentAndEachCalendarMonthInSats() {
        let terms = PaykitWalletAllowances.terms(perPaymentSats: 5000, monthlySats: 50000)

        XCTAssertEqual(terms.asset, PaykitBitcoin.asset)
        XCTAssertEqual(terms.perPaymentAmount.flatMap { PaykitBitcoin.sats($0.maximum) }, 5000)
        XCTAssertEqual(terms.periodLimits.first?.amountLimit.flatMap(PaykitBitcoin.sats), 50000)
        guard case let .anchored(every, unit, _) = terms.periodLimits.first?.period else { return XCTFail("a calendar month") }
        XCTAssertEqual(every, 1)
        XCTAssertEqual(unit, "month")
    }

    func testAnAllowanceShowsItsLimitsAndWhoseAnswerItWaitsFor() throws {
        let mine = try XCTUnwrap(PaykitAllowance(view(1, status: .proposed, proposedHere: true)))
        XCTAssertEqual(mine.status, .awaitingAnswer)
        XCTAssertEqual(mine.perPaymentMaxSats, 5000)
        XCTAssertEqual(mine.monthlyLimitSats, 50000)
        XCTAssertTrue(mine.isAllower)
        XCTAssertTrue(mine.canEnd)

        let theirs = try XCTUnwrap(PaykitAllowance(view(2, role: .allowee, status: .proposed, proposedHere: false)))
        XCTAssertEqual(theirs.status, .awaitingMyAnswer)
        XCTAssertFalse(theirs.canEnd)
        XCTAssertEqual(PaykitAllowance.status(.awaitingConflictCheck, proposedHere: true), .conflicted)
    }

    func testProposingAndAnsweringCarryTheUsersYes() async throws {
        let key = try counterparty()

        try await host().propose(to: key.publicKey, perPaymentSats: 5000, monthlySats: 50000)
        try await host().accept(XCTUnwrap(PaykitAllowance(view(1, status: .proposed, proposedHere: false))))
        try await host().accept(XCTUnwrap(PaykitAllowance(view(2, role: .allowee, status: .proposed, proposedHere: false))))
        try await host().confirmExecutor(XCTUnwrap(PaykitAllowance(view(3, confirmationNeeded: true))))

        let proposals = await wallet.proposals
        XCTAssertEqual(proposals.map(\.peer), [key.bytes])
        XCTAssertEqual(proposals.map(\.userConfirmed), [true])
        let calls = await wallet.calls
        XCTAssertEqual(calls, ["acceptExecutable 01 true", "accept 02", "confirm true"])
    }

    func testAConfirmationOrAnEndThatOwesARecordReadCatchesUpAndGoesAgain() async throws {
        await wallet.oweRead(for: ["confirm", "end"])

        try await host().confirmExecutor(XCTUnwrap(PaykitAllowance(view(3, confirmationNeeded: true))))
        try await host().end(XCTUnwrap(PaykitAllowance(view(4))))

        let calls = await wallet.calls
        XCTAssertEqual(calls, ["catchUp", "confirm true", "catchUp", "end 04"])
    }

    func testAfterReceiveResumesFreshExecutorsUntilConsentIsHeldAndStopsOnNotResumed() async throws {
        let notResumed = WalletError.NeedsUser(failure: PaykitFakeFailure(code: "allowance_not_resumed"))
        let later = WalletError.RetryLater(failure: PaykitFakeFailure(code: "not_now"))
        try await wallet.set(
            views: [
                // Freshly accepted: resumed until the first grant lands and consent is held.
                view(1, consented: false),
                view(2, role: .allowee, consented: false),
                view(3, consented: false, confirmationNeeded: true),
                view(4, status: .proposed, consented: false),
                view(5, consented: false),
                view(6, consented: false),
                view(7, consented: true),
            ],
            resumeErrors: [Data([5]): notResumed, Data([6]): later]
        )
        let host = host()

        await host.afterReceive(wallet)
        await host.afterReceive(wallet)

        let resumed = await wallet.resumed
        XCTAssertEqual(resumed, [Data([1]), Data([5]), Data([6]), Data([1]), Data([6])], "Not one that needs confirming or holds consent")
    }

    func testAFeedCancelledWhileResumingResumesNothingMoreAndNotifiesNothing() async throws {
        try await wallet.set(views: [view(1), view(6)])
        await wallet.cancelOnResume()
        let host = host()
        let changed = expectation(forNotification: PaykitWalletAllowances.changedNotification, object: nil)
        changed.isInverted = true

        await Task { await host.afterReceive(wallet) }.value

        let resumed = await wallet.resumed
        XCTAssertEqual(resumed, [Data([1])])
        await fulfillment(of: [changed], timeout: 0.2)
    }

    func testALedgerAlarmIsShownOncePerAlarmWhicheverReadFindsIt() async {
        let allowances = host()
        let shown = OSAllocatedUnfairLock(initialState: 0)
        let show: @Sendable () async -> Void = { shown.withLock { $0 += 1 } }
        await allowances.showLedgerAlarm(wallet, show: show)
        XCTAssertEqual(shown.withLock { $0 }, 0, "No alarm, nothing shown")

        await wallet.set(alarm: .rollback(reason: "fork"))
        await allowances.showLedgerAlarm(wallet, show: show)
        await allowances.showLedgerAlarm(wallet, show: show)
        XCTAssertEqual(shown.withLock { $0 }, 1, "The same alarm isn't shown after every read")

        await wallet.set(alarm: .rollback(reason: "contradiction"))
        await allowances.showLedgerAlarm(wallet, show: show)
        XCTAssertEqual(shown.withLock { $0 }, 2)
    }

    func testUsageIsUnknownWhileThePaymentHistoryIsIncomplete() async throws {
        let usage = try await host().usage(XCTUnwrap(PaykitAllowance(view(1))))

        XCTAssertNil(usage)
    }

    func testOnlyBitkitsOwnTermsCanBeShownAndAccepted() throws {
        let own = PaykitWalletAllowances.terms(perPaymentSats: 5000, monthlySats: 50000)
        XCTAssertNotNil(PaykitAllowance.bitkitLimits(own))

        var daily = own
        daily.periodLimits = [PeriodLimit(
            amountLimit: PaykitBitcoin.amount(sats: 50000), paymentCountLimit: nil, period: .anchored(
                every: 1,
                unit: "day",
                anchor: PaykitWalletAllowances.monthAnchor
            )
        )]
        var otherMonths = own
        otherMonths.periodLimits[0].period = .anchored(every: 1, unit: "month", anchor: "2025-01-15T00:00:00Z")
        var lifetime = own
        lifetime.lifetimeAmountLimit = PaykitBitcoin.amount(sats: 1)
        var counted = own
        counted.periodLimits[0].paymentCountLimit = 3
        var usdt = own
        usdt.asset = PaykitUsdt.asset
        var minimum = own
        minimum.perPaymentAmount?.minimum = PaykitBitcoin.amount(sats: 100)
        var later = own
        later.activeFrom = "2030-01-01T00:00:00Z"
        var expiring = own
        expiring.expiresAt = "2030-01-01T00:00:00Z"
        var narrowed = own
        narrowed.allowedPaymentEndpointIdentifiers = [PaykitBitcoin.lightningBolt11]
        for terms in [daily, otherMonths, lifetime, counted, usdt, minimum, later, expiring, narrowed] {
            XCTAssertNil(PaykitAllowance.bitkitLimits(terms))
        }

        var other = try view(1, status: .proposed, proposedHere: false)
        other.terms = daily
        let allowance = try XCTUnwrap(PaykitAllowance(other))
        XCTAssertFalse(allowance.hasBitkitTerms)
        XCTAssertNil(allowance.monthlyLimitSats, "A daily limit is never shown as a monthly one")
    }

    func testConfirmingTheExecutorOrAResetLetsItResumeAgain() async throws {
        let notResumed = WalletError.NeedsUser(failure: PaykitFakeFailure(code: "allowance_not_resumed"))
        try await wallet.set(views: [view(1)], resumeErrors: [Data([1]): notResumed])
        let host = host()
        await host.afterReceive(wallet)
        await host.afterReceive(wallet)

        try await host.confirmExecutor(XCTUnwrap(PaykitAllowance(view(1))))
        await host.afterReceive(wallet)
        host.reset()
        await host.afterReceive(wallet)

        let resumed = await wallet.resumed
        XCTAssertEqual(resumed, [Data([1]), Data([1]), Data([1])], "Skipped once after not_resumed, then tried after the confirm and the reset")
    }

    func testAPaymentLimitNeverExceedsTheMonth() {
        XCTAssertEqual(SetAllowanceView.perPaymentIndex(4, withinMonthly: 0), 2, "A $10 month caps a single payment at $10")
        XCTAssertEqual(SetAllowanceView.perPaymentIndex(1, withinMonthly: 0), 1)
        XCTAssertEqual(SetAllowanceView.monthlyIndex(0, covering: 4), 1, "A $50 payment raises the month to $50")
        XCTAssertEqual(SetAllowanceView.monthlyIndex(3, covering: 4), 3)
    }

    @MainActor
    func testAnAllowancesLoadThatEndsAfterANewerOneKeepsItsResultToItself() async throws {
        try await wallet.set(views: [view(1)])
        await wallet.holdNextRead()
        let model = PaykitAllowancesModel(host: host())

        let first = Task { await model.load() }
        while await wallet.reads == 0 {
            await Task.yield()
        }
        try await wallet.set(views: [view(2)])
        await model.load()
        await wallet.releaseRead()
        await first.value

        XCTAssertEqual(model.entries.map(\.record), [Data([2])])
    }

    // MARK: v0.1 notice

    func testTheV01NoticeShowsOnlyForSubscriptionsOrAllowanceGroupsAndUntilDismissed() throws {
        let suite = "PaykitV01Notice-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        func storage(_ state: [String: JSONValue]?) -> LegacyPaykitWalletBackup.Storage {
            let data = try? JSONEncoder().encode(LegacyPaykitWalletBackup(paykitPaymentState: state))
            return LegacyPaykitWalletBackup.Storage(load: { data }, save: { _ in })
        }

        XCTAssertFalse(PaykitV01SubscriptionsNotice.shouldShow(
            storage: LegacyPaykitWalletBackup.Storage(load: { nil }, save: { _ in }),
            defaults: defaults
        ))
        XCTAssertFalse(PaykitV01SubscriptionsNotice.shouldShow(storage: storage(["subscriptions": .object([:])]), defaults: defaults))
        XCTAssertFalse(PaykitV01SubscriptionsNotice.shouldShow(
            storage: storage(["allowances": .object(["pk": .object(["groups": .array([])])])]), defaults: defaults
        ))
        XCTAssertTrue(PaykitV01SubscriptionsNotice.shouldShow(
            storage: storage(["allowances": .object(["pk": .object(["groups": .array([.object([:])])])])]), defaults: defaults
        ))
        let subscribed = storage(["subscriptions": .object(["s1": .object([:])])])
        XCTAssertTrue(PaykitV01SubscriptionsNotice.shouldShow(storage: subscribed, defaults: defaults))

        PaykitV01SubscriptionsNotice.dismiss(defaults: defaults)
        XCTAssertFalse(PaykitV01SubscriptionsNotice.shouldShow(storage: subscribed, defaults: defaults))
    }
}
