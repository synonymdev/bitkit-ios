import SwiftUI

struct SheetIntro: View {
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

            VStack(spacing: 0) {
                Spacer()

                Image(image)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: UIScreen.main.bounds.width * 0.8)
                    .frame(maxHeight: 256)
                    .padding(.bottom, 32)
                    .accessibilityIdentifier("\(baseTestID)Image")

                DisplayText(title, accentColor: accentColor)
                    .padding(.bottom, 14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("\(baseTestID)Title")

                BodyMText(description, accentFont: accentFont)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("\(baseTestID)Description")
            }

            buttonStack
                .padding(.top, 32)
        }
        .padding(.horizontal, 32)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(baseTestID)
    }

    private var continueButtonTestID: String {
        continueTestID ?? "\(baseTestID)Continue"
    }

    @ViewBuilder
    private var buttonStack: some View {
        if let cancelText, let onCancel {
            HStack(alignment: .center, spacing: 16) {
                CustomButton(title: cancelText, variant: .secondary) {
                    onCancel()
                }
                .accessibilityIdentifier(cancelTestID ?? "\(baseTestID)Cancel")

                CustomButton(title: continueText, isLoading: isContinuing) {
                    onContinue()
                }
                .accessibilityIdentifier(continueButtonTestID)
            }
        } else {
            CustomButton(title: continueText, isLoading: isContinuing) {
                onContinue()
            }
            .accessibilityIdentifier(continueButtonTestID)
        }
    }
}
