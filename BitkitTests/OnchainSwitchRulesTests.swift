@testable import Bitkit
import BitkitCore
import LDKNode
import os
import XCTest

/// Small rules of the flows that no longer wait for ldk-node.
@MainActor
final class OnchainSwitchRulesTests: XCTestCase {
    private struct Failed: Error {}

    // MARK: - Restore

    /// The wallet's open waits for the restore, so the restore must not wait for the wallet. This sees what the two files name.
    /// The one exception behind them is `OnchainActivityRestore`, which holds the event pump's turn while it merges
    /// (`OnchainWalletService.whileNoEventIsApplied`): that opens nothing and waits for no open.
    /// Three calls are allowed by name: they read and write the record of the address indexes and need no open wallet, see
    /// `OnchainRestoredIndexTests.testTheIndexesAreKeptWhileTheRestoreKeepsTheWalletClosed`.
    func testTheRestoreOfABackupNamesNoOnchainWallet() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        for name in ["Services/BackupService.swift", "Services/VssBackupClient.swift"] {
            let source = try String(contentsOf: root.appendingPathComponent("Bitkit/\(name)"), encoding: .utf8)
            for line in source.components(separatedBy: .newlines) {
                var code = line.components(separatedBy: "//")[0]
                for call in ["keepRestoredIndexes(", "receiveIndexesForBackup(", "reservedIndexesForBackup("] {
                    code = code.replacingOccurrences(of: "OnchainWalletService.shared.\(call)", with: "")
                }
                XCTAssertNil(
                    code
                        .range(of: "\\bOnchainWallet(s|Service|Starter|Wiring)\\b|\\breconcileReservedIndexesWithLdk\\b",
                               options: .regularExpression),
                    "\(name): \(line)"
                )
            }
        }
    }

    // MARK: - After the start

    func testPaymentsThatCannotBeReadDoNotSkipTheFullBackup() async {
        var steps: [String] = []
        await AppScene.finishStart(
            syncPayments: {
                steps.append("payments")
                throw Failed()
            },
            scheduleFullBackup: { steps.append("backup") }
        )
        XCTAssertEqual(steps, ["payments", "backup"])
    }

    // MARK: - Pull to refresh

    func testThePullWaitsForSavingsAndNotForTheNode() async {
        let hold = Hold()
        var steps: [String] = []
        await WalletPullRefresh.refresh(
            isNodeRunning: true, savings: { steps.append("savings") },
            node: {
                await hold.wait()
                steps.append("node")
            }
        )
        XCTAssertEqual(steps, ["savings"])
        await hold.waitUntilReached()
        hold.release()

        steps = []
        await WalletPullRefresh.refresh(isNodeRunning: false, savings: { steps.append("savings") }, node: { XCTFail("Synced a stopped node") })
        XCTAssertEqual(steps, ["savings"])
    }

    // MARK: - Paykit

    func testPaykitPublishesWithoutAnAddressOnlyWhenThereIsAnotherWayToPay() async throws {
        func build(includeOnchain: Bool = true, hasOther: Bool, _ error: Error) async throws -> [Bool] {
            var builds: [Bool] = []
            _ = try await PublicPaykitService.withoutMissingAddress(includeOnchain: includeOnchain, hasOther: hasOther) {
                builds.append($0)
                if $0 == includeOnchain, builds.count == 1 {
                    throw error
                }
                return 0
            }
            return builds
        }
        for missing in [OnchainWalletNotOpen(), OnchainWalletScanOwed(refusesSends: false)] as [Error] {
            let builds = try await build(hasOther: true, missing)
            XCTAssertEqual(builds, [true, false])
            await assertThrowsAsync { _ = try await build(hasOther: false, missing) } _: { XCTAssertNotNil(MissingReceiveAddress($0)) }
        }
        await assertThrowsAsync { _ = try await build(hasOther: true, Failed()) } _: { XCTAssertTrue($0 is Failed) }
        await assertThrowsAsync { _ = try await build(includeOnchain: false, hasOther: true, OnchainWalletNotOpen()) } _: { _ in }
    }

    // MARK: - Log export

    func testTheLogExportSaysHowManyEventsWereGivenUp() {
        XCTAssertEqual(LogService.shared.skippedEvents(OnchainEventFailures()).count, 0)
        var failures = OnchainEventFailures()
        failures.skipped = skipped(count: 3)
        let files = LogService.shared.skippedEvents(failures)
        guard files.count == 1, case let .data(data, filename) = files[0] else { return XCTFail("\(files.count)") }
        XCTAssertEqual(filename, "onchain_skipped_events.txt")
        XCTAssertEqual(String(decoding: data, as: UTF8.self), "Skipped on-chain events: 3\n")
    }

    private func skipped(count: UInt64) -> [OnchainEventFailures.Skipped] {
        (0 ..< count).map { OnchainEventFailures.Skipped(id: $0, txid: "aa", kind: "received", at: 1, error: "error") }
    }

    // MARK: - After a send

    func testTheWalletsEventsAreAppliedAfterTheJournalIsFreeWhateverTheOutcome() async throws {
        for outcome in [OnchainSendOutcome.accepted(txid: "ab"), .rejected(txid: "ab", reason: "refused"), nil] {
            let sender = PreparedAttemptNodeMock()
            sender.amount = 1000
            sender.miningFee = 200
            if let outcome {
                sender.result = switch outcome {
                case .accepted: .accepted(txid: sender.txid)
                default: .rejected(txid: sender.txid, reason: "refused")
                }
            }
            let applied = OSAllocatedUnfairLock(initialState: 0)
            let service = OnchainSendAttemptService(
                store: MemoryAttemptStore(), localFollowup: RecordingFollowup(), winningFee: { _ in nil }, isWalletComplete: { true },
                applyEvents: { applied.withLock { $0 += 1 } }
            )
            do {
                let result = try await service.send(
                    using: sender, address: "bcrt1qexample", amountSats: 1000, satsPerVbyte: 1, utxosToSpend: nil, isMaxAmount: false,
                    followupContext: .init(feeSats: 200, feeRate: 1, tags: [], contact: nil, createdAt: 1), reviewedMiningFeeSats: 200,
                    beforeBroadcastAttempt: {
                        XCTAssertEqual(applied.withLock { $0 }, 0, "The events settle the attempt that is still written")
                        if outcome == nil {
                            throw Failed()
                        }
                    }
                )
                XCTAssertNotNil(outcome)
                XCTAssertEqual(result, sender.result)
            } catch {
                if case .accepted = outcome {
                    XCTFail("\(error)")
                }
            }
            XCTAssertEqual(applied.withLock { $0 }, 1)
        }
    }

    // MARK: - An open attempt

    private let original = String(repeating: "a1", count: 32)

    private func attempt(_ status: OnchainSendAttempt.Status) -> OnchainSendAttempt {
        var attempt = OnchainSendAttempt(
            id: UUID(), walletId: OnchainSendAttemptService.walletId(index: 0), requestId: nil, orderId: nil, address: "bcrt1qrecipient",
            amountSats: 1234, isMaxAmount: false, status: status, txid: original
        )
        attempt.followupContext = OnchainSendFollowupContext(feeSats: 500, feeRate: 2, tags: [], contact: nil, createdAt: 1)
        attempt.recoveryContext = OnchainSendRecoveryContext(
            inputs: [OnchainOutpoint(txid: String(repeating: "ef", count: 32), vout: 0)], satsPerVbyte: 2, paymentIdentity: nil,
            candidateTxids: [original], candidateFeeRates: [original: 2], candidateFeeSats: [original: 500]
        )
        return attempt
    }

    /// The answer the app gives, for a wallet in each state and an attempt in each.
    func testNoAttemptChangesUntilTheAppsWalletIsComplete() async throws {
        let opened = ReadableWallet()
        for (isClosed, isComplete) in [(true, true), (false, false), (false, true)] {
            opened.isClosed = isClosed
            opened.completeOnce = isComplete
            for status in [OnchainSendAttempt.Status.pending, .unknown, .rejected] {
                for answer in [OnchainBroadcastStatus.unknown, .dropped, .unlisted, .accepted(txid: original, feeSats: 1)] {
                    let before = attempt(status)
                    let store = MemoryAttemptStore()
                    try store.save([before])
                    let service = OnchainSendAttemptService(
                        store: store, localFollowup: RecordingFollowup(), winningFee: { _ in nil },
                        isWalletComplete: { await OnchainWallets.isComplete(opened) }
                    )
                    let wallet = PreparedAttemptNodeMock()
                    wallet.status = answer
                    let settled = try await service.settle(using: wallet)
                    if case .accepted = answer, !isClosed, isComplete {
                        XCTAssertEqual(settled, original)
                    } else {
                        XCTAssertNil(settled)
                    }
                    if isClosed || !isComplete {
                        XCTAssertEqual(store.snapshot(), [before])
                    }
                }
            }
        }
    }
}
