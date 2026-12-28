import AppKit
import Foundation
import NeonInkCore
import NeonInkRendering
import WebKit

/// Safe, isolated `WKContentWorld` bridge enabling passage selection tracking,
/// on-demand visible text + UTF-16 range capture, non-mutating highlights, and
/// scroll/jump navigation for `IsolatedHTMLPreviewView`.
///
/// Security invariants:
/// - Leaves page JavaScript settings to the isolated preview controller.
/// - Never alters `WKContentRuleList` remote-blocking or navigation policies.
/// - Never mutates source files or DOM text nodes.
/// - Never evaluates user text or arbitrary strings as JavaScript; all scripts
///   are static constants and runtime arguments are passed structurally via
///   `WKWebView.callAsyncJavaScript(_:arguments:in:contentWorld:)`.
/// - Scopes its `WKUserScript` and `WKScriptMessageHandler` strictly to a private
///   named `WKContentWorld` (`app.neonink.m4.passage-bridge`), inaccessible to page JS.
/// - Draws highlights in AppKit unless the attached preview controller guarantees
///   page JavaScript is disabled. Only that script-free path uses DOM highlights.
@MainActor
final class PassageHTMLWebViewBridge: NSObject, PassageSurfaceAdapter {
    static let contentWorldName = "app.neonink.m4.passage-bridge"
    static let selectionMessageHandlerName = "neonInkPassageSelection"

    typealias ScriptRunner = @MainActor (
        _ functionBody: String,
        _ arguments: [String: Any],
        _ contentWorld: WKContentWorld
    ) async throws -> Any?

    struct ScriptMessageEnvelope {
        let name: String
        let body: Any
        let isMatchingWebView: Bool
        let isMainFrame: Bool
        let worldName: String?
    }

    private struct HighlightExpectation {
        let utf16Range: NSRange
        let expectedText: String
    }

    private struct RangeExpectation {
        let expectedText: String?
        let expectedContext: String?
        let expectedContextOffset: Int?
    }

    let contentWorld: WKContentWorld = .world(name: PassageHTMLWebViewBridge.contentWorldName)

    var surfaceKind: PassageSurfaceKind { .isolatedHTML }
    private(set) var currentDocumentIdentity: PassageDocumentIdentity?

    static let maxNativeHighlightRects = 512

    private weak var webView: WKWebView?
    private weak var selectionController: PassageSelectionController?
    private var messageHandlerProxy: WeakScriptMessageHandler?
    private var installedMessageHandler = false
    private var installedBootstrapUserScript = false
    private var themeColors: ThemePaletteColors
    private let customScriptRunner: ScriptRunner?

    private var activeGeneration: UInt64 = 0
    private(set) var activeBridgeToken: String = ""
    private var lastActivatedBridgeToken: String?
    private var isDocumentLoaded = false
    private var activationTask: Task<Void, Never>?
    private var activeHighlightRevision: UInt64 = 0
    private var lastAppliedNativeHighlightSequence: UInt64 = 0
    private var activeHighlightSlotStyles: [Int: PassageHTMLHighlightSlotStyle] = [:]
    private var highlightOverlay: PassageHTMLHighlightOverlayView?

    // Only a controller known to have disabled page scripts for this attachment
    // may draw inside the shared DOM. A mutable WebKit default is insufficient.
    private weak var scriptFreeController: IsolatedHTMLPreviewController?
    private var usesNativeHighlightOverlay: Bool {
        guard let scriptFreeController, let webView else { return true }
        return webView.navigationDelegate !== scriptFreeController || scriptFreeController.webView !== webView
    }

    private var visibleTextBaseline: NSString?
    private var fallbackSnapshotText: NSString?
    private var lastSelectionCapture: HighlightExpectation?
    private var appliedHighlightExpectations: [String: HighlightExpectation] = [:]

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
            let controller = webView.navigationDelegate as? IsolatedHTMLPreviewController
            scriptFreeController = controller?.javaScriptPolicy == .disabled ? controller : nil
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
            advanceHighlightRevision()
            highlightOverlay?.clear()
            resetOffsetBaselines()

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
            let generation = activeGeneration
            Task { @MainActor [weak self, weak controller] in
                guard let self, let controller, self.selectionController === controller, controller.isReady else { return }
                _ = await self.applyHighlights(controller.activeHighlights, expectedGeneration: generation)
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
        advanceHighlightRevision()
        highlightOverlay?.clear()
        resetOffsetBaselines()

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
        advanceHighlightRevision()
        highlightOverlay?.clear()
        resetOffsetBaselines()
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
        resetOffsetBaselines()
        if let selectionController {
            selectionController.detachAdapter(self)
            self.selectionController = nil
        }
        let tokensToClear = ownedTokensForCleanup()
        let targetWebView = webView
        let runner = customScriptRunner
        let world = contentWorld

        activeGeneration &+= 1
        advanceHighlightRevision()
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
        fallbackSnapshotText = nsVisible
        if let resolvedRange, let resolvedSelectedText {
            lastSelectionCapture = HighlightExpectation(
                utf16Range: resolvedRange,
                expectedText: resolvedSelectedText
            )
        } else {
            lastSelectionCapture = nil
        }
        let snapshot = PassageDocumentSnapshot(
            surface: .isolatedHTML,
            documentGeneration: expectedGeneration,
            documentURL: identity?.documentURL,
            contentRevision: identity?.contentRevision,
            visibleText: visibleText,
            selectionRange: resolvedRange,
            selectedText: resolvedSelectedText,
            selectionSource: effectiveSource,
            htmlRangeVersion: Self.strictInt(dict["rangeVersion"])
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

        visibleTextBaseline = visibleText as NSString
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
        guard isGenerationValid(expectedGeneration) else {
            return .failure(.staleDocumentGeneration(expected: expectedGeneration, current: activeGeneration))
        }

        let useNativeOverlay = usesNativeHighlightOverlay
        let highlightRevision = advanceHighlightRevision()

        let paletteEntries = PassageHighlightRole.allCases.flatMap { role in
            [false, true].map { emph in
                (
                    emph ? "\(role.rawValue)-emph" : role.rawValue,
                    emph,
                    PassageHighlightPalette.colors(for: role, isEmphasized: emph, themeColors: themeColors)
                )
            }
        }.sorted { $0.0 < $1.0 }
        let slotByRoleKey = Dictionary(uniqueKeysWithValues: paletteEntries.enumerated().map { ($0.element.0, $0.offset) })
        let cssPalette: [String: String]
        if useNativeOverlay {
            activeHighlightSlotStyles = Dictionary(uniqueKeysWithValues: paletteEntries.enumerated().map {
                ($0.offset, PassageHTMLHighlightSlotStyle.overlayStyle(from: $0.element.2, isEmphasized: $0.element.1))
            })
            cssPalette = [:]
        } else {
            removeNativeHighlightOverlay()
            cssPalette = Dictionary(uniqueKeysWithValues: paletteEntries.enumerated().map { ("b\($0.offset)", $0.element.2.cssRGBA) })
        }

        var nextExpectations: [String: HighlightExpectation] = [:]
        nextExpectations.reserveCapacity(highlights.count)
        let highlightPayloads: [[String: Any]] = highlights.map { item in
            let slot = slotByRoleKey[item.isEmphasized ? "\(item.role.rawValue)-emph" : item.role.rawValue] ?? 0
            var payload: [String: Any] = [
                "start": max(0, item.utf16Range.location),
                "length": max(0, item.utf16Range.length)
            ]
            if useNativeOverlay {
                payload["slot"] = slot
            } else {
                payload["bucket"] = "b\(slot)"
            }
            let expectation = expectedRangeContent(for: item.utf16Range, highlightID: item.id)
            if let expectedText = expectation.expectedText {
                payload["expectedText"] = expectedText
                nextExpectations[item.id] = HighlightExpectation(
                    utf16Range: item.utf16Range,
                    expectedText: expectedText
                )
            }
            return payload
        }

        let dict: [String: Any]
        switch await callBridge(
            PassageHTMLBridgeScripts.applyHighlightsScript,
            arguments: [
                "highlights": highlightPayloads,
                "palette": cssPalette,
                "nativeOverlay": useNativeOverlay,
                "highlightRevision": NSNumber(value: highlightRevision)
            ],
            expectedGeneration: expectedGeneration,
            responseLabel: "Highlight"
        ) {
        case .success(let payload):
            dict = payload
        case .failure(let failure):
            if useNativeOverlay, isGenerationValid(expectedGeneration), highlightRevision == activeHighlightRevision {
                highlightOverlay?.clear()
            }
            return .failure(failure)
        }

        if highlightRevision == activeHighlightRevision { appliedHighlightExpectations = nextExpectations }

        let appliedCount = (dict["appliedCount"] as? NSNumber)?.intValue ?? 0
        let skippedCount = (dict["skippedOutOfBoundsCount"] as? NSNumber)?.intValue ?? 0
        if useNativeOverlay, highlightRevision == activeHighlightRevision {
            if let webView, appliedCount > 0 {
                let sequence = Self.strictUInt64(dict["sequence"]) ?? 1
                _ = applyNativeHighlightUpdate(
                    revision: highlightRevision,
                    sequence: sequence,
                    rawRects: dict["rects"],
                    in: webView
                )
            } else {
                highlightOverlay?.clear()
            }
        }

        let modeString = useNativeOverlay ? "overlay" : ((dict["mode"] as? String) ?? "css")
        let mode: PassageHighlightMode
        switch modeString {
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
                mode: mode,
                lastHighlightApplied: dict["lastHighlightApplied"] as? Bool ?? false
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

        let expectation = expectedRangeContent(for: range)
        var jumpArguments: [String: Any] = [
            "start": range.location,
            "length": range.length,
            "expectedText": NSNull(),
            "expectedContext": NSNull(),
            "expectedContextOffset": NSNull()
        ]
        if let expectedText = expectation.expectedText {
            jumpArguments["expectedText"] = expectedText
        }
        if let expectedContext = expectation.expectedContext {
            jumpArguments["expectedContext"] = expectedContext
        }
        if let expectedContextOffset = expectation.expectedContextOffset {
            jumpArguments["expectedContextOffset"] = expectedContextOffset
        }
        let dict: [String: Any]
        switch await callBridge(
            PassageHTMLBridgeScripts.jumpToRangeScript,
            arguments: jumpArguments,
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
            if errorKind == "staleText" {
                return .failure(.staleTextOffsets(requested: range, documentUTF16Length: docLength))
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
        handleScriptMessageEnvelope(
            ScriptMessageEnvelope(
                name: message.name,
                body: message.body,
                isMatchingWebView: message.webView === webView,
                isMainFrame: message.frameInfo.isMainFrame,
                worldName: message.world.name
            )
        )
    }

    func handleScriptMessageEnvelope(_ envelope: ScriptMessageEnvelope) {
        guard envelope.name == Self.selectionMessageHandlerName,
              isDocumentLoaded,
              let webView,
              envelope.isMatchingWebView,
              envelope.isMainFrame,
              envelope.worldName == Self.contentWorldName else {
            return
        }
        guard let body = envelope.body as? [String: Any],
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
                htmlRangeVersion: Self.strictInt(body["rangeVersion"]),
                source: .live
            )

        case "preserved":
            let preview = (body["preview"] as? String) ?? ""
            selectionController.adapterDidUpdateSelection(
                self,
                generation: generation,
                utf16Range: nil,
                previewText: preview,
                htmlRangeVersion: Self.strictInt(body["rangeVersion"]),
                source: .preservedAcrossFocusLoss
            )

        case "cleared":
            selectionController.adapterDidClearSelection(self, generation: generation)

        case "highlightRects":
            guard let revision = Self.strictUInt64(body["revision"]),
                  let sequence = Self.strictUInt64(body["sequence"]) else {
                return
            }
            _ = applyNativeHighlightUpdate(
                revision: revision,
                sequence: sequence,
                rawRects: body["rects"],
                in: webView
            )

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
        removeNativeHighlightOverlay()
        installedMessageHandler = false
        installedBootstrapUserScript = false
        messageHandlerProxy = nil
        webView = nil
    }

    @discardableResult
    func applyNativeHighlightUpdate(
        revision: UInt64,
        sequence: UInt64,
        rawRects: Any?,
        in webView: WKWebView
    ) -> Bool {
        guard usesNativeHighlightOverlay,
              revision == activeHighlightRevision,
              sequence > lastAppliedNativeHighlightSequence else {
            return false
        }
        lastAppliedNativeHighlightSequence = sequence
        let rects = Self.decodeNativeHighlightRects(
            rawRects,
            bounds: webView.bounds,
            pageZoom: webView.pageZoom,
            validSlots: Set(activeHighlightSlotStyles.keys)
        )
        updateNativeHighlightOverlay(rects: rects, in: webView)
        return true
    }

    static func decodeNativeHighlightRects(
        _ raw: Any?,
        bounds: CGRect,
        pageZoom: CGFloat,
        validSlots: Set<Int>,
        maxRects: Int = maxNativeHighlightRects
    ) -> [PassageHTMLHighlightRect] {
        guard maxRects > 0,
              let items = raw as? [Any],
              !items.isEmpty,
              bounds.width.isFinite,
              bounds.height.isFinite,
              bounds.width > 0,
              bounds.height > 0 else {
            return []
        }
        let clipBounds = CGRect(origin: .zero, size: bounds.size)
        let scale: Double = (pageZoom.isFinite && pageZoom > 0) ? Double(pageZoom) : 1.0
        return items.prefix(maxRects).compactMap { item in
            guard let d = item as? [String: Any],
                  let slot = strictInt(d["slot"]), validSlots.contains(slot),
                  let x = finiteDouble(d["x"]), let y = finiteDouble(d["y"]),
                  let w = finiteDouble(d["w"]), let h = finiteDouble(d["h"]),
                  w > 0, h > 0 else {
                return nil
            }
            let sx = x * scale
            let sy = y * scale
            let sw = w * scale
            let sh = h * scale
            guard sx.isFinite, sy.isFinite, sw.isFinite, sh.isFinite, sw > 0, sh > 0 else {
                return nil
            }
            let rect = CGRect(x: sx, y: sy, width: sw, height: sh).intersection(clipBounds)
            guard !rect.isNull, !rect.isEmpty,
                  rect.minX.isFinite, rect.minY.isFinite,
                  rect.maxX.isFinite, rect.maxY.isFinite,
                  rect.width > 0, rect.height > 0 else {
                return nil
            }
            return PassageHTMLHighlightRect(rect: rect, slot: slot)
        }
    }

    @discardableResult
    private func advanceHighlightRevision() -> UInt64 {
        activeHighlightRevision &+= 1
        lastAppliedNativeHighlightSequence = 0
        return activeHighlightRevision
    }

    /// WebKit boxes numeric 0 and 1 as NSNumber, which also cast to Swift Bool.
    private static func number(_ value: Any?) -> NSNumber? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        return number
    }

    private static func strictInt(_ value: Any?) -> Int? {
        guard let num = number(value) else { return nil }
        if let exact = value as? Int { return exact }
        let d = num.doubleValue
        guard d.isFinite, d.rounded(.towardZero) == d,
              d >= Double(Int.min), d < Double(Int.max) else {
            return nil
        }
        return num.intValue
    }

    private static func strictUInt64(_ value: Any?) -> UInt64? {
        guard let num = number(value) else { return nil }
        if let exact = value as? UInt64 { return exact }
        if let signed = value as? Int { return signed >= 0 ? UInt64(signed) : nil }
        let d = num.doubleValue
        guard d.isFinite, d >= 0, d.rounded(.towardZero) == d,
              d < Double(UInt64.max) else {
            return nil
        }
        return num.uint64Value
    }

    private static func finiteDouble(_ value: Any?) -> Double? {
        guard let num = number(value) else { return nil }
        let d = num.doubleValue
        return d.isFinite ? d : nil
    }

    private func updateNativeHighlightOverlay(rects: [PassageHTMLHighlightRect], in webView: WKWebView) {
        if rects.isEmpty { highlightOverlay?.clear(); return }
        let overlay = highlightOverlay ?? PassageHTMLHighlightOverlayView(frame: webView.bounds)
        highlightOverlay = overlay
        overlay.attach(above: webView)
        overlay.update(rects: rects, slotStyles: activeHighlightSlotStyles)
    }

    private func removeNativeHighlightOverlay() {
        highlightOverlay?.clear()
        highlightOverlay?.removeFromSuperview()
        highlightOverlay = nil
        activeHighlightSlotStyles = [:]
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
        resetOffsetBaselines()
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
                        "pageScriptsEnabled": self.usesNativeHighlightOverlay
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

    private func resetOffsetBaselines() {
        visibleTextBaseline = nil
        fallbackSnapshotText = nil
        lastSelectionCapture = nil
        appliedHighlightExpectations.removeAll()
    }

    private func expectedRangeContent(
        for range: NSRange,
        highlightID: String? = nil
    ) -> RangeExpectation {
        if let highlightID,
           let existing = appliedHighlightExpectations[highlightID],
           existing.utf16Range == range {
            if highlightID == "draft-original", let sel = lastSelectionCapture,
               sel.utf16Range == range,
               sel.expectedText != existing.expectedText {
                return RangeExpectation(
                    expectedText: sel.expectedText,
                    expectedContext: nil,
                    expectedContextOffset: nil
                )
            }
            return RangeExpectation(
                expectedText: existing.expectedText,
                expectedContext: nil,
                expectedContextOffset: nil
            )
        }

        if let sel = lastSelectionCapture, sel.utf16Range == range {
            return RangeExpectation(
                expectedText: sel.expectedText,
                expectedContext: nil,
                expectedContextOffset: nil
            )
        }

        if let baseline = visibleTextBaseline ?? fallbackSnapshotText,
           range.location != NSNotFound,
           range.location >= 0,
           range.length >= 0,
           NSMaxRange(range) <= baseline.length {
            if range.length > 0 {
                return RangeExpectation(
                    expectedText: baseline.substring(with: range),
                    expectedContext: nil,
                    expectedContextOffset: nil
                )
            }
            let winStart = max(0, range.location - 16)
            let winEnd = min(baseline.length, range.location + 16)
            let ctx = baseline.substring(
                with: NSRange(location: winStart, length: winEnd - winStart)
            )
            return RangeExpectation(
                expectedText: nil,
                expectedContext: ctx,
                expectedContextOffset: range.location - winStart
            )
        }

        return RangeExpectation(
            expectedText: nil,
            expectedContext: nil,
            expectedContextOffset: nil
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
