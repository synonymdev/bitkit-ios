@testable import Bitkit
import Combine
import os
import VssRustClientFfi
import XCTest

final class PaykitWalletBackupTests: XCTestCase {
    private let saved = OSAllocatedUnfairLock<Data?>(initialState: nil)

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
        let backup = try wallet(#"{"signerId":"00ff","receipts":[{"id":"r1","sats":18446744073709551615,"note":null}],"laterPart":1.5}"#)

        let payload = try JSONDecoder().decode(WalletBackupV1.self, from: backup)
        let restored = try XCTUnwrap(payload.paykitWallet)
        try store.update { $0.add(restored) }
        var rewritten = payload
        rewritten.paykitWallet = try store.current()

        XCTAssertEqual(try store.current().signerId, Data([0x00, 0xFF]))
        XCTAssertEqual(try paykitWallet(in: JSONEncoder().encode(rewritten)), try paykitWallet(in: backup))
    }

    func testAMissingSignerIdOrObjectReadsAsNone() throws {
        for part in [nil, "null", "{}", #"{"signerId":null}"#, #"{"receipts":[]}"#] {
            let payload = try JSONDecoder().decode(WalletBackupV1.self, from: wallet(part))
            XCTAssertNil(payload.paykitWallet?.signerId, part ?? "no object")
        }
    }

    func testABackupIsAskedForOnlyWhenAPartChanges() throws {
        var changes = 0
        let subscription = PaykitWalletBackupStore.walletBackupDataChangedPublisher.sink { changes += 1 }
        defer { subscription.cancel() }

        try store.update { $0.signerId = Data([1]) }
        try store.update { $0.signerId = Data([1]) }

        XCTAssertEqual(changes, 1)
        XCTAssertEqual(try store.current().parts, ["signerId": .string("01")])
    }

    func testAnotherPhonesPartsAreAddedAndThisPhonesSignerIdStays() async throws {
        try store.update { $0.signerId = Data([1]) }
        let local = try wallet(#"{"signerId":"01"}"#)
        let stored = try wallet(#"{"signerId":"02","receipts":[{"id":"r1"}]}"#)

        let merged = try vssMergeJson(category: "WALLET", local: local, stored: stored)
        let additions = try BackupMerge.walletAdditions(merged: merged, local: local, stored: stored)
        try await BackupService.applyMergedWallet(additions, paykitWallet: store)

        XCTAssertFalse(additions.isEmpty)
        XCTAssertEqual(try store.current().parts, ["signerId": .string("01"), "receipts": .array([.object(["id": .string("r1")])])])
    }
}
