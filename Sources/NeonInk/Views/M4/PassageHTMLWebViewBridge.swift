import AppKit
import Foundation
import NeonInkCore
import WebKit

/// Safe, isolated `WKContentWorld` bridge enabling passage selection tracking,
/// on-demand visible text + UTF-16 range capture, non-mutating highlights, and
/// scroll/jump navigation for `IsolatedHTMLPreviewView`.
///
/// Security invariants:
/// - Never alters page JavaScript settings (`allowsContentJavaScript` is owned by the
///   isolated preview controller/settings); works identically with page JS on or off.
/// - Never alters `WKContentRuleList` remote-blocking or navigation policies.
/// - Never mutates source files or DOM text nodes.
/// - Never evaluates user text or arbitrary strings as JavaScript; all scripts
///   are static constants and runtime arguments are passed structurally via
///   `WKWebView.callAsyncJavaScript(_:arguments:in:contentWorld:)`.
/// - Scopes its `WKUserScript` and `WKScriptMessageHandler` strictly to a private
///   named `WKContentWorld` (`app.neonink.m4.passage-bridge`), inaccessible to page JS.
/// - Maps highlight roles to opaque, non-semantic bucket keys so annotation role names
///   stay out of shared DOM styles and `CSS.highlights`.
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
    private var installedBootstrapUserScript = false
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

    /// Tears down message handlers, bootstrap user script, pending tasks, isolated-world
    /// highlights and listeners owned by this bridge, and detaches from controller.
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
        let identity = currentDocumentIdentity
        let dict: [String: Any]
        switch await callBridge(
            PassageHTMLBridgeScripts.captureSnapshotScript,
            arguments: ["includeSelection": true],
            expectedGeneration: expectedGeneration,
            responseLabel: "Snapshot"
        ) {
        case .success(let payload):
            dict = payload
        case .failure(let failure):
            return .failure(failure)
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
    }

    func captureVisibleDocumentText(
        expectedGeneration: UInt64
    ) async -> Result<PassageVisibleTextSnapshot, PassageBridgeFailure> {
        let identity = currentDocumentIdentity
        let dict: [String: Any]
        switch await callBridge(
            PassageHTMLBridgeScripts.captureSnapshotScript,
            arguments: ["includeSelection": false],
            expectedGeneration: expectedGeneration,
            responseLabel: "Visible text"
        ) {
        case .success(let payload):
            dict = payload
        case .failure(let failure):
            return .failure(failure)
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
    }

    func applyHighlights(
        _ highlights: [PassageHighlight],
        expectedGeneration: UInt64
    ) async -> Result<PassageHighlightResult, PassageBridgeFailure> {
        let rawPalette = PassageHighlightPalette.cssPaletteDictionary(for: themeColors)
        let sortedRoleKeys = rawPalette.keys.sorted()
        let bucketByRoleKey = Dictionary(
            uniqueKeysWithValues: sortedRoleKeys.enumerated().map { ($0.element, "b\($0.offset)") }
        )
        let palette = Dictionary(
            uniqueKeysWithValues: sortedRoleKeys.enumerated().compactMap { index, roleKey in
                rawPalette[roleKey].map { ("b\(index)", $0) }
            }
        )
        let highlightPayloads: [[String: Any]] = highlights.map { item in
            let roleKey = item.isEmphasized ? "\(item.role.rawValue)-emph" : item.role.rawValue
            return [
                "start": max(0, item.utf16Range.location),
                "length": max(0, item.utf16Range.length),
                "bucket": bucketByRoleKey[roleKey] ?? "b0"
            ]
        }

        let dict: [String: Any]
        switch await callBridge(
            PassageHTMLBridgeScripts.applyHighlightsScript,
            arguments: [
                "highlights": highlightPayloads,
                "palette": palette
            ],
            expectedGeneration: expectedGeneration,
            responseLabel: "Highlight"
        ) {
        case .success(let payload):
            dict = payload
        case .failure(let failure):
            return .failure(failure)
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

        let dict: [String: Any]
        switch await callBridge(
            PassageHTMLBridgeScripts.jumpToRangeScript,
            arguments: [
                "start": range.location,
                "length": range.length
            ],
            expectedGeneration: expectedGeneration,
            responseLabel: "Jump"
        ) {
        case .success(let payload):
            dict = payload
        case .failure(let failure):
            return .failure(failure)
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
        guard message.name == Self.selectionMessageHandlerName,
              isDocumentLoaded,
              let webView,
              message.webView === webView,
              message.frameInfo.isMainFrame,
              message.world.name == Self.contentWorldName else {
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
        installedBootstrapUserScript = true
    }

    private func uninstallFromWebView() {
        if let webView {
            let ucc = webView.configuration.userContentController
            if installedMessageHandler {
                ucc.removeScriptMessageHandler(
                    forName: Self.selectionMessageHandlerName,
                    contentWorld: contentWorld
                )
            }
            if installedBootstrapUserScript {
                let remainingScripts = ucc.userScripts.filter { script in
                    script.source != PassageHTMLBridgeScripts.bootstrapUserScript
                }
                ucc.removeAllUserScripts()
                for script in remainingScripts {
                    ucc.addUserScript(script)
                }
            }
        }
        installedMessageHandler = false
        installedBootstrapUserScript = false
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
                    contentWorld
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
                        "maxPreviewLength": PassageSelectionSummary.maxPreviewUTF16Length,
                        "pageScriptsEnabled": self.webView?.configuration.defaultWebpagePreferences.allowsContentJavaScript ?? true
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

    private func callBridge(
        _ script: String,
        arguments: [String: Any] = [:],
        expectedGeneration: UInt64,
        responseLabel: String
    ) async -> Result<[String: Any], PassageBridgeFailure> {
        guard isGenerationValid(expectedGeneration) else {
            return .failure(.staleDocumentGeneration(expected: expectedGeneration, current: activeGeneration))
        }
        var mergedArguments = arguments
        mergedArguments["token"] = activeBridgeToken

        do {
            let raw = try await runScript(script, arguments: mergedArguments)
            guard isGenerationValid(expectedGeneration) else {
                return .failure(.staleDocumentGeneration(expected: expectedGeneration, current: activeGeneration))
            }
            guard let dict = raw as? [String: Any] else {
                return .failure(.invalidBridgePayload(reason: "\(responseLabel) response was not a dictionary."))
            }
            if (dict["stale"] as? Bool) == true {
                return .failure(.staleDocumentGeneration(expected: expectedGeneration, current: activeGeneration))
            }
            return .success(dict)
        } catch {
            guard isGenerationValid(expectedGeneration) else {
                return .failure(.staleDocumentGeneration(expected: expectedGeneration, current: activeGeneration))
            }
            return .failure(.webKitEvaluationFailed(reason: error.localizedDescription))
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
