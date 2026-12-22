@testable import Bitkit
import Combine
import os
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

        try store.update { $0.setSignerId(Data([1]), of: identity) }
        try store.update { $0.setSignerId(Data([1]), of: identity) }

        XCTAssertEqual(changes, 1)
        XCTAssertEqual(try store.current().parts, ["signerIds": .object([identity.hex: .string("01")])])
    }

    func testAnotherPhonesPartsAndSignerIdsAreAddedAndThisPhonesStay() async throws {
        let third = Data(repeating: 0xEF, count: 32)
        try store.update {
            $0.setSignerId(Data([1]), of: identity)
            $0.setSignerId(Data([3]), of: third)
        }
        let local = try wallet(#"{"signerIds":{"\#(identity.hex)":"01","\#(third.hex)":"03"}}"#)
        let stored = try wallet(#"{"signerIds":{"\#(identity.hex)":"02","\#(other.hex)":"04"},"receipts":[{"id":"r1"}]}"#)

        let merged = try vssMergeJson(category: "WALLET", local: local, stored: stored)
        let additions = try BackupMerge.walletAdditions(merged: merged, local: local, stored: stored)
        try await BackupService.applyMergedWallet(additions, paykitWallet: store)

        XCTAssertFalse(additions.isEmpty)
        XCTAssertEqual(try store.current().parts, [
            "signerIds": .object([identity.hex: .string("01"), third.hex: .string("03"), other.hex: .string("04")]),
            "receipts": .array([.object(["id": .string("r1")])]),
        ])
        let again = try BackupMerge.walletAdditions(merged: merged, local: wallet(String(
            decoding: JSONEncoder().encode(store.current()), as: UTF8.self
        )), stored: stored)
        XCTAssertTrue(again.isEmpty, "Nothing is missing once both phones' signer IDs are here")
    }
}
