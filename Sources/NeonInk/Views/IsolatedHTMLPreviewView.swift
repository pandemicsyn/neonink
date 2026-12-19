import AppKit
import SwiftUI
import WebKit
import NeonInkCore

struct IsolatedHTMLPreviewView: NSViewRepresentable {
    let documentURL: URL
    let libraryRootURL: URL
    let onBlockedNavigation: (String) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> WKWebView {
        let config = HTMLIsolation.makeIsolatedWebViewConfiguration()
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.allowsBackForwardNavigationGestures = false
        webView.setAccessibilityLabel("Isolated HTML report preview")
        context.coordinator.webView = webView
        context.coordinator.installContentRulesAndLoad(documentURL: documentURL, libraryRootURL: libraryRootURL)
        return webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        context.coordinator.parent = self
        if context.coordinator.loadedURL != documentURL || context.coordinator.loadedRootURL != libraryRootURL {
            context.coordinator.installContentRulesAndLoad(documentURL: documentURL, libraryRootURL: libraryRootURL)
        }
    }

    final class Coordinator: NSObject, WKNavigationDelegate {
        var parent: IsolatedHTMLPreviewView
        weak var webView: WKWebView?
        var loadedURL: URL?
        var loadedRootURL: URL?
        private var rulesInstalled = false

        init(_ parent: IsolatedHTMLPreviewView) {
            self.parent = parent
        }

        func installContentRulesAndLoad(documentURL: URL, libraryRootURL: URL) {
            loadedURL = documentURL
            loadedRootURL = libraryRootURL
            guard let webView else { return }

            if rulesInstalled {
                loadIsolatedDocument(in: webView, documentURL: documentURL, libraryRootURL: libraryRootURL)
                return
            }

            WKContentRuleListStore.default()?.compileContentRuleList(
                forIdentifier: "app.neonink.isolated-html.block-remote",
                encodedContentRuleList: HTMLIsolation.blockAllRemoteContentRuleListJSON
            ) { [weak self, weak webView] ruleList, _ in
                DispatchQueue.main.async {
                    guard let self, let webView else { return }
                    if let ruleList {
                        webView.configuration.userContentController.add(ruleList)
                    }
                    self.rulesInstalled = true
                    self.loadIsolatedDocument(in: webView, documentURL: documentURL, libraryRootURL: libraryRootURL)
                }
            }
        }

        private func loadIsolatedDocument(in webView: WKWebView, documentURL: URL, libraryRootURL: URL) {
            webView.loadFileURL(documentURL, allowingReadAccessTo: libraryRootURL)
        }

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            preferences: WKWebpagePreferences,
            decisionHandler: @escaping (WKNavigationActionPolicy, WKWebpagePreferences) -> Void
        ) {
            // Always enforce scripts disabled on every navigation in isolated preview
            preferences.allowsContentJavaScript = false

            guard let targetURL = navigationAction.request.url,
                  let docURL = loadedURL,
                  let rootURL = loadedRootURL else {
                decisionHandler(.cancel, preferences)
                return
            }

            if HTMLIsolation.isAllowedNavigation(url: targetURL, documentURL: docURL, libraryRootURL: rootURL) {
                decisionHandler(.allow, preferences)
            } else {
                let desc = targetURL.absoluteString
                DispatchQueue.main.async { [weak self] in
                    self?.parent.onBlockedNavigation("Blocked navigation in isolated preview: \(desc)")
                }
                decisionHandler(.cancel, preferences)
            }
        }
    }
}
