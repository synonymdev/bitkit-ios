@testable import Bitkit
import BitkitCore
import Combine
import os
import Paykit
import XCTest

/// `Fixtures/paykit-wallet-backup.json` is the same file in bitkit-android, with entries of both apps and a later one.
final class PaykitBackedUpRecordsTests: XCTestCase {
    private let identity = Data(repeating: 4, count: 32)
    private let otherIdentity = Data(repeating: 5, count: 32)
    private let iosRequest = "0f8fad5b-d9cb-469f-a165-70867728950e"
    private let dollarRequest = "7c9e6679-7425-40de-944b-e07fc1f90ae7"
    private let usdtRequest = "9b2d7c1e-3f4a-4b5c-8d6e-7f8091a2b3c4"

    private var suite = ""
    private var defaults: UserDefaults!
    private var orders: PaykitMemorySentRequests!
    private var requests: PaykitWalletRequests!
    private var saved: PaykitWalletBackupStore!
    private var enrolled: Data?

    override func setUpWithError() throws {
        try super.setUpWithError()
        suite = "PaykitBackedUpRecordsTests-\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        orders = PaykitMemorySentRequests()
        requests = PaykitWalletRequests(wallet: { nil }, orders: orders)
        let data = OSAllocatedUnfairLock<Data?>(initialState: nil)
        saved = PaykitWalletBackupStore(load: { data.withLock { $0 } }, save: { new in data.withLock { $0 = new } })
        enrolled = identity
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    private var records: PaykitBackedUpRecords {
        PaykitBackedUpRecords(
            saved: saved, usdtContacts: PaykitUsdtContacts(defaults: defaults, identity: { self.enrolled }),
            receipts: PaykitRestoredReceipts(defaults: defaults, orders: orders), identity: { self.enrolled },
            restoreRequests: { try self.requests.restore($0, transfers: $1) }
        )
    }

    private func sample() throws -> PaykitWalletBackup {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/paykit-wallet-backup.json")
        return try JSONDecoder().decode(PaykitWalletBackup.self, from: Data(contentsOf: url))
    }

    private func backup(_ json: String) throws -> PaykitWalletBackup {
        try JSONDecoder().decode(PaykitWalletBackup.self, from: Data(json.utf8))
    }

    private func sampleOrder() throws -> PaykitSentRequest {
        try PaykitSentRequest(
            id: XCTUnwrap(UUID(uuidString: iosRequest)),
            payer: XCTUnwrap(sample().usdtContacts[identity.hex]?.first { $0.key.hasSuffix(":12") }?.value), sats: 1500,
            note: "Coffee", createdAt: Date(timeIntervalSince1970: 1_766_361_600.123), expiresAt: Date(timeIntervalSince1970: 1_766_448_000.123),
            invoice: "lnbcrt15u1request", address: "bcrt1qrequest", requestHash: Data(repeating: 0x22, count: 32), status: .accepted,
            paidAtMs: 1_766_365_200_000, paidWith: .lightning
        )
    }

    private func restored(_ id: String) -> PaykitSentRequest? {
        orders.saved.first { $0.id == UUID(uuidString: id) }
    }

    private func backupsAskedFor(_ body: () async throws -> Void) async rethrows -> Int {
        var count = 0
        let subscription = PaykitWalletBackupStore.walletBackupDataChangedPublisher.sink { count += 1 }
        defer { subscription.cancel() }
        try await body()
        return count
    }

    func testWhatWasTakenOverFrom32IsWrittenAsInTheSample() throws {
        let sample = try sample()
        let (alice, nameless) = (
            "pubkyyadycbogyadycbogyadycbogyadycbogyadycbogyadycbogyady", "pubkyyhdoqba8yhdoqba8yhdoqba8yhdoqba8yhdoqba8yhdoqba8yhdo"
        )
        var backup = PaykitWalletBackup()
        // A period paid by hand, as bitkit-core reads it from its proof.
        let periods = LegacyPaykitPayment.payments(in: LegacyPaykitBackup(
            contacts: [], blockedPublicKeys: [], paymentAttempts: [LegacyPaykitPaymentAttempt(
                counterparty: String(alice.dropFirst(5)), paymentRequestId: "aaaabbbb-1111-4222-8333-000000000007",
                periodStartsAt: "2026-03-01T00:00:00Z", periodEndsAt: "2026-04-01T00:00:00Z",
                attemptId: "bbbbcccc-1111-4222-8333-000000000072", amount: "0.0002", asset: "btc", admittedAt: "2026-03-03T09:30:00Z",
                outcome: .succeeded, isAutomatic: false, note: "Gym"
            )], receipts: []
        ))
        XCTAssertEqual(periods.map(\.kind), [.paid])
        let payments = periods + [
            LegacyPaykitPayment(
                id: "ccccdddd-1111-4222-8333-000000000001", contact: alice, amount: Amount(asset: "usd", value: "12.34"), at: 1_782_133_200_000,
                kind: .paid, note: "Coffee club", isAutoPaid: true
            ),
            LegacyPaykitPayment(
                id: "ccccdddd-1111-4222-8333-000000000004", contact: nameless, amount: Amount(asset: "btc", value: "0.0002"),
                at: 1_782_203_300_000, kind: .failed
            ),
            LegacyPaykitPayment(
                id: "ccccdddd-1111-4222-8333-000000000002", contact: nameless, amount: Amount(asset: "btc", value: "0.00015"),
                at: 1_782_203_400_250, kind: .pending
            ),
            LegacyPaykitPayment(
                id: "ddddaabb-1111-4222-8333-000000000003", contact: alice, amount: Amount(asset: "usdt", value: "5"), at: 1_782_324_309_000,
                kind: .received, note: "Concert tickets"
            ),
        ]
        let receipts = [
            "6f54dde8-aa4d-4f14-8f52-4bf3f0f19b67": "\(alice)|4f1c2a3b-1d2e-4f5a-8b6c-7d8e9f0a1b2c|",
            "ddddaabb-1111-4222-8333-000000000005": "\(nameless)|aaaabbbb-1111-4222-8333-000000000005|2026-06-22T12:00:00Z",
        ]
        let since = Date(timeIntervalSince1970: 1_782_324_309)
        XCTAssertFalse(backup.isLegacyNoticeShown(of: identity))

        backup.addLegacyContacts([alice: "Alice", nameless: ""], except: [], of: identity)
        backup.addLegacyPayments(payments, of: identity)
        backup.addLegacyReceipts(receipts, of: identity)
        backup.endLookForLegacyReceipts(without: [], at: since, of: identity)
        backup.setLegacyNoticeShown(of: identity)
        backup.setLegacyImportDone(of: identity)

        XCTAssertEqual(backup.parts["legacyImport"]?.object?[identity.hex], sample.parts["legacyImport"]?.object?[identity.hex])
        XCTAssertEqual(sample.legacyContactNames(of: identity), [alice: "Alice", nameless: ""])
        XCTAssertEqual(sample.legacyPayments(of: identity).sorted { $0.at < $1.at }, payments.filter { $0.kind != .failed })
        XCTAssertEqual(sample.legacyReceipts(of: identity), receipts)
        XCTAssertEqual(sample.legacyReceiptsSince(of: identity), since)
        XCTAssertTrue(sample.isLegacyNoticeShown(of: identity))
        XCTAssertTrue(sample.isLegacyImportDone(of: identity))
        XCTAssertEqual(sample.legacyContactNames(of: otherIdentity), [alice: "Bob"], "Each identity has its own")
        XCTAssertEqual(sample.legacyPayments(of: otherIdentity), [])
        XCTAssertFalse(sample.isLegacyNoticeShown(of: otherIdentity))
        XCTAssertFalse(sample.isLegacyImportDone(of: otherIdentity))
    }

    func testWhatTheUserChoseIsWrittenAsInTheSample() throws {
        let sample = try sample()
        let payee = Data(repeating: 6, count: 32)
        let (first, second) = (
            RequestId(payee: payee, requestHash: Data(repeating: 0x2A, count: 32)).key,
            RequestId(payee: payee, requestHash: Data(repeating: 0x2B, count: 32)).key
        )
        let (set, asked) = (Data(repeating: 0x77, count: 32).hex, Data(repeating: 0x88, count: 32).hex)
        let limits = PaykitAllowanceLimits(perPaymentUsd: 5, monthlyUsd: 50)
        var backup = PaykitWalletBackup()

        backup.setAllowanceLimits(limits, record: set, of: identity)
        backup.setAllowancePresented(record: asked, of: identity)
        backup.setSubscriptionPresented(request: first, of: identity)
        backup.dismissPeriod(startingAt: 1_767_225_600_000, request: first, of: identity)
        backup.dismissPeriod(startingAt: 1_769_904_000_250, request: first, of: identity)

        func entries(_ part: String, in backup: PaykitWalletBackup) -> [String: JSONValue] {
            backup.parts[part]?.object?[identity.hex]?.object ?? [:]
        }
        XCTAssertEqual(entries("allowances", in: backup), entries("allowances", in: sample).filter { [set, asked].contains($0.key) })
        XCTAssertEqual(entries("subscriptions", in: backup), entries("subscriptions", in: sample).filter { $0.key == first })
        XCTAssertEqual(sample.allowanceLimits(of: identity), [set: limits], "Limits of a later version aren't known")
        XCTAssertEqual(sample.presentedAllowances(of: identity), [asked])
        XCTAssertEqual(sample.presentedSubscriptions(of: identity), [first, second])
        XCTAssertEqual(sample.dismissedPeriods(of: identity), [first: [1_767_225_600_000, 1_769_904_000_250]])
        XCTAssertEqual(
            sample.allowanceLimits(of: otherIdentity).values.map { $0 }, [PaykitAllowanceLimits(perPaymentUsd: 20, monthlyUsd: 200)],
            "Each identity has its own"
        )
        XCTAssertEqual(sample.presentedSubscriptions(of: otherIdentity), [])
    }

    func testBothAppsRecordsComeBackAndTheNextBackupCarriesEveryPartOn() throws {
        let sample = try sample()
        try saved.update { $0.add(sample) }

        try records.restore()

        XCTAssertEqual(records.usdtContacts.all(), sample.usdtContacts)
        XCTAssertEqual(records.receipts.load(), sample.receipts.sorted())
        XCTAssertEqual(restored(iosRequest), try sampleOrder())
        XCTAssertEqual(restored(dollarRequest)?.sats, 5123)
        XCTAssertEqual(restored(dollarRequest)?.price, PaykitAmount(asset: .usd, atomic: 500), "What it takes in USDT isn't its price")
        XCTAssertEqual(restored(dollarRequest)?.usdtUnits, 5_000_000)
        XCTAssertEqual(restored(dollarRequest)?.usdtReceived?.units, 5_000_000)
        XCTAssertEqual(restored(dollarRequest)?.usdtPaymentFit, .verified)
        XCTAssertEqual(restored(dollarRequest)?.receipt, try PaykitSentReceipt(
            msgId: "eeeeffff-1111-4222-8333-000000000001", state: .sent, payments: [XCTUnwrap(sample.receipts.first { $0.hasSuffix(":12") })]
        ))
        XCTAssertEqual(restored(usdtRequest)?.usdtUnits, 2_500_000)
        XCTAssertEqual(orders.saved.count, 3, "Neither a status this version doesn't know nor another identity's request is shown")
        XCTAssertEqual(try saved.current().locksReaders(of: identity), [Data(repeating: 0x77, count: 32), Data(repeating: 0x88, count: 32)])
        XCTAssertEqual(try records.snapshot().parts.filter { $0.key != "receipts" }, sample.parts.filter { $0.key != "receipts" })
        XCTAssertEqual(try Set(records.snapshot().receipts), Set(sample.receipts))
    }

    func testThisPhonesRecordsAreWrittenAsTheOtherAppReadsThem() throws {
        var unclear = try sampleOrder()
        unclear.requestHash = nil
        unclear.status = .sending
        try orders.save([unclear])
        XCTAssertTrue(try records.snapshot().isEmpty, "A request whose send may have failed isn't backed up")
        var subscription = try sampleOrder()
        subscription.frequency = .monthly
        try orders.save([subscription])
        XCTAssertTrue(try records.snapshot().isEmpty, "A subscription would come back as a one-time request, and Paykit has all of it")
        try orders.save([sampleOrder()])
        try records.usdtContacts.set("contact", forTransfer: "transfer")
        records.receipts.restore(["HASH"])

        let snapshot = try records.snapshot()

        let entry = try XCTUnwrap(sample().sentRequests(of: identity)[iosRequest])
        XCTAssertEqual(snapshot.parts, [
            "usdtContacts": .object([identity.hex: .object(["transfer": .string("contact")])]), "receipts": .array([.string("hash")]),
            "sentRequests": .object([identity.hex: .object([iosRequest: entry])]),
        ])
    }

    func testARestoreReplacesNothingThisPhoneHas() throws {
        let sample = try sample()
        var here = try sampleOrder()
        here.status = .cancelled
        try orders.save([here])
        let transfer = try XCTUnwrap(sample.usdtContacts[identity.hex]?.keys.first)
        try records.usdtContacts.set("here", forTransfer: transfer)
        try saved.update { $0.add(sample) }

        try records.restore()
        try records.restore()

        XCTAssertEqual(records.usdtContacts.all()[identity.hex]?[transfer], "here")
        XCTAssertEqual(restored(iosRequest), here)
        XCTAssertEqual(orders.saved.count, 3)
        XCTAssertEqual(try records.snapshot().sentRequests(of: identity)[iosRequest]?.object?["status"], .string("cancelled"))
    }

    func testAUsdtTransferShowsItsContactOnlyToTheIdentityThatPaid() throws {
        let me = "pubky3rsduhcxpw74snwyct86m38c63j3pq8x4ycqikxg64roik8yw5xg"
        let other = "pubky7don8zi885feihpjsyx7t53srod6z1n4xjiyaaxucpqarm6sh85o"
        let (identity, otherIdentity) = try (PaykitWalletContacts.peer(me), PaykitWalletContacts.peer(other))
        enrolled = identity
        try records.usdtContacts.set("mine", forTransfer: "1")
        try records.keep()
        enrolled = otherIdentity
        try records.restore()
        try records.usdtContacts.set("theirs", forTransfer: "2")

        XCTAssertNil(records.usdtContacts.contact(forTransfer: "1", of: other))
        XCTAssertEqual(records.usdtContacts.contact(forTransfer: "2", of: other), "theirs")
        XCTAssertEqual(records.usdtContacts.contact(forTransfer: "1", of: me), "mine", "It is there again once they are back")
        XCTAssertNil(records.usdtContacts.contact(forTransfer: "1", of: nil))
        XCTAssertEqual(try records.snapshot().parts["usdtContacts"], .object([
            identity.hex: .object(["1": .string("mine")]), otherIdentity.hex: .object(["2": .string("theirs")]),
        ]))
    }

    /// What two phones backed up of one request, field by field: what the first has stays.
    private func merged(_ here: [String: JSONValue], _ there: [String: JSONValue]) -> PaykitWalletBackup {
        [here, there].reduce(into: PaykitWalletBackup()) { all, request in
            all.add(PaykitWalletBackup(parts: ["sentRequests": .object([identity.hex: .object([dollarRequest: .object(request)])])]))
        }
    }

    /// The backup's own request is read without the transfer, which its receipt doesn't name.
    func testARestoreUsesATransferThatTheBackupHasOnlyBesideAReceiptNamingAnotherPayment() throws {
        let transfer = PaykitUsdtReceived(transfer: "0xab:7", units: 5_000_000, receivedAtMs: 2)
        var here = try sampleOrder()
        here.status = .paid
        here.receipt = PaykitSentReceipt(msgId: "m", state: .sent, payments: [transfer.transfer])
        var other = here
        other.requestHash = Data(repeating: 0x33, count: 32)
        other.usdtReceived = transfer
        other.receipt = PaykitSentReceipt(msgId: "n", state: .sent, payments: ["0xcd:1"])
        let request = try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(PaykitBackedUpRequest(other)))
        try saved.update {
            $0 = PaykitWalletBackup(parts: ["sentRequests": .object([identity.hex: .object([usdtRequest: request])])])
        }
        try orders.save([here])

        try records.restore()

        XCTAssertEqual(restored(iosRequest)?.usdtReceived, transfer)
        XCTAssertNil(restored(usdtRequest)?.usdtReceived)
    }

    func testTheReceiptOfAnotherPhonesBackupMakesARequestPaidAlsoOneThatIsNotHereYet() throws {
        let paid = try XCTUnwrap(sample().sentRequests(of: identity)[dollarRequest]?.object)
        var open = paid
        (open["receipt"], open["usdtReceived"], open["status"]) = (nil, nil, .string("requested"))
        let merged = merged(open, paid)
        try saved.update { $0 = merged }
        try records.restore()
        var receipted = try XCTUnwrap(restored(dollarRequest))
        XCTAssertEqual(receipted.shownStatus(), .paid)
        XCTAssertEqual(receipted.usdtPaymentFit, .verified)

        receipted.status = .requested
        try orders.save([receipted])
        try records.restore()

        XCTAssertEqual(orders.saved.map { $0.shownStatus() }, [.paid])
        XCTAssertEqual(orders.saved.map(\.usdtPaymentFit), [.verified])
    }

    /// The proof one phone knew named a transfer that didn't pay the request; the other phone knew what did.
    func testARequestTakesNoUsdtTransferThatItsReceiptDoesNotName() throws {
        let paid = try XCTUnwrap(sample().sentRequests(of: identity)[dollarRequest]?.object)
        var unpaid = paid
        (unpaid["receipt"], unpaid["status"]) = (nil, .string("proofReceived"))
        let whole = try JSONDecoder().decode(PaykitBackedUpRequest.self, from: JSONEncoder().encode(JSONValue.object(paid)))
        var (open, holder) = try (
            XCTUnwrap(whole.order(id: XCTUnwrap(UUID(uuidString: dollarRequest)))), XCTUnwrap(whole.order(id: UUID()))
        )
        (open.status, open.receipt, open.usdtReceived) = (.requested, nil, nil)
        (holder.status, holder.receipt, holder.requestHash) = (.requested, nil, Data(repeating: 0x44, count: 32))
        for payment in [String(repeating: "11", count: 32), "0x\(String(repeating: "8d", count: 32)):3"] {
            var known = paid
            known["usdtReceived"] = nil
            known["receipt"] = .object(["msgId": .string("m"), "payments": .array([.string(payment)])])
            let merged = merged(unpaid, known)
            try saved.update { $0 = merged }
            for here in [[], [open]] {
                try orders.save([holder] + here)

                try records.restore()

                XCTAssertEqual(orders.saved.first, holder, payment)
                XCTAssertEqual(orders.saved.map { $0.shownStatus(at: holder.createdAt) }, [.requested, .paid], payment)
                XCTAssertNil(orders.saved.last?.usdtReceived, payment)
                XCTAssertEqual(orders.saved.last?.receipt?.payments, [payment])
            }

            // Nor does it keep the transfer from the request it paid, which comes back later.
            try orders.save([])
            try records.restore()
            var other = paid
            other["requestHash"] = .string(String(repeating: "44", count: 32))
            let credited = PaykitWalletBackup(
                parts: ["sentRequests": .object([identity.hex: .object([holder.id.uuidString.lowercased(): .object(other)])])]
            )
            try saved.update { $0 = credited }

            try records.restore()

            XCTAssertEqual(orders.saved.map(\.usdtPaymentFit), [nil, .verified], payment)
        }
    }

    func testARequestThatAnotherPhoneKnowsIsPaidIsPaidHereAlsoBeforeItsReceiptIsSent() throws {
        var paid = try XCTUnwrap(sample().sentRequests(of: identity)[dollarRequest]?.object)
        paid["receipt"] = nil
        let backup = merged(paid, paid)
        try saved.update { $0 = backup }
        try records.restore()
        let expected = try XCTUnwrap(restored(dollarRequest))
        XCTAssertEqual(expected.shownStatus(), .paid)
        var open = expected
        (open.status, open.usdtReceived) = (.requested, nil)
        try orders.save([open])

        try records.restore()

        XCTAssertEqual(orders.saved, [expected])
    }

    func testARequestIsPaidAsTheOneOfTwoBackupsThatKnowsSoSaysWhicheverIsFirst() throws {
        let receipted = try XCTUnwrap(sample().sentRequests(of: identity)[dollarRequest]?.object)
        let transfer = receipted["usdtReceived"]?.object?["transfer"]?.string
        var paid = receipted
        paid["receipt"] = nil
        var open = paid
        open["status"] = .string("proofReceived")
        open["usdtReceived"] = .object(["transfer": .string("another"), "units": .int(1), "receivedAt": .int(1_766_361_800_000)])
        var timed = open
        (timed["status"], timed["paidAt"], timed["paidWith"]) = (.string("accepted"), .int(1_766_361_900_000), .string("onchain"))
        let expected: [([String: JSONValue], PaykitSentRequest.Status, UInt64?, PaykitMethodAttempt.Rail?, String?)] = [
            (receipted, .paid, nil, nil, transfer), (paid, .paid, nil, nil, transfer),
            (timed, .accepted, 1_766_361_900_000, .onchain, "another"),
        ]
        for (copy, status, paidAt, paidWith, transfer) in expected {
            for backup in [merged(open, copy), merged(copy, open)] {
                try orders.save([])
                try saved.update { $0 = backup }

                try records.restore()

                let request = try XCTUnwrap(restored(dollarRequest))
                XCTAssertEqual(request.status, status)
                XCTAssertEqual(request.shownStatus(), .paid)
                XCTAssertEqual(request.paidAtMs, paidAt)
                XCTAssertEqual(request.paidWith, paidWith)
                XCTAssertEqual(request.usdtReceived?.transfer, transfer)
                XCTAssertEqual(request.usdtPaymentFit, copy["receipt"] == nil ? nil : .verified)
            }
        }
    }

    /// A transfer that didn't pay the request can be known here, or beside a payment whose receipt isn't there yet.
    func testARequestShowsTheUsdtTransferThatPaidItAsTheOneThatKnowsSoSays() throws {
        let receipted = try XCTUnwrap(sample().sentRequests(of: identity)[dollarRequest]?.object)
        let transfer = receipted["usdtReceived"]?.object?["transfer"]?.string
        var paid = receipted
        paid["receipt"] = nil
        var unclear = paid
        unclear["usdtReceived"] = .object(["transfer": .string("another"), "units": .int(1), "receivedAt": .int(1_766_361_800_000)])
        let backup = merged(unclear, unclear)
        try saved.update { $0 = backup }
        try records.restore()
        let credited = try XCTUnwrap(restored(dollarRequest))
        XCTAssertEqual(credited.usdtReceived?.transfer, "another")
        var open = credited
        open.status = .proofReceived
        try orders.save([open])
        let known = merged(paid, paid)
        try saved.update { $0 = known }

        try records.restore()

        XCTAssertEqual(orders.saved.map(\.status), [.paid])
        XCTAssertEqual(orders.saved.map { $0.usdtReceived?.transfer }, [transfer])

        for backup in [merged(unclear, receipted), merged(receipted, unclear)] {
            for here in [[], [open], [credited]] {
                try orders.save(here)
                try saved.update { $0 = backup }

                try records.restore()

                XCTAssertEqual(orders.saved.map(\.status), [.paid])
                XCTAssertEqual(orders.saved.map { $0.usdtReceived?.transfer }, [transfer])
                XCTAssertEqual(orders.saved.map(\.usdtPaymentFit), [.verified])
            }
        }
    }

    func testARequestEndedAsTheOneOfTwoBackupsThatKnowsSoSaysUnlessItWasPaid() throws {
        var paid = try XCTUnwrap(sample().sentRequests(of: identity)[dollarRequest]?.object)
        paid["receipt"] = nil
        var open = paid
        (open["usdtReceived"], open["status"]) = (nil, .string("requested"))
        var sending = open
        sending["status"] = .string("sending")
        for status in [PaykitSentRequest.Status.failed, .cancelled] {
            var ended = open
            ended["status"] = .string(status.rawValue)
            for (other, expected) in [(open, status), (sending, status), (paid, .paid)] {
                for backup in [merged(other, ended), merged(ended, other)] {
                    try orders.save([])
                    try saved.update { $0 = backup }

                    try records.restore()

                    XCTAssertEqual(orders.saved.map(\.status), [expected], status.rawValue)
                }
            }
        }
    }

    func testARequestWithItsReceiptTakesTheUsdtTransferFromACopyWithTheSameOneOnly() throws {
        let paid = try XCTUnwrap(sample().sentRequests(of: identity)[dollarRequest]?.object)
        let backup = merged(paid, paid)
        try saved.update { $0 = backup }
        try records.restore()
        let whole = try XCTUnwrap(restored(dollarRequest))
        XCTAssertEqual(whole.usdtPaymentFit, .verified)
        var here = whole
        here.receipt?.payments = nil
        here.usdtReceived = nil
        try orders.save([here])

        try records.restore()

        XCTAssertEqual(orders.saved, [whole])

        here.receipt = PaykitSentReceipt(msgId: "another", state: .sent)
        try orders.save([here])
        try records.restore()
        XCTAssertEqual(orders.saved, [here])
    }

    func testMissingAndUnreadablePartsRestoreNothing() throws {
        for json in [
            "{}", #"{"usdtContacts":1,"receipts":2,"sentRequests":{}}"#, #"{"usdtContacts":{"transfer":"contact","\#(identity.hex)":{}}}"#,
            #"{"sentRequests":{"\#(identity.hex)":{"no id":{}}}}"#,
        ] {
            let backup = try backup(json)
            try saved.update { $0 = backup }

            try records.restore()

            XCTAssertEqual(records.usdtContacts.all(), [:], json)
            XCTAssertEqual(records.receipts.load(), [], json)
            XCTAssertEqual(orders.saved, [], json)
        }
    }

    func testAnotherIdentitysRequestsStayInTheBackupAndAreNotShown() throws {
        let sample = try sample()
        enrolled = otherIdentity
        try saved.update { $0.add(sample) }

        try records.restore()

        XCTAssertEqual(orders.saved.map(\.note), ["Another identity"])
        XCTAssertEqual(try records.snapshot().sentRequests(of: identity), sample.sentRequests(of: identity))
    }

    func testOnlyAReceiptThePayerHasIsBackedUp() throws {
        var order = try sampleOrder()
        order.status = .paid
        let sent = PaykitSentReceipt(msgId: "m", state: .sent, payments: ["hash"])
        // Paykit is asked again after a restore for one on its way, and for one whose payment isn't known.
        let unknown = PaykitSentReceipt(msgId: "m", state: .unknown, payments: ["hash"])
        let others = [
            PaykitSentReceipt(msgId: "m", state: .sending, payments: ["hash"]),
            PaykitSentReceipt(msgId: "m", state: .failed, payments: ["hash"]),
            PaykitSentReceipt(msgId: "m", state: .sent),
        ]
        for (receipt, expected) in others.map({ ($0, nil) }) + [(sent, sent), (unknown, unknown)] {
            order.receipt = receipt
            XCTAssertEqual(PaykitBackedUpRequest(order)?.order(id: order.id)?.receipt, expected)
        }
    }

    @MainActor
    func testAReceiptOfUnknownDeliveryKeepsItsPaymentLineAndNeverReplacesASentOne() throws {
        var unknown = try sampleOrder()
        unknown.status = .paid
        unknown.usdtReceived = PaykitUsdtReceived(transfer: "0xab:7", units: 5_000_000, receivedAtMs: 1)
        unknown.receipt = PaykitSentReceipt(msgId: "m", state: .unknown, payments: ["0xab:7"])
        var sent = unknown
        sent.receipt?.state = .sent

        let restored = try XCTUnwrap(PaykitBackedUpRequest(unknown)?.order(id: unknown.id))

        XCTAssertEqual(restored.usdtPaymentFit, .verified)
        XCTAssertEqual(
            PaymentRequestEntry.sent(restored).statusText,
            t("wallet__payment_request_payment_verified") + " · " + usdtExactAmount(5_000_000) + " USDT"
        )
        XCTAssertEqual(PaykitRestoredReceipts.sent(of: [restored]), [])
        XCTAssertEqual(PaykitReceipts.states(of: [restored]), [:])
        var here = sent
        here.fill(from: restored)
        XCTAssertEqual(here.receipt?.state, .sent)

        let fields = try [unknown, sent].map { order in
            try XCTUnwrap(JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(PaykitBackedUpRequest(order))).object)
        }
        var explicit = fields[1]
        var receipt = try XCTUnwrap(explicit["receipt"]?.object)
        receipt["deliveryUnknown"] = .bool(false)
        explicit["receipt"] = .object(receipt)
        let pairs = [(fields[0], fields[1], false), (fields[1], fields[0], false), (fields[0], fields[0], true), (fields[0], explicit, false)]
        for (first, second, isUnknown) in pairs {
            let all = merged(first, second).parts["sentRequests"]?.object?[identity.hex]?.object
            let kept = try XCTUnwrap(all?[dollarRequest]?.object?["receipt"]?.object)
            XCTAssertEqual(kept["msgId"], .string("m"))
            XCTAssertEqual(kept["payments"], .array([.string("0xab:7")]))
            XCTAssertEqual(kept["deliveryUnknown"], isUnknown ? .bool(true) : nil)
        }
    }

    /// One phone kept a transfer that didn't pay the request, and Paykit named the receipt there without its payments.
    func testTheTransferThatAReceiptNamesWinsOverAnotherOne() throws {
        var other = try sampleOrder()
        other.status = .paid
        other.usdtReceived = PaykitUsdtReceived(transfer: "0xaa:1", units: 1_000_000, receivedAtMs: 1)
        other.receipt = PaykitSentReceipt(msgId: "m", state: .sent)
        var credited = other
        credited.usdtReceived = PaykitUsdtReceived(transfer: "0xab:7", units: 5_000_000, receivedAtMs: 2)
        credited.receipt?.payments = ["0xab:7"]

        // A backup can hold the receipt's payments beside the other transfer.
        var mixed = credited
        mixed.usdtReceived = other.usdtReceived
        let fields = try [mixed, credited].map { order in
            try XCTUnwrap(JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(PaykitBackedUpRequest(order))).object)
        }
        for (first, second) in [(0, 1), (1, 0)] {
            let all = merged(fields[first], fields[second]).parts["sentRequests"]?.object?[identity.hex]?.object
            XCTAssertEqual(all?[dollarRequest]?.object?["usdtReceived"], fields[1]["usdtReceived"])
        }
    }

    func testTheRecordsOfAStoreThatIsRemovedStayInTheWalletBackup() throws {
        var paid = try sampleOrder()
        paid.status = .paid
        paid.receipt = PaykitSentReceipt(msgId: "m", state: .sent, payments: ["hash"])
        try orders.save([paid])
        let before = try records.snapshot()

        try records.keep()
        try orders.save([])
        enrolled = otherIdentity

        XCTAssertEqual(before.receipts, ["hash"])
        XCTAssertEqual(try records.snapshot(), before)
        enrolled = identity
        try records.restore()
        XCTAssertEqual(restored(iosRequest)?.note, "Coffee")
    }

    func testAStoreThatNothingSaysWhoseItIsLeavesNoRecords() throws {
        enrolled = nil
        records.receipts.restore(["hash"])

        try records.keep()

        XCTAssertTrue(try saved.current().isEmpty)
    }

    func testEachChangeOfABackedUpRecordAsksForABackupAndNoOtherChangeDoes() async throws {
        let contacts = try await backupsAskedFor {
            try records.usdtContacts.set("contact", forTransfer: "transfer")
            try records.usdtContacts.set("contact", forTransfer: "transfer")
        }
        XCTAssertEqual(contacts, 1)

        let order = try sampleOrder()
        let restored = try await backupsAskedFor {
            try requests.restore([order])
            try requests.restore([order])
        }
        XCTAssertEqual(restored, 1)

        var other = order
        other.record = Data([1])
        XCTAssertFalse(PaykitBackedUpRecords.isChanged(from: [order], to: [other]), "Paykit tells its record again")
        other.status = .paid
        XCTAssertTrue(PaykitBackedUpRecords.isChanged(from: [order], to: [other]))
        var sending = other
        sending.receipt = PaykitSentReceipt(msgId: "m", state: .sending, payments: ["hash"])
        XCTAssertFalse(PaykitBackedUpRecords.isChanged(from: [other], to: [sending]), "Paykit withdraws a receipt on its way at a restore")
        var sent = sending
        sent.receipt?.state = .sent
        XCTAssertTrue(PaykitBackedUpRecords.isChanged(from: [sending], to: [sent]))

        var subscription = order
        subscription.frequency = .monthly
        var paid = subscription
        paid.periodReceipts = [PaykitSentReceipt(msgId: "m", state: .sent, payments: ["hash"])]
        XCTAssertTrue(PaykitBackedUpRecords.isChanged(from: [subscription], to: [paid]), "The backup carries the payments with a receipt")
    }

    func testRecordsThatCantBeReadNowFailTheBackupInsteadOfLeavingItEmpty() throws {
        // A folder in its place is there and can't be read.
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: url) }
        var records = records
        records.receipts.orders = PaykitSentRequestFile(url: url)

        XCTAssertThrowsError(try records.snapshot())
        XCTAssertThrowsError(try records.keep())
        records.receipts.orders = orders
        records.identity = { throw KeychainError.failedToLoad }
        XCTAssertThrowsError(try records.snapshot())
        XCTAssertThrowsError(try records.keep())
        XCTAssertTrue(try saved.current().isEmpty)
    }

    func testRequestsReadWhileAnotherIdentityTakesTheStoreOverAreNotFiledUnderIt() throws {
        try orders.save([sampleOrder()])
        var records = records
        records.receipts.orders = ReplacedSentRequests(requests: orders) {
            try? self.orders.save([])
            self.enrolled = self.otherIdentity
        }

        XCTAssertThrowsError(try records.snapshot()) { XCTAssertTrue($0 is WalletBackupSnapshotError, "The backup is made again") }
        XCTAssertTrue(try records.snapshot().sentRequests(of: otherIdentity).isEmpty)
    }

    func testADamagedTimeCrashesNothing() throws {
        for (time, expiry) in [("18446744073709551615", nil), ("0", 0)] as [(String, UInt64?)] {
            let request = #"{"payer":"a","sats":1,"note":"","createdAt":\#(time),"expiresAt":\#(time),"status":"requested"}"#
            let backedUp = try JSONDecoder().decode(PaykitBackedUpRequest.self, from: Data(request.utf8))
            var order = try XCTUnwrap(backedUp.order(id: UUID()))
            XCTAssertEqual(try XCTUnwrap(PaykitBackedUpRequest(order)).expiresAt, expiry)
            XCTAssertEqual(order.proposalExpiresAtMs, expiry)
            order.usdCents = 1
            XCTAssertEqual(order.paymentDeadlineMs, expiry.map { $0 + 86_400_000 })
            order.usdtReceived = PaykitUsdtReceived(transfer: "0xab:1", units: 1, receivedAtMs: .max)
            XCTAssertEqual(order.usdtPaymentFit, expiry == nil ? nil : .afterExpiry)
        }
        let early = PaykitSentRequest(
            id: UUID(), payer: "a", sats: 1, note: "", createdAt: Date(timeIntervalSince1970: -1), expiresAt: Date(timeIntervalSince1970: -1),
            invoice: nil, address: nil, requestHash: Data([1])
        )
        XCTAssertEqual(PaykitBackedUpRequest(early)?.createdAt, 0)
        XCTAssertNil(PaykitBackedUpRequest(early)?.expiresAt)
        XCTAssertNil(early.proposalExpiresAtMs)
    }

    func testADamagedFileLeavesOutItsOwnPartAloneAndTheSavedCopyStillGoesIn() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(suite).json")
        try Data("not json".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        var records = records
        records.receipts.orders = PaykitSentRequestFile(url: url)
        try records.usdtContacts.set("contact", forTransfer: "transfer")
        records.receipts.restore(["hash"])
        let earlier = try sample()
        try saved.update { $0.add(earlier) }

        let snapshot = try records.snapshot()

        var contacts = earlier.usdtContacts
        contacts[identity.hex]?["transfer"] = "contact"
        XCTAssertEqual(snapshot.usdtContacts, contacts)
        XCTAssertEqual(Set(snapshot.receipts), Set(earlier.receipts + ["hash"]))
        XCTAssertEqual(snapshot.sentRequests(of: identity), earlier.sentRequests(of: identity))
        try records.keep()
        XCTAssertEqual(try saved.current(), snapshot)
    }
}

/// The stored requests, with a change that lands right after they were read.
private struct ReplacedSentRequests: PaykitSentRequestStoring, @unchecked Sendable {
    let requests: PaykitMemorySentRequests
    let afterLoad: () -> Void

    func load() throws -> [PaykitSentRequest] {
        defer { afterLoad() }
        return requests.saved
    }

    func save(_ requests: [PaykitSentRequest]) throws {
        try self.requests.save(requests)
    }
}
