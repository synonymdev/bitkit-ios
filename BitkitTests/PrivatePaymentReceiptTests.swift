@testable import Bitkit
import BitkitCore
import LDKNode
import XCTest

final class PrivatePaymentReceiptTests: XCTestCase {
    private let database = FileManager.default.temporaryDirectory
        .appendingPathComponent("PrivatePaymentReceiptTests-\(UUID().uuidString)", isDirectory: true)

    override func setUp() async throws {
        try await super.setUp()
        snapshotAppDefaultsDomain()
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

    func testReceiptsCannotStartDuringAWipe() async throws {
        let admission = WalletOperationAdmission()
        admission.beginWipe()
        let activity = Bitkit.ActivityService(coreService: .shared, channelLookup: { _, _, _ in nil })
        activity.setPrivatePaykitContactResolvers(invoice: { _ in
            XCTFail("Rejected receipt reached invoice lookup")
            return nil
        }, onchainAddresses: { _, _ in
            XCTFail("Rejected receipt reached address lookup")
            return nil
        }, receiptOperation: { try await admission.withReceiptAttribution($0) })
        let hash = String(repeating: "a", count: 64)
        for payment in [invoicePayment(hash: hash), onchainPayment(txid: hash)] {
            do {
                try await activity.syncLdkNodePayments([payment])
                XCTFail("Receipt started while the wallet is being wiped")
            } catch {
                let underlying = (error as? Bitkit.AppError)?.underlyingError ?? error
                XCTAssertTrue(underlying is WalletOperationAdmission.WalletWipingError, "Unexpected error: \(error)")
            }
        }
        let details = LDKNode.TransactionDetails(amountSats: 5000, inputs: [], outputs: [])
        for confirmed in [false, true] {
            do {
                if confirmed {
                    try await activity.handleOnchainTransactionConfirmed(txid: hash, details: details)
                } else {
                    try await activity.handleOnchainTransactionReceived(txid: hash, details: details)
                }
                XCTFail("Rejected onchain event entered its storage path")
            } catch is WalletOperationAdmission.WalletWipingError {}
        }
        let storedDetails = try await Bitkit.ServiceQueue.background(.core) {
            try BitkitCore.getTransactionDetails(walletId: WalletScope.default, txId: hash)
        }
        XCTAssertNil(storedDetails)
        let rows = try await activity.get(walletId: WalletScope.default)
        XCTAssertTrue(rows.isEmpty)
    }

    func testCancellationAndWipeRejectCapturedInvoiceAtBothDatabaseWritePaths() async throws {
        for wipe in [false, true] {
            for existingRow in [false, true] {
                let admission = WalletOperationAdmission()
                let hash = String(repeating: wipe ? (existingRow ? "d" : "c") : (existingRow ? "b" : "a"), count: 64)
                let captured = expectation(description: "Association captured before invalidation")
                let gate = ReceiptGate()
                let worker = ReceiptWorker()
                let activity = Bitkit.ActivityService(coreService: .shared, channelLookup: { _, _, _ in nil })
                let payment = invoicePayment(hash: hash)
                if existingRow {
                    try await activity.syncLdkNodePayments([payment])
                }
                activity.setPrivatePaykitContactResolvers(invoice: { _ in
                    captured.fulfill()
                    await gate.wait()
                    return "contact"
                }, onchainAddresses: nil, receiptOperation: { operation in
                    let task = Task { try await admission.withReceiptAttribution(operation) }
                    await worker.set(task)
                    try await task.value
                })
                let syncing = Task { try await activity.syncLdkNodePayments([payment]) }
                await fulfillment(of: [captured], timeout: 5)
                if wipe {
                    admission.beginWipe()
                } else {
                    await worker.cancel()
                }
                await gate.release()
                try await syncing.value
                let rows = try await activity.get(filter: .lightning, walletId: WalletScope.default)
                guard case let .lightning(row) = try XCTUnwrap(rows.first(where: { $0.activityId == hash }))
                else { return XCTFail("Missing receipt") }
                XCTAssertNil(row.contact, "Invalidated association entered the database")
                XCTAssertEqual(row.value, 5000)
                XCTAssertEqual(row.status, .succeeded)
            }
        }
    }

    func testAWipeDrainsACapturedAddressBeforeTheWalletThatFollowsIt() async throws {
        let admission = WalletOperationAdmission()
        let captured = expectation(description: "Association captured before the wipe")
        let gate = ReceiptGate()
        let activity = Bitkit.ActivityService(coreService: .shared, channelLookup: { _, _, _ in nil })
        activity.setPrivatePaykitContactResolvers(invoice: nil, onchainAddresses: { _, _ in
            captured.fulfill()
            await gate.wait()
            return "contact"
        }, receiptOperation: { try await admission.withReceiptAttribution($0) })
        let txid = String(repeating: "f", count: 64)
        let address = "bcrt1qreserved"
        UserDefaults.standard.set(address, forKey: "onchainAddress")
        let details = BitkitCore.TransactionDetails(walletId: WalletScope.default, txId: txid, amountSats: 5000, inputs: [], outputs: [
            TxOutput(scriptpubkey: "", scriptpubkeyType: "v0_p2wpkh", scriptpubkeyAddress: address, value: 5000, n: 0),
        ])
        try await Bitkit.ServiceQueue.background(.core) { try upsertTransactionDetails(detailsList: [details]) }
        let payment = onchainPayment(txid: txid)
        let syncing = Task { try await activity.syncLdkNodePayments([payment]) }
        await fulfillment(of: [captured], timeout: 5)

        admission.beginWipe()
        let wiping = Task {
            await admission.drain()
            let rows = try await activity.get(filter: .onchain, walletId: WalletScope.default)
            try await activity.removeAll()
            return rows
        }
        await gate.release()
        try await syncing.value
        let drained = try await wiping.value
        guard case let .onchain(row) = try XCTUnwrap(drained.first) else { return XCTFail("The wipe did not wait for the receipt's write") }
        XCTAssertEqual(row.value, 5000)
        XCTAssertNil(row.contact)

        admission.endWipe()
        activity.setPrivatePaykitContactResolvers(invoice: nil, onchainAddresses: { _, _ in nil },
                                                  receiptOperation: { try await admission.withReceiptAttribution($0) })
        try await Bitkit.ServiceQueue.background(.core) { try upsertTransactionDetails(detailsList: [details]) }
        try await activity.syncLdkNodePayments([payment])
        let replaced = try await activity.get(filter: .onchain, walletId: WalletScope.default)
        guard case let .onchain(replacement) = try XCTUnwrap(replaced.first) else { return XCTFail("Missing replacement receipt") }
        XCTAssertNil(replacement.contact)
    }

    private func invoicePayment(hash: String) -> LDKNode.PaymentDetails {
        LDKNode.PaymentDetails(id: hash, kind: .bolt11(hash: hash, preimage: nil, secret: nil, description: nil, bolt11: nil),
                               amountMsat: 5_000_000, feePaidMsat: 0, direction: .inbound, status: .succeeded,
                               latestUpdateTimestamp: UInt64(Date().timeIntervalSince1970))
    }

    private func onchainPayment(txid: String) -> LDKNode.PaymentDetails {
        LDKNode.PaymentDetails(id: txid, kind: .onchain(txid: txid, status: .unconfirmed), amountMsat: 5_000_000,
                               feePaidMsat: 0, direction: .inbound, status: .succeeded,
                               latestUpdateTimestamp: UInt64(Date().timeIntervalSince1970))
    }
}

private actor ReceiptGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var released = false

    func wait() async {
        if !released {
            await withCheckedContinuation { continuation = $0 }
        }
    }

    func release() {
        released = true
        continuation?.resume()
        continuation = nil
    }
}

private actor ReceiptWorker {
    private var task: Task<Void, Error>?
    func set(_ task: Task<Void, Error>) {
        self.task = task
    }

    func cancel() {
        task?.cancel()
    }
}
