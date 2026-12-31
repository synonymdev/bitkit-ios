@testable import Bitkit
import BitkitCore
import XCTest

/// A send over Spark that was still in flight when the app was killed, recorded on the next launch.
@MainActor
final class SparkRelaunchActivityTests: XCTestCase {
    func testTheFirstActivitySyncOfALaunchWaitsForSparksOwnSync() async throws {
        var calls: [String] = []

        _ = try await SparkManager.startConnected(
            activitiesSynced: false,
            refresh: { calls.append("refresh") },
            syncWallet: { calls.append("syncWallet") },
            syncActivities: { calls.append("syncActivities") }
        )

        XCTAssertEqual(calls, ["refresh", "syncWallet", "syncActivities"], "The activities were read before Spark listed the send")
    }

    func testAFailedSparkSyncStillRecordsTheActivitiesItHas() async throws {
        var synced = false

        _ = try await SparkManager.startConnected(
            activitiesSynced: false,
            refresh: {},
            syncWallet: { throw URLError(.timedOut) },
            syncActivities: { synced = true }
        )

        XCTAssertTrue(synced)
    }

    func testContactsRememberedAndForgottenAtOnceAreNotLost() throws {
        let suite = "SparkRelaunchActivityTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let contacts = SentPaymentContacts(defaults: defaults)

        DispatchQueue.concurrentPerform(iterations: 500) { index in
            contacts.remember("pk:\(index)", forPaymentHash: "hash\(index)")
            contacts.forget(paymentHash: "gone\(index)")
        }

        let lost = (0 ..< 500).filter { contacts.contact(forPaymentHash: "hash\($0)") == nil }
        XCTAssertEqual(lost, [], "Concurrent updates dropped remembered contacts")
    }

    func testASendRecordedAfterARelaunchKeepsTheContactItPaid() async throws {
        let suite = "SparkRelaunchActivityTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let previous = ActivityService.sentPaymentContacts
        ActivityService.sentPaymentContacts = SentPaymentContacts(defaults: defaults)
        defer { ActivityService.sentPaymentContacts = previous }
        // A fresh hash per run, as the activity store outlives a test run.
        let hash = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased() + String(repeating: "c4", count: 16)
        let contact = "pk:contact"
        ActivityService.sentPaymentContacts.remember(contact, forPaymentHash: hash)

        // The relaunch records the send from Spark's history; the send flow that would set its contact is gone.
        try await CoreService.shared.activity.recordChannelFreeRailPayment(Bitkit.LightningPayment(
            id: hash, direction: .outbound, status: .succeeded, amountSats: 300, feeSats: 1, invoice: "lnbcrt1", timestamp: 100
        ))

        let activity = try await CoreService.shared.activity.getActivity(id: hash)
        guard case let .lightning(lightning)? = activity else { return XCTFail("The send wasn't recorded") }
        XCTAssertEqual(lightning.contact, contact, "The relaunch recorded the send without its contact")
        XCTAssertNil(ActivityService.sentPaymentContacts.contact(forPaymentHash: hash), "The remembered contact outlived its activity")
    }

    func testASendRecordedPendingBeforeTheKillGetsItsContactWhenItSettles() async throws {
        let suite = "SparkRelaunchActivityTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let previous = ActivityService.sentPaymentContacts
        ActivityService.sentPaymentContacts = SentPaymentContacts(defaults: defaults)
        defer { ActivityService.sentPaymentContacts = previous }
        let hash = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased() + String(repeating: "d5", count: 16)
        func send(_ status: Bitkit.LightningPaymentStatus, at timestamp: UInt64) -> Bitkit.LightningPayment {
            Bitkit.LightningPayment(
                id: hash, direction: .outbound, status: status, amountSats: 300, feeSats: 1, invoice: "lnbcrt1", timestamp: timestamp
            )
        }
        // Spark recorded the send as pending before the app was killed, with no contact yet.
        try await CoreService.shared.activity.recordChannelFreeRailPayment(send(.pending, at: 100))
        ActivityService.sentPaymentContacts.remember("pk:contact", forPaymentHash: hash)

        try await CoreService.shared.activity.recordChannelFreeRailPayment(send(.succeeded, at: 200))

        let activity = try await CoreService.shared.activity.getActivity(id: hash)
        guard case let .lightning(lightning)? = activity else { return XCTFail("The send wasn't recorded") }
        XCTAssertEqual(lightning.contact, "pk:contact")
    }

    func testAnOlderSparkAttemptsFailureKeepsTheLaterFailedAttemptsRow() async throws {
        let hash = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased() + String(repeating: "e7", count: 16)
        func failed(at timestamp: UInt64, amountSats: UInt64, feeSats: UInt64) -> Bitkit.LightningPayment {
            Bitkit.LightningPayment(
                id: hash, direction: .outbound, status: .failed, amountSats: amountSats, feeSats: feeSats, invoice: "lnbcrt1", timestamp: timestamp
            )
        }
        try await CoreService.shared.activity.recordChannelFreeRailPayment(failed(at: 200, amountSats: 300, feeSats: 3))

        try await CoreService.shared.activity.recordChannelFreeRailPayment(failed(at: 100, amountSats: 250, feeSats: 1))

        let activity = try await CoreService.shared.activity.getActivity(id: hash)
        guard case let .lightning(lightning)? = activity else { return XCTFail("The send wasn't recorded") }
        XCTAssertEqual(lightning.value, 300)
        XCTAssertEqual(lightning.fee, 3)
        XCTAssertEqual(lightning.timestamp, 200, "the earlier attempt's failure replaced the later attempt's row")
    }

    func testALaterSparkAttemptsFailureReplacesAnEarlierFailedAttemptsRow() async throws {
        let hash = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased() + String(repeating: "f8", count: 16)
        func failed(at timestamp: UInt64, amountSats: UInt64) -> Bitkit.LightningPayment {
            Bitkit.LightningPayment(
                id: hash, direction: .outbound, status: .failed, amountSats: amountSats, feeSats: 1, invoice: "lnbcrt1", timestamp: timestamp
            )
        }
        try await CoreService.shared.activity.recordChannelFreeRailPayment(failed(at: 100, amountSats: 250))

        try await CoreService.shared.activity.recordChannelFreeRailPayment(failed(at: 200, amountSats: 300))

        let activity = try await CoreService.shared.activity.getActivity(id: hash)
        guard case let .lightning(lightning)? = activity else { return XCTFail("The send wasn't recorded") }
        XCTAssertEqual(lightning.value, 300)
        XCTAssertEqual(lightning.timestamp, 200)
    }
}
