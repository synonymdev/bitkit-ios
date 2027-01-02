@testable import Bitkit
import BitkitCore
import LDKNode
import XCTest

final class ActivityListSyncTests: XCTestCase {
    private let database = FileManager.default.temporaryDirectory
        .appendingPathComponent("ActivityListSyncTests-\(UUID().uuidString)", isDirectory: true)

    override func setUp() async throws {
        try await super.setUp()
        snapshotAppDefaults("activityDetachedContacts")
        _ = Bitkit.CoreService.shared
        await drainCoreServiceQueue()
        try FileManager.default.createDirectory(at: database, withIntermediateDirectories: true)
        _ = try initDb(basePath: database.path)
    }

    override func tearDown() async throws {
        await drainCoreServiceQueue()
        await repointCoreToAppStorage()
        try? FileManager.default.removeItem(at: database)
        try await super.tearDown()
    }

    @MainActor
    func testTheContactAssignedLastStaysWhenAnEarlierOneStillWaitsForTheSync() async throws {
        let (earlier, later) = ("pubky-earlier", "pubky-later")
        let activity = Bitkit.CoreService.shared.activity
        try await activity.insert(.onchain(OnchainActivity(
            walletId: WalletScope.default, id: "payment", txType: .received, txId: "tx", value: 1000, fee: 1, feeRate: 1,
            address: "bcrt1q", confirmed: true, timestamp: 1, isBoosted: false, boostTxIds: [], isTransfer: false,
            doesExist: true, confirmTimestamp: nil, channelId: nil, transferTxId: nil, contact: nil, createdAt: nil,
            updatedAt: nil, seenAt: nil
        )))
        let started = expectation(description: "First sync suspended")
        var resume: CheckedContinuation<Void, Never>?
        let model = Bitkit.ActivityListViewModel(
            transferService: Bitkit.TransferService(lightningService: .shared),
            listPayments: {
                await withCheckedContinuation {
                    resume = $0
                    started.fulfill()
                }
                return nil
            }
        )

        let first = Task { try await model.setContact(earlier, forPaymentId: "payment") }
        await fulfillment(of: [started], timeout: 5)
        try await model.setContact(later, forPaymentId: "payment")
        resume?.resume()
        try await first.value

        guard case let .onchain(payment) = try await activity.getActivity(id: "payment") else { return XCTFail("No payment") }
        XCTAssertEqual(payment.contact, later)
    }

    @MainActor
    func testWipeDrainsPaymentEnumerationBeforeClearingTheOriginalWallet() async throws {
        let admission = WalletOperationAdmission()
        let activity = Bitkit.ActivityService(coreService: .shared)
        activity.setPrivatePaykitContactResolvers(invoice: nil, onchainAddresses: nil,
                                                  receiptOperation: { try await admission.withReceiptAttribution($0) })
        let originalActivity = Bitkit.CoreService.shared.activity
        Bitkit.CoreService.shared.activity = activity
        defer { Bitkit.CoreService.shared.activity = originalActivity }
        let entered = expectation(description: "Payment enumeration suspended")
        var continuation: CheckedContinuation<Void, Never>?
        let hash = String(repeating: "a", count: 64)
        let payment = LDKNode.PaymentDetails(
            id: hash, kind: .bolt11(hash: hash, preimage: nil, secret: nil, description: nil, bolt11: nil),
            amountMsat: 5_000_000, feePaidMsat: 0, direction: .inbound, status: .succeeded,
            latestUpdateTimestamp: UInt64(Date().timeIntervalSince1970)
        )
        let model = Bitkit.ActivityListViewModel(transferService: Bitkit.TransferService(
            lightningService: .shared
        ), listPayments: {
            await withCheckedContinuation {
                continuation = $0
                entered.fulfill()
            }
            return [payment]
        })
        let syncing = Task { try await model.syncLdkNodePayments() }
        await fulfillment(of: [entered], timeout: 3)
        admission.beginWipe()
        let wiping = Task {
            await admission.drain()
            try await activity.removeAll()
        }
        continuation?.resume()
        do {
            try await syncing.value
            XCTFail("Old payment enumeration entered storage after the wipe began")
        } catch is WalletOperationAdmission.WalletWipingError {}
        try await wiping.value
        admission.endWipe()
        let rows = try await activity.get(walletId: WalletScope.default)
        XCTAssertTrue(rows.isEmpty)
        try await activity.syncLdkNodePayments([payment])
        let replacementRows = try await activity.get(walletId: WalletScope.default)
        XCTAssertEqual(replacementRows.count, 1, "Fresh replacement sync must be admitted after wipe releases")
    }

    /// The failed payment of the invoice was made without the contact that the later one pays.
    func testAnOpenPaymentOfAnEarlierFailuresInvoiceShowsWithItsContactUnlessTheUserRemovedIt() async throws {
        let previous = Bitkit.ActivityService.openPaymentContact
        defer { Bitkit.ActivityService.openPaymentContact = previous }
        let activity = Bitkit.ActivityService(coreService: .shared)
        let contact = try PaykitWalletContacts.publicKey(PaykitTestIdentity.payee)
        for isRemoved in [false, true] {
            let hash = String(repeating: isRemoved ? "b" : "a", count: 64)
            func payment(_ status: LDKNode.PaymentStatus, at time: UInt64) -> LDKNode.PaymentDetails {
                LDKNode.PaymentDetails(
                    id: hash, kind: .bolt11(hash: hash, preimage: nil, secret: nil, description: nil, bolt11: nil),
                    amountMsat: 5_000_000, feePaidMsat: 0, direction: .outbound, status: status, latestUpdateTimestamp: time
                )
            }
            var attempt = PaykitMethodAttempt(
                attemptId: "a1", endpoint: PaykitBitcoin.lightningBolt11, payload: "lnbcrt1", amountValue: "0.00005", rail: .lightning,
                createdAtMs: 300_000
            )
            attempt.payee = PaykitTestIdentity.payee
            let journal = PaykitMethodJournal(store: PaykitMemoryJournalStore([attempt]))
            Bitkit.ActivityService.openPaymentContact = { journal.openContact(forPaymentHash: $0) }
            try await activity.syncLdkNodePayments([payment(.failed, at: 200)])
            if isRemoved {
                try await activity.setContact(nil, forActivity: hash)
            }

            // What a payment that the node took leaves in the journal.
            try journal.beginLightningSend("a1", bolt11: "lnbcrt1", paymentHash: hash, sparkAttemptsBefore: nil, sparkNumberBefore: nil)
            try journal.admitLightningSend("a1", on: .ldk, nodeRecordMsBefore: 200_000)
            try journal.update("a1") { $0.nodeRecordMsBefore = 0 }
            try await activity.syncLdkNodePayments([payment(.pending, at: 300)])

            guard case let .lightning(row)? = try await activity.getActivity(id: hash) else { return XCTFail("No payment") }
            XCTAssertEqual(row.status, .pending)
            XCTAssertEqual(row.contact, isRemoved ? nil : contact)
            let ofContact = try await activity.get(contact: contact).map(ActivityScope.id(of:))
            XCTAssertEqual(ofContact.contains(hash), !isRemoved)
        }
    }

    func testAnEarlierFailureShowsAsTheLaterPaymentOfItsInvoiceOnlyWhileThatIsOpen() async throws {
        let previous = Bitkit.ActivityService.paymentsMadeAgain
        defer { Bitkit.ActivityService.paymentsMadeAgain = previous }
        let activity = Bitkit.ActivityService(coreService: .shared)
        let hash = String(repeating: "a", count: 64)
        func sync(
            _ status: LDKNode.PaymentStatus, at time: UInt64, paidAgain: [String: Bitkit.ActivityService.PaymentMadeAgain]
        ) async throws -> LightningActivity? {
            Bitkit.ActivityService.paymentsMadeAgain = { paidAgain }
            try await activity.syncLdkNodePayments([LDKNode.PaymentDetails(
                id: hash, kind: .bolt11(hash: hash, preimage: nil, secret: nil, description: nil, bolt11: nil),
                amountMsat: 1_000_000, feePaidMsat: 0, direction: .outbound, status: status, latestUpdateTimestamp: time
            )])
            guard case let .lightning(row)? = try await activity.get(walletId: WalletScope.default).first else { return nil }
            return row
        }
        let again = [hash: Bitkit.ActivityService.PaymentMadeAgain(earlierRecordMs: 200_000, msats: 5_000_000, createdAtMs: 300_500)]

        let alone = try await sync(.failed, at: 200, paidAgain: [:])
        XCTAssertEqual(alone?.status, .failed)
        for _ in 0 ..< 2 {
            let open = try await sync(.failed, at: 200, paidAgain: again)
            XCTAssertEqual(open?.status, .pending, "The next sync of the same failure changes nothing")
            XCTAssertEqual(open?.value, 5000, "The first try was for 1,000")
            XCTAssertEqual(open?.timestamp, 300)
        }
        let later = try await sync(.failed, at: 301, paidAgain: again)
        XCTAssertEqual(later?.status, .failed, "The later payment failed")
        let paid = try await sync(.succeeded, at: 302, paidAgain: [:])
        XCTAssertEqual(paid?.status, .succeeded)
        let afterwards = try await sync(.failed, at: 200, paidAgain: again)
        XCTAssertEqual(afterwards?.status, .succeeded, "Nothing changes a success")
    }

    @MainActor
    func testOverlappingSyncsDoNotLoadPaymentsAndUnavailableNodeAllowsRetry() async throws {
        let started = expectation(description: "First payment list suspended")
        var resume: CheckedContinuation<Void, Never>?
        var loads = 0
        let model = Bitkit.ActivityListViewModel(
            transferService: Bitkit.TransferService(
                lightningService: .shared
            ),
            listPayments: {
                loads += 1
                if loads == 1 {
                    await withCheckedContinuation {
                        resume = $0
                        started.fulfill()
                    }
                }
                return nil
            }
        )
        let first = Task { try await model.syncLdkNodePayments() }
        await fulfillment(of: [started], timeout: 5)

        // Reproduce the burst of refresh callers while the node queue is suspended.
        for _ in 0 ..< 256 {
            try await model.syncLdkNodePayments()
        }
        let overlappingLoads = loads
        resume?.resume()
        try await first.value
        XCTAssertEqual(overlappingLoads, 1)

        // A nil list (node not ready) must release admission for a later refresh.
        try await model.syncLdkNodePayments()
        XCTAssertEqual(loads, 2)
    }
}
