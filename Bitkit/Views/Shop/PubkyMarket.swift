import SwiftUI
import WebKit

struct PubkyMarket: View {
    @EnvironmentObject private var app: AppViewModel
    @EnvironmentObject private var navigation: NavigationViewModel

    let categoryId: String?

    @State private var webView: WKWebView?
    @State private var isLoading = true

    private let navTitle = t("other__shop__market__nav_title")

    var body: some View {
        VStack(spacing: 0) {
            NavigationBar(title: navTitle, onBack: goBack)
                .padding(.horizontal, 16)

            if let url = PubkyMarketOrigin.url(categoryId: categoryId) {
                ZStack {
                    PubkyMarketWebView(url: url, webView: $webView, isLoading: $isLoading) { link in
                        app.retainDeepLink(link)
                    }

                    if isLoading {
                        ProgressView()
                            .tint(.white)
                    }
                }
            }
        }
        .navigationBarHidden(true)
        .offlineOverlay(title: navTitle)
    }

    private func goBack() {
        if let webView, webView.canGoBack {
            webView.goBack()
        } else {
            navigation.navigateBack()
        }
    }
}
