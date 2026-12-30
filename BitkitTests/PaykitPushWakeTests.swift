@testable import Bitkit
import Paykit
import UserNotifications
import XCTest

final class PaykitPushWakeTests: XCTestCase {
    private let identity = "pubky" + String(repeating: "y", count: 52)
    private let payee = "pubky" + String(repeating: "b", count: 52)
    private let now = Date(timeIntervalSince1970: 1_700_000_000)

    private func wake(name: String = "Alice", isLinkedFromRing: Bool = false) -> PaykitPushWake {
        PaykitPushWake(context: PaykitPushContext(
            identity: identity, appId: Data([4]), includesUsdt: false,
            names: [payee: name], title: "New Payment Request", body: "{name} requests a payment.", isLinkedFromRing: isLinkedFromRing
        ))
    }

    private func request(_ status: OneTimeRequestStatus = .open, hash: UInt8 = 1) -> PaykitIncomingRequest {
        PaykitIncomingRequest(OneTimeRequest(
            id: RequestId(payee: Data(repeating: 3, count: 32), requestHash: Data(repeating: hash, count: 32)), record: Data([3]),
            amount: Amount(asset: PaykitBitcoin.asset, value: "0.000015"), paymentReference: "Private note", label: nil,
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
        let id = request().id
        let info = [PaykitPushContext.identityKey: identity, PaykitPushContext.requestKey: PaykitShownRequests.text(id)]
        XCTAssertTrue(PaykitPushWake.shouldClear(info, identity: nil, blocked: []))
        XCTAssertFalse(PaykitPushWake.shouldClear(["wake": "encrypted"], identity: nil, blocked: []))
        XCTAssertFalse(PaykitPushWake.shouldClear(info, identity: payee, blocked: [id.request.payee]))
        XCTAssertFalse(PaykitPushWake.shouldClear(info, identity: identity, blocked: [Data(repeating: 4, count: 32)]))
        XCTAssertTrue(PaykitPushWake.shouldClear(info, identity: identity, blocked: [id.request.payee]))
        XCTAssertTrue(PaykitPushWake.shouldClear(info, identity: String(identity.dropFirst(5)), blocked: [id.request.payee]))
    }

    func testOnlyTheAlertsOfTheIdentitysOwnSettledRequestsGo() {
        let (paid, open) = (request(.paid, hash: 1), request(hash: 2))
        let others = [request(.cancelled, hash: 3), request(.expired, hash: 4), request(.blocked, hash: 5)]
        let settled = PaykitPushContext.settledIDs([paid, open] + others)
        XCTAssertEqual(settled, Set(([paid] + others).map(\.id)))
        func goes(_ request: PaykitIncomingRequest, for identity: String) -> Bool {
            let info = [PaykitPushContext.identityKey: self.identity, PaykitPushContext.requestKey: PaykitShownRequests.text(request.id)]
            return PaykitPushWake.isAlert(info, of: settled, for: identity)
        }
        XCTAssertTrue(goes(paid, for: identity))
        XCTAssertFalse(goes(open, for: identity))
        XCTAssertFalse(goes(paid, for: payee))
        XCTAssertFalse(PaykitPushWake.isAlert(["wake": "encrypted"], of: settled, for: identity))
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
        wake().present(requests, in: content, shown: [shown.id], now: now) { _ in
            XCTFail("No eligible request")
            return nil
        }
        wake().present([request()], in: content, shown: [], now: Date(timeIntervalSince1970: 1_800_000_000)) { _ in
            XCTFail("Already expired at presentation")
            return nil
        }
        XCTAssertEqual(content.body, "Generic alert")
        XCTAssertTrue(content.userInfo.isEmpty)
    }

    func testOneClaimedRequestNamesOnlyTheLocalContactAndRoutesToItsId() {
        let first = request()
        let other = request(hash: 2)
        let content = UNMutableNotificationContent()
        wake().present([first, other], in: content, shown: [], now: now) { ids in
            XCTAssertEqual(Set(ids), [first.id, other.id])
            return other.id
        }
        XCTAssertEqual(content.title, "New Payment Request")
        XCTAssertEqual(content.body, "Alice requests a payment.")
        XCTAssertEqual(content.userInfo[PaykitPushContext.requestKey] as? String, PaykitShownRequests.text(other.id))
        XCTAssertEqual(content.userInfo[PaykitPushContext.identityKey] as? String, identity)
        XCTAssertEqual(content.userInfo.count, 2)
        let duplicate = UNMutableNotificationContent()
        wake().present([first, other], in: duplicate, shown: [], now: now) { _ in nil }
        XCTAssertTrue(duplicate.userInfo.isEmpty)
        XCTAssertTrue(duplicate.body.isEmpty)
    }

    func testUnsafeContactNameFallsBackToShortPublicKey() {
        let content = UNMutableNotificationContent()
        wake(name: "Alice\nFake text").present([request()], in: content, shown: [], now: now) { $0.first }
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
}
