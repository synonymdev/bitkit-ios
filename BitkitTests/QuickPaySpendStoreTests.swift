@testable import Bitkit
import XCTest

final class QuickPaySpendStoreTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suiteName: String!
    private var currentDay = "2026-08-15"
    private var sut: QuickPaySpendStore!
    private let rates = QuickPaySpendRates(
        satsToUsdCents: { sats in Int64(sats) / 2 },
        usdToSats: { usd in UInt64(usd * 200) }
    )
    private let dustRates = QuickPaySpendRates(
        satsToUsdCents: { _ in 0 },
        usdToSats: { usd in UInt64(usd * 200) }
    )
    private let missingRates = QuickPaySpendRates(
        satsToUsdCents: { _ in nil },
        usdToSats: { usd in UInt64(usd * 200) }
    )

    override func setUp() {
        super.setUp()
        suiteName = "QuickPaySpendStoreTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        currentDay = "2026-08-15"
        sut = QuickPaySpendStore(defaults: defaults, dayKey: { [unowned self] in currentDay })
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        sut = nil
        super.tearDown()
    }

    func testDayKeyUsesLocalCalendarDate() throws {
        var calendar = Calendar(identifier: .gregorian)
        let timeZone = try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))
        calendar.timeZone = timeZone
        let date = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 8, day: 15, hour: 23, minute: 30)))

        XCTAssertEqual(QuickPaySpendStore.dayKey(date: date, timeZone: timeZone), "2026-08-15")
    }

    func testReserveBoundAccumulatesAndRejectsOverCap() throws {
        XCTAssertNotNil(try sut.reserveBound(paymentHash: "a", amountSats: 1000, enabled: true, thresholdUsd: 5, multiplier: 5, rates: rates))
        XCTAssertNotNil(try sut.reserveBound(paymentHash: "b", amountSats: 1000, enabled: true, thresholdUsd: 5, multiplier: 5, rates: rates))
        for i in 2 ..< 5 {
            XCTAssertNotNil(try sut.reserveBound(paymentHash: "h\(i)", amountSats: 1000, enabled: true, thresholdUsd: 5, multiplier: 5, rates: rates))
        }
        XCTAssertNil(try sut.reserveBound(paymentHash: "over", amountSats: 1000, enabled: true, thresholdUsd: 5, multiplier: 5, rates: rates))
        XCTAssertEqual(sut.spentCentsToday(), 2500)
    }

    func testReserveBoundDoesNotDoubleSpendTheSameHash() throws {
        XCTAssertNotNil(try sut.reserveBound(paymentHash: "abc", amountSats: 1000, enabled: true, thresholdUsd: 5, multiplier: 5, rates: rates))
        XCTAssertNil(try sut.reserveBound(paymentHash: "abc", amountSats: 1000, enabled: true, thresholdUsd: 5, multiplier: 5, rates: rates))
        XCTAssertEqual(sut.spentCentsToday(), 500)
    }

    func testSpentCentsTodayReturnsZeroForALaterDay() throws {
        XCTAssertNotNil(try sut.reserveBound(paymentHash: "abc", amountSats: 500, enabled: true, thresholdUsd: 5, multiplier: 5, rates: rates))
        currentDay = "2026-08-16"

        XCTAssertEqual(sut.spentCentsToday(), 0)
    }

    func testSpentCentsTodayKeepsSpendOnClockRollback() throws {
        XCTAssertNotNil(try sut.reserveBound(paymentHash: "a", amountSats: 500, enabled: true, thresholdUsd: 5, multiplier: 5, rates: rates))
        currentDay = "2026-08-14"

        XCTAssertEqual(sut.spentCentsToday(), 250)
        XCTAssertNotNil(try sut.reserveBound(paymentHash: "b", amountSats: 200, enabled: true, thresholdUsd: 5, multiplier: 5, rates: rates))
        XCTAssertEqual(sut.spentCentsToday(), 350)
        currentDay = "2026-08-15"
        XCTAssertEqual(sut.spentCentsToday(), 350)
    }

    func testSignalCompletionFailureReleasesSpend() throws {
        XCTAssertNotNil(try sut.reserveBound(paymentHash: "abc", amountSats: 1000, enabled: true, thresholdUsd: 5, multiplier: 5, rates: rates))

        XCTAssertEqual(
            sut.signalCompletion(paymentId: nil, paymentHash: "abc", success: false),
            .settledFailure(invoicePaymentHash: "abc")
        )
        XCTAssertEqual(sut.spentCentsToday(), 0)
        XCTAssertNil(sut.record(matching: "abc"))
    }

    func testSignalCompletionSuccessKeepsSpend() throws {
        XCTAssertNotNil(try sut.reserveBound(paymentHash: "abc", amountSats: 1000, enabled: true, thresholdUsd: 5, multiplier: 5, rates: rates))

        XCTAssertEqual(
            sut.signalCompletion(paymentId: nil, paymentHash: "abc", success: true),
            .settledSuccess(invoicePaymentHash: "abc")
        )
        XCTAssertEqual(sut.spentCentsToday(), 500)
        XCTAssertNil(sut.record(matching: "abc"))
        XCTAssertTrue(QuickPayCompletionOutcome.settledSuccess(invoicePaymentHash: "abc").wasQuickPay)
        XCTAssertFalse(QuickPayCompletionOutcome.none.wasQuickPay)
    }

    func testSignalCompletionMatchesPaymentIdAlias() throws {
        XCTAssertNotNil(try sut.reserveBound(paymentHash: "inv", amountSats: 1000, enabled: true, thresholdUsd: 5, multiplier: 5, rates: rates))
        sut.markSubmitted(invoicePaymentHash: "inv", paymentId: "pid")

        XCTAssertEqual(
            sut.signalCompletion(paymentId: "pid", paymentHash: "other", success: false),
            .settledFailure(invoicePaymentHash: "inv")
        )
        XCTAssertEqual(sut.spentCentsToday(), 0)
    }

    func testMarkSubmittedAfterCompletionIsNoOp() throws {
        XCTAssertNotNil(try sut.reserveBound(paymentHash: "inv", amountSats: 1000, enabled: true, thresholdUsd: 5, multiplier: 5, rates: rates))
        XCTAssertEqual(
            sut.signalCompletion(paymentId: nil, paymentHash: "inv", success: true),
            .settledSuccess(invoicePaymentHash: "inv")
        )

        sut.markSubmitted(invoicePaymentHash: "inv", paymentId: "pid")

        XCTAssertNil(sut.record(matching: "inv"))
        XCTAssertEqual(sut.spentCentsToday(), 500)
    }

    func testDuplicateSignalCompletionDoesNotDecrementTwice() throws {
        XCTAssertNotNil(try sut.reserveBound(paymentHash: "abc", amountSats: 1000, enabled: true, thresholdUsd: 5, multiplier: 5, rates: rates))
        XCTAssertEqual(
            sut.signalCompletion(paymentId: nil, paymentHash: "abc", success: false),
            .settledFailure(invoicePaymentHash: "abc")
        )
        XCTAssertEqual(sut.signalCompletion(paymentId: nil, paymentHash: "abc", success: false), .none)
        XCTAssertEqual(sut.spentCentsToday(), 0)
    }

    func testReleaseOnAPriorDayDoesNotDecrementTheNewDay() throws {
        XCTAssertNotNil(try sut.reserveBound(paymentHash: "old", amountSats: 1000, enabled: true, thresholdUsd: 5, multiplier: 5, rates: rates))
        currentDay = "2026-08-16"
        XCTAssertNotNil(try sut.reserveBound(paymentHash: "new", amountSats: 800, enabled: true, thresholdUsd: 5, multiplier: 5, rates: rates))

        sut.releaseBound(paymentHash: "old")

        XCTAssertEqual(sut.spentCentsToday(), 400)
        XCTAssertNil(sut.record(matching: "old"))
    }

    func testAReleasedReservationIsCountedAgainOnlyWhileItsInvoiceIsNotReservedAnew() throws {
        let released = try XCTUnwrap(
            try sut.reserveBound(paymentHash: "abc", amountSats: 1000, enabled: true, thresholdUsd: 5, multiplier: 5, rates: rates)
        )
        sut.releaseBound(paymentHash: "abc")
        sut.countAgain(released)
        XCTAssertEqual(sut.spentCentsToday(), 500)

        XCTAssertNotNil(try sut.reserveBound(paymentHash: "abc", amountSats: 1000, enabled: true, thresholdUsd: 5, multiplier: 5, rates: rates))
        let spentCents = sut.spentCentsToday()
        sut.countAgain(released)

        XCTAssertEqual(sut.spentCentsToday(), spentCents)
    }

    func testAnInvoiceCountsOnceHoweverItsLaterReservationEnded() throws {
        func reserve(_ hash: String) throws -> QuickPayLedgerRecord? {
            try sut.reserveBound(paymentHash: hash, amountSats: 1000, enabled: true, thresholdUsd: 5, multiplier: 5, rates: rates)
        }
        let paid = QuickPayReconcileRow(paymentId: "listed", invoicePaymentHash: "listed", isOutboundBolt11: true, status: .succeeded)
        let ends: [(hash: String, end: (QuickPaySpendStore) -> Void)] = [
            ("told", { $0.signalCompletion(paymentId: nil, paymentHash: "told", success: true) }),
            ("looked up", { $0.dropBound(paymentHash: "looked up") }),
            ("listed", { $0.reconcile(rows: [paid], liveSubmittingHashes: []) }),
            ("released too", { $0.releaseBound(paymentHash: "released too") }),
        ]
        for (index, (hash, end)) in ends.enumerated() {
            let released = try XCTUnwrap(reserve(hash))
            sut.releaseBound(paymentHash: hash)
            XCTAssertNotNil(try reserve(hash))
            end(sut)

            sut.countAgain(released)
            sut.countAgain(released)

            XCTAssertEqual(sut.spentCentsToday(), Int64(index + 1) * 500, hash)

            XCTAssertNotNil(try reserve(hash))
            end(sut)
            XCTAssertEqual(sut.spentCentsToday(), Int64(index + 1) * 500, "\(hash), reserved after it counted")
        }
    }

    func testReconcileFailedReleasesRecoveredRecord() throws {
        XCTAssertNotNil(try sut.reserveBound(paymentHash: "inv", amountSats: 1000, enabled: true, thresholdUsd: 5, multiplier: 5, rates: rates))

        sut.reconcile(
            rows: [QuickPayReconcileRow(paymentId: "pid", invoicePaymentHash: "inv", isOutboundBolt11: true, status: .failed)],
            liveSubmittingHashes: []
        )

        XCTAssertEqual(sut.spentCentsToday(), 0)
        XCTAssertNil(sut.record(matching: "inv"))
    }

    func testReconcileSucceededClearsAndKeepsSpend() throws {
        XCTAssertNotNil(try sut.reserveBound(paymentHash: "inv", amountSats: 1000, enabled: true, thresholdUsd: 5, multiplier: 5, rates: rates))

        sut.reconcile(
            rows: [QuickPayReconcileRow(paymentId: "pid", invoicePaymentHash: "inv", isOutboundBolt11: true, status: .succeeded)],
            liveSubmittingHashes: []
        )

        XCTAssertEqual(sut.spentCentsToday(), 500)
        XCTAssertNil(sut.record(matching: "inv"))
    }

    func testReconcileAbsentOrPendingRetains() throws {
        XCTAssertNotNil(try sut.reserveBound(paymentHash: "inv", amountSats: 1000, enabled: true, thresholdUsd: 5, multiplier: 5, rates: rates))

        sut.reconcile(rows: [], liveSubmittingHashes: [])
        XCTAssertEqual(sut.spentCentsToday(), 500)
        XCTAssertNotNil(sut.record(matching: "inv"))

        sut.reconcile(
            rows: [QuickPayReconcileRow(paymentId: "pid", invoicePaymentHash: "inv", isOutboundBolt11: true, status: .pending)],
            liveSubmittingHashes: []
        )
        XCTAssertNotNil(sut.record(matching: "inv"))
    }

    func testReconcileNilLeavesLedgerUnchanged() throws {
        XCTAssertNotNil(try sut.reserveBound(paymentHash: "inv", amountSats: 1000, enabled: true, thresholdUsd: 5, multiplier: 5, rates: rates))

        sut.reconcile(rows: nil, liveSubmittingHashes: [])

        XCTAssertEqual(sut.spentCentsToday(), 500)
        XCTAssertNotNil(sut.record(matching: "inv"))
    }

    func testReconcileSkipsLiveSubmitting() throws {
        XCTAssertNotNil(try sut.reserveBound(paymentHash: "inv", amountSats: 1000, enabled: true, thresholdUsd: 5, multiplier: 5, rates: rates))

        sut.reconcile(
            rows: [QuickPayReconcileRow(paymentId: "pid", invoicePaymentHash: "inv", isOutboundBolt11: true, status: .failed)],
            liveSubmittingHashes: ["inv"]
        )

        XCTAssertEqual(sut.spentCentsToday(), 500)
        XCTAssertNotNil(sut.record(matching: "inv"))
    }

    func testAppCacheDataRoundTripsQuickPayLedger() throws {
        XCTAssertNotNil(try sut.reserveBound(paymentHash: "abc", amountSats: 1000, enabled: true, thresholdUsd: 5, multiplier: 5, rates: rates))
        sut.markSubmitted(invoicePaymentHash: "abc", paymentId: "pid")

        let encoded = try JSONEncoder().encode(
            AppCacheData(
                hasSeenContactsIntro: false,
                hasSeenProfileIntro: false,
                hasSeenNotificationsIntro: false,
                hasSeenQuickpayIntro: false,
                hasSeenShopIntro: false,
                hasSeenTransferToSavingsIntro: false,
                hasSeenWidgetsIntro: false,
                hasDismissedWidgetsOnboardingHint: false,
                appUpdateIgnoreTimestamp: 0,
                backupIgnoreTimestamp: 0,
                highBalanceIgnoreCount: 0,
                highBalanceIgnoreTimestamp: 0,
                dismissedSuggestions: [],
                lastUsedTags: [],
                quickPayLedger: sut.backupSnapshot()
            )
        )
        let cache = try JSONDecoder().decode(AppCacheData.self, from: encoded)
        let restored = try QuickPaySpendStore(defaults: XCTUnwrap(UserDefaults(suiteName: UUID().uuidString)), dayKey: { "2026-08-15" })
        restored.restoreFromBackup(ledger: cache.quickPayLedger)

        XCTAssertEqual(cache.quickPayLedger?.version, 1)
        XCTAssertEqual(restored.spentCentsToday(), 500)
        XCTAssertEqual(restored.record(matching: "abc")?.paymentId, "pid")
        XCTAssertEqual(restored.record(matching: "abc")?.phase, .submitted)
    }

    /// The backup is from before the payment went through, and the app can still run since.
    func testAPaymentStillCountsOnceItsBackupIsRestored() throws {
        XCTAssertNotNil(try sut.reserveBound(paymentHash: "abc", amountSats: 1000, enabled: true, thresholdUsd: 5, multiplier: 5, rates: rates))
        let backup = sut.backupSnapshot()
        let paid = QuickPayReconcileRow(paymentId: "abc", invoicePaymentHash: "abc", isOutboundBolt11: true, status: .succeeded)
        sut.reconcile(rows: [paid], liveSubmittingHashes: [])
        XCTAssertEqual(sut.spentCentsToday(), 500)

        let fresh = try QuickPaySpendStore(defaults: XCTUnwrap(UserDefaults(suiteName: UUID().uuidString)), dayKey: { "2026-08-15" })
        for (name, store) in [("the same", sut), ("a fresh", fresh)] as [(String, QuickPaySpendStore)] {
            store.restoreFromBackup(ledger: backup)
            store.reconcile(rows: [paid], liveSubmittingHashes: [])

            XCTAssertEqual(store.spentCentsToday(), 500, "\(name) store")
            XCTAssertNil(store.record(matching: "abc"), "\(name) store")
        }
    }

    func testAppCacheDataDecodesAndroidShapedMetadataWithLedger() throws {
        let json = """
        {
          "version": 1,
          "createdAt": 1,
          "tagMetadata": [],
          "cache": {
            "cachedRates": [],
            "paidOrders": {},
            "onchainAddress": "bc1keep",
            "deletedActivities": ["act-1"],
            "quickPayLedger": {
              "version": 1,
              "dayKey": "2026-08-15",
              "spentCents": 500,
              "records": [
                {
                  "id": "rec-android",
                  "amountCents": 500,
                  "dayKey": "2026-08-15",
                  "invoicePaymentHash": "inv-android",
                  "paymentId": "pid-android",
                  "phase": "submitted"
                }
              ]
            }
          }
        }
        """
        let payload = try JSONDecoder().decode(MetadataBackupV1.self, from: Data(json.utf8))
        XCTAssertTrue(payload.tagMetadata.isEmpty)
        XCTAssertFalse(payload.cache.hasSeenQuickpayIntro)
        XCTAssertEqual(payload.cache.dismissedSuggestions, [])
        XCTAssertEqual(payload.cache.quickPayLedger?.spentCents, 500)

        let restored = try QuickPaySpendStore(
            defaults: XCTUnwrap(UserDefaults(suiteName: UUID().uuidString)),
            dayKey: { "2026-08-15" }
        )
        restored.restoreFromBackup(ledger: payload.cache.quickPayLedger)
        XCTAssertEqual(restored.spentCentsToday(), 500)
        XCTAssertEqual(restored.record(matching: "inv-android")?.paymentId, "pid-android")
        XCTAssertEqual(restored.record(matching: "inv-android")?.phase, .submitted)
    }

    func testCanApplyIsTrueUnderThresholdAndCap() {
        XCTAssertTrue(
            sut.canApply(amountSats: 500, enabled: true, thresholdUsd: 5, multiplier: 5, rates: rates)
        )
    }

    func testZeroCentConversionAtFullCapDoesNotQuickPay() throws {
        for i in 0 ..< 5 {
            XCTAssertNotNil(try sut.reserveBound(paymentHash: "h\(i)", amountSats: 1000, enabled: true, thresholdUsd: 5, multiplier: 5, rates: rates))
        }

        XCTAssertFalse(
            sut.canApply(amountSats: 7, enabled: true, thresholdUsd: 5, multiplier: 5, rates: dustRates)
        )
        XCTAssertNil(try sut.reserveBound(paymentHash: "dust", amountSats: 7, enabled: true, thresholdUsd: 5, multiplier: 5, rates: dustRates))
    }

    func testZeroCentConversionReservesOneCent() throws {
        let reserved = try XCTUnwrap(
            sut.reserveBound(paymentHash: "dust", amountSats: 7, enabled: true, thresholdUsd: 5, multiplier: 5, rates: dustRates)
        )

        XCTAssertEqual(reserved.amountCents, 1)
        XCTAssertEqual(sut.spentCentsToday(), 1)
    }

    func testCanApplyIsFalseWhenDailyCapWouldBeExceeded() throws {
        XCTAssertNotNil(try sut.reserveBound(paymentHash: "a", amountSats: 1000, enabled: true, thresholdUsd: 5, multiplier: 1, rates: rates))

        XCTAssertFalse(
            sut.canApply(amountSats: 1000, enabled: true, thresholdUsd: 5, multiplier: 1, rates: rates)
        )
    }

    func testCanApplyIsFalseWhenDisabled() {
        XCTAssertFalse(
            sut.canApply(amountSats: 500, enabled: false, thresholdUsd: 5, multiplier: 5, rates: rates)
        )
    }

    func testCanApplyIsFalseForZeroAmount() {
        XCTAssertFalse(
            sut.canApply(amountSats: 0, enabled: true, thresholdUsd: 5, multiplier: 5, rates: rates)
        )
    }

    func testReserveBoundRejectsWhenDisabledWithoutConverting() throws {
        XCTAssertNil(try sut.reserveBound(paymentHash: "abc", amountSats: 500, enabled: false, thresholdUsd: 5, multiplier: 5, rates: missingRates))
        XCTAssertNil(sut.record(matching: "abc"))
        XCTAssertEqual(sut.spentCentsToday(), 0)
    }

    func testReserveBoundRejectsZeroAmount() throws {
        XCTAssertNil(try sut.reserveBound(paymentHash: "abc", amountSats: 0, enabled: true, thresholdUsd: 5, multiplier: 5, rates: rates))
        XCTAssertNil(sut.record(matching: "abc"))
        XCTAssertEqual(sut.spentCentsToday(), 0)
    }

    func testReserveBoundFailsWithConversionErrorWhenRatesAreUnavailable() {
        XCTAssertThrowsError(
            try sut.reserveBound(paymentHash: "abc", amountSats: 500, enabled: true, thresholdUsd: 5, multiplier: 5, rates: missingRates)
        ) { error in
            XCTAssertTrue(error is QuickPayConversionError)
        }
    }

    func testRecordSurvivesANewStoreInstance() throws {
        XCTAssertNotNil(try sut.reserveBound(paymentHash: "abc", amountSats: 1000, enabled: true, thresholdUsd: 5, multiplier: 5, rates: rates))

        let reloaded = QuickPaySpendStore(defaults: defaults, dayKey: { [unowned self] in currentDay })
        XCTAssertEqual(
            reloaded.signalCompletion(paymentId: nil, paymentHash: "abc", success: false),
            .settledFailure(invoicePaymentHash: "abc")
        )

        XCTAssertEqual(reloaded.spentCentsToday(), 0)
    }

    func testDropBoundClearsRecordAndKeepsSpend() throws {
        XCTAssertNotNil(try sut.reserveBound(paymentHash: "inv", amountSats: 1000, enabled: true, thresholdUsd: 5, multiplier: 5, rates: rates))

        sut.dropBound(paymentHash: "inv")

        XCTAssertEqual(sut.spentCentsToday(), 500)
        XCTAssertNil(sut.record(matching: "inv"))
    }

    func testPruneKeepsLiveHashesAcrossANewDay() throws {
        XCTAssertNotNil(try sut.reserveBound(paymentHash: "old", amountSats: 1000, enabled: true, thresholdUsd: 5, multiplier: 5, rates: rates))
        currentDay = "2026-08-16"

        XCTAssertNotNil(
            try sut.reserveBound(
                paymentHash: "new",
                amountSats: 200,
                enabled: true,
                thresholdUsd: 5,
                multiplier: 5,
                rates: rates,
                keepHashes: ["old"]
            )
        )

        XCTAssertNotNil(sut.record(matching: "old"))
        XCTAssertNotNil(sut.record(matching: "new"))
    }

    func testPruneDropsStaleHashesOnALaterReserve() throws {
        XCTAssertNotNil(try sut.reserveBound(paymentHash: "old", amountSats: 1000, enabled: true, thresholdUsd: 5, multiplier: 5, rates: rates))
        currentDay = "2026-08-16"

        XCTAssertNotNil(try sut.reserveBound(paymentHash: "new", amountSats: 200, enabled: true, thresholdUsd: 5, multiplier: 5, rates: rates))

        XCTAssertNil(sut.record(matching: "old"))
        XCTAssertNotNil(sut.record(matching: "new"))
    }

    func testReconcileFailedKeepsUnattributedSubmittingRecord() throws {
        XCTAssertNotNil(try sut.reserveBound(paymentHash: "inv", amountSats: 1000, enabled: true, thresholdUsd: 5, multiplier: 5, rates: rates))

        sut.reconcile(
            rows: [QuickPayReconcileRow(paymentId: "pid", invoicePaymentHash: "inv", isOutboundBolt11: true, status: .failed)],
            liveSubmittingHashes: []
        ) { _, _ in
            false
        }

        XCTAssertEqual(sut.spentCentsToday(), 500)
        XCTAssertNotNil(sut.record(matching: "inv"))
    }
}
