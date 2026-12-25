@testable import Bitkit
import BitkitCore
import LDKNode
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
            contacts.remember("pk:\(index)", forPayment: "hash\(index)")
            contacts.forget(payment: "gone\(index)")
        }

        let lost = (0 ..< 500).filter { contacts.contact(forPayment: "hash\($0)") == nil }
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
        addTeardownBlock { _ = try? await CoreService.shared.activity.delete(id: hash) }
        let contact = "pk:contact"
        ActivityService.sentPaymentContacts.remember(contact, forPayment: hash)

        // The relaunch records the send from Spark's history; the send flow that would set its contact is gone.
        try await CoreService.shared.activity.recordChannelFreeRailPayment(PaymentDetails(
            id: hash,
            kind: .bolt11(hash: hash, preimage: nil, secret: nil, description: nil, bolt11: "lnbcrt1"),
            amountMsat: 300_000, feePaidMsat: 1000, direction: .outbound, status: .succeeded, latestUpdateTimestamp: 100
        ))

        let activity = try await CoreService.shared.activity.getActivity(id: hash)
        guard case let .lightning(lightning)? = activity else { return XCTFail("The send wasn't recorded") }
        XCTAssertEqual(lightning.contact, contact, "The relaunch recorded the send without its contact")
        XCTAssertNil(ActivityService.sentPaymentContacts.contact(forPayment: hash), "The remembered contact outlived its activity")
    }

    func testARequestsLongNoteStaysOnThePaymentReceivedOnceTheRequestIsGone() async throws {
        let previous = ActivityService.sentRequestNote
        defer { ActivityService.sentRequestNote = previous }
        let invoice = ChannelFreeRailTests.invoice
        let hash = try String(Bolt11Invoice.fromStr(invoiceStr: invoice).paymentHash())
        addTeardownBlock { _ = try? await CoreService.shared.activity.delete(id: hash) }
        _ = try? await CoreService.shared.activity.delete(id: hash)
        let note = String(repeating: "n", count: PaymentRequestEndpoints.maxInvoiceDescriptionBytes + 1)
        let order = PaykitSentRequest(
            id: UUID(), payer: "a", sats: 20, note: note, createdAt: Date(), expiresAt: nil, invoice: invoice, address: nil
        )
        ActivityService.sentRequestNote = { PaykitSentRequest.note(forPaymentHash: $0, in: [order]) }
        func received(at timestamp: UInt64) -> PaymentDetails {
            PaymentDetails(
                id: hash,
                kind: .bolt11(hash: hash, preimage: nil, secret: nil, description: "", bolt11: invoice),
                amountMsat: 20000, feePaidMsat: nil, direction: .inbound, status: .succeeded, latestUpdateTimestamp: timestamp
            )
        }

        try await CoreService.shared.activity.recordChannelFreeRailPayment(received(at: 100))
        // A sign-out or another identity leaves no sent request; a later sync keeps the note.
        ActivityService.sentRequestNote = { _ in nil }
        try await CoreService.shared.activity.recordChannelFreeRailPayment(received(at: 200))

        let activity = try await CoreService.shared.activity.getActivity(id: hash)
        guard case let .lightning(lightning)? = activity else { return XCTFail("The payment wasn't recorded") }
        XCTAssertEqual(lightning.message, note)
    }

    func testAPaymentOfARequestThisWalletSentShowsItsPayerAsTheContact() async throws {
        let previous = ActivityService.sentRequestPayer
        defer { ActivityService.sentRequestPayer = previous }
        let invoice = ChannelFreeRailTests.invoice
        let hash = try String(Bolt11Invoice.fromStr(invoiceStr: invoice).paymentHash())
        addTeardownBlock { _ = try? await CoreService.shared.activity.delete(id: hash) }
        _ = try? await CoreService.shared.activity.delete(id: hash)
        let payer = "pubky" + String(repeating: "y", count: 52)
        let order = PaykitSentRequest(
            id: UUID(), payer: payer, sats: 20, note: "Lunch", createdAt: Date(), expiresAt: nil, invoice: invoice, address: nil
        )
        ActivityService.sentRequestPayer = { PaykitSentRequest.payer(forPaymentHash: $0, in: [order]) }

        try await CoreService.shared.activity.recordChannelFreeRailPayment(PaymentDetails(
            id: hash,
            kind: .bolt11(hash: hash, preimage: nil, secret: nil, description: "Lunch", bolt11: invoice),
            amountMsat: 20000, feePaidMsat: nil, direction: .inbound, status: .succeeded, latestUpdateTimestamp: 100
        ))

        let activity = try await CoreService.shared.activity.getActivity(id: hash)
        guard case let .lightning(lightning)? = activity else { return XCTFail("The payment wasn't recorded") }
        XCTAssertEqual(lightning.contact, payer)
        XCTAssertNil(PaykitSentRequest.payer(forPaymentHash: "other", in: [order]), "Only the request sent with that invoice names its payer")
        XCTAssertEqual(PaykitSentRequest.payer(forPaymentHash: hash.uppercased(), in: [order]), payer, "A hash matches in either case")
    }

    func testAnOnchainPaymentToARequestsAddressNamesItsPayer() {
        let payer = "pubky" + String(repeating: "y", count: 52)
        let address = "bcrt1q6rhpng9evdsfnn833a4f4vej0asu6dk5srld6x"
        let order = onchainOrder(payer: payer, address: address)

        XCTAssertEqual(PaykitSentRequest.payer(forAddresses: ["bcrt1qchange", address.uppercased()], in: [order]), payer)
        XCTAssertNil(PaykitSentRequest.payer(forAddresses: ["bcrt1qother"], in: [order]), "Only the request sent with that address names its payer")
    }

    func testRequestsCompareAddressesAsEverywhere() {
        let payer = "pubky" + String(repeating: "y", count: 52)
        let legacy = "mipcBbFg9gMiCh81Kj8tqqdgoZub1ZJRfn"
        let orders = [onchainOrder(payer: payer, address: legacy)]

        XCTAssertEqual(PaykitSentRequest.payer(forAddresses: [legacy], in: orders), payer)
        XCTAssertNil(PaykitSentRequest.payer(forAddresses: [legacy.lowercased()], in: orders))
    }

    func testOneTransactionPayingRequestsOfTwoPayersNamesNeither() {
        let payer = "pubky" + String(repeating: "y", count: 52)
        let other = "pubky" + String(repeating: "o", count: 52)
        let orders = [
            onchainOrder(payer: payer, address: "bcrt1qone"), onchainOrder(payer: payer, address: "bcrt1qtwo"),
            onchainOrder(payer: other, address: "bcrt1qthree"),
        ]

        XCTAssertEqual(PaykitSentRequest.payer(forAddresses: ["bcrt1qone", "bcrt1qtwo"], in: orders), payer)
        XCTAssertNil(PaykitSentRequest.payer(forAddresses: ["bcrt1qone", "bcrt1qthree"], in: orders))
    }

    private func onchainOrder(payer: String, address: String) -> PaykitSentRequest {
        PaykitSentRequest(id: UUID(), payer: payer, sats: 20, note: "", createdAt: Date(), expiresAt: nil, invoice: nil, address: address)
    }

    func testASwapHoldPaymentIsRecordedWithTheSwapsAmountFeeAndNote() async throws {
        let previous = ActivityService.swapHoldActivity
        defer { ActivityService.swapHoldActivity = previous }
        let hash = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased() + String(repeating: "a9", count: 16)
        addTeardownBlock { _ = try? await CoreService.shared.activity.delete(id: hash) }
        ActivityService.swapHoldActivity = { $0.id == hash ? PaykitSwapHold(deliveredSats: 200, note: "").shown($0) : nil }

        try await CoreService.shared.activity.recordChannelFreeRailPayment(PaymentDetails(
            id: hash,
            kind: .bolt11(hash: hash, preimage: nil, secret: nil, description: "pubky-swap reverse 1", bolt11: "lnbcrt1"),
            amountMsat: 300_000, feePaidMsat: 1000, direction: .outbound, status: .succeeded, latestUpdateTimestamp: 100
        ))

        let activity = try await CoreService.shared.activity.getActivity(id: hash)
        guard case let .lightning(lightning)? = activity else { return XCTFail("The send wasn't recorded") }
        XCTAssertEqual(lightning.value, 200)
        XCTAssertEqual(lightning.fee, 101, "The swap's cost joins the routing fee")
        XCTAssertEqual(lightning.message, "", "The provider's invoice text gives way to the payment's note, here none")
    }

    func testASendRecordedPendingBeforeTheKillGetsItsContactWhenItSettles() async throws {
        let suite = "SparkRelaunchActivityTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let previous = ActivityService.sentPaymentContacts
        ActivityService.sentPaymentContacts = SentPaymentContacts(defaults: defaults)
        defer { ActivityService.sentPaymentContacts = previous }
        let hash = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased() + String(repeating: "d5", count: 16)
        addTeardownBlock { _ = try? await CoreService.shared.activity.delete(id: hash) }
        func send(_ status: LDKNode.PaymentStatus, at timestamp: UInt64) -> PaymentDetails {
            PaymentDetails(
                id: hash,
                kind: .bolt11(hash: hash, preimage: nil, secret: nil, description: nil, bolt11: "lnbcrt1"),
                amountMsat: 300_000, feePaidMsat: 1000, direction: .outbound, status: status, latestUpdateTimestamp: timestamp
            )
        }
        // Spark recorded the send as pending before the app was killed, with no contact yet.
        try await CoreService.shared.activity.recordChannelFreeRailPayment(send(.pending, at: 100))
        ActivityService.sentPaymentContacts.remember("pk:contact", forPayment: hash)

        try await CoreService.shared.activity.recordChannelFreeRailPayment(send(.succeeded, at: 200))

        let activity = try await CoreService.shared.activity.getActivity(id: hash)
        guard case let .lightning(lightning)? = activity else { return XCTFail("The send wasn't recorded") }
        XCTAssertEqual(lightning.contact, "pk:contact")
    }

    func testAnOlderSparkAttemptsFailureKeepsTheLaterFailedAttemptsRow() async throws {
        let hash = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased() + String(repeating: "e7", count: 16)
        addTeardownBlock { _ = try? await CoreService.shared.activity.delete(id: hash) }
        func failed(at timestamp: UInt64, amountMsat: UInt64, feeMsat: UInt64) -> PaymentDetails {
            PaymentDetails(
                id: hash,
                kind: .bolt11(hash: hash, preimage: nil, secret: nil, description: nil, bolt11: "lnbcrt1"),
                amountMsat: amountMsat, feePaidMsat: feeMsat, direction: .outbound, status: .failed, latestUpdateTimestamp: timestamp
            )
        }
        try await CoreService.shared.activity.recordChannelFreeRailPayment(failed(at: 200, amountMsat: 300_000, feeMsat: 3000))

        try await CoreService.shared.activity.recordChannelFreeRailPayment(failed(at: 100, amountMsat: 250_000, feeMsat: 1000))

        let activity = try await CoreService.shared.activity.getActivity(id: hash)
        guard case let .lightning(lightning)? = activity else { return XCTFail("The send wasn't recorded") }
        XCTAssertEqual(lightning.value, 300)
        XCTAssertEqual(lightning.fee, 3)
        XCTAssertEqual(lightning.timestamp, 200, "the earlier attempt's failure replaced the later attempt's row")
    }

    func testALaterSparkAttemptsFailureReplacesAnEarlierFailedAttemptsRow() async throws {
        let hash = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased() + String(repeating: "f8", count: 16)
        addTeardownBlock { _ = try? await CoreService.shared.activity.delete(id: hash) }
        func failed(at timestamp: UInt64, amountMsat: UInt64) -> PaymentDetails {
            PaymentDetails(
                id: hash,
                kind: .bolt11(hash: hash, preimage: nil, secret: nil, description: nil, bolt11: "lnbcrt1"),
                amountMsat: amountMsat, feePaidMsat: 1000, direction: .outbound, status: .failed, latestUpdateTimestamp: timestamp
            )
        }
        try await CoreService.shared.activity.recordChannelFreeRailPayment(failed(at: 100, amountMsat: 250_000))

        try await CoreService.shared.activity.recordChannelFreeRailPayment(failed(at: 200, amountMsat: 300_000))

        let activity = try await CoreService.shared.activity.getActivity(id: hash)
        guard case let .lightning(lightning)? = activity else { return XCTFail("The send wasn't recorded") }
        XCTAssertEqual(lightning.value, 300)
        XCTAssertEqual(lightning.timestamp, 200)
    }
}
