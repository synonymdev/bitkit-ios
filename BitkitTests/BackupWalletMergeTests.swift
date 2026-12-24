@testable import Bitkit
import Combine
import CryptoKit
import os
import VssRustClientFfi
import XCTest

final class BackupWalletMergeTests: XCTestCase {
    private let identity = "pubkyidentity"

    override func tearDown() async throws {
        // A restored copy is marked seen on the shared client.
        await Bitkit.VssBackupClient.shared.reset()
        try await super.tearDown()
    }

    func testTwoPhonesKeepEachOthersTransfers() throws {
        let phoneA = try wallet(transfer: "a", sdkState: "sdk-a")
        let phoneB = try wallet(transfer: "b", sdkState: "sdk-b")

        let merged = try vssMergeJson(category: "WALLET", local: phoneA, stored: phoneB)
        let payload = try JSONDecoder().decode(WalletBackupV1.self, from: merged)
        XCTAssertEqual(payload.transfers.map(\.id), ["a", "b"])

        let additions = try BackupMerge.walletAdditions(merged: merged, local: phoneA, stored: phoneB)
        XCTAssertEqual(additions.transfers.map(\.id), ["b"])
    }

    func testTheOtherPhonesUsdtExportIsNeverApplied() async throws {
        let local = try wallet(transfer: "a", sdkState: "sdk-mine", usdtWallet: nil)
        let stored = try wallet(transfer: "a", sdkState: "sdk-mine", usdtWallet: "usdt-theirs")
        let writes = WrittenCopies()
        let putMerged: BackupService.PutMerged = { _, _, merge, build in
            try await merge(stored)
            return try await writes.add(build())
        }
        let service = try BackupService(defaults: makeIsolatedDefaults(), backupData: { _ in local }, putMerged: putMerged)

        let outcome = await service.triggerBackup(category: .wallet)

        XCTAssertTrue(outcome == .completed)
        let copies = await writes.copies
        let written = try JSONDecoder().decode(WalletBackupV1.self, from: XCTUnwrap(copies.first))
        // Carried for a restore, as the only copy of it, but never applied on this phone.
        XCTAssertEqual(written.usdtWallet, "usdt-theirs")
        let merged = try vssMergeJson(category: "WALLET", local: local, stored: stored)
        XCTAssertTrue(try BackupMerge.walletAdditions(merged: merged, local: local, stored: stored).isEmpty)
    }

    func testAnUploadKeepsThisPhonesAttemptAndProofsOverTheOtherCopys() async throws {
        let request = ["paymentRequestId": "finished", "counterparty": "pubkypayee"]
        let ownProof: [String: Any] = ["identity": identity, "requestId": request, "kind": "onchain", "paymentStarted": true, "proofData": "verified"]
        var localJson = try XCTUnwrap(JSONSerialization.jsonObject(with: wallet(transfer: "a", sdkState: nil)) as? [String: Any])
        var localState = try XCTUnwrap(localJson["paykitPaymentState"] as? [String: Any])
        localState["pendingProofs"] = [ownProof]
        localJson["paykitPaymentState"] = localState
        let local = try JSONSerialization.data(withJSONObject: localJson)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: wallet(transfer: "a", sdkState: nil)) as? [String: Any])
        var state = try XCTUnwrap(json["paykitPaymentState"] as? [String: Any])
        // This phone's own attempt, finished here since, still in the other phone's copy with its proof.
        state["activeOnchainAttempt"] = ["requestId": request, "payerIdentity": identity, "txid": "tx"]
        state["pendingProofs"] = [["identity": identity, "requestId": request, "kind": "onchain"]]
        json["paykitPaymentState"] = state
        let stored = try JSONSerialization.data(withJSONObject: json)
        let merged = try vssMergeJson(category: "WALLET", local: local, stored: stored)
        let handedOver = try XCTUnwrap(JSONSerialization.jsonObject(with: merged) as? [String: Any])
        XCTAssertNotNil((handedOver["paykitPaymentState"] as? [String: Any])?["activeOnchainAttempt"])
        let writes = WrittenCopies()
        let service = try BackupService(defaults: makeIsolatedDefaults(), backupData: { _ in local }, putMerged: { _, _, merge, build in
            try await merge(stored)
            return try await writes.add(build())
        })

        let outcome = await service.triggerBackup(category: .wallet)

        XCTAssertTrue(outcome == .completed)
        let copies = await writes.copies
        let written = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(copies.first)) as? [String: Any])
        let writtenState = try XCTUnwrap(written["paykitPaymentState"] as? [String: Any])
        XCTAssertNil(writtenState["activeOnchainAttempt"])
        let proofs = try XCTUnwrap(writtenState["pendingProofs"] as? [[String: Any]])
        XCTAssertEqual(proofs.map { $0["proofData"] as? String }, ["verified"])
    }

    /// The other phone still runs 3.2 and backs up after this phone took the 3.2 records over.
    func testWhatAPhoneOnThreeTwoRecordsLaterStaysInEveryUpload() async throws {
        let storage = MemoryLegacyStorage()
        let request = { (id: String) in #"{"paymentRequestId":"\#(id)","counterparty":"c"}"# }
        let entry = { (id: String, stage: String) in
            #"{"attemptId":"\#(id)","requestId":\#(request(id)),"amountSats":1,"stage":"\#(stage)","createdAt":"2026-12-01T00:00:00.000Z"}"#
        }
        func state(_ subscriptions: String, accepted: String, allowances: String, receipts: String, usdt: String) throws -> [String: JSONValue] {
            try JSONDecoder().decode([String: JSONValue].self, from: Data(#"""
            {"subscriptions":{"\#(identity)":{"acceptances":[\#(subscriptions)],"presentedProposalIds":[]}},"pendingProofs":[],
             "acceptedOneTimeRequests":{"\#(identity)":[\#(accepted)]},"allowances":{"\#(identity)":\#(allowances)},
             "sentReceipts":{"\#(identity)":\#(receipts)},"usdt":{"attempts":[],"receipts":[\#(usdt)]}}
            """#.utf8))
        }
        let ours = try state(
            #"{"id":\#(request("s1")),"acceptedAt":"2026-11-01T00:00:00Z"}"#, accepted: request("r1"),
            allowances: #"{"groups":[{"id":"g","allowanceIds":["a1"]}],"journal":[\#(entry("j1", "sending")),\#(entry("j2", "succeeded"))],"#
                + #""ledgerRevisionFloor":4,"automaticSpends":[{"attemptId":"j1"}],"endedAllowanceIds":["c:1"]}"#,
            receipts: #"["m1"]"#, usdt: #"{"wallet":"w","paymentId":"u1"}"#
        )
        let theirs = try state(
            #"{"id":\#(request("s2")),"acceptedAt":"2026-12-01T00:00:00Z"}"#, accepted: request("r2"),
            allowances: #"{"groups":[{"id":"g","allowanceIds":["a2"]}],"journal":[\#(entry("j1", "succeeded")),\#(entry("j2", "unknown")),"#
                + #"\#(entry("j3", "sent"))],"ledgerRevisionFloor":7,"automaticSpends":[{"attemptId":"j3"}],"endedAllowanceIds":["c:2"]}"#,
            receipts: #"["m2"]"#, usdt: #"{"wallet":"w","paymentId":"u2"}"#
        )
        try LegacyPaykitWalletBackup(paykitSdkBackupState: "sdk", paykitPaymentState: ours).save(to: storage.storage)

        let uploads = try await uploads(from: storage, over: legacyCopy(sdkState: "sdk", theirs))

        for payload in uploads {
            let written = try XCTUnwrap(payload.paykitPaymentState?.legacyPaykitState)
            func entries(_ field: String, _ list: String? = nil) -> [JSONValue] {
                let own = written[field]?.object?[identity]
                return (list.map { own?.object?[$0] } ?? own)?.array ?? []
            }
            func ids(_ list: [JSONValue], _ key: String) -> Set<String> {
                Set(list.compactMap { $0.object?[key]?.string })
            }
            XCTAssertEqual(ids(entries("subscriptions", "acceptances").compactMap { $0.object?["id"] }, "paymentRequestId"), ["s1", "s2"])
            XCTAssertEqual(ids(entries("acceptedOneTimeRequests"), "paymentRequestId"), ["r1", "r2"])
            XCTAssertEqual(Set(entries("sentReceipts").compactMap(\.string)), ["m1", "m2"])
            XCTAssertEqual(ids(written["usdt"]?.object?["receipts"]?.array ?? [], "paymentId"), ["u1", "u2"])
            let stages = entries("allowances", "journal").map { [$0.object?["attemptId"]?.string, $0.object?["stage"]?.string] }
            XCTAssertEqual(Set(stages), [["j1", "succeeded"], ["j2", "succeeded"], ["j3", "sent"]], "The outcome a payment has stays")
            XCTAssertEqual(ids(entries("allowances", "automaticSpends"), "attemptId"), ["j1", "j3"])
            XCTAssertEqual(Set(entries("allowances", "endedAllowanceIds").compactMap(\.string)), ["c:1", "c:2"])
            XCTAssertEqual(written["allowances"]?.object?[identity]?.object?["ledgerRevisionFloor"], .int(7))
            let group = entries("allowances", "groups").first?.object
            XCTAssertEqual(Set(group?["allowanceIds"]?.array?.compactMap(\.string) ?? []), ["a1", "a2"])
        }
    }

    func testAPhoneWithoutAutomaticPaymentsKeepsAnotherPhonesHistoryInEveryUpload() async throws {
        let request = #"{"paymentRequestId":"r1","counterparty":"c"}"#
        let state = try JSONDecoder().decode([String: JSONValue].self, from: Data(#"""
        {"subscriptions":{},"pendingProofs":[],"allowances":{"\#(identity)":{"groups":[{"id":"g","allowanceIds":["a1"]}],
         "journal":[{"attemptId":"j1","requestId":\#(request),"allowanceId":"a1","amountSats":12,"stage":"succeeded"}],
         "autoPaidRequestIds":[\#(request)],"autoPaidSatsByAllowance":{"c:a1":12}}}}
        """#.utf8))

        let uploads = try await uploads(from: MemoryLegacyStorage(), over: legacyCopy(sdkState: nil, state))

        for payload in uploads {
            XCTAssertEqual(payload.paykitPaymentState?.legacyPaykitState["allowances"], state["allowances"])
        }
    }

    func testAProofAPhoneOnThreeTwoQueuesLaterStaysInEveryUpload() async throws {
        let storage = MemoryLegacyStorage()
        func proof(_ requestId: String, _ fields: String) -> String {
            #"{"identity":"\#(identity)","requestId":{"paymentRequestId":"\#(requestId)","counterparty":"c"},"paymentStarted":true,\#(fields)}"#
        }
        func state(_ proofs: [String]) throws -> [String: JSONValue] {
            try JSONDecoder().decode([String: JSONValue].self, from: Data(#"{"pendingProofs":[\#(proofs.joined(separator: ","))]}"#.utf8))
        }
        let (lightning, onchain) = (#""kind":"bitcoin-bolt11-preimage""#, #""kind":"bitcoin-onchain-txid""#)
        try LegacyPaykitWalletBackup(paykitPaymentState: state([proof("both", lightning + #","proofData":"mine""#)])).save(to: storage.storage)
        let theirs = try state([
            proof("queued", lightning + #","proofData":"theirs""#), proof("both", lightning + #","proofData":"theirs""#),
            proof("accepted", onchain + #","onchainAcceptanceVerified":true"#),
            // Its attempt is never applied here: it may have ended on this phone.
            proof("started", onchain),
        ])

        for payload in try await uploads(from: storage, over: legacyCopy(sdkState: nil, theirs)) {
            let proofs = try XCTUnwrap(payload.paykitPaymentState?.legacyPaykitState["pendingProofs"]?.array).compactMap(\.object)
            XCTAssertEqual(proofs.map { $0["requestId"]?.object?["paymentRequestId"]?.string }, ["queued", "accepted", "both"])
            XCTAssertEqual(proofs.map { $0["proofData"]?.string }, ["theirs", nil, "mine"])
        }
        let kept = try await LegacyPaykitWalletBackup.retained(storage: storage.storage) { nil }
        XCTAssertEqual(kept.paykitPaymentState?["pendingProofs"]?.array?.count, 3)
    }

    func testTheProofWhosePaymentGotFurtherStaysInEveryUpload() async throws {
        let (lightning, onchain) = (#""kind":"bitcoin-bolt11-preimage""#, #""kind":"bitcoin-onchain-txid""#)
        let (paid, verified) = (#","proofData":"theirs""#, #","proofData":"theirs","onchainAcceptanceVerified":true"#)
        func state(_ proofs: [(String, String)], _ attempts: [(String, String)]) throws -> [String: JSONValue] {
            let proofs = proofs.map { id, fields in
                #"{"identity":"\#(identity)","requestId":{"paymentRequestId":"\#(id)","counterparty":"c"},\#(fields)}"#
            }
            let attempts = attempts.map { id, fields in #"{"wallet":"w","quoteId":"\#(id)",\#(fields)}"# }
            let json = #"{"pendingProofs":[\#(proofs.joined(separator: ","))],"#
                + #""usdt":{"attempts":[\#(attempts.joined(separator: ","))],"receipts":[]}}"#
            return try JSONDecoder().decode([String: JSONValue].self, from: Data(json.utf8))
        }
        let (unstarted, started) = (#","paymentStarted":false"#, #","paymentStarted":true"#)
        let ours = try state(
            [
                ("started", lightning + started), ("unstarted", onchain + unstarted), ("paid", lightning + started + #","proofData":"mine""#),
                // This phone has no send under way that could still settle it.
                ("ended", onchain + started),
            ],
            [
                ("started", #""paymentStarted":true,"proofQueued":false"#),
                ("delivered", #""paymentStarted":true,"proof":"mine","proofQueued":true"#),
            ]
        )
        let theirs = try state(
            [
                ("started", lightning + started + paid), ("unstarted", onchain + started + verified), ("paid", lightning + started + paid),
                ("ended", onchain + started + verified),
            ],
            [
                ("started", #""paymentStarted":true,"proof":"theirs","proofQueued":false"#),
                ("delivered", #""paymentStarted":true,"proof":"theirs","proofQueued":false"#),
            ]
        )
        let storage = MemoryLegacyStorage()
        try LegacyPaykitWalletBackup(paykitPaymentState: ours).save(to: storage.storage)
        func proofs(_ entries: JSONValue?, id: ([String: JSONValue]) -> String?, _ field: String) -> [String: String] {
            Dictionary(uniqueKeysWithValues: (entries?.array ?? []).compactMap(\.object).compactMap { entry in
                id(entry).map { ($0, entry[field]?.string ?? "none") }
            })
        }
        let requestId = { (entry: [String: JSONValue]) in entry["requestId"]?.object?["paymentRequestId"]?.string }

        for payload in try await uploads(from: storage, over: legacyCopy(sdkState: nil, theirs)) {
            let written = try XCTUnwrap(payload.paykitPaymentState?.legacyPaykitState)
            XCTAssertEqual(
                proofs(written["pendingProofs"], id: requestId, "proofData"),
                ["started": "theirs", "unstarted": "theirs", "paid": "mine", "ended": "theirs"]
            )
            XCTAssertEqual(
                proofs(written["usdt"]?.object?["attempts"], id: { $0["quoteId"]?.string }, "proof"), ["started": "theirs", "delivered": "mine"]
            )
        }
    }

    func testTheFirstBackupLeavesTheProofOfAnotherPhonesSendForThatPhoneToFinish() async throws {
        func copy(_ fields: String) throws -> Data {
            let proof = #"{"identity":"\#(identity)","requestId":{"paymentRequestId":"r","counterparty":"c"},"#
                + #""kind":"bitcoin-onchain-txid","paymentStarted":true\#(fields)}"#
            return try legacyCopy(sdkState: nil, JSONDecoder().decode([String: JSONValue].self, from: Data(#"{"pendingProofs":[\#(proof)]}"#.utf8)))
        }
        let storage = MemoryLegacyStorage()
        _ = try await LegacyPaykitWalletBackup.retained(storage: storage.storage) { try copy("") }

        for payload in try await uploads(from: storage, over: copy(#","proofData":"theirs","onchainAcceptanceVerified":true"#)) {
            let proofs = try XCTUnwrap(payload.paykitPaymentState?.legacyPaykitState["pendingProofs"]?.array)
            XCTAssertEqual(proofs.map { $0.object?["proofData"] }, [.string("theirs")])
        }
    }

    func testThePaymentListsThisPhoneUsedStayUsedInEveryUpload() async throws {
        func sdkState(_ state: String, _ versions: String, _ owners: String) -> String {
            #"{"consumedPrivatePaymentListOwners":\#(owners),"consumedPrivatePaymentListVersions":\#(versions),"sdkState":"\#(state)"}"#
        }
        let uploaded = try legacyCopy(
            sdkState: sdkState("uploaded", #"{"alice":4,"bob":7}"#, #"{"alice":"a4","bob":"b7"}"#), [:]
        )
        let storage = MemoryLegacyStorage()
        // 3.2 used alice's and carol's lists after its last upload, and none of dave's.
        storage.paymentLists = Data(#"""
        {"contacts":{"alice":{"remoteEndpoints":[],"consumedPrivatePaymentListVersion":5},
                     "carol":{"remoteEndpoints":[],"consumedPrivatePaymentListVersion":1,"consumedPrivatePaymentListOwner":"c1"},
                     "dave":{"remoteEndpoints":[]}}}
        """#.utf8)
        let first = try await LegacyPaykitWalletBackup.retained(storage: storage.storage) { uploaded }
        let used = sdkState("uploaded", #"{"alice":5,"bob":7,"carol":1}"#, #"{"bob":"b7","carol":"c1"}"#)
        XCTAssertEqual(first.paykitSdkBackupState, used)

        // The first upload after the update still finds 3.2's own copy.
        let uploads = try await uploads(from: storage, over: uploaded)
        XCTAssertEqual(uploads.map(\.paykitSdkBackupState), [used, used])

        let later = try legacyCopy(sdkState: sdkState("later", #"{"alice":6,"bob":7}"#, #"{"alice":"a6"}"#), [:])
        let laterUploads = try await self.uploads(from: storage, over: later)
        let expected = sdkState("later", #"{"alice":6,"bob":7,"carol":1}"#, #"{"alice":"a6","carol":"c1"}"#)
        XCTAssertEqual(laterUploads.map(\.paykitSdkBackupState), [expected, expected])
    }

    func testARestoreKeepsTheUsdtPaymentsOnlyARecoveryRecordHolds() async throws {
        func payments(_ attempts: [(id: String, isStarted: Bool)]) -> JSONValue {
            .object([
                "attempts": .array(attempts.map {
                    .object(["wallet": .string("w"), "quoteId": .string($0.id), "paymentStarted": .bool($0.isStarted)])
                }),
                "receipts": .array([]),
            ])
        }
        let written = WrittenCopies()
        let writer = UsdtRecoveryBackupStore(put: { _, data in _ = await written.add(data) }, keys: { [] }, get: { _ in nil })
        try await writer.persist(snapshot: "signed-now")
        let record = try JSONEncoder().encode(UsdtRecoveryBackupV1(
            version: 1, usdtWallet: "signed", paykitUsdtState: payments([("both", true), ("new", true)])
        ))
        let records = await Dictionary(uniqueKeysWithValues: (written.copies + [record]).map { data in
            ("USDT_RECOVERY_V1_" + SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined(), data)
        })
        let store = UsdtRecoveryBackupStore(put: { _, _ in }, keys: { Array(records.keys) }, get: { records[$0] })

        let recovered = try await store.restore(legacyWallet: nil) { _ in }

        XCTAssertEqual(recovered, [payments([("both", true), ("new", true)])])
        let payload = try JSONDecoder().decode(
            WalletBackupV1.self, from: legacyCopy(sdkState: nil, ["usdt": payments([("both", false)])])
        )
        let restored = LegacyPaykitWalletBackup(payload, recoveredUsdtPayments: recovered)
        XCTAssertEqual(restored.paykitPaymentState?["usdt"], payments([("new", true), ("both", true)]))
    }

    /// Only a phone on 3.2 changes the v0.1 SDK state, so another one than this phone's is always newer.
    func testTheSdkStateAPhoneOnThreeTwoBacksUpLaterReplacesThisPhones() async throws {
        for (own, theirs, expected) in [("first", "later", "later"), (nil, "later", "later"), ("first", nil, "first")] {
            let storage = MemoryLegacyStorage()
            try LegacyPaykitWalletBackup(paykitSdkBackupState: own).save(to: storage.storage)

            let uploads = try await uploads(from: storage, over: legacyCopy(sdkState: theirs, [:]))

            XCTAssertEqual(uploads.map(\.paykitSdkBackupState), [expected, expected])
        }
    }

    /// Another phone's wallet copy with these Paykit v0.1 fields.
    private func legacyCopy(sdkState: String?, _ state: [String: JSONValue]) throws -> Data {
        try JSONEncoder().encode(WalletBackupV1(
            version: 1, createdAt: 2, transfers: [], watchOnlyAccounts: nil, watchOnlyAccountAllocationState: nil,
            paykitSdkBackupState: sdkState, paykitPaymentState: WalletBackupPaymentState(activeOnchainAttempt: nil, legacyPaykitState: state)
        ))
    }

    /// Two backups of a phone keeping `storage`, the first of which finds `stored` new.
    private func uploads(from storage: MemoryLegacyStorage, over stored: Data) async throws -> [WalletBackupV1] {
        let build = { @Sendable () async throws -> Data in
            let retained = try await LegacyPaykitWalletBackup.retained(storage: storage.storage) { nil }
            return try JSONEncoder().encode(WalletBackupV1(
                version: 1, createdAt: 1, transfers: [], watchOnlyAccounts: nil, watchOnlyAccountAllocationState: nil,
                paykitSdkBackupState: retained.paykitSdkBackupState, paykitPaymentState: retained.paymentState(activeOnchainAttempt: nil)
            ))
        }
        let writes = WrittenCopies()
        let defaults = try makeIsolatedDefaults()
        let attempts = OnchainSendAttemptService(store: MemoryAttemptStore(), legacyPaykit: storage.storage)
        let service = BackupService(
            defaults: defaults,
            backupData: { _ in try await build() },
            putMerged: { _, _, merge, build in
                if await writes.copies.isEmpty {
                    try await merge(stored)
                }
                return try await writes.add(build())
            },
            applyWalletAdditions: {
                try await BackupService.applyMergedWallet($0, attempts: attempts, legacyPaykit: storage.storage, defaults: defaults)
            }
        )
        for _ in 0 ..< 2 {
            let outcome = await service.triggerBackup(category: .wallet)
            XCTAssertTrue(outcome == .completed)
        }
        let copies = await writes.copies
        XCTAssertEqual(copies.count, 2)
        return try copies.map { try JSONDecoder().decode(WalletBackupV1.self, from: $0) }
    }

    func testAMetadataUploadKeepsThisPhonesSignedOutStateOverTheOtherCopysSession() throws {
        let local = try JSONSerialization.data(withJSONObject: ["version": 1, "createdAt": 1, "tagMetadata": []])
        let stored = try JSONSerialization.data(withJSONObject: [
            "version": 1, "createdAt": 2, "tagMetadata": [],
            "pubkySession": ["secret": "theirs"],
            "pubkyContactProfileOverrides": ["pubkycontact": ["name": "Theirs"]],
            "pubkyContactEdits": ["pubkyme": ["pubkycontact": ["profile": ["name": "Theirs"], "updatedAt": 1]]],
            "pubkyRingContacts": ["pubkyme": [["publicKey": "pubkycontact", "name": "Theirs"]]],
        ])
        let merged = try vssMergeJson(category: "METADATA", local: local, stored: stored)
        XCTAssertNotNil(try (JSONSerialization.jsonObject(with: merged) as? [String: Any])?["pubkySession"])

        let upload = try BackupMerge.keepingOwnMetadataState(merged: merged, local: local)

        let written = try XCTUnwrap(JSONSerialization.jsonObject(with: upload) as? [String: Any])
        XCTAssertNil(written["pubkySession"])
        XCTAssertNil(written["pubkyContactProfileOverrides"])
        // Merged into this phone's own beforehand, less what was deleted here.
        XCTAssertNil(written["pubkyContactEdits"])
        XCTAssertNil(written["pubkyRingContacts"])
    }

    func testAnotherPhonesSparkExitInProgressTravelsButIsNotAppliedHere() throws {
        let local = try wallet(transfer: "a", sdkState: "sdk-mine")
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: local) as? [String: Any])
        let transfers = [
            Bitkit.Transfer(id: "exit-open", type: .sparkExit, amountSats: 5000, createdAt: 2),
            Bitkit.Transfer(id: "exit-done", type: .sparkExit, amountSats: 6000, isSettled: true, createdAt: 3, settledAt: 4),
        ]
        json["transfers"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(transfers))
        let stored = try JSONSerialization.data(withJSONObject: json)

        let merged = try vssMergeJson(category: "WALLET", local: local, stored: stored)

        XCTAssertEqual(try JSONDecoder().decode(WalletBackupV1.self, from: merged).transfers.map(\.id), ["a", "exit-open", "exit-done"])
        XCTAssertEqual(try BackupMerge.walletAdditions(merged: merged, local: local, stored: stored).transfers.map(\.id), ["exit-done"])
    }

    func testAStartupWalletMergeRaisesTheReservedIndexesAndTheNextWriteStillCarriesTheOtherCopy() async throws {
        let local = try wallet(transfer: "a", sdkState: "sdk-mine")
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: wallet(
            transfer: "a", sdkState: "sdk-mine", usdtWallet: "usdt-theirs"
        )) as? [String: Any])
        json["privatePaykitHighestReservedReceiveIndexByAddressType"] = ["nativeSegwit": 7]
        let exit = Bitkit.Transfer(id: "exit-open", type: .sparkExit, amountSats: 5000, createdAt: 2)
        var transfers = try XCTUnwrap(json["transfers"] as? [Any])
        try transfers.append(JSONSerialization.jsonObject(with: JSONEncoder().encode(exit)))
        json["transfers"] = transfers
        let stored = try JSONSerialization.data(withJSONObject: json)
        let defaults = try makeIsolatedDefaults()
        let reservations = ReceiveAddressReservationStore(defaults: defaults)
        let writes = WrittenCopies()
        let service = makeStartupService(defaults: defaults, local: local, stored: stored, reservations: reservations, writes: writes)

        let merged = await service.mergeStoredCopies(generation: 0)
        let ceilings = await reservations.backupSnapshot()
        let outcome = await service.triggerBackup(category: .wallet)

        XCTAssertTrue(merged)
        XCTAssertEqual(ceilings, ["nativeSegwit": 7])
        XCTAssertTrue(outcome == .completed)
        let copies = await writes.copies
        let written = try JSONDecoder().decode(WalletBackupV1.self, from: XCTUnwrap(copies.last))
        XCTAssertEqual(written.usdtWallet, "usdt-theirs")
        XCTAssertEqual(written.transfers.map(\.id), ["a", "exit-open"])
    }

    func testAStartupWalletMergeSkipsTheCopyThisPhoneRestored() async throws {
        let local = try wallet(transfer: "a", sdkState: "sdk-mine")
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: local) as? [String: Any])
        json["privatePaykitHighestReservedReceiveIndexByAddressType"] = ["nativeSegwit": 7]
        let stored = try JSONSerialization.data(withJSONObject: json)
        let defaults = try makeIsolatedDefaults()
        let reservations = ReceiveAddressReservationStore(defaults: defaults)
        let service = makeStartupService(defaults: defaults, local: local, stored: stored, reservations: reservations, writes: WrittenCopies())

        try await service.recordRestoredCopy(stored, version: 1, category: .wallet)
        let merged = await service.mergeStoredCopies(generation: 0)

        XCTAssertTrue(merged)
        let ceilings = await reservations.backupSnapshot()
        XCTAssertNil(ceilings)
    }

    func testAStartupWalletMergeWaitsForAPendingRestore() async throws {
        let local = try wallet(transfer: "a", sdkState: "sdk-mine")
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: local) as? [String: Any])
        json["privatePaykitHighestReservedReceiveIndexByAddressType"] = ["nativeSegwit": 7]
        let defaults = try makeIsolatedDefaults()
        let reservations = ReceiveAddressReservationStore(defaults: defaults)
        let pending = WalletBackupRestoreGate(load: { Data() }, store: { _ in }, clear: {})
        let service = try makeStartupService(
            defaults: defaults, local: local, stored: JSONSerialization.data(withJSONObject: json), reservations: reservations,
            writes: WrittenCopies(), restoreGate: pending
        )

        let merged = await service.mergeStoredCopies(generation: 0)

        XCTAssertTrue(merged)
        let ceilings = await reservations.backupSnapshot()
        XCTAssertNil(ceilings)
    }

    func testAPendingRestoreKeepsAFailedActivityMergeForRetry() async throws {
        let local = try wallet(transfer: "a", sdkState: "sdk-mine")
        let defaults = try makeIsolatedDefaults()
        let pending = WalletBackupRestoreGate(load: { Data() }, store: { _ in }, clear: {})
        let service = makeStartupService(
            defaults: defaults, local: local, stored: local, reservations: ReceiveAddressReservationStore(defaults: defaults),
            writes: WrittenCopies(), restoreGate: pending, mergeStoredCopy: { _, _, _ in throw URLError(.timedOut) }
        )

        let merged = await service.mergeStoredCopies(generation: 0)

        XCTAssertFalse(merged, "A pending wallet restore must not drop the failed activity merge's retry")
    }

    func testAMergeRetiresTheShownAddressTheOtherPhoneReservedBelowThisPhonesOwnReservation() async throws {
        let defaults = try makeIsolatedDefaults()
        let nextIndex = OSAllocatedUnfairLock(initialState: UInt32(12))
        let prefix = Env.network == .bitcoin ? "bc1qindex" : "bcrt1qindex"
        let derive: ReceiveAddressReservationStore.Derive = { _, _ in
            let index = nextIndex.withLock { next in
                defer { next += 1 }
                return next
            }
            return .init(address: "\(prefix)\(index)", index: index)
        }
        let reservations = ReceiveAddressReservationStore(defaults: defaults, operations: .init(
            resolve: { _, index in "\(prefix)\(index)" },
            reveal: { _, index, _ in nextIndex.withLock { $0 = max($0, index + 1) } }
        ))
        // Receive shows index 12 here, past which 3.2 gave a contact index 13.
        let shown = try await reservations.nextNonReservedReceiveAddress(addressType: .nativeSegwit, derive: derive)
        defaults.set(shown, forKey: "onchainAddress")
        XCTAssertEqual(shown, "\(prefix)12")
        // The other phone gave index 12 to a contact of its own and backed up.
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: wallet(transfer: "a", sdkState: "sdk-mine")) as? [String: Any])
        json["privatePaykitHighestReservedReceiveIndexByAddressType"] = ["nativeSegwit": 13]
        let local = try JSONSerialization.data(withJSONObject: json)
        json["privatePaykitHighestReservedReceiveIndexByAddressType"] = ["nativeSegwit": 12]
        let stored = try JSONSerialization.data(withJSONObject: json)
        let service = makeStartupService(defaults: defaults, local: local, stored: stored, reservations: reservations, writes: WrittenCopies())

        let merged = await service.mergeStoredCopies(generation: 0)
        let outcome = await service.triggerBackup(category: .wallet)

        XCTAssertTrue(merged)
        XCTAssertTrue(outcome == .completed)
        XCTAssertNotEqual(
            defaults.string(forKey: "onchainAddress"), shown, "Receive still shows index 12, which the other phone reserved for a contact"
        )
        let next = try await reservations.nextNonReservedReceiveAddress(addressType: .nativeSegwit, derive: derive)
        XCTAssertEqual(next, "\(prefix)13")
    }

    func testTheNodeMovesPastTheAddressesTheOtherPhoneGaveOnceTheyJoin() async throws {
        let defaults = try makeIsolatedDefaults()
        defaults.set("nativeSegwit", forKey: "selectedAddressType")
        let revealed = expectation(description: "The node moved to the highest address the other phone gave")
        let reservations = ReceiveAddressReservationStore(defaults: defaults, operations: .init(
            resolve: { _, index in "\(index)" },
            reveal: { _, index, _ in
                XCTAssertEqual(index, 20)
                revealed.fulfill()
            }
        ))
        var additions = BackupMerge.WalletAdditions()
        additions.reservedReceiveIndexCeilings = ["nativeSegwit": 20]

        try await BackupService.applyMergedWallet(additions, reservations: reservations, defaults: defaults)

        await fulfillment(of: [revealed], timeout: 5)
    }

    func testAStartupWalletMergeStillRunsWhenTheActivityMergeFails() async throws {
        let local = try wallet(transfer: "a", sdkState: "sdk-mine")
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: local) as? [String: Any])
        json["privatePaykitHighestReservedReceiveIndexByAddressType"] = ["nativeSegwit": 7]
        let stored = try JSONSerialization.data(withJSONObject: json)
        let defaults = try makeIsolatedDefaults()
        let reservations = ReceiveAddressReservationStore(defaults: defaults)
        let service = makeStartupService(
            defaults: defaults, local: local, stored: stored, reservations: reservations, writes: WrittenCopies(),
            mergeStoredCopy: { _, _, _ in throw URLError(.timedOut) }
        )

        let merged = await service.mergeStoredCopies(generation: 0)

        XCTAssertFalse(merged, "The failed activity merge must still be retried")
        let ceilings = await reservations.backupSnapshot()
        XCTAssertEqual(ceilings, ["nativeSegwit": 7], "A failed activity merge hid the index the other phone reserved")
    }

    func testAStartupWalletMergeWaitsForAWalletUploadInFlight() async throws {
        let local = try wallet(transfer: "a", sdkState: "sdk-mine")
        let stored = try wallet(transfer: "b", sdkState: "sdk-theirs")
        let events = WriteEvents()
        let uploading = expectation(description: "Wallet upload started")
        let (uploadGate, releaseUpload) = AsyncStream<Void>.makeStream()
        defer { releaseUpload.finish() }
        let service = try BackupService(
            defaults: makeIsolatedDefaults(),
            backupData: { _ in local },
            putMerged: { _, _, _, build in
                await events.record("upload")
                uploading.fulfill()
                for await _ in uploadGate {}
                await events.record("upload done")
                return try await Bitkit.MergedCopy.of(build(), version: 1)
            },
            applyWalletAdditions: { _ in },
            fetchBackup: { key in
                if key == BackupCategory.wallet.rawValue {
                    await events.record("startup read")
                }
                return key == BackupCategory.wallet.rawValue ? stored : nil
            }
        )

        let upload = Task { await service.triggerBackup(category: .wallet) }
        await fulfillment(of: [uploading], timeout: 2)
        let startup = Task { await service.mergeStoredCopies(generation: 0) }
        try await Task.sleep(nanoseconds: 200_000_000)
        releaseUpload.finish()
        _ = await upload.value
        _ = await startup.value

        let recorded = await events.names
        XCTAssertEqual(recorded, ["upload", "upload done", "startup read"])
    }

    private func makeStartupService(
        defaults: UserDefaults, local: Data, stored: Data, reservations: ReceiveAddressReservationStore, writes: WrittenCopies,
        restoreGate: WalletBackupRestoreGate = WalletBackupRestoreGate(load: { nil }, store: { _ in }, clear: {}),
        mergeStoredCopy: @escaping BackupService.MergeStored = { _, _, _ in nil }
    ) -> BackupService {
        let storedCopy = Bitkit.MergedCopy.of(stored, version: 1)
        return BackupService(
            defaults: defaults,
            backupData: { _ in local },
            putMerged: { _, seen, merge, build in
                if seen != storedCopy {
                    try await merge(stored)
                }
                return try await writes.add(build())
            },
            mergeStoredCopy: mergeStoredCopy,
            applyWalletAdditions: { additions in
                try await BackupService.applyMergedWallet(additions, reservations: reservations, defaults: defaults)
            },
            walletRestoreGate: restoreGate,
            fetchBackup: { $0 == BackupCategory.wallet.rawValue ? stored : nil }
        )
    }

    func testAnUndecodableStoredCopyIsWrittenOver() async throws {
        let local = try wallet(transfer: "a", sdkState: "sdk-mine")
        let writes = WrittenCopies()
        let putMerged: BackupService.PutMerged = { _, _, merge, build in
            do {
                try await merge(Data("[1]".utf8))
                XCTFail("A copy that is not a JSON object must not merge")
            } catch {
                guard case .Undecodable = VssMergeBridge.handlerError(for: error, isMerge: true) else {
                    XCTFail("Expected an undecodable copy, got \(error)")
                    throw error
                }
            }
            return try await writes.add(build())
        }
        let defaults = try makeIsolatedDefaults()
        let service = BackupService(defaults: defaults, backupData: { _ in local }, putMerged: putMerged)

        let outcome = await service.triggerBackup(category: .wallet)

        XCTAssertTrue(outcome == .completed)
        let copies = await writes.copies
        XCTAssertEqual(copies, [local])
        let restarted = BackupService(defaults: defaults, backupData: { _ in local }, putMerged: { _, seen, _, _ in
            XCTAssertEqual(seen, Bitkit.MergedCopy.of(local, version: 1))
            return seen
        })
        _ = await restarted.triggerBackup(category: .wallet)
    }

    func testThisPhonesUnreadableStateFailsTheWriteInsteadOfWritingOver() async throws {
        let stored = try wallet(transfer: "b", sdkState: "sdk-theirs")
        let writes = WrittenCopies()
        let putMerged: BackupService.PutMerged = { _, _, merge, build in
            do {
                try await merge(stored)
                XCTFail("This phone's unreadable state must not merge")
            } catch {
                guard case .Failed = Bitkit.VssMergeBridge.handlerError(for: error, isMerge: true) else {
                    XCTFail("Expected a failed write, got \(error)")
                    throw error
                }
                throw error
            }
            return try await writes.add(build())
        }
        let unreadable = DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "local payment state"))
        let service = try BackupService(
            defaults: makeIsolatedDefaults(),
            backupData: { _ in throw unreadable },
            putMerged: putMerged,
            waitForBackupDelay: { throw CancellationError() }
        )

        let outcome = await service.triggerBackup(category: .wallet)

        XCTAssertFalse(outcome == .completed)
        let copies = await writes.copies
        XCTAssertTrue(copies.isEmpty)
    }

    func testAMergeJoinsWhoGotWhichAddressAndTheUploadCarriesBothPhonesRecords() async throws {
        let bob = "pubky" + String(repeating: "y", count: 52)
        let carol = "pubky" + String(repeating: "y", count: 51) + "b"
        let prefix = Env.network == .bitcoin ? "bc1qindex" : "bcrt1qindex"
        let defaults = try makeIsolatedDefaults()
        let reservations = ReceiveAddressReservationStore(defaults: defaults, operations: .init(
            resolve: { _, index in "\(prefix)\(index)" }, reveal: { _, _, _ in }, derive: { _, _ in .init(address: "\(prefix)0", index: 0) }
        ))
        let mine = try await reservations.newAddress(for: bob, addressType: .nativeSegwit)
        await reservations.mergeBackup(["nativeSegwit": 2], legacyPublicAddresses: [])
        defaults.set("\(prefix)9", forKey: "onchainAddress")
        // The other phone gave Bob and Carol an address each, below the ceiling this phone already knows.
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: wallet(transfer: "a", sdkState: "sdk-mine")) as? [String: Any])
        json["privatePaykitHighestReservedReceiveIndexByAddressType"] = ["nativeSegwit": 2]
        json["paykitGivenAddresses"] = [
            bob: [["addressType": "nativeSegwit", "receiveIndex": 1, "address": "\(prefix)1"]],
            carol: [["addressType": "nativeSegwit", "receiveIndex": 2, "address": "\(prefix)2"]],
        ]
        let written = try await writtenRecord(of: reservations, mergedWith: JSONSerialization.data(withJSONObject: json), defaults: defaults)

        let bobs = await [reservations.contact(forAddresses: [mine]), reservations.contact(forAddresses: ["\(prefix)1"])]
        let carols = await reservations.contact(forAddresses: ["\(prefix)2"])
        XCTAssertEqual(bobs, [bob, bob])
        XCTAssertEqual(carols, carol)
        XCTAssertEqual(defaults.string(forKey: "onchainAddress"), "\(prefix)9", "Joining the record alone leaves Receive as it is")
        XCTAssertEqual(written?[bob]?.map(\.receiveIndex), [0, 1])
        XCTAssertEqual(written?[carol]?.map(\.receiveIndex), [2])
    }

    func testTheUploadLeavesOutAnAddressTheOtherPhoneGaveWhoseListNeverWentOutHere() async throws {
        let bob = "pubky" + String(repeating: "y", count: 52)
        let carol = "pubky" + String(repeating: "y", count: 51) + "b"
        let defaults = try makeIsolatedDefaults()
        let reservations = ReceiveAddressReservationStore(defaults: defaults, operations: .init(
            resolve: { _, index in "index\(index)" }, reveal: { _, _, _ in }, derive: { _, _ in .init(address: "index0", index: 0) }
        ))
        _ = try await reservations.newAddress(for: bob, addressType: .nativeSegwit, isForList: true)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: wallet(transfer: "a", sdkState: "sdk-mine")) as? [String: Any])
        json["paykitGivenAddresses"] = [carol: [["addressType": "nativeSegwit", "receiveIndex": 0, "address": "index0"]]]

        let written = try await writtenRecord(of: reservations, mergedWith: JSONSerialization.data(withJSONObject: json), defaults: defaults)

        XCTAssertEqual(written, [carol: [PaykitGivenAddress(addressType: "nativeSegwit", receiveIndex: 0, address: "index0")]])
    }

    /// Who got which address in the copy a backup writes after it merged `stored`.
    private func writtenRecord(
        of reservations: ReceiveAddressReservationStore, mergedWith stored: Data, defaults: UserDefaults
    ) async throws -> [String: [PaykitGivenAddress]]? {
        let writes = WrittenCopies()
        let service = BackupService(
            defaults: defaults,
            backupData: { _ in
                try await JSONEncoder().encode(WalletBackupV1(
                    version: 1, createdAt: 1, transfers: [], watchOnlyAccounts: nil, watchOnlyAccountAllocationState: nil,
                    paykitGivenAddresses: reservations.givenAddressesSnapshot()
                ))
            },
            putMerged: { _, _, merge, build in
                try await merge(stored)
                return try await writes.add(build())
            },
            applyWalletAdditions: { try await BackupService.applyMergedWallet($0, reservations: reservations, defaults: defaults) },
            walletRestoreGate: WalletBackupRestoreGate(load: { nil }, store: { _ in }, clear: {})
        )

        let outcome = await service.triggerBackup(category: .wallet)

        XCTAssertTrue(outcome == .completed)
        let copies = await writes.copies
        return try JSONDecoder().decode(WalletBackupV1.self, from: XCTUnwrap(copies.last)).paykitGivenAddresses
    }

    func testAnUnreadableRecordOfGivenAddressesLeavesTheRestToMerge() throws {
        let local = try wallet(transfer: "a", sdkState: "sdk-mine")
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: local) as? [String: Any])
        json["privatePaykitHighestReservedReceiveIndexByAddressType"] = ["nativeSegwit": 7]
        json["paykitGivenAddresses"] = "later format"
        let stored = try JSONSerialization.data(withJSONObject: json)

        let additions = try BackupMerge.walletAdditions(
            merged: vssMergeJson(category: "WALLET", local: local, stored: stored), local: local, stored: stored
        )

        XCTAssertEqual(additions.givenAddresses, [:])
        XCTAssertEqual(additions.reservedReceiveIndexCeilings, ["nativeSegwit": 7])
    }

    func testTheReservedCeilingsAreTheStoredCopysEvenBelowThisPhonesOwn() throws {
        var localJson = try XCTUnwrap(JSONSerialization.jsonObject(with: wallet(
            transfer: "a",
            sdkState: "sdk-mine"
        )) as? [String: Any])
        localJson["privatePaykitHighestReservedReceiveIndexByAddressType"] = ["nativeSegwit": 13]
        let local = try JSONSerialization.data(withJSONObject: localJson)
        var storedJson = localJson
        storedJson["privatePaykitHighestReservedReceiveIndexByAddressType"] = ["nativeSegwit": 12]
        let stored = try JSONSerialization.data(withJSONObject: storedJson)

        let merged = try vssMergeJson(category: "WALLET", local: local, stored: stored)
        let additions = try BackupMerge.walletAdditions(merged: merged, local: local, stored: stored)

        XCTAssertEqual(additions.reservedReceiveIndexCeilings, ["nativeSegwit": 12], "The other phone's ceiling, not the merged maximum")
    }

    func testAReservedIndexZeroCountsWhenThisPhoneHasNone() async throws {
        let local = try wallet(transfer: "a", sdkState: "sdk-mine")
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: local) as? [String: Any])
        json["privatePaykitHighestReservedReceiveIndexByAddressType"] = ["nativeSegwit": 0]
        let stored = try JSONSerialization.data(withJSONObject: json)

        let merged = try vssMergeJson(category: "WALLET", local: local, stored: stored)
        let additions = try BackupMerge.walletAdditions(merged: merged, local: local, stored: stored)
        XCTAssertEqual(additions.reservedReceiveIndexCeilings, ["nativeSegwit": 0])

        let store = try ReceiveAddressReservationStore(defaults: makeIsolatedDefaults())
        await store.mergeBackup(["nativeSegwit": 0], legacyPublicAddresses: [])
        let snapshot = await store.backupSnapshot()
        XCTAssertEqual(snapshot, ["nativeSegwit": 0])
    }

    func testATransferTheOtherPhoneSettledSettlesThePendingOneHeldHere() throws {
        let local = try wallet(transfer: "a", sdkState: "sdk-mine")
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: local) as? [String: Any])
        let pending = try XCTUnwrap(JSONDecoder().decode(WalletBackupV1.self, from: local).transfers.first)
        let settled = Bitkit.Transfer(
            id: pending.id, type: pending.type, amountSats: pending.amountSats, isSettled: true, createdAt: pending.createdAt, settledAt: 9
        )
        json["transfers"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode([settled]))
        let stored = try JSONSerialization.data(withJSONObject: json)

        let merged = try vssMergeJson(category: "WALLET", local: local, stored: stored)
        let additions = try BackupMerge.walletAdditions(merged: merged, local: local, stored: stored)

        XCTAssertEqual(additions.transfers.map(\.isSettled), [true])
        let transfers = try Bitkit.TransferStorage(defaults: makeIsolatedDefaults())
        let detailed = Bitkit.Transfer(
            id: pending.id, type: pending.type, amountSats: pending.amountSats, channelId: "mine", createdAt: pending.createdAt
        )
        try transfers.insert(detailed)
        try transfers.insertMissingOrSettled(additions.transfers)
        XCTAssertEqual(try transfers.getAll().map(\.isSettled), [true])
        // Only the settled fields change: this phone's details stay.
        XCTAssertEqual(try transfers.getAll().first?.channelId, "mine")
        XCTAssertEqual(try transfers.getAll().first?.settledAt, 9)
        // A replay, or the pending copy coming back, leaves the settled one.
        try transfers.insertMissingOrSettled([pending, settled])
        XCTAssertEqual(try transfers.getAll().map(\.isSettled), [true])
    }

    func testAForceCloseThisNodeStillSweepsStaysPendingWhenTheOtherPhoneCallsItSettled() throws {
        let transfers = try Bitkit.TransferStorage(defaults: makeIsolatedDefaults())
        let mine = Bitkit.Transfer(id: "fc", type: .forceClose, amountSats: 75000, channelId: "chan-x", createdAt: 1)
        try transfers.insert(mine)
        // The other phone's node has no balance for chan-x, so its sync settled the imported row.
        let theirs = Bitkit.Transfer(
            id: "fc", type: .forceClose, amountSats: 75000, channelId: "chan-x", isSettled: true, createdAt: 1, settledAt: 9
        )

        // This node still holds chan-x's pending sweep.
        try transfers.insertMissingOrSettled([theirs], claimedChannelIds: ["chan-x"])

        XCTAssertEqual(try transfers.getAll().map(\.isSettled), [false])
    }

    func testAChannelTransferStaysPendingWhileThisNodesBalancesAreUnknown() throws {
        let transfers = try Bitkit.TransferStorage(defaults: makeIsolatedDefaults())
        let mine = Bitkit.Transfer(id: "cc", type: .coopClose, amountSats: 50000, channelId: "chan-y", createdAt: 1)
        try transfers.insert(mine)
        let theirs = Bitkit.Transfer(
            id: "cc", type: .coopClose, amountSats: 50000, channelId: "chan-y", isSettled: true, createdAt: 1, settledAt: 9
        )

        try transfers.insertMissingOrSettled([theirs], claimedChannelIds: nil)

        XCTAssertEqual(try transfers.getAll().map(\.isSettled), [false])
    }

    func testASparkExitRunningHereStaysPendingWhenTheOtherPhoneCallsItSettled() throws {
        let local = try wallet(transfer: "a", sdkState: "sdk-mine")
        var localJson = try XCTUnwrap(JSONSerialization.jsonObject(with: local) as? [String: Any])
        let exit = Bitkit.Transfer(id: "exit", type: .sparkExit, amountSats: 1000, createdAt: 1)
        localJson["transfers"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode([exit]))
        let mine = try JSONSerialization.data(withJSONObject: localJson)
        let settled = Bitkit.Transfer(id: "exit", type: .sparkExit, amountSats: 1000, isSettled: true, createdAt: 1, settledAt: 9)
        localJson["transfers"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode([settled]))
        let stored = try JSONSerialization.data(withJSONObject: localJson)

        let merged = try vssMergeJson(category: "WALLET", local: mine, stored: stored)
        let additions = try BackupMerge.walletAdditions(merged: merged, local: mine, stored: stored)

        XCTAssertEqual(additions.transfers.map(\.id), [])
    }

    func testAppliedWalletAdditionsInsertOnlyMissingTransfers() async throws {
        let defaults = try makeIsolatedDefaults()
        let transfers = Bitkit.TransferStorage(defaults: defaults)
        let mine = Bitkit.Transfer(id: "a", type: .toSpending, amountSats: 1000, createdAt: 1)
        try transfers.insert(mine)
        var additions = BackupMerge.WalletAdditions()
        additions.transfers = [
            Bitkit.Transfer(id: "a", type: .toSavings, amountSats: 1, createdAt: 2),
            Bitkit.Transfer(id: "b", type: .toSpending, amountSats: 2000, createdAt: 3),
        ]
        additions.reservedReceiveIndexCeilings = ["nativeSegwit": 4]
        additions.highestWatchOnlyAccountIndexes = ["1": 2]
        let reservations = ReceiveAddressReservationStore(defaults: defaults)

        try await BackupService.applyMergedWallet(
            additions,
            transfers: transfers,
            reservations: reservations,
            defaults: defaults
        )

        let stored = try transfers.getAll()
        XCTAssertEqual(stored.map(\.id), ["a", "b"])
        XCTAssertEqual(stored.first?.type, mine.type)
        let ceilings = await reservations.backupSnapshot()
        XCTAssertEqual(ceilings, ["nativeSegwit": 4])
        XCTAssertEqual(try WatchOnlyAccountStore.backupSnapshot(defaults: defaults).allocationState.highestAccountIndexByWallet, ["1": 2])
    }

    @MainActor
    func testTheMetadataCacheAndWalletNamesMergeByTheirRules() throws {
        let cache = try JSONSerialization.jsonObject(with: JSONEncoder().encode(SettingsViewModel.shared.getAppCacheData())) as? [String: Any]
        var mine = try XCTUnwrap(cache)
        mine["hasSeenShopIntro"] = false
        mine["backupIgnoreTimestamp"] = 10.0
        mine["dismissedSuggestions"] = ["backup"]
        mine["onchainAddress"] = "bcrt1qmine"
        var theirs = mine
        theirs["hasSeenShopIntro"] = true
        theirs["backupIgnoreTimestamp"] = 20.0
        theirs["dismissedSuggestions"] = ["pin"]
        theirs["onchainAddress"] = "bcrt1qtheirs"
        let local = try JSONSerialization.data(withJSONObject: ["cache": mine, "hwWalletNames": ["jade-1": "Mine"]])
        let stored = try JSONSerialization.data(withJSONObject: ["cache": theirs, "hwWalletNames": ["jade-1": "Theirs", "jade-2": "Other"]])

        let merged = try BackupService.mergedCacheAndNames(local: local, stored: stored)

        let mergedCache = try XCTUnwrap(merged.cache)
        XCTAssertTrue(mergedCache.hasSeenShopIntro)
        XCTAssertEqual(mergedCache.backupIgnoreTimestamp, 20)
        XCTAssertEqual(Set(mergedCache.dismissedSuggestions), ["backup", "pin"])
        XCTAssertEqual(merged.hwWalletNames, ["jade-1": "Mine", "jade-2": "Other"])
    }

    func testTheNewestRenameOfAWalletBothPhonesHoldWinsTheMerge() throws {
        let local = try JSONSerialization.data(withJSONObject: [
            "hwWalletNames": ["jade-1": "Mine"],
            "hwWalletRenames": ["jade-1": ["name": "Mine", "updatedAt": 10]],
        ])
        let stored = try JSONSerialization.data(withJSONObject: [
            "hwWalletNames": ["jade-1": "Theirs"],
            "hwWalletRenames": ["jade-1": ["name": "Theirs", "updatedAt": 20]],
        ])

        let merged = try BackupService.mergedCacheAndNames(local: local, stored: stored)

        XCTAssertEqual(merged.hwWalletRenames, ["jade-1": HwWalletRename(name: "Theirs", updatedAt: 20)])
        XCTAssertEqual(merged.hwWalletNames, ["jade-1": "Theirs"])
    }

    @MainActor
    func testAMergedCacheRaisesOnlyItsRuleFieldsAndReloadsTheDismissedSuggestions() async throws {
        snapshotAppDefaultsDomain()
        let defaults = UserDefaults.standard
        defaults.set(false, forKey: "hasSeenShopIntro")
        defaults.set(30.0, forKey: "backupIgnoreTimestamp")
        defaults.set(["backup"], forKey: "dismissedSuggestions")
        let suggestions = SuggestionsManager()
        var cache = try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(SettingsViewModel.shared.getAppCacheData())) as? [String: Any]
        )
        cache["hasSeenShopIntro"] = true
        cache["backupIgnoreTimestamp"] = 20.0
        cache["dismissedSuggestions"] = ["backup", "pin"]
        let merged = try JSONDecoder().decode(AppCacheData.self, from: JSONSerialization.data(withJSONObject: cache))
        let reloaded = expectation(description: "dismissed suggestions reloaded")
        let subscription = suggestions.$dismissedIds.dropFirst().sink {
            if $0.contains("pin") {
                reloaded.fulfill()
            }
        }

        XCTAssertTrue(SettingsViewModel.shared.mergeAppCacheData(merged))

        await fulfillment(of: [reloaded], timeout: 2)
        subscription.cancel()
        XCTAssertTrue(defaults.bool(forKey: "hasSeenShopIntro"))
        XCTAssertEqual(defaults.double(forKey: "backupIgnoreTimestamp"), 30)
        XCTAssertEqual(defaults.stringArray(forKey: "dismissedSuggestions"), ["backup", "pin"])
        XCTAssertFalse(SettingsViewModel.shared.mergeAppCacheData(merged))
    }

    func testAMetadataCopyTheRulesCantMergeCountsAsUnreadable() {
        XCTAssertThrowsError(try BackupService.mergedCacheAndNames(local: Data("{}".utf8), stored: Data("[1]".utf8))) { error in
            // The app's own types: the test bundle compiles its own copy of the file that declares them.
            XCTAssertTrue(error is Bitkit.UnreadableStoredCopy)
            guard case .Undecodable = Bitkit.VssMergeBridge.handlerError(for: error, isMerge: true) else {
                return XCTFail("Expected an undecodable copy, got \(error)")
            }
        }
    }

    func testARestoredWalletCopyIsNotMergedBackAsAnotherPhones() async throws {
        let restored = try wallet(transfer: "a", sdkState: "sdk-mine")
        let seen = WrittenCopies()
        let service = try BackupService(defaults: makeIsolatedDefaults(), backupData: { _ in restored }, putMerged: { _, copy, _, build in
            XCTAssertEqual(copy, Bitkit.MergedCopy.of(restored, version: 0))
            return try await seen.add(build())
        })

        try await service.recordRestoredCopy(restored, version: nil, category: .wallet)
        let outcome = await service.triggerBackup(category: .wallet)

        XCTAssertTrue(outcome == .completed)
        let copies = await seen.copies
        XCTAssertEqual(copies.count, 1)
    }

    func testReservedIndexesOnlyRiseAndAnUnchangedMergeKeepsTheReceiveAddress() async throws {
        let defaults = try makeIsolatedDefaults()
        let store = ReceiveAddressReservationStore(defaults: defaults)
        defaults.set("bcrt1qcached", forKey: "onchainAddress")
        defaults.set("bitcoin:bcrt1qcached", forKey: "bip21")
        let invalidated = expectation(description: "receive address invalidated")
        let subscription = ReceiveAddressReservationStore.receiveAddressInvalidatedPublisher
            .filter { $0.store == ObjectIdentifier(store) }
            .sink { cleared in
                // The request as it was cached, for its tags.
                XCTAssertEqual(cleared.address, "bcrt1qcached")
                XCTAssertEqual(cleared.bip21, "bitcoin:bcrt1qcached")
                invalidated.fulfill()
            }

        await store.mergeBackup(["nativeSegwit": 5], legacyPublicAddresses: ["bcrt1qlegacy"])
        await fulfillment(of: [invalidated], timeout: 1)
        subscription.cancel()
        XCTAssertNil(defaults.string(forKey: "bip21"))
        let raised = await store.backupSnapshot()
        let legacy = await store.legacyPublicAddressesSnapshot()
        XCTAssertEqual(raised, ["nativeSegwit": 5])
        XCTAssertEqual(legacy, ["bcrt1qlegacy"])
        XCTAssertNil(defaults.string(forKey: "onchainAddress"))

        defaults.set("bcrt1qcurrent", forKey: "onchainAddress")
        await store.mergeBackup(["nativeSegwit": 3], legacyPublicAddresses: ["bcrt1qlegacy"])
        let unchanged = await store.backupSnapshot()
        XCTAssertEqual(unchanged, ["nativeSegwit": 5])
        XCTAssertEqual(defaults.string(forKey: "onchainAddress"), "bcrt1qcurrent")
    }

    func testWatchOnlyAccountIndexesRiseByTheRestoresKeyRules() throws {
        let defaults = try makeIsolatedDefaults()
        try WatchOnlyAccountStore.raiseHighestAccountIndexes(["1": 4, "01": 6, "-1": 9, "x": 9, "2": 0], defaults: defaults)
        XCTAssertEqual(try WatchOnlyAccountStore.backupSnapshot(defaults: defaults).allocationState.highestAccountIndexByWallet, ["1": 6])

        try WatchOnlyAccountStore.raiseHighestAccountIndexes(["1": 5], defaults: defaults)
        XCTAssertEqual(try WatchOnlyAccountStore.backupSnapshot(defaults: defaults).allocationState.highestAccountIndexByWallet, ["1": 6])
    }

    func testARaisedSparkExitFundingIndexMarksItsRecoveryPending() throws {
        let defaults = try makeIsolatedDefaults()
        let merged = ["regtest/wallet0": 3, "regtest/wallet-1": 5, "bad": 7, "regtest/wallet1": -2]

        XCTAssertTrue(SparkExitFundingIndexes.raise(merged, into: defaults))
        XCTAssertEqual(SparkExitFundingIndexes.backup(defaults), ["regtest/wallet0": 3])
        XCTAssertTrue(defaults.bool(forKey: SparkExitFundingIndexes.recoveryPendingKey(network: "regtest", walletIndex: 0)))
        XCTAssertFalse(defaults.bool(forKey: SparkExitFundingIndexes.recoveryPendingKey(network: "regtest", walletIndex: 1)))
        XCTAssertFalse(SparkExitFundingIndexes.raise(merged, into: defaults))
    }

    private func wallet(transfer: String, sdkState: String?, usdtWallet: String? = nil) throws -> Data {
        try JSONEncoder().encode(WalletBackupV1(
            version: 1,
            createdAt: 1,
            transfers: [Bitkit.Transfer(id: transfer, type: .toSpending, amountSats: 1000, createdAt: 1)],
            watchOnlyAccounts: nil,
            watchOnlyAccountAllocationState: nil,
            usdtWallet: usdtWallet,
            paykitSdkBackupState: sdkState,
            paykitPaymentState: WalletBackupPaymentState(activeOnchainAttempt: nil)
        ))
    }
}

/// The bytes each merged write was handed to store, answered with the next version.
private actor WrittenCopies {
    var copies: [Data] = []

    func add(_ data: Data) -> Bitkit.MergedCopy {
        copies.append(data)
        return Bitkit.MergedCopy.of(data, version: Int64(copies.count))
    }
}

private actor WriteEvents {
    var names: [String] = []

    func record(_ name: String) {
        names.append(name)
    }
}
