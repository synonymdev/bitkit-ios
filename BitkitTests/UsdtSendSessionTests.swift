@testable import Bitkit
import BitkitCore
import SwiftUI
import Vision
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

            try await Task.sleep(for: .milliseconds(500))
            let sending = try labels(window.rootViewController, name: "sending-\(paysFromSpending)")
            XCTAssertTrue(sending.contains(t("wallet__send_review")), "\(sending)")
            XCTAssertEqual(SwipeBackState.confirmSwipeHolds, holds + 1, "Swiping back would open a new review")

            lock.isLocked = true
            await eventually("the lock replaced the sheet") { SwipeBackState.confirmSwipeHolds == holds }
            if paysFromSpending {
                payment.spendingPayment = SparkCrossChainTests.payment(status: .completed)
            }
            payment.isSubmitted = true
            lock.isLocked = false
            try await Task.sleep(for: .milliseconds(500))
            let result = try labels(window.rootViewController, name: "result-\(paysFromSpending)")
            XCTAssertTrue(result.contains(t("usdt__submitted")), "\(result)")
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

        try await Task.sleep(for: .milliseconds(500))
        let amount = try labels(window.rootViewController, name: "failed").joined(separator: " ")
        XCTAssertTrue(amount.contains("12.5"), amount)
        XCTAssertTrue(amount.contains(t("usdt__error_balance")), amount)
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

            try await Task.sleep(for: .milliseconds(500))
            let shown = try labels(window.rootViewController, name: "another-address-\(wasSent)")
            XCTAssertEqual(shown.contains(t("usdt__submitted")), wasSent, "\(shown)")
            XCTAssertEqual(shown.contains(t("usdt__amount")), !wasSent, "\(shown)")
            XCTAssertEqual(shown.joined().contains("12.5"), wasSent, "\(shown)")
        }
    }

    // MARK: - The USDT wallet screen

    func testTheWalletScreenOpensTheSheetAgainOnlyForAnOpenLinkOrPayment() throws {
        let navigation = NavigationViewModel()
        let link = Route.usdtPayment(recipient: Self.recipient, amount: "1")
        navigation.navigate(link)
        let send = navigation.usdtSend(for: link)
        XCTAssertEqual(send.recipient, Self.recipient)
        XCTAssertEqual(send.amount, "1")
        XCTAssertTrue(send.opensWithScreen)

        let paid = send.session.id
        send.session.payment = try startedPayment(paysFromSpending: false)
        navigation.navigate(link)
        XCTAssertEqual(navigation.path, [link], "A link must not replace the sheet of a payment")
        XCTAssertTrue(navigation.usdtSend(for: link) === send)

        send.close()
        XCTAssertFalse(navigation.usdtSend(for: link).opensWithScreen, "A link that was paid must not offer its payment again")
        XCTAssertNotEqual(send.session.id, paid)

        send.session.payment = try startedPayment(paysFromSpending: true)
        XCTAssertTrue(navigation.usdtSend(for: link).opensWithScreen, "The lock must not close the sheet of a payment")
        send.close()

        navigation.navigate(link)
        XCTAssertTrue(navigation.usdtSend(for: link).opensWithScreen, "A link opened again is a new payment")

        navigation.reset()
        navigation.navigate(.usdtWallet)
        XCTAssertFalse(navigation.usdtSend(for: .usdtWallet).opensWithScreen)
        let left = navigation.usdtSend(for: .usdtWallet)
        navigation.navigateBack()
        navigation.navigate(.usdtWallet)
        XCTAssertFalse(navigation.usdtSend(for: .usdtWallet) === left)
    }

    func testTheWalletScreenShowsAPaymentAgainAfterTheAppLock() async throws {
        let navigation = NavigationViewModel()
        navigation.path = [.usdtWallet]
        let send = navigation.usdtSend(for: .usdtWallet)
        let lock = AppLock()
        let window = try host(lock: lock, navigation: navigation) { UsdtWalletScreen(send: send) }
        defer { window.isHidden = true; window.rootViewController = nil }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertNil(window.rootViewController?.presentedViewController)

        lock.isLocked = true
        try await Task.sleep(for: .milliseconds(300))
        let payment = try startedPayment(paysFromSpending: false, initialRecipient: "")
        payment.isBusy = false
        payment.isSubmitted = true
        send.session.payment = payment
        lock.isLocked = false
        await eventually("the send sheet shows again") { window.rootViewController?.presentedViewController != nil }
        try await Task.sleep(for: .milliseconds(800))
        let result = try labels(window.rootViewController?.presentedViewController, name: "wallet-screen")
        XCTAssertTrue(result.contains(t("usdt__submitted")), "\(result)")
        XCTAssertTrue(send.session.payment === payment)
    }

    // MARK: - Helpers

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
        lock: AppLock = AppLock(), navigation: NavigationViewModel? = nil, @ViewBuilder _ view: @escaping () -> some View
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
        window.rootViewController = UIHostingController(rootView: AppLockContent(lock: lock) { NavigationStack { view() } }
            .environment(UsdtWalletManager(rpcUrl: nil, bundlerUrl: nil, loadCredentials: { throw UsdtError.InvalidCredentials }))
            .environment(PaykitPaymentRequestManager())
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

    private func labels(_ controller: UIViewController?, name: String) throws -> [String] {
        let view = try XCTUnwrap(controller?.view)
        let image = UIGraphicsImageRenderer(bounds: view.bounds).image { _ in
            view.drawHierarchy(in: view.bounds, afterScreenUpdates: true)
        }
        let attachment = XCTAttachment(image: image)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        try VNImageRequestHandler(cgImage: XCTUnwrap(image.cgImage)).perform([request])
        return request.results?.compactMap { $0.topCandidates(1).first?.string } ?? []
    }
}

private final class SendingUsdtWallet: UsdtWallet, @unchecked Sendable {
    private let lock = NSLock()
    private var sent: [String] = []
    private var transfers: [UsdtTransfer] = []
    private var holds = false
    private var error: UsdtError?

    var storesFailedSend = false
    var isHistoryReadable = true

    var sentQuoteIds: [String] {
        lock.withLock { sent }
    }

    var holdsFirstSend: Bool {
        get { lock.withLock { holds } }
        set { lock.withLock { holds = newValue } }
    }

    var sendError: UsdtError? {
        get { lock.withLock { error } }
        set { lock.withLock { error = newValue } }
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
