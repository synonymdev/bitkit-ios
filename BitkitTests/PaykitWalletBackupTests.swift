@testable import Bitkit
import Combine
import os
import Paykit
import VssRustClientFfi
import XCTest

final class PaykitWalletBackupTests: XCTestCase {
    private let saved = OSAllocatedUnfairLock<Data?>(initialState: nil)

    private let identity = Data(repeating: 0xAB, count: 32)
    private let other = Data(repeating: 0xCD, count: 32)

    private var store: PaykitWalletBackupStore {
        PaykitWalletBackupStore(load: { [saved] in saved.withLock { $0 } }, save: { [saved] data in saved.withLock { $0 = data } })
    }

    private func wallet(_ paykitWallet: String?) throws -> Data {
        let field = paykitWallet.map { #","paykitWallet":\#($0)"# } ?? ""
        return Data(#"{"version":1,"createdAt":1,"transfers":[]\#(field)}"#.utf8)
    }

    private func paykitWallet(in backup: Data) throws -> NSDictionary? {
        try (JSONSerialization.jsonObject(with: backup) as? [String: Any])?["paykitWallet"] as? NSDictionary
    }

    func testThePartsAnotherVersionWroteAreWrittenBackUnchanged() throws {
        let backup =
            try wallet(#"{"signerIds":{"\#(identity.hex)":"00ff"},"receipts":[{"id":"r1","sats":18446744073709551615,"note":null}],"laterPart":1.5}"#)

        let payload = try JSONDecoder().decode(WalletBackupV1.self, from: backup)
        let restored = try XCTUnwrap(payload.paykitWallet)
        try store.update { $0.add(restored) }
        var rewritten = payload
        rewritten.paykitWallet = try store.current()

        XCTAssertEqual(try store.current().signerId(of: identity), Data([0x00, 0xFF]))
        XCTAssertNil(try store.current().signerId(of: other), "Another identity's is never this one's")
        XCTAssertEqual(try paykitWallet(in: JSONEncoder().encode(rewritten)), try paykitWallet(in: backup))
    }

    func testAMissingSignerIdOrObjectReadsAsNone() throws {
        let parts: [String?] = [
            nil, "null", "{}", #"{"signerIds":null}"#, #"{"signerIds":{}}"#, #"{"signerIds":{"\#(identity.hex)":null}}"#, #"{"receipts":[]}"#,
        ]
        for part in parts {
            let payload = try JSONDecoder().decode(WalletBackupV1.self, from: wallet(part))
            XCTAssertNil(payload.paykitWallet?.signerId(of: identity), part ?? "no object")
        }
    }

    func testABackupIsAskedForOnlyWhenAPartChanges() throws {
        var changes = 0
        let subscription = PaykitWalletBackupStore.walletBackupDataChangedPublisher.sink { changes += 1 }
        defer { subscription.cancel() }

        try store.update { $0.setSignerId(Data([1]), of: identity, at: Date(timeIntervalSince1970: 5)) }
        try store.update { $0.setSignerId(Data([1]), of: identity) }

        XCTAssertEqual(changes, 1)
        XCTAssertEqual(
            try store.current().parts, ["signerIds": .object([identity.hex: .object(["id": .string("01"), "at": .int(5000)])])],
            "The same signer ID keeps its time"
        )
    }

    func testAWipeDuringTheReadLeavesTheStoredRecordsOut() async throws {
        let suite = "PaykitWalletBackupTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let stored = try wallet(#"{"signerIds":{"\#(identity.hex)":"04"}}"#)
        for isWiped in [false, true] {
            let running = OSAllocatedUnfairLock<BackupService?>(initialState: nil)
            let service = BackupService(defaults: defaults, fetchBackup: { _ in
                if isWiped {
                    let service = running.withLock { $0 }
                    service?.setWiping(true)
                    service?.setWiping(false)
                }
                return stored
            })
            running.withLock { $0 = service }
            defer { running.withLock { $0 = nil } }
            saved.withLock { $0 = nil }

            do {
                try await service.addStoredPaykitRecords(to: store)
                XCTAssertFalse(isWiped, "The read belongs to the wiped wallet")
            } catch {
                XCTAssertTrue(isWiped && error is CancellationError, "\(error)")
            }

            XCTAssertEqual(try store.current().signerId(of: identity), isWiped ? nil : Data([4]))
        }
    }

    func testANewSignerIdIsLaterThanTheOneItReplacesAlsoWithAClockBehind() throws {
        let replaced = try JSONDecoder().decode(
            PaykitWalletBackup.self, from: Data(#"{"signerIds":{"\#(identity.hex)":{"id":"01","at":9000}}}"#.utf8)
        )
        var signsNow = replaced
        signsNow.setSignerId(Data([2]), of: identity, at: Date(timeIntervalSince1970: 5))

        for (own, stored) in [(replaced, signsNow), (signsNow, replaced)] {
            var merged = own
            merged.add(stored)
            XCTAssertEqual(merged, signsNow)
        }
    }

    func testAnotherPhonesPartsAndSignerIdsAreAddedAndThisPhonesStay() async throws {
        let third = Data(repeating: 0xEF, count: 32)
        try store.update {
            $0.setSignerId(Data([1]), of: identity, at: Date(timeIntervalSince1970: 2))
            $0.setSignerId(Data([3]), of: third, at: Date(timeIntervalSince1970: 2))
        }
        let own = try String(decoding: JSONEncoder().encode(store.current()), as: UTF8.self)
        let local = try wallet(own)
        let stored = try wallet(#"{"signerIds":{"\#(identity.hex)":{"id":"02","at":1000},"\#(other.hex)":"04"},"laterPart":[1]}"#)

        let merged = try vssMergeJson(category: "WALLET", local: local, stored: stored)
        let additions = try BackupMerge.walletAdditions(merged: merged, local: local, stored: stored)
        try await BackupService.applyMergedWallet(additions, paykitWallet: store)

        XCTAssertFalse(additions.isEmpty)
        XCTAssertEqual(try store.current().parts, [
            "signerIds": .object([
                identity.hex: .object(["id": .string("01"), "at": .int(2000)]), third.hex: .object(["id": .string("03"), "at": .int(2000)]),
                other.hex: .string("04"),
            ]),
            "laterPart": .array([.int(1)]),
        ])
        let again = try BackupMerge.walletAdditions(merged: merged, local: wallet(String(
            decoding: JSONEncoder().encode(store.current()), as: UTF8.self
        )), stored: stored)
        XCTAssertTrue(again.isEmpty, "Nothing is missing once both phones' signer IDs are here")
    }

    func testAnotherPhonesContactsAndReceiptsShowWithoutAnOpenPaykit() async throws {
        let suite = "PaykitWalletBackupTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let contacts = PaykitUsdtContacts(defaults: defaults, identity: { [identity] in identity })
        try contacts.set("here", forTransfer: "1")
        let stored = try wallet(
            #"{"usdtContacts":{"\#(identity.hex)":{"1":"theirs","2":"theirs"},"\#(other.hex)":{"3":"theirs"}},"receipts":["hash"]}"#
        )
        let local = try wallet("{}")

        let additions = try BackupMerge.walletAdditions(merged: stored, local: local, stored: stored)
        try await BackupService.applyMergedWallet(additions, paykitWallet: store, defaults: defaults)

        XCTAssertEqual(contacts.all(), [identity.hex: ["1": "here", "2": "theirs"], other.hex: ["3": "theirs"]])
        XCTAssertEqual(PaykitRestoredReceipts(defaults: defaults).load(), ["hash"])
    }

    /// The second phone of a wallet opens its Paykit wallet before the backup told which signer it carries on as.
    @MainActor
    func testANewlyMergedSignerIdOpensThePaykitWalletOnce() async throws {
        let startPaykitWallet = PubkyProfileManager.startPaykitWallet
        defer { PubkyProfileManager.startPaykitWallet = startPaykitWallet }
        let suite = "PaykitWalletBackupTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var signerIdsAtStart: [Data?] = []
        PubkyProfileManager.startPaykitWallet = { [store, identity] in
            signerIdsAtStart.append(try? store.current().signerId(of: identity))
        }
        func merge(_ stored: String) async throws {
            let local = try wallet(String(decoding: JSONEncoder().encode(store.current()), as: UTF8.self))
            let additions = try BackupMerge.walletAdditions(merged: local, local: local, stored: wallet(stored))
            try await BackupService.applyMergedWallet(additions, paykitWallet: store, defaults: defaults)
        }

        try await merge(#"{"receipts":["a"]}"#)
        XCTAssertEqual(signerIdsAtStart, [])

        let first = #"{"signerIds":{"\#(identity.hex)":{"id":"02","at":1000}}}"#
        try await merge(first)
        try await merge(first)

        XCTAssertEqual(signerIdsAtStart, [Data([2])])
    }

    func testAnotherPhonesRecordsAreAddedOneByOneAndOnlyWhenMissing() throws {
        let own = #"""
        {"usdtContacts":{"me":{"shared":"mine"}},"receipts":["a"],"sentRequests":{"me":{"1":{"note":"mine"}}},
        "locksReaders":{"me":{"r1":true}}}
        """#
        let stored = #"""
        {"usdtContacts":{"me":{"shared":"theirs","b":"2"},"other":{"c":"3"}},"receipts":["a","b"],
        "sentRequests":{"me":{"1":{"note":"theirs","paidAt":5},"2":{}}},"locksReaders":{"me":{"r2":true},"you":{"r1":true}}}
        """#
        let both = #"""
        {"usdtContacts":{"me":{"shared":"mine","b":"2"},"other":{"c":"3"}},"receipts":["a","b"],
        "sentRequests":{"me":{"1":{"note":"mine","paidAt":5},"2":{}}},"locksReaders":{"me":{"r1":true,"r2":true},"you":{"r1":true}}}
        """#
        func backup(_ json: String) throws -> PaykitWalletBackup {
            try JSONDecoder().decode(PaykitWalletBackup.self, from: Data(json.utf8))
        }
        func additions(_ local: String) throws -> PaykitWalletBackup {
            try BackupMerge.walletAdditions(merged: wallet(local), local: wallet(local), stored: wallet(stored)).paykitWallet
        }
        var merged = try backup(own)
        try merged.add(backup(stored))

        XCTAssertEqual(merged, try backup(both))
        XCTAssertEqual(try additions(own), try backup(stored))
        XCTAssertTrue(try additions(both).isEmpty)
    }

    func testWhatTheUserChoseOnEitherPhoneStaysChosen() throws {
        let own = """
        {"allowances":{"me":{"1":{"limits":{"perPaymentUsd":5,"monthlyUsd":50}}}},
        "subscriptions":{"me":{"a":{"dismissed":{"10":true}},"b":{"presented":true}}}}
        """
        let stored = """
        {"allowances":{"me":{"1":{"presented":true,"later":1},"2":{"presented":true}},"other":{"3":{"presented":true}}},
        "subscriptions":{"me":{"a":{"presented":true,"dismissed":{"20":true}},"b":{}}}}
        """
        let both = """
        {"allowances":{"me":{"1":{"limits":{"perPaymentUsd":5,"monthlyUsd":50},"presented":true,"later":1},"2":{"presented":true}},
        "other":{"3":{"presented":true}}},
        "subscriptions":{"me":{"a":{"presented":true,"dismissed":{"10":true,"20":true}},"b":{"presented":true}}}}
        """
        func backup(_ json: String) throws -> PaykitWalletBackup {
            try JSONDecoder().decode(PaykitWalletBackup.self, from: Data(json.utf8))
        }
        for (here, there) in [(own, stored), (stored, own), (both, own), (both, stored)] {
            var merged = try backup(here)
            try merged.add(backup(there))
            XCTAssertEqual(merged, try backup(both))
        }
    }

    func testWhatEitherPhoneTookOverFrom32StaysTakenOver() throws {
        func backup(_ json: String) throws -> PaykitWalletBackup {
            try JSONDecoder().decode(PaykitWalletBackup.self, from: Data(json.utf8))
        }
        let done = try backup(#"{"legacyImport":{"\#(identity.hex)":{"names":{"a":"Alice"},"done":true,"later":1}}}"#)
        let cutShort = try backup(#"{"legacyImport":{"\#(identity.hex)":{"names":{"a":"Al","b":""}},"\#(other.hex)":{"names":{"c":"Cleo"}}}}"#)

        for (own, stored, alice) in [(done, cutShort, "Alice"), (cutShort, done, "Al")] {
            var merged = own
            merged.add(stored)
            XCTAssertTrue(merged.isLegacyImportDone(of: identity))
            XCTAssertFalse(merged.isLegacyImportDone(of: other))
            XCTAssertEqual(merged.legacyContactNames(of: identity), ["a": alice, "b": ""])
            XCTAssertEqual(merged.legacyContactNames(of: other), ["c": "Cleo"])
            XCTAssertEqual(merged.parts["legacyImport"]?.object?[identity.hex]?.object?["later"], .int(1))
        }
    }

    func testTakenOverContactsKeepTheirNameAndABlockedOneIsNoLongerTakenOver() {
        var backup = PaykitWalletBackup()

        backup.addLegacyContacts(["a": "Alice", "b": "", "c": "Cleo"], except: [], of: identity)
        backup.addLegacyContacts(["a": "Al", "b": "Bob"], except: ["c"], of: identity)
        XCTAssertEqual(backup.legacyContactNames(of: identity), ["a": "Alice", "b": "Bob"])
        XCTAssertEqual(backup.legacyContactNames(of: other), [:])

        backup.addLegacyContacts([:], except: ["a", "b"], of: identity)
        XCTAssertTrue(backup.isEmpty, "Nothing left to say writes no part")
    }

    func testANameFrom32IsNeverLostToAnotherPhoneThatHasNone() {
        func named(_ names: [String: String]) -> PaykitWalletBackup {
            var backup = PaykitWalletBackup()
            backup.addLegacyContacts(names, except: [], of: identity)
            return backup
        }
        let own = named(["a": "", "b": "Bob", "c": ""])
        let stored = named(["a": "Alice", "b": "", "c": ""])

        for (first, second) in [(own, stored), (stored, own)] {
            var merged = first
            merged.add(second)
            XCTAssertEqual(merged.legacyContactNames(of: identity), ["a": "Alice", "b": "Bob", "c": ""])
        }
    }

    func testWhomTheUserAddedSinceIsNoContactOf32WhicheverPhoneSaysSo() throws {
        var named = PaykitWalletBackup()
        named.addLegacyContacts(["a": "Alice"], except: [], of: identity)
        var added = named
        added.setLegacyAdded(["a", "b"], of: identity)

        XCTAssertEqual(added, try JSONDecoder().decode(PaykitWalletBackup.self, from: Data(
            #"{"legacyImport":{"\#(identity.hex)":{"names":{"a":"Alice"},"added":{"a":true,"b":true}}}}"#.utf8
        )))
        for (first, second) in [(added, named), (named, added), (added, added)] {
            var merged = first
            merged.add(second)
            XCTAssertEqual(merged.legacyContactNames(of: identity), [:])
        }

        added.removeLegacyAdded(["a", "b"], of: identity)
        XCTAssertEqual(added, named)
    }

    func testTheFirstTryOfAnImportThatHasToWaitIsWhatCounts() throws {
        var waiting = PaykitWalletBackup()
        waiting.setLegacyImportWaiting(since: Date(timeIntervalSince1970: 5), of: identity)
        waiting.setLegacyImportWaiting(since: Date(timeIntervalSince1970: 7), of: identity)

        XCTAssertEqual(waiting, try JSONDecoder().decode(
            PaykitWalletBackup.self, from: Data(#"{"legacyImport":{"\#(identity.hex)":{"waitingSince":5000}}}"#.utf8)
        ))
        XCTAssertEqual(waiting.legacyImportWaitingSince(of: identity), Date(timeIntervalSince1970: 5))
        XCTAssertNil(waiting.legacyImportWaitingSince(of: other))
    }

    func testReceiptsOf32AreAddedToThoseThereAndTheFirstLookForThemIsWhatCountsUntilNoneIsLeft() {
        var backup = PaykitWalletBackup()
        backup.addLegacyReceipts([:], of: identity)
        XCTAssertEqual(backup, PaykitWalletBackup())
        backup.addLegacyReceipts(["a": "payer|r1|", "b": "payer|r2|"], of: identity)
        XCTAssertNil(backup.legacyReceiptsSince(of: identity))

        backup.endLookForLegacyReceipts(without: ["a"], at: Date(timeIntervalSince1970: 5), of: identity)
        backup.addLegacyReceipts(["c": "payer|r3|"], of: identity)
        backup.endLookForLegacyReceipts(without: [], at: Date(timeIntervalSince1970: 7), of: identity)
        XCTAssertEqual(backup.legacyReceipts(of: identity), ["b": "payer|r2|", "c": "payer|r3|"])
        XCTAssertEqual(backup.legacyReceiptsSince(of: identity), Date(timeIntervalSince1970: 5))
        XCTAssertEqual(backup.legacyReceipts(of: other), [:])

        backup.endLookForLegacyReceipts(without: ["b", "c"], at: Date(timeIntervalSince1970: 9), of: identity)
        XCTAssertEqual(backup, PaykitWalletBackup())
    }

    func testAPaymentOf32AnotherVersionWroteIsCarriedOnAndNotShown() throws {
        func payment(_ id: String, _ kind: LegacyPaykitPayment.Kind) -> LegacyPaykitPayment {
            LegacyPaykitPayment(id: id, contact: "pubkya", amount: Amount(asset: "usd", value: "1"), at: 5, kind: kind)
        }
        let rows = #"{"1":{"contact":"pubkya","value":"1","asset":"usd","at":5,"kind":"pending"},"2":{"contact":"pubkya","kind":"later"}}"#
        let stored = try JSONDecoder().decode(
            PaykitWalletBackup.self, from: Data(#"{"legacyImport":{"\#(identity.hex)":{"rows":\#(rows),"notice":true}}}"#.utf8)
        )
        XCTAssertEqual(stored.legacyPayments(of: identity), [payment("1", .pending)])

        var backup = PaykitWalletBackup()
        backup.addLegacyPayments([payment("1", .paid)], of: identity)
        backup.add(stored)

        XCTAssertEqual(backup.legacyPayments(of: identity), [payment("1", .paid)], "What is here stays")
        XCTAssertNotNil(backup.parts["legacyImport"]?.object?[identity.hex]?.object?["rows"]?.object?["2"])
        XCTAssertTrue(backup.isLegacyNoticeShown(of: identity), "Shown on one phone is shown")
    }

    private func payments(_ kinds: LegacyPaykitPayment.Kind...) -> [LegacyPaykitPayment] {
        kinds.enumerated().map { index, kind in
            LegacyPaykitPayment(id: "\(index + 1)", contact: "pubkya", amount: Amount(asset: "usd", value: "1"), at: 5, kind: kind)
        }
    }

    private func kinds(in backup: PaykitWalletBackup) -> [String: String] {
        (backup.parts["legacyImport"]?.object?[identity.hex]?.object?["rows"]?.object ?? [:]).compactMapValues { $0.object?["kind"]?.string }
    }

    func testAPaymentThatWentThroughNeverCountsAsFailed() {
        for kind in [LegacyPaykitPayment.Kind.paid, .received] {
            for (first, second) in [(kind, .failed), (.failed, kind)] {
                var (backup, other) = (PaykitWalletBackup(), PaykitWalletBackup())
                backup.addLegacyPayments(payments(first), of: identity)
                other.addLegacyPayments(payments(second), of: identity)

                var merged = backup
                merged.add(other)
                backup.addLegacyPayments(payments(second), of: identity)

                XCTAssertEqual(kinds(in: merged), ["1": kind.rawValue])
                XCTAssertEqual(kinds(in: backup), ["1": kind.rawValue])
            }
        }
    }

    func testAPaymentKnownToHaveEndedIsNeverPendingAgainWhoeverStillSaysSo() async throws {
        let pending = payments(.pending, .pending, .pending)
        let settled = payments(.paid, .received, .failed)
        var backup = PaykitWalletBackup()
        for payments in [pending, settled, pending] {
            backup.addLegacyPayments(payments, of: identity)
        }
        XCTAssertEqual(kinds(in: backup), ["1": "paid", "2": "received", "3": "failed"])
        XCTAssertEqual(backup.legacyPayments(of: identity).sorted { $0.id < $1.id }, Array(settled.prefix(2)), "A failed one isn't shown")

        // This phone read only the wallet backup's older copy. The other one read the homeserver and finished the import.
        var others = backup
        others.setLegacyImportDone(of: identity)
        try store.update { $0.addLegacyPayments(pending, of: identity) }
        let older = try store.current()
        let local = try wallet(String(decoding: JSONEncoder().encode(store.current()), as: UTF8.self))
        let stored = try wallet(String(decoding: JSONEncoder().encode(others), as: UTF8.self))
        let merged = try vssMergeJson(category: "WALLET", local: local, stored: stored)
        try await BackupService.applyMergedWallet(
            BackupMerge.walletAdditions(merged: merged, local: local, stored: stored), paykitWallet: store
        )

        XCTAssertTrue(try store.current().isLegacyImportDone(of: identity), "No later run here reads the homeserver")
        XCTAssertEqual(try kinds(in: store.current()), ["1": "paid", "2": "received", "3": "failed"])
        others.add(older)
        XCTAssertEqual(kinds(in: others), ["1": "paid", "2": "received", "3": "failed"])
    }

    func testAHandledLocksReaderIsKeptPerSellerAndAsksForABackupOnce() throws {
        var changes = 0
        let subscription = PaykitWalletBackupStore.walletBackupDataChangedPublisher.sink { changes += 1 }
        defer { subscription.cancel() }

        try store.update { $0.addLocksReader(Data([1]), of: identity) }
        try store.update { $0.addLocksReader(Data([2]), of: identity) }
        try store.update { $0.addLocksReader(Data([1]), of: identity) }

        XCTAssertEqual(try store.current().locksReaders(of: identity), [Data([1]), Data([2])])
        XCTAssertEqual(try store.current().locksReaders(of: other), [])
        XCTAssertEqual(try store.current().parts, ["locksReaders": .object([identity.hex: .object(["01": .bool(true), "02": .bool(true)])])])
        XCTAssertEqual(changes, 2)
    }

    /// Two phones, one wallet: the new phone took signing over, then the old one writes the shared backup again.
    func testTheOldPhonesBackupKeepsTheSignerIdOfThePhoneThatSignsNow() async throws {
        func phone() -> PaykitWalletBackupStore {
            let saved = OSAllocatedUnfairLock<Data?>(initialState: nil)
            return PaykitWalletBackupStore(load: { saved.withLock { $0 } }, save: { data in saved.withLock { $0 = data } })
        }
        func backup(of phone: PaykitWalletBackupStore) throws -> Data {
            try wallet(String(decoding: JSONEncoder().encode(phone.current()), as: UTF8.self))
        }
        let (old, new, restored) = (phone(), phone(), phone())
        try old.update { $0.setSignerId(Data([1]), of: identity) }
        // The new phone is restored from the old one's backup, and Paykit gives it a new signer ID.
        let first = try old.current()
        try new.update { $0.add(first) }
        try await Task.sleep(for: .milliseconds(20))
        try new.update { $0.setSignerId(Data([2]), of: identity) }

        // The old phone's next backup merges the new one's copy, as `writeWalletBackup` does.
        let (local, stored) = try (backup(of: old), backup(of: new))
        let merged = try vssMergeJson(category: "WALLET", local: local, stored: stored)
        try await BackupService.applyMergedWallet(
            BackupMerge.walletAdditions(merged: merged, local: local, stored: stored), paykitWallet: old
        )
        let uploaded = try JSONDecoder().decode(WalletBackupV1.self, from: vssMergeJson(
            category: "WALLET", local: backup(of: old), stored: stored
        ))
        try restored.update { $0.add(uploaded.paykitWallet ?? PaykitWalletBackup()) }

        XCTAssertEqual(
            try restored.current().signerId(of: identity)?.hex, "02",
            "A wallet restored from here asks to carry on as a signer that was replaced, so Paykit answers NotSigner"
        )
    }
}
