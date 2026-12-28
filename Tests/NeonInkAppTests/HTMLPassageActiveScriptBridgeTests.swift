import AppKit
import Foundation
@testable import NeonInk
import NeonInkCore
@testable import NeonInkRendering
import WebKit
import XCTest

@MainActor
final class HTMLPassageActiveScriptBridgeTests: XCTestCase, HTMLPassageHarnessSupport, DocumentReviewStoreTestSupport {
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
        // Headless DOM selection has no physical input event. Expose the isolated
        // gesture callback only in this fixture, before the production bootstrap.
        let fixture = PassageHTMLBridgeScripts.bootstrapUserScript.replacingOccurrences(
            of: "function handleTrustedSelectionGesture(event) {",
            with: "globalThis.finishTestGesture = () => handleTrustedSelectionGesture({isTrusted:true}); function handleTrustedSelectionGesture(event) {"
        )
        webView.configuration.userContentController.addUserScript(WKUserScript(
            source: fixture, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: bridge.contentWorld
        ))
        connectHTMLPreview(preview, to: bridge, webView: webView, selection: selection, colors: colors)
        return (container, webView, preview, bridge, selection)
    }

    private func assertPositiveNativeRects(_ overlay: PassageHTMLHighlightOverlayView, minCount: Int = 1) {
        XCTAssertFalse(overlay.isHidden)
        XCTAssertGreaterThanOrEqual(overlay.highlightRects.count, minCount)
        XCTAssertTrue(overlay.highlightRects.allSatisfy { $0.rect.width > 0 && $0.rect.height > 0 && overlay.bounds.contains($0.rect) })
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

    private func highlightCounts(in webView: WKWebView, bridge: PassageHTMLWebViewBridge) async throws -> (css: Int, overlay: Int, style: Int) {
        let dict = try await diagnostics(in: webView, bridge: bridge)
        return try (
            XCTUnwrap(dict["cssCount"] as? NSNumber).intValue,
            XCTUnwrap(dict["overlayCount"] as? NSNumber).intValue,
            XCTUnwrap(dict["styleCount"] as? NSNumber).intValue
        )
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
        let store = try makeStore(appSupportDir: dirs.appSupport, libraries: [library]).store
        defer { store.shutdownMonitoring() }

        let snap1 = try await reconcileLibrary(library, into: store)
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
        let surface = try XCTUnwrap(probe["surface"] as? String)
        XCTAssertTrue(surface.contains("Interactive v1"), "The probe must return the live page it inspected.")
        for forbidden in ["neonink-gen-", "neonink-passage-", "privateNote", "sharedComment", "reattachCandidate", "jumpTarget", "activeSelection", privateBody, sharedBody, noteID, threadID] {
            XCTAssertNil(surface.range(of: forbidden, options: .caseInsensitive), "Page world must not see '\(forbidden)'.")
        }
        let diag = try await highlightCounts(in: webView, bridge: bridge)
        XCTAssertEqual(diag.css + diag.overlay + diag.style, 0)
        XCTAssertFalse(webView.configuration.websiteDataStore.isPersistent)
        XCTAssertTrue(preview.hasInstalledContentRules)

        // Changed report runs page JS automatically, clears prior approval, and advances generation.
        let gen1 = selection.documentGeneration
        _ = try writeUTF8(reportHTML("v2"), to: reportPath, in: dirs.root)
        _ = try await reconcileLibrary(library, into: store, previousSnapshot: snap1)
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
            to: "style.html",
            in: dirs.root
        )
        let (_, webView, preview, bridge, selection) = try makePreview(policy: .enabled, ruleDir: dirs.ruleDir)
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

    func testNewDraftAtSameOffsetsCannotRetargetSavedHighlight() async throws {
        let dirs = try makeWorkspace("HTMLDraftReplacement")
        defer { try? FileManager.default.removeItem(at: dirs.workspace) }
        let url = try writeUTF8("<p id='target'>Alpha</p>", to: "draft.html", in: dirs.root)
        let (host, webView, preview, bridge, selection) = try makePreview(policy: .enabled, ruleDir: dirs.ruleDir)
        defer { bridge.invalidate(); preview.invalidate() }
        await load(url, root: dirs.root, revision: "rev-1", preview: preview, bridge: bridge, selection: selection)
        let text = try await selection.captureVisibleDocumentText().get().visibleText
        let range = (text as NSString).range(of: "Alpha")
        let highlights = [
            PassageHighlight(id: "shared:x", utf16Range: range, role: .sharedComment),
            PassageHighlight(id: "draft-original", utf16Range: range, role: .activeSelection, isEmphasized: true)
        ]
        let original = try await selection.setHighlights(highlights).get()
        XCTAssertEqual(original.appliedCount, 2)
        _ = try await webView.callAsyncJavaScript(
            "document.getElementById('target').textContent='Bravo';", arguments: [:], in: nil, contentWorld: .page
        )
        try await selectElement("target", in: webView, bridge: bridge, selection: selection)
        let snapshot = try await selection.capturePassageSnapshot().get()
        XCTAssertEqual(snapshot.selectedText, "Bravo")
        XCTAssertEqual(snapshot.selectionRange, range)
        let replaced = try await selection.setHighlights(highlights).get()
        XCTAssertEqual(replaced.appliedCount, 1)
        XCTAssertEqual(replaced.skippedOutOfBoundsCount, 1)
        XCTAssertEqual(nativeOverlay(in: host)?.highlightRects.map(\.slot), [1])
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
        let (_, webView, preview, bridge, selection) = try makePreview(policy: .enabled, ruleDir: dirs.ruleDir)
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
        let (_, webView, preview, bridge, selection) = try makePreview(policy: .enabled, ruleDir: dirs.ruleDir)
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
          window.rerenderCard=()=>{const c=document.getElementById('card');c.innerHTML='<p id="alpha" style="margin-top:80px">Alpha steady card text.</p>';};
          window.hideGamma=()=>{document.getElementById('gamma').style.display='none';};
          window.showGamma=()=>{document.getElementById('gamma').style.display='';};
        </script></body></html>
        """
        let url = try writeUTF8(html, to: "reports/restore.html", in: dirs.root)
        let (host, webView, preview, bridge, selection) = try makePreview(policy: .enabled, ruleDir: dirs.ruleDir)
        defer { bridge.invalidate(); preview.invalidate() }

        await load(url, root: dirs.root, revision: "rev-1", preview: preview, bridge: bridge, selection: selection)
        let vis = try await selection.captureVisibleDocumentText().get()
        let alphaRange = (vis.visibleText as NSString).range(of: "Alpha steady card text.")
        let gammaRange = (vis.visibleText as NSString).range(of: "Gamma collapsible section text.")

        let nativeHL = try await selection.setHighlights([
            PassageHighlight(id: "a", utf16Range: alphaRange, role: .privateNote),
            PassageHighlight(id: "g", utf16Range: gammaRange, role: .sharedComment)
        ]).get()
        XCTAssertEqual(nativeHL.appliedCount, 2)
        let overlay = try XCTUnwrap(nativeOverlay(in: host))
        let initialY = overlay.highlightRects.map(\.rect.minY).sorted()
        XCTAssertEqual(initialY.count, 2)

        // The re-render keeps the text but collapses the original Range. The added margin shows
        // that both highlights were measured again rather than left where they were.
        _ = try await webView.callAsyncJavaScript("window.rerenderCard();", arguments: [:], in: nil, contentWorld: .page)
        _ = try await diagnostics(in: webView, bridge: bridge)
        let restored = await waitUntil {
            let current = overlay.highlightRects.map(\.rect.minY).sorted()
            return current.count == 2 && zip(current, initialY).allSatisfy { $0 >= $1 + 40 }
        }
        XCTAssertTrue(restored)

        _ = try await webView.callAsyncJavaScript("window.hideGamma();", arguments: [:], in: nil, contentWorld: .page)
        let hidden = await waitUntil { overlay.highlightRects.count == 1 }
        XCTAssertTrue(hidden)
        _ = try await webView.callAsyncJavaScript("window.showGamma();", arguments: [:], in: nil, contentWorld: .page)
        let shown = await waitUntil { overlay.highlightRects.count == 2 }
        XCTAssertTrue(shown)
        let counts = try await highlightCounts(in: webView, bridge: bridge)
        XCTAssertEqual(counts.css + counts.overlay + counts.style, 0)
    }

    func testInteriorTextReappearsWithoutReapplyingHighlight() async throws {
        let dirs = try makeWorkspace("HTMLInteriorText")
        defer { try? FileManager.default.removeItem(at: dirs.workspace) }
        let html = "<p>A<span id='middle' style='display:inline-block'>B</span>C</p>"
        let url = try writeUTF8(html, to: "inline.html", in: dirs.root)
        let (host, webView, preview, bridge, selection) = try makePreview(policy: .enabled, ruleDir: dirs.ruleDir)
        defer { bridge.invalidate(); preview.invalidate() }
        await load(url, root: dirs.root, revision: "inline", preview: preview, bridge: bridge, selection: selection)
        let text = try await selection.captureVisibleDocumentText().get().visibleText
        XCTAssertEqual(text, "ABC")
        _ = try await selection.setHighlights([
            PassageHighlight(id: "abc", utf16Range: NSRange(location: 0, length: 3), role: .privateNote)
        ]).get()
        let overlay = try XCTUnwrap(nativeOverlay(in: host))
        XCTAssertEqual(overlay.highlightRects.count, 3)
        for (display, count) in [("none", 2), ("inline-block", 3)] {
            _ = try await webView.callAsyncJavaScript(
                "document.getElementById('middle').style.display = display;",
                arguments: ["display": display], in: nil, contentWorld: .page
            )
            let updated = await waitUntil { overlay.highlightRects.count == count }
            XCTAssertTrue(updated, display)
        }
    }

    func testMutationStormAnimationBoundsReconcileAndWalkCounts() async throws {
        let dirs = try makeWorkspace("HTMLMutationStorm")
        defer { try? FileManager.default.removeItem(at: dirs.workspace) }
        let html = """
        <!doctype html><html><head><meta charset="utf-8"></head><body>
        <div id="ticker" data-frame="0" style="opacity: 1;">Chart Frame</div>
        <div style="height:100px;overflow:hidden"><p id="beta">Beta steady highlighted passage unaffected by animation.</p></div>
        </body></html>
        """
        let url = try writeUTF8(html, to: "reports/storm.html", in: dirs.root)
        let (host, webView, preview, bridge, selection) = try makePreview(policy: .enabled, ruleDir: dirs.ruleDir)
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
        // Diagnostics drains pending mutation records and the scheduled reconciliation.
        let after = try await diagnostics(in: webView, bridge: bridge)
        let walksAfter = (after["walkCount"] as? NSNumber)?.intValue ?? 0
        let reconcilesAfter = (after["reconcileCount"] as? NSNumber)?.intValue ?? 0

        XCTAssertEqual(walksAfter - walksBefore, 0, "Unrelated animation mutations must not trigger full DOM walks.")
        XCTAssertGreaterThan(reconcilesAfter, reconcilesBefore)
        XCTAssertLessThanOrEqual(
            reconcilesAfter - reconcilesBefore,
            3,
            "Reconciliation must coalesce rapid animation mutations instead of firing per frame."
        )
        let counts = try await highlightCounts(in: webView, bridge: bridge)
        XCTAssertEqual(counts.css + counts.overlay + counts.style, 0)
        let overlay = try XCTUnwrap(nativeOverlay(in: host))
        assertPositiveNativeRects(overlay)

        // Drive separate observer turns in one task so offscreen timer throttling
        // cannot introduce a quiet period. The first deadline must survive them.
        let keptDeadline = try await webView.callAsyncJavaScript(
            """
            const schedule = window.setTimeout;
            const cancel = window.clearTimeout;
            let deadline, cancelled = false;
            try {
              window.setTimeout = (fn, delay, ...args) => {
                const id = schedule.call(window, fn, delay, ...args);
                if (fn.name === 'reconcileAfterDOMMutation' && deadline === undefined) deadline = id;
                return id;
              };
              window.clearTimeout = id => {
                if (id === deadline) cancelled = true;
                cancel.call(window, id);
              };
              document.getElementById('beta').remove();
              await Promise.resolve();
              const ticker = document.getElementById('ticker');
              for (let i = 0; i < 24; i++) {
                ticker.style.opacity = i % 2 ? '0.9' : '1';
                await Promise.resolve();
              }
              return deadline !== undefined && !cancelled;
            } finally {
              window.setTimeout = schedule;
              window.clearTimeout = cancel;
            }
            """, arguments: [:], in: nil, contentWorld: bridge.contentWorld
        )
        XCTAssertEqual(keptDeadline as? Bool, true)
        // Diagnostics would force pending mutations to reconcile.
        let cleared = await waitUntil { overlay.highlightRects.isEmpty }
        XCTAssertTrue(cleared)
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
        let (_, webView, preview, bridge, selection) = try makePreview(policy: .enabled, ruleDir: dirs.ruleDir)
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
        let (_, webView, preview, bridge, selection) = try makePreview(policy: .enabled, ruleDir: dirs.ruleDir)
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
        let pendingMessage = PassageHTMLWebViewBridge.ScriptMessageEnvelope(
            name: PassageHTMLWebViewBridge.selectionMessageHandlerName,
            body: ["token": bridge.activeBridgeToken, "kind": "selected", "preview": "Pending doc"],
            isMatchingWebView: true,
            isMainFrame: true,
            worldName: PassageHTMLWebViewBridge.contentWorldName
        )
        // Mark the controller ready so only the bridge's own loaded check can reject the message.
        selection.adapterDidBecomeReady(
            bridge,
            generation: selection.documentGeneration,
            identity: PassageDocumentIdentity(surface: .isolatedHTML, documentURL: url, contentRevision: "rev-2", contentToken: "pending")
        )
        XCTAssertTrue(selection.isReady)
        bridge.handleScriptMessageEnvelope(pendingMessage)
        XCTAssertFalse(selection.hasActionableSelection)

        bridge.handleDocumentNavigationDidFinish(documentURL: url, contentRevision: "rev-2")
        bridge.handleScriptMessageEnvelope(pendingMessage)
        XCTAssertEqual(selection.selectionSummary.previewText, "Pending doc")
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
        let (_, webView, preview, bridge, selection) = try makePreview(policy: .enabled, ruleDir: dirs.ruleDir)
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
        let url = try writeUTF8("<!doctype html><html><body><p id=\"status\">Script blocked</p><p id=\"target\">Offline selectable passage.</p><script>document.getElementById('status').textContent='SCRIPT_RAN';</script></body></html>", to: "reports/static.html", in: dirs.root)
        let (container, webView, preview, bridge, selection) = try makePreview(policy: .disabled, ruleDir: dirs.ruleDir)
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
