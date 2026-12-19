import BitkitCore
import LDKNode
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

/// What a savings fee quote depends on, so a review quotes again when any of it changes, as when it opened before the
/// node ran or the savings balance arrives.
struct SavingsQuoteKey: Equatable {
    let sats: UInt64?
    let address: String
    let rates: [UInt32]?
    let isNodeRunning: Bool
    let savingsSats: Int
}

/// What the Spending on-chain fee quote depends on, so it is quoted again once the wallet's address, Spark or a balance
/// is ready.
struct SpendingQuoteKey: Equatable {
    let sats: UInt64?
    let address: String
    let isSparkReady: Bool
    let sparkSats: UInt64
    let lightningSats: Int

    @MainActor
    init(sats: UInt64?, wallet: WalletViewModel) {
        let spark = SparkManager.shared
        self.sats = sats
        address = wallet.onchainAddress
        // An emergency exit refuses every Spark withdrawal, so a quote leaves Spark out.
        isSparkReady = spark.isReady && !spark.isExiting
        sparkSats = spark.sendableSats
        lightningSats = wallet.maxSendLightningSats
    }
}

/// The plan a Paykit payment stages from the user's choices.
enum PaykitPaymentChoice {
    /// What a payee's output may add over the wallet's own: a P2TR or P2WSH output (43 vbytes) over a P2WPKH one (31).
    static let payeeOutputHeadroomVbytes: UInt64 = 12

    /// The most a savings payment of `sats` pays in mining fees at each rate: the fee of the transaction coin selection
    /// builds, quoted to `quoteAddress` (the wallet's own, since the payee's is known only once Paykit picks the endpoint),
    /// plus room for a larger payee output. A rate that can't be quoted has no fee, so it can't be paid at.
    static func savingsFeesSats(
        sats: UInt64,
        rates: [TransactionSpeed: UInt32],
        quoteAddress: String,
        select: (UInt64, UInt32) async throws -> [SpendableUtxo],
        fee: (String, UInt64, UInt32, [SpendableUtxo]) async throws -> UInt64
    ) async -> [TransactionSpeed: UInt64] {
        guard sats > 0, !quoteAddress.isEmpty else { return [:] }
        var fees: [TransactionSpeed: UInt64] = [:]
        for (speed, rate) in rates {
            guard !Task.isCancelled else { return [:] }
            do {
                let utxos = try await select(sats, rate)
                let quoted = try await fee(quoteAddress, sats, rate, utxos)
                fees[speed] = quoted.saturatingAdd(UInt64(rate) * payeeOutputHeadroomVbytes)
            } catch {
                Logger.warn("Savings fee not quoted at \(rate) sat/vB: \(error)", context: "PaykitPaymentPieces")
            }
        }
        return Task.isCancelled ? [:] : fees
    }

    /// The speed a payment review starts at: the user's default when the fee picker offers it, otherwise normal, since the
    /// fees are quoted only for the picker's speeds.
    static func pickerSpeed(_ defaultSpeed: TransactionSpeed) -> TransactionSpeed {
        switch defaultSpeed {
        case .fast, .normal, .slow: defaultSpeed
        case .instant, .custom: .normal
        }
    }

    /// What an authorized payment does: the plan the user reviewed is paid as it is, or, when its savings fee quoted again
    /// is no longer the one reviewed, nothing is paid and the review shows the new fees.
    enum Recheck: Equatable {
        case pay(PaykitPaymentPlan)
        /// The fee now quoted at the reviewed speed, nil when it can't be quoted, and every speed's fee.
        case feeChanged(UInt64?, fees: [TransactionSpeed: UInt64])
    }

    /// Checks the `reviewed` plan, captured before authorization, once the user authorized it: a savings payment's fee is
    /// quoted again at the reviewed `speed`, as the regular send does. A quote that landed meanwhile is never paid unseen.
    static func recheck(
        _ reviewed: PaykitPaymentPlan,
        speed: TransactionSpeed,
        quoteSavingsFees: () async -> [TransactionSpeed: UInt64]
    ) async -> Recheck {
        guard let shown = reviewed.savingsFeeCapSats else { return .pay(reviewed) }
        let fees = await quoteSavingsFees()
        let now = fees[speed]
        return now == shown ? .pay(reviewed) : .feeChanged(now, fees: fees)
    }

    /// The live quote, with the coin selection a payment from savings uses.
    @MainActor
    static func savingsFeesSats(sats: UInt64, estimates: FeeRates?, quoteAddress: String) async -> [TransactionSpeed: UInt64] {
        guard let estimates else { return [:] }
        let rates = Dictionary(uniqueKeysWithValues: [TransactionSpeed.fast, .normal, .slow].map { ($0, $0.getFeeRate(from: estimates)) })
        let algorithm = SettingsViewModel.shared.coinSelectionAlgorithm
        let lightning = LightningService.shared
        return await savingsFeesSats(
            sats: sats, rates: rates, quoteAddress: quoteAddress,
            select: { try await lightning.selectUtxosWithAlgorithm(
                targetAmountSats: $0, satsPerVbyte: $1, coinSelectionAlgorythm: algorithm, utxos: nil
            ) },
            fee: { try await lightning.calculateTotalFee(address: $0, amountSats: $1, satsPerVByte: $2, utxosToSpend: $3) }
        )
    }

    static func defaultOption(sats: UInt64?, spendingSats: UInt64) -> PaykitPaymentOption {
        guard let sats else { return .spending }
        return spendingSats >= sats ? .spending : .savings
    }

    /// Spending pays over Lightning, or an on-chain endpoint within the reviewed `spendingOnchainFeeSats`; savings pays
    /// on-chain, never without a reviewed fee rate and the fee quoted for it, which it never pays more than.
    static func plan(
        sats: UInt64?,
        option: PaykitPaymentOption?,
        satsPerVbyte: UInt32?,
        savingsFeeSats: UInt64? = nil,
        spendingOnchainFeeSats: UInt64?
    ) -> PaykitPaymentPlan? {
        guard let sats, sats > 0, let option else { return nil }
        switch option {
        case .spending:
            return .spending(sats: sats, onchainFeeCapSats: spendingOnchainFeeSats)
        case .savings:
            guard let satsPerVbyte, let savingsFeeSats else { return nil }
            return PaykitPaymentPlan(rail: .onchain, amountSats: sats, satsPerVbyte: satsPerVbyte, savingsFeeCapSats: savingsFeeSats)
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
                // An emergency exit refuses every Spark withdrawal: the swap quotes the route instead.
                guard spark.isReady, !spark.isExiting, spark.sendableSats >= sats else { return nil }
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
            Text(PaymentRequestConfirmationCopy.messageKeys(asked.reason).map { t($0) }.joined(separator: "\n\n"))
        }
    }
}
