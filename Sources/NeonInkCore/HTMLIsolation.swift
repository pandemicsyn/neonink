import Foundation
import WebKit

public enum HTMLIsolation {
    public static let blockRemoteRuleListIdentifier: String = "app.neonink.isolated-html.block-remote"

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

    /// Builds a non-persistent `WKWebViewConfiguration` configured with the requested page
    /// JavaScript policy (fail-closed `.disabled` by default), popup windows blocked,
    /// fullscreen disabled, media autoplay blocked, WebContent hardening enabled, and zero
    /// `WKScriptMessageHandler` native bridges.
    @MainActor
    public static func makeIsolatedWebViewConfiguration(
        javaScriptPolicy: HTMLPreviewJavaScriptPolicy = .disabled
    ) -> WKWebViewConfiguration {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.allowsAirPlayForMediaPlayback = false
        configuration.mediaTypesRequiringUserActionForPlayback = .all
        configuration.allowsInlinePredictions = false

        let webpagePreferences = WKWebpagePreferences()
        webpagePreferences.allowsContentJavaScript = javaScriptPolicy.allowsContentJavaScript
        webpagePreferences.allowsJSHandleCreationInPageWorld = false
        // Content rules alone do not govern WebRTC. Keep the page in WebKit’s
        // most restrictive mode at creation and for each accepted navigation.
        webpagePreferences.securityRestrictionMode = .lockdown
        configuration.defaultWebpagePreferences = webpagePreferences

        let preferences = WKPreferences()
        preferences.javaScriptCanOpenWindowsAutomatically = false
        preferences.isElementFullscreenEnabled = false
        preferences.inactiveSchedulingPolicy = .suspend
        configuration.preferences = preferences

        configuration.userContentController = WKUserContentController()
        return configuration
    }

    /// Compiles a WebKit content rule list using the supplied `WKContentRuleListStore` provider.
    /// Each compilation removes its own persisted copy after handing off the in-memory rule list.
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

            let compilationIdentifier = "\(identifier).\(UUID().uuidString)"
            store.compileContentRuleList(
                forIdentifier: compilationIdentifier,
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
                    store.removeContentRuleList(forIdentifier: compilationIdentifier) { _ in }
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
    case documentOutsideAllowedRoot
    case loadFailed
    case webViewBoundToDifferentRoot
    case webContentProcessTerminated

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
        case .documentOutsideAllowedRoot:
            return "The HTML file could not be verified inside the allowed library root. The file was not loaded for safety."
        case .loadFailed:
            return "The HTML document could not be loaded in the isolated preview. You can retry the preview or inspect the file in source view."
        case .webViewBoundToDifferentRoot:
            return "This preview belongs to another library. Reopen the document to start a fresh preview."
        case .webContentProcessTerminated:
            return "WebKit’s isolated preview process stopped unexpectedly. You can retry the preview or inspect the file in source view."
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
/// - Never loads an HTML document until the remote-blocking and root-confined `WKContentRuleList`
///   has compiled and been installed.
/// - Fails closed on missing `WKContentRuleListStore`, compilation errors, nil rule lists, or
///   documents outside the allowed library root.
/// - Applies the caller-configured `HTMLPreviewJavaScriptPolicy` automatically across revisions
///   with no per-document trust prompts and no dependence on human approval state.
/// - Enforces navigation, subframe, popup, UI dialog/file-picker, permission, and download blocks.
/// - Tracks a monotonic request generation so stale async completions can never load old files
///   or overwrite newer state.
@MainActor
public final class IsolatedHTMLPreviewController: NSObject, WKNavigationDelegate, WKUIDelegate, WKDownloadDelegate {
    public typealias DocumentLoadHandler = @MainActor (WKWebView, URL, URL) -> Void
    public typealias NavigationLoadHandler = @MainActor (WKWebView, URL, URL) -> WKNavigation?

    public weak var webView: WKWebView?
    public private(set) var state: IsolatedHTMLPreviewState = .idle
    public private(set) var hasInstalledContentRules: Bool = false
    /// Switching policies requires a fresh controller and WebView.
    public let javaScriptPolicy: HTMLPreviewJavaScriptPolicy
    public private(set) var activeDocumentURL: URL?
    public private(set) var activeLibraryRootURL: URL?
    public private(set) var activeContentRevision: String?

    public var allowsContentJavaScript: Bool {
        javaScriptPolicy.allowsContentJavaScript
    }

    public var onStateChange: (@MainActor (IsolatedHTMLPreviewState) -> Void)?
    public var onBlockedNavigation: (@MainActor (String) -> Void)?
    public var onNavigationDidFinish: (@MainActor (URL?) -> Void)?
    /// Fires ONLY when the active `WKNavigation` actually finishes loading the active document URL
    /// with content rules installed (never before navigation starts, never on failure, never for stale navigations).
    public var onDocumentNavigationDidFinish: (@MainActor (URL, String?) -> Void)?
    public var onNavigationDidFail: (@MainActor (Error) -> Void)?

    private static let blankTeardownURL = URL(string: "about:blank")!

    private let ruleListIdentifier: String
    private let ruleCompiler: ContentRuleCompiler
    private let navigationLoadHandler: NavigationLoadHandler
    private let usesCustomLoadHandler: Bool
    private var requestGeneration: UInt64 = 0
    /// WebKit keeps rules on the user content controller across detach/reattach.
    /// Retain just our last rule per live controller, without retaining the WebView.
    private final class RuleBinding {
        let scope: String
        let rule: WKContentRuleList

        init(scope: String, rule: WKContentRuleList) {
            self.scope = scope
            self.rule = rule
        }
    }

    private static let installedRules = NSMapTable<WKUserContentController, RuleBinding>.weakToStrongObjects()
    private var installedContentRuleScope: String?
    private weak var activeNavigation: WKNavigation?
    private weak var teardownNavigation: WKNavigation?
    private var activeNavigationGeneration: UInt64 = 0
    private var hasPendingActiveNavigation: Bool = false
    private var expectsSpecificNavigation: Bool = false

    public init(
        ruleListIdentifier: String = HTMLIsolation.blockRemoteRuleListIdentifier,
        ruleCompiler: ContentRuleCompiler? = nil,
        loadHandler: DocumentLoadHandler? = nil,
        navigationLoadHandler: NavigationLoadHandler? = nil,
        javaScriptPolicy: HTMLPreviewJavaScriptPolicy = .disabled
    ) {
        self.ruleListIdentifier = ruleListIdentifier
        self.ruleCompiler = ruleCompiler ?? HTMLIsolation.makeContentRuleCompiler()
        self.javaScriptPolicy = javaScriptPolicy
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
            webView.uiDelegate = self
            syncWebViewPreferences(on: webView)
            return
        }
        invalidate()
        self.webView = webView
        webView.navigationDelegate = self
        webView.uiDelegate = self
        syncWebViewPreferences(on: webView)
    }

    /// Returns `true` when `load(documentURL:libraryRootURL:contentRevision:forceReload:)`
    /// will start a new load for the attached web view.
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

        syncWebViewPreferences(on: webView)
        webView.stopLoading()

        guard let target = IsolatedHTMLLoadTarget(
            documentURL: documentURL,
            libraryRootURL: libraryRootURL
        ) else {
            unloadActivePageIfNeeded(in: webView)
            transition(to: .failed(.documentOutsideAllowedRoot))
            return true
        }

        let requiredRuleScope = "root:\(target.canonicalLibraryRootURL.path)"
        if Self.isBoundToDifferentRoot(webView: webView, requiredScope: requiredRuleScope) {
            installedContentRuleScope = nil
            hasInstalledContentRules = false
            unloadActivePageIfNeeded(in: webView)
            transition(to: .failed(.webViewBoundToDifferentRoot))
            return true
        }

        if hasInstalledContentRules, installedContentRuleScope == requiredRuleScope {
            performLoad(
                in: webView,
                target: target,
                generation: generation
            )
            return true
        }

        let effectiveIdentifier = "\(ruleListIdentifier).\(HTMLIsolation.rootScopeDigest(for: target.canonicalLibraryRootURL))"
        let effectiveRuleList = HTMLIsolation.makeContentRuleListJSON(
            allowingLocalRoot: target.canonicalLibraryRootURL,
            standardizedRootURL: target.libraryRootURL
        )

        // Keep the old page covered while the new rules compile. A failed
        // compilation must never leave a still-running report unrestricted.
        installedContentRuleScope = nil
        hasInstalledContentRules = false

        unloadActivePageIfNeeded(in: webView)
        transition(to: .preparing)

        ruleCompiler(effectiveIdentifier, effectiveRuleList) { [weak self, weak webView] result in
            guard let self, let webView else { return }
            guard self.webView === webView,
                  self.requestGeneration == generation,
                  self.activeDocumentURL == documentURL,
                  self.activeLibraryRootURL == libraryRootURL else {
                return
            }

            switch result {
            case .compiled(let ruleList):
                // Compilation is asynchronous. Do not grant access to a path
                // that changed its destination while the request was pending.
                guard IsolatedHTMLLoadTarget(documentURL: documentURL, libraryRootURL: libraryRootURL) == target else {
                    self.unloadActivePageIfNeeded(in: webView)
                    self.transition(to: .failed(.documentOutsideAllowedRoot))
                    return
                }
                guard !Self.isBoundToDifferentRoot(webView: webView, requiredScope: requiredRuleScope) else {
                    self.unloadActivePageIfNeeded(in: webView)
                    self.transition(to: .failed(.webViewBoundToDifferentRoot))
                    return
                }
                let contentController = webView.configuration.userContentController
                if let previous = Self.installedRules.object(forKey: contentController) {
                    contentController.remove(previous.rule)
                }
                contentController.add(ruleList)
                Self.installedRules.setObject(RuleBinding(scope: requiredRuleScope, rule: ruleList), forKey: contentController)
                self.installedContentRuleScope = requiredRuleScope
                self.hasInstalledContentRules = true
                self.performLoad(
                    in: webView,
                    target: target,
                    generation: generation
                )

            case .missingStore:
                self.unloadActivePageIfNeeded(in: webView)
                self.transition(to: .failed(.missingContentRuleStore))

            case .failed(let detail):
                self.unloadActivePageIfNeeded(in: webView)
                self.transition(to: .failed(.ruleCompilationFailed(detail)))

            case .emptyRuleList:
                self.unloadActivePageIfNeeded(in: webView)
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
        teardownNavigation = nil
        if let webView {
            // Blank-page navigation is asynchronous. Leave the rules attached
            // to this retiring WebView until WebKit destroys its content world.
            unloadActivePageIfNeeded(in: webView, detachDelegates: true)
        }
        installedContentRuleScope = nil
        hasInstalledContentRules = false
        webView = nil
        transition(to: .idle)
    }

    /// A WebView retains its original user content controller. Pin that controller
    /// too, so a second view cannot inherit rules while keeping a different read grant.
    private static func isBoundToDifferentRoot(webView: WKWebView, requiredScope: String) -> Bool {
        guard let binding = installedRules.object(forKey: webView.configuration.userContentController) else { return false }
        return binding.scope != requiredScope
    }

    private func unloadActivePageIfNeeded(
        in webView: WKWebView,
        detachDelegates: Bool = false
    ) {
        webView.stopLoading()
        webView.configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        if detachDelegates {
            if webView.navigationDelegate === self {
                webView.navigationDelegate = nil
            }
            if webView.uiDelegate === self {
                webView.uiDelegate = nil
            }
        }
        guard let currentURL = webView.url,
              currentURL.absoluteString.lowercased() != "about:blank" else {
            return
        }
        let nav = webView.load(URLRequest(url: Self.blankTeardownURL))
        teardownNavigation = detachDelegates ? nil : nav
    }

    private func syncWebViewPreferences(on webView: WKWebView) {
        webView.allowsLinkPreview = false
        webView.configuration.defaultWebpagePreferences.allowsContentJavaScript =
            javaScriptPolicy.allowsContentJavaScript
        webView.configuration.defaultWebpagePreferences.allowsJSHandleCreationInPageWorld = false
        webView.configuration.defaultWebpagePreferences.securityRestrictionMode = .lockdown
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
        target: IsolatedHTMLLoadTarget,
        generation: UInt64
    ) {
        guard hasInstalledContentRules else {
            unloadActivePageIfNeeded(in: webView)
            transition(to: .failed(.ruleListUnavailable))
            return
        }
        teardownNavigation = nil
        syncWebViewPreferences(on: webView)
        activeNavigationGeneration = generation
        let navigation: WKNavigation?
        if usesCustomLoadHandler {
            navigation = navigationLoadHandler(webView, target.documentURL, target.libraryRootURL)
        } else {
            navigation = navigationLoadHandler(
                webView,
                target.canonicalDocumentURL,
                target.canonicalLibraryRootURL
            )
        }
        // The injected loader may deliver delegate callbacks without a navigation
        // object. A nil result from WebKit itself means no callback will arrive.
        guard navigation != nil || usesCustomLoadHandler else {
            failActiveLoad(in: webView, error: URLError(.cannotOpenFile))
            return
        }
        activeNavigation = navigation
        expectsSpecificNavigation = (navigation != nil)
        hasPendingActiveNavigation = true
        transition(to: .loaded(target.documentURL))
    }

    private func transition(to newState: IsolatedHTMLPreviewState) {
        guard state != newState else { return }
        state = newState
        onStateChange?(newState)
    }

    private func reportBlockedNavigation(_ message: String) {
        DispatchQueue.main.async { [weak self] in
            self?.onBlockedNavigation?(message)
        }
    }

    // MARK: - WKNavigationDelegate

    public func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        preferences: WKWebpagePreferences,
        decisionHandler: @MainActor @escaping (WKNavigationActionPolicy, WKWebpagePreferences) -> Void
    ) {
        let decision = navigationDecision(
            in: webView,
            url: navigationAction.request.url,
            isMainFrame: navigationAction.targetFrame?.isMainFrame == true,
            download: navigationAction.shouldPerformDownload,
            type: navigationAction.navigationType
        )
        preferences.allowsContentJavaScript = decision.allowsJavaScript
        preferences.allowsJSHandleCreationInPageWorld = false
        preferences.securityRestrictionMode = .lockdown
        decisionHandler(decision.policy, preferences)
    }

    func navigationDecision(
        in webView: WKWebView,
        url: URL?,
        isMainFrame: Bool,
        download: Bool,
        type: WKNavigationType
    ) -> (policy: WKNavigationActionPolicy, allowsJavaScript: Bool) {
        guard self.webView === webView, let url else { return (.cancel, false) }
        let blank = url.absoluteString.lowercased() == "about:blank"
        // Allow the controller to unload an old page even after a rule compilation failure.
        if teardownNavigation != nil, isMainFrame, blank, !download {
            return (.allow, false)
        }
        guard hasInstalledContentRules, let activeDocumentURL, let activeLibraryRootURL else {
            return (.cancel, false)
        }
        guard isMainFrame, !download, [.linkActivated, .reload, .other].contains(type),
              HTMLIsolation.isAllowedNavigation(
                  url: url, documentURL: activeDocumentURL, libraryRootURL: activeLibraryRootURL
              ) else {
            reportBlockedNavigation("Blocked navigation in isolated HTML preview.")
            return (.cancel, false)
        }
        return (.allow, !blank && javaScriptPolicy.allowsContentJavaScript)
    }

    public func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationResponse: WKNavigationResponse,
        decisionHandler: @MainActor @escaping (WKNavigationResponsePolicy) -> Void
    ) {
        if self.webView === webView,
           teardownNavigation != nil,
           navigationResponse.isForMainFrame,
           navigationResponse.response.url?.absoluteString.lowercased() == "about:blank" {
            decisionHandler(.allow)
            return
        }

        guard self.webView === webView,
              hasInstalledContentRules,
              navigationResponse.isForMainFrame,
              let responseURL = navigationResponse.response.url,
              let docURL = activeDocumentURL,
              let rootURL = activeLibraryRootURL,
              HTMLIsolation.isAllowedNavigation(
                  url: responseURL,
                  documentURL: docURL,
                  libraryRootURL: rootURL
              ) else {
            reportBlockedNavigation("Blocked response in isolated HTML preview.")
            decisionHandler(.cancel)
            return
        }

        guard navigationResponse.canShowMIMEType else {
            reportBlockedNavigation("Blocked response in isolated HTML preview.")
            decisionHandler(.cancel)
            if hasPendingActiveNavigation,
               activeNavigationGeneration == requestGeneration,
               responseURL.absoluteString.lowercased() != "about:blank" {
                transition(to: .failed(.loadFailed))
            }
            return
        }

        decisionHandler(.allow)
    }

    public func webView(
        _ webView: WKWebView,
        navigationAction: WKNavigationAction,
        didBecome download: WKDownload
    ) {
        download.delegate = self
        download.cancel()
        reportBlockedNavigation("Blocked download in isolated HTML preview.")
    }

    public func webView(
        _ webView: WKWebView,
        navigationResponse: WKNavigationResponse,
        didBecome download: WKDownload
    ) {
        download.delegate = self
        download.cancel()
        reportBlockedNavigation("Blocked download in isolated HTML preview.")
    }

    public func webView(
        _ webView: WKWebView,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @MainActor @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        completionHandler(.cancelAuthenticationChallenge, nil)
    }

    public func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        if let teardownNavigation, navigation === teardownNavigation {
            self.teardownNavigation = nil
            return
        }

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
            // The active navigation has ended. A rejected destination cannot
            // become ready later, so give the reader its recovery actions.
            failActiveLoad(in: webView, error: URLError(.badURL))
            return
        }

        let finishedRevision = activeContentRevision
        clearPendingNavigationState()
        onNavigationDidFinish?(webView.url)
        onDocumentNavigationDidFinish?(context.documentURL, finishedRevision)
    }

    public func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        handleActiveNavigationFailure(in: webView, navigation: navigation, error: error)
    }

    public func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        handleActiveNavigationFailure(in: webView, navigation: navigation, error: error)
    }

    public func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        guard self.webView === webView else { return }
        clearPendingNavigationState()
        transition(to: .failed(.webContentProcessTerminated))
    }

    private func handleActiveNavigationFailure(
        in webView: WKWebView,
        navigation: WKNavigation?,
        error: Error
    ) {
        if let teardownNavigation, navigation === teardownNavigation {
            self.teardownNavigation = nil
            return
        }

        guard activeNavigationContext(in: webView, navigation: navigation) != nil else {
            return
        }

        failActiveLoad(in: webView, error: error)
    }

    private func failActiveLoad(in webView: WKWebView, error: Error) {
        clearPendingNavigationState()
        unloadActivePageIfNeeded(in: webView)
        transition(to: .failed(.loadFailed))
        onNavigationDidFail?(error)
    }

    // MARK: - WKUIDelegate

    public func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        reportBlockedNavigation("Blocked popup window in isolated HTML preview.")
        return nil
    }

    public func webViewDidClose(_ webView: WKWebView) {
        // Never allow page JavaScript (`window.close()`) to tear down the host preview.
    }

    public func webView(
        _ webView: WKWebView,
        runJavaScriptAlertPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @MainActor @escaping () -> Void
    ) {
        completionHandler()
    }

    public func webView(
        _ webView: WKWebView,
        runJavaScriptConfirmPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @MainActor @escaping (Bool) -> Void
    ) {
        completionHandler(false)
    }

    public func webView(
        _ webView: WKWebView,
        runJavaScriptTextInputPanelWithPrompt prompt: String,
        defaultText: String?,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @MainActor @escaping (String?) -> Void
    ) {
        completionHandler(nil)
    }

    public func webView(
        _ webView: WKWebView,
        runOpenPanelWith parameters: WKOpenPanelParameters,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @MainActor @escaping ([URL]?) -> Void
    ) {
        completionHandler(nil)
    }

    public func webView(
        _ webView: WKWebView,
        requestMediaCapturePermissionFor origin: WKSecurityOrigin,
        initiatedByFrame frame: WKFrameInfo,
        type: WKMediaCaptureType,
        decisionHandler: @MainActor @escaping (WKPermissionDecision) -> Void
    ) {
        decisionHandler(.deny)
    }

    public func webView(
        _ webView: WKWebView,
        requestGeolocationPermissionFor origin: WKSecurityOrigin,
        initiatedByFrame frame: WKFrameInfo,
        decisionHandler: @MainActor @escaping (WKPermissionDecision) -> Void
    ) {
        decisionHandler(.deny)
    }

    // MARK: - WKDownloadDelegate

    public func download(
        _ download: WKDownload,
        decideDestinationUsing response: URLResponse,
        suggestedFilename: String,
        completionHandler: @MainActor @escaping (URL?) -> Void
    ) {
        reportBlockedNavigation("Blocked file destination in isolated HTML preview.")
        download.cancel()
        completionHandler(nil)
    }

    public func download(
        _ download: WKDownload,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        decisionHandler: @MainActor @escaping (WKDownload.RedirectPolicy) -> Void
    ) {
        download.cancel()
        decisionHandler(.cancel)
    }

    public func download(
        _ download: WKDownload,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @MainActor @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        download.cancel()
        completionHandler(.cancelAuthenticationChallenge, nil)
    }
}
