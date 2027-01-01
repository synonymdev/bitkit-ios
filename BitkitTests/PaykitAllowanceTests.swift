@testable import Bitkit
import Foundation
import LDKNode
import Paykit
import XCTest

final class PaykitAllowanceTests: XCTestCase {
    private typealias Fixtures = PaykitAllowanceFixtures

    // MARK: Terms and records

    func testAllowanceStateBackupKeepsLabelsAndJournalInTheSharedFormat() throws {
        let requestId = PaykitPaymentRequest.ID(paymentRequestId: "req-1", counterparty: Fixtures.counterpartyKey)
        let state = try PaykitAllowanceLocalState(
            groups: [.init(
                id: "group-1",
                counterparty: Fixtures.counterpartyKey,
                limits: PaykitAllowanceLimits(
                    perPaymentUsd: XCTUnwrap(Decimal(string: "4.99")),
                    monthlyUsd: 50,
                    perPaymentSats: 4990,
                    monthlySats: 50000
                ),
                allowanceIds: [Fixtures.walletAllowanceId],
                createdAt: Fixtures.now
            )],
            journal: [.init(
                attemptId: "attempt-1",
                isAutomatic: true,
                requestId: requestId,
                allowanceId: Fixtures.walletAllowanceId,
                amountSats: 1000,
                paymentEndpointIdentifier: Fixtures.lightningIdentifier,
                paymentHash: String(repeating: "a", count: 64),
                onchainAddress: nil,
                transactionId: nil,
                stage: .sent,
                createdAt: Fixtures.now,
                paymentListVersion: 7,
                previousPaymentListVersion: 6
            )],
            presentedProposalIds: ["presented"],
            unannouncedOfferIds: ["unannounced"],
            notifiedRequestIds: ["notified"],
            lastTrustedTime: Fixtures.now,
            ledgerRevisionFloor: 12,
            automaticSpends: [.init(
                attemptId: "attempt-1",
                counterparty: Fixtures.counterpartyKey,
                allowanceId: Fixtures.walletAllowanceId,
                amountSats: 1000,
                admittedAt: Fixtures.now
            )],
            endedAllowanceIds: ["\(Fixtures.counterpartyKey)/ended"]
        )

        let data = try JSONEncoder().encode(PaykitAllowanceStateBackup(state))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let group = try XCTUnwrap((json["groups"] as? [[String: Any]])?.first)
        let limits = try XCTUnwrap(group["limits"] as? [String: Any])
        XCTAssertEqual(limits["perPaymentUsd"] as? String, "4.99")
        XCTAssertEqual(limits["monthlySats"] as? Int, 50000)
        XCTAssertEqual(group["createdAt"] as? String, "2026-09-24T12:00:00.000Z")
        let entry = try XCTUnwrap((json["journal"] as? [[String: Any]])?.first)
        XCTAssertEqual(entry["stage"] as? String, "sent")
        XCTAssertEqual(entry["paymentListVersion"] as? Int, 7)
        XCTAssertEqual((entry["requestId"] as? [String: Any])?["paymentRequestId"] as? String, "req-1")
        XCTAssertEqual(json["lastTrustedTime"] as? String, "2026-09-24T12:00:00.000Z")
        XCTAssertTrue(entry["onchainAddress"] is NSNull, "Android requires every key, so an absent value is written as null")
        XCTAssertTrue(entry["transactionId"] is NSNull)
        XCTAssertEqual(json["ledgerRevisionFloor"] as? Int, 12)
        let spend = try XCTUnwrap((json["automaticSpends"] as? [[String: Any]])?.first)
        XCTAssertEqual(spend["admittedAt"] as? String, "2026-09-24T12:00:00.000Z")
        XCTAssertEqual(spend["amountSats"] as? Int, 1000)
        XCTAssertEqual(json["endedAllowanceIds"] as? [String], ["\(Fixtures.counterpartyKey)/ended"])

        let restored = try JSONDecoder().decode(PaykitAllowanceStateBackup.self, from: data).restored()
        XCTAssertEqual(restored, state)
    }

    func testAManualPaymentJournalEntryWritesItsMissingAllowanceAsNull() throws {
        var state = PaykitAllowanceLocalState()
        state.journal = [.init(
            attemptId: "manual-1",
            isAutomatic: false,
            requestId: PaykitPaymentRequest.ID(paymentRequestId: "req-1", counterparty: Fixtures.counterpartyKey),
            allowanceId: nil,
            amountSats: 1000,
            paymentEndpointIdentifier: Fixtures.lightningIdentifier,
            paymentHash: nil,
            onchainAddress: nil,
            transactionId: nil,
            stage: .submitted,
            createdAt: Fixtures.now
        )]

        let data = try JSONEncoder().encode(PaykitAllowanceStateBackup(state))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let entry = try XCTUnwrap((json["journal"] as? [[String: Any]])?.first)

        for key in ["allowanceId", "paymentHash", "onchainAddress", "transactionId", "paymentListVersion", "previousPaymentListVersion"] {
            XCTAssertTrue(entry[key] is NSNull, "\(key) is written as null for Android")
        }
        XCTAssertTrue(json["lastTrustedTime"] is NSNull)
    }

    func testStateSavedBeforeTheAutomaticPaymentChecksStillDecodes() throws {
        let earlier = PaykitAllowanceLocalState(
            groups: [.init(
                id: "group-1",
                counterparty: Fixtures.counterpartyKey,
                limits: Fixtures.limits,
                allowanceIds: [Fixtures.walletAllowanceId],
                createdAt: Fixtures.now
            )],
            journal: [.init(
                attemptId: "attempt-1",
                isAutomatic: true,
                requestId: PaykitPaymentRequest.ID(paymentRequestId: "req-1", counterparty: Fixtures.counterpartyKey),
                allowanceId: Fixtures.walletAllowanceId,
                amountSats: 1000,
                paymentEndpointIdentifier: Fixtures.lightningIdentifier,
                paymentHash: "hash-1",
                stage: .sending,
                createdAt: Fixtures.now,
                paymentListVersion: 4,
                previousPaymentListVersion: 3
            )],
            presentedProposalIds: ["presented"],
            unannouncedOfferIds: ["contact/offer"],
            notifiedRequestIds: ["notified"],
            lastTrustedTime: Fixtures.now
        )
        var current = try JSONSerialization.jsonObject(with: JSONEncoder().encode(earlier)) as? [String: Any] ?? [:]
        for key in ["ledgerRevisionFloor", "automaticSpends", "endedAllowanceIds"] {
            current.removeValue(forKey: key)
        }
        let previous = try JSONSerialization.data(withJSONObject: current)

        let state = try JSONDecoder().decode(PaykitAllowanceLocalState.self, from: previous)
        let reloaded = try JSONDecoder().decode(PaykitAllowanceLocalState.self, from: JSONEncoder().encode(state))

        XCTAssertEqual(state, earlier)
        XCTAssertEqual(reloaded, earlier)
    }

    func testABackupWrittenBeforeTheAutomaticPaymentChecksStillRestores() throws {
        let state = PaykitAllowanceLocalState(notifiedRequestIds: ["notified"], ledgerRevisionFloor: 3, endedAllowanceIds: ["contact/a"])
        var current = try JSONSerialization.jsonObject(with: JSONEncoder().encode(PaykitAllowanceStateBackup(state))) as? [String: Any] ?? [:]
        for key in ["ledgerRevisionFloor", "automaticSpends", "endedAllowanceIds"] {
            current.removeValue(forKey: key)
        }
        let previous = try JSONSerialization.data(withJSONObject: current)

        let restored = try JSONDecoder().decode(PaykitAllowanceStateBackup.self, from: previous).restored()

        XCTAssertEqual(restored.notifiedRequestIds, ["notified"])
        XCTAssertNil(restored.ledgerRevisionFloor)
        XCTAssertTrue(restored.endedAllowanceIds.isEmpty)
    }

    func testARestoreWithoutTheLedgerDropsTheLedgerFloor() throws {
        try? Keychain.delete(key: .paykitAllowanceState)
        defer { try? Keychain.delete(key: .paykitAllowanceState) }
        let store = PaykitAllowanceKeychainStore()
        let backup = PaykitAllowanceStateBackups([
            Fixtures.identityKey: PaykitAllowanceStateBackup(
                PaykitAllowanceLocalState(ledgerRevisionFloor: 5, endedAllowanceIds: ["contact/ended"])
            ),
        ])

        store.restoreBackup(backup, keepsLedgerFloors: false)
        let withoutLedger = try store.load(identity: Fixtures.identityKey)
        store.restoreBackup(backup)
        let withLedger = try store.load(identity: Fixtures.identityKey)

        XCTAssertNil(withoutLedger.ledgerRevisionFloor)
        XCTAssertEqual(withoutLedger.endedAllowanceIds, ["contact/ended"])
        XCTAssertEqual(withLedger.ledgerRevisionFloor, 5)
    }

    func testRestoreNeverLowersTheAutomaticPaymentChecksAlreadyStored() {
        let spend = PaykitAllowanceLocalState.AutomaticSpend(
            attemptId: "attempt-1", counterparty: "contact", allowanceId: "allowance-1", amountSats: 1000, admittedAt: Fixtures.now
        )
        let restoredSpend = PaykitAllowanceLocalState.AutomaticSpend(
            attemptId: "attempt-2", counterparty: "contact", allowanceId: "allowance-1", amountSats: 1000, admittedAt: Fixtures.now
        )
        let stored = PaykitAllowanceLocalState(ledgerRevisionFloor: 9, automaticSpends: [spend], endedAllowanceIds: ["contact/allowance-1"])
        let restored = PaykitAllowanceLocalState(
            ledgerRevisionFloor: 4,
            automaticSpends: [restoredSpend, spend],
            endedAllowanceIds: ["contact/allowance-2"]
        )

        let merged = restored.withChecks(from: stored)

        XCTAssertEqual(merged.ledgerRevisionFloor, 9)
        XCTAssertEqual(merged.automaticSpends, [restoredSpend, spend])
        XCTAssertEqual(merged.endedAllowanceIds, ["contact/allowance-1", "contact/allowance-2"])
    }

    func testAnUnreadableAllowanceStateLeavesTheRestOfTheBackupReadable() throws {
        let json = Data(#"""
        {
          "subscriptions": {},
          "pendingProofs": [],
          "allowances": {
            "pubky-good": {"groups": [], "journal": [], "presentedProposalIds": [], "unannouncedOfferIds": [], "notifiedRequestIds": []},
            "pubky-bad": {"groups": [], "journal": [{"stage": "teleported"}]}
          }
        }
        """#.utf8)

        let backup = try JSONDecoder().decode(PaykitPaymentStateBackup.self, from: json)

        XCTAssertEqual(backup.allowances.map { Array($0.byIdentity.keys) }, ["pubky-good"])
    }

    func testTermsCarryPerPaymentRangeAnchoredUtcMonthAndAllowlist() throws {
        let monthAnchor = PaykitAllowanceTime.monthStart(containing: Fixtures.now)
        let allowlist = [Fixtures.lightningIdentifier, Fixtures.onchainIdentifier]

        let terms = try Fixtures.limits.terms(monthAnchor: monthAnchor, allowedPaymentEndpointIdentifiers: allowlist)

        XCTAssertEqual(terms.asset(), PaykitIssuerInterop.bitcoinAsset)
        let perPayment = try XCTUnwrap(terms.perPaymentAmount())
        XCTAssertEqual(perPayment.minimum(), "0")
        XCTAssertEqual(perPayment.maximum(), "0.00005")
        XCTAssertEqual(terms.periodLimits().count, 1)
        let monthly = try XCTUnwrap(terms.periodLimits().first)
        XCTAssertEqual(monthly.amountLimit(), "0.0005")
        XCTAssertNil(monthly.paymentCountLimit())
        XCTAssertEqual(monthly.period().kind(), "anchored")
        XCTAssertEqual(monthly.period().every(), 1)
        XCTAssertEqual(monthly.period().unit(), "month")
        XCTAssertTrue(PaykitAllowance.isMonthly(monthly.period()))
        XCTAssertEqual(monthly.period().anchor(), "2026-09-01T00:00:00.000Z")
        XCTAssertEqual(monthly.period().anchor().flatMap(PaykitAllowanceTime.parse), Fixtures.septemberAnchor)
        XCTAssertNil(terms.lifetimeAmountLimit())
        XCTAssertNil(terms.activeFrom())
        XCTAssertNil(terms.expiresAt())
        XCTAssertEqual(terms.allowedPaymentEndpointIdentifiers(), allowlist)
    }

    func testRecordReadsBackSatsAnchorRoleAndAllowlist() throws {
        let allowlist = [Fixtures.lightningIdentifier, Fixtures.onchainIdentifier]
        let terms = try Fixtures.limits.terms(monthAnchor: Fixtures.septemberAnchor, allowedPaymentEndpointIdentifiers: allowlist)
        let record = Fixtures.record(state: .proposed, terms: terms, proposedByMe: true)

        let allowance = try XCTUnwrap(PaykitAllowance(record: record))

        XCTAssertEqual(allowance.counterparty, Fixtures.counterpartyKey)
        XCTAssertEqual(allowance.allowanceId, Fixtures.walletAllowanceId)
        XCTAssertEqual(allowance.role, .allower)
        XCTAssertTrue(allowance.isAllower)
        XCTAssertTrue(allowance.isProposedByMe)
        XCTAssertEqual(allowance.lifecycleState, .proposed)
        XCTAssertEqual(allowance.perPaymentMaxSats, 5000)
        XCTAssertEqual(allowance.monthlyLimitSats, 50000)
        XCTAssertEqual(allowance.monthlyAnchor, Fixtures.septemberAnchor)
        XCTAssertNil(allowance.activeFrom)
        XCTAssertNil(allowance.expiresAt)
        XCTAssertEqual(allowance.allowedPaymentEndpointIdentifiers, allowlist)
        XCTAssertEqual(allowance.lastEventAt, Fixtures.utc("2026-09-02T10:00:00Z"))

        let receivedRecord = Fixtures.record(localRole: .allowee, state: .proposed, terms: terms, proposedByMe: false)
        let received = try XCTUnwrap(PaykitAllowance(record: receivedRecord))
        XCTAssertEqual(received.role, .allowee)
        XCTAssertFalse(received.isAllower)
        XCTAssertFalse(received.isProposedByMe)
        XCTAssertTrue(received.isAnswerable)
    }

    func testRecordWithoutUsableRoleOrTermsIsSkipped() throws {
        let terms = try Fixtures.standardTerms()

        XCTAssertNil(PaykitAllowance(record: Fixtures.record(localRole: nil, terms: terms)))
        XCTAssertNil(PaykitAllowance(record: Fixtures.record(localRole: .unknown, terms: terms)))
        XCTAssertNil(PaykitAllowance(record: Fixtures.record(terms: nil)))
    }

    func testRecordFlagsLimitsBitkitDoesNotCheckItself() throws {
        func hasUncheckedLimits(_ terms: Paykit.AllowanceTerms, localRole: Paykit.AllowanceLocalRole = .allower) throws -> Bool {
            try XCTUnwrap(PaykitAllowance(record: Fixtures.record(localRole: localRole, terms: terms))).hasUncheckedLimits
        }

        XCTAssertFalse(try hasUncheckedLimits(Fixtures.standardTerms()), "Bitkit's own terms pay automatically")
        XCTAssertFalse(try hasUncheckedLimits(Fixtures.customTerms()))
        XCTAssertTrue(try hasUncheckedLimits(Fixtures.customTerms(lifetimeAmountLimit: "0.001")))
        XCTAssertTrue(try hasUncheckedLimits(Fixtures.customTerms(monthlyPaymentCountLimit: 3)))
        XCTAssertTrue(try hasUncheckedLimits(Fixtures.customTerms(otherPeriodLimits: [Fixtures.weeklyLimit()])))
        let secondMonthly = try Paykit.AllowancePeriodLimit(
            amountLimit: "0.0001",
            paymentCountLimit: nil,
            period: Paykit.AllowancePeriod(kind: "anchored", every: 1, unit: "month", anchor: "2026-09-15T00:00:00Z")
        )
        XCTAssertTrue(try hasUncheckedLimits(Fixtures.customTerms(otherPeriodLimits: [secondMonthly])))
        XCTAssertTrue(try hasUncheckedLimits(Fixtures.customTerms(lifetimeAmountLimit: "0.001"), localRole: .allowee))
    }

    func testTheWalletRestorePauseStaysUntilItIsCleared() throws {
        try? Keychain.delete(key: .paykitAllowancesPausedAfterRestore)
        try? Keychain.delete(key: .paykitAllowanceState)
        defer {
            try? Keychain.delete(key: .paykitAllowancesPausedAfterRestore)
            try? Keychain.delete(key: .paykitAllowanceState)
        }
        let notPaused = try PaykitAllowanceKeychainStore().isPausedAfterRestore()

        try PaykitAllowanceKeychainStore().setPausedAfterRestore(true)
        PaykitAllowanceKeychainStore().restoreBackup(PaykitAllowanceStateBackups([
            Fixtures.identityKey: PaykitAllowanceStateBackup(PaykitAllowanceLocalState(ledgerRevisionFloor: 5)),
        ]))
        let pausedAfterReload = try PaykitAllowanceKeychainStore().isPausedAfterRestore()
        try PaykitAllowanceKeychainStore().setPausedAfterRestore(false)
        let resumed = try PaykitAllowanceKeychainStore().isPausedAfterRestore()

        XCTAssertFalse(notPaused)
        XCTAssertTrue(pausedAfterReload)
        XCTAssertFalse(resumed)
    }

    func testStatusMapsEveryLifecycleState() throws {
        func status(
            _ state: Paykit.AllowanceLifecycleState,
            proposedByMe: Bool = true,
            terms: Paykit.AllowanceTerms? = nil,
            at date: Date = PaykitAllowanceFixtures.now
        ) throws -> PaykitAllowance.Status {
            let resolvedTerms = try terms ?? Fixtures.standardTerms()
            let record = Fixtures.record(state: state, terms: resolvedTerms, proposedByMe: proposedByMe)
            return try XCTUnwrap(PaykitAllowance(record: record)).status(at: date)
        }

        XCTAssertEqual(try status(.proposed, proposedByMe: true), .awaitingAnswer)
        XCTAssertEqual(try status(.proposed, proposedByMe: false), .awaitingMyAnswer)
        XCTAssertEqual(try status(.accepted), .active)
        XCTAssertEqual(try status(.rejected), .declined)
        XCTAssertEqual(try status(.ended), .ended)
        XCTAssertEqual(try status(.conflicted), .conflicted)
        XCTAssertEqual(try status(.unknown), .conflicted)

        let expiry = Fixtures.utc("2026-09-20T00:00:00Z")
        let expiring = try Fixtures.customTerms(expiresAt: expiry)
        XCTAssertEqual(try status(.accepted, terms: expiring, at: expiry.addingTimeInterval(-1)), .active)
        XCTAssertEqual(try status(.accepted, terms: expiring, at: expiry), .expired)
        XCTAssertEqual(try status(.accepted, terms: expiring, at: Fixtures.now), .expired)

        let start = Fixtures.utc("2026-10-01T00:00:00Z")
        let scheduled = try Fixtures.customTerms(activeFrom: start)
        XCTAssertEqual(try status(.accepted, terms: scheduled, at: Fixtures.now), .notYetActive)
        XCTAssertEqual(try status(.accepted, terms: scheduled, at: start), .active)
    }

    func testSatsFromBitcoinAmountReadsTheZeroMinimum() {
        XCTAssertEqual(PaykitAllowance.sats(fromBitcoinAmount: "0"), 0)
        XCTAssertEqual(PaykitAllowance.sats(fromBitcoinAmount: "0.00000000"), 0)
        XCTAssertEqual(PaykitAllowance.sats(fromBitcoinAmount: "0.00005"), 5000)
        XCTAssertEqual(PaykitAllowance.sats(fromBitcoinAmount: "0.0005"), 50000)
        XCTAssertNil(PaykitAllowance.sats(fromBitcoinAmount: "abc"))
    }

    // MARK: Monthly window

    func testMonthStartUsesTheUtcCalendarMonth() {
        XCTAssertEqual(PaykitAllowanceTime.monthStart(containing: Fixtures.now), Fixtures.septemberAnchor)
        XCTAssertEqual(PaykitAllowanceTime.monthStart(containing: Fixtures.utc("2026-10-01T01:00:00+02:00")), Fixtures.septemberAnchor)
        XCTAssertEqual(
            PaykitAllowanceTime.monthStart(containing: Fixtures.utc("2026-09-30T23:30:00-02:00")),
            Fixtures.utc("2026-10-01T00:00:00Z")
        )
    }

    func testMonthlyWindowFromFirstOfMonthAnchor() {
        let anchor = Fixtures.septemberAnchor
        let cases: [(date: String, start: String, end: String)] = [
            ("2026-09-01T00:00:00Z", "2026-09-01T00:00:00Z", "2026-10-01T00:00:00Z"),
            ("2026-09-24T12:00:00Z", "2026-09-01T00:00:00Z", "2026-10-01T00:00:00Z"),
            ("2026-09-30T23:59:59Z", "2026-09-01T00:00:00Z", "2026-10-01T00:00:00Z"),
            ("2026-10-01T00:00:00Z", "2026-10-01T00:00:00Z", "2026-11-01T00:00:00Z"),
            ("2026-12-31T23:59:59Z", "2026-12-01T00:00:00Z", "2027-01-01T00:00:00Z"),
            ("2027-02-10T08:00:00Z", "2027-02-01T00:00:00Z", "2027-03-01T00:00:00Z"),
            ("2026-08-31T23:59:59Z", "2026-08-01T00:00:00Z", "2026-09-01T00:00:00Z"),
            ("2026-07-15T12:00:00Z", "2026-07-01T00:00:00Z", "2026-08-01T00:00:00Z"),
        ]

        for testCase in cases {
            let window = PaykitAllowanceTime.monthlyWindow(anchor: anchor, containing: Fixtures.utc(testCase.date))
            XCTAssertEqual(window.start, Fixtures.utc(testCase.start), "start for \(testCase.date)")
            XCTAssertEqual(window.end, Fixtures.utc(testCase.end), "end for \(testCase.date)")
        }
    }

    func testMonthlyWindowClampsJanuaryThirtyFirstAnchorInFebruary() {
        let anchor = Fixtures.utc("2026-01-31T12:30:00Z")

        let midFebruary = PaykitAllowanceTime.monthlyWindow(anchor: anchor, containing: Fixtures.utc("2026-02-15T00:00:00Z"))
        XCTAssertEqual(midFebruary.start, anchor)
        XCTAssertEqual(midFebruary.end, Fixtures.utc("2026-02-28T12:30:00Z"))

        let lateFebruary = PaykitAllowanceTime.monthlyWindow(anchor: anchor, containing: Fixtures.utc("2026-02-28T12:30:00Z"))
        XCTAssertEqual(lateFebruary.start, Fixtures.utc("2026-02-28T12:30:00Z"))
    }

    /// Vectors from paykit-lib `test_anchored_months_clamp_from_original_anchor`: every boundary is counted from the
    /// original anchor, so the window after a clamped February still ends on March 31.
    func testMonthlyWindowAfterClampedFebruaryMatchesPaykitAnchoredArithmetic() {
        let anchor = Fixtures.utc("2026-01-31T12:30:00Z")
        let vectors: [(date: String, start: String, end: String)] = [
            ("2026-02-28T12:30:00Z", "2026-02-28T12:30:00Z", "2026-03-31T12:30:00Z"),
            ("2026-03-30T12:30:00Z", "2026-02-28T12:30:00Z", "2026-03-31T12:30:00Z"),
            ("2025-12-01T00:00:00Z", "2025-11-30T12:30:00Z", "2025-12-31T12:30:00Z"),
        ]
        let marchAnchor = Fixtures.utc("2026-03-31T00:00:00Z")
        let beforeMarchAnchor = PaykitAllowanceTime.monthlyWindow(anchor: marchAnchor, containing: Fixtures.utc("2026-01-15T00:00:00Z"))
        let allowance = Fixtures.allowance(monthlyAnchor: anchor)
        let lateMarchAttempt = PaykitAllowanceCapacity.Attempt(
            attemptId: "late-march",
            counterparty: Fixtures.counterpartyKey,
            allowanceId: allowance.allowanceId,
            amountSats: 50000,
            admittedAt: Fixtures.utc("2026-03-29T09:00:00Z"),
            isLive: true
        )

        for vector in vectors {
            let window = PaykitAllowanceTime.monthlyWindow(anchor: anchor, containing: Fixtures.utc(vector.date))
            XCTAssertEqual(window.start, Fixtures.utc(vector.start), "start for \(vector.date)")
            XCTAssertEqual(window.end, Fixtures.utc(vector.end), "end for \(vector.date)")
        }
        XCTAssertEqual(beforeMarchAnchor.start, Fixtures.utc("2025-12-31T00:00:00Z"), "start before a March 31 anchor")
        XCTAssertEqual(beforeMarchAnchor.end, Fixtures.utc("2026-01-31T00:00:00Z"), "end before a March 31 anchor")
        XCTAssertFalse(
            PaykitAllowanceCapacity.fits(
                amountSats: 1000,
                allowance: allowance,
                attempts: [lateMarchAttempt],
                now: Fixtures.utc("2026-03-30T12:30:00Z")
            ),
            "A March 29 attempt at the cap must count on March 30"
        )
    }

    // MARK: Capacity

    func testCapacityFitsUnderTheCap() {
        let attempts = [Fixtures.capacityAttempt(sats: 20000, at: "2026-09-05T10:00:00Z")]

        XCTAssertEqual(Fixtures.usedSats(attempts), 20000)
        XCTAssertTrue(PaykitAllowanceCapacity.fits(amountSats: 5000, allowance: Fixtures.allowance(), attempts: attempts, now: Fixtures.now))
    }

    func testCapacityFitsExactlyAtTheCap() {
        let attempts = [
            Fixtures.capacityAttempt(sats: 20000, at: "2026-09-05T10:00:00Z"),
            Fixtures.capacityAttempt(sats: 25000, at: "2026-09-12T10:00:00Z"),
        ]

        XCTAssertTrue(PaykitAllowanceCapacity.fits(amountSats: 5000, allowance: Fixtures.allowance(), attempts: attempts, now: Fixtures.now))
    }

    func testCapacityRejectsOverTheMonthlyCap() {
        let attempts = [
            Fixtures.capacityAttempt(sats: 20000, at: "2026-09-05T10:00:00Z"),
            Fixtures.capacityAttempt(sats: 25000, at: "2026-09-12T10:00:00Z"),
        ]

        XCTAssertFalse(PaykitAllowanceCapacity.fits(amountSats: 5001, allowance: Fixtures.allowance(), attempts: attempts, now: Fixtures.now))
    }

    func testCapacityRejectsOverThePerPaymentMaximum() {
        let allowance = Fixtures.allowance()

        XCTAssertTrue(PaykitAllowanceCapacity.fits(amountSats: 5000, allowance: allowance, attempts: [], now: Fixtures.now))
        XCTAssertFalse(PaykitAllowanceCapacity.fits(amountSats: 5001, allowance: allowance, attempts: [], now: Fixtures.now))
    }

    func testCapacityIgnoresFailedAttempts() {
        let attempts = [
            Fixtures.capacityAttempt(sats: 45000, at: "2026-09-05T10:00:00Z", isLive: false),
            Fixtures.capacityAttempt(sats: 10000, at: "2026-09-12T10:00:00Z"),
        ]

        XCTAssertEqual(Fixtures.usedSats(attempts), 10000)
        XCTAssertTrue(PaykitAllowanceCapacity.fits(amountSats: 5000, allowance: Fixtures.allowance(), attempts: attempts, now: Fixtures.now))
    }

    func testCapacityIgnoresPreviousMonthAndOtherAllowanceAttempts() {
        let attempts = [
            Fixtures.capacityAttempt(sats: 50000, at: "2026-08-31T23:59:59Z"),
            Fixtures.capacityAttempt(allowanceId: Fixtures.otherAllowanceId, sats: 50000, at: "2026-09-10T10:00:00Z"),
            Fixtures.capacityAttempt(sats: 1000, at: "2026-09-01T00:00:00Z"),
        ]

        XCTAssertEqual(Fixtures.usedSats(attempts), 1000)
        XCTAssertTrue(PaykitAllowanceCapacity.fits(amountSats: 5000, allowance: Fixtures.allowance(), attempts: attempts, now: Fixtures.now))
    }

    /// One that nobody can settle blocks its own month only.
    func testAnOpenAttemptCountsUntilItsPeriodEnds() throws {
        let open = try Fixtures.attemptRecord(id: "open", amount: "0.0005", status: .unknown)
        let history = Fixtures.accountingState(occurrences: [Fixtures.occurrence(requestId: "req", attempts: [open])]).history
        let attempts = PaykitAllowanceCapacity.attempts(from: history)

        for (now, fits) in [(Fixtures.now, false), (Fixtures.utc("2026-10-01T00:00:00Z"), true)] {
            XCTAssertEqual(PaykitAllowanceCapacity.fits(amountSats: 1000, allowance: Fixtures.allowance(), attempts: attempts, now: now), fits)
        }
    }

    func testAnotherContactsAttemptsUnderTheSameIdNeverFillThisContactsCap() {
        let attempts = [
            Fixtures.capacityAttempt(counterparty: Fixtures.otherCounterpartyKey, sats: 45000, at: "2026-09-05T10:00:00Z"),
            Fixtures.capacityAttempt(sats: 1000, at: "2026-09-06T10:00:00Z"),
        ]

        XCTAssertEqual(Fixtures.usedSats(attempts), 1000)
        XCTAssertTrue(PaykitAllowanceCapacity.fits(amountSats: 5000, allowance: Fixtures.allowance(), attempts: attempts, now: Fixtures.now))
    }

    func testAllowerTermsWithADustPerPaymentMaximumAreDropped() throws {
        let terms = try Paykit.AllowanceTerms(
            asset: PaykitIssuerInterop.bitcoinAsset,
            perPaymentAmount: Paykit.AllowanceAmountRange(minimum: "0", maximum: "0.000000001"),
            periodLimits: [
                Paykit.AllowancePeriodLimit(
                    amountLimit: "0.0005",
                    paymentCountLimit: nil,
                    period: Paykit.AllowancePeriod(kind: "anchored", every: 1, unit: "month", anchor: "2026-09-01T00:00:00Z")
                ),
            ],
            lifetimeAmountLimit: nil,
            activeFrom: nil,
            expiresAt: nil,
            allowedPaymentEndpointIdentifiers: [Fixtures.lightningIdentifier]
        )

        XCTAssertNil(PaykitAllowance(record: Fixtures.record(terms: terms, proposedByMe: false)))
        XCTAssertNotNil(PaykitAllowance(record: Fixtures.record(localRole: .allowee, terms: terms, proposedByMe: false)))
    }

    func testAutomaticLightningRoutingFeeIsCappedAtOnePercent() {
        XCTAssertEqual(PaykitAllowanceLivePayer.routeParameters(amountSats: 1000).maxTotalRoutingFeeMsat, 10000)
        XCTAssertEqual(PaykitAllowanceLivePayer.routeParameters(amountSats: 1).maxTotalRoutingFeeMsat, 10)
    }

    func testCapacityWithoutBothCeilingsNeverFits() {
        XCTAssertFalse(PaykitAllowanceCapacity.fits(
            amountSats: 5000,
            allowance: Fixtures.allowance(monthlyLimitSats: nil),
            attempts: [],
            now: Fixtures.now
        ))
        XCTAssertFalse(PaykitAllowanceCapacity.fits(
            amountSats: 5000,
            allowance: Fixtures.allowance(perPaymentMaxSats: nil),
            attempts: [],
            now: Fixtures.now
        ))
        XCTAssertFalse(PaykitAllowanceCapacity.fits(
            amountSats: 5000,
            allowance: Fixtures.allowance(monthlyAnchor: nil),
            attempts: [],
            now: Fixtures.now
        ))
    }

    func testCapacityCountsTheLedgersAndThisWalletsOwnPaymentsTogether() {
        let ledger = [Fixtures.capacityAttempt(sats: 25000, at: "2026-09-05T10:00:00Z", attemptId: "a")]
        let local = [Fixtures.capacityAttempt(sats: 21000, at: "2026-09-12T10:00:00Z", attemptId: "b")]

        XCTAssertTrue(PaykitAllowanceCapacity.fits(
            amountSats: 4000,
            allowance: Fixtures.allowance(),
            attempts: ledger,
            now: Fixtures.now,
            localAttempts: local
        ))
        XCTAssertFalse(PaykitAllowanceCapacity.fits(
            amountSats: 4001,
            allowance: Fixtures.allowance(),
            attempts: ledger,
            now: Fixtures.now,
            localAttempts: local
        ))
    }

    func testCapacityCountsAPaymentBothSidesHoldOnce() {
        let ledger = [Fixtures.capacityAttempt(sats: 45000, at: "2026-09-05T10:00:00Z", attemptId: "a")]
        let local = [Fixtures.capacityAttempt(sats: 45000, at: "2026-09-05T10:00:00Z", attemptId: "a")]

        XCTAssertTrue(PaykitAllowanceCapacity.fits(
            amountSats: 5000,
            allowance: Fixtures.allowance(),
            attempts: ledger,
            now: Fixtures.now,
            localAttempts: local
        ))
    }

    func testASaveNeverReplacesStateThisBuildCannotRead() throws {
        let unreadable = Data(#"{"other":{"journal":[{"stage":"from-a-newer-build"}]}}"#.utf8)
        try Keychain.upsert(key: .paykitAllowanceState, data: unreadable)
        defer { try? Keychain.delete(key: .paykitAllowanceState) }

        XCTAssertThrowsError(try PaykitAllowanceKeychainStore().save(PaykitAllowanceLocalState(), identity: Fixtures.identityKey))
        XCTAssertEqual(try Keychain.load(key: .paykitAllowanceState), unreadable)
    }

    func testAttemptsFromHistoryKeepAutomaticAllowanceAttempts() throws {
        let history = try Paykit.AllowanceAccountingHistory(
            associations: [],
            occurrences: [
                Fixtures.occurrence(requestId: "req-1", attempts: [
                    Fixtures.attemptRecord(id: "failed", amount: "0.0001", admittedAt: "2026-09-02T10:00:00Z", status: .failed),
                    Fixtures.attemptRecord(id: "paid", amount: "0.0001", admittedAt: "2026-09-03T10:00:00Z", status: .succeeded),
                ]),
                Fixtures.occurrence(requestId: "req-2", attempts: [
                    Fixtures.attemptRecord(id: "manual", mode: .manual, allowanceId: nil, admittedAt: "2026-09-04T10:00:00Z", status: .succeeded),
                    Fixtures.attemptRecord(id: "unattributed", allowanceId: nil, admittedAt: "2026-09-04T11:00:00Z", status: .succeeded),
                    Fixtures.attemptRecord(id: "open", amount: "0.00002", admittedAt: "2026-09-05T10:00:00Z", status: .submitted),
                ]),
            ],
            watermarks: []
        )

        let attempts = PaykitAllowanceCapacity.attempts(from: history)

        XCTAssertEqual(attempts, [
            PaykitAllowanceCapacity.Attempt(
                attemptId: "failed",
                counterparty: Fixtures.counterpartyKey,
                allowanceId: Fixtures.walletAllowanceId,
                amountSats: 10000,
                admittedAt: Fixtures.utc("2026-09-02T10:00:00Z"),
                isLive: false
            ),
            PaykitAllowanceCapacity.Attempt(
                attemptId: "paid",
                counterparty: Fixtures.counterpartyKey,
                allowanceId: Fixtures.walletAllowanceId,
                amountSats: 10000,
                admittedAt: Fixtures.utc("2026-09-03T10:00:00Z"),
                isLive: true
            ),
            PaykitAllowanceCapacity.Attempt(
                attemptId: "open",
                counterparty: Fixtures.counterpartyKey,
                allowanceId: Fixtures.walletAllowanceId,
                amountSats: 2000,
                admittedAt: Fixtures.utc("2026-09-05T10:00:00Z"),
                isLive: true
            ),
        ])
    }

    // MARK: Trusted time vs subscription clock offset

    func testStatusAndCapacityUseInjectedTimeWhileSubscriptionClockIsOffset() throws {
        snapshotAppDefaults(SubscriptionClock.offsetDaysKey)
        UserDefaults.standard.set(365, forKey: SubscriptionClock.offsetDaysKey)
        try XCTSkipUnless(SubscriptionClock.offsetDays() == 365, "The subscription clock offset is unavailable in this build")
        let realNow = Date()
        XCTAssertGreaterThan(SubscriptionClock.subscriptionNow(), realNow.addingTimeInterval(364 * 24 * 60 * 60))

        let allowance = Fixtures.allowance(expiresAt: Fixtures.now.addingTimeInterval(30 * 24 * 60 * 60))
        XCTAssertEqual(allowance.status(at: Fixtures.now), .active)

        let attempts = [Fixtures.capacityAttempt(sats: 50000, at: "2026-09-10T10:00:00Z")]
        XCTAssertEqual(Fixtures.usedSats(attempts), 50000)
        XCTAssertFalse(PaykitAllowanceCapacity.fits(amountSats: 1, allowance: allowance, attempts: attempts, now: Fixtures.now))
    }

    // MARK: Grouping

    func testOnlyAReceivedProposalFromTheAllowerIsAnOffer() {
        typealias Fixtures = PaykitAllowanceFixtures
        let fromAllower = Fixtures.allowance(role: .allowee, state: .proposed, isProposedByMe: false)
        XCTAssertTrue(fromAllower.isOfferFromAllower)
        XCTAssertTrue(fromAllower.isAnswerable)

        let fromAllowee = Fixtures.allowance(role: .allower, state: .proposed, isProposedByMe: false)
        XCTAssertFalse(fromAllowee.isOfferFromAllower)
        XCTAssertTrue(fromAllowee.isAnswerable)

        XCTAssertFalse(Fixtures.allowance(role: .allower, state: .proposed, isProposedByMe: true).isOfferFromAllower)
        XCTAssertFalse(Fixtures.allowance(role: .allowee, state: .proposed, isProposedByMe: true).isOfferFromAllower)
        XCTAssertFalse(Fixtures.allowance(role: .allowee, state: .accepted, isProposedByMe: false).isOfferFromAllower)
    }

    func testEntryPrimaryIsTheGrantsAllowance() {
        let allowance = Fixtures.allowance(allowanceId: Fixtures.walletAllowanceId)

        let entry = PaykitAllowanceEntry(id: "group", allowances: [allowance], limits: Fixtures.limits)

        XCTAssertEqual(entry.primary.allowanceId, Fixtures.walletAllowanceId)
        XCTAssertEqual(entry.counterparty, Fixtures.counterpartyKey)
        XCTAssertEqual(entry.perPaymentMaxSats, 5000)
        XCTAssertEqual(entry.monthlyLimitSats, 50000)
        XCTAssertEqual(entry.limits, Fixtures.limits)
    }
}

/// Shared builders for the Allowance suites.
enum PaykitAllowanceFixtures {
    static let identityKey = "pubky\(String(repeating: "z", count: 52))"
    static let counterpartyKey = "pubky\(String(repeating: "y", count: 52))"
    static let otherCounterpartyKey = "pubky\(String(repeating: "x", count: 52))"
    static let walletAllowanceId = "30000000-0000-4000-8000-000000000000"
    static let otherAllowanceId = "20000000-0000-4000-8000-000000000000"
    static let lightningIdentifier = PublicPaykitService.MethodId.bitcoinLightningBolt11.rawValue
    static let onchainIdentifier = PublicPaykitService.MethodId.bitcoinOnchainP2wpkh.rawValue
    static let now = utc("2026-09-24T12:00:00Z")
    static let septemberAnchor = utc("2026-09-01T00:00:00Z")
    static let limits = PaykitAllowanceLimits(perPaymentUsd: 5, monthlyUsd: 50, perPaymentSats: 5000, monthlySats: 50000)

    static func utc(_ value: String) -> Date {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        guard let date = formatter.date(from: value) else {
            preconditionFailure("Invalid fixture timestamp \(value)")
        }
        return date
    }

    static func standardTerms() throws -> Paykit.AllowanceTerms {
        try limits.terms(monthAnchor: septemberAnchor, allowedPaymentEndpointIdentifiers: [lightningIdentifier])
    }

    static func customTerms(
        activeFrom: Date? = nil,
        expiresAt: Date? = nil,
        monthlyPaymentCountLimit: UInt64? = nil,
        otherPeriodLimits: [Paykit.AllowancePeriodLimit] = [],
        lifetimeAmountLimit: String? = nil
    ) throws -> Paykit.AllowanceTerms {
        try Paykit.AllowanceTerms(
            asset: PaykitIssuerInterop.bitcoinAsset,
            perPaymentAmount: Paykit.AllowanceAmountRange(minimum: "0", maximum: "0.00005"),
            periodLimits: [
                Paykit.AllowancePeriodLimit(
                    amountLimit: "0.0005",
                    paymentCountLimit: monthlyPaymentCountLimit,
                    period: Paykit.AllowancePeriod(kind: "anchored", every: 1, unit: "month", anchor: "2026-09-01T00:00:00Z")
                ),
            ] + otherPeriodLimits,
            lifetimeAmountLimit: lifetimeAmountLimit,
            activeFrom: activeFrom.map(PaykitAllowanceTime.format),
            expiresAt: expiresAt.map(PaykitAllowanceTime.format),
            allowedPaymentEndpointIdentifiers: [lightningIdentifier]
        )
    }

    static func record(
        allowanceId: String = walletAllowanceId,
        counterparty: String = counterpartyKey,
        localRole: Paykit.AllowanceLocalRole? = .allower,
        state: Paykit.AllowanceLifecycleState = .accepted,
        historyStatus: Paykit.AllowanceHistoryStatus = .consistent,
        terms: Paykit.AllowanceTerms?,
        proposedByMe: Bool = true,
        lastEventAt: String? = "2026-09-02T10:00:00Z"
    ) -> Paykit.AllowanceRecord {
        Paykit.AllowanceRecord(
            counterparty: counterparty,
            allowanceId: allowanceId,
            localRole: localRole,
            state: state,
            historyStatus: historyStatus,
            proposalEventId: "proposal-\(allowanceId)",
            terms: terms,
            proposalStreamItemId: proposedByMe ? nil : 1,
            proposalOutboundMessageId: proposedByMe ? 1 : nil,
            proposalOutboundStatus: nil,
            acceptanceEventId: nil,
            acceptanceOutboundStatus: nil,
            rejectionEventId: nil,
            rejectionOutboundStatus: nil,
            endEventId: nil,
            endOutboundStatus: nil,
            pendingCausalEventIds: [],
            conflictEventIds: [],
            lastStreamItemId: nil,
            lastOutboundMessageId: nil,
            lastOutboundStatus: nil,
            lastEventAt: lastEventAt,
            invalidReason: nil
        )
    }

    static func contact(publicKey: String = counterpartyKey) -> PubkyContact {
        PubkyContact(
            publicKey: publicKey,
            profile: PubkyProfile(publicKey: publicKey, name: "Alice", bio: "", imageUrl: nil, links: [], status: nil)
        )
    }

    static func linkedPeer(counterparty: String = counterpartyKey, state: Paykit.LinkedPeerState) -> Paykit.LinkedPeerRecord {
        Paykit.LinkedPeerRecord(
            counterparty: counterparty,
            state: state,
            lastSyncAt: nil,
            lastPrivateReceiveAt: nil,
            failureCount: 0,
            localRecoveryAttemptId: nil,
            localRecoveryMarkerCreatedAt: nil,
            localRecoveryMarkerLastError: nil,
            remoteRecoveryAttemptId: nil,
            remoteRecoveryMarkerObservedAt: nil
        )
    }

    static func allowance(
        allowanceId: String = walletAllowanceId,
        counterparty: String = counterpartyKey,
        role: PaykitAllowance.Role = .allower,
        state: Paykit.AllowanceLifecycleState = .accepted,
        perPaymentMaxSats: UInt64? = 5000,
        monthlyLimitSats: UInt64? = 50000,
        monthlyAnchor: Date? = septemberAnchor,
        expiresAt: Date? = nil,
        isProposedByMe: Bool? = nil,
        hasUncheckedLimits: Bool = false
    ) -> PaykitAllowance {
        PaykitAllowance(
            id: PaykitAllowance.ID(counterparty: counterparty, allowanceId: allowanceId),
            role: role,
            lifecycleState: state,
            isProposedByMe: isProposedByMe ?? (role == .allower),
            perPaymentMaxSats: perPaymentMaxSats,
            monthlyLimitSats: monthlyLimitSats,
            monthlyAnchor: monthlyAnchor,
            expiresAt: expiresAt,
            allowedPaymentEndpointIdentifiers: [lightningIdentifier],
            hasUncheckedLimits: hasUncheckedLimits
        )
    }

    static func weeklyLimit() throws -> Paykit.AllowancePeriodLimit {
        try Paykit.AllowancePeriodLimit(
            amountLimit: "0.0001",
            paymentCountLimit: nil,
            period: Paykit.AllowancePeriod(kind: "anchored", every: 1, unit: "week", anchor: "2026-09-01T00:00:00Z")
        )
    }

    static func capacityAttempt(
        allowanceId: String = walletAllowanceId,
        counterparty: String = counterpartyKey,
        sats: UInt64,
        at timestamp: String,
        isLive: Bool = true,
        attemptId: String = UUID().uuidString
    ) -> PaykitAllowanceCapacity.Attempt {
        PaykitAllowanceCapacity.Attempt(
            attemptId: attemptId,
            counterparty: counterparty,
            allowanceId: allowanceId,
            amountSats: sats,
            admittedAt: utc(timestamp),
            isLive: isLive
        )
    }

    static func usedSats(_ attempts: [PaykitAllowanceCapacity.Attempt]) -> UInt64 {
        PaykitAllowanceCapacity.usedSats(
            counterparty: counterpartyKey, allowanceId: walletAllowanceId, attempts: attempts, anchor: septemberAnchor, now: now
        )
    }

    static func attemptRecord(
        id: String,
        mode: Paykit.PaymentExecutionMode = .automatic,
        allowanceId: String? = walletAllowanceId,
        amount: String = "0.00001",
        admittedAt: String = "2026-09-24T12:00:00Z",
        status: Paykit.PaymentExecutionStatus,
        epoch: String = "epoch-1"
    ) throws -> Paykit.PaymentAttemptRecord {
        try Paykit.PaymentAttemptRecord(
            attemptId: id,
            mode: mode,
            allowanceId: allowanceId,
            associationRevision: allowanceId == nil ? nil : 1,
            amount: Paykit.AccountingAmount(value: amount, asset: PaykitIssuerInterop.bitcoinAsset),
            admittedAt: admittedAt,
            status: status,
            epoch: epoch
        )
    }

    static func accountingScope(_ paymentRequestId: String) -> Paykit.PaymentAccountingScope {
        Paykit.PaymentAccountingScope(
            localPublicKey: identityKey,
            counterparty: counterpartyKey,
            paymentRequestId: paymentRequestId
        )
    }

    static func occurrence(
        requestId: String,
        attempts: [Paykit.PaymentAttemptRecord],
        allowanceId: String? = walletAllowanceId
    ) -> Paykit.PaymentOccurrenceRecord {
        Paykit.PaymentOccurrenceRecord(
            key: Paykit.PaymentOccurrenceKey(request: accountingScope(requestId), billingPeriod: nil),
            disposition: .automatic,
            allowanceId: allowanceId,
            associationRevision: allowanceId == nil ? nil : 1,
            attempts: attempts
        )
    }

    static func accountingState(
        revision: UInt64 = 1,
        epoch: String = "epoch-1",
        requiresReconciliation: Bool = false,
        occurrences: [Paykit.PaymentOccurrenceRecord] = []
    ) -> Paykit.AllowanceAccountingState {
        Paykit.AllowanceAccountingState(
            revision: revision,
            epoch: epoch,
            requiresReconciliation: requiresReconciliation,
            history: Paykit.AllowanceAccountingHistory(associations: [], occurrences: occurrences, watermarks: [])
        )
    }

    static func paymentRequest(
        id: String = "550e8400-e29b-41d4-a716-446655440001",
        counterparty: String = counterpartyKey,
        amount: String = "0.00001",
        asset: String = PaykitIssuerInterop.bitcoinAsset,
        conversion: Paykit.PaymentConversion? = nil,
        createdAt: String = "2026-09-24T11:00:00Z",
        acceptedEndpoints: [String] = [lightningIdentifier],
        paymentReference: String = "invoice-123"
    ) throws -> PaykitPaymentRequest {
        let record = try requestRecord(
            id: id, counterparty: counterparty, amount: amount, asset: asset, conversion: conversion, createdAt: createdAt,
            acceptedEndpoints: acceptedEndpoints, paymentReference: paymentReference
        )
        return try XCTUnwrap(PaykitPaymentRequest(record: record, now: now, network: .regtest))
    }

    /// The request of one billing period of a monthly subscription.
    static func subscriptionRequest(period: Paykit.BillingPeriod) throws -> PaykitPaymentRequest {
        let record = try requestRecord(state: .activeRecurring, recurrence: Paykit.PaymentRequestRecurrence(
            every: 1, unit: "month", startsAt: period.startsAt, anchor: period.startsAt, endsAt: nil
        ))
        return try PaykitPaymentRequest(
            subscription: XCTUnwrap(PaykitSubscription(record: record)), billingPeriod: XCTUnwrap(PaykitBillingPeriod(sdkPeriod: period)),
            lifecycleState: .activeRecurring
        )
    }

    private static func requestRecord(
        id: String = "550e8400-e29b-41d4-a716-446655440001",
        counterparty: String = counterpartyKey,
        state: Paykit.PaymentRequestLifecycleState = .proposed,
        amount: String = "0.00001",
        asset: String = PaykitIssuerInterop.bitcoinAsset,
        conversion: Paykit.PaymentConversion? = nil,
        recurrence: Paykit.PaymentRequestRecurrence? = nil,
        createdAt: String = "2026-09-24T11:00:00Z",
        acceptedEndpoints: [String] = [lightningIdentifier],
        paymentReference: String = "invoice-123"
    ) throws -> Paykit.PaymentRequestRecord {
        try Paykit.PaymentRequestRecord(
            counterparty: counterparty,
            paymentRequestId: id,
            localRole: .payer,
            state: state,
            proposalStreamItemId: 1,
            proposalOutboundMessageId: nil,
            proposalOutboundStatus: nil,
            proposalEventId: "650e8400-e29b-41d4-a716-446655440000",
            proposalAppId: "bitkit",
            proposalRecordedAt: nil,
            payerAppId: nil,
            executionClaimAppId: nil,
            terms: Paykit.PaymentRequestTerms(
                amount: Paykit.PaymentRequestAmount(value: amount, asset: asset),
                paymentReference: Paykit.PaymentReference(text: paymentReference),
                proposalExpiresAt: nil,
                recurrence: recurrence,
                acceptedPaymentEndpointIdentifiers: acceptedEndpoints,
                paymentEndpoints: nil,
                requiredAppId: "bitkit",
                conversion: conversion,
                paymentDeadline: nil,
                metadata: Paykit.PrivateJsonObject(text: "{}")
            ),
            acceptedEventId: nil,
            acceptedOutboundStatus: nil,
            acceptanceRecordedAt: nil,
            rejectedEventId: nil,
            rejectedOutboundStatus: nil,
            canceledEventId: nil,
            canceledOutboundStatus: nil,
            conversionQuotes: [],
            paymentProofs: [],
            lastStreamItemId: 1,
            lastOutboundMessageId: nil,
            lastOutboundStatus: nil,
            lastEventAt: createdAt,
            invalidReason: nil
        )
    }
}
