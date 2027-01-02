@testable import Bitkit
import BitkitCore
import Combine
import os
import XCTest

@MainActor
final class UsdtWalletManagerTests: XCTestCase {
    func testCachedDisplayBalanceSurvivesRestartWithoutBecomingSpendableAndClearsOnWipe() async throws {
        let suite = "UsdtDisplay-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let mnemonic = "test test test test test test test test test test test junk"
        let address = try usdtAddress(mnemonic: mnemonic, passphrase: nil)
        let cache = UsdtDisplayBalanceCache(storageDirectory: directory, rpcUrl: nil, bundlerUrl: nil, defaults: defaults)
        cache.save(1_234_567, address: address)
        let manager = try UsdtWalletManager(storageDirectory: directory, rpcUrl: nil, bundlerUrl: nil,
                                            defaults: XCTUnwrap(UserDefaults(suiteName: suite)), loadCredentials: { (mnemonic, nil) })
        await manager.loadCachedBalance()
        XCTAssertEqual(manager.cachedBalance, 1_234_567)
        XCTAssertNil(manager.balance)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
        await manager.refresh()
        XCTAssertEqual(manager.cachedBalance, 1_234_567)
        try await manager.wipe()
        XCTAssertNil(manager.cachedBalance)
        XCTAssertNil(cache.balance(for: address))
    }

    func testDisplayCacheRejectsAnotherWalletNetworkOrInvalidRecordAndPersistsZero() throws {
        let suite = "UsdtDisplay-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let cache = UsdtDisplayBalanceCache(storageDirectory: directory, rpcUrl: "rpc", bundlerUrl: "bundler", defaults: defaults)
        cache.save(.max, address: "wallet-a")
        XCTAssertEqual(cache.balance(for: "wallet-a"), .max)
        XCTAssertNil(cache.balance(for: "wallet-b"))
        for (path, rpc, bundler) in [(directory.appendingPathComponent("other"), "rpc", "bundler"),
                                     (directory, "other-rpc", "bundler"), (directory, "rpc", "other-bundler")]
        {
            XCTAssertNil(UsdtDisplayBalanceCache(storageDirectory: path, rpcUrl: rpc, bundlerUrl: bundler,
                                                 defaults: defaults).balance(for: "wallet-a"))
        }
        cache.save(0, address: "wallet-a")
        XCTAssertEqual(cache.balance(for: "wallet-a"), 0)
        defaults.set(Data("invalid".utf8), forKey: "usdt_display_balance")
        XCTAssertNil(cache.balance(for: "wallet-a"))
    }

    func testBridgeRejectionsDescribeLimitsAndLiquidity() {
        let cases: [(UsdtError, String)] = [
            (.BridgeAmountBelowMinimum(minUsdCents: "200"), t("usdt__deposit_minimum", variables: ["amount": "200".usdCents])),
            (.BridgeAmountBelowMinimum(minUsdCents: nil), t("usdt__error_bridge_minimum")),
            (.BridgeAmountAboveMaximum(maxUsdCents: "10000"), t("usdt__deposit_maximum", variables: ["amount": "10000".usdCents])),
            (.BridgeAmountAboveMaximum(maxUsdCents: nil), t("usdt__error_bridge_maximum")),
            (.BridgeLiquidityUnavailable, t("usdt__error_bridge_liquidity")),
            (.InvalidAmount, t("usdt__error_amount")),
        ]
        for (error, expected) in cases {
            XCTAssertEqual(UsdtWalletManager.message(for: error), expected)
        }
    }

    func testQuoteRateLimitPausesPaymentRetriesAndRefreshUntilCooldownExpires() async throws {
        try XCTSkipUnless(Env.isUsdtEnabled)
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        var attempts = 0
        let manager = UsdtWalletManager(now: { now }, loadCredentials: {
            attempts += 1
            throw UsdtError.RateLimited
        })
        let quote = UsdtQuote(bridgeProvider: nil, id: "quote", recipient: "recipient", destination: .arbitrum,
                              amount: 1_000_000, receivedAmount: 1_000_000, maximumFee: 20, expiresAt: UInt64.max)
        do {
            _ = try await manager.quoteMaximum(recipient: "recipient", destination: .arbitrum)
            XCTFail("Expected rate limit")
        } catch UsdtError.RateLimited {}
        now.addTimeInterval(59)
        do {
            _ = try await manager.quote(recipient: "recipient", amount: "1", destination: .arbitrum)
            XCTFail("Expected cooldown")
        } catch UsdtError.RateLimited {}
        do {
            try await manager.send(quote, beforeSubmission: { XCTFail("Submission must not start during cooldown") })
            XCTFail("Expected cooldown")
        } catch UsdtError.RateLimited {}
        do {
            try await manager.retryTransfer("recorded-transfer")
            XCTFail("Recovery must respect the provider cooldown")
        } catch UsdtError.RateLimited {}
        await manager.refresh(includeHistory: true)
        XCTAssertEqual(attempts, 1)
        now.addTimeInterval(1)
        do {
            _ = try await manager.quoteMaximum(recipient: "recipient", destination: .arbitrum)
            XCTFail("Expected provider rate limit after cooldown expired")
        } catch UsdtError.RateLimited {}
        XCTAssertEqual(attempts, 2)
    }

    func testAPaykitPaymentThatEndsWhileItIsQueuedIsNotSent() async throws {
        try XCTSkipUnless(Env.isUsdtEnabled)
        let wallet = RecoveryUsdtWallet(noPointer: .init())
        let manager = UsdtWalletManager(rpcUrl: "http://127.0.0.1:1", bundlerUrl: "http://127.0.0.1:1", core: wallet, loadCredentials: {
            ("test test test test test test test test test test test junk", nil)
        })
        let quote = UsdtQuote(bridgeProvider: nil, id: "quote", recipient: "recipient", destination: .arbitrum,
                              amount: 1_000_000, receivedAmount: 1_000_000, maximumFee: 20, expiresAt: UInt64.max)

        for end in PaykitPaymentEnd.allCases {
            do {
                try await end.afterOneCheck { try await PaykitUsdtLiveRail(manager: { manager }).send(quote) }
                XCTFail("\(end): it was sent")
            } catch {
                XCTAssertEqual(error as? PaykitRailError, .notSent("cancelled"), "\(end)")
            }
        }
    }

    func testAPaykitPaymentIsNotSubmittedOnceItsRequestOrQuoteEndedWhileCorePreparedIt() async throws {
        try XCTSkipUnless(Env.isUsdtEnabled)
        let now: UInt64 = 1_800_000_000
        // Whichever ends first counts.
        let cases: [(requestEndMs: UInt64?, quoteEnd: UInt64, deadline: String)] = [
            (now * 1000 + 2500, now + 60, "2027-01-15T08:00:02.500Z"), ((now + 90) * 1000, now + 60, "2027-01-15T08:01:00.000Z"),
            (nil, now + 60, "2027-01-15T08:01:00.000Z"),
        ]
        for (requestEndMs, quoteEnd, deadline) in cases {
            let wallet = PreparingUsdtWallet(noPointer: .init())
            let manager = UsdtWalletManager(rpcUrl: "http://127.0.0.1:1", bundlerUrl: "http://127.0.0.1:1", core: wallet, loadCredentials: {
                ("test test test test test test test test test test test junk", nil)
            })
            let quote = UsdtQuote(bridgeProvider: nil, id: "quote", recipient: "recipient", destination: .arbitrum,
                                  amount: 1_000_000, receivedAmount: 1_000_000, maximumFee: 20, expiresAt: quoteEnd)

            do {
                try await PaykitRailCancellation.$request.withValue(PaykitReviewedRequest(expiresAtMs: requestEndMs, now: { now * 1000 })) {
                    try await PaykitUsdtLiveRail(manager: { manager }).send(quote)
                }
                XCTFail("\(deadline): it was sent")
            } catch let PaykitRailError.notSent(reason) {
                XCTAssertNotEqual(reason, "cancelled")
            }
            XCTAssertEqual(wallet.deadlines, [deadline])
        }
    }

    func testRetryRecoversTheRecordedTransferAfterBackupFailureWithoutCreatingAPayment() async throws {
        try XCTSkipUnless(Env.isUsdtEnabled)
        let wallet = RecoveryUsdtWallet(noPointer: .init())
        wallet.transfers = [transfer("original", incoming: false, status: .pending)]
        let manager = UsdtWalletManager(rpcUrl: "http://127.0.0.1:1", bundlerUrl: "http://127.0.0.1:1", core: wallet,
                                        loadCredentials: {
                                            XCTFail("Retry must not load signing credentials for a new payment")
                                            throw UsdtError.InvalidCredentials
                                        })
        manager.shownSends = [UUID()]
        do {
            try await manager.retryTransfer("original")
            XCTFail("A failed recovery backup must propagate to the caller")
        } catch UsdtError.BackupUnavailable {}
        XCTAssertEqual(manager.recoveryGeneration, 0)
        XCTAssertEqual(wallet.transfers.map(\.id), ["original"])

        // Closing the presentation does not cancel the saved operation.
        manager.shownSends = []
        wallet.backupUnavailable = false
        try await manager.retryTransfer("original")
        XCTAssertEqual(manager.transfers.map(\.id), ["original"])
        XCTAssertEqual(manager.recoveryGeneration, 0, "A refresh without a backup callback is not an acknowledgement")
        XCTAssertEqual(wallet.refreshCalls, 2)

        do {
            try await manager.retryTransfer("unknown")
            XCTFail("Retry must not create an operation for an unknown ID")
        } catch UsdtError.InvalidBackup {}
        wallet.transfers = [transfer("original", incoming: false)]
        try await manager.retryTransfer("original")
        XCTAssertEqual(wallet.refreshCalls, 2, "A settled operation must not be recovered again")
        XCTAssertEqual(manager.recoveryGeneration, 0, "A refresh without a backup callback is not an acknowledgement")
    }

    func testRecoveryGenerationRequiresAnAcknowledgedBackupCallback() async throws {
        var acknowledgements = 0
        let failed = UsdtVssBackup(persistSnapshot: { _ in throw UsdtError.NetworkUnavailable }) {
            acknowledgements += 1
        }
        do {
            try await failed.persist(snapshot: "original")
            XCTFail("Unacknowledged recovery must remain retryable")
        } catch UsdtError.BackupUnavailable {}
        XCTAssertEqual(acknowledgements, 0)

        let succeeded = UsdtVssBackup(persistSnapshot: { snapshot in
            XCTAssertEqual(snapshot, "original")
        }) {
            acknowledgements += 1
        }
        try await succeeded.persist(snapshot: "original")
        XCTAssertEqual(acknowledgements, 1)
    }

    func testOfflineBackupDoesNotCreateAnUnusedWalletAndPreservesRestoredHistory() async throws {
        let suite = "UsdtDisplay-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let manager = UsdtWalletManager(storageDirectory: directory, rpcUrl: nil, bundlerUrl: nil, defaults: defaults, loadCredentials: {
            ("test test test test test test test test test test test junk", nil)
        })
        XCTAssertFalse(manager.shouldRefresh(enabled: false))
        let empty = try await manager.backupSnapshot()
        XCTAssertNil(empty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let address = try usdtAddress(mnemonic: "test test test test test test test test test test test junk", passphrase: nil)
        let snapshot = "{\"identity\":\"42161:\(address)\",\"transfers\":[]}"
        try await manager.restoreBackup(snapshot)
        let restored = try await manager.backupSnapshot()
        XCTAssertNotNil(restored)
        XCTAssertTrue(try manager.hasStoredWallet)
        let receiveAddress = try await manager.receiveAddress()
        XCTAssertEqual(receiveAddress, address)
        do {
            _ = try await manager.quote(recipient: "0x1111111111111111111111111111111111111111", amount: "1", destination: .arbitrum)
            XCTFail("Local backup access must not enable network operations")
        } catch UsdtError.NotConfigured {}
    }

    func testEndpointPreparationPropagatesFailureAndCancellation() async throws {
        try XCTSkipUnless(Env.isUsdtEnabled)
        let unavailable = UsdtWalletManager(loadCredentials: { throw UsdtError.InvalidCredentials })
        do {
            _ = try await unavailable.receiveAddress()
            XCTFail("Credentials are required to establish ownership")
        } catch UsdtError.InvalidCredentials {}
        let cancelled = UsdtWalletManager(loadCredentials: { throw CancellationError() })
        do {
            _ = try await cancelled.receiveAddress()
            XCTFail("A cancelled address request must stop")
        } catch is CancellationError {}
    }

    func testHistoryRequestDuringRefreshSurvivesTheBalanceThrottle() async throws {
        try XCTSkipUnless(Env.isUsdtEnabled)
        let entered = expectation(description: "refresh started")
        let gate = AsyncStream<Void>.makeStream()
        defer { gate.continuation.finish() }
        var attempts = 0
        let manager = UsdtWalletManager(loadCredentials: {
            attempts += 1
            if attempts == 1 {
                entered.fulfill()
                for await _ in gate.stream {
                    break
                }
            }
            throw UsdtError.InvalidCredentials
        })
        let refresh = Task { await manager.refresh() }
        await fulfillment(of: [entered], timeout: 2)
        await manager.refresh(includeHistory: true)
        gate.continuation.yield(())
        await refresh.value
        await manager.refresh()
        XCTAssertEqual(attempts, 2)
    }

    func testUsdCentsUseTheFiatDecimalAndGroupingSeparators() {
        XCTAssertEqual("1000000".formattedUsdCents(locale: Locale(identifier: "en_US")), "$10,000.00")
        XCTAssertEqual("1000000".formattedUsdCents(locale: Locale(identifier: "de_DE")), "$10,000.00")
        XCTAssertEqual("5".formattedUsdCents(locale: Locale(identifier: "de_DE")), "$0.05")
        XCTAssertEqual("invalid".formattedUsdCents(locale: Locale(identifier: "en_US")), "—")
    }

    func testChangingUsdtPreferencePublishesForOpenPaymentAndAuthorizationViews() {
        let settings = SettingsViewModel.shared
        let original = settings.usdtPreference
        defer { settings.usdtPreference = original }
        settings.usdtPreference = .disabled
        var changes = 0
        let observation = settings.objectWillChange.sink { changes += 1 }
        defer { observation.cancel() }
        settings.usdtPreference = .enabled
        XCTAssertGreaterThan(changes, 0)
        XCTAssertTrue(settings.isUsdtEnabled)
    }

    func testRestoredFundsAndPendingTransfersKeepUsdtEnabledAcrossFeatures() {
        let settings = SettingsViewModel.shared
        let original = settings.usdtPreference
        defer { settings.usdtPreference = original }
        for preference: UsdtPreference in [.undecided, .disabled] {
            settings.usdtPreference = preference
            settings.protectUsdtFunds(UsdtPreference.hasFundsOrPendingTransfers(balance: 0, transfers: []))
            XCTAssertEqual(settings.usdtPreference, preference)
            for (balance, transfers): (UInt64, [UsdtTransfer]) in [
                (1, []), (0, [transfer("pending", status: .pending)]), (0, [transfer("bridge", status: .bridging)]),
            ] {
                settings.usdtPreference = preference
                settings.protectUsdtFunds(UsdtPreference.hasFundsOrPendingTransfers(balance: balance, transfers: transfers))
                XCTAssertTrue(settings.isUsdtEnabled)
                XCTAssertTrue(UsdtPreference.isEnabled())
                settings.protectUsdtFunds(false)
                XCTAssertTrue(settings.isUsdtEnabled, "Draining funds must not silently turn off an enabled wallet")
            }
        }
    }

    func testUnknownBalancePreservesDisabledPreferenceWhileKeepingHistoryVisible() {
        let settings = SettingsViewModel.shared
        let original = settings.usdtPreference
        defer { settings.usdtPreference = original }
        settings.usdtPreference = .disabled
        let history = [transfer("completed")]
        XCTAssertTrue(UsdtPreference.protectsFunds(balance: nil, transfers: history))
        for balance: UInt64? in [nil, 0] {
            settings.protectUsdtFunds(UsdtPreference.hasFundsOrPendingTransfers(balance: balance, transfers: history))
            XCTAssertEqual(settings.usdtPreference, .disabled)
        }
    }

    func testKnownInboundPaymentsProtectTheWalletUntilEachSettles() {
        let manager = UsdtWalletManager(loadCredentials: { throw CancellationError() })
        let settings = SettingsViewModel.shared
        let original = settings.usdtPreference
        defer { settings.usdtPreference = original }
        settings.usdtPreference = .disabled
        manager.recordDepositStatus(id: "waiting", status: "awaiting_deposit")
        XCTAssertFalse(manager.hasProtectedFunds)
        manager.recordDepositStatus(id: "first", status: "funded")
        settings.protectUsdtFunds(manager.hasFundsOrPendingTransfers)
        XCTAssertTrue(settings.isUsdtEnabled)
        manager.recordDepositStatus(id: "second", status: "refunding")
        manager.recordDepositStatus(id: "first", status: "completed")
        XCTAssertTrue(manager.hasProtectedFunds)
        manager.recordDepositStatus(id: "second", status: "refunded")
        XCTAssertFalse(manager.hasProtectedFunds)
        XCTAssertTrue(settings.isUsdtEnabled)
    }

    func testUsdtOptInDoesNotImplicitlyPublishOrHideExistingFunds() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString))
        XCTAssertFalse(UsdtPreference.isEnabled(defaults: defaults))
        defaults.set(UsdtPreference.disabled.rawValue, forKey: UsdtPreference.key)
        XCTAssertFalse(UsdtPreference.isEnabled(defaults: defaults))
        XCTAssertTrue(UsdtPreference.protectsFunds(balance: 1, transfers: []))
        for status: UsdtTransferStatus in [.pending, .bridging, .bridgeNeedsAttention, .bridgeFailed] {
            XCTAssertTrue(UsdtPreference.protectsFunds(balance: 0, transfers: [transfer("pending", status: status)]))
        }
        XCTAssertFalse(UsdtPreference.protectsFunds(balance: 0, transfers: [transfer("completed")]))
        XCTAssertTrue(UsdtPreference.protectsFunds(balance: nil, transfers: [transfer("completed")]))
        XCTAssertFalse(UsdtPreference.isEnabled(defaults: defaults))
        defaults.set(UsdtPreference.enabled.rawValue, forKey: UsdtPreference.key)
        XCTAssertTrue(UsdtPreference.isEnabled(defaults: defaults))
    }

    func testUnresolvedBridgeDepositsPreventDisablingUsdt() {
        for status in ["held", "processing", "refunding", "refund_requested", "failed", "unknown"] {
            XCTAssertTrue(UsdtPreference.hasPendingDeposit(status), status)
        }
        for status in ["completed", "refunded", "waiting", "awaiting_deposit", "expired"] {
            XCTAssertFalse(UsdtPreference.hasPendingDeposit(status), status)
        }
    }

    func testBridgeCostErrorsAskForALargerAmountWithoutInventingAMinimum() {
        let error = UsdtError.BridgeAmountTooSmall
        XCTAssertEqual(UsdtWalletManager.message(for: error), t("usdt__error_bridge_amount"))
        XCTAssertEqual(usdtDepositAmountMessage(error, amount: "3.5"), t("usdt__error_bridge_amount"))
        XCTAssertEqual(usdtDepositAmountMessage(UsdtError.DepositAmountOutOfRange(minUsdCents: "200", maxUsdCents: nil), amount: "1"),
                       t("usdt__deposit_minimum", variables: ["amount": "200".usdCents]))
    }

    func testDepositLiquidityErrorDoesNotDescribeTheNetworkAsUnsupported() {
        XCTAssertEqual(usdtDepositAmountMessage(UsdtError.BridgeLiquidityUnavailable, amount: "3.5"),
                       t("usdt__error_bridge_liquidity"))
    }

    func testOwnAddressHasSpecificErrorForExactAndMaximumSends() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let manager = UsdtWalletManager(storageDirectory: directory, loadCredentials: {
            ("test test test test test test test test test test test junk", nil)
        })
        let address = try await manager.receiveAddress()
        let recipient = " \(address.lowercased()) "
        do {
            _ = try await manager.quote(recipient: recipient, amount: "1", destination: .arbitrum)
            XCTFail("Self-send must be rejected before requesting a quote")
        } catch {
            XCTAssertEqual(error as? UsdtWalletError, .selfSend)
            XCTAssertEqual(UsdtWalletManager.message(for: error), t("usdt__error_self_send"))
        }
        do {
            _ = try await manager.quoteMaximum(recipient: recipient, destination: .arbitrum)
            XCTFail("Maximum self-send must be rejected before requesting a quote")
        } catch {
            XCTAssertEqual(error as? UsdtWalletError, .selfSend)
        }
        XCTAssertEqual(UsdtWalletManager.message(for: UsdtError.InvalidAddress), t("usdt__error_address"))
    }

    func testNativeSubmissionRejectsAnExpiredPreciseDeadlineWithoutCreatingATransfer() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let wallet = try UsdtWallet(
            address: "0x1111111111111111111111111111111111111111",
            storagePath: directory.appendingPathComponent("usdt.sqlite").path,
            rpcUrl: "http://127.0.0.1:1", bundlerUrl: "http://127.0.0.1:1", bridgeUrl: nil,
            backup: UnavailableUsdtBackup()
        )
        do {
            _ = try await wallet.sendWithDeadline(
                quoteId: "expired-request", mnemonic: "test test test test test test test test test test test junk",
                passphrase: nil, submissionDeadline: "2020-01-01T00:00:00.123456789Z"
            )
            XCTFail("An expired payment must not be submitted")
        } catch {
            guard let error = error as? UsdtError, case .SubmissionDeadlineExpired = error else { throw error }
            XCTAssertEqual(UsdtWalletManager.message(for: error), t("wallet__payment_request_expired"))
        }
        XCTAssertTrue(try wallet.history().isEmpty)
    }

    func testFeeCollectionFailureIsActionableWithoutMisclassifyingOtherRejections() {
        XCTAssertEqual(UsdtWalletManager.message(for: UsdtError.TransactionRejected(reason: "Paymaster fee collection failed")),
                       t("usdt__error_fee_collection"))
        XCTAssertEqual(UsdtWalletManager.message(for: UsdtError.TransactionRejected(reason: "Provider rejected the request")),
                       t("usdt__error_rejected"))
        XCTAssertEqual(UsdtWalletManager.message(for: UsdtError.InsufficientBalance), t("usdt__error_balance"))
    }

    func testOnlyNewConfirmedReceiptsCelebrateAfterInitialSync() {
        let old = transfer("old")
        let incoming = transfer("new")
        let pending = transfer("pending", status: .pending)
        let failed = transfer("failed", status: .failed)
        let outgoing = transfer("sent", incoming: false)
        let empty = transfer("zero", amount: 0)
        func detect(_ previous: [UsdtTransfer]?, _ current: [UsdtTransfer], announced: Set<String> = []) -> [UsdtTransfer] {
            UsdtWalletManager.newIncomingTransfers(previous: previous, current: current, since: 1000, announced: announced)
        }
        XCTAssertTrue(detect(nil, [old]).isEmpty)
        let current = [old, incoming, pending, failed, outgoing, empty]
        XCTAssertEqual(detect([old], current), [incoming])
        XCTAssertTrue(detect(current, current).isEmpty)
        let confirmed = transfer("pending")
        XCTAssertEqual(detect(current, current + [confirmed]), [confirmed])
        XCTAssertTrue(detect(current, current + [confirmed], announced: [confirmed.id]).isEmpty)
    }

    func testReceiptsDuringFirstSyncCelebrateOnceWhileDiscoveredHistoryDoesNot() {
        let restored = transfer("restored")
        let discovered = transfer("discovered", timestamp: 999)
        let received = transfer("received", timestamp: 1006)
        let atBaseline = transfer("at baseline", timestamp: 1000)
        let pending = transfer("pending", status: .pending, timestamp: 1010)
        let outgoing = transfer("sent", incoming: false, timestamp: 1010)
        let current = [received, atBaseline, pending, outgoing, restored, discovered]
        XCTAssertEqual(
            UsdtWalletManager.newIncomingTransfers(previous: nil, current: current, since: 1000, announced: []),
            [received, atBaseline]
        )
        XCTAssertTrue(
            UsdtWalletManager.newIncomingTransfers(
                previous: nil, current: current, since: 1000, announced: [received.id, atBaseline.id]
            ).isEmpty
        )
    }

    func testRefreshAnnouncesAReceiptDuringTheFirstSyncOnceAndIgnoresDiscoveredHistory() async throws {
        try XCTSkipUnless(Env.isUsdtEnabled)
        var clock = Date(timeIntervalSince1970: 1_800_000_000)
        let wallet = SyncingUsdtWallet(noPointer: .init())
        wallet.transfers = [transfer("saved"), transfer("sent", incoming: false, status: .pending)]
        wallet.syncResults = [false, false, true]
        let manager = UsdtWalletManager(rpcUrl: "http://127.0.0.1:1", bundlerUrl: "http://127.0.0.1:1", now: { clock }, core: wallet,
                                        loadCredentials: { throw UsdtError.InvalidCredentials })
        var announced: [String] = []
        let subscription = manager.receivedTxPublisher.sink { announced.append($0.id) }
        defer { subscription.cancel() }

        await manager.refresh(includeHistory: true)
        XCTAssertTrue(announced.isEmpty)

        let received = [transfer("received", timestamp: 1_800_000_030), transfer("received too", timestamp: 1_800_000_031)]
        // The refresh reads the balance before it syncs the history.
        wallet.syncedTransfers = received + [
            transfer("saved"), transfer("sent", incoming: false), transfer("discovered", timestamp: 1_700_000_000),
        ]
        wallet.balances = [0, 0, 5]
        clock.addTimeInterval(20)
        await manager.refresh(includeHistory: true)
        XCTAssertFalse(manager.historyComplete)
        XCTAssertEqual(announced, received.map(\.id))
        await eventually("the balance shows what was received") { manager.balance == 5 }

        clock.addTimeInterval(20)
        await manager.refresh(includeHistory: true)
        XCTAssertTrue(manager.historyComplete)
        XCTAssertEqual(announced, received.map(\.id), "The completing sync must not announce the receipts again")
        XCTAssertEqual(wallet.syncCalls, 3)
        XCTAssertEqual(wallet.balanceReads, 4, "By each refresh, and once for all that the sync brought")
    }

    func testATransferThatIsNoLongerPendingHasTheOpenPaykitPaymentsLookedUp() async throws {
        try XCTSkipUnless(Env.isUsdtEnabled)
        var clock = Date(timeIntervalSince1970: 1_800_000_000)
        let wallet = SyncingUsdtWallet(noPointer: .init())
        wallet.transfers = [transfer("sent", incoming: false, status: .pending)]
        let manager = UsdtWalletManager(rpcUrl: "http://127.0.0.1:1", bundlerUrl: "http://127.0.0.1:1", now: { clock }, core: wallet,
                                        loadCredentials: { throw UsdtError.InvalidCredentials })
        await manager.refresh()

        try await assertLooksUpOpenAttempts {
            wallet.transfers = [transfer("sent", incoming: false)]
            clock.addTimeInterval(20)
            await manager.refresh()
        }
    }

    func testATransferThatWasPendingBeforeTheAppStartedHasTheOpenPaykitPaymentsLookedUp() async throws {
        try XCTSkipUnless(Env.isUsdtEnabled)
        let wallet = SyncingUsdtWallet(noPointer: .init())
        wallet.transfers = [transfer("sent", incoming: false, status: .pending)]
        wallet.refreshedTransfers = [transfer("sent", incoming: false)]
        let manager = UsdtWalletManager(rpcUrl: "http://127.0.0.1:1", bundlerUrl: "http://127.0.0.1:1", core: wallet,
                                        loadCredentials: { throw UsdtError.InvalidCredentials })

        try await assertLooksUpOpenAttempts { await manager.refresh() }
    }

    func testAPaymentFoundConfirmedHasTheBalanceReadOnce() async throws {
        try XCTSkipUnless(Env.isUsdtEnabled)
        let wallet = SyncingUsdtWallet(noPointer: .init())
        wallet.transfers = [transfer("sent", incoming: false)]
        wallet.balances = [2, 5]
        wallet.failedBalances = [1]
        let manager = UsdtWalletManager(rpcUrl: "http://127.0.0.1:1", bundlerUrl: "http://127.0.0.1:1", core: wallet,
                                        loadCredentials: { throw UsdtError.InvalidCredentials })
        await manager.refresh()
        XCTAssertFalse(manager.balanceIsStale)

        await manager.waitForTransfer("sent")
        await eventually("a read that failed leaves the balance marked") { manager.balanceIsStale }
        XCTAssertEqual(manager.balance, 2)

        await eventually("the balance is read without a refresh, also after a read that failed") {
            await manager.waitForTransfer("sent")
            return manager.balance == 5
        }

        await manager.waitForTransfer("sent")
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(manager.balanceIsStale)
        XCTAssertEqual(wallet.balanceReads, 3, "Once for each payment, besides the refresh and the one that failed")
    }

    /// The refresh that is running still finds the payment pending.
    func testAPaymentConfirmedDuringARefreshIsAskedForAfterIt() async throws {
        try XCTSkipUnless(Env.isUsdtEnabled)
        let wallet = SyncingUsdtWallet(noPointer: .init())
        wallet.transfers = [transfer("sent", incoming: false, status: .pending)]
        wallet.heldBalances = [0]
        let manager = UsdtWalletManager(rpcUrl: "http://127.0.0.1:1", bundlerUrl: "http://127.0.0.1:1", core: wallet,
                                        loadCredentials: { throw UsdtError.InvalidCredentials })
        let refresh = Task { await manager.refresh() }
        await eventually("the refresh reads the balance") { wallet.balanceReads == 1 }
        wallet.lookedUpTransfer = transfer("sent", incoming: false)
        let asked = expectation(description: "the payment is asked for while the refresh runs")
        let lookup = Task {
            asked.fulfill()
            await manager.waitForTransfer("sent", upTo: .zero)
        }
        // Both run on the main actor, so the lookup has met the running refresh once this returns.
        await fulfillment(of: [asked], timeout: 5)
        XCTAssertTrue(manager.refreshing)

        wallet.heldBalances = []
        await refresh.value
        await lookup.value

        XCTAssertEqual(manager.transfers.map(\.status), [.confirmed])
    }

    /// The send screen waits for it, and the refresh can take much longer with a bad connection.
    func testAPaymentIsNotWaitedForLongerThanItsLimitDuringARefresh() async throws {
        try XCTSkipUnless(Env.isUsdtEnabled)
        let wallet = SyncingUsdtWallet(noPointer: .init())
        wallet.transfers = [transfer("sent", incoming: false, status: .pending)]
        wallet.heldBalances = [0]
        let manager = UsdtWalletManager(rpcUrl: "http://127.0.0.1:1", bundlerUrl: "http://127.0.0.1:1", core: wallet,
                                        loadCredentials: { throw UsdtError.InvalidCredentials })
        let refresh = Task { await manager.refresh() }
        await eventually("the refresh reads the balance") { wallet.balanceReads == 1 }
        let isBack = OSAllocatedUnfairLock(initialState: false)
        let lookup = Task {
            await manager.waitForTransfer("sent", upTo: .milliseconds(200))
            isBack.withLock { $0 = true }
        }

        await eventually("the wait ended") { isBack.withLock { $0 } }
        XCTAssertTrue(manager.refreshing)

        wallet.heldBalances = []
        await refresh.value
        await lookup.value
    }

    /// Its block can be replaced, also while the app doesn't ask.
    func testASendWhoseBlockWasReplacedHasTheBalanceReadAgainOnceItIsConfirmedAnew() async throws {
        try XCTSkipUnless(Env.isUsdtEnabled)
        var clock = Date(timeIntervalSince1970: 1_800_000_000)
        let wallet = SyncingUsdtWallet(noPointer: .init())
        let (pending, confirmed) = (transfer("sent", incoming: false, status: .pending), transfer("sent", incoming: false))
        let manager = UsdtWalletManager(rpcUrl: "http://127.0.0.1:1", bundlerUrl: "http://127.0.0.1:1", now: { clock }, core: wallet,
                                        loadCredentials: { throw UsdtError.InvalidCredentials })
        // The refresh reads `before`, and the read after the payment, if there is one, `after`.
        func refresh(stored: UsdtTransfer, answer: UsdtTransfer, before: UInt64, after: UInt64) async {
            (wallet.transfers, wallet.refreshedTransfers) = ([stored], [answer])
            wallet.balances = Array(repeating: before, count: wallet.balanceReads + 1) + [after]
            clock.addTimeInterval(20)
            await manager.refresh()
            await eventually("the balance is \(after)") { manager.balance == after }
        }
        await refresh(stored: pending, answer: confirmed, before: 5, after: 4)
        await refresh(stored: confirmed, answer: pending, before: 5, after: 5)
        await refresh(stored: pending, answer: confirmed, before: 5, after: 4)
        // Replaced while the app didn't ask, so only the history tells.
        await refresh(stored: pending, answer: confirmed, before: 5, after: 4)
        XCTAssertFalse(manager.balanceIsStale)
    }

    /// A refresh reads the balance while the read after a payment is still under way.
    func testTheBalanceReadAfterAPaymentShowsUnlessALaterReadDid() async throws {
        try XCTSkipUnless(Env.isUsdtEnabled)
        for laterFails in [true, false] {
            let wallet = SyncingUsdtWallet(noPointer: .init())
            wallet.transfers = [transfer("sent", incoming: false)]
            wallet.balances = [5, 3]
            wallet.heldBalances = [0]
            wallet.failedBalances = laterFails ? [1] : []
            wallet.balanceFailure = .RateLimited
            let manager = UsdtWalletManager(rpcUrl: "http://127.0.0.1:1", bundlerUrl: "http://127.0.0.1:1", core: wallet,
                                            loadCredentials: { throw UsdtError.InvalidCredentials })
            await manager.waitForTransfer("sent")
            await eventually("the payment has the balance read") { wallet.balanceReads == 1 }
            await manager.refresh()
            XCTAssertEqual(manager.balance, laterFails ? nil : 3)

            wallet.heldBalances = []
            // Waits until the held read is over, so its answer was shown or dropped.
            await manager.pauseForRecoveryRestore()
            XCTAssertEqual(manager.balance, laterFails ? 5 : 3)
            XCTAssertEqual(manager.balanceIsStale, laterFails)
            XCTAssertEqual(wallet.balanceReads, 2)
        }
    }

    /// The first refresh still waits for its answer while the server limits the read after a payment received.
    func testAStoredWalletThatIsOffIsReadUntilItsBalanceKnowsOfAPayment() async throws {
        try XCTSkipUnless(Env.isUsdtEnabled)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data().write(to: directory.appendingPathComponent("usdt-stored.sqlite"))
        var clock = Date(timeIntervalSince1970: 1_800_000_000)
        let wallet = SyncingUsdtWallet(noPointer: .init())
        wallet.balances = [0, 0, 5]
        wallet.heldBalances = [0]
        wallet.failedBalances = [1]
        wallet.balanceFailure = .RateLimited
        wallet.verified = UsdtVerifiedPayment(
            paymentId: "received", transferId: "received", sender: "payer", recipient: "payee", amount: 5, timestamp: 1
        )
        let manager = UsdtWalletManager(
            storageDirectory: directory, rpcUrl: "http://127.0.0.1:1", bundlerUrl: "http://127.0.0.1:1", now: { clock }, core: wallet,
            loadCredentials: { throw UsdtError.InvalidCredentials }
        )
        let first = Task { await manager.refresh() }
        await eventually("the refresh reads the balance") { wallet.balanceReads == 1 }
        _ = try await manager.verifyPayment(
            binding: PaykitUsdt.binding(payer: "payer", payee: "payee"),
            proof: UsdtPaymentProof(chainId: "42161", transactionHash: "0x", receiptLogIndex: "1", signature: "0x")
        )
        await eventually("the payment has it read") { wallet.balanceReads == 2 }
        wallet.heldBalances = []
        await first.value
        // Until both reads are over.
        await manager.pauseForRecoveryRestore()
        XCTAssertEqual(manager.balance, 0)
        XCTAssertTrue(manager.shouldRefresh(enabled: false), "The zero is from before the payment")

        manager.resumeAfterRecoveryRestore()
        clock.addTimeInterval(61)
        await manager.refresh()
        XCTAssertEqual(manager.balance, 5)
    }

    private static let sync = "a sync of the history"

    func testWhateverFindsAPaymentConfirmedReadsTheBalanceAfterIt() async throws {
        try XCTSkipUnless(Env.isUsdtEnabled)
        let pending = transfer("sent", incoming: false, status: .pending)
        let finds: [(String, [UsdtTransfer], Int, (UsdtWalletManager) async throws -> Void)] = [
            // The refresh reads the balance before it asks how the payment ended.
            ("a refresh", [pending], 2, { await $0.refresh() }),
            ("a refresh that was running as it was sent", [], 2, { await $0.refresh() }),
            (Self.sync, [pending], 2, { await $0.refresh(includeHistory: true) }),
            ("a retry", [pending], 1, { try await $0.retryTransfer("sent") }),
            ("the check before USDT is turned off", [pending], 1, { await self.assertStaysOn($0, .cannotDisable) }),
        ]
        for (name, stored, reads, find) in finds {
            let wallet = SyncingUsdtWallet(noPointer: .init())
            wallet.transfers = stored + [transfer("earlier", incoming: false)]
            let ended = [transfer("sent", incoming: false), transfer("earlier", incoming: false)]
            if name == Self.sync {
                // It was still pending as the refresh asked right before.
                wallet.syncedTransfers = ended
                wallet.balances = [10, 7]
            } else {
                wallet.refreshedTransfers = ended
                wallet.balances = [10]
                wallet.refreshedBalance = 7
            }
            // The read after the payment, where the balance shows what an earlier one brought.
            wallet.heldBalances = reads == 2 ? [1] : []
            let manager = UsdtWalletManager(rpcUrl: "http://127.0.0.1:1", bundlerUrl: "http://127.0.0.1:1", core: wallet,
                                            loadCredentials: { throw UsdtError.InvalidCredentials })

            try await find(manager)

            if reads == 2 {
                XCTAssertEqual(manager.balance, 10, name)
                XCTAssertTrue(manager.balanceIsStale, "\(name) shows a balance from before the payment")
                wallet.heldBalances = []
            }
            await eventually("\(name) shows the balance after the payment") { manager.balance == 7 }
            XCTAssertFalse(manager.balanceIsStale, name)
            XCTAssertEqual(wallet.balanceReads, reads, name)
        }
    }

    func testUsdtIsNotTurnedOffByABalanceFromBeforeAPayment() async throws {
        try XCTSkipUnless(Env.isUsdtEnabled)
        for (held, refusal): ([Int], UsdtWalletError) in [([1], .cannotDisable), ([1, 2], .balanceOutdated)] {
            let wallet = SyncingUsdtWallet(noPointer: .init())
            wallet.transfers = [transfer("paid", incoming: false)]
            wallet.balances = [0, 0, 5]
            wallet.heldBalances = Set(held)
            let manager = UsdtWalletManager(rpcUrl: "http://127.0.0.1:1", bundlerUrl: "http://127.0.0.1:1", core: wallet,
                                            loadCredentials: { throw UsdtError.InvalidCredentials })
            await manager.refresh()
            XCTAssertEqual(manager.balance, 0)

            let check = Task { await assertStaysOn(manager, refusal) }
            await eventually("the check reads the balance") { wallet.balanceReads == 2 }
            // A payment has the balance read as well, which ends before the check's own read or after it.
            await manager.waitForTransfer("paid")
            await eventually("the payment has it read") { held.contains(2) ? wallet.balanceReads == 3 : manager.balance == 5 }
            wallet.heldBalances.remove(1)

            await check.value
            wallet.heldBalances = []
            await eventually("the payment's read shows") { manager.balance == 5 }
        }
    }

    /// The server limits the requests as the payment is found, so its read hasn't begun when the check's own ends.
    func testUsdtIsNotTurnedOffBeforeTheReadAfterAPaymentBegan() async throws {
        try XCTSkipUnless(Env.isUsdtEnabled)
        let wallet = SyncingUsdtWallet(noPointer: .init())
        wallet.heldBalances = [1]
        wallet.verified = UsdtVerifiedPayment(
            paymentId: "received", transferId: "received", sender: "payer", recipient: "payee", amount: 5, timestamp: 1
        )
        let manager = UsdtWalletManager(rpcUrl: "http://127.0.0.1:1", bundlerUrl: "http://127.0.0.1:1", core: wallet,
                                        loadCredentials: { ("mnemonic", nil) })
        await manager.refresh()
        let check = Task { await assertStaysOn(manager, .balanceOutdated) }
        await eventually("the check reads the balance") { wallet.balanceReads == 2 }

        let binding = PaykitUsdt.binding(payer: "payer", payee: "payee")
        _ = try? await manager.paymentProof(quoteId: "sent", binding: binding)
        _ = try await manager.verifyPayment(
            binding: binding, proof: UsdtPaymentProof(chainId: "42161", transactionHash: "0x", receiptLogIndex: "1", signature: "0x")
        )
        wallet.heldBalances = []

        await check.value
        XCTAssertEqual(wallet.balanceReads, 2)
    }

    /// Its status says that it ended, and only the balance what it brought.
    func testUsdtIsNotTurnedOffByABalanceFromBeforeADepositEnded() async throws {
        try XCTSkipUnless(Env.isUsdtEnabled)
        for brought: UInt64 in [5, 0] {
            let wallet = SyncingUsdtWallet(noPointer: .init())
            let deposits = EndingDeposit(noPointer: .init())
            deposits.onEnd = { wallet.balances = [brought] }
            let manager = UsdtWalletManager(
                rpcUrl: "http://127.0.0.1:1", bundlerUrl: "http://127.0.0.1:1", core: wallet,
                loadCredentials: { ("test test test test test test test test test test test junk", nil) }, depositClient: { _, _ in deposits }
            )
            XCTAssertTrue(manager.depositsConfigured)

            if brought > 0 {
                await assertStaysOn(manager, .cannotDisable)
            } else {
                try await manager.checkCanDisable()
            }
            XCTAssertEqual(manager.balance, brought)
        }
    }

    /// Turns USDT off as its switch in the settings does.
    private func assertStaysOn(_ manager: UsdtWalletManager, _ refusal: UsdtWalletError, line: UInt = #line) async {
        let settings = SettingsViewModel.shared
        let original = settings.usdtPreference
        defer { settings.usdtPreference = original }
        settings.usdtPreference = .enabled
        do {
            try await settings.switchUsdt(on: false, wallet: manager)
            XCTFail("It was turned off", line: line)
        } catch {
            XCTAssertEqual(error as? UsdtWalletError, refusal, line: line)
        }
        XCTAssertTrue(settings.isUsdtEnabled, line: line)
    }

    /// A sync keeps the core busy, and only what the core answers gives a payment just made its end and its proof.
    func testTheHistoryIsNotSyncedRightAfterASend() async throws {
        try XCTSkipUnless(Env.isUsdtEnabled)
        var clock = Date(timeIntervalSince1970: 1_800_000_000)
        let wallet = SyncingUsdtWallet(noPointer: .init())
        // The block that confirms it is dated a second after the phone's time.
        let sent = transfer("sent", incoming: false, timestamp: 1_800_000_021)
        wallet.transfers = [transfer("sent", incoming: false, status: .pending, timestamp: 1_800_000_000)]
        let manager = UsdtWalletManager(rpcUrl: "http://127.0.0.1:1", bundlerUrl: "http://127.0.0.1:1", now: { clock }, core: wallet,
                                        loadCredentials: { throw UsdtError.InvalidCredentials })
        await manager.refresh(includeHistory: true)
        XCTAssertEqual(wallet.syncCalls, 0)

        clock.addTimeInterval(20)
        wallet.refreshedTransfers = [sent]
        await manager.refresh()
        XCTAssertEqual(manager.transfers, [sent])
        XCTAssertEqual(wallet.syncCalls, 0, "Its proof comes first")

        clock.addTimeInterval(20)
        wallet.transfers = [sent]
        await manager.refresh()
        XCTAssertEqual(wallet.syncCalls, 0, "Its proof can still be missing")

        clock.addTimeInterval(41)
        await manager.refresh()
        XCTAssertEqual(wallet.syncCalls, 1)

        // One that takes longer doesn't keep the history away.
        wallet.transfers = [transfer("sent", incoming: false, status: .pending, timestamp: 1_800_000_000)]
        wallet.refreshedTransfers = nil
        clock.addTimeInterval(20)
        await manager.refresh(includeHistory: true)
        XCTAssertEqual(wallet.syncCalls, 2)
    }

    func testTheHistoryIsNotSyncedRightAfterASendThatBeganDuringTheRefresh() async throws {
        try XCTSkipUnless(Env.isUsdtEnabled)
        // It can also be confirmed before the refresh ends.
        for status in [UsdtTransferStatus.pending, .confirmed] {
            let wallet = SyncingUsdtWallet(noPointer: .init())
            wallet.refreshedTransfers = [transfer("sent", incoming: false, status: status, timestamp: 1_800_000_000)]
            let manager = UsdtWalletManager(rpcUrl: "http://127.0.0.1:1", bundlerUrl: "http://127.0.0.1:1",
                                            now: { Date(timeIntervalSince1970: 1_800_000_001) }, core: wallet,
                                            loadCredentials: { throw UsdtError.InvalidCredentials })
            await manager.refresh(includeHistory: true)
            XCTAssertEqual(manager.transfers, wallet.refreshedTransfers)
            XCTAssertEqual(wallet.syncCalls, 0, "\(status)")
        }
    }

    /// The block that confirms it can be dated any time after the phone's.
    func testTheHistoryIsNotSyncedInTheMinuteAfterASendWhateverTheDateOfItsBlock() async throws {
        try XCTSkipUnless(Env.isUsdtEnabled)
        let quote = UsdtQuote(bridgeProvider: nil, id: "quote", recipient: "recipient", destination: .arbitrum,
                              amount: 1_000_000, receivedAmount: 1_000_000, maximumFee: 20, expiresAt: UInt64.max)
        for fails in [false, true] {
            var clock = Date(timeIntervalSince1970: 1_800_000_000)
            let wallet = SyncingUsdtWallet(noPointer: .init())
            wallet.sent = transfer("quote", incoming: false, status: .pending, timestamp: 1_800_000_000)
            wallet.sendFails = fails
            let manager = UsdtWalletManager(rpcUrl: "http://127.0.0.1:1", bundlerUrl: "http://127.0.0.1:1", now: { clock }, core: wallet,
                                            loadCredentials: { ("", nil) })
            do {
                try await manager.send(quote)
                XCTAssertFalse(fails)
            } catch {
                XCTAssertTrue(fails, "\(error)")
            }

            wallet.transfers = [transfer("quote", incoming: false, timestamp: 1_800_000_300)]
            for (seconds, syncCalls) in [(20, 0), (39, 0), (1, 1)] {
                clock.addTimeInterval(TimeInterval(seconds))
                await manager.refresh(includeHistory: true)
                XCTAssertEqual(wallet.syncCalls, syncCalls, "\(clock), the send fails: \(fails)")
            }
        }
    }

    func testAReceiptStoredBeforeTheHistoryHasToWaitIsAnnouncedOnce() async throws {
        try XCTSkipUnless(Env.isUsdtEnabled)
        var clock = Date(timeIntervalSince1970: 1_800_000_000)
        let wallet = SyncingUsdtWallet(noPointer: .init())
        let manager = UsdtWalletManager(rpcUrl: "http://127.0.0.1:1", bundlerUrl: "http://127.0.0.1:1", now: { clock }, core: wallet,
                                        loadCredentials: { throw UsdtError.InvalidCredentials })
        var announced: [String] = []
        let subscription = manager.receivedTxPublisher.sink { announced.append($0.id) }
        defer { subscription.cancel() }
        await manager.refresh(includeHistory: true)
        XCTAssertTrue(manager.historyComplete)

        clock.addTimeInterval(20)
        wallet.transfers = [transfer("received"), transfer("sent", incoming: false, status: .pending, timestamp: 1_800_000_020)]
        for syncCalls in [1, 2] {
            await manager.refresh(includeHistory: true)
            XCTAssertEqual(wallet.syncCalls, syncCalls)
            XCTAssertEqual(announced, ["received"])
            clock.addTimeInterval(60)
        }
    }

    func testTheHistoryIsSyncedBesideAPendingSendDatedAfterNowAsOnceTheClockWasSetBack() async throws {
        try XCTSkipUnless(Env.isUsdtEnabled)
        let wallet = SyncingUsdtWallet(noPointer: .init())
        wallet.transfers = [transfer("sent", incoming: false, status: .pending, timestamp: 1_800_000_001)]
        let manager = UsdtWalletManager(rpcUrl: "http://127.0.0.1:1", bundlerUrl: "http://127.0.0.1:1",
                                        now: { Date(timeIntervalSince1970: 1_800_000_000) }, core: wallet,
                                        loadCredentials: { throw UsdtError.InvalidCredentials })
        await manager.refresh(includeHistory: true)
        XCTAssertEqual(wallet.syncCalls, 1)
    }

    func testAServerThatLimitsTheRequestsForAProofIsAskedAgainOnlyAfterAMinute() async throws {
        try XCTSkipUnless(Env.isUsdtEnabled)
        var clock = Date(timeIntervalSince1970: 1_800_000_000)
        let wallet = SyncingUsdtWallet(noPointer: .init())
        let manager = UsdtWalletManager(rpcUrl: "http://127.0.0.1:1", bundlerUrl: "http://127.0.0.1:1", now: { clock }, core: wallet,
                                        loadCredentials: { ("mnemonic", nil) })
        for (seconds, requests) in [(0, 1), (59, 1), (1, 2)] {
            clock.addTimeInterval(TimeInterval(seconds))
            do {
                _ = try await manager.paymentProof(quoteId: "sent", binding: PaykitUsdt.binding(payer: "payer", payee: "payee"))
                XCTFail("The server limits the requests")
            } catch UsdtError.RateLimited {}
            XCTAssertEqual(wallet.proofRequests, requests)
        }
    }

    func testReceiptCelebratedBeforeARelaunchDoesNotCelebrateAgain() async throws {
        try XCTSkipUnless(Env.isUsdtEnabled)
        var clock = Date(timeIntervalSince1970: 1_800_000_000)
        let wallet = SyncingUsdtWallet(noPointer: .init())
        wallet.syncResults = [false, false, false, false]
        let manager = UsdtWalletManager(rpcUrl: "http://127.0.0.1:1", bundlerUrl: "http://127.0.0.1:1", now: { clock }, core: wallet,
                                        loadCredentials: { throw UsdtError.InvalidCredentials })
        var announced: [String] = []
        let subscription = manager.receivedTxPublisher.sink { announced.append($0.id) }
        defer { subscription.cancel() }
        await manager.refresh(includeHistory: true)
        let received = transfer("received", timestamp: 1_800_000_002)
        wallet.transfers = [received]
        clock.addTimeInterval(20)
        await manager.refresh(includeHistory: true)
        XCTAssertEqual(announced, [received.id])

        clock.addTimeInterval(10)
        let relaunched = UsdtWalletManager(rpcUrl: "http://127.0.0.1:1", bundlerUrl: "http://127.0.0.1:1", now: { clock }, core: wallet,
                                           loadCredentials: { throw UsdtError.InvalidCredentials })
        var relaunchAnnounced: [String] = []
        let relaunchSubscription = relaunched.receivedTxPublisher.sink { relaunchAnnounced.append($0.id) }
        defer { relaunchSubscription.cancel() }
        await relaunched.refresh(includeHistory: true)
        XCTAssertTrue(relaunchAnnounced.isEmpty, "A receipt saved before the relaunch must not celebrate again")

        let next = transfer("next", timestamp: 1_800_000_032)
        wallet.transfers = [next, received]
        clock.addTimeInterval(20)
        await relaunched.refresh(includeHistory: true)
        XCTAssertEqual(relaunchAnnounced, [next.id])
    }

    func testReceiptConfirmedWhileRestoreDownloadsBackupsCelebrates() async throws {
        try XCTSkipUnless(Env.isUsdtEnabled)
        var clock = Date(timeIntervalSince1970: 1_800_000_000)
        let wallet = SyncingUsdtWallet(noPointer: .init())
        wallet.syncResults = [true, false]
        let manager = UsdtWalletManager(rpcUrl: "http://127.0.0.1:1", bundlerUrl: "http://127.0.0.1:1", now: { clock }, core: wallet,
                                        loadCredentials: { throw UsdtError.InvalidCredentials })
        var announced: [String] = []
        let subscription = manager.receivedTxPublisher.sink { announced.append($0.id) }
        defer { subscription.cancel() }
        await manager.refresh(includeHistory: true)
        XCTAssertTrue(manager.historyComplete)

        clock = Date(timeIntervalSince1970: 1_800_001_000)
        await manager.pauseForRecoveryRestore()
        clock = Date(timeIntervalSince1970: 1_800_001_090)
        let beforeRestore = transfer("before restore", timestamp: 1_800_000_500)
        wallet.transfers = [beforeRestore]
        try await manager.restoreBackup("snapshot")
        manager.resumeAfterRecoveryRestore()

        let received = transfer("received", timestamp: 1_800_001_003)
        wallet.transfers = [received, beforeRestore]
        clock.addTimeInterval(20)
        await manager.refresh(includeHistory: true)
        XCTAssertEqual(announced, [received.id])
    }

    func testReceiptConfirmedDuringBackupDiscoveryCelebrates() async throws {
        try XCTSkipUnless(Env.isUsdtEnabled)
        var clock = Date(timeIntervalSince1970: 1_800_000_000)
        let wallet = SyncingUsdtWallet(noPointer: .init())
        wallet.syncResults = [true, false]
        let manager = UsdtWalletManager(rpcUrl: "http://127.0.0.1:1", bundlerUrl: "http://127.0.0.1:1", now: { clock }, core: wallet,
                                        loadCredentials: { throw UsdtError.InvalidCredentials })
        var announced: [String] = []
        let subscription = manager.receivedTxPublisher.sink { announced.append($0.id) }
        defer { subscription.cancel() }
        await manager.refresh(includeHistory: true)

        clock = Date(timeIntervalSince1970: 1_800_001_000)
        manager.startRestoreReceiptWindow()
        clock = Date(timeIntervalSince1970: 1_800_001_090)
        await manager.pauseForRecoveryRestore()
        let beforeRestore = transfer("before restore", timestamp: 1_800_000_500)
        wallet.transfers = [beforeRestore]
        try await manager.restoreBackup("snapshot")
        manager.resumeAfterRecoveryRestore()
        manager.endRestoreReceiptWindow()

        let received = transfer("received", timestamp: 1_800_001_003)
        wallet.transfers = [received, beforeRestore]
        clock.addTimeInterval(20)
        await manager.refresh(includeHistory: true)
        XCTAssertEqual(announced, [received.id], "A receipt confirmed while backups are being discovered must celebrate")
    }

    func testLinkedOrderStatusAndErrorSupersedeDepositStateTogether() {
        let deposit = UsdtDeposit(id: "deposit", network: "solana", asset: "USDT", amount: 100, sourceTx: "tx", status: "held",
                                  code: "standing_route_unavailable", refundTx: nil)
        let cases: [(String?, String?, String)] = [
            ("completed", nil, "usdt__confirmed"),
            (nil, deposit.code, "usdt__deposit_needs_attention"),
            ("unknown", nil, "usdt__deposit_needs_attention"),
            ("pending", nil, "usdt__pending"),
            ("processing", nil, "usdt__pending"),
            ("refunded", nil, "usdt__deposit_refunded"),
            ("failed", "order_error", "usdt__deposit_needs_attention"),
        ]
        for (status, code, key) in cases {
            let order = status.map { UsdtDepositOrder(status: $0, amountIn: 100, amountOut: 90, destinationTx: nil, refundTx: nil, code: code) }
            let detail = UsdtDepositDetail(deposit: deposit, order: order)
            XCTAssertEqual(detail.statusText, t(key))
            XCTAssertEqual(detail.statusCode, code)
        }
    }

    func testDepositStatusDistinguishesRefundProgressFromActionableErrors() {
        let cases: [(String, String?, String)] = [
            ("completed", "standing_route_unavailable", "usdt__confirmed"),
            ("refunded", "xchain_amount_too_small", "usdt__deposit_refunded"),
            ("refund_requested", "standing_refund_pending", "usdt__deposit_refunding"),
            ("refunding", "standing_refund_pending", "usdt__deposit_refunding"),
            ("refund_requested", "standing_tron_refund_requires_operator", "usdt__deposit_needs_attention"),
            ("refunding", "refund_error", "usdt__deposit_needs_attention"),
            ("funded", nil, "usdt__pending"),
            ("confirming", nil, "usdt__pending"),
            ("swapping", nil, "usdt__pending"),
            ("bridging", nil, "usdt__pending"),
            ("delivering", nil, "usdt__pending"),
            ("swapping", "order_error", "usdt__deposit_needs_attention"),
            ("pending", "standing_route_unavailable", "usdt__deposit_needs_attention"),
            ("below_minimum", "xchain_amount_too_small", "usdt__deposit_needs_attention"),
        ]
        for (status, code, key) in cases {
            let deposit = UsdtDeposit(id: "deposit", network: "bsc", asset: "USDT", amount: 100, sourceTx: "tx", status: status,
                                      code: code, refundTx: nil)
            let order = UsdtDepositOrder(status: status, amountIn: 100, amountOut: 90, destinationTx: nil, refundTx: nil, code: code)
            for linkedOrder in [nil, order] {
                let detail = UsdtDepositDetail(deposit: deposit, order: linkedOrder)
                XCTAssertEqual(detail.statusText, t(key), status)
                XCTAssertEqual(detail.statusCode, code, status)
            }
        }
    }

    func testDepositRefundEligibilityUsesCurrentOrderAndSupportedAsset() {
        let deposit = UsdtDeposit(id: "deposit", network: "bsc", asset: "USDT", amount: 50_000_001,
                                  sourceTx: "source-tx", status: "held", code: nil, refundTx: nil)
        var detail = UsdtDepositDetail(deposit: deposit, order: nil)
        XCTAssertTrue(detail.canRequestRefund)
        for status in ["completed", "refunded", "refunding", "refund_requested"] {
            detail.order = UsdtDepositOrder(status: status, amountIn: nil, amountOut: nil, destinationTx: nil, refundTx: nil, code: nil)
            XCTAssertFalse(detail.canRequestRefund, status)
        }
        detail.order = nil
        detail.deposit.asset = "ETH"
        XCTAssertFalse(detail.canRequestRefund)
        detail.deposit.asset = "USDT"
        detail.deposit.network = "unsupported"
        XCTAssertFalse(detail.canRequestRefund)
    }

    func testRefundConfirmationShowsExactAmountNetworkAndFullAddress() {
        let address = "0x1111222233334444555566667777888899990000"
        let deposit = UsdtDeposit(id: "deposit", network: "bsc", asset: "USDT", amount: 50_000_001,
                                  sourceTx: "source-tx", status: "held", code: nil, refundTx: nil)
        let detail = UsdtDepositDetail(deposit: deposit, order: nil)
        for identifier in ["en_US", "de_DE", "nl_NL", "fr_FR"] {
            let confirmation = detail.refundConfirmation(address: address, hideBalance: false, locale: Locale(identifier: identifier))
            for value in ["50.000001", "BNB Smart Chain (BSC)", address, "Refund fees may apply."] {
                XCTAssertTrue(confirmation.contains(value), value)
            }
        }
        let hidden = detail.refundConfirmation(address: address, hideBalance: true, locale: Locale(identifier: "en_US"))
        XCTAssertFalse(hidden.contains("50.00"))
        XCTAssertTrue(hidden.contains("• • • • •"))
        XCTAssertTrue(hidden.contains(address))
        XCTAssertEqual(deposit.networkLabel, "BNB Smart Chain")
        XCTAssertEqual(deposit.refundNetworkLabel, "BSC")
    }

    func testIncomingCelebrationsWaitUntilPresentationIsAvailable() {
        var receipts = UsdtReceiptQueue()
        let sheets = SheetViewModel()
        let first = transfer("first")
        let second = transfer("second")

        // Bitcoin and Lightning receipts share the same presentation.
        sheets.showSheet(.receivedTx)
        receipts.didPresent()
        receipts.append(first)
        receipts.append(first)
        receipts.append(second)

        XCTAssertNil(receipts.takeNext(canPresent: false))

        sheets.receivedTxSheetItem = nil
        XCTAssertNil(receipts.takeNext(canPresent: !sheets.isAnySheetOpen))
        sheets.hideSheetIfActive(.receivedTx)
        receipts.didDismiss()

        XCTAssertEqual(receipts.takeNext(canPresent: true), first)
        sheets.showSheet(.receivedTx)
        XCTAssertNil(receipts.takeNext(canPresent: false))

        // SwiftUI clears the binding before the sheet's dismissal animation finishes.
        sheets.receivedTxSheetItem = nil
        XCTAssertNil(receipts.takeNext(canPresent: !sheets.isAnySheetOpen))
        sheets.hideSheetIfActive(.receivedTx)
        receipts.didDismiss()

        XCTAssertEqual(receipts.takeNext(canPresent: true), second)
        sheets.showSheet(.receivedTx)
        XCTAssertEqual(sheets.activeSheetConfiguration?.id, .receivedTx)
        sheets.hideSheetIfActive(.receivedTx)
        receipts.didDismiss()
        XCTAssertNil(receipts.takeNext(canPresent: true))
    }

    func testIncomingCelebrationReplacesReceiveAndDoesNotRepeatOnDismiss() async throws {
        var receipts = UsdtReceiptQueue()
        let sheets = SheetViewModel()
        let received = transfer("received")
        sheets.showSheet(.receive)
        receipts.append(received)

        let next = try XCTUnwrap(receipts.takeNext(canPresent: sheets.canPresentReceivedTx))
        sheets.showSheet(.receivedTx, data: ReceivedTxSheetDetails(type: .onchain, usdtAmount: next.amount, usdtTransferId: next.id))
        XCTAssertTrue(sheets.isReplacingSheet)
        XCTAssertFalse(sheets.canPresentReceivedTx)
        XCTAssertNil(receipts.takeNext(canPresent: sheets.canPresentReceivedTx))

        try await Task.sleep(for: .milliseconds(800))
        XCTAssertEqual(sheets.activeSheetConfiguration?.id, .receivedTx)
        XCTAssertEqual((sheets.activeSheetConfiguration?.data as? ReceivedTxSheetDetails)?.usdtTransferId, received.id)
        sheets.hideSheetIfActive(.receivedTx)
        receipts.didDismiss()
        XCTAssertNil(receipts.takeNext(canPresent: sheets.canPresentReceivedTx))
    }

    private func transfer(
        _ id: String,
        incoming: Bool = true,
        status: UsdtTransferStatus = .confirmed,
        amount: UInt64 = 1_000_000,
        timestamp: UInt64 = 1
    ) -> UsdtTransfer {
        UsdtTransfer(
            sender: nil,
            id: id,
            txHash: status == .pending ? nil : id,
            userOperationHash: nil,
            bridgeGuid: nil,
            orchestra: nil,
            recipient: "recipient",
            destination: .arbitrum,
            amount: amount,
            receivedAmount: amount,
            fee: nil,
            isIncoming: incoming,
            status: status,
            timestamp: timestamp
        )
    }

    func testEndpointChecksOwnershipAndWipeStopsCredentialReads() async throws {
        let suite = "UsdtDisplay-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let mnemonic = "test test test test test test test test test test test junk"
        var credentialReads = 0
        let manager = UsdtWalletManager(storageDirectory: directory, defaults: defaults, loadCredentials: {
            credentialReads += 1
            return (mnemonic, nil)
        })
        async let first = manager.receiveAddress()
        async let second = manager.receiveAddress()
        let (firstAddress, secondAddress) = try await (first, second)
        XCTAssertEqual(firstAddress, secondAddress)
        _ = try await manager.storedTransfer("missing")
        let snapshot = try await manager.backupSnapshot()
        let backup = try XCTUnwrap(snapshot)
        manager.recordDepositStatus(id: "old-deposit", status: "funded")
        XCTAssertTrue(manager.hasProtectedFunds)
        try await manager.restoreBackup(backup)
        XCTAssertFalse(manager.hasProtectedFunds)
        XCTAssertEqual(credentialReads, 3)

        manager.recordDepositStatus(id: "old-deposit", status: "funded")
        try await manager.wipe()
        manager.recordDepositStatus(id: "late-response", status: "funded")
        XCTAssertFalse(manager.hasProtectedFunds)
        do {
            _ = try await manager.receiveAddress()
            XCTFail("A wiped session must not read credentials or reopen its wallet")
        } catch is CancellationError {}
        XCTAssertEqual(credentialReads, 3)

        let restored = UsdtWalletManager(storageDirectory: directory, defaults: defaults, loadCredentials: {
            credentialReads += 1
            return (mnemonic, "restored passphrase")
        })
        let restoredAddress = try await restored.receiveAddress()
        XCTAssertNotEqual(restoredAddress, firstAddress)
        XCTAssertEqual(credentialReads, 4)
        try await restored.wipe()
    }

    func testWipeRemovesUsdtPersistenceAndStopsSession() async throws {
        let suite = "UsdtDisplay-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let usdtFiles = ["usdt-wipe-test.sqlite", "usdt-wipe-test.sqlite-wal", "usdt-wipe-test.sqlite-shm"]
            .map { directory.appendingPathComponent($0) }
        let unrelated = directory.appendingPathComponent("unrelated-wipe-test.txt")
        defer { try? FileManager.default.removeItem(at: unrelated) }
        for file in usdtFiles + [unrelated] {
            try Data("private payment data".utf8).write(to: file)
        }

        let initializationStarted = expectation(description: "credential read started")
        var resumeInitialization: CheckedContinuation<Void, Never>?
        let manager = UsdtWalletManager(storageDirectory: directory, defaults: defaults, loadCredentials: {
            await withCheckedContinuation { continuation in
                resumeInitialization = continuation
                initializationStarted.fulfill()
            }
            return ("test test test test test test test test test test test junk", nil)
        })
        let addressTask = Task { try await manager.receiveAddress() }
        await fulfillment(of: [initializationStarted], timeout: 2)
        let wipeStarted = expectation(description: "wipe started during initialization")
        let first = Task {
            wipeStarted.fulfill()
            try await manager.wipe()
        }
        await fulfillment(of: [wipeStarted], timeout: 2)
        do {
            _ = try await manager.receiveAddress()
            XCTFail("A wipe must block further wallet operations")
        } catch is CancellationError {}
        let second = Task { try await manager.wipe() }
        resumeInitialization?.resume()
        _ = try await addressTask.value
        _ = try await (first.value, second.value)
        for file in usdtFiles {
            XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [unrelated.lastPathComponent])
        XCTAssertTrue(manager.address.isEmpty)
        XCTAssertTrue(manager.transfers.isEmpty)
        XCTAssertNil(manager.balance)
        do {
            _ = try await manager.quote(recipient: "0x1111111111111111111111111111111111111111", amount: "1", destination: .arbitrum)
            XCTFail("A wiped session must not reopen its wallet")
        } catch is CancellationError {}
    }
}

private final class UnavailableUsdtBackup: UsdtBackup {
    func persist(snapshot _: String) async throws {
        throw UsdtError.BackupUnavailable
    }
}

private final class SyncingUsdtWallet: UsdtWallet, @unchecked Sendable {
    var transfers: [UsdtTransfer] = []
    /// What the network answers, unless it is what is stored.
    var refreshedTransfers: [UsdtTransfer]?
    /// What the network answers for a payment asked for by itself, unless it is the same.
    var lookedUpTransfer: UsdtTransfer?
    var syncResults: [Bool] = []
    var syncCalls = 0
    var proofRequests = 0
    /// What a send stores, also when it fails after that.
    var sent: UsdtTransfer?
    var sendFails = false
    private let reads = OSAllocatedUnfairLock(initialState: (count: 0, answers: [UInt64(0)], held: Set<Int>()))
    var balanceReads: Int {
        reads.withLock { $0.count }
    }

    /// What each read of the balance answers, the last one from then on.
    var balances: [UInt64] {
        get { reads.withLock { $0.answers } }
        set { reads.withLock { $0.answers = newValue } }
    }

    /// Which reads of the balance, counted from 0, don't answer yet.
    var heldBalances: Set<Int> {
        get { reads.withLock { $0.held } }
        set { reads.withLock { $0.held = newValue } }
    }

    /// Which reads of the balance, counted from 0, fail.
    var failedBalances: Set<Int> = []
    var balanceFailure = UsdtError.NetworkUnavailable
    /// What the balance is once the network was asked how the payments ended.
    var refreshedBalance: UInt64?
    /// What a sync of the history stores.
    var syncedTransfers: [UsdtTransfer]?
    /// What a payment's proof shows.
    var verified: UsdtVerifiedPayment?

    override func sendWithDeadline(quoteId _: String, mnemonic _: String, passphrase _: String?,
                                   submissionDeadline _: String?) async throws -> UsdtTransfer
    {
        let sent = try XCTUnwrap(sent)
        transfers = [sent]
        if sendFails {
            throw UsdtError.NetworkUnavailable
        }
        return sent
    }

    override func history() throws -> [UsdtTransfer] {
        transfers
    }

    override func balance() async throws -> UInt64 {
        let (read, answer) = reads.withLock { reads in
            defer { reads.count += 1 }
            return (reads.count, reads.answers[min(reads.count, reads.answers.count - 1)])
        }
        while heldBalances.contains(read) {
            try await Task.sleep(for: .milliseconds(5))
        }
        guard !failedBalances.contains(read) else { throw balanceFailure }
        return answer
    }

    override func checkRecentExecution(id: String) async throws -> UsdtTransfer? {
        lookedUpTransfer ?? (refreshedTransfers ?? transfers).first { $0.id == id }
    }

    override func refreshTransfers() async throws -> [UsdtTransfer] {
        balances = refreshedBalance.map { [$0] } ?? balances
        return refreshedTransfers ?? transfers
    }

    override func syncHistory() async throws -> Bool {
        defer { syncCalls += 1 }
        transfers = syncedTransfers ?? transfers
        return syncResults.indices.contains(syncCalls) ? syncResults[syncCalls] : true
    }

    override func createPaymentProof(
        transferId _: String, binding _: UsdtPaymentProofBinding, mnemonic _: String, passphrase _: String?
    ) async throws -> UsdtPaymentProof? {
        proofRequests += 1
        throw UsdtError.RateLimited
    }

    override func verifyPaymentProof(binding _: UsdtPaymentProofBinding, proof _: UsdtPaymentProof) async throws -> UsdtVerifiedPayment? {
        verified
    }

    override func restoreBackup(snapshot _: String) async throws {}
}

/// Lists one deposit under way, which has ended by the time it is looked at closer.
private final class EndingDeposit: UsdtDepositClient, @unchecked Sendable {
    var onEnd: @Sendable () -> Void = {}

    private func deposit(status: String) -> UsdtDeposit {
        UsdtDeposit(id: "deposit", network: "tron", asset: "USDT", amount: 5, sourceTx: "tx", status: status, code: nil, refundTx: nil)
    }

    override func history(offset _: UInt32, mnemonic _: String, passphrase _: String?) async throws -> UsdtDepositPage {
        UsdtDepositPage(deposits: [deposit(status: "funded")], nextOffset: nil)
    }

    override func detail(depositId _: String, offset _: UInt32, mnemonic _: String, passphrase _: String?) async throws -> UsdtDepositDetail {
        onEnd()
        return UsdtDepositDetail(deposit: deposit(status: "completed"), order: nil)
    }
}

/// Prepares each transfer for longer than any deadline it is given.
private final class PreparingUsdtWallet: UsdtWallet, @unchecked Sendable {
    var deadlines: [String?] = []

    override func history() throws -> [UsdtTransfer] {
        []
    }

    override func sendWithDeadline(quoteId _: String, mnemonic _: String, passphrase _: String?,
                                   submissionDeadline: String?) async throws -> UsdtTransfer
    {
        deadlines.append(submissionDeadline)
        XCTAssertNotNil(submissionDeadline, "It was submitted")
        throw UsdtError.SubmissionDeadlineExpired
    }
}

private final class RecoveryUsdtWallet: UsdtWallet, @unchecked Sendable {
    var transfers: [UsdtTransfer] = []
    var backupUnavailable = true
    var refreshCalls = 0

    override func history() throws -> [UsdtTransfer] {
        transfers
    }

    override func refreshTransfers() async throws -> [UsdtTransfer] {
        refreshCalls += 1
        if backupUnavailable {
            throw UsdtError.BackupUnavailable
        }
        return transfers
    }

    override func quoteTransfer(recipient _: String, amount _: UInt64, destination _: UsdtDestination) async throws -> UsdtQuote {
        XCTFail("Recovery must not quote a new payment")
        throw UsdtError.InvalidAmount
    }

    override func quoteMaxTransfer(recipient _: String, destination _: UsdtDestination) async throws -> UsdtQuote {
        XCTFail("Recovery must not quote a new payment")
        throw UsdtError.InvalidAmount
    }

    override func sendWithDeadline(quoteId _: String, mnemonic _: String, passphrase _: String?,
                                   submissionDeadline _: String?) async throws -> UsdtTransfer
    {
        XCTFail("Recovery must not create a new payment")
        throw UsdtError.InvalidCredentials
    }
}
