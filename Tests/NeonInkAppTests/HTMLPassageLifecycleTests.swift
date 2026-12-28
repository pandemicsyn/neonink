import AppKit
import Foundation
@testable import NeonInk
import NeonInkCore
@testable import NeonInkRendering
import WebKit
import XCTest

@MainActor
final class HTMLPassageLifecycleTests: XCTestCase, HTMLPassageWaitSupport {
    // MARK: - Helpers

    private func makeThemeColors() -> ThemePaletteColors {
        AppearancePreferences.default.snapshot(for: .light).colors
    }

    private func makeIsolatedPreview(
        ruleStoreDir: URL,
        ruleListIdentifier: String,
        height: CGFloat = 320,
        themeColors: ThemePaletteColors? = nil
    ) throws -> (
        webView: WKWebView,
        previewController: IsolatedHTMLPreviewController,
        selectionController: PassageSelectionController,
        htmlBridge: PassageHTMLWebViewBridge
    ) {
        let colors = themeColors ?? makeThemeColors()
        let ruleStore = try XCTUnwrap(WKContentRuleListStore(url: ruleStoreDir))
        let webView = WKWebView(
            frame: NSRect(x: 0, y: 0, width: 640, height: height),
            configuration: HTMLIsolation.makeIsolatedWebViewConfiguration()
        )
        let previewController = IsolatedHTMLPreviewController(
            ruleListIdentifier: ruleListIdentifier,
            ruleCompiler: HTMLIsolation.makeContentRuleCompiler(storeProvider: { ruleStore })
        )
        let selectionController = PassageSelectionController()
        let htmlBridge = PassageHTMLWebViewBridge(themeColors: colors)

        previewController.attach(webView: webView)
        htmlBridge.attach(
            webView: webView,
            selectionController: selectionController,
            themeColors: colors
        )
        previewController.onDocumentNavigationDidFinish = { url, revision in
            htmlBridge.handleDocumentNavigationDidFinish(documentURL: url, contentRevision: revision)
        }
        return (webView, previewController, selectionController, htmlBridge)
    }

    private func loadAndWaitForReady(
        _ documentURL: URL,
        libraryRoot: URL,
        revision: String,
        previewController: IsolatedHTMLPreviewController,
        htmlBridge: PassageHTMLWebViewBridge,
        selectionController: PassageSelectionController,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        htmlBridge.handleDocumentWillLoad(documentURL: documentURL, contentRevision: revision, retryNonce: 0)
        previewController.load(documentURL: documentURL, libraryRootURL: libraryRoot, contentRevision: revision)
        let ready = await waitUntil {
            selectionController.isReady && selectionController.activeDocumentIdentity?.contentRevision == revision
        }
        XCTAssertTrue(ready, file: file, line: line)
    }

    private struct BridgeDiagnostics {
        let cssCount: Int
        let overlayCount: Int
        let styleCount: Int
        let walkCount: Int
        let styleRewriteCount: Int
        let hasWalkCache: Bool
        let listenersAttached: Bool
    }

    private func inspectBridgeDiagnostics(
        in webView: WKWebView,
        contentWorld: WKContentWorld
    ) async throws -> BridgeDiagnostics {
        let raw = try await webView.callAsyncJavaScript(
            """
            if (globalThis.__neonInkPassageBridge && typeof globalThis.__neonInkPassageBridge.inspectDiagnostics === 'function') {
              return globalThis.__neonInkPassageBridge.inspectDiagnostics();
            }
            """,
            arguments: [:],
            in: nil,
            contentWorld: contentWorld
        )
        let dict = try XCTUnwrap(raw as? [String: Any])
        return BridgeDiagnostics(
            cssCount: (dict["cssCount"] as? NSNumber)?.intValue ?? 0,
            overlayCount: (dict["overlayCount"] as? NSNumber)?.intValue ?? 0,
            styleCount: (dict["styleCount"] as? NSNumber)?.intValue ?? 0,
            walkCount: (dict["walkCount"] as? NSNumber)?.intValue ?? 0,
            styleRewriteCount: (dict["styleRewriteCount"] as? NSNumber)?.intValue ?? 0,
            hasWalkCache: (dict["hasWalkCache"] as? Bool) ?? false,
            listenersAttached: (dict["listenersAttached"] as? Bool) ?? false
        )
    }

    // MARK: - 1. Switch A -> B Failure Gating & True Failure Preservation

    func testSwitchingDocumentBeforeFirstFinishesIgnoresCancelledAAndPreservesTrueFailures() async throws {
        let workspace = try makeTempDirectory(prefix: "HTMLSwitchGate")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libraryRoot = workspace.appendingPathComponent("Library", isDirectory: true)
        let ruleStoreDir = workspace.appendingPathComponent("RuleStore", isDirectory: true)
        try FileManager.default.createDirectory(at: ruleStoreDir, withIntermediateDirectories: true)

        let warmupHTML = """
        <!doctype html>
        <html><head><meta charset="utf-8"></head><body><p>Warmup document</p></body></html>
        """
        let docAHTML = """
        <!doctype html>
        <html>
        <head><meta charset="utf-8"></head>
        <body>
          <p id="doc">Document A content</p>
          <script>document.getElementById('doc').textContent = 'SCRIPT_A';</script>
        </body>
        </html>
        """
        let docBHTML = """
        <!doctype html>
        <html>
        <head><meta charset="utf-8"></head>
        <body>
          <p id="status">Script blocked</p>
          <p id="doc">Document B content</p>
          <img src="https://example.invalid/tracker.png" alt="blocked">
          <script>document.getElementById('status').textContent = 'SCRIPT_B';</script>
        </body>
        </html>
        """

        let warmupURL = try writeUTF8(warmupHTML, to: "reports/warmup.html", in: libraryRoot)
        let docAURL = try writeUTF8(docAHTML, to: "reports/a.html", in: libraryRoot)
        let docBURL = try writeUTF8(docBHTML, to: "reports/b.html", in: libraryRoot)
        let missingURL = libraryRoot.appendingPathComponent("reports/missing.html", isDirectory: false)

        let ruleStore = try XCTUnwrap(WKContentRuleListStore(url: ruleStoreDir))
        let webView = WKWebView(
            frame: NSRect(x: 0, y: 0, width: 640, height: 320),
            configuration: HTMLIsolation.makeIsolatedWebViewConfiguration()
        )
        let otherWebView = WKWebView(
            frame: .zero,
            configuration: HTMLIsolation.makeIsolatedWebViewConfiguration()
        )

        var capturedNavigations: [WKNavigation] = []
        let previewController = IsolatedHTMLPreviewController(
            ruleListIdentifier: "neonink-lifecycle-switch-rules",
            ruleCompiler: HTMLIsolation.makeContentRuleCompiler(storeProvider: { ruleStore }),
            navigationLoadHandler: { view, documentURL, rootURL in
                let nav = view.loadFileURL(documentURL, allowingReadAccessTo: rootURL)
                if let nav {
                    capturedNavigations.append(nav)
                }
                return nav
            }
        )
        let selectionController = PassageSelectionController()
        let htmlBridge = PassageHTMLWebViewBridge(themeColors: makeThemeColors())

        var failureReasons: [String] = []
        previewController.attach(webView: webView)
        htmlBridge.attach(
            webView: webView,
            selectionController: selectionController,
            themeColors: makeThemeColors()
        )
        previewController.onDocumentNavigationDidFinish = { url, revision in
            htmlBridge.handleDocumentNavigationDidFinish(documentURL: url, contentRevision: revision)
        }
        previewController.onStateChange = { state in
            if case .failed(let failure) = state {
                htmlBridge.handlePreviewFailure(reason: failure.message)
            }
        }
        previewController.onNavigationDidFail = { error in
            failureReasons.append(error.localizedDescription)
            htmlBridge.handlePreviewFailure(reason: error.localizedDescription)
        }

        // Warm up content rules so A -> B switch happens while rules are already installed and A has an active WKNavigation.
        htmlBridge.handleDocumentWillLoad(documentURL: warmupURL, contentRevision: "rev-warmup", retryNonce: 0)
        previewController.load(documentURL: warmupURL, libraryRootURL: libraryRoot, contentRevision: "rev-warmup")
        let warmupReady = await waitUntil {
            selectionController.isReady && selectionController.activeDocumentIdentity?.contentRevision == "rev-warmup"
        }
        XCTAssertTrue(warmupReady)
        XCTAssertTrue(previewController.hasInstalledContentRules)
        XCTAssertTrue(failureReasons.isEmpty)

        // Start loading A, then immediately switch to B before A finishes.
        htmlBridge.handleDocumentWillLoad(documentURL: docAURL, contentRevision: "rev-a", retryNonce: 0)
        previewController.load(documentURL: docAURL, libraryRootURL: libraryRoot, contentRevision: "rev-a")
        let navA = try XCTUnwrap(capturedNavigations.last)

        htmlBridge.handleDocumentWillLoad(documentURL: docBURL, contentRevision: "rev-b", retryNonce: 0)
        previewController.load(documentURL: docBURL, libraryRootURL: libraryRoot, contentRevision: "rev-b")
        let navB = try XCTUnwrap(capturedNavigations.last)
        XCTAssertTrue(navA !== navB)

        // Even if cancelled A reports both provisional and committed failure while B is pending,
        // and even if an unattached webView reports failure, B must NOT fail.
        let cancelledError = NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled)
        previewController.webView(webView, didFailProvisionalNavigation: navA, withError: cancelledError)
        previewController.webView(webView, didFail: navA, withError: cancelledError)
        previewController.webView(otherWebView, didFailProvisionalNavigation: navB, withError: cancelledError)
        previewController.webView(otherWebView, didFail: navB, withError: cancelledError)

        let docBReady = await waitUntil {
            selectionController.isReady && selectionController.activeDocumentIdentity?.contentRevision == "rev-b"
        }
        XCTAssertTrue(docBReady, "Cancelled A must not fail or block successor document B.")
        XCTAssertTrue(failureReasons.isEmpty, "Cancelled A and foreign webView failures must be ignored.")
        XCTAssertNil(selectionController.lastFailure)

        let visibleBResult = await selectionController.captureVisibleDocumentText()
        guard case .success(let visibleB) = visibleBResult else {
            return XCTFail("Expected Document B visible text, got \(visibleBResult)")
        }
        XCTAssertTrue(visibleB.visibleText.contains("Document B content"))
        XCTAssertFalse(visibleB.visibleText.contains("Document A content"))
        XCTAssertFalse(visibleB.visibleText.contains("SCRIPT_B"))

        // Preserve script and remote-network isolation on B.
        XCTAssertFalse(webView.configuration.defaultWebpagePreferences.allowsContentJavaScript)
        XCTAssertTrue(previewController.hasInstalledContentRules)
        let remoteURL = try XCTUnwrap(URL(string: "https://example.invalid/tracker.png"))
        XCTAssertFalse(HTMLIsolation.isAllowedNavigation(url: remoteURL, documentURL: docBURL, libraryRootURL: libraryRoot))
        let statusText = try await webView.evaluateJavaScript(
            "document.getElementById('status').textContent",
            in: nil,
            contentWorld: .defaultClient
        ) as? String
        XCTAssertEqual(statusText, "Script blocked")

        // Stale failure after B has already finished (no pending navigation) must also be ignored.
        previewController.webView(webView, didFail: navB, withError: cancelledError)
        previewController.webView(webView, didFailProvisionalNavigation: navB, withError: cancelledError)
        XCTAssertTrue(failureReasons.isEmpty)
        XCTAssertTrue(selectionController.isReady)

        // True navigation failure on an active missing file MUST still be delivered.
        htmlBridge.handleDocumentWillLoad(documentURL: missingURL, contentRevision: "rev-missing", retryNonce: 0)
        previewController.load(documentURL: missingURL, libraryRootURL: libraryRoot, contentRevision: "rev-missing")
        let trueFailureDelivered = await waitUntil {
            if case .failed(.surfaceNotReady(.isolatedHTML, _)) = selectionController.status {
                return failureReasons.count == 1
            }
            return false
        }
        XCTAssertTrue(trueFailureDelivered, "True failure for the active navigation must still propagate.")

        htmlBridge.invalidate()
        previewController.invalidate()
    }

    // MARK: - 2. Hidden-Node Selection Boundaries & Named Form Control `hidden`

    func testHiddenNodeSelectionBoundariesAndNamedFormControlHidden() async throws {
        let workspace = try makeTempDirectory(prefix: "HTMLHiddenSelection")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libraryRoot = workspace.appendingPathComponent("Library", isDirectory: true)
        let ruleStoreDir = workspace.appendingPathComponent("RuleStore", isDirectory: true)
        try FileManager.default.createDirectory(at: ruleStoreDir, withIntermediateDirectories: true)

        let html = """
        <!doctype html>
        <html>
        <head><meta charset="utf-8"></head>
        <body>
          <p id="lead-hidden"><span id="hidden-x" style="display:none">X</span>HelloWorld</p>
          <p id="trail-hidden">HelloWorld<span id="hidden-y" style="display:none">Y</span></p>
          <p id="both-hidden"><span id="hidden-a" style="display:none">A</span>MiddleSpan<span id="hidden-b" style="display:none">B</span></p>
          <form id="review-form">
            <input type="hidden" name="hidden" value="token">
            <p id="form-copy">Form control text stays visible.</p>
          </form>
          <div id="attr-hidden" hidden>Truly hidden attribute text</div>
          <script>document.getElementById('form-copy').textContent = 'SCRIPT_EXECUTED';</script>
        </body>
        </html>
        """

        let reportURL = try writeUTF8(html, to: "reports/hidden.html", in: libraryRoot)
        let (webView, previewController, selectionController, htmlBridge) = try makeIsolatedPreview(
            ruleStoreDir: ruleStoreDir,
            ruleListIdentifier: "neonink-lifecycle-hidden-rules",
            height: 360
        )
        await loadAndWaitForReady(
            reportURL,
            libraryRoot: libraryRoot,
            revision: "rev-hidden",
            previewController: previewController,
            htmlBridge: htmlBridge,
            selectionController: selectionController
        )

        // Named form control `hidden` must not hide form text, while real `hidden` attribute and `display:none` stay hidden.
        let visibleResult = await selectionController.captureVisibleDocumentText()
        guard case .success(let visibleSnap) = visibleResult else {
            return XCTFail("Expected visible text capture, got \(visibleResult)")
        }
        XCTAssertTrue(visibleSnap.visibleText.contains("Form control text stays visible."))
        XCTAssertFalse(visibleSnap.visibleText.contains("Truly hidden attribute text"))
        XCTAssertFalse(visibleSnap.visibleText.contains("SCRIPT_EXECUTED"))
        XCTAssertFalse(visibleSnap.visibleText.contains("XHelloWorld"))
        XCTAssertFalse(visibleSnap.visibleText.contains("HelloWorldY"))

        // Leading hidden node: <p><span style="display:none">X</span>HelloWorld</p>, selecting X through Hello must capture ONLY "Hello".
        _ = try await webView.callAsyncJavaScript(
            """
            const hiddenX = document.getElementById('hidden-x').firstChild;
            const visibleText = document.getElementById('lead-hidden').childNodes[1];
            const range = document.createRange();
            range.setStart(hiddenX, 0);
            range.setEnd(visibleText, 5);
            const sel = window.getSelection();
            sel.removeAllRanges();
            sel.addRange(range);
            """,
            arguments: [:],
            in: nil,
            contentWorld: htmlBridge.contentWorld
        )
        let leadResult = await selectionController.capturePassageSnapshot()
        guard case .success(let leadSnap) = leadResult else {
            return XCTFail("Expected leading hidden snapshot, got \(leadResult)")
        }
        XCTAssertEqual(leadSnap.selectedText, "Hello")
        XCTAssertEqual(
            (leadSnap.visibleText as NSString).substring(with: try XCTUnwrap(leadSnap.selectionRange)),
            "Hello"
        )

        // Reverse (trailing hidden node): <p>HelloWorld<span style="display:none">Y</span></p>, selecting World through Y must capture ONLY "World".
        _ = try await webView.callAsyncJavaScript(
            """
            const visibleText = document.getElementById('trail-hidden').childNodes[0];
            const hiddenY = document.getElementById('hidden-y').firstChild;
            const range = document.createRange();
            range.setStart(visibleText, 5);
            range.setEnd(hiddenY, 1);
            const sel = window.getSelection();
            sel.removeAllRanges();
            sel.addRange(range);
            """,
            arguments: [:],
            in: nil,
            contentWorld: htmlBridge.contentWorld
        )
        let trailResult = await selectionController.capturePassageSnapshot()
        guard case .success(let trailSnap) = trailResult else {
            return XCTFail("Expected trailing hidden snapshot, got \(trailResult)")
        }
        XCTAssertEqual(trailSnap.selectedText, "World")
        XCTAssertEqual(
            (trailSnap.visibleText as NSString).substring(with: try XCTUnwrap(trailSnap.selectionRange)),
            "World"
        )

        // Both boundaries inside hidden nodes around MiddleSpan must capture "MiddleSpan".
        _ = try await webView.callAsyncJavaScript(
            """
            const hiddenA = document.getElementById('hidden-a').firstChild;
            const hiddenB = document.getElementById('hidden-b').firstChild;
            const range = document.createRange();
            range.setStart(hiddenA, 0);
            range.setEnd(hiddenB, 1);
            const sel = window.getSelection();
            sel.removeAllRanges();
            sel.addRange(range);
            """,
            arguments: [:],
            in: nil,
            contentWorld: htmlBridge.contentWorld
        )
        let bothResult = await selectionController.capturePassageSnapshot()
        guard case .success(let bothSnap) = bothResult else {
            return XCTFail("Expected both-hidden snapshot, got \(bothResult)")
        }
        XCTAssertEqual(bothSnap.selectedText, "MiddleSpan")

        // Selection inside <form> containing <input name="hidden"> resolves cleanly.
        _ = try await webView.callAsyncJavaScript(
            """
            const formCopy = document.getElementById('form-copy');
            const range = document.createRange();
            range.selectNodeContents(formCopy);
            const sel = window.getSelection();
            sel.removeAllRanges();
            sel.addRange(range);
            """,
            arguments: [:],
            in: nil,
            contentWorld: htmlBridge.contentWorld
        )
        let formResult = await selectionController.capturePassageSnapshot()
        guard case .success(let formSnap) = formResult else {
            return XCTFail("Expected form snapshot, got \(formResult)")
        }
        XCTAssertEqual(formSnap.selectedText, "Form control text stays visible.")

        htmlBridge.invalidate()
        previewController.invalidate()
    }

    // MARK: - 3. Invalidate Clears Highlights Without Affecting Successor Documents

    func testInvalidateClearsIsolatedWorldHighlightsWithoutAffectingSuccessorDocument() async throws {
        let workspace = try makeTempDirectory(prefix: "HTMLInvalidateHighlights")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libraryRoot = workspace.appendingPathComponent("Library", isDirectory: true)
        let ruleStoreDir = workspace.appendingPathComponent("RuleStore", isDirectory: true)
        try FileManager.default.createDirectory(at: ruleStoreDir, withIntermediateDirectories: true)

        let docAHTML = """
        <!doctype html>
        <html>
        <head><meta charset="utf-8"></head>
        <body>
          <p id="status">Script inactive</p>
          <p id="a">Alpha passage for highlight teardown.</p>
          <script>document.getElementById('status').textContent = 'SCRIPT_RAN';</script>
        </body>
        </html>
        """
        let docBHTML = """
        <!doctype html>
        <html>
        <head><meta charset="utf-8"></head>
        <body>
          <p id="status">Script inactive</p>
          <p id="b">Beta successor document highlight target.</p>
          <script>document.getElementById('status').textContent = 'SCRIPT_RAN';</script>
        </body>
        </html>
        """

        let docAURL = try writeUTF8(docAHTML, to: "reports/doc-a.html", in: libraryRoot)
        let docBURL = try writeUTF8(docBHTML, to: "reports/doc-b.html", in: libraryRoot)

        let (webView, previewController, controllerA, bridgeA) = try makeIsolatedPreview(
            ruleStoreDir: ruleStoreDir,
            ruleListIdentifier: "neonink-lifecycle-invalidate-rules"
        )
        await loadAndWaitForReady(
            docAURL,
            libraryRoot: libraryRoot,
            revision: "rev-a",
            previewController: previewController,
            htmlBridge: bridgeA,
            selectionController: controllerA
        )

        let visibleAResult = await controllerA.captureVisibleDocumentText()
        guard case .success(let visibleA) = visibleAResult else {
            return XCTFail("Expected Doc A visible text, got \(visibleAResult)")
        }
        let rangeA = (visibleA.visibleText as NSString).range(of: "Alpha passage")
        XCTAssertNotEqual(rangeA.location, NSNotFound)

        let hlAResult = await controllerA.setHighlights([
            PassageHighlight(id: "hl-a", utf16Range: rangeA, role: .sharedComment, isEmphasized: true)
        ])
        guard case .success(let appliedA) = hlAResult else {
            return XCTFail("Expected Doc A highlight success, got \(hlAResult)")
        }
        XCTAssertEqual(appliedA.appliedCount, 1)

        let beforeInvalidate = try await inspectBridgeDiagnostics(in: webView, contentWorld: bridgeA.contentWorld)
        XCTAssertGreaterThan(beforeInvalidate.cssCount + beforeInvalidate.overlayCount, 0)

        // Calling invalidate() on bridgeA must clear highlights in the isolated world while preserving isolation.
        bridgeA.invalidate()

        let afterInvalidate = try await inspectBridgeDiagnostics(in: webView, contentWorld: bridgeA.contentWorld)
        XCTAssertEqual(afterInvalidate.cssCount, 0, "invalidate() must clear CSS.highlights entries owned by the bridge.")
        XCTAssertEqual(afterInvalidate.overlayCount, 0, "invalidate() must remove overlay highlight containers.")
        XCTAssertEqual(afterInvalidate.styleCount, 0, "invalidate() must remove injected bridge style element.")

        // Verify page world remains isolated and script-free.
        let pageBridgeType = try await webView.evaluateJavaScript(
            "typeof globalThis.__neonInkPassageBridge",
            in: nil,
            contentWorld: .defaultClient
        ) as? String
        let statusA = try await webView.evaluateJavaScript(
            "document.getElementById('status').textContent",
            in: nil,
            contentWorld: .defaultClient
        ) as? String
        XCTAssertEqual(pageBridgeType, "undefined")
        XCTAssertEqual(statusA, "Script inactive")
        XCTAssertFalse(webView.configuration.defaultWebpagePreferences.allowsContentJavaScript)
        XCTAssertTrue(previewController.hasInstalledContentRules)

        let controllerB = PassageSelectionController()
        let bridgeB = PassageHTMLWebViewBridge(themeColors: makeThemeColors())
        bridgeB.attach(
            webView: webView,
            selectionController: controllerB,
            themeColors: makeThemeColors()
        )
        previewController.onDocumentNavigationDidFinish = { url, revision in
            bridgeB.handleDocumentNavigationDidFinish(documentURL: url, contentRevision: revision)
        }

        bridgeB.handleDocumentWillLoad(documentURL: docBURL, contentRevision: "rev-b", retryNonce: 0)
        previewController.load(documentURL: docBURL, libraryRootURL: libraryRoot, contentRevision: "rev-b")
        let readyB = await waitUntil {
            controllerB.isReady && controllerB.activeDocumentIdentity?.contentRevision == "rev-b"
        }
        XCTAssertTrue(readyB)

        let visibleBResult = await controllerB.captureVisibleDocumentText()
        guard case .success(let visibleB) = visibleBResult else {
            return XCTFail("Expected Doc B visible text, got \(visibleBResult)")
        }
        let rangeB = (visibleB.visibleText as NSString).range(of: "Beta successor")
        XCTAssertNotEqual(rangeB.location, NSNotFound)

        let hlBResult = await controllerB.setHighlights([
            PassageHighlight(id: "hl-b", utf16Range: rangeB, role: .privateNote, isEmphasized: false)
        ])
        guard case .success(let appliedB) = hlBResult else {
            return XCTFail("Expected Doc B highlight success, got \(hlBResult)")
        }
        XCTAssertEqual(appliedB.appliedCount, 1)

        // Immediately invalidate bridgeB and switch to Doc A with bridgeC (no await between invalidate and successor load).
        bridgeB.invalidate()

        let controllerC = PassageSelectionController()
        let bridgeC = PassageHTMLWebViewBridge(themeColors: makeThemeColors())
        bridgeC.attach(
            webView: webView,
            selectionController: controllerC,
            themeColors: makeThemeColors()
        )
        previewController.onDocumentNavigationDidFinish = { url, revision in
            bridgeC.handleDocumentNavigationDidFinish(documentURL: url, contentRevision: revision)
        }

        bridgeC.handleDocumentWillLoad(documentURL: docAURL, contentRevision: "rev-c", retryNonce: 1)
        previewController.load(documentURL: docAURL, libraryRootURL: libraryRoot, contentRevision: "rev-c")
        let readyC = await waitUntil {
            controllerC.isReady && controllerC.activeDocumentIdentity?.contentRevision == "rev-c"
        }
        XCTAssertTrue(readyC)

        let hlCResult = await controllerC.setHighlights([
            PassageHighlight(id: "hl-c", utf16Range: rangeA, role: .sharedComment, isEmphasized: false)
        ])
        guard case .success(let appliedC) = hlCResult else {
            return XCTFail("Expected Doc C highlight success, got \(hlCResult)")
        }
        XCTAssertEqual(appliedC.appliedCount, 1)

        let beforeStaleInvalidate = try await inspectBridgeDiagnostics(in: webView, contentWorld: bridgeC.contentWorld)
        XCTAssertGreaterThan(beforeStaleInvalidate.cssCount + beforeStaleInvalidate.overlayCount, 0)

        // A delayed/late invalidate from a predecessor bridge carrying an old token must be ignored on the successor.
        let staleResponse = try await webView.callAsyncJavaScript(
            PassageHTMLBridgeScripts.invalidateBridgeScript,
            arguments: ["tokens": ["neonink-gen-1-stale-predecessor-token"]],
            in: nil,
            contentWorld: bridgeC.contentWorld
        ) as? [String: Any]
        XCTAssertEqual(staleResponse?["stale"] as? Bool, true)

        let afterStaleInvalidate = try await inspectBridgeDiagnostics(in: webView, contentWorld: bridgeC.contentWorld)
        XCTAssertEqual(afterStaleInvalidate.cssCount, beforeStaleInvalidate.cssCount)
        XCTAssertEqual(afterStaleInvalidate.overlayCount, beforeStaleInvalidate.overlayCount)
        XCTAssertEqual(afterStaleInvalidate.styleCount, beforeStaleInvalidate.styleCount)

        // Script & network isolation remain intact on successor document.
        let statusC = try await webView.evaluateJavaScript(
            "document.getElementById('status').textContent",
            in: nil,
            contentWorld: .defaultClient
        ) as? String
        XCTAssertEqual(statusC, "Script inactive")
        XCTAssertFalse(webView.configuration.defaultWebpagePreferences.allowsContentJavaScript)
        XCTAssertTrue(previewController.hasInstalledContentRules)

        bridgeC.invalidate()
        previewController.invalidate()
    }

    // MARK: - 4. Integrated Isolated HTML Selection -> Review -> Live MCP -> Regenerated Anchor

    func testIntegratedIsolatedHTMLSelectionSharedReviewMCPAndRegeneratedAnchor() async throws {
        let rawWorkspace = try makeTempDirectory(prefix: "HTMLIntegratedReviewMCP")
        defer { try? FileManager.default.removeItem(at: rawWorkspace) }
        let workspace = LibraryFileSystem.canonicalDirectoryURL(for: rawWorkspace)
        let libraryRoot = workspace.appendingPathComponent("Reports", isDirectory: true)
        let appSupportDir = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        let ruleStoreDir = workspace.appendingPathComponent("RuleStore", isDirectory: true)
        for dir in [libraryRoot, appSupportDir, ruleStoreDir] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        let reportPath = "reports/benchmark.html"
        let sharedQuote = "Canary rollback latency held at 11ms across every shard."
        let sharedBody = "Confirm rollback trigger threshold before sign-off."
        let privateQuote = "Internal sanity check for reviewer eyes only." + String(repeating: "abcdefghij", count: 21)
        let privateBody = "PRIVATE_HTML_NOTE_901 Never expose over MCP."

        func makeReportHTML(insertedBanner: String? = nil) -> String {
            let banner = insertedBanner.map { "<section><h2>Summary</h2><p>\($0)</p></section>" } ?? ""
            return """
            <!doctype html><html><head><meta charset="utf-8"><title>Benchmark Report</title></head><body>
            <h1>Rollout Benchmark</h1>\(banner)
            <p id="js-status">Script blocked</p>
            <p id="shared-target">\(sharedQuote)</p>
            <p id="private-target">\(privateQuote)</p>
            <script>document.getElementById('js-status').textContent = 'SCRIPT_EXECUTED';</script>
            </body></html>
            """
        }

        _ = try writeUTF8(makeReportHTML(), to: reportPath, in: libraryRoot)

        let library = LibraryRecord(displayName: "Reports", rootPath: libraryRoot.path)
        let docID = DocumentID(libraryID: library.id, relativePath: reportPath)
        let persistence = PersistenceStore(fileURL: appSupportDir.appendingPathComponent("state.json"))
        try persistence.save(AppStateSnapshot(libraries: [library], selectedSidebar: .library(library.id)))
        let reviewStore = try ReviewInboxStore(storageDirectoryURL: persistence.reviewStorageDirectoryURL)
        let store = AppStore(persistence: persistence, changeMonitor: LibraryChangeMonitor(), reviewInboxStore: reviewStore, autoLaunchRestore: false)
        defer { store.shutdownMonitoring() }
        XCTAssertTrue(store.setMCPAccessLevel(.readWrite, for: library.id))

        let scanner = LibrarySnapshotScanner()
        let snapshotV1 = try await scanner.scanSnapshot(for: library).get()
        await store.applySuccessfulSnapshot(snapshotV1, reconciliation: nil, isInitialBaseline: true)

        store.selectedInspectorTab = .review
        store.openDocument(docID, recordHistory: false, userInitiated: false)
        await store.loadTask?.value
        let loadedV1 = try XCTUnwrap(store.loadedDocument)
        XCTAssertEqual(loadedV1.format, .html)

        let ruleStore = try XCTUnwrap(WKContentRuleListStore(url: ruleStoreDir))
        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 640, height: 360), configuration: HTMLIsolation.makeIsolatedWebViewConfiguration())
        let previewController = IsolatedHTMLPreviewController(
            ruleListIdentifier: "neonink-integrated-review-rules",
            ruleCompiler: HTMLIsolation.makeContentRuleCompiler(storeProvider: { ruleStore })
        )
        let htmlBridge = PassageHTMLWebViewBridge(themeColors: makeThemeColors())
        defer {
            htmlBridge.invalidate()
            previewController.invalidate()
        }

        previewController.attach(webView: webView)
        htmlBridge.attach(webView: webView, selectionController: store.passageSelection, themeColors: makeThemeColors())
        previewController.onDocumentNavigationDidFinish = { url, rev in htmlBridge.handleDocumentNavigationDidFinish(documentURL: url, contentRevision: rev) }
        previewController.onStateChange = { if case .failed(let failure) = $0 { htmlBridge.handlePreviewFailure(reason: failure.message) } }
        previewController.onNavigationDidFail = { htmlBridge.handlePreviewFailure(reason: $0.localizedDescription) }

        func loadIsolatedHTML(_ loaded: LoadedDocument) async {
            htmlBridge.handleDocumentWillLoad(documentURL: loaded.fileURL, contentRevision: loaded.contentRevision, retryNonce: 0)
            previewController.load(documentURL: loaded.fileURL, libraryRootURL: libraryRoot, contentRevision: loaded.contentRevision)
            let ready = await waitUntil {
                store.passageSelection.isReady && store.passageSelection.activeDocumentIdentity?.contentRevision == loaded.contentRevision
            }
            XCTAssertTrue(ready)
            await store.documentReview.refresh()
            await store.documentReview.waitForPendingTasks()
        }

        func assertPageJSDisabled() async throws {
            XCTAssertFalse(webView.configuration.defaultWebpagePreferences.allowsContentJavaScript)
            XCTAssertTrue(previewController.hasInstalledContentRules)
            let status = try await webView.evaluateJavaScript("document.getElementById('js-status').textContent", in: nil, contentWorld: .defaultClient) as? String
            XCTAssertEqual(status, "Script blocked")
        }

        func selectAndAnnotate(_ elementID: String, quote: String, audience: ReviewAnnotationAudience, body: String, in doc: ReviewDocumentContext) async throws {
            _ = try await webView.callAsyncJavaScript(
                """
                const range = document.createRange();
                range.selectNodeContents(document.getElementById(elementID));
                const sel = window.getSelection();
                sel.removeAllRanges();
                sel.addRange(range);
                document.dispatchEvent(new Event('selectionchange'));
                document.dispatchEvent(new Event('mouseup'));
                """,
                arguments: ["elementID": elementID],
                in: nil,
                contentWorld: htmlBridge.contentWorld
            )
            let synced = await waitUntil { store.documentReview.state.activeSelectionForCurrentDocument?.quote == quote }
            XCTAssertTrue(synced)
            let selection = try XCTUnwrap(store.documentReview.state.activeSelectionForCurrentDocument)
            let opID = UUID()
            store.documentReview.send(.createAnnotation(ReviewCreateAnnotationRequest(
                operationID: opID, documentID: doc.documentID, revision: doc.version.currentRevision,
                selectionID: selection.selectionID, audience: audience, body: body
            )))
            await store.documentReview.waitForPendingTasks()
            XCTAssertTrue(store.documentReview.state.operations.isCompleted(opID))
        }

        await loadIsolatedHTML(loadedV1)
        let docV1 = try XCTUnwrap(store.documentReview.state.document)
        XCTAssertEqual(docV1.availability, .available)
        // Extend beyond the bounded preview. The composer must require an explicit recapture.
        func selectPrivatePrefix(_ length: Int) async throws {
            _ = try await webView.callAsyncJavaScript(
                """
                const node = document.getElementById("private-target").firstChild;
                window.getSelection().setBaseAndExtent(node, 0, node, length);
                document.dispatchEvent(new Event('selectionchange'));
                """,
                arguments: ["length": length], in: nil, contentWorld: htmlBridge.contentWorld
            )
        }
        let review = store.documentReview
        try await selectPrivatePrefix(privateQuote.count - 1)
        let synced = await waitUntil { review.state.activeSelectionForCurrentDocument != nil }
        XCTAssertTrue(synced)
        let first = try XCTUnwrap(review.state.activeSelectionForCurrentDocument)
        var drafts = ReviewInspectorDraftStore()
        drafts.openComposer(for: docV1.documentID, selection: first)
        let initialAnchor = await review.draftAnchor(for: first)
        drafts.rememberAnchor(try XCTUnwrap(initialAnchor), for: first)
        drafts.updateComposerBody(privateBody, for: docV1.documentID)
        XCTAssertTrue(drafts.canSubmitComposer(state: review.state))
        // Hold selectionchange delivery to exercise capture before the debounced
        // summary advances, without depending on WebKit timer scheduling.
        _ = try await webView.callAsyncJavaScript(
            """
            globalThis.holdSelection = event => event.stopImmediatePropagation();
            window.addEventListener('selectionchange', globalThis.holdSelection, true);
            """, arguments: [:], in: nil, contentWorld: htmlBridge.contentWorld
        )
        try await selectPrivatePrefix(privateQuote.count)
        let premature = await review.draftAnchor(for: first)
        XCTAssertNil(premature)
        XCTAssertEqual(review.state.activeSelectionForCurrentDocument?.selectionID, first.selectionID)
        _ = try await webView.callAsyncJavaScript(
            """
            window.removeEventListener('selectionchange', globalThis.holdSelection, true);
            delete globalThis.holdSelection;
            document.dispatchEvent(new Event('selectionchange'));
            """, arguments: [:], in: nil, contentWorld: htmlBridge.contentWorld
        )
        let extended = await waitUntil {
            guard let current = review.state.activeSelectionForCurrentDocument else { return false }
            return current.quote == first.quote && current.selectionID != first.selectionID
        }
        XCTAssertTrue(extended)
        XCTAssertFalse(drafts.canSubmitComposer(state: review.state))
        drafts.useCurrentSelection(state: review.state)
        let current = try XCTUnwrap(review.state.activeSelectionForCurrentDocument)
        let finalAnchor = await review.draftAnchor(for: current)
        drafts.rememberAnchor(try XCTUnwrap(finalAnchor), for: current)
        review.send(try XCTUnwrap(drafts.prepareCreateAnnotationAction(state: review.state)))
        await review.waitForPendingTasks()
        try await selectAndAnnotate("shared-target", quote: sharedQuote, audience: .sharedComment, body: sharedBody, in: docV1)

        let privateNotes = try await store.privateNoteStore.notes(for: docID)
        let privateNote = try XCTUnwrap(privateNotes.first)
        XCTAssertEqual(privateNote.anchor.quote, privateQuote)
        XCTAssertEqual(privateNote.body, privateBody)
        let sharedThreads = try await store.sharedCommentStore.threads(for: docID)
        let createdThread = try XCTUnwrap(sharedThreads.first)
        XCTAssertEqual(sharedThreads.count, 1)
        XCTAssertEqual(createdThread.anchor.surface, .htmlVisibleText)

        let comments = try await store.makeMCPToolHandler().getComments(
            MCPGetCommentsRequest(libraryID: library.id, path: reportPath)
        )
        XCTAssertEqual(comments.format, .html)
        XCTAssertEqual(comments.revision, loadedV1.contentRevision)
        XCTAssertEqual(comments.totalCount, 1)
        let wireThread = try XCTUnwrap(comments.threads.first)
        XCTAssertEqual(wireThread.threadID, createdThread.id)
        XCTAssertEqual(wireThread.anchor.quote, sharedQuote)
        XCTAssertEqual(wireThread.anchor.anchoredRevision, loadedV1.contentRevision)
        XCTAssertEqual(wireThread.messages.map(\.author), [.human])
        XCTAssertEqual(wireThread.messages.map(\.body), [sharedBody])

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let wireJSON = String(decoding: try encoder.encode(comments), as: UTF8.self)
        for forbidden in [privateBody, privateQuote, privateNote.id.uuidString.lowercased(), "SCRIPT_EXECUTED"] {
            XCTAssertFalse(wireJSON.contains(forbidden))
        }
        try await assertPageJSDisabled()

        // Regenerate HTML with text inserted above and verify the same anchor resolves at shifted UTF-16 offsets.
        let insertedText = "Inserted executive banner above original findings to shift visible UTF-16 offsets."
        _ = try writeUTF8(makeReportHTML(insertedBanner: insertedText), to: reportPath, in: libraryRoot)
        let snapshotV2 = try await scanner.scanSnapshot(for: library).get()
        let reconciliationV2 = LibraryReconciler.reconcile(previous: snapshotV1, current: snapshotV2)
        await store.applySuccessfulSnapshot(snapshotV2, reconciliation: reconciliationV2, isInitialBaseline: false)
        await store.loadTask?.value
        let loadedV2 = try XCTUnwrap(store.loadedDocument)
        XCTAssertNotEqual(loadedV2.contentRevision, loadedV1.contentRevision)
        await loadIsolatedHTML(loadedV2)

        let docV2 = try XCTUnwrap(store.documentReview.state.document)
        XCTAssertEqual(docV2.needsReattachmentCount, 0)
        let threadItemV2 = docV2.items.compactMap { item -> ReviewSharedThreadItem? in
            if case .sharedThread(let thread) = item, thread.id == createdThread.id { return thread }
            return nil
        }.first
        XCTAssertEqual(threadItemV2?.anchorStatus.needsReattachment, false)
        XCTAssertEqual(threadItemV2?.canNavigate, true)

        guard case .success(let visibleV2) = await store.passageSelection.captureVisibleDocumentText(),
              case .attached(let rangeV2) = createdThread.anchor.resolve(in: visibleV2.visibleText, revision: loadedV2.contentRevision) else {
            return XCTFail("Expected shared anchor to remain attached on regenerated HTML.")
        }
        XCTAssertTrue(visibleV2.visibleText.contains(insertedText))
        XCTAssertGreaterThan(rangeV2.location, createdThread.anchor.utf16Range.location)
        XCTAssertEqual((visibleV2.visibleText as NSString).substring(with: rangeV2), sharedQuote)
        XCTAssertTrue(
            store.passageSelection.persistentHighlights.contains { $0.role == .sharedComment && $0.utf16Range == rangeV2 }
        )
        let artifactsV2 = try await inspectBridgeDiagnostics(in: webView, contentWorld: htmlBridge.contentWorld)
        XCTAssertGreaterThan(artifactsV2.cssCount + artifactsV2.overlayCount, 0)
        try await assertPageJSDisabled()
    }

    // MARK: - 5. Element Boundary Selection Spacing Invariant ([39])

    func testElementBoundarySelectionPreservesInlineSpaceAndMatchesVisibleDocumentText() async throws {
        let workspace = try makeTempDirectory(prefix: "HTMLElementBoundarySpace")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libraryRoot = workspace.appendingPathComponent("Library", isDirectory: true)
        let ruleStoreDir = workspace.appendingPathComponent("RuleStore", isDirectory: true)
        try FileManager.default.createDirectory(at: ruleStoreDir, withIntermediateDirectories: true)

        let html = """
        <!doctype html>
        <html>
        <head><meta charset="utf-8"></head>
        <body>
          <p id="inline-space">foo <b>bar</b> baz</p>
          <p id="nested-space"><span id="lead-span">alpha </span><em>beta</em></p>
          <p id="empty-mid">one <span></span><strong>two</strong></p>
          <script>document.getElementById('inline-space').textContent = 'SCRIPT_RAN';</script>
        </body>
        </html>
        """

        let reportURL = try writeUTF8(html, to: "reports/spacing.html", in: libraryRoot)
        let (webView, previewController, selectionController, htmlBridge) = try makeIsolatedPreview(
            ruleStoreDir: ruleStoreDir,
            ruleListIdentifier: "neonink-lifecycle-spacing-rules"
        )
        defer {
            htmlBridge.invalidate()
            previewController.invalidate()
        }
        await loadAndWaitForReady(
            reportURL,
            libraryRoot: libraryRoot,
            revision: "rev-space",
            previewController: previewController,
            htmlBridge: htmlBridge,
            selectionController: selectionController
        )

        guard case .success(let baselineVisible) = await selectionController.captureVisibleDocumentText() else {
            return XCTFail("Expected baseline visible document text capture.")
        }
        XCTAssertEqual(baselineVisible.visibleText, "foo bar baz\nalpha beta\none two")

        // Case A: endOffset === k on element boundary between "foo " and <b>bar</b>.
        _ = try await webView.callAsyncJavaScript(
            """
            const p = document.getElementById('inline-space');
            const range = document.createRange();
            range.setStart(p, 0);
            range.setEnd(p, 1);
            const sel = window.getSelection();
            sel.removeAllRanges();
            sel.addRange(range);
            """,
            arguments: [:],
            in: nil,
            contentWorld: htmlBridge.contentWorld
        )
        guard case .success(let snapA) = await selectionController.capturePassageSnapshot() else {
            return XCTFail("Expected snapshot A success.")
        }
        XCTAssertEqual(snapA.visibleText, baselineVisible.visibleText)
        XCTAssertEqual(snapA.selectedText, "foo")
        let rangeA = try XCTUnwrap(snapA.selectionRange)
        XCTAssertEqual((snapA.visibleText as NSString).substring(with: rangeA), "foo")

        // Anchor captured from snapshot A must resolve cleanly against baseline visible text.
        let anchorA = try XCTUnwrap(
            TextQuoteAnchor.capture(
                in: snapA.visibleText,
                range: rangeA,
                surface: .htmlVisibleText,
                revision: "rev-space"
            )
        )
        guard case .attached(let resolvedRangeA) = anchorA.resolve(in: baselineVisible.visibleText, revision: "rev-other") else {
            return XCTFail("Expected anchor captured at element boundary to resolve cleanly.")
        }
        XCTAssertEqual(resolvedRangeA, rangeA)

        // Case B: endOffset === children.length inside <span id="lead-span">alpha </span><em>beta</em>.
        _ = try await webView.callAsyncJavaScript(
            """
            const span = document.getElementById('lead-span');
            const range = document.createRange();
            range.setStart(span, 0);
            range.setEnd(span, span.childNodes.length);
            const sel = window.getSelection();
            sel.removeAllRanges();
            sel.addRange(range);
            """,
            arguments: [:],
            in: nil,
            contentWorld: htmlBridge.contentWorld
        )
        guard case .success(let snapB) = await selectionController.capturePassageSnapshot() else {
            return XCTFail("Expected snapshot B success.")
        }
        XCTAssertEqual(snapB.visibleText, baselineVisible.visibleText)
        XCTAssertEqual(snapB.selectedText, "alpha")

        // Case C: endOffset === k after an empty inline element <span></span>.
        _ = try await webView.callAsyncJavaScript(
            """
            const p = document.getElementById('empty-mid');
            const range = document.createRange();
            range.setStart(p, 0);
            range.setEnd(p, 2);
            const sel = window.getSelection();
            sel.removeAllRanges();
            sel.addRange(range);
            """,
            arguments: [:],
            in: nil,
            contentWorld: htmlBridge.contentWorld
        )
        guard case .success(let snapC) = await selectionController.capturePassageSnapshot() else {
            return XCTFail("Expected snapshot C success.")
        }
        XCTAssertEqual(snapC.visibleText, baselineVisible.visibleText)
        XCTAssertEqual(snapC.selectedText, "one")

        // Case D: Selecting the following inline element <b>bar</b> starts cleanly after the preserved space.
        _ = try await webView.callAsyncJavaScript(
            """
            const p = document.getElementById('inline-space');
            const range = document.createRange();
            range.setStart(p, 1);
            range.setEnd(p, 2);
            const sel = window.getSelection();
            sel.removeAllRanges();
            sel.addRange(range);
            """,
            arguments: [:],
            in: nil,
            contentWorld: htmlBridge.contentWorld
        )
        guard case .success(let snapD) = await selectionController.capturePassageSnapshot() else {
            return XCTFail("Expected snapshot D success.")
        }
        XCTAssertEqual(snapD.visibleText, baselineVisible.visibleText)
        XCTAssertEqual(snapD.selectedText, "bar")

        // The same selection can start at the end of the preceding text node.
        _ = try await webView.callAsyncJavaScript(
            """
            const p = document.getElementById('inline-space');
            const range = document.createRange();
            range.setStart(p.firstChild, 4);
            range.setEnd(p.querySelector('b').firstChild, 3);
            const selection = window.getSelection();
            selection.removeAllRanges();
            selection.addRange(range);
            """, arguments: [:], in: nil, contentWorld: htmlBridge.contentWorld
        )
        let snapE = try await selectionController.capturePassageSnapshot().get()
        XCTAssertEqual(snapE.selectedText, "bar")
        XCTAssertEqual(snapE.selectionRange, NSRange(location: 4, length: 3))

        // A trailing separator with no following content must stay discarded.
        await selectionController.clearSelection()
        _ = try await webView.callAsyncJavaScript(
            """
            const p = document.getElementById('empty-mid');
            const tail = p.appendChild(document.createTextNode(' '));
            const range = document.createRange();
            range.setStart(tail, 1);
            range.setEndAfter(tail);
            const selection = window.getSelection();
            selection.removeAllRanges();
            selection.addRange(range);
            """, arguments: [:], in: nil, contentWorld: htmlBridge.contentWorld
        )
        let trailing = try await selectionController.capturePassageSnapshot().get()
        XCTAssertEqual(trailing.visibleText, baselineVisible.visibleText)
        XCTAssertNil(trailing.selectionRange)
        XCTAssertFalse(webView.configuration.defaultWebpagePreferences.allowsContentJavaScript)
    }

    // MARK: - 6. Unauthenticated Bridge Attributes Cannot Hide or Steer Highlight Ownership ([40])

    func testForgedBridgeAttributesAreNeverHiddenOrMutatedAcrossCSSAndOverlayHighlights() async throws {
        let workspace = try makeTempDirectory(prefix: "HTMLForgedAttributes")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libraryRoot = workspace.appendingPathComponent("Library", isDirectory: true)
        let ruleStoreDir = workspace.appendingPathComponent("RuleStore", isDirectory: true)
        try FileManager.default.createDirectory(at: ruleStoreDir, withIntermediateDirectories: true)

        let authorStyleContent = ".author-marker { color: rgb(11, 22, 33); }"
        let html = """
        <!doctype html>
        <html>
        <head>
          <meta charset="utf-8">
          <style id="forged-style" data-neonink-passage-style="true">\(authorStyleContent)</style>
        </head>
        <body style="position:relative;margin-left:40px">
          <div id="forged-overlay" data-neonink-passage-overlay="true">Author forged overlay content stays visible.</div>
          <div id="panel" style="height:80px;overflow:auto">
            <p id="normal-target">Regular passage target for highlighting.</p>
            <div style="height:200px"></div>
          </div>
          <script>document.getElementById('forged-overlay').textContent = 'SCRIPT_RAN';</script>
        </body>
        </html>
        """

        let reportURL = try writeUTF8(html, to: "reports/forged.html", in: libraryRoot)
        let (webView, previewController, selectionController, htmlBridge) = try makeIsolatedPreview(
            ruleStoreDir: ruleStoreDir,
            ruleListIdentifier: "neonink-lifecycle-forged-rules"
        )
        defer {
            htmlBridge.invalidate()
            previewController.invalidate()
        }
        await loadAndWaitForReady(
            reportURL,
            libraryRoot: libraryRoot,
            revision: "rev-forged",
            previewController: previewController,
            htmlBridge: htmlBridge,
            selectionController: selectionController
        )

        func assertAuthorForgedNodesIntact(file: StaticString = #filePath, line: UInt = #line) async throws {
            let raw = try await webView.callAsyncJavaScript(
                """
                const overlay = document.getElementById('forged-overlay');
                const style = document.getElementById('forged-style');
                return {
                  overlayConnected: !!(overlay && overlay.isConnected),
                  overlayText: overlay ? overlay.textContent : '',
                  styleConnected: !!(style && style.isConnected),
                  styleText: style ? style.textContent : ''
                };
                """,
                arguments: [:],
                in: nil,
                contentWorld: htmlBridge.contentWorld
            )
            let dict = try XCTUnwrap(raw as? [String: Any], file: file, line: line)
            XCTAssertEqual(dict["overlayConnected"] as? Bool, true, file: file, line: line)
            XCTAssertEqual(
                dict["overlayText"] as? String,
                "Author forged overlay content stays visible.",
                file: file,
                line: line
            )
            XCTAssertEqual(dict["styleConnected"] as? Bool, true, file: file, line: line)
            XCTAssertEqual(dict["styleText"] as? String, authorStyleContent, file: file, line: line)
        }

        guard case .success(let visibleSnap) = await selectionController.captureVisibleDocumentText() else {
            return XCTFail("Expected visible document text capture.")
        }
        XCTAssertTrue(visibleSnap.visibleText.contains("Author forged overlay content stays visible."))
        XCTAssertTrue(visibleSnap.visibleText.contains("Regular passage target for highlighting."))
        XCTAssertFalse(visibleSnap.visibleText.contains("SCRIPT_RAN"))

        let nsVisible = visibleSnap.visibleText as NSString
        let forgedRange = nsVisible.range(of: "Author forged overlay content")
        let normalRange = nsVisible.range(of: "Regular passage target")
        XCTAssertNotEqual(forgedRange.location, NSNotFound)
        XCTAssertNotEqual(normalRange.location, NSNotFound)

        let highlights = [
            PassageHighlight(id: "hl-forged", utf16Range: forgedRange, role: .sharedComment, isEmphasized: false),
            PassageHighlight(id: "hl-normal", utf16Range: normalRange, role: .privateNote, isEmphasized: true)
        ]

        // 1. Default CSS Custom Highlight mode must not mutate or remove the author's forged <style>/<div>.
        guard case .success(let cssApply) = await selectionController.setHighlights(highlights) else {
            return XCTFail("Expected highlight apply success.")
        }
        XCTAssertEqual(cssApply.appliedCount, 2)
        try await assertAuthorForgedNodesIntact()

        guard case .success = await selectionController.setHighlights([]) else {
            return XCTFail("Expected highlight clear success.")
        }
        try await assertAuthorForgedNodesIntact()

        // 2. Deterministically exercise overlay fallback mode by temporarily shadowing `Highlight` in the isolated world.
        _ = try await webView.callAsyncJavaScript(
            """
            globalThis.__savedHighlightForTest = globalThis.Highlight;
            globalThis.Highlight = undefined;
            """,
            arguments: [:],
            in: nil,
            contentWorld: htmlBridge.contentWorld
        )

        guard case .success(let overlayApply) = await selectionController.setHighlights(highlights) else {
            return XCTFail("Expected overlay fallback highlight apply success.")
        }
        XCTAssertEqual(overlayApply.mode, .overlayRects)
        XCTAssertEqual(overlayApply.appliedCount, 2)

        let duringOverlay = try await inspectBridgeDiagnostics(in: webView, contentWorld: htmlBridge.contentWorld)
        XCTAssertGreaterThan(duringOverlay.overlayCount, 0)

        let aligned = try await webView.callAsyncJavaScript(
            """
            const range = document.createRange();
            range.selectNodeContents(document.getElementById('normal-target'));
            const target = range.getBoundingClientRect();
            const boxes = document.querySelectorAll('body > div[aria-hidden="true"] > div');
            return boxes.length === 2 && Array.from(boxes).some(box => {
              const rect = box.getBoundingClientRect();
              return Math.abs(rect.left - target.left) < 1 && Math.abs(rect.top - target.top) < 1;
            });
            """, arguments: [:], in: nil, contentWorld: htmlBridge.contentWorld
        )
        XCTAssertEqual(aligned as? Bool, true)
        let clipped = try await webView.callAsyncJavaScript(
            """
            const panel = document.getElementById('panel');
            return await new Promise(resolve => {
              const observer = new MutationObserver(() => {
                const boxes = document.querySelectorAll('body > div[aria-hidden="true"] > div');
                if (boxes.length === 1 && boxes[0].getBoundingClientRect().top < panel.getBoundingClientRect().top) {
                  finish(true);
                }
              });
              const timeout = setTimeout(() => finish(false), 5000);
              function finish(ok) { observer.disconnect(); clearTimeout(timeout); resolve(ok); }
              observer.observe(document.body, { childList:true });
              panel.scrollTop = 120;
              panel.dispatchEvent(new Event('scroll'));
            });
            """, arguments: [:], in: nil, contentWorld: htmlBridge.contentWorld
        )
        XCTAssertEqual(clipped as? Bool, true)

        // Bridge overlay nodes must stay invisible to visible-text capture while forged author nodes remain visible.
        guard case .success(let visibleDuringOverlay) = await selectionController.captureVisibleDocumentText() else {
            return XCTFail("Expected visible text capture during overlay mode.")
        }
        XCTAssertEqual(visibleDuringOverlay.visibleText, visibleSnap.visibleText)
        try await assertAuthorForgedNodesIntact()

        _ = try await webView.callAsyncJavaScript(
            """
            if ('__savedHighlightForTest' in globalThis) {
              globalThis.Highlight = globalThis.__savedHighlightForTest;
              delete globalThis.__savedHighlightForTest;
            }
            """,
            arguments: [:],
            in: nil,
            contentWorld: htmlBridge.contentWorld
        )

        // Clearing highlights and invalidating the bridge must remove bridge artifacts while leaving forged author nodes intact.
        htmlBridge.invalidate()
        let afterInvalidate = try await inspectBridgeDiagnostics(in: webView, contentWorld: htmlBridge.contentWorld)
        XCTAssertEqual(afterInvalidate.cssCount, 0)
        XCTAssertEqual(afterInvalidate.overlayCount, 0)
        XCTAssertEqual(afterInvalidate.styleCount, 0)
        try await assertAuthorForgedNodesIntact()
    }

    // MARK: - 7. Walk Cache Reuse, Stylesheet Reuse, Binary Search & Invalidation ([41])

    func testWalkCacheReusesSafeVisibleDocumentWorkAndInvalidatesOnDOMOrViewportChanges() async throws {
        let workspace = try makeTempDirectory(prefix: "HTMLWalkCache")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libraryRoot = workspace.appendingPathComponent("Library", isDirectory: true)
        let ruleStoreDir = workspace.appendingPathComponent("RuleStore", isDirectory: true)
        try FileManager.default.createDirectory(at: ruleStoreDir, withIntermediateDirectories: true)

        let paragraphs = (0..<40).map { idx in
            "<p id=\"para-\(idx)\">Benchmark paragraph \(idx) verifying binary search mapping across segments.</p>"
        }.joined(separator: "\n")

        let html = """
        <!doctype html>
        <html>
        <head>
          <meta charset="utf-8">
          <style>
            details:not([open]) .detail-body { display: none; }
            @media (max-width: 420px) { .wide-only { display: none; } }
          </style>
        </head>
        <body>
          <p class="wide-only">Wide viewport banner visible above 420px.</p>
          <details id="extra-details">
            <summary>Expand details</summary>
            <p class="detail-body">Hidden detail body revealed on open.</p>
          </details>
          \(paragraphs)
        </body>
        </html>
        """

        let reportURL = try writeUTF8(html, to: "reports/cache.html", in: libraryRoot)
        let lightColors = makeThemeColors()
        let darkColors = AppearancePreferences.default.snapshot(for: .dark).colors
        let (webView, previewController, selectionController, htmlBridge) = try makeIsolatedPreview(
            ruleStoreDir: ruleStoreDir,
            ruleListIdentifier: "neonink-lifecycle-cache-rules",
            themeColors: lightColors
        )
        defer {
            htmlBridge.invalidate()
            previewController.invalidate()
        }
        await loadAndWaitForReady(
            reportURL,
            libraryRoot: libraryRoot,
            revision: "rev-cache",
            previewController: previewController,
            htmlBridge: htmlBridge,
            selectionController: selectionController
        )

        // First visible-text capture warms the walk cache (walkCount == 1).
        guard case .success(let visible1) = await selectionController.captureVisibleDocumentText() else {
            return XCTFail("Expected initial visible text capture.")
        }
        XCTAssertTrue(visible1.visibleText.contains("Wide viewport banner visible above 420px."))
        XCTAssertFalse(visible1.visibleText.contains("Hidden detail body revealed on open."))

        let diag1 = try await inspectBridgeDiagnostics(in: webView, contentWorld: htmlBridge.contentWorld)
        XCTAssertEqual(diag1.walkCount, 1)
        XCTAssertTrue(diag1.hasWalkCache)

        let nsVisible1 = visible1.visibleText as NSString
        let firstParaRange = nsVisible1.range(of: "Benchmark paragraph 0 verifying binary search mapping across segments.")
        let midParaRange = nsVisible1.range(of: "Benchmark paragraph 20 verifying binary search mapping across segments.")
        let lastParaRange = nsVisible1.range(of: "Benchmark paragraph 39 verifying binary search mapping across segments.")
        XCTAssertNotEqual(firstParaRange.location, NSNotFound)
        XCTAssertNotEqual(midParaRange.location, NSNotFound)
        XCTAssertNotEqual(lastParaRange.location, NSNotFound)

        // Repeated capture, highlights (same palette), and jumps across first/middle/last segments must reuse the cached walk.
        guard case .success(let visibleAgain) = await selectionController.captureVisibleDocumentText() else {
            return XCTFail("Expected cached visible text capture.")
        }
        XCTAssertEqual(visibleAgain.visibleText, visible1.visibleText)

        guard case .success(let hl1) = await selectionController.setHighlights([
            PassageHighlight(id: "hl-first", utf16Range: firstParaRange, role: .privateNote),
            PassageHighlight(id: "hl-mid", utf16Range: midParaRange, role: .sharedComment, isEmphasized: true),
            PassageHighlight(id: "hl-last", utf16Range: lastParaRange, role: .jumpTarget)
        ]) else {
            return XCTFail("Expected first highlight apply success.")
        }
        XCTAssertEqual(hl1.appliedCount, 3)

        for target in [firstParaRange, midParaRange, lastParaRange] {
            guard case .success(let nav) = await selectionController.jump(to: target) else {
                return XCTFail("Expected jump success for range \(target).")
            }
            XCTAssertEqual(nav.resolvedRange, target)
            XCTAssertTrue(nav.didScroll)
        }

        // Re-applying highlights with the unchanged palette must neither re-walk nor rewrite the stylesheet.
        guard case .success(let hl2) = await selectionController.setHighlights([
            PassageHighlight(id: "hl-mid-only", utf16Range: midParaRange, role: .sharedComment)
        ]) else {
            return XCTFail("Expected second highlight apply success.")
        }
        XCTAssertEqual(hl2.appliedCount, 1)

        let diagAfterReuse = try await inspectBridgeDiagnostics(in: webView, contentWorld: htmlBridge.contentWorld)
        XCTAssertEqual(diagAfterReuse.walkCount, 1, "Repeated visible capture, highlights, and jumps must reuse the cached DOM walk.")
        if hl1.mode == .cssCustomHighlight && hl2.mode == .cssCustomHighlight {
            XCTAssertEqual(diagAfterReuse.styleRewriteCount, 1, "Unchanged palette must not rewrite the highlight stylesheet.")
        }

        // Changing the theme palette must rewrite the stylesheet without triggering an unnecessary DOM re-walk.
        guard case .success = await selectionController.setHighlights([]) else {
            return XCTFail("Expected highlight clear success before palette switch.")
        }
        htmlBridge.syncSelectionController(selectionController, themeColors: darkColors)
        guard case .success(let hlDark) = await selectionController.setHighlights([
            PassageHighlight(id: "hl-dark", utf16Range: midParaRange, role: .sharedComment)
        ]) else {
            return XCTFail("Expected dark palette highlight apply success.")
        }
        let diagAfterPalette = try await inspectBridgeDiagnostics(in: webView, contentWorld: htmlBridge.contentWorld)
        XCTAssertEqual(diagAfterPalette.walkCount, 1)
        if hl1.mode == .cssCustomHighlight && hlDark.mode == .cssCustomHighlight {
            XCTAssertEqual(diagAfterPalette.styleRewriteCount, 2, "Palette change must update the highlight stylesheet.")
        }

        // Opening <details> mutates the DOM and must invalidate the walk cache so newly visible text is returned.
        _ = try await webView.callAsyncJavaScript(
            "document.getElementById('extra-details').open = true;",
            arguments: [:],
            in: nil,
            contentWorld: htmlBridge.contentWorld
        )
        guard case .success(let visibleOpened) = await selectionController.captureVisibleDocumentText() else {
            return XCTFail("Expected visible text capture after opening details.")
        }
        XCTAssertTrue(visibleOpened.visibleText.contains("Hidden detail body revealed on open."))
        let diagAfterDOMMutation = try await inspectBridgeDiagnostics(in: webView, contentWorld: htmlBridge.contentWorld)
        XCTAssertEqual(diagAfterDOMMutation.walkCount, 2)

        // Resizing the viewport past the @media breakpoint must invalidate the walk cache and drop `.wide-only`.
        webView.frame = NSRect(x: 0, y: 0, width: 360, height: 320)
        webView.layoutSubtreeIfNeeded()
        var resizedToNarrow = false
        let resizeDeadline = Date().addingTimeInterval(3.0)
        while Date() < resizeDeadline {
            let width = try await webView.callAsyncJavaScript(
                "return window.innerWidth;",
                arguments: [:],
                in: nil,
                contentWorld: htmlBridge.contentWorld
            ) as? NSNumber
            if let width, width.intValue <= 420 {
                resizedToNarrow = true
                break
            }
            try? await Task.sleep(nanoseconds: 25_000_000)
        }
        XCTAssertTrue(resizedToNarrow, "Headless WKWebView should reflect updated frame width.")

        guard case .success(let visibleNarrow) = await selectionController.captureVisibleDocumentText() else {
            return XCTFail("Expected visible text capture after viewport resize.")
        }
        XCTAssertFalse(visibleNarrow.visibleText.contains("Wide viewport banner visible above 420px."))
        let diagAfterResize = try await inspectBridgeDiagnostics(in: webView, contentWorld: htmlBridge.contentWorld)
        XCTAssertEqual(diagAfterResize.walkCount, 3)

        // Selection capture after DOM/viewport mutations must compute fresh, exact offsets against the updated text.
        _ = try await webView.callAsyncJavaScript(
            """
            const p = document.getElementById('para-20');
            const range = document.createRange();
            range.selectNodeContents(p);
            const sel = window.getSelection();
            sel.removeAllRanges();
            sel.addRange(range);
            """,
            arguments: [:],
            in: nil,
            contentWorld: htmlBridge.contentWorld
        )
        guard case .success(let selSnap) = await selectionController.capturePassageSnapshot() else {
            return XCTFail("Expected post-mutation selection snapshot.")
        }
        let selRange = try XCTUnwrap(selSnap.selectionRange)
        XCTAssertEqual(selSnap.visibleText, visibleNarrow.visibleText)
        XCTAssertEqual(
            selSnap.selectedText,
            "Benchmark paragraph 20 verifying binary search mapping across segments."
        )
        XCTAssertEqual((selSnap.visibleText as NSString).substring(with: selRange), selSnap.selectedText)

        // Reproduce the final CSS state and completion event in the isolated
        // world without mutating DOM attributes or waiting on a rendering clock.
        XCTAssertFalse(webView.configuration.defaultWebpagePreferences.allowsContentJavaScript)
        let warm = try await selectionController.captureVisibleDocumentText().get()
        let oldRange = (warm.visibleText as NSString).range(of: "Benchmark paragraph 0 verifying")
        XCTAssertNotEqual(oldRange.location, NSNotFound)
        _ = try await webView.callAsyncJavaScript(
            """
            document.styleSheets[0].insertRule('#para-0 { visibility: hidden }');
            document.getElementById('para-0').dispatchEvent(new AnimationEvent('animationend', {bubbles:true}));
            """, arguments: [:], in: nil, contentWorld: htmlBridge.contentWorld
        )
        guard case .failure(.staleTextOffsets) = await selectionController.jump(to: oldRange) else {
            return XCTFail("Animation completion must invalidate cached offsets.")
        }
        let afterAnimation = try await selectionController.captureVisibleDocumentText().get()
        XCTAssertFalse(afterAnimation.visibleText.contains("Benchmark paragraph 0 verifying"))
    }

    // MARK: - 8. UserScript Teardown, Shared Adapter Guards & Preview Controller Load Predicate ([43], [44], [51])

    func testInvalidateRemovesBootstrapUserScriptAndControllerWillStartLoadMatchesLoad() async throws {
        let workspace = try makeTempDirectory(prefix: "HTMLTeardownAndLoadGate")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libraryRoot = workspace.appendingPathComponent("Library", isDirectory: true)
        let ruleStoreDir = workspace.appendingPathComponent("RuleStore", isDirectory: true)
        try FileManager.default.createDirectory(at: ruleStoreDir, withIntermediateDirectories: true)

        let doc1URL = try writeUTF8(
            "<!doctype html><html><body><p>First report</p></body></html>",
            to: "reports/first.html",
            in: libraryRoot
        )
        let doc2URL = try writeUTF8(
            "<!doctype html><html><body><p>Second report</p></body></html>",
            to: "reports/second.html",
            in: libraryRoot
        )

        let ruleStore = try XCTUnwrap(WKContentRuleListStore(url: ruleStoreDir))
        let webView = WKWebView(
            frame: NSRect(x: 0, y: 0, width: 640, height: 320),
            configuration: HTMLIsolation.makeIsolatedWebViewConfiguration()
        )
        let previewController = IsolatedHTMLPreviewController(
            ruleListIdentifier: "neonink-lifecycle-teardown-rules",
            ruleCompiler: HTMLIsolation.makeContentRuleCompiler(storeProvider: { ruleStore })
        )

        // [51] Before attach(webView:), willStartLoad and load both report false.
        XCTAssertFalse(
            previewController.willStartLoad(documentURL: doc1URL, libraryRootURL: libraryRoot, contentRevision: "rev-1")
        )
        XCTAssertFalse(
            previewController.load(documentURL: doc1URL, libraryRootURL: libraryRoot, contentRevision: "rev-1")
        )

        previewController.attach(webView: webView)
        XCTAssertTrue(
            previewController.willStartLoad(documentURL: doc1URL, libraryRootURL: libraryRoot, contentRevision: "rev-1")
        )

        let selectionController = PassageSelectionController()
        let htmlBridge = PassageHTMLWebViewBridge(themeColors: makeThemeColors())
        htmlBridge.attach(
            webView: webView,
            selectionController: selectionController,
            themeColors: makeThemeColors()
        )
        XCTAssertEqual(webView.configuration.userContentController.userScripts.count, 1)

        var finishedURLs: [URL] = []
        previewController.onDocumentNavigationDidFinish = { url, revision in
            finishedURLs.append(url)
            htmlBridge.handleDocumentNavigationDidFinish(documentURL: url, contentRevision: revision)
        }

        htmlBridge.handleDocumentWillLoad(documentURL: doc1URL, contentRevision: "rev-1", retryNonce: 0)
        XCTAssertTrue(
            previewController.load(documentURL: doc1URL, libraryRootURL: libraryRoot, contentRevision: "rev-1")
        )
        let doc1Ready = await waitUntil {
            selectionController.isReady && selectionController.activeDocumentIdentity?.contentRevision == "rev-1"
        }
        XCTAssertTrue(doc1Ready)

        XCTAssertFalse(
            previewController.willStartLoad(documentURL: doc1URL, libraryRootURL: libraryRoot, contentRevision: "rev-1")
        )
        XCTAssertFalse(
            previewController.load(documentURL: doc1URL, libraryRootURL: libraryRoot, contentRevision: "rev-1")
        )
        XCTAssertTrue(
            previewController.willStartLoad(
                documentURL: doc1URL,
                libraryRootURL: libraryRoot,
                contentRevision: "rev-1",
                forceReload: true
            )
        )
        XCTAssertTrue(
            previewController.willStartLoad(documentURL: doc1URL, libraryRootURL: libraryRoot, contentRevision: "rev-2")
        )

        let activeDiag = try await inspectBridgeDiagnostics(in: webView, contentWorld: htmlBridge.contentWorld)
        XCTAssertTrue(activeDiag.listenersAttached)

        // [44] invalidate() must remove the bootstrap user script and detach isolated-world listeners.
        htmlBridge.invalidate()
        XCTAssertTrue(
            webView.configuration.userContentController.userScripts.isEmpty,
            "invalidate() must remove the bridge's WKUserScript from WKUserContentController."
        )
        let invalidatedDiag = try await inspectBridgeDiagnostics(in: webView, contentWorld: htmlBridge.contentWorld)
        XCTAssertFalse(invalidatedDiag.listenersAttached)

        // Navigating to a later document without a bridge attached must NOT inject __neonInkPassageBridge.
        previewController.onDocumentNavigationDidFinish = { url, _ in
            finishedURLs.append(url)
        }
        XCTAssertTrue(
            previewController.willStartLoad(documentURL: doc2URL, libraryRootURL: libraryRoot, contentRevision: "rev-2")
        )
        XCTAssertTrue(
            previewController.load(documentURL: doc2URL, libraryRootURL: libraryRoot, contentRevision: "rev-2")
        )
        let doc2Finished = await waitUntil { finishedURLs.last == doc2URL }
        XCTAssertTrue(doc2Finished)

        let bridgeTypeAfterTeardown = try await webView.evaluateJavaScript(
            "typeof globalThis.__neonInkPassageBridge",
            in: nil,
            contentWorld: htmlBridge.contentWorld
        ) as? String
        XCTAssertEqual(bridgeTypeAfterTeardown, "undefined")

        previewController.invalidate()
        XCTAssertFalse(
            previewController.willStartLoad(documentURL: doc2URL, libraryRootURL: libraryRoot, contentRevision: "rev-2")
        )

        // [43] & [44] Shared callBridge stale/error guards and clearIsolatedWorldState contentWorld forwarding.
        @MainActor final class BridgeProbe {
            var invalidatedWorld: WKContentWorld?
            var shouldThrow = false
        }
        let probe = BridgeProbe()
        let mockBridge = PassageHTMLWebViewBridge(
            themeColors: makeThemeColors(),
            scriptRunner: { script, _, world in
                if script.contains("invalidate(") {
                    probe.invalidatedWorld = world
                    return ["ok": true]
                }
                if script.contains("activate(") {
                    return ["ok": true]
                }
                if !probe.shouldThrow {
                    return ["stale": true]
                }
                throw NSError(domain: "BridgeTest", code: 42, userInfo: [NSLocalizedDescriptionKey: "synthetic eval error"])
            }
        )
        let mockWebView = WKWebView(frame: .zero, configuration: HTMLIsolation.makeIsolatedWebViewConfiguration())
        let mockController = PassageSelectionController()
        mockBridge.attach(webView: mockWebView, selectionController: mockController, themeColors: makeThemeColors())
        mockBridge.handleDocumentWillLoad(documentURL: doc1URL, contentRevision: "rev-mock", retryNonce: 0)
        mockBridge.handleDocumentNavigationDidFinish(documentURL: doc1URL, contentRevision: "rev-mock")
        let mockReady = await waitUntil(timeout: 2.0) { mockController.isReady }
        XCTAssertTrue(mockReady)

        let gen = mockController.documentGeneration
        if case .failure(.staleDocumentGeneration) = await mockBridge.capturePassageSnapshot(expectedGeneration: gen) {
        } else {
            XCTFail("Expected staleDocumentGeneration from capturePassageSnapshot.")
        }
        if case .failure(.staleDocumentGeneration) = await mockBridge.captureVisibleDocumentText(expectedGeneration: gen) {
        } else {
            XCTFail("Expected staleDocumentGeneration from captureVisibleDocumentText.")
        }
        if case .failure(.staleDocumentGeneration) = await mockBridge.applyHighlights([], expectedGeneration: gen) {
        } else {
            XCTFail("Expected staleDocumentGeneration from applyHighlights.")
        }
        if case .failure(.staleDocumentGeneration) = await mockBridge.jump(
            to: NSRange(location: 0, length: 1),
            expectedGeneration: gen
        ) {
        } else {
            XCTFail("Expected staleDocumentGeneration from jump.")
        }

        probe.shouldThrow = true
        if case .failure(.webKitEvaluationFailed(let reason)) = await mockBridge.jump(
            to: NSRange(location: 0, length: 1),
            expectedGeneration: gen
        ) {
            XCTAssertTrue(reason.contains("synthetic eval error"))
        } else {
            XCTFail("Expected webKitEvaluationFailed from jump.")
        }

        mockBridge.invalidate()
        let invalidateRan = await waitUntil(timeout: 2.0) { probe.invalidatedWorld != nil }
        XCTAssertTrue(invalidateRan)
        XCTAssertTrue(probe.invalidatedWorld === mockBridge.contentWorld)
    }
}
