import Foundation
import WebKit

public enum HTMLIsolation {
    public static let blockRemoteRuleListIdentifier: String = "app.neonink.isolated-html.block-remote"

    /// WebKit Content Rule List JSON blocking all remote network schemes (`http`, `https`, `ws`, `wss`).
    public static let blockAllRemoteContentRuleListJSON: String = """
    [
      {
        "trigger": {
          "url-filter": "^http://.*"
        },
        "action": {
          "type": "block"
        }
      },
      {
        "trigger": {
          "url-filter": "^https://.*"
        },
        "action": {
          "type": "block"
        }
      },
      {
        "trigger": {
          "url-filter": "^ws://.*"
        },
        "action": {
          "type": "block"
        }
      },
      {
        "trigger": {
          "url-filter": "^wss://.*"
        },
        "action": {
          "type": "block"
        }
      }
    ]
    """

    public static let strictCSPMetaTag: String =
        "<meta http-equiv=\"Content-Security-Policy\" content=\"default-src 'none'; style-src 'unsafe-inline' file:; img-src file: data:; font-src file: data:; script-src 'none'; connect-src 'none'; frame-src 'none'; object-src 'none'; media-src 'none'; base-uri 'none';\">"

    private static let pairedScriptRegex: NSRegularExpression = {
        try! NSRegularExpression(
            pattern: #"<script\b[^>]*>[\s\S]*?</script\s*>"#,
            options: [.caseInsensitive]
        )
    }()

    private static let selfClosingScriptRegex: NSRegularExpression = {
        try! NSRegularExpression(
            pattern: #"<script\b[^>]*/>"#,
            options: [.caseInsensitive]
        )
    }()

    private static let unclosedScriptRegex: NSRegularExpression = {
        try! NSRegularExpression(
            pattern: #"<script\b[^>]*>[\s\S]*$"#,
            options: [.caseInsensitive]
        )
    }()

    private static let metaRefreshRegex: NSRegularExpression = {
        try! NSRegularExpression(
            pattern: #"<meta\b[^>]*\bhttp-equiv\s*=\s*(?:"refresh"|'refresh'|refresh\b)[^>]*>"#,
            options: [.caseInsensitive]
        )
    }()

    private static let headOpenTagRegex: NSRegularExpression = {
        try! NSRegularExpression(
            pattern: #"<head\b[^>]*>"#,
            options: [.caseInsensitive]
        )
    }()

    /// Defensively removes `<script>` blocks and `<meta http-equiv="refresh">` tags,
    /// then injects `strictCSPMetaTag` inside `<head>` (or at the start of the document
    /// if no `<head>` tag exists), preserving authored styles and colors intact.
    public static func prepareIsolatedHTML(_ rawHTML: String) -> String {
        var sanitized = rawHTML
        sanitized = removingMatches(of: pairedScriptRegex, in: sanitized)
        sanitized = removingMatches(of: selfClosingScriptRegex, in: sanitized)
        sanitized = removingMatches(of: unclosedScriptRegex, in: sanitized)
        sanitized = removingMatches(of: metaRefreshRegex, in: sanitized)

        let nsSanitized = sanitized as NSString
        let fullRange = NSRange(location: 0, length: nsSanitized.length)
        if let headMatch = headOpenTagRegex.firstMatch(in: sanitized, options: [], range: fullRange) {
            let insertionPoint = NSMaxRange(headMatch.range)
            let mutable = NSMutableString(string: sanitized)
            mutable.insert("\n\(strictCSPMetaTag)", at: insertionPoint)
            return mutable as String
        }

        return "\(strictCSPMetaTag)\n\(sanitized)"
    }

    /// Permits navigation ONLY to `about:blank` or the exact canonical `documentURL`
    /// (same canonical file path within `libraryRootURL`, optional `#fragment` change).
    public static func isAllowedNavigation(
        url: URL,
        documentURL: URL,
        libraryRootURL: URL
    ) -> Bool {
        if url.absoluteString.lowercased() == "about:blank" {
            return true
        }

        guard url.isFileURL else {
            return false
        }
        if let host = url.host, !host.isEmpty {
            return false
        }
        if url.query != nil {
            return false
        }

        let canonicalRoot = LibraryFileSystem.canonicalDirectoryURL(for: libraryRootURL)
        let canonicalDocument = URL(fileURLWithPath: documentURL.path)
            .standardizedFileURL
            .resolvingSymlinksInPath()
            .standardizedFileURL
        let canonicalTarget = URL(fileURLWithPath: url.path)
            .standardizedFileURL
            .resolvingSymlinksInPath()
            .standardizedFileURL

        guard LibraryFileSystem.pathComponentsContain(root: canonicalRoot, candidate: canonicalDocument),
              LibraryFileSystem.pathComponentsContain(root: canonicalRoot, candidate: canonicalTarget) else {
            return false
        }

        return canonicalTarget.path == canonicalDocument.path
    }

    /// Builds a non-persistent `WKWebViewConfiguration` with JavaScript disabled,
    /// popup windows blocked, and zero `WKScriptMessageHandler` native bridges.
    @MainActor
    public static func makeIsolatedWebViewConfiguration() -> WKWebViewConfiguration {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()

        let webpagePreferences = WKWebpagePreferences()
        webpagePreferences.allowsContentJavaScript = false
        configuration.defaultWebpagePreferences = webpagePreferences

        let preferences = WKPreferences()
        preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.preferences = preferences

        configuration.userContentController = WKUserContentController()
        return configuration
    }

    /// Compiles a WebKit content rule list using the supplied `WKContentRuleListStore` provider.
    /// Fails closed when the store is unavailable, compilation fails, or WebKit returns a nil rule list.
    @MainActor
    public static func makeContentRuleCompiler(
        storeProvider: @escaping @MainActor () -> WKContentRuleListStore? = { WKContentRuleListStore.default() }
    ) -> ContentRuleCompiler {
        { identifier, encodedRuleList, completion in
            guard let store = storeProvider() else {
                completion(.missingStore)
                return
            }

            store.compileContentRuleList(
                forIdentifier: identifier,
                encodedContentRuleList: encodedRuleList
            ) { ruleList, error in
                let outcome: ContentRuleCompilationResult
                if let error {
                    outcome = .failed(error.localizedDescription)
                } else if let ruleList {
                    outcome = .compiled(ruleList)
                } else {
                    outcome = .emptyRuleList
                }
                DispatchQueue.main.async {
                    completion(outcome)
                }
            }
        }
    }

    private static func removingMatches(
        of regex: NSRegularExpression,
        in input: String
    ) -> String {
        let range = NSRange(location: 0, length: (input as NSString).length)
        return regex.stringByReplacingMatches(in: input, options: [], range: range, withTemplate: "")
    }
}

public enum ContentRuleCompilationResult {
    case compiled(WKContentRuleList)
    case missingStore
    case failed(String)
    case emptyRuleList
}

public typealias ContentRuleCompiler = @MainActor (
    _ identifier: String,
    _ encodedRuleList: String,
    _ completion: @escaping @MainActor (ContentRuleCompilationResult) -> Void
) -> Void

public enum IsolatedHTMLPreviewFailure: Equatable, Sendable {
    case missingContentRuleStore
    case ruleCompilationFailed(String)
    case ruleListUnavailable

    public var title: String {
        "Isolated HTML Preview Unavailable"
    }

    public var message: String {
        switch self {
        case .missingContentRuleStore:
            return "WebKit’s content rule store is unavailable, so remote network blocking could not be enforced. The HTML file was not loaded for safety."
        case .ruleCompilationFailed(let detail):
            return "WebKit could not compile the remote-blocking content rules (\(detail)). The HTML file was not loaded for safety."
        case .ruleListUnavailable:
            return "WebKit did not return compiled remote-blocking content rules. The HTML file was not loaded for safety."
        }
    }
}

public enum IsolatedHTMLPreviewState: Equatable, Sendable {
    case idle
    case preparing
    case loaded(URL)
    case failed(IsolatedHTMLPreviewFailure)
}

/// Fail-closed controller for `WKWebView` isolated HTML previews.
/// - Never loads an HTML document until the remote-blocking `WKContentRuleList` has compiled and been installed.
/// - Fails closed on missing `WKContentRuleListStore`, compilation errors, or nil rule lists.
/// - Tracks a monotonic request generation so stale async completions can never load old files or overwrite newer state.
@MainActor
public final class IsolatedHTMLPreviewController: NSObject, WKNavigationDelegate {
    public typealias DocumentLoadHandler = @MainActor (WKWebView, URL, URL) -> Void
    public typealias NavigationLoadHandler = @MainActor (WKWebView, URL, URL) -> WKNavigation?

    public weak var webView: WKWebView?
    public private(set) var state: IsolatedHTMLPreviewState = .idle
    public private(set) var hasInstalledContentRules: Bool = false
    public private(set) var activeDocumentURL: URL?
    public private(set) var activeLibraryRootURL: URL?
    public private(set) var activeContentRevision: String?

    public var onStateChange: (@MainActor (IsolatedHTMLPreviewState) -> Void)?
    public var onBlockedNavigation: (@MainActor (String) -> Void)?
    public var onNavigationDidFinish: (@MainActor (URL?) -> Void)?
    /// Fires ONLY when the active `WKNavigation` actually finishes loading the active document URL
    /// with content rules installed (never before navigation starts, never on failure, never for stale navigations).
    public var onDocumentNavigationDidFinish: (@MainActor (URL, String?) -> Void)?
    public var onNavigationDidFail: (@MainActor (Error) -> Void)?

    private let ruleListIdentifier: String
    private let encodedRuleList: String
    private let ruleCompiler: ContentRuleCompiler
    private let navigationLoadHandler: NavigationLoadHandler
    private let usesCustomLoadHandler: Bool
    private var requestGeneration: UInt64 = 0
    private weak var activeNavigation: WKNavigation?
    private var activeNavigationGeneration: UInt64 = 0
    private var hasPendingActiveNavigation: Bool = false
    private var expectsSpecificNavigation: Bool = false

    public init(
        ruleListIdentifier: String = HTMLIsolation.blockRemoteRuleListIdentifier,
        encodedRuleList: String = HTMLIsolation.blockAllRemoteContentRuleListJSON,
        ruleCompiler: ContentRuleCompiler? = nil,
        loadHandler: DocumentLoadHandler? = nil,
        navigationLoadHandler: NavigationLoadHandler? = nil
    ) {
        self.ruleListIdentifier = ruleListIdentifier
        self.encodedRuleList = encodedRuleList
        self.ruleCompiler = ruleCompiler ?? HTMLIsolation.makeContentRuleCompiler()
        if let navigationLoadHandler {
            self.navigationLoadHandler = navigationLoadHandler
            self.usesCustomLoadHandler = true
        } else if let loadHandler {
            self.navigationLoadHandler = { webView, documentURL, libraryRootURL in
                loadHandler(webView, documentURL, libraryRootURL)
                return nil
            }
            self.usesCustomLoadHandler = true
        } else {
            self.navigationLoadHandler = { webView, documentURL, libraryRootURL in
                webView.loadFileURL(documentURL, allowingReadAccessTo: libraryRootURL)
            }
            self.usesCustomLoadHandler = false
        }
        super.init()
    }

    public func attach(webView: WKWebView) {
        if self.webView === webView {
            webView.navigationDelegate = self
            return
        }
        invalidate()
        self.webView = webView
        webView.navigationDelegate = self
    }

    /// Returns `true` when `load(documentURL:libraryRootURL:contentRevision:forceReload:)`
    /// will start a new load for the attached web view rather than returning early.
    public func willStartLoad(
        documentURL: URL,
        libraryRootURL: URL,
        contentRevision: String? = nil,
        forceReload: Bool = false
    ) -> Bool {
        guard webView != nil else { return false }
        return !isDuplicateActiveLoad(
            documentURL: documentURL,
            libraryRootURL: libraryRootURL,
            contentRevision: contentRevision,
            forceReload: forceReload
        )
    }

    @discardableResult
    public func load(
        documentURL: URL,
        libraryRootURL: URL,
        contentRevision: String? = nil,
        forceReload: Bool = false
    ) -> Bool {
        if isDuplicateActiveLoad(
            documentURL: documentURL,
            libraryRootURL: libraryRootURL,
            contentRevision: contentRevision,
            forceReload: forceReload
        ) {
            return false
        }

        requestGeneration &+= 1
        let generation = requestGeneration
        activeDocumentURL = documentURL
        activeLibraryRootURL = libraryRootURL
        activeContentRevision = contentRevision
        clearPendingNavigationState()

        guard let webView else {
            transition(to: .idle)
            return false
        }

        webView.stopLoading()

        if hasInstalledContentRules {
            performLoad(
                in: webView,
                documentURL: documentURL,
                libraryRootURL: libraryRootURL,
                generation: generation
            )
            return true
        }

        transition(to: .preparing)

        ruleCompiler(ruleListIdentifier, encodedRuleList) { [weak self, weak webView] result in
            guard let self, let webView else { return }
            guard self.webView === webView,
                  self.requestGeneration == generation,
                  self.activeDocumentURL == documentURL,
                  self.activeLibraryRootURL == libraryRootURL else {
                return
            }

            switch result {
            case .compiled(let ruleList):
                if !self.hasInstalledContentRules {
                    webView.configuration.userContentController.add(ruleList)
                    self.hasInstalledContentRules = true
                }
                self.performLoad(
                    in: webView,
                    documentURL: documentURL,
                    libraryRootURL: libraryRootURL,
                    generation: generation
                )

            case .missingStore:
                webView.stopLoading()
                self.transition(to: .failed(.missingContentRuleStore))

            case .failed(let detail):
                webView.stopLoading()
                self.transition(to: .failed(.ruleCompilationFailed(detail)))

            case .emptyRuleList:
                webView.stopLoading()
                self.transition(to: .failed(.ruleListUnavailable))
            }
        }
        return true
    }

    public func retry() {
        guard let documentURL = activeDocumentURL, let libraryRootURL = activeLibraryRootURL else {
            return
        }
        load(
            documentURL: documentURL,
            libraryRootURL: libraryRootURL,
            contentRevision: activeContentRevision,
            forceReload: true
        )
    }

    public func invalidate() {
        requestGeneration &+= 1
        activeDocumentURL = nil
        activeLibraryRootURL = nil
        activeContentRevision = nil
        clearPendingNavigationState()
        hasInstalledContentRules = false
        if let webView {
            webView.stopLoading()
            if webView.navigationDelegate === self {
                webView.navigationDelegate = nil
            }
        }
        webView = nil
        transition(to: .idle)
    }

    private func isDuplicateActiveLoad(
        documentURL: URL,
        libraryRootURL: URL,
        contentRevision: String?,
        forceReload: Bool
    ) -> Bool {
        !forceReload
            && activeDocumentURL == documentURL
            && activeLibraryRootURL == libraryRootURL
            && activeContentRevision == contentRevision
            && state != .idle
    }

    private func clearPendingNavigationState() {
        activeNavigation = nil
        activeNavigationGeneration = 0
        hasPendingActiveNavigation = false
        expectsSpecificNavigation = false
    }

    private func activeNavigationContext(
        in webView: WKWebView,
        navigation: WKNavigation?
    ) -> (documentURL: URL, libraryRootURL: URL)? {
        guard self.webView === webView,
              hasInstalledContentRules,
              hasPendingActiveNavigation,
              activeNavigationGeneration == requestGeneration,
              let docURL = activeDocumentURL,
              let rootURL = activeLibraryRootURL else {
            return nil
        }

        if expectsSpecificNavigation {
            guard let expectedNav = activeNavigation, navigation === expectedNav else {
                return nil
            }
        }

        return (docURL, rootURL)
    }

    private func performLoad(
        in webView: WKWebView,
        documentURL: URL,
        libraryRootURL: URL,
        generation: UInt64
    ) {
        guard hasInstalledContentRules else {
            webView.stopLoading()
            transition(to: .failed(.ruleListUnavailable))
            return
        }
        activeNavigationGeneration = generation
        let navigation = navigationLoadHandler(webView, documentURL, libraryRootURL)
        activeNavigation = navigation
        expectsSpecificNavigation = (navigation != nil)
        hasPendingActiveNavigation = (navigation != nil) || usesCustomLoadHandler
        transition(to: .loaded(documentURL))
    }

    private func transition(to newState: IsolatedHTMLPreviewState) {
        guard state != newState else { return }
        state = newState
        onStateChange?(newState)
    }

    // MARK: - WKNavigationDelegate

    public func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        preferences: WKWebpagePreferences,
        decisionHandler: @MainActor @escaping (WKNavigationActionPolicy, WKWebpagePreferences) -> Void
    ) {
        // Always enforce scripts disabled on every navigation in isolated preview.
        preferences.allowsContentJavaScript = false

        // Fail closed: block all navigations unless this is the currently attached webView,
        // remote-blocking rules are installed on it, and an active document target is configured.
        guard self.webView === webView,
              hasInstalledContentRules,
              let targetURL = navigationAction.request.url,
              let docURL = activeDocumentURL,
              let rootURL = activeLibraryRootURL else {
            decisionHandler(.cancel, preferences)
            return
        }

        if HTMLIsolation.isAllowedNavigation(url: targetURL, documentURL: docURL, libraryRootURL: rootURL) {
            decisionHandler(.allow, preferences)
        } else {
            let desc = targetURL.absoluteString
            DispatchQueue.main.async { [weak self] in
                self?.onBlockedNavigation?("Blocked navigation in isolated preview: \(desc)")
            }
            decisionHandler(.cancel, preferences)
        }
    }

    public func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        onNavigationDidFinish?(webView.url)

        guard let context = activeNavigationContext(in: webView, navigation: navigation) else {
            return
        }

        guard let loadedURL = webView.url,
              loadedURL.isFileURL,
              HTMLIsolation.isAllowedNavigation(
                  url: loadedURL,
                  documentURL: context.documentURL,
                  libraryRootURL: context.libraryRootURL
              ) else {
            return
        }

        let finishedRevision = activeContentRevision
        clearPendingNavigationState()
        onDocumentNavigationDidFinish?(context.documentURL, finishedRevision)
    }

    public func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        handleActiveNavigationFailure(in: webView, navigation: navigation, error: error)
    }

    public func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        handleActiveNavigationFailure(in: webView, navigation: navigation, error: error)
    }

    private func handleActiveNavigationFailure(
        in webView: WKWebView,
        navigation: WKNavigation?,
        error: Error
    ) {
        guard activeNavigationContext(in: webView, navigation: navigation) != nil else {
            return
        }

        clearPendingNavigationState()
        onNavigationDidFail?(error)
    }
}
