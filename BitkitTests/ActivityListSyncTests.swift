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

    func testAnEarlierFailureShowsAsPendingOnlyWhileALaterPaymentOfItsInvoiceIsOpen() async throws {
        let previous = Bitkit.ActivityService.failuresPaidAgain
        defer { Bitkit.ActivityService.failuresPaidAgain = previous }
        let activity = Bitkit.ActivityService(coreService: .shared)
        let hash = String(repeating: "a", count: 64)
        func sync(_ status: LDKNode.PaymentStatus, at time: UInt64, paidAgain: [String: UInt64]) async throws -> BitkitCore.PaymentState? {
            Bitkit.ActivityService.failuresPaidAgain = { paidAgain }
            try await activity.syncLdkNodePayments([LDKNode.PaymentDetails(
                id: hash, kind: .bolt11(hash: hash, preimage: nil, secret: nil, description: nil, bolt11: nil),
                amountMsat: 5_000_000, feePaidMsat: 0, direction: .outbound, status: status, latestUpdateTimestamp: time
            )])
            guard case let .lightning(row)? = try await activity.get(walletId: WalletScope.default).first else { return nil }
            return row.status
        }
        let again = [hash: UInt64(200_000)]

        let alone = try await sync(.failed, at: 200, paidAgain: [:])
        XCTAssertEqual(alone, .failed)
        for _ in 0 ..< 2 {
            let open = try await sync(.failed, at: 200, paidAgain: again)
            XCTAssertEqual(open, .pending, "The next sync of the same failure changes nothing")
        }
        let later = try await sync(.failed, at: 201, paidAgain: again)
        XCTAssertEqual(later, .failed, "The later payment failed")
        let paid = try await sync(.succeeded, at: 202, paidAgain: [:])
        XCTAssertEqual(paid, .succeeded)
        let afterwards = try await sync(.failed, at: 200, paidAgain: again)
        XCTAssertEqual(afterwards, .succeeded, "Nothing changes a success")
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
