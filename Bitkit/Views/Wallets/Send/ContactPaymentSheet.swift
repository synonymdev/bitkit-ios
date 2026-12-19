import LDKNode
import Paykit
import SwiftUI

struct ContactPaymentSheetItem: SheetItem {
    let id: SheetID = .contactPayment
    let size: SheetSize = .large
    let publicKey: String
    /// The presentation showing it, filled in by `SheetViewModel`, so a payment that ends late closes only its own sheet.
    var presentationID = UUID()
}

enum ContactPaymentRefusal {
    static let clockBehind = "waiting_for_list_clock_behind"

    /// Refusals that leave the contact's public endpoints as the user's other way to pay.
    static func offersPublicEndpoints(_ code: String) -> Bool {
        ["waiting_for_list", clockBehind, "no_destination"].contains(code)
    }

    /// The public endpoints this wallet can pay, Lightning first. An on-chain one needs an address of its kind on this
    /// network, as the payment checks, so none is offered only to fail after the review.
    static func payable(_ endpoints: [PaykitPublicEndpoint], network: LDKNode.Network = Env.network) -> [PaykitPublicEndpoint] {
        endpoints
            .filter { isPayable($0, network: network) }
            .sorted { PaykitBitcoin.isLightning($0.identifier) && !PaykitBitcoin.isLightning($1.identifier) }
    }

    private static func isPayable(_ endpoint: PaykitPublicEndpoint, network: LDKNode.Network) -> Bool {
        PaykitBitcoin.isLightning(endpoint.identifier)
            || PaykitBitcoin.isOnchain(endpoint.identifier, network: network)
            && PaykitBitcoin.isAddress(endpoint.payload, of: endpoint.identifier, network: network)
    }
}

private enum ContactPaymentRoute: Hashable {
    case review
    case fee
    case publicEndpoints
}

/// Pays a contact without a request: the amount, then spending or savings (with a reviewed fee rate), then Paykit pays
/// the contact's private list. When the contact has none for this wallet, the user may pick one of its public endpoints.
struct ContactPaymentSheet: View {
    @EnvironmentObject private var app: AppViewModel
    @EnvironmentObject private var contactsManager: ContactsManager
    @EnvironmentObject private var currency: CurrencyViewModel
    @EnvironmentObject private var feeEstimatesManager: FeeEstimatesManager
    @EnvironmentObject private var settings: SettingsViewModel
    @EnvironmentObject private var sheets: SheetViewModel
    @EnvironmentObject private var wallet: WalletViewModel

    let config: ContactPaymentSheetItem
    var host: PaykitRequestsHost = PaykitWalletRequests.shared

    @State private var path: [ContactPaymentRoute] = []
    @State private var amountViewModel = AmountInputViewModel()
    @State private var sats: UInt64 = 0
    @State private var option: PaykitPaymentOption?
    @State private var speed: TransactionSpeed = .normal
    @State private var spendingOnchainFee: UInt64?
    /// The most a payment from savings pays in mining fees at each speed, quoted from the inputs coin selection picks.
    @State private var savingsFees: [TransactionSpeed: UInt64] = [:]
    @State private var publicEndpoint: PaykitPublicEndpoint?
    @State private var publicEndpoints: [PaykitPublicEndpoint] = []
    @State private var isClockBehind = false
    @State private var isPaying = false
    /// False once the sheet is closed, so a payment authorized meanwhile is never sent.
    @State private var isShown = false
    @State private var question: PaykitPaymentConfirmation?
    @State private var confirmed: [PaymentRefusal] = []
    /// The plan the user reviewed and authorized; a confirmation pays it, not one a later fee estimate changed.
    @State private var reviewedPlan: PaykitPaymentPlan?
    @State private var authorization = PaymentAuthorization()

    private var publicKey: String {
        config.publicKey
    }

    private var contactName: String {
        contactsManager.contacts.first { PubkyPublicKeyFormat.matches($0.publicKey, publicKey) }?.displayName
            ?? PubkyPublicKeyFormat.displayTruncated(publicKey)
    }

    private var feeRates: [UInt32]? {
        feeEstimatesManager.estimates.map { estimates in [TransactionSpeed.fast, .normal, .slow].map { $0.getFeeRate(from: estimates) } }
    }

    private var feeRate: UInt32? {
        feeEstimatesManager.estimates.map { speed.getFeeRate(from: $0) }
    }

    private func estimatedFee(_ speed: TransactionSpeed) -> UInt64? {
        savingsFees[speed]
    }

    private var plan: PaykitPaymentPlan? {
        PaykitPaymentChoice.plan(
            sats: sats, option: option, satsPerVbyte: feeRate, savingsFeeSats: savingsFees[speed], spendingOnchainFeeSats: spendingOnchainFee
        )
    }

    var body: some View {
        Sheet(id: .contactPayment, data: config) {
            NavigationStack(path: $path) {
                amountStep
                    .navigationDestination(for: ContactPaymentRoute.self) { route in
                        switch route {
                        case .review:
                            review
                        case .fee:
                            PaykitFeeSpeedView(speed: $speed, fee: estimatedFee) { path.removeLast() }
                        case .publicEndpoints:
                            publicEndpointsStep
                        }
                    }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("ContactPaymentSheet")
        .interactiveDismissDisabled(isPaying)
        .paymentAuthorization(authorization)
        .onAppear { isShown = true }
        .onDisappear { isShown = false }
        .task {
            speed = PaykitPaymentChoice.pickerSpeed(settings.defaultTransactionSpeed)
            await feeEstimatesManager.getEstimates()
        }
        // Quoted again once the wallet's address, Spark or a balance is ready, so a sheet shown right after launch gets one.
        .task(id: SpendingQuoteKey(sats: sats, wallet: wallet)) {
            spendingOnchainFee = nil
            let fee = await PaykitPaymentChoice.spendingOnchainFeeSats(
                sats: sats, lightningSats: UInt64(max(wallet.maxSendLightningSats, 0)), quoteAddress: wallet.onchainAddress
            )
            // A quote for an amount the user changed meanwhile is not this one's.
            guard !Task.isCancelled else { return }
            spendingOnchainFee = fee
        }
        // Quoted apart from the spending quote, and again once the wallet's address or the fee estimates arrive.
        .task(id: SavingsQuoteKey(
            sats: sats, address: wallet.onchainAddress, rates: feeRates,
            isNodeRunning: wallet.nodeLifecycleState == .running, savingsSats: wallet.spendableOnchainBalanceSats
        )) {
            savingsFees = [:]
            let savings = await quoteSavingsFees()
            guard !Task.isCancelled else { return }
            savingsFees = savings
        }
        .paykitConfirmation($question, onCancel: { confirmed = [] }) { refusal in
            confirmed.append(refusal)
            guard let reviewedPlan else { return }
            Task { await pay(reviewedPlan) }
        }
    }

    // MARK: Amount

    private var amountStep: some View {
        VStack(spacing: 0) {
            SheetHeader(title: t("wallet__send_amount"), action: AnyView(SendContactHeaderAvatar(publicKey: publicKey)))

            NumberPadTextField(viewModel: amountViewModel, isFocused: true, testIdentifier: "ContactPaymentAmount")

            Spacer(minLength: 12)

            HStack {
                Spacer(minLength: 0)
                NumberPadActionButton(
                    text: currency.primaryDisplay == .bitcoin ? "Bitcoin" : currency.selectedCurrency,
                    imageName: "arrow-up-down", color: .brandAccent
                ) {
                    withAnimation { amountViewModel.togglePrimaryDisplay(currency: currency) }
                }
                .accessibilityIdentifier("ContactPaymentAmountUnit")
            }
            .padding(.bottom, 12)

            CustomDivider()

            NumberPad(type: amountViewModel.getNumberPadType(currency: currency), errorKey: amountViewModel.errorKey) { key in
                amountViewModel.handleNumberPadInput(key, currency: currency)
            }

            CustomButton(title: t("common__continue"), isDisabled: amountViewModel.amountSats == 0) {
                sats = amountViewModel.amountSats
                publicEndpoint = nil
                option = PaykitPaymentChoice.defaultOption(sats: sats, spendingSats: UInt64(max(wallet.maxSendLightningSats, 0)))
                path.append(.review)
            }
            .accessibilityIdentifier("ContactPaymentAmountContinue")
        }
        .padding(.horizontal, 16)
        .navigationBarHidden(true)
        .sheetBackground()
    }

    // MARK: Review

    private var review: some View {
        VStack(alignment: .leading, spacing: 0) {
            SheetHeader(title: t("wallet__send_review"), showBackButton: !isPaying)

            VStack(alignment: .leading, spacing: 32) {
                MoneyText(sats: Int(clamping: sats), size: .display, symbol: true, symbolColor: .textSecondary, fillsWidth: false)
                    .accessibilityIdentifier("ContactPaymentReviewAmount")

                SendSectionView(t("wallet__send_to")) {
                    HStack(spacing: 8) {
                        SendContactHeaderAvatar(publicKey: publicKey)
                        BodySSBText(contactName)
                            .lineLimit(1)
                    }
                }

                if let publicEndpoint, let rail = PaykitPaymentOption(endpoint: publicEndpoint.identifier) {
                    SendSectionView(t("wallet__contact_pay_public_title")) {
                        BodySSBText(rail.title, textColor: rail.color)
                            .accessibilityIdentifier("ContactPaymentPublicEndpoint")
                    }
                } else {
                    PaykitPayFromPicker(option: $option, identifierPrefix: "ContactPayment")
                        .disabled(isPaying)
                }

                if option == .savings {
                    PaykitFeeRow(speed: speed, fee: estimatedFee(speed), identifier: "ContactPaymentFee") { path.append(.fee) }
                        .disabled(isPaying)
                } else if option == .spending, let spendingOnchainFee, !(publicEndpoint.map { PaykitBitcoin.isLightning($0.identifier) } ?? false) {
                    // A Lightning endpoint picked from the public list is paid over Lightning only, with no on-chain fee.
                    PaykitSpendingOnchainFeeRow(fee: spendingOnchainFee, identifier: "ContactPaymentSpendingOnchainFee")
                }
            }

            Spacer(minLength: 16)

            CustomButton(title: t("common__pay"), isDisabled: plan == nil, isLoading: isPaying) {
                await authorizeAndPay()
            }
            .accessibilityIdentifier("ContactPaymentPay")
        }
        .padding(.horizontal, 16)
        .navigationBarHidden(true)
        .sheetBackground()
        // A swipe back mid-payment would leave the screen while the payment still goes out.
        .allowSwipeBack(!isPaying)
    }

    // MARK: Public endpoints

    private var publicEndpointsStep: some View {
        VStack(alignment: .leading, spacing: 0) {
            SheetHeader(title: t("wallet__contact_pay_public_title"), showBackButton: true)

            BodyMText(t("wallet__contact_pay_public_description", variables: ["name": contactName]), textColor: .white64)
                .padding(.bottom, isClockBehind ? 8 : 24)

            if isClockBehind {
                BodyMText(t("wallet__contact_pay_clock_behind"), textColor: .yellowAccent)
                    .padding(.bottom, 24)
            }

            ScrollView(showsIndicators: false) {
                VStack(spacing: 0) {
                    ForEach(publicEndpoints, id: \.self) { endpoint in
                        publicEndpointRow(endpoint)
                    }
                }
            }
        }
        .padding(.horizontal, 16)
        .navigationBarHidden(true)
        .sheetBackground()
    }

    @ViewBuilder
    private func publicEndpointRow(_ endpoint: PaykitPublicEndpoint) -> some View {
        if let rail = PaykitPaymentOption(endpoint: endpoint.identifier) {
            Button {
                // The rail follows the endpoint; the user reviews it, and the fee for an on-chain one, before paying.
                publicEndpoint = endpoint
                option = rail
                path = [.review]
            } label: {
                VStack(alignment: .leading, spacing: 4) {
                    BodyMSBText(rail.title, textColor: rail.color)
                    CaptionText(endpoint.payload, textColor: .white64)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 16)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("ContactPaymentPublic-\(endpoint.identifier)")
            CustomDivider()
        }
    }

    // MARK: Paying

    /// The same PIN or biometric check as any payment, when the user requires one. The sheet counts as paying from the
    /// check on, so a second tap starts nothing, and pays the plan the user reviewed.
    private func authorizeAndPay() async {
        guard let reviewed = plan, !isPaying else { return }
        let reviewedSpeed = speed
        confirmed = []
        isPaying = true
        let isAuthorized = await authorization.authorize(settings: settings)
        isPaying = false
        guard isAuthorized else { return }
        isPaying = true
        let recheck = await PaykitPaymentChoice.recheck(reviewed, speed: reviewedSpeed, quoteSavingsFees: { await quoteSavingsFees() })
        isPaying = false
        // The button's task outlives the sheet, so a sheet closed or hidden during Face ID, the PIN or the quote pays
        // nothing; a hide counts at once, before the sheet's dismiss animation ends.
        guard isShown, sheets.activeSheetConfiguration?.presentationID == config.presentationID else { return }
        switch recheck {
        case let .pay(plan):
            reviewedPlan = plan
            await pay(plan)
        case let .feeChanged(fee, fees):
            savingsFees = fees
            app.toast(
                type: .warning,
                title: t("wallet__send_fee_increased_title"),
                description: fee.map { currency.primaryAmountText(sats: $0) }
            )
        }
    }

    private func quoteSavingsFees() async -> [TransactionSpeed: UInt64] {
        await PaykitPaymentChoice.savingsFeesSats(
            sats: sats, estimates: feeEstimatesManager.estimates, quoteAddress: wallet.onchainAddress
        )
    }

    /// Also reached from the confirmation alert, so it checks the sheet is still the one shown too.
    private func pay(_ plan: PaykitPaymentPlan) async {
        guard !isPaying, isShown, sheets.activeSheetConfiguration?.presentationID == config.presentationID else { return }
        isPaying = true
        defer { isPaying = false }
        do {
            let result = try await host.payContact(publicKey, plan: plan, publicEndpoint: publicEndpoint, confirmed: confirmed)
            // A sheet closed meanwhile, as by a wipe or a sign-out, shows nothing more.
            guard isShown else { return }
            switch result {
            case let .outcome(outcome):
                // A paid or failed outcome is shown by the app's outcome effects; one still open is on its way.
                if PaykitOutcomeRank(outcome) == .open {
                    app.toast(type: .info, title: contactName, description: t("wallet__payment_request_on_its_way"))
                }
                sheets.hideSheetIfActive(presentationID: config.presentationID, reason: "Contact paid")
            case .unknown:
                // Funds may have left: never "nothing was sent", so no second payment follows.
                app.toast(type: .info, title: contactName, description: t("wallet__payment_request_on_its_way"))
                sheets.hideSheetIfActive(presentationID: config.presentationID, reason: "Contact payment outcome unknown")
            case let .needsConfirmation(next):
                question = next
            case let .refused(code):
                confirmed = []
                if publicEndpoint == nil, ContactPaymentRefusal.offersPublicEndpoints(code) {
                    await offerPublicEndpoints(isClockBehind: code == ContactPaymentRefusal.clockBehind)
                } else {
                    app.toast(type: .error, title: t("slashtags__error_pay_title"), description: t("wallet__contact_pay_refused"))
                }
            }
        } catch {
            confirmed = []
            // A wipe or sign-out ended the payment, or the sheet is gone: nothing to report.
            guard !PaykitRequestsError.isQuietEnd(error, isShown: isShown) else { return }
            app.toast(error)
        }
    }

    private func offerPublicEndpoints(isClockBehind: Bool) async {
        do {
            let endpoints = try await ContactPaymentRefusal.payable(host.publicEndpoints(of: publicKey))
            guard isShown else { return }
            guard !endpoints.isEmpty else {
                app.toast(
                    type: .warning,
                    title: t("slashtags__error_pay_title"),
                    description: t(isClockBehind ? "wallet__contact_pay_clock_behind" : "slashtags__error_pay_not_opened_msg")
                )
                return
            }
            publicEndpoints = endpoints
            self.isClockBehind = isClockBehind
            path.append(.publicEndpoints)
        } catch {
            // A wipe or sign-out ended the lookup, or the sheet is gone: nothing to report.
            guard !PaykitRequestsError.isQuietEnd(error, isShown: isShown) else { return }
            app.toast(error)
        }
    }
}
