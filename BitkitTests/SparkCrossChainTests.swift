import BigNumber
@testable import Bitkit
import BitkitCore
import BreezSdkSpark
import LDKNode
import XCTest

final class SparkCrossChainTests: XCTestCase {
    private static let recipient = "0x1111111111111111111111111111111111111111"
    private static let usdt0 = "0xFd086bC7CD5C481DCC9C85ebE478A1C0b69FCbb9"

    // MARK: - Route matching

    func testPicksTheOrchestraBitcoinRouteByChainIdAndContract() {
        let usdc = Self.route(chainId: "42161", contract: "0xaf88d065e77c8cC2239327C5EDb3A432268e5831", asset: "USDC")
        let usdt = Self.route(chainId: "42161", contract: Self.usdt0.lowercased())

        XCTAssertEqual(SparkCrossChain.route(in: [usdc, usdt], for: .arbitrum), usdt)
    }

    func testNeverMatchesByChainName() {
        let renamed = Self.route(chain: "arbitrum-one", chainId: "42161", contract: Self.usdt0)
        let sameNameOtherChain = Self.route(chain: "arbitrum", chainId: "42170", contract: Self.usdt0)

        XCTAssertEqual(SparkCrossChain.route(in: [sameNameOtherChain, renamed], for: .arbitrum), renamed)
        XCTAssertNil(SparkCrossChain.route(in: [sameNameOtherChain], for: .arbitrum))
    }

    func testSkipsRoutesThatDoNotTakeSparkBitcoinOrComeFromAnotherProvider() {
        let tokenOnly = Self.route(chainId: "42161", contract: Self.usdt0, acceptedAssets: [.token(tokenIdentifier: "usdb")])
        let boltz = Self.route(provider: .boltz, chainId: "42161", contract: Self.usdt0)
        let noContract = Self.route(chainId: "42161", contract: nil)

        XCTAssertNil(SparkCrossChain.route(in: [tokenOnly, boltz, noContract], for: .arbitrum))
    }

    func testOffersNoRouteOnNetworksWithoutAKnownChainIdAndContract() {
        let routes = [Self.route(chainId: "9745", contract: "0xB8CE59FC3717ada4C02eaDF9682A9e934F625ebb")]

        for destination in [UsdtDestination.plasma, .stable, .solana, .tron] {
            XCTAssertNil(SparkCrossChain.route(in: routes, for: destination), "\(destination)")
        }
        XCTAssertEqual(SparkCrossChain.usdtToken(for: .base)?.chainId, 8453)
        XCTAssertEqual(SparkCrossChain.usdtToken(for: .arbitrum)?.contract, Self.usdt0.lowercased())
    }

    // MARK: - Amounts

    func testConvertsUsdtToSatsAtTheRateRoundingUp() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let rate = PaykitExchangeRate(price: "100000", timestamp: now)

        XCTAssertEqual(SparkCrossChain.sats(usdtAtomic: 1_000_000, rate: rate, now: now), 1000)
        XCTAssertEqual(SparkCrossChain.sats(usdtAtomic: 1_000_001, rate: rate, now: now), 1001)
        XCTAssertEqual(SparkCrossChain.sats(usdtAtomic: 1, rate: rate, now: now), 1)
        XCTAssertNil(SparkCrossChain.sats(usdtAtomic: 0, rate: rate, now: now))
        XCTAssertNil(SparkCrossChain.sats(usdtAtomic: 1_000_000, rate: rate, now: now.addingTimeInterval(PaykitExchangeRate.maximumAge + 1)))
        XCTAssertNil(SparkCrossChain.sats(usdtAtomic: 1_000_000, rate: nil, now: now))
    }

    func testScalesAssetAmountsToUsdtDecimals() throws {
        let eighteenDecimals = try XCTUnwrap(BInt("1500000000000000001"))
        XCTAssertEqual(SparkCrossChain.usdtAtomic(BInt(1_234_567), decimals: 6), 1_234_567)
        XCTAssertEqual(SparkCrossChain.usdtAtomic(eighteenDecimals, decimals: 18), 1_500_000)
        XCTAssertEqual(SparkCrossChain.usdtAtomic(eighteenDecimals, decimals: 18, roundingUp: true), 1_500_001)
        XCTAssertEqual(SparkCrossChain.usdtAtomic("12", decimals: 4), 1200)
    }

    // MARK: - Quote

    func testMapsAFeesExcludedQuoteToTheReviewValues() throws {
        let quote = try SparkCrossChainQuote(
            prepared: Self.prepared(amountIn: 10000, estimatedOut: 9_950_000, fee: 50000, transferFeeSats: 3),
            destination: .arbitrum,
            usdtAmount: 10_000_000,
            isMaximum: false
        )

        XCTAssertEqual(quote.usdtAmount, 10_000_000)
        XCTAssertEqual(quote.estimatedOut, 9_950_000)
        XCTAssertEqual(quote.fee, 50000)
        XCTAssertEqual(quote.amountInSats, 10000)
        XCTAssertEqual(quote.totalDebitSats, 10003)
        XCTAssertEqual(quote.quoteId, "quote-1")
        XCTAssertEqual(quote.recipient, Self.recipient)
        XCTAssertEqual(quote.expiresAt, Date(timeIntervalSince1970: 1_800_000_000))
        XCTAssertTrue(quote.isFresh(now: Date(timeIntervalSince1970: 1_800_000_000 - 6)))
        XCTAssertFalse(quote.isFresh(now: Date(timeIntervalSince1970: 1_800_000_000 - 5)))
        XCTAssertTrue(quote.matches(
            recipient: Self.recipient.uppercased(), usdtAmount: 10_000_000, destination: .arbitrum, now: Date(timeIntervalSince1970: 0)
        ))
        XCTAssertFalse(quote.matches(recipient: Self.recipient, usdtAmount: 9_000_000, destination: .arbitrum, now: Date(timeIntervalSince1970: 0)))
        XCTAssertFalse(quote.matches(recipient: Self.recipient, usdtAmount: 10_000_000, destination: .base, now: Date(timeIntervalSince1970: 0)))
    }

    func testAMaximumIsWhatTheRecipientIsQuotedPlusTheFee() throws {
        let quote = try SparkCrossChainQuote(
            prepared: Self.prepared(amountIn: 49000, estimatedOut: 48_100_000, fee: 120_000, transferFeeSats: 0, feeMode: .feesIncluded),
            destination: .arbitrum,
            usdtAmount: nil,
            isMaximum: true
        )

        // As a typed amount: the payment with Orchestra's fee, which the recipient gets less that fee.
        XCTAssertEqual(quote.usdtAmount, 48_220_000)
        XCTAssertEqual(quote.estimatedOut, 48_100_000)
        XCTAssertEqual(quote.totalDebitSats, 49000)
        XCTAssertTrue(quote.matches(recipient: Self.recipient, usdtAmount: nil, destination: .arbitrum, now: Date(timeIntervalSince1970: 0)))
    }

    func testRefusesAQuoteOverAnotherNetworksRoute() {
        XCTAssertThrowsError(try SparkCrossChainQuote(
            prepared: Self.prepared(amountIn: 10000, estimatedOut: 9_950_000, fee: 50000, transferFeeSats: 0),
            destination: .base,
            usdtAmount: 10_000_000,
            isMaximum: false
        )) { error in
            XCTAssertEqual(error as? SparkCrossChainError, .routeUnavailable)
        }
    }

    func testRefusesAQuoteThatTakesMoreSatsThanRequested() {
        XCTAssertThrowsError(try SparkCrossChainQuote(
            prepared: Self.prepared(amountIn: 3000, estimatedOut: 1_480_000, fee: 20000, transferFeeSats: 0),
            destination: .arbitrum, usdtAmount: 1_500_000, isMaximum: false, requestedSats: 1500
        )) { error in
            XCTAssertEqual(error as? SparkCrossChainError, .routeUnavailable)
        }
        XCTAssertNoThrow(try SparkCrossChainQuote(
            prepared: Self.prepared(amountIn: 1499, estimatedOut: 1_480_000, fee: 20000, transferFeeSats: 1),
            destination: .arbitrum, usdtAmount: 1_500_000, isMaximum: false, requestedSats: 1500
        ))
        // A transfer fee on top of a deposit of all the sats asked spends more than asked.
        XCTAssertThrowsError(try SparkCrossChainQuote(
            prepared: Self.prepared(amountIn: 1500, estimatedOut: 1_480_000, fee: 20000, transferFeeSats: 1),
            destination: .arbitrum, usdtAmount: 1_500_000, isMaximum: false, requestedSats: 1500
        ))
    }

    func testASpendingDebitFitsOnlyABalanceThatCoversItAndItsTransferFee() throws {
        let quote = try SparkCrossChainQuote(
            prepared: Self.prepared(amountIn: 4349, estimatedOut: 1_930_000, fee: 28319, transferFeeSats: 6),
            destination: .arbitrum, usdtAmount: 1_960_000, isMaximum: false, requestedSats: 4355
        )
        XCTAssertTrue(quote.fitsBalance(4355))
        XCTAssertFalse(quote.fitsBalance(4354), "The Spark transfer fee is debited too")
        XCTAssertFalse(quote.fitsBalance(4293))
    }

    func testRefusesAQuoteThatDeliversFarBelowTheTypedAmount() {
        XCTAssertThrowsError(try SparkCrossChainQuote(
            prepared: Self.prepared(amountIn: 1500, estimatedOut: 600_000, fee: 20000, transferFeeSats: 0),
            destination: .arbitrum, usdtAmount: 1_000_000, isMaximum: false
        )) { error in
            XCTAssertEqual(error as? SparkCrossChainError, .routeUnavailable)
        }
        // Within the fee and 1% slippage.
        XCTAssertNoThrow(try SparkCrossChainQuote(
            prepared: Self.prepared(amountIn: 1500, estimatedOut: 970_000, fee: 20000, transferFeeSats: 0),
            destination: .arbitrum, usdtAmount: 1_000_000, isMaximum: false
        ))
    }

    func testReadsFractionalSecondExpiries() throws {
        let expiry = try XCTUnwrap(SparkCrossChain.expiry("2027-01-15T08:00:00.250Z"))
        XCTAssertEqual(expiry.timeIntervalSince1970, 1_800_000_000.25, accuracy: 0.001)
        XCTAssertNil(SparkCrossChain.expiry("soon"))
    }

    // MARK: - Errors

    func testMapsSdkErrorsToTheUsdtSendCopy() {
        XCTAssertEqual(
            SparkCrossChain.message(for: SdkError.CrossChainAmountOutOfRange(
                reason: "", tooSmall: true, boundAmount: nil, boundUsdCents: 1000, docsUrl: ""
            )),
            t("usdt__deposit_minimum", variables: ["amount": "1000".usdCents])
        )
        XCTAssertEqual(
            SparkCrossChain.message(for: SdkError.CrossChainAmountOutOfRange(
                reason: "", tooSmall: false, boundAmount: nil, boundUsdCents: nil, docsUrl: ""
            )),
            t("usdt__error_bridge_maximum")
        )
        XCTAssertEqual(
            SparkCrossChain.message(for: SdkError.CrossChainRouteUnavailable(reason: "", temporary: true, docsUrl: "")),
            t("usdt__error_bridge_liquidity")
        )
        XCTAssertEqual(
            SparkCrossChain.message(for: SdkError.CrossChainRouteUnavailable(reason: "", temporary: false, docsUrl: "")),
            t("usdt__error_route")
        )
        XCTAssertEqual(SparkCrossChain.message(for: SdkError.CrossChainDisabled(docsUrl: "")), t("usdt__error_route"))
        XCTAssertEqual(SparkCrossChain.message(for: SdkError.InsufficientFunds(tokenIdentifier: nil)), t("usdt__error_balance_spending"))
        XCTAssertEqual(SparkCrossChain.message(for: SdkError.NetworkError("offline")), t("usdt__error_network"))
        XCTAssertEqual(SparkCrossChain.message(for: SparkCrossChainError.quoteExpired), t("usdt__error_quote_refreshed"))
        XCTAssertEqual(SparkCrossChain.message(for: SparkCrossChainError.alreadySending), t("usdt__error_pending"))
    }

    // MARK: - Send safety

    func testSendsEachQuoteOnceAndOneAtATime() {
        var guardian = SparkCrossChainSendGuard()

        XCTAssertTrue(guardian.claim(quoteId: "a"))
        XCTAssertFalse(guardian.claim(quoteId: "b"), "A second send must wait for the first")
        guardian.release(quoteId: "a", mayHaveSent: true)
        XCTAssertFalse(guardian.claim(quoteId: "a"), "A quote that may have been sent is never sent again")
        XCTAssertTrue(guardian.claim(quoteId: "b"))
        guardian.release(quoteId: "b", mayHaveSent: false)
        XCTAssertTrue(guardian.claim(quoteId: "b"), "A quote refused before sending can be sent")
    }

    @MainActor
    func testASendThatThrowsContinuesWithThePaymentSparkLists() async throws {
        let listed = Self.payment(status: .pending)
        var closed = false
        var settlesLater = false

        let payment = try await SparkManager.sendLookingUpOnFailure(
            send: { throw SdkError.NetworkError("timeout") },
            lookup: { listed },
            isCurrent: { true },
            closeUnsent: { closed = true },
            settleLater: { settlesLater = true }
        )

        XCTAssertEqual(payment.id, listed.id)
        XCTAssertFalse(closed)
        XCTAssertFalse(settlesLater)
    }

    @MainActor
    func testASendThatThrowsWithNoListedPaymentFailsKeepsItsJournalAndSettlesLater() async {
        var closed = false
        var settlesLater = false
        do {
            _ = try await SparkManager.sendLookingUpOnFailure(
                send: { throw SdkError.NetworkError("timeout") },
                lookup: { nil },
                isCurrent: { true },
                closeUnsent: { closed = true },
                settleLater: { settlesLater = true }
            )
            XCTFail("Expected the send to fail")
        } catch {
            XCTAssertEqual(error as? SparkCrossChainError, .outcomeUnknown, "An unknown outcome reads as a pending payment")
            XCTAssertEqual(SparkCrossChain.message(for: error), t("usdt__error_pending"))
            XCTAssertFalse(closed)
            XCTAssertTrue(settlesLater)
        }
    }

    func testHoldsOtherPaymentsWhileACrossChainSendIsOpen() async {
        var settled = 0
        var journaled = true

        let inFlight = await SparkCrossChain.hasOpenSend(isSending: true, settle: { settled += 1 }, isJournaled: { journaled })
        XCTAssertTrue(inFlight, "A send in flight is open")
        XCTAssertEqual(settled, 0, "A send in flight is never settled")

        let unsettled = await SparkCrossChain.hasOpenSend(isSending: false, settle: { settled += 1 }, isJournaled: { journaled })
        XCTAssertTrue(unsettled, "A journaled send still unsettled is open")
        XCTAssertEqual(settled, 1)

        let settledNow = await SparkCrossChain.hasOpenSend(isSending: false, settle: { journaled = false }, isJournaled: { journaled })
        XCTAssertFalse(settledNow, "A journal the settle closes no longer holds payments")

        let none = await SparkCrossChain.hasOpenSend(isSending: false, settle: { XCTFail("Nothing to settle") }, isJournaled: { false })
        XCTAssertFalse(none)
    }

    @MainActor
    func testASendRefusedBeforeSendingClosesItsJournalWithoutALookup() async {
        var closed = false
        var lookedUp = false
        do {
            _ = try await SparkManager.sendLookingUpOnFailure(
                send: { throw SdkError.InsufficientFunds(tokenIdentifier: nil) },
                lookup: { lookedUp = true; return nil },
                isCurrent: { true },
                closeUnsent: { closed = true },
                settleLater: { XCTFail("A refused send has nothing to settle") }
            )
            XCTFail("Expected the send to fail")
        } catch {
            XCTAssertTrue(closed)
            XCTAssertFalse(lookedUp)
        }
    }

    @MainActor
    func testASendRefusedForAnExpiredQuoteClosesItsJournalAndQuotesAgain() async {
        var closed = false
        do {
            _ = try await SparkManager.sendLookingUpOnFailure(
                send: { throw SdkError.InvalidInput("Cross-chain quote has expired. Please re-prepare.") },
                quoteExpiresAt: Date().addingTimeInterval(-1),
                lookup: { nil },
                isCurrent: { true },
                closeUnsent: { closed = true },
                settleLater: { XCTFail("A refused send has nothing to settle") }
            )
            XCTFail("Expected the send to fail")
        } catch {
            XCTAssertTrue(closed)
            XCTAssertEqual(error as? SparkCrossChainError, .quoteExpired)
        }
    }

    @MainActor
    func testAnInvalidInputBeforeTheQuoteExpiresKeepsItsJournal() async {
        var lookedUp = false
        var settlesLater = false
        do {
            _ = try await SparkManager.sendLookingUpOnFailure(
                send: { throw SdkError.InvalidInput("transfer refused") },
                quoteExpiresAt: Date().addingTimeInterval(60),
                lookup: { lookedUp = true; return nil },
                isCurrent: { true },
                closeUnsent: { XCTFail("Spark's transfer may have sent it") },
                settleLater: { settlesLater = true }
            )
            XCTFail("Expected the send to fail")
        } catch {
            XCTAssertTrue(lookedUp)
            XCTAssertTrue(settlesLater)
            XCTAssertEqual(error as? SparkCrossChainError, .outcomeUnknown)
        }
    }

    @MainActor
    func testDropsTheOutcomeOfASendWhoseWalletWasWipedMeanwhile() async {
        do {
            _ = try await SparkManager.sendLookingUpOnFailure(
                send: { Self.payment(status: .pending) },
                lookup: { XCTFail("A sent payment needs no lookup"); return nil },
                isCurrent: { false },
                closeUnsent: { XCTFail("The new wallet's journal is never closed") },
                settleLater: { XCTFail("The new wallet never settles the old send") }
            )
            XCTFail("Expected a sent payment to be dropped")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }

        for sendError: Error in [SdkError.NetworkError("timeout"), SdkError.InsufficientFunds(tokenIdentifier: nil)] {
            do {
                _ = try await SparkManager.sendLookingUpOnFailure(
                    send: { throw sendError },
                    lookup: { XCTFail("The new wallet's payments are never searched"); return nil },
                    isCurrent: { false },
                    closeUnsent: { XCTFail("The new wallet's journal is never closed") },
                    settleLater: { XCTFail("The new wallet never settles the old send") }
                )
                XCTFail("Expected the send to fail")
            } catch {
                XCTAssertTrue(error is CancellationError)
            }
        }

        var current = true
        do {
            _ = try await SparkManager.sendLookingUpOnFailure(
                send: { throw SdkError.NetworkError("timeout") },
                lookup: { current = false; return Self.payment(status: .pending) },
                isCurrent: { current },
                closeUnsent: { XCTFail("The new wallet's journal is never closed") },
                settleLater: { XCTFail("The new wallet never settles the old send") }
            )
            XCTFail("Expected a payment found after a wipe to be dropped")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
    }

    func testClosesAnUnlistedAttemptOnlyAfterACompletedSyncPastTheExpiry() {
        let attempt = SparkCrossChainAttempt(quoteId: "quote-1", recipient: Self.recipient, amountSats: 10000, startedAt: 100, earlierPaymentIds: [])
        let expired = 100 + SparkCrossChainAttempt.expirySecs

        guard case .record = SparkCrossChain.settlement(of: attempt, in: [Self.payment(status: .pending)], allowClear: false, now: 0) else {
            return XCTFail("A listed send is recorded")
        }
        guard case .wait = SparkCrossChain.settlement(of: attempt, in: [], allowClear: false, now: expired) else {
            return XCTFail("A sync that may not have reached Spark never closes it")
        }
        guard case .wait = SparkCrossChain.settlement(of: attempt, in: [], allowClear: true, now: expired - 1) else {
            return XCTFail("Spark may not list it yet before the expiry")
        }
        guard case .closeUnsent = SparkCrossChain.settlement(of: attempt, in: [], allowClear: true, now: expired) else {
            return XCTFail("Expected the attempt to close as never sent")
        }
    }

    func testClosesAnUnlistedAttemptOnlyFromAListReadAfterASyncPastItsGraceEnd() async {
        let attempt = SparkCrossChainAttempt(quoteId: "quote-1", recipient: Self.recipient, amountSats: 10000, startedAt: 100, earlierPaymentIds: [])
        let graceEnd = 100 + SparkCrossChainAttempt.expirySecs
        var calls: [String] = []
        var syncedAfter: [UInt64] = []

        let closed = await SparkCrossChain.settle(
            attempt, now: graceEnd,
            hasSynced: { calls.append("sync"); syncedAfter.append($0); return true },
            listSends: { calls.append("list"); return [] }
        )
        guard case .closeUnsent = closed else { return XCTFail("Expected the attempt to close as never sent") }
        XCTAssertEqual(calls, ["sync", "list"], "The sync is checked before the list is read")
        XCTAssertEqual(syncedAfter, [graceEnd], "Only a sync started past the grace end counts")

        guard case .wait = await SparkCrossChain.settle(attempt, now: graceEnd, hasSynced: { _ in false }, listSends: { [] }) else {
            return XCTFail("No sync past the grace end keeps it open")
        }
        guard case .wait = await SparkCrossChain.settle(
            attempt, now: graceEnd - 1, hasSynced: { _ in XCTFail("No sync counts before the grace end"); return true }, listSends: { [] }
        ) else {
            return XCTFail("The send call may still run before the grace end")
        }
        guard case .record = await SparkCrossChain.settle(
            attempt, now: graceEnd, hasSynced: { _ in true }, listSends: { [Self.payment(status: .pending)] }
        ) else {
            return XCTFail("A listed send is recorded")
        }
        guard case .record = await SparkCrossChain.settle(
            attempt, now: 100, hasSynced: { _ in false }, listSends: { [Self.payment(status: .pending)] }
        ) else {
            return XCTFail("A listed send is recorded without a sync")
        }
        let unread = await SparkCrossChain.settle(attempt, now: graceEnd, hasSynced: { _ in true }, listSends: { nil })
        XCTAssertNil(unread, "An unread list settles nothing")
    }

    func testAnUntaggedDepositUnderTheAttemptsIdSettlesAsSentAndHoldsItsRecipientOnce() {
        var attempt = SparkCrossChainAttempt(
            quoteId: "quote-1", recipient: Self.recipient, amountSats: 10000, startedAt: 100, earlierPaymentIds: ["old"]
        )
        attempt.paymentId = "8f0c1d2e-0000-4000-8000-000000000001"
        // The app was killed after Spark's deposit and before Orchestra's order was saved on it.
        let deposit = Payment(
            id: "8f0c1d2e-0000-4000-8000-000000000001", paymentType: .send, status: .completed, amount: 10000, fees: 3,
            timestamp: 1_700_000_000, method: .spark,
            details: .spark(invoiceDetails: nil, htlcDetails: nil, conversionInfo: nil), conversionDetails: nil
        )

        let settlement = SparkCrossChain.settlement(
            of: attempt, in: [deposit], allowClear: true, now: 100 + SparkCrossChainAttempt.expirySecs + 1
        )

        guard case let .record(payment) = settlement else { return XCTFail("An untagged deposit must not close the journal as unsent") }
        XCTAssertEqual(payment.id, deposit.id)
        XCTAssertTrue(SparkCrossChain.mayHaveDelivered(payment))
        var hold = SparkCrossChainSettledHold()
        hold.hold(recipient: attempt.recipient, paymentId: payment.id)
        XCTAssertTrue(hold.consume(recipient: Self.recipient))
        XCTAssertFalse(hold.consume(recipient: Self.recipient))
    }

    func testShowingAnEarlierSendsOutcomeKeepsTheHoldALaterSendSet() {
        var hold = SparkCrossChainSettledHold()
        hold.hold(recipient: Self.recipient, paymentId: "first")
        // A retry was refused once, then sent with its outcome unknown, and a settle held the recipient for it.
        XCTAssertTrue(hold.consume(recipient: Self.recipient))
        hold.hold(recipient: Self.recipient, paymentId: "second")

        // The first send's result screen shows only now, which leaves the second send's hold.
        hold.release(recipient: Self.recipient.uppercased(), paymentId: "first")
        XCTAssertEqual(hold.paymentIds, [Self.recipient.lowercased(): "second"])

        hold.release(recipient: Self.recipient, paymentId: "second")
        XCTAssertFalse(hold.consume(recipient: Self.recipient))
    }

    func testHoldsEachRecipientOnceAcrossARelaunch() throws {
        let other = "0x2222222222222222222222222222222222222222"
        var hold = SparkCrossChainSettledHold()
        hold.hold(recipient: Self.recipient, paymentId: "a")
        hold.hold(recipient: other, paymentId: "b")

        // A relaunch reads the hold back from storage, so both recipients are still held.
        var restored = try JSONDecoder().decode(SparkCrossChainSettledHold.self, from: JSONEncoder().encode(hold))
        XCTAssertTrue(restored.consume(recipient: Self.recipient.uppercased()))
        XCTAssertTrue(restored.consume(recipient: other))
        XCTAssertFalse(restored.consume(recipient: Self.recipient))
    }

    func testASettledUsdtRowNeverGoesBackToPending() {
        let uri = SparkCrossChain.paymentURI(recipient: Self.recipient, destination: .arbitrum)
        XCTAssertTrue(ActivityService.keepsUsdtSendStatus(existing: .failed, update: .pending, invoice: uri))
        XCTAssertTrue(ActivityService.keepsUsdtSendStatus(existing: .succeeded, update: .pending, invoice: uri))
        XCTAssertFalse(ActivityService.keepsUsdtSendStatus(existing: .pending, update: .failed, invoice: uri))
        // A Lightning payment may retry after a failure.
        XCTAssertFalse(ActivityService.keepsUsdtSendStatus(existing: .failed, update: .pending, invoice: "lnbc1"))
    }

    func testAPendingUsdtSendToTheRecipientHoldsSpending() {
        func transfer(_ status: UsdtTransferStatus, incoming: Bool = false, recipient: String = Self.recipient) -> UsdtTransfer {
            UsdtTransfer(
                sender: nil, id: "t", txHash: nil, userOperationHash: nil, bridgeGuid: nil, orchestra: nil, recipient: recipient,
                destination: .arbitrum, amount: 1, receivedAmount: 0, fee: nil, isIncoming: incoming, status: status, timestamp: 1
            )
        }
        XCTAssertTrue(UsdtWalletManager.hasPendingSend(to: Self.recipient.uppercased(), in: [transfer(.pending)]))
        XCTAssertTrue(UsdtWalletManager.hasPendingSend(to: Self.recipient, in: [transfer(.bridging)]))
        XCTAssertTrue(UsdtWalletManager.hasPendingSend(to: Self.recipient, in: [transfer(.bridgeNeedsAttention)]))
        XCTAssertFalse(UsdtWalletManager.hasPendingSend(to: Self.recipient, in: [transfer(.confirmed), transfer(.failed)]))
        XCTAssertFalse(UsdtWalletManager.hasPendingSend(to: Self.recipient, in: [transfer(.pending, incoming: true)]))
        XCTAssertFalse(UsdtWalletManager.hasPendingSend(
            to: Self.recipient,
            in: [transfer(.pending, recipient: "0x2222222222222222222222222222222222222222")]
        ))
    }

    func testAKeyedJournalFindsOnlyItsOwnPayment() {
        var attempt = SparkCrossChainAttempt(quoteId: "quote-1", recipient: Self.recipient, amountSats: 10000, startedAt: 100, earlierPaymentIds: [])
        attempt.paymentId = "8f0c1d2e-0000-4000-8000-000000000001"

        // Another order to the same recipient for the same quote and amount is not this send.
        XCTAssertNil(SparkCrossChain.matchingSend(attempt, in: [Self.payment(status: .completed)]))
    }

    func testSavesAnUntaggedDepositFromItsJournal() {
        var attempt = SparkCrossChainAttempt(quoteId: "quote-1", recipient: Self.recipient, amountSats: 10000, startedAt: 100, earlierPaymentIds: [])
        attempt.paymentId = "8f0c1d2e-0000-4000-8000-000000000001"
        attempt.invoice = SparkCrossChain.paymentURI(recipient: Self.recipient, destination: .arbitrum)
        let deposit = Payment(
            id: "8f0c1d2e-0000-4000-8000-000000000001", paymentType: .send, status: .completed, amount: 10000, fees: 3,
            timestamp: 1_700_000_000, method: .spark,
            details: .spark(invoiceDetails: nil, htlcDetails: nil, conversionInfo: nil), conversionDetails: nil
        )

        let saved = SparkManager.crossChainActivityPayment(deposit, attempt: attempt)

        XCTAssertEqual(saved.id, deposit.id)
        XCTAssertEqual(saved.amountMsat, 10_000_000)
        XCTAssertEqual(saved.feePaidMsat, 3000)
        XCTAssertEqual(saved.status, .pending, "Its delivery is unknown without Orchestra's order")
        XCTAssertTrue(SparkCrossChain.isRecordedFinal(deposit))
        guard case let .bolt11(_, _, _, _, bolt11) = saved.kind else { return XCTFail("Saved as a Lightning payment") }
        XCTAssertEqual(bolt11, "ethereum:0xfd086bc7cd5c481dcc9c85ebe478a1c0b69fcbb9@42161/transfer?address=\(Self.recipient)")
    }

    func testAFailedUntaggedDepositIsSavedAsFailed() {
        let attempt = SparkCrossChainAttempt(quoteId: "quote-1", recipient: Self.recipient, amountSats: 10000, startedAt: 100, earlierPaymentIds: [])
        let deposit = Payment(
            id: "8f0c1d2e-0000-4000-8000-000000000001", paymentType: .send, status: .failed, amount: 10000, fees: 3,
            timestamp: 1_700_000_000, method: .spark,
            details: .spark(invoiceDetails: nil, htlcDetails: nil, conversionInfo: nil), conversionDetails: nil
        )

        XCTAssertEqual(SparkManager.crossChainActivityPayment(deposit, attempt: attempt).status, .failed)
    }

    func testAnUntaggedDepositStillPendingIsNotFinal() {
        let deposit = Payment(
            id: "8f0c1d2e-0000-4000-8000-000000000001", paymentType: .send, status: .pending, amount: 10000, fees: 3,
            timestamp: 1_700_000_000, method: .spark,
            details: .spark(invoiceDetails: nil, htlcDetails: nil, conversionInfo: nil), conversionDetails: nil
        )

        XCTAssertFalse(SparkCrossChain.isRecordedFinal(deposit), "Its journal stays until the row can be saved as final")
    }

    func testFindsTheAttemptsOwnSendAmongSparksPayments() {
        let attempt = SparkCrossChainAttempt(
            quoteId: "quote-1", recipient: Self.recipient.uppercased(), amountSats: 10000, startedAt: 100, earlierPaymentIds: ["old"]
        )
        let earlier = Self.payment(id: "old", status: .completed)
        let otherRecipient = Self.payment(id: "other", status: .pending, recipient: "0x2222222222222222222222222222222222222222")
        let own = Self.payment(id: "own", status: .pending)

        XCTAssertEqual(SparkCrossChain.matchingSend(attempt, in: [earlier, otherRecipient, own])?.id, "own")
        XCTAssertNil(SparkCrossChain.matchingSend(attempt, in: [earlier, otherRecipient]))
        var known = attempt
        known.paymentId = "old"
        XCTAssertEqual(SparkCrossChain.matchingSend(known, in: [earlier, own])?.id, "old")
    }

    // MARK: - Send sheet

    func testShowsASpendingPaymentInTheUsdtSendSheetsStates() {
        XCTAssertEqual(UsdtSendView.transferStatus(of: Self.payment(status: .pending)), .bridging)
        XCTAssertEqual(UsdtSendView.transferStatus(of: Self.payment(status: .completed)), .bridging, "Delivery is still pending")
        XCTAssertEqual(UsdtSendView.transferStatus(of: Self.payment(status: .completed, conversion: .completed)), .confirmed)
        XCTAssertEqual(UsdtSendView.transferStatus(of: Self.payment(status: .completed, conversion: .refundNeeded)), .bridgeNeedsAttention)
        XCTAssertEqual(UsdtSendView.transferStatus(of: Self.payment(status: .completed, conversion: .refunded)), .bridgeRefunded)
        XCTAssertEqual(UsdtSendView.transferStatus(of: Self.payment(status: .completed, conversion: .failed)), .failed)
        XCTAssertEqual(UsdtSendView.transferStatus(of: Self.payment(status: .failed)), .failed)
    }

    func testWarnsAboutASpendingPaymentAsTheRegularSpendingSendDoes() {
        XCTAssertEqual(
            UsdtSendView.spendingWarnings(
                debitSats: 10000, spendingBalanceSats: 100_000, warnsOver100: true, feeUsdt: 100_000, amountUsdt: 10_000_000
            ),
            []
        )
        XCTAssertEqual(
            UsdtSendView.spendingWarnings(
                debitSats: 60000, spendingBalanceSats: 100_000, warnsOver100: true, feeUsdt: 60_000_000, amountUsdt: 100_000_001
            ),
            ["wallet__send_dialog2", "wallet__send_dialog1", "wallet__send_dialog4", "wallet__send_dialog3"]
        )
    }

    func testWarnsAboutASpendingPaymentOverHalfTheBalanceWithItsTransferFee() throws {
        let quote = { (transferFeeSats: UInt64) in
            try SparkCrossChainQuote(
                prepared: Self.prepared(amountIn: 50000, estimatedOut: 9_950_000, fee: 50000, transferFeeSats: transferFeeSats),
                destination: .arbitrum, usdtAmount: 10_000_000, isMaximum: false
            )
        }

        XCTAssertEqual(try UsdtSendView.spendingWarnings(quote(0), spendingBalanceSats: 100_000, warnsOver100: true), [])
        XCTAssertEqual(
            try UsdtSendView.spendingWarnings(quote(1), spendingBalanceSats: 100_000, warnsOver100: true), ["wallet__send_dialog2"],
            "Half the balance plus the transfer fee is over half"
        )
    }

    func testMaximumAndTheSameAmountTypedShowAndWarnAlike() throws {
        let prepared = Self.prepared(amountIn: 50000, estimatedOut: 4_000_000, fee: 4_000_000, transferFeeSats: 0, feeMode: .feesIncluded)
        let maximum = try SparkCrossChainQuote(prepared: prepared, destination: .arbitrum, usdtAmount: nil, isMaximum: true)
        let typed = try SparkCrossChainQuote(prepared: prepared, destination: .arbitrum, usdtAmount: 8_000_000, isMaximum: false)

        XCTAssertEqual(maximum.usdtAmount, typed.usdtAmount)
        XCTAssertEqual(
            UsdtSendView.spendingWarnings(maximum, spendingBalanceSats: 200_000, warnsOver100: true),
            UsdtSendView.spendingWarnings(typed, spendingBalanceSats: 200_000, warnsOver100: true)
        )
        XCTAssertEqual(UsdtSendView.spendingWarnings(maximum, spendingBalanceSats: 200_000, warnsOver100: true), [])
    }

    func testWarnsAboutASpendingPaymentOver100InUsdtWithoutARate() {
        let warnings = { (warnsOver100: Bool, amount: UInt64) in
            UsdtSendView.spendingWarnings(
                debitSats: 1000, spendingBalanceSats: 100_000, warnsOver100: warnsOver100, feeUsdt: 0, amountUsdt: amount
            )
        }

        XCTAssertEqual(warnings(true, 100_000_001), ["wallet__send_dialog1"], "Over $100 warns")
        XCTAssertEqual(warnings(true, 100_000_000), [], "Exactly $100 does not")
        XCTAssertEqual(warnings(false, 200_000_000), [], "Not with the setting off")
    }

    func testWarnsAboutASpendingPaymentsFeeInUsdtWithoutARate() {
        let warnings = { (fee: UInt64, amount: UInt64) in
            UsdtSendView.spendingWarnings(
                debitSats: 1000, spendingBalanceSats: 100_000, warnsOver100: true, feeUsdt: fee, amountUsdt: amount
            )
        }

        XCTAssertEqual(warnings(10_000_001, 100_000_000), ["wallet__send_dialog4"], "A fee over $10 warns")
        XCTAssertEqual(warnings(10_000_000, 100_000_000), [], "A fee of exactly $10 does not")
        XCTAssertEqual(warnings(500_001, 1_000_000), ["wallet__send_dialog3"], "A fee over half the amount warns")
        XCTAssertEqual(warnings(500_000, 1_000_000), [], "A fee of half the amount does not")
        XCTAssertEqual(warnings(0, 0), [], "No fee never warns")
    }

    // MARK: - Activity

    func testRecordsTheOrderAndUpdatesItOnceDelivered() throws {
        let pending = try XCTUnwrap(SparkCrossChain.record(of: Self.payment(status: .pending), sourcePubkey: "02abc"))

        XCTAssertEqual(pending, SparkCrossChainRecord(
            provider: "orchestra",
            orderId: "order-1",
            quoteId: "quote-1",
            sourcePubkey: "02abc",
            chain: "arbitrum",
            chainId: "42161",
            asset: "USDT0",
            assetDecimals: 6,
            assetContract: Self.usdt0,
            recipient: Self.recipient,
            estimatedAmount: "9950000",
            deliveredAmount: nil,
            txHash: nil,
            status: .pending
        ))
        XCTAssertEqual(pending.receivedUsdt?.amount, 9_950_000)
        XCTAssertEqual(pending.receivedUsdt?.isEstimate, true)
        XCTAssertEqual(pending.destination, .arbitrum)

        let delivered = try XCTUnwrap(SparkCrossChain.record(
            of: Self.payment(status: .completed, conversion: .completed, delivered: 9_961_000, txHash: "0xdead"),
            sourcePubkey: "02abc"
        ))

        XCTAssertEqual(delivered.status, .completed)
        XCTAssertEqual(delivered.deliveredAmount, "9961000")
        XCTAssertEqual(delivered.txHash, "0xdead")
        XCTAssertEqual(delivered.receivedUsdt?.amount, 9_961_000)
        XCTAssertEqual(delivered.receivedUsdt?.isEstimate, false)
    }

    func testSavesACrossChainSendAsASentLightningPayment() throws {
        let payment = Self.payment(status: .completed, conversion: .completed, delivered: 9_961_000, txHash: "0xdead")
        let record = try XCTUnwrap(SparkCrossChain.record(of: payment, sourcePubkey: nil))

        let saved = SparkManager.crossChainActivityPayment(payment, record: record)

        XCTAssertEqual(saved.id, "spark-payment")
        XCTAssertEqual(saved.direction, .outbound)
        XCTAssertEqual(saved.status, .succeeded)
        XCTAssertEqual(saved.amountMsat, 10000 * 1000)
        XCTAssertEqual(saved.feePaidMsat, 3 * 1000)
        XCTAssertEqual(saved.latestUpdateTimestamp, 1_700_000_000)
        guard case let .bolt11(hash, preimage, _, description, bolt11) = saved.kind else { return XCTFail("Expected a bolt11 kind") }
        XCTAssertEqual(hash, "spark-payment")
        XCTAssertNil(preimage)
        XCTAssertEqual(description, "")
        XCTAssertEqual(bolt11, "ethereum:\(Self.usdt0)@42161/transfer?address=\(Self.recipient)")
    }

    func testWritesTheActivityLinkAsAnErc681TokenTransfer() {
        XCTAssertEqual(
            SparkCrossChain.paymentURI(recipient: Self.recipient, chainId: "42161", contract: Self.usdt0),
            "ethereum:0xFd086bC7CD5C481DCC9C85ebE478A1C0b69FCbb9@42161/transfer?address=0x1111111111111111111111111111111111111111"
        )
        XCTAssertEqual(SparkCrossChain.paymentURI(recipient: Self.recipient, chainId: "42161", contract: nil), "ethereum:\(Self.recipient)@42161")
    }

    func testShowsACrossChainSendAsSentOnlyOnceDeliveredAndAsFailedWhenItsOrderFailsOrIsRefunded() throws {
        let status = { (payment: BreezSdkSpark.Payment) throws -> LDKNode.PaymentStatus in
            let record = try XCTUnwrap(SparkCrossChain.record(of: payment, sourcePubkey: nil))
            return SparkManager.crossChainActivityPayment(payment, record: record).status
        }

        XCTAssertEqual(try status(Self.payment(status: .completed, conversion: .pending)), .pending)
        XCTAssertEqual(try status(Self.payment(status: .completed, conversion: .completed)), .succeeded)
        XCTAssertEqual(try status(Self.payment(status: .pending, conversion: .completed)), .pending)
        XCTAssertEqual(try status(Self.payment(status: .completed, conversion: .refunded)), .failed)
        XCTAssertEqual(try status(Self.payment(status: .completed, conversion: .failed)), .failed)
        XCTAssertEqual(try status(Self.payment(status: .failed, conversion: .pending)), .failed)
    }

    func testFollowsAnOrderUntilItsDeliveryOrRefundEnds() {
        XCTAssertTrue(SparkCrossChainStatus.pending.isOpen)
        XCTAssertTrue(SparkCrossChainStatus.refundNeeded.isOpen, "An order waiting for its refund still changes to refunded")
        XCTAssertFalse(SparkCrossChainStatus.completed.isOpen)
        XCTAssertFalse(SparkCrossChainStatus.failed.isOpen)
        XCTAssertFalse(SparkCrossChainStatus.refunded.isOpen)
    }

    func testHoldsTheNextPaymentToAnUnknownSendsRecipientOnceItIsListed() async {
        let attempt = SparkCrossChainAttempt(quoteId: "quote-1", recipient: Self.recipient, amountSats: 10000, startedAt: 100, earlierPaymentIds: [])
        var hold = SparkCrossChainSettledHold()

        // The send's outcome was unknown; a later settle finds it listed.
        let settlement = await SparkCrossChain.settle(attempt, now: 200, hasSynced: { _ in false }, listSends: { [Self.payment(status: .pending)] })
        guard case let .record(listed) = settlement else { return XCTFail("Expected the listed send to settle") }
        hold.hold(recipient: attempt.recipient, paymentId: listed.id)

        XCTAssertFalse(hold.consume(recipient: "0x2222222222222222222222222222222222222222"), "Another recipient isn't held")
        XCTAssertTrue(hold.consume(recipient: Self.recipient.uppercased()), "The next payment to the recipient is refused")
        XCTAssertFalse(hold.consume(recipient: Self.recipient), "The one after goes out")

        // A listed send that failed, or whose order failed or was refunded, paid nobody, so it holds nothing.
        XCTAssertTrue(SparkCrossChain.mayHaveDelivered(Self.payment(status: .pending)))
        XCTAssertTrue(SparkCrossChain.mayHaveDelivered(Self.payment(status: .completed, conversion: .completed)))
        XCTAssertTrue(SparkCrossChain.mayHaveDelivered(Self.payment(status: .completed, conversion: .refundNeeded)))
        XCTAssertFalse(SparkCrossChain.mayHaveDelivered(Self.payment(status: .failed)))
        XCTAssertFalse(SparkCrossChain.mayHaveDelivered(Self.payment(status: .completed, conversion: .failed)))
        XCTAssertFalse(SparkCrossChain.mayHaveDelivered(Self.payment(status: .completed, conversion: .refunded)))
    }

    func testKeepsASettledOrderOverAnOlderPendingRead() throws {
        let pending = try XCTUnwrap(SparkCrossChain.record(of: Self.payment(status: .pending), sourcePubkey: nil))
        let delivered = try XCTUnwrap(SparkCrossChain.record(of: Self.payment(status: .completed, conversion: .completed), sourcePubkey: nil))
        let needsAttention = try XCTUnwrap(SparkCrossChain.record(of: Self.payment(status: .completed, conversion: .refundNeeded), sourcePubkey: nil))

        XCTAssertEqual(SparkCrossChain.latest(nil, fetched: pending), pending)
        XCTAssertEqual(SparkCrossChain.latest(pending, fetched: delivered), delivered)
        XCTAssertEqual(SparkCrossChain.latest(delivered, fetched: pending), delivered, "A late pending read never replaces a delivered order")
        XCTAssertEqual(SparkCrossChain.latest(needsAttention, fetched: pending), pending, "An order needing attention can still move on")
        let backedUp = try XCTUnwrap(SparkCrossChain.record(
            of: Self.payment(status: .completed, conversion: .completed, delivered: 9_800_000, txHash: "0xabc"),
            sourcePubkey: nil
        ))
        XCTAssertEqual(SparkCrossChain.latest(backedUp, fetched: delivered), backedUp, "A settled read never drops the delivery shown")
        XCTAssertEqual(SparkCrossChain.latest(delivered, fetched: backedUp), backedUp)

        let bridging = Self.payment(status: .completed)
        let confirmed = Self.payment(status: .completed, conversion: .completed)
        let refunded = Self.payment(status: .completed, conversion: .refunded)
        XCTAssertEqual(UsdtSendView.transferStatus(of: UsdtSendView.latestPayment(bridging, fetched: confirmed)), .confirmed)
        XCTAssertEqual(UsdtSendView.transferStatus(of: UsdtSendView.latestPayment(confirmed, fetched: bridging)), .confirmed)
        XCTAssertEqual(UsdtSendView.transferStatus(of: UsdtSendView.latestPayment(refunded, fetched: bridging)), .bridgeRefunded)
        XCTAssertEqual(UsdtSendView.transferStatus(of: UsdtSendView.latestPayment(nil, fetched: bridging)), .bridging)
    }

    func testStoresOrchestrasRecordOnTheActivityAndKeepsASettledOne() throws {
        let pending = try XCTUnwrap(SparkCrossChain.record(of: Self.payment(status: .pending), sourcePubkey: "02ab"))
        let delivered = try XCTUnwrap(SparkCrossChain.record(of: Self.payment(status: .completed, conversion: .completed), sourcePubkey: nil))

        // The record goes into bitkit-core's type and back unchanged.
        XCTAssertEqual(SparkCrossChainRecord(pending.transfer), pending)
        XCTAssertEqual(SparkCrossChainRecord(delivered.transfer), delivered)

        // A write without a record keeps the stored one, as a later Lightning update of the row does.
        XCTAssertEqual(ActivityService.storedCrossChain(nil, over: pending.transfer).map(SparkCrossChainRecord.init), pending)
        XCTAssertNil(ActivityService.storedCrossChain(nil, over: nil))
        XCTAssertEqual(ActivityService.storedCrossChain(pending.transfer, over: nil).map(SparkCrossChainRecord.init), pending)

        // The delivery replaces the pending record and keeps its source key, which the later read lacks.
        let stored = try XCTUnwrap(ActivityService.storedCrossChain(delivered.transfer, over: pending.transfer))
        XCTAssertEqual(stored.status, .completed)
        XCTAssertEqual(stored.sourcePubkey, "02ab")

        // An older pending read never takes a settled delivery back.
        XCTAssertEqual(
            ActivityService.storedCrossChain(pending.transfer, over: stored).map(SparkCrossChainRecord.init),
            SparkCrossChainRecord(stored)
        )
    }

    func testKeepsTheSendJournalInAFileUntilItCloses() throws {
        let earlier = SparkManager.pendingCrossChainSend
        defer { SparkManager.pendingCrossChainSend = earlier }
        let attempt = SparkCrossChainAttempt(quoteId: "quote-1", recipient: Self.recipient, amountSats: 10000, startedAt: 100, earlierPaymentIds: [])

        try SparkManager.writePendingCrossChainSend(attempt)
        XCTAssertEqual(SparkManager.pendingCrossChainSend?.quoteId, "quote-1")

        SparkManager.pendingCrossChainSend = nil
        XCTAssertNil(SparkManager.pendingCrossChainSend)
    }

    func testAPaymentUsdtCantQuoteGoesOnFromSpendingUnlessUsdtWasPicked() {
        let tooLittleUsdt = UsdtError.InsufficientBalance
        XCTAssertTrue(UsdtSendView.fallsBackToSpending(tooLittleUsdt, offersSpending: true, isSourcePicked: false))
        XCTAssertFalse(
            UsdtSendView.fallsBackToSpending(tooLittleUsdt, offersSpending: true, isSourcePicked: true),
            "A USDT the user picked keeps its error"
        )
        XCTAssertFalse(UsdtSendView.fallsBackToSpending(tooLittleUsdt, offersSpending: false, isSourcePicked: false), "Only where Spending can pay")
        XCTAssertFalse(UsdtSendView.fallsBackToSpending(UsdtWalletError.selfSend, offersSpending: true, isSourcePicked: false))
        XCTAssertFalse(UsdtSendView.fallsBackToSpending(CancellationError(), offersSpending: true, isSourcePicked: false))
    }

    func testAPaymentToTheOwnAddressNeverGoesOnFromSpendingWhateverUsdtFailedWith() {
        XCTAssertFalse(
            UsdtSendView.fallsBackToSpending(
                UsdtError.RateLimited, offersSpending: true, isSourcePicked: false,
                recipient: " \(Self.recipient.uppercased()) ", ownAddress: Self.recipient
            ),
            "A rate limit comes before USDT's own-address check"
        )
        XCTAssertTrue(
            UsdtSendView.fallsBackToSpending(
                UsdtError.RateLimited, offersSpending: true, isSourcePicked: false,
                recipient: Self.recipient, ownAddress: "0x2222222222222222222222222222222222222222"
            )
        )
    }

    func testSyncsBeforeSettlingOnlyAnAttemptPastItsGraceEndWithNoSyncAfterIt() async {
        let attempt = SparkCrossChainAttempt(quoteId: "quote-1", recipient: Self.recipient, amountSats: 10000, startedAt: 100, earlierPaymentIds: [])
        let graceEnd = 100 + SparkCrossChainAttempt.expirySecs
        var asked: [UInt64] = []

        let syncs = await SparkCrossChain.syncsBeforeSettling(attempt, now: graceEnd, hasSynced: { asked.append($0); return false })
        XCTAssertTrue(syncs)
        XCTAssertEqual(asked, [graceEnd])
        let syncedAlready = await SparkCrossChain.syncsBeforeSettling(attempt, now: graceEnd, hasSynced: { _ in true })
        XCTAssertFalse(syncedAlready, "A sync past the grace end settles it already")
        let early = await SparkCrossChain.syncsBeforeSettling(
            attempt, now: graceEnd - 1, hasSynced: { _ in XCTFail("No sync counts before the grace end"); return false }
        )
        XCTAssertFalse(early, "Before the grace end a sync can't close it")
    }

    func testSkipsPaymentsThatAreNotCrossChain() {
        let transfer = Payment(
            id: "transfer", paymentType: .send, status: .completed, amount: 1000, fees: 0, timestamp: 1, method: .spark,
            details: .spark(invoiceDetails: nil, htlcDetails: nil, conversionInfo: nil), conversionDetails: nil
        )

        XCTAssertNil(SparkCrossChain.record(of: transfer, sourcePubkey: nil))
        XCTAssertNil(transfer.orchestraOrder)
    }

    // MARK: - Fixtures

    private static func route(
        provider: CrossChainProvider = .orchestra,
        chain: String = "arbitrum",
        chainId: String?,
        contract: String?,
        asset: String = "USDT0",
        acceptedAssets: [SparkAsset] = [.bitcoin]
    ) -> CrossChainRoutePair {
        CrossChainRoutePair(
            provider: provider,
            chain: chain,
            chainId: chainId,
            asset: asset,
            contractAddress: contract,
            decimals: 6,
            exactOutEligible: false,
            acceptedAssets: acceptedAssets.map { CrossChainAcceptedAsset(asset: $0, limits: nil) },
            deliveryMethods: [.spark]
        )
    }

    static func prepared(
        amountIn: UInt64,
        estimatedOut: UInt64,
        fee: UInt64,
        transferFeeSats: UInt64,
        feeMode: CrossChainFeeMode = .feesExcluded,
        expiresAt: String = "2027-01-15T08:00:00Z"
    ) -> PrepareSendPaymentResponse {
        PrepareSendPaymentResponse(
            paymentMethod: .crossChainAddress(
                route: route(chainId: "42161", contract: usdt0),
                recipientAddress: recipient,
                amountIn: BInt(Int(amountIn)),
                assetAmountIn: BInt(Int(amountIn)),
                estimatedOut: BInt(Int(estimatedOut)),
                feeAmount: BInt(Int(fee)),
                serviceFeeAmount: 0,
                serviceFeeAsset: nil,
                serviceFeeAssetDecimals: nil,
                sourceTransferFeeSats: transferFeeSats,
                feeMode: feeMode,
                expiresAt: expiresAt,
                providerContext: .orchestra(quoteId: "quote-1", depositAddress: "spark1deposit", depositAmount: BInt(Int(amountIn)))
            ),
            amount: BInt(Int(amountIn)),
            tokenIdentifier: nil,
            conversionEstimate: nil,
            feePolicy: feeMode == .feesIncluded ? .feesIncluded : .feesExcluded
        )
    }

    static func payment(
        id: String = "spark-payment",
        status: BreezSdkSpark.PaymentStatus,
        recipient: String = recipient,
        conversion: ConversionStatus = .pending,
        delivered: Int? = nil,
        txHash: String? = nil
    ) -> BreezSdkSpark.Payment {
        Payment(
            id: id,
            paymentType: .send,
            status: status,
            amount: 10000,
            fees: 3,
            timestamp: 1_700_000_000,
            method: .spark,
            details: .spark(invoiceDetails: nil, htlcDetails: nil, conversionInfo: .orchestra(
                orderId: "order-1",
                quoteId: "quote-1",
                readToken: "secret-read-token",
                chain: "arbitrum",
                chainId: "42161",
                asset: "USDT0",
                recipientAddress: recipient,
                assetAmountIn: nil,
                estimatedOut: 9_950_000,
                deliveredAmount: delivered.map { BInt($0) },
                externalTxHash: txHash,
                status: conversion,
                feeAmount: 50000,
                serviceFeeAmount: nil,
                serviceFeeAsset: nil,
                serviceFeeAssetDecimals: nil,
                assetDecimals: 6,
                assetContract: usdt0
            )),
            conversionDetails: nil
        )
    }
}
