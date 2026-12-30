@testable import Bitkit
import BitkitCore
import LDKNode
import os
import XCTest

final class OnchainActivitySyncTests: XCTestCase {
    private let database = FileManager.default.temporaryDirectory
        .appendingPathComponent("OnchainActivitySyncTests-\(UUID().uuidString)", isDirectory: true)

    override func setUp() async throws {
        try await super.setUp()
        snapshotAppDefaults("activityDetachedContacts", "onchainAddress")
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
    func testAnUnusedCachedAddressIsKeptWhileTheNodeStarts() async throws {
        let wallet = WalletViewModel()
        wallet.nodeLifecycleState = .starting
        wallet.onchainAddress = "bcrt1qcachedunused"

        let address = try await wallet.refreshReusableOnchainAddress()

        XCTAssertEqual(address, "bcrt1qcachedunused")
    }

    func testAPaidAddressIsFoundInEveryWalletsSentTransactions() async throws {
        let activity = Bitkit.CoreService.shared.activity
        func insert(_ index: Int, _ txType: PaymentType, walletId: String, address: String, doesExist: Bool = true) async throws {
            let txid = String(repeating: String(index), count: 64)
            try await activity.insert(.onchain(OnchainActivity(
                walletId: walletId, id: txid, txType: txType, txId: txid, value: 5000,
                fee: 0, feeRate: 1, address: address, confirmed: false, timestamp: 1000,
                isBoosted: false, boostTxIds: [], isTransfer: false, doesExist: doesExist, confirmTimestamp: nil,
                channelId: nil, transferTxId: nil, contact: nil, createdAt: 1000, updatedAt: 1000, seenAt: nil
            )))
        }
        try await insert(1, .sent, walletId: WalletScope.default, address: "bcrt1qsaved")
        try await insert(2, .received, walletId: WalletScope.default, address: "bcrt1qreceived")
        try await insert(3, .sent, walletId: WalletScope.default, address: "bcrt1qdropped", doesExist: false)
        try await insert(4, .sent, walletId: "trezor:wallet", address: "Loading...")
        let details = BitkitCore.TransactionDetails(
            walletId: "trezor:wallet", txId: String(repeating: "4", count: 64), amountSats: 5000, inputs: [],
            outputs: [TxOutput(scriptpubkey: "", scriptpubkeyType: "v0_p2wpkh", scriptpubkeyAddress: "bcrt1qhardware", value: 5000, n: 0)]
        )
        try await Bitkit.ServiceQueue.background(.core) { try upsertTransactionDetails(detailsList: [details]) }

        for (address, isPaid) in [("bcrt1qsaved", true), ("bcrt1qhardware", true), ("bcrt1qreceived", false), ("bcrt1qdropped", false)] {
            let hasSent = try await activity.hasSentOnchain(to: address)
            XCTAssertEqual(hasSent, isPaid, address)
        }
    }

    func testSentTransactionsCompareAddressesAsEverywhere() async throws {
        let activity = Bitkit.CoreService.shared.activity
        let legacy = "mipcBbFg9gMiCh81Kj8tqqdgoZub1ZJRfn"
        for (index, address) in ["bcrt1qsaved", legacy, "Loading..."].enumerated() {
            let txid = String(repeating: String(index + 1), count: 64)
            try await activity.insert(.onchain(OnchainActivity(
                walletId: WalletScope.default, id: txid, txType: .sent, txId: txid, value: 5000,
                fee: 0, feeRate: 1, address: address, confirmed: false, timestamp: 1000,
                isBoosted: false, boostTxIds: [], isTransfer: false, doesExist: true, confirmTimestamp: nil,
                channelId: nil, transferTxId: nil, contact: nil, createdAt: 1000, updatedAt: 1000, seenAt: nil
            )))
        }
        let details = BitkitCore.TransactionDetails(
            walletId: WalletScope.default, txId: String(repeating: "3", count: 64), amountSats: 5000, inputs: [],
            outputs: [TxOutput(scriptpubkey: "", scriptpubkeyType: "v0_p2wpkh", scriptpubkeyAddress: "bcrt1qdetails", value: 5000, n: 0)]
        )
        try await Bitkit.ServiceQueue.background(.core) { try upsertTransactionDetails(detailsList: [details]) }

        for (address, isSame) in [("BCRT1QSAVED", true), ("BCRT1QDETAILS", true), (legacy, true), (legacy.lowercased(), false)] {
            let hasSent = try await activity.hasSentOnchain(to: address)
            XCTAssertEqual(hasSent, isSame, address)
        }
    }

    func testAddressUsageIncludesEveryStoredBatchOutputAcrossWallets() async throws {
        let utility = Bitkit.CoreService.shared.utility
        for (index, walletId) in [WalletScope.default, "trezor:wallet"].enumerated() {
            let txid = String(repeating: String(index + 1), count: 64)
            let receiveAddress = "bcrt1qordinary\(index)"
            let publicAddress = "bcrt1qpublic\(index)"
            let unrelatedAddress = "bcrt1qunrelated\(index)"
            let timestamp: UInt64 = 1000
            try await Bitkit.CoreService.shared.activity.insert(.onchain(OnchainActivity(
                walletId: walletId, id: txid, txType: .received, txId: txid, value: 5000,
                fee: 0, feeRate: 1, address: receiveAddress, confirmed: true, timestamp: timestamp,
                isBoosted: false, boostTxIds: [], isTransfer: false, doesExist: true, confirmTimestamp: timestamp,
                channelId: nil, transferTxId: nil, contact: nil, createdAt: timestamp, updatedAt: timestamp, seenAt: nil
            )))
            let activityAddressUsed = try await utility.isAddressUsed(address: receiveAddress)
            let publicAddressUsedBeforeDetails = try await utility.isAddressUsed(address: publicAddress)
            XCTAssertTrue(activityAddressUsed)
            XCTAssertFalse(publicAddressUsedBeforeDetails)

            let details = BitkitCore.TransactionDetails(
                walletId: walletId, txId: txid, amountSats: 5000, inputs: [],
                outputs: [
                    TxOutput(scriptpubkey: "", scriptpubkeyType: "v0_p2wpkh", scriptpubkeyAddress: receiveAddress, value: 3000, n: 0),
                    TxOutput(scriptpubkey: "", scriptpubkeyType: "v0_p2wpkh", scriptpubkeyAddress: publicAddress, value: 2000, n: 1),
                ]
            )
            try await Bitkit.ServiceQueue.background(.core) { try upsertTransactionDetails(detailsList: [details]) }

            let selectedAsActivityAddress = try await Bitkit.ServiceQueue.background(.core) {
                try BitkitCore.isAddressUsed(address: publicAddress)
            }
            let publicAddressUsed = try await utility.isAddressUsed(address: publicAddress)
            let sameAddressUsed = try await utility.isAddressUsed(address: publicAddress.uppercased())
            let unrelatedAddressUsed = try await utility.isAddressUsed(address: unrelatedAddress)
            XCTAssertFalse(selectedAsActivityAddress)
            XCTAssertTrue(publicAddressUsed)
            XCTAssertTrue(sameAddressUsed)
            XCTAssertFalse(unrelatedAddressUsed)
        }
    }

    func testSharedAddressChecksReadTheHistoryAgainOnlyOnceATransactionIsStored() async throws {
        let utility = Bitkit.CoreService.shared.utility
        let addresses = ["bcrt1qsharedfirst", "bcrt1qsharedsecond"]
        func details(_ index: Int) -> BitkitCore.TransactionDetails {
            BitkitCore.TransactionDetails(
                walletId: WalletScope.default, txId: String(repeating: index == 0 ? "a" : "b", count: 64), amountSats: 5000, inputs: [],
                outputs: [
                    TxOutput(scriptpubkey: "", scriptpubkeyType: "v0_p2wpkh", scriptpubkeyAddress: addresses[index], value: 5000, n: 0),
                ]
            )
        }
        let history = Bitkit.PaidOutputsRead()
        func used() async throws -> Set<String> {
            try await Bitkit.PaidOutputsRead.$current.withValue(history) { try await utility.usedAddresses(among: Set(addresses)) }
        }
        let before = try await used()
        XCTAssertEqual(before, [])

        // Written past the app's own store, only to show that the kept read is used.
        let first = details(0)
        try await Bitkit.ServiceQueue.background(.core) { try upsertTransactionDetails(detailsList: [first]) }
        let kept = try await used()
        XCTAssertEqual(kept, [])
        let alone = try await utility.usedAddresses(among: Set(addresses))
        XCTAssertEqual(alone, [addresses[0]])

        let second = details(1)
        try await Bitkit.ServiceQueue.background(.core) { try Bitkit.PaidOutputsRead.store([second]) }
        let after = try await used()
        XCTAssertEqual(after, Set(addresses))
    }

    func testPaymentsToAnEarlierListShowItsContactAlsoOnceTheyHoldANewerOne() async throws {
        let contact = "pubky" + String(repeating: "y", count: 52)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "OnchainActivitySyncTests"))
        defaults.removePersistentDomain(forName: "OnchainActivitySyncTests")
        defer { defaults.removePersistentDomain(forName: "OnchainActivitySyncTests") }
        let listed = ["bcrt1qfn50lqawrce0evh66qrnlt8j447lwmeyqp5gmd", "bcrt1q6rhpng9evdsfnn833a4f4vej0asu6dk5srld6x"]
        let next = OSAllocatedUnfairLock(initialState: UInt32(0))
        let reservations = ReceiveAddressReservationStore(defaults: defaults, operations: .init(
            resolve: { _, index in listed[Int(index)] },
            reveal: { _, _, _ in },
            derive: { _, _ in
                let index = next.withLock { index in
                    defer { index += 1 }
                    return index
                }
                return .init(address: listed[Int(index)], index: index)
            }
        ))
        let file = PaykitContactListFile(url: database.appendingPathComponent("contact-lists.json"))
        for index in 1 ... 2 {
            let address = try await reservations.newAddress(for: contact)
            let hash = String(repeating: "a\(index)", count: 32)
            let invoice = PaykitContactListRecords.Invoice(
                bolt11: "lnbcrt\(index)", paymentHash: hash, expiresAt: 0, isRail: false, hintChannels: []
            )
            try file.update { $0.give(.init(address: address, invoice: invoice, usdtAddress: nil, madeAt: 0), to: contact) }
        }
        let activity = Bitkit.ActivityService(coreService: .shared, channelLookup: { _, _, _ in nil })
        activity.namePayments(from: PaykitContactLists(file: file), reservations: reservations)
        let txid = String(repeating: "56", count: 32)
        let details = BitkitCore.TransactionDetails(
            walletId: WalletScope.default, txId: txid, amountSats: 5000, inputs: [],
            outputs: [TxOutput(scriptpubkey: "", scriptpubkeyType: "v0_p2wpkh", scriptpubkeyAddress: listed[0], value: 5000, n: 0)]
        )
        try await Bitkit.ServiceQueue.background(.core) { try upsertTransactionDetails(detailsList: [details]) }
        let hash = String(repeating: "a1", count: 32)
        let unlistedHash = String(repeating: "b1", count: 32)
        func lightning(_ hash: String) -> LDKNode.PaymentDetails {
            LDKNode.PaymentDetails(
                id: hash, kind: .bolt11(hash: hash, preimage: nil, secret: nil, description: nil, bolt11: nil),
                amountMsat: 5_000_000, feePaidMsat: 0, direction: .inbound, status: .succeeded, latestUpdateTimestamp: 1000
            )
        }

        try await activity.syncLdkNodePayments([
            LDKNode.PaymentDetails(
                id: String(repeating: "78", count: 32), kind: .onchain(txid: txid, status: .unconfirmed),
                amountMsat: 5_000_000, feePaidMsat: 0, direction: .inbound, status: .succeeded, latestUpdateTimestamp: 1000
            ),
            lightning(hash), lightning(unlistedHash),
        ])

        guard case let .onchain(onchain)? = try await activity.get(filter: .onchain, walletId: WalletScope.default).first else {
            return XCTFail("Expected onchain activity")
        }
        XCTAssertEqual(onchain.contact, contact)
        guard case let .lightning(paid)? = try await activity.getActivity(id: hash),
              case let .lightning(unlisted)? = try await activity.getActivity(id: unlistedHash)
        else { return XCTFail("Expected Lightning activities") }
        XCTAssertEqual(paid.contact, contact)
        XCTAssertNil(unlisted.contact)
    }

    func testSyncPreservesContactRemovalDuringLookup() async throws {
        let txid = String(repeating: "12", count: 32)
        let address = "bcrt1qfn50lqawrce0evh66qrnlt8j447lwmeyqp5gmd"
        let contact = "pubky" + String(repeating: "y", count: 52)
        let lookupStarted = expectation(description: "Contact lookup started")
        let gate = LookupGate()
        let activity = Bitkit.ActivityService(coreService: .shared, channelLookup: { _, _, _ in nil })
        activity.setPrivatePaykitContactResolvers(invoice: nil, onchainAddresses: { _, _ in
            lookupStarted.fulfill()
            await gate.wait()
            return contact
        })
        UserDefaults.standard.set(address, forKey: "onchainAddress")
        let timestamp = UInt64(Date().timeIntervalSince1970) + 10
        try await activity.insert(.onchain(OnchainActivity(
            walletId: WalletScope.default, id: txid, txType: .received, txId: txid, value: 5000,
            fee: 0, feeRate: 1, address: address, confirmed: false, timestamp: timestamp,
            isBoosted: false, boostTxIds: [], isTransfer: false, doesExist: true, confirmTimestamp: nil,
            channelId: nil, transferTxId: nil, contact: nil, createdAt: timestamp, updatedAt: timestamp, seenAt: nil
        )))
        let details = BitkitCore.TransactionDetails(
            walletId: WalletScope.default, txId: txid, amountSats: 5000, inputs: [],
            outputs: [TxOutput(scriptpubkey: "", scriptpubkeyType: "v0_p2wpkh", scriptpubkeyAddress: address, value: 5000, n: 0)]
        )
        try await Bitkit.ServiceQueue.background(.core) { try upsertTransactionDetails(detailsList: [details]) }
        let payment = LDKNode.PaymentDetails(
            id: String(repeating: "34", count: 32), kind: .onchain(txid: txid, status: .unconfirmed),
            amountMsat: 5_000_000, feePaidMsat: 0, direction: .inbound, status: .succeeded,
            latestUpdateTimestamp: timestamp
        )
        let syncing = Task { try await activity.syncLdkNodePayments([payment]) }
        await fulfillment(of: [lookupStarted], timeout: 5)
        do {
            try await activity.setContact(contact, forActivity: txid)
            try await activity.setContact(nil, forActivity: txid)
        } catch {
            await gate.release()
            _ = try? await syncing.value
            throw error
        }
        await gate.release()
        try await syncing.value

        let rows = try await activity.get(filter: .onchain, walletId: WalletScope.default)
        XCTAssertEqual(rows.count, 1)
        guard case let .onchain(row) = try XCTUnwrap(rows.first) else { return XCTFail("Expected onchain activity") }
        XCTAssertEqual(row.id, txid)
        XCTAssertEqual(row.txId, txid)
        XCTAssertNil(row.contact)
        XCTAssertTrue(activity.isContactDetached(activityId: txid, walletId: WalletScope.default))
    }

    func testOnlyASyncThatFirstStoresAnInboundOnchainPaymentRunsItsHook() async throws {
        let txid = String(repeating: "5a", count: 32)
        let activity = Bitkit.ActivityService(coreService: .shared, channelLookup: { _, _, _ in nil })
        let runs = OSAllocatedUnfairLock(initialState: 0)
        activity.setOnchainActivitiesSynced { runs.withLock { $0 += 1 } }
        let timestamp = UInt64(Date().timeIntervalSince1970) + 10
        let payment = LDKNode.PaymentDetails(
            id: String(repeating: "5b", count: 32), kind: .onchain(txid: txid, status: .unconfirmed),
            amountMsat: 5_000_000, feePaidMsat: 0, direction: .inbound, status: .succeeded,
            latestUpdateTimestamp: timestamp
        )

        let sent = LDKNode.PaymentDetails(
            id: String(repeating: "5c", count: 32), kind: .onchain(txid: String(repeating: "5d", count: 32), status: .unconfirmed),
            amountMsat: 2_000_000, feePaidMsat: 209_000, direction: .outbound, status: .succeeded,
            latestUpdateTimestamp: timestamp
        )

        try await activity.syncLdkNodePayments([sent])
        XCTAssertEqual(runs.withLock { $0 }, 0, "An outbound payment uses no receive address")
        try await activity.syncLdkNodePayments([payment])
        try await activity.syncLdkNodePayments([payment, sent])
        try await activity.syncLdkNodePayments([])

        let rows = try await activity.get(filter: .onchain, walletId: WalletScope.default)
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(runs.withLock { $0 }, 1, "Only the sync that first stores an inbound payment runs the hook")
    }

    func testASyncOfAMigratedOnchainPaymentRunsNoHook() async throws {
        let txid = String(repeating: "6a", count: 32)
        let activity = Bitkit.ActivityService(coreService: .shared, channelLookup: { _, _, _ in nil })
        let runs = OSAllocatedUnfairLock(initialState: 0)
        activity.setOnchainActivitiesSynced { runs.withLock { $0 += 1 } }
        let timestamp = UInt64(Date().timeIntervalSince1970)
        // Imported under another id than LDK's.
        try await activity.insert(.onchain(OnchainActivity(
            walletId: WalletScope.default, id: "migrated-\(txid)", txType: .received, txId: txid, value: 5000, fee: 0, feeRate: 1,
            address: "bcrt1qmigrated", confirmed: true, timestamp: timestamp, isBoosted: false, boostTxIds: [], isTransfer: false,
            doesExist: true, confirmTimestamp: timestamp, channelId: nil, transferTxId: nil, contact: nil, createdAt: nil,
            updatedAt: nil, seenAt: nil
        )))
        let payment = LDKNode.PaymentDetails(
            id: String(repeating: "6b", count: 32), kind: .onchain(txid: txid, status: .unconfirmed),
            amountMsat: 5_000_000, feePaidMsat: 0, direction: .inbound, status: .succeeded, latestUpdateTimestamp: timestamp + 10
        )

        try await activity.syncLdkNodePayments([payment])

        XCTAssertEqual(runs.withLock { $0 }, 0, "A payment already stored under its txid uses no new address")
    }

    func testSyncOverlappingSendKeepsOneAttributedActivityThroughConfirmation() async throws {
        let txid = String(repeating: "ab", count: 32)
        let contact = "pubky" + String(repeating: "y", count: 52)
        let lookupStarted = expectation(description: "Channel lookup started")
        let gate = LookupGate()
        let activity = Bitkit.ActivityService(coreService: .shared, channelLookup: { _, _, _ in
            if await gate.shouldWait() {
                lookupStarted.fulfill()
                await gate.wait()
            }
            return nil
        })
        let timestamp = UInt64(Date().timeIntervalSince1970) + 10
        var payment = LDKNode.PaymentDetails(
            id: String(repeating: "cd", count: 32),
            kind: .onchain(txid: txid, status: .unconfirmed),
            amountMsat: 5_000_000,
            feePaidMsat: 209_000,
            direction: .outbound,
            status: .succeeded,
            latestUpdateTimestamp: timestamp
        )
        let syncing = Task { try await activity.syncLdkNodePayments([payment]) }
        await fulfillment(of: [lookupStarted], timeout: 5)
        let created = await activity.createSentOnchainActivityFromSendResult(
            txid: txid, address: "bcrt1qrecipient", amount: 5000, fee: 209,
            feeRate: 2, contact: contact
        )
        XCTAssertTrue(created)
        await gate.release()
        try await syncing.value

        for confirmed in [false, true] {
            if confirmed {
                payment.kind = .onchain(
                    txid: txid,
                    status: .confirmed(blockHash: String(repeating: "ef", count: 32), height: 100, timestamp: timestamp)
                )
                payment.latestUpdateTimestamp = timestamp + 1
                try await activity.syncLdkNodePayments([payment])
            }
            let rows = try await activity.get(filter: .onchain, walletId: WalletScope.default)
            XCTAssertEqual(rows.count, 1)
            guard case let .onchain(row) = try XCTUnwrap(rows.first) else { return XCTFail("Expected onchain activity") }
            XCTAssertEqual(row.id, txid)
            XCTAssertEqual(row.txId, txid)
            XCTAssertEqual(row.contact, contact)
            XCTAssertEqual(row.value, 5000)
            XCTAssertEqual(row.fee, 209)
            XCTAssertEqual(row.feeRate, 2)
            XCTAssertEqual(row.address, "bcrt1qrecipient")
            XCTAssertEqual(row.confirmed, confirmed)
        }
    }

    func testAnOnchainRowWrittenAfterItsPaymentWasReportedTakesThePayee() async throws {
        let suite = "OnchainActivitySyncTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let previous = Bitkit.ActivityService.sentPaymentContacts
        Bitkit.ActivityService.sentPaymentContacts = Bitkit.SentPaymentContacts(defaults: defaults)
        defer { Bitkit.ActivityService.sentPaymentContacts = previous }
        let contact = "pubky" + String(repeating: "y", count: 52)
        let activity = Bitkit.ActivityService(coreService: .shared, channelLookup: { _, _, _ in nil })
        let synced = String(repeating: "1a", count: 32), sent = String(repeating: "2b", count: 32)
        for txid in [synced, sent] {
            try? await PaykitAppOutcomeEffects.linkWalletActivity(
                publicKey: contact, id: txid, contacts: Bitkit.ActivityService.sentPaymentContacts,
                setContact: { try await activity.setContact($0, forActivity: $1) }
            )
        }

        try await activity.syncLdkNodePayments([LDKNode.PaymentDetails(
            id: synced, kind: .onchain(txid: synced, status: .unconfirmed), amountMsat: 5_000_000, feePaidMsat: 209_000,
            direction: .outbound, status: .succeeded, latestUpdateTimestamp: 1000
        )])
        let isCreated = await activity.createSentOnchainActivityFromSendResult(
            txid: sent, address: "bcrt1qrecipient", amount: 5000, fee: 209, feeRate: 2
        )

        XCTAssertTrue(isCreated)
        let rows = try await activity.get(filter: .onchain, walletId: WalletScope.default)
        let contacts = rows.reduce(into: [String: String?]()) { contacts, row in
            if case let .onchain(onchain) = row {
                contacts[onchain.txId] = onchain.contact
            }
        }
        XCTAssertEqual(contacts, [synced: contact, sent: contact])
        XCTAssertNil(Bitkit.ActivityService.sentPaymentContacts.contact(forPayment: synced), "Forgotten once written")
        XCTAssertNil(Bitkit.ActivityService.sentPaymentContacts.contact(forPayment: sent), "Forgotten once written")
    }

    func testThePayeeOfAPaidPaymentIsLinkedOnlyWhereTheUserChoseNoContact() async throws {
        try isolateSentPaymentContacts()
        let activity = Bitkit.CoreService.shared.activity
        let payee = "pubky" + String(repeating: "y", count: 52), chosen = "pubky" + String(repeating: "x", count: 52)
        let cases: [(name: String, choices: [String?], linked: String?)] = [
            ("none", [], payee), ("another", [chosen], chosen), ("removed", [payee, nil], nil),
        ]
        for (index, (name, choices, linked)) in cases.enumerated() {
            let hash = String(repeating: "a\(index)", count: 32), txid = String(repeating: "b\(index)", count: 32)
            try await activity.insert(.lightning(LightningActivity(
                walletId: WalletScope.default, id: hash, txType: .sent, status: .succeeded, value: 300, fee: 5,
                invoice: "lnbcrt1", message: "", timestamp: 1000, preimage: nil, contact: nil,
                createdAt: 1000, updatedAt: 1000, seenAt: nil
            )))
            try await activity.insert(sentOnchain(txid, id: "row-\(index)"))
            for id in [hash, txid] {
                for choice in choices {
                    try await activity.setContact(choice, forActivity: id)
                }

                try await PaykitAppOutcomeEffects.live.linkContact(payee, .wallet(id: id))
            }

            let lightning = try await activity.getActivity(id: hash)
            let onchain = try await activity.getOnchainActivityByTxId(txid: txid)
            XCTAssertEqual(lightning?.contactPublicKey, linked, "Lightning, \(name)")
            XCTAssertEqual(onchain?.contact, linked, "On-chain, \(name)")
            XCTAssertNil(Bitkit.ActivityService.sentPaymentContacts.contact(forPayment: hash), "Lightning, \(name)")
            XCTAssertNil(Bitkit.ActivityService.sentPaymentContacts.contact(forPayment: txid), "On-chain, \(name)")
        }
    }

    func testThePayeeOfABoostedPaymentIsLinkedOnlyWhereTheUserChoseNoContact() async throws {
        try isolateSentPaymentContacts()
        let activity = Bitkit.CoreService.shared.activity
        let payee = "pubky" + String(repeating: "y", count: 52), chosen = "pubky" + String(repeating: "x", count: 52)
        let cases: [(name: String, original: [String?], replacement: [String?], linked: [String?])] = [
            ("none", [], [], [payee, payee]),
            ("the payee on the original only", [payee], [], [payee, payee]),
            ("another on the replacement", [], [chosen], [payee, chosen]),
            ("removed from the replacement", [], [payee, nil], [payee, nil]),
            ("another on the original", [chosen], [], [chosen, nil]),
            ("removed from the original", [payee, nil], [], [nil, nil]),
        ]
        for (index, (name, original, replacement, linked)) in cases.enumerated() {
            let replaced = String(repeating: "c\(index)", count: 32), txid = String(repeating: "d\(index)", count: 32)
            try await activity.insert(sentOnchain(replaced, id: replaced, doesExist: false))
            for choice in original {
                try await activity.setContact(choice, forActivity: replaced)
            }
            try await activity.insert(sentOnchain(txid, id: txid, boostTxIds: [replaced]))
            for choice in replacement {
                try await activity.setContact(choice, forActivity: txid)
            }

            try await PaykitAppOutcomeEffects.live.linkContact(payee, .wallet(id: replaced))

            let contacts = try await contacts(of: [replaced, txid])
            XCTAssertEqual(contacts, linked, name)
            for choice in [chosen, nil] {
                try await activity.setContact(choice, forActivity: replaced)
                let contacts = try await self.contacts(of: [replaced, txid])
                XCTAssertEqual(contacts, [choice, choice], "The user's own choice goes on both, \(name)")
            }
        }
    }

    /// A payment stored earlier can name its payee without the prefix.
    func testThePayeeStoredInItsOtherFormReachesTheReplacementOfABoostedPayment() async throws {
        try isolateSentPaymentContacts()
        let activity = Bitkit.CoreService.shared.activity
        let key = String(repeating: "y", count: 52)
        let replaced = String(repeating: "e0", count: 32), txid = String(repeating: "f0", count: 32)
        try await activity.insert(sentOnchain(replaced, id: replaced, doesExist: false, contact: key))
        try await activity.insert(sentOnchain(txid, id: txid, boostTxIds: [replaced]))

        try await PaykitAppOutcomeEffects.live.linkContact("pubky" + key, .wallet(id: replaced))

        let contacts = try await contacts(of: [replaced, txid])
        XCTAssertEqual(contacts.map { PubkyPublicKeyFormat.matches($0, key) }, [true, true])
    }

    private func contacts(of txids: [String]) async throws -> [String?] {
        var contacts: [String?] = []
        for txid in txids {
            try await contacts.append(Bitkit.CoreService.shared.activity.getOnchainActivityByTxId(txid: txid)?.contact)
        }
        return contacts
    }

    private func sentOnchain(
        _ txid: String, id: String, doesExist: Bool = true, boostTxIds: [String] = [], contact: String? = nil
    ) -> Activity {
        .onchain(OnchainActivity(
            walletId: WalletScope.default, id: id, txType: .sent, txId: txid, value: 5000,
            fee: 209, feeRate: 2, address: "bcrt1qrecipient", confirmed: false, timestamp: 1000,
            isBoosted: !boostTxIds.isEmpty, boostTxIds: boostTxIds, isTransfer: false, doesExist: doesExist, confirmTimestamp: nil,
            channelId: nil, transferTxId: nil, contact: contact, createdAt: 1000, updatedAt: 1000, seenAt: nil
        ))
    }

    private func isolateSentPaymentContacts() throws {
        let suite = "OnchainActivitySyncTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let previous = Bitkit.ActivityService.sentPaymentContacts
        Bitkit.ActivityService.sentPaymentContacts = Bitkit.SentPaymentContacts(defaults: defaults)
        addTeardownBlock {
            Bitkit.ActivityService.sentPaymentContacts = previous
            defaults.removePersistentDomain(forName: suite)
        }
    }
}

private actor LookupGate {
    private var started = false
    private var released = false
    private var continuation: CheckedContinuation<Void, Never>?

    func shouldWait() -> Bool {
        defer { started = true }
        return !started
    }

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
