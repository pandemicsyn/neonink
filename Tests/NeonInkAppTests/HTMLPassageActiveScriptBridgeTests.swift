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
        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 680, height: 360), configuration: HTMLIsolation.makeIsolatedWebViewConfiguration(javaScriptPolicy: policy))
        let preview = IsolatedHTMLPreviewController(
            ruleListIdentifier: "neonink-active-bridge-\(UUID().uuidString)",
            ruleCompiler: HTMLIsolation.makeContentRuleCompiler(storeProvider: { ruleStore }),
            javaScriptPolicy: policy
        )
        let colors = AppearancePreferences.default.snapshot(for: .light).colors
        let bridge = PassageHTMLWebViewBridge(themeColors: colors)
        preview.attach(webView: webView)
        bridge.attach(webView: webView, selectionController: selection, themeColors: colors)
        preview.onDocumentNavigationDidFinish = { url, rev in bridge.handleDocumentNavigationDidFinish(documentURL: url, contentRevision: rev) }
        return (webView, preview, bridge, selection)
    }

    private func load(_ url: URL, root: URL, revision: String, nonce: Int = 0, preview: IsolatedHTMLPreviewController, bridge: PassageHTMLWebViewBridge, selection: PassageSelectionController) async {
        bridge.handleDocumentWillLoad(documentURL: url, contentRevision: revision, retryNonce: nonce)
        preview.load(documentURL: url, libraryRootURL: root, contentRevision: revision, forceReload: nonce > 0)
        let ready = await waitUntil { selection.isReady && selection.activeDocumentIdentity?.contentRevision == revision }
        XCTAssertTrue(ready)
    }

    private func selectElement(_ id: String, in webView: WKWebView, bridge: PassageHTMLWebViewBridge, selection: PassageSelectionController) async throws {
        _ = try await webView.callAsyncJavaScript(
            "const r=document.createRange();r.selectNodeContents(document.getElementById(id));const s=window.getSelection();s.removeAllRanges();s.addRange(r);document.dispatchEvent(new Event('selectionchange'));document.dispatchEvent(new Event('mouseup'));",
            arguments: ["id": id], in: nil, contentWorld: bridge.contentWorld
        )
        let active = await waitUntil { selection.hasActionableSelection }
        XCTAssertTrue(active)
    }

    private func highlightCounts(in webView: WKWebView, bridge: PassageHTMLWebViewBridge) async throws -> (css: Int, overlay: Int) {
        let raw = try await webView.callAsyncJavaScript("return globalThis.__neonInkPassageBridge ? globalThis.__neonInkPassageBridge.inspectDiagnostics() : null;", arguments: [:], in: nil, contentWorld: bridge.contentWorld)
        let dict = try XCTUnwrap(raw as? [String: Any])
        return ((dict["cssCount"] as? NSNumber)?.intValue ?? 0, (dict["overlayCount"] as? NSNumber)?.intValue ?? 0)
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
            _ = try await webView.callAsyncJavaScript("window.getSelection().removeAllRanges();document.dispatchEvent(new Event('selectionchange'));document.dispatchEvent(new Event('mouseup'));", arguments: [:], in: nil, contentWorld: bridge.contentWorld)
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
        if case .failure(.staleDocumentGeneration) = await selection.jump(to: betaRange1) {} else { XCTFail("Expected stale jump rejection.") }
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

        _ = try await webView.callAsyncJavaScript("globalThis.__savedHL=globalThis.Highlight;globalThis.Highlight=undefined;", arguments: [:], in: nil, contentWorld: bridge.contentWorld)
        guard case .success(let vis3) = await selection.captureVisibleDocumentText() else { return XCTFail("Overlay capture failed") }
        let gammaRange = (vis3.visibleText as NSString).range(of: "Gamma steady baseline throughput verified.")
        guard case .success(let overlayHL) = await selection.setHighlights([PassageHighlight(id: "g", utf16Range: gammaRange, role: .sharedComment)]) else { return XCTFail("Overlay apply failed") }
        XCTAssertEqual(overlayHL.mode, .overlayRects)
        _ = try await webView.callAsyncJavaScript("window.hideGamma();", arguments: [:], in: nil, contentWorld: .page)
        let afterGamma = try await highlightCounts(in: webView, bridge: bridge)
        XCTAssertEqual(afterGamma.overlay, 0)
        _ = try await webView.callAsyncJavaScript("if('__savedHL' in globalThis){globalThis.Highlight=globalThis.__savedHL;delete globalThis.__savedHL;}", arguments: [:], in: nil, contentWorld: bridge.contentWorld)
    }

    func testChangingAnExistingStyleRuleRejectsOldOffsets() async throws {
        let dirs = try makeWorkspace("HTMLStyleVisibility")
        defer { try? FileManager.default.removeItem(at: dirs.workspace) }
        let url = try writeUTF8(
            """
            <!doctype html><style>#summary { display: block }</style>
            <p id="summary">Summary details</p><p>Review the totals.</p>
            """,
            to: "style.html", in: dirs.root
        )
        let (webView, preview, bridge, selection) = try makePreview(policy: .enabled, ruleDir: dirs.ruleDir)
        defer { bridge.invalidate(); preview.invalidate() }
        await load(url, root: dirs.root, revision: "1", preview: preview, bridge: bridge, selection: selection)
        let initial = try await selection.captureVisibleDocumentText().get()
        let oldRange = (initial.visibleText as NSString).range(of: "Review the totals.")
        XCTAssertTrue(initial.visibleText.contains("Summary details"))
        _ = try await webView.callAsyncJavaScript(
            "document.styleSheets[0].cssRules[0].style.display = 'none';",
            arguments: [:], in: nil, contentWorld: .page
        )
        // Changing the rule in place produces no MutationObserver record or rule-count change.
        guard case .failure(.staleDocumentGeneration) = await selection.jump(to: oldRange) else {
            return XCTFail("A jump should require fresh offsets when an existing CSS rule hides text.")
        }
        let refreshed = try await selection.captureVisibleDocumentText().get()
        XCTAssertFalse(refreshed.visibleText.contains("Summary details"))
        XCTAssertTrue(refreshed.visibleText.contains("Review the totals."))
    }

    func testPageJSDisabledBlocksPageScriptsWhilePrivateBridgeStillWorks() async throws {
        let dirs = try makeWorkspace("HTMLJSOffBridge")
        defer { try? FileManager.default.removeItem(at: dirs.workspace) }
        let url = try writeUTF8("<!doctype html><html><body><p id=\"status\">Script blocked</p><p id=\"target\">Offline selectable passage.</p><script>document.getElementById('status').textContent='SCRIPT_RAN';</script></body></html>", to: "reports/static.html", in: dirs.root)
        let (webView, preview, bridge, selection) = try makePreview(policy: .disabled, ruleDir: dirs.ruleDir)
        defer { bridge.invalidate(); preview.invalidate() }

        await load(url, root: dirs.root, revision: "rev-static", preview: preview, bridge: bridge, selection: selection)
        guard case .success(let visible) = await selection.captureVisibleDocumentText() else { return XCTFail("Capture failed") }
        XCTAssertTrue(visible.visibleText.contains("Script blocked"))
        XCTAssertFalse(visible.visibleText.contains("SCRIPT_RAN"))
        try await selectElement("target", in: webView, bridge: bridge, selection: selection)
        guard case .success(let snap) = await selection.capturePassageSnapshot() else { return XCTFail("Snapshot failed") }
        let range = try XCTUnwrap(snap.selectionRange)
        XCTAssertEqual(snap.selectedText, "Offline selectable passage.")
        guard case .success(let hl) = await selection.setHighlights([PassageHighlight(id: "s", utf16Range: range, role: .privateNote)]) else { return XCTFail("Highlight failed") }
        XCTAssertEqual(hl.appliedCount, 1)
        guard case .success(let nav) = await selection.jump(to: range) else { return XCTFail("Jump failed") }
        XCTAssertEqual(nav.resolvedRange, range)
    }
}
