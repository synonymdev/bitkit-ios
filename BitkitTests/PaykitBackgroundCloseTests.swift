@testable import Bitkit
import SwiftUI
import XCTest

@MainActor
final class PaykitBackgroundCloseTests: XCTestCase {
    /// Work in the wallet, which runs until the test ends it.
    private final class Wallet {
        private(set) var events: [String] = []
        private(set) var isWorking = false
        var isStoreLost = false
        var isEnabled = true
        /// How long it takes to send what waits. Nil when nothing does.
        var sendTime: Duration?
        /// How long the network takes to confirm a payment just made. Nil without one.
        var confirmationTime: Duration?
        private var ended: [CheckedContinuation<Void, Never>] = []

        func startWork() {
            isWorking = true
        }

        func endWork() {
            isWorking = false
            events.append("work ended")
            ended.forEach { $0.resume() }
            ended = []
        }

        var calls: PaykitBackgroundClose.Calls {
            .init(
                isEnabled: { self.isEnabled },
                workEnded: {
                    guard self.isWorking else { return }
                    await withCheckedContinuation { self.ended.append($0) }
                },
                sendWaiting: {
                    guard let time = self.sendTime, await (try? Task.sleep(for: time)) != nil else { return }
                    self.events.append("sent")
                },
                recentPaymentEnded: {
                    guard let time = self.confirmationTime else { return false }
                    self.events.append("waits")
                    guard await (try? Task.sleep(for: time)) != nil else { return false }
                    self.events.append("confirmed")
                    return true
                },
                isStoreLost: { self.isStoreLost },
                close: {
                    self.events.append("close")
                    self.isStoreLost = false
                },
                open: { self.events.append("open") }
            )
        }
    }

    private let wallet = Wallet()

    private func close(limit: Duration = .seconds(60)) -> PaykitBackgroundClose {
        PaykitBackgroundClose(calls: wallet.calls, limit: limit)
    }

    func testTheWalletClosesInTheBackgroundAndOpensOnReturn() async {
        let close = close()
        close.sceneChanged(to: .active)
        close.sceneChanged(to: .inactive)
        await close.sceneChanged(to: .background)?.value
        XCTAssertEqual(wallet.events, ["close"])

        await close.sceneChanged(to: .inactive)?.value
        close.sceneChanged(to: .active)

        XCTAssertEqual(wallet.events, ["close", "open"], "It opens before the app is in front, and once")
    }

    func testAnAppLaunchedInTheBackgroundOpensNothingUntilItIsInFront() async {
        await close().sceneChanged(to: .background)?.value

        XCTAssertEqual(wallet.events, ["close"])
    }

    func testWhatRunsEndsBeforeTheWalletCloses() async throws {
        let close = close()
        wallet.startWork()
        let closing = close.sceneChanged(to: .background)
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(wallet.events, [])

        wallet.endWork()
        await closing?.value

        XCTAssertEqual(wallet.events, ["work ended", "close"])
    }

    func testAReturnBeforeTheWorkEndedLeavesTheWalletOpen() async {
        let close = close()
        wallet.startWork()
        let closing = close.sceneChanged(to: .background)

        await close.sceneChanged(to: .active)?.value
        await closing?.value
        wallet.endWork()

        XCTAssertFalse(wallet.events.contains("close"), "A look at another app disturbs no payment")
    }

    func testTheWalletClosesOnceTheTimeIsUpWhateverRuns() async {
        let close = close(limit: .milliseconds(20))
        wallet.startWork()

        await close.sceneChanged(to: .background)?.value

        XCTAssertEqual(wallet.events, ["close"])
        XCTAssertTrue(wallet.isWorking)
        wallet.endWork()
    }

    /// A payment that ended in the background only queued its proof.
    func testWhatWaitsIsSentOnceTheWorkEndedAndBeforeTheWalletCloses() async throws {
        let close = close()
        wallet.startWork()
        wallet.sendTime = .milliseconds(10)
        let closing = close.sceneChanged(to: .background)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(wallet.events, [])

        wallet.endWork()
        await closing?.value

        XCTAssertEqual(wallet.events, ["work ended", "sent", "close"])
    }

    /// Looking up contacts who can't be reached takes long.
    func testTheWalletClosesOnceTheTimeIsUpWhateverStillWaits() async {
        wallet.sendTime = .seconds(60)

        await close(limit: .milliseconds(50)).sceneChanged(to: .background)?.value

        XCTAssertEqual(wallet.events, ["close"])
    }

    /// The network confirms it after the user left, and only then it has a proof.
    func testAPaymentJustMadeIsAwaitedAndItsProofSentBeforeTheWalletCloses() async {
        wallet.sendTime = .milliseconds(10)
        wallet.confirmationTime = .milliseconds(30)

        await close().sceneChanged(to: .background)?.value

        XCTAssertEqual(wallet.events, ["sent", "waits", "confirmed", "sent", "close"])
    }

    func testWithoutAPaymentJustMadeWhatWaitsIsSentOnce() async {
        wallet.sendTime = .milliseconds(10)

        await close().sceneChanged(to: .background)?.value

        XCTAssertEqual(wallet.events, ["sent", "close"])
    }

    func testAReturnEndsTheWaitForAPaymentJustMade() async throws {
        let close = close()
        wallet.sendTime = .milliseconds(10)
        wallet.confirmationTime = .seconds(60)
        let closing = close.sceneChanged(to: .background)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(wallet.events, ["sent", "waits"])

        await close.sceneChanged(to: .active)?.value
        await closing?.value

        XCTAssertEqual(wallet.events, ["sent", "waits", "open"], "It neither closed nor sent anything again")
    }

    func testTheWalletClosesOnceTheTimeIsUpAlthoughAPaymentIsNotConfirmed() async {
        wallet.sendTime = .milliseconds(10)
        wallet.confirmationTime = .seconds(60)

        await close(limit: .milliseconds(100)).sceneChanged(to: .background)?.value

        XCTAssertEqual(wallet.events, ["sent", "waits", "close"])
    }

    func testAWalletThatLostItsStoreMeanwhileOpensAnew() async {
        let close = close()
        wallet.startWork()
        let closing = close.sceneChanged(to: .background)
        wallet.isStoreLost = true

        await close.sceneChanged(to: .active)?.value
        await closing?.value

        XCTAssertEqual(wallet.events, ["close", "open"], "Every call of it would fail")
        wallet.endWork()
    }

    func testWhilePaykitIsOffTheBackgroundChangesNothing() async {
        let (begin, end) = (Bitkit.BackgroundTime.beginTask, Bitkit.BackgroundTime.endTask)
        var asked: [String] = []
        Bitkit.BackgroundTime.beginTask = { name, _ in
            asked.append(name)
            return .invalid
        }
        defer { (Bitkit.BackgroundTime.beginTask, Bitkit.BackgroundTime.endTask) = (begin, end) }
        wallet.isEnabled = false
        let close = close()

        await close.sceneChanged(to: .background)?.value
        await close.sceneChanged(to: .active)?.value

        XCTAssertEqual(wallet.events, [])
        XCTAssertFalse(asked.contains("paykit close"))
    }

    func testAWalletClosedBeforePaykitWasTurnedOffHearsOfTheReturn() async {
        let close = close()
        await close.sceneChanged(to: .background)?.value
        wallet.isEnabled = false

        await close.sceneChanged(to: .active)?.value

        XCTAssertEqual(wallet.events, ["close", "open"], "Whatever waits for the return goes on, and finds Paykit off")
    }

    func testASecondLeavingWaitsForTheWorkAsTheFirst() async throws {
        let close = close()
        wallet.startWork()
        close.sceneChanged(to: .background)
        close.sceneChanged(to: .active)
        let closing = close.sceneChanged(to: .background)
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertFalse(wallet.events.contains("close"))

        wallet.endWork()
        await closing?.value

        XCTAssertEqual(wallet.events, ["work ended", "close"])
    }

    func testTheCloseHasBackgroundTimeFromTheStartToItsEnd() async {
        let (begin, end) = (Bitkit.BackgroundTime.beginTask, Bitkit.BackgroundTime.endTask)
        var running: Set<Int> = []
        var count = 0
        Bitkit.BackgroundTime.beginTask = { name, _ in
            guard name == "paykit close" else { return .invalid }
            count += 1
            running.insert(count)
            return UIBackgroundTaskIdentifier(rawValue: count)
        }
        Bitkit.BackgroundTime.endTask = { running.remove($0.rawValue) }
        defer { (Bitkit.BackgroundTime.beginTask, Bitkit.BackgroundTime.endTask) = (begin, end) }

        let closing = close().sceneChanged(to: .background)
        XCTAssertEqual(running.count, 1, "iOS could suspend the app before the task runs")
        await closing?.value

        XCTAssertEqual(running, [])
        XCTAssertEqual(wallet.events, ["close"])
    }
}
