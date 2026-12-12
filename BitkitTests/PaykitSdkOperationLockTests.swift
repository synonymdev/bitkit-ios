@testable import Bitkit
import Paykit
import XCTest

final class PaykitSdkOperationLockTests: XCTestCase {
    func testBackupExportPairsVersionAfterQueuedMutationAndRejectsLaterChanges() async throws {
        let sdk = PublicReadSdk(noPointer: .init())
        let service = PaykitSdkService(sdkFactory: { sdk })
        let identity = try await service.backupIdentity()
        let initialVersion = await service.backupStateVersion
        let (gate, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        let started = expectation(description: "SDK mutation started")
        sdk.paymentMutation = { _ in
            started.fulfill()
            for await _ in gate {}
        }
        let mutation = Task { try await service.claimPaymentRequestForExecution(counterparty: "peer", paymentRequestId: "request") }
        await fulfillment(of: [started], timeout: 2)
        let export = Task { try await service.exportBackupSnapshot(priority: .interactive) }
        try await Task.sleep(for: .milliseconds(50))
        release.finish()
        do {
            _ = try await mutation.value
            XCTFail("Expected partial mutation failure")
        } catch PaymentMutationReached.reached {}

        let snapshot = try await export.value
        XCTAssertEqual(snapshot.state, "backup")
        XCTAssertGreaterThan(snapshot.version, initialVersion)
        try await service.validateBackupSnapshot(version: snapshot.version, identity: identity)

        sdk.paymentMutation = { _ in }
        do {
            _ = try await service.claimPaymentRequestForExecution(counterparty: "peer", paymentRequestId: "request")
        } catch PaymentMutationReached.reached {}
        do {
            try await service.validateBackupSnapshot(version: snapshot.version, identity: identity)
            XCTFail("Expected later SDK change to invalidate the snapshot")
        } catch WalletBackupSnapshotError.changed {}
    }

    func testBackupIdentityFenceSurvivesRecaptureAfterRuntimeReplacement() async throws {
        let sdk = PublicReadSdk(noPointer: .init())
        let service = PaykitSdkService(sdkFactory: { sdk })
        let identity = try await service.backupIdentity()
        var captures = 0
        do {
            try await WalletBackupChangeTracker().capture {
                captures += 1
                if captures == 1 {
                    await service.clearState()
                    throw WalletBackupSnapshotError.changed
                }
                let snapshot = try await service.exportBackupSnapshot(priority: .interactive)
                try await service.validateBackupSnapshot(version: snapshot.version, identity: identity)
            }
            XCTFail("A fresh content baseline must not acknowledge a different identity")
        } catch PubkyServiceError.identityChanged {}
        XCTAssertEqual(captures, 2)
    }

    private actor Recorder {
        private(set) var events: [String] = []

        func record(_ event: String) {
            events.append(event)
        }
    }

    func testInboxObservationPrecedesQueuedPublicationAndTracksOnlyReceive() async throws {
        for changed in [false, true] {
            for observeFails in [false, true] {
                let sdk = PublicReadSdk(noPointer: .init())
                let service = PaykitSdkService(sdkFactory: { sdk })
                let recorder = Recorder()
                let gate = AsyncGate()
                defer { gate.open() }
                let started = expectation(description: "Receive started")
                let received = expectation(description: "Receive reported once")
                received.assertForOverFulfill = true
                let identity = String(repeating: "y", count: 52)
                let synchronizationDate = Date(timeIntervalSince1970: 1_800_000_000)
                sdk.inboxReceive = {
                    await recorder.record("receive")
                    started.fulfill()
                    await gate.wait()
                    if changed {
                        sdk.backupRevision = "changed"
                    }
                    return []
                }
                sdk.inboxObservation = {
                    await recorder.record("observe")
                    let version = await service.backupStateVersion
                    XCTAssertEqual(version, changed ? 1 : 0)
                    if observeFails {
                        throw PaymentMutationReached.reached
                    }
                    return PaykitStateObservation(
                        publicKey: identity, keyGeneration: 1, observedAt: "2027-01-15T08:00:00Z",
                        contacts: [], linkedPeers: [], paymentRequests: [], receipts: []
                    )
                }
                sdk.publication = { _ in await recorder.record("publish") }
                let refresh = Task {
                    try await service.receiveAndObserveState(expectedIdentity: identity) { reports in
                        XCTAssertTrue(reports.isEmpty)
                        received.fulfill()
                        return synchronizationDate
                    }
                }
                await fulfillment(of: [started], timeout: 2)
                let publication = Task { try await service.syncPaykitApp(privatePaymentsEnabled: false, priority: .background) }
                try await Task.sleep(for: .milliseconds(50))
                let heldEvents = await recorder.events
                XCTAssertEqual(heldEvents, ["receive"])
                gate.open()
                do {
                    let result = try await refresh.value
                    XCTAssertFalse(observeFails)
                    XCTAssertEqual(result.observation.publicKey, identity)
                    XCTAssertEqual(result.synchronizationDate, synchronizationDate)
                } catch PaymentMutationReached.reached {
                    XCTAssertTrue(observeFails)
                }
                try await publication.value
                await fulfillment(of: [received], timeout: 2)
                let events = await recorder.events
                let version = await service.backupStateVersion
                XCTAssertEqual(events, ["receive", "observe", "publish"])
                XCTAssertEqual(version, changed ? 1 : 0)
            }
        }
    }

    @MainActor
    func testInboxObservationYieldsAfterReceiveToPaymentReviewCancellationAndWipe() async throws {
        for boundary in ["payment", "review", "cancellation", "wipe"] {
            let sdk = PublicReadSdk(noPointer: .init())
            let service = PaykitSdkService(sdkFactory: { sdk })
            let recorder = Recorder()
            let gate = AsyncGate()
            defer { gate.open() }
            let started = expectation(description: "Receive started")
            let received = expectation(description: "Receive reported once")
            received.assertForOverFulfill = true
            sdk.inboxReceive = {
                await recorder.record("receive")
                started.fulfill()
                await gate.wait()
                sdk.backupRevision = "changed"
                return []
            }
            sdk.inboxObservation = {
                XCTFail("Observation must yield at the second boundary")
                throw PaymentMutationReached.reached
            }
            sdk.lockedRead = {
                XCTAssertEqual(sdk.backupRevision, "changed")
                await recorder.record("authority")
            }
            let refresh = Task {
                try await service.receiveAndObserveState(expectedIdentity: String(repeating: "y", count: 52)) { _ in
                    received.fulfill()
                    return Date()
                }
            }
            await fulfillment(of: [started], timeout: 2)
            let payment = boundary == "payment" ? PaykitPaymentActivity.shared.begin() : nil
            let review = boundary == "review" ? PaykitPaymentActivity.shared.beginReview() : nil
            defer {
                if let payment {
                    PaykitPaymentActivity.shared.end(payment)
                }
                if let review {
                    PaykitPaymentActivity.shared.endReview(review)
                }
            }
            if boundary == "cancellation" {
                refresh.cancel()
            }
            let wipe = boundary == "wipe" ? Task { try await service.withWalletWipe {} } : nil
            if wipe != nil {
                let deadline = ContinuousClock.now.advanced(by: .seconds(2))
                while await (try? service.backupIdentity()) != nil, ContinuousClock.now < deadline {
                    await Task.yield()
                }
                let identity = try? await service.backupIdentity()
                XCTAssertNil(identity, "Wipe must close admission before receive resumes")
            }
            let authority = wipe == nil ? Task { try await service.contactRecords() } : nil
            if boundary == "cancellation" {
                do {
                    _ = try await authority?.value
                    XCTFail("New ordinary work entered before the cancelled receive finished")
                } catch ProfileRemovalStore.StoreError.changed {}
                let heldEvents = await recorder.events
                XCTAssertEqual(heldEvents, ["receive"])
            }
            gate.open()
            do {
                _ = try await refresh.value
                XCTFail("Expected the refresh to stop after receive")
            } catch is CancellationError {
                XCTAssertEqual(boundary, "cancellation")
            } catch PaykitPaymentRequestError.operationInProgress {
                XCTAssertTrue(["payment", "review"].contains(boundary))
            } catch let PaykitError.Storage(code, _) {
                XCTAssertEqual(boundary, "wipe")
                XCTAssertEqual(code, "wallet_wipe_in_progress")
            }
            try await wipe?.value
            await fulfillment(of: [received], timeout: 2)
            if boundary == "cancellation" {
                _ = try await service.contactRecords()
            } else {
                _ = try await authority?.value
            }
            let events = await recorder.events
            let version = await service.backupStateVersion
            XCTAssertEqual(events, boundary == "wipe" ? ["receive"] : ["receive", "authority"])
            XCTAssertEqual(version, 1)
        }
    }

    func testInboxReceiveFailureDoesNotObserveOrReplay() async throws {
        let sdk = PublicReadSdk(noPointer: .init())
        let recorder = Recorder()
        sdk.inboxReceive = {
            await recorder.record("receive")
            throw PaymentMutationReached.reached
        }
        sdk.inboxObservation = {
            XCTFail("A failed receive must not be observed")
            throw PaymentMutationReached.reached
        }
        let service = PaykitSdkService(sdkFactory: { sdk })
        do {
            _ = try await service.receiveAndObserveState(expectedIdentity: String(repeating: "y", count: 52)) { _ in
                XCTFail("A failed receive has no report")
                return Date()
            }
            XCTFail("Expected receive failure")
        } catch PaymentMutationReached.reached {}
        let events = await recorder.events
        let version = await service.backupStateVersion
        XCTAssertEqual(events, ["receive"])
        XCTAssertEqual(version, 1)
    }

    func testInboxRefreshRejectsQueuedRuntimeReplacementAndAnotherObservedIdentity() async throws {
        let sdk = PublicReadSdk(noPointer: .init())
        let service = PaykitSdkService(sdkFactory: { sdk })
        let gate = AsyncGate()
        defer { gate.open() }
        let started = expectation(description: "Holder started")
        sdk.lockedRead = {
            started.fulfill()
            await gate.wait()
        }
        sdk.inboxReceive = {
            XCTFail("A replaced queued runtime must not receive")
            return []
        }
        let holder = Task { try await service.contactRecords() }
        await fulfillment(of: [started], timeout: 2)
        let reset = Task { await service.clearState() }
        try await Task.sleep(for: .milliseconds(50))
        let identity = String(repeating: "y", count: 52)
        let refresh = Task {
            try await service.receiveAndObserveState(expectedIdentity: identity) { _ in Date() }
        }
        try await Task.sleep(for: .milliseconds(50))
        gate.open()
        _ = try await holder.value
        await reset.value
        do {
            _ = try await refresh.value
            XCTFail("Expected old-runtime refresh rejection")
        } catch PubkyServiceError.identityChanged {}

        sdk.inboxReceive = { [] }
        sdk.inboxObservation = {
            PaykitStateObservation(
                publicKey: String(repeating: "b", count: 52), keyGeneration: 1, observedAt: "2027-01-15T08:00:00Z",
                contacts: [], linkedPeers: [], paymentRequests: [], receipts: []
            )
        }
        let received = expectation(description: "Current receive retained despite mismatched observation")
        received.assertForOverFulfill = true
        do {
            _ = try await service.receiveAndObserveState(expectedIdentity: identity) { _ in
                received.fulfill()
                return Date()
            }
            XCTFail("Another identity must not reach the projection")
        } catch PubkyServiceError.identityChanged {}
        await fulfillment(of: [received], timeout: 2)
    }

    func testInteractiveWorkOvertakesOnlyQueuedPublicationWithBoundedFairness() async throws {
        try await assertQueuedOrder(
            priorities: [.background, .background, .interactive, .interactive, .interactive, .interactive],
            expected: [2, 3, 4, 0, 5, 1]
        )
    }

    func testInteractiveWorkCannotCrossAnOrderedOperation() async throws {
        try await assertQueuedOrder(
            priorities: [.background, .interactive, .ordered, .background, .interactive],
            expected: [1, 0, 2, 4, 3]
        )
    }

    func testCancelledInteractiveWorkDoesNotExecuteOrBlockPublication() async throws {
        try await assertQueuedOrder(
            priorities: [.background, .interactive],
            expected: [0],
            cancelIndex: 1
        )
    }

    func testCapabilitySyncPriorityPreservesOrderedWorkAndOnlyOvertakesQueuedBackgroundWork() async throws {
        let operations: [(PaykitSdkService) async throws -> Void] = [
            { _ = try await $0.receivePrivateMessagesFromLinkedPeers(priority: .background) },
            { _ = try await $0.ensureLinkWithPeer("peer", priority: .background) },
            { _ = try await $0.receivePrivateMessages(counterparty: "peer", priority: .background) },
        ]
        let cases: [(priority: PaykitSdkOperationLock.Priority?, orderedBarrier: Bool, expected: [String])] = [
            (nil, false, ["active", "intake", "publish"]),
            (.interactive, false, ["active", "publish", "intake"]),
            (.interactive, true, ["active", "intake", "ordered", "publish"]),
        ]
        for operation in operations {
            for testCase in cases {
                let recorder = Recorder()
                let (gate, release) = AsyncStream<Void>.makeStream()
                defer { release.finish() }
                let started = expectation(description: "Active SDK operation started")
                let sdk = PublicReadSdk(noPointer: .init())
                sdk.lockedRead = {
                    if await recorder.events.isEmpty {
                        await recorder.record("active")
                        started.fulfill()
                        for await _ in gate {}
                    } else {
                        await recorder.record("ordered")
                    }
                }
                sdk.intake = { await recorder.record("intake") }
                sdk.publication = { capabilities in
                    XCTAssertFalse(capabilities.privatePayments)
                    await recorder.record("publish")
                }
                let service = PaykitSdkService(sdkFactory: { sdk })
                let active = Task { _ = try await service.contactRecords() }
                await fulfillment(of: [started], timeout: 2)

                let intake = Task { try await operation(service) }
                try await Task.sleep(for: .milliseconds(50))
                let barrier = testCase.orderedBarrier ? Task { _ = try await service.contactRecords() } : nil
                if barrier != nil {
                    try await Task.sleep(for: .milliseconds(50))
                }
                let publication = Task {
                    if let priority = testCase.priority {
                        try await service.syncPaykitApp(privatePaymentsEnabled: false, priority: priority)
                    } else {
                        try await service.syncPaykitApp(privatePaymentsEnabled: false)
                    }
                }
                try await Task.sleep(for: .milliseconds(50))
                let heldEvents = await recorder.events
                XCTAssertEqual(heldEvents, ["active"])

                release.finish()
                try await active.value
                try await intake.value
                try await barrier?.value
                try await publication.value
                let events = await recorder.events
                XCTAssertEqual(events, testCase.expected)
            }
        }
    }

    func testPaymentMutationsOvertakeBackgroundWorkWithoutCrossingOrderedWork() async throws {
        for operation in ["claim", "claimAndAccept", "proof", "orderedProof"] {
            for orderedBarrier in [false, true] {
                let recorder = Recorder()
                let (gate, release) = AsyncStream<Void>.makeStream()
                defer { release.finish() }
                let started = expectation(description: "Active SDK operation started")
                let sdk = PublicReadSdk(noPointer: .init())
                sdk.lockedRead = {
                    if await recorder.events.isEmpty {
                        await recorder.record("active")
                        started.fulfill()
                        for await _ in gate {}
                    } else {
                        await recorder.record("ordered")
                    }
                }
                sdk.intake = { await recorder.record("intake") }
                sdk.paymentMutation = { nativeOperation in
                    XCTAssertEqual(nativeOperation, operation == "orderedProof" ? "proof" : operation)
                    await recorder.record("payment")
                }
                let lock = PaykitSdkOperationLock()
                let service = PaykitSdkService(operationLock: lock, sdkFactory: { sdk })
                let active = Task { _ = try await service.contactRecords() }
                await fulfillment(of: [started], timeout: 2)
                let intake = Task { _ = try await service.receivePrivateMessagesFromLinkedPeers(priority: .background) }
                await waitForWaiters(lock, count: 1)
                let barrier = orderedBarrier ? Task { _ = try await service.contactRecords() } : nil
                if orderedBarrier {
                    await waitForWaiters(lock, count: 2)
                }
                let payment = Task {
                    do {
                        if operation == "orderedProof" {
                            _ = try await service.submitPaymentProof(
                                counterparty: "peer", paymentRequestId: "request", proof: self.proofSubmission()
                            )
                        } else if operation == "proof" {
                            _ = try await service.submitPaymentProof(
                                counterparty: "peer", paymentRequestId: "request", proof: self.proofSubmission(), priority: .interactive
                            )
                        } else if operation == "claimAndAccept" {
                            _ = try await service.acceptPaymentRequest(
                                counterparty: "peer",
                                paymentRequestId: "request",
                                expectedProposalStreamItemId: 1
                            )
                        } else {
                            _ = try await service.claimPaymentRequestForExecution(counterparty: "peer", paymentRequestId: "request")
                        }
                        XCTFail("Expected the SDK test operation to throw")
                    } catch PaymentMutationReached.reached {}
                }
                await waitForWaiters(lock, count: orderedBarrier ? 3 : 2)
                release.finish()
                try await active.value
                try await intake.value
                try await barrier?.value
                try await payment.value
                let events = await recorder.events
                let expected = orderedBarrier ? ["active", "intake", "ordered", "payment"] :
                    operation == "orderedProof" ? ["active", "intake", "payment"] : ["active", "payment", "intake"]
                XCTAssertEqual(events, expected, "Operation: \(operation), ordered barrier: \(orderedBarrier)")
            }
        }
    }

    func testProofEnqueueCancellationPreservesNativeOwnershipUntilCompletion() async throws {
        for cancelBeforeAdmission in [true, false] {
            let gate = AsyncGate()
            defer { gate.open() }
            let recorder = Recorder()
            let started = expectation(description: "Active SDK operation started")
            let sdk = PublicReadSdk(noPointer: .init())
            sdk.lockedRead = {
                if cancelBeforeAdmission, await recorder.events.isEmpty {
                    await recorder.record("active")
                    started.fulfill()
                    await gate.wait()
                } else {
                    await recorder.record("next")
                }
            }
            sdk.paymentMutation = { _ in
                await recorder.record("proof")
                started.fulfill()
                await gate.wait()
            }
            let service = PaykitSdkService(sdkFactory: { sdk })
            let active = cancelBeforeAdmission ? Task { _ = try await service.contactRecords() } : nil
            if cancelBeforeAdmission {
                await fulfillment(of: [started], timeout: 2)
            }
            let proof = Task {
                try await service.submitPaymentProof(
                    counterparty: "peer", paymentRequestId: "request", proof: self.proofSubmission(), priority: .interactive
                )
            }
            if !cancelBeforeAdmission {
                await fulfillment(of: [started], timeout: 2)
            }
            let admission = service.profileAdmission
            let nextScope = try admission.capture()
            defer { admission.release(nextScope) }
            proof.cancel()
            let next = Task { try await admission.withScope(nextScope) { _ = try await service.contactRecords() } }
            try await Task.sleep(for: .milliseconds(50))
            let heldEvents = await recorder.events
            XCTAssertEqual(heldEvents, [cancelBeforeAdmission ? "active" : "proof"])
            gate.open()
            try await active?.value
            switch await proof.result {
            case .success:
                XCTFail("Canceled proof operation must not succeed")
            case let .failure(error):
                if cancelBeforeAdmission {
                    XCTAssertTrue(error is CancellationError, "Unadmitted proof returned \(error)")
                } else {
                    guard case PaymentMutationReached.reached = error else {
                        return XCTFail("Admitted proof must preserve its native outcome, got \(error)")
                    }
                }
            }
            try await next.value
            let events = await recorder.events
            XCTAssertEqual(events, [cancelBeforeAdmission ? "active" : "proof", "next"])
            _ = try await service.contactRecords()
            let freshEvents = await recorder.events
            XCTAssertEqual(freshEvents, events + ["next"])
        }
    }

    private func proofSubmission() throws -> PaymentProofSubmission {
        try PaymentProofSubmission(
            billingPeriod: nil, paymentAppId: "bitkit", paymentEndpointIdentifier: "endpoint", allowanceId: nil,
            conversionQuoteId: nil, proof: PrivateJsonObject(text: "{}")
        )
    }

    private func publicationReservation() -> PrivatePaymentEndpointReservationInput {
        .init(reservationId: "reservation", identifier: "bitcoin:onchain", payload: "{}", expiresAt: nil, attribution: [:])
    }

    @MainActor
    func testExplicitPublicationAndWithdrawalRemainAvailableDuringPayment() async throws {
        let sdk = PublicReadSdk(noPointer: .init())
        let recorder = Recorder()
        sdk.intake = { await recorder.record("published") }
        let service = PaykitSdkService(sdkFactory: { sdk })
        let payment = PaykitPaymentActivity.shared.begin()
        defer { PaykitPaymentActivity.shared.end(payment) }
        _ = try await service.syncPrivatePaymentListsWithReservations(
            [.init(counterparty: "peer", reservations: [publicationReservation()])], clearUnlistedLinkedPeers: false
        )
        _ = try await service.syncPrivatePaymentListsWithReservations(
            [.init(counterparty: "peer", reservations: [])], clearUnlistedLinkedPeers: false, isBackgroundWork: true
        )
        _ = try await service.syncPrivatePaymentListsWithReservations([], clearUnlistedLinkedPeers: true)
        let events = await recorder.events
        XCTAssertEqual(events, Array(repeating: "published", count: 3))
    }

    @MainActor
    func testPassiveRefreshRejectsPaymentContentionAndLeavesRecoveryAvailable() async throws {
        let operations: [(readsRevision: Bool, run: (PaykitSdkService, PaykitSdkOperationLock.Priority) async throws -> Void)] = [
            (true, { _ = try await $0.receivePrivateMessagesFromLinkedPeers(priority: $1) }),
            (true, { _ = try await $0.processPendingPrivateMessages(priority: $1) }),
            (false, { _ = try await $0.observeState(priority: $1) }),
            (false, { _ = try await $0.identityStatus(priority: $1) }),
            (false, { _ = try await $0.currentPublicKey(priority: $1) }),
            (false, { _ = try await $0.linkedPeers(priority: $1) }),
            (false, { _ = try await $0.privateMessageSchedulingSnapshot(priority: $1) }),
            (false, { _ = try await $0.pendingOutboundPrivateCounterparties(priority: $1) }),
            (true, { _ = try await $0.ensureLinkWithPeer("peer", priority: $1) }),
            (true, { service, priority in
                _ = try await service.syncPrivatePaymentListsWithReservations(
                    [.init(counterparty: "peer", reservations: [self.publicationReservation()])],
                    clearUnlistedLinkedPeers: false, isBackgroundWork: priority == .background
                )
            }),
        ]
        for operation in operations {
            for queued in operation.readsRevision ? [true, false] : [true] {
                let (gate, release) = AsyncStream<Void>.makeStream()
                defer { release.finish() }
                let started = expectation(description: "Refresh waiting before admission")
                let recorder = Recorder()
                let pause: () async -> Void = {
                    guard await recorder.events.isEmpty else { return }
                    await recorder.record("waiting")
                    started.fulfill()
                    for await _ in gate {}
                }
                let sdk = PublicReadSdk(noPointer: .init())
                if queued {
                    sdk.lockedRead = pause
                } else {
                    sdk.backupRevisionRead = pause
                }
                sdk.intake = { await recorder.record("refresh") }
                sdk.pendingRead = { await recorder.record("refresh") }
                sdk.identityRead = {
                    await recorder.record("refresh")
                    return IdentityStatus(publicKey: "identity", capability: .privateLinkCapable)
                }
                let service = PaykitSdkService(sdkFactory: { sdk })
                let initialBackupVersion = await service.backupStateVersion
                let holder = queued ? Task { try await service.contactRecords() } : nil
                if queued {
                    await fulfillment(of: [started], timeout: 2)
                }
                let refresh = Task { try await operation.run(service, .background) }
                defer { refresh.cancel() }
                if queued {
                    try await Task.sleep(for: .milliseconds(50))
                } else {
                    await fulfillment(of: [started], timeout: 2)
                }
                let payment = PaykitPaymentActivity.shared.begin()
                defer { PaykitPaymentActivity.shared.end(payment) }
                release.finish()
                _ = try await holder?.value
                do {
                    try await refresh.value
                    XCTFail("Passive refresh must yield to payment")
                } catch PaykitPaymentRequestError.operationInProgress {}
                let skippedEvents = await recorder.events
                XCTAssertEqual(skippedEvents, ["waiting"])
                let skippedBackupVersion = await service.backupStateVersion
                XCTAssertEqual(skippedBackupVersion, initialBackupVersion)
                // Recovery must not wait for the payment whose failure it is refreshing.
                try await operation.run(service, .ordered)
                PaykitPaymentActivity.shared.end(payment)
                try await operation.run(service, .background)
                let completedEvents = await recorder.events
                XCTAssertEqual(completedEvents, ["waiting"] + Array(repeating: "refresh", count: 2))
            }
        }
    }

    @MainActor
    func testPaymentReviewDefersOnlyPassiveRefreshAndReleasesAfterLastReview() async throws {
        let recorder = Recorder()
        let sdk = PublicReadSdk(noPointer: .init())
        sdk.intake = { await recorder.record("refresh") }
        sdk.identityRead = {
            await recorder.record("refresh")
            return IdentityStatus(publicKey: "identity", capability: .privateLinkCapable)
        }
        sdk.backupExport = { await recorder.record("backup") }
        sdk.outboundDelivery = { await recorder.record("delivery") }
        sdk.paymentMutation = { await recorder.record($0) }
        let service = PaykitSdkService(sdkFactory: { sdk })
        let first = PaykitPaymentActivity.shared.beginReview()
        let second = PaykitPaymentActivity.shared.beginReview()
        defer {
            PaykitPaymentActivity.shared.endReview(first)
            PaykitPaymentActivity.shared.endReview(second)
        }
        let operations: [(PaykitSdkService) async throws -> Void] = [
            { _ = try await $0.receivePrivateMessagesFromLinkedPeers(priority: .background) },
            { _ = try await $0.processPendingPrivateMessages(priority: .background) },
            { _ = try await $0.observeState(priority: .background) },
            { _ = try await $0.identityStatus(priority: .background) },
            { _ = try await $0.linkedPeers(priority: .background) },
            { _ = try await $0.privateMessageSchedulingSnapshot(priority: .background) },
            { _ = try await $0.ensureLinkWithPeer("peer", priority: .background) },
        ]
        for operation in operations {
            do {
                try await operation(service)
                XCTFail("Passive refresh must yield during review")
            } catch PaykitPaymentRequestError.operationInProgress {}
        }
        PaykitPaymentActivity.shared.endReview(first)
        PaykitPaymentActivity.shared.endReview(first)
        XCTAssertTrue(PaykitPaymentActivity.shared.shouldDeferRefresh)
        XCTAssertFalse(PaykitPaymentActivity.shared.isActive)
        do {
            _ = try await service.prepareAndResolvePrivatePaymentRequest(
                counterparty: "peer", paymentRequestId: "request", afterPrivatePaymentListVersion: nil
            )
            XCTFail("Expected the pending native preparation result")
        } catch PaymentMutationReached.reached {}
        _ = try await service.receivePrivateMessages(counterparty: "peer", priority: .background)
        _ = try await service.processPendingPrivateMessages(priority: .ordered)
        _ = try await service.exportBackupState()
        _ = try await service.processOutboundPrivateMessages(counterparty: "peer", priority: .background)
        let reviewingEvents = await recorder.events
        XCTAssertEqual(reviewingEvents, ["prepare", "refresh", "refresh", "backup", "delivery"])

        PaykitPaymentActivity.shared.endReview(second)
        _ = try await service.processPendingPrivateMessages(priority: .background)
        XCTAssertFalse(PaykitPaymentActivity.shared.shouldDeferRefresh)
        let resumedEvents = await recorder.events
        XCTAssertEqual(resumedEvents, ["prepare", "refresh", "refresh", "backup", "delivery", "refresh"])
    }

    @MainActor
    func testBackgroundOutboundDeliveryWaitsWhenPaymentStartsBeforeSending() async throws {
        for waitingInQueue in [true, false] {
            let (gate, release) = AsyncStream<Void>.makeStream()
            defer { release.finish() }
            let started = expectation(description: "SDK work before outbound delivery started")
            let recorder = Recorder()
            let pause: () async -> Void = {
                guard await recorder.events.isEmpty else { return }
                await recorder.record("waiting")
                started.fulfill()
                for await _ in gate {}
            }
            let sdk = PublicReadSdk(noPointer: .init())
            if waitingInQueue {
                sdk.lockedRead = pause
            } else {
                sdk.backupRevisionRead = pause
            }
            sdk.outboundDelivery = { await recorder.record("delivery") }
            let service = PaykitSdkService(sdkFactory: { sdk })
            let holder = waitingInQueue ? Task { try await service.contactRecords() } : nil
            if waitingInQueue {
                await fulfillment(of: [started], timeout: 2)
            }
            let delivery = Task { try await service.processOutboundPrivateMessages(counterparty: "peer", priority: .background) }
            defer { delivery.cancel() }
            if waitingInQueue {
                try await Task.sleep(for: .milliseconds(50))
            } else {
                await fulfillment(of: [started], timeout: 2)
            }
            let payment = PaykitPaymentActivity.shared.begin()
            defer { PaykitPaymentActivity.shared.end(payment) }
            release.finish()
            _ = try await holder?.value
            // The ordered read must still complete while outbound delivery waits for payment to finish.
            _ = try await service.identityStatus()
            let heldEvents = await recorder.events
            XCTAssertEqual(heldEvents, ["waiting"])
            PaykitPaymentActivity.shared.end(payment)
            _ = try await delivery.value
            let events = await recorder.events
            XCTAssertEqual(events, ["waiting", "delivery"])
        }
    }

    @MainActor
    func testBackgroundOutboundDeliveryRechecksPaymentAfterIdentityRead() async throws {
        for change in ["resume", "cancel", "reset", "wipe"] {
            let identity = "pubky\(String(repeating: "z", count: 52))"
            let (gate, release) = AsyncStream<Void>.makeStream()
            defer { release.finish() }
            let started = expectation(description: "Outbound delivery is checking identity")
            let recorder = Recorder()
            let sdk = PublicReadSdk(noPointer: .init())
            sdk.pendingOutboundCounterparties = ["peer"]
            sdk.identityRead = {
                let isFirstRead = await recorder.events.isEmpty
                await recorder.record("identity")
                if isFirstRead {
                    started.fulfill()
                    for await _ in gate {}
                }
                return IdentityStatus(publicKey: identity, capability: .privateLinkCapable)
            }
            sdk.outboundDelivery = { await recorder.record("delivery") }
            let service = PaykitSdkService(sdkFactory: { sdk })
            let initialVersion = await service.backupStateVersion
            let delivery = Task {
                let report = try await service.processOutboundPrivateMessages(
                    counterparty: "peer", priority: .background, expectedIdentity: identity
                )
                await recorder.record("completed")
                return report
            }
            defer { delivery.cancel() }
            await fulfillment(of: [started], timeout: 2)
            let payment = PaykitPaymentActivity.shared.begin()
            defer { PaykitPaymentActivity.shared.end(payment) }
            release.finish()

            // This ordered read is a queue barrier while delivery waits outside the SDK lock.
            let pending = try await service.pendingOutboundPrivateCounterparties()
            let heldEvents = await recorder.events
            let heldVersion = await service.backupStateVersion
            XCTAssertEqual(pending, ["peer"])
            XCTAssertEqual(heldEvents, ["identity"])
            XCTAssertEqual(heldVersion, initialVersion)

            switch change {
            case "cancel": delivery.cancel()
            case "reset": await service.clearState()
            case "wipe": try await service.withWalletWipe {}
            default: break
            }
            PaykitPaymentActivity.shared.end(payment)
            do {
                _ = try await delivery.value
                XCTAssertEqual(change, "resume")
            } catch is CancellationError {
                XCTAssertTrue(change == "cancel" || change == "wipe")
            } catch PubkyServiceError.identityChanged {
                XCTAssertTrue(change == "reset" || change == "wipe")
            }
            let remaining = try await service.pendingOutboundPrivateCounterparties()
            let events = await recorder.events
            XCTAssertEqual(remaining, change == "resume" ? [] : ["peer"])
            XCTAssertEqual(events, change == "resume" ? ["identity", "identity", "delivery", "completed"] : ["identity"])
        }
    }

    @MainActor
    func testDeferredOutboundDeliveryRejectsCancellationOrReplacedWallet() async throws {
        for change in ["cancel", "reset", "wipe"] {
            let recorder = Recorder()
            let service = PaykitSdkService(sdkFactory: {
                let sdk = PublicReadSdk(noPointer: .init())
                sdk.outboundDelivery = { await recorder.record("delivery") }
                return sdk
            })
            let payment = PaykitPaymentActivity.shared.begin()
            defer { PaykitPaymentActivity.shared.end(payment) }
            let delivery = Task { try await service.processOutboundPrivateMessages(counterparty: "peer", priority: .background) }
            defer { delivery.cancel() }
            try await Task.sleep(for: .milliseconds(50))
            switch change {
            case "cancel": delivery.cancel()
            case "reset": await service.clearState()
            default: try await service.withWalletWipe {}
            }
            PaykitPaymentActivity.shared.end(payment)
            do {
                _ = try await delivery.value
                XCTFail("Deferred outbound delivery must not survive \(change)")
            } catch is CancellationError {
                XCTAssertTrue(change == "cancel" || change == "wipe")
            } catch PubkyServiceError.identityChanged {
                XCTAssertNotEqual(change, "cancel")
            }
            let events = await recorder.events
            XCTAssertTrue(events.isEmpty)
        }
    }

    @MainActor
    func testForegroundOutboundDeliveryDoesNotWaitForPaymentToFinish() async throws {
        let payment = PaykitPaymentActivity.shared.begin()
        defer { PaykitPaymentActivity.shared.end(payment) }
        let recorder = Recorder()
        let sdk = PublicReadSdk(noPointer: .init())
        sdk.outboundDelivery = { await recorder.record("delivery") }
        let service = PaykitSdkService(sdkFactory: { sdk })
        for priority in [PaykitSdkOperationLock.Priority.ordered, .interactive] {
            _ = try await service.processOutboundPrivateMessages(counterparty: "peer", priority: priority)
        }
        let events = await recorder.events
        XCTAssertEqual(events, ["delivery", "delivery"])
    }

    @MainActor
    func testBackupExportWaitsForPaymentEvenWhenPaymentStartsWhileExportIsQueued() async throws {
        let (gate, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        let started = expectation(description: "Active SDK operation started")
        let sdk = PublicReadSdk(noPointer: .init())
        sdk.lockedRead = {
            started.fulfill()
            for await _ in gate {}
        }
        let recorder = Recorder()
        sdk.backupExport = { await recorder.record("export") }
        let service = PaykitSdkService(sdkFactory: { sdk })
        let holder = Task { try await service.contactRecords() }
        await fulfillment(of: [started], timeout: 2)
        let export = Task { try await service.exportBackupState() }
        try await Task.sleep(for: .milliseconds(50))
        let payment = PaykitPaymentActivity.shared.begin()
        defer { PaykitPaymentActivity.shared.end(payment) }
        release.finish()
        _ = try await holder.value
        // An ordered read completing proves the deferred export does not hold the SDK lock.
        _ = try await service.identityStatus()
        let heldEvents = await recorder.events
        XCTAssertTrue(heldEvents.isEmpty)
        let requiredBackup = try await service.exportBackupState(priority: .interactive)
        XCTAssertEqual(requiredBackup, "backup")
        let paymentEvents = await recorder.events
        XCTAssertEqual(paymentEvents, ["export"])
        PaykitPaymentActivity.shared.end(payment)
        let backup = try await export.value
        XCTAssertEqual(backup, "backup")
        let events = await recorder.events
        XCTAssertEqual(events, ["export", "export"])
    }

    @MainActor
    func testDeferredBackupRejectsCancellationOrReplacedWallet() async throws {
        for change in ["cancel", "reset", "wipe"] {
            let recorder = Recorder()
            let service = PaykitSdkService(sdkFactory: {
                let sdk = PublicReadSdk(noPointer: .init())
                sdk.backupExport = { await recorder.record("export") }
                return sdk
            })
            let payment = PaykitPaymentActivity.shared.begin()
            defer { PaykitPaymentActivity.shared.end(payment) }
            let export = Task { try await service.exportBackupState() }
            try await Task.sleep(for: .milliseconds(50))
            switch change {
            case "cancel": export.cancel()
            case "reset": await service.clearState()
            default: try await service.withWalletWipe {}
            }
            PaykitPaymentActivity.shared.end(payment)
            do {
                _ = try await export.value
                XCTFail("Deferred backup must not survive \(change)")
            } catch is CancellationError {
                XCTAssertTrue(change == "cancel" || change == "wipe")
            } catch PubkyServiceError.identityChanged {
                XCTAssertNotEqual(change, "cancel")
            }
            let events = await recorder.events
            XCTAssertTrue(events.isEmpty)
        }
    }

    private func assertQueuedOrder(
        priorities: [PaykitSdkOperationLock.Priority],
        expected: [Int],
        cancelIndex: Int? = nil
    ) async throws {
        let lock = PaykitSdkOperationLock()
        let recorder = Recorder()
        let (gate, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        let started = expectation(description: "Active publication started")
        let active = Task {
            try await lock.withLock(priority: .background) {
                await recorder.record("active")
                started.fulfill()
                for await _ in gate {}
            }
        }
        await fulfillment(of: [started], timeout: 2)

        var queued: [Task<Void, Error>] = []
        for (index, priority) in priorities.enumerated() {
            queued.append(Task {
                try await lock.withLock(priority: priority) { await recorder.record(String(index)) }
            })
            await waitForWaiters(lock, count: index + 1)
        }
        let heldEvents = await recorder.events
        XCTAssertEqual(heldEvents, ["active"], "Active publication must not be preempted")
        if let cancelIndex {
            queued[cancelIndex].cancel()
        }
        release.finish()
        try await active.value
        for (index, task) in queued.enumerated() {
            if index == cancelIndex {
                do {
                    try await task.value
                    XCTFail("Expected cancellation")
                } catch is CancellationError {}
            } else {
                try await task.value
            }
        }
        let events = await recorder.events
        XCTAssertEqual(events, ["active"] + expected.map(String.init))
        try await lock.withLock {}
    }

    private func waitForWaiters(_ lock: PaykitSdkOperationLock, count: Int) async {
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while lock.waiterCountForTesting < count, ContinuousClock.now < deadline {
            await Task.yield()
        }
        XCTAssertEqual(lock.waiterCountForTesting, count)
    }

    func testColdPublicCapabilityReadDoesNotActivatePendingProfileCredentials() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ProfileRemovalStore(url: directory.appendingPathComponent("pending.json"))
        let admission = ProfileOperationAdmission(store: store)
        let pendingID = UUID()
        let scope = try admission.reserve(kind: .removal, id: pendingID, expected: admission.snapshot())
        try admission.persist(scope)
        admission.release(scope)
        let sdk = PublicReadSdk(noPointer: .init())
        sdk.lockedRead = { XCTFail("Public preview must not read authenticated contacts") }
        let service = PaykitSdkService(profileAdmission: admission, sdkFactory: { sdk })
        let result = try await service.canReceivePaymentRequests(publicKey: "peer")
        XCTAssertFalse(result)
        XCTAssertEqual(try store.pending()?.id, pendingID)
        XCTAssertThrowsError(try admission.capture())
    }

    func testPublicCapabilityReadDoesNotWaitForSerializedSdkWork() async throws {
        let (gate, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        let started = expectation(description: "Serialized work started")
        let read = expectation(description: "Public capability read completes while serialized work is suspended")
        let sdk = PublicReadSdk(noPointer: .init())
        sdk.lockedRead = {
            started.fulfill()
            for await _ in gate {}
        }
        let service = PaykitSdkService(sdkFactory: { sdk })
        let holder = Task { try await service.contactRecords() }
        await fulfillment(of: [started], timeout: 2)

        let lookup = Task {
            let result = try await service.canReceivePaymentRequests(publicKey: "peer")
            XCTAssertFalse(result)
            let resolution = try await service.resolvePublicContactPayment(counterparty: "peer")
            XCTAssertEqual(resolution.status, .noEndpoint)
            read.fulfill()
        }
        await fulfillment(of: [read], timeout: 0.5)
        release.finish()
        _ = try await holder.value
        try await lookup.value
    }

    func testPublicPaymentResolutionDiscardsReplacedRuntimeAndAllowsFreshRead() async throws {
        for wipe in [false, true] {
            let (gate, release) = AsyncStream<Void>.makeStream()
            defer { release.finish() }
            let started = expectation(description: "Public payment resolution started")
            let sdk = PublicReadSdk(noPointer: .init())
            sdk.publicRead = {
                started.fulfill()
                for await _ in gate {}
            }
            let service = PaykitSdkService(sdkFactory: { sdk })
            let lookup = Task { try await service.resolvePublicContactPayment(counterparty: "peer") }
            await fulfillment(of: [started], timeout: 2)
            if wipe {
                try await service.withWalletWipe {}
            } else {
                await service.clearState()
            }
            release.finish()
            do {
                _ = try await lookup.value
                XCTFail("Expected replaced runtime result to be rejected")
            } catch PubkyServiceError.identityChanged {}
            sdk.publicRead = {}
            let fresh = try await service.resolvePublicContactPayment(counterparty: "peer")
            XCTAssertEqual(fresh.status, .noEndpoint)
        }
    }

    func testPublicReadDiscardsCancelledResult() async throws {
        let lock = PaykitSdkOperationLock()
        let lookup = Task {
            try await lock.withoutLock {
                withUnsafeCurrentTask { $0?.cancel() }
                return true
            }
        }
        do {
            _ = try await lookup.value
            XCTFail("Expected cancelled result to be rejected")
        } catch is CancellationError {}
        try await lock.withLock {}
    }

    func testAlreadyCancelledPublicReadDoesNotStart() async throws {
        let lock = PaykitSdkOperationLock()
        let lookup = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await lock.withoutLock { XCTFail("Cancelled public read must not start") }
        }
        do {
            try await lookup.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {}
    }

    func testWipeRejectsPreviouslyAdmittedOuterOwnerBeforeQueueInsertion() async throws {
        for cancellable in [false, true] {
            let (outerFinished, finishOuter) = AsyncStream<Void>.makeStream()
            let admitted = expectation(description: "Ordinary operation admitted before SDK enqueue")
            let finished = expectation(description: "Old outer owner rejected without waiting behind wipe")
            let wipeEntered = expectation(description: "Wipe waits on original outer owner")
            let (gate, release) = AsyncStream<Void>.makeStream()
            let sdk = PaykitSdkOperationLock(beforeAcquireForTesting: {
                admitted.fulfill()
                for await _ in gate {}
            })
            let ordinary = Task {
                defer {
                    finishOuter.finish()
                    finished.fulfill()
                }
                do {
                    if cancellable {
                        try await sdk.withCancellableLock { XCTFail("Stale SDK operation executed") }
                    } else {
                        try await sdk.withLock { XCTFail("Stale SDK operation executed") }
                    }
                    XCTFail("Expected wipe rejection")
                } catch let PaykitError.Storage(code, _) {
                    XCTAssertEqual(code, "wallet_wipe_in_progress")
                }
            }
            await fulfillment(of: [admitted], timeout: 2)
            let wipe = Task {
                try await sdk.withWalletWipe {
                    wipeEntered.fulfill()
                    // Allow cleanup after a failed assertion without leaving either task suspended.
                    for await _ in outerFinished {}
                }
            }
            await fulfillment(of: [wipeEntered], timeout: 2)
            release.finish()
            await fulfillment(of: [finished], timeout: 1)
            wipe.cancel()
            do { try await wipe.value } catch is CancellationError {}
            try await ordinary.value
        }
    }

    func testWipeDrainsActiveWorkRejectsQueuedWorkAndAllowsCleanupAndFreshWork() async throws {
        let lock = PaykitSdkOperationLock()
        let recorder = Recorder()
        let (activeGate, releaseActive) = AsyncStream<Void>.makeStream()
        let (activeStarted, startActive) = AsyncStream<Void>.makeStream()
        let (wipeGate, releaseWipe) = AsyncStream<Void>.makeStream()
        let (wipeStarted, startWipe) = AsyncStream<Void>.makeStream()
        let active = Task {
            try await lock.withLock {
                await recorder.record("active")
                startActive.yield()
                for await _ in activeGate {
                    break
                }
            }
        }
        for await _ in activeStarted {
            break
        }
        var queued: [Task<Void, Error>] = []
        for priority in [PaykitSdkOperationLock.Priority.background, .interactive] {
            queued.append(Task {
                try await lock.withLock(priority: priority) { await recorder.record("stale") }
            })
            await waitForWaiters(lock, count: queued.count)
        }
        let wipe = Task {
            try await lock.withWalletWipe {
                try await lock.withLock { await recorder.record("cleanup") }
                startWipe.yield()
                for await _ in wipeGate {
                    break
                }
            }
        }
        try await Task.sleep(for: .milliseconds(50))
        do {
            try await lock.withLock { await recorder.record("poll") }
            XCTFail("Expected work during wipe to be rejected")
        } catch let PaykitError.Storage(code, _) {
            XCTAssertEqual(code, "wallet_wipe_in_progress")
        }
        releaseActive.yield()
        for await _ in wipeStarted {
            break
        }
        for task in queued {
            do {
                try await task.value
                XCTFail("Expected queued work from the old wallet to be rejected")
            } catch let PaykitError.Storage(code, _) {
                XCTAssertEqual(code, "wallet_wipe_in_progress")
            }
        }
        releaseWipe.yield()
        try await active.value
        try await wipe.value
        try await lock.withLock { await recorder.record("fresh") }
        let events = await recorder.events
        XCTAssertEqual(events, ["active", "cleanup", "fresh"])
    }

    func testUnlockedWorkSkipsTheLockButNotWipeAdmission() async throws {
        let lock = PaykitSdkOperationLock()
        let (activeGate, releaseActive) = AsyncStream<Void>.makeStream()
        let (activeStarted, startActive) = AsyncStream<Void>.makeStream()
        let active = Task {
            try await lock.withLock {
                startActive.yield()
                for await _ in activeGate {
                    break
                }
            }
        }
        for await _ in activeStarted {
            break
        }
        let unlocked = try await lock.withoutLock { "unlocked" }
        XCTAssertEqual(unlocked, "unlocked", "Unlocked work must not wait for the lock")

        let (overtakenGate, releaseOvertaken) = AsyncStream<Void>.makeStream()
        let (overtakenStarted, startOvertaken) = AsyncStream<Void>.makeStream()
        let overtaken = Task {
            try await lock.withoutLock {
                startOvertaken.yield()
                for await _ in overtakenGate {
                    break
                }
                return "stale"
            }
        }
        for await _ in overtakenStarted {
            break
        }
        let (wipeGate, releaseWipe) = AsyncStream<Void>.makeStream()
        let wipe = Task {
            try await lock.withWalletWipe {
                let owner = try await lock.withoutLock { "owner" }
                XCTAssertEqual(owner, "owner", "The wipe's own unlocked work must still run")
                for await _ in wipeGate {
                    break
                }
            }
        }
        try await waitUntilWiping(lock)

        do {
            try await lock.withoutLock { XCTFail("Unlocked work ran during a wipe") }
            XCTFail("Expected unlocked work during a wipe to be rejected")
        } catch let PaykitError.Storage(code, _) {
            XCTAssertEqual(code, "wallet_wipe_in_progress")
        }
        releaseOvertaken.yield()
        do {
            _ = try await overtaken.value
            XCTFail("Expected unlocked work that a wipe overtook to fail instead of returning its result")
        } catch let PaykitError.Storage(code, _) {
            XCTAssertEqual(code, "wallet_wipe_in_progress")
        }

        releaseActive.yield()
        releaseWipe.yield()
        try await active.value
        try await wipe.value
        let fresh = try await lock.withoutLock { "fresh" }
        XCTAssertEqual(fresh, "fresh")
    }

    func testCancelledWipeDrainsActiveWorkWithoutRunningCleanup() async throws {
        let lock = PaykitSdkOperationLock()
        let (activeGate, releaseActive) = AsyncStream<Void>.makeStream()
        let (activeStarted, startActive) = AsyncStream<Void>.makeStream()
        let active = Task {
            try await lock.withLock {
                startActive.yield()
                for await _ in activeGate {
                    break
                }
            }
        }
        for await _ in activeStarted {
            break
        }
        let wipe = Task {
            try await lock.withWalletWipe { XCTFail("Cancelled wipe ran cleanup") }
        }
        try await Task.sleep(for: .milliseconds(50))
        wipe.cancel()
        releaseActive.yield()
        try await active.value
        do {
            try await wipe.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {}
        try await lock.withLock {}
    }

    func testFailedWipeReleasesAdmission() async throws {
        let lock = PaykitSdkOperationLock()
        do {
            try await lock.withWalletWipe { throw KeychainError.failedToDelete }
            XCTFail("Expected cleanup failure")
        } catch KeychainError.failedToDelete {}
        try await lock.withLock {}
    }

    private func waitUntilWiping(_ lock: PaykitSdkOperationLock) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while (try? lock.walletGeneration()) != nil {
            guard ContinuousClock.now < deadline else {
                return XCTFail("The wipe never started")
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    func testWorkAWipeAbandonedIsRejectedOnceThatWipeHasEnded() async throws {
        let lock = PaykitSdkOperationLock()
        let resume = AsyncGate()
        var abandoned: Task<[String], Never>?
        try await lock.withWalletWipe {
            abandoned = Task { await Self.attemptEveryBoundary(on: lock, after: resume) }
        }

        resume.open()
        let rejections = await abandoned?.value
        XCTAssertEqual(rejections, ["withLock", "withoutLock", "withCancellableLock", "checkWipeOwnership"])
        try await lock.withLock {}
    }

    func testWorkAWipeAbandonedIsRejectedWhileAnotherWipeRuns() async throws {
        let lock = PaykitSdkOperationLock()
        let resume = AsyncGate()
        var abandoned: Task<[String], Never>?
        try await lock.withWalletWipe {
            abandoned = Task { await Self.attemptEveryBoundary(on: lock, after: resume) }
        }

        var rejections: [String]?
        try await lock.withWalletWipe {
            try lock.checkWipeOwnership()
            resume.open()
            rejections = await abandoned?.value
        }

        XCTAssertEqual(rejections, ["withLock", "withoutLock", "withCancellableLock", "checkWipeOwnership"])
    }

    func testAWipeThatCannotTakeTheLockInTimeRunsNothingAndLeavesTheLockUsable() async throws {
        let lock = PaykitSdkOperationLock()
        let holder = AsyncGate()
        let held = Task { try await lock.withLock { await holder.wait() } }
        try await Task.sleep(for: .milliseconds(20))

        var didRun = false
        do {
            try await lock.withWalletWipe(acquireTimeout: .milliseconds(50)) { didRun = true }
            XCTFail("Expected the wipe to give up waiting")
        } catch is WipeWaitTimeoutError {}

        XCTAssertFalse(didRun)
        holder.open()
        try await held.value
        try await lock.withWalletWipe(acquireTimeout: .seconds(5)) { didRun = true }
        XCTAssertTrue(didRun)
        try await lock.withLock {}
    }

    func testWorkOutsideAnyWipeOwnsNoWipe() async throws {
        let lock = PaykitSdkOperationLock()

        XCTAssertNoThrow(try lock.checkWipeOwnership())
        try await lock.withWalletWipe {
            try lock.checkWipeOwnership()
            try await lock.withLock {}
        }
    }

    /// Runs as work a wipe started and then stopped waiting for, which keeps that wipe as its owner. Returns the
    /// boundaries that rejected it with the wipe error.
    private static func attemptEveryBoundary(on lock: PaykitSdkOperationLock, after resume: AsyncGate) async -> [String] {
        await resume.wait()
        var rejections: [String] = []
        let boundaries: [(String, () async throws -> Void)] = [
            ("withLock", { try await lock.withLock {} }),
            ("withoutLock", { try await lock.withoutLock {} }),
            ("withCancellableLock", { try await lock.withCancellableLock {} }),
            ("checkWipeOwnership", { try lock.checkWipeOwnership() }),
        ]
        for (name, boundary) in boundaries {
            do {
                try await boundary()
            } catch let PaykitError.Storage(code, _) where code == "wallet_wipe_in_progress" {
                rejections.append(name)
            } catch {}
        }
        return rejections
    }
}

private enum PaymentMutationReached: Error {
    case reached
}

private final class PublicReadSdk: PaykitSdk, @unchecked Sendable {
    var lockedRead: () async -> Void = {}
    var publicRead: () async -> Void = {}
    var intake: () async -> Void = {}
    var inboxReceive: (() async throws -> [PrivateStreamCounterpartyIntakeReport])?
    var inboxObservation: (() async throws -> PaykitStateObservation)?
    var backupRevision = "revision"
    var publication: (PaykitAppCapabilities) async -> Void = { _ in }
    var paymentMutation: (String) async -> Void = { _ in }
    var backupExport: () async -> Void = {}
    var outboundDelivery: () async -> Void = {}
    var backupRevisionRead: () async -> Void = {}
    var identityRead: () async -> IdentityStatus? = {
        IdentityStatus(publicKey: nil, capability: .privateLinkCapable)
    }

    var pendingOutboundCounterparties: [String] = []
    var pendingRead: () async -> Void = {}

    override func processOutboundPrivateMessages(counterparty: String) async throws -> OutboundPrivateSendReport {
        await outboundDelivery()
        pendingOutboundCounterparties.removeAll { $0 == counterparty }
        return OutboundPrivateSendReport(attempted: [], sent: [], failed: [], reservationCleanupFailures: [], recoveryMarkerFailures: [])
    }

    override func pendingOutboundPrivateCounterparties() async throws -> [String] {
        await pendingRead()
        return pendingOutboundCounterparties
    }

    override func linkedPeers() async throws -> [LinkedPeerRecord] {
        await intake()
        return []
    }

    override func privateMessageSchedulingSnapshot() async throws -> Paykit.PrivateMessageSchedulingSnapshot {
        await intake()
        return .init(linkedPeers: [], pendingOutboundCounterparties: [])
    }

    override func syncPrivatePaymentListsWithReservationsAndProcessOutbound(
        updates _: [PrivatePaymentListReservationUpdateInput], clearUnlistedLinkedPeers _: Bool
    ) async throws -> PrivatePaymentListDeliveryReport {
        await intake()
        return .init(queued: [], cleared: [], acknowledged: [], failedToQueue: [], failedToDeliver: [])
    }

    override func submitPaymentProof(
        counterparty _: String, paymentRequestId _: String, proof _: PaymentProofSubmission
    ) async throws -> PaymentRequestRecord {
        await paymentMutation("proof")
        throw PaymentMutationReached.reached
    }

    override func claimPaymentRequestForExecution(counterparty _: String, paymentRequestId _: String) async throws -> PaymentRequestRecord {
        await paymentMutation("claim")
        throw PaymentMutationReached.reached
    }

    override func prepareAndResolvePrivatePaymentRequest(
        counterparty _: String, paymentRequestId _: String, afterPrivatePaymentListVersion _: UInt64?, maxAdvanceSteps _: UInt32
    ) async throws -> PreparedPrivateContactPayment {
        await paymentMutation("prepare")
        throw PaymentMutationReached.reached
    }

    override func claimAndAcceptPaymentRequest(counterparty _: String, paymentRequestId _: String,
                                               expectedProposalStreamItemId _: UInt64) async throws -> PaymentRequestRecord
    {
        await paymentMutation("claimAndAccept")
        throw PaymentMutationReached.reached
    }

    override func exportBackupString() async throws -> String {
        await backupExport()
        return "backup"
    }

    override func identityStatus() async throws -> IdentityStatus? {
        await identityRead()
    }

    override func stateRevision() throws -> String? {
        "state"
    }

    override func backupStateRevision() async throws -> String {
        await backupRevisionRead()
        return backupRevision
    }

    override func observedBackupStateRevision() throws -> ObservedBackupStateRevision? {
        nil
    }

    override func processPendingPrivateMessages() async throws -> [OutboundPrivateCounterpartySendReport] {
        await intake()
        return []
    }

    override func observeState() async throws -> PaykitStateObservation {
        if let inboxObservation {
            return try await inboxObservation()
        }
        await intake()
        return PaykitStateObservation(
            publicKey: "identity", keyGeneration: 0, observedAt: "2026-10-19T00:00:00Z",
            contacts: [], linkedPeers: [], paymentRequests: [], receipts: []
        )
    }

    override func receivePrivateMessagesFromLinkedPeers() async throws -> [PrivateStreamCounterpartyIntakeReport] {
        if let inboxReceive {
            return try await inboxReceive()
        }
        await intake()
        return []
    }

    override func receivePrivateMessages(counterparty _: String) async throws -> PrivateStreamIntakeReport {
        await intake()
        return PrivateStreamIntakeReport(receiveBatchId: nil, streamItemIds: [], eventConflicts: [])
    }

    override func ensureLinkWithPeer(counterparty: String, maxAdvanceSteps: UInt32) async throws -> LinkedPeerHandshakeReport {
        XCTAssertEqual(maxAdvanceSteps, 1)
        await intake()
        return LinkedPeerHandshakeReport(counterparty: counterparty, state: .linking, generation: 1, handshakeRole: nil)
    }

    override func publishPaykitApp(displayName _: String, capabilities: PaykitAppCapabilities) async throws -> PaykitAppRegistry {
        await publication(capabilities)
        return PaykitAppRegistry(keyGeneration: 1, noisePublicKey: nil, apps: [], defaultAppId: nil, defaultAppsByEndpoint: [:])
    }

    override func resolvePublicContactPayment(counterparty _: String,
                                              amount _: PaymentAmountContext?) async throws -> PublicContactPaymentResolution
    {
        await publicRead()
        return PublicContactPaymentResolution(status: .noEndpoint, payableEndpoints: [], failures: [])
    }

    override func paykitAppRegistry(publicKey _: String) async throws -> PaykitAppRegistry? {
        return nil
    }

    override func contactRecords() async throws -> [ContactRecord] {
        await lockedRead()
        return []
    }
}
