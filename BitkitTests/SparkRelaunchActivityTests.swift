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

    func testAFeeKnownOnlyLaterReachesARowThatChangedMeanwhile() async throws {
        snapshotAppDefaults("activityDetachedContacts")
        let suite = "SparkRelaunchActivityTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let previous = ActivityService.sentPaymentContacts
        ActivityService.sentPaymentContacts = SentPaymentContacts(defaults: defaults)
        defer { ActivityService.sentPaymentContacts = previous }
        let activity = CoreService.shared.activity
        let contact = "pubky" + String(repeating: "y", count: 52)
        let delivery = CrossChainTransfer(
            provider: "orchestra", orderId: "order", quoteId: nil, sourcePubkey: nil, chain: "arbitrum", chainId: "42161", asset: "USDT",
            assetDecimals: 6, assetContract: nil, recipient: "0x1111111111111111111111111111111111111111", estimatedAmount: "9900000",
            deliveredAmount: "9900000", txHash: "0xabc", status: .completed
        )

        for status in [LDKNode.PaymentStatus.pending, .succeeded] {
            for isContactRemoved in [false, true] {
                let send = sentPayment(status: status)
                addTeardownBlock { _ = try? await activity.delete(id: send.id) }
                try await activity.recordChannelFreeRailPayment(send, crossChain: delivery)
                try await activity.setContact(contact, forActivity: send.id)
                if isContactRemoved {
                    try await activity.setContact(nil, forActivity: send.id)
                    ActivityService.sentPaymentContacts.remember(contact, forPayment: send.id)
                }
                let isNoted = try await activity.setStoredNoteIfEmpty(id: send.id, walletId: WalletScope.default, note: "Lunch")
                XCTAssertTrue(isNoted)
                try await activity.appendTags(toActivity: send.id, ["food"])
                await activity.markActivityAsSeen(id: send.id, seenAt: 150)

                // Spark's later report, read before the row's other details changed.
                var listed = sentPayment(id: send.id, status: status, preimage: "other", bolt11: "lnbcrt2", at: 90)
                listed.feePaidMsat = 5000
                try await activity.recordChannelFreeRailPayment(listed)

                let row = try await sentRow(send.id)
                let name = "\(status), contact removed: \(isContactRemoved)"
                XCTAssertEqual(row.invoice, "lnbcrt1", name)
                XCTAssertEqual(row.preimage, "preimage", name)
                XCTAssertEqual(row.timestamp, 100, name)
                XCTAssertEqual(row.fee, 5, name)
                XCTAssertEqual(row.value, 300, name)
                XCTAssertEqual(row.status, status == .pending ? .pending : .succeeded, name)
                XCTAssertEqual(row.contact, isContactRemoved ? nil : contact, name)
                XCTAssertEqual(row.message, "Lunch", name)
                XCTAssertEqual(row.seenAt, 150, name)
                XCTAssertEqual(row.crossChain, delivery, name)
                let tags = try await activity.tags(forActivity: send.id)
                XCTAssertEqual(tags, ["food"], name)
            }
        }
    }

    func testAFeeReportOvertakenByTheSettledPaymentBringsOnlyTheFee() async throws {
        let activity = CoreService.shared.activity
        var isFeeStored = false
        // The report reads the row, the payment settles, and only then the report is stored. A slow machine can let the
        // payment settle before that read, which leaves the row without the fee, so it is tried again then.
        for _ in 1 ... 5 where !isFeeStored {
            let send = sentPayment(status: .pending, preimage: nil)
            let id = send.id
            addTeardownBlock { _ = try? await activity.delete(id: id) }
            try await activity.recordChannelFreeRailPayment(send)
            await activity.markActivityAsSeen(id: id, seenAt: 150)

            var listed = send
            listed.feePaidMsat = 5000
            let release = DispatchSemaphore(value: 0)
            let holding = Task { try await ServiceQueue.background(.core) { release.wait() } }
            try await Task.sleep(for: .milliseconds(100))
            let reported = Task { [listed] in try await activity.recordChannelFreeRailPayment(listed) }
            try await Task.sleep(for: .milliseconds(100))
            let settled = Task {
                try await ServiceQueue.background(.core) {
                    Thread.sleep(forTimeInterval: 0.3)
                    guard case var .lightning(row)? = try getActivityById(walletId: WalletScope.default, activityId: id) else { return }
                    (row.status, row.preimage) = (.succeeded, "preimage")
                    try updateActivity(activityId: id, activity: .lightning(row))
                    try markActivityAsSeen(walletId: WalletScope.default, activityId: id, seenAt: 180)
                }
            }
            try await Task.sleep(for: .milliseconds(100))
            release.signal()
            try await holding.value
            try await settled.value
            try await reported.value

            let row = try await sentRow(id)
            XCTAssertEqual(row.status, .succeeded)
            XCTAssertEqual(row.preimage, "preimage")
            XCTAssertEqual(row.seenAt, 180)
            isFeeStored = row.fee == 5
        }
        XCTAssertTrue(isFeeStored)
    }

    func testAFeeGoesOnlyToASentPaymentThatDidNotFail() async throws {
        let activity = CoreService.shared.activity
        let send = sentPayment()
        addTeardownBlock { _ = try? await activity.delete(id: send.id) }
        try await activity.recordChannelFreeRailPayment(send)
        var row = try await sentRow(send.id)

        for status in [LDKNode.PaymentStatus.pending, .succeeded] {
            var listed = sentPayment(id: send.id, status: status, preimage: "other", bolt11: "lnbcrt2", at: 90)
            listed.feePaidMsat = 5000
            var withFee = row
            withFee.fee = 5
            XCTAssertEqual(ActivityService.addingMissingFee(of: listed, to: row), withFee, "\(status)")

            row.status = .failed
            XCTAssertNil(ActivityService.addingMissingFee(of: listed, to: row), "\(status)")
            (row.status, row.txType) = (.succeeded, .received)
            XCTAssertNil(ActivityService.addingMissingFee(of: listed, to: row), "\(status)")
            row.txType = .sent
        }
    }

    /// A payment to the wallet's own invoice, received over a channel and sent over Spark.
    func testAReceivedPaymentTakesNoFeeOfASendWithItsHash() async throws {
        let activity = CoreService.shared.activity
        let send = sentPayment()
        addTeardownBlock { _ = try? await activity.delete(id: send.id) }
        var received = send
        received.direction = .inbound
        try await activity.recordChannelFreeRailPayment(received)
        await activity.markActivityAsSeen(id: send.id, seenAt: 150)

        var listed = send
        listed.feePaidMsat = 5000
        try await activity.recordChannelFreeRailPayment(listed)

        let row = try await sentRow(send.id)
        XCTAssertEqual(row.txType, .received)
        XCTAssertEqual(row.fee, 0)
        XCTAssertEqual(row.value, 300)
    }

    func testAFeeKnownOnlyLaterJoinsTheCostOfASwap() async throws {
        let previous = ActivityService.swapHoldActivity
        defer { ActivityService.swapHoldActivity = previous }
        let activity = CoreService.shared.activity
        let send = sentPayment()
        addTeardownBlock { _ = try? await activity.delete(id: send.id) }
        ActivityService.swapHoldActivity = { $0.id == send.id ? PaykitSwapHold(deliveredSats: 200, note: "Lunch").shown($0) : nil }
        try await activity.recordChannelFreeRailPayment(send)
        await activity.markActivityAsSeen(id: send.id, seenAt: 150)

        var listed = send
        listed.feePaidMsat = 5000
        try await activity.recordChannelFreeRailPayment(listed)

        let row = try await sentRow(send.id)
        XCTAssertEqual(row.fee, 105)
        XCTAssertEqual(row.value, 200)
        XCTAssertEqual(row.message, "Lunch")
    }

    func testAnUpdateThatBringsNoMissingFeeStillLeavesAChangedRow() async throws {
        let activity = CoreService.shared.activity
        let cases: [(name: String, storedFeeMsat: UInt64, status: LDKNode.PaymentStatus, change: (inout PaymentDetails) -> Void)] = [
            ("another fee", 3000, .succeeded, { $0.feePaidMsat = 5000 }),
            ("no fee", 3000, .succeeded, { $0.feePaidMsat = 0 }),
            ("another amount", 0, .succeeded, { ($0.feePaidMsat, $0.amountMsat) = (5000, 310_000) }),
            ("a failed payment", 0, .failed, { $0.feePaidMsat = 5000 }),
        ]
        for (name, storedFeeMsat, status, change) in cases {
            var payment = sentPayment(status: status)
            payment.feePaidMsat = storedFeeMsat
            let id = payment.id
            addTeardownBlock { _ = try? await activity.delete(id: id) }
            try await activity.recordChannelFreeRailPayment(payment)
            await activity.markActivityAsSeen(id: id, seenAt: 150)

            change(&payment)
            try await activity.recordChannelFreeRailPayment(payment)

            let row = try await sentRow(id)
            XCTAssertEqual(row.fee, storedFeeMsat / 1000, name)
            XCTAssertEqual(row.value, 300, name)
        }
    }

    /// A send of 300 sats that Spark reports without its fee, under a fresh hash, as the activity store outlives a test run.
    private func sentPayment(
        id: String? = nil,
        status: LDKNode.PaymentStatus = .succeeded,
        preimage: String? = "preimage",
        bolt11: String = "lnbcrt1",
        at timestamp: UInt64 = 100
    ) -> PaymentDetails {
        let hash = id ?? (UUID().uuidString + UUID().uuidString).replacingOccurrences(of: "-", with: "").lowercased()
        return PaymentDetails(
            id: hash,
            kind: .bolt11(hash: hash, preimage: preimage, secret: nil, description: nil, bolt11: bolt11),
            amountMsat: 300_000, feePaidMsat: 0, direction: .outbound, status: status, latestUpdateTimestamp: timestamp
        )
    }

    private func sentRow(_ id: String) async throws -> LightningActivity {
        guard case let .lightning(row)? = try await CoreService.shared.activity.getActivity(id: id) else {
            throw AppError(message: "The send wasn't recorded", debugMessage: nil)
        }
        return row
    }
}
