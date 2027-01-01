@testable import Bitkit
import struct BitkitCore.OnchainActivity
import Combine
import Foundation
import Paykit
import XCTest

final class PaykitAllowanceExecutorTests: XCTestCase {
    private typealias Fixtures = PaykitAllowanceFixtures

    private static let admissionCalls = [
        "evaluateAllowanceCandidates",
        "claimForExecution",
        "recordAcceptanceIntent",
        "acceptPaymentRequestAutomatically",
        "reserveAutomaticPayment",
        "receivePrivateMessages",
        "beginPaymentExecution",
        "consumePaymentList",
        "ensurePaymentAllowed",
        "prepareProof",
        "associateLightningPayment",
        "payLightning",
        "resolvePaymentList",
    ]

    // MARK: Admission

    func testAFailedRecheckBeforeSubmissionEndsAsARefusalTheProofTreatsAsUnsent() async throws {
        struct StorageFailure: Error {}
        let cases: [(Error, PaykitPaymentRequestError)] = [
            (PaykitPaymentRequestError.requestExpired, .requestExpired),
            (PaykitPaymentRequestError.requestUnavailable, .requestUnavailable),
            (StorageFailure(), .requestUnavailable),
            (CancellationError(), .requestUnavailable),
        ]
        for (thrown, expected) in cases {
            do {
                try await PaykitAllowanceLivePayer.recheckBeforeSubmission { throw thrown }
                XCTFail("expected \(expected)")
            } catch {
                XCTAssertEqual(error as? PaykitPaymentRequestError, expected)
            }
        }
        try await PaykitAllowanceLivePayer.recheckBeforeSubmission {}
    }

    func testUncoveredRequestNeverReachesTheSdk() async throws {
        let harness = AllowanceHarness()
        let request = try Fixtures.paymentRequest()
        let uncovering: [[PaykitAllowance]] = [
            [],
            [Fixtures.allowance(role: .allowee)],
            [Fixtures.allowance(state: .proposed)],
            [Fixtures.allowance(state: .ended)],
            [Fixtures.allowance(counterparty: Fixtures.otherCounterpartyKey)],
        ]

        for allowances in uncovering {
            let result = await harness.executor.autoPay(request, allowances: allowances, identity: Fixtures.identityKey)
            XCTAssertEqual(result, .notCovered)
        }
        XCTAssertEqual(harness.log.entries, [])
    }

    func testCoveredLightningRequestRunsAdmissionInOrderAndHandsOffToTheNode() async throws {
        let harness = AllowanceHarness()
        let request = try Fixtures.paymentRequest()

        let result = await harness.executor.autoPay(request, allowances: [Fixtures.allowance()], identity: Fixtures.identityKey)

        XCTAssertEqual(result, .started)
        let log = harness.log.entries
        XCTAssertEqual(log.filter(Self.admissionCalls.contains), Self.admissionCalls)
        let resolveIndex = try XCTUnwrap(log.firstIndex(of: "resolve"))
        let acceptIndex = try XCTUnwrap(log.firstIndex(of: "acceptPaymentRequestAutomatically"))
        XCTAssertLessThan(resolveIndex, acceptIndex)
        XCTAssertFalse(log.contains("recordPaymentOutcome"))
        XCTAssertFalse(log.contains("processOutboundPrivateMessages"), "A paid request's proof delivery sends the acceptance with it")

        let evaluatedTimes = await harness.sdk.evaluatedTrustedTimes
        XCTAssertEqual(evaluatedTimes, [PaykitAllowanceTime.format(Fixtures.now)])
        let selections = await harness.sdk.selections
        XCTAssertEqual(selections.map(\.allowanceId), [Fixtures.walletAllowanceId])
        let acceptedEndpoints = await harness.sdk.acceptedEndpointIdentifiers
        XCTAssertEqual(acceptedEndpoints, [Fixtures.lightningIdentifier])
        let reservedRevisions = await harness.sdk.reservedAssociationRevisions
        XCTAssertEqual(reservedRevisions, [1])
        let preparedProofs = await harness.payer.preparedProofs
        XCTAssertEqual(
            preparedProofs,
            [.init(appId: AllowanceHarness.paymentAppId, endpoint: Fixtures.lightningIdentifier, allowanceId: Fixtures.walletAllowanceId)]
        )
        let claimed = await harness.payer.claimedRequestIds
        XCTAssertEqual(claimed, [request.id])
        let intents = await harness.payer.acceptanceIntents
        XCTAssertEqual(intents, [request.id], "The request stays this device's own once accepted, so a failed payment comes back as manual")
        XCTAssertFalse(harness.log.entries.contains("discardAcceptanceIntent"))
        let listOutcomes = await harness.payer.paymentListOutcomes
        XCTAssertEqual(listOutcomes, [.uncertain], "A hand-off to the node keeps the payment list consumed")
        let associatedHashes = await harness.payer.associatedPaymentHashes
        XCTAssertEqual(associatedHashes, [AllowanceHarness.paymentHash])
        let payments = await harness.payer.lightningPayments
        XCTAssertEqual(payments, [.init(bolt11: AllowanceHarness.invoice, sats: nil)])

        let journal = await harness.executor.localState(identity: Fixtures.identityKey).journal
        XCTAssertEqual(journal.count, 1)
        let entry = try XCTUnwrap(journal.first)
        XCTAssertEqual(entry.attemptId, AllowanceSdkMock.automaticAttemptId)
        XCTAssertEqual(entry.stage, .sent)
        XCTAssertTrue(entry.isAutomatic)
        XCTAssertEqual(entry.requestId, request.id)
        XCTAssertEqual(entry.allowanceId, Fixtures.walletAllowanceId)
        XCTAssertEqual(entry.amountSats, 1000)
        XCTAssertEqual(entry.paymentHash, AllowanceHarness.paymentHash)
        XCTAssertEqual(entry.paymentEndpointIdentifier, Fixtures.lightningIdentifier)
        let isHandling = await harness.executor.isHandling(request.id)
        XCTAssertFalse(isHandling)
    }

    func testRequestWhoseProofCannotFitOneMessageStaysManualWithoutAcceptance() async throws {
        let harness = AllowanceHarness()
        let request = try Fixtures.paymentRequest(paymentReference: String(repeating: "💜", count: 256))

        let result = await harness.executor.autoPay(request, allowances: [Fixtures.allowance()], identity: Fixtures.identityKey)

        XCTAssertEqual(result, .manual)
        let log = harness.log.entries
        XCTAssertTrue(log.contains("resolve"))
        XCTAssertFalse(log.contains("claimForExecution"))
        XCTAssertFalse(log.contains("acceptPaymentRequestAutomatically"))
        XCTAssertFalse(log.contains("payLightning"))
        let intents = await harness.payer.acceptanceIntents
        XCTAssertTrue(intents.isEmpty)
    }

    func testRequestWaitsWithoutAcceptanceWhileThePayeesPaymentListIsPending() async throws {
        let harness = AllowanceHarness()
        await harness.payer.setResolveError(PaykitAllowanceError.paymentListPending)

        let result = try await harness.executor.autoPay(Fixtures.paymentRequest(), allowances: [Fixtures.allowance()], identity: Fixtures.identityKey)

        XCTAssertEqual(result, .deferred)
        let log = harness.log.entries
        XCTAssertTrue(log.contains("resolve"))
        XCTAssertFalse(log.contains("acceptPaymentRequestAutomatically"))
        XCTAssertFalse(log.contains("markPaymentManualOnly"))
    }

    func testAllowancesTurnedOffBeforeAcceptanceLeaveTheRequestWithoutAcceptance() async throws {
        let harness = AllowanceHarness()
        await harness.executor.activate(identity: Fixtures.identityKey)
        let gate = await harness.payer.holdNextResolve()

        let paying = Task {
            try await harness.executor.autoPay(Fixtures.paymentRequest(), allowances: [Fixtures.allowance()], identity: Fixtures.identityKey)
        }
        while !harness.log.entries.contains("resolve") {
            await Task.yield()
        }
        await harness.executor.activate(identity: nil)
        gate.open()

        let result = try await paying.value
        XCTAssertEqual(result, .deferred)
        XCTAssertFalse(harness.log.entries.contains("acceptPaymentRequestAutomatically"))
        XCTAssertFalse(harness.log.entries.contains("payLightning"))
    }

    @MainActor
    func testManagerDeactivatedDuringARefreshLeavesCoveredRequestsForManualApproval() async throws {
        let harness = AllowanceHarness()
        try await harness.sdk.setRecords([Fixtures.record(terms: Fixtures.standardTerms())])
        let manager = PaykitAllowanceManager(
            sdk: harness.sdk,
            executor: harness.executor,
            now: { PaykitAllowanceFixtures.now },
            payableNow: { $0 }
        )
        await manager.activate(identity: Fixtures.identityKey)
        let request = try Fixtures.paymentRequest()
        let gate = await harness.sdk.holdNextList()
        let listsBefore = harness.log.entries.filter { $0 == "listAllowances" }.count

        let refreshing = Task { @MainActor in await manager.refresh() }
        while harness.log.entries.filter({ $0 == "listAllowances" }).count == listsBefore {
            await Task.yield()
        }
        manager.deactivate()
        gate.open()
        await refreshing.value

        XCTAssertTrue(manager.entries.isEmpty)
        let isHandling = await manager.isAutomaticallyHandling(request)
        XCTAssertFalse(isHandling)
    }

    @MainActor
    func testManagerPauseRefusesAnAcceptanceAlreadyWaitingForTheSdkLock() async throws {
        let harness = AllowanceHarness()
        try await harness.sdk.setRecords([Fixtures.record(terms: Fixtures.standardTerms())])
        let manager = PaykitAllowanceManager(
            sdk: harness.sdk,
            executor: harness.executor,
            now: { PaykitAllowanceFixtures.now },
            payableNow: { $0 }
        )
        await manager.activate(identity: Fixtures.identityKey)
        await harness.sdk.setBeforeAcceptance { await MainActor.run { manager.pause(identity: Fixtures.identityKey) } }

        _ = try await manager.processIncomingRequests([Fixtures.paymentRequest()])

        XCTAssertFalse(harness.log.entries.contains("acceptPaymentRequestAutomatically"))
        XCTAssertFalse(harness.log.entries.contains("payLightning"))
    }

    @MainActor
    func testManagerPauseRetainsRecoveryUntilNodeLookupReturns() async throws {
        try await assertPausedRecoveryRetainsAdmission(afterNodeStarts: false)
    }

    @MainActor
    func testManagerNodeStartupRecoveryRetainsAdmissionUntilLookupReturns() async throws {
        try await assertPausedRecoveryRetainsAdmission(afterNodeStarts: true)
    }

    @MainActor
    func testManagerKeepsCoveredRequestsOffTheSendSheetUntilLightningIsReady() async throws {
        let harness = AllowanceHarness()
        try await harness.sdk.setRecords([Fixtures.record(terms: Fixtures.standardTerms())])
        var ready = false
        let manager = PaykitAllowanceManager(
            sdk: harness.sdk,
            executor: harness.executor,
            now: { PaykitAllowanceFixtures.now },
            payableNow: { ready ? $0 : [] }
        )
        await manager.activate(identity: Fixtures.identityKey)
        let request = try Fixtures.paymentRequest()

        let handledWhileReconnecting = await manager.processIncomingRequests([request])

        XCTAssertFalse(handledWhileReconnecting)
        XCTAssertFalse(harness.log.entries.contains("evaluateAllowanceCandidates"))
        let waiting = await manager.isAutomaticallyHandling(request)
        XCTAssertTrue(waiting)

        ready = true
        let handled = await manager.processIncomingRequests([request])

        XCTAssertTrue(handled)
        XCTAssertTrue(harness.log.entries.contains("payLightning"))
    }

    @MainActor
    func testManagerOwnsACoveredRequestBeforeTheFirstPassAndReleasesItOnceFoundManual() async throws {
        let harness = AllowanceHarness()
        try await harness.sdk.setRecords([Fixtures.record(terms: Fixtures.standardTerms())])
        await harness.sdk.setCandidates([AllowanceHarness.candidate(blocked: .sharedRule(code: "amount_outside_range"))])
        let manager = PaykitAllowanceManager(
            sdk: harness.sdk,
            executor: harness.executor,
            now: { PaykitAllowanceFixtures.now },
            payableNow: { $0 }
        )
        await manager.activate(identity: Fixtures.identityKey)
        let covered = try Fixtures.paymentRequest()
        let uncovered = try Fixtures.paymentRequest(id: "550e8400-e29b-41d4-a716-446655440002", counterparty: Fixtures.otherCounterpartyKey)

        let ownsBeforeAnyPass = await manager.isAutomaticallyHandling(covered)
        let ownsUncovered = await manager.isAutomaticallyHandling(uncovered)

        XCTAssertTrue(ownsBeforeAnyPass, "No sheet may open between the request arriving and the first pass over it")
        XCTAssertFalse(ownsUncovered)

        _ = await manager.processIncomingRequests([covered, uncovered])

        let ownsAfterManual = await manager.isAutomaticallyHandling(covered)
        XCTAssertFalse(ownsAfterManual, "A request the pass found manual goes to the Send sheet")
    }

    @MainActor
    func testManagerKeepsARequestThisWalletAlreadyPaidOffThePendingRequests() async throws {
        let harness = AllowanceHarness()
        let paid = try Fixtures.paymentRequest()
        let unpaid = try Fixtures.paymentRequest(id: "550e8400-e29b-41d4-a716-446655440002")
        harness.store.seed(
            PaykitAllowanceLocalState(journal: [Self.journalEntry(attemptId: "paid", request: paid, stage: .sent)]),
            identity: Fixtures.identityKey
        )
        let manager = PaykitAllowanceManager(
            sdk: harness.sdk,
            executor: harness.executor,
            now: { PaykitAllowanceFixtures.now },
            payableNow: { $0 }
        )
        await manager.activate(identity: Fixtures.identityKey)

        XCTAssertEqual(manager.payable([paid, unpaid]).map(\.id), [unpaid.id])
        XCTAssertTrue(manager.hasSentPayment(paid))
        XCTAssertFalse(manager.hasSentPayment(unpaid))

        // Turning automatic payments off keeps this wallet's records, so the paid request stays off the pending views.
        manager.pause(identity: nil)
        await Self.waitUntilOnMain { manager.hasSentPayment(paid) }
        XCTAssertEqual(manager.payable([paid, unpaid]).map(\.id), [unpaid.id])
    }

    @MainActor
    func testDetailsOfARequestKeptOffPendingShowItWaitingWithoutActions() async throws {
        let harness = AllowanceHarness()
        let paid = try Fixtures.paymentRequest()
        harness.store.seed(
            PaykitAllowanceLocalState(journal: [Self.journalEntry(attemptId: "paid", request: paid, stage: .sent)]),
            identity: Fixtures.identityKey
        )
        let manager = PaykitAllowanceManager(
            sdk: harness.sdk,
            executor: harness.executor,
            now: { PaykitAllowanceFixtures.now },
            payableNow: { $0 }
        )
        await manager.activate(identity: Fixtures.identityKey)
        let pending = [paid]

        // As PaymentRequestDetailView splits them: actions follow the payable subset, the status line raw pending.
        let isActionable = manager.payable(pending).contains { $0.id == paid.id }
        let isPending = pending.contains { $0.id == paid.id }
        XCTAssertFalse(isActionable)
        XCTAssertEqual(
            PaymentRequestDisplay.statusKey(for: paid, isActionable: isPending, now: PaykitAllowanceFixtures.now),
            "wallet__payment_request_waiting"
        )
    }

    @MainActor
    func testHistoryLeavesOutAPendingRequestTheAllowanceHides() async throws {
        let harness = AllowanceHarness()
        let paid = try Fixtures.paymentRequest()
        let settled = try Fixtures.paymentRequest(id: "550e8400-e29b-41d4-a716-446655440002")
        harness.store.seed(
            PaykitAllowanceLocalState(journal: [Self.journalEntry(attemptId: "paid", request: paid, stage: .sent)]),
            identity: Fixtures.identityKey
        )
        let manager = PaykitAllowanceManager(
            sdk: harness.sdk,
            executor: harness.executor,
            now: { PaykitAllowanceFixtures.now },
            payableNow: { $0 }
        )
        await manager.activate(identity: Fixtures.identityKey)

        let history = PaymentRequestDisplay.historyRequests(
            [paid, settled],
            activeIds: [],
            pending: [paid],
            isKeptOffPending: manager.isKeptOffPending
        )

        XCTAssertEqual(history.map(\.id), [settled.id])
    }

    @MainActor
    func testManagerLoadsThisWalletsPaidRecordsWhenItStartsWithAllowancesOff() async throws {
        let harness = AllowanceHarness()
        let paid = try Fixtures.paymentRequest()
        harness.store.seed(
            PaykitAllowanceLocalState(journal: [Self.journalEntry(attemptId: "paid", request: paid, stage: .succeeded)]),
            identity: Fixtures.identityKey
        )
        let manager = PaykitAllowanceManager(
            sdk: harness.sdk,
            executor: harness.executor,
            now: { PaykitAllowanceFixtures.now },
            payableNow: { $0 }
        )

        manager.pause(identity: Fixtures.identityKey)

        await Self.waitUntilOnMain { manager.hasSentPayment(paid) }
        XCTAssertTrue(manager.payable([paid]).isEmpty)
    }

    @MainActor
    func testManagerShowsAPaymentThatFailsWhileAllowancesAreOffAgain() async throws {
        let harness = AllowanceHarness()
        let request = try Fixtures.paymentRequest()
        harness.store.seed(
            PaykitAllowanceLocalState(journal: [Self.journalEntry(attemptId: "leaving", request: request, stage: .sent)]),
            identity: Fixtures.identityKey
        )
        let manager = PaykitAllowanceManager(
            sdk: harness.sdk,
            executor: harness.executor,
            now: { PaykitAllowanceFixtures.now },
            payableNow: { $0 }
        )
        manager.pause(identity: Fixtures.identityKey)
        await Self.waitUntilOnMain { manager.hasSentPayment(request) }

        harness.store.seed(
            PaykitAllowanceLocalState(journal: [Self.journalEntry(attemptId: "leaving", request: request, stage: .failed)]),
            identity: Fixtures.identityKey
        )
        await manager.refresh()

        XCTAssertFalse(manager.hasSentPayment(request))
        XCTAssertEqual(manager.payable([request]).map(\.id), [request.id])
    }

    @MainActor
    func testManagerReleasesAStartedRequestWithItsRecordLoadedBeforeThePassEnds() async throws {
        let harness = AllowanceHarness()
        try await harness.sdk.setRecords([Fixtures.record(terms: Fixtures.standardTerms())])
        let manager = PaykitAllowanceManager(
            sdk: harness.sdk,
            executor: harness.executor,
            now: { PaykitAllowanceFixtures.now },
            payableNow: { $0 }
        )
        await manager.activate(identity: Fixtures.identityKey)
        let first = try Fixtures.paymentRequest()
        let second = try Fixtures.paymentRequest(id: "550e8400-e29b-41d4-a716-446655440002")
        let firstState = StateProbe()
        await harness.sdk.setBeforeAcceptance {
            let state = await MainActor.run { (manager.isPaying(first), manager.hasSentPayment(first)) }
            firstState.record(state)
        }

        _ = await manager.processIncomingRequests([first, second])

        let states = firstState.all
        XCTAssertEqual(states.count, 2)
        XCTAssertEqual(states.last?.0, false, "The started request is released before the next one pays")
        XCTAssertEqual(states.last?.1, true, "Its record is loaded by then, so it stays hidden")
    }

    @MainActor
    func testManagerHandsARequestBackOnceItsAutomaticPaymentFailed() async throws {
        let harness = AllowanceHarness()
        try await harness.sdk.setRecords([Fixtures.record(terms: Fixtures.standardTerms())])
        let request = try Fixtures.paymentRequest()
        harness.store.seed(
            PaykitAllowanceLocalState(journal: [Self.journalEntry(attemptId: "failed", request: request, stage: .failed)]),
            identity: Fixtures.identityKey
        )
        let manager = PaykitAllowanceManager(
            sdk: harness.sdk,
            executor: harness.executor,
            now: { PaykitAllowanceFixtures.now },
            payableNow: { $0 }
        )
        await manager.activate(identity: Fixtures.identityKey)

        let isHandling = await manager.isAutomaticallyHandling(request)
        XCTAssertFalse(isHandling)
        let handled = await manager.processIncomingRequests([request])
        XCTAssertFalse(handled)
        XCTAssertFalse(harness.log.entries.contains("acceptPaymentRequestAutomatically"))
    }

    @MainActor
    func testManagerHidesEveryRequestOfAPassFromItsStart() async throws {
        let harness = AllowanceHarness()
        try await harness.sdk.setRecords([Fixtures.record(terms: Fixtures.standardTerms())])
        let manager = PaykitAllowanceManager(
            sdk: harness.sdk,
            executor: harness.executor,
            now: { PaykitAllowanceFixtures.now },
            payableNow: { $0 }
        )
        await manager.activate(identity: Fixtures.identityKey)
        let first = try Fixtures.paymentRequest()
        let second = try Fixtures.paymentRequest(id: "550e8400-e29b-41d4-a716-446655440002")
        let shownDuringFirstPayment = PayableProbe()
        await harness.sdk.setBeforeAcceptance {
            let shown = await MainActor.run { manager.payable([first, second]).map(\.id) }
            shownDuringFirstPayment.record(shown)
        }

        _ = await manager.processIncomingRequests([first, second])

        XCTAssertEqual(shownDuringFirstPayment.first, [])
        XCTAssertFalse(manager.isPaying(first))
        XCTAssertFalse(manager.isPaying(second))
    }

    @MainActor
    func testManagerHandsBackARequestAboveTheLimitsWhileWaitingForAChannel() async throws {
        let harness = AllowanceHarness()
        try await harness.sdk.setRecords([Fixtures.record(terms: Fixtures.standardTerms())])
        let manager = PaykitAllowanceManager(
            sdk: harness.sdk,
            executor: harness.executor,
            now: { PaykitAllowanceFixtures.now },
            payableNow: { _ in [] }
        )
        await manager.activate(identity: Fixtures.identityKey)
        let aboveLimit = try Fixtures.paymentRequest(amount: "0.0001")
        let withinLimits = try Fixtures.paymentRequest(id: "550e8400-e29b-41d4-a716-446655440002")
        let events = AllowanceEventRecorder()

        let handedBack = await manager.processIncomingRequests([aboveLimit, withinLimits])

        XCTAssertTrue(handedBack)
        let ownsAboveLimit = await manager.isAutomaticallyHandling(aboveLimit)
        let ownsWithinLimits = await manager.isAutomaticallyHandling(withinLimits)
        XCTAssertFalse(ownsAboveLimit, "A request over the limits goes to the Send sheet without waiting for a channel")
        XCTAssertTrue(ownsWithinLimits, "A request within the limits waits for the channel")
        XCTAssertEqual(events.events.filter {
            if case .limitReached = $0 {
                true
            } else {
                false
            }
        }.count, 1)
        XCTAssertFalse(harness.log.entries.contains("payLightning"))
    }

    @MainActor
    func testManagerMayCoverAContactItWasAskedToGrant() async throws {
        let harness = AllowanceHarness()
        try await harness.sdk.setRecords([Fixtures.record(state: .proposed, terms: Fixtures.standardTerms())])
        let manager = PaykitAllowanceManager(sdk: harness.sdk, executor: harness.executor, now: { PaykitAllowanceFixtures.now })
        await manager.activate(identity: Fixtures.identityKey)

        XCTAssertTrue(try manager.mayCover(Fixtures.paymentRequest()))
        XCTAssertFalse(try manager.mayCover(Fixtures.paymentRequest(counterparty: Fixtures.otherCounterpartyKey)))
        XCTAssertFalse(manager.isUpdating)
    }

    @MainActor
    func testManagerMayNotCoverAContactWhoseAllowanceEnded() async throws {
        let harness = AllowanceHarness()
        try await harness.sdk.setRecords([Fixtures.record(state: .ended, terms: Fixtures.standardTerms())])
        let manager = PaykitAllowanceManager(sdk: harness.sdk, executor: harness.executor, now: { PaykitAllowanceFixtures.now })
        await manager.activate(identity: Fixtures.identityKey)

        XCTAssertFalse(try manager.mayCover(Fixtures.paymentRequest()), "An ended allowance can't start covering a request")
    }

    @MainActor
    func testManagerKeepsADeferredRequestOffTheSendSheet() async throws {
        let harness = AllowanceHarness()
        try await harness.sdk.setRecords([Fixtures.record(terms: Fixtures.standardTerms())])
        await harness.payer.setResolveError(PaykitAllowanceError.paymentListPending)
        let manager = PaykitAllowanceManager(
            sdk: harness.sdk,
            executor: harness.executor,
            now: { PaykitAllowanceFixtures.now },
            payableNow: { $0 }
        )
        await manager.activate(identity: Fixtures.identityKey)
        let request = try Fixtures.paymentRequest()

        let handled = await manager.processIncomingRequests([request])

        XCTAssertFalse(handled)
        let waiting = await manager.isAutomaticallyHandling(request)
        XCTAssertTrue(waiting)
    }

    @MainActor
    func testManagerKeepsADeferredRequestHiddenAcrossPolls() async throws {
        let harness = AllowanceHarness()
        try await harness.sdk.setRecords([Fixtures.record(terms: Fixtures.standardTerms())])
        await harness.payer.setResolveError(PaykitAllowanceError.paymentListPending)
        let manager = PaykitAllowanceManager(
            sdk: harness.sdk,
            executor: harness.executor,
            now: { PaykitAllowanceFixtures.now },
            payableNow: { $0 }
        )
        await manager.activate(identity: Fixtures.identityKey)
        let request = try Fixtures.paymentRequest()

        for _ in 0 ..< 3 {
            _ = await manager.processIncomingRequests([request])
            XCTAssertTrue(manager.payable([request]).isEmpty, "A deferred request never shows between polls")
        }
    }

    @MainActor
    func testManagerShowsADeferredRequestWhileItWaitsForTheNode() async throws {
        final class NodeState {
            var canPay = true
        }
        let harness = AllowanceHarness()
        try await harness.sdk.setRecords([Fixtures.record(terms: Fixtures.standardTerms())])
        await harness.payer.setResolveError(PaykitAllowanceError.paymentListPending)
        let node = NodeState()
        let manager = PaykitAllowanceManager(
            sdk: harness.sdk,
            executor: harness.executor,
            now: { PaykitAllowanceFixtures.now },
            payableNow: { node.canPay ? $0 : [] }
        )
        await manager.activate(identity: Fixtures.identityKey)
        let request = try Fixtures.paymentRequest()
        _ = await manager.processIncomingRequests([request])
        XCTAssertTrue(manager.payable([request]).isEmpty)

        node.canPay = false
        _ = await manager.processIncomingRequests([request])

        XCTAssertEqual(manager.payable([request]).map(\.id), [request.id])
    }

    @MainActor
    func testManagerShowsADeferredRequestALaterPassHandsBack() async throws {
        let harness = AllowanceHarness()
        try await harness.sdk.setRecords([Fixtures.record(terms: Fixtures.standardTerms())])
        await harness.payer.setResolveError(PaykitAllowanceError.paymentListPending)
        let manager = PaykitAllowanceManager(
            sdk: harness.sdk,
            executor: harness.executor,
            now: { PaykitAllowanceFixtures.now },
            payableNow: { $0 }
        )
        await manager.activate(identity: Fixtures.identityKey)
        let request = try Fixtures.paymentRequest()
        _ = await manager.processIncomingRequests([request])
        XCTAssertTrue(manager.payable([request]).isEmpty)

        await harness.sdk.setCandidates([AllowanceHarness.candidate(blocked: .sharedRule(code: "amount_outside_range"))])
        _ = await manager.processIncomingRequests([request])

        XCTAssertEqual(manager.payable([request]).map(\.id), [request.id])
    }

    @MainActor
    func testManagerShowsADeferredRequestOnceAllowancesAreTurnedOff() async throws {
        let harness = AllowanceHarness()
        try await harness.sdk.setRecords([Fixtures.record(terms: Fixtures.standardTerms())])
        await harness.payer.setResolveError(PaykitAllowanceError.paymentListPending)
        let manager = PaykitAllowanceManager(
            sdk: harness.sdk,
            executor: harness.executor,
            now: { PaykitAllowanceFixtures.now },
            payableNow: { $0 }
        )
        await manager.activate(identity: Fixtures.identityKey)
        let request = try Fixtures.paymentRequest()
        _ = await manager.processIncomingRequests([request])
        XCTAssertTrue(manager.payable([request]).isEmpty)

        manager.pause(identity: nil)

        XCTAssertEqual(manager.payable([request]).map(\.id), [request.id])
    }

    @MainActor
    func testManagerKeepsNoDeferralFromAPassAllowancesWereTurnedOffDuring() async throws {
        let harness = AllowanceHarness()
        try await harness.sdk.setRecords([Fixtures.record(terms: Fixtures.standardTerms())])
        await harness.payer.setResolveError(PaykitAllowanceError.paymentListPending)
        let manager = PaykitAllowanceManager(
            sdk: harness.sdk,
            executor: harness.executor,
            now: { PaykitAllowanceFixtures.now },
            payableNow: { $0 }
        )
        await manager.activate(identity: Fixtures.identityKey)
        let request = try Fixtures.paymentRequest()
        let gate = await harness.payer.holdNextResolve()

        let pass = Task { await manager.processIncomingRequests([request]) }
        while !harness.log.entries.contains("resolve") {
            await Task.yield()
        }
        manager.pause(identity: nil)
        // Turned back on before the pass ends, so the request is covered again and only the stale activation drops it.
        await manager.activate(identity: Fixtures.identityKey)
        gate.open()
        _ = await pass.value

        XCTAssertEqual(manager.payable([request]).map(\.id), [request.id])
    }

    func testBlockedCandidateStaysManualWithoutAcceptance() async throws {
        let harness = AllowanceHarness()
        await harness.sdk.setCandidates([
            AllowanceHarness.candidate(blocked: .sharedRule(code: "amount_outside_range")),
        ])

        let result = try await harness.executor.autoPay(Fixtures.paymentRequest(), allowances: [Fixtures.allowance()], identity: Fixtures.identityKey)

        XCTAssertEqual(result, .manual)
        let log = harness.log.entries
        XCTAssertTrue(log.contains("evaluateAllowanceCandidates"))
        XCTAssertFalse(log.contains("acceptPaymentRequestAutomatically"))
        XCTAssertFalse(log.contains("reserveAutomaticPayment"))
        XCTAssertFalse(log.contains("resolve"))
        XCTAssertFalse(log.contains("payLightning"))
    }

    func testOverMonthlyCapStaysManualAndNotifiesOnce() async throws {
        let harness = AllowanceHarness()
        try await harness.sdk.setAccountingState(Self.stateNearTheMonthlyCap())
        let request = try Fixtures.paymentRequest()
        let events = AllowanceEventRecorder()

        let first = await harness.executor.autoPay(request, allowances: [Fixtures.allowance()], identity: Fixtures.identityKey)
        let second = await harness.executor.autoPay(request, allowances: [Fixtures.allowance()], identity: Fixtures.identityKey)

        XCTAssertEqual(first, .manual)
        XCTAssertEqual(second, .manual)
        let log = harness.log.entries
        XCTAssertFalse(log.contains("acceptPaymentRequestAutomatically"))
        XCTAssertFalse(log.contains("reserveAutomaticPayment"))
        XCTAssertFalse(log.contains("resolve"))
        let limitEvents = events.events.filter { $0 == .limitReached(counterparty: Fixtures.counterpartyKey, amountSats: 1000) }
        XCTAssertEqual(limitEvents.count, 1)
    }

    func testALedgerOlderThanOneAlreadyReadKeepsTheRequestManual() async throws {
        let harness = AllowanceHarness()
        harness.store.seed(PaykitAllowanceLocalState(ledgerRevisionFloor: 5), identity: Fixtures.identityKey)
        await harness.sdk.setAccountingState(Fixtures.accountingState(revision: 4))

        let result = try await harness.executor.autoPay(Fixtures.paymentRequest(), allowances: [Fixtures.allowance()], identity: Fixtures.identityKey)

        XCTAssertEqual(result, .manual)
        XCTAssertFalse(harness.log.entries.contains("acceptPaymentRequestAutomatically"))
        XCTAssertFalse(harness.log.entries.contains("resolve"))
        let floor = await harness.executor.localState(identity: Fixtures.identityKey).ledgerRevisionFloor
        XCTAssertEqual(floor, 5)
    }

    func testResumingTakesTheLedgerReadNowWhileThisWalletsOwnSpendingStillCounts() async throws {
        let harness = AllowanceHarness()
        await harness.executor.activate(identity: Fixtures.identityKey)
        let spend = PaykitAllowanceLocalState.AutomaticSpend(
            attemptId: "local-1",
            counterparty: Fixtures.counterpartyKey,
            allowanceId: Fixtures.walletAllowanceId,
            amountSats: 49500,
            admittedAt: Fixtures.now
        )
        harness.store.seed(PaykitAllowanceLocalState(ledgerRevisionFloor: 5, automaticSpends: [spend]), identity: Fixtures.identityKey)
        await harness.sdk.setAccountingState(Fixtures.accountingState(revision: 4))

        let pausedBefore = await harness.executor.isLedgerBehind(identity: Fixtures.identityKey)
        try await harness.executor.acceptCurrentLedger(identity: Fixtures.identityKey)
        let pausedAfter = await harness.executor.isLedgerBehind(identity: Fixtures.identityKey)
        let overLimit = try await harness.executor.autoPay(
            Fixtures.paymentRequest(),
            allowances: [Fixtures.allowance()],
            identity: Fixtures.identityKey
        )
        await harness.executor.updateLocalState(identity: Fixtures.identityKey) { $0.automaticSpends = [] }
        let underLimit = try await harness.executor.autoPay(
            Fixtures.paymentRequest(),
            allowances: [Fixtures.allowance()],
            identity: Fixtures.identityKey
        )

        XCTAssertTrue(pausedBefore)
        XCTAssertFalse(pausedAfter)
        XCTAssertEqual(overLimit, .manual)
        XCTAssertEqual(underLimit, .started)
    }

    func testALedgerThatGoesBehindThisWalletDuringAdmissionKeepsTheRequestManual() async throws {
        let harness = AllowanceHarness()
        harness.store.seed(PaykitAllowanceLocalState(ledgerRevisionFloor: 5), identity: Fixtures.identityKey)
        await harness.sdk.queueAccountingStates([Fixtures.accountingState(revision: 5), Fixtures.accountingState(revision: 3)])

        let result = try await harness.executor.autoPay(Fixtures.paymentRequest(), allowances: [Fixtures.allowance()], identity: Fixtures.identityKey)

        XCTAssertEqual(result, .manual)
        XCTAssertFalse(harness.log.entries.contains("acceptPaymentRequestAutomatically"))
        XCTAssertFalse(harness.log.entries.contains("resolve"))
    }

    func testRecoveryLeavesALedgerBehindTheFloorUnwritten() async {
        let harness = AllowanceHarness()
        harness.store.seed(PaykitAllowanceLocalState(ledgerRevisionFloor: 5), identity: Fixtures.identityKey)
        await harness.sdk.setAccountingState(Fixtures.accountingState(revision: 4, requiresReconciliation: true))

        await harness.executor.recover(identity: Fixtures.identityKey)

        XCTAssertFalse(harness.log.entries.contains("reconcileAllowanceAccounting"))
        let floor = await harness.executor.localState(identity: Fixtures.identityKey).ledgerRevisionFloor
        XCTAssertEqual(floor, 5)
    }

    func testAMissingLedgerAfterOneWasReadKeepsTheRequestManual() async throws {
        let harness = AllowanceHarness()
        harness.store.seed(PaykitAllowanceLocalState(ledgerRevisionFloor: 5), identity: Fixtures.identityKey)
        await harness.sdk.setAccountingState(nil)

        let result = try await harness.executor.autoPay(Fixtures.paymentRequest(), allowances: [Fixtures.allowance()], identity: Fixtures.identityKey)

        XCTAssertEqual(result, .manual)
        XCTAssertFalse(harness.log.entries.contains("reconcileAllowanceAccounting"))
        XCTAssertFalse(harness.log.entries.contains("resolve"))
    }

    // MARK: An earlier payment that is open

    private static let earlierTxid = String(repeating: "cd", count: 32)

    func testAnOpenPaymentToTheSamePersonOrToNobodyKnownLeavesTheRequestToTheUserForGood() async throws {
        for contact in [Fixtures.counterpartyKey, nil] {
            let harness = AllowanceHarness()
            harness.dropPayment(Self.earlierTxid, to: contact)
            let request = try Fixtures.paymentRequest()

            let result = await harness.executor.autoPay(request, allowances: [Fixtures.allowance()], identity: Fixtures.identityKey)

            XCTAssertEqual(result, .manual)
            let marked = await harness.sdk.manualOnlyOccurrences
            XCTAssertEqual(marked.map(\.request.paymentRequestId), [request.paymentRequestId])
            XCTAssertEqual(harness.notes.heldRequestTxid(request.id), Self.earlierTxid)
            XCTAssertTrue(Set(harness.log.entries).isDisjoint(with: Self.admissionCalls), "\(harness.log.entries)")
            let journal = await harness.executor.localState(identity: Fixtures.identityKey).journal
            XCTAssertEqual(journal, [])
        }
    }

    func testAnOpenPaymentToSomebodyElseDoesNotHoldTheRequest() async throws {
        let harness = AllowanceHarness()
        harness.dropPayment(Self.earlierTxid, to: Fixtures.otherCounterpartyKey)
        let result = try await harness.executor.autoPay(Fixtures.paymentRequest(), allowances: [Fixtures.allowance()], identity: Fixtures.identityKey)
        XCTAssertEqual(result, .started)
        let marked = await harness.sdk.manualOnlyOccurrences
        XCTAssertEqual(marked, [])
    }

    /// The mark is Paykit's, so it holds also after a restart and once the earlier payment is through.
    func testAMarkedRequestIsNotPaidOnceNothingIsOpenAnyMore() async throws {
        let harness = AllowanceHarness()
        let request = try Fixtures.paymentRequest()
        var occurrence = Fixtures.occurrence(requestId: request.paymentRequestId, attempts: [], allowanceId: nil)
        occurrence.disposition = .manualOnly
        await harness.sdk.setAccountingState(Fixtures.accountingState(occurrences: [occurrence]))

        let result = await harness.executor.autoPay(request, allowances: [Fixtures.allowance()], identity: Fixtures.identityKey)

        XCTAssertEqual(result, .manual)
        XCTAssertTrue(Set(harness.log.entries).isDisjoint(with: Self.admissionCalls))
    }

    /// Kept manual in memory only, it would be paid after a restart.
    func testARequestWaitsForALaterPassWhileSomethingCannotBeReadOrMarked() async throws {
        let request = try Fixtures.paymentRequest()

        let unmarked = AllowanceHarness()
        unmarked.dropPayment(Self.earlierTxid, to: Fixtures.counterpartyKey)
        await unmarked.sdk.setMarkError(AllowanceMockError.unsupported)
        let failedMark = await unmarked.executor.autoPay(request, allowances: [Fixtures.allowance()], identity: Fixtures.identityKey)
        XCTAssertEqual(failedMark, .deferred)
        XCTAssertNil(unmarked.notes.heldRequestTxid(request.id))
        let readsBeforeTheCheck = unmarked.log.entries.filter { $0 == "allowanceAccountingState" }.count
        await unmarked.sdk.setMarkError(nil)
        let nextPass = await unmarked.executor.autoPay(request, allowances: [Fixtures.allowance()], identity: Fixtures.identityKey)
        XCTAssertEqual(nextPass, .manual)

        let unreadable = AllowanceHarness()
        unreadable.openPayments.attemptError = AllowanceMockError.unsupported
        let noJournal = await unreadable.executor.autoPay(request, allowances: [Fixtures.allowance()], identity: Fixtures.identityKey)
        XCTAssertEqual(noJournal, .deferred)
        let marked = await unreadable.sdk.manualOnlyOccurrences
        XCTAssertEqual(marked, [])

        let noLedger = AllowanceHarness()
        await noLedger.sdk.setAccountingError(AllowanceMockError.unsupported)
        let unread = await noLedger.executor.autoPay(request, allowances: [Fixtures.allowance()], identity: Fixtures.identityKey)
        XCTAssertEqual(unread, .deferred)
        for harness in [unmarked, unreadable, noLedger] {
            XCTAssertTrue(Set(harness.log.entries).isDisjoint(with: Self.admissionCalls))
        }

        // Read once more after the check, before anything is accepted
        let laterLoss = AllowanceHarness()
        await laterLoss.sdk.setAccountingError(AllowanceMockError.unsupported, afterReads: readsBeforeTheCheck)
        let lost = await laterLoss.executor.autoPay(request, allowances: [Fixtures.allowance()], identity: Fixtures.identityKey)
        XCTAssertEqual(lost, .deferred)
        XCTAssertFalse(laterLoss.log.entries.contains("acceptPaymentRequestAutomatically"))
    }

    func testARequestWithAPaymentThatRunsOrIsDoneIsNotMarked() async throws {
        let request = try Fixtures.paymentRequest()
        let sent = AllowanceHarness()
        await sent.executor.activate(identity: Fixtures.identityKey)
        _ = await sent.executor.autoPay(request, allowances: [Fixtures.allowance()], identity: Fixtures.identityKey)

        do {
            try await sent.executor.markManualOnly(request)
            XCTFail("it was paid")
        } catch {
            XCTAssertEqual(error as? PaykitAllowanceError, .paymentAlreadyRecorded)
        }
        let marked = await sent.sdk.manualOnlyOccurrences
        XCTAssertEqual(marked, [])

        let free = AllowanceHarness()
        await free.executor.activate(identity: Fixtures.identityKey)
        try await free.executor.markManualOnly(request)
        let markedNow = await free.sdk.manualOnlyOccurrences
        XCTAssertEqual(markedNow.map(\.request.paymentRequestId), [request.paymentRequestId])
    }

    /// Paykit has nothing to mark the request in before allowances are on, and the person must not be paid twice.
    func testARequestTakenOverWhileAllowancesAreOffIsNotPaidOnceTheyAreOn() async throws {
        let request = try Fixtures.paymentRequest()
        for marks in [true, false] {
            let harness = AllowanceHarness()
            await harness.sdk.setAccountingState(nil)
            harness.dropPayment(Self.earlierTxid, to: Fixtures.counterpartyKey)
            let backend = ObservingBackend()
            backend.onSendAgain = { txid, _ in .accepted(txid: txid) }
            let earlierPayments = OnchainEarlierPayments(
                openPayments: harness.notes, wallet: backend, attempts: OnchainSendAttemptService(store: MemoryAttemptStore()),
                requestOfPayment: { _ in nil }, markManualOnly: { try await harness.executor.markManualOnly($0) }
            )
            let asked = await earlierPayments.question(
                before: OnchainNewPayment(address: "bcrt1qnew", contact: request.counterparty), contactName: { _ in nil }
            )
            _ = try await earlierPayments.sendAgain(XCTUnwrap(asked), insteadOf: request) { _, _ in nil }
            let markedWhileOff = await harness.sdk.manualOnlyOccurrences
            XCTAssertEqual(markedWhileOff, [])

            // It went through, so nothing is open any more, and allowances are turned on
            harness.openPayments.entries = []
            await harness.notes.refresh()
            await harness.executor.activate(identity: Fixtures.identityKey)
            await harness.sdk.setMarkError(marks ? nil : AllowanceMockError.unsupported)
            let result = await harness.executor.autoPay(request, allowances: [Fixtures.allowance()], identity: Fixtures.identityKey)
            XCTAssertEqual(result, marks ? .manual : .deferred)
            let marked = await harness.sdk.manualOnlyOccurrences
            XCTAssertEqual(marked.map(\.request.paymentRequestId), marks ? [request.paymentRequestId] : [])
            XCTAssertTrue(Set(harness.log.entries).isDisjoint(with: Self.admissionCalls), "\(harness.log.entries)")
        }
    }

    func testARequestWaitsWhileTheNotesOfThosePaidByHandCannotBeRead() async throws {
        let harness = AllowanceHarness()
        await harness.executor.activate(identity: Fixtures.identityKey)
        harness.notesStore.set(Data("[{".utf8), forKey: OnchainOpenPayments.requestsPaidByHandKey)
        let result = try await harness.executor.autoPay(
            Fixtures.paymentRequest(), allowances: [Fixtures.allowance()], identity: Fixtures.identityKey
        )
        XCTAssertEqual(result, .deferred)
        let marked = await harness.sdk.manualOnlyOccurrences
        XCTAssertEqual(marked, [])
        XCTAssertTrue(Set(harness.log.entries).isDisjoint(with: Self.admissionCalls), "\(harness.log.entries)")
    }

    /// Nothing is sent then, so the request is not taken over. A payment made anyway takes it over also without the mark.
    func testAMarkThatFailsLeavesTheNoteOnlyOfAPaymentThatIsMade() async throws {
        let request = try Fixtures.paymentRequest()
        let harness = AllowanceHarness()
        harness.dropPayment(Self.earlierTxid, to: Fixtures.counterpartyKey)
        await harness.sdk.setMarkError(AllowanceMockError.unsupported)
        let backend = ObservingBackend()
        backend.onSendAgain = { txid, _ in
            XCTFail("sent")
            return .accepted(txid: txid)
        }
        let earlierPayments = OnchainEarlierPayments(
            openPayments: harness.notes, wallet: backend, attempts: OnchainSendAttemptService(store: MemoryAttemptStore()),
            requestOfPayment: { _ in nil }, markManualOnly: { try await harness.executor.markManualOnly($0) }
        )
        let asked = await earlierPayments.question(
            before: OnchainNewPayment(address: "bcrt1qnew", contact: request.counterparty), contactName: { _ in nil }
        )
        let question = try XCTUnwrap(asked)
        for wasPaidByHand in [false, true] {
            if wasPaidByHand {
                _ = await earlierPayments.payAnyway(question, request: request)
                XCTAssertTrue(try harness.notes.isPaidByHand(request.id))
            }
            do {
                _ = try await earlierPayments.sendAgain(question, insteadOf: request) { _, _ in nil }
                XCTFail("sent without the mark")
            } catch {
                XCTAssertTrue(error is AllowanceMockError, "\(error)")
            }
            XCTAssertEqual(try harness.notes.isPaidByHand(request.id), wasPaidByHand)
        }
    }

    /// Paykit reads a mark without a period as one for every period, and writes a timestamp in its own way.
    func testAMarkCountsForItsPeriodHoweverItIsWritten() async throws {
        let start = "2027-01-01T08:00:00Z"
        let request = try Fixtures.subscriptionRequest(period: Paykit.BillingPeriod(startsAt: start, endsAt: "2027-02-01T08:00:00Z"))
        let cases: [(marked: Paykit.AccountingBillingPeriod?, isLeft: Bool)] = [
            (nil, true),
            (Paykit.AccountingBillingPeriod(startsAt: "2027-01-01T08:00:00+00:00", endsAt: "2027-02-01T08:00:00+00:00"), true),
            (Paykit.AccountingBillingPeriod(startsAt: "2027-01-01T08:00:00.000Z", endsAt: "2027-02-01T08:00:00.000Z"), true),
            (Paykit.AccountingBillingPeriod(startsAt: "2026-12-01T08:00:00Z", endsAt: start), false),
        ]
        for (marked, isLeft) in cases {
            let harness = AllowanceHarness()
            await harness.executor.activate(identity: Fixtures.identityKey)
            var occurrence = Fixtures.occurrence(requestId: request.paymentRequestId, attempts: [], allowanceId: nil)
            occurrence.key = Paykit.PaymentOccurrenceKey(
                request: Fixtures.accountingScope(request.paymentRequestId), billingPeriod: marked
            )
            occurrence.disposition = .manualOnly
            await harness.sdk.setAccountingState(Fixtures.accountingState(occurrences: [occurrence]))
            try await harness.executor.markManualOnly(request)
            let added = await harness.sdk.manualOnlyOccurrences
            XCTAssertEqual(added.map(\.billingPeriod?.startsAt), isLeft ? [] : [start], "\(String(describing: marked))")
        }
    }

    func testARequestWaitsForALaterPassWhileTheFloorCannotBeSaved() async throws {
        let harness = AllowanceHarness()
        await harness.sdk.setAccountingState(Fixtures.accountingState(revision: 7))
        harness.store.failSaves()

        let result = try await harness.executor.autoPay(Fixtures.paymentRequest(), allowances: [Fixtures.allowance()], identity: Fixtures.identityKey)

        XCTAssertEqual(result, .deferred)
        XCTAssertFalse(harness.log.entries.contains("acceptPaymentRequestAutomatically"))
        XCTAssertFalse(harness.log.entries.contains("resolve"))
    }

    func testLimitCheckHandsBackARequestWhileTheLedgerIsBehind() async throws {
        let harness = AllowanceHarness()
        harness.store.seed(PaykitAllowanceLocalState(ledgerRevisionFloor: 5), identity: Fixtures.identityKey)
        await harness.sdk.setAccountingState(Fixtures.accountingState(revision: 4))
        let events = AllowanceEventRecorder()

        let request = try Fixtures.paymentRequest()
        let isManual = await harness.executor.exceedsLimits(request, allowances: [Fixtures.allowance()], identity: Fixtures.identityKey)

        XCTAssertTrue(isManual)
        XCTAssertTrue(events.events.isEmpty, "A ledger behind the wallet raises no Limit Reached")
    }

    // MARK: Wallet restore

    func testAWalletRestoreKeepsCoveredRequestsManualAcrossARelaunchUntilResumed() async throws {
        let harness = AllowanceHarness()
        try harness.store.setPausedAfterRestore(true)

        let paused = try await harness.executor.autoPay(Fixtures.paymentRequest(), allowances: [Fixtures.allowance()], identity: Fixtures.identityKey)
        let uncovered = try await harness.executor.autoPay(Fixtures.paymentRequest(), allowances: [], identity: Fixtures.identityKey)
        let relaunched = PaykitAllowanceExecutor(
            sdk: harness.sdk,
            store: harness.store,
            payer: harness.payer,
            lightningLookup: harness.lookup,
            sendHistory: harness.history.history,
            openPayments: harness.notes,
            now: { PaykitAllowanceFixtures.now }
        )
        let pausedAfterRelaunch = try await relaunched.autoPay(
            Fixtures.paymentRequest(),
            allowances: [Fixtures.allowance()],
            identity: Fixtures.identityKey
        )
        let admittedWhilePaused = harness.log.entries.contains("evaluateAllowanceCandidates")
        try await relaunched.resumeAfterRestore()
        let resumed = try await relaunched.autoPay(Fixtures.paymentRequest(), allowances: [Fixtures.allowance()], identity: Fixtures.identityKey)

        XCTAssertEqual(paused, .manual)
        XCTAssertEqual(uncovered, .notCovered)
        XCTAssertEqual(pausedAfterRelaunch, .manual)
        XCTAssertFalse(admittedWhilePaused)
        XCTAssertEqual(resumed, .started)
        let isPaused = await relaunched.isPausedAfterRestore()
        XCTAssertFalse(isPaused)
    }

    func testLimitCheckHandsBackARequestWhileAutomaticPaymentsArePausedAfterARestore() async throws {
        let harness = AllowanceHarness()
        try harness.store.setPausedAfterRestore(true)
        let events = AllowanceEventRecorder()

        let isManual = try await harness.executor.exceedsLimits(
            Fixtures.paymentRequest(),
            allowances: [Fixtures.allowance()],
            identity: Fixtures.identityKey
        )

        XCTAssertTrue(isManual)
        XCTAssertTrue(events.events.isEmpty, "A paused wallet raises no Limit Reached")
    }

    @MainActor
    func testManagerShowsTheRestorePauseToAPayerUntilResumed() async throws {
        let harness = AllowanceHarness()
        try harness.store.setPausedAfterRestore(true)
        try await harness.sdk.setRecords([
            Fixtures.record(localRole: .allowee, terms: Fixtures.standardTerms(), proposedByMe: false),
            Fixtures.record(allowanceId: Fixtures.otherAllowanceId, state: .ended, terms: Fixtures.standardTerms()),
        ])
        let manager = PaykitAllowanceManager(
            sdk: harness.sdk,
            executor: harness.executor,
            now: { PaykitAllowanceFixtures.now },
            payableNow: { $0 }
        )
        await manager.activate(identity: Fixtures.identityKey)
        let pauseWithoutPayerAllowance = manager.automaticPaymentPause

        try await harness.sdk.setRecords([Fixtures.record(terms: Fixtures.standardTerms())])
        await manager.refresh()
        let pauseAsPayer = manager.automaticPaymentPause
        try await manager.resumeAutomaticPayments()

        XCTAssertNil(pauseWithoutPayerAllowance, "Only a wallet with a proposed or accepted allowance it pays through has payments to resume")
        XCTAssertEqual(pauseAsPayer, .walletRestored)
        XCTAssertNil(manager.automaticPaymentPause)
        let isPaused = await harness.executor.isPausedAfterRestore()
        XCTAssertFalse(isPaused)
    }

    @MainActor
    func testResumingTheRestorePauseNeverAcceptsALedgerThatFellBehind() async throws {
        let harness = AllowanceHarness()
        try harness.store.setPausedAfterRestore(true)
        try await harness.sdk.setRecords([Fixtures.record(terms: Fixtures.standardTerms())])
        let manager = PaykitAllowanceManager(
            sdk: harness.sdk,
            executor: harness.executor,
            now: { PaykitAllowanceFixtures.now },
            payableNow: { $0 }
        )
        await manager.activate(identity: Fixtures.identityKey)
        let pauseShown = manager.automaticPaymentPause
        harness.store.seed(PaykitAllowanceLocalState(ledgerRevisionFloor: 5), identity: Fixtures.identityKey)
        await harness.sdk.setAccountingState(Fixtures.accountingState(revision: 4))

        try await manager.resumeAutomaticPayments()

        XCTAssertEqual(pauseShown, .walletRestored)
        XCTAssertEqual(manager.automaticPaymentPause, .ledgerBehind, "The ledger that fell behind gets its own notice")
        let floor = await harness.executor.localState(identity: Fixtures.identityKey).ledgerRevisionFloor
        XCTAssertEqual(floor, 5)
        let isPaused = await harness.executor.isPausedAfterRestore()
        XCTAssertTrue(isPaused)
    }

    @MainActor
    func testResumingTheRestorePauseKeepsItWhenTheLedgerCannotBeRead() async throws {
        let harness = AllowanceHarness()
        try harness.store.setPausedAfterRestore(true)
        harness.store.seed(PaykitAllowanceLocalState(ledgerRevisionFloor: 1), identity: Fixtures.identityKey)
        try await harness.sdk.setRecords([Fixtures.record(terms: Fixtures.standardTerms())])
        let manager = PaykitAllowanceManager(
            sdk: harness.sdk,
            executor: harness.executor,
            now: { PaykitAllowanceFixtures.now },
            payableNow: { $0 }
        )
        await manager.activate(identity: Fixtures.identityKey)
        await harness.sdk.setAccountingError(AllowanceMockError.unsupported)

        do {
            try await manager.resumeAutomaticPayments()
            XCTFail("A ledger that cannot be read must fail the Resume")
        } catch {}

        XCTAssertEqual(manager.automaticPaymentPause, .walletRestored)
        let isPaused = await harness.executor.isPausedAfterRestore()
        XCTAssertTrue(isPaused)
    }

    @MainActor
    func testManagerExplainsALedgerBehindThisWalletWhenARestoreAlsoPausedPayments() async throws {
        let harness = AllowanceHarness()
        try harness.store.setPausedAfterRestore(true)
        harness.store.seed(PaykitAllowanceLocalState(ledgerRevisionFloor: 5), identity: Fixtures.identityKey)
        await harness.sdk.setAccountingState(Fixtures.accountingState(revision: 4))
        try await harness.sdk.setRecords([Fixtures.record(terms: Fixtures.standardTerms())])
        let manager = PaykitAllowanceManager(
            sdk: harness.sdk,
            executor: harness.executor,
            now: { PaykitAllowanceFixtures.now },
            payableNow: { $0 }
        )

        await manager.activate(identity: Fixtures.identityKey)

        XCTAssertEqual(manager.automaticPaymentPause, .ledgerBehind)
    }

    func testRestoringAWalletPayloadPausesAutomaticPaymentsBeforeItsPaykitState() async throws {
        let store = AllowanceMemoryStore()
        var restoredWhilePaused: [Bool] = []
        let restoreState: (PaykitPaymentStateBackup, Bool) async throws -> Void = { _, hasLedger in
            XCTAssertTrue(hasLedger)
            let isPaused = try store.isPausedAfterRestore()
            restoredWhilePaused.append(isPaused)
        }

        try await BackupService.restorePaykitPaymentState(from: Self.walletPayload(), allowanceStore: store, restore: restoreState)
        let pausedWithoutPaymentState = try store.isPausedAfterRestore()
        try store.setPausedAfterRestore(false)
        try await BackupService.restorePaykitPaymentState(
            from: Self.walletPayload(paymentState: PaykitPaymentStateBackup(subscriptions: [:], pendingProofs: []), sdkState: "state"),
            allowanceStore: store,
            restore: restoreState
        )

        XCTAssertTrue(pausedWithoutPaymentState, "A backup without payment state still pauses automatic payments")
        XCTAssertEqual(restoredWhilePaused, [true], "The pause is saved before the payment state is restored")
        XCTAssertTrue(try store.isPausedAfterRestore())
    }

    func testAPauseThatCannotBeSavedFailsTheWalletRestore() async throws {
        let store = AllowanceFailingPauseStore()
        var restored = false

        do {
            try await BackupService.restorePaykitPaymentState(
                from: Self.walletPayload(paymentState: PaykitPaymentStateBackup(subscriptions: [:], pendingProofs: [])),
                allowanceStore: store
            ) { _, _ in restored = true }
            XCTFail("A restore that cannot pause automatic payments must fail")
        } catch {}

        XCTAssertFalse(restored)
    }

    func testLimitCheckHandsBackARequestCoveredOnlyByLimitsThisWalletDoesNotCheck() async throws {
        let harness = AllowanceHarness()
        let events = AllowanceEventRecorder()
        let allowance = try XCTUnwrap(PaykitAllowance(record: Fixtures.record(terms: Fixtures.customTerms(lifetimeAmountLimit: "0.001"))))

        let isManual = try await harness.executor.exceedsLimits(Fixtures.paymentRequest(), allowances: [allowance], identity: Fixtures.identityKey)

        XCTAssertTrue(isManual)
        XCTAssertTrue(events.events.isEmpty, "An allowance with limits this wallet does not check raises no Limit Reached")
    }

    func testLimitCheckHandsBackARequestOnlyAnAllowanceWithUncheckedLimitsFitsWithoutLimitReached() async throws {
        let harness = AllowanceHarness()
        let events = AllowanceEventRecorder()

        let isManual = try await harness.executor.exceedsLimits(
            Fixtures.paymentRequest(amount: "0.0002"),
            allowances: Self.checkedAndUncheckedAllowances(),
            identity: Fixtures.identityKey
        )

        XCTAssertTrue(isManual)
        XCTAssertTrue(events.events.isEmpty, "A request an allowance still fits raises no Limit Reached")
    }

    func testAutomaticPaymentAsksWithoutLimitReachedWhenOnlyAnAllowanceWithUncheckedLimitsFits() async throws {
        let candidateSets: [(name: String, unchecked: Paykit.AllowanceAccountingBlock?)] = [
            ("unchecked candidate unblocked", nil),
            ("unchecked candidate blocked", .sharedRule(code: "no_eligible_endpoint")),
        ]

        for candidateSet in candidateSets {
            let harness = AllowanceHarness()
            await harness.sdk.setCandidates(Self.checkedAndUncheckedCandidates(
                checked: .sharedRule(code: "amount_outside_range"),
                unchecked: candidateSet.unchecked
            ))
            let events = AllowanceEventRecorder()

            let result = try await harness.executor.autoPay(
                Fixtures.paymentRequest(amount: "0.0002"),
                allowances: Self.checkedAndUncheckedAllowances(),
                identity: Fixtures.identityKey
            )

            XCTAssertEqual(result, .manual, candidateSet.name)
            XCTAssertFalse(harness.log.entries.contains("acceptPaymentRequestAutomatically"), candidateSet.name)
            XCTAssertTrue(events.events.isEmpty, "\(candidateSet.name): a request an allowance still fits raises no Limit Reached")
        }
    }

    func testACheckedAllowanceTheSdkBlocksStaysManualWithoutLimitReachedWhenItFits() async throws {
        let harness = AllowanceHarness()
        let lowCapId = "10000000-0000-4000-8000-000000000000"
        await harness.sdk.setCandidates([
            AllowanceHarness.candidate(blocked: .sharedRule(code: "no_eligible_endpoint")),
            Paykit.AllowanceCandidate(allowanceId: lowCapId, eligiblePaymentEndpointIdentifiers: [Fixtures.lightningIdentifier], blocked: nil),
        ])
        let events = AllowanceEventRecorder()

        let result = try await harness.executor.autoPay(
            Fixtures.paymentRequest(amount: "0.00002"),
            allowances: [Fixtures.allowance(), Fixtures.allowance(allowanceId: lowCapId, perPaymentMaxSats: 1000)],
            identity: Fixtures.identityKey
        )

        XCTAssertEqual(result, .manual)
        XCTAssertFalse(harness.log.entries.contains("acceptPaymentRequestAutomatically"))
        XCTAssertTrue(events.events.isEmpty, "A checked allowance that fits but the SDK blocks raises no Limit Reached")
    }

    func testAllowancesThatAllEndedHereHandTheRequestBackWithoutLimitReached() async throws {
        let request = try Fixtures.paymentRequest(amount: "0.0002")
        let ended = PaykitAllowanceLocalState(endedAllowanceIds: [PaykitAllowance.scopedId(
            counterparty: Fixtures.counterpartyKey,
            allowanceId: Fixtures.walletAllowanceId
        )])
        let events = AllowanceEventRecorder()
        let handBack = AllowanceHarness()
        handBack.store.seed(ended, identity: Fixtures.identityKey)
        let online = AllowanceHarness()
        online.store.seed(ended, identity: Fixtures.identityKey)
        await online.sdk.setCandidates([AllowanceHarness.candidate(blocked: .sharedRule(code: "amount_outside_range"))])

        let isManual = await handBack.executor.exceedsLimits(request, allowances: [Fixtures.allowance()], identity: Fixtures.identityKey)
        let result = await online.executor.autoPay(request, allowances: [Fixtures.allowance()], identity: Fixtures.identityKey)

        XCTAssertTrue(isManual)
        XCTAssertEqual(result, .manual)
        XCTAssertTrue(events.events.isEmpty, "An allowance ended here raises no Limit Reached, even while the SDK still lists it")
    }

    func testAutomaticPaymentPaysThroughTheAllowanceWithCheckedLimitsWhenItFits() async throws {
        let harness = AllowanceHarness()
        await harness.sdk.setCandidates(Self.checkedAndUncheckedCandidates(checked: nil, unchecked: nil).reversed())

        let isManual = try await harness.executor.exceedsLimits(
            Fixtures.paymentRequest(),
            allowances: Self.checkedAndUncheckedAllowances(),
            identity: Fixtures.identityKey
        )
        let result = try await harness.executor.autoPay(
            Fixtures.paymentRequest(),
            allowances: Self.checkedAndUncheckedAllowances(),
            identity: Fixtures.identityKey
        )

        XCTAssertFalse(isManual, "A request a checked allowance fits waits for the node")
        XCTAssertEqual(result, .started)
        let selections = await harness.sdk.selections
        XCTAssertEqual(selections.map(\.allowanceId), [Fixtures.walletAllowanceId])
    }

    func testARequestNoAllowanceFitsRaisesLimitReached() async throws {
        let unchecked = [Fixtures.allowance(perPaymentMaxSats: 50000, hasUncheckedLimits: true)]
        let request = try Fixtures.paymentRequest(amount: "0.001")
        let handBack = AllowanceHarness()
        let events = AllowanceEventRecorder()

        let isManual = await handBack.executor.exceedsLimits(request, allowances: unchecked, identity: Fixtures.identityKey)
        let handBackEvents = events.events
        let online = AllowanceHarness()
        let result = await online.executor.autoPay(request, allowances: unchecked, identity: Fixtures.identityKey)

        XCTAssertTrue(isManual)
        XCTAssertEqual(handBackEvents, [.limitReached(counterparty: Fixtures.counterpartyKey, amountSats: 100_000)])
        XCTAssertEqual(result, .manual)
        XCTAssertEqual(events.events.filter { $0 == .limitReached(counterparty: Fixtures.counterpartyKey, amountSats: 100_000) }.count, 2)
    }

    /// A Bitkit-style allowance with a 5,000-sat cap and another with a 50,000-sat cap and limits this wallet does not check.
    private static func checkedAndUncheckedAllowances() -> [PaykitAllowance] {
        [
            Fixtures.allowance(),
            Fixtures.allowance(allowanceId: Fixtures.otherAllowanceId, perPaymentMaxSats: 50000, monthlyLimitSats: 500_000, hasUncheckedLimits: true),
        ]
    }

    private static func checkedAndUncheckedCandidates(
        checked: Paykit.AllowanceAccountingBlock?,
        unchecked: Paykit.AllowanceAccountingBlock?
    ) -> [Paykit.AllowanceCandidate] {
        [
            AllowanceHarness.candidate(blocked: checked),
            Paykit.AllowanceCandidate(
                allowanceId: Fixtures.otherAllowanceId,
                eligiblePaymentEndpointIdentifiers: [Fixtures.lightningIdentifier],
                blocked: unchecked
            ),
        ]
    }

    private static func walletPayload(paymentState: PaykitPaymentStateBackup? = nil, sdkState: String? = nil) -> WalletBackupV1 {
        WalletBackupV1(
            version: 1,
            createdAt: 1,
            transfers: [],
            privatePaykitHighestReservedReceiveIndexByAddressType: nil,
            paykitSdkBackupState: sdkState,
            watchOnlyAccounts: nil,
            watchOnlyAccountAllocationState: nil,
            paykitPaymentState: paymentState
        )
    }

    // MARK: Limits

    func testOnlyAllowancesWithLimitsThisWalletChecksPayAutomatically() async throws {
        let cases: [(name: String, terms: Paykit.AllowanceTerms, expected: PaykitAllowanceAutoPayResult)] = try [
            ("Bitkit's own monthly terms", Fixtures.standardTerms(), .started),
            ("a lifetime limit", Fixtures.customTerms(lifetimeAmountLimit: "0.001"), .manual),
            ("a payment count limit", Fixtures.customTerms(monthlyPaymentCountLimit: 3), .manual),
            ("another period", Fixtures.customTerms(otherPeriodLimits: [Fixtures.weeklyLimit()]), .manual),
        ]

        for testCase in cases {
            let harness = AllowanceHarness()
            let events = AllowanceEventRecorder()
            let allowance = try XCTUnwrap(PaykitAllowance(record: Fixtures.record(terms: testCase.terms)), testCase.name)

            let result = try await harness.executor.autoPay(Fixtures.paymentRequest(), allowances: [allowance], identity: Fixtures.identityKey)

            XCTAssertEqual(result, testCase.expected, testCase.name)
            if testCase.expected == .manual {
                XCTAssertFalse(harness.log.entries.contains("acceptPaymentRequestAutomatically"), testCase.name)
                XCTAssertFalse(harness.log.entries.contains("resolve"), testCase.name)
                XCTAssertTrue(events.events.isEmpty, "\(testCase.name) raises no Limit Reached")
            }
        }
    }

    func testAnAutomaticPaymentRaisesTheLedgerFloor() async throws {
        let harness = AllowanceHarness()
        await harness.sdk.setAccountingState(Fixtures.accountingState(revision: 7))

        _ = try await harness.executor.autoPay(Fixtures.paymentRequest(), allowances: [Fixtures.allowance()], identity: Fixtures.identityKey)

        let floor = await harness.executor.localState(identity: Fixtures.identityKey).ledgerRevisionFloor
        XCTAssertEqual(floor, 7)
    }

    func testLocalSpendingAboveTheLedgersKeepsTheRequestManual() async throws {
        let harness = AllowanceHarness()
        let spend = try PaykitAllowanceLocalState.AutomaticSpend(
            attemptId: "local-1",
            counterparty: Fixtures.counterpartyKey,
            allowanceId: Fixtures.walletAllowanceId,
            amountSats: 49500,
            admittedAt: XCTUnwrap(PaykitAllowanceTime.parse("2026-09-20T10:00:00Z"))
        )
        harness.store.seed(PaykitAllowanceLocalState(automaticSpends: [spend]), identity: Fixtures.identityKey)

        let result = try await harness.executor.autoPay(Fixtures.paymentRequest(), allowances: [Fixtures.allowance()], identity: Fixtures.identityKey)

        XCTAssertEqual(result, .manual)
        XCTAssertFalse(harness.log.entries.contains("acceptPaymentRequestAutomatically"))
        XCTAssertFalse(harness.log.entries.contains("resolve"))
    }

    func testAnAutomaticPaymentCountsLocallyUntilItFails() async throws {
        let harness = AllowanceHarness()
        await harness.executor.activate(identity: Fixtures.identityKey)

        _ = try await harness.executor.autoPay(Fixtures.paymentRequest(), allowances: [Fixtures.allowance()], identity: Fixtures.identityKey)
        let spends = await harness.executor.localState(identity: Fixtures.identityKey).automaticSpends
        await harness.executor.lightningPaymentSettled(paymentHash: AllowanceHarness.paymentHash, succeeded: false)

        XCTAssertEqual(spends.map(\.attemptId), [AllowanceSdkMock.automaticAttemptId])
        XCTAssertEqual(spends.map(\.amountSats), [1000])
        let remaining = await harness.executor.localState(identity: Fixtures.identityKey).automaticSpends
        XCTAssertTrue(remaining.isEmpty)
    }

    func testAFailedAutomaticPaymentSendsItsAcceptanceOnceItSettles() async throws {
        let harness = AllowanceHarness()
        await harness.executor.activate(identity: Fixtures.identityKey)

        _ = try await harness.executor.autoPay(Fixtures.paymentRequest(), allowances: [Fixtures.allowance()], identity: Fixtures.identityKey)
        XCTAssertFalse(harness.log.entries.contains("processOutboundPrivateMessages"))
        await harness.executor.lightningPaymentSettled(paymentHash: AllowanceHarness.paymentHash, succeeded: false)

        await Self.waitUntil { harness.log.entries.contains("processOutboundPrivateMessages") }
        XCTAssertEqual(harness.log.entries.filter { $0 == "processOutboundPrivateMessages" }.count, 1)
    }

    func testRecoveryDropsTheSpendOfAFailedAttemptTheJournalNoLongerHolds() async throws {
        let harness = AllowanceHarness()
        let spend = PaykitAllowanceLocalState.AutomaticSpend(
            attemptId: "trimmed-1",
            counterparty: Fixtures.counterpartyKey,
            allowanceId: Fixtures.walletAllowanceId,
            amountSats: 1000,
            admittedAt: Fixtures.now
        )
        harness.store.seed(PaykitAllowanceLocalState(automaticSpends: [spend]), identity: Fixtures.identityKey)
        try await harness.sdk.setAccountingState(Fixtures.accountingState(occurrences: [
            Fixtures.occurrence(requestId: "trimmed-1", attempts: [Fixtures.attemptRecord(id: "trimmed-1", status: .failed)]),
        ]))

        await harness.executor.recover(identity: Fixtures.identityKey)

        let spends = await harness.executor.localState(identity: Fixtures.identityKey).automaticSpends
        XCTAssertTrue(spends.isEmpty)
    }

    func testSpendingTheLedgerLacksAddsToTheLedgersOwn() async throws {
        let harness = AllowanceHarness()
        let spend = PaykitAllowanceLocalState.AutomaticSpend(
            attemptId: "local-1",
            counterparty: Fixtures.counterpartyKey,
            allowanceId: Fixtures.walletAllowanceId,
            amountSats: 25000,
            admittedAt: Fixtures.now
        )
        harness.store.seed(PaykitAllowanceLocalState(automaticSpends: [spend]), identity: Fixtures.identityKey)
        try await harness.sdk.setAccountingState(Fixtures.accountingState(occurrences: [
            Fixtures.occurrence(requestId: "other-install", attempts: [
                Fixtures.attemptRecord(id: "other-1", amount: "0.00025", status: .succeeded),
            ]),
        ]))

        let result = try await harness.executor.autoPay(Fixtures.paymentRequest(), allowances: [Fixtures.allowance()], identity: Fixtures.identityKey)

        XCTAssertEqual(result, .manual)
        XCTAssertFalse(harness.log.entries.contains("acceptPaymentRequestAutomatically"))
    }

    func testARequestThisWalletAlreadyPaidNeverPaysAutomaticallyAgain() async throws {
        let harness = AllowanceHarness()
        let request = try Fixtures.paymentRequest()
        harness.store.seed(
            PaykitAllowanceLocalState(journal: [Self.journalEntry(
                attemptId: AllowanceSdkMock.automaticAttemptId, request: request, stage: .sent, paymentHash: AllowanceHarness.paymentHash
            )]),
            identity: Fixtures.identityKey
        )

        let result = await harness.executor.autoPay(request, allowances: [Fixtures.allowance()], identity: Fixtures.identityKey)

        XCTAssertEqual(result, .manual)
        XCTAssertFalse(harness.log.entries.contains("acceptPaymentRequestAutomatically"))
        XCTAssertFalse(harness.log.entries.contains("resolve"))
    }

    func testRecoveryKeepsASentAttemptTheLedgerStillHoldsAsPrepared() async throws {
        let harness = AllowanceHarness()
        let request = try Fixtures.paymentRequest()
        let spend = PaykitAllowanceLocalState.AutomaticSpend(
            attemptId: AllowanceSdkMock.automaticAttemptId,
            counterparty: Fixtures.counterpartyKey,
            allowanceId: Fixtures.walletAllowanceId,
            amountSats: 1000,
            admittedAt: Fixtures.now
        )
        harness.store.seed(
            PaykitAllowanceLocalState(
                journal: [Self.journalEntry(
                    attemptId: AllowanceSdkMock.automaticAttemptId, request: request, stage: .sent, paymentHash: AllowanceHarness.paymentHash
                )],
                automaticSpends: [spend]
            ),
            identity: Fixtures.identityKey
        )
        try await harness.sdk.setAccountingState(Fixtures.accountingState(occurrences: [
            Fixtures.occurrence(requestId: request.paymentRequestId, attempts: [
                Fixtures.attemptRecord(id: AllowanceSdkMock.automaticAttemptId, status: .prepared),
            ]),
        ]))

        await harness.executor.recover(identity: Fixtures.identityKey)

        let outcomes = await harness.sdk.recordedOutcomes
        XCTAssertTrue(outcomes.isEmpty)
        let local = await harness.executor.localState(identity: Fixtures.identityKey)
        XCTAssertEqual(local.automaticSpends, [spend])
        XCTAssertEqual(local.journal.map(\.stage), [.sent])
    }

    func testAnAllowanceSeenEndedNeverPaysAutomaticallyAgain() async throws {
        let harness = AllowanceHarness()
        await harness.executor.rememberEndedAllowances(identity: Fixtures.identityKey, allowances: [Fixtures.allowance(state: .ended)])

        let result = try await harness.executor.autoPay(Fixtures.paymentRequest(), allowances: [Fixtures.allowance()], identity: Fixtures.identityKey)

        XCTAssertEqual(result, .manual)
        XCTAssertFalse(harness.log.entries.contains("acceptPaymentRequestAutomatically"))
        XCTAssertFalse(harness.log.entries.contains("resolve"))
    }

    func testAnEndSavedDuringAHandoffReachesTheSdkAfterIt() async throws {
        let harness = AllowanceHarness()
        let gate = await harness.sdk.holdNextBegin()
        let payment = Task {
            try await harness.executor.autoPay(Fixtures.paymentRequest(), allowances: [Fixtures.allowance()], identity: Fixtures.identityKey)
        }
        await Self.waitUntil { harness.log.entries.contains("beginPaymentExecution") }

        let end = Task {
            try await harness.executor.rememberEnding(identity: Fixtures.identityKey, allowances: [Fixtures.allowance()]) {
                harness.log.append("endAllowance")
            }
        }
        try await Task.sleep(nanoseconds: 50_000_000)

        XCTAssertFalse(harness.log.entries.contains("endAllowance"))
        let during = await harness.executor.localState(identity: Fixtures.identityKey)
        XCTAssertTrue(during.endedAllowanceIds.isEmpty)
        gate.open()
        _ = try await payment.value
        try await end.value
        XCTAssertTrue(harness.log.entries.contains("endAllowance"))
        let after = await harness.executor.localState(identity: Fixtures.identityKey)
        XCTAssertEqual(after.endedAllowanceIds, [Fixtures.allowance().scopedId])
    }

    func testRequestAbovePerPaymentLimitNotifiesOnceWhenTheSdkBlocksIt() async throws {
        let harness = AllowanceHarness()
        await harness.sdk.setCandidates([AllowanceHarness.candidate(blocked: .sharedRule(code: "per_payment_amount_exceeded"))])
        let request = try Fixtures.paymentRequest()
        let allowance = Fixtures.allowance(perPaymentMaxSats: 500)
        let events = AllowanceEventRecorder()

        let first = await harness.executor.autoPay(request, allowances: [allowance], identity: Fixtures.identityKey)
        let second = await harness.executor.autoPay(request, allowances: [allowance], identity: Fixtures.identityKey)

        XCTAssertEqual(first, .manual)
        XCTAssertEqual(second, .manual)
        let limitEvents = events.events.filter { $0 == .limitReached(counterparty: Fixtures.counterpartyKey, amountSats: 1000) }
        XCTAssertEqual(limitEvents.count, 1)
    }

    func testAnUnsavedSpendStopsTheAttemptBeforeAnythingIsConsumed() async throws {
        let harness = AllowanceHarness()
        harness.store.seed(PaykitAllowanceLocalState(ledgerRevisionFloor: 1), identity: Fixtures.identityKey)
        harness.store.failSaves()

        let result = try await harness.executor.autoPay(Fixtures.paymentRequest(), allowances: [Fixtures.allowance()], identity: Fixtures.identityKey)

        XCTAssertEqual(result, .manual)
        XCTAssertFalse(harness.log.entries.contains("beginPaymentExecution"))
        XCTAssertFalse(harness.log.entries.contains("consumePaymentList"))
        let outcomes = await harness.sdk.recordedOutcomes
        XCTAssertEqual(outcomes, [Paykit.PaymentOutcomeReport(attemptId: AllowanceSdkMock.automaticAttemptId, outcome: .failed)])
    }

    func testAPaymentThatFailsInsideAutoPaySendsItsAcceptanceOnce() async throws {
        let harness = AllowanceHarness()
        // The payee's list cannot be consumed after the attempt's journal entry is saved, so the failure is recorded with it.
        await harness.payer.setConsumeError(AllowanceMockError.unsupported)

        _ = try await harness.executor.autoPay(Fixtures.paymentRequest(), allowances: [Fixtures.allowance()], identity: Fixtures.identityKey)

        await Self.waitUntil { harness.log.entries.contains("processOutboundPrivateMessages") }
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(harness.log.entries.filter { $0 == "processOutboundPrivateMessages" }.count, 1)
    }

    func testPaymentIsNotSentWhenTheSendingStageCannotBeSaved() async throws {
        let harness = AllowanceHarness()
        harness.store.failSavesOnceSpent()
        let request = try Fixtures.paymentRequest()

        let result = await harness.executor.autoPay(request, allowances: [Fixtures.allowance()], identity: Fixtures.identityKey)

        XCTAssertEqual(result, .manual)
        XCTAssertFalse(harness.log.entries.contains("payLightning"))
        let outcomes = await harness.sdk.recordedOutcomes
        XCTAssertEqual(outcomes, [Paykit.PaymentOutcomeReport(attemptId: AllowanceSdkMock.automaticAttemptId, outcome: .failed)])
        let listOutcomes = await harness.payer.paymentListOutcomes
        XCTAssertEqual(listOutcomes, [.definitePreBroadcastFailure])
    }

    func testReservationBlockedForAReasonOtherThanALimitRaisesNoLimitReached() async throws {
        let harness = AllowanceHarness()
        await harness.sdk.setAutomaticReservation(.blocked(reason: .manualOnly))
        let events = AllowanceEventRecorder()

        let result = try await harness.executor.autoPay(Fixtures.paymentRequest(), allowances: [Fixtures.allowance()], identity: Fixtures.identityKey)

        XCTAssertEqual(result, .manual)
        XCTAssertFalse(events.events.contains {
            if case .limitReached = $0 {
                true
            } else {
                false
            }
        })
    }

    func testBlockedReservationMarksThePaymentManualOnly() async throws {
        let harness = AllowanceHarness()
        await harness.sdk.setAutomaticReservation(.blocked(reason: .sharedRule(code: "period_amount_limit")))
        let request = try Fixtures.paymentRequest()

        let result = await harness.executor.autoPay(request, allowances: [Fixtures.allowance()], identity: Fixtures.identityKey)

        XCTAssertEqual(result, .manual)
        let manualOnly = await harness.sdk.manualOnlyOccurrences
        XCTAssertEqual(manualOnly, [
            Paykit.PaymentOccurrence(
                request: Paykit.PaymentRequestScope(
                    counterparty: request.counterparty,
                    paymentRequestId: request.paymentRequestId
                ),
                billingPeriod: nil
            ),
        ])
        let log = harness.log.entries
        XCTAssertFalse(log.contains("beginPaymentExecution"))
        XCTAssertFalse(log.contains("payLightning"))
        let journal = await harness.executor.localState(identity: Fixtures.identityKey).journal
        XCTAssertEqual(journal, [])
    }

    func testARequestKeptManualAfterItsAcceptanceSendsTheAcceptanceAtOnce() async throws {
        let harness = AllowanceHarness()
        await harness.sdk.setAutomaticReservation(.blocked(reason: .sharedRule(code: "period_amount_limit")))
        let request = try Fixtures.paymentRequest()

        let result = await harness.executor.autoPay(request, allowances: [Fixtures.allowance()], identity: Fixtures.identityKey)

        XCTAssertEqual(result, .manual)
        let log = harness.log.entries
        let acceptIndex = try XCTUnwrap(log.firstIndex(of: "acceptPaymentRequestAutomatically"))
        let sendIndex = try XCTUnwrap(log.firstIndex(of: "processOutboundPrivateMessages"))
        XCTAssertLessThan(acceptIndex, sendIndex)
    }

    func testAnAutomaticPaymentAsksForABackupBeforeItLeavesTheWallet() async throws {
        let harness = AllowanceHarness()
        let request = try Fixtures.paymentRequest()
        let sentBeforeBackup = AllowanceFlags()
        let associatedBeforeBackup = AllowanceFlags()
        let subscription = PaykitAllowanceExecutor.eventPublisher.filter { $0 == .paymentLeaving }.sink { _ in
            sentBeforeBackup.append(harness.log.entries.contains("payLightning"))
            associatedBeforeBackup.append(harness.log.entries.contains("associateLightningPayment"))
        }
        defer { subscription.cancel() }

        let result = await harness.executor.autoPay(request, allowances: [Fixtures.allowance()], identity: Fixtures.identityKey)

        XCTAssertEqual(result, .started)
        XCTAssertEqual(sentBeforeBackup.values, [false], "The backup is asked for once, before the payment is sent")
        XCTAssertEqual(associatedBeforeBackup.values, [true], "The backup holds a proof that already knows the payment hash")
        let journal = await harness.executor.localState(identity: Fixtures.identityKey).journal
        XCTAssertEqual(journal.map(\.stage), [.sent])
    }

    func testARequestCountsAsPaidOnlyOnceItsPaymentMayHaveLeft() throws {
        let request = try Fixtures.paymentRequest()
        let other = try Fixtures.paymentRequest(id: "550e8400-e29b-41d4-a716-446655440002")
        let stages: [PaykitAllowanceLocalState.Stage] = [.prepared, .submitted, .sending, .sent, .succeeded, .failed, .unknown]
        for stage in stages {
            let state = PaykitAllowanceLocalState(journal: [Self.journalEntry(attemptId: "attempt", request: request, stage: stage)])
            XCTAssertEqual(state.hasSentPayment(request.id), [.sending, .sent, .succeeded, .unknown].contains(stage), "\(stage)")
            XCTAssertFalse(state.hasSentPayment(other.id), "\(stage)")
        }
    }

    func testBlockedBeginRecordsAFailedOutcome() async throws {
        let harness = AllowanceHarness()
        await harness.sdk.setBeginDecision(.blocked(reason: .manualOnly))

        let result = try await harness.executor.autoPay(Fixtures.paymentRequest(), allowances: [Fixtures.allowance()], identity: Fixtures.identityKey)

        XCTAssertEqual(result, .manual)
        let outcomes = await harness.sdk.recordedOutcomes
        XCTAssertEqual(outcomes, [Paykit.PaymentOutcomeReport(attemptId: AllowanceSdkMock.automaticAttemptId, outcome: .failed)])
        let journal = await harness.executor.localState(identity: Fixtures.identityKey).journal
        XCTAssertEqual(journal.map(\.stage), [.failed])
        let log = harness.log.entries
        XCTAssertFalse(log.contains("consumePaymentList"))
        XCTAssertFalse(log.contains("prepareProof"))
        XCTAssertFalse(log.contains("payLightning"))
    }

    func testClaimFailureStaysManualBeforeAnyAcceptance() async throws {
        let harness = AllowanceHarness()
        await harness.payer.setClaimError(PaykitPaymentRequestError.requestUnavailable)

        let result = try await harness.executor.autoPay(Fixtures.paymentRequest(), allowances: [Fixtures.allowance()], identity: Fixtures.identityKey)

        XCTAssertEqual(result, .manual)
        let log = harness.log.entries
        XCTAssertTrue(log.contains("claimForExecution"))
        XCTAssertFalse(log.contains("acceptPaymentRequestAutomatically"))
        XCTAssertFalse(log.contains("reserveAutomaticPayment"))
        XCTAssertFalse(log.contains("payLightning"))
    }

    func testRefusedAcceptanceDropsTheIntentButAnInterruptedOneKeepsIt() async throws {
        let harness = AllowanceHarness()
        let request = try Fixtures.paymentRequest()
        await harness.sdk.setAcceptError(PaykitError.Policy(code: "refused", context: "refused"))

        let refused = await harness.executor.autoPay(request, allowances: [Fixtures.allowance()], identity: Fixtures.identityKey)

        XCTAssertEqual(refused, .manual)
        var intents = await harness.payer.acceptanceIntents
        XCTAssertEqual(intents, [], "A refused Acceptance leaves nothing to reconcile")

        await harness.sdk.setAcceptError(PaykitError.Transport(code: "timeout", context: "interrupted"))
        let interrupted = await harness.executor.autoPay(request, allowances: [Fixtures.allowance()], identity: Fixtures.identityKey)

        XCTAssertEqual(interrupted, .manual)
        intents = await harness.payer.acceptanceIntents
        XCTAssertEqual(intents, [request.id], "An interrupted response may follow a committed Acceptance")
        XCTAssertFalse(harness.log.entries.contains("reserveAutomaticPayment"))
    }

    func testNodeRejectionBeforeRoutingReleasesThePaymentListAndRecordsAFailure() async throws {
        let harness = AllowanceHarness()
        await harness.payer.setLightningError(AllowanceMockError.unsupported)

        let result = try await harness.executor.autoPay(Fixtures.paymentRequest(), allowances: [Fixtures.allowance()], identity: Fixtures.identityKey)

        XCTAssertEqual(result, .manual)
        let listOutcomes = await harness.payer.paymentListOutcomes
        XCTAssertEqual(listOutcomes, [.definitePreBroadcastFailure])
        let outcomes = await harness.sdk.recordedOutcomes
        XCTAssertEqual(outcomes, [Paykit.PaymentOutcomeReport(attemptId: AllowanceSdkMock.automaticAttemptId, outcome: .failed)])
        XCTAssertTrue(harness.log.entries.contains("failLightningPayment"))
    }

    func testRefusedLightningPaymentIsJournaledUnsentBeforeItsProofIsCleared() async throws {
        let harness = AllowanceHarness()
        await harness.payer.setLightningError(PaykitPaymentRequestError.requestUnavailable)
        await harness.payer.readJournalOnNodeRejection(harness.store, identity: Fixtures.identityKey)

        _ = try await harness.executor.autoPay(Fixtures.paymentRequest(), allowances: [Fixtures.allowance()], identity: Fixtures.identityKey)

        let stages = await harness.payer.journalStagesOnNodeRejection
        XCTAssertEqual(stages, [.submitted], "Recovery after a kill here finds an unsent attempt and fails it")
    }

    func testUncertainLightningSubmissionErrorKeepsTheReservation() async throws {
        let harness = AllowanceHarness()
        await harness.payer.setLightningError(AllowanceMockError.unsupported)
        await harness.payer.setLightningErrorIsDefinite(false)
        await harness.payer.readJournalOnNodeRejection(harness.store, identity: Fixtures.identityKey)

        let result = try await harness.executor.autoPay(Fixtures.paymentRequest(), allowances: [Fixtures.allowance()], identity: Fixtures.identityKey)

        XCTAssertEqual(result, .started)
        let stages = await harness.payer.journalStagesOnNodeRejection
        XCTAssertEqual(stages, [.sending], "A send that may have reached the node stays sending")
        let listOutcomes = await harness.payer.paymentListOutcomes
        XCTAssertEqual(listOutcomes, [.uncertain])
        let outcomes = await harness.sdk.recordedOutcomes
        XCTAssertEqual(outcomes, [Paykit.PaymentOutcomeReport(attemptId: AllowanceSdkMock.automaticAttemptId, outcome: .unknown)])
    }

    func testSettlementDuringTheSendIsNotReplacedBySent() async throws {
        let harness = AllowanceHarness()
        let gate = await harness.payer.holdLightning()
        let request = try Fixtures.paymentRequest()
        await harness.executor.activate(identity: Fixtures.identityKey)

        let caller = Task { await harness.executor.autoPay(request, allowances: [Fixtures.allowance()], identity: Fixtures.identityKey) }
        await Self.waitUntil { harness.log.entries.contains("payLightning") }
        await harness.executor.lightningPaymentSettled(paymentHash: AllowanceHarness.paymentHash, succeeded: true)
        gate.open()
        _ = await caller.value

        let journal = await harness.executor.localState(identity: Fixtures.identityKey).journal
        XCTAssertEqual(journal.map(\.stage), [.succeeded])
    }

    func testAllowancesTurnedOffWhileTheIntentIsSavedDropItBeforeAcceptance() async throws {
        let harness = AllowanceHarness()
        let gate = await harness.payer.holdNextIntent()
        await harness.executor.activate(identity: Fixtures.identityKey)

        let caller = Task {
            try await harness.executor.autoPay(Fixtures.paymentRequest(), allowances: [Fixtures.allowance()], identity: Fixtures.identityKey)
        }
        await Self.waitUntil { harness.log.entries.contains("recordAcceptanceIntent") }
        await harness.executor.pause(identity: Fixtures.identityKey)
        gate.open()

        let result = try await caller.value
        XCTAssertEqual(result, .manual)
        XCTAssertTrue(harness.log.entries.contains("discardAcceptanceIntent"))
        XCTAssertFalse(harness.log.entries.contains("acceptPaymentRequestAutomatically"))
    }

    func testAllowancesTurnedOffWhileTheAcceptanceWaitsForTheSdkLockLeaveTheRequestWithoutAcceptance() async throws {
        let harness = AllowanceHarness()
        let executor = harness.executor
        await executor.activate(identity: Fixtures.identityKey)
        await harness.sdk.setBeforeAcceptance { await executor.pause(identity: Fixtures.identityKey) }

        let result = try await executor.autoPay(Fixtures.paymentRequest(), allowances: [Fixtures.allowance()], identity: Fixtures.identityKey)

        XCTAssertEqual(result, .manual)
        XCTAssertTrue(harness.log.entries.contains("discardAcceptanceIntent"))
        XCTAssertFalse(harness.log.entries.contains("acceptPaymentRequestAutomatically"))
        XCTAssertFalse(harness.log.entries.contains("payLightning"))
    }

    func testAPaymentSentBeforeAllowancesTurnedOffStillSettles() async throws {
        let harness = AllowanceHarness()
        let gate = await harness.payer.holdLightning()
        let request = try Fixtures.paymentRequest()
        await harness.executor.activate(identity: Fixtures.identityKey)

        let caller = Task { await harness.executor.autoPay(request, allowances: [Fixtures.allowance()], identity: Fixtures.identityKey) }
        await Self.waitUntil { harness.log.entries.contains("payLightning") }
        await harness.executor.pause(identity: Fixtures.identityKey)
        gate.open()
        _ = await caller.value
        await harness.executor.lightningPaymentSettled(paymentHash: AllowanceHarness.paymentHash, succeeded: true)

        let journal = await harness.executor.localState(identity: Fixtures.identityKey).journal
        XCTAssertEqual(journal.map(\.stage), [.succeeded])
    }

    func testRecoveryLeavesTheAttemptOfAPaymentInProgressAlone() async throws {
        let harness = AllowanceHarness()
        let gate = await harness.payer.holdLightning()
        let request = try Fixtures.paymentRequest()
        try await harness.sdk.setAccountingState(Fixtures.accountingState(occurrences: [
            Fixtures.occurrence(
                requestId: request.paymentRequestId,
                attempts: [Fixtures.attemptRecord(id: AllowanceSdkMock.automaticAttemptId, status: .prepared)]
            ),
        ]))
        await harness.executor.activate(identity: Fixtures.identityKey)

        let caller = Task { await harness.executor.autoPay(request, allowances: [Fixtures.allowance()], identity: Fixtures.identityKey) }
        await Self.waitUntil { harness.log.entries.contains("payLightning") }
        await harness.executor.recover(identity: Fixtures.identityKey)
        let outcomesDuringTheSend = await harness.sdk.recordedOutcomes
        gate.open()
        _ = await caller.value

        XCTAssertEqual(outcomesDuringTheSend, [], "A node restart during the send must not fail the attempt being sent")
        let journal = await harness.executor.localState(identity: Fixtures.identityKey).journal
        XCTAssertEqual(journal.map(\.stage), [.sent])
    }

    /// Spark's start recovers the open attempts and lets a waiting request be paid at the same time.
    func testRecoveryLeavesAPaymentAloneThatWentOutWhileItLookedUpAnother() async throws {
        let harness = AllowanceHarness()
        let request = try Fixtures.paymentRequest()
        let otherHash = String(repeating: "3", count: 64)
        let other = PaykitAllowanceLocalState.JournalEntry(
            attemptId: "other", isAutomatic: true,
            requestId: PaykitPaymentRequest.ID(paymentRequestId: "req-other", counterparty: request.counterparty),
            allowanceId: nil, amountSats: 1, paymentEndpointIdentifier: "", paymentHash: otherHash, onchainAddress: nil,
            transactionId: nil, stage: .sent, createdAt: Fixtures.now
        )
        harness.store.seed(PaykitAllowanceLocalState(journal: [other]), identity: Fixtures.identityKey)
        try await harness.sdk.setAccountingState(Fixtures.accountingState(occurrences: [
            Fixtures.occurrence(requestId: "req-other", attempts: [Fixtures.attemptRecord(id: "other", status: .unknown)]),
            Fixtures.occurrence(
                requestId: request.paymentRequestId,
                attempts: [Fixtures.attemptRecord(id: AllowanceSdkMock.automaticAttemptId, status: .prepared)]
            ),
        ]))
        await harness.lookup.setStatuses([otherHash: .pending])
        let gate = await harness.lookup.holdNextLookup()
        await harness.executor.activate(identity: Fixtures.identityKey)

        let recovery = Task { await harness.executor.recover(identity: Fixtures.identityKey) }
        await Self.waitUntil { harness.log.entries.contains("lightningStatus") }
        let result = await harness.executor.autoPay(request, allowances: [Fixtures.allowance()], identity: Fixtures.identityKey)
        gate.open()
        await recovery.value

        XCTAssertEqual(result, .started)
        let outcomes = await harness.sdk.recordedOutcomes
        XCTAssertEqual(outcomes, [], "A payment that went out must not be taken for one that was never sent")
        let journal = await harness.executor.localState(identity: Fixtures.identityKey).journal
        XCTAssertEqual(journal.first { $0.attemptId == AllowanceSdkMock.automaticAttemptId }?.stage, .sent)
    }

    // MARK: Cancellation

    func testLightningPaymentStillStartsWhenItsCallerIsCancelledDuringTheSend() async throws {
        let harness = AllowanceHarness()
        let gate = await harness.payer.holdLightning()
        let request = try Fixtures.paymentRequest()

        let caller = Task { await harness.executor.autoPay(request, allowances: [Fixtures.allowance()], identity: Fixtures.identityKey) }
        await Self.waitUntil { harness.log.entries.contains("payLightning") }
        caller.cancel()
        gate.open()
        let result = await caller.value

        XCTAssertEqual(result, .started)
        let journal = await harness.executor.localState(identity: Fixtures.identityKey).journal
        XCTAssertEqual(journal.map(\.stage), [.sent])
        let outcomes = await harness.sdk.recordedOutcomes
        XCTAssertEqual(outcomes, [], "The settlement event, not the caller, records a Lightning outcome")
        let listOutcomes = await harness.payer.paymentListOutcomes
        XCTAssertEqual(listOutcomes, [.uncertain])
    }

    func testOnchainAutoPaymentFeeIsNotSpentOutsideTheAllowance() async throws {
        let harness = AllowanceHarness(payment: AllowanceHarness.onchainPayment())

        let result = try await harness.executor.autoPay(Fixtures.paymentRequest(), allowances: [Fixtures.allowance()], identity: Fixtures.identityKey)

        XCTAssertEqual(result, .manual)
        XCTAssertFalse(harness.log.entries.contains("claimForExecution"))
        XCTAssertFalse(harness.log.entries.contains("acceptPaymentRequestAutomatically"))
        let outcomes = await harness.sdk.recordedOutcomes
        XCTAssertEqual(outcomes, [])
    }

    // MARK: Settlement and recovery

    func testLightningSettlementRecordsSuccessForTheJournaledAttempt() async throws {
        let harness = AllowanceHarness()
        let request = try Fixtures.paymentRequest()
        harness.store.seed(
            PaykitAllowanceLocalState(journal: [Self.journalEntry(
                attemptId: "attempt-1",
                request: request,
                stage: .sent,
                paymentHash: AllowanceHarness.paymentHash
            )]),
            identity: Fixtures.identityKey
        )
        await harness.executor.activate(identity: Fixtures.identityKey)
        let events = AllowanceEventRecorder()

        await harness.executor.lightningPaymentSettled(paymentHash: String(repeating: "f", count: 64), succeeded: true)
        let outcomesForUnknownHash = await harness.sdk.recordedOutcomes
        XCTAssertEqual(outcomesForUnknownHash, [])

        await harness.executor.lightningPaymentSettled(paymentHash: AllowanceHarness.paymentHash.uppercased(), succeeded: true)

        let outcomes = await harness.sdk.recordedOutcomes
        XCTAssertEqual(outcomes, [Paykit.PaymentOutcomeReport(attemptId: "attempt-1", outcome: .succeeded)])
        let journal = await harness.executor.localState(identity: Fixtures.identityKey).journal
        XCTAssertEqual(journal.map(\.stage), [.succeeded])
        let paidEvents = events.events.filter {
            $0 == .paidAutomatically(counterparty: Fixtures.counterpartyKey, amountSats: 1000, paymentId: AllowanceHarness.paymentHash)
        }
        XCTAssertEqual(paidEvents.count, 1)
        XCTAssertEqual(harness.log.entries.filter { $0 == "payLightning" || $0 == "payOnchain" }, [])
    }

    func testExecutionStartupErrorReleasesTheReservation() async throws {
        let harness = AllowanceHarness()
        await harness.sdk.setBeginError(AllowanceMockError.unsupported)

        let result = try await harness.executor.autoPay(Fixtures.paymentRequest(), allowances: [Fixtures.allowance()], identity: Fixtures.identityKey)

        XCTAssertEqual(result, .manual)
        let outcomes = await harness.sdk.recordedOutcomes
        XCTAssertEqual(outcomes, [Paykit.PaymentOutcomeReport(attemptId: AllowanceSdkMock.automaticAttemptId, outcome: .failed)])
        XCTAssertFalse(harness.log.entries.contains("payLightning"))
    }

    func testRefusedAcceptanceKeepsAnIntentTheManualFlowSaved() async throws {
        let harness = AllowanceHarness()
        let request = try Fixtures.paymentRequest()
        await harness.payer.seedAcceptanceIntent(request.id)
        await harness.sdk.setAcceptError(AllowanceMockError.unsupported)

        _ = await harness.executor.autoPay(request, allowances: [Fixtures.allowance()], identity: Fixtures.identityKey)

        let intents = await harness.payer.acceptanceIntents
        XCTAssertEqual(intents, [request.id])
        XCTAssertFalse(harness.log.entries.contains("discardAcceptanceIntent"))
    }

    func testRecoveryAnnouncesAnAutomaticPaymentItSettles() async throws {
        let harness = AllowanceHarness()
        let request = try Fixtures.paymentRequest()
        let paidHash = String(repeating: "1", count: 64)
        try await harness.sdk.setAccountingState(Fixtures.accountingState(revision: 4, occurrences: [
            Fixtures.occurrence(requestId: "req-sent-paid", attempts: [Fixtures.attemptRecord(id: "sent-paid", status: .submitted)]),
        ]))
        harness.store.seed(
            PaykitAllowanceLocalState(journal: [Self.journalEntry(attemptId: "sent-paid", request: request, stage: .sent, paymentHash: paidHash)]),
            identity: Fixtures.identityKey
        )
        await harness.lookup.setStatuses([paidHash: .succeeded(preimage: String(repeating: "0", count: 64))])
        let events = AllowanceEventRecorder()

        await harness.executor.recover(identity: Fixtures.identityKey)

        let paid = events.events.filter { $0 == .paidAutomatically(counterparty: Fixtures.counterpartyKey, amountSats: 1000, paymentId: paidHash) }
        XCTAssertEqual(paid.count, 1)
    }

    func testRecoveryAnnouncesAPaymentReconciliationAlreadySettled() async throws {
        let harness = AllowanceHarness()
        let request = try Fixtures.paymentRequest()
        let paidHash = String(repeating: "1", count: 64)
        try await harness.sdk.setAccountingState(Fixtures.accountingState(revision: 4, occurrences: [
            Fixtures.occurrence(requestId: "req-settled", attempts: [Fixtures.attemptRecord(id: "settled", status: .succeeded)]),
        ]))
        harness.store.seed(
            PaykitAllowanceLocalState(journal: [Self.journalEntry(attemptId: "settled", request: request, stage: .sent, paymentHash: paidHash)]),
            identity: Fixtures.identityKey
        )
        let events = AllowanceEventRecorder()

        await harness.executor.recover(identity: Fixtures.identityKey)
        await harness.executor.recover(identity: Fixtures.identityKey)

        let journal = await harness.executor.localState(identity: Fixtures.identityKey).journal
        XCTAssertEqual(journal.map(\.stage), [.succeeded])
        let paid = events.events.filter { $0 == .paidAutomatically(counterparty: Fixtures.counterpartyKey, amountSats: 1000, paymentId: paidHash) }
        XCTAssertEqual(paid.count, 1)
    }

    func testSettlementAndRecoveryAnnounceOnePaymentOnce() async throws {
        let harness = AllowanceHarness()
        let request = try Fixtures.paymentRequest()
        let paidHash = String(repeating: "1", count: 64)
        try await harness.sdk.setAccountingState(Fixtures.accountingState(revision: 4, occurrences: [
            Fixtures.occurrence(requestId: "req-sent", attempts: [Fixtures.attemptRecord(id: "sent", status: .submitted)]),
        ]))
        harness.store.seed(
            PaykitAllowanceLocalState(journal: [Self.journalEntry(attemptId: "sent", request: request, stage: .sent, paymentHash: paidHash)]),
            identity: Fixtures.identityKey
        )
        await harness.lookup.setStatuses([paidHash: .succeeded(preimage: String(repeating: "0", count: 64))])
        await harness.executor.activate(identity: Fixtures.identityKey)
        let events = AllowanceEventRecorder()

        await harness.executor.lightningPaymentSettled(paymentHash: paidHash, succeeded: true)
        await harness.executor.recover(identity: Fixtures.identityKey)
        await harness.executor.lightningPaymentSettled(paymentHash: paidHash, succeeded: true)

        let paid = events.events.filter { $0 == .paidAutomatically(counterparty: Fixtures.counterpartyKey, amountSats: 1000, paymentId: paidHash) }
        XCTAssertEqual(paid.count, 1)
    }

    func testLimitCheckIgnoresAnExpiredAllowance() async throws {
        let harness = AllowanceHarness()
        let active = Fixtures.allowance(allowanceId: "active", perPaymentMaxSats: 500)
        let expired = Fixtures.allowance(allowanceId: "expired", perPaymentMaxSats: 5000, expiresAt: Fixtures.now.addingTimeInterval(-60))

        let exceeds = try await harness.executor.exceedsLimits(
            Fixtures.paymentRequest(),
            allowances: [active, expired],
            identity: Fixtures.identityKey
        )

        XCTAssertTrue(exceeds, "Only an allowance active now can take a request")
    }

    func testPaymentListReleasedBeforeBroadcastIsReleasedAgainOnlyForItsOwner() async throws {
        let harness = AllowanceHarness()
        await harness.payer.setLightningError(AllowanceMockError.unsupported)

        _ = try await harness.executor.autoPay(Fixtures.paymentRequest(), allowances: [Fixtures.allowance()], identity: Fixtures.identityKey)

        let listOutcomes = await harness.payer.paymentListOutcomes
        XCTAssertEqual(listOutcomes, [.definitePreBroadcastFailure])
        let owners = await harness.payer.releaseOwners
        XCTAssertEqual(
            owners,
            [AllowanceSdkMock.automaticAttemptId],
            "The failure record releases only a list this attempt still owns, so another payment's consumption is left alone"
        )
        let journal = await harness.executor.localState(identity: Fixtures.identityKey).journal
        XCTAssertEqual(journal.map(\.paymentListVersion), [nil])
    }

    func testFailedAutomaticPaymentReleasesThePaymentListItConsumed() async throws {
        let harness = AllowanceHarness()
        let request = try Fixtures.paymentRequest()
        harness.store.seed(
            PaykitAllowanceLocalState(journal: [Self.journalEntry(
                attemptId: "sent", request: request, stage: .sent, paymentHash: AllowanceHarness.paymentHash, paymentListVersion: 7
            )]),
            identity: Fixtures.identityKey
        )
        await harness.executor.activate(identity: Fixtures.identityKey)

        await harness.executor.lightningPaymentSettled(paymentHash: AllowanceHarness.paymentHash, succeeded: false)

        let released = await harness.payer.releasedLists
        XCTAssertEqual(released, [.init(publicKey: Fixtures.counterpartyKey, version: 7, previousVersion: 6)])
    }

    func testRecoverySettlesARestoredSubmittedAttemptFromTheNode() async throws {
        let harness = AllowanceHarness()
        let request = try Fixtures.paymentRequest()
        let paidHash = String(repeating: "1", count: 64)
        try await harness.sdk.setAccountingState(Fixtures.accountingState(revision: 4, occurrences: [
            Fixtures.occurrence(requestId: "req-restored", attempts: [Fixtures.attemptRecord(id: "restored", status: .submitted)]),
        ]))
        let captured = PaykitAllowanceLocalState(journal: [
            Self.journalEntry(attemptId: "restored", request: request, stage: .submitted, paymentHash: paidHash),
        ])
        try harness.store.seed(PaykitAllowanceStateBackup(captured).restored(), identity: Fixtures.identityKey)
        await harness.lookup.setStatuses([paidHash: .succeeded(preimage: String(repeating: "0", count: 64))])

        await harness.executor.recover(identity: Fixtures.identityKey)

        let outcomes = await harness.sdk.recordedOutcomes
        XCTAssertEqual(outcomes.map(\.outcome), [.succeeded])
        let journal = await harness.executor.localState(identity: Fixtures.identityKey).journal
        XCTAssertEqual(journal.map(\.stage), [.succeeded])
    }

    func testRecoveryLeavesARestoredAttemptOpenUntilTheNodeCanAnswer() async throws {
        let harness = AllowanceHarness()
        let request = try Fixtures.paymentRequest()
        let paidHash = String(repeating: "1", count: 64)
        try await harness.sdk.setAccountingState(Fixtures.accountingState(revision: 4, occurrences: [
            Fixtures.occurrence(requestId: "req-restored", attempts: [Fixtures.attemptRecord(id: "restored", status: .submitted)]),
        ]))
        let captured = PaykitAllowanceLocalState(journal: [
            Self.journalEntry(attemptId: "restored", request: request, stage: .submitted, paymentHash: paidHash),
        ])
        try harness.store.seed(PaykitAllowanceStateBackup(captured).restored(), identity: Fixtures.identityKey)
        // A restore activates allowances before the node starts, so its payment history is not there yet.
        await harness.lookup.setStatuses([paidHash: .unavailable])

        await harness.executor.recover(identity: Fixtures.identityKey)

        let outcomesBeforeStart = await harness.sdk.recordedOutcomes
        XCTAssertTrue(outcomesBeforeStart.isEmpty)
        let journalBeforeStart = await harness.executor.localState(identity: Fixtures.identityKey).journal
        XCTAssertEqual(journalBeforeStart.map(\.stage), [.submitted])

        await harness.lookup.setStatuses([paidHash: .succeeded(preimage: String(repeating: "0", count: 64))])
        await harness.executor.recover(identity: Fixtures.identityKey)

        let outcomes = await harness.sdk.recordedOutcomes
        XCTAssertEqual(outcomes.map(\.outcome), [.succeeded])
        let journal = await harness.executor.localState(identity: Fixtures.identityKey).journal
        XCTAssertEqual(journal.map(\.stage), [.succeeded])
    }

    func testPaymentListIsNotConsumedWhenItsVersionCannotBeJournaled() async {
        let harness = AllowanceHarness()
        await harness.payer.failSavesOnListRead(harness.store)

        _ = try? await harness.executor.autoPay(Fixtures.paymentRequest(), allowances: [Fixtures.allowance()], identity: Fixtures.identityKey)

        XCTAssertFalse(harness.log.entries.contains("consumePaymentList"), "A restart must find every consumed list in the journal")
    }

    func testPaymentListIsNotConsumedWhenTheAttemptWasNeverJournaled() async {
        let harness = AllowanceHarness()
        await harness.sdk.failJournalAfterReservation(harness.store)

        _ = try? await harness.executor.autoPay(Fixtures.paymentRequest(), allowances: [Fixtures.allowance()], identity: Fixtures.identityKey)

        let journal = await harness.executor.localState(identity: Fixtures.identityKey).journal
        XCTAssertFalse(journal.contains { $0.attemptId == AllowanceSdkMock.automaticAttemptId && $0.paymentListVersion != nil })
        XCTAssertFalse(
            harness.log.entries.contains("consumePaymentList"),
            "Later saves succeed, but recovery would not find this attempt, so its list must not be consumed"
        )
    }

    func testAutomaticPaymentConsumesThePaymentListAsItsAttempt() async throws {
        let harness = AllowanceHarness()

        _ = try await harness.executor.autoPay(Fixtures.paymentRequest(), allowances: [Fixtures.allowance()], identity: Fixtures.identityKey)

        let owners = await harness.payer.consumeOwners
        XCTAssertEqual(owners, [AllowanceSdkMock.automaticAttemptId])
    }

    func testRecoveryRetriesAPaymentListReleaseThatCouldNotBeSaved() async throws {
        let harness = AllowanceHarness()
        let request = try Fixtures.paymentRequest()
        try await harness.sdk.setAccountingState(Fixtures.accountingState(revision: 4, occurrences: [
            Fixtures.occurrence(requestId: "req-failed", attempts: [Fixtures.attemptRecord(id: "failed", status: .failed)]),
        ]))
        harness.store.seed(
            PaykitAllowanceLocalState(journal: [Self.journalEntry(attemptId: "failed", request: request, stage: .failed, paymentListVersion: 5)]),
            identity: Fixtures.identityKey
        )
        await harness.payer.setReleaseSucceeds(false)

        await harness.executor.recover(identity: Fixtures.identityKey)
        let kept = await harness.executor.localState(identity: Fixtures.identityKey).journal.map(\.paymentListVersion)
        await harness.payer.setReleaseSucceeds(true)
        await harness.executor.recover(identity: Fixtures.identityKey)
        await harness.executor.recover(identity: Fixtures.identityKey)

        XCTAssertEqual(kept, [5], "A release that could not be saved keeps the version for the next recovery")
        let owners = await harness.payer.releaseOwners
        XCTAssertEqual(owners, ["failed", "failed"], "Recovery retries once, as the attempt that consumed the list, then stops")
        let journal = await harness.executor.localState(identity: Fixtures.identityKey).journal
        XCTAssertEqual(journal.map(\.paymentListVersion), [nil])
    }

    func testRecoveryReleasesThePaymentListOfAnAttemptKilledBeforeSending() async throws {
        let harness = AllowanceHarness()
        let request = try Fixtures.paymentRequest()
        try await harness.sdk.setAccountingState(Fixtures.accountingState(revision: 4, occurrences: [
            Fixtures.occurrence(requestId: "req-killed", attempts: [Fixtures.attemptRecord(id: "killed", status: .submitted)]),
        ]))
        harness.store.seed(
            PaykitAllowanceLocalState(journal: [Self.journalEntry(attemptId: "killed", request: request, stage: .submitted, paymentListVersion: 3)]),
            identity: Fixtures.identityKey
        )

        await harness.executor.recover(identity: Fixtures.identityKey)

        let released = await harness.payer.releasedLists
        XCTAssertEqual(released, [.init(publicKey: Fixtures.counterpartyKey, version: 3, previousVersion: 2)])
        let owners = await harness.payer.releaseOwners
        XCTAssertEqual(owners, ["killed"], "Only the attempt that consumed the list gives it back")
    }

    func testRecoveryReleasesThePaymentListOfAnAttemptReconciliationFailed() async throws {
        let harness = AllowanceHarness()
        let request = try Fixtures.paymentRequest()
        try await harness.sdk.setAccountingState(Fixtures.accountingState(revision: 4, occurrences: [
            Fixtures.occurrence(requestId: "req-failed", attempts: [Fixtures.attemptRecord(id: "failed", status: .failed)]),
        ]))
        harness.store.seed(
            PaykitAllowanceLocalState(journal: [Self.journalEntry(attemptId: "failed", request: request, stage: .sent, paymentListVersion: 5)]),
            identity: Fixtures.identityKey
        )

        await harness.executor.recover(identity: Fixtures.identityKey)
        await harness.executor.recover(identity: Fixtures.identityKey)

        let journal = await harness.executor.localState(identity: Fixtures.identityKey).journal
        XCTAssertEqual(journal.map(\.stage), [.failed])
        let released = await harness.payer.releasedLists
        XCTAssertEqual(released, [.init(publicKey: Fixtures.counterpartyKey, version: 5, previousVersion: 4)])
        // No proof follows the failure, so the acceptance queued for it goes out once.
        await Self.waitUntil { harness.log.entries.contains("processOutboundPrivateMessages") }
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(harness.log.entries.filter { $0 == "processOutboundPrivateMessages" }.count, 1)
    }

    func testRecoveryNeverReleasesAListASettlementReleasedWhileItWaited() async throws {
        let harness = AllowanceHarness()
        let first = try Fixtures.paymentRequest()
        let second = try Fixtures.paymentRequest(id: "550e8400-e29b-41d4-a716-446655440002")
        let secondHash = String(repeating: "2", count: 64)
        try await harness.sdk.setAccountingState(Fixtures.accountingState(revision: 4, occurrences: [
            Fixtures.occurrence(requestId: "req-a", attempts: [Fixtures.attemptRecord(id: "a", status: .failed)]),
            Fixtures.occurrence(requestId: "req-b", attempts: [Fixtures.attemptRecord(id: "b", status: .failed)]),
        ]))
        harness.store.seed(
            PaykitAllowanceLocalState(journal: [
                Self.journalEntry(attemptId: "a", request: first, stage: .sent, paymentListVersion: 5),
                Self.journalEntry(attemptId: "b", request: second, stage: .sent, paymentHash: secondHash, paymentListVersion: 7),
            ]),
            identity: Fixtures.identityKey
        )
        await harness.executor.activate(identity: Fixtures.identityKey)
        let gate = await harness.payer.holdNextRelease()

        let recovery = Task { await harness.executor.recover(identity: Fixtures.identityKey) }
        await Self.waitUntil { harness.log.entries.contains("releaseConsumedPaymentList") }
        await harness.executor.lightningPaymentSettled(paymentHash: secondHash, succeeded: false)
        gate.open()
        await recovery.value

        let released = await harness.payer.releasedLists.map(\.version)
        XCTAssertEqual(released.filter { $0 == 7 }.count, 1, "The second attempt's list is released once, by the settlement")
    }

    func testSettlementNeverReleasesAListRecoveryReleasedWhileItRecorded() async throws {
        let harness = AllowanceHarness()
        let request = try Fixtures.paymentRequest()
        try await harness.sdk.setAccountingState(Fixtures.accountingState(revision: 4, occurrences: [
            Fixtures.occurrence(requestId: "req-a", attempts: [Fixtures.attemptRecord(id: "a", status: .failed)]),
        ]))
        harness.store.seed(
            PaykitAllowanceLocalState(journal: [Self.journalEntry(
                attemptId: "a", request: request, stage: .sent, paymentHash: AllowanceHarness.paymentHash, paymentListVersion: 5
            )]),
            identity: Fixtures.identityKey
        )
        await harness.executor.activate(identity: Fixtures.identityKey)
        let gate = await harness.sdk.holdNextOutcome()

        let settlement = Task { await harness.executor.lightningPaymentSettled(paymentHash: AllowanceHarness.paymentHash, succeeded: false) }
        await Self.waitUntil { harness.log.entries.contains("recordPaymentOutcome") }
        await harness.executor.recover(identity: Fixtures.identityKey)
        gate.open()
        await settlement.value

        let released = await harness.payer.releasedLists.map(\.version)
        XCTAssertEqual(released, [5], "The list is released once, by recovery")
    }

    func testRecoveryNeverReleasesAListASettlementReleasedWhileItLookedUpThePayment() async throws {
        let harness = AllowanceHarness()
        let request = try Fixtures.paymentRequest()
        try await harness.sdk.setAccountingState(Fixtures.accountingState(revision: 4, occurrences: [
            Fixtures.occurrence(requestId: "req-a", attempts: [Fixtures.attemptRecord(id: "a", status: .submitted)]),
        ]))
        harness.store.seed(
            PaykitAllowanceLocalState(journal: [Self.journalEntry(
                attemptId: "a", request: request, stage: .sent, paymentHash: AllowanceHarness.paymentHash, paymentListVersion: 5
            )]),
            identity: Fixtures.identityKey
        )
        await harness.lookup.setStatuses([AllowanceHarness.paymentHash: .failed])
        await harness.executor.activate(identity: Fixtures.identityKey)
        let gate = await harness.lookup.holdNextLookup()

        let recovery = Task { await harness.executor.recover(identity: Fixtures.identityKey) }
        await Self.waitUntil { harness.log.entries.contains("lightningStatus") }
        await harness.executor.lightningPaymentSettled(paymentHash: AllowanceHarness.paymentHash, succeeded: false)
        gate.open()
        await recovery.value

        let released = await harness.payer.releasedLists.map(\.version)
        XCTAssertEqual(released, [5], "The list is released once, by the settlement")
    }

    func testRecoveryReleasesThePaymentListOfAFailureThatCouldNotBeSaved() async throws {
        let harness = AllowanceHarness()
        await harness.payer.setLightningError(AllowanceMockError.unsupported)
        await harness.payer.failSavesOnNodeRejection(harness.store)

        _ = try await harness.executor.autoPay(Fixtures.paymentRequest(), allowances: [Fixtures.allowance()], identity: Fixtures.identityKey)

        let listOutcomes = await harness.payer.paymentListOutcomes
        XCTAssertEqual(listOutcomes, [.definitePreBroadcastFailure])
        let releasedWhileSavesFail = await harness.payer.releasedLists
        XCTAssertEqual(releasedWhileSavesFail, [], "A failure that can't be saved leaves the release to the recovery that saves it")

        harness.store.restoreSaves()
        try await harness.sdk.setAccountingState(Fixtures.accountingState(revision: 4, occurrences: [
            Fixtures.occurrence(requestId: "req-a", attempts: [Fixtures.attemptRecord(id: AllowanceSdkMock.automaticAttemptId, status: .failed)]),
        ]))
        await harness.executor.recover(identity: Fixtures.identityKey)
        await harness.executor.recover(identity: Fixtures.identityKey)

        let released = await harness.payer.releasedLists
        XCTAssertEqual(released.count, 1, "Recovery releases the list once, from the journal")
    }

    func testRecoveryResolvesOpenAttemptsWithoutPayingAgain() async throws {
        let harness = AllowanceHarness()
        let request = try Fixtures.paymentRequest()
        let paidHash = String(repeating: "1", count: 64)
        let pendingHash = String(repeating: "2", count: 64)
        try await harness.sdk.setAccountingState(Fixtures.accountingState(revision: 4, occurrences: [
            Fixtures.occurrence(requestId: "req-prepared", attempts: [Fixtures.attemptRecord(id: "prepared", status: .prepared)]),
            Fixtures.occurrence(requestId: "req-old-epoch", attempts: [Fixtures.attemptRecord(id: "old-epoch", status: .prepared, epoch: "epoch-0")]),
            Fixtures.occurrence(requestId: "req-never-sent", attempts: [Fixtures.attemptRecord(id: "never-sent", status: .submitted)]),
            Fixtures.occurrence(requestId: "req-sent-paid", attempts: [Fixtures.attemptRecord(id: "sent-paid", status: .submitted)]),
            Fixtures.occurrence(requestId: "req-sent-pending", attempts: [Fixtures.attemptRecord(id: "sent-pending", status: .submitted)]),
            Fixtures.occurrence(requestId: "req-done", attempts: [Fixtures.attemptRecord(id: "done", status: .succeeded)]),
        ]))
        harness.store.seed(
            PaykitAllowanceLocalState(journal: [
                Self.journalEntry(attemptId: "prepared", request: request, stage: .prepared),
                Self.journalEntry(attemptId: "never-sent", request: request, stage: .submitted),
                Self.journalEntry(attemptId: "sent-paid", request: request, stage: .sent, paymentHash: paidHash),
                Self.journalEntry(attemptId: "sent-pending", request: request, stage: .sent, paymentHash: pendingHash),
            ]),
            identity: Fixtures.identityKey
        )
        await harness.lookup.setStatuses([paidHash: .succeeded(preimage: String(repeating: "0", count: 64)), pendingHash: .pending])

        await harness.executor.recover(identity: Fixtures.identityKey)

        let outcomes = await harness.sdk.recordedOutcomes
        XCTAssertEqual(
            Dictionary(uniqueKeysWithValues: outcomes.map { ($0.attemptId, $0.outcome) }),
            ["prepared": .failed, "never-sent": .failed, "sent-paid": .succeeded, "sent-pending": .unknown]
        )
        XCTAssertEqual(outcomes.count, 4)
        let journal = await harness.executor.localState(identity: Fixtures.identityKey).journal
        XCTAssertEqual(
            Dictionary(uniqueKeysWithValues: journal.map { ($0.attemptId, $0.stage) }),
            ["prepared": .failed, "never-sent": .failed, "sent-paid": .succeeded, "sent-pending": .unknown]
        )
        let payerCalls = await harness.payer.callCount
        XCTAssertEqual(payerCalls, 0, "Recovery must never touch the payer, so nothing is paid twice")
        XCTAssertEqual(harness.log.entries.filter { $0 == "payLightning" || $0 == "payOnchain" }, [])
        let reconciliations = await harness.sdk.reconciliations
        XCTAssertEqual(reconciliations.count, 0)
    }

    // MARK: Manual payments

    func testManualPaymentThrowsWhenTheRequestIsAlreadyRecorded() async throws {
        let harness = AllowanceHarness()
        await harness.executor.activate(identity: Fixtures.identityKey)
        await harness.sdk.setManualReservation(.blocked(reason: .paymentAlreadyRecorded))
        let request = try Fixtures.paymentRequest()

        do {
            _ = try await harness.executor.beginManualPayment(request, paymentEndpointIdentifier: Fixtures.lightningIdentifier)
            XCTFail("Expected alreadyRecorded")
        } catch PaykitAllowanceManualPaymentError.alreadyRecorded {
            // expected
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        let log = harness.log.entries
        XCTAssertFalse(log.contains("beginPaymentExecution"))
    }

    func testAManualPaymentOfARequestThisWalletAlreadyPaidFailsWhileTheLedgerHasNoRecordOfIt() async throws {
        let harness = AllowanceHarness()
        await harness.executor.activate(identity: Fixtures.identityKey)
        let request = try Fixtures.paymentRequest()
        harness.store.seed(
            PaykitAllowanceLocalState(journal: [Self.journalEntry(attemptId: "paid", request: request, stage: .succeeded)]),
            identity: Fixtures.identityKey
        )

        do {
            _ = try await harness.executor.beginManualPayment(request, paymentEndpointIdentifier: Fixtures.lightningIdentifier)
            XCTFail("Expected alreadyRecorded")
        } catch PaykitAllowanceManualPaymentError.alreadyRecorded {
            // expected
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        XCTAssertFalse(harness.log.entries.contains("reserveManualPayment"))
    }

    func testManualPaymentOfARequestNotPricedInBitcoinStaysOutOfTheLedger() async throws {
        let harness = AllowanceHarness()
        await harness.executor.activate(identity: Fixtures.identityKey)
        let request = try Fixtures.paymentRequest(amount: "5.00", asset: PaykitAsset.usd.rawValue)

        let attemptId = try await harness.executor.beginManualPayment(request, paymentEndpointIdentifier: Fixtures.lightningIdentifier)

        XCTAssertNil(attemptId)
        XCTAssertFalse(harness.log.entries.contains("reserveManualPayment"))
        let journal = await harness.executor.localState(identity: Fixtures.identityKey).journal
        XCTAssertEqual(journal, [])
    }

    func testAManualPaymentIsNotReportedToALedgerBehindThisWallet() async throws {
        let harness = AllowanceHarness()
        await harness.executor.activate(identity: Fixtures.identityKey)
        harness.store.seed(PaykitAllowanceLocalState(ledgerRevisionFloor: 5), identity: Fixtures.identityKey)
        await harness.sdk.setAccountingState(Fixtures.accountingState(revision: 4))

        let request = try Fixtures.paymentRequest()

        let attemptId = try await harness.executor.beginManualPayment(request, paymentEndpointIdentifier: Fixtures.lightningIdentifier)

        XCTAssertNil(attemptId)
        XCTAssertFalse(harness.log.entries.contains("reconcileAllowanceAccounting"))
        XCTAssertFalse(harness.log.entries.contains("reserveManualPayment"))
    }

    /// Without the mark, recovery after a kill would take the broadcast payment for one that was never sent.
    func testAManualOnchainPaymentThatCannotBeMarkedSendingEndsAsNotSent() async throws {
        let harness = AllowanceHarness()
        await harness.executor.activate(identity: Fixtures.identityKey)
        let request = try Fixtures.paymentRequest()
        let begun = try await harness.executor.beginManualPayment(request, paymentEndpointIdentifier: Fixtures.lightningIdentifier)
        let attemptId = try XCTUnwrap(begun)

        harness.store.failSaves()
        do {
            try await harness.executor.manualOnchainPaymentSending(attemptId: attemptId)
            XCTFail("The broadcast would go on")
        } catch {}
        harness.store.restoreSaves()
        let isRecorded = await harness.executor.finishManualPayment(attemptId: attemptId, outcome: .failed)

        XCTAssertTrue(isRecorded)
        let state = await harness.executor.localState(identity: Fixtures.identityKey)
        XCTAssertEqual(state.journal.map(\.stage), [.failed])
        XCTAssertFalse(state.hasSentPayment(request.id), "The request stays payable")
    }

    /// The SDK takes the second "failed" as it is no other outcome, so the send can roll its proof back.
    func testAManualOnchainPaymentThatEndedMeanwhileIsNotSent() async throws {
        let harness = AllowanceHarness()
        await harness.executor.activate(identity: Fixtures.identityKey)
        let request = try Fixtures.paymentRequest()
        let begun = try await harness.executor.beginManualPayment(request, paymentEndpointIdentifier: Fixtures.lightningIdentifier)
        let attemptId = try XCTUnwrap(begun)

        await harness.executor.settleManualPayment(requestId: request.id, outcome: .failed)
        do {
            try await harness.executor.manualOnchainPaymentSending(attemptId: attemptId)
            XCTFail("The broadcast would go on")
        } catch {}
        let isRecorded = await harness.executor.finishManualPayment(attemptId: attemptId, outcome: .failed)

        XCTAssertTrue(isRecorded)
        let outcomes = await harness.sdk.recordedOutcomes
        XCTAssertEqual(outcomes.map(\.outcome), [.failed, .failed])
        let journal = await harness.executor.localState(identity: Fixtures.identityKey).journal
        XCTAssertEqual(journal.map(\.stage), [.failed])
    }

    func testRecoveryLeavesAManualPaymentAloneUntilItIsMarkedSent() async throws {
        let paymentHash = String(repeating: "3", count: 64)
        for status in [Paykit.PaymentExecutionStatus.prepared, .submitted] {
            let harness = AllowanceHarness()
            await harness.executor.activate(identity: Fixtures.identityKey)
            let request = try Fixtures.paymentRequest()
            let begun = try await harness.executor.beginManualPayment(
                request, paymentEndpointIdentifier: Fixtures.lightningIdentifier, paymentHash: paymentHash
            )
            let attemptId = try XCTUnwrap(begun)
            try await harness.sdk.setAccountingState(Fixtures.accountingState(revision: 4, occurrences: [
                Fixtures.occurrence(
                    requestId: request.paymentRequestId,
                    attempts: [Fixtures.attemptRecord(id: attemptId, mode: .manual, allowanceId: nil, status: status)]
                ),
            ]))

            await harness.executor.recover(identity: Fixtures.identityKey)
            let outcomes = await harness.sdk.recordedOutcomes
            XCTAssertEqual(outcomes, [], "\(status): nothing was sent yet, which is no failure, as the payment still goes out")

            try await harness.executor.manualLightningPaymentSent(attemptId: attemptId, paymentHash: paymentHash)
            let journal = await harness.executor.localState(identity: Fixtures.identityKey).journal
            XCTAssertEqual(journal.map(\.stage), [.sent])
            XCTAssertFalse(harness.log.entries.contains("removeLightningProof:\(paymentHash)"))
        }
    }

    func testAManualLightningPaymentThatEndedMeanwhileIsNotSentAndFreesItsRequest() async throws {
        let harness = AllowanceHarness()
        await harness.executor.activate(identity: Fixtures.identityKey)
        let request = try Fixtures.paymentRequest()
        let paymentHash = String(repeating: "3", count: 64)
        let begun = try await harness.executor.beginManualPayment(
            request, paymentEndpointIdentifier: Fixtures.lightningIdentifier, paymentHash: paymentHash
        )
        let attemptId = try XCTUnwrap(begun)

        await harness.executor.settleManualPayment(requestId: request.id, outcome: .failed)
        do {
            try await harness.executor.manualLightningPaymentSent(attemptId: attemptId, paymentHash: paymentHash)
            XCTFail("The payment would go out")
        } catch {}

        let state = await harness.executor.localState(identity: Fixtures.identityKey)
        XCTAssertEqual(state.journal.map(\.stage), [.failed])
        XCTAssertFalse(state.hasSentPayment(request.id))
        let again = try await harness.executor.beginManualPayment(
            request, paymentEndpointIdentifier: Fixtures.lightningIdentifier, paymentHash: paymentHash
        )
        XCTAssertNotNil(again, "The request can be paid again")
    }

    /// A cancelled or refused payment, or one whose PIN the app lock took away, ends with this outcome.
    func testRecoverySettlesAManualPaymentOnceItHasEnded() async throws {
        let harness = AllowanceHarness()
        await harness.executor.activate(identity: Fixtures.identityKey)
        let request = try Fixtures.paymentRequest()
        let begun = try await harness.executor.beginManualPayment(
            request, paymentEndpointIdentifier: Fixtures.lightningIdentifier, paymentHash: String(repeating: "3", count: 64)
        )
        let attemptId = try XCTUnwrap(begun)
        await harness.executor.finishManualPayment(attemptId: attemptId, outcome: .unknown)
        try await harness.sdk.setAccountingState(Fixtures.accountingState(revision: 4, occurrences: [
            Fixtures.occurrence(
                requestId: request.paymentRequestId,
                attempts: [Fixtures.attemptRecord(id: attemptId, mode: .manual, allowanceId: nil, status: .submitted)]
            ),
        ]))
        await harness.lookup.setStatuses([String(repeating: "3", count: 64): .failed])

        await harness.executor.recover(identity: Fixtures.identityKey)

        let outcomes = await harness.sdk.recordedOutcomes
        XCTAssertEqual(outcomes.map(\.outcome), [.unknown, .failed])
    }

    func testRecoveryFailsARefusedManualLightningPaymentWhoseOutcomeWasNotRecorded() async throws {
        let harness = AllowanceHarness()
        await harness.executor.activate(identity: Fixtures.identityKey)
        let paymentHash = String(repeating: "3", count: 64)
        let attemptId = try await harness.executor.beginManualPayment(
            Fixtures.paymentRequest(),
            paymentEndpointIdentifier: Fixtures.lightningIdentifier,
            paymentHash: paymentHash
        )
        let manualAttemptId = try XCTUnwrap(attemptId)
        try await harness.executor.manualLightningPaymentSent(attemptId: manualAttemptId, paymentHash: paymentHash)

        // Killed after the refusal cleared the proof, before the failure reached the ledger.
        await harness.executor.manualLightningPaymentRefused(attemptId: manualAttemptId)
        try await harness.sdk.setAccountingState(Fixtures.accountingState(revision: 4, occurrences: [
            Fixtures.occurrence(
                requestId: "req-a",
                attempts: [Fixtures.attemptRecord(id: manualAttemptId, mode: .manual, allowanceId: nil, status: .submitted)]
            ),
        ]))
        await harness.executor.recover(identity: Fixtures.identityKey)

        let outcomes = await harness.sdk.recordedOutcomes
        XCTAssertEqual(outcomes.last, Paykit.PaymentOutcomeReport(attemptId: manualAttemptId, outcome: .failed))
        let entries = harness.log.entries
        let removal = try XCTUnwrap(entries.firstIndex(of: "removeLightningProof:\(paymentHash)"), "The started proof is removed")
        XCTAssertLessThan(removal, try XCTUnwrap(entries.lastIndex(of: "recordPaymentOutcome")))
        let owners = await harness.payer.removedProofOwners
        XCTAssertEqual(owners, try ["\(Fixtures.paymentRequest().id.paymentRequestId)@\(Fixtures.identityKey)"], "Only its own request's proof")
    }

    func testRecoveryRemovesTheStartedProofOfARefusedAutomaticPayment() async throws {
        let harness = AllowanceHarness()
        let request = try Fixtures.paymentRequest()
        try await harness.sdk.setAccountingState(Fixtures.accountingState(revision: 4, occurrences: [
            Fixtures.occurrence(requestId: "req-a", attempts: [Fixtures.attemptRecord(id: "a", status: .submitted)]),
        ]))
        // Killed after the refusal was journaled as unsent, before its started proof was removed.
        harness.store.seed(
            PaykitAllowanceLocalState(journal: [Self.journalEntry(
                attemptId: "a", request: request, stage: .submitted, paymentHash: AllowanceHarness.paymentHash, paymentListVersion: 5
            )]),
            identity: Fixtures.identityKey
        )
        await harness.lookup.setStatuses([AllowanceHarness.paymentHash: .unknown])
        await harness.executor.activate(identity: Fixtures.identityKey)

        await harness.executor.recover(identity: Fixtures.identityKey)

        let outcomes = await harness.sdk.recordedOutcomes
        XCTAssertEqual(outcomes, [Paykit.PaymentOutcomeReport(attemptId: "a", outcome: .failed)])
        let entries = harness.log.entries
        let removal = try XCTUnwrap(entries.firstIndex(of: "removeLightningProof:\(AllowanceHarness.paymentHash)"))
        XCTAssertLessThan(removal, try XCTUnwrap(entries.firstIndex(of: "recordPaymentOutcome")), "Removed before the outcome is saved")
        let owners = await harness.payer.removedProofOwners
        XCTAssertEqual(owners, ["\(request.id.paymentRequestId)@\(Fixtures.identityKey)"], "Only its own request's proof")
    }

    func testRecoveryLeavesARefusedPaymentOpenWhenItsProofCannotBeRemoved() async throws {
        let harness = AllowanceHarness()
        let request = try Fixtures.paymentRequest()
        try await harness.sdk.setAccountingState(Fixtures.accountingState(revision: 4, occurrences: [
            Fixtures.occurrence(requestId: "req-a", attempts: [Fixtures.attemptRecord(id: "a", status: .submitted)]),
        ]))
        harness.store.seed(
            PaykitAllowanceLocalState(journal: [Self.journalEntry(
                attemptId: "a", request: request, stage: .submitted, paymentHash: AllowanceHarness.paymentHash, paymentListVersion: 5
            )]),
            identity: Fixtures.identityKey
        )
        await harness.payer.failProofRemoval()
        await harness.executor.activate(identity: Fixtures.identityKey)

        await harness.executor.recover(identity: Fixtures.identityKey)

        let outcomes = await harness.sdk.recordedOutcomes
        XCTAssertEqual(outcomes, [], "The next recovery removes the proof and fails the attempt")
        let journal = await harness.executor.localState(identity: Fixtures.identityKey).journal
        XCTAssertEqual(journal.map(\.stage), [.submitted])
    }

    func testManualPaymentIsJournaledAndSubmittedWhenReady() async throws {
        let harness = AllowanceHarness()
        await harness.executor.activate(identity: Fixtures.identityKey)
        let request = try Fixtures.paymentRequest()

        let attemptId = try await harness.executor.beginManualPayment(request, paymentEndpointIdentifier: Fixtures.lightningIdentifier)

        XCTAssertEqual(attemptId, AllowanceSdkMock.manualAttemptId)
        let journal = await harness.executor.localState(identity: Fixtures.identityKey).journal
        XCTAssertEqual(journal.map(\.stage), [.submitted])
        XCTAssertEqual(journal.first?.isAutomatic, false)

        await harness.sdk.setManualReservation(.blocked(reason: .manualOnly))
        let blocked = try await harness.executor.beginManualPayment(request, paymentEndpointIdentifier: Fixtures.lightningIdentifier)
        XCTAssertNil(blocked)
    }

    func testALaterSettlementClosesTheOpenManualAttemptOfItsRequest() async throws {
        let harness = AllowanceHarness()
        await harness.executor.activate(identity: Fixtures.identityKey)
        let request = try Fixtures.paymentRequest()
        let attemptId = try await harness.executor.beginManualPayment(request, paymentEndpointIdentifier: Fixtures.onchainIdentifier)
        let openAttempt = try XCTUnwrap(attemptId)
        await harness.executor.finishManualPayment(attemptId: openAttempt, outcome: .unknown)

        await harness.executor.settleManualPayment(requestId: request.id, outcome: .failed)
        await harness.executor.settleManualPayment(requestId: request.id, outcome: .succeeded)

        let outcomes = await harness.sdk.recordedOutcomes
        XCTAssertEqual(outcomes, [
            Paykit.PaymentOutcomeReport(attemptId: openAttempt, outcome: .unknown),
            Paykit.PaymentOutcomeReport(attemptId: openAttempt, outcome: .failed),
        ], "Only the open attempt settles, once")
        let journal = await harness.executor.localState(identity: Fixtures.identityKey).journal
        XCTAssertEqual(journal.map(\.stage), [.failed])
    }

    func testRecoverySettlesAManualLightningPaymentRestoredFromABackupTakenBeforeTheSend() async throws {
        let harness = AllowanceHarness()
        await harness.executor.activate(identity: Fixtures.identityKey)
        let request = try Fixtures.paymentRequest()
        let paidHash = String(repeating: "1", count: 64)
        let reserved = try await harness.executor.beginManualPayment(
            request,
            paymentEndpointIdentifier: Fixtures.lightningIdentifier,
            paymentHash: paidHash.uppercased()
        )
        let attemptId = try XCTUnwrap(reserved)
        let captured = await harness.executor.localState(identity: Fixtures.identityKey)
        XCTAssertEqual(captured.journal.map(\.stage), [.submitted])
        try harness.store.seed(PaykitAllowanceStateBackup(captured).restored(), identity: Fixtures.identityKey)
        try await harness.sdk.setAccountingState(Fixtures.accountingState(revision: 4, occurrences: [
            Fixtures.occurrence(
                requestId: request.paymentRequestId,
                attempts: [Fixtures.attemptRecord(id: attemptId, mode: .manual, allowanceId: nil, status: .submitted)],
                allowanceId: nil
            ),
        ]))
        await harness.lookup.setStatuses([paidHash: .succeeded(preimage: String(repeating: "0", count: 64))])

        let relaunched = PaykitAllowanceExecutor(
            sdk: harness.sdk, store: harness.store, payer: harness.payer, lightningLookup: harness.lookup,
            sendHistory: harness.history.history, openPayments: harness.notes, now: { PaykitAllowanceFixtures.now }
        )
        await relaunched.recover(identity: Fixtures.identityKey)

        let outcomes = await harness.sdk.recordedOutcomes
        XCTAssertEqual(outcomes.map(\.outcome), [.succeeded])
    }

    // MARK: Trusted time and reconciliation

    func testTrustedTimeNeverMovesBackwards() async {
        let harness = AllowanceHarness()
        let start = Fixtures.now

        let first = await harness.executor.trustedTime(identity: Fixtures.identityKey)
        harness.clock.set(start.addingTimeInterval(-3600))
        let afterClockMovedBack = await harness.executor.trustedTime(identity: Fixtures.identityKey)
        harness.clock.set(start.addingTimeInterval(60))
        let afterClockMovedForward = await harness.executor.trustedTime(identity: Fixtures.identityKey)

        XCTAssertEqual(first, PaykitAllowanceTime.format(start))
        XCTAssertEqual(afterClockMovedBack, PaykitAllowanceTime.format(start))
        XCTAssertEqual(afterClockMovedForward, PaykitAllowanceTime.format(start.addingTimeInterval(60)))
        let stored = await harness.executor.localState(identity: Fixtures.identityKey).lastTrustedTime
        XCTAssertEqual(stored, start.addingTimeInterval(60))
    }

    func testMissingLedgerIsReconciledWithAnEmptyHistory() async throws {
        let harness = AllowanceHarness()
        await harness.sdk.setAccountingState(nil)

        let reconciled = try await harness.executor.ensureReconciled(identity: Fixtures.identityKey)
        _ = try await harness.executor.ensureReconciled(identity: Fixtures.identityKey)

        let reconciliations = await harness.sdk.reconciliations
        XCTAssertEqual(reconciliations.count, 1)
        let reconciliation = try XCTUnwrap(reconciliations.first)
        XCTAssertNil(reconciliation.expectedRevision)
        XCTAssertTrue(reconciliation.history.associations.isEmpty)
        XCTAssertTrue(reconciliation.history.occurrences.isEmpty)
        XCTAssertTrue(reconciliation.history.watermarks.isEmpty)
        XCTAssertEqual(reconciliation.outcomes, [])
        XCTAssertEqual(reconciliation.trustedTime, PaykitAllowanceTime.format(Fixtures.now))
        XCTAssertFalse(reconciled.requiresReconciliation)
    }

    /// From before a restore, or before the version that listed the node's sends: nobody knowing it proves nothing.
    func testAnOpenPaymentThatMayBeMissingOnRecordStaysOpen() async throws {
        let harness = AllowanceHarness()
        let request = try Fixtures.paymentRequest()
        let hashes = ["unknown", "prepared", "prepared-paid", "paid", "failed"].enumerated().map { ($1, String(repeating: "\($0)", count: 64)) }
        let hash = Dictionary(uniqueKeysWithValues: hashes)
        let ids = ["unknown", "prepared", "prepared-paid", "paid", "failed", "no-hash"]
        let prepared: Set = ["prepared", "prepared-paid", "no-hash"]
        try await harness.sdk.setAccountingState(Fixtures.accountingState(revision: 7, requiresReconciliation: true, occurrences: ids.map {
            let status: Paykit.PaymentExecutionStatus = prepared.contains($0) ? .prepared : .submitted
            return try Fixtures.occurrence(requestId: "req-\($0)", attempts: [Fixtures.attemptRecord(id: $0, status: status)])
        }))
        harness.store.seed(
            PaykitAllowanceLocalState(journal: ids.map {
                let stage: PaykitAllowanceLocalState.Stage = prepared.contains($0) ? .prepared : .submitted
                return Self.journalEntry(attemptId: $0, request: request, stage: stage, paymentHash: hash[$0])
            }),
            identity: Fixtures.identityKey
        )
        try await harness.lookup.setStatuses([
            XCTUnwrap(hash["unknown"]): .unknown, XCTUnwrap(hash["prepared"]): .unknown,
            XCTUnwrap(hash["prepared-paid"]): .succeeded(preimage: nil),
            XCTUnwrap(hash["paid"]): .succeeded(preimage: nil), XCTUnwrap(hash["failed"]): .failed,
        ])
        harness.history.set(recordedSince: Fixtures.now.addingTimeInterval(1))

        await harness.executor.recover(identity: Fixtures.identityKey)

        let reconciliation = await harness.sdk.reconciliations.first
        XCTAssertEqual(reconciliation?.outcomes, [
            Paykit.PaymentOutcomeReport(attemptId: "prepared-paid", outcome: .succeeded),
            Paykit.PaymentOutcomeReport(attemptId: "paid", outcome: .succeeded),
            Paykit.PaymentOutcomeReport(attemptId: "failed", outcome: .failed),
            Paykit.PaymentOutcomeReport(attemptId: "no-hash", outcome: .failed),
        ])
        let recorded = await harness.sdk.recordedOutcomes
        XCTAssertFalse(recorded.contains { ["unknown", "prepared"].contains($0.attemptId) && $0.outcome == .failed })
        let payments = await harness.payer.lightningPayments
        XCTAssertTrue(payments.isEmpty, "Never paid again by itself")
        let removed = try "removeLightningProof:\(XCTUnwrap(hash["failed"]))"
        let payerCalls = await harness.payer.callCount
        XCTAssertEqual(payerCalls, 1, "Only the unsent proof of the failed payment is removed")
        XCTAssertTrue(harness.log.entries.contains(removed))
        let stages = await Dictionary(uniqueKeysWithValues: harness.executor.localState(identity: Fixtures.identityKey).journal.map {
            ($0.attemptId, $0.stage)
        })
        for id in ["unknown", "prepared"] {
            XCTAssertEqual(try XCTUnwrap(stages[id]).isTerminal, false, id)
        }
    }

    /// The ledger of a backup can be older than the send. An on-chain payment has no hash, so the journal alone tells.
    func testReconcilingAnOlderLedgerDoesNotFailAPaymentTheJournalSawGoOut() async throws {
        let harness = AllowanceHarness()
        let request = try Fixtures.paymentRequest()
        let stages: [(id: String, stage: PaykitAllowanceLocalState.Stage?)] = [
            ("no-entry", nil), ("prepared", .prepared), ("sending", .sending), ("sent", .sent), ("unknown", .unknown),
            ("broadcast", .sent), ("succeeded", .succeeded),
        ]
        try await harness.sdk.setAccountingState(Fixtures.accountingState(
            revision: 7, requiresReconciliation: true, occurrences: stages.map {
                try Fixtures.occurrence(requestId: "req-\($0.id)", attempts: [Fixtures.attemptRecord(id: $0.id, status: .prepared)])
            }
        ))
        harness.store.seed(
            PaykitAllowanceLocalState(journal: stages.compactMap { id, stage in
                guard let stage else { return nil }
                var entry = Self.journalEntry(attemptId: id, request: request, stage: stage)
                entry.transactionId = id == "broadcast" ? "txid" : nil
                return entry
            }),
            identity: Fixtures.identityKey
        )

        try await harness.executor.ensureReconciled(identity: Fixtures.identityKey)

        let reconciliation = await harness.sdk.reconciliations.first
        XCTAssertEqual(reconciliation?.outcomes, [
            Paykit.PaymentOutcomeReport(attemptId: "no-entry", outcome: .failed),
            Paykit.PaymentOutcomeReport(attemptId: "prepared", outcome: .failed),
            Paykit.PaymentOutcomeReport(attemptId: "broadcast", outcome: .succeeded),
            Paykit.PaymentOutcomeReport(attemptId: "succeeded", outcome: .succeeded),
        ])
    }

    /// The ledger asks for no reconciliation here, as on a wallet that was updated and not restored.
    func testRecoveryLooksUpAPreparedAttemptThatMayHaveBeenSent() async throws {
        let harness = AllowanceHarness()
        let request = try Fixtures.paymentRequest()
        let hash = String(repeating: "1", count: 64)
        try await harness.sdk.setAccountingState(Fixtures.accountingState(occurrences: [
            Fixtures.occurrence(requestId: "req", attempts: [Fixtures.attemptRecord(id: "prepared", status: .prepared)]),
        ]))
        harness.store.seed(
            PaykitAllowanceLocalState(journal: [
                Self.journalEntry(attemptId: "prepared", request: request, stage: .prepared, paymentHash: hash),
            ]),
            identity: Fixtures.identityKey
        )
        harness.history.set(recordedSince: Fixtures.now.addingTimeInterval(1))

        for status in [PaykitLightningPaymentProofStatus.unavailable, .unknown, .pending] {
            await harness.lookup.setStatuses([hash: status])
            await harness.executor.recover(identity: Fixtures.identityKey)
            let recorded = await harness.sdk.recordedOutcomes
            XCTAssertEqual(recorded, [], "\(status)")
        }

        await harness.lookup.setStatuses([hash: .succeeded(preimage: nil)])
        await harness.executor.recover(identity: Fixtures.identityKey)
        let recorded = await harness.sdk.recordedOutcomes
        XCTAssertEqual(recorded.map(\.outcome), [.unknown, .succeeded])
        let journal = await harness.executor.localState(identity: Fixtures.identityKey).journal
        XCTAssertEqual(journal.map(\.stage), [.succeeded])
        let payerCalls = await harness.payer.callCount
        XCTAssertEqual(payerCalls, 0)
    }

    func testAnUnknownPaymentThatWouldBeOnRecordWasNeverSent() async throws {
        let harness = AllowanceHarness()
        let hash = String(repeating: "1", count: 64)
        try await harness.sdk.setAccountingState(Fixtures.accountingState(occurrences: [
            Fixtures.occurrence(requestId: "req", attempts: [Fixtures.attemptRecord(id: "unknown", status: .submitted)]),
        ]))
        try harness.store.seed(
            PaykitAllowanceLocalState(journal: [
                Self.journalEntry(attemptId: "unknown", request: Fixtures.paymentRequest(), stage: .submitted, paymentHash: hash),
            ]),
            identity: Fixtures.identityKey
        )
        await harness.lookup.setStatuses([hash: .unknown])
        harness.history.set(recordedSince: Fixtures.now)

        await harness.executor.recover(identity: Fixtures.identityKey)

        let recorded = await harness.sdk.recordedOutcomes
        XCTAssertEqual(recorded, [Paykit.PaymentOutcomeReport(attemptId: "unknown", outcome: .failed)])
    }

    func testNothingIsSettledWhileARestoreRunsAndItIsLookedAtAgainAfterIt() async throws {
        let harness = AllowanceHarness()
        try await harness.sdk.setAccountingState(Fixtures.accountingState(revision: 7, requiresReconciliation: true, occurrences: [
            Fixtures.occurrence(requestId: "req", attempts: [Fixtures.attemptRecord(id: "prepared", status: .prepared)]),
        ]))
        harness.history.set(isRestoring: true)

        await harness.executor.recover(identity: Fixtures.identityKey)
        do {
            try await harness.executor.ensureReconciled(identity: Fixtures.identityKey)
            XCTFail("Reconciled during a restore")
        } catch {}
        var reconciliations = await harness.sdk.reconciliations
        XCTAssertTrue(reconciliations.isEmpty)

        harness.history.set(isRestoring: false)
        await harness.executor.recover(identity: Fixtures.identityKey)
        reconciliations = await harness.sdk.reconciliations
        XCTAssertEqual(reconciliations.first?.outcomes, [Paykit.PaymentOutcomeReport(attemptId: "prepared", outcome: .failed)])
    }

    func testLedgerThatRequiresReconciliationIsReconciledAtItsRevision() async throws {
        let harness = AllowanceHarness()
        let request = try Fixtures.paymentRequest()
        let paidHash = String(repeating: "3", count: 64)
        try await harness.sdk.setAccountingState(Fixtures.accountingState(revision: 7, requiresReconciliation: true, occurrences: [
            Fixtures.occurrence(requestId: "req-prepared", attempts: [Fixtures.attemptRecord(id: "prepared", status: .prepared)]),
            Fixtures.occurrence(requestId: "req-sent-paid", attempts: [Fixtures.attemptRecord(id: "sent-paid", status: .submitted)]),
        ]))
        harness.store.seed(
            PaykitAllowanceLocalState(journal: [Self.journalEntry(attemptId: "sent-paid", request: request, stage: .sent, paymentHash: paidHash)]),
            identity: Fixtures.identityKey
        )
        await harness.lookup.setStatuses([paidHash: .succeeded(preimage: nil)])

        try await harness.executor.ensureReconciled(identity: Fixtures.identityKey)

        let reconciliations = await harness.sdk.reconciliations
        XCTAssertEqual(reconciliations.count, 1)
        let reconciliation = try XCTUnwrap(reconciliations.first)
        XCTAssertEqual(reconciliation.expectedRevision, 7)
        XCTAssertEqual(reconciliation.history.occurrences.flatMap(\.attempts).map(\.attemptId), ["prepared", "sent-paid"])
        XCTAssertEqual(reconciliation.outcomes, [
            Paykit.PaymentOutcomeReport(attemptId: "prepared", outcome: .failed),
            Paykit.PaymentOutcomeReport(attemptId: "sent-paid", outcome: .succeeded),
        ])
        let payerCalls = await harness.payer.callCount
        XCTAssertEqual(payerCalls, 0)
    }

    // MARK: Trusted time vs subscription clock offset

    func testAdmissionUsesInjectedTimeWhileSubscriptionClockIsOffset() async throws {
        snapshotAppDefaults(SubscriptionClock.offsetDaysKey)
        UserDefaults.standard.set(400, forKey: SubscriptionClock.offsetDaysKey)
        try XCTSkipUnless(SubscriptionClock.offsetDays() == 400, "The subscription clock offset is unavailable in this build")
        let harness = AllowanceHarness()
        try await harness.sdk.setAccountingState(Self.stateNearTheMonthlyCap())

        let result = try await harness.executor.autoPay(Fixtures.paymentRequest(), allowances: [Fixtures.allowance()], identity: Fixtures.identityKey)

        XCTAssertEqual(
            result,
            .manual,
            "September's paid attempts must count; the subscription clock offset would have moved the window a year ahead"
        )
        let evaluatedTimes = await harness.sdk.evaluatedTrustedTimes
        XCTAssertEqual(evaluatedTimes, [PaykitAllowanceTime.format(Fixtures.now)])
        XCTAssertFalse(harness.log.entries.contains("acceptPaymentRequestAutomatically"))
    }

    // MARK: Manager

    @MainActor
    func testAcceptingAProposalNeverAnswersAnotherContactsProposalWithTheSameId() async throws {
        let harness = AllowanceHarness()
        let sharedId = Fixtures.otherAllowanceId
        let offer = try Fixtures.record(
            allowanceId: sharedId, localRole: .allowee, state: .proposed, terms: Fixtures.standardTerms(),
            proposedByMe: false, lastEventAt: "2026-09-02T10:00:00Z"
        )
        let ask = try Fixtures.record(
            allowanceId: sharedId, counterparty: Fixtures.otherCounterpartyKey, localRole: .allower, state: .proposed,
            terms: Fixtures.standardTerms(), proposedByMe: false, lastEventAt: "2026-09-01T10:00:00Z"
        )
        await harness.sdk.setRecords([offer, ask])
        let manager = PaykitAllowanceManager(sdk: harness.sdk, executor: harness.executor, now: { PaykitAllowanceFixtures.now })
        await manager.activate(identity: Fixtures.identityKey)

        let presented = try XCTUnwrap(manager.proposalForPresentation())
        XCTAssertEqual(presented.role, .allower, "Only M's ask goes to the review sheet; C's offer is accepted by itself")
        XCTAssertEqual(presented.counterparty, Fixtures.otherCounterpartyKey)

        let offers = await manager.acceptOffersFromAllowers()

        XCTAssertEqual(offers.map(\.counterparty), [Fixtures.counterpartyKey])
        let accepted = await harness.sdk.acceptedCounterparties
        XCTAssertEqual(accepted, [Fixtures.counterpartyKey], "Accepting C's offer must not accept M's ask as payer")
        XCTAssertEqual(manager.proposalForPresentation()?.counterparty, Fixtures.otherCounterpartyKey, "M's ask still waits for the user")
    }

    @MainActor
    func testPresentingOneContactsProposalKeepsAnotherContactsProposalWithTheSameIdPresentable() async throws {
        let harness = AllowanceHarness()
        let sharedId = Fixtures.otherAllowanceId
        // Both are asks: an offer from an allower is accepted without the review sheet, so it is never presented.
        let askFromC = try Fixtures.record(
            allowanceId: sharedId, localRole: .allower, state: .proposed, terms: Fixtures.standardTerms(),
            proposedByMe: false, lastEventAt: "2026-09-02T10:00:00Z"
        )
        let askFromM = try Fixtures.record(
            allowanceId: sharedId, counterparty: Fixtures.otherCounterpartyKey, localRole: .allower, state: .proposed,
            terms: Fixtures.standardTerms(), proposedByMe: false, lastEventAt: "2026-09-01T10:00:00Z"
        )
        await harness.sdk.setRecords([askFromC, askFromM])
        let manager = PaykitAllowanceManager(sdk: harness.sdk, executor: harness.executor, now: { PaykitAllowanceFixtures.now })
        await manager.activate(identity: Fixtures.identityKey)

        let first = try XCTUnwrap(manager.proposalForPresentation())
        await manager.markProposalPresented(first)

        let second = try XCTUnwrap(manager.proposalForPresentation())
        XCTAssertNotEqual(second.counterparty, first.counterparty)
    }

    @MainActor
    func testManagerPresentsEachGrantAsOneEntryWithItsLimitsAndLeavesInvalidHistoryOut() async throws {
        let harness = AllowanceHarness()
        let terms = try Fixtures.standardTerms()
        await harness.sdk.setRecords([
            Fixtures.record(allowanceId: Fixtures.walletAllowanceId, terms: terms),
            Fixtures.record(allowanceId: Fixtures.otherAllowanceId, counterparty: Fixtures.otherCounterpartyKey, terms: terms),
            Fixtures.record(allowanceId: "allowance-invalid", historyStatus: .invalid, terms: terms),
        ])
        let group = PaykitAllowanceLocalState.Group(
            id: "group-1",
            counterparty: Fixtures.counterpartyKey,
            limits: Fixtures.limits,
            allowanceIds: [Fixtures.walletAllowanceId],
            createdAt: Fixtures.now
        )
        harness.store.seed(PaykitAllowanceLocalState(groups: [group]), identity: Fixtures.identityKey)
        let manager = PaykitAllowanceManager(sdk: harness.sdk, executor: harness.executor, now: { PaykitAllowanceFixtures.now })

        await manager.activate(identity: Fixtures.identityKey)

        let entries = manager.entries
        XCTAssertEqual(entries.map(\.id), ["group-1", "\(Fixtures.otherCounterpartyKey)/\(Fixtures.otherAllowanceId)"])
        let grant = try XCTUnwrap(entries.first)
        XCTAssertEqual(grant.allowances.map(\.allowanceId), [Fixtures.walletAllowanceId])
        XCTAssertEqual(grant.limits, Fixtures.limits)
        XCTAssertEqual(grant.counterparty, Fixtures.counterpartyKey)
        XCTAssertEqual(grant.role, .allower)
        XCTAssertEqual(grant.perPaymentMaxSats, 5000)
        XCTAssertEqual(grant.monthlyLimitSats, 50000)
        XCTAssertEqual(grant.status(at: Fixtures.now), .active)
        XCTAssertNil(entries.last?.limits)
        XCTAssertEqual(manager.entry(id: "group-1")?.primary.allowanceId, Fixtures.walletAllowanceId)
    }

    @MainActor
    func testManagerCoversRequestsFromTheGrantedIdentityOnly() async throws {
        let harness = AllowanceHarness()
        try await harness.sdk.setRecords([Fixtures.record(terms: Fixtures.standardTerms(), lastEventAt: "2026-09-24T09:00:00Z")])
        let manager = PaykitAllowanceManager(sdk: harness.sdk, executor: harness.executor, now: { PaykitAllowanceFixtures.now })

        await manager.activate(identity: Fixtures.identityKey)

        XCTAssertTrue(try manager.coversRequest(Fixtures.paymentRequest()), "One Encrypted Link per identity: no folder is part of coverage")
        XCTAssertFalse(try manager.coversRequest(Fixtures.paymentRequest(counterparty: Fixtures.otherCounterpartyKey)))
    }

    @MainActor
    func testManagerKeepsEveryAutomaticPaymentPastTheJournalLimit() async throws {
        let harness = AllowanceHarness()
        try await harness.sdk.setRecords([Fixtures.record(terms: Fixtures.standardTerms(), lastEventAt: "2026-09-24T09:00:00Z")])
        let paid = try (0 ..< 250).map { index in
            try Fixtures.occurrence(requestId: "req-\(index)", attempts: [Fixtures.attemptRecord(id: "paid-\(index)", status: .succeeded)])
        }
        let notPaid = try [
            Fixtures.occurrence(requestId: "req-failed", attempts: [Fixtures.attemptRecord(id: "failed", status: .failed)]),
            Paykit.PaymentOccurrenceRecord(
                key: Paykit.PaymentOccurrenceKey(
                    request: Paykit.PaymentAccountingScope(
                        localPublicKey: Fixtures.otherCounterpartyKey,
                        counterparty: Fixtures.counterpartyKey,
                        paymentRequestId: "req-other-identity"
                    ),
                    billingPeriod: nil
                ),
                disposition: .automatic,
                allowanceId: Fixtures.walletAllowanceId,
                associationRevision: 1,
                attempts: [Fixtures.attemptRecord(id: "other-identity", status: .succeeded)]
            ),
            Fixtures.occurrence(
                requestId: "req-manual",
                attempts: [Fixtures.attemptRecord(id: "manual", mode: .manual, allowanceId: nil, status: .succeeded)],
                allowanceId: nil
            ),
        ]
        await harness.sdk.setAccountingState(Fixtures.accountingState(revision: 4, occurrences: paid + notPaid))
        let manager = PaykitAllowanceManager(sdk: harness.sdk, executor: harness.executor, now: { PaykitAllowanceFixtures.now })

        await manager.activate(identity: Fixtures.identityKey)

        XCTAssertEqual(manager.autoPaidRequestIds.count, 250, "The journal keeps only the newest 200 attempts; the SDK ledger keeps all")
        XCTAssertTrue(manager.autoPaidRequestIds.contains(PaykitPaymentRequest.ID(paymentRequestId: "req-0", counterparty: Fixtures.counterpartyKey)))
        let entry = try XCTUnwrap(manager.entries.first)
        XCTAssertEqual(manager.autoPaidSats(for: entry), 250 * 1000)
    }

    @MainActor
    func testManagerLeavesABitcoinRequestWithoutALightningEndpointManual() async throws {
        let harness = AllowanceHarness()
        try await harness.sdk.setRecords([Fixtures.record(terms: Fixtures.standardTerms(), lastEventAt: "2026-09-24T09:00:00Z")])
        let manager = PaykitAllowanceManager(sdk: harness.sdk, executor: harness.executor, now: { PaykitAllowanceFixtures.now })
        await manager.activate(identity: Fixtures.identityKey)
        let usdtOnly = try Fixtures.paymentRequest(
            conversion: .fixed(rates: [.init(asset: "usdt", value: "100000")]),
            acceptedEndpoints: [PublicPaykitService.MethodId.usdtArbitrum.rawValue]
        )
        let onchainOnly = try Fixtures.paymentRequest(acceptedEndpoints: [PublicPaykitService.MethodId.regtestOnchainP2wpkh.rawValue])

        for request in [usdtOnly, onchainOnly] {
            XCTAssertFalse(manager.coversRequest(request), "An allowance pays over Lightning only")
            let isHandling = await manager.isAutomaticallyHandling(request)
            XCTAssertFalse(isHandling, "The request reaches the Payment Request sheet instead of waiting for a channel")
        }
        XCTAssertTrue(try manager.coversRequest(Fixtures.paymentRequest(acceptedEndpoints: [
            PublicPaykitService.MethodId.usdtArbitrum.rawValue, Fixtures.lightningIdentifier,
        ])))
    }

    @MainActor
    func testManagerLeavesRequestsNotPricedInBitcoinManual() async throws {
        let harness = AllowanceHarness()
        try await harness.sdk.setRecords([Fixtures.record(terms: Fixtures.standardTerms(), lastEventAt: "2026-09-24T09:00:00Z")])
        let manager = PaykitAllowanceManager(sdk: harness.sdk, executor: harness.executor, now: { PaykitAllowanceFixtures.now })

        await manager.activate(identity: Fixtures.identityKey)

        let usdRequest = try Fixtures.paymentRequest(amount: "5.00", asset: PaykitAsset.usd.rawValue)
        XCTAssertFalse(usdRequest.isAllowancePayable)
        XCTAssertFalse(manager.coversRequest(usdRequest))
        let isHandling = await manager.isAutomaticallyHandling(usdRequest)
        XCTAssertFalse(isHandling, "A USD request reaches the Send sheet instead of waiting for an automatic payment")

        let convertedRequest = try Fixtures.paymentRequest(conversion: .fixed(rates: [.init(asset: "usdt", value: "100000")]))
        XCTAssertTrue(convertedRequest.isAllowancePayable, "A bitcoin request that also prices a USDT rail pays over bitcoin")
        XCTAssertTrue(manager.coversRequest(convertedRequest))
    }

    func testManualPaymentOverTheUsdtRailStaysOutOfTheLedger() async throws {
        let harness = AllowanceHarness()
        await harness.executor.activate(identity: Fixtures.identityKey)
        let request = try Fixtures.paymentRequest(conversion: .fixed(rates: [.init(asset: "usdt", value: "100000")]))

        let attemptId = try await harness.executor.beginManualPayment(
            request,
            paymentEndpointIdentifier: PublicPaykitService.MethodId.usdtArbitrum.rawValue
        )

        XCTAssertNil(attemptId)
        XCTAssertFalse(harness.log.entries.contains("reserveManualPayment"))
    }

    @MainActor
    func testGrantsNameOnlyBitcoinPaymentEndpoints() {
        XCTAssertFalse(PaykitAllowanceManager.allowedPaymentEndpointIdentifiers.contains(PublicPaykitService.MethodId.usdtArbitrum.rawValue))
        XCTAssertTrue(PaykitAllowanceManager.allowedPaymentEndpointIdentifiers.contains(PublicPaykitService.MethodId.bitcoinLightningBolt11.rawValue))
    }

    // MARK: Granting

    @MainActor
    func testProposeWaitsForTheContactsLinkAndThenProposesOneAllowance() async throws {
        let harness = AllowanceHarness()
        let manager = PaykitAllowanceManager(sdk: harness.sdk, executor: harness.executor, now: { PaykitAllowanceFixtures.now })
        await manager.activate(identity: Fixtures.identityKey)
        let contact = Fixtures.contact()

        for state in [Paykit.LinkedPeerState.notLinked, .linking, .recoveryRequired, .blocked] {
            await harness.sdk.setPeers([Fixtures.linkedPeer(state: state)])
            do {
                try await manager.propose(to: contact, limits: Fixtures.limits)
                XCTFail("Expected contactNotLinked while the link is \(state)")
            } catch PaykitAllowanceError.contactNotLinked {
                // expected
            }
        }
        var proposals = await harness.sdk.proposals
        XCTAssertEqual(proposals.count, 0, "A grant never reaches a contact that has no usable link")
        XCTAssertTrue(manager.entries.isEmpty)

        await harness.sdk.setPeers([Fixtures.linkedPeer(state: .linked)])
        try await manager.propose(to: contact, limits: Fixtures.limits)

        proposals = await harness.sdk.proposals
        XCTAssertEqual(proposals.count, 1, "One link per identity means one SDK Allowance")
        XCTAssertEqual(proposals.first?.counterparty, Fixtures.counterpartyKey)
        XCTAssertEqual(proposals.first?.localRole, .allower)
        XCTAssertEqual(proposals.first?.terms.perPaymentAmount()?.maximum(), "0.00005")
        XCTAssertEqual(proposals.first?.terms.allowedPaymentEndpointIdentifiers(), PaykitAllowanceManager.allowedPaymentEndpointIdentifiers)
        XCTAssertTrue(harness.log.entries.contains("processOutboundPrivateMessages"))
        let entry = try XCTUnwrap(manager.entries.first)
        XCTAssertEqual(entry.allowances.map(\.allowanceId), ["proposed-1"])
        XCTAssertEqual(entry.limits, Fixtures.limits)
        XCTAssertEqual(entry.status(at: Fixtures.now), .awaitingAnswer)
    }

    @MainActor
    func testProposeIgnoresALinkedPeerThatIsAnotherContact() async throws {
        let harness = AllowanceHarness()
        await harness.sdk.setPeers([Fixtures.linkedPeer(counterparty: Fixtures.otherCounterpartyKey, state: .linked)])
        let manager = PaykitAllowanceManager(sdk: harness.sdk, executor: harness.executor, now: { PaykitAllowanceFixtures.now })
        await manager.activate(identity: Fixtures.identityKey)

        do {
            try await manager.propose(to: Fixtures.contact(), limits: Fixtures.limits)
            XCTFail("Expected contactNotLinked")
        } catch PaykitAllowanceError.contactNotLinked {
            // expected
        }
        let proposals = await harness.sdk.proposals
        XCTAssertEqual(proposals.count, 0)
    }

    @MainActor
    func testManagerCoverageUsesInjectedTimeWhileSubscriptionClockIsOffset() async throws {
        snapshotAppDefaults(SubscriptionClock.offsetDaysKey)
        UserDefaults.standard.set(400, forKey: SubscriptionClock.offsetDaysKey)
        try XCTSkipUnless(SubscriptionClock.offsetDays() == 400, "The subscription clock offset is unavailable in this build")
        let harness = AllowanceHarness()
        let expiring = try Fixtures.customTerms(expiresAt: Fixtures.now.addingTimeInterval(30 * 24 * 60 * 60))
        await harness.sdk.setRecords([Fixtures.record(terms: expiring)])
        let manager = PaykitAllowanceManager(sdk: harness.sdk, executor: harness.executor, now: { PaykitAllowanceFixtures.now })

        await manager.activate(identity: Fixtures.identityKey)

        XCTAssertTrue(try manager.coversRequest(Fixtures.paymentRequest()))
        XCTAssertFalse(try manager.coversRequest(Fixtures.paymentRequest(counterparty: Fixtures.otherCounterpartyKey)))
    }

    @MainActor
    func testManagerLeavesRequestsCreatedBeforeAcceptanceManual() async throws {
        let harness = AllowanceHarness()
        let acceptedAt = "2026-09-24T11:30:00Z"
        try await harness.sdk.setRecords([Fixtures.record(terms: Fixtures.standardTerms(), lastEventAt: acceptedAt)])
        let manager = PaykitAllowanceManager(sdk: harness.sdk, executor: harness.executor, now: { PaykitAllowanceFixtures.now })

        await manager.activate(identity: Fixtures.identityKey)

        XCTAssertFalse(try manager.coversRequest(Fixtures.paymentRequest(createdAt: "2026-09-24T11:00:00Z")))
        XCTAssertTrue(try manager.coversRequest(Fixtures.paymentRequest(createdAt: "2026-09-24T11:29:40Z")), "Within the clock tolerance")
        XCTAssertTrue(try manager.coversRequest(Fixtures.paymentRequest(createdAt: "2026-09-24T11:45:00Z")))
    }

    // MARK: Incoming offers

    @MainActor
    func testPausedManagerDoesNotAcceptAQueuedOffer() async throws {
        for reactivate in [false, true] {
            let harness = AllowanceHarness()
            try await harness.sdk.setRecords([
                Fixtures.record(localRole: .allowee, state: .proposed, terms: Fixtures.standardTerms(), proposedByMe: false),
            ])
            let manager = PaykitAllowanceManager(sdk: harness.sdk, executor: harness.executor, now: { PaykitAllowanceFixtures.now })
            await manager.activate(identity: Fixtures.identityKey)
            let gate = await harness.sdk.holdNextOfferAcceptance()
            let accepting = Task { @MainActor in await manager.acceptOffersFromAllowers() }
            await Self.waitUntil { harness.log.entries.contains("offerAcceptanceWaitingForSdk") }
            XCTAssertTrue(harness.log.entries.contains("offerAcceptanceWaitingForSdk"))

            manager.pause(identity: Fixtures.identityKey)
            XCTAssertTrue(manager.entries.isEmpty)
            if reactivate {
                await manager.activate(identity: Fixtures.identityKey)
            }
            gate.open()
            let announced = await accepting.value
            XCTAssertTrue(announced.isEmpty)

            let accepted = await harness.sdk.acceptedAllowanceIds
            XCTAssertTrue(accepted.isEmpty, "A queued offer stays unanswered while allowances are disabled")
        }
    }

    @MainActor
    func testManagerAcceptsAnOfferFromTheAllowerWithoutAReviewSheet() async throws {
        let harness = AllowanceHarness()
        // The proposer took the allower role, so this wallet is the allowee.
        try await harness.sdk.setRecords([
            Fixtures.record(localRole: .allowee, state: .proposed, terms: Fixtures.standardTerms(), proposedByMe: false),
        ])
        let manager = PaykitAllowanceManager(sdk: harness.sdk, executor: harness.executor, now: { PaykitAllowanceFixtures.now })
        await manager.activate(identity: Fixtures.identityKey)
        XCTAssertNil(manager.proposalForPresentation(), "An offer from the allower never opens the review sheet")

        let accepted = await manager.acceptOffersFromAllowers()

        XCTAssertEqual(accepted.map(\.counterparty), [Fixtures.counterpartyKey])
        let acceptedIds = await harness.sdk.acceptedAllowanceIds
        XCTAssertEqual(acceptedIds, [Fixtures.walletAllowanceId])
        XCTAssertEqual(manager.entries.first?.status(at: Fixtures.now), .active)
        XCTAssertEqual(manager.entries.first?.role, .allowee)
        XCTAssertEqual(manager.entries.first?.canEnd, true, "The allowee can still end it")
        XCTAssertNil(manager.proposalForPresentation())

        let acceptedAgain = await manager.acceptOffersFromAllowers()
        XCTAssertTrue(acceptedAgain.isEmpty, "An accepted offer is not accepted or announced twice")
        let acceptedIdsAfter = await harness.sdk.acceptedAllowanceIds
        XCTAssertEqual(acceptedIdsAfter, [Fixtures.walletAllowanceId])
    }

    @MainActor
    func testManagerRetriesAFailedOfferAcceptanceAndAnnouncesItOnce() async throws {
        let harness = AllowanceHarness()
        try await harness.sdk.setRecords([
            Fixtures.record(localRole: .allowee, state: .proposed, terms: Fixtures.standardTerms(), proposedByMe: false),
        ])
        let manager = PaykitAllowanceManager(sdk: harness.sdk, executor: harness.executor, now: { PaykitAllowanceFixtures.now })
        await manager.activate(identity: Fixtures.identityKey)
        await harness.sdk.setAcceptAllowanceError(AllowanceMockError.unsupported)

        let failed = await manager.acceptOffersFromAllowers()

        XCTAssertTrue(failed.isEmpty, "A failed accept is not announced")
        XCTAssertEqual(manager.entries.first?.status(at: Fixtures.now), .awaitingMyAnswer, "The offer stays open for the next refresh")
        XCTAssertNil(manager.proposalForPresentation(), "A failed offer still never opens the review sheet")

        await harness.sdk.setAcceptAllowanceError(nil)
        let accepted = await manager.acceptOffersFromAllowers()
        let acceptedAgain = await manager.acceptOffersFromAllowers()

        XCTAssertEqual(accepted.map(\.counterparty), [Fixtures.counterpartyKey])
        XCTAssertTrue(acceptedAgain.isEmpty)
        let acceptedIds = await harness.sdk.acceptedAllowanceIds
        XCTAssertEqual(acceptedIds, [Fixtures.walletAllowanceId])
    }

    @MainActor
    func testManagerAcceptsAndAnnouncesOffersOnlyWhileTheSessionIsCurrent() async throws {
        let harness = AllowanceHarness()
        try await harness.sdk.setRecords([
            Fixtures.record(localRole: .allowee, state: .proposed, terms: Fixtures.standardTerms(), proposedByMe: false),
        ])
        let manager = PaykitAllowanceManager(sdk: harness.sdk, executor: harness.executor, now: { PaykitAllowanceFixtures.now })
        await manager.activate(identity: Fixtures.identityKey)

        let paused = await manager.acceptOffersFromAllowers(canContinue: { false })

        XCTAssertTrue(paused.isEmpty)
        XCTAssertFalse(harness.log.entries.contains("acceptAllowance"), "No accept while the session is paused or gone")

        let wentInactiveDuringAccept = await manager.acceptOffersFromAllowers(canContinue: {
            !harness.log.entries.contains("allowanceAccepted")
        })

        XCTAssertEqual(
            wentInactiveDuringAccept.map(\.counterparty), [Fixtures.counterpartyKey],
            "An accept made before the app went inactive is still announced: the offer is no longer answerable afterwards"
        )
        let acceptedIds = await harness.sdk.acceptedAllowanceIds
        XCTAssertEqual(acceptedIds, [Fixtures.walletAllowanceId])
    }

    @MainActor
    func testManagerDoesNotAnnounceAnOfferAcceptedAfterTheSessionEnded() async throws {
        let harness = AllowanceHarness()
        try await harness.sdk.setRecords([
            Fixtures.record(localRole: .allowee, state: .proposed, terms: Fixtures.standardTerms(), proposedByMe: false),
        ])
        let manager = PaykitAllowanceManager(sdk: harness.sdk, executor: harness.executor, now: { PaykitAllowanceFixtures.now })
        await manager.activate(identity: Fixtures.identityKey)

        let sessionEnded = await manager.acceptOffersFromAllowers(canAnnounce: { false })

        XCTAssertTrue(sessionEnded.isEmpty, "Sign-out, a profile switch or profile deletion mid-accept announces nothing")
        let acceptedIds = await harness.sdk.acceptedAllowanceIds
        XCTAssertEqual(acceptedIds, [Fixtures.walletAllowanceId])
    }

    @MainActor
    func testManagerAnnouncesAnOfferWhoseAcceptWasCutShortOnTheNextRefresh() async throws {
        let harness = AllowanceHarness()
        try await harness.sdk.setRecords([
            Fixtures.record(localRole: .allowee, state: .proposed, terms: Fixtures.standardTerms(), proposedByMe: false),
        ])
        let manager = PaykitAllowanceManager(sdk: harness.sdk, executor: harness.executor, now: { PaykitAllowanceFixtures.now })
        await manager.activate(identity: Fixtures.identityKey)
        await harness.sdk.setAcceptAllowanceErrorAfterCommit(CancellationError())

        let cutShort = await manager.acceptOffersFromAllowers()

        XCTAssertTrue(cutShort.isEmpty)
        let acceptedIds = await harness.sdk.acceptedAllowanceIds
        XCTAssertEqual(acceptedIds, [Fixtures.walletAllowanceId], "The SDK committed the accept before the call stopped")

        await harness.sdk.setAcceptAllowanceErrorAfterCommit(nil)
        let relaunched = PaykitAllowanceManager(sdk: harness.sdk, executor: harness.executor, now: { PaykitAllowanceFixtures.now })
        await relaunched.activate(identity: Fixtures.identityKey)
        let announced = await relaunched.acceptOffersFromAllowers()
        let announcedAgain = await relaunched.acceptOffersFromAllowers()

        XCTAssertEqual(announced.map(\.counterparty), [Fixtures.counterpartyKey], "The accepted offer is announced on the next refresh")
        XCTAssertTrue(announcedAgain.isEmpty, "and only once")
        let acceptedIdsAfter = await harness.sdk.acceptedAllowanceIds
        XCTAssertEqual(acceptedIdsAfter, [Fixtures.walletAllowanceId])
    }

    @MainActor
    func testManagerAnnouncesAnOfferWhoseMarkCouldNotBeSaved() async throws {
        let harness = AllowanceHarness()
        try await harness.sdk.setRecords([
            Fixtures.record(localRole: .allowee, state: .proposed, terms: Fixtures.standardTerms(), proposedByMe: false),
        ])
        let manager = PaykitAllowanceManager(sdk: harness.sdk, executor: harness.executor, now: { PaykitAllowanceFixtures.now })
        await manager.activate(identity: Fixtures.identityKey)
        harness.store.failSaves()

        let first = await manager.acceptOffersFromAllowers()
        harness.store.restoreSaves()
        let second = await manager.acceptOffersFromAllowers()

        XCTAssertEqual((first + second).map(\.counterparty), [Fixtures.counterpartyKey], "An offer accepted for the user is announced")
    }

    @MainActor
    func testManagerDoesNotAnnounceAnOfferAgainWhenClearingItsMarkFails() async throws {
        let harness = AllowanceHarness()
        try await harness.sdk.setRecords([
            Fixtures.record(localRole: .allowee, state: .proposed, terms: Fixtures.standardTerms(), proposedByMe: false),
        ])
        let manager = PaykitAllowanceManager(sdk: harness.sdk, executor: harness.executor, now: { PaykitAllowanceFixtures.now })
        await manager.activate(identity: Fixtures.identityKey)
        await harness.sdk.setAcceptAllowanceErrorAfterCommit(CancellationError())
        _ = await manager.acceptOffersFromAllowers()
        await harness.sdk.setAcceptAllowanceErrorAfterCommit(nil)
        let relaunched = PaykitAllowanceManager(sdk: harness.sdk, executor: harness.executor, now: { PaykitAllowanceFixtures.now })
        await relaunched.activate(identity: Fixtures.identityKey)

        harness.store.failSaves()
        let announced = await relaunched.acceptOffersFromAllowers()
        harness.store.restoreSaves()
        let announcedAgain = await relaunched.acceptOffersFromAllowers()

        XCTAssertEqual(announced.map(\.counterparty), [Fixtures.counterpartyKey])
        XCTAssertTrue(announcedAgain.isEmpty, "An offer already announced is not announced again")
        let marks = await harness.executor.localState(identity: Fixtures.identityKey).unannouncedOfferIds
        XCTAssertTrue(marks.isEmpty, "The next refresh retries the clear that failed")
    }

    @MainActor
    func testManagerForgetsWhatItAnnouncedWhenDeactivated() async throws {
        let harness = AllowanceHarness()
        try await harness.sdk.setRecords([
            Fixtures.record(localRole: .allowee, state: .proposed, terms: Fixtures.standardTerms(), proposedByMe: false),
        ])
        let manager = PaykitAllowanceManager(sdk: harness.sdk, executor: harness.executor, now: { PaykitAllowanceFixtures.now })
        await manager.activate(identity: Fixtures.identityKey)
        await harness.sdk.setAcceptAllowanceErrorAfterCommit(CancellationError())
        _ = await manager.acceptOffersFromAllowers()
        await harness.sdk.setAcceptAllowanceErrorAfterCommit(nil)
        let relaunched = PaykitAllowanceManager(sdk: harness.sdk, executor: harness.executor, now: { PaykitAllowanceFixtures.now })
        await relaunched.activate(identity: Fixtures.identityKey)
        harness.store.failSaves()
        let announced = await relaunched.acceptOffersFromAllowers()

        relaunched.deactivate()
        await relaunched.activate(identity: Fixtures.identityKey)
        let announcedAfterReactivation = await relaunched.acceptOffersFromAllowers()
        harness.store.restoreSaves()

        XCTAssertEqual(announced.map(\.counterparty), [Fixtures.counterpartyKey])
        XCTAssertEqual(
            announcedAfterReactivation.map(\.counterparty),
            [Fixtures.counterpartyKey],
            "A new session announces an offer whose mark is still stored"
        )
    }

    @MainActor
    func testAutomaticOfferAcceptanceKeepsAManualProposalWorking() async throws {
        let harness = AllowanceHarness()
        try await harness.sdk.setRecords([
            Fixtures.record(localRole: .allowee, state: .proposed, terms: Fixtures.standardTerms(), proposedByMe: false),
        ])
        await harness.sdk.setPeers([Fixtures.linkedPeer(state: .linked)])
        let gate = AllowanceGate()
        await harness.sdk.setProposeGate(gate)
        let manager = PaykitAllowanceManager(sdk: harness.sdk, executor: harness.executor, now: { PaykitAllowanceFixtures.now })
        await manager.activate(identity: Fixtures.identityKey)

        let proposing = Task { @MainActor in try await manager.propose(to: Fixtures.contact(), limits: Fixtures.limits) }
        while !harness.log.entries.contains("proposeAllowance") {
            await Task.yield()
        }
        XCTAssertTrue(manager.isWorking)

        let accepted = await manager.acceptOffersFromAllowers()

        XCTAssertEqual(accepted.count, 1)
        XCTAssertTrue(manager.isWorking, "A background accept must not re-enable Save while a proposal is in flight")
        gate.open()
        try await proposing.value
        XCTAssertFalse(manager.isWorking)
    }

    @MainActor
    func testManagerLeavesAnAskFromTheAlloweeForTheReviewSheet() async throws {
        let harness = AllowanceHarness()
        // The proposer took the allowee role, so this wallet is the allower and pays: the user decides.
        try await harness.sdk.setRecords([
            Fixtures.record(localRole: .allower, state: .proposed, terms: Fixtures.standardTerms(), proposedByMe: false),
        ])
        let manager = PaykitAllowanceManager(sdk: harness.sdk, executor: harness.executor, now: { PaykitAllowanceFixtures.now })
        await manager.activate(identity: Fixtures.identityKey)

        let accepted = await manager.acceptOffersFromAllowers()

        XCTAssertTrue(accepted.isEmpty)
        let acceptedIds = await harness.sdk.acceptedAllowanceIds
        XCTAssertTrue(acceptedIds.isEmpty)
        XCTAssertFalse(harness.log.entries.contains("acceptAllowance"))
        XCTAssertEqual(manager.proposalForPresentation()?.counterparty, Fixtures.counterpartyKey)
        XCTAssertEqual(manager.entries.first?.status(at: Fixtures.now), .awaitingMyAnswer)
    }

    @MainActor
    func testManagerNeverAcceptsAProposalItSentOrOneAlreadyAnswered() async throws {
        let harness = AllowanceHarness()
        let terms = try Fixtures.standardTerms()
        await harness.sdk.setRecords([
            Fixtures.record(allowanceId: "sent", localRole: .allower, state: .proposed, terms: terms, proposedByMe: true),
            Fixtures.record(allowanceId: "declined", localRole: .allowee, state: .rejected, terms: terms, proposedByMe: false),
            Fixtures.record(allowanceId: "ended", localRole: .allowee, state: .ended, terms: terms, proposedByMe: false),
        ])
        let manager = PaykitAllowanceManager(sdk: harness.sdk, executor: harness.executor, now: { PaykitAllowanceFixtures.now })
        await manager.activate(identity: Fixtures.identityKey)

        let accepted = await manager.acceptOffersFromAllowers()

        XCTAssertTrue(accepted.isEmpty)
        XCTAssertFalse(harness.log.entries.contains("acceptAllowance"))
    }

    // MARK: Helpers

    @MainActor
    func testReceivedRequestWithoutAmountCeilingIsDropped() async throws {
        let harness = AllowanceHarness()
        // Valid for the SDK: an expiry alone satisfies "an amount ceiling or expiry".
        let uncapped = try Paykit.AllowanceTerms(
            asset: PaykitIssuerInterop.bitcoinAsset,
            perPaymentAmount: nil,
            periodLimits: [],
            lifetimeAmountLimit: nil,
            activeFrom: nil,
            expiresAt: "2100-01-01T00:00:00Z",
            allowedPaymentEndpointIdentifiers: nil
        )
        await harness.sdk.setRecords([Fixtures.record(state: .proposed, terms: uncapped, proposedByMe: false)])
        let manager = PaykitAllowanceManager(sdk: harness.sdk, executor: harness.executor, now: { PaykitAllowanceFixtures.now }, payableNow: { $0 })
        await manager.activate(identity: Fixtures.identityKey)

        XCTAssertEqual(manager.entries, [])
        XCTAssertNil(PaykitAllowance(record: Fixtures.record(terms: uncapped, proposedByMe: false)))
        XCTAssertNotNil(PaykitAllowance(record: Fixtures.record(localRole: .allowee, terms: uncapped, proposedByMe: false)))
    }

    @MainActor
    func testManagerLeavesARequestWithUnknownCreationTimeManual() async throws {
        let harness = AllowanceHarness()
        try await harness.sdk.setRecords([Fixtures.record(terms: Fixtures.standardTerms())])
        let manager = PaykitAllowanceManager(sdk: harness.sdk, executor: harness.executor, now: { PaykitAllowanceFixtures.now }, payableNow: { $0 })
        await manager.activate(identity: Fixtures.identityKey)
        let request = try Fixtures.paymentRequest(createdAt: "not-a-timestamp")
        XCTAssertNil(request.createdAt)

        XCTAssertFalse(manager.coversRequest(request))
    }

    @MainActor
    private func assertPausedRecoveryRetainsAdmission(afterNodeStarts: Bool) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let admission = ProfileOperationAdmission(store: ProfileRemovalStore(url: directory.appendingPathComponent("pending.json")))
        let harness = AllowanceHarness()
        let request = try Fixtures.paymentRequest()
        let paidHash = String(repeating: "1", count: 64)
        try await harness.sdk.setAccountingState(Fixtures.accountingState(revision: 4, occurrences: [
            Fixtures.occurrence(requestId: "req-restored", attempts: [Fixtures.attemptRecord(id: "restored", status: .submitted)]),
        ]))
        harness.store.seed(PaykitAllowanceLocalState(journal: [
            Self.journalEntry(attemptId: "restored", request: request, stage: .submitted, paymentHash: paidHash),
        ]), identity: Fixtures.identityKey)
        let manager = PaykitAllowanceManager(sdk: harness.sdk, executor: harness.executor, profileAdmission: admission)
        if afterNodeStarts {
            await harness.executor.activate(identity: Fixtures.identityKey)
            harness.executor.stopAdmitting()
        }
        let gate = await harness.lookup.holdNextLookup()
        defer { gate.open() }
        let startup = try admission.capture()
        let recovery = try await admission.withScope(startup) {
            let recovery: Task<Void, Never>?
            if afterNodeStarts {
                recovery = Task { await manager.recoverOpenAttempts() }
            } else {
                manager.pause(identity: Fixtures.identityKey)
                recovery = nil
            }
            await Self.waitUntil { harness.log.entries.contains("lightningStatus") }
            return recovery
        }
        admission.release(startup)
        XCTAssertTrue(harness.log.entries.contains("lightningStatus"))

        let wipe = try admission.reserve(kind: .walletWipe, id: UUID())
        defer { admission.release(wipe) }
        let prematureDrain = expectation(description: "Wipe cannot clear state while paused recovery awaits the node")
        prematureDrain.isInverted = true
        let draining = Task {
            try await admission.drain(before: wipe)
            if !gate.hasOpened {
                prematureDrain.fulfill()
            }
            harness.store.seed(PaykitAllowanceLocalState(), identity: Fixtures.identityKey)
        }
        await fulfillment(of: [prematureDrain], timeout: 0.05)
        gate.open()
        try await draining.value
        await recovery?.value
        XCTAssertNil(try harness.store.load(identity: Fixtures.identityKey).lastTrustedTime)
    }

    private static func waitUntilOnMain(timeout: TimeInterval = 5, _ condition: @MainActor () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while await !condition(), Date() < deadline {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    private static func waitUntil(timeout: TimeInterval = 5, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    /// Three succeeded automatic payments this month total 49,500 sats of the 50,000 sat cap.
    private static func stateNearTheMonthlyCap() throws -> Paykit.AllowanceAccountingState {
        try Fixtures.accountingState(occurrences: [
            Fixtures.occurrence(requestId: "paid-1", attempts: [
                Fixtures.attemptRecord(id: "paid-1", amount: "0.0002", admittedAt: "2026-09-05T10:00:00Z", status: .succeeded),
            ]),
            Fixtures.occurrence(requestId: "paid-2", attempts: [
                Fixtures.attemptRecord(id: "paid-2", amount: "0.0002", admittedAt: "2026-09-12T10:00:00Z", status: .succeeded),
            ]),
            Fixtures.occurrence(requestId: "paid-3", attempts: [
                Fixtures.attemptRecord(id: "paid-3", amount: "0.000095", admittedAt: "2026-09-20T10:00:00Z", status: .succeeded),
            ]),
        ])
    }

    private static func journalEntry(
        attemptId: String,
        request: PaykitPaymentRequest,
        stage: PaykitAllowanceLocalState.Stage,
        paymentHash: String? = nil,
        paymentListVersion: UInt64? = nil
    ) -> PaykitAllowanceLocalState.JournalEntry {
        PaykitAllowanceLocalState.JournalEntry(
            attemptId: attemptId,
            isAutomatic: true,
            requestId: request.id,
            allowanceId: Fixtures.walletAllowanceId,
            amountSats: request.allowanceAmountSats,
            paymentEndpointIdentifier: Fixtures.lightningIdentifier,
            paymentHash: paymentHash,
            onchainAddress: nil,
            transactionId: nil,
            stage: stage,
            createdAt: Fixtures.now,
            paymentListVersion: paymentListVersion,
            previousPaymentListVersion: paymentListVersion.map { $0 - 1 }
        )
    }
}

// MARK: - Test doubles

private struct AllowanceHarness {
    static let paymentHash = String(repeating: "ab", count: 32)
    static let invoice = "lnbcrt10u1allowancetestinvoice"
    static let paymentAppId = "bitkit"

    let log = AllowanceCallLog()
    let store = AllowanceMemoryStore()
    let clock = AllowanceTestClock(PaykitAllowanceFixtures.now)
    let sdk: AllowanceSdkMock
    let payer: AllowancePayerMock
    let lookup: AllowanceLightningLookupMock
    let history = AllowanceSendHistory()
    let openPayments = OpenPaymentsSource()
    let notes: OnchainOpenPayments
    let notesStore = MemoryDefaults()
    let executor: PaykitAllowanceExecutor

    init(payment: PrivatePaykitAllowancePayment = Self.lightningPayment()) {
        sdk = AllowanceSdkMock(log: log)
        payer = AllowancePayerMock(log: log, payment: payment)
        lookup = AllowanceLightningLookupMock(log: log)
        let clock = clock
        let history = history
        notes = OnchainOpenPayments(environment: openPayments.environment, defaults: notesStore)
        executor = PaykitAllowanceExecutor(
            sdk: sdk, store: store, payer: payer, lightningLookup: lookup, sendHistory: history.history, openPayments: notes,
            now: { clock.now() }
        )
    }

    /// A payment from Savings that the network dropped, to `contact` or to nobody known.
    func dropPayment(_ txid: String, to contact: String?) {
        openPayments.entries = [OnchainBroadcastEntry(txid: txid, state: .dropped, kind: .send, feeSats: 300, replacesTxid: nil, createdAt: 1)]
        openPayments.activities = [txid: OnchainActivity(
            walletId: WalletScope.default, id: txid, txType: .sent, txId: txid, value: 1000, fee: 300, feeRate: 2,
            address: Self.onchainAddress, confirmed: false, timestamp: 1, isBoosted: false, boostTxIds: [], isTransfer: false,
            doesExist: false, confirmTimestamp: nil, channelId: nil, transferTxId: nil, contact: contact, createdAt: nil, updatedAt: nil,
            seenAt: nil
        )]
    }

    static func candidate(blocked: Paykit.AllowanceAccountingBlock? = nil) -> Paykit.AllowanceCandidate {
        Paykit.AllowanceCandidate(
            allowanceId: PaykitAllowanceFixtures.walletAllowanceId,
            eligiblePaymentEndpointIdentifiers: [PaykitAllowanceFixtures.lightningIdentifier],
            blocked: blocked
        )
    }

    static let onchainAddress = "bcrt1qallowancetestaddress"

    static func onchainPayment() -> PrivatePaykitAllowancePayment {
        PrivatePaykitAllowancePayment(
            endpoint: PublicPaykitService.Endpoint(
                methodId: .bitcoinOnchainP2wpkh,
                value: onchainAddress,
                min: nil,
                max: nil,
                rawPayload: "{\"value\":\"\(onchainAddress)\"}"
            ),
            context: PrivatePaykitPaymentContext(
                paymentAppsByEndpoint: [PaykitAllowanceFixtures.onchainIdentifier: paymentAppId],
                paymentListVersion: 3
            ),
            lightningPaymentHash: nil,
            lightningInvoiceHasAmount: false
        )
    }

    static func lightningPayment() -> PrivatePaykitAllowancePayment {
        PrivatePaykitAllowancePayment(
            endpoint: PublicPaykitService.Endpoint(
                methodId: .bitcoinLightningBolt11,
                value: invoice,
                min: nil,
                max: nil,
                rawPayload: "{\"value\":\"\(invoice)\"}"
            ),
            context: PrivatePaykitPaymentContext(
                paymentAppsByEndpoint: [PaykitAllowanceFixtures.lightningIdentifier: paymentAppId],
                paymentListVersion: 3
            ),
            lightningPaymentHash: paymentHash,
            lightningInvoiceHasAmount: true
        )
    }
}

private final class AllowanceCallLog: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []

    var entries: [String] {
        lock.withLock { storage }
    }

    func append(_ entry: String) {
        lock.withLock { storage.append(entry) }
    }
}

private final class AllowanceTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var date: Date

    init(_ date: Date) {
        self.date = date
    }

    func now() -> Date {
        lock.withLock { date }
    }

    func set(_ newDate: Date) {
        lock.withLock { date = newDate }
    }
}

private final class AllowanceMemoryStore: PaykitAllowanceStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var states: [String: PaykitAllowanceLocalState] = [:]
    private var pausedAfterRestore = false
    private var savesFail = false
    private var savesFailOnceSpent = false
    private var failingSaves = 0

    func load(identity: String) throws -> PaykitAllowanceLocalState {
        lock.withLock { states[identity] ?? PaykitAllowanceLocalState() }
    }

    func save(_ state: PaykitAllowanceLocalState, identity: String) throws {
        try lock.withLock {
            if savesFail || (savesFailOnceSpent && states[identity]?.automaticSpends.isEmpty == false) {
                throw AllowanceMockError.unsupported
            }
            if failingSaves > 0 {
                failingSaves -= 1
                throw AllowanceMockError.unsupported
            }
            states[identity] = state
        }
    }

    func isPausedAfterRestore() throws -> Bool {
        lock.withLock { pausedAfterRestore }
    }

    func setPausedAfterRestore(_ isPaused: Bool) throws {
        lock.withLock { pausedAfterRestore = isPaused }
    }

    func failSaves() {
        lock.withLock { savesFail = true }
    }

    /// Saves fail once an automatic spend is stored, so an attempt gets past its admission.
    func failSavesOnceSpent() {
        lock.withLock { savesFailOnceSpent = true }
    }

    func restoreSaves() {
        lock.withLock { savesFail = false }
    }

    func failNextSave() {
        lock.withLock { failingSaves = 1 }
    }

    func seed(_ state: PaykitAllowanceLocalState, identity: String) {
        lock.withLock { states[identity] = state }
    }
}

private struct AllowanceFailingPauseStore: PaykitAllowanceStoring {
    func load(identity _: String) throws -> PaykitAllowanceLocalState {
        PaykitAllowanceLocalState()
    }

    func save(_: PaykitAllowanceLocalState, identity _: String) throws {}

    func isPausedAfterRestore() throws -> Bool {
        false
    }

    func setPausedAfterRestore(_: Bool) throws {
        throw AllowanceMockError.unsupported
    }
}

private final class AllowanceFlags: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [Bool] = []

    var values: [Bool] {
        lock.withLock { storage }
    }

    func append(_ value: Bool) {
        lock.withLock { storage.append(value) }
    }
}

private final class AllowanceEventRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [PaykitAllowanceEvent] = []
    private var cancellable: AnyCancellable?

    init() {
        cancellable = PaykitAllowanceExecutor.eventPublisher.sink { [weak self] event in
            self?.append(event)
        }
    }

    var events: [PaykitAllowanceEvent] {
        lock.withLock { storage }
    }

    private func append(_ event: PaykitAllowanceEvent) {
        lock.withLock { storage.append(event) }
    }
}

/// A latch a test holds closed to stop a mocked payment mid-send.
private final class AllowanceGate: @unchecked Sendable {
    private let lock = NSLock()
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    var hasOpened: Bool {
        lock.lock()
        defer { lock.unlock() }
        return isOpen
    }

    func wait() async {
        await withCheckedContinuation { continuation in
            lock.lock()
            if isOpen {
                lock.unlock()
                continuation.resume()
            } else {
                waiters.append(continuation)
                lock.unlock()
            }
        }
    }

    func open() {
        lock.lock()
        isOpen = true
        let pending = waiters
        waiters = []
        lock.unlock()
        pending.forEach { $0.resume() }
    }
}

private enum AllowanceMockError: Error {
    case unsupported
}

/// Whether a restore runs, and since when each send would be on record.
private final class AllowanceSendHistory: @unchecked Sendable {
    private let lock = NSLock()
    private var isRestoring = false
    private var recordedSince = Date.distantPast

    func set(isRestoring: Bool = false, recordedSince: Date = .distantPast) {
        lock.withLock {
            self.isRestoring = isRestoring
            self.recordedSince = recordedSince
        }
    }

    var history: PaykitSendHistory {
        PaykitSendHistory(
            isRestoring: { self.lock.withLock { self.isRestoring } },
            recordsSends: { madeAt in self.lock.withLock { madeAt >= self.recordedSince } }
        )
    }
}

private actor AllowanceLightningLookupMock: PaykitLightningPaymentProofLookingUp {
    private let log: AllowanceCallLog
    private var statuses: [String: PaykitLightningPaymentProofStatus] = [:]

    init(log: AllowanceCallLog) {
        self.log = log
    }

    func setStatuses(_ statuses: [String: PaykitLightningPaymentProofStatus]) {
        self.statuses = statuses
    }

    private var lookupGate: AllowanceGate?

    func holdNextLookup() -> AllowanceGate {
        let gate = AllowanceGate()
        lookupGate = gate
        return gate
    }

    func status(paymentHash: String) async -> PaykitLightningPaymentProofStatus {
        log.append("lightningStatus")
        if let gate = lookupGate {
            lookupGate = nil
            await gate.wait()
        }
        return statuses[paymentHash.lowercased()] ?? .unknown
    }
}

private actor AllowancePayerMock: PaykitAllowancePaying {
    struct PreparedProof: Equatable {
        let appId: String
        let endpoint: String
        let allowanceId: String?
    }

    struct LightningPayment: Equatable {
        let bolt11: String
        let sats: UInt64?
    }

    private let log: AllowanceCallLog
    private let payment: PrivatePaykitAllowancePayment?
    private var resolveError: Error?
    private var claimError: Error?
    private var lightningError: Error?
    private var lightningGate: AllowanceGate?
    private var lightningErrorIsDefinite = true
    private(set) var callCount = 0
    private(set) var claimedRequestIds: [PaykitPaymentRequest.ID] = []
    private(set) var acceptanceIntents: [PaykitPaymentRequest.ID] = []
    private(set) var paymentListOutcomes: [PrivatePaymentListSendOutcome] = []
    private(set) var preparedProofs: [PreparedProof] = []
    private(set) var associatedPaymentHashes: [String] = []
    private(set) var lightningPayments: [LightningPayment] = []

    init(log: AllowanceCallLog, payment: PrivatePaykitAllowancePayment?) {
        self.log = log
        self.payment = payment
    }

    private func called(_ name: String) {
        callCount += 1
        log.append(name)
    }

    func setResolveError(_ error: Error?) {
        resolveError = error
    }

    func setClaimError(_ error: Error?) {
        claimError = error
    }

    func setLightningError(_ error: Error?) {
        lightningError = error
    }

    func setLightningErrorIsDefinite(_ definite: Bool) {
        lightningErrorIsDefinite = definite
    }

    /// Holds `payLightning` until the returned gate opens, so a test can act while the send is in progress.
    func holdLightning() -> AllowanceGate {
        let gate = AllowanceGate()
        lightningGate = gate
        return gate
    }

    private var resolveGate: AllowanceGate?

    /// Holds the next `resolve` until the returned gate opens, so a test can act while endpoints are looked up.
    func holdNextResolve() -> AllowanceGate {
        let gate = AllowanceGate()
        resolveGate = gate
        return gate
    }

    func resolve(_ request: PaykitPaymentRequest, eligibleIdentifiers: [String]) async throws -> PrivatePaykitAllowancePayment? {
        called("resolve")
        if let gate = resolveGate {
            resolveGate = nil
            await gate.wait()
        }
        if let resolveError {
            throw resolveError
        }
        return payment
    }

    private(set) var consumeOwners: [String] = []
    private var consumeError: Error?

    func setConsumeError(_ error: Error?) {
        consumeError = error
    }

    func consumePaymentList(
        publicKey: String,
        context: PrivatePaykitPaymentContext,
        attemptId: UUID,
        owner: String,
        expectedPreviousVersion: UInt64?
    ) async throws {
        called("consumePaymentList")
        if let consumeError {
            throw consumeError
        }
        consumeOwners.append(owner)
    }

    func resolvePaymentList(
        publicKey: String,
        context: PrivatePaykitPaymentContext,
        attemptId: UUID,
        outcome: PrivatePaymentListSendOutcome
    ) async {
        called("resolvePaymentList")
        paymentListOutcomes.append(outcome)
    }

    struct ReleasedList: Equatable {
        let publicKey: String
        let version: UInt64
        let previousVersion: UInt64?
    }

    private(set) var releasedLists: [ReleasedList] = []
    private(set) var releaseOwners: [String] = []
    private var releaseSucceeds = true

    func setReleaseSucceeds(_ succeeds: Bool) {
        releaseSucceeds = succeeds
    }

    private var storeFailingOnListRead: AllowanceMemoryStore?

    /// Fails journal saves from the read just before the list's version is journaled.
    func failSavesOnListRead(_ store: AllowanceMemoryStore) {
        storeFailingOnListRead = store
    }

    func consumedPaymentListVersion(publicKey: String) async -> UInt64? {
        storeFailingOnListRead?.failSaves()
        return nil
    }

    private var releaseGate: AllowanceGate?

    /// Holds the next list release until the returned gate opens.
    func holdNextRelease() -> AllowanceGate {
        let gate = AllowanceGate()
        releaseGate = gate
        return gate
    }

    func releaseConsumedPaymentList(publicKey: String, version: UInt64, previousVersion: UInt64?, owner: String) async -> Bool {
        called("releaseConsumedPaymentList")
        releasedLists.append(ReleasedList(publicKey: publicKey, version: version, previousVersion: previousVersion))
        releaseOwners.append(owner)
        if let gate = releaseGate {
            releaseGate = nil
            await gate.wait()
        }
        return releaseSucceeds
    }

    func claimForExecution(_ request: PaykitPaymentRequest) async throws {
        called("claimForExecution")
        if let claimError {
            throw claimError
        }
        claimedRequestIds.append(request.id)
    }

    private var intentGate: AllowanceGate?

    /// Holds the next `recordAcceptanceIntent` until the returned gate opens, so a test can act while it is saved.
    func holdNextIntent() -> AllowanceGate {
        let gate = AllowanceGate()
        intentGate = gate
        return gate
    }

    func recordAcceptanceIntent(_ request: PaykitPaymentRequest, identity: String) async throws -> Bool {
        called("recordAcceptanceIntent")
        if let gate = intentGate {
            intentGate = nil
            await gate.wait()
        }
        guard !acceptanceIntents.contains(request.id) else { return false }
        acceptanceIntents.append(request.id)
        return true
    }

    func seedAcceptanceIntent(_ id: PaykitPaymentRequest.ID) {
        acceptanceIntents.append(id)
    }

    func discardAcceptanceIntent(_ request: PaykitPaymentRequest, identity: String) async {
        called("discardAcceptanceIntent")
        acceptanceIntents.removeAll { $0 == request.id }
    }

    func ensurePaymentAllowed(_ request: PaykitPaymentRequest) async throws {
        called("ensurePaymentAllowed")
    }

    func prepareProof(_ request: PaykitPaymentRequest, paymentAppId: String, paymentEndpointIdentifier: String, allowanceId: String?) async throws {
        called("prepareProof")
        preparedProofs.append(PreparedProof(appId: paymentAppId, endpoint: paymentEndpointIdentifier, allowanceId: allowanceId))
    }

    func associateLightningPayment(_ request: PaykitPaymentRequest, paymentHash: String) async throws {
        called("associateLightningPayment")
        associatedPaymentHashes.append(paymentHash)
    }

    func payLightning(_ request: PaykitPaymentRequest, bolt11: String, sats: UInt64?) async throws {
        called("payLightning")
        lightningPayments.append(LightningPayment(bolt11: bolt11, sats: sats))
        if let lightningGate {
            await lightningGate.wait()
            // The real node call is cancellable, so a cancelled caller must not be able to stop the payment here.
            try Task.checkCancellation()
        }
        if let lightningError {
            throw lightningError
        }
    }

    private var storeFailingOnNodeRejection: AllowanceMemoryStore?

    func failSavesOnNodeRejection(_ store: AllowanceMemoryStore) {
        storeFailingOnNodeRejection = store
    }

    private var journalReadOnNodeRejection: (store: AllowanceMemoryStore, identity: String)?
    private(set) var journalStagesOnNodeRejection: [PaykitAllowanceLocalState.Stage] = []

    /// Reads the journal when the proof is cleared, so a test sees what recovery would find after a kill at that point.
    func readJournalOnNodeRejection(_ store: AllowanceMemoryStore, identity: String) {
        journalReadOnNodeRejection = (store, identity)
    }

    func failLightningPayment(paymentHash: String, submissionError: Error) async -> Bool {
        called("failLightningPayment")
        if let journalReadOnNodeRejection {
            journalStagesOnNodeRejection = (try? journalReadOnNodeRejection.store.load(identity: journalReadOnNodeRejection.identity))?
                .journal.map(\.stage) ?? []
        }
        storeFailingOnNodeRejection?.failSaves()
        return lightningErrorIsDefinite
    }

    func submissionSentNothing(_ submissionError: Error) async -> Bool {
        lightningErrorIsDefinite
    }

    private(set) var proofRemovalFails = false

    func failProofRemoval() {
        proofRemovalFails = true
    }

    private(set) var removedProofOwners: [String] = []

    func removeLightningProof(paymentHash: String, requestId: PaykitPaymentRequest.ID, identity: String) async -> Bool {
        called("removeLightningProof:\(paymentHash)")
        removedProofOwners.append("\(requestId.paymentRequestId)@\(identity)")
        return !proofRemovalFails
    }

    func cancelProofPreparation(_ request: PaykitPaymentRequest) async {
        called("cancelProofPreparation")
    }
}

private actor AllowanceSdkMock: PaykitAllowanceSdkHandling {
    static let automaticAttemptId = "attempt-1"
    static let manualAttemptId = "manual-1"

    private let log: AllowanceCallLog
    struct Proposal {
        let counterparty: String
        let localRole: Paykit.AllowanceLocalRole
        let terms: Paykit.AllowanceTerms
    }

    private var records: [Paykit.AllowanceRecord] = []
    private var peers: [LinkedPeerRecord] = []
    private var accountingState: Paykit.AllowanceAccountingState? = PaykitAllowanceFixtures.accountingState()
    private var queuedAccountingStates: [Paykit.AllowanceAccountingState?] = []
    private var accountingError: Error?
    private var candidates: [Paykit.AllowanceCandidate] = [AllowanceHarness.candidate()]
    private var automaticReservation: Paykit.PaymentAttemptDecision?
    private var manualReservation: Paykit.PaymentAttemptDecision?
    private var beginDecision: Paykit.PaymentAttemptDecision?
    private var beginError: Error?
    private var acceptError: Error?
    private var acceptAllowanceError: Error?
    private var proposeGate: AllowanceGate?
    private(set) var acceptedAllowanceIds: [String] = []
    private(set) var evaluatedTrustedTimes: [String] = []
    private(set) var selections: [Paykit.AllowanceSelectionInput] = []
    private(set) var acceptedEndpointIdentifiers: [String] = []
    private(set) var reservedAssociationRevisions: [UInt64] = []
    private(set) var recordedOutcomes: [Paykit.PaymentOutcomeReport] = []
    private(set) var reconciliations: [Paykit.AllowanceAccountingReconciliation] = []
    private(set) var manualOnlyOccurrences: [Paykit.PaymentOccurrence] = []
    private(set) var proposals: [Proposal] = []
    private(set) var acceptedCounterparties: [String] = []

    init(log: AllowanceCallLog) {
        self.log = log
    }

    func setRecords(_ records: [Paykit.AllowanceRecord]) {
        self.records = records
    }

    func setPeers(_ peers: [LinkedPeerRecord]) {
        self.peers = peers
    }

    func setAccountingState(_ state: Paykit.AllowanceAccountingState?) {
        accountingState = state
    }

    /// Served one per read, then the last one stays.
    func queueAccountingStates(_ states: [Paykit.AllowanceAccountingState?]) {
        queuedAccountingStates = states
    }

    func setAccountingError(_ error: Error?, afterReads reads: Int = 0) {
        (accountingError, readsBeforeAccountingError) = (error, reads)
    }

    private var readsBeforeAccountingError = 0

    private var markError: Error?

    func setMarkError(_ error: Error?) {
        markError = error
    }

    func setCandidates(_ candidates: [Paykit.AllowanceCandidate]) {
        self.candidates = candidates
    }

    func setAutomaticReservation(_ decision: Paykit.PaymentAttemptDecision) {
        automaticReservation = decision
    }

    func setManualReservation(_ decision: Paykit.PaymentAttemptDecision) {
        manualReservation = decision
    }

    func setBeginDecision(_ decision: Paykit.PaymentAttemptDecision) {
        beginDecision = decision
    }

    func setAcceptError(_ error: Error?) {
        acceptError = error
    }

    func setAcceptAllowanceError(_ error: Error?) {
        acceptAllowanceError = error
    }

    func setProposeGate(_ gate: AllowanceGate?) {
        proposeGate = gate
    }

    func setBeginError(_ error: Error?) {
        beginError = error
    }

    func linkedPeers() async throws -> [LinkedPeerRecord] {
        log.append("linkedPeers")
        return peers
    }

    private var listGate: AllowanceGate?

    /// Holds the next `listAllowances` until the returned gate opens, so a test can act while a refresh is in flight.
    func holdNextList() -> AllowanceGate {
        let gate = AllowanceGate()
        listGate = gate
        return gate
    }

    func listAllowances(filter: Paykit.AllowanceFilter) async throws -> [Paykit.AllowanceRecord] {
        log.append("listAllowances")
        if let gate = listGate {
            listGate = nil
            await gate.wait()
        }
        return records
    }

    func proposeAllowance(
        counterparty: String,
        localRole: Paykit.AllowanceLocalRole,
        terms: Paykit.AllowanceTerms
    ) async throws -> Paykit.AllowanceRecord {
        log.append("proposeAllowance")
        if let proposeGate {
            await proposeGate.wait()
        }
        proposals.append(Proposal(counterparty: counterparty, localRole: localRole, terms: terms))
        let record = PaykitAllowanceFixtures.record(
            allowanceId: "proposed-\(proposals.count)",
            counterparty: counterparty,
            state: .proposed,
            terms: terms
        )
        records.append(record)
        return record
    }

    private var acceptAllowanceErrorAfterCommit: Error?

    func setAcceptAllowanceErrorAfterCommit(_ error: Error?) {
        acceptAllowanceErrorAfterCommit = error
    }

    private var offerAcceptanceGate: AllowanceGate?

    func holdNextOfferAcceptance() -> AllowanceGate {
        let gate = AllowanceGate()
        offerAcceptanceGate = gate
        return gate
    }

    func acceptAllowance(
        counterparty: String,
        allowanceId: String,
        expectedProposalStreamItemId: UInt64,
        admit: @Sendable () async throws -> Void
    ) async throws -> Paykit.AllowanceRecord {
        if let gate = offerAcceptanceGate {
            offerAcceptanceGate = nil
            log.append("offerAcceptanceWaitingForSdk")
            await gate.wait()
        }
        try await admit()
        log.append("acceptAllowance")
        if let acceptAllowanceError {
            throw acceptAllowanceError
        }
        acceptedCounterparties.append(counterparty)
        guard let index = records.firstIndex(where: { $0.counterparty == counterparty && $0.allowanceId == allowanceId }) else {
            throw AllowanceMockError.unsupported
        }
        records[index].state = .accepted
        acceptedAllowanceIds.append(allowanceId)
        log.append("allowanceAccepted")
        if let acceptAllowanceErrorAfterCommit {
            throw acceptAllowanceErrorAfterCommit
        }
        return records[index]
    }

    func rejectAllowance(counterparty: String, allowanceId: String) async throws -> Paykit.AllowanceRecord {
        log.append("rejectAllowance")
        throw AllowanceMockError.unsupported
    }

    func endAllowance(counterparty: String, allowanceId: String) async throws -> Paykit.AllowanceRecord {
        log.append("endAllowance")
        throw AllowanceMockError.unsupported
    }

    func receivePrivateMessages(counterparty: String) async throws -> Paykit.PrivateStreamIntakeReport {
        log.append("receivePrivateMessages")
        return Paykit.PrivateStreamIntakeReport(receiveBatchId: nil, streamItemIds: [], eventConflicts: [])
    }

    func processOutboundPrivateMessages(counterparty: String) async throws -> Paykit.OutboundPrivateSendReport {
        log.append("processOutboundPrivateMessages")
        return Paykit.OutboundPrivateSendReport(attempted: [], sent: [], failed: [], reservationCleanupFailures: [], recoveryMarkerFailures: [])
    }

    func allowanceAccountingState() async throws -> Paykit.AllowanceAccountingState? {
        log.append("allowanceAccountingState")
        if let accountingError {
            guard readsBeforeAccountingError > 0 else { throw accountingError }
            readsBeforeAccountingError -= 1
        }
        if !queuedAccountingStates.isEmpty {
            accountingState = queuedAccountingStates.removeFirst()
        }
        return accountingState
    }

    func reconcileAllowanceAccounting(_ reconciliation: Paykit.AllowanceAccountingReconciliation) async throws -> Paykit.AllowanceAccountingState {
        log.append("reconcileAllowanceAccounting")
        reconciliations.append(reconciliation)
        let reconciled = Paykit.AllowanceAccountingState(
            revision: (reconciliation.expectedRevision ?? 0) + 1,
            epoch: accountingState?.epoch ?? "epoch-1",
            requiresReconciliation: false,
            history: reconciliation.history
        )
        accountingState = reconciled
        return reconciled
    }

    func evaluateAllowanceCandidates(scope: Paykit.PaymentRequestScope, trustedTime: String) async throws -> [Paykit.AllowanceCandidate] {
        log.append("evaluateAllowanceCandidates")
        evaluatedTrustedTimes.append(trustedTime)
        return candidates
    }

    private var beforeAcceptance: (@Sendable () async -> Void)?

    /// Runs before the acceptance's `admit`, as a wait for the SDK lock would.
    func setBeforeAcceptance(_ action: (@Sendable () async -> Void)?) {
        beforeAcceptance = action
    }

    func acceptPaymentRequestAutomatically(
        scope: Paykit.PaymentRequestScope,
        selection: Paykit.AllowanceSelectionInput,
        checks: Paykit.PaymentExecutionChecks,
        admit: @Sendable () async throws -> Void
    ) async throws -> Paykit.AllowanceAssociationRecord {
        await beforeAcceptance?()
        try await admit()
        log.append("acceptPaymentRequestAutomatically")
        if let acceptError {
            throw acceptError
        }
        selections.append(selection)
        acceptedEndpointIdentifiers.append(checks.paymentEndpointIdentifier)
        return Paykit.AllowanceAssociationRecord(
            request: PaykitAllowanceFixtures.accountingScope(scope.paymentRequestId),
            revisions: [
                Paykit.AllowanceAssociationRevision(
                    revision: 1,
                    allowanceId: selection.allowanceId,
                    effectiveFrom: nil,
                    authorizationId: nil,
                    authorizedAt: selection.trustedTime
                ),
            ]
        )
    }

    private var storeFailingJournal: AllowanceMemoryStore?

    /// Fails the next journal save, the one that records the attempt this reservation returns.
    func failJournalAfterReservation(_ store: AllowanceMemoryStore) {
        storeFailingJournal = store
    }

    func reserveAutomaticPayment(
        occurrence: Paykit.PaymentOccurrence,
        expectedAssociationRevision: UInt64,
        checks: Paykit.PaymentExecutionChecks
    ) async throws -> Paykit.PaymentAttemptDecision {
        log.append("reserveAutomaticPayment")
        storeFailingJournal?.failNextSave()
        storeFailingJournal = nil
        reservedAssociationRevisions.append(expectedAssociationRevision)
        if let automaticReservation {
            return automaticReservation
        }
        return try .ready(attempt: PaykitAllowanceFixtures.attemptRecord(
            id: Self.automaticAttemptId,
            admittedAt: checks.trustedTime,
            status: .prepared
        ))
    }

    func reserveManualPayment(occurrence: Paykit.PaymentOccurrence, checks: Paykit.PaymentExecutionChecks) async throws -> Paykit
        .PaymentAttemptDecision
    {
        log.append("reserveManualPayment")
        if let manualReservation {
            return manualReservation
        }
        return try .ready(attempt: PaykitAllowanceFixtures.attemptRecord(
            id: Self.manualAttemptId,
            mode: .manual,
            allowanceId: nil,
            admittedAt: checks.trustedTime,
            status: .prepared
        ))
    }

    private var beginGate: AllowanceGate?

    func holdNextBegin() -> AllowanceGate {
        let gate = AllowanceGate()
        beginGate = gate
        return gate
    }

    func beginPaymentExecution(attemptId: String, checks: Paykit.PaymentExecutionChecks) async throws -> Paykit.PaymentAttemptDecision {
        log.append("beginPaymentExecution")
        if let gate = beginGate {
            beginGate = nil
            await gate.wait()
        }
        if let beginError {
            throw beginError
        }
        if let beginDecision {
            return beginDecision
        }
        return try .ready(attempt: PaykitAllowanceFixtures.attemptRecord(id: attemptId, admittedAt: checks.trustedTime, status: .submitted))
    }

    private var outcomeGate: AllowanceGate?

    func holdNextOutcome() -> AllowanceGate {
        let gate = AllowanceGate()
        outcomeGate = gate
        return gate
    }

    /// As the SDK does: "Unissued payment cannot be reported as settled". Not in a reconciliation, which makes prepared
    /// attempts unknown before it applies the outcomes.
    private func refuseUnissued(_ reports: [Paykit.PaymentOutcomeReport]) throws {
        var prepared = Set((accountingState?.history.occurrences ?? []).flatMap(\.attempts).filter { $0.status == .prepared }.map(\.attemptId))
        for report in reports {
            guard report.outcome != .succeeded || !prepared.contains(report.attemptId) else { throw AllowanceMockError.unsupported }
            prepared.remove(report.attemptId)
        }
    }

    func recordPaymentOutcome(_ report: Paykit.PaymentOutcomeReport) async throws -> Paykit.PaymentAttemptRecord {
        log.append("recordPaymentOutcome")
        try refuseUnissued(recordedOutcomes.filter { $0.attemptId == report.attemptId } + [report])
        recordedOutcomes.append(report)
        if let gate = outcomeGate {
            outcomeGate = nil
            await gate.wait()
        }
        let status: Paykit.PaymentExecutionStatus = switch report.outcome {
        case .succeeded: .succeeded
        case .failed: .failed
        case .unknown: .unknown
        }
        return try PaykitAllowanceFixtures.attemptRecord(id: report.attemptId, status: status)
    }

    func markPaymentManualOnly(occurrence: Paykit.PaymentOccurrence) async throws -> Paykit.PaymentOccurrenceRecord {
        log.append("markPaymentManualOnly")
        if let markError {
            throw markError
        }
        manualOnlyOccurrences.append(occurrence)
        return Paykit.PaymentOccurrenceRecord(
            key: Paykit.PaymentOccurrenceKey(
                request: PaykitAllowanceFixtures.accountingScope(occurrence.request.paymentRequestId),
                billingPeriod: nil
            ),
            disposition: .manualOnly,
            allowanceId: nil,
            associationRevision: nil,
            attempts: []
        )
    }
}

private final class PayableProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [[PaykitPaymentRequest.ID]] = []

    var first: [PaykitPaymentRequest.ID]? {
        lock.withLock { recorded.first }
    }

    func record(_ ids: [PaykitPaymentRequest.ID]) {
        lock.withLock { recorded.append(ids) }
    }
}

private final class StateProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [(Bool, Bool)] = []

    var all: [(Bool, Bool)] {
        lock.withLock { recorded }
    }

    func record(_ state: (Bool, Bool)) {
        lock.withLock { recorded.append(state) }
    }
}
