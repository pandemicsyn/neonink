import AppKit
import Foundation
import NeonInkCore
import WebKit

/// Safe, isolated `WKContentWorld` bridge enabling passage selection tracking,
/// on-demand visible text + UTF-16 range capture, non-mutating highlights, and
/// scroll/jump navigation for `IsolatedHTMLPreviewView`.
///
/// Security invariants:
/// - Never enables page JavaScript (`allowsContentJavaScript` remains `false`).
/// - Never alters `WKContentRuleList` remote-blocking or navigation policies.
/// - Never mutates source files or DOM text nodes.
/// - Never evaluates user text or arbitrary strings as JavaScript; all scripts
///   are static constants and runtime arguments are passed structurally via
///   `WKWebView.callAsyncJavaScript(_:arguments:in:contentWorld:)`.
/// - Scopes its `WKUserScript` and `WKScriptMessageHandler` strictly to a private
///   named `WKContentWorld` (`app.neonink.m4.passage-bridge`), inaccessible to page JS.
@MainActor
final class PassageHTMLWebViewBridge: NSObject, PassageSurfaceAdapter {
    static let contentWorldName = "app.neonink.m4.passage-bridge"
    static let selectionMessageHandlerName = "neonInkPassageSelection"

    typealias ScriptRunner = @MainActor (
        _ functionBody: String,
        _ arguments: [String: Any],
        _ contentWorld: WKContentWorld
    ) async throws -> Any?

    let contentWorld: WKContentWorld = .world(name: PassageHTMLWebViewBridge.contentWorldName)

    var surfaceKind: PassageSurfaceKind { .isolatedHTML }
    private(set) var currentDocumentIdentity: PassageDocumentIdentity?

    private weak var webView: WKWebView?
    private weak var selectionController: PassageSelectionController?
    private var messageHandlerProxy: WeakScriptMessageHandler?
    private var installedMessageHandler = false
    private var themeColors: ThemePaletteColors
    private let customScriptRunner: ScriptRunner?

    private var activeGeneration: UInt64 = 0
    private var activeBridgeToken: String = ""
    private var lastActivatedBridgeToken: String?
    private var isDocumentLoaded = false
    private var activationTask: Task<Void, Never>?

    init(
        themeColors: ThemePaletteColors,
        scriptRunner: ScriptRunner? = nil
    ) {
        self.themeColors = themeColors
        self.customScriptRunner = scriptRunner
        super.init()
    }

    isolated deinit {
        activationTask?.cancel()
        let tokensToClear = ownedTokensForCleanup()
        let targetWebView = webView
        let runner = customScriptRunner
        let world = contentWorld
        uninstallFromWebView()
        Self.clearIsolatedWorldState(
            tokens: tokensToClear,
            in: targetWebView,
            scriptRunner: runner,
            contentWorld: world
        )
    }

    // MARK: - Attachment & Lifecycle

    func attach(
        webView: WKWebView,
        selectionController: PassageSelectionController?,
        themeColors: ThemePaletteColors
    ) {
        self.themeColors = themeColors

        if self.webView !== webView {
            let tokensToClear = ownedTokensForCleanup()
            let previousWebView = self.webView
            let runner = customScriptRunner
            let world = contentWorld
            lastActivatedBridgeToken = nil
            uninstallFromWebView()
            Self.clearIsolatedWorldState(
                tokens: tokensToClear,
                in: previousWebView,
                scriptRunner: runner,
                contentWorld: world
            )
            self.webView = webView
            installIntoWebView(webView)
        }

        syncSelectionController(selectionController, themeColors: themeColors)
    }

    func syncSelectionController(
        _ controller: PassageSelectionController?,
        themeColors: ThemePaletteColors
    ) {
        let colorsChanged = (self.themeColors != themeColors)
        self.themeColors = themeColors

        if selectionController !== controller {
            let previousTokens = ownedTokensForCleanup()
            if let previous = selectionController {
                previous.detachAdapter(self)
            }
            selectionController = controller
            activeGeneration = 0
            activeBridgeToken = ""

            if let controller {
                let gen = controller.attachAdapter(
                    self,
                    identity: currentDocumentIdentity,
                    isReady: false
                )
                activeGeneration = gen
                activeBridgeToken = makeBridgeToken(generation: gen)
                if isDocumentLoaded, let identity = currentDocumentIdentity {
                    activateCurrentDocument(generation: gen, identity: identity)
                }
            } else {
                lastActivatedBridgeToken = nil
                Self.clearIsolatedWorldState(
                    tokens: previousTokens,
                    in: webView,
                    scriptRunner: customScriptRunner,
                    contentWorld: contentWorld
                )
            }
        } else if colorsChanged, let controller, controller.isReady, !controller.activeHighlights.isEmpty {
            let highlights = controller.activeHighlights
            let generation = activeGeneration
            Task { @MainActor [weak self] in
                guard let self else { return }
                _ = await self.applyHighlights(highlights, expectedGeneration: generation)
            }
        }
    }

    /// Call whenever `IsolatedHTMLPreviewView` begins loading a new document, revision, or retry.
    func handleDocumentWillLoad(
        documentURL: URL,
        contentRevision: String?,
        retryNonce: Int
    ) {
        activationTask?.cancel()
        activationTask = nil
        isDocumentLoaded = false

        let identity = PassageDocumentIdentity(
            surface: .isolatedHTML,
            documentURL: documentURL,
            contentRevision: contentRevision,
            contentToken: "\(documentURL.standardizedFileURL.path)|\(contentRevision ?? "")|\(retryNonce)"
        )
        currentDocumentIdentity = identity

        if let selectionController {
            let gen = selectionController.beginDocumentReplacement(from: self, identity: identity)
            activeGeneration = gen
            activeBridgeToken = makeBridgeToken(generation: gen)
        } else {
            activeGeneration &+= 1
            activeBridgeToken = makeBridgeToken(generation: activeGeneration)
        }
    }

    /// Call ONLY when `IsolatedHTMLPreviewController` reports that the active navigation finished.
    func handleDocumentNavigationDidFinish(
        documentURL: URL,
        contentRevision: String?
    ) {
        if let current = currentDocumentIdentity {
            guard current.documentURL == documentURL,
                  current.contentRevision == contentRevision else {
                return
            }
        } else {
            currentDocumentIdentity = PassageDocumentIdentity(
                surface: .isolatedHTML,
                documentURL: documentURL,
                contentRevision: contentRevision,
                contentToken: "\(documentURL.standardizedFileURL.path)|\(contentRevision ?? "")"
            )
        }

        isDocumentLoaded = true
        guard let identity = currentDocumentIdentity else { return }
        activateCurrentDocument(generation: activeGeneration, identity: identity)
    }

    /// Call when `IsolatedHTMLPreviewController` enters `.failed` or navigation fails.
    func handlePreviewFailure(reason: String) {
        activationTask?.cancel()
        activationTask = nil
        isDocumentLoaded = false
        guard let selectionController else { return }
        selectionController.adapterDidReportFailure(
            self,
            generation: activeGeneration,
            failure: .surfaceNotReady(surface: .isolatedHTML, reason: reason),
            resetSelection: true
        )
    }

    /// Tears down message handlers, cancels pending tasks, clears isolated-world
    /// highlights owned by this bridge, and detaches from controller.
    func invalidate() {
        activationTask?.cancel()
        activationTask = nil
        isDocumentLoaded = false
        currentDocumentIdentity = nil
        if let selectionController {
            selectionController.detachAdapter(self)
            self.selectionController = nil
        }
        let tokensToClear = ownedTokensForCleanup()
        let targetWebView = webView
        let runner = customScriptRunner
        let world = contentWorld

        activeGeneration &+= 1
        activeBridgeToken = ""
        lastActivatedBridgeToken = nil
        uninstallFromWebView()

        Self.clearIsolatedWorldState(
            tokens: tokensToClear,
            in: targetWebView,
            scriptRunner: runner,
            contentWorld: world
        )
    }

    // MARK: - PassageSurfaceAdapter

    func capturePassageSnapshot(
        expectedGeneration: UInt64
    ) async -> Result<PassageDocumentSnapshot, PassageBridgeFailure> {
        guard isGenerationValid(expectedGeneration) else {
            return .failure(.staleDocumentGeneration(expected: expectedGeneration, current: activeGeneration))
        }
        let token = activeBridgeToken
        let identity = currentDocumentIdentity

        do {
            let raw = try await runScript(
                PassageHTMLBridgeScripts.captureSnapshotScript,
                arguments: [
                    "token": token,
                    "includeSelection": true
                ]
            )
            guard isGenerationValid(expectedGeneration) else {
                return .failure(.staleDocumentGeneration(expected: expectedGeneration, current: activeGeneration))
            }
            guard let dict = raw as? [String: Any] else {
                return .failure(.invalidBridgePayload(reason: "Snapshot response was not a dictionary."))
            }
            if (dict["stale"] as? Bool) == true {
                return .failure(.staleDocumentGeneration(expected: expectedGeneration, current: activeGeneration))
            }
            guard let visibleText = dict["visibleText"] as? String else {
                return .failure(.invalidBridgePayload(reason: "Missing visibleText string."))
            }

            let sourceRaw = (dict["selectionSource"] as? String) ?? "none"
            let source = PassageSelectionSource(rawValue: sourceRaw) ?? .none
            let nsVisible = visibleText as NSString

            var resolvedRange: NSRange?
            var resolvedSelectedText: String?
            if source != .none,
               let startNum = dict["rangeStart"] as? NSNumber,
               let lengthNum = dict["rangeLength"] as? NSNumber {
                let rawRange = NSRange(location: startNum.intValue, length: lengthNum.intValue)
                let clamped = UTF16TextUtilities.safeRange(rawRange, in: nsVisible)
                if clamped.length > 0 {
                    resolvedRange = clamped
                    resolvedSelectedText = nsVisible.substring(with: clamped)
                }
            }

            let effectiveSource: PassageSelectionSource = (resolvedRange != nil) ? source : .none
            let snapshot = PassageDocumentSnapshot(
                surface: .isolatedHTML,
                documentGeneration: expectedGeneration,
                documentURL: identity?.documentURL,
                contentRevision: identity?.contentRevision,
                visibleText: visibleText,
                selectionRange: resolvedRange,
                selectedText: resolvedSelectedText,
                selectionSource: effectiveSource
            )
            return .success(snapshot)
        } catch {
            guard isGenerationValid(expectedGeneration) else {
                return .failure(.staleDocumentGeneration(expected: expectedGeneration, current: activeGeneration))
            }
            return .failure(.webKitEvaluationFailed(reason: error.localizedDescription))
        }
    }

    func captureVisibleDocumentText(
        expectedGeneration: UInt64
    ) async -> Result<PassageVisibleTextSnapshot, PassageBridgeFailure> {
        guard isGenerationValid(expectedGeneration) else {
            return .failure(.staleDocumentGeneration(expected: expectedGeneration, current: activeGeneration))
        }
        let token = activeBridgeToken
        let identity = currentDocumentIdentity

        do {
            let raw = try await runScript(
                PassageHTMLBridgeScripts.captureSnapshotScript,
                arguments: [
                    "token": token,
                    "includeSelection": false
                ]
            )
            guard isGenerationValid(expectedGeneration) else {
                return .failure(.staleDocumentGeneration(expected: expectedGeneration, current: activeGeneration))
            }
            guard let dict = raw as? [String: Any] else {
                return .failure(.invalidBridgePayload(reason: "Visible text response was not a dictionary."))
            }
            if (dict["stale"] as? Bool) == true {
                return .failure(.staleDocumentGeneration(expected: expectedGeneration, current: activeGeneration))
            }
            guard let visibleText = dict["visibleText"] as? String else {
                return .failure(.invalidBridgePayload(reason: "Missing visibleText string."))
            }

            return .success(
                PassageVisibleTextSnapshot(
                    surface: .isolatedHTML,
                    documentGeneration: expectedGeneration,
                    documentURL: identity?.documentURL,
                    contentRevision: identity?.contentRevision,
                    visibleText: visibleText
                )
            )
        } catch {
            guard isGenerationValid(expectedGeneration) else {
                return .failure(.staleDocumentGeneration(expected: expectedGeneration, current: activeGeneration))
            }
            return .failure(.webKitEvaluationFailed(reason: error.localizedDescription))
        }
    }

    func applyHighlights(
        _ highlights: [PassageHighlight],
        expectedGeneration: UInt64
    ) async -> Result<PassageHighlightResult, PassageBridgeFailure> {
        guard isGenerationValid(expectedGeneration) else {
            return .failure(.staleDocumentGeneration(expected: expectedGeneration, current: activeGeneration))
        }
        let token = activeBridgeToken
        let highlightPayloads: [[String: Any]] = highlights.map { item in
            [
                "start": max(0, item.utf16Range.location),
                "length": max(0, item.utf16Range.length),
                "bucket": item.isEmphasized ? "\(item.role.rawValue)-emph" : item.role.rawValue
            ]
        }
        let palette = PassageHighlightPalette.cssPaletteDictionary(for: themeColors)

        do {
            let raw = try await runScript(
                PassageHTMLBridgeScripts.applyHighlightsScript,
                arguments: [
                    "token": token,
                    "highlights": highlightPayloads,
                    "palette": palette
                ]
            )
            guard isGenerationValid(expectedGeneration) else {
                return .failure(.staleDocumentGeneration(expected: expectedGeneration, current: activeGeneration))
            }
            guard let dict = raw as? [String: Any] else {
                return .failure(.invalidBridgePayload(reason: "Highlight response was not a dictionary."))
            }
            if (dict["stale"] as? Bool) == true {
                return .failure(.staleDocumentGeneration(expected: expectedGeneration, current: activeGeneration))
            }

            let appliedCount = (dict["appliedCount"] as? NSNumber)?.intValue ?? 0
            let skippedCount = (dict["skippedOutOfBoundsCount"] as? NSNumber)?.intValue ?? 0
            let modeString = (dict["mode"] as? String) ?? "css"
            let mode: PassageHighlightMode
            switch modeString {
            case "css":
                mode = .cssCustomHighlight
            case "overlay":
                mode = .overlayRects
            case "degraded":
                let reason = (dict["reason"] as? String)
                    ?? "Highlight styling was blocked by the HTML document’s Content Security Policy."
                mode = .degradedScrollOnly(reason: reason)
            default:
                mode = .cssCustomHighlight
            }

            return .success(
                PassageHighlightResult(
                    documentGeneration: expectedGeneration,
                    appliedCount: appliedCount,
                    skippedOutOfBoundsCount: skippedCount,
                    mode: mode
                )
            )
        } catch {
            guard isGenerationValid(expectedGeneration) else {
                return .failure(.staleDocumentGeneration(expected: expectedGeneration, current: activeGeneration))
            }
            return .failure(.webKitEvaluationFailed(reason: error.localizedDescription))
        }
    }

    func jump(
        to range: NSRange,
        expectedGeneration: UInt64
    ) async -> Result<PassageNavigationResult, PassageBridgeFailure> {
        guard isGenerationValid(expectedGeneration) else {
            return .failure(.staleDocumentGeneration(expected: expectedGeneration, current: activeGeneration))
        }
        guard range.location != NSNotFound, range.location >= 0, range.length >= 0 else {
            return .failure(.rangeOutOfBounds(requested: range, documentUTF16Length: 0))
        }
        let token = activeBridgeToken

        do {
            let raw = try await runScript(
                PassageHTMLBridgeScripts.jumpToRangeScript,
                arguments: [
                    "token": token,
                    "start": range.location,
                    "length": range.length
                ]
            )
            guard isGenerationValid(expectedGeneration) else {
                return .failure(.staleDocumentGeneration(expected: expectedGeneration, current: activeGeneration))
            }
            guard let dict = raw as? [String: Any] else {
                return .failure(.invalidBridgePayload(reason: "Jump response was not a dictionary."))
            }
            if (dict["stale"] as? Bool) == true {
                return .failure(.staleDocumentGeneration(expected: expectedGeneration, current: activeGeneration))
            }
            if let errorKind = dict["error"] as? String {
                let docLength = (dict["documentUTF16Length"] as? NSNumber)?.intValue ?? 0
                if errorKind == "empty" {
                    return .failure(.emptyDocument)
                }
                if errorKind == "outOfBounds" {
                    return .failure(.rangeOutOfBounds(requested: range, documentUTF16Length: docLength))
                }
                return .failure(.webKitEvaluationFailed(reason: errorKind))
            }

            let resolvedStart = (dict["resolvedStart"] as? NSNumber)?.intValue ?? range.location
            let resolvedLength = (dict["resolvedLength"] as? NSNumber)?.intValue ?? range.length
            let didScroll = (dict["didScroll"] as? Bool) ?? false

            return .success(
                PassageNavigationResult(
                    documentGeneration: expectedGeneration,
                    surface: .isolatedHTML,
                    resolvedRange: NSRange(location: resolvedStart, length: resolvedLength),
                    didScroll: didScroll
                )
            )
        } catch {
            guard isGenerationValid(expectedGeneration) else {
                return .failure(.staleDocumentGeneration(expected: expectedGeneration, current: activeGeneration))
            }
            return .failure(.webKitEvaluationFailed(reason: error.localizedDescription))
        }
    }

    func jumpToRenderedParagraph(
        _ target: PassageParagraphJumpTarget,
        expectedGeneration: UInt64
    ) async -> Result<PassageNavigationResult, PassageBridgeFailure> {
        guard isGenerationValid(expectedGeneration) else {
            return .failure(.staleDocumentGeneration(expected: expectedGeneration, current: activeGeneration))
        }
        return .failure(
            .unsupportedInCurrentSurface(
                operation: "Jump to rendered Markdown paragraph",
                surface: .isolatedHTML
            )
        )
    }

    func clearSelection(expectedGeneration: UInt64) async {
        guard isGenerationValid(expectedGeneration) else { return }
        _ = try? await runScript(
            PassageHTMLBridgeScripts.clearSelectionScript,
            arguments: ["token": activeBridgeToken]
        )
    }

    // MARK: - Script Message Reception

    fileprivate func handleScriptMessage(_ message: WKScriptMessage) {
        guard message.name == Self.selectionMessageHandlerName else { return }
        if let webView, message.webView !== webView {
            return
        }
        guard let body = message.body as? [String: Any],
              let token = body["token"] as? String,
              !token.isEmpty,
              token == activeBridgeToken,
              let kind = body["kind"] as? String,
              let selectionController else {
            return
        }

        let generation = activeGeneration
        switch kind {
        case "selected":
            let preview = (body["preview"] as? String) ?? ""
            selectionController.adapterDidUpdateSelection(
                self,
                generation: generation,
                utf16Range: nil,
                previewText: preview,
                source: .live
            )

        case "preserved":
            let preview = (body["preview"] as? String) ?? ""
            selectionController.adapterDidUpdateSelection(
                self,
                generation: generation,
                utf16Range: nil,
                previewText: preview,
                source: .preservedAcrossFocusLoss
            )

        case "cleared":
            selectionController.adapterDidClearSelection(self, generation: generation)

        default:
            break
        }
    }

    // MARK: - Private WebKit Setup & Helpers

    private func installIntoWebView(_ webView: WKWebView) {
        let ucc = webView.configuration.userContentController
        let proxy = WeakScriptMessageHandler(target: self)
        messageHandlerProxy = proxy

        ucc.add(proxy, contentWorld: contentWorld, name: Self.selectionMessageHandlerName)
        installedMessageHandler = true

        let hasBootstrapScript = ucc.userScripts.contains { script in
            script.source == PassageHTMLBridgeScripts.bootstrapUserScript
        }
        if !hasBootstrapScript {
            let userScript = WKUserScript(
                source: PassageHTMLBridgeScripts.bootstrapUserScript,
                injectionTime: .atDocumentEnd,
                forMainFrameOnly: true,
                in: contentWorld
            )
            ucc.addUserScript(userScript)
        }
    }

    private func uninstallFromWebView() {
        if let webView, installedMessageHandler {
            webView.configuration.userContentController.removeScriptMessageHandler(
                forName: Self.selectionMessageHandlerName,
                contentWorld: contentWorld
            )
        }
        installedMessageHandler = false
        messageHandlerProxy = nil
        webView = nil
    }

    private func ownedTokensForCleanup() -> [String] {
        var tokens: [String] = []
        if let lastActivatedBridgeToken, !lastActivatedBridgeToken.isEmpty {
            tokens.append(lastActivatedBridgeToken)
        }
        if !activeBridgeToken.isEmpty, !tokens.contains(activeBridgeToken) {
            tokens.append(activeBridgeToken)
        }
        return tokens
    }

    private static func clearIsolatedWorldState(
        tokens: [String],
        in webView: WKWebView?,
        scriptRunner: ScriptRunner?,
        contentWorld: WKContentWorld
    ) {
        guard !tokens.isEmpty else { return }
        if let scriptRunner {
            Task { @MainActor in
                _ = try? await scriptRunner(
                    PassageHTMLBridgeScripts.invalidateBridgeScript,
                    ["tokens": tokens],
                    WKContentWorld.world(name: PassageHTMLWebViewBridge.contentWorldName)
                )
            }
            return
        }
        guard let webView else { return }
        webView.callAsyncJavaScript(
            PassageHTMLBridgeScripts.invalidateBridgeScript,
            arguments: ["tokens": tokens],
            in: nil,
            in: contentWorld,
            completionHandler: nil
        )
    }

    private func activateCurrentDocument(
        generation: UInt64,
        identity: PassageDocumentIdentity
    ) {
        activationTask?.cancel()
        let token = activeBridgeToken
        lastActivatedBridgeToken = token.isEmpty ? nil : token

        activationTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                _ = try await self.runScript(
                    PassageHTMLBridgeScripts.activateDocumentScript,
                    arguments: [
                        "token": token,
                        "maxPreviewLength": PassageSelectionSummary.maxPreviewUTF16Length
                    ]
                )
                guard !Task.isCancelled,
                      self.isGenerationValid(generation),
                      self.currentDocumentIdentity == identity else {
                    return
                }
                self.selectionController?.adapterDidBecomeReady(
                    self,
                    generation: generation,
                    identity: identity
                )
            } catch {
                guard !Task.isCancelled, self.isGenerationValid(generation) else { return }
                self.selectionController?.adapterDidReportFailure(
                    self,
                    generation: generation,
                    failure: .webKitBridgeUnavailable(reason: error.localizedDescription),
                    resetSelection: true
                )
            }
        }
    }

    private func runScript(
        _ functionBody: String,
        arguments: [String: Any]
    ) async throws -> Any? {
        if let customScriptRunner {
            return try await customScriptRunner(functionBody, arguments, contentWorld)
        }
        guard let webView else {
            throw PassageBridgeFailure.webKitBridgeUnavailable(reason: "WebView is not attached.")
        }
        return try await webView.callAsyncJavaScript(
            functionBody,
            arguments: arguments,
            in: nil,
            contentWorld: contentWorld
        )
    }

    private func isGenerationValid(_ expectedGeneration: UInt64) -> Bool {
        expectedGeneration != 0 && expectedGeneration == activeGeneration
    }

    private func makeBridgeToken(generation: UInt64) -> String {
        "neonink-gen-\(generation)-\(UUID().uuidString)"
    }
}

// MARK: - Weak WKScriptMessageHandler Proxy

@MainActor
private final class WeakScriptMessageHandler: NSObject, WKScriptMessageHandler {
    weak var target: PassageHTMLWebViewBridge?

    init(target: PassageHTMLWebViewBridge) {
        self.target = target
        super.init()
    }

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        target?.handleScriptMessage(message)
    }
}

// MARK: - Static Isolated-World Scripts

/// Compile-time constant scripts executed strictly inside `WKContentWorld.world(name: "app.neonink.m4.passage-bridge")`.
/// Never interpolates user content, URLs, or arbitrary code.
enum PassageHTMLBridgeScripts {
    /// Core runtime installed inside the isolated content world.
    /// Exposes helper functions ONLY on `globalThis.__neonInkPassageBridge` in the isolated world.
    static let bootstrapUserScript: String = """
    (function() {
      if (globalThis.__neonInkPassageBridge && globalThis.__neonInkPassageBridge.installed) {
        return;
      }

      const SKIPPED_TAGS = new Set([
        "SCRIPT", "STYLE", "NOSCRIPT", "TEMPLATE", "HEAD", "TITLE",
        "META", "LINK", "IFRAME", "OBJECT", "EMBED", "AUDIO", "VIDEO"
      ]);

      const BLOCK_TAGS = new Set([
        "ADDRESS", "ARTICLE", "ASIDE", "BLOCKQUOTE", "CAPTION", "DD", "DETAILS",
        "DIALOG", "DIV", "DL", "DT", "FIELDSET", "FIGCAPTION", "FIGURE", "FOOTER",
        "FORM", "H1", "H2", "H3", "H4", "H5", "H6", "HEADER", "HR", "LI", "MAIN",
        "NAV", "OL", "P", "PRE", "SECTION", "SUMMARY", "TABLE", "TBODY", "TFOOT",
        "THEAD", "TR", "UL"
      ]);

      const CELL_TAGS = new Set(["TD", "TH"]);
      const STYLE_ATTR = "data-neonink-passage-style";
      const OVERLAY_ATTR = "data-neonink-passage-overlay";
      const HIGHLIGHT_PREFIX = "neonink-passage-";

      const state = {
        installed: true,
        token: "",
        maxPreviewLength: 240,
        lastNonEmptyRange: null,
        lastPreview: "",
        lastPostedKind: "",
        lastPostedPreview: "",
        debounceTimer: null,
        ownedHighlightKeys: [],
        overlaySpecs: [],
        overlayPalette: {}
      };

      function postSelectionMessage(kind, preview) {
        if (!state.token) return;
        const safePreview = typeof preview === "string" ? preview : "";
        if (state.lastPostedKind === kind && state.lastPostedPreview === safePreview) {
          return;
        }
        state.lastPostedKind = kind;
        state.lastPostedPreview = safePreview;
        try {
          if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.neonInkPassageSelection) {
            window.webkit.messageHandlers.neonInkPassageSelection.postMessage({
              token: state.token,
              kind: kind,
              preview: safePreview
            });
          }
        } catch (_) {}
      }

      function isRangeConnected(range) {
        if (!range) return false;
        try {
          return document.contains(range.startContainer) && document.contains(range.endContainer);
        } catch (_) {
          return false;
        }
      }

      function flushSelectionChange() {
        state.debounceTimer = null;
        if (!state.token) return;

        const sel = window.getSelection();
        if (sel && !sel.isCollapsed && sel.rangeCount > 0) {
          const range = sel.getRangeAt(0);
          const raw = sel.toString();
          if (raw && raw.length > 0) {
            try {
              state.lastNonEmptyRange = range.cloneRange();
            } catch (_) {
              state.lastNonEmptyRange = null;
            }
            const limit = Math.max(16, state.maxPreviewLength || 240);
            const preview = raw.length > limit ? raw.slice(0, limit) : raw;
            state.lastPreview = preview;
            postSelectionMessage("selected", preview);
            return;
          }
        }

        // Selection is collapsed or empty. If focus moved outside the webView (e.g. to a SwiftUI
        // toolbar button or inspector control), preserve the last non-empty DOM Range.
        if (!document.hasFocus() && isRangeConnected(state.lastNonEmptyRange)) {
          postSelectionMessage("preserved", state.lastPreview);
          return;
        }

        state.lastNonEmptyRange = null;
        state.lastPreview = "";
        postSelectionMessage("cleared", "");
      }

      function scheduleSelectionFlush() {
        if (state.debounceTimer !== null) {
          clearTimeout(state.debounceTimer);
        }
        state.debounceTimer = setTimeout(flushSelectionChange, 36);
      }

      function flushImmediatelyIfPending() {
        if (state.debounceTimer !== null) {
          clearTimeout(state.debounceTimer);
          state.debounceTimer = null;
        }
        flushSelectionChange();
      }

      function isHiddenElement(el) {
        if (!el || el.nodeType !== Node.ELEMENT_NODE) return false;
        if (SKIPPED_TAGS.has(el.tagName)) return true;
        if (Element.prototype.hasAttribute.call(el, OVERLAY_ATTR) || Element.prototype.hasAttribute.call(el, STYLE_ATTR)) return true;
        if (Element.prototype.hasAttribute.call(el, "hidden")) return true;
        try {
          const style = window.getComputedStyle(el);
          if (style && (style.display === "none" || style.visibility === "hidden")) {
            return true;
          }
        } catch (_) {}
        return false;
      }

      function isPreformattedElement(el) {
        if (!el || el.nodeType !== Node.ELEMENT_NODE) return false;
        if (el.tagName === "PRE") return true;
        try {
          const style = window.getComputedStyle(el);
          if (style) {
            const ws = style.whiteSpace || "";
            if (ws === "pre" || ws === "pre-wrap" || ws === "break-spaces") {
              return true;
            }
          }
        } catch (_) {}
        return false;
      }

      function isWhitespaceCodeUnit(code) {
        return code === 0x20 || code === 0x09 || code === 0x0A || code === 0x0D || code === 0x0C || code === 0x0B;
      }

      // Deterministic visible-text extraction and exact UTF-16 <-> DOM Range mapping.
      function walkVisibleDocument(options) {
        const collectSegments = !!(options && options.collectSegments);
        const targetRange = (options && options.targetRange) || null;
        const root = document.body || document.documentElement;
        if (!root) {
          return { visibleText: "", utf16Length: 0, segments: [], rangeStart: null, rangeEnd: null };
        }

        const chunks = [];
        const segments = collectSegments ? [] : null;
        let visLen = 0;
        let atBlockStart = true;
        let needsBlockBreak = false;
        let needsCellTab = false;
        let pendingSpace = null;

        let selStart = null;
        let selEnd = null;
        let pendingElementStart = false;
        let pendingWsStartMode = 0; // 0 = none, 1 = before space, 2 = after space
        let pendingWsEnd = false;

        function emitText(str, node, nodeStart, nodeEnd) {
          if (!str || str.length === 0) return;
          const s = visLen;
          visLen += str.length;
          chunks.push(str);
          if (segments && node) {
            segments.push({
              node: node,
              nodeStart: nodeStart,
              nodeEnd: nodeEnd,
              visStart: s,
              visEnd: visLen
            });
          }
          atBlockStart = false;
        }

        function discardPendingSpace() {
          if (pendingWsStartMode !== 0 && selStart === null) {
            selStart = visLen;
            pendingWsStartMode = 0;
          }
          if (pendingWsEnd && selEnd === null) {
            selEnd = visLen;
            pendingWsEnd = false;
          }
          pendingSpace = null;
        }

        function flushSeparatorsBeforeContent() {
          if (needsBlockBreak) {
            discardPendingSpace();
            if (visLen > 0) {
              emitText("\\n", null, 0, 0);
            }
            needsBlockBreak = false;
            needsCellTab = false;
            atBlockStart = true;
          } else if (needsCellTab) {
            discardPendingSpace();
            if (visLen > 0 && !atBlockStart) {
              emitText("\\t", null, 0, 0);
            }
            needsCellTab = false;
          } else if (pendingSpace) {
            const spaceStart = visLen;
            if (pendingWsStartMode === 1 && selStart === null) {
              selStart = spaceStart;
              pendingWsStartMode = 0;
            }
            emitText(" ", pendingSpace.node, pendingSpace.start, pendingSpace.end);
            if (pendingWsStartMode === 2 && selStart === null) {
              selStart = visLen;
              pendingWsStartMode = 0;
            }
            if (pendingWsEnd && selEnd === null) {
              selEnd = visLen;
              pendingWsEnd = false;
            }
            pendingSpace = null;
          }

          if (pendingElementStart && selStart === null) {
            selStart = visLen;
            pendingElementStart = false;
          }
        }

        function visitTextNode(node, preformatted) {
          const raw = node.nodeValue || "";
          const len = raw.length;
          const isStartNode = !!(targetRange && node === targetRange.startContainer);
          const isEndNode = !!(targetRange && node === targetRange.endContainer);

          if (len === 0) {
            if (isStartNode && selStart === null) selStart = visLen;
            if (isEndNode && selEnd === null) selEnd = visLen;
            return;
          }

          if (preformatted) {
            flushSeparatorsBeforeContent();
            const baseVis = visLen;
            if (isStartNode && selStart === null) {
              selStart = baseVis + Math.min(Math.max(0, targetRange.startOffset), len);
            }
            if (isEndNode && selEnd === null) {
              selEnd = baseVis + Math.min(Math.max(0, targetRange.endOffset), len);
            }
            emitText(raw, node, 0, len);
            return;
          }

          let i = 0;
          while (i < len) {
            if (isWhitespaceCodeUnit(raw.charCodeAt(i))) {
              const wsStart = i;
              while (i < len && isWhitespaceCodeUnit(raw.charCodeAt(i))) {
                i += 1;
              }
              const wsEnd = i;
              const canHoldSpace = !atBlockStart && !needsBlockBreak && !needsCellTab && !pendingSpace;
              if (canHoldSpace) {
                pendingSpace = { node: node, start: wsStart, end: wsEnd };
              }
              if (isStartNode && selStart === null && targetRange.startOffset >= wsStart && targetRange.startOffset < wsEnd) {
                if (canHoldSpace) {
                  pendingWsStartMode = (targetRange.startOffset === wsStart) ? 1 : 2;
                } else {
                  pendingElementStart = true;
                }
              }
              if (isEndNode && selEnd === null && targetRange.endOffset > wsStart && targetRange.endOffset <= wsEnd) {
                if (canHoldSpace) {
                  pendingWsEnd = true;
                } else {
                  selEnd = visLen;
                }
              }
            } else {
              const runStart = i;
              while (i < len && !isWhitespaceCodeUnit(raw.charCodeAt(i))) {
                i += 1;
              }
              const runEnd = i;
              flushSeparatorsBeforeContent();
              const baseVis = visLen;
              if (isStartNode && selStart === null && targetRange.startOffset >= runStart && targetRange.startOffset <= runEnd) {
                selStart = baseVis + (targetRange.startOffset - runStart);
              }
              if (isEndNode && selEnd === null && targetRange.endOffset >= runStart && targetRange.endOffset <= runEnd) {
                selEnd = baseVis + (targetRange.endOffset - runStart);
              }
              emitText(raw.slice(runStart, runEnd), node, runStart, runEnd);
            }
          }

          if (isStartNode && selStart === null && targetRange.startOffset >= len) {
            selStart = visLen;
          }
          if (isEndNode && selEnd === null && targetRange.endOffset >= len) {
            selEnd = visLen;
          }
        }

        function visitNode(node, preformatted) {
          if (node.nodeType === Node.TEXT_NODE) {
            visitTextNode(node, preformatted);
            return;
          }
          if (node.nodeType !== Node.ELEMENT_NODE) {
            return;
          }
          if (isHiddenElement(node)) {
            return;
          }

          const tag = node.tagName;
          if (tag === "BR") {
            discardPendingSpace();
            emitText("\\n", null, 0, 0);
            atBlockStart = true;
            return;
          }

          const isBlock = BLOCK_TAGS.has(tag);
          const isCell = CELL_TAGS.has(tag);
          if (isBlock && visLen > 0) {
            discardPendingSpace();
            needsBlockBreak = true;
          } else if (isCell && visLen > 0 && !atBlockStart && !needsBlockBreak) {
            discardPendingSpace();
            needsCellTab = true;
          }

          const nextPre = preformatted || isPreformattedElement(node);
          const children = node.childNodes;
          const isStartEl = !!(targetRange && node === targetRange.startContainer);
          const isEndEl = !!(targetRange && node === targetRange.endContainer);

          for (let k = 0; k < children.length; k += 1) {
            if (isStartEl && selStart === null && targetRange.startOffset === k) {
              pendingElementStart = true;
            }
            if (isEndEl && selEnd === null && targetRange.endOffset === k) {
              discardPendingSpace();
              selEnd = visLen;
            }
            visitNode(children[k], nextPre);
          }

          if (isStartEl && selStart === null && targetRange.startOffset === children.length) {
            pendingElementStart = true;
          }
          if (isEndEl && selEnd === null && targetRange.endOffset === children.length) {
            discardPendingSpace();
            selEnd = visLen;
          }

          if (isBlock && visLen > 0) {
            discardPendingSpace();
            needsBlockBreak = true;
          }
        }

        visitNode(root, false);

        if (pendingElementStart && selStart === null) {
          selStart = visLen;
        }
        if (pendingWsStartMode !== 0 && selStart === null) {
          selStart = visLen;
        }
        if (pendingWsEnd && selEnd === null) {
          selEnd = visLen;
        }

        // Fallback via Range.comparePoint if either boundary landed inside a hidden/skipped node.
        if (targetRange && (selStart === null || selEnd === null) && segments) {
          const needStart = (selStart === null);
          const needEnd = (selEnd === null);
          for (let idx = 0; idx < segments.length; idx += 1) {
            const seg = segments[idx];
            if (needStart && selStart === null) {
              try {
                const cmpEnd = targetRange.comparePoint(seg.node, seg.nodeEnd);
                if (cmpEnd >= 0) {
                  selStart = seg.visStart;
                }
              } catch (_) {}
            }
            if (needEnd) {
              try {
                const cmpStart = targetRange.comparePoint(seg.node, seg.nodeStart);
                if (cmpStart <= 0) {
                  selEnd = seg.visEnd;
                }
              } catch (_) {}
            }
          }
        }

        const visibleText = chunks.join("");
        if (selStart !== null && selEnd !== null) {
          selStart = Math.min(Math.max(0, selStart), visLen);
          selEnd = Math.min(Math.max(selStart, selEnd), visLen);
        }

        return {
          visibleText: visibleText,
          utf16Length: visLen,
          segments: segments || [],
          rangeStart: selStart,
          rangeEnd: selEnd
        };
      }

      function domRangeForUTF16(segments, totalLength, rawStart, rawLength) {
        if (!segments || segments.length === 0 || totalLength <= 0) {
          return null;
        }
        const start = Math.min(Math.max(0, rawStart), totalLength);
        const end = Math.min(Math.max(start, start + Math.max(0, rawLength)), totalLength);

        // Locate start segment (first segment ending strictly after `start`, or last segment for EOF).
        let startSegIndex = -1;
        for (let i = 0; i < segments.length; i += 1) {
          if (segments[i].visEnd > start) {
            startSegIndex = i;
            break;
          }
        }
        if (startSegIndex === -1) {
          startSegIndex = segments.length - 1;
        }
        const startSeg = segments[startSegIndex];

        let startNodeOffset;
        if (start <= startSeg.visStart) {
          startNodeOffset = startSeg.nodeStart;
        } else if (start >= startSeg.visEnd) {
          startNodeOffset = startSeg.nodeEnd;
        } else if ((startSeg.nodeEnd - startSeg.nodeStart) === (startSeg.visEnd - startSeg.visStart)) {
          startNodeOffset = startSeg.nodeStart + (start - startSeg.visStart);
        } else {
          startNodeOffset = startSeg.nodeStart;
        }

        if (end <= start) {
          const collapsed = document.createRange();
          collapsed.setStart(startSeg.node, startNodeOffset);
          collapsed.setEnd(startSeg.node, startNodeOffset);
          return { range: collapsed, resolvedStart: start, resolvedLength: 0 };
        }

        let endSegIndex = -1;
        for (let i = segments.length - 1; i >= 0; i -= 1) {
          if (segments[i].visStart < end) {
            endSegIndex = i;
            break;
          }
        }
        if (endSegIndex === -1 || endSegIndex < startSegIndex) {
          const collapsed = document.createRange();
          collapsed.setStart(startSeg.node, startNodeOffset);
          collapsed.setEnd(startSeg.node, startNodeOffset);
          return { range: collapsed, resolvedStart: start, resolvedLength: 0 };
        }
        const endSeg = segments[endSegIndex];

        let endNodeOffset;
        if (end >= endSeg.visEnd) {
          endNodeOffset = endSeg.nodeEnd;
        } else if (end <= endSeg.visStart) {
          endNodeOffset = endSeg.nodeStart;
        } else if ((endSeg.nodeEnd - endSeg.nodeStart) === (endSeg.visEnd - endSeg.visStart)) {
          endNodeOffset = endSeg.nodeStart + (end - endSeg.visStart);
        } else {
          endNodeOffset = endSeg.nodeEnd;
        }

        const range = document.createRange();
        range.setStart(startSeg.node, startNodeOffset);
        range.setEnd(endSeg.node, endNodeOffset);
        return { range: range, resolvedStart: start, resolvedLength: end - start };
      }

      function clearHighlightsInternal(removeStyleElement) {
        if (typeof CSS !== "undefined" && CSS.highlights) {
          for (let i = 0; i < state.ownedHighlightKeys.length; i += 1) {
            try {
              CSS.highlights.delete(state.ownedHighlightKeys[i]);
            } catch (_) {}
          }
        }
        state.ownedHighlightKeys = [];
        state.overlaySpecs = [];
        state.overlayPalette = {};

        const existingOverlay = document.querySelector("[" + OVERLAY_ATTR + "='true']");
        if (existingOverlay && existingOverlay.parentNode) {
          existingOverlay.parentNode.removeChild(existingOverlay);
        }

        if (removeStyleElement) {
          const existingStyle = document.querySelector("style[" + STYLE_ATTR + "='true']");
          if (existingStyle && existingStyle.parentNode) {
            existingStyle.parentNode.removeChild(existingStyle);
          }
        }
      }

      function renderOverlayRects(specs, palette) {
        const existingOverlay = document.querySelector("[" + OVERLAY_ATTR + "='true']");
        if (existingOverlay && existingOverlay.parentNode) {
          existingOverlay.parentNode.removeChild(existingOverlay);
        }
        if (!specs || specs.length === 0) {
          return { ok: true };
        }
        const host = document.body || document.documentElement;
        if (!host) {
          return { ok: false, reason: "Document body unavailable for highlight overlays." };
        }

        const container = document.createElement("div");
        container.setAttribute(OVERLAY_ATTR, "true");
        container.setAttribute("aria-hidden", "true");
        container.style.position = "absolute";
        container.style.top = "0px";
        container.style.left = "0px";
        container.style.width = "0px";
        container.style.height = "0px";
        container.style.pointerEvents = "none";
        container.style.userSelect = "none";
        container.style.zIndex = "2147483640";
        host.appendChild(container);

        // Verify inline styles were not stripped/blocked by a strict document CSP.
        const computed = window.getComputedStyle(container);
        if (computed && computed.pointerEvents !== "none") {
          if (container.parentNode) container.parentNode.removeChild(container);
          return { ok: false, reason: "Document Content-Security-Policy blocked highlight styles." };
        }

        const scrollX = window.scrollX || 0;
        const scrollY = window.scrollY || 0;

        for (let i = 0; i < specs.length; i += 1) {
          const spec = specs[i];
          const color = palette[spec.bucket] || "rgba(255, 77, 184, 0.24)";
          const rects = spec.range.getClientRects();
          for (let j = 0; j < rects.length; j += 1) {
            const r = rects[j];
            if (r.width <= 0 || r.height <= 0) continue;
            const box = document.createElement("div");
            box.setAttribute(OVERLAY_ATTR, "true");
            box.style.position = "absolute";
            box.style.left = (r.left + scrollX) + "px";
            box.style.top = (r.top + scrollY) + "px";
            box.style.width = r.width + "px";
            box.style.height = r.height + "px";
            box.style.backgroundColor = color;
            box.style.borderRadius = "2px";
            box.style.pointerEvents = "none";
            box.style.userSelect = "none";
            container.appendChild(box);
          }
        }
        return { ok: true };
      }

      function ensureHighlightStyleSheet(palette) {
        let styleEl = document.querySelector("style[" + STYLE_ATTR + "='true']");
        if (!styleEl) {
          styleEl = document.createElement("style");
          styleEl.setAttribute(STYLE_ATTR, "true");
          const parent = document.head || document.documentElement;
          if (!parent) return false;
          parent.appendChild(styleEl);
        }
        const rules = [];
        const keys = Object.keys(palette || {});
        for (let i = 0; i < keys.length; i += 1) {
          const bucket = keys[i];
          if (!/^[a-zA-Z0-9_-]+$/.test(bucket)) continue;
          const color = palette[bucket];
          if (typeof color !== "string" || !/^rgba\\(\\d{1,3},\\s*\\d{1,3},\\s*\\d{1,3},\\s*[0-9.]+\\)$/.test(color)) {
            continue;
          }
          rules.push("::highlight(" + HIGHLIGHT_PREFIX + bucket + ") { background-color: " + color + "; }");
        }
        styleEl.textContent = rules.join("\\n");
        try {
          if (styleEl.sheet && styleEl.sheet.cssRules && styleEl.sheet.cssRules.length > 0) {
            return true;
          }
        } catch (_) {}
        if (styleEl.parentNode) {
          styleEl.parentNode.removeChild(styleEl);
        }
        return false;
      }

      document.addEventListener("selectionchange", scheduleSelectionFlush, false);
      document.addEventListener("mouseup", flushImmediatelyIfPending, false);
      document.addEventListener("keyup", flushImmediatelyIfPending, false);
      window.addEventListener("blur", function() {
        flushImmediatelyIfPending();
      }, false);
      window.addEventListener("resize", function() {
        if (state.overlaySpecs.length > 0) {
          renderOverlayRects(state.overlaySpecs, state.overlayPalette);
        }
      }, { passive: true });

      globalThis.__neonInkPassageBridge = {
        installed: true,
        activate: function(token, maxPreviewLength) {
          if (state.debounceTimer !== null) {
            clearTimeout(state.debounceTimer);
            state.debounceTimer = null;
          }
          clearHighlightsInternal(true);
          state.token = token || "";
          state.maxPreviewLength = maxPreviewLength || 240;
          state.lastNonEmptyRange = null;
          state.lastPreview = "";
          state.lastPostedKind = "";
          state.lastPostedPreview = "";
          return { ok: true };
        },
        invalidate: function(tokens) {
          const tokenList = Array.isArray(tokens) ? tokens : (typeof tokens === "string" && tokens ? [tokens] : []);
          if (!state.token || tokenList.indexOf(state.token) === -1) {
            return { stale: true };
          }
          if (state.debounceTimer !== null) {
            clearTimeout(state.debounceTimer);
            state.debounceTimer = null;
          }
          clearHighlightsInternal(true);
          state.token = "";
          state.lastNonEmptyRange = null;
          state.lastPreview = "";
          state.lastPostedKind = "";
          state.lastPostedPreview = "";
          return { ok: true };
        },
        captureSnapshot: function(token, includeSelection) {
          if (!token || token !== state.token) {
            return { stale: true };
          }
          let targetRange = null;
          let selectionSource = "none";

          if (includeSelection) {
            const sel = window.getSelection();
            if (sel && !sel.isCollapsed && sel.rangeCount > 0) {
              const liveRange = sel.getRangeAt(0);
              if (sel.toString().length > 0) {
                targetRange = liveRange;
                selectionSource = "live";
                try {
                  state.lastNonEmptyRange = liveRange.cloneRange();
                } catch (_) {}
              }
            }
            if (!targetRange && isRangeConnected(state.lastNonEmptyRange)) {
              targetRange = state.lastNonEmptyRange;
              selectionSource = "preservedAcrossFocusLoss";
            }
          }

          const walked = walkVisibleDocument({
            collectSegments: !!targetRange,
            targetRange: targetRange
          });

          if (!targetRange || walked.rangeStart === null || walked.rangeEnd === null || walked.rangeEnd <= walked.rangeStart) {
            return {
              visibleText: walked.visibleText,
              utf16Length: walked.utf16Length,
              selectionSource: "none"
            };
          }

          return {
            visibleText: walked.visibleText,
            utf16Length: walked.utf16Length,
            selectionSource: selectionSource,
            rangeStart: walked.rangeStart,
            rangeLength: walked.rangeEnd - walked.rangeStart
          };
        },
        applyHighlights: function(token, highlights, palette) {
          if (!token || token !== state.token) {
            return { stale: true };
          }
          clearHighlightsInternal(false);

          if (!Array.isArray(highlights) || highlights.length === 0) {
            const cssSupported = (typeof CSS !== "undefined" && !!CSS.highlights && typeof Highlight !== "undefined");
            return {
              mode: cssSupported ? "css" : "overlay",
              appliedCount: 0,
              skippedOutOfBoundsCount: 0
            };
          }

          const walked = walkVisibleDocument({ collectSegments: true });
          const totalLen = walked.utf16Length;
          const byBucket = {};
          const resolvedSpecs = [];
          let appliedCount = 0;
          let skippedCount = 0;

          for (let i = 0; i < highlights.length; i += 1) {
            const item = highlights[i];
            const start = typeof item.start === "number" ? item.start : -1;
            const length = typeof item.length === "number" ? item.length : 0;
            const bucket = typeof item.bucket === "string" ? item.bucket : "sharedComment";
            if (start < 0 || length <= 0 || start >= totalLen) {
              skippedCount += 1;
              continue;
            }
            const clampedLen = Math.min(length, totalLen - start);
            const mapped = domRangeForUTF16(walked.segments, totalLen, start, clampedLen);
            if (!mapped || !mapped.range) {
              skippedCount += 1;
              continue;
            }
            appliedCount += 1;
            if (!byBucket[bucket]) {
              byBucket[bucket] = [];
            }
            byBucket[bucket].push(mapped.range);
            resolvedSpecs.push({ bucket: bucket, range: mapped.range });
          }

          const canUseCSSHighlight = (
            typeof CSS !== "undefined" &&
            !!CSS.highlights &&
            typeof Highlight !== "undefined" &&
            ensureHighlightStyleSheet(palette)
          );

          if (canUseCSSHighlight) {
            const buckets = Object.keys(byBucket);
            for (let i = 0; i < buckets.length; i += 1) {
              const bucket = buckets[i];
              const key = HIGHLIGHT_PREFIX + bucket;
              CSS.highlights.set(key, new Highlight(...byBucket[bucket]));
              state.ownedHighlightKeys.push(key);
            }
            return {
              mode: "css",
              appliedCount: appliedCount,
              skippedOutOfBoundsCount: skippedCount
            };
          }

          const overlayOutcome = renderOverlayRects(resolvedSpecs, palette || {});
          if (overlayOutcome.ok) {
            state.overlaySpecs = resolvedSpecs;
            state.overlayPalette = palette || {};
            return {
              mode: "overlay",
              appliedCount: appliedCount,
              skippedOutOfBoundsCount: skippedCount
            };
          }

          return {
            mode: "degraded",
            reason: overlayOutcome.reason || "Highlight styles were blocked by document security policy.",
            appliedCount: 0,
            skippedOutOfBoundsCount: skippedCount
          };
        },
        jumpToRange: function(token, start, length) {
          if (!token || token !== state.token) {
            return { stale: true };
          }
          const walked = walkVisibleDocument({ collectSegments: true });
          const totalLen = walked.utf16Length;
          if (totalLen <= 0) {
            return { error: "empty", documentUTF16Length: 0 };
          }
          if (start < 0 || start > totalLen || (length > 0 && start >= totalLen)) {
            return { error: "outOfBounds", documentUTF16Length: totalLen };
          }

          const effectiveLen = length > 0 ? Math.min(length, totalLen - start) : 0;
          const measureLen = effectiveLen > 0 ? effectiveLen : (start < totalLen ? 1 : 0);
          const mapped = domRangeForUTF16(walked.segments, totalLen, start, measureLen);
          if (!mapped || !mapped.range) {
            return { error: "outOfBounds", documentUTF16Length: totalLen };
          }

          let didScroll = false;
          const rect = mapped.range.getBoundingClientRect();
          if (rect && (rect.width > 0 || rect.height > 0)) {
            const viewportHeight = window.innerHeight || 600;
            const targetY = Math.max(0, (window.scrollY || 0) + rect.top - Math.round(viewportHeight * 0.25));
            window.scrollTo({ top: targetY, behavior: "auto" });
            didScroll = true;
          } else {
            const container = mapped.range.startContainer;
            const el = container && container.nodeType === Node.ELEMENT_NODE ? container : (container && container.parentElement);
            if (el && typeof el.scrollIntoView === "function") {
              el.scrollIntoView({ block: "center", inline: "nearest" });
              didScroll = true;
            }
          }

          return {
            didScroll: didScroll,
            resolvedStart: start,
            resolvedLength: effectiveLen
          };
        },
        clearSelection: function(token) {
          if (!token || token !== state.token) {
            return { stale: true };
          }
          state.lastNonEmptyRange = null;
          state.lastPreview = "";
          state.lastPostedKind = "cleared";
          state.lastPostedPreview = "";
          const sel = window.getSelection();
          if (sel) {
            sel.removeAllRanges();
          }
          return { ok: true };
        }
      };
    })();
    """

    static let activateDocumentScript: String = """
    \(bootstrapUserScript)
    return globalThis.__neonInkPassageBridge.activate(token, maxPreviewLength);
    """

    static let captureSnapshotScript: String = """
    if (!globalThis.__neonInkPassageBridge) {
      return { stale: true };
    }
    return globalThis.__neonInkPassageBridge.captureSnapshot(token, includeSelection);
    """

    static let applyHighlightsScript: String = """
    if (!globalThis.__neonInkPassageBridge) {
      return { stale: true };
    }
    return globalThis.__neonInkPassageBridge.applyHighlights(token, highlights, palette);
    """

    static let jumpToRangeScript: String = """
    if (!globalThis.__neonInkPassageBridge) {
      return { stale: true };
    }
    return globalThis.__neonInkPassageBridge.jumpToRange(token, start, length);
    """

    static let clearSelectionScript: String = """
    if (!globalThis.__neonInkPassageBridge) {
      return { stale: true };
    }
    return globalThis.__neonInkPassageBridge.clearSelection(token);
    """

    static let invalidateBridgeScript: String = """
    if (!globalThis.__neonInkPassageBridge) {
      return { stale: true };
    }
    return globalThis.__neonInkPassageBridge.invalidate(tokens);
    """
}
