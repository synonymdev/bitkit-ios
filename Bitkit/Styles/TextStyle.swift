import SwiftUI

// We have some requirements for text styles:
// - The custom font (InterTight) has extra bottom space -> negative padding
// - We need to set a smaller than supported line height (without cutting off glyphs) -> (deprecated) lineHeightMultiple
// - Customize <accent> text (color, weight, action) -> helper functions
// - kerning & .lineLimit() -> supported by SwiftUI

struct DisplayText: View {
    let text: String
    var textColor: Color = .textPrimary
    var accentColor: Color = .brandAccent
    var accentFont: ((CGFloat) -> Font)?
    var accentAction: (() -> Void)?
    var fillsWidth: Bool
    var kerning: CGFloat
    var lineHeight: CGFloat?
    var autoSize: Bool
    var minFontSize: CGFloat
    var preserveLineBreaks: Bool

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.locale) private var locale
    @Environment(\.lineLimit) private var lineLimit
    @State private var availableWidth: CGFloat?
    @State private var cachedFontSize: CGFloat = DisplayAutoSize.maxFontSize

    private let maxFontSize: CGFloat = DisplayAutoSize.maxFontSize

    init(
        _ text: String,
        textColor: Color = .textPrimary,
        accentColor: Color = .brandAccent,
        accentFont: ((CGFloat) -> Font)? = nil,
        accentAction: (() -> Void)? = nil,
        fillsWidth: Bool = true,
        kerning: CGFloat = -1,
        lineHeight: CGFloat? = nil,
        autoSize: Bool = true,
        minFontSize: CGFloat = DisplayAutoSize.minFontSize,
        preserveLineBreaks: Bool = true
    ) {
        self.text = text
        self.textColor = textColor
        self.accentColor = accentColor
        self.accentFont = accentFont
        self.accentAction = accentAction
        self.fillsWidth = fillsWidth
        self.kerning = kerning
        self.lineHeight = lineHeight
        self.autoSize = autoSize
        self.minFontSize = minFontSize
        self.preserveLineBreaks = preserveLineBreaks
    }

    private var canAutoSize: Bool {
        autoSize && fillsWidth && minFontSize < maxFontSize
    }

    private var autoSizeKey: DisplayAutoSizeKey {
        DisplayAutoSizeKey(
            text: text,
            availableWidth: availableWidth,
            minFontSize: minFontSize,
            kerning: kerning,
            lineLimit: lineLimit,
            preserveLineBreaks: preserveLineBreaks,
            dynamicTypeSize: dynamicTypeSize,
            localeIdentifier: locale.identifier,
            canAutoSize: canAutoSize
        )
    }

    private func recomputeFontSize() {
        guard canAutoSize, let availableWidth, availableWidth > 0 else {
            cachedFontSize = maxFontSize
            return
        }
        cachedFontSize = DisplayAutoSize.resolveFontSize(
            for: text,
            availableWidth: availableWidth,
            minFontSize: minFontSize,
            maxFontSize: maxFontSize,
            kerning: kerning,
            maxLines: lineLimit,
            preserveLineBreaks: preserveLineBreaks,
            dynamicTypeSize: dynamicTypeSize,
            locale: locale
        )
    }

    var body: some View {
        let fontSize = canAutoSize ? cachedFontSize : maxFontSize
        let scale = maxFontSize > 0 ? fontSize / maxFontSize : 1
        let resolvedKerning = canAutoSize ? kerning * scale : kerning
        let resolvedLineHeight = lineHeight.map { canAutoSize ? $0 * scale : $0 }

        AccentedText(
            text,
            font: Fonts.black(size: fontSize),
            fontColor: textColor,
            accentColor: accentColor,
            accentFont: accentFont?(fontSize),
            accentAction: accentAction
        )
        .kerning(resolvedKerning)
        .environment(\._lineHeightMultiple, resolvedLineHeight.map {
            $0 / (UIFont(name: Fonts.black, size: fontSize)?.lineHeight ?? fontSize)
        } ?? 0.83)
        .textCase(.uppercase)
        .padding(.bottom, -9 * scale)
        .frame(maxWidth: fillsWidth ? .infinity : nil, alignment: .leading)
        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: { newWidth in
            guard canAutoSize, newWidth > 0 else { return }
            if abs((availableWidth ?? 0) - newWidth) > 0.5 {
                availableWidth = newWidth
                recomputeFontSize()
            }
        }
        .onChange(of: autoSizeKey) {
            recomputeFontSize()
        }
    }
}

private struct DisplayAutoSizeKey: Equatable {
    let text: String
    let availableWidth: CGFloat?
    let minFontSize: CGFloat
    let kerning: CGFloat
    let lineLimit: Int?
    let preserveLineBreaks: Bool
    let dynamicTypeSize: DynamicTypeSize
    let localeIdentifier: String
    let canAutoSize: Bool
}

enum DisplayAutoSize {
    static let maxFontSize: CGFloat = 44
    static let minFontSize: CGFloat = 20
    static let stepSize: CGFloat = 1

    static func stripAccentTags(from text: String) -> String {
        text
            .replacingOccurrences(of: "<accent>", with: "")
            .replacingOccurrences(of: "</accent>", with: "")
    }

    static func resolveTargetMaxLines(
        for text: String,
        maxLines: Int?,
        preserveLineBreaks: Bool = true
    ) -> Int? {
        guard preserveLineBreaks else { return maxLines }
        let explicitLines = text.filter { $0 == "\n" }.count + 1
        guard explicitLines > 1 else { return maxLines }
        if let maxLines {
            return min(maxLines, explicitLines)
        }
        return explicitLines
    }

    static func findFontSize(
        minValue: CGFloat,
        maxValue: CGFloat,
        stepValue: CGFloat = stepSize,
        fits: (CGFloat) -> Bool
    ) -> CGFloat {
        if stepValue <= 0 || minValue >= maxValue {
            return maxValue
        }
        if fits(maxValue) {
            return maxValue
        }

        let maxSteps = Int(floor((maxValue - minValue) / stepValue))
        if maxSteps <= 0 {
            return minValue
        }

        var low = 0
        var high = (minValue + CGFloat(maxSteps) * stepValue >= maxValue) ? maxSteps - 1 : maxSteps
        var best = 0
        while low <= high {
            let mid = (low + high) / 2
            if fits(minValue + CGFloat(mid) * stepValue) {
                best = mid
                low = mid + 1
            } else {
                high = mid - 1
            }
        }
        return minValue + CGFloat(best) * stepValue
    }

    static func resolveFontSize(
        for text: String,
        availableWidth: CGFloat,
        minFontSize: CGFloat = minFontSize,
        maxFontSize: CGFloat = maxFontSize,
        stepSize: CGFloat = stepSize,
        kerning: CGFloat = -1,
        maxLines: Int? = nil,
        preserveLineBreaks: Bool = true,
        dynamicTypeSize: DynamicTypeSize = .large,
        locale: Locale = .current
    ) -> CGFloat {
        guard availableWidth > 0, availableWidth.isFinite else { return maxFontSize }
        let uppercased = stripAccentTags(from: text).uppercased(with: locale)
        guard !uppercased.isEmpty else { return maxFontSize }

        let targetMaxLines = resolveTargetMaxLines(
            for: uppercased,
            maxLines: maxLines,
            preserveLineBreaks: preserveLineBreaks
        )
        let measurementWidth = max(1, availableWidth - 1)
        let traitCollection = UITraitCollection(preferredContentSizeCategory: clampedContentSizeCategory(for: dynamicTypeSize))
        var tokenizer: CFStringTokenizer?

        return findFontSize(minValue: minFontSize, maxValue: maxFontSize, stepValue: stepSize) { candidate in
            let scaledKerning = maxFontSize > 0 ? kerning * (candidate / maxFontSize) : kerning
            let baseFont = UIFont(name: Fonts.black, size: candidate)
                ?? UIFont.systemFont(ofSize: candidate, weight: .black)
            let scaledFont = UIFontMetrics.default.scaledFont(for: baseFont, compatibleWith: traitCollection)
            let layout = measureLayout(
                for: uppercased,
                font: scaledFont,
                kerning: scaledKerning,
                width: measurementWidth
            )
            return doesLayoutFit(
                text: uppercased,
                lineStarts: layout.lineStarts,
                maxUsedWidth: layout.maxUsedWidth,
                availableWidth: measurementWidth,
                targetMaxLines: targetMaxLines,
                locale: locale,
                tokenizer: &tokenizer
            )
        }
    }

    static func doesLayoutFit(
        text: String,
        lineStarts: [Int],
        maxUsedWidth: CGFloat,
        availableWidth: CGFloat,
        targetMaxLines: Int?,
        locale: Locale = .current,
        tokenizer: inout CFStringTokenizer?
    ) -> Bool {
        if maxUsedWidth > availableWidth + 0.5 {
            return false
        }
        if let targetMaxLines, lineStarts.count > targetMaxLines {
            return false
        }
        return !hasMidWordWrap(in: text, lineStarts: lineStarts, locale: locale, tokenizer: &tokenizer)
    }

    static func hasMidWordWrap(
        in text: String,
        lineStarts: [Int],
        locale: Locale = .current
    ) -> Bool {
        var tokenizer: CFStringTokenizer?
        return hasMidWordWrap(in: text, lineStarts: lineStarts, locale: locale, tokenizer: &tokenizer)
    }

    private static func hasMidWordWrap(
        in text: String,
        lineStarts: [Int],
        locale: Locale,
        tokenizer: inout CFStringTokenizer?
    ) -> Bool {
        guard lineStarts.count > 1, !text.isEmpty else { return false }
        let utf16 = text.utf16
        let utf16Length = utf16.count

        for start in lineStarts.dropFirst() {
            guard start > 0, start < utf16Length else { continue }
            let utf16Index = utf16.index(utf16.startIndex, offsetBy: start)
            guard let scalarIndex = utf16Index.samePosition(in: text.unicodeScalars),
                  scalarIndex > text.unicodeScalars.startIndex,
                  scalarIndex < text.unicodeScalars.endIndex
            else {
                return true
            }
            let prevScalar = text.unicodeScalars[text.unicodeScalars.index(before: scalarIndex)]
            let currScalar = text.unicodeScalars[scalarIndex]
            guard CharacterSet.alphanumerics.contains(prevScalar),
                  CharacterSet.alphanumerics.contains(currScalar)
            else {
                continue
            }
            if isCJKBreakable(prevScalar) || isCJKBreakable(currScalar) {
                continue
            }
            let activeTokenizer = tokenizer ?? CFStringTokenizerCreate(
                kCFAllocatorDefault,
                text as CFString,
                CFRange(location: 0, length: utf16Length),
                kCFStringTokenizerUnitLineBreak,
                locale as CFLocale
            )
            tokenizer = activeTokenizer
            guard let activeTokenizer else { return true }
            let tokenType = CFStringTokenizerGoToTokenAtIndex(activeTokenizer, start)
            if tokenType.isEmpty {
                return true
            }
            let tokenRange = CFStringTokenizerGetCurrentTokenRange(activeTokenizer)
            if tokenRange.location != start {
                return true
            }
        }
        return false
    }

    private static func measureLayout(
        for text: String,
        font: UIFont,
        kerning: CGFloat,
        width: CGFloat
    ) -> (lineStarts: [Int], maxUsedWidth: CGFloat) {
        let paragraphStyle = NSMutableParagraphStyle()
        paragraphStyle.lineBreakMode = .byWordWrapping

        let attributed = NSAttributedString(
            string: text,
            attributes: [
                .font: font,
                .kern: kerning,
                .paragraphStyle: paragraphStyle,
            ]
        )
        let textStorage = NSTextStorage(attributedString: attributed)
        let layoutManager = NSLayoutManager()
        let textContainer = NSTextContainer(size: CGSize(width: width, height: .greatestFiniteMagnitude))
        textContainer.lineFragmentPadding = 0
        textContainer.lineBreakMode = .byWordWrapping
        textContainer.maximumNumberOfLines = 0
        layoutManager.addTextContainer(textContainer)
        textStorage.addLayoutManager(layoutManager)

        let glyphRange = layoutManager.glyphRange(for: textContainer)
        var lineStarts: [Int] = []
        var maxUsedWidth: CGFloat = 0
        layoutManager.enumerateLineFragments(forGlyphRange: glyphRange) { _, usedRect, _, lineGlyphRange, _ in
            let charRange = layoutManager.characterRange(forGlyphRange: lineGlyphRange, actualGlyphRange: nil)
            lineStarts.append(charRange.location)
            maxUsedWidth = max(maxUsedWidth, usedRect.width)
        }
        return (lineStarts, maxUsedWidth)
    }

    private static func isCJKBreakable(_ scalar: Unicode.Scalar) -> Bool {
        if scalar.properties.isIdeographic {
            return true
        }
        switch scalar.value {
        case 0x3040 ... 0x309F,
             0x30A0 ... 0x30FF,
             0x31F0 ... 0x31FF,
             0xFF65 ... 0xFF9F:
            return true
        default:
            return false
        }
    }

    private static func clampedContentSizeCategory(for dynamicTypeSize: DynamicTypeSize) -> UIContentSizeCategory {
        switch dynamicTypeSize {
        case .xSmall: .extraSmall
        case .small: .small
        case .medium: .medium
        case .large: .large
        case .xLarge: .extraLarge
        default: .extraExtraLarge
        }
    }
}

struct HeadlineText: View {
    let text: String
    var textColor: Color = .textPrimary
    var accentColor: Color = .brandAccent
    var accentFont: ((CGFloat) -> Font)?
    var accentAction: (() -> Void)?

    private let fontSize: CGFloat = 30

    init(
        _ text: String,
        textColor: Color = .textPrimary,
        accentColor: Color = .brandAccent,
        accentFont: ((CGFloat) -> Font)? = nil,
        accentAction: (() -> Void)? = nil
    ) {
        self.text = text
        self.textColor = textColor
        self.accentColor = accentColor
        self.accentFont = accentFont
        self.accentAction = accentAction
    }

    var body: some View {
        AccentedText(
            text,
            font: Fonts.black(size: fontSize),
            fontColor: textColor,
            accentColor: accentColor,
            accentFont: accentFont?(fontSize),
            accentAction: accentAction
        )
        .kerning(-1)
        .environment(\._lineHeightMultiple, 0.83)
        .textCase(.uppercase)
        .padding(.bottom, -6)
    }
}

struct TitleText: View {
    let text: String
    var textColor: Color = .textPrimary
    var accentColor: Color = .brandAccent
    var accentFont: ((CGFloat) -> Font)?
    var accentAction: (() -> Void)?
    var kerning: CGFloat

    var lineHeight: CGFloat?

    private let fontSize: CGFloat = 22

    init(
        _ text: String,
        textColor: Color = .textPrimary,
        accentColor: Color = .brandAccent,
        accentFont: ((CGFloat) -> Font)? = nil,
        accentAction: (() -> Void)? = nil,
        kerning: CGFloat = 0.4,
        lineHeight: CGFloat? = nil
    ) {
        self.text = text
        self.lineHeight = lineHeight
        self.kerning = kerning
        self.textColor = textColor
        self.accentColor = accentColor
        self.accentFont = accentFont
        self.accentAction = accentAction
    }

    var body: some View {
        AccentedText(
            text,
            font: Fonts.bold(size: fontSize),
            fontColor: textColor,
            accentColor: accentColor,
            accentFont: accentFont?(fontSize),
            accentAction: accentAction
        )
        .transformEnvironment(\._lineHeightMultiple) { value in
            if let lineHeight, let font = UIFont(name: Fonts.bold, size: fontSize) {
                value = lineHeight / font.lineHeight
            }
        }
        .kerning(kerning)
    }
}

struct SubtitleText: View {
    @Environment(\._lineHeightMultiple) private var inheritedLineHeightMultiple
    let text: String
    var textColor: Color = .textPrimary
    var accentColor: Color = .brandAccent
    var accentFont: ((CGFloat) -> Font)?
    var accentAction: (() -> Void)?
    var kerning: CGFloat
    var lineHeight: CGFloat?

    private let fontSize: CGFloat = 17

    init(
        _ text: String,
        textColor: Color = .textPrimary,
        accentColor: Color = .brandAccent,
        accentFont: ((CGFloat) -> Font)? = nil,
        accentAction: (() -> Void)? = nil,
        kerning: CGFloat = 0.4,
        lineHeight: CGFloat? = nil
    ) {
        self.text = text
        self.textColor = textColor
        self.accentColor = accentColor
        self.accentFont = accentFont
        self.accentAction = accentAction
        self.kerning = kerning
        self.lineHeight = lineHeight
    }

    var body: some View {
        AccentedText(
            text,
            font: Fonts.bold(size: fontSize),
            fontColor: textColor,
            accentColor: accentColor,
            accentFont: accentFont?(fontSize),
            accentAction: accentAction
        )
        .kerning(kerning)
        .environment(\._lineHeightMultiple, lineHeight.map {
            $0 / (UIFont(name: Fonts.bold, size: fontSize)?.lineHeight ?? fontSize)
        } ?? inheritedLineHeightMultiple)
    }
}

struct BodyMText: View {
    @Environment(\._lineHeightMultiple) private var inheritedLineHeightMultiple
    let text: String
    var textColor: Color = .textSecondary
    var accentColor: Color = .white
    var accentFont: ((CGFloat) -> Font)?
    var accentAction: (() -> Void)?
    var kerning: CGFloat
    var lineHeight: CGFloat?

    private let fontSize: CGFloat = 17

    init(
        _ text: String,
        textColor: Color = .textSecondary,
        accentColor: Color = .white,
        accentFont: ((CGFloat) -> Font)? = nil,
        accentAction: (() -> Void)? = nil,
        kerning: CGFloat = 0.4,
        lineHeight: CGFloat? = nil
    ) {
        self.text = text
        self.textColor = textColor
        self.accentColor = accentColor
        self.accentFont = accentFont
        self.accentAction = accentAction
        self.kerning = kerning
        self.lineHeight = lineHeight
    }

    var body: some View {
        AccentedText(
            text,
            font: Fonts.regular(size: fontSize),
            fontColor: textColor,
            accentColor: accentColor,
            accentFont: accentFont?(fontSize),
            accentAction: accentAction
        )
        .kerning(kerning)
        .environment(\._lineHeightMultiple, lineHeight.map {
            $0 / (UIFont(name: Fonts.regular, size: fontSize)?.lineHeight ?? fontSize)
        } ?? inheritedLineHeightMultiple)
    }
}

struct BodyMSBText: View {
    let text: String
    var textColor: Color = .textPrimary
    var accentColor: Color = .brandAccent
    var accentFont: ((CGFloat) -> Font)?
    var accentAction: (() -> Void)?
    var kerning: CGFloat

    var lineHeight: CGFloat?

    private let fontSize: CGFloat = 17

    init(
        _ text: String,
        textColor: Color = .textPrimary,
        accentColor: Color = .brandAccent,
        accentFont: ((CGFloat) -> Font)? = nil,
        accentAction: (() -> Void)? = nil,
        kerning: CGFloat = 0.4,
        lineHeight: CGFloat? = nil
    ) {
        self.text = text
        self.lineHeight = lineHeight
        self.textColor = textColor
        self.accentColor = accentColor
        self.accentFont = accentFont
        self.accentAction = accentAction
        self.kerning = kerning
    }

    var body: some View {
        AccentedText(
            text,
            font: Fonts.semiBold(size: fontSize),
            fontColor: textColor,
            accentColor: accentColor,
            accentFont: accentFont?(fontSize),
            accentAction: accentAction
        )
        .transformEnvironment(\._lineHeightMultiple) { value in
            if let lineHeight, let font = UIFont(name: Fonts.semiBold, size: fontSize) {
                value = lineHeight / font.lineHeight
            }
        }
        .kerning(kerning)
    }
}

struct BodyMBoldText: View {
    let text: String
    var textColor: Color = .textSecondary
    var accentColor: Color = .brandAccent
    var accentFont: ((CGFloat) -> Font)?
    var accentAction: (() -> Void)?

    private let fontSize: CGFloat = 17

    init(
        _ text: String,
        textColor: Color = .textSecondary,
        accentColor: Color = .brandAccent,
        accentFont: ((CGFloat) -> Font)? = nil,
        accentAction: (() -> Void)? = nil
    ) {
        self.text = text
        self.textColor = textColor
        self.accentColor = accentColor
        self.accentFont = accentFont
        self.accentAction = accentAction
    }

    var body: some View {
        AccentedText(
            text,
            font: Fonts.bold(size: fontSize),
            fontColor: textColor,
            accentColor: accentColor,
            accentFont: accentFont?(fontSize),
            accentAction: accentAction
        )
        .kerning(0.4)
    }
}

struct BodySText: View {
    @Environment(\._lineHeightMultiple) private var inheritedLineHeightMultiple
    let text: String
    var textColor: Color = .textSecondary
    var accentColor: Color = .brandAccent
    var accentFont: ((CGFloat) -> Font)?
    var accentAction: (() -> Void)?
    var kerning: CGFloat
    var lineHeight: CGFloat?
    /// Off for addresses, whose x between digits would otherwise draw as ×.
    var contextualAlternates = true
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private let fontSize: CGFloat = 15

    init(
        _ text: String,
        textColor: Color = .textSecondary,
        accentColor: Color = .brandAccent,
        accentFont: ((CGFloat) -> Font)? = nil,
        accentAction: (() -> Void)? = nil,
        kerning: CGFloat = 0.4,
        lineHeight: CGFloat? = nil,
        contextualAlternates: Bool = true
    ) {
        self.text = text
        self.textColor = textColor
        self.accentColor = accentColor
        self.accentFont = accentFont
        self.accentAction = accentAction
        self.kerning = kerning
        self.lineHeight = lineHeight
        self.contextualAlternates = contextualAlternates
    }

    var body: some View {
        AccentedText(
            text,
            font: contextualAlternates
                ? Fonts.regular(size: fontSize)
                : Fonts.withoutContextualAlternates(Fonts.regular, size: fontSize, dynamicTypeSize: dynamicTypeSize),
            fontColor: textColor,
            accentColor: accentColor,
            accentFont: accentFont?(fontSize),
            accentAction: accentAction
        )
        .kerning(kerning)
        .environment(\._lineHeightMultiple, lineHeight.map {
            $0 / (UIFont(name: Fonts.regular, size: fontSize)?.lineHeight ?? fontSize)
        } ?? inheritedLineHeightMultiple)
    }
}

struct BodySSBText: View {
    let text: String
    var textColor: Color = .textPrimary
    var accentColor: Color = .brandAccent
    var accentFont: ((CGFloat) -> Font)?
    var accentAction: (() -> Void)?
    var kerning: CGFloat

    var lineHeight: CGFloat?
    /// Off for addresses, whose x between digits would otherwise draw as ×.
    var contextualAlternates = true
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private let fontSize: CGFloat = 15

    init(
        _ text: String,
        textColor: Color = .textPrimary,
        accentColor: Color = .brandAccent,
        accentFont: ((CGFloat) -> Font)? = nil,
        accentAction: (() -> Void)? = nil,
        kerning: CGFloat = 0.4,
        lineHeight: CGFloat? = nil,
        contextualAlternates: Bool = true
    ) {
        self.lineHeight = lineHeight
        self.contextualAlternates = contextualAlternates
        self.text = text
        self.kerning = kerning
        self.textColor = textColor
        self.accentColor = accentColor
        self.accentFont = accentFont
        self.accentAction = accentAction
    }

    var body: some View {
        AccentedText(
            text,
            font: contextualAlternates
                ? Fonts.semiBold(size: fontSize)
                : Fonts.withoutContextualAlternates(Fonts.semiBold, size: fontSize, dynamicTypeSize: dynamicTypeSize),
            fontColor: textColor,
            accentColor: accentColor,
            accentFont: accentFont?(fontSize),
            accentAction: accentAction
        )
        .transformEnvironment(\._lineHeightMultiple) { value in
            if let lineHeight, let font = UIFont(name: Fonts.semiBold, size: fontSize) {
                value = lineHeight / font.lineHeight
            }
        }
        .kerning(kerning)
        // .lineSpacing(0)
    }
}

struct CaptionText: View {
    let text: String
    var textColor: Color = .textSecondary
    var accentColor: Color = .brandAccent
    var accentFont: ((CGFloat) -> Font)?
    var accentAction: (() -> Void)?

    private let fontSize: CGFloat = 13

    init(
        _ text: String,
        textColor: Color = .textSecondary,
        accentColor: Color = .brandAccent,
        accentFont: ((CGFloat) -> Font)? = nil,
        accentAction: (() -> Void)? = nil
    ) {
        self.text = text
        self.textColor = textColor
        self.accentColor = accentColor
        self.accentFont = accentFont
    }

    var body: some View {
        AccentedText(
            text,
            font: Fonts.regular(size: fontSize),
            fontColor: textColor,
            accentColor: accentColor,
            accentFont: accentFont?(fontSize),
            accentAction: accentAction
        )
        .kerning(0.4)
    }
}

struct CaptionBText: View {
    let text: String
    var textColor: Color = .textSecondary
    var accentColor: Color = .brandAccent
    var accentFont: ((CGFloat) -> Font)?
    var accentAction: (() -> Void)?
    var kerning: CGFloat

    var lineHeight: CGFloat?

    private let fontSize: CGFloat = 13

    init(
        _ text: String,
        textColor: Color = .textSecondary,
        accentColor: Color = .brandAccent,
        accentFont: ((CGFloat) -> Font)? = nil,
        accentAction: (() -> Void)? = nil,
        kerning: CGFloat = 0.4,
        lineHeight: CGFloat? = nil
    ) {
        self.text = text
        self.lineHeight = lineHeight
        self.textColor = textColor
        self.accentColor = accentColor
        self.accentFont = accentFont
        self.accentAction = accentAction
        self.kerning = kerning
    }

    var body: some View {
        AccentedText(
            text,
            font: Fonts.semiBold(size: fontSize),
            fontColor: textColor,
            accentColor: accentColor,
            accentFont: accentFont?(fontSize),
            accentAction: accentAction
        )
        .transformEnvironment(\._lineHeightMultiple) { value in
            if let lineHeight, let font = UIFont(name: Fonts.semiBold, size: fontSize) {
                value = lineHeight / font.lineHeight
            }
        }
        .kerning(kerning)
    }
}

struct CaptionMText: View {
    let text: String
    var textColor: Color = .textSecondary
    var accentColor: Color = .brandAccent
    var accentFont: ((CGFloat) -> Font)?
    var accentAction: (() -> Void)?
    var kerning: CGFloat

    var lineHeight: CGFloat?

    private let fontSize: CGFloat = 13

    init(
        _ text: String,
        textColor: Color = .textSecondary,
        accentColor: Color = .brandAccent,
        accentFont: ((CGFloat) -> Font)? = nil,
        accentAction: (() -> Void)? = nil,
        kerning: CGFloat = 0.8,
        lineHeight: CGFloat? = nil
    ) {
        self.lineHeight = lineHeight
        self.text = text
        self.textColor = textColor
        self.accentColor = accentColor
        self.accentFont = accentFont
        self.kerning = kerning
    }

    var body: some View {
        AccentedText(
            text,
            font: Fonts.medium(size: fontSize),
            fontColor: textColor,
            accentColor: accentColor,
            accentFont: accentFont?(fontSize),
            accentAction: accentAction
        )
        .transformEnvironment(\._lineHeightMultiple) { value in
            if let lineHeight, let font = UIFont(name: Fonts.medium, size: fontSize) {
                value = lineHeight / font.lineHeight
            }
        }
        .kerning(kerning)
        .textCase(.uppercase)
    }
}

struct FootnoteText: View {
    let text: String
    var textColor: Color = .textSecondary
    var accentColor: Color = .brandAccent
    var accentFont: ((CGFloat) -> Font)?
    var accentAction: (() -> Void)?

    private let fontSize: CGFloat = 12

    init(
        _ text: String,
        textColor: Color = .textSecondary,
        accentColor: Color = .brandAccent,
        accentFont: ((CGFloat) -> Font)? = nil,
        accentAction: (() -> Void)? = nil
    ) {
        self.text = text
        self.textColor = textColor
        self.accentColor = accentColor
        self.accentFont = accentFont
        self.accentAction = accentAction
    }

    var body: some View {
        AccentedText(
            text,
            font: Fonts.medium(size: fontSize),
            fontColor: textColor,
            accentColor: accentColor,
            accentFont: accentFont?(fontSize),
            accentAction: accentAction
        )
        .kerning(0.4)
    }
}

struct AccentedText: View {
    let text: String
    let font: Font
    let fontColor: Color
    let accentColor: Color
    let accentFont: Font?
    let accentAction: (() -> Void)?

    init(
        _ text: String,
        font: Font = .system(size: 17),
        fontColor: Color = .primary,
        accentColor: Color = .accentColor,
        accentFont: Font? = nil,
        accentAction: (() -> Void)? = nil
    ) {
        self.text = text
        self.font = font
        self.fontColor = fontColor
        self.accentColor = accentColor
        self.accentFont = accentFont
        self.accentAction = accentAction
    }

    var body: some View {
        let parts = parseAccentTags(from: text)

        // If there's no accent action, use the simple concatenated text approach
        if accentAction == nil {
            let combinedText = parts.reduce(Text("")) { result, part in
                let selectedFont = part.isAccented ? (accentFont ?? font) : font
                let baseText = Text(part.text)
                    .font(selectedFont)
                    .foregroundColor(part.isAccented ? accentColor : fontColor)

                return result + baseText
            }
            combinedText
            // .background(Color.gray3)
        } else {
            // Use a flexible layout that allows tap gestures
            FlexibleTextView(
                parts: parts, font: font, fontColor: fontColor, accentColor: accentColor, accentFont: accentFont, accentAction: accentAction
            )
        }
    }

    private func parseAccentTags(from text: String) -> [TextPart] {
        var parts: [TextPart] = []
        var currentIndex = text.startIndex

        while currentIndex < text.endIndex {
            if let accentStartRange = text[currentIndex...].range(of: "<accent>") {
                // Add text before the accent tag
                let beforeAccent = String(text[currentIndex ..< accentStartRange.lowerBound])
                if !beforeAccent.isEmpty {
                    parts.append(TextPart(text: beforeAccent, isAccented: false))
                }

                // Find the end of accent tag
                if let accentEndRange = text[accentStartRange.upperBound...].range(of: "</accent>") {
                    // Get the accented text
                    let accentedText = String(text[accentStartRange.upperBound ..< accentEndRange.lowerBound])
                    parts.append(TextPart(text: accentedText, isAccented: true))
                    currentIndex = accentEndRange.upperBound
                } else {
                    // No closing tag found, treat rest as normal text
                    let remainingText = String(text[accentStartRange.lowerBound...])
                    parts.append(TextPart(text: remainingText, isAccented: false))
                    break
                }
            } else {
                // No more accent tags, add remaining text
                let remainingText = String(text[currentIndex...])
                parts.append(TextPart(text: remainingText, isAccented: false))
                break
            }
        }

        return parts
    }
}

private struct TextPart {
    let text: String
    let isAccented: Bool
}

private struct FlexibleTextView: View {
    let parts: [TextPart]
    let font: Font
    let fontColor: Color
    let accentColor: Color
    let accentFont: Font?
    let accentAction: (() -> Void)?

    var body: some View {
        Text(createAttributedString())
            .environment(
                \.openURL,
                OpenURLAction { url in
                    if url.absoluteString == "bitkit://accent-tap" {
                        accentAction?()
                        return .handled
                    }
                    return .systemAction
                }
            )
    }

    private func createAttributedString() -> AttributedString {
        var result = AttributedString()

        for part in parts {
            var attributedPart = AttributedString(part.text)

            if part.isAccented {
                attributedPart.font = accentFont ?? font
                attributedPart.foregroundColor = accentColor
                if accentAction != nil {
                    attributedPart.link = URL(string: "bitkit://accent-tap")
                }
            } else {
                attributedPart.font = font
                attributedPart.foregroundColor = fontColor
            }

            result.append(attributedPart)
        }

        return result
    }
}

#Preview {
    ScrollView {
        HStack {
            DisplayText("Display Text With An\n<accent>Accent</accent> Over Here")
                .background(Color.red.opacity(0.1))

            DisplayText("Display Text With An\n<accent>Accent</accent> Over Here")
                .background(Color.blue.opacity(0.1))
        }
        .padding(.bottom, 20)

        HStack {
            DisplayText("One")
                .background(Color.red.opacity(0.1))

            DisplayText("Two")
                .background(Color.blue.opacity(0.1))
        }
        .padding(.bottom, 20)

        DisplayText("Display Text With An\n<accent>Accent</accent> Over Here")
            .background(Color.orange.opacity(0.1))
            .padding(.bottom, 20)

        DisplayText("Display Style With An\n<accent>Accent</accent> Over Here")
            .background(Color.green.opacity(0.1))
            .padding(.bottom, 20)

        BodyMText(
            "This is body text with a\n<accent>tappable link</accent> inside",
            accentAction: {
                print("Accent text was tapped!")
            }
        )
        .background(Color.purple.opacity(0.1))
        .padding(.bottom, 20)
    }
    .padding()
}
