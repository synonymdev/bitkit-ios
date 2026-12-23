@testable import Bitkit
import BitkitCore
import XCTest

@MainActor
final class PubkySwapsRecoveryTests: XCTestCase {
    private let first = "pubky" + String(repeating: "a", count: 52)
    private let second = "pubky" + String(repeating: "b", count: 52)

    private var asked: [[String]] = []
    private var restored: [String] = []
    private var known: [String] = []
    private var haveContactsLoaded = true

    func testAProviderThatDidntAnswerIsAskedAgainWhileTheSwapsFoundGoOn() async {
        let first = first, second = second
        let recovery = recovery([
            report(restored: ["swap-1"], known: ["swap-2"], incomplete: [String(second.dropFirst("pubky".count))]),
            report(restored: ["swap-3"], known: ["swap-1"]),
        ])
        var foundBeforeAskingAgain: [String] = []

        await recovery.run(candidates: { [first, second] }, haveContactsLoaded: { true }, isCurrent: { true }) { restored, known in
            if self.asked.count == 1 {
                foundBeforeAskingAgain = restored + known
            }
            self.restored += restored
            self.known += known
        }

        XCTAssertEqual(foundBeforeAskingAgain, ["swap-1", "swap-2"])
        XCTAssertEqual(asked, [[first, second], [second]], "Only the provider that didn't answer is asked again")
        XCTAssertEqual(restored, ["swap-1", "swap-3"])
        XCTAssertEqual(known, ["swap-2"], "A swap handed on already isn't again")
        XCTAssertTrue(recovery.isComplete)
    }

    func testAProviderThatStaysAwayLeavesTheRecoveryToTheNextStart() async {
        let first = first
        let away = report(incomplete: [first])
        let recovery = recovery([away, away, away, report(restored: ["swap-1"])])

        await run(recovery, candidates: [first])
        XCTAssertEqual(asked.count, PubkySwapsRecovery.scans)
        XCTAssertFalse(recovery.isComplete)

        await run(recovery, candidates: [first])
        XCTAssertEqual(restored, ["swap-1"])
        XCTAssertTrue(recovery.isComplete)
    }

    func testAProviderKnownOnlyAsAContactIsAskedOnceTheContactsHaveLoaded() async {
        let first = first, second = second
        var contacts: [String] = []
        haveContactsLoaded = false
        let recovery = recovery([report(known: ["swap-1"]), report(restored: ["swap-2"])])

        await run(recovery, candidates: [first])
        XCTAssertEqual(asked, [[first]], "It isn't asked again while the contacts load")
        XCTAssertEqual(known, ["swap-1"], "Its swap goes on meanwhile")
        XCTAssertFalse(recovery.isComplete, "A contact may still be a provider")

        contacts = [second]
        haveContactsLoaded = true
        await run(recovery, candidates: [first] + contacts)
        XCTAssertEqual(asked, [[first], [second]])
        XCTAssertEqual(restored, ["swap-2"])
        XCTAssertTrue(recovery.isComplete)
    }

    func testContactsThatLoadDuringTheLastScanAreStillAsked() async {
        let first = first, second = second
        haveContactsLoaded = false
        var asked: [[String]] = []
        let recovery = PubkySwapsRecovery(
            restore: { providers, _ in
                asked.append(providers)
                self.haveContactsLoaded = asked.count >= PubkySwapsRecovery.scans
                return asked.count > PubkySwapsRecovery.scans ? self.report() : self.report(incomplete: [first])
            },
            pause: { _ in }
        )

        await recovery.run(
            candidates: { self.haveContactsLoaded ? [first, second] : [first] }, haveContactsLoaded: { self.haveContactsLoaded },
            isCurrent: { true }, found: { _, _ in }
        )

        XCTAssertEqual(asked, [[first], [first], [first], [first, second]])
        XCTAssertTrue(recovery.isComplete)
    }

    func testMoreProvidersThanOneRestoreTakesAreAllAsked() async {
        let providers = (0 ..< PubkySwapsRecovery.maxProvidersPerRestore + 1).map { "provider-\($0)" }
        let recovery = recovery([report(), report(restored: ["swap-1"])])

        await run(recovery, candidates: providers)

        XCTAssertEqual(asked.map(\.count), [PubkySwapsRecovery.maxProvidersPerRestore, 1])
        XCTAssertEqual(restored, ["swap-1"])
        XCTAssertTrue(recovery.isComplete)
    }

    func testARestoreWaitsForSparksPayments() async {
        let first = first
        var isSparkSynced = false
        let recovery = PubkySwapsRecovery(
            restore: { _, _ in
                // The app's own: the test target compiles one of the same name.
                guard isSparkSynced else { throw Bitkit.ChannelFreeRailUnavailable() }
                return PubkySwapRestoreReport(restored: ["swap-1"], known: [], finished: [], incompleteProviders: [])
            },
            pause: { _ in isSparkSynced = true }
        )

        await run(recovery, candidates: [first])

        XCTAssertEqual(restored, ["swap-1"])
    }

    func testAWalletGoneMeanwhileGetsNothing() async {
        let first = first
        let recovery = recovery([report(restored: ["swap-1"], incomplete: [first])])

        await recovery.run(candidates: { [first] }, haveContactsLoaded: { true }, isCurrent: { self.asked.isEmpty }) { restored, _ in
            self.restored += restored
        }

        XCTAssertEqual(restored, [])
        XCTAssertEqual(asked.count, 1)
    }

    private func run(_ recovery: PubkySwapsRecovery, candidates: [String]) async {
        await recovery.run(candidates: { candidates }, haveContactsLoaded: { self.haveContactsLoaded }, isCurrent: { true }) { restored, known in
            self.restored += restored
            self.known += known
        }
    }

    private func recovery(_ reports: [PubkySwapRestoreReport]) -> PubkySwapsRecovery {
        PubkySwapsRecovery(
            restore: { providers, _ in
                self.asked.append(providers)
                return reports[min(self.asked.count, reports.count) - 1]
            },
            pause: { _ in }
        )
    }

    private func report(restored: [String] = [], known: [String] = [], incomplete: [String] = []) -> PubkySwapRestoreReport {
        PubkySwapRestoreReport(restored: restored, known: known, finished: [], incompleteProviders: incomplete)
    }
}
