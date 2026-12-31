@testable import Bitkit
import VssRustClientFfi
import XCTest

/// The parts of the import that the app supplies: how the VSS client's answer is taken over, which
/// wallet the reader serves, and what counts as files of ldk-node. None of it reaches a server.
final class OnchainLdkIndexLiveReaderTests: XCTestCase {
    func testTheClientsStatesAreTakenOverOneToOne() throws {
        let answer = [
            LdkOnchainRevealIndex(storageSuffix: "taproot", state: .read(receiveIndex: 7, changeIndex: 3, unidentifiedIndex: nil)),
            LdkOnchainRevealIndex(storageSuffix: "legacy", state: .read(receiveIndex: nil, changeIndex: 9, unidentifiedIndex: 12)),
            LdkOnchainRevealIndex(storageSuffix: "native_segwit", state: .absent),
            LdkOnchainRevealIndex(storageSuffix: "legacy_2", state: .unreadable(reason: "length exceeds the data")),
        ]

        let entries = OnchainLdkIndexImport.entries(answer)

        var taproot = OnchainLdkRevealIndex(storageSuffix: "taproot", state: .read(receiveIndex: 7, unidentifiedIndex: nil))
        taproot.hasChangeIndex = true
        var legacy = OnchainLdkRevealIndex(storageSuffix: "legacy", state: .read(receiveIndex: nil, unidentifiedIndex: 12))
        legacy.hasChangeIndex = true
        XCTAssertEqual(entries, [
            taproot,
            legacy,
            OnchainLdkRevealIndex(storageSuffix: "native_segwit", state: .absent),
            OnchainLdkRevealIndex(storageSuffix: "legacy_2", state: .unreadable(reason: "length exceeds the data")),
        ])
        // The change index is not a receive index
        XCTAssertEqual(entries[0].revealIndex, 7)
        XCTAssertEqual(entries[1].revealIndex, 12)
        XCTAssertNil(entries[3].storedIndexes)
        let asked = ["taproot", "legacy", "native_segwit", "legacy_2"]
        XCTAssertEqual(try OnchainLdkIndexImport.bySuffix(entries, asked: asked).count, 4)
        // Nothing is filled in: a suffix the client leaves out, or adds, makes the answer one that is not understood
        XCTAssertThrowsError(try OnchainLdkIndexImport.bySuffix(OnchainLdkIndexImport.entries(Array(answer.dropLast())), asked: asked)) {
            XCTAssertEqual($0 as? OnchainLdkImportError, .unexpectedAnswer)
        }
        XCTAssertThrowsError(try OnchainLdkIndexImport.bySuffix(entries, asked: Array(asked.dropLast()))) {
            XCTAssertEqual($0 as? OnchainLdkImportError, .unexpectedAnswer)
        }
        XCTAssertThrowsError(try OnchainLdkIndexImport.bySuffix(OnchainLdkIndexImport.entries([]), asked: asked)) {
            XCTAssertEqual($0 as? OnchainLdkImportError, .unexpectedAnswer)
        }
    }

    func testTheReaderRefusesAWalletIndexItHasNoStoreFor() async {
        do {
            // Refused before the client is set up, so nothing is sent
            _ = try await OnchainLdkIndexImport.liveReader(1, ["native_segwit"], "not a mnemonic", nil)
            XCTFail("no error")
        } catch {
            XCTAssertEqual(error as? OnchainLdkImportError, .unsupportedWallet)
        }
    }

    func testATimeoutAndAChangedSeedCanPass() {
        XCTAssertFalse(OnchainLdkImportError.timedOut.isFinal)
        XCTAssertFalse(OnchainLdkImportError.seedChanged.isFinal)
        for error in [OnchainLdkImportError.emptyStore, .unexpectedAnswer, .unsupportedWallet] {
            XCTAssertTrue(error.isFinal, "\(error)")
        }
    }

    func testFilesOfLdkNodeAreAnythingInItsDirectory() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ldk-files-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }

        XCTAssertFalse(OnchainLdkIndexImport.ldkNodeLeftFiles(in: directory), "no directory")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        XCTAssertFalse(OnchainLdkIndexImport.ldkNodeLeftFiles(in: directory), "an empty directory")
        let file = directory.appendingPathComponent("external_pathfinding_scores_cache")
        try Data().write(to: file)
        XCTAssertTrue(OnchainLdkIndexImport.ldkNodeLeftFiles(in: directory))
        // What cannot be listed is not a sign that ldk-node never ran
        XCTAssertTrue(OnchainLdkIndexImport.ldkNodeLeftFiles(in: file))
    }
}
