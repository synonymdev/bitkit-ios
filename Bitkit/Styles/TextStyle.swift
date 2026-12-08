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

    private let fontSize: CGFloat = 44

    init(
        _ text: String,
        textColor: Color = .textPrimary,
        accentColor: Color = .brandAccent,
        accentFont: ((CGFloat) -> Font)? = nil,
        accentAction: (() -> Void)? = nil,
        fillsWidth: Bool = true,
        kerning: CGFloat = -1,
        lineHeight: CGFloat? = nil
    ) {
        self.text = text
        self.textColor = textColor
        self.accentColor = accentColor
        self.accentFont = accentFont
        self.accentAction = accentAction
        self.fillsWidth = fillsWidth
        self.kerning = kerning
        self.lineHeight = lineHeight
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
        .kerning(kerning)
        .environment(\._lineHeightMultiple, lineHeight.map {
            $0 / (UIFont(name: Fonts.black, size: fontSize)?.lineHeight ?? fontSize)
        } ?? 0.83)
        .textCase(.uppercase)
        .padding(.bottom, -9)
        .frame(maxWidth: fillsWidth ? .infinity : nil, alignment: .leading)
        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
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
