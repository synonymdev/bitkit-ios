import SwiftUI
import WebKit

/// Pubky Market in a web view: Market pages stay inside, app links (such as `pubkyauth://`) go to Bitkit,
/// other sites open in the browser, and the staging Basic auth challenge is answered from `Env.pubkyStagingAuth`.
struct PubkyMarketWebView: UIViewRepresentable {
    let url: URL
    @Binding var webView: WKWebView?
    @Binding var isLoading: Bool
    var onAppLink: (URL) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeUIView(context: Context) -> WKWebView {
        let wkWebView = WKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        wkWebView.navigationDelegate = context.coordinator
        wkWebView.uiDelegate = context.coordinator
        wkWebView.allowsBackForwardNavigationGestures = true
        wkWebView.isOpaque = false
        wkWebView.backgroundColor = .black
        wkWebView.scrollView.backgroundColor = .black
        wkWebView.accessibilityIdentifier = "PubkyMarketWebView"
        DispatchQueue.main.async { webView = wkWebView }
        wkWebView.load(URLRequest(url: url))
        return wkWebView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {}

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        private static let maxAuthAttempts = 2

        private let parent: PubkyMarketWebView
        private var authAttempts = 0

        init(_ parent: PubkyMarketWebView) {
            self.parent = parent
        }

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
        ) {
            let url = navigationAction.request.url
            let isMainFrame = navigationAction.targetFrame?.isMainFrame ?? true
            decisionHandler(handle(url, isMainFrame: isMainFrame) ? .allow : .cancel)
        }

        func webView(
            _ webView: WKWebView,
            createWebViewWith configuration: WKWebViewConfiguration,
            for navigationAction: WKNavigationAction,
            windowFeatures: WKWindowFeatures
        ) -> WKWebView? {
            if handle(navigationAction.request.url, isMainFrame: true) {
                webView.load(navigationAction.request)
            }
            return nil
        }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            parent.isLoading = true
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            authAttempts = 0
            parent.isLoading = false
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            parent.isLoading = false
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            Logger.warn("Failed to load the Market: \(error)", context: "PubkyMarketWebView")
            parent.isLoading = false
        }

        func webView(
            _ webView: WKWebView,
            didReceive challenge: URLAuthenticationChallenge,
            completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
        ) {
            let space = challenge.protectionSpace
            guard space.authenticationMethod == NSURLAuthenticationMethodHTTPBasic else {
                completionHandler(.performDefaultHandling, nil)
                return
            }
            let credentials = PubkyMarketOrigin.credentials(from: Env.pubkyStagingAuth)
            let stagingHost = PubkyMarketOrigin.stagingHost()
            guard let credentials, let stagingHost, space.host.caseInsensitiveCompare(stagingHost) == .orderedSame,
                  authAttempts < Self.maxAuthAttempts
            else {
                Logger.warn("Cancelled HTTP auth for '\(space.host)', credentials set: '\(credentials != nil)'", context: "PubkyMarketWebView")
                completionHandler(.cancelAuthenticationChallenge, nil)
                return
            }
            authAttempts += 1
            completionHandler(.useCredential, URLCredential(user: credentials.user, password: credentials.password, persistence: .forSession))
        }

        private func handle(_ url: URL?, isMainFrame: Bool) -> Bool {
            switch PubkyMarketOrigin.linkAction(for: url, isMainFrame: isMainFrame) {
            case .allow:
                return true
            case .openExternally:
                if let url {
                    UIApplication.shared.open(url)
                }
                return false
            case .handInApp:
                if let url {
                    parent.onAppLink(url)
                }
                return false
            }
        }
    }
}
