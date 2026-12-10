import SwiftUI

enum Fonts {
    static let regular = "InterTight-Regular"
    static let medium = "InterTight-Medium"
    static let semiBold = "InterTight-SemiBold"
    static let bold = "InterTight-Bold"
    static let extraBold = "InterTight-ExtraBold"
    static let black = "InterTight-Black"

    static func regular(size: CGFloat) -> Font {
        Font.custom(regular, size: size)
    }

    static func medium(size: CGFloat) -> Font {
        Font.custom(medium, size: size)
    }

    static func semiBold(size: CGFloat) -> Font {
        Font.custom(semiBold, size: size)
    }

    static func bold(size: CGFloat) -> Font {
        Font.custom(bold, size: size)
    }

    static func extraBold(size: CGFloat) -> Font {
        Font.custom(extraBold, size: size)
    }

    static func black(size: CGFloat) -> Font {
        Font.custom(black, size: size)
    }

    /// Inter Tight draws an x between digits as ×. Addresses turn its contextual alternates off so they show the
    /// characters they hold. A UIFont-backed Font has a fixed size, so it is scaled here as `Font.custom` would be.
    static func withoutContextualAlternates(_ name: String, size: CGFloat, dynamicTypeSize: DynamicTypeSize) -> Font {
        let scaled = scaledSize(size, for: dynamicTypeSize)
        let descriptor = UIFontDescriptor(name: name, size: scaled).addingAttributes([
            .featureSettings: [[
                UIFontDescriptor.FeatureKey.type: kContextualAlternatesType,
                UIFontDescriptor.FeatureKey.selector: kContextualAlternatesOffSelector,
            ]],
        ])
        return Font(UIFont(descriptor: descriptor, size: scaled))
    }

    /// The size `Font.custom(_:size:)` renders at: relative to the body text style.
    static func scaledSize(_ size: CGFloat, for dynamicTypeSize: DynamicTypeSize) -> CGFloat {
        let traits = UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(dynamicTypeSize))
        return UIFontMetrics(forTextStyle: .body).scaledFont(for: .systemFont(ofSize: size), compatibleWith: traits).pointSize
    }
}
