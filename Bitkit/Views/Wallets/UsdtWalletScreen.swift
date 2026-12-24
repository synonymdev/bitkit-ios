import BitkitCore
import SwiftUI

/// A USDT wallet screen's send sheet, kept in the screen's route, since the app lock rebuilds the screen. Equal only to
/// itself, so screens opened by the same link never share one.
@Observable
final class UsdtWalletSend: Hashable {
    /// What the payment link that opened the screen asks for, until its sheet closes; empty for a send the user starts.
    private(set) var recipient: String
    private(set) var amount: String
    private(set) var session = UsdtSendSession()

    init(recipient: String = "", amount: String = "") {
        self.recipient = recipient
        self.amount = amount
    }

    /// Whether the screen shows the sheet at once: for a link still to pay, or a payment the lock covered.
    var opensWithScreen: Bool {
        !recipient.isEmpty || session.payment != nil
    }

    /// Asks for what `link` does, in place of the link before, which wasn't paid.
    func open(_ link: UsdtWalletSend) {
        recipient = link.recipient
        amount = link.amount
    }

    /// Ends this opening once its sheet closed. The user can't close the sheet of a payment that is still being sent, but the
    /// app lock may take it away, so such a payment stays.
    func close() {
        guard session.payment?.isBusy != true else { return }
        recipient = ""
        amount = ""
        session = UsdtSendSession()
    }

    static func == (lhs: UsdtWalletSend, rhs: UsdtWalletSend) -> Bool {
        lhs === rhs
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(ObjectIdentifier(self))
    }
}

struct UsdtWalletScreen: View {
    let send: UsdtWalletSend
    @Environment(UsdtWalletManager.self) private var usdt
    @EnvironmentObject private var settings: SettingsViewModel
    @EnvironmentObject private var navigation: NavigationViewModel
    @EnvironmentObject private var sheets: SheetViewModel
    @State private var showSend: Bool
    @State private var selectedTransferId: String?

    init(send: UsdtWalletSend) {
        self.send = send
        _showSend = State(initialValue: send.opensWithScreen)
    }

    var body: some View {
        ZStack(alignment: .top) {
            UsdtCoinIllustration()
                .scaleEffect(x: -1, y: 1)
                .frame(maxWidth: .infinity, alignment: .trailing)
                .offset(x: 97, y: 4)
                .allowsHitTesting(false)
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 32) {
                    UsdtAmountHeader(
                        amount: usdt.balance.map { usdtFormatAmount(amount: $0) } ?? "—",
                        displayAmount: usdt.balance.map { usdtOverviewAmount($0) }, hideBalance: settings.hideBalance
                    )
                    .balanceVisibilityToggle()
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("UsdtBalance")
                    activityList
                }
            }
            .contentMargins(.top, ScreenLayout.topPaddingWithoutSafeArea)
            .contentMargins(.bottom, ScreenLayout.bottomPaddingWithSafeArea)
            .refreshable { await usdt.refresh(includeHistory: true) }
            VStack {
                Spacer()
                LinearGradient(
                    colors: [.black.opacity(0), .black],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: ScreenLayout.bottomPaddingWithSafeArea)
            }
            .ignoresSafeArea(edges: .bottom)
            .allowsHitTesting(false)
            VStack {
                Spacer()
                HStack(spacing: 0) {
                    TabBarButton(title: t("wallet__send"), icon: "arrow-up", variant: .left) {
                        showSend = true
                    }
                    .accessibilityIdentifier("UsdtSend")
                    TabBarButton(title: t("wallet__receive"), icon: "arrow-down", variant: .right) {
                        sheets.showSheet(.receive, data: ReceiveConfig(view: .usdt))
                    }
                    .accessibilityIdentifier("UsdtReceive")
                }
                .overlay { ScanButton { sheets.showSheet(.scanner) } }
            }
            .bottomSafeAreaPadding()
            NavigationBar(title: "USDT", icon: "tether-circle")
        }
        .padding(.horizontal, 16)
        .navigationBarHidden(true)
        .sheet(isPresented: $showSend, onDismiss: {
            send.close()
            if !settings.isUsdtEnabled, navigation.currentRoute == .usdtPayment(send) {
                navigation.navigateBack()
            }
        }) {
            Sheet(id: .send, data: SendSheetItem()) {
                UsdtSendView(session: send.session, onDetails: { id in
                    showSend = false
                    selectedTransferId = id
                }, initialRecipient: send.recipient, initialAmount: send.amount)
                    // The send view takes what it pays once, so another link that comes while the sheet opens needs its own.
                    .id([send.recipient, send.amount])
            }
        }
        .navigationDestination(isPresented: Binding(
            get: { selectedTransferId != nil },
            set: {
                if !$0 {
                    selectedTransferId = nil
                }
            }
        )) {
            if let id = selectedTransferId {
                UsdtActivityDetail(transferId: id)
            }
        }
    }

    private var activityList: some View {
        LazyVStack(alignment: .leading, spacing: 16) {
            ForEach(Array(usdt.transfers.enumerated()), id: \.element.id) { index, transfer in
                let header = transfer.groupTitle
                if index == 0 || usdt.transfers[index - 1].groupTitle != header {
                    CaptionMText(header).padding(.top, index == 0 ? 0 : 16)
                }
                Button { selectedTransferId = transfer.id } label: {
                    UsdtActivityRow(transfer: transfer, hideBalance: settings.hideBalance)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("UsdtActivity-\(index)")
            }
        }
    }
}

struct UsdtCoinIllustration: View {
    var body: some View {
        Image("tether-coin")
            .resizable().scaledToFit()
            .frame(width: 256, height: 256)
            .offset(y: 32)
            .accessibilityHidden(true)
    }
}

struct UsdtAmountHeader: View {
    let amount: String
    var displayAmount: String?
    var prefix = ""
    var hideBalance = false

    @EnvironmentObject private var currency: CurrencyViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if let sats = usdtDisplaySats(amount: amount, rate: currency.paykitRate) {
                MoneyText(sats: sats, forceUnit: .bitcoin, size: .caption, symbol: true,
                          enableHide: hideBalance, color: .textSecondary, lineHeight: 18)
            } else {
                CaptionMText("USDT", textColor: .textSecondary, lineHeight: 18)
            }
            DisplayText(
                "<accent>\(prefix)$</accent> " + (hideBalance ? " • • • • •" : displayAmount ?? amount),
                accentColor: .textSecondary, accentFont: Fonts.extraBold, autoSize: false
            )
            .lineLimit(1).minimumScaleFactor(0.5)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

@MainActor
extension UsdtDestination {
    var label: String {
        switch self {
        case .stable: "Stable"
        case .ethereum: "Ethereum"
        case .arbitrum: "Arbitrum One"
        case .polygon: "Polygon"
        case .plasma: "Plasma"
        case .base: "Base"
        case .bsc: "BNB Smart Chain"
        case .solana: "Solana"
        case .tron: "Tron"
        }
    }
}

extension UsdtTransferStatus {
    var label: String {
        switch self {
        case .pending: t("usdt__pending")
        case .confirmed: t("usdt__confirmed")
        case .failed: t("usdt__failed")
        case .bridging: t("usdt__delivering")
        case .bridgeNeedsAttention, .bridgeFailed: t("usdt__bridge_attention")
        case .replaced: t("usdt__replaced")
        case .bridgeRefunded: t("usdt__deposit_refunded")
        }
    }
}

func usdtDisplaySats(amount: String, rate: PaykitExchangeRate?, now: Date = Date()) -> Int? {
    guard let dollars = Decimal(string: amount, locale: Locale(identifier: "en_US_POSIX")),
          dollars >= 0, let price = try? rate?.value(at: now), price > 0 else { return nil }
    var value = dollars / price * 100_000_000
    var rounded = Decimal()
    NSDecimalRound(&rounded, &value, 0, .down)
    guard rounded <= Decimal(Int.max) else { return nil }
    return NSDecimalNumber(decimal: rounded).intValue
}

func usdtOverviewAmount(_ amount: UInt64, locale: Locale = .current) -> String {
    if amount > 0, amount < 10000 {
        return "<" + formatFiatAmount(Decimal(1) / 100, locale: locale)
    }
    return formatFiatAmount(Decimal(amount) / 1_000_000, roundingMode: .halfUp, locale: locale)
}

func usdtExactAmount(_ amount: UInt64, locale: Locale = .current) -> String {
    formatFiatAmount(Decimal(amount) / 1_000_000, maximumFractionDigits: 6, locale: locale)
}
