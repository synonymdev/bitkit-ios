import SwiftUI

/// MoneyText - Single text display component for monetary values
enum MoneySize {
    case display
    case title
    case subtitle
    case bodyMSB
    case bodySSB
    case caption
    case captionB
}

enum MoneyUnitType {
    case primary
    case secondary
}

struct MoneyText: View {
    let sats: Int
    var isUnavailable = false
    var unitType: MoneyUnitType = .primary
    /// When set, overrides user preference so the value is always shown in this unit.
    var forceUnit: PrimaryDisplay?
    /// When set, overrides user preference so the value is always shown in this denomination.
    var forceDisplayUnit: BitcoinDisplayUnit?
    var size: MoneySize = .display
    var symbol: Bool?
    var enableHide: Bool = false
    var prefix: String?
    var color: Color = .textPrimary
    var symbolColor: Color?
    var testIdentifier: String?
    var fillsWidth: Bool = true
    var kerning: CGFloat?
    var lineHeight: CGFloat?
    /// When set, the amount's digits (or hidden dots) shimmer while it is true; the symbol is left as is.
    var shimmer: Bool?

    @EnvironmentObject var currency: CurrencyViewModel
    @EnvironmentObject var settings: SettingsViewModel

    // MARK: - Computed Properties

    private var unit: PrimaryDisplay {
        if let forceUnit {
            return forceUnit
        }
        if unitType == .secondary {
            return Self.secondaryUnit(currency.primaryDisplay, hasUsableRate: currency.hasUsableRate)
        }
        return Self.primaryUnit(currency.primaryDisplay, hasUsableRate: currency.hasUsableRate)
    }

    /// The primary amount stays in bitcoin while the local currency has no usable rate, so it never reads zero in fiat.
    nonisolated static func primaryUnit(_ display: PrimaryDisplay, hasUsableRate: Bool) -> PrimaryDisplay {
        display == .fiat && !hasUsableRate ? .bitcoin : display
    }

    /// The other unit from the primary one, so a paired amount never shows bitcoin twice.
    nonisolated static func secondaryUnit(_ display: PrimaryDisplay, hasUsableRate: Bool) -> PrimaryDisplay {
        primaryUnit(display, hasUsableRate: hasUsableRate) == .bitcoin ? .fiat : .bitcoin
    }

    private var showSymbol: Bool {
        symbol ?? (unit == .fiat)
    }

    private var hideBalance: Bool {
        enableHide && settings.hideBalance
    }

    private var displayDots: String {
        size == .display ? " • • • • • • • • •" : " • • • • •"
    }

    private var displayText: String {
        if showSymbol {
            let baseSymbol = unit == .bitcoin ? "₿" : fiatSymbol
            let isSuffix = unit == .fiat && isFiatSymbolSuffix
            if isSuffix {
                let prefixPart = prefix != nil ? "<accent>\(prefix!)</accent> " : ""
                return "\(prefixPart)\(formattedValue) <accent>\(baseSymbol)</accent>"
            } else {
                let symbolPart = prefix != nil ? "<accent>\(prefix!) \(baseSymbol)</accent>" : "<accent>\(baseSymbol)</accent>"
                return "\(symbolPart) \(formattedValue)"
            }
        } else {
            return prefix != nil ? "<accent>\(prefix!)</accent> \(formattedValue)" : formattedValue
        }
    }

    var body: some View {
        labeledText
            // Outside the identifier above, so this element keeps its own identifier.
            .overlay {
                if shimmer == true {
                    Color.clear
                        .accessibilityElement()
                        .accessibilityLabel(t("wallet__balance_updating"))
                        .accessibilityIdentifier("TotalBalanceUpdating")
                }
            }
    }

    @ViewBuilder
    private var labeledText: some View {
        let base = shimmering

        if let testIdentifier {
            base
                .accessibilityIdentifier(testIdentifier)
                .accessibilityLabel(accessibilityValue)
                // Expose the symbol as a separate accessibility node so our E2E tests
                // can target it independently (mirrors the Android accessibility tree).
                .overlay(alignment: .leading) {
                    if let symbolText {
                        Text(symbolText)
                            .foregroundColor(.clear)
                            .allowsHitTesting(false)
                            .accessibilityIdentifier("MoneyFiatSymbol")
                            .accessibilityLabel(symbolText)
                    }
                }
        } else {
            base
        }
    }
}

// MARK: - Helper Views

extension MoneyText {
    /// While a balance refreshes, the digits shimmer and the symbol stays steady: the same text is drawn twice with
    /// the same layout, the shimmered copy showing only the digits and the copy on top only the symbol, so it holds
    /// however the headline wraps.
    @ViewBuilder
    private var shimmering: some View {
        if let shimmer {
            textComponent(displayText, accentColor: .clear, fillsWidth: false)
                .foregroundColor(color)
                .modifier(AmountShimmer(isActive: shimmer))
                .overlay {
                    textComponent(displayText, textColor: .clear, fillsWidth: false)
                        .accessibilityHidden(true)
                }
                // Where `DisplayText` would fill the width itself, so the sweep spans only the text.
                .frame(maxWidth: size == .display && fillsWidth ? .infinity : nil, alignment: .leading)
        } else {
            textComponent(displayText)
                .foregroundColor(color)
        }
    }

    @ViewBuilder
    private func textComponent(
        _ text: String,
        textColor: Color? = nil,
        accentColor: Color? = nil,
        fillsWidth: Bool? = nil
    ) -> some View {
        let color = textColor ?? color
        let symbolColor = accentColor ?? symbolColor
        switch size {
        case .display:
            DisplayText(
                // Cap symbol font weight to ExtraBold
                text, textColor: color, accentColor: symbolColor ?? .textSecondary,
                accentFont: Fonts.extraBold, fillsWidth: fillsWidth ?? self.fillsWidth,
                kerning: kerning ?? -1, lineHeight: lineHeight, autoSize: false
            )
        case .title:
            TitleText(text, textColor: color, accentColor: symbolColor ?? .textSecondary,
                      kerning: kerning ?? 0.4, lineHeight: lineHeight)
        case .subtitle:
            SubtitleText(text, textColor: color, accentColor: symbolColor ?? .textSecondary,
                         kerning: kerning ?? 0.4, lineHeight: lineHeight)
        case .bodyMSB:
            BodyMSBText(text, textColor: color, accentColor: symbolColor ?? .textSecondary,
                        kerning: kerning ?? 0.4, lineHeight: lineHeight)
        case .bodySSB:
            BodySSBText(text, textColor: color, accentColor: symbolColor ?? .textSecondary,
                        kerning: kerning ?? 0.4, lineHeight: lineHeight)
        case .caption:
            CaptionMText(text, textColor: color, accentColor: symbolColor ?? .textSecondary,
                         kerning: kerning ?? 0.8, lineHeight: lineHeight)
        case .captionB:
            CaptionBText(text, textColor: color, accentColor: symbolColor ?? .textSecondary,
                         kerning: kerning ?? 0.4, lineHeight: lineHeight)
        }
    }
}

// MARK: - Helper Methods

extension MoneyText {
    private var fiatSymbol: String {
        guard let converted = currency.convert(sats: UInt64(abs(sats))) else { return "$" }
        return converted.symbol
    }

    private var isFiatSymbolSuffix: Bool {
        isSuffixSymbolCurrency(currency.selectedCurrency)
    }

    private var formattedValue: String {
        if hideBalance {
            return displayDots
        }
        if isUnavailable || unit == .fiat && !currency.hasUsableRate {
            return "—"
        }

        if let converted = currency.convert(sats: UInt64(abs(sats))) {
            switch unit {
            case .fiat:
                return converted.formatted
            case .bitcoin:
                let displayUnit = forceDisplayUnit ?? currency.displayUnit
                return converted.bitcoinDisplay(unit: displayUnit).value
            }
        }

        // Rates unavailable: bitcoin needs no rate, fiat shows "0"
        if unit == .bitcoin {
            return ConvertedAmount.bitcoinDisplay(sats: UInt64(abs(sats)), unit: forceDisplayUnit ?? currency.displayUnit).value
        }
        return "0"
    }

    private var symbolText: String? {
        guard showSymbol else { return nil }
        return unit == .bitcoin ? "₿" : fiatSymbol
    }

    private var accessibilityValue: String {
        if !hideBalance, isUnavailable || unit == .fiat && !currency.hasUsableRate {
            return "—"
        }
        guard !hideBalance else {
            return prefixed(displayDots)
        }
        guard let converted = currency.convert(sats: UInt64(abs(sats))) else {
            return prefixed(formattedValue)
        }

        let numeric: String = {
            switch unit {
            case .fiat:
                return stripSymbol(converted.formatted, symbol: converted.symbol)
            case .bitcoin:
                return converted.bitcoinDisplay(unit: currency.displayUnit).value
            }
        }()

        return prefixed(numeric)
    }

    private func prefixed(_ value: String) -> String {
        guard let prefix, !prefix.isEmpty else { return value }
        return "\(prefix) \(value)"
    }

    private func stripSymbol(_ string: String, symbol: String) -> String {
        guard let range = string.range(of: symbol) else {
            return string.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        var copy = string
        copy.removeSubrange(range)
        return copy.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - Preview Helpers

private extension MoneyText {
    static func previewCurrencyVM(
        primaryDisplay: PrimaryDisplay,
        currency: String,
        displayUnit: BitcoinDisplayUnit = .modern
    ) -> CurrencyViewModel {
        let vm = CurrencyViewModel()
        vm.primaryDisplay = primaryDisplay
        vm.selectedCurrency = currency
        vm.displayUnit = displayUnit
        return vm
    }

    static func previewSettingsVM(hideBalance: Bool = false) -> SettingsViewModel {
        let vm = SettingsViewModel.shared
        vm.hideBalance = hideBalance
        return vm
    }
}

#Preview {
    ScrollView {
        VStack(alignment: .leading, spacing: 32) {
            // Primary display (Bitcoin)
            MoneyText(sats: 123_456, unitType: .primary, size: .display)
                .environmentObject(MoneyText.previewCurrencyVM(primaryDisplay: .bitcoin, currency: "USD"))
                .environmentObject(MoneyText.previewSettingsVM())

            // Secondary display (Fiat)
            MoneyText(sats: 123_456, unitType: .secondary, size: .caption)
                .environmentObject(MoneyText.previewCurrencyVM(primaryDisplay: .bitcoin, currency: "USD"))
                .environmentObject(MoneyText.previewSettingsVM())

            // With prefix
            MoneyText(sats: 123_456, prefix: "+", color: .green)
                .environmentObject(MoneyText.previewCurrencyVM(primaryDisplay: .fiat, currency: "EUR"))
                .environmentObject(MoneyText.previewSettingsVM())

            // Hidden balance
            MoneyText(sats: 123_456, enableHide: true)
                .environmentObject(MoneyText.previewCurrencyVM(primaryDisplay: .bitcoin, currency: "USD"))
                .environmentObject(MoneyText.previewSettingsVM(hideBalance: true))

            // No symbol
            MoneyText(sats: 123_456, symbol: false)
                .environmentObject(MoneyText.previewCurrencyVM(primaryDisplay: .fiat, currency: "USD"))
                .environmentObject(MoneyText.previewSettingsVM())
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding()
        .padding(.top)
    }
    .preferredColorScheme(.dark)
}

/// A soft diagonal sweep over the digits while the balance refreshes. They dim to 75% and the band brings them back to
/// full, so the cached amount stays readable. With Reduce Motion on, they only dim.
private struct AmountShimmer: ViewModifier {
    let isActive: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var intensity: Double = 0
    @State private var isSweeping = false
    /// Bumped on every change, so a fade-out that finishes after a newer change leaves the sweep running.
    @State private var changeCount = 0

    private let sweepDuration: TimeInterval = 2
    private let minOpacity = 0.75
    private let bandWidth: CGFloat = 56
    /// How far the band's edges slope across its width: one headline line, as on Android.
    private let bandRise: CGFloat = 44
    /// `DisplayText` draws glyph tops and descenders outside its frame; the mask reaches past it so they stay visible.
    private let maskOutset: CGFloat = 24

    func body(content: Content) -> some View {
        content
            .mask {
                ZStack {
                    Color.white.opacity(minOpacity)
                    if !reduceMotion {
                        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: !isSweeping)) { context in
                            GeometryReader { proxy in
                                band(at: context.date, in: proxy.size)
                            }
                        }
                    }
                    Color.white.opacity(1 - intensity)
                }
                .padding(-maskOutset)
            }
            .onAppear {
                intensity = isActive ? 1 : 0
                isSweeping = isActive
            }
            .onChange(of: isActive) { _, active in
                changeCount += 1
                let change = changeCount
                if active {
                    isSweeping = true
                }
                withAnimation(.easeInOut(duration: 0.3)) {
                    intensity = active ? 1 : 0
                } completion: {
                    if !active, change == changeCount {
                        isSweeping = false
                    }
                }
            }
    }

    /// A diagonal band, as on Android, that travels from fully before the text to fully past it, so each pass starts
    /// and ends off the digits.
    private func band(at date: Date, in size: CGSize) -> some View {
        let phase = date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: sweepDuration) / sweepDuration
        let half = bandWidth / 2
        let overshoot = half + size.height * bandRise / (2 * half)
        let center = -overshoot + phase * (size.width + 2 * overshoot)
        let width = max(size.width, 1)
        let height = max(size.height, 1)
        return LinearGradient(
            colors: [.clear, .white, .clear],
            startPoint: UnitPoint(x: (center - half) / width, y: 0),
            endPoint: UnitPoint(x: (center + half) / width, y: bandRise / height)
        )
    }
}
