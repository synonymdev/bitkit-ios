@testable import Bitkit
import BitkitCore
import Foundation
import os
import Paykit
import SwiftUI
import Vision
import XCTest

final class PaykitWalletAllowancesTests: XCTestCase {
    private actor FakeWallet: PaykitAllowancesWallet {
        var views: [AllowanceView] = []
        var resumeErrors: [Data: Error] = [:]
        private(set) var proposals: [(peer: Data, terms: AllowanceTerms, userConfirmed: Bool)] = []
        private(set) var calls: [String] = []
        private(set) var resumed: [Data] = []
        var alarm: DispatchAlarm?

        func set(alarm: DispatchAlarm?) {
            self.alarm = alarm
        }

        func set(views: [AllowanceView], resumeErrors: [Data: Error] = [:]) {
            self.views = views
            self.resumeErrors = resumeErrors
        }

        private var cancelsOnResume = false

        func cancelOnResume() {
            cancelsOnResume = true
        }

        private var cancelsOnAccept = false

        func cancelOnAccept() {
            cancelsOnAccept = true
        }

        private var failsReadsAfterAccept = false

        /// The store stops answering once an offer was accepted, as when the app ends there.
        func failReadsAfterAccept() {
            failsReadsAfterAccept = true
        }

        func restoreReads() {
            failsReadsAfterAccept = false
            failure = nil
        }

        /// The records Paykit holds and can't read for now, or never.
        private var leftOut: Set<Data> = []
        private var isLeftOutForGood = false

        func leaveOut(_ records: Set<Data>, forGood: Bool = false) {
            (leftOut, isLeftOutForGood) = (records, forGood)
        }

        private var opensAfterRead = false

        /// What is left out opens once the next read answered.
        func openAfterNextRead() {
            opensAfterRead = true
        }

        /// Whether it listed all it holds, which it hasn't after a restore until it first read all from its server.
        private var isComplete = true

        func set(isComplete: Bool) {
            self.isComplete = isComplete
        }

        private var holdsNextRead = false
        private(set) var heldReads: [CheckedContinuation<Void, Never>] = []
        private(set) var reads = 0
        private var failure: (afterReads: Int, error: WalletError)?

        private var viewsAfterRead: [AllowanceView]?

        /// What is there once the next read answered.
        func set(viewsAfterRead: [AllowanceView]) {
            self.viewsAfterRead = viewsAfterRead
        }

        /// The reads after the next `count` fail.
        func failReads(after count: Int, with error: WalletError) {
            failure = (reads + count, error)
        }

        func holdNextRead() {
            holdsNextRead = true
        }

        /// The one held first goes on.
        func releaseRead() {
            heldReads.removeFirst().resume()
        }

        /// For a test that ends before its read was held: none is held from now on.
        func stopHoldingReads() {
            holdsNextRead = false
            heldReads.forEach { $0.resume() }
            heldReads = []
        }

        func allowances() async throws -> AllowanceList {
            reads += 1
            if let failure, reads > failure.afterReads {
                throw failure.error
            }
            if failsReadsAfterAccept, calls.contains(where: { $0.hasPrefix("accept ") }) {
                throw WalletError.Closed
            }
            let answer = views.filter { !leftOut.contains($0.record) }
            let missing = UInt64(views.count - answer.count)
            views = viewsAfterRead ?? views
            viewsAfterRead = nil
            if opensAfterRead {
                (opensAfterRead, leftOut) = (false, [])
            }
            if holdsNextRead {
                holdsNextRead = false
                await withCheckedContinuation { heldReads.append($0) }
            }
            return AllowanceList(
                entries: answer, leftOut: isComplete ? missing : 0, neverOpen: isComplete && isLeftOutForGood ? missing : 0, complete: isComplete
            )
        }

        private var proposeError: Error?
        private var proposalDelay: Duration?
        private var whileProposing: (@Sendable () async -> Void)?

        /// Runs once Paykit is asked to propose an Allowance, before it answers.
        func set(whileProposing: (@Sendable () async -> Void)?) {
            self.whileProposing = whileProposing
        }

        func set(proposalDelay: Duration) {
            self.proposalDelay = proposalDelay
        }

        func failProposals(with error: Error?) {
            proposeError = error
        }

        func appId() async throws -> Data {
            Data([7])
        }

        func proposeExecutableAllowance(to: Data, terms: AllowanceTerms, userConfirmed: Bool) async throws -> SentAllowance {
            proposals.append((to, terms, userConfirmed))
            await changeHeld()
            if let proposalDelay {
                try await Task.sleep(for: proposalDelay)
            }
            await whileProposing?()
            if let proposeError {
                throw proposeError
            }
            return SentAllowance(record: Data([UInt8(proposals.count)]), allowanceId: "a", msgId: "m", delivery: .kept(batchId: Data([1])))
        }

        private var changeError: Error?

        /// Accepting to pay, declining and ending fail.
        func failChanges(with error: Error?) {
            changeError = error
        }

        nonisolated let dispatchStops = PaykitStopCounter()

        nonisolated func stopWaitingForDispatch() {
            dispatchStops.stop()
        }

        private var holdsChanges = false
        private(set) var heldChanges: [CheckedContinuation<Void, Never>] = []

        /// Accepting to pay, declining, ending and confirming wait until they are released, as while the server doesn't answer.
        func holdChanges() {
            holdsChanges = true
        }

        /// The one held first goes on, and then the records are `views`. Later ones answer at once.
        func answerHeldChange(views: [AllowanceView]) {
            holdsChanges = false
            releaseChange(views: views)
        }

        /// The one held first goes on, and then the records are `views`.
        func releaseChange(views: [AllowanceView]) {
            self.views = views
            heldChanges.removeFirst().resume()
        }

        private func changeHeld() async {
            guard holdsChanges else { return }
            await withCheckedContinuation { heldChanges.append($0) }
        }

        private var whileCatchingUp: (@Sendable () async -> Void)?

        /// What happens while the feed is read.
        func set(whileCatchingUp: @escaping @Sendable () async -> Void) {
            self.whileCatchingUp = whileCatchingUp
        }

        private var whileEnding: (@Sendable () async -> Void)?

        /// Runs once Paykit is asked to end an Allowance, before it has.
        func setWhileEnding(_ change: @escaping @Sendable () async -> Void) {
            whileEnding = change
        }

        func acceptExecutableAllowance(record: Data, userConfirmed: Bool) async throws -> String {
            calls.append("acceptExecutable \(record.hex) \(userConfirmed)")
            await changeHeld()
            if let changeError {
                throw changeError
            }
            return "m"
        }

        private var acceptError: Error?
        private var acceptErrorAfterwards: Error?

        /// What accepting an offer answers: an error before anything is accepted, or after the acceptance was stored.
        func failAccepts(with error: Error?, afterwards: Error? = nil) {
            acceptError = error
            acceptErrorAfterwards = afterwards
        }

        /// What an accepted Allowance reads as.
        private var acceptedStatus = AllowanceStatus.accepted

        func setAcceptedStatus(_ status: AllowanceStatus) {
            acceptedStatus = status
        }

        func acceptAllowance(record: Data) async throws -> String {
            calls.append("accept \(record.hex)")
            await changeHeld()
            if let acceptError {
                throw acceptError
            }
            if let index = views.firstIndex(where: { $0.record == record }) {
                views[index].status = acceptedStatus
            }
            if cancelsOnAccept {
                withUnsafeCurrentTask { $0?.cancel() }
            }
            if let acceptErrorAfterwards {
                throw acceptErrorAfterwards
            }
            return "m"
        }

        func rejectAllowance(record: Data) async throws -> String {
            calls.append("reject \(record.hex)")
            await changeHeld()
            if let changeError {
                throw changeError
            }
            return "m"
        }

        func endAllowance(record: Data) async throws -> String {
            calls.append("end \(record.hex)")
            await changeHeld()
            await whileEnding?()
            if let changeError {
                throw changeError
            }
            return "m"
        }

        private var confirmError: Error?

        func failConfirms(with error: Error?) {
            confirmError = error
        }

        private(set) var confirmedHolds: [AllowanceHold] = []

        func confirmAllowanceExecutor(hold: AllowanceHold, userConfirmed: Bool) async throws {
            confirmedHolds.append(hold)
            calls.append("confirm \(userConfirmed)")
            await changeHeld()
            if let error = confirmError {
                confirmError = nil
                throw error
            }
        }

        /// What Paykit answers when asked to resume an Allowance; `notHeld` for any other.
        private var resumes: [Data: AllowanceResume] = [:]
        private var resumeOutcome = ResumeOutcome.resumed

        func set(resumes: [Data: AllowanceResume], outcome: ResumeOutcome = .resumed) {
            self.resumes = resumes
            resumeOutcome = outcome
        }

        private var resumeReadError: Error?

        func failResumeReads(with error: Error?) {
            resumeReadError = error
        }

        private var heldResumeReads: [CheckedContinuation<Void, Never>]?

        /// What can be resumed is read once `releaseResumeReads` comes, as while the server doesn't answer.
        func holdResumeReads() {
            heldResumeReads = []
        }

        func releaseResumeReads() {
            heldResumeReads?.forEach { $0.resume() }
            heldResumeReads = nil
        }

        func allowanceResume(record: Data) async throws -> AllowanceResume {
            if heldResumeReads != nil {
                await withCheckedContinuation { heldResumeReads?.append($0) }
            }
            if let resumeReadError {
                throw resumeReadError
            }
            return resumes[record] ?? .notOffered(reason: .notHeld)
        }

        private(set) var confirmedTokens: [AllowanceResumeToken] = []

        func confirmAllowanceResume(token: AllowanceResumeToken, userConfirmed: Bool) async throws -> ResumeOutcome {
            calls.append("resume \(userConfirmed)")
            confirmedTokens.append(token)
            await changeHeld()
            return resumeOutcome
        }

        private var whileResuming: (@Sendable () -> Void)?

        func set(whileResuming change: (@Sendable () -> Void)?) {
            whileResuming = change
        }

        func resumeAllowanceExecutor(record: Data) async throws {
            resumed.append(record)
            whileResuming?()
            if cancelsOnResume {
                withUnsafeCurrentTask { $0?.cancel() }
            }
            if let error = resumeErrors[record] {
                throw error
            }
        }

        func ledgerAlarm() async throws -> DispatchAlarm? {
            alarm
        }

        private var viewsAfterCatchUp: [AllowanceView]?

        func set(viewsAfterCatchUp: [AllowanceView]) {
            self.viewsAfterCatchUp = viewsAfterCatchUp
        }

        /// What the feed reads end with, once those of `readEnds` before the last one are through.
        private var catchUpError: Error?
        /// Where the feed reads end, in turn; the last one repeats.
        private var readEnds: [PaykitFeedReadEnd] = [.complete]

        func set(readEnds: [PaykitFeedReadEnd], catchUpError: Error? = nil) {
            self.readEnds = readEnds
            self.catchUpError = catchUpError
        }

        func catchUp() async throws -> PaykitFeedReadEnd {
            let start = ContinuousClock.now
            calls.append("catchUp")
            await whileCatchingUp?()
            if let catchUpError, readEnds.count == 1 {
                throw catchUpError
            }
            views = viewsAfterCatchUp ?? views
            let end = readEnds.count > 1 ? readEnds.removeFirst() : readEnds[0]
            if [.complete, .deferred].contains(end) {
                wholeRead.withLock { $0 = start }
            }
            return end
        }

        /// When the last one that got to the end of the feed began.
        nonisolated let wholeRead = OSAllocatedUnfairLock<ContinuousClock.Instant?>(initialState: nil)

        /// Forgets what was asked for, and nothing fails any more.
        func reset() {
            calls = []
            resumed = []
            changeError = nil
        }
    }

    private var wallet: FakeWallet!
    private var stateFile: PaykitStateFile<PaykitAllowanceState>!
    private let journalStore = PaykitMemoryJournalStore()
    private let told = OSAllocatedUnfairLock(initialState: [PaykitAllowanceEvent]())
    private let isEnabled = OSAllocatedUnfairLock(initialState: true)
    /// How often a backup of the store was asked for.
    private let storeChanges = OSAllocatedUnfairLock(initialState: 0)
    private let shownReads = OSAllocatedUnfairLock(initialState: 0)
    /// Whether each call that failed is one the feed repeats after its next read.
    private let failedCalls = OSAllocatedUnfairLock(initialState: [Bool]())
    private let identity = Data(repeating: 4, count: 32)
    private let savedBackup = OSAllocatedUnfairLock<Data?>(initialState: nil)
    private let savesBackup = OSAllocatedUnfairLock(initialState: true)
    /// What the app keeps for the wallet backup, across launches.
    private var walletBackup: PaykitWalletBackupStore {
        PaykitWalletBackupStore(
            load: { [savedBackup] in savedBackup.withLock { $0 } },
            save: { [savedBackup, savesBackup] data in
                guard savesBackup.withLock({ $0 }) else { throw URLError(.cannotWriteToFile) }
                savedBackup.withLock { $0 = data }
            }
        )
    }

    private let isNodeRunning = OSAllocatedUnfairLock(initialState: true)

    override func setUp() {
        super.setUp()
        wallet = FakeWallet()
        stateFile = PaykitStateFile<PaykitAllowanceState>(
            url: FileManager.default.temporaryDirectory.appendingPathComponent("allowances-\(UUID().uuidString)/allowances.json")
        )
        told.withLock { $0 = [] }
        isEnabled.withLock { $0 = true }
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: stateFile.url.deletingLastPathComponent())
        super.tearDown()
    }

    /// The next case has a wallet of its own, for which nothing is kept yet.
    private func startAnew() {
        wallet = FakeWallet()
        try? FileManager.default.removeItem(at: stateFile.url)
        savedBackup.withLock { $0 = nil }
    }

    private func host(
        identity: Data? = nil, isJustOpened: Bool = false, dispatchWait: PaykitDispatchWait = PaykitDispatchWait()
    ) -> PaykitWalletAllowances {
        let (wallet, told, isEnabled, storeChanges, failedCalls, shownReads) = (wallet, told, isEnabled, storeChanges, failedCalls, shownReads)
        let open = identity ?? self.identity
        let firstRead: ContinuousClock.Instant? = isJustOpened ? nil : .now
        return PaykitWalletAllowances(
            wallet: { wallet }, state: stateFile, walletBackup: walletBackup, identity: { open }, automaticPayments: idlePayments(),
            isNodeRunning: { [isNodeRunning] in isNodeRunning.withLock { $0 } },
            isEnabled: { isEnabled.withLock { $0 } },
            tell: { event in told.withLock { $0.append(event) } },
            storeChanged: { storeChanges.withLock { $0 += 1 } },
            callFailed: { _, isRepeated in failedCalls.withLock { $0.append(isRepeated) } },
            showRead: { _ in shownReads.withLock { $0 += 1 } },
            wasReadWhole: { wallet, since in
                guard let read = (wallet as? FakeWallet)?.wholeRead.withLock({ $0 }) ?? firstRead else { return false }
                return since.map { $0 <= read } ?? true
            },
            dispatchWait: dispatchWait
        )
    }

    /// Automatic payments without a wallet, in a file of the test's own.
    private func idlePayments() -> PaykitAutomaticPayments {
        let url = stateFile.url.deletingLastPathComponent().appendingPathComponent("automatic.json")
        return PaykitAutomaticPayments(wallet: { nil }, file: PaykitStateFile<PaykitAutomaticPaymentState>(url: url))
    }

    /// The user's yes to the automatic payments as the screen shows them paused.
    private func resume(_ host: PaykitWalletAllowances) async throws {
        let paused = try await host.pausedPayments()
        try await host.resumeAutomaticPayments(XCTUnwrap(paused))
    }

    private func counterparty() throws -> (publicKey: String, bytes: Data) {
        let raw = try BitkitCore.pubkyPublicKeyFromSecret(secretKeyHex: String(repeating: "03", count: 32))
        let publicKey = try BitkitCore.normalizePubkyPublicKey(value: raw)
        return try (publicKey, BitkitCore.pubkyPublicKeyToBytes(value: publicKey))
    }

    private func view(
        _ record: UInt8,
        role: AllowanceRole = .allower,
        status: AllowanceStatus = .accepted,
        proposedHere: Bool = true,
        consented: Bool = false,
        confirmationNeeded: Bool = false,
        paidSats: UInt64? = 0
    ) throws -> AllowanceView {
        try AllowanceView(
            record: Data([record]), counterparty: counterparty().bytes, allowanceId: "a\(record)", role: role, proposedHere: proposedHere,
            terms: PaykitWalletAllowances.terms(perPaymentSats: 5000, monthlySats: 50000), status: status, consented: consented,
            confirmationNeeded: confirmationNeeded, paidSats: paidSats
        )
    }

    func testTermsCapEachPaymentAndEachCalendarMonthInSats() {
        let terms = PaykitWalletAllowances.terms(perPaymentSats: 5000, monthlySats: 50000)

        XCTAssertEqual(terms.asset, PaykitBitcoin.asset)
        XCTAssertEqual(terms.perPaymentAmount.flatMap { PaykitBitcoin.sats($0.maximum) }, 5000)
        XCTAssertEqual(terms.periodLimits.first?.amountLimit.flatMap(PaykitBitcoin.sats), 50000)
        guard case let .anchored(every, unit, _) = terms.periodLimits.first?.period else { return XCTFail("a calendar month") }
        XCTAssertEqual(every, 1)
        XCTAssertEqual(unit, "month")
    }

    private static let now = Date(timeIntervalSince1970: 1_798_000_000)
    private static let terms = PaykitWalletAllowances.terms(perPaymentSats: 5000, monthlySats: 50000)
    private static let limits = PaykitAllowanceLimits(perPaymentUsd: 5, monthlyUsd: 50)

    func testAnAllowanceShowsItsLimitsAndWhoseAnswerItWaitsFor() throws {
        let mine = try XCTUnwrap(PaykitAllowance(view(1, status: .proposed, proposedHere: true)))
        XCTAssertEqual(mine.status(at: Self.now), .awaitingAnswer)
        XCTAssertEqual(mine.perPaymentMaxSats, 5000)
        XCTAssertEqual(mine.monthlyLimitSats, 50000)
        XCTAssertTrue(mine.isAllower)
        XCTAssertTrue(mine.canEnd)

        let theirs = try XCTUnwrap(PaykitAllowance(view(2, role: .allowee, status: .proposed, proposedHere: false)))
        XCTAssertEqual(theirs.status(at: Self.now), .awaitingMyAnswer)
        XCTAssertFalse(theirs.canEnd)
        XCTAssertTrue(theirs.isOfferFromAllower)
        XCTAssertEqual(PaykitAllowance.status(.awaitingConflictCheck, proposedHere: true), .conflicted)
    }

    func testStatusMapsEveryLifecycleState() throws {
        func status(_ status: AllowanceStatus, proposedHere: Bool = true, from: String? = nil, until: String? = nil) throws -> PaykitAllowance
            .Status
        {
            // Only the side that is paid lists one with a start or an end.
            var allowance = try view(1, role: .allowee, status: status, proposedHere: proposedHere)
            allowance.terms?.activeFrom = from
            allowance.terms?.expiresAt = until
            return try XCTUnwrap(PaykitAllowance(allowance)).status(at: Self.now)
        }

        XCTAssertEqual(try status(.proposed), .awaitingAnswer)
        XCTAssertEqual(try status(.proposed, proposedHere: false), .awaitingMyAnswer)
        XCTAssertEqual(try status(.accepted), .active)
        XCTAssertEqual(try status(.accepted, from: "2027-12-01T00:00:00Z"), .notYetActive)
        XCTAssertEqual(try status(.accepted, until: "2026-01-01T00:00:00.000Z"), .expired)
        XCTAssertEqual(try status(.rejected), .declined)
        XCTAssertEqual(try status(.ended, until: "2026-01-01T00:00:00Z"), .ended)
        XCTAssertEqual(try status(.conflicted), .conflicted)
    }

    func testTheLimitsPickedInDollarsStayWithTheAllowance() async throws {
        try await host().propose(to: counterparty().publicKey, terms: Self.terms, limits: Self.limits)
        // The fake wallet answers the proposal with this record.
        try await wallet.set(views: [view(1, status: .proposed), view(2)])

        let allowances = try await host().allowances()
        XCTAssertEqual(allowances.map(\.limits), [Self.limits, nil], "Also after a relaunch, and only for the one the user set")
        let others = try await host(identity: Data(repeating: 5, count: 32)).allowances()
        XCTAssertEqual(others.map(\.limits), [nil, nil], "They are this identity's")
        XCTAssertEqual(try walletBackup.current().parts, ["allowances": .object([identity.hex: .object([
            "01": .object(["limits": .object(["perPaymentUsd": .int(5), "monthlyUsd": .int(50)])]),
        ])])], "The wallet backup carries them")
    }

    func testAClosingWalletWaitsForAProposalUnderWay() async throws {
        await wallet.set(proposalDelay: .milliseconds(100))
        let (host, payer) = try (host(), counterparty().publicKey)
        let proposing = Task { try await host.propose(to: payer, terms: Self.terms, limits: Self.limits) }
        try await Task.sleep(for: .milliseconds(20))

        await host.changesSettled()

        let kept = try walletBackup.current().allowanceLimits(of: identity)
        XCTAssertEqual(kept, ["01": Self.limits], "Written before a wipe clears them, and not into the next wallet's backup")
        XCTAssertEqual(try stateFile.load().openTries?.values.map(\.record), [Data([1])], "Before it goes with the store")
        _ = try await proposing.value
    }

    func testAClosingWalletWaitsForEachAnswerToAnAllowanceUnderWay() async throws {
        let allowance = try XCTUnwrap(PaykitAllowance(view(1)))
        let answers: [(name: String, give: @Sendable (PaykitWalletAllowances) async throws -> Void)] = [
            ("accept", { try await $0.accept(allowance) }),
            ("reject", { try await $0.reject(allowance) }),
            ("end", { try await $0.end(allowance) }),
            ("resume", { try await $0.resumeAutomaticPayments(PaykitPausedPayments(pause: .unavailable, offers: [(allowance.record, .unread)])) }),
        ]
        for answer in answers {
            let events = OSAllocatedUnfairLock(initialState: [String]())
            let (asked, ask) = AsyncStream<Void>.makeStream()
            let (go, goOn) = AsyncStream<Void>.makeStream()
            let host = PaykitWalletAllowances(
                wallet: { [wallet] in
                    ask.yield()
                    for await _ in go {
                        break
                    }
                    return wallet
                },
                state: stateFile, walletBackup: walletBackup, identity: { nil }, automaticPayments: idlePayments(),
                isEnabled: { true }, tell: { _ in }, storeChanged: { events.withLock { $0.append("answered") } }
            )
            let answering = Task { try? await answer.give(host) }
            for await _ in asked {
                break
            }
            let settled = Task {
                await host.changesSettled()
                events.withLock { $0.append("settled") }
            }
            try await Task.sleep(for: .milliseconds(30))
            goOn.yield()
            await settled.value
            await answering.value

            XCTAssertEqual(events.withLock { $0 }, ["answered", "settled"], answer.name)
        }
    }

    @MainActor
    func testTheAllowancesStayAsReadWhileTheWalletIsClosedForTheBackground() async throws {
        try await wallet.set(views: [view(1, confirmationNeeded: true)])
        let isOpen = OSAllocatedUnfairLock(initialState: true)
        let isAway = OSAllocatedUnfairLock(initialState: true)
        let host = PaykitWalletAllowances(
            wallet: { [wallet] in isOpen.withLock { $0 } ? wallet : nil }, state: stateFile, walletBackup: walletBackup, identity: { nil },
            automaticPayments: idlePayments(), isEnabled: { true }, tell: { _ in }, storeChanged: {},
            isAway: { isAway.withLock { $0 } }
        )
        let model = PaykitAllowancesModel(host: host)
        await model.load()
        XCTAssertNotNil(model.paused)

        isOpen.withLock { $0 = false }
        await model.load()
        XCTAssertEqual(model.entries.map(\.record), [Data([1])])
        XCTAssertNotNil(model.paused)

        isAway.withLock { $0 = false }
        await model.load()
        XCTAssertEqual(model.entries.map(\.record), [], "After a sign-out nothing shows")
        XCTAssertNil(model.paused)
    }

    @MainActor
    func testTheScreenReadsTheListOnceForItsRowsAndTheirPause() async throws {
        try await wallet.set(views: [view(1, confirmationNeeded: true)])
        let model = PaykitAllowancesModel(host: host())
        await wallet.set(isComplete: false)
        await model.load()
        XCTAssertNil(model.paused, "A list that isn't complete shows no pause")

        await wallet.set(isComplete: true)
        let reads = await wallet.reads
        await model.load()
        let readsAfter = await wallet.reads

        XCTAssertEqual(readsAfter - reads, 1)
        XCTAssertEqual(model.entries.map(\.record), [Data([1])])
        XCTAssertEqual(model.paused?.pause, .needsConfirmation)
        XCTAssertEqual(model.paused?.offers.map(\.record), [Data([1])])

        await wallet.set(isComplete: false)
        await model.load()
        XCTAssertNil(model.paused, "Nor does one that stopped being complete")
    }

    @MainActor
    func testTheAllowancesLoadUntilTheWalletHasReadWhatItHolds() async throws {
        let isOpen = OSAllocatedUnfairLock(initialState: true)
        let host = PaykitWalletAllowances(
            wallet: { [wallet] in isOpen.withLock { $0 } ? wallet : nil }, state: stateFile, walletBackup: walletBackup, identity: { nil },
            automaticPayments: idlePayments(), isEnabled: { true }, tell: { _ in }, storeChanged: {},
            isAway: { false }
        )
        let starts = PaykitWalletStarts()
        let model = PaykitAllowancesModel(host: host, walletStarts: starts)
        await model.load()
        XCTAssertTrue(model.hasLoaded)

        await wallet.set(isComplete: false)
        await model.load()
        XCTAssertFalse(model.hasLoaded, "An empty list would say that there is nothing")

        let (shown, missing) = try (view(1), offer(2))
        await wallet.set(views: [shown])
        await model.load()
        XCTAssertEqual(model.entries.map(\.record), [shown.record])
        XCTAssertNil(model.paused)

        await wallet.set(isComplete: true)
        await wallet.set(views: [shown, missing])
        await model.load()
        XCTAssertEqual(model.entries.map(\.record), [shown.record, missing.record])
        XCTAssertTrue(model.entries.contains(where: model.isGone), "One is accepted, so there is nothing to answer")
        XCTAssertTrue(model.hasLoaded)

        // As for a moment after the wallet's certificate was renewed.
        await wallet.set(isComplete: false)
        await wallet.set(views: [shown])
        await model.load()
        XCTAssertEqual(Set(model.entries.map(\.record)), [shown.record, missing.record])
        XCTAssertFalse(model.entries.contains(where: model.isGone), "Nothing says that a proposal was withdrawn or answered")

        isOpen.withLock { $0 = false }
        await model.load()
        XCTAssertTrue(model.hasLoaded)
        starts.begin()
        XCTAssertFalse(model.hasLoaded, "The wallet is still to open")
    }

    @MainActor
    func testTheAllowancesComeByThemselvesOnceAWalletThatCouldntOpenIsOpen() async throws {
        snapshotAppDefaultsDomain()
        let (isOpen, isAway) = (OSAllocatedUnfairLock(initialState: false), OSAllocatedUnfairLock(initialState: false))
        try await wallet.set(views: [view(1)])
        let model = PaykitAllowancesModel(host: PaykitWalletAllowances(
            wallet: { [wallet] in isOpen.withLock { $0 } ? wallet : nil }, state: stateFile, walletBackup: walletBackup, identity: { nil },
            automaticPayments: idlePayments(), isEnabled: { true }, tell: { _ in }, storeChanged: {},
            isAway: { isAway.withLock { $0 } }
        ))
        let starts = PaykitWalletStarts.shared
        PaykitWalletStarts.setUnreached(true)
        defer { PaykitWalletStarts.setUnreached(false) }
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = UIHostingController(rootView: SubscriptionsView(tab: .allowances, allowances: model)
            .environment(PaymentRequestsModel())
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.black)
            .environmentObject(AppViewModel())
            .environmentObject(NavigationViewModel())
            .environmentObject(SheetViewModel())
            .environmentObject(PubkyProfileManager())
            .environmentObject(ContactsManager())
            .environmentObject(CurrencyViewModel(currencyService: OfflineCurrencyService()))
            .environmentObject(SettingsViewModel.shared)
            .preferredColorScheme(.dark))
        window.makeKeyAndVisible()
        defer { close(window) }
        let (unreached, listed) = ("check your connection and try again", "monthly limit")
        try await assertReview(window, shows: [unreached], hides: [listed, "spending limits"], "closed")

        // It shows that before its own load is over, and after that only the notification has it load again.
        await eventually("the screen's own load is over") { model.hasLoaded }
        isOpen.withLock { $0 = true }
        NotificationCenter.default.post(name: PaykitWalletAllowances.changedNotification, object: nil)
        PaykitWalletStarts.setUnreached(false)
        await eventually("the screen has loaded the Allowances of the open wallet") { !model.entries.isEmpty }
        try await assertReview(window, shows: [listed], hides: [unreached], "open")

        isOpen.withLock { $0 = false }
        isAway.withLock { $0 = true }
        await model.load()
        PaykitWalletStarts.setUnreached(true)
        try await waitUntil { starts.isUnreached }
        try await assertReview(window, shows: [listed], hides: [unreached], "closed for the background")
    }

    @MainActor
    func testAProposalThatIsGoneCanOnlyBeClosed() async throws {
        snapshotAppDefaultsDomain()
        for (name, isShownBefore, views) in try [
            ("withdrawn during the review", true, [view(1, status: .ended, proposedHere: false)]),
            ("accepted in another app during the review", true, [view(1, proposedHere: false)]),
            ("gone before the review opened", false, []),
        ] {
            let (window, model) = try await reviewProposal(goneBefore: !isShownBefore)
            defer { close(window) }
            if isShownBefore {
                try await assertReview(window, shows: ["accept", "decline"], hides: ["not available"], name)
            }

            await wallet.set(views: views)
            await model.load()

            try await assertReview(window, shows: ["not available right now", "close"], hides: ["accept", "decline"], name)
        }
    }

    @MainActor
    func testAProposalThatIsBeingAnsweredIsNotCalledGone() async throws {
        snapshotAppDefaultsDomain()
        let (window, model) = try await reviewProposal()
        defer { close(window) }
        await model.load()
        // By the sheet that was open before.
        let (go, goOn) = AsyncStream<Void>.makeStream()
        let (underWay, record) = (model.underWay, Data([1]))
        let answering = Task { @MainActor in
            try await underWay.run(.accept, on: .allowance(record)) { for await _ in go {} }
        }
        await Task.yield()
        await wallet.set(views: [])
        await model.load()

        try await assertReview(window, shows: ["decline"], hides: ["not available"], "being accepted")

        goOn.finish()
        try await answering.value
        try await assertReview(window, shows: ["not available right now", "close"], hides: ["decline"], "accepted")
    }

    @MainActor
    func testAProposalStaysToBeAnsweredWhileTheAllowancesCantBeRead() async throws {
        snapshotAppDefaultsDomain()
        for error in [WalletError.Closed, .RetryLater(failure: PaykitFakeFailure(code: "busy"))] {
            let (window, model) = try await reviewProposal()
            defer { close(window) }
            await model.load()
            await wallet.failReads(after: 0, with: error)
            await model.load()

            try await assertReview(window, shows: ["accept", "decline"], hides: ["not available"], "\(error)")
        }
    }

    /// Shows the review of a proposal this wallet would pay under, which is not listed any more when `goneBefore`.
    @MainActor
    private func reviewProposal(goneBefore: Bool = false) async throws -> (UIWindow, PaykitAllowancesModel) {
        wallet = FakeWallet()
        try await wallet.set(views: [view(1, status: .proposed, proposedHere: false)])
        let proposals = try await host().allowances()
        let proposal = try XCTUnwrap(proposals.first)
        if goneBefore {
            await wallet.set(views: [])
        }
        let model = PaykitAllowancesModel(host: host(), underWay: PaykitActionsUnderWay())
        let review = AllowanceReviewView(model: model, entry: proposal) {}
            .environmentObject(AppViewModel())
            .environmentObject(ContactsManager())
            .environmentObject(SettingsViewModel.shared)
            .environmentObject(CurrencyViewModel(currencyService: OfflineCurrencyService()))
            .preferredColorScheme(.dark)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = UIHostingController(rootView: review)
        window.makeKeyAndVisible()
        window.rootViewController?.view.layoutIfNeeded()
        return (window, model)
    }

    /// Fails unless the screen shows `shown` and none of `hidden` within the time `eventually` waits.
    @MainActor
    private func assertReview(
        _ window: UIWindow, shows shown: [String], hides hidden: [String], _ name: String, line: UInt = #line
    ) async throws {
        var last = try rendered(window)
        await eventually("\(name) shows \(shown): \(last.text)", pollEvery: .milliseconds(50), line: line) {
            guard let next = try? rendered(window) else { return false }
            last = next
            return shown.allSatisfy(last.text.contains) && !hidden.contains(where: last.text.contains)
        }
        let attachment = XCTAttachment(image: last.image)
        attachment.name = "\(name): \(shown[0])"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    @MainActor
    private func rendered(_ window: UIWindow) throws -> (image: UIImage, text: String) {
        let view = try XCTUnwrap(window.rootViewController?.view)
        let image = UIGraphicsImageRenderer(bounds: view.bounds).image { _ in
            view.drawHierarchy(in: view.bounds, afterScreenUpdates: true)
        }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        try VNImageRequestHandler(cgImage: XCTUnwrap(image.cgImage)).perform([request])
        let lines = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string.lowercased() }
        return (image, lines.joined(separator: " "))
    }

    @MainActor
    private func close(_ window: UIWindow) {
        window.isHidden = true
        window.rootViewController = nil
    }

    @MainActor
    func testTheAllowancesAndTheirPauseNoticeAreShownAsOfOneRead() async throws {
        for error in [WalletError.Closed, .RetryLater(failure: PaykitFakeFailure(code: "busy"))] {
            wallet = FakeWallet()
            try await wallet.set(views: [view(1, confirmationNeeded: true)])
            let host = PaykitWalletAllowances(
                wallet: { [wallet] in wallet }, state: stateFile, walletBackup: walletBackup, identity: { nil },
                automaticPayments: idlePayments(), isEnabled: { true }, tell: { _ in }, storeChanged: {},
                isAway: { true }
            )
            let model = PaykitAllowancesModel(host: host)
            await model.load()

            // The wallet closes before the rows and the notice are read again.
            try await wallet.set(views: [view(2)])
            await wallet.failReads(after: 0, with: error)
            await model.load()

            XCTAssertEqual(model.entries.map(\.record), [Data([1])], "\(error)")
            XCTAssertNotNil(model.paused, "\(error)")
        }
    }

    func testARestoredWalletShowsThePickedDollarsAndNeitherAsksNorDoesAnythingAgain() async throws {
        let backup = Data(#"{"allowances":{"\#(identity.hex)":{"01":{"limits":{"perPaymentUsd":5,"monthlyUsd":50}},"02":{"presented":true}}}}"#.utf8)
        let restored = try JSONDecoder().decode(PaykitWalletBackup.self, from: backup)
        try walletBackup.update { $0.add(restored) }
        var paused = try view(1)
        paused.resumeNeeded = true
        try await wallet.set(views: [paused, view(2, status: .proposed, proposedHere: false)])

        await host().afterReceive(wallet)

        let allowances = try await host().allowances()
        XCTAssertEqual(allowances.map(\.limits), [Self.limits, nil])
        let proposal = try await host().proposalForPresentation()
        XCTAssertNil(proposal, "Its review opened before the restore")
        let (calls, resumed) = await (wallet.calls, wallet.resumed)
        XCTAssertEqual(calls, [])
        XCTAssertEqual(resumed, [])
    }

    @MainActor
    func testAnAllowanceWithoutAnAnswerFailsAtOnceAndTheNextTryFindsTheOneThatWasSent() async throws {
        await wallet.failProposals(with: WalletError.OutcomeUnknown(failure: PaykitFakeFailure(code: "transport_no_answer")))
        try await wallet.set(viewsAfterCatchUp: [view(1, status: .proposed)])
        let (underWay, contact) = try (PaykitActionsUnderWay(), counterparty().publicKey)
        let model = PaykitAllowancesModel(host: host(), underWay: underWay)
        var told: [PaykitActionsUnderWay.Subject] = []
        let telling = underWay.wentThrough.sink { told.append($0.subject) }
        var found: [Data] = []
        let finding = underWay.foundEarlier.sink { found.append($0.allowance.record) }
        defer {
            telling.cancel()
            finding.cancel()
        }

        do {
            try await model.propose(to: contact, terms: Self.terms, limits: Self.limits)
            XCTFail("Nothing says that it was set")
        } catch WalletError.OutcomeUnknown {}
        var calls = await wallet.calls
        XCTAssertEqual(calls, [], "Another read would wait as long for the server again")
        XCTAssertEqual(failedCalls.withLock { $0 }, [true], "The feed isn't read at once either")
        XCTAssertEqual(told, [], "The sheet stays open")
        XCTAssertNil(underWay.action(on: .contact(contact)), "The user can try again")

        try await model.propose(to: contact, terms: Self.terms, limits: Self.limits)
        calls = await wallet.calls
        XCTAssertEqual(calls, ["catchUp"], "It looks for the first one before it sends another")
        XCTAssertEqual(shownReads.withLock { $0 }, 1, "What the read brought for the requests shows, and stops the payments it ended")
        let proposals = await wallet.proposals.count
        XCTAssertEqual(proposals, 1, "Two would pay up to twice the limits")
        XCTAssertEqual(told, [], "The sheet doesn't only close")
        XCTAssertEqual(found, [Data([1])], "It shows that one")
        XCTAssertNil(underWay.action(on: .contact(contact)))
        try await waitUntil { model.entries.map(\.record) == [Data([1])] && model.entries.map(\.limits) == [Self.limits] }
    }

    /// The first one came with a regular read. The list has it by the next try, but nothing says that the user looked at it.
    @MainActor
    func testATryAfterOneThatMayHaveBeenSentShowsThatOneAlsoWhenItIsListedAndTheLimitsDiffer() async throws {
        let contact = try counterparty().publicKey
        let (lower, lowerLimits) = (
            PaykitWalletAllowances.terms(perPaymentSats: 1000, monthlySats: 10000), PaykitAllowanceLimits(perPaymentUsd: 1, monthlyUsd: 10)
        )
        for error in [
            WalletError.OutcomeUnknown(failure: PaykitFakeFailure(code: "transport_no_answer")), .Storage(failure: .Unavailable),
        ] {
            startAnew()
            let (seen, first) = try (view(5), view(1, status: .proposed))
            await wallet.set(views: [seen])
            await wallet.failProposals(with: error)
            let (host, underWay) = (host(), PaykitActionsUnderWay())
            var (closed, found) = (0, [Data]())
            let telling = underWay.wentThrough.sink { _ in closed += 1 }
            let finding = underWay.foundEarlier.sink { found.append($0.allowance.record) }
            defer {
                telling.cancel()
                finding.cancel()
            }
            do {
                try await PaykitAllowancesModel(host: host, underWay: underWay)
                    .propose(to: contact, terms: Self.terms, limits: Self.limits, besides: [seen.record])
                XCTFail("Nothing says that it was set")
            } catch is WalletError {}

            await wallet.failProposals(with: nil)
            await wallet.set(views: [seen, first])
            func tryAgain() async throws {
                try await PaykitAllowancesModel(host: host, underWay: underWay)
                    .propose(to: contact, terms: lower, limits: lowerLimits, besides: [seen.record, first.record])
            }
            // The second time as after a sheet that was closed before it could show the first one.
            for _ in 0 ..< 2 {
                try await tryAgain()
                let proposals = await wallet.proposals.count
                XCTAssertEqual(proposals, 1, "Two would pay up to twice the limits: \(error)")
            }
            XCTAssertEqual(closed, 0, "The limits just picked aren't set: \(error)")
            XCTAssertEqual(found, [first.record, first.record], "\(error)")

            host.shows(first.record, for: contact)
            try await tryAgain()
            let proposals = await wallet.proposals.count
            XCTAssertEqual(proposals, 2, "The user saw the first one and wants another: \(error)")
            XCTAssertEqual(closed, 1, "\(error)")
            let kept = try walletBackup.current().allowanceLimits(of: identity)
            XCTAssertEqual(kept[first.record.hex], Self.limits, "Each has its own: \(error)")
            XCTAssertNil(kept[seen.record.hex], "It was there before: \(error)")
        }
    }

    func testAnAllowanceFoundAgainWithOtherLimitsThanThosePickedShowsItsOwn() async throws {
        let contact = try counterparty().publicKey
        var other = try view(1, status: .proposed)
        other.terms = PaykitWalletAllowances.terms(perPaymentSats: 1000, monthlySats: 10000)
        await wallet.failProposals(with: WalletError.Storage(failure: .Unavailable))
        await wallet.set(viewsAfterCatchUp: [other])
        let host = host()

        do {
            try await host.propose(to: contact, terms: Self.terms, limits: Self.limits)
            XCTFail("Nothing says that this one was set")
        } catch WalletError.Storage {}
        do {
            try await host.propose(to: contact, terms: Self.terms, limits: Self.limits)
            XCTFail("There is one already")
        } catch let PaykitAllowanceError.alreadySet(allowance) {
            XCTAssertNil(allowance.limits)
        }
        let limits = try await host.allowances().map(\.limits)
        XCTAssertEqual(limits, [nil])
    }

    private let noAnswer = WalletError.OutcomeUnknown(failure: PaykitFakeFailure(code: "transport_no_answer"))

    /// The one the contact has already, which a new one with the terms `sats` isn't set beside.
    private func earlier(than sats: (perPayment: UInt64, monthly: UInt64), besides seen: [Data] = []) async throws -> PaykitAllowance? {
        do {
            // As after a new start of the app.
            try await host().propose(
                to: counterparty().publicKey, terms: PaykitWalletAllowances.terms(perPaymentSats: sats.perPayment, monthlySats: sats.monthly),
                limits: PaykitAllowanceLimits(perPaymentUsd: 1, monthlyUsd: 10), besides: seen
            )
            return nil
        } catch let PaykitAllowanceError.alreadySet(allowance) {
            return allowance
        }
    }

    /// The user gets to see `allowance` instead of a new one.
    private func show(_ allowance: AllowanceView) throws {
        try host().shows(allowance.record, for: counterparty().publicKey)
    }

    func testATryIsLookedForAlsoAfterTheAppEndedUntilTheUserIsShownWhatCameOfIt() async throws {
        enum End { case withoutAnAnswer, beforeItShowed, duringTheCall }
        let contact = try counterparty().publicKey
        let first = try view(1, status: .proposed)
        for end in [End.withoutAnAnswer, .beforeItShowed, .duringTheCall] {
            wallet = FakeWallet()
            // As an earlier version wrote it.
            try FileManager.default.createDirectory(at: stateFile.url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(#"{"unannouncedOffers":[]}"#.utf8).write(to: stateFile.url)
            switch end {
            case .withoutAnAnswer: await wallet.failProposals(with: noAnswer)
            case .beforeItShowed: break
            case .duringTheCall: await wallet.set(proposalDelay: .seconds(3600))
            }
            let ended = host()
            let saving = Task { try await ended.propose(to: contact, terms: Self.terms, limits: Self.limits) }
            defer { saving.cancel() }
            try await waitUntil { await wallet.proposals.count == 1 }
            if end != .duringTheCall {
                _ = await saving.result
            }
            // Also before its dollar limits were kept.
            savedBackup.withLock { $0 = nil }
            await wallet.set(proposalDelay: .zero)
            await wallet.failProposals(with: nil)
            await wallet.set(views: [first])

            for _ in 0 ..< 2 {
                let found = try await earlier(than: (1000, 10000), besides: [first.record])
                XCTAssertEqual(found?.record, first.record, "\(end)")
                XCTAssertEqual(found?.limits, Self.limits, "\(end)")
            }
            try show(first)
            let found = try await earlier(than: (1000, 10000), besides: [first.record])
            XCTAssertNil(found, "The user saw the first one and wants another: \(end)")
        }
    }

    /// Paykit can have kept the Allowance before the wallet closed, and nobody is told.
    @MainActor
    func testATryTheClosingWalletCutOffIsLookedForByTheNextOne() async throws {
        let contact = try counterparty().publicKey
        let first = try view(1, status: .proposed)
        let closes: [(name: String, error: Error, isSignOut: Bool)] = [
            ("in the background", WalletError.Closed, false), ("sign-out", WalletError.Closed, true), ("cancelled", CancellationError(), false),
        ]
        for (name, error, isSignOut) in closes {
            startAnew()
            let (host, underWay) = (host(), PaykitActionsUnderWay())
            let model = PaykitAllowancesModel(host: host, underWay: underWay)
            var found: [PaykitAllowance] = []
            let finding = underWay.foundEarlier.sink { found.append($0.allowance) }
            defer { finding.cancel() }
            let reads = OSAllocatedUnfairLock(initialState: 0)
            let open = try XCTUnwrap(wallet)
            await wallet.set(whileProposing: {
                let count = await open.reads
                reads.withLock { $0 = count }
                if isSignOut {
                    await underWay.reset()
                    host.reset()
                }
            })
            await wallet.failProposals(with: error)
            do {
                try await model.propose(to: contact, terms: Self.terms, limits: Self.limits)
                XCTFail("Nothing says that it was set: \(name)")
            } catch {}
            let (readsAfterwards, calls) = await (wallet.reads, wallet.calls)
            XCTAssertEqual(readsAfterwards, reads.withLock { $0 }, "The closed wallet answers nothing any more: \(name)")
            XCTAssertEqual(calls, [], name)

            await wallet.set(whileProposing: nil)
            await wallet.failProposals(with: nil)
            await wallet.set(viewsAfterCatchUp: [first])
            try await model.propose(to: contact, terms: Self.terms, limits: Self.limits, besides: [first.record])
            let proposals = await wallet.proposals.count
            XCTAssertEqual(proposals, 1, "Two would pay up to twice the limits: \(name)")
            XCTAssertEqual(found.map(\.record), [first.record], name)
            XCTAssertEqual(found.map(\.limits), [Self.limits], name)
        }
    }

    func testATrysOwnAllowanceIsLookedForAlsoWhereTheContactSetOneMeanwhile() async throws {
        let contact = try counterparty().publicKey
        let (theirs, own) = try (view(2, proposedHere: false), view(1, status: .proposed))
        await wallet.failProposals(with: noAnswer)
        _ = try? await host().propose(to: contact, terms: Self.terms, limits: Self.limits)
        await wallet.failProposals(with: nil)

        await wallet.set(views: [theirs])
        var found = try await earlier(than: (1000, 10000))
        XCTAssertEqual(found?.record, theirs.record)
        XCTAssertNil(found?.limits, "The contact picked them")

        await wallet.set(views: [theirs, own])
        found = try await earlier(than: (1000, 10000))
        XCTAssertEqual(found?.record, own.record, "First the one of the try")
        XCTAssertEqual(found?.limits, Self.limits)

        // The user is shown the contact's one first where the other one comes later.
        try show(theirs)
        found = try await earlier(than: (1000, 10000), besides: [theirs.record, own.record])
        XCTAssertEqual(found?.record, own.record, "They didn't see it yet")
        try show(own)
        found = try await earlier(than: (1000, 10000), besides: [theirs.record, own.record])
        XCTAssertNil(found)
    }

    /// The word that the first one was shown comes, or comes again, once the user set another one with the same limits. Before that word
    /// none goes out beside an open one.
    func testWordThatAnAllowanceWasShownEndsNoNewerTry() async throws {
        let contact = try counterparty().publicKey
        for (isAnswered, status) in [(true, .proposed), (false, .proposed), (true, .ended), (false, .ended)] as [(Bool, AllowanceStatus)] {
            let name = "answered: \(isAnswered), the first one: \(status)"
            startAnew()
            let (first, second) = try (view(1, status: status), view(2, status: .proposed))
            try await host().propose(to: contact, terms: Self.terms, limits: Self.limits)
            await wallet.set(views: [first])
            if status == .proposed {
                try show(first)
            }
            await wallet.failProposals(with: isAnswered ? nil : noAnswer)
            _ = try? await host().propose(to: contact, terms: Self.terms, limits: Self.limits, besides: [first.record])
            let proposals = await wallet.proposals.count
            XCTAssertEqual(proposals, 2, name)

            try show(first)

            await wallet.failProposals(with: nil)
            await wallet.set(views: [first, second])
            let found = try await earlier(than: (1000, 10000), besides: [first.record, second.record])
            XCTAssertEqual(found?.record, second.record, name)
        }
    }

    /// The file can stay for the next identity, as beside a store that has its app too.
    func testATryIsOnlyThatOfTheIdentityThatMadeIt() async throws {
        let contact = try counterparty().publicKey
        let first = try view(1, status: .proposed)
        await wallet.failProposals(with: noAnswer)
        _ = try? await host().propose(to: contact, terms: Self.terms, limits: Self.limits)
        await wallet.failProposals(with: nil)
        await wallet.set(views: [first])

        let next = host(identity: Data(repeating: 5, count: 32))
        next.shows(first.record, for: contact)
        try await next.propose(to: contact, terms: Self.terms, limits: Self.limits, besides: [first.record])
        next.shows(Data([2]), for: contact)

        let found = try await earlier(than: (1000, 10000), besides: [first.record])
        XCTAssertEqual(found?.record, first.record)
        XCTAssertEqual(found?.limits, Self.limits)
    }

    /// The list read last is that of the earlier identity until the next one's is read.
    func testATryNotesAnotherAllowanceTheUserSawOnceAndOnlyFromItsOwnIdentitysList() async throws {
        let contact = try counterparty()
        await wallet.failProposals(with: noAnswer)
        _ = try? await host().propose(to: contact.publicKey, terms: Self.terms, limits: Self.limits)
        try await wallet.set(views: [view(2, proposedHere: false)])
        let signedIn = OSAllocatedUnfairLock<Data?>(initialState: identity)
        let host = PaykitWalletAllowances(
            wallet: { [wallet] in wallet }, state: stateFile, walletBackup: walletBackup, identity: { signedIn.withLock { $0 } },
            automaticPayments: idlePayments(), isEnabled: { true }, tell: { _ in }, storeChanged: {}
        )
        func seen() throws -> [Data]? {
            try stateFile.load().openTry(of: identity, for: contact.bytes)?.seen
        }

        signedIn.withLock { $0 = Data(repeating: 5, count: 32) }
        _ = try await host.allowances()
        signedIn.withLock { $0 = identity }
        host.shows(Data([2]), for: contact.publicKey)
        XCTAssertEqual(try seen(), [], "Of another identity's list")

        _ = try await host.allowances()
        for _ in 0 ..< 2 {
            host.shows(Data([2]), for: contact.publicKey)
            XCTAssertEqual(try seen(), [Data([2])])
        }
    }

    func testTheDollarsPickedAreKeptUntilTheWalletBackupHasThem() async throws {
        let contact = try counterparty().publicKey
        let first = try view(1, status: .proposed)
        savesBackup.withLock { $0 = false }
        try await host().propose(to: contact, terms: Self.terms, limits: Self.limits)
        await wallet.set(views: [first])

        try show(first)
        savesBackup.withLock { $0 = true }
        XCTAssertEqual(try walletBackup.current().allowanceLimits(of: identity), [:])

        let found = try await earlier(than: (1000, 10000), besides: [first.record])
        XCTAssertEqual(found?.limits, Self.limits)
        XCTAssertEqual(try walletBackup.current().allowanceLimits(of: identity)["01"], Self.limits)
        try show(first)
        let another = try await earlier(than: (1000, 10000), besides: [first.record])
        XCTAssertNil(another, "The user saw it")
    }

    /// As with a full storage from the call on.
    func testATryThatCouldKeepNeitherItsAllowanceNorItsDollarsIsLookedForThoughThatWasShown() async throws {
        let contact = try counterparty().publicKey
        let folder = stateFile.url.deletingLastPathComponent().path
        let first = try view(1, status: .proposed)
        for isListed in [false, true] {
            startAnew()
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
            await wallet.set(whileProposing: { [savesBackup] in
                savesBackup.withLock { $0 = false }
                try? FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder)
            })
            let host = host()
            try await host.propose(to: contact, terms: Self.terms, limits: Self.limits)
            savesBackup.withLock { $0 = true }
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder)
            await wallet.set(whileProposing: nil)
            await wallet.set(views: [first])
            if isListed {
                _ = try await host.allowances()
            }

            host.shows(first.record, for: contact)

            let found = try await earlier(than: (1000, 10000), besides: [first.record])
            XCTAssertEqual(found?.record, first.record, "listed: \(isListed)")
            XCTAssertEqual(found?.limits, Self.limits, "listed: \(isListed)")
            try show(first)
            let another = try await earlier(than: (1000, 10000), besides: [first.record])
            XCTAssertNil(another, "listed: \(isListed): the user saw it")
        }
    }

    func testNoAllowanceIsSentThatTheNextTryWouldntLookFor() async throws {
        let contact = try counterparty().publicKey
        let folder = stateFile.url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let stops: [(name: String, stop: () throws -> Void, end: () throws -> Void)] = [
            (
                "can't be read", { [stateFile] in try Data("unreadable".utf8).write(to: stateFile.url) },
                { [stateFile] in try stateFile.save(PaykitAllowanceState()) }
            ),
            (
                "can't be written", { try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path) },
                { try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path) }
            ),
        ]
        for (name, stop, end) in stops {
            try stop()
            do {
                try await host().propose(to: contact, terms: Self.terms, limits: Self.limits)
                XCTFail(name)
            } catch {
                XCTAssertFalse(error is WalletError, "\(name): \(error)")
            }
            try end()
            let proposals = await wallet.proposals.count
            XCTAssertEqual(proposals, 0, name)
        }

        try await host().propose(to: contact, terms: Self.terms, limits: Self.limits)
        let proposals = await wallet.proposals.count
        XCTAssertEqual(proposals, 1)
    }

    func testATryThatWasntSentLeavesOnlyAnEarlierOneThatMayHaveBeen() async throws {
        let contact = try counterparty().publicKey
        let first = try view(1, status: .proposed)
        let notSent = WalletError.NotSent(failure: PaykitFakeFailure(code: "offline"))
        for isAfterOneThatMayHaveBeen in [false, true] {
            startAnew()
            if isAfterOneThatMayHaveBeen {
                await wallet.failProposals(with: noAnswer)
                _ = try? await host().propose(to: contact, terms: Self.terms, limits: Self.limits)
            }
            await wallet.failProposals(with: notSent)
            do {
                _ = try await earlier(than: (1000, 10000))
                XCTFail("It wasn't sent")
            } catch WalletError.NotSent {}
            await wallet.failProposals(with: nil)
            await wallet.set(views: [first])

            let found = try await earlier(than: (1000, 10000), besides: [first.record])
            XCTAssertEqual(found?.record, isAfterOneThatMayHaveBeen ? first.record : nil)
            XCTAssertEqual(found?.limits, isAfterOneThatMayHaveBeen ? Self.limits : nil)
        }
    }

    func testTheDollarsPickedAreKeptOnlyForTheAllowanceOfThatTry() async throws {
        let contact = try counterparty().publicKey
        let own = PaykitAllowanceLimits(perPaymentUsd: 2, monthlyUsd: 20)
        enum Found { case setElsewhere, ofTheContact, withItsOwn, ofTheTry }
        let cases: [(Found, PaykitAllowanceLimits?)] = [
            (.setElsewhere, nil), (.ofTheContact, nil), (.withItsOwn, own), (.ofTheTry, Self.limits),
        ]
        for (found, limits) in cases {
            startAnew()
            if found != .setElsewhere {
                await wallet.failProposals(with: noAnswer)
                _ = try? await host().propose(to: contact, terms: Self.terms, limits: Self.limits)
                await wallet.failProposals(with: nil)
            }
            if found == .withItsOwn {
                try walletBackup.update { $0.setAllowanceLimits(own, record: Data([1]).hex, of: identity) }
            }
            try await wallet.set(views: [view(1, proposedHere: found != .ofTheContact)])

            for _ in 0 ..< 2 {
                let listed = try await earlier(than: (5000, 50000))
                XCTAssertEqual(listed?.record, Data([1]), "\(found)")
                XCTAssertEqual(listed?.limits, limits, "\(found)")
            }
            XCTAssertEqual(try walletBackup.current().allowanceLimits(of: identity)["01"], limits, "\(found)")
        }
    }

    func testATryAfterOneThatMayHaveBeenSentFindsThatOneHoweverTheKeyOfTheContactIsWritten() async throws {
        let contact = try counterparty().publicKey
        let withoutPrefix = String(contact.dropFirst("pubky".count))
        let first = try view(1, status: .proposed)
        await wallet.failProposals(with: noAnswer)
        let host = host()
        func propose(to key: String, besides seen: [Data]) async throws {
            try await host.propose(to: key, terms: Self.terms, limits: Self.limits, besides: seen)
        }
        do {
            try await propose(to: contact, besides: [])
            XCTFail("Nothing says that it was set")
        } catch WalletError.OutcomeUnknown {}

        await wallet.set(views: [first])
        do {
            try await propose(to: withoutPrefix, besides: [first.record])
            XCTFail("Two would pay up to twice the limits")
        } catch let PaykitAllowanceError.alreadySet(allowance) {
            XCTAssertEqual(allowance.record, first.record)
            XCTAssertEqual(allowance.limits, Self.limits)
        }

        await wallet.failProposals(with: nil)
        host.shows(first.record, for: withoutPrefix)
        try await propose(to: contact, besides: [first.record])
        let proposals = await wallet.proposals.count
        XCTAssertEqual(proposals, 2, "The user saw the first one and wants another")
    }

    /// iOS takes the store when the background time ends during the call, and Paykit then can't tell whether it kept the proposal.
    @MainActor
    func testAnAllowanceThatMayHaveBeenKeptIsLookedForAndFailsUnlessItIsThere() async throws {
        let contact = try counterparty().publicKey
        let offline = WalletError.RetryLater(failure: PaykitFakeFailure(code: "transport"))
        let looks: [(name: String, views: [AllowanceView], error: Error?)] = try [
            ("there", [view(1, status: .proposed)], nil), ("not there", [], nil), ("not readable", [], offline),
        ]
        // The second one names what it kept.
        for error in [
            WalletError.Storage(failure: .Unavailable), .Recovery(failure: PaykitFakeFailure(code: "recovery", keptBatch: Data([1]))),
        ] {
            for look in looks {
                wallet = FakeWallet()
                await wallet.failProposals(with: error)
                await wallet.set(viewsAfterCatchUp: look.views)
                await wallet.set(readEnds: [.complete], catchUpError: look.error)
                let underWay = PaykitActionsUnderWay()
                let model = PaykitAllowancesModel(host: host(), underWay: underWay)

                var failure: Error?
                do {
                    try await model.propose(to: contact, terms: Self.terms, limits: Self.limits)
                } catch {
                    failure = error
                }

                XCTAssertEqual(failure.map { "\($0)" }, look.name == "there" ? nil : "\(error)", look.name)
                let (proposals, calls) = await (wallet.proposals.count, wallet.calls)
                XCTAssertEqual(proposals, 1, look.name)
                XCTAssertEqual(calls, ["catchUp"], look.name)
                XCTAssertNil(underWay.action(on: .contact(contact)), "It is listed, or the user can try again: \(look.name)")
                XCTAssertEqual(model.entries.map(\.limits), look.name == "there" ? [Self.limits] : [], look.name)
            }
        }

        wallet = FakeWallet()
        await wallet.failProposals(with: WalletError.Closed)
        do {
            try await host().propose(to: contact, terms: Self.terms, limits: Self.limits)
            XCTFail("A closed wallet begins no call")
        } catch WalletError.Closed {}
        let calls = await wallet.calls
        XCTAssertEqual(calls, [], "There is nothing to look for")
    }

    /// Once the user closes the sheet while it looks for the first one, they don't get to see that.
    @MainActor
    func testAnAllowanceFoundCountsAsShownOnlyInASheetTheUserIsStillIn() async throws {
        let key = try counterparty().publicKey
        let contact = PubkyContact(publicKey: key, profile: .placeholder(publicKey: key))
        for isSwipedDown in [false, true] {
            startAnew()
            await wallet.failProposals(with: WalletError.OutcomeUnknown(failure: PaykitFakeFailure(code: "transport_no_answer")))
            let host = host()
            let model = PaykitAllowancesModel(host: host)
            do {
                try await model.propose(to: key, terms: Self.terms, limits: Self.limits)
                XCTFail("Nothing says that it was set")
            } catch WalletError.OutcomeUnknown {}
            await wallet.failProposals(with: nil)
            let first = try view(1, status: .proposed)
            await wallet.set(views: [first])

            let (sheets, sheet) = try PaykitActionsUnderWayTests.sheet(.allowanceSet(contact), allowances: model)
            let hide = try await PaykitActionsUnderWayTests.present(sheet)
            defer { hide() }
            if isSwipedDown {
                await wallet.set(whileCatchingUp: { @MainActor in
                    sheet.dismiss(animated: true)
                    XCTAssertTrue(sheet.isBeingDismissed)
                    XCTAssertTrue(sheets.isAnySheetOpen)
                })
            }
            try await model.propose(to: key, terms: Self.terms, limits: Self.limits, besides: [first.record])

            // From a sheet opened again, which has the first one in the list behind it.
            do {
                try await host.propose(to: key, terms: Self.terms, limits: Self.limits, besides: [first.record])
                XCTAssertFalse(isSwipedDown, "The user saw no other one")
            } catch let PaykitAllowanceError.alreadySet(allowance) {
                XCTAssertTrue(isSwipedDown, "The user saw it")
                XCTAssertEqual(allowance.record, first.record)
            }
            let proposals = await wallet.proposals.count
            XCTAssertEqual(proposals, isSwipedDown ? 1 : 2)
        }
    }

    @MainActor
    func testAContactGetsNoSecondAllowanceBeforeTheFirstIsListed() async throws {
        let (underWay, contact) = try (PaykitActionsUnderWay(), counterparty().publicKey)
        await wallet.set(proposalDelay: .milliseconds(200))
        let host = host()
        func assertNoSecond(_ name: String) async throws {
            do {
                // From a sheet opened again.
                try await PaykitAllowancesModel(host: host, underWay: underWay).propose(to: contact, terms: Self.terms, limits: Self.limits)
                XCTFail("\(name): two would pay up to twice the limits")
            } catch is CancellationError {}
            let proposals = await wallet.proposals.count
            XCTAssertEqual(proposals, 1, name)
        }

        let first = Task { @MainActor in
            try await PaykitAllowancesModel(host: host, underWay: underWay).propose(to: contact, terms: Self.terms, limits: Self.limits)
        }
        await eventually("the first is proposed", timeout: .seconds(30)) { await !wallet.proposals.isEmpty }
        try await assertNoSecond("under way")
        try await first.value
        try await assertNoSecond("kept")

        // The wallet has it by now, and the list behind the sheet can still lack it.
        underWay.feedWasRead(since: .now)
        XCTAssertNil(underWay.action(on: .contact(contact)))
        try await wallet.set(views: [view(1, status: .proposed)])
        for (seen, count) in [([], 1), ([Data([1])], 2)] {
            if count == 2 {
                try await wallet.set(viewsAfterRead: [view(1, status: .proposed), view(2, status: .proposed)])
            }
            let model = PaykitAllowancesModel(host: host, underWay: underWay)
            try await model.propose(to: contact, terms: Self.terms, limits: Self.limits, besides: seen)
            let proposals = await wallet.proposals.count
            XCTAssertEqual(proposals, count, "The user can set another one only beside one they saw")
            XCTAssertNil(underWay.action(on: .contact(contact)), "It is listed")
            // As the sheet does.
            try show(view(UInt8(count), status: .proposed))
            try await waitUntil { model.entry(id: Data([UInt8(count)])) != nil }
        }
    }

    /// After a restart, or a sign-out and back in, nothing here knows of the first one, which Paykit may still keep.
    @MainActor
    func testAnAllowanceKeptFromBeforeTheWalletOpenedShowsInsteadOfASecondOne() async throws {
        let (contact, listed) = try (counterparty().publicKey, view(1, status: .ended))
        var checked = try view(2, status: .awaitingConflictCheck)
        checked.acceptanceCreatedAtMs = 1
        for first in try [view(2, status: .proposed), view(2), checked] {
            wallet = FakeWallet()
            shownReads.withLock { $0 = 0 }
            await wallet.set(views: [listed])
            await wallet.set(viewsAfterCatchUp: [listed, first])
            let underWay = PaykitActionsUnderWay()
            let model = PaykitAllowancesModel(host: host(isJustOpened: true), underWay: underWay)
            await model.load()
            var found: [Data] = []
            let finding = underWay.foundEarlier.sink { found.append($0.allowance.record) }
            defer { finding.cancel() }

            try await model.propose(to: contact, terms: Self.terms, limits: Self.limits)

            let (proposals, calls) = await (wallet.proposals.count, wallet.calls)
            XCTAssertEqual(proposals, 0, "Two would pay up to twice the limits: \(first.status)")
            XCTAssertEqual(calls, ["catchUp"])
            XCTAssertEqual(shownReads.withLock { $0 }, 1)
            XCTAssertEqual(found, [first.record], "The sheet shows it")
            XCTAssertNil(underWay.action(on: .contact(contact)))
            try await waitUntil { model.entries.map(\.record) == [listed.record, first.record] }
        }
    }

    /// Then it is there already, so the user gets to see it and no error.
    @MainActor
    func testAnAllowanceKeptFromBeforeShowsAlsoWhenTheReadThatBringsItDoesntGetToTheEnd() async throws {
        let contact = try counterparty().publicKey
        let offline = WalletError.RetryLater(failure: PaykitFakeFailure(code: "transport"))
        let cases: [(ends: [PaykitFeedReadEnd], error: Error?)] = [
            ([.more, .stopped], nil), ([.more], nil), ([.incomplete], nil), ([.more, .complete], offline),
        ]
        for (ends, error) in cases {
            wallet = FakeWallet()
            try await wallet.set(viewsAfterCatchUp: [view(1, status: .proposed)])
            await wallet.set(readEnds: ends, catchUpError: error)
            let underWay = PaykitActionsUnderWay()
            let model = PaykitAllowancesModel(host: host(isJustOpened: true), underWay: underWay)
            var found: [Data] = []
            let finding = underWay.foundEarlier.sink { found.append($0.allowance.record) }
            defer { finding.cancel() }

            do {
                try await model.propose(to: contact, terms: Self.terms, limits: Self.limits)
            } catch {
                XCTFail("\(ends): \(error)")
            }

            let proposals = await wallet.proposals.count
            XCTAssertEqual(proposals, 0, "\(ends)")
            XCTAssertEqual(found, [Data([1])], "The sheet shows it: \(ends)")
            try await waitUntil { model.entries.map(\.record) == [Data([1])] }
        }
    }

    @MainActor
    func testAnAllowanceIsSetWhereTheFirstReadBringsNoOtherOfThisWalletsForTheContact() async throws {
        let contact = try counterparty().publicKey
        var others = try view(2)
        others.counterparty = try BitkitCore.pubkyPublicKeyToBytes(
            value: BitkitCore.pubkyPublicKeyFromSecret(secretKeyHex: String(repeating: "05", count: 32))
        )
        let brought: [(String, AllowanceView?)] = try [
            ("nothing", nil), ("another contact's", others), ("one they ask for", view(2, status: .proposed, proposedHere: false)),
            ("one they pay under", view(2, role: .allowee)), ("a declined one", view(2, status: .rejected)),
            ("an ended one", view(2, status: .ended)),
        ]
        for (name, second) in brought {
            wallet = FakeWallet()
            let listed = try view(1, status: .proposed)
            await wallet.set(views: [listed])
            await wallet.set(viewsAfterCatchUp: [listed] + (second.map { [$0] } ?? []))
            await wallet.set(readEnds: [.more, .deferred])
            let model = PaykitAllowancesModel(host: host(isJustOpened: true), underWay: PaykitActionsUnderWay())

            try await model.propose(to: contact, terms: Self.terms, limits: Self.limits, besides: [listed.record])

            let (proposals, calls) = await (wallet.proposals.count, wallet.calls)
            XCTAssertEqual(proposals, 1, "\(name): the user set it beside the one they saw")
            XCTAssertEqual(calls, ["catchUp", "catchUp"], name)
        }
    }

    /// Nothing says yet whether the first one goes out.
    func testNoAllowanceIsSetAfterOneThatMayHaveBeenSentUntilTheFeedWasReadAgain() async throws {
        let contact = try counterparty().publicKey
        await wallet.failProposals(with: WalletError.OutcomeUnknown(failure: PaykitFakeFailure(code: "transport_no_answer")))
        await wallet.set(readEnds: [.complete], catchUpError: WalletError.RetryLater(failure: PaykitFakeFailure(code: "transport")))
        let host = host()
        do {
            try await host.propose(to: contact, terms: Self.terms, limits: Self.limits)
            XCTFail("Nothing says that it was set")
        } catch WalletError.OutcomeUnknown {}

        do {
            try await host.propose(to: contact, terms: Self.terms, limits: Self.limits)
            XCTFail("The feed wasn't read since")
        } catch WalletError.RetryLater {}

        await wallet.set(readEnds: [.complete])
        try await wallet.set(viewsAfterCatchUp: [view(1, status: .proposed)])
        do {
            try await host.propose(to: contact, terms: Self.terms, limits: Self.limits)
            XCTFail("There is one already")
        } catch let PaykitAllowanceError.alreadySet(allowance) {
            XCTAssertEqual(allowance.record, Data([1]), "It shows instead")
        }
        let proposals = await wallet.proposals.count
        XCTAssertEqual(proposals, 1)
    }

    func testAListFromBeforeTheFeedWasReadToItsEndSetsNoAllowance() async throws {
        let contact = try counterparty().publicKey
        await wallet.set(readEnds: [.stopped])
        await wallet.holdNextRead()
        let host = host(isJustOpened: true)
        let saving = Task { try await host.propose(to: contact, terms: Self.terms, limits: Self.limits) }
        try await waitUntil { await wallet.heldReads.count == 1 }

        // The feed's own read gets to the end while the list is on its way.
        await wallet.set(readEnds: [.complete])
        try await wallet.set(viewsAfterCatchUp: [view(1, status: .proposed)])
        _ = try await wallet.catchUp()
        await wallet.releaseRead()
        do {
            _ = try await saving.value
            XCTFail("The list can lack one")
        } catch PaykitAllowanceError.unavailable {}

        do {
            try await host.propose(to: contact, terms: Self.terms, limits: Self.limits)
            XCTFail("There is one already")
        } catch let PaykitAllowanceError.alreadySet(allowance) {
            XCTAssertEqual(allowance.record, Data([1]), "It shows instead")
        }
        let proposals = await wallet.proposals.count
        XCTAssertEqual(proposals, 0)
    }

    /// The look-up finds it, but the list behind the sheet still lacks it.
    @MainActor
    func testAnAllowanceFoundInASaveForAnotherContactIsStillOneTheUserDidntSee() async throws {
        let contact = try counterparty().publicKey
        let other = try BitkitCore.pubkyPublicKeyFromSecret(secretKeyHex: String(repeating: "05", count: 32))
        try await wallet.set(viewsAfterCatchUp: [view(1, status: .proposed)])
        await wallet.set(readEnds: [.more, .stopped])
        let (host, underWay) = (host(isJustOpened: true), PaykitActionsUnderWay())
        let list = PaykitAllowancesModel(host: host, underWay: underWay)
        await list.load()
        do {
            try await PaykitAllowancesModel(host: host, underWay: underWay)
                .propose(to: other, terms: Self.terms, limits: Self.limits, besides: list.entries.map(\.record))
            XCTFail("The feed wasn't read to its end")
        } catch PaykitAllowanceError.unavailable {}

        await wallet.set(readEnds: [.complete])
        try await PaykitAllowancesModel(host: host, underWay: underWay)
            .propose(to: contact, terms: Self.terms, limits: Self.limits, besides: list.entries.map(\.record))

        let proposals = await wallet.proposals.count
        XCTAssertEqual(proposals, 0, "Two would pay up to twice the limits")
    }

    /// As while a record waits for its key: nothing says whether that one is for the contact.
    @MainActor
    func testNoAllowanceIsSetUntilTheWalletListsAllItHas() async throws {
        let contact = try counterparty().publicKey
        let kept = try view(1, status: .proposed)
        for isRefused in [false, true] {
            wallet = FakeWallet()
            await wallet.set(viewsAfterCatchUp: [kept])
            if isRefused {
                await wallet.failReads(after: 0, with: .RetryLater(failure: PaykitFakeFailure(code: "value_awaits_key")))
            } else {
                await wallet.leaveOut([kept.record])
            }
            let (host, underWay) = (host(isJustOpened: true), PaykitActionsUnderWay())
            // The feed is read whole by the first one.
            for _ in 0 ..< 2 {
                do {
                    try await PaykitAllowancesModel(host: host, underWay: underWay).propose(to: contact, terms: Self.terms, limits: Self.limits)
                    XCTFail("refused: \(isRefused)")
                } catch WalletError.RetryLater {
                    XCTAssertTrue(isRefused)
                } catch PaykitAllowanceError.unavailable {
                    XCTAssertFalse(isRefused)
                }
                XCTAssertNil(underWay.action(on: .contact(contact)), "It can be set again")
            }

            await wallet.restoreReads()
            await wallet.leaveOut([])
            let model = PaykitAllowancesModel(host: host, underWay: underWay)
            try await model.propose(to: contact, terms: Self.terms, limits: Self.limits)

            let (proposals, calls) = await (wallet.proposals.count, wallet.calls)
            XCTAssertEqual(proposals, 0, "refused: \(isRefused)")
            XCTAssertEqual(calls, ["catchUp"])
            try await waitUntil { model.entries.map(\.record) == [kept.record] }
        }
    }

    /// The app can end after the answer was kept and before the user was shown it.
    @MainActor
    func testNoSecondAllowanceFollowsOneTheUserWasntShownWhileARecordNeverOpens() async throws {
        let contact = try counterparty().publicKey
        try await host().propose(to: contact, terms: Self.terms, limits: Self.limits)
        let first = try view(1, status: .proposed)
        await wallet.set(views: [first])
        await wallet.leaveOut([first.record], forGood: true)

        do {
            try await host().propose(to: contact, terms: Self.terms, limits: Self.limits)
            XCTFail("Nothing says that the first one isn't there")
        } catch PaykitAllowanceError.unavailable {}
        let proposals = await wallet.proposals.count
        XCTAssertEqual(proposals, 1)
    }

    /// A record that opens between two reads would be in neither of them.
    @MainActor
    func testAnEarlierTryIsLookedForInTheSameReadThatSaysTheListLacksNone() async throws {
        let contact = try counterparty().publicKey
        let host = host()
        await wallet.failProposals(with: noAnswer)
        _ = try? await host.propose(to: contact, terms: Self.terms, limits: Self.limits)
        await wallet.failProposals(with: nil)
        let first = try view(1, status: .proposed)
        await wallet.set(views: [first])
        await wallet.leaveOut([first.record], forGood: true)
        // The first one reads the feed.
        _ = try? await host.propose(to: contact, terms: Self.terms, limits: Self.limits)
        let before = await wallet.reads
        await wallet.openAfterNextRead()

        _ = try? await host.propose(to: contact, terms: Self.terms, limits: Self.limits)

        let reads = await wallet.reads
        XCTAssertEqual(reads - before, 1)
        let proposals = await wallet.proposals.count
        XCTAssertEqual(proposals, 1)
    }

    /// The contact declined it, or it was ended, before the user was shown that it was set.
    @MainActor
    func testAnEarlierAllowanceThatIsOverBlocksNoNewOneWhileAnotherRecordNeverOpens() async throws {
        let contact = try counterparty().publicKey
        for status in [AllowanceStatus.rejected, .ended] {
            startAnew()
            let host = host()
            try await host.propose(to: contact, terms: Self.terms, limits: Self.limits)
            let (first, unreadable) = try (view(1, status: status), view(9))
            await wallet.set(views: [first, unreadable])
            await wallet.leaveOut([unreadable.record], forGood: true)

            _ = try? await host.propose(to: contact, terms: Self.terms, limits: Self.limits)

            let proposals = await wallet.proposals.count
            XCTAssertEqual(proposals, 2, "\(status)")
        }
    }

    @MainActor
    func testAFirstAllowanceGoesOutBesideARecordThatNeverOpens() async throws {
        let unreadable = try view(9)
        await wallet.set(views: [unreadable])
        await wallet.leaveOut([unreadable.record], forGood: true)

        try await host().propose(to: counterparty().publicKey, terms: Self.terms, limits: Self.limits)

        let proposals = await wallet.proposals.count
        XCTAssertEqual(proposals, 1)
    }

    /// The one of the try can be the record that never opens, and another with the same limits one set elsewhere.
    @MainActor
    func testLimitsAloneMakeAnAllowanceThatOfAnUnclearTryOnlyWhereNoRecordIsLeftOut() async throws {
        let contact = try counterparty().publicKey
        let (matching, unreadable) = try (view(1, status: .proposed), view(9))
        func propose() async -> PaykitAllowance? {
            do {
                try await host().propose(to: contact, terms: Self.terms, limits: Self.limits)
                return nil
            } catch let PaykitAllowanceError.alreadySet(allowance) {
                return allowance
            } catch {
                return nil
            }
        }
        await wallet.failProposals(with: noAnswer)
        _ = await propose()
        await wallet.failProposals(with: nil)
        await wallet.set(views: [matching, unreadable])
        await wallet.leaveOut([unreadable.record], forGood: true)

        let beside = await propose()
        await wallet.leaveOut([])
        let whole = await propose()

        XCTAssertEqual(beside?.record, matching.record)
        XCTAssertNil(beside?.limits)
        XCTAssertEqual(whole?.limits, Self.limits)
    }

    /// The record that never opens can be the one of the try that got no answer: two would pay up to twice the limits.
    @MainActor
    func testNoSecondAllowanceFollowsOneThatGotNoAnswerWhileARecordNeverOpens() async throws {
        let contact = try counterparty().publicKey
        let host = host()
        await wallet.failProposals(with: noAnswer)
        _ = try? await host.propose(to: contact, terms: Self.terms, limits: Self.limits)
        await wallet.failProposals(with: nil)
        let first = try view(1, status: .proposed)
        await wallet.set(views: [first])
        await wallet.leaveOut([first.record], forGood: true)

        do {
            try await host.propose(to: contact, terms: Self.terms, limits: Self.limits)
            XCTFail("Nothing says that the first one isn't there")
        } catch PaykitAllowanceError.unavailable {}
        let proposals = await wallet.proposals.count
        XCTAssertEqual(proposals, 1)
    }

    /// Such a record would keep every contact from an Allowance for good.
    @MainActor
    func testAnAllowanceIsSetBesideARecordPaykitNeverReads() async throws {
        let contact = try counterparty().publicKey
        for isLastingly in [true, false] {
            startAnew()
            try await wallet.set(views: [view(1, status: .proposed)])
            await wallet.leaveOut([Data([1])], forGood: isLastingly)
            let model = PaykitAllowancesModel(host: host(), underWay: PaykitActionsUnderWay())
            do {
                try await model.propose(to: contact, terms: Self.terms, limits: Self.limits)
                XCTAssertTrue(isLastingly, "The one that can still be read may be the contact's")
            } catch PaykitAllowanceError.unavailable {
                XCTAssertFalse(isLastingly)
            }

            let proposals = await wallet.proposals.count
            XCTAssertEqual(proposals, isLastingly ? 1 : 0, "for good: \(isLastingly)")
        }
    }

    /// Paykit lists it only once its server took it.
    @MainActor
    func testNoAllowanceIsSetBesideOneThatPaykitStillKeeps() async throws {
        let contact = try counterparty().publicKey
        await wallet.set(readEnds: [.incomplete])
        func propose(by model: PaykitAllowancesModel) async throws {
            try await model.propose(to: contact, terms: Self.terms, limits: Self.limits)
        }
        let model = PaykitAllowancesModel(host: host(), underWay: PaykitActionsUnderWay())
        try await propose(by: model)
        // Its sheet closes like that of one that went out.
        model.shows(Data([1]), for: contact)

        do {
            try await propose(by: model)
            XCTFail("The first one is still under way")
        } catch is CancellationError {}

        let underWay = PaykitActionsUnderWay()
        var found: [Data] = []
        let finding = underWay.foundEarlier.sink { found.append($0.allowance.record) }
        defer { finding.cancel() }
        let restarted = PaykitAllowancesModel(host: host(isJustOpened: true), underWay: underWay)
        do {
            try await propose(by: restarted)
            XCTFail("Nothing says yet whether there is one")
        } catch PaykitAllowanceError.unavailable {}

        await wallet.set(readEnds: [.complete])
        try await wallet.set(viewsAfterCatchUp: [view(1, status: .proposed)])
        try await propose(by: restarted)
        XCTAssertEqual(found, [Data([1])], "It shows once it went out")
        let proposals = await wallet.proposals.count
        XCTAssertEqual(proposals, 1, "Two would pay up to twice the limits")
    }

    /// What Paykit may still keep could go out beside it.
    @MainActor
    func testNoAllowanceIsSetWhileTheFeedCantBeReadToItsEnd() async throws {
        let contact = try counterparty().publicKey
        let offline = WalletError.RetryLater(failure: PaykitFakeFailure(code: "transport"))
        let cases: [(ends: [PaykitFeedReadEnd], error: Error?)] = [
            ([.complete], offline), ([.stopped], nil), ([.incomplete], nil), ([.more], nil), ([.accountGone], nil),
        ]
        for (ends, error) in cases {
            wallet = FakeWallet()
            await wallet.set(readEnds: ends, catchUpError: error)
            let underWay = PaykitActionsUnderWay()
            var told = 0
            let telling = underWay.wentThrough.sink { _ in told += 1 }
            defer { telling.cancel() }
            do {
                try await PaykitAllowancesModel(host: host(isJustOpened: true), underWay: underWay)
                    .propose(to: contact, terms: Self.terms, limits: Self.limits)
                XCTFail("\(ends)")
            } catch WalletError.RetryLater {
                XCTAssertNotNil(error)
            } catch PaykitAllowanceError.unavailable {
                XCTAssertNil(error)
            }

            let proposals = await wallet.proposals.count
            XCTAssertEqual(proposals, 0, "\(ends)")
            XCTAssertNil(underWay.action(on: .contact(contact)), "It can be set again")
            XCTAssertEqual(told, 0, "The sheet stays")
        }
    }

    /// As when the wallet tells of the change while the list loads for it.
    @MainActor
    func testAnAnswerIsOverOnceTheListShowsItAlsoWhenAnotherLoadReplacesItsOwn() async throws {
        try await wallet.set(views: [view(2, role: .allowee, status: .proposed, proposedHere: false)])
        let underWay = PaykitActionsUnderWay()
        let model = PaykitAllowancesModel(host: host(), underWay: underWay)
        await model.load()
        let offered = try XCTUnwrap(model.entry(id: Data([2])))
        let isWaiting = OSAllocatedUnfairLock(initialState: false)
        model.onWaitForNewerLoad = { isWaiting.withLock { $0 = true } }

        await wallet.holdNextRead()
        let accepting = Task { @MainActor in try await model.accept(offered) }
        try await waitUntil { await wallet.heldReads.count == 1 }
        await wallet.holdNextRead()
        let newer = Task { @MainActor in await model.load() }
        try await waitUntil { await wallet.heldReads.count == 2 }
        await wallet.releaseRead()
        // The load that was replaced says nothing, so the answer waits for the newer one.
        try await waitUntil { isWaiting.withLock { $0 } }
        XCTAssertNotNil(underWay.action(on: .allowance(offered.record)))
        await wallet.releaseRead()
        try await accepting.value
        await newer.value

        XCTAssertNil(underWay.action(on: .allowance(offered.record)))
    }

    private let quickDispatchWait = PaykitDispatchWait(pause: { try await Task.sleep(for: .milliseconds(5)) })

    func testACallThatTheUserWaitsForIsStopped() async throws {
        let ask = try view(1, role: .allower, status: .proposed, proposedHere: false)
        let contact = try counterparty().publicKey
        let cases: [(name: String, view: AllowanceView, call: (PaykitWalletAllowances, PaykitAllowance) async throws -> Void)] = try [
            ("propose", view(5), { host, listed in
                _ = try await host.propose(to: contact, terms: Self.terms, limits: Self.limits, besides: [listed.record])
            }),
            ("accept", ask, { try await $0.accept($1) }),
            ("decline", ask, { try await $0.reject($1) }),
            ("end", view(1), { try await $0.end($1) }),
            ("resume", view(6, confirmationNeeded: true), { host, _ in
                let paused = try await host.pausedPayments()
                try await host.resumeAutomaticPayments(XCTUnwrap(paused))
            }),
        ]
        for (name, before, call) in cases {
            startAnew()
            await wallet.set(views: [before])
            await wallet.set(resumes: [Data([6]): resumeOffer(6)])
            await wallet.holdChanges()
            let host = host(dispatchWait: quickDispatchWait)
            let listed = try await host.allowances()
            let allowance = try XCTUnwrap(listed.first)

            let change = Task { try await call(host, allowance) }
            let open = try XCTUnwrap(wallet)
            try await waitUntil { await !open.heldChanges.isEmpty && open.dispatchStops.count >= 1 }

            XCTAssertGreaterThanOrEqual(open.dispatchStops.count, 1, name)
            await wallet.releaseChange(views: [before])
            _ = try? await change.value
        }
    }

    /// Paykit ends no wait of this call, so a stop would end that of another call.
    func testConfirmingWhoPaysUnderAnAllowanceIsNotStopped() async throws {
        try await wallet.set(views: [view(6, confirmationNeeded: true)])
        await wallet.holdChanges()
        let open = try XCTUnwrap(wallet)
        let host = host(dispatchWait: quickDispatchWait)
        let paused = try await host.pausedPayments()

        let resuming = Task { try await host.resumeAutomaticPayments(XCTUnwrap(paused)) }
        try await waitUntil { await !open.heldChanges.isEmpty }
        try await Task.sleep(for: .milliseconds(100))

        XCTAssertEqual(open.dispatchStops.count, 0)
        try await open.releaseChange(views: [view(6)])
        try await resuming.value
    }

    func testACallMadeOnItsOwnIsNeverStopped() async throws {
        let offer = try view(2, role: .allowee, status: .proposed, proposedHere: false)
        await wallet.set(views: [offer])
        await wallet.holdChanges()
        let open = try XCTUnwrap(wallet)
        let host = host(dispatchWait: quickDispatchWait)

        let feed = Task { await host.afterReceive(open) }
        try await waitUntil { await !open.heldChanges.isEmpty }
        try await Task.sleep(for: .milliseconds(100))

        XCTAssertEqual(open.dispatchStops.count, 0)
        await open.releaseChange(views: [offer])
        await feed.value
    }

    func testAProposalWhoseWaitWasEndedLeavesNoTryBehind() async throws {
        let contact = try counterparty()
        await wallet.failProposals(with: WalletError.RetryLater(failure: PaykitFakeFailure(code: "wait_ended")))
        let host = host()
        do {
            try await host.propose(to: contact.publicKey, terms: Self.terms, limits: Self.limits)
            XCTFail("Nothing was set")
        } catch is WalletError {}
        XCTAssertNil(try stateFile.load().openTry(of: identity, for: contact.bytes))

        await wallet.failProposals(with: nil)
        try await host.propose(to: contact.publicKey, terms: Self.terms, limits: Self.limits)

        let (proposals, calls) = await (wallet.proposals.count, wallet.calls)
        XCTAssertEqual(proposals, 2)
        XCTAssertEqual(calls, [], "Saving again waits for no read of the feed")
    }

    /// Stopped once it is saved, a proposal answers that it is kept and goes out by itself, so a second one would be one too many.
    @MainActor
    func testAProposalStoppedAfterItWasKeptIsTheOnlyOneThatGoesOut() async throws {
        enum SecondTry { case beforeTheNextWholeRead, afterIt, afterARestart }
        let contact = try counterparty().publicKey
        let kept = try view(1, status: .proposed)
        for moment in [SecondTry.beforeTheNextWholeRead, .afterIt, .afterARestart] {
            startAnew()
            await wallet.holdChanges()
            let underWay = PaykitActionsUnderWay()
            let model = PaykitAllowancesModel(host: host(dispatchWait: quickDispatchWait), underWay: underWay)
            let first = Task { try await model.propose(to: contact, terms: Self.terms, limits: Self.limits) }
            let open = try XCTUnwrap(wallet)
            try await waitUntil { await !open.heldChanges.isEmpty && open.dispatchStops.count >= 1 }
            await open.answerHeldChange(views: [])
            try await first.value
            XCTAssertEqual(underWay.action(on: .contact(contact)), .propose, "Not listed yet: \(moment)")

            var second = model
            switch moment {
            case .beforeTheNextWholeRead: break
            case .afterIt:
                await wallet.set(views: [kept])
                underWay.feedWasRead(since: .now)
                XCTAssertNil(underWay.action(on: .contact(contact)))
            case .afterARestart:
                await wallet.set(viewsAfterCatchUp: [kept])
                second = PaykitAllowancesModel(host: host(isJustOpened: true), underWay: PaykitActionsUnderWay())
            }
            _ = try? await second.propose(to: contact, terms: Self.terms, limits: Self.limits)

            let proposals = await wallet.proposals.count
            XCTAssertEqual(proposals, 1, "\(moment)")
        }
    }

    private func waitUntil(line: UInt = #line, _ condition: () async -> Bool) async throws {
        for _ in 0 ..< 500 {
            if await condition() {
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("It took longer than 5 seconds", line: line)
    }

    @MainActor
    func testAnAnswerIsUnderWayUntilTheListShowsIt() async throws {
        let (ask, offer) = try (view(1, status: .proposed, proposedHere: false), view(2, role: .allowee, status: .proposed, proposedHere: false))
        try await wallet.set(views: [ask, offer, view(3)])
        let (host, underWay) = (host(), PaykitActionsUnderWay())
        let model = PaykitAllowancesModel(host: host, underWay: underWay)
        await model.load()
        let (asked, offered, accepted) = try (
            XCTUnwrap(model.entry(id: Data([1]))), XCTUnwrap(model.entry(id: Data([2]))), XCTUnwrap(model.entry(id: Data([3])))
        )

        try await model.accept(offered)
        XCTAssertNil(underWay.action(on: .allowance(offered.record)), "It reads as accepted")
        try await model.accept(asked)
        XCTAssertEqual(underWay.action(on: .allowance(asked.record)), .accept)
        try await model.end(accepted)
        XCTAssertNil(underWay.action(on: .allowance(accepted.record)), "It reads as ended")
        for answer in [model.accept, model.reject, { try await model.end($0) }] {
            do {
                try await answer(asked)
                XCTFail("Nothing says yet how it ends")
            } catch is CancellationError {}
        }

        let calls = await wallet.calls
        XCTAssertEqual(calls, ["accept 02", "acceptExecutable 01 true", "end 03"])
        underWay.feedWasRead(since: .now)
        try await model.reject(asked)
    }

    /// The sheet it was given in is long closed then: the list hears of it and shows it. Until then the row stays as it was, but an
    /// end shows from the start, as nothing more is paid under the Allowance.
    @MainActor
    func testALateAnswerShowsInTheListByItself() async throws {
        let ask = try view(1, status: .proposed, proposedHere: false)
        let cases: [(
            name: String,
            before: AllowanceView,
            answer: (PaykitAllowancesModel, PaykitAllowance) async throws -> Void,
            meanwhile: PaykitAllowance.Status,
            after: AllowanceStatus
        )]
            = try [
                ("accept", ask, { try await $0.accept($1) }, .awaitingMyAnswer, .accepted),
                ("decline", ask, { try await $0.reject($1) }, .awaitingMyAnswer, .rejected),
                ("end", view(1), { try await $0.end($1) }, .ended, .ended),
            ]
        for (name, before, answer, meanwhile, after) in cases {
            wallet = FakeWallet()
            await wallet.set(views: [before])
            await wallet.holdChanges()
            let (host, underWay) = (host(), PaykitActionsUnderWay())
            let list = PaykitAllowancesModel(host: host, underWay: underWay)
            await list.load()
            let shown = try XCTUnwrap(list.entry(id: Data([1])))
            let answering = Task { @MainActor in try await answer(PaykitAllowancesModel(host: host, underWay: underWay), shown) }
            try await waitUntil { await wallet.heldChanges.count == 1 }
            await list.load()
            XCTAssertEqual(list.entries.map { $0.status(at: Self.now) }, [meanwhile], name)
            XCTAssertNotNil(underWay.action(on: .allowance(shown.record)), name)

            let told = expectation(forNotification: PaykitWalletAllowances.changedNotification, object: nil)
            told.assertForOverFulfill = false
            try await wallet.releaseChange(views: [view(1, status: after, proposedHere: before.proposedHere)])
            await fulfillment(of: [told], timeout: 5)
            await list.load()

            XCTAssertNotEqual(list.entries, [shown], name)
            XCTAssertEqual(list.entry(id: Data([1]))?.status(at: Self.now), after == .accepted ? .active : after == .ended ? .ended : .declined, name)
            try await answering.value
            XCTAssertNil(underWay.action(on: .allowance(shown.record)), name)
            let calls = await wallet.calls
            XCTAssertEqual(calls.count, 1, name)
        }
    }

    /// The answer to the first tap can be lost, and its sheet is closed by then. The row still asks until a read of the feed.
    @MainActor
    func testASecondTapOnAnAllowanceThatWasAcceptedIsNoErrorAndTheNextReadShowsIt() async throws {
        for role in [AllowanceRole.allower, .allowee] {
            wallet = FakeWallet()
            try await wallet.set(views: [view(1, role: role, status: .proposed, proposedHere: false)])
            let (host, underWay) = (host(), PaykitActionsUnderWay())
            let list = PaykitAllowancesModel(host: host, underWay: underWay)
            await list.load()
            let shown = try XCTUnwrap(list.entry(id: Data([1])))
            let lost = WalletError.RetryLater(failure: PaykitFakeFailure(code: "transport"))
            await wallet.failChanges(with: lost)
            await wallet.failAccepts(with: lost)
            do {
                try await list.accept(shown)
                XCTFail("Nothing says that it went through")
            } catch is WalletError {}
            await list.load()
            XCTAssertEqual(list.entries, [shown], "\(role)")

            let accepted = WalletError.NotSent(failure: PaykitFakeFailure(code: "already_accepted"))
            await wallet.failChanges(with: accepted)
            await wallet.failAccepts(with: accepted)
            try await list.accept(shown)
            XCTAssertEqual(underWay.action(on: .allowance(shown.record)), .accept, "\(role): until the list shows it")

            try await wallet.set(views: [view(1, role: role, proposedHere: false)])
            let told = expectation(forNotification: PaykitWalletAllowances.changedNotification, object: nil)
            told.assertForOverFulfill = false
            try await host.afterReceive(XCTUnwrap(wallet))
            await fulfillment(of: [told], timeout: 5)
            await list.load()
            underWay.feedWasRead(since: .now)

            XCTAssertEqual(list.entry(id: Data([1]))?.status(at: Self.now), .active, "\(role)")
            XCTAssertNil(underWay.action(on: .allowance(shown.record)), "\(role)")
        }
    }

    @MainActor
    func testAScreenStartsWithTheAllowancesReadLastUntilASignOut() async throws {
        try await wallet.set(views: [view(1)])
        let signedIn = OSAllocatedUnfairLock<Data?>(initialState: identity)
        let host = PaykitWalletAllowances(
            wallet: { [wallet] in wallet }, state: stateFile, walletBackup: walletBackup, identity: { signedIn.withLock { $0 } },
            automaticPayments: idlePayments(), isEnabled: { true }, tell: { _ in }, storeChanged: {}
        )
        XCTAssertEqual(PaykitAllowancesModel(host: host).entries.map(\.record), [])
        await PaykitAllowancesModel(host: host).load()

        XCTAssertEqual(PaykitAllowancesModel(host: host).entries.map(\.record), [Data([1])])
        for other in [nil, Data(repeating: 5, count: 32)] {
            signedIn.withLock { $0 = other }
            XCTAssertEqual(PaykitAllowancesModel(host: host).entries.map(\.record), [], "They are another identity's")
        }

        signedIn.withLock { $0 = identity }
        host.reset()
        XCTAssertEqual(PaykitAllowancesModel(host: host).entries.map(\.record), [], "A sign-out or a wipe forgets them")
    }

    @MainActor
    func testTheAllowancesReadLastAreThoseOfTheWalletThatWasRead() async throws {
        try await wallet.set(views: [view(1)])
        let signedIn = OSAllocatedUnfairLock<Data?>(initialState: Data(repeating: 5, count: 32))
        let host = PaykitWalletAllowances(
            wallet: { [wallet, identity] in
                // The other one's closed while this waited for the wallet.
                signedIn.withLock { $0 = identity }
                return wallet
            }, state: stateFile, walletBackup: walletBackup, identity: { signedIn.withLock { $0 } },
            automaticPayments: idlePayments(), isEnabled: { true }, tell: { _ in }, storeChanged: {}
        )

        _ = try await host.allowances()

        XCTAssertEqual(host.lastRead.map(\.record), [Data([1])])
        signedIn.withLock { $0 = Data(repeating: 5, count: 32) }
        XCTAssertEqual(host.lastRead.map(\.record), [])
    }

    func testAnAllowanceThatWasNotSentReportsWhy() async throws {
        await wallet.failProposals(with: WalletError.NotSent(failure: PaykitFakeFailure(code: "offline")))
        do {
            try await host().propose(to: counterparty().publicKey, terms: Self.terms, limits: Self.limits)
            XCTFail("The user can save it again")
        } catch {
            XCTAssertEqual((error as? WalletError).flatMap(PaykitWalletRequests.failure)?.code(), "offline")
        }
    }

    func testAnAllowanceStillCheckedForAConflictCanBeEndedOnceItWasAccepted() throws {
        var checked = try view(1, status: .awaitingConflictCheck)
        XCTAssertFalse(try XCTUnwrap(PaykitAllowance(checked)).canEnd, "Nothing was accepted")

        checked.acceptanceCreatedAtMs = 1
        let accepted = try XCTUnwrap(PaykitAllowance(checked))
        XCTAssertTrue(accepted.canEnd, "The check may never settle")
        XCTAssertEqual(accepted.status(at: Self.now), .conflicted)
    }

    func testAnAskFromTheAlloweeOpensItsReviewOnceAndAnOfferNever() async throws {
        var blocked = try view(5, status: .proposed, proposedHere: false)
        blocked.blocked = true
        try await wallet.set(views: [
            blocked,
            view(1, role: .allowee, status: .proposed, proposedHere: false),
            view(2, status: .proposed, proposedHere: true),
            view(3, status: .accepted, proposedHere: false),
            view(4, status: .proposed, proposedHere: false),
        ])
        let proposal = try await host().proposalForPresentation()
        XCTAssertEqual(proposal?.record, Data([4]))

        try host().markProposalPresented(XCTUnwrap(proposal))

        let next = try await host().proposalForPresentation()
        XCTAssertNil(next, "Also after a relaunch")
    }

    func testProposingAndAnsweringCarryTheUsersYes() async throws {
        let key = try counterparty()

        try await host().propose(to: key.publicKey, terms: Self.terms, limits: Self.limits)
        try await host().accept(XCTUnwrap(PaykitAllowance(view(1, status: .proposed, proposedHere: false))))
        try await host().accept(XCTUnwrap(PaykitAllowance(view(2, role: .allowee, status: .proposed, proposedHere: false))))

        let proposals = await wallet.proposals
        XCTAssertEqual(proposals.map(\.peer), [key.bytes])
        XCTAssertEqual(proposals.map(\.userConfirmed), [true])
        XCTAssertEqual(proposals.map(\.terms), [Self.terms])
        let calls = await wallet.calls
        XCTAssertEqual(calls, ["acceptExecutable 01 true", "accept 02"])
    }

    func testWhatThisWalletDoesItselfAsksForABackupOfTheStore() async throws {
        func asks(_ name: String, _ change: () async throws -> Void) async throws {
            let before = storeChanges.withLock { $0 }
            try await change()
            XCTAssertGreaterThan(storeChanges.withLock { $0 }, before, name)
        }
        let host = host()
        try await wallet.set(views: [view(1, consented: true)])
        await host.afterReceive(wallet)
        XCTAssertEqual(storeChanges.withLock { $0 }, 0, "The feed's own news moves its cursor")

        try await asks("propose") {
            try await host.propose(to: counterparty().publicKey, terms: Self.terms, limits: Self.limits, besides: [Data([1])])
        }
        try await asks("accept") { try await host.accept(XCTUnwrap(PaykitAllowance(view(1, status: .proposed, proposedHere: false)))) }
        try await asks("reject") { try await host.reject(XCTUnwrap(PaykitAllowance(view(1, status: .proposed, proposedHere: false)))) }
        try await asks("end") { try await host.end(XCTUnwrap(PaykitAllowance(view(3)))) }
        try await wallet.set(views: [view(1, confirmationNeeded: true)])
        try await asks("resume") { try await resume(host) }
        try await wallet.set(views: [view(1)])
        try await asks("first grant") { await host.afterReceive(wallet) }
        try await wallet.set(views: [view(2, role: .allowee, status: .proposed, proposedHere: false)])
        try await asks("accept an offer") { await host.afterReceive(wallet) }
    }

    func testAfterReceiveResumesFreshExecutorsUntilConsentIsHeldAndStopsOnNotResumed() async throws {
        let notResumed = WalletError.NeedsUser(failure: PaykitFakeFailure(code: "allowance_not_resumed_after_restore"))
        let later = WalletError.RetryLater(failure: PaykitFakeFailure(code: "not_now"))
        try await wallet.set(
            views: [
                // Freshly accepted: resumed until the first grant lands and consent is held.
                view(1, consented: false),
                view(2, role: .allowee, consented: false),
                view(3, consented: false, confirmationNeeded: true),
                view(4, status: .proposed, consented: false),
                view(5, consented: false),
                view(6, consented: false),
                view(7, consented: true),
            ],
            resumeErrors: [Data([5]): notResumed, Data([6]): later]
        )
        let host = host()

        await host.afterReceive(wallet)
        await host.afterReceive(wallet)

        let resumed = await wallet.resumed
        XCTAssertEqual(resumed, [Data([1]), Data([5]), Data([6]), Data([1]), Data([6])], "Not one that needs confirming or holds consent")
    }

    func testOnlyTheAppThatPaysUnderAnAllowanceResumesItsExecutor() async throws {
        var (own, other) = try (view(1), view(2))
        own.executorAppId = Data([7])
        other.executorAppId = Data([8])
        await wallet.set(views: [own, other])

        await host().afterReceive(wallet)

        let resumed = await wallet.resumed
        XCTAssertEqual(resumed, [Data([1])])
    }

    func testAnAllowanceThisWalletCantPayUnderNeedsAttentionAndCanBeEnded() async throws {
        var other = try view(2)
        other.executorAppId = Data([8])
        var paused = try view(3, confirmationNeeded: true)
        paused.executorAppId = Data([8])
        var ended = try view(4, status: .ended)
        ended.executorAppId = Data([8])
        var paidByThem = try view(5, role: .allowee)
        paidByThem.executorAppId = Data([8])
        try await wallet.set(
            views: [view(1), other, paused, ended, paidByThem, view(6)],
            resumeErrors: [Data([6]): WalletError.NeedsUser(failure: PaykitFakeFailure(code: "allowance_not_resumed_after_restore"))]
        )
        let host = host()
        await host.afterReceive(wallet)

        let allowances = try await host.allowances()

        XCTAssertEqual(allowances.map { $0.status(at: Self.now) }, [.active, .conflicted, .active, .ended, .active, .conflicted])
        XCTAssertEqual(allowances.map(\.canEnd), [true, true, true, false, true, true])
        let needsNewOne = t("subscriptions__allowance_needs_new_one")
        XCTAssertEqual(
            allowances.map { AllowanceAmountText.explanation($0, at: Self.now) == needsNewOne }, [false, true, false, false, false, true]
        )
        let checked = try XCTUnwrap(PaykitAllowance(view(7, status: .awaitingConflictCheck)))
        XCTAssertEqual(AllowanceAmountText.explanation(checked, at: Self.now), t("subscriptions__allowance_status_conflicted"), "It may settle")
    }

    func testAnExecutorRefusedForGoodIsNotAskedAgain() async throws {
        let handedBack = OSAllocatedUnfairLock(initialState: 0)
        let handBacks = PaykitAutomaticPayments.handBacks.sink { handedBack.withLock { $0 += 1 } }
        defer { handBacks.cancel() }
        for (error, asked, told) in [
            (WalletError.Permanent(failure: PaykitFakeFailure(code: "not_automatic")), 1, 1),
            (WalletError.NeedsUser(failure: PaykitFakeFailure(code: "allowance_execution_held")), 3, 0),
            // The server lost the account, which can start again.
            (WalletError.Permanent(failure: PaykitFakeFailure(code: "dispatch_not_found")), 3, 0),
        ] {
            handedBack.withLock { $0 = 0 }
            let before = await wallet.resumed.count
            try await wallet.set(views: [view(1)], resumeErrors: [Data([1]): error])
            let host = host()
            for _ in 0 ..< 3 {
                await host.afterReceive(wallet)
            }
            let after = await wallet.resumed.count
            XCTAssertEqual(after - before, asked, "\(error)")
            XCTAssertEqual(handedBack.withLock { $0 }, told, "\(error)")
        }
    }

    /// As after a restore from a backup older than its first payment: its view doesn't tell.
    func testAnAllowanceThisWalletWasRestoredWithoutNeedsANewOne() async throws {
        var granted = try view(1)
        granted.executorAppId = Data([7])
        let held = WalletError.NeedsUser(failure: PaykitFakeFailure(code: "allowance_execution_held"))
        await wallet.set(views: [granted], resumeErrors: [Data([1]): held])
        let steps: [(name: String, isComplete: Bool, asked: Int, status: PaykitAllowance.Status)] = [
            ("more to read", false, 1, .active), ("all read", true, 2, .conflicted), ("asked no more", true, 2, .conflicted),
        ]

        for reason in [ResumeUnavailable.noExecutorState, .providerLoss, .grantChanged, .ledgerNotAccepted] {
            await wallet.set(resumes: [Data([1]): .notOffered(reason: reason)])
            let host = host()
            let before = await wallet.resumed.count
            for step in steps {
                await host.afterReceive(wallet, isComplete: step.isComplete)

                let asked = await wallet.resumed.count - before
                XCTAssertEqual(asked, step.asked, "\(reason) \(step.name)")
                let allowances = try await host.allowances()
                let shown = try XCTUnwrap(allowances.first)
                XCTAssertEqual(shown.status(at: Self.now), step.status, "\(reason) \(step.name)")
                XCTAssertEqual(shown.needsNewOne, step.status == .conflicted, "\(reason) \(step.name)")
                XCTAssertTrue(shown.canEnd, "\(reason) \(step.name)")
            }
        }
    }

    /// Without the node Paykit holds an Allowance with a payment it can't be told the end of, which says nothing about it.
    func testAHoldWithoutTheNodeAsksForNoNewAllowance() async throws {
        var granted = try view(1)
        granted.executorAppId = Data([7])
        let held = WalletError.NeedsUser(failure: PaykitFakeFailure(code: "allowance_execution_held"))
        await wallet.set(views: [granted], resumeErrors: [Data([1]): held])
        await wallet.set(resumes: [Data([1]): .notOffered(reason: .noExecutorState)])
        isNodeRunning.withLock { $0 = false }
        let host = host()

        await host.afterReceive(wallet, isComplete: true)

        let allowances = try await host.allowances()
        XCTAssertEqual(try XCTUnwrap(allowances.first).needsNewOne, false)
    }

    func testAnAllowanceHeldForNowStaysActiveAndIsAskedAboutAgain() async throws {
        var granted = try view(1)
        granted.executorAppId = Data([7])
        let held = WalletError.NeedsUser(failure: PaykitFakeFailure(code: "allowance_execution_held"))
        await wallet.set(views: [granted], resumeErrors: [Data([1]): held])
        let host = host()

        let passing: [ResumeUnavailable] = [
            .notHeld, .historyUnreadable, .usageNotEstablished, .inactive, .recoveryNotice, .rollbackAlarm, .noLastingLookups, .other,
        ]
        var answers: [(resume: AllowanceResume, error: WalletError?)] = passing.map { (.notOffered(reason: $0), nil) }
        answers += [(resumeOffer(1), nil), (.notOffered(reason: .noExecutorState), held)]
        for (index, answer) in answers.enumerated() {
            await wallet.set(resumes: [Data([1]): answer.resume])
            await wallet.failResumeReads(with: answer.error)

            await host.afterReceive(wallet)

            let asked = await wallet.resumed.count
            XCTAssertEqual(asked, index + 1, "\(answer)")
            let shown = try await host.allowances()
            XCTAssertEqual(shown.map { $0.status(at: Self.now) }, [.active], "\(answer)")
        }
    }

    /// Paykit answers the same as after such a restore until the first grant is through.
    func testAnAllowanceAcceptedAMomentAgoStaysActiveWhileItIsHeld() async throws {
        let held = WalletError.NeedsUser(failure: PaykitFakeFailure(code: "allowance_execution_held"))
        try await wallet.set(views: [view(1)], resumeErrors: [Data([1]): held])
        await wallet.set(resumes: [Data([1]): .notOffered(reason: .noExecutorState)])
        let host = host()

        for asked in 1 ... 2 {
            await host.afterReceive(wallet)

            let count = await wallet.resumed.count
            XCTAssertEqual(count, asked)
            let shown = try await host.allowances()
            XCTAssertEqual(shown.map { $0.status(at: Self.now) }, [.active])
        }
    }

    /// Its view doesn't tell: this wallet still holds the consent, and Paykit offers no resume.
    func testAnAllowanceThatStoppedWithTheLossSaysSoOnceItsExecutorsAnswerIsFinal() async throws {
        let held = WalletError.NeedsUser(failure: PaykitFakeFailure(code: "allowance_execution_held"))
        let ahead = WalletError.OutcomeUnknown(failure: PaykitFakeFailure(code: "kept_batches_ahead"))
        let notResumed = WalletError.NeedsUser(failure: PaykitFakeFailure(code: "allowance_not_resumed_after_restore"))
        let host = host()
        let steps: [(name: String, generation: UInt64?, error: WalletError, asked: Int, status: PaykitAllowance.Status)] = [
            ("not reconciled", nil, notResumed, 0, .active), ("held", 2, held, 1, .active), ("ahead", 2, ahead, 2, .active),
            ("not resumed", 2, notResumed, 3, .conflicted), ("asked no more", 2, notResumed, 3, .conflicted),
        ]
        for step in steps {
            try await wallet.set(views: [view(1, consented: true)], resumeErrors: [Data([1]): step.error])

            await host.afterReceive(wallet, reconciledAt: step.generation)

            let asked = await wallet.resumed.count
            XCTAssertEqual(asked, step.asked, step.name)
            let shown = try await host.allowances()
            XCTAssertEqual(shown.map { $0.status(at: Self.now) }, [step.status], step.name)
        }
    }

    func testAnAllowanceThatGoesOnAfterTheLossIsAskedAboutOnceForEachStart() async throws {
        var resumable = try view(2, consented: true)
        resumable.resumeNeeded = true
        var others = try view(3, consented: true)
        others.executorAppId = Data([8])
        try await wallet.set(views: [
            view(1, consented: true), resumable, others, view(4, consented: true, confirmationNeeded: true),
            view(5, role: .allowee, consented: true), view(6, status: .ended, consented: true),
        ])
        let host = host()

        for (generation, count) in [(UInt64(2), 1), (2, 1), (3, 2)] {
            await host.afterReceive(wallet, reconciledAt: generation)
            let asked = await wallet.resumed
            XCTAssertEqual(asked, Array(repeating: Data([1]), count: count), "\(generation)")
        }
    }

    func testAnAllowanceStaysAsShownWhilePaykitCantReadIt() async throws {
        var paused = try view(2)
        paused.resumeNeeded = true
        try await wallet.set(views: [view(1), paused, view(3)])
        let host = host()
        let shown = try await host.allowances()
        let pause = try await host.pausedPayments()
        XCTAssertNotNil(pause)

        var ended = try view(3)
        ended.status = .ended
        try await wallet.set(views: [view(1), paused, ended])
        await wallet.leaveOut([Data([1]), Data([2])])

        let meanwhile = try await host.allowances()
        XCTAssertEqual(Set(meanwhile.map(\.record)), Set(shown.map(\.record)))
        XCTAssertEqual(meanwhile.first { $0.record == Data([1]) }?.status(at: Self.now), .active)
        XCTAssertEqual(meanwhile.first { $0.record == Data([3]) }?.status(at: Self.now), .ended, "What it can read is up to date")
        let stillPaused = try await host.pausedPayments()
        XCTAssertNotNil(stillPaused)
    }

    func testAFeedCancelledWhileResumingResumesNothingMoreAndNotifiesNothing() async throws {
        try await wallet.set(views: [view(1), view(6)])
        await wallet.cancelOnResume()
        let host = host()
        let changed = expectation(forNotification: PaykitWalletAllowances.changedNotification, object: nil)
        changed.isInverted = true

        await Task { await host.afterReceive(wallet) }.value

        let resumed = await wallet.resumed
        XCTAssertEqual(resumed, [Data([1])])
        await fulfillment(of: [changed], timeout: 0.2)
    }

    // MARK: Offers from a contact who pays

    private func offer(_ record: UInt8 = 1) throws -> AllowanceView {
        try view(record, role: .allowee, status: .proposed, proposedHere: false)
    }

    func testAnOfferFromTheAllowerIsAcceptedAndAnnouncedOnceWithoutAsking() async throws {
        try await wallet.set(views: [offer()])
        let host = host()

        await host.afterReceive(wallet)
        await host.afterReceive(wallet)

        let calls = await wallet.calls
        XCTAssertEqual(calls, ["accept 01"], "An accepted offer is not accepted twice")
        XCTAssertEqual(told.withLock { $0 }, try [.offersAccepted(counterparties: [counterparty().publicKey])], "or announced twice")
        let accepted = try await host.allowances()
        XCTAssertEqual(accepted.map { $0.status(at: Self.now) }, [.active])
        XCTAssertEqual(accepted.map(\.canEnd), [true], "The one paid can still end it")
    }

    func testWhileAllowancesAreOffNoOfferIsAcceptedAndNoAskOpens() async throws {
        try await wallet.set(views: [offer(), view(4, status: .proposed, proposedHere: false)])
        isEnabled.withLock { $0 = false }
        let host = host()

        await host.afterReceive(wallet)
        let off = await wallet.calls
        XCTAssertEqual(off, [])
        let hidden = try await host.proposalForPresentation()
        XCTAssertNil(hidden)

        isEnabled.withLock { $0 = true }
        await host.afterReceive(wallet)
        let calls = await wallet.calls
        XCTAssertEqual(calls, ["accept 01"])
        let proposal = try await host.proposalForPresentation()
        XCTAssertEqual(proposal?.record, Data([4]))
    }

    private actor Requests: PaykitFakeRequestReading {
        private(set) var reads = 0

        func requests() async throws -> OneTimeRequestList {
            reads += 1
            return answerRequests()
        }

        func answerRequests() -> OneTimeRequestList {
            OneTimeRequestList(entries: [], leftOut: 0, notLoaded: 0, complete: true)
        }
    }

    /// Paykit can have made part of the change before it failed, or have kept its message.
    func testAChangeThatFailsHasTheListsReadAnewAndIsTold() async throws {
        let failure = WalletError.NotSent(failure: PaykitFakeFailure(code: "not_now"))
        await wallet.failProposals(with: failure)
        await wallet.failChanges(with: failure)
        await wallet.failAccepts(with: failure)
        try await wallet.set(views: [view(1), offer(2)], resumeErrors: [Data([1]): failure])
        let paying = try XCTUnwrap(PaykitAllowance(view(1, status: .proposed, proposedHere: false)))
        let offered = try XCTUnwrap(PaykitAllowance(offer(2)))
        let (host, payer) = try (host(), counterparty().publicKey)
        let changes: [(name: String, failed: [Bool], make: () async throws -> Void)] = [
            // Its end is looked up in a read of its own.
            ("propose", [], { try await host.propose(to: payer, terms: Self.terms, limits: Self.limits, besides: [Data([1])]) }),
            ("accept to pay", [false], { try await host.accept(paying) }),
            ("accept an offer", [false], { try await host.accept(offered) }),
            ("decline", [false], { try await host.reject(paying) }),
            ("end", [false], { try await host.end(paying) }),
            ("resume and accept after a read", [true, true], { await host.afterReceive(self.wallet) }),
        ]
        for change in changes {
            failedCalls.withLock { $0 = [] }
            let requests = Requests()
            _ = try await PaykitWalletReads.shared.requests(of: requests)
            try? await change.make()
            _ = try await PaykitWalletReads.shared.requests(of: requests)
            let reads = await requests.reads
            XCTAssertEqual(reads, 2, change.name)
            XCTAssertEqual(failedCalls.withLock { $0 }, change.failed, change.name)
        }
        let calls = await wallet.calls
        XCTAssertEqual(calls, ["acceptExecutable 01 true", "accept 02", "reject 01", "end 01", "accept 02"])
    }

    func testAFailedOfferAcceptanceGoesAgainAfterTheNextReceiveAndIsAnnouncedOnce() async throws {
        try await wallet.set(views: [offer()])
        await wallet.failAccepts(with: WalletError.RetryLater(failure: PaykitFakeFailure(code: "not_now")))
        let host = host()

        await host.afterReceive(wallet)
        XCTAssertEqual(told.withLock { $0 }, [], "A failed accept is not announced")
        let status = try await host.allowances().first?.status(at: Self.now)
        XCTAssertEqual(status, .awaitingMyAnswer)

        await wallet.failAccepts(with: nil)
        await host.afterReceive(wallet)
        await host.afterReceive(wallet)

        let calls = await wallet.calls
        XCTAssertEqual(calls, ["accept 01", "accept 01"])
        XCTAssertEqual(told.withLock { $0 }, try [.offersAccepted(counterparties: [counterparty().publicKey])])
    }

    func testAFeedCancelledBeforeAcceptingAnswersNoOfferAndOneCancelledAfterwardsIsAnnouncedNextTime() async throws {
        try await wallet.set(views: [offer()])
        let host = host()
        await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            await host.afterReceive(wallet)
        }.value
        let none = await wallet.calls
        XCTAssertEqual(none, [], "No accept once the session ends")

        await wallet.cancelOnAccept()
        await Task { await host.afterReceive(wallet) }.value
        let calls = await wallet.calls
        XCTAssertEqual(calls, ["accept 01"])
        XCTAssertEqual(told.withLock { $0 }, [], "A sign-out or profile deletion in the middle announces nothing")

        await self.host().afterReceive(wallet)
        XCTAssertEqual(told.withLock { $0 }, try [.offersAccepted(counterparties: [counterparty().publicKey])])
    }

    func testAnOfferWhoseAcceptWasCutShortIsAnnouncedAfterARelaunchAndOnlyOnce() async throws {
        try await wallet.set(views: [offer()])
        await wallet.failAccepts(with: nil, afterwards: CancellationError())
        let url = stateFile.url
        // The app ends before the read after the accept.
        await wallet.failReadsAfterAccept()
        await host().afterReceive(wallet)
        XCTAssertEqual(told.withLock { $0 }, [])

        await wallet.failAccepts(with: nil)
        await wallet.restoreReads()
        let relaunched = host()
        await relaunched.afterReceive(wallet)
        await relaunched.afterReceive(wallet)

        let calls = await wallet.calls
        XCTAssertEqual(calls, ["accept 01"])
        XCTAssertEqual(told.withLock { $0 }, try [.offersAccepted(counterparties: [counterparty().publicKey])])
        XCTAssertEqual(try PaykitStateFile<PaykitAllowanceState>(url: url).load().unannouncedOffers, [])
    }

    func testAnAcceptedOfferPaykitCantReadForNowIsAnnouncedOnceItCan() async throws {
        try await wallet.set(views: [offer()])
        await wallet.failReadsAfterAccept()
        await host().afterReceive(wallet)
        await wallet.restoreReads()
        await wallet.leaveOut([Data([1])])
        let relaunched = host()
        await relaunched.afterReceive(wallet)
        XCTAssertEqual(told.withLock { $0 }, [])

        await wallet.leaveOut([])
        await relaunched.afterReceive(wallet)

        XCTAssertEqual(told.withLock { $0 }, try [.offersAccepted(counterparties: [counterparty().publicKey])])
    }

    /// The contact can have been blocked since.
    func testAnAskListedOnlyBeforeDoesNotOpenByItself() async throws {
        try await wallet.set(views: [view(4, status: .proposed, proposedHere: false)])
        let host = host()
        let listed = try await host.allowances()
        XCTAssertEqual(listed.map(\.record), [Data([4])])

        await wallet.leaveOut([Data([4])])
        let hidden = try await host.proposalForPresentation()
        XCTAssertNil(hidden)

        await wallet.leaveOut([])
        let proposal = try await host.proposalForPresentation()
        XCTAssertEqual(proposal?.record, Data([4]))
    }

    func testATappedAlertGetsTheAllowancesListedNowAndNoneOfAnEarlierList() async throws {
        try await wallet.set(views: [offer()])
        let host = host()
        var now = try await host.allowancesNow()
        XCTAssertEqual(now.entries.map(\.record), [Data([1])])
        XCTAssertTrue(now.isWhole)

        await wallet.leaveOut([Data([1])])
        now = try await host.allowancesNow()
        XCTAssertTrue(now.entries.isEmpty)
        XCTAssertFalse(now.isWhole)
        let shown = try await host.shownAllowancesAndPause().list
        XCTAssertEqual(shown.entries.map(\.record), [Data([1])], "The screens keep it")

        await wallet.leaveOut([])
        await wallet.set(isComplete: false)
        now = try await host.allowancesNow()
        XCTAssertEqual(now.entries.map(\.record), [Data([1])])
        XCTAssertFalse(now.isWhole)
    }

    func testAListThatIsntCompleteAcceptsNoOfferAndForgetsNone() async throws {
        try await wallet.set(views: [offer()])
        await wallet.set(isComplete: false)
        let host = host()
        await host.afterReceive(wallet)
        var calls = await wallet.calls
        XCTAssertEqual(calls, [])

        await wallet.set(isComplete: true)
        await wallet.failReadsAfterAccept()
        await host.afterReceive(wallet)
        await wallet.restoreReads()
        calls = await wallet.calls
        XCTAssertEqual(calls, ["accept 01"])

        await wallet.set(isComplete: false)
        await wallet.leaveOut([Data([1])])
        await host.afterReceive(wallet)
        XCTAssertEqual(told.withLock { $0 }, [])

        await wallet.set(isComplete: true)
        await wallet.leaveOut([])
        await host.afterReceive(wallet)
        XCTAssertEqual(told.withLock { $0 }, try [.offersAccepted(counterparties: [counterparty().publicKey])])
    }

    func testAnAcceptedOfferPaykitStillChecksIsAnnouncedOnceItCounts() async throws {
        try await wallet.set(views: [offer()])
        await wallet.setAcceptedStatus(.awaitingConflictCheck)
        let host = host()
        await host.afterReceive(wallet)
        XCTAssertEqual(told.withLock { $0 }, [], "It can still turn out to conflict")

        try await wallet.set(views: [view(1, role: .allowee, status: .accepted, proposedHere: false)])
        await host.afterReceive(wallet)
        await host.afterReceive(wallet)

        XCTAssertEqual(told.withLock { $0 }, try [.offersAccepted(counterparties: [counterparty().publicKey])])
    }

    func testAnOfferIsNotAnnouncedAgainWhenClearingItsMarkFails() async throws {
        try await wallet.set(views: [offer()])
        await wallet.failReadsAfterAccept()
        await host().afterReceive(wallet)
        await wallet.restoreReads()
        let relaunched = host()
        let folder = stateFile.url.deletingLastPathComponent()
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)

        await relaunched.afterReceive(wallet)
        await relaunched.afterReceive(wallet)
        XCTAssertEqual(told.withLock { $0 }, try [.offersAccepted(counterparties: [counterparty().publicKey])])

        relaunched.reset()
        await relaunched.afterReceive(wallet)
        XCTAssertEqual(told.withLock { $0 }.count, 2, "A new session announces an offer whose mark is still stored")

        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        await relaunched.afterReceive(wallet)
        XCTAssertEqual(told.withLock { $0 }.count, 2)
        XCTAssertEqual(try stateFile.load().unannouncedOffers, [], "The next read clears the mark that couldn't be cleared")
    }

    func testAnAskFromTheAlloweeAndProposalsSentOrAnsweredAreNeverAcceptedByThemselves() async throws {
        try await wallet.set(views: [
            view(1, role: .allower, status: .proposed, proposedHere: false),
            view(2, role: .allower, status: .proposed, proposedHere: true),
            view(3, role: .allowee, status: .proposed, proposedHere: true),
            view(4, role: .allowee, status: .rejected, proposedHere: false),
            view(5, role: .allowee, status: .ended, proposedHere: false),
        ])

        await host().afterReceive(wallet)

        let calls = await wallet.calls
        XCTAssertEqual(calls, [], "Whoever pays decides")
        XCTAssertEqual(told.withLock { $0 }, [])
    }

    func testWhileALedgerAlarmStandsAutomaticPaymentsShowAsUnavailable() async throws {
        try await wallet.set(views: [view(1, consented: true), view(2, confirmationNeeded: true)])
        await wallet.set(resumes: [Data([2]): resumeOffer(2)])
        let allowances = host()
        await allowances.readLedgerAlarm(wallet)
        let before = try await allowances.pausedPayments()
        XCTAssertEqual(before?.pause, .needsConfirmation)

        let raised = expectation(forNotification: PaykitWalletAllowances.changedNotification, object: nil)
        await wallet.set(alarm: .rollback(reason: "fork"))
        await allowances.readLedgerAlarm(wallet)
        await fulfillment(of: [raised], timeout: 1)
        let paused = try await allowances.pausedPayments()
        XCTAssertEqual(paused?.pause, .unavailable)
        XCTAssertEqual(paused?.pause.canResume, false)

        await wallet.set(alarm: nil)
        await allowances.readLedgerAlarm(wallet)
        let after = try await allowances.pausedPayments()
        XCTAssertEqual(after?.pause, .needsConfirmation)
    }

    @MainActor func testEachAllowanceShowsThePaidTotalPaykitKeepsAndNeverAZeroForAnUnknownOne() async throws {
        try await wallet.set(views: [
            view(1, paidSats: 2200), view(2, status: .ended, paidSats: 40), view(3), view(4, paidSats: nil),
        ])

        let paid = try await host().allowances().map(\.autoPaidSats)

        XCTAssertEqual(paid, [2200, 40, 0, nil])
        XCTAssertEqual(AllowanceAmountText.fiat(sats: nil, currency: CurrencyViewModel()), "—")
    }

    func testWhatIsOpenWhenAnAllowanceIsAcceptedOrResumedStaysTheUsers() async throws {
        let held = try view(3, confirmationNeeded: true)
        let other = try OneTimeWallet(views: [held], payee: counterparty().bytes)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("automatic-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let file = PaykitStateFile<PaykitAutomaticPaymentState>(url: url)
        let automaticPayments = PaykitAutomaticPayments(
            wallet: { other }, file: file, journal: PaykitMethodJournal(store: journalStore), isListedDeleted: { _ in false }
        )
        let host = PaykitWalletAllowances(
            wallet: { [wallet] in wallet }, state: stateFile,
            automaticPayments: automaticPayments, tell: { _ in }, storeChanged: {}
        )
        let proposal = try XCTUnwrap(PaykitAllowance(view(2, status: .proposed, proposedHere: false)))
        let open = try await Set(other.requests().entries.map(\.id.key))

        try await host.accept(XCTUnwrap(PaykitAllowance(view(1, role: .allowee, status: .proposed, proposedHere: false))))
        XCTAssertEqual(try file.load().manualRequests, [], "Nothing is paid under an offer")
        try await host.accept(proposal)
        XCTAssertEqual(try file.load().manualRequests, open)

        try FileManager.default.removeItem(at: url)
        await wallet.set(views: [held])
        try await resume(host)
        XCTAssertEqual(try file.load().manualRequests, open)
        XCTAssertEqual(try file.load().stoppedAllowances, [held.record.hex])

        let heard = await wallet.calls
        let answers: [() async throws -> Void] = [
            { try await host.accept(proposal) }, { try await self.resume(host) },
        ]
        for canRead in [true, false] {
            if canRead {
                try Data("not a state".utf8).write(to: url)
            } else {
                try FileManager.default.removeItem(at: url)
                other.failsReads.withLock { $0 = true }
            }
            for answer in answers {
                do {
                    try await answer()
                    XCTFail("A yes whose open requests can't be kept is no yes")
                } catch {}
            }
        }
        let calls = await wallet.calls
        XCTAssertEqual(calls, heard)
    }

    func testWhatWaitsIsPaidOnceAnAllowanceChanged() async throws {
        let paying = try OneTimeWallet(views: [view(1, consented: true)], payee: counterparty().bytes)
        let answered = try XCTUnwrap(PaykitAllowance(view(2, status: .proposed, proposedHere: false)))
        let changes: [(name: String, change: @Sendable (PaykitWalletAllowances) async throws -> Void)] = [
            ("accepted", { try await $0.accept(answered) }),
            ("resumed", { try await $0.resumeAutomaticPayments(PaykitPausedPayments(pause: .needsConfirmation)) }),
            ("ended", { try await $0.end(answered) }),
        ]
        for (name, change) in changes {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).json")
            addTeardownBlock { try? FileManager.default.removeItem(at: url) }
            let file = PaykitStateFile<PaykitAutomaticPaymentState>(url: url)
            try file.mutate { $0.startedAtMs = [Data([1]).hex: 1] }
            let canPay = OSAllocatedUnfairLock(initialState: false)
            let paid = expectation(description: name)
            let automaticPayments = PaykitAutomaticPayments(
                wallet: { paying }, file: file, journal: PaykitMethodJournal(store: journalStore), isEnabled: { true },
                isAppActive: { true }, isSignedIn: { true }, canPay: { _ in canPay.withLock { $0 } }, isListedDeleted: { _ in false },
                pay: { _, _, _, _ in
                    paid.fulfill()
                    return .refused(code: "payment_refused")
                }, tell: { _ in }
            )
            await automaticPayments.afterReceive(paying, isReconciled: true).value
            canPay.withLock { $0 = true }

            try await change(PaykitWalletAllowances(
                wallet: { [wallet] in wallet }, state: stateFile, automaticPayments: automaticPayments, tell: { _ in }, storeChanged: {}
            ))

            await fulfillment(of: [paid], timeout: 5)
        }
    }

    func testWhatAContactAsksForWhileTheAcceptanceIsSentIsntLeftToTheUser() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("automatic-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let file = PaykitStateFile<PaykitAutomaticPaymentState>(url: url)
        let host = PaykitWalletAllowances(
            wallet: { [wallet] in wallet }, state: stateFile,
            automaticPayments: PaykitAutomaticPayments(
                wallet: { [wallet = wallet!] in await wallet.calls.isEmpty ? nil : OneTimeWallet() }, file: file,
                journal: PaykitMethodJournal(store: journalStore), isListedDeleted: { _ in false }
            ),
            tell: { _ in }, storeChanged: {}
        )

        try await host.accept(XCTUnwrap(PaykitAllowance(view(1, status: .proposed, proposedHere: false))))

        XCTAssertEqual(try file.load().manualRequests, [])
    }

    // MARK: Ended here

    /// The Allowances and the automatic payments as the app has them, with one open request and `views` in Paykit. Made again on the
    /// same `file`, they are the app after a restart.
    private func app(
        _ views: [AllowanceView], file: PaykitStateFile<PaykitAutomaticPaymentState>,
        pay: @escaping PaykitAutomaticPayments.Pay = { _, _, _, _ in .refused(code: "payment_refused") }
    ) async throws -> (host: PaykitWalletAllowances, automatic: PaykitAutomaticPayments, wallet: OneTimeWallet) {
        let paying = try OneTimeWallet(views: views, payee: counterparty().bytes)
        await wallet.set(views: views)
        let automatic = PaykitAutomaticPayments(
            wallet: { paying }, file: file, journal: PaykitMethodJournal(store: journalStore), isEnabled: { true },
            isAppActive: { true }, isSignedIn: { true }, canPay: { _ in true }, isListedDeleted: { _ in false }, pay: pay, tell: { _ in }
        )
        let host = PaykitWalletAllowances(
            wallet: { [wallet] in wallet }, state: stateFile, automaticPayments: automatic, tell: { _ in }, storeChanged: {}, callFailed: { _, _ in }
        )
        return (host, automatic, paying)
    }

    /// Allowance 1 has paid since before the request was made.
    private func automaticFile() throws -> PaykitStateFile<PaykitAutomaticPaymentState> {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("automatic-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let file = PaykitStateFile<PaykitAutomaticPaymentState>(url: url)
        try file.mutate { $0.startedAtMs = [Data([1]).hex: 1] }
        return file
    }

    func testAnAllowanceTheUserEndsStaysEndedAfterARestart() async throws {
        // Accepted from the start, or a proposal the user withdrew and the contact accepted all the same.
        for status in [AllowanceStatus.accepted, .proposed] {
            await wallet.reset()
            let file = try automaticFile()
            let first = try await app([view(1, status: status, consented: true)], file: file)
            // The app closes before Paykit has the end.
            await wallet.failChanges(with: WalletError.Closed)
            try await first.host.end(XCTUnwrap(PaykitAllowance(view(1, status: status))))
            await wallet.failChanges(with: nil)

            let paid = OSAllocatedUnfairLock(initialState: 0)
            let restarted = try await app([view(1, consented: true)], file: file) { _, _, _, _ in
                paid.withLock { $0 += 1 }
                return .refused(code: "payment_refused")
            }
            await restarted.automatic.afterReceive(restarted.wallet, isReconciled: true).value
            var listed = try await restarted.host.allowances()
            XCTAssertEqual(paid.withLock { $0 }, 0, "\(status)")
            XCTAssertEqual(listed.map { $0.status(at: Self.now) }, [.ended], "\(status)")
            XCTAssertEqual(listed.map(\.canEnd), [false], "\(status)")

            await restarted.host.afterReceive(wallet)
            var calls = await wallet.calls
            XCTAssertEqual(calls, ["end 01", "end 01"], "\(status): Paykit is asked again")
            let resumed = await wallet.resumed
            XCTAssertEqual(resumed, [], "\(status)")

            try await wallet.set(views: [view(1, status: .ended)])
            await restarted.host.afterReceive(wallet)
            await restarted.host.afterReceive(wallet)
            calls = await wallet.calls
            XCTAssertEqual(calls.count, 2, "\(status): only until Paykit lists it as ended")
            listed = try await restarted.host.allowances()
            XCTAssertEqual(listed.map { $0.status(at: Self.now) }, [.ended], "\(status)")
        }
    }

    func testAPaymentBeingPreparedStopsAsTheUserEndsItsAllowance() async throws {
        let ended = try XCTUnwrap(PaykitAllowance(view(1)))
        let checks = OSAllocatedUnfairLock(initialState: [Bool]())
        let ending = OSAllocatedUnfairLock<PaykitWalletAllowances?>(initialState: nil)
        let app = try await app([view(1, consented: true)], file: automaticFile()) { [wallet] _, _, _, isDue in
            guard checks.withLock({ $0.isEmpty }) else { return .refused(code: "payment_refused") }
            let before = await isDue()
            await wallet?.setWhileEnding {
                let during = await isDue()
                checks.withLock { $0 += [before, during] }
            }
            _ = try? await ending.withLock { $0 }?.end(ended)
            return nil
        }
        ending.withLock { $0 = app.host }

        await app.automatic.afterReceive(app.wallet, isReconciled: true).value

        XCTAssertEqual(checks.withLock { $0 }, [true, false], "Also before Paykit has the end")
        ending.withLock { $0 = nil }
    }

    func testAnAllowanceStaysEndedWhereItsEndMayHaveGoneThroughAndIsUsableAgainOtherwise() async throws {
        let failure = PaykitFakeFailure(code: "not_now")
        let ends: [(error: Error, status: PaykitAllowance.Status)] = [
            (WalletError.NotSent(failure: failure), .active), (WalletError.RetryLater(failure: failure), .active),
            (WalletError.RetryLater(failure: PaykitFakeFailure(code: "not_now", keptBatch: Data([1]))), .ended),
            (WalletError.OutcomeUnknown(failure: failure), .ended), (WalletError.Storage(failure: .Unavailable), .ended),
            (WalletError.Closed, .ended), (CancellationError(), .ended),
        ]
        for (error, status) in ends {
            let app = try await app([view(1, confirmationNeeded: true)], file: automaticFile())
            await wallet.set(resumes: [Data([1]): resumeOffer(1)])
            let seen = try await app.host.pausedPayments()
            await wallet.failChanges(with: error)

            var isToldOf = false
            do { try await app.host.end(XCTUnwrap(PaykitAllowance(view(1)))) } catch { isToldOf = true }

            let listed = try await app.host.allowances()
            XCTAssertEqual(listed.map { $0.status(at: Self.now) }, [status], "\(error)")
            XCTAssertEqual(isToldOf, status == .active, "\(error): one that shows as ended goes on by itself")
            let paused = try await app.host.pausedPayments()
            XCTAssertEqual(paused == nil, status == .ended, "\(error)")
            try await app.host.resumeAutomaticPayments(XCTUnwrap(seen))
            let calls = await wallet.calls
            XCTAssertEqual(calls, status == .ended ? ["end 01"] : ["end 01", "resume true"], "\(error)")
            await wallet.reset()
        }
    }

    /// It can pay until Paykit has the end.
    func testTheUserIsToldThatAnAllowanceUnderWhichAnotherAppPaysMayNotHaveEnded() async throws {
        for (role, isTold) in [(AllowanceRole.allower, true), (.allowee, false)] {
            await wallet.reset()
            var view = try view(1, role: role)
            view.executorAppId = Data([8])
            let app = try await app([view], file: automaticFile())
            let listed = try await app.host.allowances()
            await wallet.failChanges(with: WalletError.OutcomeUnknown(failure: PaykitFakeFailure(code: "transport_no_answer")))

            var isToldOf = false
            do { try await app.host.end(XCTUnwrap(listed.first)) } catch WalletError.OutcomeUnknown { isToldOf = true }

            XCTAssertEqual(isToldOf, isTold, "\(role)")
            var shown = try await app.host.allowances()
            XCTAssertEqual(shown, try isTold ? listed : [XCTUnwrap(PaykitAllowance(ended(view)))], "\(role)")
            XCTAssertEqual(shown.map(\.canEnd), [isTold], "\(role)")
            await wallet.failChanges(with: nil)
            await app.host.afterReceive(wallet)
            let calls = await wallet.calls
            XCTAssertEqual(calls, ["end 01", "end 01"], "\(role): Bitkit goes on ending it")

            await wallet.set(views: [ended(view)])
            await app.host.afterReceive(wallet)
            shown = try await app.host.allowances()
            XCTAssertEqual(shown.map { $0.status(at: Self.now) }, [.ended], "\(role)")
            XCTAssertEqual(app.automatic.endingAllowances, [], "\(role)")
        }
    }

    func testTheUserCanEndAnAllowanceUnderWhichAnotherAppPaysOnceMore() async throws {
        let notSent = WalletError.RetryLater(failure: PaykitFakeFailure(code: "transport"))
        let noAnswer = WalletError.OutcomeUnknown(failure: PaykitFakeFailure(code: "transport_no_answer"))
        for second in [notSent, noAnswer, nil] {
            await wallet.reset()
            // As once this wallet was restored.
            var view = try view(1, confirmationNeeded: true)
            view.executorAppId = Data([8])
            let app = try await app([view], file: automaticFile())
            await wallet.set(resumes: [Data([1]): resumeOffer(1)])
            var paused = try await app.host.pausedPayments()
            XCTAssertNotNil(paused)

            for error in [noAnswer, second] {
                let listed = try await app.host.allowances()
                XCTAssertEqual(listed.map { $0.status(at: Self.now) }, [.active], "\(String(describing: second))")
                XCTAssertEqual(listed.map(\.canEnd), [true], "\(String(describing: second))")
                await wallet.failChanges(with: error)
                var isToldOf = false
                do { try await app.host.end(XCTUnwrap(listed.first)) } catch is WalletError { isToldOf = true }
                XCTAssertEqual(isToldOf, error != nil, "\(String(describing: second))")
                XCTAssertEqual(
                    app.automatic.endingAllowances,
                    ["01"],
                    "\(String(describing: second)): one note, also where only one may have gone out"
                )
                paused = try await app.host.pausedPayments()
                XCTAssertNil(paused, "There is nothing to resume of it")
            }

            await wallet.failChanges(with: nil)
            await app.host.afterReceive(wallet)
            let calls = await wallet.calls
            XCTAssertEqual(calls, ["end 01", "end 01", "end 01"], "\(String(describing: second))")
        }
    }

    /// Paykit keeps the end before it sends it, so its list says what came of a call that failed.
    func testAnEndThatFailedAfterPaykitKeptItIsNoErrorToTheUser() async throws {
        let errors: [Error] = [
            WalletError.RetryLater(failure: PaykitFakeFailure(code: "transport")),
            WalletError.OutcomeUnknown(failure: PaykitFakeFailure(code: "transport_no_answer")), CancellationError(),
        ]
        for (payer, role, executor, isUsable) in [
            ("another app", AllowanceRole.allower, Data([8]), true), ("this wallet", .allower, Data([7]), false),
            ("the contact", .allowee, Data([9]), false),
        ] {
            for error in errors {
                await wallet.reset()
                var view = try view(1, role: role)
                view.executorAppId = executor
                view.acceptanceCreatedAtMs = 1
                let app = try await app([view], file: automaticFile())
                let listed = try await app.host.allowances()
                var kept = ended(view)
                kept.endNotRecorded = true
                await wallet.failChanges(with: error)
                await wallet.setWhileEnding { [wallet, kept] in await wallet?.set(views: [kept]) }

                try await app.host.end(XCTUnwrap(listed.first))

                let shown = try await app.host.allowances()
                XCTAssertEqual(shown.map(\.canEnd), [isUsable], "\(payer): \(error)")
                await app.host.afterReceive(wallet)
                let calls = await wallet.calls
                XCTAssertEqual(calls, ["end 01"], "\(payer): \(error): Paykit goes on with it by itself")
                XCTAssertEqual(app.automatic.endingAllowances, [], "\(payer): \(error)")
            }
        }
    }

    /// Paykit keeps an end that got no answer and records it later, without an error.
    func testAnAllowanceWhoseEndPaykitOnlyKeptStaysAsItWasWhereAnotherAppPays() async throws {
        for (payer, role, executor, isShownEnded) in [
            ("another app", AllowanceRole.allower, Data([8]), false), ("this wallet", .allower, Data([7]), true),
            ("the contact", .allowee, Data([9]), true),
        ] {
            await wallet.reset()
            var view = try view(1, role: role)
            view.executorAppId = executor
            view.acceptanceCreatedAtMs = 1
            let app = try await app([view], file: automaticFile())
            let listed = try await app.host.allowances()

            try await app.host.end(XCTUnwrap(listed.first))
            var kept = ended(view)
            kept.endNotRecorded = true
            await wallet.set(views: [kept])
            await app.host.afterReceive(wallet)

            var shown = try await app.host.allowances()
            XCTAssertEqual(app.automatic.endingAllowances, [], "\(payer): Paykit goes on ending it")
            XCTAssertEqual(shown, try isShownEnded ? [XCTUnwrap(PaykitAllowance(kept))] : listed, payer)
            XCTAssertEqual(shown.map(\.canEnd), [!isShownEnded], payer)

            await wallet.set(views: [ended(view)])
            shown = try await app.host.allowances()
            XCTAssertEqual(shown.map { $0.status(at: Self.now) }, [.ended], payer)
        }
    }

    /// Paykit answers also when it only kept the end, and an end that failed can go out later. Only its list says that one is recorded.
    @MainActor
    func testTheUserHearsThatAnEndIsntConfirmedYetUnlessItIs() async throws {
        let noAnswer = WalletError.OutcomeUnknown(failure: PaykitFakeFailure(code: "transport_no_answer"))
        let (accepted, offer) = try (view(1), view(1, status: .proposed))
        var kept = ended(accepted)
        kept.endNotRecorded = true
        // What Paykit lists after the call, nil where it can't be read.
        let cases: [(name: String, before: AllowanceView, after: [AllowanceView]?, isWhole: Bool, error: Error?, isTold: Bool)] = [
            ("recorded", accepted, [ended(accepted)], true, nil, false), ("only kept", accepted, [kept], true, nil, true),
            ("not ended", accepted, [accepted], true, nil, true), ("not listed", accepted, [], true, nil, true),
            ("not readable", accepted, nil, true, nil, true), ("kept before the error", accepted, [kept], true, noAnswer, true),
            ("not kept before the error", accepted, [accepted], true, noAnswer, true),
            ("recorded before the error", accepted, [ended(accepted)], true, noAnswer, false),
            ("an offer taken back", offer, [], true, nil, false), ("an offer still there", offer, [offer], true, nil, true),
            ("an offer missing in a part of the list", offer, [], false, nil, true),
        ]
        for (name, before, after, isWhole, error, isTold) in cases {
            await wallet.reset()
            await wallet.restoreReads()
            await wallet.set(isComplete: true)
            var before = before
            before.executorAppId = Data([7])
            let app = try await app([before], file: automaticFile())
            let underWay = PaykitActionsUnderWay()
            let model = PaykitAllowancesModel(host: app.host, underWay: underWay)
            await model.load()
            let shown = try XCTUnwrap(model.entries.first)
            await wallet.failChanges(with: error)
            await wallet.setWhileEnding { [wallet] in
                await wallet?.set(isComplete: isWhole)
                if let after {
                    await wallet?.set(views: after)
                } else {
                    await wallet?.failReads(after: 0, with: .Closed)
                }
            }
            var tells: [Bool] = []

            try await model.end(shown) { tells.append(underWay.tellsUnconfirmed(.allowance(shown.record))) }

            XCTAssertEqual(tells, isTold ? [true] : [], name)
        }
    }

    /// The end can have been kept, and the other app pays under it until the next read of the feed sends it.
    @MainActor
    func testAnAllowanceAnotherAppPaysUnderCanBeEndedOnceMoreAsSoonAsItsListIsRead() async throws {
        for (payer, executor, isUsable) in [("another app", Data([8]), true), ("this wallet", Data([7]), false)] {
            await wallet.reset()
            var view = try view(1)
            view.executorAppId = executor
            view.acceptanceCreatedAtMs = 1
            let app = try await app([view], file: automaticFile())
            var feedReads = 0
            let underWay = PaykitActionsUnderWay { feedReads += 1 }
            let model = PaykitAllowancesModel(host: app.host, underWay: underWay)
            await model.load()
            let shown = try XCTUnwrap(model.entries.first)
            let subject = PaykitActionsUnderWay.Subject.allowance(shown.record)
            await wallet.setWhileEnding { @MainActor in XCTAssertEqual(underWay.action(on: subject), .end, payer) }

            try await model.end(shown)

            XCTAssertEqual(feedReads, isUsable ? 1 : 0, "\(payer): Asked for at once")
            XCTAssertEqual(underWay.action(on: subject), nil, "\(payer): Before that read is over")
            XCTAssertEqual(model.entries.map(\.canEnd), [isUsable], payer)
            if isUsable {
                try await model.end(XCTUnwrap(model.entries.first))
                let ends = await wallet.calls.filter { $0.hasPrefix("end") }.count
                XCTAssertEqual(ends, 2, "Paykit is asked again")
                XCTAssertEqual(feedReads, 2)
            }
        }
    }

    func testAFailedEndLeavesEarlierRequestsToTheUserEvenWhenTheEndCouldNotBeSaved() async throws {
        let file = try automaticFile()
        let allowance = try view(1, consented: true)
        let first = try await app([allowance], file: file)
        let kept = try Data(contentsOf: file.url)
        try Data("not a state".utf8).write(to: file.url)
        await wallet.setWhileEnding { [url = file.url] in try? kept.write(to: url) }
        await wallet.failChanges(with: WalletError.RetryLater(failure: PaykitFakeFailure(code: "transport")))

        do {
            try await first.host.end(XCTUnwrap(PaykitAllowance(allowance)))
            XCTFail("The user is told")
        } catch WalletError.RetryLater {}

        XCTAssertEqual(try file.load().stoppedAllowances, [allowance.record.hex])
        let restarted = try await app([allowance], file: file) { _, _, _, _ in
            XCTFail("The open request predates the failed end")
            return .refused(code: "payment_refused")
        }
        await restarted.automatic.afterReceive(restarted.wallet, isReconciled: true).value
    }

    func testTheFirstEndIsKeptWhereASecondOneFailsWhileWhichOnesTheUserEndedCantBeRead() async throws {
        let file = try automaticFile()
        var view = try view(1)
        view.executorAppId = Data([8])
        let app = try await app([view], file: file)
        let listed = try await app.host.allowances()
        let allowance = try XCTUnwrap(listed.first)
        await wallet.failChanges(with: WalletError.OutcomeUnknown(failure: PaykitFakeFailure(code: "transport_no_answer")))
        do { try await app.host.end(allowance) } catch WalletError.OutcomeUnknown {}

        let kept = try Data(contentsOf: file.url)
        try Data("not a state".utf8).write(to: file.url)
        await wallet.setWhileEnding { [url = file.url] in try? kept.write(to: url) }
        await wallet.failChanges(with: WalletError.RetryLater(failure: PaykitFakeFailure(code: "transport")))
        do {
            try await app.host.end(allowance)
            XCTFail("The user is told")
        } catch WalletError.RetryLater {}

        XCTAssertEqual(app.automatic.endingAllowances, ["01"])
    }

    private func ended(_ view: AllowanceView) -> AllowanceView {
        var ended = view
        ended.status = .ended
        return ended
    }

    func testAnAllowanceEndsThoughThePhoneCantKeepThatTheUserEndedIt() async throws {
        let file = try automaticFile()
        try Data("not a state".utf8).write(to: file.url)
        let app = try await app([view(1)], file: file)

        try await app.host.end(XCTUnwrap(PaykitAllowance(view(1))))

        let calls = await wallet.calls
        XCTAssertEqual(calls, ["end 01"])

        await wallet.failChanges(with: WalletError.OutcomeUnknown(failure: PaykitFakeFailure(code: "transport_no_answer")))
        do {
            try await app.host.end(XCTUnwrap(PaykitAllowance(view(1))))
            XCTFail("Nothing ends it again")
        } catch WalletError.OutcomeUnknown {}
    }

    func testNoAllowanceResumesWhileWhichOnesTheUserEndedCantBeRead() async throws {
        let file = try automaticFile()
        let app = try await app([view(1), view(2)], file: file)
        app.automatic.noteEnd(of: Data([1]))
        let kept = try Data(contentsOf: file.url)
        try Data("not a state".utf8).write(to: file.url)

        await app.host.afterReceive(wallet)
        var resumed = await wallet.resumed
        XCTAssertEqual(resumed, [])

        try kept.write(to: file.url)
        await app.host.afterReceive(wallet)
        resumed = await wallet.resumed
        XCTAssertEqual(resumed, [Data([2])])
    }

    func testAnAllowanceTheUserEndsWhileAnotherOneIsResumedIsNotResumed() async throws {
        let app = try await app([view(1), view(2), view(3)], file: automaticFile())
        await wallet.set(whileResuming: { app.automatic.noteEnd(of: Data([2])) })

        await app.host.afterReceive(wallet)

        let resumed = await wallet.resumed
        XCTAssertEqual(resumed, [Data([1]), Data([3])])
    }

    func testAnAllowanceStartsAnewOnceItIsResumed() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("automatic-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let resumed = try OneTimeWallet(views: [view(1), view(2)], payee: counterparty().bytes)
        let file = PaykitStateFile<PaykitAutomaticPaymentState>(url: url)
        try file.mutate { $0.startedAtMs = [Data([1]).hex: 1, Data([2]).hex: 1] }
        let automaticPayments = PaykitAutomaticPayments(
            wallet: { resumed }, file: file, journal: PaykitMethodJournal(store: journalStore), isListedDeleted: { _ in false }
        )
        let host = PaykitWalletAllowances(
            wallet: { [wallet] in wallet }, state: stateFile, automaticPayments: automaticPayments, tell: { _ in }, storeChanged: {}
        )
        try await wallet.set(views: [view(1, confirmationNeeded: true), view(2)])
        await wallet.set(resumes: [Data([1]): resumeOffer(1)])

        let before = Date().paykitMs
        try await resume(host)
        await automaticPayments.afterReceive(resumed, isReconciled: true, awaitingRead: automaticPayments.awaitingRead).value

        let startedAtMs = try file.load().startedAtMs
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(startedAtMs[Data([1]).hex]), before)
        XCTAssertEqual(startedAtMs[Data([2]).hex], 1, "This one wasn't paused")
    }

    func testARequestUnderAnAllowanceThatPaysNothingAnyMoreOpensLikeAnyOther() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("automatic-\(UUID().uuidString).json")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let paying = try OneTimeWallet(views: [view(1)], payee: counterparty().bytes)
        let file = PaykitStateFile<PaykitAutomaticPaymentState>(url: url)
        try file.mutate { $0.startedAtMs = [Data([1]).hex: 1] }
        let automaticPayments = PaykitAutomaticPayments(
            wallet: { paying }, file: file, journal: PaykitMethodJournal(store: journalStore), isListedDeleted: { _ in false }
        )
        let host = PaykitWalletAllowances(
            wallet: { [wallet] in wallet }, state: stateFile, automaticPayments: automaticPayments, tell: { _ in }, storeChanged: {}
        )
        let requests = try await paying.requests().entries
        let before = await automaticPayments.covered(among: requests)
        XCTAssertEqual(before, .init(waiting: Set(requests.map(\.id))), "It waits for the Allowance's first grant")

        let notResumed = WalletError.NeedsUser(failure: PaykitFakeFailure(code: "allowance_not_resumed_after_restore"))
        try await wallet.set(views: [view(1)], resumeErrors: [Data([1]): notResumed])
        await host.afterReceive(wallet)

        let after = await automaticPayments.covered(among: requests)
        XCTAssertEqual(after, .init())
    }

    /// One open request, and no Allowance unless it is given one.
    private final class OneTimeWallet: PaykitAutomaticPaymentsWallet, PaykitFakeRequestReading, @unchecked Sendable {
        private let views: [AllowanceView]
        private let payee: Data
        let failsReads = OSAllocatedUnfairLock(initialState: false)

        init(views: [AllowanceView] = [], payee: Data = Data(repeating: 1, count: 32)) {
            self.views = views
            self.payee = payee
        }

        func allowances() async throws -> AllowanceList {
            AllowanceList(entries: views, leftOut: 0, neverOpen: 0, complete: true)
        }

        func appId() async throws -> Data {
            Data([7])
        }

        func keptPeer(peer _: Data) async throws -> KeptPeer {
            .kept
        }

        func hasUnjudgedMessageFrom(counterparty _: Data) async throws -> Bool {
            false
        }

        func allowList() async throws -> AllowList {
            AllowList(peers: [AllowedPeer(pubky: payee, kept: true, reply: nil)], deny: [], flagged: [], inviteCodes: [])
        }

        func requests() async throws -> OneTimeRequestList {
            try await answerRequests()
        }

        func answerRequests() async throws -> OneTimeRequestList {
            if failsReads.withLock({ $0 }) {
                throw WalletError.RetryLater(failure: PaykitFakeFailure(code: "not_now"))
            }
            return OneTimeRequestList(entries: [OneTimeRequest(
                id: RequestId(payee: payee, requestHash: Data(repeating: 2, count: 32)), record: Data([3]),
                amount: PaykitBitcoin.amount(sats: 1500), paymentReference: "Coffee", label: nil, proposalExpiresAtMs: nil, status: .open,
                held: nil, manualOnly: false, divergent: false, receipt: nil
            )], leftOut: 0, notLoaded: 0, complete: true)
        }
    }

    func testAnAllowanceThisWalletWouldPayUnderIsListedOnlyWithLimitsBitkitCanShow() throws {
        let own = PaykitWalletAllowances.terms(perPaymentSats: 5000, monthlySats: 50000)
        XCTAssertNotNil(PaykitAllowance.bitkitLimits(own))

        var daily = own
        daily.periodLimits = [PeriodLimit(
            amountLimit: PaykitBitcoin.amount(sats: 50000), paymentCountLimit: nil, period: .anchored(
                every: 1,
                unit: "day",
                anchor: AllowanceTerms.bitkitMonthAnchor
            )
        )]
        var otherMonths = own
        otherMonths.periodLimits[0].period = .anchored(every: 1, unit: "month", anchor: "2025-01-15T00:00:00Z")
        var lifetime = own
        lifetime.lifetimeAmountLimit = PaykitBitcoin.amount(sats: 1)
        var counted = own
        counted.periodLimits[0].paymentCountLimit = 3
        var usdt = own
        usdt.asset = PaykitUsdt.asset
        var minimum = own
        minimum.perPaymentAmount?.minimum = PaykitBitcoin.amount(sats: 100)
        var later = own
        later.activeFrom = "2030-01-01T00:00:00Z"
        var expiring = own
        expiring.expiresAt = "2030-01-01T00:00:00Z"
        var narrowed = own
        narrowed.allowedPaymentEndpointIdentifiers = [PaykitBitcoin.lightningBolt11]
        for terms in [daily, otherMonths, lifetime, counted, usdt, minimum, later, expiring, narrowed] {
            XCTAssertNil(PaykitAllowance.bitkitLimits(terms))
        }

        XCTAssertNotNil(try PaykitAllowance(view(1)))
        for terms in [daily, lifetime, expiring, usdt, nil] {
            var other = try view(1)
            other.terms = terms
            XCTAssertNil(PaykitAllowance(other))
        }
        XCTAssertNil(try PaykitAllowance(view(1, role: .other)))

        var paidByThem = try view(1, role: .allowee)
        paidByThem.terms = daily
        let allowance = try XCTUnwrap(PaykitAllowance(paidByThem), "Whoever pays set its limits, and it costs this wallet nothing")
        XCTAssertNil(allowance.monthlyLimitSats, "A daily limit is never shown as a monthly one")
        paidByThem.terms = usdt
        XCTAssertNil(PaykitAllowance(paidByThem))
    }

    func testNothingIsAnsweredResumedOrConfirmedUnderAnAllowanceThatIsNotListed() async throws {
        var asked = try view(1, status: .proposed, proposedHere: false)
        asked.terms?.lifetimeAmountLimit = PaykitBitcoin.amount(sats: 1)
        var offered = try view(2, role: .allowee, status: .proposed, proposedHere: false)
        offered.terms?.asset = PaykitUsdt.asset
        var accepted = try view(3)
        accepted.terms = asked.terms
        var held = try view(4, confirmationNeeded: true)
        held.terms = asked.terms
        var restored = try view(5)
        restored.terms = asked.terms
        restored.resumeNeeded = true
        await wallet.set(views: [asked, offered, accepted, held, restored])
        await wallet.set(resumes: [Data([4]): resumeOffer(4), Data([5]): resumeOffer(5)])
        let host = host()

        await host.afterReceive(wallet)
        try await host.resumeAutomaticPayments(PaykitPausedPayments(pause: .needsConfirmation, offers: [
            (held.record, .confirm(held.hold)), (restored.record, .resume(AllowanceResumeToken(noPointer: .init()))),
        ]))

        let calls = await wallet.calls
        XCTAssertEqual(calls, [])
        let resumed = await wallet.resumed
        XCTAssertEqual(resumed, [])
        XCTAssertEqual(told.withLock { $0 }, [])
        let listed = try await host.allowances()
        XCTAssertEqual(listed, [])
        let presented = try await host.proposalForPresentation()
        XCTAssertNil(presented)
        let paused = try await host.pausedPayments()
        XCTAssertNil(paused)
    }

    // MARK: Paused automatic payments

    private func resumeOffer(
        _ record: UInt8,
        confirmsAllowance: Bool = true,
        token: AllowanceResumeToken = AllowanceResumeToken(noPointer: .init())
    ) -> AllowanceResume {
        .offered(offer: AllowanceResumeOffer(
            record: Data([record]), usage: AllowanceUsage(lifetime: "0", periods: [], reserved: 0, spent: 0, released: 0),
            confirmsAllowance: confirmsAllowance, token: token
        ))
    }

    func testAutomaticPaymentsArePausedOnlyForAnActiveAllowanceThisWalletPaysUnder() async throws {
        var unsupported = try view(5, confirmationNeeded: true)
        unsupported.terms?.lifetimeAmountLimit = PaykitBitcoin.amount(sats: 1)
        try await wallet.set(views: [
            view(1),
            view(2, role: .allowee, confirmationNeeded: true),
            view(3, status: .proposed, confirmationNeeded: true),
            view(4, status: .ended, confirmationNeeded: true),
            unsupported,
        ])
        let none = try await host().pausedPayments()
        XCTAssertNil(none)

        try await wallet.set(views: [view(1), view(6, confirmationNeeded: true)])
        let paused = try await host().pausedPayments()
        XCTAssertEqual(paused?.pause, .needsConfirmation)
    }

    func testAPauseWithoutAWayToResumeIsUnavailableAndOneThatCanBeResumedComesFirst() async throws {
        try await wallet.set(views: [view(1, confirmationNeeded: true)])
        await wallet.set(resumes: [Data([1]): .notOffered(reason: .noLastingLookups)])
        let paused = try await host().pausedPayments()
        XCTAssertEqual(paused?.pause, .unavailable)
        XCTAssertEqual(paused?.pause.canResume, false)

        try await wallet.set(views: [view(1, confirmationNeeded: true), view(2, confirmationNeeded: true)])
        await wallet.set(resumes: [Data([1]): .notOffered(reason: .noLastingLookups), Data([2]): resumeOffer(2)])
        let mixed = try await host().pausedPayments()
        XCTAssertEqual(mixed?.pause, .needsConfirmation)
    }

    func testResumeConfirmsEveryPausedAllowanceEachItsOwnWay() async throws {
        try await wallet.set(views: [
            view(1, confirmationNeeded: true),
            view(2),
            view(3, confirmationNeeded: true),
            view(4, confirmationNeeded: true),
        ])
        await wallet.set(resumes: [Data([1]): resumeOffer(1), Data([3]): .notOffered(reason: .grantChanged)])

        try await resume(host())

        let calls = await wallet.calls
        XCTAssertEqual(calls, ["resume true", "confirm true"], "The offered one, then the one held only for a yes; not the third")
    }

    /// The user declined or withdrew it, but an earlier acceptance counted. Paykit asks for a new yes and has nothing of it here to
    /// go on from, as it was never granted. A restored one comes with that.
    func testAnAllowanceTheUserDeclinedThatCountsAsAcceptedIsOfferedNoResume() async throws {
        try await wallet.set(views: [view(1, proposedHere: false, confirmationNeeded: true)])
        await wallet.set(resumes: [Data([1]): .notOffered(reason: .noExecutorState)])
        let host = host()
        await host.afterReceive(wallet)

        let paused = try await host.pausedPayments()
        XCTAssertEqual(paused?.pause, .unavailable)
        XCTAssertEqual(paused?.pause.canResume, false)
        XCTAssertEqual(paused?.offers.map(\.record), [])
        let resumed = await wallet.resumed
        XCTAssertEqual(resumed, [], "Only the user's yes would let it pay")

        let allowances = try await host.allowances()
        let declined = try XCTUnwrap(allowances.first)
        XCTAssertTrue(declined.canEnd)
        try await host.end(declined)
        let calls = await wallet.calls
        XCTAssertEqual(calls, ["end 01"])
    }

    func testResumingTheRestoredAllowancesLeavesOutOneTheUserDeclined() async throws {
        let (declined, held) = try (view(1, proposedHere: false, confirmationNeeded: true), view(2, confirmationNeeded: true))
        var restored = try view(3, confirmationNeeded: true)
        restored.resumeNeeded = true
        let token = AllowanceResumeToken(noPointer: .init())
        await wallet.set(views: [declined, held, restored])
        await wallet.set(resumes: [Data([1]): .notOffered(reason: .noExecutorState), Data([3]): resumeOffer(3, token: token)])
        let host = host()
        let shown = try await host.pausedPayments()
        let paused = try XCTUnwrap(shown)
        XCTAssertEqual(paused.pause, .walletRestored(mayHaveEnded: true))
        XCTAssertEqual(paused.offers.map(\.record), [Data([2]), Data([3])])

        try await host.resumeAutomaticPayments(paused)

        let (tokens, holds) = await (wallet.confirmedTokens, wallet.confirmedHolds)
        XCTAssertEqual(tokens.count, 1)
        XCTAssertTrue(tokens.first === token)
        XCTAssertEqual(holds.count, 1)
        XCTAssertTrue(holds.first === held.hold)
    }

    func testResumingConfirmsOnlyWhatTheUserSaw() async throws {
        let (seen, newer) = (AllowanceResumeToken(noPointer: .init()), AllowanceResumeToken(noPointer: .init()))
        let (restored, held) = try (view(1, confirmationNeeded: true), view(2, confirmationNeeded: true))
        await wallet.set(views: [restored, held])
        await wallet.set(resumes: [Data([1]): resumeOffer(1, token: seen)])
        let host = host()
        let shown = try await host.pausedPayments()
        let paused = try XCTUnwrap(shown)

        // While the user enters the PIN, one is used, another is held anew and one more is paused.
        await wallet.set(resumes: [Data([1]): resumeOffer(1, token: newer)])
        try await wallet.set(views: [restored, view(2, confirmationNeeded: true), view(3, confirmationNeeded: true)])
        try await host.resumeAutomaticPayments(paused)

        let (tokens, holds) = await (wallet.confirmedTokens, wallet.confirmedHolds)
        XCTAssertEqual(tokens.count, 1)
        XCTAssertTrue(tokens.first === seen)
        XCTAssertEqual(holds.count, 1)
        XCTAssertTrue(holds.first === held.hold)
    }

    /// The list resumes the pause it was drawn with, also where it loads again before the tap is handled or during Face ID.
    @MainActor
    func testResumingAShownPauseLeavesAnAllowanceThatPausedSince() async throws {
        for isListedMeanwhile in [false, true] {
            wallet = FakeWallet()
            let (seen, later) = try (view(1, confirmationNeeded: true), view(2, confirmationNeeded: true))
            await wallet.set(views: [seen])
            let model = PaykitAllowancesModel(host: host())
            await model.load()
            let shown = try XCTUnwrap(model.paused)
            await wallet.set(views: [seen, later])
            if isListedMeanwhile {
                await model.load()
                XCTAssertEqual(model.paused?.offers.map(\.record), [Data([1]), Data([2])])
            }

            try await model.resumeAutomaticPayments(shown)

            let holds = await wallet.confirmedHolds
            XCTAssertEqual(holds.count, 1)
            XCTAssertTrue(holds.first === seen.hold)
            XCTAssertEqual(model.paused?.offers.contains { $0.record == Data([2]) }, true, "It still waits for the user's yes")
        }
    }

    @MainActor
    func testAShownPauseIsOnlyThatOfAllowancesInTheList() async throws {
        let (seen, later) = try (view(1, confirmationNeeded: true), view(2, confirmationNeeded: true))
        await wallet.set(views: [seen])
        // The feed brings it once the list was read.
        await wallet.set(viewsAfterRead: [seen, later])
        let model = PaykitAllowancesModel(host: host())
        await model.load()

        let shown = try XCTUnwrap(model.paused)
        let listed = Set(model.entries.map(\.record))
        XCTAssertTrue(listed.isSuperset(of: shown.offers.map(\.record)))
        try await model.resumeAutomaticPayments(shown)

        let holds = await wallet.confirmedHolds
        XCTAssertEqual(holds.count, 1)
        XCTAssertTrue(holds.first === seen.hold)
    }

    /// It is back by the time the user says yes.
    @MainActor
    func testAPausedAllowanceThatTheListLacksIsNotResumed() async throws {
        let (seen, missing) = try (view(1, confirmationNeeded: true), view(2, confirmationNeeded: true))
        // With a counterparty that doesn't read, it is paused and has no row.
        var unlisted = missing
        unlisted.counterparty = Data()
        await wallet.set(views: [seen, unlisted])
        let model = PaykitAllowancesModel(host: host())
        await model.load()
        XCTAssertEqual(model.entries.map(\.record), [Data([1])])
        let shown = try XCTUnwrap(model.paused)
        await wallet.set(views: [seen, missing])

        try await model.resumeAutomaticPayments(shown)

        let holds = await wallet.confirmedHolds
        XCTAssertEqual(holds.count, 1)
        XCTAssertTrue(holds.first === seen.hold)
        XCTAssertEqual(model.paused?.offers.contains { $0.record == Data([2]) }, true, "It still waits for the user's yes")
    }

    @MainActor
    func testAnAllowanceHeldAnewWhileItWasConfirmedStaysPausedAndCanBeResumedAgain() async throws {
        let (seen, newer) = try (view(1, confirmationNeeded: true), view(1, confirmationNeeded: true))
        await wallet.set(views: [seen])
        let model = PaykitAllowancesModel(host: host())
        await model.load()
        let shown = try XCTUnwrap(model.paused)
        await wallet.set(views: [newer])
        let refusal = PaykitFakeFailure(code: "allowance_confirmation_needed")
        await wallet.failConfirms(with: WalletError.NeedsUser(failure: refusal))

        try await model.resumeAutomaticPayments(shown)
        let stillPaused = try XCTUnwrap(model.paused, "Nothing was resumed, and the button stays")
        XCTAssertTrue(stillPaused.pause.canResume)
        try await model.resumeAutomaticPayments(stillPaused)

        let holds = await wallet.confirmedHolds
        XCTAssertEqual(holds.count, 2)
        XCTAssertTrue(holds.last === newer.hold)
    }

    func testAnExecutorRefusedForGoodStaysRefusedUntilTheResumeIsTaken() async throws {
        let notResumed = WalletError.NeedsUser(failure: PaykitFakeFailure(code: "allowance_not_resumed_after_restore"))
        try await wallet.set(views: [view(1)], resumeErrors: [Data([1]): notResumed])
        let host = host()
        await host.afterReceive(wallet)

        let outcomes: [(ResumeOutcome, PaykitAllowance.Status)] = [
            (.changed(now: resumeOffer(1)), .conflicted), (.resumed, .active),
        ]
        for (outcome, status) in outcomes {
            try await wallet.set(views: [view(1, confirmationNeeded: true)])
            await wallet.set(resumes: [Data([1]): resumeOffer(1)], outcome: outcome)
            try await resume(host)
            try await wallet.set(views: [view(1)])
            let allowances = try await host.allowances()
            XCTAssertEqual(allowances.map { $0.status(at: Self.now) }, [status])
        }
    }

    func testAnAllowanceThatEndedMeanwhileIsNotResumed() async throws {
        try await wallet.set(views: [view(1, confirmationNeeded: true)])
        let host = host()
        let shown = try await host.pausedPayments()
        try await wallet.set(views: [view(1, status: .ended, confirmationNeeded: true)])

        try await host.resumeAutomaticPayments(XCTUnwrap(shown))

        let calls = await wallet.calls
        XCTAssertEqual(calls, [])
    }

    @MainActor
    func testAPauseShowsWhileThePhoneIsOfflineAndResumesOnlyOnceItSaysWhatMayHaveEnded() async throws {
        var restored = try view(1, confirmationNeeded: true)
        restored.resumeNeeded = true
        await wallet.set(views: [restored])
        await wallet.set(resumes: [Data([1]): resumeOffer(1)])
        await wallet.failResumeReads(with: WalletError.RetryLater(failure: PaykitFakeFailure(code: "offline")))
        let model = PaykitAllowancesModel(host: host())

        await model.load()
        let unread = try XCTUnwrap(model.paused)
        XCTAssertEqual(unread.pause, .walletRestored(mayHaveEnded: false))
        do {
            try await model.resumeAutomaticPayments(unread)
            XCTFail("The user hears why nothing was resumed")
        } catch {
            XCTAssertEqual((error as? WalletError).flatMap(PaykitWalletRequests.failure)?.code(), "offline")
        }

        await wallet.failResumeReads(with: nil)
        try await model.resumeAutomaticPayments(unread)
        var calls = await wallet.calls
        XCTAssertEqual(calls, [], "The user didn't read yet that it may have ended")
        let read = try XCTUnwrap(model.paused)
        XCTAssertEqual(read.pause, .walletRestored(mayHaveEnded: true))

        try await model.resumeAutomaticPayments(read)
        calls = await wallet.calls
        XCTAssertEqual(calls, ["resume true"])
    }

    func testAPauseSaysThatAnAllowanceMayHaveEndedOnlyWhereItsOfferDoes() async throws {
        var restored = try view(1, confirmationNeeded: true)
        restored.resumeNeeded = true
        try await wallet.set(views: [restored, view(2, confirmationNeeded: true)])
        for mayHaveEnded in [false, true] {
            await wallet.set(resumes: [Data([1]): resumeOffer(1, confirmsAllowance: mayHaveEnded), Data([2]): resumeOffer(2)])
            let paused = try await host().pausedPayments()
            XCTAssertEqual(paused?.pause, .walletRestored(mayHaveEnded: mayHaveEnded))
        }
    }

    /// There may be no backup it could have ended after.
    func testAPauseAfterALossSaysNothingOfABackupAndOneYesStillCoversBoth() async throws {
        var beforeLoss = try view(1, consented: true)
        beforeLoss.resumeNeeded = true
        await wallet.set(views: [beforeLoss])
        await wallet.set(resumes: [Data([1]): resumeOffer(1)])
        let host = host()

        let paused = try await host.pausedPayments()
        XCTAssertEqual(paused?.pause, .walletRestored(mayHaveEnded: false))

        try await host.resumeAutomaticPayments(XCTUnwrap(paused))
        let calls = await wallet.calls
        XCTAssertEqual(calls, ["resume true"])
    }

    func testOneAllowanceThatCantBeResumedDoesntStopTheOthersAndIsReported() async throws {
        try await wallet.set(views: [view(1, confirmationNeeded: true), view(2, confirmationNeeded: true)])
        await wallet.failConfirms(with: WalletError.RetryLater(failure: PaykitFakeFailure(code: "not_now")))

        do {
            try await resume(host())
            XCTFail("The user hears of the one that failed")
        } catch {
            XCTAssertEqual((error as? WalletError).flatMap(PaykitWalletRequests.failure)?.code(), "not_now")
        }

        let calls = await wallet.calls
        XCTAssertEqual(calls, ["confirm true", "confirm true"])
    }

    /// It can't be asked for twice, but its button doesn't show it for as long as Paykit takes.
    @MainActor
    func testAResumeThatTakesLongStopsShowingItAndStaysUnderWay() async throws {
        let paused = try view(1, confirmationNeeded: true)
        await wallet.set(views: [paused])
        await wallet.holdChanges()
        let model = PaykitAllowancesModel(host: host(), answerLimit: .milliseconds(100))
        await model.load()
        let shown = try XCTUnwrap(model.paused)

        for error in [WalletError.RetryLater(failure: PaykitFakeFailure(code: "transport")), nil] {
            await wallet.failConfirms(with: error)
            let resuming = Task { @MainActor in try await model.resumeAutomaticPayments(shown) }
            try await waitUntil { await wallet.heldChanges.count == 1 }
            XCTAssertTrue(model.isResuming)
            XCTAssertFalse(model.isResumingLong, "Its button shows it first")
            try await waitUntil { model.isResumingLong }
            XCTAssertTrue(model.isResuming)
            XCTAssertNotNil(model.paused)

            try await wallet.releaseChange(views: [error == nil ? view(1) : paused])
            let result = await resuming.result
            XCTAssertEqual((try? result.get()) != nil, error == nil)
            XCTAssertFalse(model.isResuming)
            XCTAssertFalse(model.isResumingLong, "It can be asked for again")
            XCTAssertEqual(model.paused == nil, error == nil)
        }
        let holds = await wallet.confirmedHolds
        XCTAssertEqual(holds.count, 2, "Once for each tap")
    }

    /// The list is read again beside it, and that read has no end of its own.
    @MainActor
    func testAResumeThatFailsSaysSoBeforeTheListIsReadAgain() async throws {
        try await wallet.set(views: [view(1, confirmationNeeded: true)])
        let model = PaykitAllowancesModel(host: host())
        await model.load()
        let shown = try XCTUnwrap(model.paused)
        await wallet.holdResumeReads()
        await wallet.failConfirms(with: WalletError.RetryLater(failure: PaykitFakeFailure(code: "wait_ended")))

        var isTold = false
        let resuming = Task { @MainActor in
            defer { isTold = true }
            try await model.resumeAutomaticPayments(shown)
        }
        try await waitUntil { isTold }

        XCTAssertFalse(model.isResuming)
        await wallet.releaseResumeReads()
        let result = await resuming.result
        XCTAssertNil(try? result.get())
    }

    @MainActor
    func testAResumeThatFailsAfterASignOutTellsNothing() async throws {
        defer { PaykitWalletService.feedReads.closed() }
        let paused = try view(1, confirmationNeeded: true)
        await wallet.set(views: [paused])
        await wallet.holdChanges()
        let model = PaykitAllowancesModel(host: host())
        await model.load()
        let shown = try XCTUnwrap(model.paused)

        for (next, isTold) in [("pubkya", true), (nil, false), ("pubkyb", false)] as [(String?, Bool)] {
            await wallet.failConfirms(with: WalletError.RetryLater(failure: PaykitFakeFailure(code: "transport")))
            PaykitWalletService.feedReads.opened(identity: "pubkya")
            let resuming = Task { @MainActor in try await model.resumeAutomaticPayments(shown) }
            try await waitUntil { await wallet.heldChanges.count == 1 }
            PaykitWalletService.feedReads.closed()
            if let next {
                PaykitWalletService.feedReads.opened(identity: next)
            }

            await wallet.releaseChange(views: [paused])
            do {
                try await resuming.value
                XCTFail("It failed")
            } catch {
                XCTAssertEqual(PaykitRequestsError.isQuietEnd(error, isShown: true), !isTold, "then \(next ?? "nobody")")
            }
        }
    }

    @MainActor
    func testAnAllowanceThatChangedWhileItWasResumedStaysPausedAndCanBeResumedAgain() async throws {
        try await wallet.set(views: [view(1, confirmationNeeded: true)])
        await wallet.set(resumes: [Data([1]): resumeOffer(1)], outcome: .changed(now: resumeOffer(1)))
        let model = PaykitAllowancesModel(host: host())
        await model.load()

        try await model.resumeAutomaticPayments(XCTUnwrap(model.paused))

        XCTAssertEqual(model.paused?.pause.canResume, true)
        try await wallet.set(views: [view(1)])
        await model.load()
        XCTAssertNil(model.paused)
    }

    func testAResetLetsTheExecutorResumeAgain() async throws {
        let notResumed = WalletError.NeedsUser(failure: PaykitFakeFailure(code: "allowance_not_resumed_after_restore"))
        try await wallet.set(views: [view(1)], resumeErrors: [Data([1]): notResumed])
        let host = host()
        await host.afterReceive(wallet)
        await host.afterReceive(wallet)

        host.reset()
        await host.afterReceive(wallet)

        let resumed = await wallet.resumed
        XCTAssertEqual(resumed, [Data([1]), Data([1])], "Skipped once after not_resumed, then tried after the reset")
    }

    @MainActor
    func testAnAllowancesLoadThatEndsAfterANewerOneKeepsItsResultToItself() async throws {
        try await wallet.set(views: [view(1)])
        await wallet.holdNextRead()
        let model = PaykitAllowancesModel(host: host())

        let first = Task { await model.load() }
        await eventually("the first load reads", timeout: .seconds(30)) { await wallet.reads > 0 }
        let isReading = await wallet.reads > 0
        if !isReading {
            await wallet.stopHoldingReads()
        }
        _ = try XCTUnwrap(isReading ? true : nil, "The first load didn't read")
        try await wallet.set(views: [view(2)])
        await model.load()
        await wallet.releaseRead()
        await first.value

        XCTAssertEqual(model.entries.map(\.record), [Data([2])])
    }
}

private extension PaykitWalletAllowances {
    /// The pause as the screen reads it.
    func pausedPayments() async throws -> PaykitPausedPayments? {
        try await shownAllowancesAndPause().paused.get()
    }
}
