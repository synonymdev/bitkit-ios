import SwiftUI

struct TransferUnavailableSheetItem: SheetItem {
    let id: SheetID = .transferUnavailable
    let size: SheetSize = .large
}

/// Shown instead of a transfer to spending while Spark cannot take one.
struct TransferUnavailableSheet: View {
    @EnvironmentObject private var sheets: SheetViewModel
    let config: TransferUnavailableSheetItem

    var body: some View {
        Sheet(id: .transferUnavailable, data: config) {
            SheetIntro(
                navTitle: t("lightning__transfer_unavailable__nav_title"),
                title: t("lightning__transfer_unavailable__title"),
                description: t("lightning__transfer_unavailable__text"),
                image: "lightning",
                continueText: t("common__continue"),
                cancelText: t("common__learn_more"),
                accentColor: .purpleAccent,
                testID: "TransferUnavailable",
                cancelTestID: "TransferUnavailableLearnMore",
                continueTestID: "TransferUnavailableContinue",
                onCancel: {
                    if let url = URL(string: Env.blocktankSunsetUrl) {
                        UIApplication.shared.open(url)
                    }
                },
                onContinue: {
                    sheets.hideSheet()
                }
            )
        }
    }
}
