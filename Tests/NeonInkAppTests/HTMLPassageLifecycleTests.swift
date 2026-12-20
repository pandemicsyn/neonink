import AppKit
import Foundation
@testable import NeonInk
import NeonInkCore
import WebKit
import XCTest

@MainActor
final class HTMLPassageLifecycleTests: XCTestCase {
    // MARK: - Helpers

    private func makeTempDirectory(prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @discardableResult
    private func writeUTF8(_ text: String, to relativePath: String, in root: URL) throws -> URL {
        let url = root.appendingPathComponent(relativePath, isDirectory: false)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data(text.utf8).write(to: url, options: .atomic)
        return url
    }

    private func makeThemeColors() -> ThemePaletteColors {
        AppearancePreferences.default.snapshot(for: .light).colors
    }

    private func waitUntil(
        timeout: TimeInterval = 10.0,
        condition: @MainActor () -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() {
                return true
            }
            try? await Task.sleep(nanoseconds: 25_000_000)
        }
        return condition()
    }

    private func inspectHighlightArtifacts(
        in webView: WKWebView,
        contentWorld: WKContentWorld
    ) async throws -> (cssCount: Int, overlayCount: Int, styleCount: Int) {
        let raw = try await webView.callAsyncJavaScript(
            """
            let cssCount = 0;
            if (typeof CSS !== 'undefined' && CSS.highlights) {
              CSS.highlights.forEach(function(_, key) {
                if (String(key).startsWith('neonink-passage-')) cssCount += 1;
              });
            }
            const overlayCount = document.querySelectorAll("[data-neonink-passage-overlay='true']").length;
            const styleCount = document.querySelectorAll("style[data-neonink-passage-style='true']").length;
            return { cssCount: cssCount, overlayCount: overlayCount, styleCount: styleCount };
            """,
            arguments: [:],
            in: nil,
            contentWorld: contentWorld
        )
        let dict = try XCTUnwrap(raw as? [String: Any])
        let cssCount = (dict["cssCount"] as? NSNumber)?.intValue ?? 0
        let overlayCount = (dict["overlayCount"] as? NSNumber)?.intValue ?? 0
        let styleCount = (dict["styleCount"] as? NSNumber)?.intValue ?? 0
        return (cssCount, overlayCount, styleCount)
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
        let ruleStore = try XCTUnwrap(WKContentRuleListStore(url: ruleStoreDir))
        let webView = WKWebView(
            frame: NSRect(x: 0, y: 0, width: 640, height: 360),
            configuration: HTMLIsolation.makeIsolatedWebViewConfiguration()
        )
        let previewController = IsolatedHTMLPreviewController(
            ruleListIdentifier: "neonink-lifecycle-hidden-rules",
            ruleCompiler: HTMLIsolation.makeContentRuleCompiler(storeProvider: { ruleStore })
        )
        let selectionController = PassageSelectionController()
        let htmlBridge = PassageHTMLWebViewBridge(themeColors: makeThemeColors())

        previewController.attach(webView: webView)
        htmlBridge.attach(
            webView: webView,
            selectionController: selectionController,
            themeColors: makeThemeColors()
        )
        previewController.onDocumentNavigationDidFinish = { url, revision in
            htmlBridge.handleDocumentNavigationDidFinish(documentURL: url, contentRevision: revision)
        }

        htmlBridge.handleDocumentWillLoad(documentURL: reportURL, contentRevision: "rev-hidden", retryNonce: 0)
        previewController.load(documentURL: reportURL, libraryRootURL: libraryRoot, contentRevision: "rev-hidden")
        let ready = await waitUntil {
            selectionController.isReady && selectionController.activeDocumentIdentity?.contentRevision == "rev-hidden"
        }
        XCTAssertTrue(ready)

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

        let ruleStore = try XCTUnwrap(WKContentRuleListStore(url: ruleStoreDir))
        let webView = WKWebView(
            frame: NSRect(x: 0, y: 0, width: 640, height: 320),
            configuration: HTMLIsolation.makeIsolatedWebViewConfiguration()
        )
        let previewController = IsolatedHTMLPreviewController(
            ruleListIdentifier: "neonink-lifecycle-invalidate-rules",
            ruleCompiler: HTMLIsolation.makeContentRuleCompiler(storeProvider: { ruleStore })
        )
        previewController.attach(webView: webView)

        let controllerA = PassageSelectionController()
        let bridgeA = PassageHTMLWebViewBridge(themeColors: makeThemeColors())
        bridgeA.attach(
            webView: webView,
            selectionController: controllerA,
            themeColors: makeThemeColors()
        )
        previewController.onDocumentNavigationDidFinish = { url, revision in
            bridgeA.handleDocumentNavigationDidFinish(documentURL: url, contentRevision: revision)
        }

        bridgeA.handleDocumentWillLoad(documentURL: docAURL, contentRevision: "rev-a", retryNonce: 0)
        previewController.load(documentURL: docAURL, libraryRootURL: libraryRoot, contentRevision: "rev-a")
        let readyA = await waitUntil {
            controllerA.isReady && controllerA.activeDocumentIdentity?.contentRevision == "rev-a"
        }
        XCTAssertTrue(readyA)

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

        let beforeInvalidate = try await inspectHighlightArtifacts(in: webView, contentWorld: bridgeA.contentWorld)
        XCTAssertGreaterThan(beforeInvalidate.cssCount + beforeInvalidate.overlayCount, 0)

        // Calling invalidate() on bridgeA must clear highlights in the isolated world while preserving isolation.
        bridgeA.invalidate()

        let afterInvalidate = try await inspectHighlightArtifacts(in: webView, contentWorld: bridgeA.contentWorld)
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

        // Now immediately trigger a successor load on the SAME WKWebView without awaiting between
        // invalidate() and the successor load, verifying successor highlights are unaffected.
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

        let beforeStaleInvalidate = try await inspectHighlightArtifacts(in: webView, contentWorld: bridgeC.contentWorld)
        XCTAssertGreaterThan(beforeStaleInvalidate.cssCount + beforeStaleInvalidate.overlayCount, 0)

        // A delayed/late invalidate from a predecessor bridge carrying an old token must be ignored on the successor.
        let staleResponse = try await webView.callAsyncJavaScript(
            PassageHTMLBridgeScripts.invalidateBridgeScript,
            arguments: ["tokens": ["neonink-gen-1-stale-predecessor-token"]],
            in: nil,
            contentWorld: bridgeC.contentWorld
        ) as? [String: Any]
        XCTAssertEqual(staleResponse?["stale"] as? Bool, true)

        let afterStaleInvalidate = try await inspectHighlightArtifacts(in: webView, contentWorld: bridgeC.contentWorld)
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
        let privateQuote = "Internal sanity check for reviewer eyes only."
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
        try await selectAndAnnotate("private-target", quote: privateQuote, audience: .privateNote, body: privateBody, in: docV1)
        try await selectAndAnnotate("shared-target", quote: sharedQuote, audience: .sharedComment, body: sharedBody, in: docV1)

        let privateNotes = try await store.privateNoteStore.notes(for: docID)
        let privateNote = try XCTUnwrap(privateNotes.first)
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
        let artifactsV2 = try await inspectHighlightArtifacts(in: webView, contentWorld: htmlBridge.contentWorld)
        XCTAssertGreaterThan(artifactsV2.cssCount + artifactsV2.overlayCount, 0)
        try await assertPageJSDisabled()
    }
}
