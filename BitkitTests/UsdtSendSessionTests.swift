@testable import Bitkit
import BitkitCore
import SwiftUI
import XCTest

@MainActor
final class UsdtSendSessionTests: XCTestCase {
    private nonisolated static let recipient = "0x1111111111111111111111111111111111111111"

    // MARK: - From the USDT balance

    func testTheUsdtBalancePaysOnceForAnOpeningOfTheSendSheet() async throws {
        try XCTSkipUnless(Env.isUsdtEnabled)
        let wallet = SendingUsdtWallet(noPointer: .init())
        let manager = manager(for: wallet)
        let session = UsdtSendSession()
        wallet.holdsFirstSend = true
        let first = Task { try await manager.send(quote("first"), sendID: session.id) }
        await eventually("the first payment is being sent") { wallet.sentQuoteIds == ["first"] }

        await assertPending { try await manager.send(self.quote("while-sending"), sendID: session.id) }
        wallet.holdsFirstSend = false
        try await first.value
        await assertPending { try await manager.send(self.quote("after-sending"), sendID: session.id) }
        XCTAssertEqual(wallet.sentQuoteIds, ["first"])

        try await manager.send(quote("another-opening"), sendID: UsdtSendSession().id)
        XCTAssertEqual(wallet.sentQuoteIds, ["first", "another-opening"], "The same amount to the same person is a new payment")
    }

    /// The servers limit the requests, so who asks again and again waits no longer for each answer.
    func testAPendingTransferIsAskedForOnceOrForAsLongAsWanted() async throws {
        try XCTSkipUnless(Env.isUsdtEnabled)
        let wallet = SendingUsdtWallet(noPointer: .init())
        let manager = manager(for: wallet)

        await manager.waitForTransfer("quote", upTo: .zero)
        XCTAssertEqual(wallet.checks, 1)

        await manager.waitForTransfer("quote", upTo: .milliseconds(500))
        XCTAssertEqual(wallet.checks, 2, "The time is up after the pause")

        await manager.waitForTransfer("quote", upTo: .seconds(3))
        XCTAssertGreaterThan(wallet.checks, 3, "It asks again while there is time")
    }

    /// Closing the Paykit wallet waits for the look-ups, and a server can take long to answer. The app's own are cancelled then, but
    /// Paykit's are not.
    func testALookupEndsAsThePaykitWalletClosesAndAWipeStillWaitsForItsRequest() async throws {
        try XCTSkipUnless(Env.isUsdtEnabled)
        for (asksForProof, isPaykits) in [(false, false), (true, false), (false, true), (true, true)] {
            defer { PaykitPaymentWaits.setClosing(false) }
            let wallet = SendingUsdtWallet(noPointer: .init())
            wallet.holdsRequests = true
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            let suite = "UsdtSendSession-" + UUID().uuidString
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let manager = UsdtWalletManager(
                storageDirectory: directory, rpcUrl: "http://127.0.0.1:1", bundlerUrl: "http://127.0.0.1:1", core: wallet, defaults: defaults,
                loadCredentials: { ("mnemonic", nil) }
            )
            let rail = PaykitUsdtLiveRail(manager: { manager })
            var (hasEnded, isWiped) = (false, false)
            let lookup = Task {
                if asksForProof {
                    let proof = try? await rail.proof(transferId: "quote", binding: PaykitUsdt.binding(payer: "payer", payee: "payee"))
                    XCTAssertNil(proof)
                } else {
                    _ = try? await rail.transfer(id: "quote")
                }
                hasEnded = true
            }
            await eventually("the server is asked") { wallet.requests == 1 }

            if isPaykits {
                PaykitPaymentWaits.setClosing(true)
            } else {
                lookup.cancel()
            }
            await eventually("the look-up ended, proof: \(asksForProof), Paykit's: \(isPaykits)", timeout: .seconds(2)) { hasEnded }
            let wipe = Task {
                try await manager.wipe()
                isWiped = true
            }
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertFalse(isWiped, "Its request still runs")

            wallet.holdsRequests = false
            try await wipe.value
        }
    }

    /// Paykit still works off the look-ups it has begun with. Without a proof the payment stays open.
    func testALookupThatBeginsAsThePaykitWalletClosesAsksNoServer() async throws {
        try XCTSkipUnless(Env.isUsdtEnabled)
        defer { PaykitPaymentWaits.setClosing(false) }
        let wallet = SendingUsdtWallet(noPointer: .init())
        let manager = manager(for: wallet)
        let rail = PaykitUsdtLiveRail(manager: { manager })
        try await manager.send(quote("quote"), sendID: UsdtSendSession().id)
        PaykitPaymentWaits.setClosing(true)

        let stored = try await rail.transfer(id: "quote")
        let proof = try await rail.proof(transferId: "quote", binding: PaykitUsdt.binding(payer: "payer", payee: "payee"))

        XCTAssertEqual(stored?.id, "quote")
        XCTAssertNil(proof)
        // A request can also begin after the look-up ended.
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(wallet.requests, 0)
    }

    func testAUsdtBalanceSendCanBeTriedAgainOnlyAfterItSurelyFailed() async throws {
        try XCTSkipUnless(Env.isUsdtEnabled)
        let wallet = SendingUsdtWallet(noPointer: .init())
        let manager = manager(for: wallet)

        let refused = UsdtSendSession()
        wallet.sendError = .InsufficientBalance
        do {
            try await manager.send(quote("refused"), sendID: refused.id)
            XCTFail("Expected the send to fail")
        } catch UsdtError.InsufficientBalance {}
        wallet.sendError = nil
        try await manager.send(quote("retried"), sendID: refused.id)
        XCTAssertEqual(wallet.sentQuoteIds, ["refused", "retried"])

        let stored = UsdtSendSession()
        wallet.sendError = .BackupUnavailable
        wallet.storesFailedSend = true
        do {
            try await manager.send(quote("stored"), sendID: stored.id)
            XCTFail("Expected the send to fail")
        } catch UsdtError.BackupUnavailable {}
        wallet.sendError = nil
        await assertPending { try await manager.send(self.quote("after-stored"), sendID: stored.id) }

        let unknown = UsdtSendSession()
        wallet.sendError = .NetworkUnavailable
        wallet.storesFailedSend = false
        wallet.isHistoryReadable = false
        do {
            try await manager.send(quote("unknown"), sendID: unknown.id)
            XCTFail("Expected the send to fail")
        } catch UsdtError.NetworkUnavailable {}
        wallet.sendError = nil
        wallet.isHistoryReadable = true
        await assertPending { try await manager.send(self.quote("after-unknown"), sendID: unknown.id) }
        XCTAssertEqual(wallet.sentQuoteIds, ["refused", "retried", "stored", "unknown"])
    }

    // MARK: - From Spending

    func testSpendingPaysOnceForAnOpeningOfTheSendSheet() async throws {
        let quote = try spendingQuote()
        let paid = UsdtSendSession()
        XCTAssertTrue(UsdtSendAttempts.shared.start(paid.id))
        do {
            _ = try await SparkManager.shared.sendCrossChain(quote, sendID: paid.id)
            XCTFail("Expected the second payment to be refused")
        } catch {
            XCTAssertEqual(error as? SparkCrossChainError, .sentEarlier)
            XCTAssertEqual(SparkCrossChain.message(for: error), t("usdt__error_sent_earlier"))
        }
        XCTAssertNil(SparkManager.pendingCrossChainSend)

        // Spark isn't connected here, so a payment that is let through fails before it sends and can be tried again.
        let another = UsdtSendSession()
        for _ in 0 ..< 2 {
            do {
                _ = try await SparkManager.shared.sendCrossChain(quote, sendID: another.id)
                XCTFail("Expected Spark to be disconnected")
            } catch {
                XCTAssertNil(error as? SparkCrossChainError, "\(error)")
            }
        }
    }

    // MARK: - The sheet

    func testAPaymentToAnAddressStaysOnScreenAfterTheAppLock() async throws {
        let holds = SwipeBackState.confirmSwipeHolds
        for paysFromSpending in [false, true] {
            await eventually("no sheet holds the swipe back") { SwipeBackState.confirmSwipeHolds == holds }
            let session = UsdtSendSession()
            let payment = try startedPayment(paysFromSpending: paysFromSpending)
            session.payment = payment
            let lock = AppLock()
            let window = try host(lock: lock) {
                UsdtSendView(session: session, onDetails: { _ in }, initialRecipient: Self.recipient, hosted: true)
            }
            defer { window.isHidden = true; window.rootViewController = nil }

            _ = await recognizedTexts(once: t("wallet__send_review"), name: "sending-\(paysFromSpending)") { window.rootViewController?.view }
            XCTAssertEqual(SwipeBackState.confirmSwipeHolds, holds + 1, "Swiping back would open a new review")

            lock.isLocked = true
            await eventually("the lock replaced the sheet") { SwipeBackState.confirmSwipeHolds == holds }
            if paysFromSpending {
                payment.spendingPayment = SparkCrossChainTests.payment(status: .completed)
            }
            payment.isSubmitted = true
            lock.isLocked = false
            _ = await recognizedTexts(once: t("usdt__submitted"), name: "result-\(paysFromSpending)") { window.rootViewController?.view }
            XCTAssertTrue(session.payment === payment)
        }
    }

    func testAFailedPaymentToAnAddressKeepsWhatWasEntered() async throws {
        let session = UsdtSendSession()
        let payment = try startedPayment(paysFromSpending: false)
        payment.isBusy = false
        payment.quote = nil
        payment.error = t("usdt__error_balance")
        session.payment = payment
        let window = try host { UsdtSendView(session: session, onDetails: { _ in }, initialRecipient: Self.recipient, hosted: true) }
        defer { window.isHidden = true; window.rootViewController = nil }

        let amount = await recognizedTexts(once: t("usdt__error_balance"), name: "failed") { window.rootViewController?.view }
        XCTAssertTrue(amount.joined().contains("12.5"), "\(amount)")
        XCTAssertNil(session.payment, "Only a payment that runs or went out is kept")
    }

    func testAnotherAddressStartsAnewOnlyAfterAFailedPayment() async throws {
        for wasSent in [false, true] {
            let session = UsdtSendSession()
            let payment = try startedPayment(paysFromSpending: false)
            payment.isBusy = false
            payment.isSubmitted = wasSent
            session.payment = payment
            let other = "0x2222222222222222222222222222222222222222"
            let window = try host { UsdtSendView(session: session, onDetails: { _ in }, initialRecipient: other, hosted: true) }
            defer { window.isHidden = true; window.rootViewController = nil }

            let title = t(wasSent ? "usdt__submitted" : "usdt__amount")
            let shown = await recognizedTexts(once: title, name: "another-address-\(wasSent)") { window.rootViewController?.view }
            XCTAssertEqual(shown.joined().contains("12.5"), wasSent, "\(shown)")
        }
    }

    func testOnlyAContactsPaymentWaitsForTheNode() {
        let contact = ContactPaymentContext(publicKey: "pubkycontact", destinations: [])
        func awaitsNode(_ context: ContactPaymentContext?, _ nodeState: NodeLifecycleState) -> Bool {
            UsdtSendView(session: UsdtSendSession(), onDetails: { _ in }, paymentContext: context, nodeState: nodeState).awaitsNode
        }

        for state in [NodeLifecycleState.initializing, .stopped, .starting, .stopping] {
            XCTAssertTrue(awaitsNode(contact, state))
        }
        XCTAssertFalse(awaitsNode(contact, .running))
        XCTAssertFalse(awaitsNode(contact, .errorStarting(cause: CancellationError())), "A swipe that loads for good says nothing")
        XCTAssertFalse(awaitsNode(nil, .stopped), "A payment to an address doesn't go through Paykit")
    }

    // MARK: - The USDT wallet screen

    func testTheWalletScreenOpensTheSheetAgainOnlyForAnOpenLinkOrPayment() throws {
        let navigation = NavigationViewModel()
        try navigation.navigate(link())
        let send = try XCTUnwrap(navigation.currentRoute?.usdtSend)
        XCTAssertEqual(send.recipient, Self.recipient)
        XCTAssertTrue(send.opensWithScreen)

        let paid = send.session.id
        let payment = try startedPayment(paysFromSpending: false)
        send.session.payment = payment
        try navigation.navigate(link())
        XCTAssertEqual(navigation.path, [.usdtPayment(send)], "A link must not replace the sheet of a payment")

        payment.isSubmitted = true
        payment.isBusy = false
        send.close()
        XCTAssertFalse(send.opensWithScreen, "A link that was paid must not offer its payment again")
        XCTAssertNotEqual(send.session.id, paid)
    }

    func testALinkOpenedAgainOpensOnlyItsOwnSheetAfterTheAppLock() throws {
        let navigation = NavigationViewModel()
        try navigation.navigate(link())
        navigation.currentRoute?.usdtSend?.close()

        try navigation.navigate(link())

        let opens = navigation.path.map { $0.usdtSend?.opensWithScreen }
        XCTAssertEqual(opens, [false, true], "The screen below would ask for the same payment again")
    }

    /// The link comes back before the unlocked screen shows the sheet of the first one, or just after its screen is there.
    func testALinkOpenedAgainAsTheLockOpensIsOfferedOnce() async throws {
        for opensAfterTheScreen in [false, true] {
            let navigation = NavigationViewModel()
            try navigation.navigate(link())
            let first = try XCTUnwrap(navigation.currentRoute?.usdtSend)
            let lock = AppLock()
            lock.isLocked = true
            let window = try host(lock: lock, navigation: navigation, inStack: false) { LinkScreens(navigation: navigation) }
            defer { window.isHidden = true; window.rootViewController = nil }
            let sheet = { window.rootViewController?.presentedViewController }

            if opensAfterTheScreen {
                lock.isLocked = false
                await Task.yield()
            }
            try navigation.navigate(link())
            lock.isLocked = false
            XCTAssertEqual(navigation.path, [.usdtPayment(first)], "Another screen would ask for the same payment again")

            await eventually("the link's sheet shows") { sheet()?.isBeingPresented == false }
            sheet()?.dismiss(animated: false)
            await eventually("closing the sheet ends the link") { !first.opensWithScreen && sheet() == nil }
        }
    }

    func testAnotherLinkOpenedDuringTheAppLockTakesThePlaceOfOneStillToPay() throws {
        let navigation = NavigationViewModel()
        try navigation.navigate(link())
        let send = try XCTUnwrap(navigation.currentRoute?.usdtSend)
        let other = "0x2222222222222222222222222222222222222222"

        navigation.navigate(.usdtPayment(UsdtWalletSend(recipient: other, amount: "3")))

        XCTAssertEqual(navigation.path, [.usdtPayment(send)])
        XCTAssertEqual([send.recipient, send.amount], [other, "3"])
        XCTAssertTrue(send.opensWithScreen)
    }

    /// The first link's sheet can be on its way already, but no link comes in once it shows.
    func testAnotherLinkStartsTheSheetOfTheOneStillToPayAnew() async throws {
        try XCTSkipUnless(Env.isUsdtEnabled)
        let wallet = SendingUsdtWallet(noPointer: .init())
        let usdt = manager(for: wallet)
        let navigation = NavigationViewModel()
        navigation.navigate(.usdtPayment(UsdtWalletSend(recipient: Self.recipient, amount: "12.5")))
        let window = try host(navigation: navigation, usdt: usdt, inStack: false) { LinkScreens(navigation: navigation) }
        defer { window.isHidden = true; window.rootViewController = nil }
        let sheet = { window.rootViewController?.presentedViewController }
        await eventually("the first link's sheet comes") { sheet() != nil }

        let other = "0x2222222222222222222222222222222222222222"
        navigation.navigate(.usdtPayment(UsdtWalletSend(recipient: other, amount: "3.75")))

        await eventually("the second link gets its quote") { wallet.quoted.last == "\(other) 3750000" }
        let shown = await recognizedTexts(once: "3.75", name: "second-link") { sheet()?.view }
        XCTAssertTrue(shown.contains { $0.contains(t("wallet__send_review")) }, "\(shown)")
        XCTAssertFalse(shown.contains { $0.contains("12.5") }, "\(shown)")
        XCTAssertTrue(usdt.isSendPresented, "No further link comes in while it shows")

        let quotes = wallet.quoted
        navigation.navigate(.usdtPayment(UsdtWalletSend(recipient: other, amount: "3.75")))
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(wallet.quoted, quotes, "The same link again leaves its review as it is")
    }

    func testAPaymentThatIsBeingSentStaysWhenItsSheetIsTakenAway() throws {
        for paysFromSpending in [false, true] {
            let send = UsdtWalletSend(recipient: Self.recipient, amount: "12.5")
            let session = send.session
            let payment = try startedPayment(paysFromSpending: paysFromSpending)
            session.payment = payment

            for isSubmitted in [false, true] {
                payment.isSubmitted = isSubmitted
                send.close()
                XCTAssertTrue(send.session === session, "Another opening could pay again")
                XCTAssertTrue(send.session.payment === payment)
                XCTAssertEqual(send.recipient, Self.recipient, "A payment that fails is tried again from its link")
                XCTAssertEqual(send.amount, "12.5")
                XCTAssertTrue(send.opensWithScreen)
            }

            payment.isBusy = false
            send.close()
            XCTAssertNotEqual(send.session.id, session.id)
            XCTAssertFalse(send.opensWithScreen)
        }
    }

    func testTheWalletScreenShowsAPaymentAgainAfterTheAppLock() async throws {
        let navigation = NavigationViewModel()
        let send = UsdtWalletSend()
        navigation.path = [.usdtWallet(send)]
        let session = send.session
        let payment = try startedPayment(paysFromSpending: false, initialRecipient: "")
        session.payment = payment
        let lock = AppLock()
        let window = try host(lock: lock, navigation: navigation) { UsdtWalletScreen(send: send) }
        defer { window.isHidden = true; window.rootViewController = nil }
        let sheet = { window.rootViewController?.presentedViewController?.view }
        _ = await recognizedTexts(once: t("wallet__send_review"), name: "wallet-screen-sending", in: sheet)

        lock.isLocked = true
        await eventually("the lock took the sheet away") { sheet() == nil }
        payment.isSubmitted = true
        lock.isLocked = false
        _ = await recognizedTexts(once: t("usdt__submitted"), name: "wallet-screen-result", in: sheet)
        XCTAssertTrue(send.session === session)
        XCTAssertTrue(session.payment === payment)
    }

    // MARK: - Helpers

    private func link() throws -> Route {
        try XCTUnwrap(resolveUsdtPaymentRoute(input: Self.recipient, isEnabled: true))
    }

    private func quote(_ id: String) -> UsdtQuote {
        UsdtQuote(bridgeProvider: nil, id: id, recipient: Self.recipient, destination: .arbitrum, amount: 12_500_000,
                  receivedAmount: 12_500_000, maximumFee: 20, expiresAt: .max)
    }

    private func spendingQuote() throws -> SparkCrossChainQuote {
        try SparkCrossChainQuote(
            prepared: SparkCrossChainTests.prepared(amountIn: 10000, estimatedOut: 12_450_000, fee: 50000, transferFeeSats: 0,
                                                    expiresAt: "2100-01-15T08:00:00Z"),
            destination: .arbitrum, usdtAmount: 12_500_000, isMaximum: false
        )
    }

    /// A payment as its sheet leaves it when it was swiped and the app lock rebuilds the sheet.
    private func startedPayment(paysFromSpending: Bool, initialRecipient: String = recipient) throws -> UsdtSendPayment {
        let payment = UsdtSendPayment()
        payment.entry = UsdtSendPayment.Entry(
            initialRecipient: initialRecipient, initialAmount: "", recipient: Self.recipient, amount: "12.5", destination: .arbitrum,
            fundingSource: paysFromSpending ? .spending : .usdt, isSourcePicked: false, isMaximumAmount: false, fixedAmountRecipient: nil
        )
        if paysFromSpending {
            payment.spendingQuote = try spendingQuote()
        } else {
            payment.quote = quote("started")
        }
        payment.isBusy = true
        return payment
    }

    private func manager(for wallet: UsdtWallet) -> UsdtWalletManager {
        UsdtWalletManager(rpcUrl: "http://127.0.0.1:1", bundlerUrl: "http://127.0.0.1:1", core: wallet, loadCredentials: { ("mnemonic", nil) })
    }

    private func assertPending(file: StaticString = #filePath, line: UInt = #line, _ send: () async throws -> Void) async {
        do {
            try await send()
            XCTFail("Expected the second payment to be refused", file: file, line: line)
        } catch UsdtError.PendingTransfer {
            XCTAssertEqual(UsdtWalletManager.message(for: UsdtError.PendingTransfer), t("usdt__error_pending"), file: file, line: line)
        } catch {
            XCTFail("Unexpected error: \(error)", file: file, line: line)
        }
    }

    private func host(
        lock: AppLock = AppLock(), navigation: NavigationViewModel? = nil, usdt: UsdtWalletManager? = nil, inStack: Bool = true,
        @ViewBuilder _ view: @escaping () -> some View
    ) throws -> UIWindow {
        snapshotAppDefaultsDomain()
        snapshotAppGroupDefaults("home_screen_display_currency_code_v1", "home_screen_display_currency_symbol_v1")
        let settings = SettingsViewModel.shared
        let preference = settings.usdtPreference
        addTeardownBlock { @MainActor in settings.usdtPreference = preference }
        settings.usdtPreference = .enabled
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive })
        let previousKeyWindow = scene.keyWindow
        addTeardownBlock {
            await MainActor.run { previousKeyWindow?.makeKey() }
        }
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        let content = {
            Group {
                if inStack {
                    NavigationStack { view() }
                } else {
                    view()
                }
            }
        }
        window.rootViewController = UIHostingController(rootView: AppLockContent(lock: lock, content: content)
            .environment(usdt ?? UsdtWalletManager(rpcUrl: nil, bundlerUrl: nil, loadCredentials: { throw UsdtError.InvalidCredentials }))
            .environmentObject(AppViewModel())
            .environmentObject(ContactsManager())
            .environmentObject(CurrencyViewModel(currencyService: OfflineCurrencyService()))
            .environmentObject(navigation ?? NavigationViewModel())
            .environmentObject(settings)
            .environmentObject(SheetViewModel())
            .environment(\.scenePhase, .active)
            .preferredColorScheme(.dark))
        window.makeKeyAndVisible()
        window.rootViewController?.view.layoutIfNeeded()
        return window
    }
}

private struct LinkScreens: View {
    @ObservedObject var navigation: NavigationViewModel

    var body: some View {
        NavigationStack(path: $navigation.path) {
            Color.clear.navigationDestination(for: Route.self) { route in
                if case let .usdtPayment(send) = route {
                    UsdtWalletScreen(send: send)
                }
            }
        }
    }
}

private final class SendingUsdtWallet: UsdtWallet, @unchecked Sendable {
    private let lock = NSLock()
    private var sent: [String] = []
    private var transfers: [UsdtTransfer] = []
    private var quotes: [String] = []
    private var holds = false
    private var error: UsdtError?
    private var asked = 0
    private var requested = 0
    private var holdsAll = false

    var storesFailedSend = false
    var isHistoryReadable = true

    var sentQuoteIds: [String] {
        lock.withLock { sent }
    }

    /// The recipient and the amount of each quote asked for.
    var quoted: [String] {
        lock.withLock { quotes }
    }

    var holdsFirstSend: Bool {
        get { lock.withLock { holds } }
        set { lock.withLock { holds = newValue } }
    }

    var sendError: UsdtError? {
        get { lock.withLock { error } }
        set { lock.withLock { error = newValue } }
    }

    override func receiveAddress() -> String {
        "0x3333333333333333333333333333333333333333"
    }

    override func orchestraDestinations() async throws -> [UsdtDestination] {
        []
    }

    override func quoteTransfer(recipient: String, amount: UInt64, destination: UsdtDestination) async throws -> UsdtQuote {
        lock.withLock { quotes.append("\(recipient) \(amount)") }
        return UsdtQuote(bridgeProvider: nil, id: recipient, recipient: recipient, destination: destination, amount: amount,
                         receivedAmount: amount, maximumFee: 20, expiresAt: .max)
    }

    /// How often it was asked for a transfer, which it never confirms.
    var checks: Int {
        lock.withLock { asked }
    }

    /// The requests for a transfer and for a proof that began, which don't end while `holdsRequests` is set, not even when cancelled.
    var requests: Int {
        lock.withLock { requested }
    }

    var holdsRequests: Bool {
        get { lock.withLock { holdsAll } }
        set { lock.withLock { holdsAll = newValue } }
    }

    private func request() async {
        lock.withLock { requested += 1 }
        while holdsRequests {
            await Task.detached { try? await Task.sleep(for: .milliseconds(10)) }.value
        }
    }

    override func createPaymentProof(
        transferId _: String, binding _: UsdtPaymentProofBinding, mnemonic _: String, passphrase _: String?
    ) async throws -> UsdtPaymentProof? {
        await request()
        return UsdtPaymentProof(chainId: "42161", transactionHash: "0x", receiptLogIndex: "1", signature: "0x")
    }

    override func checkRecentExecution(id: String) async throws -> UsdtTransfer? {
        lock.withLock { asked += 1 }
        await request()
        return UsdtTransfer(
            sender: nil, id: id, txHash: nil, userOperationHash: nil, bridgeGuid: nil, orchestra: nil, recipient: "recipient",
            destination: .arbitrum, amount: 1_000_000, receivedAmount: 1_000_000, fee: nil, isIncoming: false, status: .pending, timestamp: 1
        )
    }

    override func history() throws -> [UsdtTransfer] {
        guard isHistoryReadable else { throw UsdtError.InvalidBackup }
        return lock.withLock { transfers }
    }

    override func sendWithDeadline(quoteId: String, mnemonic _: String, passphrase _: String?,
                                   submissionDeadline _: String?) async throws -> UsdtTransfer
    {
        let transfer = UsdtTransfer(
            sender: nil, id: quoteId, txHash: nil, userOperationHash: nil, bridgeGuid: nil, orchestra: nil,
            recipient: "0x1111111111111111111111111111111111111111", destination: .arbitrum, amount: 12_500_000,
            receivedAmount: 12_500_000, fee: nil, isIncoming: false, status: .confirmed, timestamp: 1
        )
        let isFirst = lock.withLock {
            sent.append(quoteId)
            if error == nil || storesFailedSend {
                transfers.append(transfer)
            }
            return sent.count == 1
        }
        while isFirst, holdsFirstSend {
            try await Task.sleep(for: .milliseconds(10))
        }
        if let sendError {
            throw sendError
        }
        return transfer
    }
}
