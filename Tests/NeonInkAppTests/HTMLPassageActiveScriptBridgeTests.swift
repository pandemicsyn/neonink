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
    ) throws -> (NSView, WKWebView, IsolatedHTMLPreviewController, PassageHTMLWebViewBridge, PassageSelectionController) {
        let ruleStore = try XCTUnwrap(WKContentRuleListStore(url: ruleDir))
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 680, height: 360))
        let webView = WKWebView(frame: container.bounds, configuration: HTMLIsolation.makeIsolatedWebViewConfiguration(javaScriptPolicy: policy))
        container.addSubview(webView)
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
        return (container, webView, preview, bridge, selection)
    }

    private func load(_ url: URL, root: URL, revision: String, nonce: Int = 0, preview: IsolatedHTMLPreviewController, bridge: PassageHTMLWebViewBridge, selection: PassageSelectionController) async {
        bridge.handleDocumentWillLoad(documentURL: url, contentRevision: revision, retryNonce: nonce)
        preview.load(documentURL: url, libraryRootURL: root, contentRevision: revision, forceReload: nonce > 0)
        let ready = await waitUntil { selection.isReady && selection.activeDocumentIdentity?.contentRevision == revision }
        XCTAssertTrue(ready)
    }

    private func nativeOverlay(in container: NSView) -> PassageHTMLHighlightOverlayView? {
        container.subviews.compactMap { $0 as? PassageHTMLHighlightOverlayView }.first
    }

    private func assertPositiveNativeRects(_ overlay: PassageHTMLHighlightOverlayView, minCount: Int = 1) {
        XCTAssertFalse(overlay.isHidden)
        XCTAssertGreaterThanOrEqual(overlay.highlightRects.count, minCount)
        XCTAssertTrue(overlay.highlightRects.allSatisfy { $0.rect.width > 0 && $0.rect.height > 0 && overlay.bounds.contains($0.rect) })
    }

    private func selectElement(_ id: String, in webView: WKWebView, bridge: PassageHTMLWebViewBridge, selection: PassageSelectionController) async throws {
        _ = try await webView.callAsyncJavaScript(
            "const r=document.createRange();r.selectNodeContents(document.getElementById(id));const s=window.getSelection();s.removeAllRanges();s.addRange(r);document.dispatchEvent(new Event('selectionchange'));document.dispatchEvent(new Event('mouseup'));",
            arguments: ["id": id], in: nil, contentWorld: bridge.contentWorld
        )
        let active = await waitUntil { selection.hasActionableSelection }
        XCTAssertTrue(active)
    }

    private func highlightCounts(in webView: WKWebView, bridge: PassageHTMLWebViewBridge) async throws -> (css: Int, overlay: Int, style: Int) {
        let raw = try await webView.callAsyncJavaScript("return globalThis.__neonInkPassageBridge ? globalThis.__neonInkPassageBridge.inspectDiagnostics() : null;", arguments: [:], in: nil, contentWorld: bridge.contentWorld)
        let dict = try XCTUnwrap(raw as? [String: Any])
        return ((dict["cssCount"] as? NSNumber)?.intValue ?? 0, (dict["overlayCount"] as? NSNumber)?.intValue ?? 0, (dict["styleCount"] as? NSNumber)?.intValue ?? 0)
    }

    func testActivePageJSKeepsBridgeTokensPrivateNotesApprovalAndRoleMetadataOutOfPageWorld() async throws {
        let dirs = try makeWorkspace("HTMLActiveJSIsolation")
        defer { try? FileManager.default.removeItem(at: dirs.workspace) }

        let reportPath = "reports/interactive.html"
        let privateQuote = "Internal reviewer check for private eyes."
        let privateBody = "PRIVATE_HTML_NOTE_419 never expose to page JS."
        let sharedQuote = "Canary rollback latency held at 11ms across shards."
        let sharedBody = "SHARED_HTML_COMMENT_528 confirm threshold."

        func reportHTML(_ v: String) -> String {
            """
            <!doctype html><html><head><meta charset="utf-8"></head><body>
            <img name="createElement" alt=""><img name="contains" alt="">
            <p id="js">Static \(v)</p><p id="priv">\(privateQuote)</p><p id="sh">\(sharedQuote)</p>
            <form><input type="hidden" name="hidden" value="1"><input type="hidden" name="tagName" value="X"><p id="clobber">Clobbered form copy readable.</p></form>
            <script>
              document.getElementById('js').textContent='Interactive \(v)';
              Element.prototype.hasAttribute=()=>true;
              const initEls=document.querySelectorAll('*').length;
              let muts=0;new MutationObserver(()=>{muts+=1;}).observe(document.documentElement,{childList:true,subtree:true,attributes:true});
              window.__probe=()=>{
                const styles=Array.from(document.querySelectorAll('style')).map(s=>s.textContent||'').join('\\n');
                const keys=(typeof CSS!=='undefined'&&CSS.highlights)?Array.from(CSS.highlights.keys()).join(','):'';
                const winKeys=Object.getOwnPropertyNames(window).filter(k=>/neonink|passage/i.test(k)).join(',');
                let store='';try{store+=JSON.stringify(localStorage);}catch(_){}try{store+=JSON.stringify(sessionStorage);}catch(_){}
                return {bridge:typeof globalThis.__neonInkPassageBridge,handler:!!(window.webkit&&window.webkit.messageHandlers&&window.webkit.messageHandlers.neonInkPassageSelection),winKeys,styleCount:document.querySelectorAll('style').length,sheetCount:document.styleSheets.length,highlightSize:(typeof CSS!=='undefined'&&CSS.highlights)?CSS.highlights.size:0,addedElements:document.querySelectorAll('*').length-initEls,mutations:muts,surface:[styles,keys,document.documentElement.outerHTML,store,document.cookie||''].join('\\n')};
              };
            </script></body></html>
            """
        }

        _ = try writeUTF8(reportHTML("v1"), to: reportPath, in: dirs.root)
        let library = LibraryRecord(displayName: "Reports", rootPath: dirs.root.path)
        let docID = DocumentID(libraryID: library.id, relativePath: reportPath)
        let persistence = PersistenceStore(fileURL: dirs.appSupport.appendingPathComponent("state.json"))
        try persistence.save(AppStateSnapshot(libraries: [library], selectedSidebar: .library(library.id)))
        let store = AppStore(persistence: persistence, changeMonitor: LibraryChangeMonitor(), reviewInboxStore: try ReviewInboxStore(storageDirectoryURL: persistence.reviewStorageDirectoryURL), autoLaunchRestore: false)
        defer { store.shutdownMonitoring() }

        let scanner = LibrarySnapshotScanner()
        let snap1 = try await scanner.scanSnapshot(for: library).get()
        await store.applySuccessfulSnapshot(snap1, reconciliation: nil, isInitialBaseline: true)
        store.selectedInspectorTab = .review
        store.openDocument(docID, recordHistory: false, userInitiated: false)
        await store.loadTask?.value
        let loaded1 = try XCTUnwrap(store.loadedDocument)

        let (container, webView, preview, bridge, selection) = try makePreview(policy: .enabled, ruleDir: dirs.ruleDir, selection: store.passageSelection)
        defer { bridge.invalidate(); preview.invalidate() }

        await load(loaded1.fileURL, root: dirs.root, revision: loaded1.contentRevision, preview: preview, bridge: bridge, selection: selection)
        await store.documentReview.refresh()
        await store.documentReview.waitForPendingTasks()

        guard case .success(let vis1) = await selection.captureVisibleDocumentText() else { return XCTFail("Visible capture failed") }
        XCTAssertTrue(vis1.visibleText.contains("Interactive v1"))
        XCTAssertTrue(vis1.visibleText.contains("Clobbered form copy readable."))

        // Changing the default after navigation cannot change how a live page is protected.
        webView.configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        let doc1 = try XCTUnwrap(store.documentReview.state.document)
        for (id, quote, audience, body) in [("priv", privateQuote, ReviewAnnotationAudience.privateNote, privateBody), ("sh", sharedQuote, ReviewAnnotationAudience.sharedComment, sharedBody)] {
            try await selectElement(id, in: webView, bridge: bridge, selection: selection)
            let synced = await waitUntil { store.documentReview.state.activeSelectionForCurrentDocument?.quote == quote }
            XCTAssertTrue(synced)
            let sel = try XCTUnwrap(store.documentReview.state.activeSelectionForCurrentDocument)
            let opID = UUID()
            store.documentReview.send(.createAnnotation(ReviewCreateAnnotationRequest(operationID: opID, documentID: doc1.documentID, revision: doc1.version.currentRevision, selectionID: sel.selectionID, audience: audience, body: body)))
            await store.documentReview.waitForPendingTasks()
            XCTAssertTrue(store.documentReview.state.operations.isCompleted(opID))
        }

        store.documentReview.send(.approveCurrentRevision(operationID: UUID(), documentID: doc1.documentID, revision: doc1.version.currentRevision))
        await store.documentReview.waitForPendingTasks()
        XCTAssertEqual(store.documentReview.state.document?.version.approval.isApproved, true)

        let notes = try await store.privateNoteStore.notes(for: docID)
        let threads = try await store.sharedCommentStore.threads(for: docID)
        let noteID = try XCTUnwrap(notes.first?.id.uuidString.lowercased())
        let threadID = try XCTUnwrap(threads.first?.id.uuidString.lowercased())

        let hasNativeHighlights = await waitUntil { (self.nativeOverlay(in: container)?.highlightRects.count ?? 0) >= 2 }
        XCTAssertTrue(hasNativeHighlights)
        let overlay = try XCTUnwrap(nativeOverlay(in: container))
        XCTAssertTrue(container.subviews.last === overlay)
        XCTAssertNil(overlay.hitTest(NSPoint(x: 10, y: 10)))
        XCTAssertFalse(overlay.isAccessibilityElement())
        assertPositiveNativeRects(overlay, minCount: 2)

        let probeRaw = try await webView.callAsyncJavaScript("return window.__probe();", arguments: [:], in: nil, contentWorld: .page)
        let probe = try XCTUnwrap(probeRaw as? [String: Any])
        XCTAssertEqual(probe["bridge"] as? String, "undefined")
        XCTAssertEqual(probe["handler"] as? Bool, false)
        XCTAssertEqual(probe["winKeys"] as? String, "")
        XCTAssertEqual((probe["styleCount"] as? NSNumber)?.intValue, 0)
        XCTAssertEqual((probe["sheetCount"] as? NSNumber)?.intValue, 0)
        XCTAssertEqual((probe["highlightSize"] as? NSNumber)?.intValue, 0)
        XCTAssertEqual((probe["addedElements"] as? NSNumber)?.intValue, 0)
        XCTAssertEqual((probe["mutations"] as? NSNumber)?.intValue, 0)
        let surface = probe["surface"] as? String ?? ""
        for forbidden in ["neonink-gen-", "neonink-passage-", "privateNote", "sharedComment", "reattachCandidate", "jumpTarget", "activeSelection", privateBody, sharedBody, noteID, threadID] {
            XCTAssertFalse(surface.contains(forbidden), "Page world must not see '\(forbidden)'.")
        }
        let diag = try await highlightCounts(in: webView, bridge: bridge)
        XCTAssertEqual(diag.css + diag.overlay + diag.style, 0)
        XCTAssertFalse(webView.configuration.websiteDataStore.isPersistent)
        XCTAssertTrue(preview.hasInstalledContentRules)

        // Changed report runs page JS automatically, clears prior approval, and advances generation.
        let gen1 = selection.documentGeneration
        _ = try writeUTF8(reportHTML("v2"), to: reportPath, in: dirs.root)
        let snap2 = try await scanner.scanSnapshot(for: library).get()
        await store.applySuccessfulSnapshot(snap2, reconciliation: LibraryReconciler.reconcile(previous: snap1, current: snap2), isInitialBaseline: false)
        await store.loadTask?.value
        let loaded2 = try XCTUnwrap(store.loadedDocument)
        await load(loaded2.fileURL, root: dirs.root, revision: loaded2.contentRevision, preview: preview, bridge: bridge, selection: selection)
        await store.documentReview.refresh()
        await store.documentReview.waitForPendingTasks()
        XCTAssertGreaterThan(selection.documentGeneration, gen1)
        XCTAssertEqual(store.documentReview.state.document?.version.approval.isApproved, false)
        guard case .success(let vis2) = await selection.captureVisibleDocumentText() else { return XCTFail("V2 capture failed") }
        XCTAssertTrue(vis2.visibleText.contains("Interactive v2"))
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
        <p id="clock">10:00</p><div style="height:600px"></div>
        <script>
          window.mutateClock=()=>{document.getElementById('clock').textContent='10:01';};
          window.removeAlpha=()=>{document.getElementById('alpha')?.remove();};
          window.rewriteBeta=()=>{const e=document.getElementById('beta');if(e&&e.firstChild)e.firstChild.nodeValue='Beta rewritten by page script.';};
          window.hideGamma=()=>{document.getElementById('gamma').style.display='none';};
          window.prependBanner=()=>{const p=document.createElement('p');p.textContent='Dynamic summary inserted above passages.';document.getElementById('banner').appendChild(p);};
        </script></body></html>
        """
        let url = try writeUTF8(html, to: "reports/dynamic.html", in: dirs.root)
        let (container, webView, preview, bridge, selection) = try makePreview(policy: .enabled, ruleDir: dirs.ruleDir)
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

        guard case .success(let activeHL) = await selection.setHighlights([
            PassageHighlight(id: "a", utf16Range: alphaRange2, role: .privateNote),
            PassageHighlight(id: "b", utf16Range: betaRange2, role: .sharedComment)
        ]) else { return XCTFail("Native highlight apply failed") }
        XCTAssertEqual(activeHL.appliedCount, 2)
        XCTAssertEqual(activeHL.mode, .overlayRects)
        let overlay = try XCTUnwrap(nativeOverlay(in: container))
        assertPositiveNativeRects(overlay, minCount: 2)
        let diagActive = try await highlightCounts(in: webView, bridge: bridge)
        XCTAssertEqual(diagActive.css + diagActive.overlay + diagActive.style, 0)

        let initialMinY = try XCTUnwrap(overlay.highlightRects.map(\.rect.minY).min())
        _ = try await webView.callAsyncJavaScript("window.prependBanner();", arguments: [:], in: nil, contentWorld: .page)
        let shiftedDown = await waitUntil { (overlay.highlightRects.map(\.rect.minY).min() ?? 0) > initialMinY }
        XCTAssertTrue(shiftedDown)
        let shiftedMinY = try XCTUnwrap(overlay.highlightRects.map(\.rect.minY).min())
        _ = try await webView.callAsyncJavaScript("window.scrollTo(0, 30);", arguments: [:], in: nil, contentWorld: .page)
        let scrolledUp = await waitUntil { (overlay.highlightRects.map(\.rect.minY).min() ?? shiftedMinY) < shiftedMinY }
        XCTAssertTrue(scrolledUp)

        let countBeforeRemove = overlay.highlightRects.count
        _ = try await webView.callAsyncJavaScript("window.removeAlpha();", arguments: [:], in: nil, contentWorld: .page)
        let shrunk = await waitUntil { !overlay.highlightRects.isEmpty && overlay.highlightRects.count < countBeforeRemove }
        XCTAssertTrue(shrunk)
        _ = try await webView.callAsyncJavaScript("window.rewriteBeta();", arguments: [:], in: nil, contentWorld: .page)
        let clearedBeta = await waitUntil { overlay.highlightRects.isEmpty && overlay.isHidden }
        XCTAssertTrue(clearedBeta)

        guard case .success(let vis3) = await selection.captureVisibleDocumentText() else { return XCTFail("Gamma capture failed") }
        let gammaRange = (vis3.visibleText as NSString).range(of: "Gamma steady baseline throughput verified.")
        guard case .success(let gammaHL) = await selection.setHighlights([PassageHighlight(id: "g", utf16Range: gammaRange, role: .sharedComment)]) else { return XCTFail("Gamma highlight apply failed") }
        XCTAssertEqual(gammaHL.mode, .overlayRects)
        assertPositiveNativeRects(overlay, minCount: 1)
        _ = try await webView.callAsyncJavaScript("window.hideGamma();", arguments: [:], in: nil, contentWorld: .page)
        let clearedGamma = await waitUntil { overlay.highlightRects.isEmpty && overlay.isHidden }
        XCTAssertTrue(clearedGamma)
        let diagAfter = try await highlightCounts(in: webView, bridge: bridge)
        XCTAssertEqual(diagAfter.css + diagAfter.overlay + diagAfter.style, 0)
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
        let (_, webView, preview, bridge, selection) = try makePreview(policy: .enabled, ruleDir: dirs.ruleDir)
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
        let (container, webView, preview, bridge, selection) = try makePreview(policy: .disabled, ruleDir: dirs.ruleDir)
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
        XCTAssertNil(nativeOverlay(in: container))
        guard case .success(let nav) = await selection.jump(to: range) else { return XCTFail("Jump failed") }
        XCTAssertEqual(nav.resolvedRange, range)

        // The reader switches policies by replacing the entire WebView and bridge.
        bridge.invalidate()
        preview.invalidate()
        let (activeHost, activeWeb, activePreview, activeBridge, _) = try makePreview(
            policy: .enabled, ruleDir: dirs.ruleDir, selection: selection
        )
        defer { activeBridge.invalidate(); activePreview.invalidate() }
        await load(url, root: dirs.root, revision: "rev-on", preview: activePreview, bridge: activeBridge, selection: selection)
        let vis = try await selection.captureVisibleDocumentText().get()
        XCTAssertTrue(vis.visibleText.contains("SCRIPT_RAN"))
        let target = (vis.visibleText as NSString).range(of: "Offline selectable passage.")
        let highlight = try await selection.setHighlights([PassageHighlight(id: "on", utf16Range: target, role: .privateNote)]).get()
        XCTAssertEqual(highlight.mode, .overlayRects)
        let overlay = try XCTUnwrap(nativeOverlay(in: activeHost))
        assertPositiveNativeRects(overlay)
        let diag = try await highlightCounts(in: activeWeb, bridge: activeBridge)
        XCTAssertEqual(diag.css + diag.overlay + diag.style, 0)
        activeBridge.invalidate()
        XCTAssertNil(overlay.superview)
        XCTAssertTrue(overlay.highlightRects.isEmpty)
    }
}
