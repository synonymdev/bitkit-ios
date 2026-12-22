@testable import Bitkit
import VssRustClientFfi
import XCTest

final class PaykitImportedAllowanceHistoryTests: XCTestCase {
    private let identity = "pubkyidentity"
    private let counterparty = "pubky" + String(repeating: "y", count: 52)
    private var saved: Data?
    private var sut: PaykitImportedAllowanceHistory!

    override func setUp() {
        super.setUp()
        saved = nil
        sut = PaykitImportedAllowanceHistory(load: { [unowned self] in saved }, save: { [unowned self] in saved = $0 })
    }

    func testAnIosJournalAddsItsPaymentsToTheTotalsAnAndroidCopySavedOnce() throws {
        let own = try wallet(nil)
        let android = try wallet(["journal": [paid("r1", 12)], "autoPaidRequestIds": [request("r1")],
                                  "autoPaidSatsByAllowance": [key: 12]])
        try sut.refresh(local: own, merged: vssMergeJson(category: "WALLET", local: own, stored: android))

        // An iOS copy carries the journal with a newer payment and no totals; a replay counts nothing twice.
        let ios = try wallet(["journal": [paid("r1", 12), paid("r2", 7)]])
        for _ in 0 ..< 2 {
            try sut.refresh(local: own, merged: vssMergeJson(category: "WALLET", local: own, stored: ios))
        }

        let entry = try savedEntry()
        XCTAssertEqual((entry["autoPaidSatsByAllowance"] as? [String: NSNumber])?[key], 19)
        XCTAssertEqual(Set((entry["autoPaidRequestIds"] as? [[String: Any]] ?? []).compactMap { $0["paymentRequestId"] as? String }),
                       ["r1", "r2"])
    }

    func testEmptyListsThisPhoneAlreadyWritesAreFilledAndOnlyAutomaticSuccessesCount() throws {
        let own = try wallet(["groups": [], "journal": []])
        var manual = paid("r3", 5)
        manual["isAutomatic"] = false
        var failed = paid("r4", 6)
        failed["stage"] = "failed"
        // The same payment again, its counterparty written as the bare key.
        var prefixed = paid("r1", 12)
        prefixed["requestId"] = ["paymentRequestId": "r1", "counterparty": String(counterparty.dropFirst(5)),
                                 "billingPeriodStartsAt": NSNull()]
        let other = try wallet(["journal": [paid("r1", 12), manual, failed, prefixed]])
        try sut.refresh(local: own, merged: vssMergeJson(category: "WALLET", local: own, stored: other))

        let entry = try XCTUnwrap(allowances(in: sut.fillGaps(own, own: own))[identity] as? [String: Any])

        XCTAssertEqual(journalIds(entry).count, 4)
        XCTAssertEqual((entry["autoPaidSatsByAllowance"] as? [String: NSNumber])?[key], 12)
    }

    func testTotalsKeptWithoutTheirRequestIdsAreNotCountedAgain() throws {
        let own = try wallet(nil)
        let other = try wallet(["journal": [paid("r1", 12)], "autoPaidSatsByAllowance": [key: 12]])

        try sut.refresh(local: own, merged: vssMergeJson(category: "WALLET", local: own, stored: other))

        XCTAssertEqual(try (savedEntry()["autoPaidSatsByAllowance"] as? [String: NSNumber])?[key], 12)
    }

    func testAnEmptyUploadFromAnOlderAppKeepsTheSavedHistory() throws {
        let own = try wallet(nil)
        try sut.refresh(local: own, merged: vssMergeJson(category: "WALLET", local: own, stored: wallet(["journal": [paid("r1", 12)]])))
        let before = saved

        let legacy = try wallet(["groups": [], "journal": []])
        try sut.refresh(local: own, merged: vssMergeJson(category: "WALLET", local: own, stored: legacy))

        XCTAssertEqual(saved, before)
    }

    func testANewerUploadFromTheOtherPhoneReplacesTheSavedHistory() throws {
        let own = try wallet(nil)
        try sut.refresh(local: own, merged: vssMergeJson(category: "WALLET", local: own, stored: wallet(["journal": [paid("r1", 12)]])))

        let newer = try wallet(["journal": [paid("r1", 12), paid("r2", 7)]])
        try sut.refresh(local: own, merged: vssMergeJson(category: "WALLET", local: own, stored: newer))

        XCTAssertEqual(try journalIds(savedEntry()), ["r1", "r2"])
    }

    func testAWriteThatSkipsTheMergeCarriesTheHistoryAndKeepsItsFirstLocalGroup() throws {
        let own = try wallet(nil)
        try sut.refresh(local: own, merged: vssMergeJson(category: "WALLET", local: own, stored: wallet(["journal": [paid("r1", 12)]])))

        let group: [String: Any] = ["id": "mine"]
        let built = try wallet(["groups": [group]])
        let filled = try sut.fillGaps(built, own: built)

        let entry = try XCTUnwrap(allowances(in: filled)[identity] as? [String: Any])
        XCTAssertEqual((entry["groups"] as? [[String: Any]])?.first?["id"] as? String, "mine")
        XCTAssertEqual(journalIds(entry), ["r1"])
        XCTAssertEqual((entry["autoPaidSatsByAllowance"] as? [String: NSNumber])?[key], 12)
    }

    func testAWritePutsTheReconciledTotalsOverTheStaleOnesTheMergedCopyBrought() throws {
        let own = try wallet(nil)
        let android = try wallet(["journal": [paid("r1", 12)], "autoPaidRequestIds": [request("r1")],
                                  "autoPaidSatsByAllowance": [key: 12]])
        try sut.refresh(local: own, merged: vssMergeJson(category: "WALLET", local: own, stored: android))
        try sut.refresh(
            local: own,
            merged: vssMergeJson(category: "WALLET", local: own, stored: wallet(["journal": [paid("r1", 12), paid("r2", 7)]]))
        )

        let filled = try sut.fillGaps(android, own: own)

        let entry = try XCTUnwrap(allowances(in: filled)[identity] as? [String: Any])
        XCTAssertEqual((entry["autoPaidSatsByAllowance"] as? [String: NSNumber])?[key], 19)
        XCTAssertEqual(journalIds(entry), ["r1", "r2"])
    }

    func testAnIdentityOnlyTheOtherPhoneHasIsWrittenSoThisAppCanReadItBack() throws {
        let own = try wallet(nil)
        try sut.refresh(local: own, merged: vssMergeJson(category: "WALLET", local: own, stored: wallet(["journal": [paid("r1", 12)]])))

        let written = try JSONDecoder().decode(WalletBackupV1.self, from: sut.fillGaps(own, own: own))

        XCTAssertEqual(written.paykitPaymentState?.allowances?.byIdentity[identity]?.journal.count, 1)
    }

    func testAWriteThatSkipsTheMergeForASeenCopyStillCarriesTheHistory() async throws {
        let own = try wallet(nil)
        let stored = try wallet(["journal": [paid("r1", 12)]])
        let writes = ImportedHistoryWrites()
        let service = try BackupService(
            defaults: makeIsolatedDefaults(),
            backupData: { _ in own },
            putMerged: { _, seen, merge, build in
                // The client merges a copy it has not seen, and builds without merging one it has.
                if seen.digest == nil {
                    try await merge(stored)
                }
                return try await writes.add(build())
            },
            importedAllowanceHistory: sut
        )

        _ = await service.triggerBackup(category: .wallet)
        _ = await service.triggerBackup(category: .wallet)

        let copies = await writes.copies
        XCTAssertEqual(copies.count, 2)
        let entry = try XCTUnwrap(allowances(in: XCTUnwrap(copies.last))[identity] as? [String: Any])
        XCTAssertEqual(journalIds(entry), ["r1"])
    }

    func testNewerTotalsArrivingWithoutTheirRequestIdsReplaceTheSavedIdsToo() throws {
        let own = try wallet(nil)
        try sut.refresh(local: own, merged: wallet(["journal": [paid("r1", 12)], "autoPaidRequestIds": [request("r1")],
                                                    "autoPaidSatsByAllowance": [key: 12]]))

        try sut.refresh(local: own, merged: wallet(["journal": [paid("r1", 12), paid("r2", 7)],
                                                    "autoPaidSatsByAllowance": [key: 19]]))

        let entry = try savedEntry()
        XCTAssertEqual((entry["autoPaidSatsByAllowance"] as? [String: NSNumber])?[key], 19)
        XCTAssertNil(entry["autoPaidRequestIds"])
    }

    func testAWriteNeverPutsTheOtherPhonesRequestIdsNextToThisPhonesTotals() throws {
        try sut.refresh(local: wallet(nil), merged: wallet(["journal": [paid("r1", 12)], "autoPaidRequestIds": [request("r1")],
                                                            "autoPaidSatsByAllowance": [key: 12]]))
        let own = try wallet(["autoPaidSatsByAllowance": [key: 3]])

        let entry = try XCTUnwrap(allowances(in: sut.fillGaps(own, own: own))[identity] as? [String: Any])

        XCTAssertEqual((entry["autoPaidSatsByAllowance"] as? [String: NSNumber])?[key], 3)
        XCTAssertNil(entry["autoPaidRequestIds"])
    }

    func testAWriteCountsThisPhonesOwnPaymentsIntoTheOtherPhonesTotals() throws {
        try sut.refresh(local: wallet(nil), merged: wallet(["journal": [paid("r1", 12)], "autoPaidRequestIds": [request("r1")],
                                                            "autoPaidSatsByAllowance": [key: 12]]))
        // This phone's own journal holds its payment and the shared one; an iOS copy carries no totals.
        let own = try wallet(["journal": [paid("r1", 12), paid("r2", 7)]])

        let entry = try XCTUnwrap(allowances(in: sut.fillGaps(own, own: own))[identity] as? [String: Any])

        XCTAssertEqual(journalIds(entry), ["r1", "r2"])
        XCTAssertEqual((entry["autoPaidSatsByAllowance"] as? [String: NSNumber])?[key], 19)
        XCTAssertEqual(Set((entry["autoPaidRequestIds"] as? [[String: Any]] ?? []).compactMap { $0["paymentRequestId"] as? String }),
                       ["r1", "r2"])
    }

    func testTotalsOrRequestIdsThisBuildCannotReadStayAsTheyAre() throws {
        let own = try wallet(nil)
        let cases: [(ids: [[String: Any]], sats: [String: Any])] = [
            ([request("r1")], [key: "12"]),
            ([request("r1")], [key: true]),
            ([request("r1")], [key: -12]),
            ([request("r1")], [key: 12.5]),
            ([["counterparty": counterparty, "billingPeriodStartsAt": NSNull()]], [key: 12]),
            ([["paymentRequestId": "r1", "counterparty": counterparty, "billingPeriodStartsAt": 7]], [key: 12]),
        ]
        for (ids, sats) in cases {
            saved = nil
            let other = try wallet(["journal": [paid("r1", 12), paid("r2", 7)], "autoPaidRequestIds": ids, "autoPaidSatsByAllowance": sats])

            try sut.refresh(local: own, merged: other)

            let entry = try savedEntry()
            XCTAssertEqual(entry["autoPaidSatsByAllowance"] as? NSDictionary, sats as NSDictionary)
            XCTAssertEqual(entry["autoPaidRequestIds"] as? NSArray, ids as NSArray)
        }
    }

    func testJournalPaymentsWithAnUnreadableAmountOrRequestAreNotCounted() throws {
        let own = try wallet(nil)
        var flag = paid("r2", 7)
        flag["amountSats"] = true
        var negative = paid("r3", 7)
        negative["amountSats"] = -7
        var fraction = paid("r4", 7)
        fraction["amountSats"] = 7.5
        var noId = paid("r5", 7)
        noId["requestId"] = ["counterparty": counterparty, "billingPeriodStartsAt": NSNull()]
        var allowance = paid("r6", 7)
        allowance["allowanceId"] = 6
        let other = try wallet(["journal": [paid("r1", 12), flag, negative, fraction, noId, allowance], "autoPaidRequestIds": [request("r1")],
                                "autoPaidSatsByAllowance": [key: 12]])

        try sut.refresh(local: own, merged: other)

        let entry = try savedEntry()
        XCTAssertEqual((entry["autoPaidSatsByAllowance"] as? [String: NSNumber])?[key], 12)
        XCTAssertEqual((entry["autoPaidRequestIds"] as? [[String: Any]])?.count, 1)
    }

    func testAnIdentityThatSavedOnlyTotalsIsRemovedOnceThisPhoneHasItsOwn() throws {
        let other = try wallet(["autoPaidRequestIds": [request("r1")], "autoPaidSatsByAllowance": [key: 12]])
        try sut.refresh(local: wallet(nil), merged: other)
        XCTAssertNotNil(try savedEntry()["autoPaidSatsByAllowance"])

        try sut.refresh(local: wallet(["autoPaidSatsByAllowance": [key: 3]]), merged: other)

        let all = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(saved)) as? [String: Any])
        XCTAssertNil(all[identity])
    }

    func testAWalletWithoutPaymentStateIsWrittenSoThisAppCanReadItBack() throws {
        try sut.refresh(local: wallet(nil), merged: wallet(["journal": [paid("r1", 12)]]))
        let bare = try JSONSerialization.data(withJSONObject: ["version": 1, "createdAt": 1, "transfers": []])

        let written = try JSONDecoder().decode(WalletBackupV1.self, from: sut.fillGaps(bare, own: bare))

        XCTAssertEqual(written.paykitPaymentState?.allowances?.byIdentity[identity]?.journal.count, 1)
    }

    func testAWriteWithNothingSavedStaysAsBuilt() throws {
        let own = try wallet(nil)

        XCTAssertEqual(try sut.fillGaps(own, own: own), own)
    }

    private var key: String {
        PaykitAllowance.scopedId(counterparty: counterparty, allowanceId: "allowance-1")
    }

    private func request(_ id: String) -> [String: Any] {
        ["paymentRequestId": id, "counterparty": counterparty, "billingPeriodStartsAt": NSNull()]
    }

    private func paid(_ id: String, _ sats: UInt64) -> [String: Any] {
        [
            "attemptId": "attempt-\(id)", "isAutomatic": true, "requestId": request(id), "allowanceId": "allowance-1",
            "amountSats": sats, "paymentEndpointIdentifier": "btc-lightning-bolt11", "stage": "succeeded",
            "createdAt": "2026-10-27T01:00:00.000Z",
        ]
    }

    private func wallet(_ entry: [String: Any]?) throws -> Data {
        var payments: [String: Any] = ["subscriptions": [:], "pendingProofs": []]
        if let entry {
            payments["allowances"] = [identity: entry]
        }
        return try JSONSerialization.data(withJSONObject: ["version": 1, "createdAt": 1, "transfers": [], "paykitPaymentState": payments])
    }

    private func allowances(in wallet: Data) throws -> [String: Any] {
        let root = try JSONSerialization.jsonObject(with: wallet) as? [String: Any]
        return (root?["paykitPaymentState"] as? [String: Any])?["allowances"] as? [String: Any] ?? [:]
    }

    private func savedEntry() throws -> [String: Any] {
        let all = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(saved)) as? [String: Any])
        return try XCTUnwrap(all[identity] as? [String: Any])
    }

    private func journalIds(_ entry: [String: Any]) -> [String] {
        (entry["journal"] as? [[String: Any]] ?? []).compactMap { ($0["requestId"] as? [String: Any])?["paymentRequestId"] as? String }
    }
}

private actor ImportedHistoryWrites {
    var copies: [Data] = []

    func add(_ data: Data) -> Bitkit.MergedCopy {
        copies.append(data)
        return Bitkit.MergedCopy.of(data, version: Int64(copies.count))
    }
}
