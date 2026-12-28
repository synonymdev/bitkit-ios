@testable import Bitkit
import LDKNode
import XCTest

@MainActor
final class ForceTransferPromptTests: XCTestCase {
    private var node: FakeNode!
    private var sheets: SheetViewModel!
    private var transfer: TransferViewModel!
    private var storage: Bitkit.TransferStorage!
    /// How often the balances were read again, the last step of each try.
    private var refreshes = 0

    override func setUp() async throws {
        try await super.setUp()
        try start()
    }

    override func tearDown() async throws {
        transfer.coopCloseRetryTask?.cancel()
        await transfer.coopCloseRetryTask?.value
        try await super.tearDown()
    }

    func testACancelledRetryOpensNoPromptAndChangesNoList() async throws {
        for isTrying in [true, false] {
            try start()
            let moment = isTrying ? "during a try" : "between two tries"
            transfer.onTransferToSavingsConfirm(channels: [channel("d")], withdrawsSpark: false)
            node.holdsAnswers = isTrying
            transfer.startCoopCloseRetries(channels: [channel("a"), channel("b")])
            let replaced = try XCTUnwrap(transfer.coopCloseRetryTask)
            await eventually("a try is under way or over") { isTrying ? self.node.tried.count == 2 : self.refreshes == 1 }

            // The next transfer's retry takes over.
            transfer.startCoopCloseRetries(channels: [channel("d")])
            node.answer()
            await replaced.value

            XCTAssertNil(sheets.activeSheetConfiguration, moment)
            XCTAssertEqual(ids(transfer.channelsToClose), ["d"], moment)

            let last = try XCTUnwrap(transfer.coopCloseRetryTask)
            last.cancel()
            await last.value

            XCTAssertNil(sheets.activeSheetConfiguration, moment)
            XCTAssertEqual(ids(transfer.channelsToClose), ["d"], moment)
        }
    }

    func testARetryCancelledWhileItWaitsForAnotherPromptOpensNone() async throws {
        await transfer.offerForceTransfer(channels: [channel("c")])
        let prompt = try XCTUnwrap(sheets.forceTransferSheetItem)
        transfer.giveUpInterval = 0
        transfer.startCoopCloseRetries(channels: [channel("a"), channel("b")])
        let retry = try XCTUnwrap(transfer.coopCloseRetryTask)
        await nextTurn()

        retry.cancel()
        await retry.value

        XCTAssertEqual(sheets.forceTransferSheetItem?.presentationID, prompt.presentationID)
        XCTAssertFalse(sheets.isReplacingSheet)
    }

    /// The user's own sheet stays: the prompt opens once it is gone, and only for the latest retry.
    func testAPromptWaitsForAnOpenSheetAndOpensOnlyForTheLatestRetry() async throws {
        for isReplaced in [true, false] {
            try start()
            sheets.showSheet(.pubkyAuthApproval)
            let approval = try XCTUnwrap(sheets.activeSheetConfiguration)
            transfer.giveUpInterval = 0
            transfer.startCoopCloseRetries(channels: [channel("a"), channel("b")])
            let retry = try XCTUnwrap(transfer.coopCloseRetryTask)
            await nextTurn()
            XCTAssertEqual(sheets.activeSheetConfiguration?.presentationID, approval.presentationID)
            XCTAssertFalse(sheets.isReplacingSheet)

            if isReplaced {
                transfer.giveUpInterval = 60
                transfer.startCoopCloseRetries(channels: [channel("d")])
            }
            sheets.hideSheet()
            await retry.value

            XCTAssertEqual(asked, isReplaced ? nil : ["a", "b"])
            transfer.coopCloseRetryTask?.cancel()
            await transfer.coopCloseRetryTask?.value
        }
    }

    func testAPromptThatWaitedForAnotherLeavesTheSheetThatTookItsPlace() async throws {
        await transfer.offerForceTransfer(channels: [channel("c")])
        let waiting = Task { await transfer.offerForceTransfer(channels: [channel("a")]) }
        await nextTurn()

        sheets.showSheet(.pubkyAuthApproval)
        await eventually { self.sheets.activeSheetConfiguration?.id == .pubkyAuthApproval }
        try await Task.sleep(for: .seconds(SheetViewModel.replacementDelaySeconds * 3))
        XCTAssertEqual(sheets.activeSheetConfiguration?.id, .pubkyAuthApproval)
        XCTAssertFalse(sheets.isReplacingSheet)

        sheets.hideSheet()
        await waiting.value
        XCTAssertEqual(asked, ["a"])
    }

    func testAnOpenPromptKeepsItsChannelsWhileARetryRuns() async throws {
        await transfer.offerForceTransfer(channels: [channel("c")])
        let prompt = try XCTUnwrap(sheets.forceTransferSheetItem)

        transfer.retryInterval = 0.01
        transfer.startCoopCloseRetries(channels: [channel("a"), channel("b")])
        await eventually { self.node.tried.count >= 6 }
        XCTAssertEqual(asked, ["c"], "The tries fail")

        node.refuses = false
        await transfer.coopCloseRetryTask?.value
        XCTAssertEqual(asked, ["c"], "The channels were closed")
        XCTAssertEqual(sheets.forceTransferSheetItem?.presentationID, prompt.presentationID)

        try await transfer.forceTransfer(prompt)
        XCTAssertEqual(node.forced, ["c"])
    }

    func testARetryThatGaveUpOpensItsPromptOnceTheOpenOneIsGone() async throws {
        node.open = [channel("a"), channel("b"), channel("c")]
        await transfer.offerForceTransfer(channels: [channel("c")])
        let prompt = try XCTUnwrap(sheets.forceTransferSheetItem)

        transfer.giveUpInterval = 0
        transfer.startCoopCloseRetries(channels: [channel("a"), channel("b")])
        await nextTurn()
        XCTAssertEqual(asked, ["c"])
        XCTAssertEqual(sheets.forceTransferSheetItem?.presentationID, prompt.presentationID)

        node.open = [channel("b"), channel("c")]
        sheets.hideSheet()
        await transfer.coopCloseRetryTask?.value

        XCTAssertEqual(asked, ["b"], "The other one was closed meanwhile")
        XCTAssertEqual(node.tried, [], "Its time was over")
    }

    func testAPromptForAnotherChannelWaitsUntilTheRetrysOwnIsGone() async throws {
        transfer.giveUpInterval = 0
        transfer.startCoopCloseRetries(channels: [channel("a"), channel("b")])
        await transfer.coopCloseRetryTask?.value
        let prompt = try XCTUnwrap(sheets.forceTransferSheetItem)
        XCTAssertEqual(asked, ["a", "b"])

        let next = Task { await transfer.offerForceTransfer(channels: [channel("c")]) }
        await nextTurn()
        XCTAssertEqual(sheets.forceTransferSheetItem?.presentationID, prompt.presentationID)
        try await transfer.forceTransfer(prompt)
        XCTAssertEqual(node.forced, ["a", "b"])

        await next.value
        XCTAssertEqual(asked, ["c"])
    }

    /// Its node answers late, or its button's work begins late.
    func testATransferLeavesThePromptThatCameAfterItsOwn() async throws {
        for isLateAnswer in [true, false] {
            try start()
            let order = isLateAnswer ? "a late answer" : "a late start"
            await transfer.offerForceTransfer(channels: [channel("a")])
            let prompt = try XCTUnwrap(sheets.forceTransferSheetItem)
            var tap: Task<Void, Error>?
            if isLateAnswer {
                node.holdsAnswers = true
                tap = Task { try await transfer.forceTransfer(prompt) }
                await eventually { self.node.forced == ["a"] }
            }

            sheets.hideSheet()
            await transfer.offerForceTransfer(channels: [channel("b")])
            let next = try XCTUnwrap(sheets.forceTransferSheetItem)
            if let tap {
                node.answer()
                try await tap.value
            } else {
                try await transfer.forceTransfer(prompt)
            }

            XCTAssertEqual(node.forced, ["a"], order)
            XCTAssertEqual(sheets.forceTransferSheetItem?.presentationID, next.presentationID, order)
            XCTAssertEqual(asked, ["b"], order)
        }
    }

    func testARetryLeavesAChannelToItsOpenPrompt() async throws {
        for isTapped in [true, false] {
            try start()
            let answer = isTapped ? "tapped" : "closed"
            node.open = [channel("a"), channel("c")]
            transfer.retryInterval = 0.01
            await transfer.offerForceTransfer(channels: [channel("c")])
            let prompt = try XCTUnwrap(sheets.forceTransferSheetItem)
            transfer.startCoopCloseRetries(channels: [channel("a"), channel("c")])
            await eventually { self.node.tried.count >= 3 }
            XCTAssertEqual(Set(node.tried), ["a"], answer)

            if isTapped {
                try await transfer.forceTransfer(prompt)
            } else {
                sheets.hideSheet()
            }
            let tries = node.tried.count
            await eventually { self.node.tried.count >= tries + 4 }
            XCTAssertEqual(Set(node.tried), isTapped ? ["a"] : ["a", "c"], answer)

            node.refuses = false
            await transfer.coopCloseRetryTask?.value
            XCTAssertNil(sheets.activeSheetConfiguration, answer)
            XCTAssertEqual(try storage.getActiveTransfers().compactMap(\.channelId).sorted(), ["a", "c"], answer)
        }
    }

    /// As when the progress screen comes back after the PIN: the selection is closed once, and the retry has what is left.
    func testAConfirmedTransferClosesAndRecordsAChannelOnce() async throws {
        node.refuses = false
        node.failsToClose = ["b"]
        transfer.onTransferToSavingsConfirm(channels: [channel("a"), channel("b")], withdrawsSpark: false)

        let failed = try await transfer.closeSelectedChannels()
        let failedAgain = try await transfer.closeSelectedChannels()
        await eventually { self.node.tried.count >= 3 }
        await nextTurn()

        XCTAssertEqual(ids(failed), ["b"])
        XCTAssertEqual(ids(failedAgain), ["b"])
        XCTAssertEqual(node.tried.sorted(), ["a", "b", "b"], "Both once, and the retry's first try of the one left")
        XCTAssertEqual(try storage.getActiveTransfers().compactMap(\.channelId).sorted(), ["a"])
    }

    func testAScreenThatComesBackToATransferClosesNothingUntilTheNextOne() async throws {
        node.refuses = false
        node.holdsAnswers = true
        transfer.onTransferToSavingsConfirm(channels: [channel("a"), channel("b")], withdrawsSpark: false)
        let first = Task { try await transfer.closeSelectedChannels() }
        await eventually { self.node.tried.count == 2 }
        let meanwhile = Task { try await transfer.closeSelectedChannels() }
        await nextTurn()
        node.answer()
        _ = try await first.value
        _ = try await meanwhile.value
        _ = try await transfer.closeSelectedChannels()

        XCTAssertEqual(node.tried.sorted(), ["a", "b"])
        XCTAssertEqual(try storage.getActiveTransfers().compactMap(\.channelId).sorted(), ["a", "b"])
        XCTAssertNil(transfer.coopCloseRetryTask)

        transfer.onTransferToSavingsConfirm(channels: [channel("d")], withdrawsSpark: false)
        _ = try await transfer.closeSelectedChannels()
        XCTAssertEqual(node.tried.sorted(), ["a", "b", "d"])
    }

    func testAPromptAsksOnlyAboutChannelsThatAreNotClosed() async throws {
        node.open = [channel("c")]
        await transfer.offerForceTransfer(channels: [channel("a"), channel("c")])
        XCTAssertEqual(asked, ["c"])

        node.open = []
        do {
            try await transfer.forceTransfer(XCTUnwrap(sheets.forceTransferSheetItem))
            XCTFail("Nothing was left to transfer")
        } catch {}
        XCTAssertEqual(node.forced, [])

        sheets.hideSheet()
        await transfer.offerForceTransfer(channels: [channel("c")])
        XCTAssertNil(sheets.activeSheetConfiguration)
    }

    func testAPromptTransfersNoChannelTwiceNorOneClosedMeanwhile() async throws {
        node.open = [channel("a"), channel("b"), channel("c")]
        await transfer.offerForceTransfer(channels: [channel("a"), channel("b"), channel("c")])
        let prompt = try XCTUnwrap(sheets.forceTransferSheetItem)
        node.failsToForce = ["b"]
        node.holdsAnswers = true
        let tap = Task { try await transfer.forceTransfer(prompt) }
        await eventually { self.node.forced == ["a"] }
        node.open?.removeAll { $0.channelId == "c" }
        node.answer()
        do {
            try await tap.value
            XCTFail("One of them failed")
        } catch {}
        XCTAssertEqual(node.forced, ["a", "b"])
        XCTAssertEqual(sheets.forceTransferSheetItem?.presentationID, prompt.presentationID)

        node.failsToForce = []
        try await transfer.forceTransfer(prompt)

        XCTAssertEqual(node.forced, ["a", "b", "b"])
        XCTAssertEqual(try storage.getActiveTransfers().compactMap(\.channelId).sorted(), ["a", "b"])
        XCTAssertNil(sheets.activeSheetConfiguration)
    }

    func testAPromptDoesNotChangeWhatTransferToSavingsCloses() async throws {
        node.refuses = false
        transfer.onTransferToSavingsConfirm(channels: [channel("d")], withdrawsSpark: false)
        await transfer.offerForceTransfer(channels: [channel("c")])

        let failed = try await transfer.closeSelectedChannels()

        XCTAssertEqual(ids(failed), [])
        XCTAssertEqual(node.tried, ["d"])
        XCTAssertEqual(asked, ["c"])
    }

    // MARK: - Helpers

    private func start() throws {
        let suite = "ForceTransferPromptTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let node = FakeNode()
        self.node = node
        refreshes = 0
        sheets = SheetViewModel()
        storage = Bitkit.TransferStorage(defaults: defaults)
        transfer = TransferViewModel(
            transferService: TransferService(storage: storage, lightningService: .shared),
            sheetViewModel: sheets,
            onBalanceRefresh: { [weak self] in self?.refreshes += 1 }
        )
        transfer.closeChannel = { try await node.close($0, force: $1) }
        transfer.openChannels = { node.open }
    }

    private func channel(_ id: String) -> ChannelDetails {
        var channel = ChannelDetails.mock()
        channel.channelId = id
        channel.userChannelId = id
        return channel
    }

    /// The channels the prompt on the screen asks about.
    private var asked: [String]? {
        sheets.forceTransferSheetItem.map { ids($0.channels) }
    }

    /// Lets what was started on the main actor before run until it waits.
    private func nextTurn() async {
        await Task { @MainActor in }.value
    }

    private func ids(_ channels: [ChannelDetails]) -> [String] {
        channels.map(\.channelId.description).sorted()
    }
}

/// Answers closes the way the other side of the channels does.
@MainActor
private final class FakeNode {
    /// The channels that aren't closed, nil while they aren't known.
    var open: [ChannelDetails]?
    /// Whether the other side doesn't agree to close.
    var refuses = true
    /// The channels that can't be closed by force either.
    var failsToForce: Set<String> = []
    /// The channels whose other side doesn't agree, when it agrees to the others.
    var failsToClose: Set<String> = []
    /// Whether closes wait for `answer()`.
    var holdsAnswers = false
    private(set) var tried: [String] = []
    private(set) var forced: [String] = []
    private var held: [CheckedContinuation<Void, Never>] = []

    func close(_ channel: ChannelDetails, force: Bool) async throws {
        let id = channel.userChannelId.description
        if force {
            forced.append(id)
        } else {
            tried.append(id)
        }
        if holdsAnswers {
            await withCheckedContinuation { held.append($0) }
        }
        if force ? failsToForce.contains(id) : refuses || failsToClose.contains(id) {
            throw AppError(message: "Not closed", debugMessage: nil)
        }
        open?.removeAll { $0.channelId == channel.channelId }
    }

    func answer() {
        holdsAnswers = false
        held.forEach { $0.resume() }
        held = []
    }
}
