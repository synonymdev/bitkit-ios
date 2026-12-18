import BitkitCore
import Paykit
import SwiftUI

/// Which balance pays a Paykit payment.
enum PaykitPaymentOption: String, CaseIterable {
    case spending, savings

    var title: String {
        switch self {
        case .spending: t("lightning__spending")
        case .savings: t("lightning__savings")
        }
    }

    var color: Color {
        switch self {
        case .spending: .purpleAccent
        case .savings: .brandAccent
        }
    }

    /// The balance an endpoint is paid from: Lightning from spending, on-chain from savings; nil for one the wallet
    /// can't pay.
    init?(endpoint identifier: String) {
        if PaykitBitcoin.isLightning(identifier) {
            self = .spending
        } else if PaykitBitcoin.isOnchain(identifier) {
            self = .savings
        } else {
            return nil
        }
    }
}

/// The plan a Paykit payment stages from the user's choices.
enum PaykitPaymentChoice {
    /// A one-input, two-output native SegWit spend; the payee's address is known only once Paykit picks the endpoint, so
    /// the fee shown for review is the rate times this size.
    static let estimatedVbytes: UInt64 = 141

    static func estimatedFee(satsPerVbyte: UInt32) -> UInt64 {
        UInt64(satsPerVbyte) * estimatedVbytes
    }

    static func defaultOption(sats: UInt64?, spendingSats: UInt64) -> PaykitPaymentOption {
        guard let sats else { return .spending }
        return spendingSats >= sats ? .spending : .savings
    }

    /// Spending pays over Lightning, or an on-chain endpoint within the reviewed `spendingOnchainFeeSats`; savings pays
    /// on-chain, never without a reviewed fee rate.
    static func plan(
        sats: UInt64?,
        option: PaykitPaymentOption?,
        satsPerVbyte: UInt32?,
        spendingOnchainFeeSats: UInt64?
    ) -> PaykitPaymentPlan? {
        guard let sats, sats > 0, let option else { return nil }
        switch option {
        case .spending:
            return .spending(sats: sats, onchainFeeCapSats: spendingOnchainFeeSats)
        case .savings:
            guard let satsPerVbyte else { return nil }
            return PaykitPaymentPlan(rail: .onchain, amountSats: sats, satsPerVbyte: satsPerVbyte)
        }
    }
}

extension PaykitPaymentChoice {
    /// The on-chain fee from spending the user reviews: Spark's withdrawal fee, else, when Spark can't quote or cover the
    /// amount, the Lightning-funded Pubky Swap's own fee; nil when neither quotes or the review closed meanwhile.
    static func spendingOnchainFeeSats(sparkFee: () async -> UInt64?, swapFee: () async -> UInt64?) async -> UInt64? {
        let fee = await sparkFee()
        guard !Task.isCancelled else { return nil }
        if let fee {
            return fee
        }
        let swap = await swapFee()
        return Task.isCancelled ? nil : swap
    }

    /// Quotes to the wallet's own address, since the payee's is known only once Paykit picks the endpoint.
    @MainActor
    static func spendingOnchainFeeSats(sats: UInt64, lightningSats: UInt64, quoteAddress: String) async -> UInt64? {
        guard sats > 0, !quoteAddress.isEmpty else { return nil }
        let spark = SparkManager.shared
        return await spendingOnchainFeeSats(
            sparkFee: {
                guard spark.isReady, spark.sendableSats >= sats else { return nil }
                return try? await spark.withdrawalFeeSats(to: quoteAddress, amountSats: sats)
            },
            swapFee: { await swapFeeSats(sats: sats, lightningSats: lightningSats, address: quoteAddress) }
        )
    }

    private static func swapFeeSats(sats: UInt64, lightningSats: UInt64, address: String) async -> UInt64? {
        guard PubkySwapsRouteService.isEnabled, let identifier = PaykitBitcoin.onchainIdentifier(address: address) else { return nil }
        let route: BitkitCore.PaykitRoute
        do {
            route = try await PubkySwapsRouteService.quote(
                amountSats: sats,
                endpoint: BitkitCore.PaykitEndpoint(methodId: identifier, value: address),
                lightningSpendableSats: lightningSats,
                onchainSpendableSats: 0,
                contacts: PubkySwapsRouteService.savedContacts()
            )
        } catch {
            Logger.warn("Pubky Swaps quote failed: \(error)", context: "PaykitPaymentPieces")
            return nil
        }
        guard case let .swap(quote) = route, quote.deliveredSat == sats, quote.debitSat >= sats else {
            // Only the route's kind: its payload names addresses and swap IDs.
            let kind = String(describing: route).prefix { $0 != "(" }
            Logger.info("No Pubky Swaps route for \(sats) sats: \(kind)", context: "PaykitPaymentPieces")
            return nil
        }
        return PubkySwapsRouteService.reviewedFeeSats(sats: sats, debitSats: quote.debitSat)
    }
}

/// The most paying from spending costs when the payee takes only on-chain.
struct PaykitSpendingOnchainFeeRow: View {
    let fee: UInt64
    let identifier: String

    var body: some View {
        SendSectionView(t("wallet__payment_request_spending_onchain_fee")) {
            MoneyText(sats: Int(clamping: fee), size: .bodySSB, symbol: true, prefix: "≤", fillsWidth: false)
                .accessibilityIdentifier(identifier)
        }
    }
}

/// Says a payment may already have been paid and needs checking, while Paykit keeps it as a check.
/// The note on an activity whose Paykit payment needs a check. The caller's own container keeps `isShown` current with
/// `paykitPaymentCheck(activityId:needsCheck:)`, so a hidden note adds no gap to the caller's stack.
struct PaykitPaymentCheckNote: View {
    let isShown: Bool

    var body: some View {
        if isShown {
            HStack(alignment: .top, spacing: 8) {
                Image("warning")
                    .resizable()
                    .scaledToFit()
                    .foregroundColor(.yellowAccent)
                    .frame(width: 16, height: 16)
                CaptionText(t("wallet__payment_request_needs_check"), textColor: .white64)
            }
            .padding(.vertical, 16)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("PaykitPaymentCheckNote")
        }
    }
}

extension View {
    /// Keeps `needsCheck` current for the activity: read off the main thread, and again whenever a payment's outcome
    /// changes the checks.
    func paykitPaymentCheck(activityId: String, needsCheck: Binding<Bool>) -> some View {
        modifier(PaykitPaymentCheckRefresh(activityId: activityId, needsCheck: needsCheck))
    }
}

private struct PaykitPaymentCheckRefresh: ViewModifier {
    let activityId: String
    @Binding var needsCheck: Bool

    func body(content: Content) -> some View {
        content.task(id: activityId) {
            await refresh()
            for await _ in NotificationCenter.default.notifications(named: PaykitWalletRequests.changedNotification) {
                await refresh()
            }
        }
    }

    private func refresh() async {
        guard PaykitFeatureFlags.isUIEnabled else { return }
        let activityId = activityId
        let hasCheck = await Task.detached { PaykitPaymentChecks.live.check(activityId: activityId) != nil }.value
        guard !Task.isCancelled else { return }
        needsCheck = hasCheck
    }
}

struct PaykitPayFromPicker: View {
    @Binding var option: PaykitPaymentOption?
    let identifierPrefix: String

    var body: some View {
        SendSectionView(t("wallet__payment_request_pay_from")) {
            HStack(spacing: 8) {
                ForEach(PaykitPaymentOption.allCases, id: \.self) { choice in
                    NumberPadActionButton(
                        text: choice.title,
                        color: choice.color,
                        variant: .secondary
                    ) { option = choice }
                        .opacity(option == choice ? 1 : 0.5)
                        .accessibilityAddTraits(option == choice ? .isSelected : [])
                        .accessibilityIdentifier("\(identifierPrefix)PayFrom-\(choice.rawValue)")
                }
            }
        }
    }
}

/// The speed of an on-chain payment and its estimated fee; tapping it opens `PaykitFeeSpeedView`.
struct PaykitFeeRow: View {
    let speed: TransactionSpeed
    let fee: UInt64?
    let identifier: String
    let onEdit: () -> Void

    var body: some View {
        SendSectionView(t("wallet__send_fee_speed")) {
            Button(action: onEdit) {
                HStack(spacing: 8) {
                    Image(speed.iconName)
                        .resizable()
                        .scaledToFit()
                        .foregroundColor(speed.iconColor)
                        .frame(width: 16, height: 16)
                    BodySSBText(speed.title)
                    if let fee {
                        MoneyText(sats: Int(clamping: fee), size: .bodySSB, symbol: true, prefix: "±", fillsWidth: false)
                    }
                    Spacer()
                    Image("pencil")
                        .resizable()
                        .scaledToFit()
                        .foregroundColor(.textSecondary)
                        .frame(width: 12, height: 12)
                }
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier(identifier)
        }
    }
}

struct PaykitFeeSpeedView: View {
    @Binding var speed: TransactionSpeed
    let fee: (TransactionSpeed) -> UInt64?
    let onDone: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SheetHeader(title: t("wallet__send_fee_speed"), showBackButton: true)
                .padding(.horizontal, 16)

            ScrollView(showsIndicators: false) {
                VStack(spacing: 0) {
                    ForEach([TransactionSpeed.fast, .normal, .slow], id: \.self) { choice in
                        FeeItem(
                            speed: choice,
                            amount: fee(choice) ?? 0,
                            isSelected: speed == choice,
                            isDisabled: fee(choice) == nil
                        ) {
                            speed = choice
                        }
                    }
                }
            }

            CustomButton(title: t("common__continue"), action: onDone)
                .padding(.horizontal, 16)
        }
        .navigationBarHidden(true)
        .sheetBackground()
    }
}

extension View {
    /// Asks the user Paykit's question before it pays; a yes hands back the refusal to pass in `confirmed`.
    func paykitConfirmation(
        _ question: Binding<PaykitPaymentConfirmation?>,
        onCancel: @escaping () -> Void,
        onConfirm: @escaping (PaymentRefusal) -> Void
    ) -> some View {
        alert(
            t("wallet__payment_request_confirm_title"),
            isPresented: Binding(get: { question.wrappedValue != nil }, set: {
                if !$0 {
                    question.wrappedValue = nil
                }
            }),
            presenting: question.wrappedValue
        ) { asked in
            Button(t("common__cancel"), role: .cancel, action: onCancel)
            Button(t("common__pay")) {
                onConfirm(asked.refusal)
            }
        } message: { asked in
            Text(t(PaymentRequestConfirmationCopy.messageKey(asked.reason)))
        }
    }
}
