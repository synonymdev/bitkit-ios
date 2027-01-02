@testable import Bitkit
import Paykit
import UserNotifications
import XCTest

final class PaykitPushWakeTests: XCTestCase {
    private let identity = "pubky" + String(repeating: "y", count: 52)
    private let payee = "pubky" + String(repeating: "b", count: 52)
    private let now = Date(timeIntervalSince1970: 1_700_000_000)

    private func wake(
        name: String = "Alice", isLinkedFromRing: Bool = false, hasAllowances: Bool = true, includesUsdt: Bool = false
    ) -> PaykitPushWake {
        PaykitPushWake(context: PaykitPushContext(
            identity: identity, appId: Data([4]), includesUsdt: includesUsdt, names: [payee: name],
            request: PaykitPushContext.Text(title: "New Payment Request", body: "{name} requests a payment."),
            subscription: PaykitPushContext.Text(title: "New Subscription Request", body: "{name} proposes a subscription."),
            allowance: hasAllowances ? PaykitPushContext.Text(title: "New Allowance Request", body: "{name} asks for an allowance.") : nil,
            isLinkedFromRing: isLinkedFromRing
        ))
    }

    private func request(
        _ status: OneTimeRequestStatus = .open, hash: UInt8 = 1, amount: Amount = Amount(asset: PaykitBitcoin.asset, value: "0.000015")
    ) -> PaykitIncomingRequest {
        PaykitIncomingRequest(OneTimeRequest(
            id: RequestId(payee: Data(repeating: 3, count: 32), requestHash: Data(repeating: hash, count: 32)), record: Data([3]),
            amount: amount, paymentReference: "Private note", label: nil,
            proposalExpiresAtMs: 1_800_000_000_000, status: status, held: nil, manualOnly: false, divergent: false, receipt: nil
        ), payee: payee)
    }

    func testExpiryRevokesTheStoreAndDeliversOnlyTheQuietAlert() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let wake = wake()
        let store = try wake.store.open(in: directory)
        let delivery = NotificationDelivery()
        let content = UNMutableNotificationContent()
        content.title = "New notification"
        content.sound = .default
        let started = expectation(description: "Reading")
        let cancelled = expectation(description: "Cancelled")
        let delivered = expectation(description: "Delivered once")
        delivered.assertForOverFulfill = true
        delivery.prepare(content: content) { notification in
            XCTAssertTrue(store.isRevoked)
            XCTAssertEqual(notification.title, "New notification")
            XCTAssertEqual(notification.interruptionLevel, .passive)
            XCTAssertNil(notification.sound)
            delivered.fulfill()
        }
        delivery.start(wake) { _ in
            started.fulfill()
            do {
                try await Task.sleep(for: .seconds(30))
                XCTFail("The read outlived the notification")
            } catch is CancellationError {
                cancelled.fulfill()
            } catch {
                XCTFail("Unexpected error: \(error)")
            }
            return nil
        }
        await fulfillment(of: [started], timeout: 3)
        delivery.deliver()
        delivery.deliver { _ in XCTFail("A late read replaced the generic alert") }
        await fulfillment(of: [delivered, cancelled], timeout: 3)
    }

    func testRelayAlertAfterWithdrawalStaysQuietAndDoesNotRead() {
        let delivery = NotificationDelivery()
        let content = UNMutableNotificationContent()
        content.title = "New notification"
        content.sound = .default
        var calls = 0
        delivery.prepare(content: content) { result in
            calls += 1
            XCTAssertEqual(result.title, content.title)
            XCTAssertEqual(result.interruptionLevel, .passive)
            XCTAssertNil(result.sound)
            XCTAssertNil(result.userInfo[PaykitPushContext.requestKey])
        }
        delivery.start(nil) { _ in
            XCTFail("A withdrawn installation must not read the wallet")
            return nil
        }
        delivery.deliver()
        XCTAssertEqual(calls, 1)
    }

    func testLeavingClearsOnlyRequestAlertsAndBlockingChecksBothOwnerAndPeer() {
        let id = request().requestId
        for subject in [.request(id), .subscription(id), .allowance(record: id.requestHash, contact: id.payee)] as [PaykitPushSubject] {
            let info = [PaykitPushContext.identityKey: identity, PaykitPushContext.requestKey: subject.text]
            XCTAssertTrue(PaykitPushWake.shouldClear(info, identity: nil, blocked: []))
            XCTAssertFalse(PaykitPushWake.shouldClear(info, identity: payee, blocked: [id.payee]))
            XCTAssertFalse(PaykitPushWake.shouldClear(info, identity: identity, blocked: [Data(repeating: 4, count: 32)]))
            XCTAssertTrue(PaykitPushWake.shouldClear(info, identity: identity, blocked: [id.payee]))
            XCTAssertTrue(PaykitPushWake.shouldClear(info, identity: String(identity.dropFirst(5)), blocked: [id.payee]))
        }
        XCTAssertFalse(PaykitPushWake.shouldClear(["wake": "encrypted"], identity: nil, blocked: []))
    }

    func testOnlyTheAlertsOfTheIdentitysOwnSettledRequestsGo() {
        let (paid, open, blocked) = (request(.paid, hash: 1), request(hash: 2), request(.blocked, hash: 5))
        let others = [request(.cancelled, hash: 3), request(.expired, hash: 4)]
        let settled = PaykitPushContext.settled([paid, open, blocked] + others)
        XCTAssertEqual(settled, Set(([paid] + others).map { .request($0.requestId) }))
        func goes(_ request: PaykitIncomingRequest, for identity: String) -> Bool {
            let subject = PaykitPushSubject.request(request.requestId)
            let info = [PaykitPushContext.identityKey: self.identity, PaykitPushContext.requestKey: subject.text]
            return PaykitPushWake.subject(of: info, for: identity).map(settled.contains) == true
        }
        XCTAssertTrue(goes(paid, for: identity))
        XCTAssertFalse(goes(open, for: identity))
        XCTAssertFalse(goes(paid, for: payee))
        XCTAssertNil(PaykitPushWake.subject(of: ["wake": "encrypted"], for: identity))
    }

    func testOnlyTheRemindersOfASubscriptionThatEndedGo() {
        func subscription(_ hash: UInt8, _ status: RecurringRequestStatus) -> RecurringRequest {
            RecurringRequest(
                id: RequestId(payee: Data(repeating: 3, count: 32), requestHash: Data(repeating: hash, count: 32)), record: Data([hash]),
                amount: PaykitBitcoin.amount(sats: 1500), paymentReference: "Gym", proposalExpiresAtMs: nil, acceptanceCreatedAtMs: 1,
                status: status, recurrence: Recurrence(every: 1, unit: .day, anchor: 1, startsAt: 1, endsAt: nil), periods: []
            )
        }
        func reminder(_ hash: UInt8, at periodStart: UInt64) -> String {
            PaykitSubscriptionReminders.Reminder(requestHash: Data(repeating: hash, count: 32), periodStart: periodStart).id
        }
        let ended = PaykitPushWake.endedReminders(
            [reminder(1, at: 5), reminder(2, at: 5), reminder(2, at: 6), reminder(3, at: 5), "another"],
            subscriptions: [subscription(1, .subscribed), subscription(2, .cancelled)]
        )
        XCTAssertEqual(ended, [reminder(2, at: 5), reminder(2, at: 6)], "One that isn't listed says nothing")
    }

    func testOnlyTheExactRelayEnvelopeTriggersAWalletRead() {
        let alert = ["title": "New notification", "body": "Open the app to view."]
        let aps: [String: Any] = ["mutable-content": 1, "alert": alert]
        XCTAssertTrue(PaykitPushWake.isRelayAlert(["aps": aps]))
        XCTAssertFalse(PaykitPushWake.isRelayAlert(["aps": aps, "wake": "encrypted"]))
        XCTAssertFalse(PaykitPushWake.isRelayAlert(["aps": aps, "wake_fallback": [:]]))
        XCTAssertFalse(PaykitPushWake.isRelayAlert(["aps": ["alert": alert]]))
        XCTAssertFalse(PaykitPushWake.isRelayAlert(["aps": ["mutable-content": 1, "alert": ["title": "Other"]]]))
        XCTAssertFalse(PaykitPushWake.isRelayAlert(["aps": aps, PaykitPushContext.requestKey: "untrusted"]))
    }

    func testOnlyAnActiveInstallationMatchesIncludingRingWithoutALocalKey() {
        let wake = wake()
        var state = PaykitEnrollmentState(
            reference: Data([1]), clientKey: Data([2]), authSecret: Data([3]), appId: Data([4]), identity: identity
        )
        XCTAssertTrue(wake.matches(state) { self.identity })
        XCTAssertFalse(wake.matches(state) { self.payee })
        state.ringSession = "test"
        XCTAssertTrue(wake.matches(state) { XCTFail("Ring needs no local secret"); return nil })
        state.ringSessionEnded = true
        XCTAssertFalse(wake.matches(state) { self.identity })
        state.ringSessionEnded = nil
        state.awaitsFirstRead = true
        XCTAssertFalse(wake.matches(state) { nil })
        state.awaitsFirstRead = nil
        state.isRestoring = true
        XCTAssertFalse(wake.matches(state) { nil })
        state.isRestoring = nil
        state.removedAppId = state.appId
        XCTAssertFalse(wake.matches(state) { nil })
        state.appId = Data([5])
        XCTAssertFalse(wake.matches(state) { nil })
    }

    func testRingManagedWithoutASessionNeedsTheMatchingLocalIdentityAndNoRefusal() {
        let wake = wake()
        var state = PaykitEnrollmentState(
            reference: Data([1]), clientKey: Data([2]), authSecret: Data([3]), appId: Data([4]), identity: identity
        )
        state.isSignedElsewhere = true
        XCTAssertFalse(wake.matches(state) { nil })
        XCTAssertTrue(wake.matches(state) { self.identity })
        state.ringSessionEnded = true
        XCTAssertFalse(wake.matches(state) { self.payee })
        XCTAssertTrue(wake.matches(state) { self.identity })
        state.isSessionRefused = true
        XCTAssertFalse(wake.matches(state) { self.identity })
        state.isApprovedSinceRefusal = true
        XCTAssertTrue(wake.matches(state) { self.identity })
        state.removedAppId = state.appId
        XCTAssertFalse(wake.matches(state) { self.identity })
    }

    /// The end of the session Ring granted takes the context away too, so one that is there was written after the next sign-in.
    func testAnIdentitySignedInAgainWithTheKeyRingSharesNeedsNoLocalKey() {
        let wake = wake(isLinkedFromRing: true)
        var state = PaykitEnrollmentState(
            reference: Data([1]), clientKey: Data([2]), authSecret: Data([3]), appId: Data([4]), identity: identity
        )
        state.ringSessionEnded = true
        XCTAssertTrue(wake.matches(state) { nil })
        state.isSessionRefused = true
        XCTAssertFalse(wake.matches(state) { nil })
        state.isSessionRefused = nil
        state.identity = payee
        XCTAssertFalse(wake.matches(state) { nil })
    }

    func testNeverClaimsBlockedPaidUncertainStaleOrShownRequests() {
        let shown = request(hash: 2)
        let unavailable: [OneTimeRequestStatus] = [.blocked, .cancelled, .paid, .mayBePaid, .beingPaidHere, .held, .expired, .divergent]
        let requests = unavailable.map { request($0) } + [shown, request().shownBehind()]
        let content = UNMutableNotificationContent()
        content.body = "Generic alert"
        wake().present(PaykitWakeList(requests: requests), in: content, shown: PaykitPushShown(requests: [shown.id]), now: now) { _ in
            XCTFail("No eligible request")
            return nil
        }
        let later = Date(timeIntervalSince1970: 1_800_000_000)
        wake().present(PaykitWakeList(requests: [request()]), in: content, shown: PaykitPushShown(), now: later) { _ in
            XCTFail("Already expired at presentation")
            return nil
        }
        XCTAssertEqual(content.body, "Generic alert")
        XCTAssertTrue(content.userInfo.isEmpty)
    }

    func testOneClaimedRequestNamesOnlyTheLocalContactAndRoutesToItsId() {
        let first = request()
        let other = request(hash: 2)
        let list = PaykitWakeList(requests: [first, other])
        let content = UNMutableNotificationContent()
        wake().present(list, in: content, shown: PaykitPushShown(), now: now) { subjects in
            XCTAssertEqual(Set(subjects), [.request(first.requestId), .request(other.requestId)])
            return .request(other.requestId)
        }
        XCTAssertEqual(content.title, "New Payment Request")
        XCTAssertEqual(content.body, "Alice requests a payment.")
        XCTAssertEqual(content.userInfo[PaykitPushContext.requestKey] as? String, other.requestId.key)
        XCTAssertEqual(content.userInfo[PaykitPushContext.identityKey] as? String, identity)
        XCTAssertEqual(content.userInfo.count, 2)
        let duplicate = UNMutableNotificationContent()
        wake().present(list, in: duplicate, shown: PaykitPushShown(), now: now) { _ in nil }
        XCTAssertTrue(duplicate.userInfo.isEmpty)
        XCTAssertTrue(duplicate.body.isEmpty)
    }

    func testARequestHasAnAlertForEveryAmountTheAppShows() {
        let cases: [(asset: String, value: String, includesUsdt: Bool, isNamed: Bool)] = [
            ("btc", "0.0000000015", false, true), ("usd", "5", false, true),
            ("usdt", "5.5", true, true), ("usdt", "5.5", false, false), ("points", "5", true, false),
        ]
        for (asset, value, includesUsdt, isNamed) in cases {
            let content = UNMutableNotificationContent()
            let list = PaykitWakeList(requests: [request(amount: Amount(asset: asset, value: value))])
            wake(includesUsdt: includesUsdt).present(list, in: content, shown: PaykitPushShown(), now: now) { $0.first }
            XCTAssertEqual(content.title == "New Payment Request", isNamed, "\(value) \(asset), USDT: \(includesUsdt)")
        }
    }

    private func subscription(
        _ status: RecurringRequestStatus = .open, hash: UInt8 = 1, expiresAt: Date? = nil, endsAt: Date? = nil,
        amount: Amount = Amount(asset: PaykitBitcoin.asset, value: "0.000015")
    ) -> PaykitPushOffer? {
        PaykitPushOffer(RecurringRequest(
            id: RequestId(payee: Data(repeating: 3, count: 32), requestHash: Data(repeating: hash, count: 32)),
            amount: amount, paymentReference: "Private note", proposalExpiresAtMs: expiresAt?.paykitMs,
            acceptanceCreatedAtMs: nil, status: status,
            recurrence: Recurrence(every: 1, unit: .month, anchor: 1, startsAt: 1, endsAt: endsAt?.paykitMs)
        ), contact: payee)
    }

    private func allowance(
        _ status: AllowanceStatus = .proposed, record: UInt8 = 1, role: AllowanceRole = .allower, proposedHere: Bool = false,
        hasBitkitTerms: Bool = true
    ) -> PaykitPushOffer? {
        var terms = PaykitWalletAllowances.terms(perPaymentSats: 5000, monthlySats: 50000)
        terms.lifetimeAmountLimit = hasBitkitTerms ? nil : PaykitBitcoin.amount(sats: 1)
        return PaykitPushOffer(AllowanceView(
            record: Data(repeating: record, count: 32), counterparty: Data(repeating: 3, count: 32), role: role, proposedHere: proposedHere,
            terms: terms, status: status, consented: false
        ), contact: payee)
    }

    func testANewOfferIsNamedOnceByItsContactWithoutItsAmountOrNote() throws {
        let cases = try [
            (offer: XCTUnwrap(subscription()), title: "New Subscription Request", body: "Alice proposes a subscription."),
            (offer: XCTUnwrap(allowance()), title: "New Allowance Request", body: "Alice asks for an allowance."),
        ]
        let list = PaykitWakeList(requests: [], offers: cases.map(\.offer))
        var claimed = Set<PaykitPushSubject>()
        func named() -> UNMutableNotificationContent {
            let content = UNMutableNotificationContent()
            wake().present(list, in: content, shown: PaykitPushShown(), now: now) { $0.first { claimed.insert($0).inserted } }
            return content
        }
        for (offer, title, body) in cases {
            let content = named()
            XCTAssertEqual(content.title, title)
            XCTAssertEqual(content.body, body)
            XCTAssertEqual(content.interruptionLevel, .active)
            XCTAssertNotNil(content.sound)
            XCTAssertEqual(PaykitPushWake.subject(of: content.userInfo, for: identity), offer.subject)
            XCTAssertEqual(content.userInfo.count, 2)
            XCTAssertEqual(AppDelegate.foregroundPresentationOptions(for: content.userInfo), [])
        }
        XCTAssertTrue(named().userInfo.isEmpty, "Each only once")
    }

    func testARequestIsNamedBeforeAnOfferAndNoAllowanceWhileTheyAreOff() throws {
        let (asked, request) = try (XCTUnwrap(allowance()).subject, PaykitPushSubject.request(request().requestId))
        let list = try PaykitWakeList(requests: [self.request()], offers: [XCTUnwrap(allowance()), XCTUnwrap(subscription())])
        for hasAllowances in [true, false] {
            let content = UNMutableNotificationContent()
            wake(hasAllowances: hasAllowances).present(list, in: content, shown: PaykitPushShown(), now: now) { subjects in
                XCTAssertEqual(subjects, [request, list.offers[1].subject] + (hasAllowances ? [asked] : []))
                return subjects.first
            }
            XCTAssertEqual(content.title, "New Payment Request")
        }
    }

    func testNoAlertNamesAnOfferThatOpenedBeforeOrWaitsForNoAnswer() throws {
        let answered: [RecurringRequestStatus] = [
            .subscribed, .beingPaidHere, .beingHandledByOtherWallet, .mayBePaid, .paid, .ended, .rejected, .cancelled, .expired,
        ]
        let ended: [AllowanceStatus] = [.accepted, .rejected, .ended, .conflicted]
        let over = try answered.map { try XCTUnwrap(subscription($0)) } + ended.map { try XCTUnwrap(allowance($0)) }
            + [XCTUnwrap(subscription(expiresAt: now)), XCTUnwrap(subscription(endsAt: now))]
        for offer in over {
            XCTAssertEqual(PaykitWakeList(requests: [], offers: [offer]).settled(at: now), [offer.subject], "Its alert goes")
        }
        let opened = try [XCTUnwrap(subscription(hash: 2, expiresAt: now + 1, endsAt: now + 2)), XCTUnwrap(allowance(record: 2))]
        XCTAssertTrue(PaykitWakeList(requests: [], offers: opened).settled(at: now).isEmpty)
        let shown = PaykitPushShown(
            subscriptions: [RequestId(payee: Data(repeating: 3, count: 32), requestHash: Data(repeating: 2, count: 32)).key],
            allowances: [Data(repeating: 2, count: 32).hex]
        )
        let content = UNMutableNotificationContent()
        wake().present(PaykitWakeList(requests: [], offers: over + opened), in: content, shown: shown, now: now) { _ in
            XCTFail("No offer is new")
            return nil
        }
        XCTAssertTrue(content.userInfo.isEmpty)
    }

    func testAnOfferTheUserIsNotAskedAboutHasNoAlertToNameOrTakeAway() {
        for status in [.held, .unrecorded, .divergent, .blocked, .other] as [RecurringRequestStatus] {
            XCTAssertNil(subscription(status), "\(status)")
        }
        XCTAssertNil(subscription(amount: Amount(asset: "points", value: "5")))
        XCTAssertNil(subscription(amount: Amount(asset: "usd", value: "5.001")))
        XCTAssertNil(allowance(role: .allowee), "The app accepts it by itself")
        XCTAssertNil(allowance(proposedHere: true))
        XCTAssertNil(allowance(.awaitingConflictCheck))
        XCTAssertNil(allowance(hasBitkitTerms: false), "The app doesn't show it")
    }

    func testASubscriptionHasAnAlertForEveryAmountTheAppShows() {
        for (asset, value) in [("btc", "0.0000000015"), ("usd", "5"), ("usdt", "5.5")] {
            XCTAssertNotNil(subscription(amount: Amount(asset: asset, value: value)), "\(value) \(asset)")
        }
    }

    func testAnAlertsNameIsReadBackOnlyAsItWasWritten() {
        let id = RequestId(payee: Data(repeating: 0xAB, count: 32), requestHash: Data(repeating: 0xCD, count: 32))
        let subjects: [PaykitPushSubject] = [.request(id), .subscription(id), .allowance(record: id.requestHash, contact: id.payee)]
        for subject in subjects {
            XCTAssertEqual(PaykitPushSubject(text: subject.text), subject)
            XCTAssertNil(PaykitPushSubject(text: subject.text.uppercased()))
            XCTAssertNil(PaykitPushSubject(text: String(subject.text.dropLast(2))))
        }
        XCTAssertEqual(Set(subjects.map(\.text)).count, 3)
        XCTAssertNil(PaykitPushSubject(text: "another:\(id.key)"))
        XCTAssertNil(PaykitPushSubject(text: ""))
    }

    /// As `PaykitWalletBackup` writes it.
    func testAWakeKnowsTheOffersWhoseReviewOpenedInTheApp() throws {
        let (own, id, record) = (PaykitTestIdentity.payer, request().requestId, Data(repeating: 5, count: 32))
        var backup = PaykitWalletBackup()
        backup.setSubscriptionPresented(request: id.key, of: own)
        backup.dismissPeriod(startingAt: 4, request: "dismissed", of: own)
        backup.setAllowancePresented(record: record.hex, of: own)
        backup.setAllowanceLimits(PaykitAllowanceLimits(perPaymentUsd: 5, monthlyUsd: 50), record: "limits", of: own)
        backup.setAllowancePresented(record: "another identity's", of: PaykitTestIdentity.payee)
        let data = try JSONEncoder().encode(backup)

        let shown = try PaykitPushShown.load(for: PaykitTestIdentity.payerId) { data }
        XCTAssertEqual(shown.subscriptions, [id.key])
        XCTAssertEqual(shown.allowances, [record.hex])
        XCTAssertTrue(shown.contains(.subscription(id)))
        XCTAssertFalse(shown.contains(.request(id)))
        XCTAssertTrue(shown.contains(.allowance(record: record, contact: id.payee)))
        XCTAssertEqual(try PaykitPushShown.load(for: PaykitTestIdentity.payerId) { nil }.allowances, [])
    }

    func testABackupThatCantBeReadHoldsBackTheOffersButNoRequest() throws {
        let (id, record) = (request().requestId, Data(repeating: 5, count: 32))
        let backups: [() throws -> Data?] = [{ throw CancellationError() }, { Data("[]".utf8) }]
        for backup in backups {
            let shown = try PaykitPushShown.load(for: PaykitTestIdentity.payerId, backup: backup)
            XCTAssertTrue(shown.contains(.subscription(id)))
            XCTAssertTrue(shown.contains(.allowance(record: record, contact: id.payee)))
            XCTAssertFalse(shown.contains(.request(id)))
        }
    }

    func testUnsafeContactNameFallsBackToShortPublicKey() {
        let content = UNMutableNotificationContent()
        wake(name: "Alice\nFake text")
            .present(PaykitWakeList(requests: [request()]), in: content, shown: PaykitPushShown(), now: now) { $0.first }
        XCTAssertEqual(content.body, "bbbb...bbbb requests a payment.")
    }

    func testRetriesOnlyStoreContentionAndOnlyUntilDeadline() async throws {
        var attempts = 0
        let result = try await PaykitPushWake.waitForStore(isCurrent: { true }) {
            attempts += 1
            if attempts == 1 {
                throw WalletError.Storage(failure: .InUse)
            }
            return "opened"
        }
        XCTAssertEqual(result, "opened")
        XCTAssertEqual(attempts, 2)
        for (error, deadline) in [(StorageError.Unavailable, ContinuousClock.now + .seconds(2)), (.InUse, .now)] {
            attempts = 0
            do {
                try await PaykitPushWake.waitForStore(until: deadline, isCurrent: { true }) {
                    attempts += 1
                    if attempts == 1 {
                        throw error
                    }
                }
                XCTFail("Expected the original storage error")
            } catch {
                XCTAssertTrue(error is StorageError)
            }
            XCTAssertEqual(attempts, 1)
        }
    }

    func testInsufficientBalanceSubjectMatchesOwnIdentityAndColdWakeNeverPostsForCoveredRequest() {
        let settled = request(.paid, hash: 1)
        let subject = PaykitPushSubject.request(settled.requestId)
        let info: [AnyHashable: Any] = [
            PaykitPushContext.identityKey: identity,
            PaykitPushContext.insufficientBalanceRequestKey: subject.text,
            "bitkit_action": PaykitPushContext.insufficientBalanceAction,
        ]
        XCTAssertEqual(PaykitPushWake.insufficientBalanceSubject(of: info, for: identity), subject)
        XCTAssertEqual(
            PaykitPushWake.insufficientBalanceSubject(of: info, for: String(identity.dropFirst(5))),
            subject
        )
        XCTAssertNil(PaykitPushWake.insufficientBalanceSubject(of: info, for: payee))
        XCTAssertNil(PaykitPushWake.subject(of: info, for: identity), "Insufficient-balance payload never mimics a request shortcut")
        // As the app opens: before the wallet is open, the identity still held decides.
        let id = PaykitPushContext.insufficientBalanceIdPrefix + "request"
        let cases: [(isAllowed: Bool, open: String?, held: String?, settled: Set<PaykitPushSubject>, stays: Bool)] = [
            (true, nil, identity, [], true),
            (true, identity, nil, [], true),
            (true, nil, nil, [], false),
            (true, nil, payee, [], false),
            (true, payee, identity, [], false),
            (true, nil, identity, [subject], false),
            (false, nil, identity, [], false),
        ]
        for (index, check) in cases.enumerated() {
            let stays = PaykitPushWake.keepsInsufficientBalance(
                identifier: id, info: info, isAllowed: check.isAllowed, openIdentity: check.open, heldIdentity: check.held,
                settled: check.settled
            )
            XCTAssertEqual(stays, check.stays, "case \(index)")
        }
        XCTAssertTrue(PaykitPushWake.shouldClear(info, identity: nil, blocked: []))
        XCTAssertTrue(PaykitPushWake.shouldClear(info, identity: identity, blocked: [settled.requestId.payee]))
        XCTAssertFalse(PaykitPushWake.shouldClear(info, identity: identity, blocked: [Data(repeating: 4, count: 32)]))

        var covered = request(.open, hash: 7)
        covered.awaitsAutomaticPayment = true
        for _ in 0 ..< 3 {
            let content = UNMutableNotificationContent()
            content.title = "New notification"
            content.body = "Open the app to view."
            wake().present(PaykitWakeList(requests: [covered]), in: content, shown: PaykitPushShown(), now: now) { _ in
                XCTFail("Cold wake must never present or infer insufficient balance for a covered request")
                return nil
            }
            XCTAssertEqual(content.title, "New notification")
            XCTAssertNil(content.userInfo[PaykitPushContext.insufficientBalanceRequestKey])
            XCTAssertNil(content.userInfo[PaykitPushContext.requestKey])
        }
    }
}
