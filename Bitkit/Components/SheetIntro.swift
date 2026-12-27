import SwiftUI

struct SheetIntro: View {
    /// A few lines of the description, which buttons that stay in place have to leave room for.
    @ScaledMetric(relativeTo: .body) private var fewLines: CGFloat = 88

    let navTitle: String
    let title: String
    let description: String
    let image: String
    let continueText: String
    let cancelText: String?
    let accentColor: Color
    let accentFont: ((CGFloat) -> Font)?
    let testID: String?
    let cancelTestID: String?
    let continueTestID: String?
    let showBackButton: Bool
    /// Whether what the user chose to go on with still runs.
    let isContinuing: Bool
    let onCancel: (() -> Void)?
    let onContinue: () -> Void
    private var baseTestID: String {
        testID ?? "SheetIntro"
    }

    init(
        navTitle: String,
        title: String,
        description: String,
        image: String,
        continueText: String,
        cancelText: String? = nil,
        accentColor: Color = .brandAccent,
        accentFont: ((CGFloat) -> Font)? = nil,
        testID: String? = nil,
        cancelTestID: String? = nil,
        continueTestID: String? = nil,
        showBackButton: Bool = false,
        isContinuing: Bool = false,
        onCancel: (() -> Void)? = nil,
        onContinue: @escaping () -> Void
    ) {
        self.navTitle = navTitle
        self.title = title
        self.description = description
        self.image = image
        self.continueText = continueText
        self.cancelText = cancelText
        self.accentColor = accentColor
        self.accentFont = accentFont
        self.testID = testID
        self.cancelTestID = cancelTestID
        self.continueTestID = continueTestID
        self.showBackButton = showBackButton
        self.isContinuing = isContinuing
        self.onCancel = onCancel
        self.onContinue = onContinue
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SheetHeader(title: navTitle, showBackButton: showBackButton)

            // Texts that don't fit even without the image scroll above the buttons, or together with them where the buttons would leave
            // hardly a line to read.
            ViewThatFits(in: .vertical) {
                IntroLayout(fewLines: fewLines) {
                    Image(image)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(maxWidth: UIScreen.main.bounds.width * 0.8, maxHeight: 256)
                        .padding(IntroLayout.imageMargins)
                        .accessibilityIdentifier("\(baseTestID)Image")

                    scrolling { texts }
                    buttonStack
                }

                scrolling {
                    texts
                    buttonStack
                }
            }
        }
        .padding(.horizontal, 32)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(baseTestID)
    }

    private var texts: some View {
        VStack(spacing: 0) {
            DisplayText(title, accentColor: accentColor)
                .padding(.bottom, 14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityIdentifier("\(baseTestID)Title")

            BodyMText(description, accentFont: accentFont)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityIdentifier("\(baseTestID)Description")
        }
    }

    /// Starts at the top again with another description.
    private func scrolling(@ViewBuilder _ content: () -> some View) -> some View {
        ScrollView(showsIndicators: false) {
            VStack(spacing: 0, content: content)
        }
        .scrollBounceBehavior(.basedOnSize)
        .id(description)
    }

    private var continueButtonTestID: String {
        continueTestID ?? "\(baseTestID)Continue"
    }

    private var buttonStack: some View {
        StackingButtons {
            if let cancelText, let onCancel {
                CustomButton(title: cancelText, variant: .secondary) {
                    onCancel()
                }
                .accessibilityIdentifier(cancelTestID ?? "\(baseTestID)Cancel")
            }

            // Keeps the room of its label while it works, so no button moves under the finger.
            CustomButton(title: continueText) {}
                .hidden()
                .overlay {
                    CustomButton(title: continueText, isLoading: isContinuing) {
                        onContinue()
                    }
                    .accessibilityIdentifier(continueButtonTestID)
                }
        }
        .padding(.top, 32)
    }
}

/// An image above texts, above buttons that stay at the bottom. The buttons have their room first, then the texts, and the image shrinks
/// to what is left.
private struct IntroLayout: Layout {
    static let imageMargins = EdgeInsets(top: 8, leading: 0, bottom: 32, trailing: 0)

    /// What the texts need at least.
    let fewLines: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache _: inout ()) -> CGSize {
        let width = proposal.replacingUnspecifiedDimensions().width
        return CGSize(width: width, height: proposal.height ?? fewLines + height(of: subviews[2], width: width))
    }

    func placeSubviews(in bounds: CGRect, proposal _: ProposedViewSize, subviews: Subviews, cache _: inout ()) {
        let (image, texts, buttons) = (subviews[0], subviews[1], subviews[2])
        let room = bounds.height - height(of: buttons, width: bounds.width)
        let left = room - height(of: texts, width: bounds.width)
        let imageHeight = left > Self.imageMargins.top + Self.imageMargins.bottom ? left : 0
        let top = CGPoint(x: bounds.minX, y: bounds.minY + imageHeight)
        image.place(at: CGPoint(x: bounds.midX, y: top.y), anchor: .bottom, proposal: ProposedViewSize(width: bounds.width, height: imageHeight))
        texts.place(at: top, proposal: ProposedViewSize(width: bounds.width, height: room - imageHeight))
        buttons.place(
            at: CGPoint(x: bounds.minX, y: bounds.maxY), anchor: .bottomLeading, proposal: ProposedViewSize(width: bounds.width, height: nil)
        )
    }

    private func height(of subview: LayoutSubview, width: CGFloat) -> CGFloat {
        subview.sizeThatFits(ProposedViewSize(width: width, height: nil)).height
    }
}
