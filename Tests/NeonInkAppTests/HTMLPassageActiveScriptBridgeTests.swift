import AppKit
import Foundation
@testable import NeonInk
import NeonInkCore
import WebKit
import XCTest

@MainActor
final class HTMLPassageActiveScriptBridgeTests: XCTestCase {
    private func makeWorkspace(_ prefix: String) throws -> (workspace: URL, root: URL, ruleDir: URL, appSupport: URL) {
        let raw = FileManager.default.temporaryDirectory.appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: raw, withIntermediateDirectories: true)
        let workspace = LibraryFileSystem.canonicalDirectoryURL(for: raw)
        let root = workspace.appendingPathComponent("Reports", isDirectory: true)
        let ruleDir = workspace.appendingPathComponent("Rules", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        for dir in [root, ruleDir, appSupport] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return (workspace, root, ruleDir, appSupport)
    }

    @discardableResult
    private func writeUTF8(_ text: String, to relativePath: String, in root: URL) throws -> URL {
        let url = root.appendingPathComponent(relativePath, isDirectory: false)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url, options: .atomic)
        return url
    }

    private func waitUntil(timeout: TimeInterval = 10.0, _ condition: @MainActor () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 25_000_000)
        }
        return condition()
    }

    private func makePreview(
        policy: HTMLPreviewJavaScriptPolicy,
        ruleDir: URL,
        selection: PassageSelectionController = PassageSelectionController()
    ) throws -> (WKWebView, IsolatedHTMLPreviewController, PassageHTMLWebViewBridge, PassageSelectionController) {
        let ruleStore = try XCTUnwrap(WKContentRuleListStore(url: ruleDir))
        let webView = WKWebView(
            frame: NSRect(x: 0, y: 0, width: 680, height: 360),
            configuration: HTMLIsolation.makeIsolatedWebViewConfiguration(javaScriptPolicy: policy)
        )
        let preview = IsolatedHTMLPreviewController(
            ruleListIdentifier: "neonink-active-bridge-\(UUID().uuidString)",
            ruleCompiler: HTMLIsolation.makeContentRuleCompiler(storeProvider: { ruleStore }),
            javaScriptPolicy: policy
        )
        let colors = AppearancePreferences.default.snapshot(for: .light).colors
        let bridge = PassageHTMLWebViewBridge(themeColors: colors)
        // Headless DOM selection has no physical input event. Expose the isolated
        // gesture callback only in this fixture, before the production bootstrap.
        let fixture = PassageHTMLBridgeScripts.bootstrapUserScript.replacingOccurrences(
            of: "function handleTrustedSelectionGesture(event) {",
            with: "globalThis.finishTestGesture = () => handleTrustedSelectionGesture({isTrusted:true}); function handleTrustedSelectionGesture(event) {"
        )
        webView.configuration.userContentController.addUserScript(WKUserScript(
            source: fixture, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: bridge.contentWorld
        ))
        preview.attach(webView: webView)
        bridge.attach(webView: webView, selectionController: selection, themeColors: colors)
        preview.onDocumentNavigationDidFinish = { url, rev in
            bridge.handleDocumentNavigationDidFinish(documentURL: url, contentRevision: rev)
        }
        return (webView, preview, bridge, selection)
    }

    private func load(
        _ url: URL,
        root: URL,
        revision: String,
        nonce: Int = 0,
        preview: IsolatedHTMLPreviewController,
        bridge: PassageHTMLWebViewBridge,
        selection: PassageSelectionController
    ) async {
        bridge.handleDocumentWillLoad(documentURL: url, contentRevision: revision, retryNonce: nonce)
        preview.load(documentURL: url, libraryRootURL: root, contentRevision: revision, forceReload: nonce > 0)
        let ready = await waitUntil { selection.isReady && selection.activeDocumentIdentity?.contentRevision == revision }
        XCTAssertTrue(ready)
    }

    private func finishTestGesture(in webView: WKWebView, bridge: PassageHTMLWebViewBridge) async throws {
        _ = try await webView.callAsyncJavaScript(
            "globalThis.finishTestGesture();", arguments: [:], in: nil, contentWorld: bridge.contentWorld
        )
    }

    private func selectElement(
        _ id: String,
        in webView: WKWebView,
        bridge: PassageHTMLWebViewBridge,
        selection: PassageSelectionController,
        trusted: Bool = true
    ) async throws {
        _ = try await webView.callAsyncJavaScript(
            "const r=document.createRange();r.selectNodeContents(document.getElementById(id));const s=window.getSelection();s.removeAllRanges();s.addRange(r);",
            arguments: ["id": id],
            in: nil,
            contentWorld: bridge.contentWorld
        )
        if trusted {
            try await finishTestGesture(in: webView, bridge: bridge)
        } else {
            _ = try await webView.callAsyncJavaScript(
                "document.dispatchEvent(new Event('selectionchange'));document.dispatchEvent(new Event('mouseup'));",
                arguments: [:],
                in: nil,
                contentWorld: bridge.contentWorld
            )
        }
        let active = await waitUntil { selection.hasActionableSelection }
        XCTAssertTrue(active)
    }

    private func diagnostics(in webView: WKWebView, bridge: PassageHTMLWebViewBridge) async throws -> [String: Any] {
        let raw = try await webView.callAsyncJavaScript(
            "return globalThis.__neonInkPassageBridge ? globalThis.__neonInkPassageBridge.inspectDiagnostics() : null;",
            arguments: [:],
            in: nil,
            contentWorld: bridge.contentWorld
        )
        return try XCTUnwrap(raw as? [String: Any])
    }

    private func highlightCounts(in webView: WKWebView, bridge: PassageHTMLWebViewBridge) async throws -> (css: Int, overlay: Int) {
        let dict = try await diagnostics(in: webView, bridge: bridge)
        return (
            (dict["cssCount"] as? NSNumber)?.intValue ?? 0,
            (dict["overlayCount"] as? NSNumber)?.intValue ?? 0
        )
    }

    func testActivePageDOMMutationsReconcileSelectionHighlightsAndStaleJumps() async throws {
        let dirs = try makeWorkspace("HTMLActiveJSMutations")
        defer { try? FileManager.default.removeItem(at: dirs.workspace) }

        let html = """
        <!doctype html><html><head><meta charset="utf-8"></head><body>
        <div id="banner"></div>
        <p id="alpha">Alpha telemetry latency held at 11ms across shards.</p>
        <p id="beta">Beta rollback trigger threshold confirmed at 25ms.</p>
        <p id="gamma">Gamma steady baseline throughput verified.</p>
        <p id="clock">10:00</p>
        <script>
          window.mutateClock=()=>{document.getElementById('clock').textContent='10:01';};
          window.removeAlpha=()=>{document.getElementById('alpha')?.remove();};
          window.rewriteBeta=()=>{const e=document.getElementById('beta');if(e&&e.firstChild)e.firstChild.nodeValue='Beta rewritten by page script.';};
          window.hideGamma=()=>{document.getElementById('gamma').style.display='none';};
          window.prependBanner=()=>{const p=document.createElement('p');p.textContent='Dynamic summary inserted above passages.';document.getElementById('banner').appendChild(p);};
        </script></body></html>
        """
        let url = try writeUTF8(html, to: "reports/dynamic.html", in: dirs.root)
        let (webView, preview, bridge, selection) = try makePreview(policy: .enabled, ruleDir: dirs.ruleDir)
        defer { bridge.invalidate(); preview.invalidate() }

        func selectAndPreserve(_ id: String) async throws {
            try await selectElement(id, in: webView, bridge: bridge, selection: selection)
            _ = try await webView.callAsyncJavaScript(
                "window.getSelection().removeAllRanges();document.dispatchEvent(new Event('selectionchange'));",
                arguments: [:],
                in: nil,
                contentWorld: bridge.contentWorld
            )
            let preserved = await waitUntil { selection.selectionSummary.source == .preservedAcrossFocusLoss }
            XCTAssertTrue(preserved)
        }

        await load(url, root: dirs.root, revision: "rev-1", nonce: 0, preview: preview, bridge: bridge, selection: selection)
        try await selectAndPreserve("alpha")
        _ = try await webView.callAsyncJavaScript("window.mutateClock();", arguments: [:], in: nil, contentWorld: .page)
        guard case .success(let clockSnap) = await selection.capturePassageSnapshot() else { return XCTFail("Preserved snap failed") }
        XCTAssertEqual(clockSnap.selectedText, "Alpha telemetry latency held at 11ms across shards.")

        for (id, script) in [(nil as String?, "window.removeAlpha();"), ("beta", "window.rewriteBeta();"), ("gamma", "window.hideGamma();")] {
            if let id { try await selectAndPreserve(id) }
            _ = try await webView.callAsyncJavaScript(script, arguments: [:], in: nil, contentWorld: .page)
            let cleared = await waitUntil { !selection.hasActionableSelection }
            XCTAssertTrue(cleared, "Selection must clear after \(script)")
        }

        await load(url, root: dirs.root, revision: "rev-2", nonce: 1, preview: preview, bridge: bridge, selection: selection)
        guard case .success(let vis1) = await selection.captureVisibleDocumentText() else { return XCTFail("Baseline capture failed") }
        let betaQuote = "Beta rollback trigger threshold confirmed at 25ms."
        let betaRange1 = (vis1.visibleText as NSString).range(of: betaQuote)
        _ = try await webView.callAsyncJavaScript("window.mutateClock();", arguments: [:], in: nil, contentWorld: .page)
        if case .failure(let err) = await selection.jump(to: betaRange1) { return XCTFail("Clock mutation broke jump: \(err)") }

        _ = try await webView.callAsyncJavaScript("window.prependBanner();", arguments: [:], in: nil, contentWorld: .page)
        if case .failure(.staleTextOffsets) = await selection.jump(to: betaRange1) {
            if case .some(.staleTextOffsets) = selection.lastFailure {} else {
                XCTFail("Expected controller lastFailure to record .staleTextOffsets")
            }
            XCTAssertFalse(selection.lastFailure?.userFacingMessage.isEmpty ?? true)
        } else {
            XCTFail("Expected staleTextOffsets jump rejection.")
        }
        guard case .success(let staleHL) = await selection.setHighlights([PassageHighlight(id: "s", utf16Range: betaRange1, role: .sharedComment)]) else { return XCTFail("Stale highlight call failed") }
        XCTAssertEqual(staleHL.appliedCount, 0)
        XCTAssertEqual(staleHL.skippedOutOfBoundsCount, 1)

        guard case .success(let vis2) = await selection.captureVisibleDocumentText() else { return XCTFail("Refresh capture failed") }
        let betaRange2 = (vis2.visibleText as NSString).range(of: betaQuote)
        let alphaRange2 = (vis2.visibleText as NSString).range(of: "Alpha telemetry latency held at 11ms across shards.")
        guard case .success(let okJump) = await selection.jump(to: betaRange2) else { return XCTFail("Refreshed jump failed") }
        XCTAssertEqual(okJump.resolvedRange, betaRange2)

        guard case .success(let cssHL) = await selection.setHighlights([
            PassageHighlight(id: "a", utf16Range: alphaRange2, role: .privateNote),
            PassageHighlight(id: "b", utf16Range: betaRange2, role: .sharedComment)
        ]) else { return XCTFail("CSS highlight apply failed") }
        XCTAssertEqual(cssHL.appliedCount, 2)
        _ = try await webView.callAsyncJavaScript("window.removeAlpha();", arguments: [:], in: nil, contentWorld: .page)
        let afterAlpha = try await highlightCounts(in: webView, bridge: bridge)
        XCTAssertEqual(cssHL.mode == .cssCustomHighlight ? afterAlpha.css : (afterAlpha.overlay > 0 ? 1 : 0), 1)
        _ = try await webView.callAsyncJavaScript("window.rewriteBeta();", arguments: [:], in: nil, contentWorld: .page)
        let afterBeta = try await highlightCounts(in: webView, bridge: bridge)
        XCTAssertEqual(afterBeta.css + afterBeta.overlay, 0)

        _ = try await webView.callAsyncJavaScript(
            "globalThis.__savedHL=globalThis.Highlight;globalThis.Highlight=undefined;",
            arguments: [:],
            in: nil,
            contentWorld: bridge.contentWorld
        )
        guard case .success(let vis3) = await selection.captureVisibleDocumentText() else { return XCTFail("Overlay capture failed") }
        let gammaRange = (vis3.visibleText as NSString).range(of: "Gamma steady baseline throughput verified.")
        guard case .success(let overlayHL) = await selection.setHighlights([PassageHighlight(id: "g", utf16Range: gammaRange, role: .sharedComment)]) else { return XCTFail("Overlay apply failed") }
        XCTAssertEqual(overlayHL.mode, .overlayRects)
        _ = try await webView.callAsyncJavaScript("window.hideGamma();", arguments: [:], in: nil, contentWorld: .page)
        let afterGamma = try await highlightCounts(in: webView, bridge: bridge)
        XCTAssertEqual(afterGamma.overlay, 0)
        _ = try await webView.callAsyncJavaScript(
            "if('__savedHL' in globalThis){globalThis.Highlight=globalThis.__savedHL;delete globalThis.__savedHL;}",
            arguments: [:],
            in: nil,
            contentWorld: bridge.contentWorld
        )
    }

    func testChangingAnExistingStyleRuleRejectsOldOffsets() async throws {
        let dirs = try makeWorkspace("HTMLStyleVisibility")
        defer { try? FileManager.default.removeItem(at: dirs.workspace) }
        let url = try writeUTF8(
            """
            <!doctype html><style>#summary { display: block }</style>
            <p id="summary">Summary details</p><p>Review the totals.</p>
            """,
            to: "style.html",
            in: dirs.root
        )
        let (webView, preview, bridge, selection) = try makePreview(policy: .enabled, ruleDir: dirs.ruleDir)
        defer { bridge.invalidate(); preview.invalidate() }
        await load(url, root: dirs.root, revision: "1", preview: preview, bridge: bridge, selection: selection)
        let initial = try await selection.captureVisibleDocumentText().get()
        let oldRange = (initial.visibleText as NSString).range(of: "Review the totals.")
        XCTAssertTrue(initial.visibleText.contains("Summary details"))
        _ = try await webView.callAsyncJavaScript(
            "document.styleSheets[0].cssRules[0].style.display = 'none';",
            arguments: [:],
            in: nil,
            contentWorld: .page
        )
        // Changing the rule in place produces no MutationObserver record or rule-count change.
        guard case .failure(.staleTextOffsets) = await selection.jump(to: oldRange) else {
            return XCTFail("A jump should report staleTextOffsets when an existing CSS rule hides text.")
        }
        let refreshed = try await selection.captureVisibleDocumentText().get()
        XCTAssertFalse(refreshed.visibleText.contains("Summary details"))
        XCTAssertTrue(refreshed.visibleText.contains("Review the totals."))
    }

    func testStaleCaptureBaselineRejectsOlderHighlightsAfterNewerCapture() async throws {
        let dirs = try makeWorkspace("HTMLStaleBaseline")
        defer { try? FileManager.default.removeItem(at: dirs.workspace) }
        let html = """
        <!doctype html><html><head><meta charset="utf-8"></head><body>
        <div id="banner"></div>
        <p id="alpha">Alpha telemetry baseline paragraph.</p>
        <p id="beta">Beta target passage anchored in capture A.</p>
        <script>
          window.prependBanner=()=>{const p=document.createElement('p');p.textContent='Inserted announcement shifting all downstream offsets.';document.getElementById('banner').appendChild(p);};
        </script></body></html>
        """
        let url = try writeUTF8(html, to: "reports/baseline.html", in: dirs.root)
        let (webView, preview, bridge, selection) = try makePreview(policy: .enabled, ruleDir: dirs.ruleDir)
        defer { bridge.invalidate(); preview.invalidate() }

        // Case A: Applied highlight from capture A re-applied after a newer captureVisibleDocumentText.
        await load(url, root: dirs.root, revision: "rev-1", nonce: 0, preview: preview, bridge: bridge, selection: selection)
        let visA = try await selection.captureVisibleDocumentText().get()
        let betaRangeA = (visA.visibleText as NSString).range(of: "Beta target passage anchored in capture A.")
        let hlA = PassageHighlight(id: "shared:beta", utf16Range: betaRangeA, role: .sharedComment)
        let firstApply = try await selection.setHighlights([hlA]).get()
        XCTAssertEqual(firstApply.appliedCount, 1)

        _ = try await webView.callAsyncJavaScript("window.prependBanner();", arguments: [:], in: nil, contentWorld: .page)
        _ = try await selection.captureVisibleDocumentText().get()

        let staleReapply = try await selection.setHighlights([hlA]).get()
        XCTAssertEqual(staleReapply.appliedCount, 0)
        XCTAssertEqual(staleReapply.skippedOutOfBoundsCount, 1)

        // Case B: Unapplied capture-A offsets stay rejected even after an unrelated capturePassageSnapshot.
        await load(url, root: dirs.root, revision: "rev-2", nonce: 1, preview: preview, bridge: bridge, selection: selection)
        let vis2A = try await selection.captureVisibleDocumentText().get()
        let betaRange2A = (vis2A.visibleText as NSString).range(of: "Beta target passage anchored in capture A.")
        _ = try await webView.callAsyncJavaScript("window.prependBanner();", arguments: [:], in: nil, contentWorld: .page)

        try await selectElement("alpha", in: webView, bridge: bridge, selection: selection)
        let snapB = try await selection.capturePassageSnapshot().get()
        let freshAlphaRange = try XCTUnwrap(snapB.selectionRange)
        XCTAssertEqual(snapB.selectedText, "Alpha telemetry baseline paragraph.")

        let staleAfterSnap = try await selection.setHighlights([
            PassageHighlight(id: "shared:old", utf16Range: betaRange2A, role: .sharedComment)
        ]).get()
        XCTAssertEqual(staleAfterSnap.appliedCount, 0)
        XCTAssertEqual(staleAfterSnap.skippedOutOfBoundsCount, 1)

        guard case .failure(.staleTextOffsets) = await selection.jump(to: betaRange2A) else {
            return XCTFail("Expected staleTextOffsets for capture-A range after capturePassageSnapshot.")
        }
        let freshJump = try await selection.jump(to: freshAlphaRange).get()
        XCTAssertEqual(freshJump.resolvedRange, freshAlphaRange)
    }

    func testClockBeforePassageHandlesSameLengthAndLengthChangeOffsets() async throws {
        let dirs = try makeWorkspace("HTMLClockBeforePassage")
        defer { try? FileManager.default.removeItem(at: dirs.workspace) }
        let html = """
        <!doctype html><html><head><meta charset="utf-8"></head><body>
        <p id="clock">10:00</p>
        <p id="beta">Beta rollback trigger threshold confirmed at 25ms.</p>
        <script>
          window.tickSameLen=()=>{document.getElementById('clock').textContent='10:01';};
          window.tickLonger=()=>{document.getElementById('clock').textContent='10:01:59 UTC';};
        </script></body></html>
        """
        let url = try writeUTF8(html, to: "reports/clock.html", in: dirs.root)
        let (webView, preview, bridge, selection) = try makePreview(policy: .enabled, ruleDir: dirs.ruleDir)
        defer { bridge.invalidate(); preview.invalidate() }

        await load(url, root: dirs.root, revision: "rev-1", preview: preview, bridge: bridge, selection: selection)
        let vis1 = try await selection.captureVisibleDocumentText().get()
        let quote = "Beta rollback trigger threshold confirmed at 25ms."
        let range1 = (vis1.visibleText as NSString).range(of: quote)

        // Same-length change directly before the passage must not falsely reject valid offsets.
        _ = try await webView.callAsyncJavaScript("window.tickSameLen();", arguments: [:], in: nil, contentWorld: .page)
        let sameLenJump = try await selection.jump(to: range1).get()
        XCTAssertEqual(sameLenJump.resolvedRange, range1)

        // Length change before the passage shifts offsets and must return actionable .staleTextOffsets.
        _ = try await webView.callAsyncJavaScript("window.tickLonger();", arguments: [:], in: nil, contentWorld: .page)
        guard case .failure(.staleTextOffsets) = await selection.jump(to: range1) else {
            return XCTFail("Expected staleTextOffsets after clock length grew before passage.")
        }
        if case .some(.staleTextOffsets) = selection.lastFailure {} else {
            return XCTFail("Expected controller to surface staleTextOffsets.")
        }

        // Re-capturing and re-anchoring resolves the new offset cleanly.
        let vis2 = try await selection.captureVisibleDocumentText().get()
        let range2 = (vis2.visibleText as NSString).range(of: quote)
        XCTAssertNotEqual(range2, range1)
        let refreshedJump = try await selection.jump(to: range2).get()
        XCTAssertEqual(refreshedJump.resolvedRange, range2)
    }

    func testMutationReconcileRestoresHighlightsOnIdenticalRerenderAndHideShow() async throws {
        let dirs = try makeWorkspace("HTMLHighlightRestore")
        defer { try? FileManager.default.removeItem(at: dirs.workspace) }
        let html = """
        <!doctype html><html><head><meta charset="utf-8"></head><body>
        <div id="card"><p id="alpha">Alpha steady card text.</p></div>
        <p id="gamma">Gamma collapsible section text.</p>
        <script>
          window.rerenderCard=()=>{const c=document.getElementById('card');c.innerHTML='<p id="alpha">Alpha steady card text.</p>';};
          window.hideGamma=()=>{document.getElementById('gamma').style.display='none';};
          window.showGamma=()=>{document.getElementById('gamma').style.display='';};
        </script></body></html>
        """
        let url = try writeUTF8(html, to: "reports/restore.html", in: dirs.root)
        let (webView, preview, bridge, selection) = try makePreview(policy: .enabled, ruleDir: dirs.ruleDir)
        defer { bridge.invalidate(); preview.invalidate() }

        await load(url, root: dirs.root, revision: "rev-1", preview: preview, bridge: bridge, selection: selection)
        let vis = try await selection.captureVisibleDocumentText().get()
        let alphaRange = (vis.visibleText as NSString).range(of: "Alpha steady card text.")
        let gammaRange = (vis.visibleText as NSString).range(of: "Gamma collapsible section text.")

        let cssHL = try await selection.setHighlights([
            PassageHighlight(id: "a", utf16Range: alphaRange, role: .privateNote),
            PassageHighlight(id: "g", utf16Range: gammaRange, role: .sharedComment)
        ]).get()
        XCTAssertEqual(cssHL.appliedCount, 2)

        // Identical-text innerHTML re-render collapses the original Range; highlight must remap.
        _ = try await webView.callAsyncJavaScript("window.rerenderCard();", arguments: [:], in: nil, contentWorld: .page)
        let afterRerender = try await highlightCounts(in: webView, bridge: bridge)
        XCTAssertEqual(cssHL.mode == .cssCustomHighlight ? afterRerender.css : (afterRerender.overlay > 0 ? 2 : 0), 2)

        // Hide then show must drop the highlight while hidden and restore it on show.
        _ = try await webView.callAsyncJavaScript("window.hideGamma();", arguments: [:], in: nil, contentWorld: .page)
        let whileHidden = try await highlightCounts(in: webView, bridge: bridge)
        XCTAssertEqual(cssHL.mode == .cssCustomHighlight ? whileHidden.css : (whileHidden.overlay > 0 ? 1 : 0), 1)

        _ = try await webView.callAsyncJavaScript("window.showGamma();", arguments: [:], in: nil, contentWorld: .page)
        let afterShow = try await highlightCounts(in: webView, bridge: bridge)
        XCTAssertEqual(cssHL.mode == .cssCustomHighlight ? afterShow.css : (afterShow.overlay > 0 ? 2 : 0), 2)

        // Repeat hide -> show and identical re-render in overlay fallback mode.
        _ = try await webView.callAsyncJavaScript(
            "globalThis.__savedHL=globalThis.Highlight;globalThis.Highlight=undefined;",
            arguments: [:],
            in: nil,
            contentWorld: bridge.contentWorld
        )
        let overlayHL = try await selection.setHighlights([
            PassageHighlight(id: "g", utf16Range: gammaRange, role: .sharedComment)
        ]).get()
        XCTAssertEqual(overlayHL.mode, .overlayRects)
        _ = try await webView.callAsyncJavaScript("window.hideGamma();", arguments: [:], in: nil, contentWorld: .page)
        let overlayHidden = try await highlightCounts(in: webView, bridge: bridge)
        XCTAssertEqual(overlayHidden.overlay, 0)
        _ = try await webView.callAsyncJavaScript("window.showGamma();", arguments: [:], in: nil, contentWorld: .page)
        let overlayRestored = try await highlightCounts(in: webView, bridge: bridge)
        XCTAssertGreaterThan(overlayRestored.overlay, 0)
        _ = try await webView.callAsyncJavaScript(
            "if('__savedHL' in globalThis){globalThis.Highlight=globalThis.__savedHL;delete globalThis.__savedHL;}",
            arguments: [:],
            in: nil,
            contentWorld: bridge.contentWorld
        )
    }

    func testMutationStormAnimationBoundsReconcileAndWalkCounts() async throws {
        let dirs = try makeWorkspace("HTMLMutationStorm")
        defer { try? FileManager.default.removeItem(at: dirs.workspace) }
        let html = """
        <!doctype html><html><head><meta charset="utf-8"></head><body>
        <div id="ticker" data-frame="0" style="opacity: 1;">Chart Frame</div>
        <p id="beta">Beta steady highlighted passage unaffected by animation.</p>
        </body></html>
        """
        let url = try writeUTF8(html, to: "reports/storm.html", in: dirs.root)
        let (webView, preview, bridge, selection) = try makePreview(policy: .enabled, ruleDir: dirs.ruleDir)
        defer { bridge.invalidate(); preview.invalidate() }

        await load(url, root: dirs.root, revision: "rev-1", preview: preview, bridge: bridge, selection: selection)
        let vis = try await selection.captureVisibleDocumentText().get()
        let betaRange = (vis.visibleText as NSString).range(of: "Beta steady highlighted passage unaffected by animation.")
        let hl = try await selection.setHighlights([
            PassageHighlight(id: "b", utf16Range: betaRange, role: .sharedComment)
        ]).get()
        XCTAssertEqual(hl.appliedCount, 1)

        let before = try await diagnostics(in: webView, bridge: bridge)
        let walksBefore = (before["walkCount"] as? NSNumber)?.intValue ?? 0
        let reconcilesBefore = (before["reconcileCount"] as? NSNumber)?.intValue ?? 0

        // Offscreen WebKit throttles timers. Separate the writes by microtasks
        // so each reaches MutationObserver within the same burst.
        let lastFrame = try await webView.callAsyncJavaScript(
            """
            const el = document.getElementById('ticker');
            for (let count = 1; count <= 24; count++) {
              el.setAttribute('data-frame', String(count));
              el.style.opacity = String(0.5 + (count % 5) * 0.1);
              await Promise.resolve();
            }
            return el.getAttribute('data-frame');
            """,
            arguments: [:], in: nil, contentWorld: .page
        ) as? String
        XCTAssertEqual(lastFrame, "24")
        // Diagnostics drains pending mutation records and the trailing debounce.
        let after = try await diagnostics(in: webView, bridge: bridge)
        let walksAfter = (after["walkCount"] as? NSNumber)?.intValue ?? 0
        let reconcilesAfter = (after["reconcileCount"] as? NSNumber)?.intValue ?? 0

        XCTAssertEqual(walksAfter - walksBefore, 0, "Unrelated animation mutations must not trigger full DOM walks.")
        XCTAssertGreaterThan(reconcilesAfter, reconcilesBefore)
        XCTAssertLessThanOrEqual(
            reconcilesAfter - reconcilesBefore,
            3,
            "Trailing debounce must coalesce rapid animation mutations instead of firing per frame."
        )
        let counts = try await highlightCounts(in: webView, bridge: bridge)
        XCTAssertGreaterThan(counts.css + counts.overlay, 0)
    }

    func testPageScriptCannotSpoofSelectionWithoutTrustedGesture() async throws {
        let dirs = try makeWorkspace("HTMLSelectionSpoof")
        defer { try? FileManager.default.removeItem(at: dirs.workspace) }
        let html = """
        <!doctype html><html><head><meta charset="utf-8"></head><body>
        <p id="alpha">Alpha passage selected by reviewer.</p>
        <p id="bait">Bait passage chosen by page script.</p>
        <script>
          window.spoofSelection = () => {
            const r = document.createRange();
            r.selectNodeContents(document.getElementById('bait'));
            const s = window.getSelection();
            s.removeAllRanges();
            s.addRange(r);
            document.dispatchEvent(new MouseEvent('mousedown', { bubbles: true }));
            document.dispatchEvent(new MouseEvent('mouseup', { bubbles: true }));
            document.dispatchEvent(new Event('selectionchange'));
          };
          window.hijackOnBlur = () => {
            const r = document.createRange();
            r.selectNodeContents(document.getElementById('bait'));
            const s = window.getSelection();
            s.removeAllRanges();
            s.addRange(r);
            window.dispatchEvent(new Event('blur'));
            document.dispatchEvent(new Event('selectionchange'));
          };
        </script></body></html>
        """
        let url = try writeUTF8(html, to: "reports/spoof.html", in: dirs.root)
        let (webView, preview, bridge, selection) = try makePreview(policy: .enabled, ruleDir: dirs.ruleDir)
        defer { bridge.invalidate(); preview.invalidate() }

        await load(url, root: dirs.root, revision: "rev-1", preview: preview, bridge: bridge, selection: selection)

        // 1. With no prior user selection, a page script cannot inject an actionable selection.
        _ = try await webView.callAsyncJavaScript("window.spoofSelection();", arguments: [:], in: nil, contentWorld: .page)
        try? await Task.sleep(nanoseconds: 120_000_000)
        XCTAssertFalse(selection.hasActionableSelection)
        let spoofSnap = try await selection.capturePassageSnapshot().get()
        XCTAssertEqual(spoofSnap.selectionSource, .none)
        XCTAssertNil(spoofSnap.selectedText)

        // 2. After a trusted user selection, a page script attempting to swap on blur cannot hijack it.
        try await selectElement("alpha", in: webView, bridge: bridge, selection: selection)
        XCTAssertTrue(selection.selectionSummary.previewText.contains("Alpha passage selected by reviewer."))

        _ = try await webView.callAsyncJavaScript("window.hijackOnBlur();", arguments: [:], in: nil, contentWorld: .page)
        try? await Task.sleep(nanoseconds: 120_000_000)

        XCTAssertTrue(selection.hasActionableSelection)
        XCTAssertTrue(selection.selectionSummary.previewText.contains("Alpha passage selected by reviewer."))
        XCTAssertFalse(selection.selectionSummary.previewText.contains("Bait"))

        let protectedSnap = try await selection.capturePassageSnapshot().get()
        XCTAssertEqual(protectedSnap.selectedText, "Alpha passage selected by reviewer.")
    }

    func testScriptMessageGuardsRejectWrongWorldFrameLoadedStateAndToken() async throws {
        let dirs = try makeWorkspace("HTMLMessageGuards")
        defer { try? FileManager.default.removeItem(at: dirs.workspace) }
        let html = """
        <!doctype html><html><head><meta charset="utf-8"></head><body>
        <p id="prose">Main frame passage.</p>
        <iframe id="child" srcdoc="<p>Nested iframe content</p>"></iframe>
        </body></html>
        """
        let url = try writeUTF8(html, to: "reports/guards.html", in: dirs.root)
        let (webView, preview, bridge, selection) = try makePreview(policy: .enabled, ruleDir: dirs.ruleDir)
        defer { bridge.invalidate(); preview.invalidate() }

        await load(url, root: dirs.root, revision: "rev-1", preview: preview, bridge: bridge, selection: selection)

        // Page world cannot see the isolated message handler at all.
        let handlerVisibleInPage = try await webView.callAsyncJavaScript(
            "return !!(window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.neonInkPassageSelection);",
            arguments: [:],
            in: nil,
            contentWorld: .page
        ) as? Bool
        XCTAssertEqual(handlerVisibleInPage, false)

        let validToken = bridge.activeBridgeToken
        XCTAssertFalse(validToken.isEmpty)

        // 1. Wrong world (even with valid token) must be rejected.
        bridge.handleScriptMessageEnvelope(
            PassageHTMLWebViewBridge.ScriptMessageEnvelope(
                name: PassageHTMLWebViewBridge.selectionMessageHandlerName,
                body: ["token": validToken, "kind": "selected", "preview": "Wrong world"],
                isMatchingWebView: true,
                isMainFrame: true,
                worldName: nil
            )
        )
        XCTAssertFalse(selection.hasActionableSelection)

        // 2. Non-main frame / iframe (even with valid token and world) must be rejected.
        bridge.handleScriptMessageEnvelope(
            PassageHTMLWebViewBridge.ScriptMessageEnvelope(
                name: PassageHTMLWebViewBridge.selectionMessageHandlerName,
                body: ["token": validToken, "kind": "selected", "preview": "Iframe injection"],
                isMatchingWebView: true,
                isMainFrame: false,
                worldName: PassageHTMLWebViewBridge.contentWorldName
            )
        )
        XCTAssertFalse(selection.hasActionableSelection)

        // 3. Mismatched WebView must be rejected.
        bridge.handleScriptMessageEnvelope(
            PassageHTMLWebViewBridge.ScriptMessageEnvelope(
                name: PassageHTMLWebViewBridge.selectionMessageHandlerName,
                body: ["token": validToken, "kind": "selected", "preview": "Wrong webview"],
                isMatchingWebView: false,
                isMainFrame: true,
                worldName: PassageHTMLWebViewBridge.contentWorldName
            )
        )
        XCTAssertFalse(selection.hasActionableSelection)

        // 4. Old/mismatched token (both via envelope and via live isolated-world postMessage) must be rejected.
        bridge.handleScriptMessageEnvelope(
            PassageHTMLWebViewBridge.ScriptMessageEnvelope(
                name: PassageHTMLWebViewBridge.selectionMessageHandlerName,
                body: ["token": "neonink-gen-0-old", "kind": "selected", "preview": "Old token"],
                isMatchingWebView: true,
                isMainFrame: true,
                worldName: PassageHTMLWebViewBridge.contentWorldName
            )
        )
        _ = try await webView.callAsyncJavaScript(
            "window.webkit.messageHandlers.neonInkPassageSelection.postMessage({ token: 'neonink-gen-0-old', kind: 'selected', preview: 'Old live token' });",
            arguments: [:],
            in: nil,
            contentWorld: bridge.contentWorld
        )
        try? await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertFalse(selection.hasActionableSelection)

        // 5. Positive control: valid envelope with current token updates selection.
        bridge.handleScriptMessageEnvelope(
            PassageHTMLWebViewBridge.ScriptMessageEnvelope(
                name: PassageHTMLWebViewBridge.selectionMessageHandlerName,
                body: ["token": validToken, "kind": "selected", "preview": "Legit passage"],
                isMatchingWebView: true,
                isMainFrame: true,
                worldName: PassageHTMLWebViewBridge.contentWorldName
            )
        )
        XCTAssertTrue(selection.hasActionableSelection)
        XCTAssertEqual(selection.selectionSummary.previewText, "Legit passage")

        // 6. When isDocumentLoaded == false (during reload), even the active token must be rejected.
        bridge.handleDocumentWillLoad(documentURL: url, contentRevision: "rev-2", retryNonce: 1)
        let pendingToken = bridge.activeBridgeToken
        bridge.handleScriptMessageEnvelope(
            PassageHTMLWebViewBridge.ScriptMessageEnvelope(
                name: PassageHTMLWebViewBridge.selectionMessageHandlerName,
                body: ["token": pendingToken, "kind": "selected", "preview": "Unloaded doc"],
                isMatchingWebView: true,
                isMainFrame: true,
                worldName: PassageHTMLWebViewBridge.contentWorldName
            )
        )
        XCTAssertFalse(selection.hasActionableSelection)
    }

    func testShadowDOMSelectionsFailSafelyWhileLightDOMWorks() async throws {
        let dirs = try makeWorkspace("HTMLShadowDOMSafe")
        defer { try? FileManager.default.removeItem(at: dirs.workspace) }
        let html = """
        <!doctype html><html><head><meta charset="utf-8"></head><body>
        <p id="prose">Normal light DOM passage.</p>
        <div id="host"></div>
        <div id="decl-host"><template shadowrootmode="open"><p id="decl-p">Declarative shadow passage.</p></template></div>
        <script>
          const shadow = document.getElementById('host').attachShadow({ mode: 'open' });
          const p = document.createElement('p');
          p.id = 'shadow-p';
          p.textContent = 'Open shadow DOM passage.';
          shadow.appendChild(p);
        </script></body></html>
        """
        let url = try writeUTF8(html, to: "reports/shadow.html", in: dirs.root)
        let (webView, preview, bridge, selection) = try makePreview(policy: .enabled, ruleDir: dirs.ruleDir)
        defer { bridge.invalidate(); preview.invalidate() }

        await load(url, root: dirs.root, revision: "rev-1", preview: preview, bridge: bridge, selection: selection)
        let vis = try await selection.captureVisibleDocumentText().get()
        XCTAssertTrue(vis.visibleText.contains("Normal light DOM passage."))
        XCTAssertFalse(vis.visibleText.contains("Open shadow DOM passage."))
        let diag = try await diagnostics(in: webView, bridge: bridge)
        XCTAssertEqual(diag["hasShadowDOM"] as? Bool, true)

        // Selecting inside open shadow root must fail safely (no actionable selection, snapshot returns .none).
        _ = try await webView.callAsyncJavaScript(
            """
            const root = document.getElementById('host').shadowRoot;
            const target = root && root.getElementById('shadow-p');
            if (target) {
              const r = document.createRange();
              r.selectNodeContents(target);
              const s = window.getSelection();
              s.removeAllRanges();
              s.addRange(r);
            }
            """,
            arguments: [:],
            in: nil,
            contentWorld: bridge.contentWorld
        )
        try await finishTestGesture(in: webView, bridge: bridge)
        try? await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertFalse(selection.hasActionableSelection)
        let shadowSnap = try await selection.capturePassageSnapshot().get()
        XCTAssertEqual(shadowSnap.selectionSource, .none)
        XCTAssertNil(shadowSnap.selectedText)

        // Light-DOM prose on the same page continues to select, highlight, and jump normally.
        try await selectElement("prose", in: webView, bridge: bridge, selection: selection)
        let proseSnap = try await selection.capturePassageSnapshot().get()
        let proseRange = try XCTUnwrap(proseSnap.selectionRange)
        XCTAssertEqual(proseSnap.selectedText, "Normal light DOM passage.")
        let hl = try await selection.setHighlights([
            PassageHighlight(id: "p", utf16Range: proseRange, role: .privateNote)
        ]).get()
        XCTAssertEqual(hl.appliedCount, 1)
        let nav = try await selection.jump(to: proseRange).get()
        XCTAssertEqual(nav.resolvedRange, proseRange)
    }

    func testPageJSDisabledBlocksPageScriptsWhilePrivateBridgeStillWorks() async throws {
        let dirs = try makeWorkspace("HTMLJSOffBridge")
        defer { try? FileManager.default.removeItem(at: dirs.workspace) }
        let url = try writeUTF8(
            "<!doctype html><html><body><p id=\"status\">Script blocked</p><p id=\"target\">Offline selectable passage.</p><script>document.getElementById('status').textContent='SCRIPT_RAN';</script></body></html>",
            to: "reports/static.html",
            in: dirs.root
        )
        let (webView, preview, bridge, selection) = try makePreview(policy: .disabled, ruleDir: dirs.ruleDir)
        defer { bridge.invalidate(); preview.invalidate() }

        await load(url, root: dirs.root, revision: "rev-static", preview: preview, bridge: bridge, selection: selection)
        guard case .success(let visible) = await selection.captureVisibleDocumentText() else { return XCTFail("Capture failed") }
        XCTAssertTrue(visible.visibleText.contains("Script blocked"))
        XCTAssertFalse(visible.visibleText.contains("SCRIPT_RAN"))
        try await selectElement("target", in: webView, bridge: bridge, selection: selection, trusted: false)
        guard case .success(let snap) = await selection.capturePassageSnapshot() else { return XCTFail("Snapshot failed") }
        let range = try XCTUnwrap(snap.selectionRange)
        XCTAssertEqual(snap.selectedText, "Offline selectable passage.")
        guard case .success(let hl) = await selection.setHighlights([PassageHighlight(id: "s", utf16Range: range, role: .privateNote)]) else { return XCTFail("Highlight failed") }
        XCTAssertEqual(hl.appliedCount, 1)
        guard case .success(let nav) = await selection.jump(to: range) else { return XCTFail("Jump failed") }
        XCTAssertEqual(nav.resolvedRange, range)
    }
}
