import Foundation
@testable import NeonInkCore
import Network
import Synchronization
import WebKit
import XCTest

@MainActor
final class HTMLInteractionPolicyTests: XCTestCase {
    private static let tinyPNG = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=")!

    private func makeWorkspace(_ prefix: String) throws -> (root: URL, ruleStore: WKContentRuleListStore) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        let storeDir = root.appendingPathComponent("RuleStore", isDirectory: true)
        try FileManager.default.createDirectory(at: storeDir, withIntermediateDirectories: true)
        return (root, try XCTUnwrap(WKContentRuleListStore(url: storeDir)))
    }

    @discardableResult
    private func write(_ text: String, to path: String, in root: URL) throws -> URL {
        let url = root.appendingPathComponent(path, isDirectory: false)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url, options: .atomic)
        return url
    }

    private func makePreview(
        id: String = HTMLIsolation.blockRemoteRuleListIdentifier,
        ruleStore: WKContentRuleListStore? = nil,
        ruleCompiler: ContentRuleCompiler? = nil,
        policy: HTMLPreviewJavaScriptPolicy = .enabled,
        loadHandler: IsolatedHTMLPreviewController.DocumentLoadHandler? = nil
    ) -> (webView: WKWebView, controller: IsolatedHTMLPreviewController) {
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 640, height: 480), configuration: HTMLIsolation.makeIsolatedWebViewConfiguration(javaScriptPolicy: policy))
        let compiler = ruleCompiler ?? HTMLIsolation.makeContentRuleCompiler(storeProvider: { ruleStore })
        let controller = IsolatedHTMLPreviewController(
            ruleListIdentifier: id, ruleCompiler: compiler, loadHandler: loadHandler, javaScriptPolicy: policy
        )
        controller.attach(webView: webView)
        return (webView, controller)
    }

    private func waitUntil(timeout: Duration = .seconds(8), condition: @MainActor () async -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(25))
        }
        return await condition()
    }

    private func waitForOut(_ expected: String, in webView: WKWebView, _ message: String, line: UInt = #line) async {
        let matched = await waitUntil {
            let value = try? await webView.evaluateJavaScript("document.getElementById('out')?.textContent", in: nil, contentWorld: .defaultClient) as? String
            return value == expected
        }
        XCTAssertTrue(matched, message, line: line)
    }

    func testActiveScriptsBlockLoopbackNetworkAndExposeNoNativeBridge() async throws {
        let (workspace, ruleStore) = try makeWorkspace("HTMLPolicyNetwork")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libraryRoot = workspace.appendingPathComponent("Library", isDirectory: true)
        let probe = try LoopbackProbe()
        let port = try await probe.start()
        defer { probe.stop() }

        let reportURL = try write(
            """
            <!doctype html><meta charset="utf-8"><p id="out">pending</p><script>(async () => {
              let fetchBlocked = false;
              try { await fetch('http://127.0.0.1:\(port)/fetch'); } catch (_) { fetchBlocked = true; }
              try { new Image().src = 'http://127.0.0.1:\(port)/pixel.png'; } catch (_) {}
              try { navigator.sendBeacon('http://127.0.0.1:\(port)/beacon', 'exfil'); } catch (_) {}
              try { const ws = new WebSocket('ws://127.0.0.1:\(port)/ws'); ws.onerror = () => {}; } catch (_) {}
              const handlers = (window.webkit && window.webkit.messageHandlers)
                ? Object.keys(window.webkit.messageHandlers).join(',') : '';
              document.getElementById('out').textContent = (fetchBlocked ? 'blocked' : 'unexpected') + '|' + handlers;
            })();</script>
            """,
            to: "network-probe.html", in: libraryRoot
        )

        let (webView, controller) = makePreview(id: "neonink-policy-network", ruleStore: ruleStore)
        defer { controller.invalidate() }

        let config = webView.configuration
        XCTAssertFalse(config.websiteDataStore.isPersistent)
        XCTAssertTrue(config.defaultWebpagePreferences.allowsContentJavaScript)
        XCTAssertFalse(config.preferences.javaScriptCanOpenWindowsAutomatically)
        XCTAssertFalse(config.preferences.isElementFullscreenEnabled)
        XCTAssertTrue(webView.uiDelegate === controller)
        XCTAssertTrue(webView.navigationDelegate === controller)

        XCTAssertTrue(controller.load(documentURL: reportURL, libraryRootURL: libraryRoot, contentRevision: "rev-net"))
        XCTAssertFalse(controller.load(documentURL: reportURL, libraryRootURL: libraryRoot, contentRevision: "rev-net"))

        await waitForOut("blocked|", in: webView, "Active script must run, block fetch, and expose no native bridge.")
        try? await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(probe.acceptedCount, 0, "Content rules must block loopback HTTP, WebSocket, beacon, and image requests.")
    }

    func testLocalAssetsStayConfinedAcrossRootsAndSymlinksFailClosed() async throws {
        let (workspace, ruleStore) = try makeWorkspace("HTMLPolicyConfinement")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libraryA = workspace.appendingPathComponent("LibraryA", isDirectory: true)
        let libraryB = workspace.appendingPathComponent("LibraryB", isDirectory: true)
        let outsideDir = workspace.appendingPathComponent("Outside", isDirectory: true)

        try write("window.__inRootOK = true;", to: "assets/local.js", in: libraryA)
        try Self.tinyPNG.write(to: libraryA.appendingPathComponent("assets/pixel.png"), options: .atomic)
        let outsideJS = try write("window.__outsideLeaked = true;", to: "secret.js", in: outsideDir)
        let outsideDoc = try write("<html><body>Outside Secret</body></html>", to: "secret.html", in: outsideDir)
        try FileManager.default.createSymbolicLink(at: libraryA.appendingPathComponent("assets/escape.js"), withDestinationURL: outsideJS)
        let symlinkDoc = libraryA.appendingPathComponent("escape-doc.html")
        try FileManager.default.createSymbolicLink(at: symlinkDoc, withDestinationURL: outsideDoc)

        let reportA = try write(
            """
            <!doctype html><meta charset="utf-8">
            <script src="assets/local.js"></script><script src="../Outside/secret.js"></script><script src="assets/escape.js"></script>
            <img id="img" src="assets/pixel.png"><p id="out">pending</p><script>
              const img = document.getElementById('img');
              const done = () => {
                document.getElementById('out').textContent = 'local=' + (window.__inRootOK === true)
                  + ';img=' + (img.complete && img.naturalWidth === 1) + ';leaked=' + (window.__outsideLeaked === true);
              };
              if (img.complete) done(); else { img.onload = done; img.onerror = done; }
            </script>
            """,
            to: "report-a.html", in: libraryA
        )
        let reportB = try write(
            """
            <!doctype html><meta charset="utf-8"><script src="../LibraryA/assets/local.js"></script><p id="out">pending</p>
            <script>document.getElementById('out').textContent = window.__inRootOK === true ? 'leaked' : 'confined';</script>
            """,
            to: "report-b.html", in: libraryB
        )

        var compileCount = 0
        let baseCompiler = HTMLIsolation.makeContentRuleCompiler(storeProvider: { ruleStore })
        let (webView, controller) = makePreview(
            id: "neonink-policy-confinement",
            ruleCompiler: { id, json, done in compileCount += 1; baseCompiler(id, json, done) }
        )
        defer { controller.invalidate() }

        controller.load(documentURL: reportA, libraryRootURL: libraryA, contentRevision: "rev-a")
        await waitForOut("local=true;img=true;leaked=false", in: webView, "In-root assets must load; outside/symlink scripts stay blocked.")
        XCTAssertEqual(compileCount, 1)

        controller.load(documentURL: reportB, libraryRootURL: libraryB, contentRevision: "rev-b")
        await waitForOut("confined", in: webView, "Switching roots must recompile rules and block prior-root assets.")
        XCTAssertEqual(compileCount, 2)

        controller.load(documentURL: symlinkDoc, libraryRootURL: libraryA, contentRevision: "rev-escape")
        XCTAssertEqual(controller.state, .failed(.documentOutsideAllowedRoot))
        let unloaded = await waitUntil { webView.url?.absoluteString.lowercased() == "about:blank" }
        XCTAssertTrue(unloaded, "Failing closed after an active page must unload it to about:blank.")

        controller.load(documentURL: libraryA, libraryRootURL: libraryA, contentRevision: "rev-dir")
        XCTAssertEqual(controller.state, .failed(.documentOutsideAllowedRoot))
    }

    func testReattachingRetiredWebViewReplacesItsPreviousLibraryRules() async throws {
        let (workspace, rules) = try makeWorkspace("HTMLReattach")
        defer { try? FileManager.default.removeItem(at: workspace) }
        let (webView, controller) = makePreview(ruleStore: rules)
        defer { controller.invalidate() }
        for (folder, previous) in [("A", "B"), ("B", "A"), ("A", "B")] {
            let root = workspace.appendingPathComponent(folder, isDirectory: true)
            try write("window.loaded.push('\(folder)');", to: "asset.js", in: root)
            let report = try write(
                """
                <!doctype html><p id="out"></p><script>window.loaded = [];</script>
                <script src="asset.js"></script><script src="../\(previous)/asset.js"></script>
                <script>document.getElementById("out").textContent = window.loaded.join(",");</script>
                """,
                to: "report.html", in: root
            )
            controller.attach(webView: webView)
            controller.load(documentURL: report, libraryRootURL: root)
            await waitForOut(folder, in: webView, "Only the current library's asset may run.")
            controller.invalidate()
            let unloaded = await waitUntil { webView.url?.absoluteString == "about:blank" }
            XCTAssertTrue(unloaded)
        }
    }

    func testSubframesPopupsDownloadsDialogsNavigationPolicyAndProcessTermination() async throws {
        let (workspace, ruleStore) = try makeWorkspace("HTMLPolicyRestrictions")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libraryRoot = workspace.appendingPathComponent("Library", isDirectory: true)
        try write("<html><body>SIBLING_SECRET</body></html>", to: "sibling.html", in: libraryRoot)
        let reportURL = try write(
            """
            <!doctype html><meta charset="utf-8"><iframe src="sibling.html"></iframe>
            <a id="dl" download="leak.txt" href="data:text/plain,hello">Download</a><p id="out">pending</p><script>
              const c = confirm('no'), p = prompt('no', 'default'); alert('no');
              const popup = window.open('https://example.com/secret?token=TOPSECRET');
              document.getElementById('dl').click();
              document.getElementById('out').textContent = 'confirm=' + c + ';prompt=' + (p === null) + ';popup=' + (popup === null);
            </script>
            """,
            to: "restricted.html", in: libraryRoot
        )

        let (webView, controller) = makePreview(id: "neonink-policy-restrictions", ruleStore: ruleStore)
        defer { controller.invalidate() }

        var blockedMessages: [String] = []
        controller.onBlockedNavigation = { blockedMessages.append($0) }
        controller.load(documentURL: reportURL, libraryRootURL: libraryRoot, contentRevision: "rev-r1")

        await waitForOut("confirm=false;prompt=true;popup=true", in: webView, "Dialogs and popups must be suppressed.")
        let sawBlocked = await waitUntil { !blockedMessages.isEmpty }
        XCTAssertTrue(sawBlocked, "Subframe, popup, or download attempt must report blocked navigation.")
        for message in blockedMessages {
            XCTAssertFalse(
                message.contains("TOPSECRET") || message.contains("example.com") || message.contains(libraryRoot.path),
                "Blocked banner leaked sensitive details: \(message)"
            )
        }

        func decide(_ url: URL?, mainFrame: Bool = true, download: Bool = false, type: WKNavigationType = .other)
            -> (policy: WKNavigationActionPolicy, allowsJavaScript: Bool) {
            controller.navigationDecision(in: webView, url: url, isMainFrame: mainFrame, download: download, type: type)
        }

        let fragment = try XCTUnwrap(URL(string: reportURL.absoluteString + "#section-2"))
        let allowed = decide(fragment, type: .linkActivated)
        XCTAssertEqual(allowed.policy, .allow)
        XCTAssertTrue(allowed.allowsJavaScript)
        let blank = decide(URL(string: "about:blank"))
        XCTAssertEqual(blank.policy, .allow)
        XCTAssertFalse(blank.allowsJavaScript, "about:blank must keep JS disabled.")
        XCTAssertEqual(decide(nil).policy, .cancel)
        XCTAssertEqual(decide(reportURL, mainFrame: false).policy, .cancel)
        XCTAssertEqual(decide(reportURL, download: true).policy, .cancel)
        for blockedType: WKNavigationType in [.backForward, .formSubmitted, .formResubmitted] {
            XCTAssertEqual(decide(reportURL, type: blockedType).policy, .cancel)
        }

        controller.webViewWebContentProcessDidTerminate(webView)
        XCTAssertEqual(controller.state, .failed(.webContentProcessTerminated))
    }

    func testSpecialRootsCompileStalePendingLoadsDropAndMissingStoreFailsClosed() async throws {
        let (workspace, ruleStore) = try makeWorkspace("HTMLPolicyEdgeCases")
        defer { try? FileManager.default.removeItem(at: workspace) }

        for folderName in ["My Notes (2026) v1.2", "Café Reports", "[Work] Archive"] {
            let specialRoot = workspace.appendingPathComponent(folderName, isDirectory: true)
            let report = try write(
                #"<p id="out">pending</p><script src="local.js"></script>"#,
                to: "report.html", in: specialRoot
            )
            try write("document.querySelector('#out').textContent='loaded';", to: "local.js", in: specialRoot)
            let (webView, controller) = makePreview(ruleStore: ruleStore)
            defer { controller.invalidate() }
            controller.load(documentURL: report, libraryRootURL: specialRoot)
            await waitForOut("loaded", in: webView, "An asset in '\(folderName)' should load.")
        }

        let libraryRoot = workspace.appendingPathComponent("Library", isDirectory: true)
        let report1 = try write("<html><body>v1</body></html>", to: "race-1.html", in: libraryRoot)
        let report2 = try write("<html><body>v2</body></html>", to: "race-2.html", in: libraryRoot)
        let rawRule = try await ruleStore.compileContentRuleList(
            forIdentifier: "neonink-race-rule", encodedContentRuleList: HTMLIsolation.blockAllRemoteContentRuleListJSON
        )
        let compiledRule = try XCTUnwrap(rawRule)

        var pending: [@MainActor (ContentRuleCompilationResult) -> Void] = []
        var loaded: [String] = []
        let deferCompiler: ContentRuleCompiler = { _, _, completion in pending.append(completion) }

        // Recreating controller/webView drops invalidated compiles; replacing a pending load drops the stale revision.
        let (oldWebView, oldController) = makePreview(ruleCompiler: deferCompiler, policy: .enabled) { _, _, _ in loaded.append("stale-enabled") }
        oldController.load(documentURL: report1, libraryRootURL: libraryRoot, contentRevision: "rev-1")
        oldController.invalidate()
        XCTAssertNil(oldWebView.navigationDelegate)

        let (newWebView, newController) = makePreview(ruleCompiler: deferCompiler, policy: .disabled) { _, url, _ in loaded.append(url.lastPathComponent) }
        defer { newController.invalidate() }
        newController.load(documentURL: report1, libraryRootURL: libraryRoot, contentRevision: "rev-1")
        newController.load(documentURL: report2, libraryRootURL: libraryRoot, contentRevision: "rev-2")
        XCTAssertEqual(pending.count, 3)

        pending[0](.compiled(compiledRule))
        pending[1](.compiled(compiledRule))
        XCTAssertTrue(loaded.isEmpty)
        XCTAssertEqual(oldController.state, .idle)
        XCTAssertEqual(newController.state, .preparing)

        pending[2](.compiled(compiledRule))
        XCTAssertEqual(loaded, ["race-2.html"])
        XCTAssertEqual(newController.state, .loaded(report2))
        XCTAssertFalse(newController.allowsContentJavaScript)
        XCTAssertFalse(newWebView.configuration.defaultWebpagePreferences.allowsContentJavaScript)

        let external = try write("external", to: "outside.html", in: workspace)
        let (changedView, changedController) = makePreview(ruleCompiler: deferCompiler) { _, _, _ in loaded.append("wrong-file") }
        defer { changedController.invalidate() }
        changedController.load(documentURL: report1, libraryRootURL: libraryRoot)
        try FileManager.default.removeItem(at: report1)
        try FileManager.default.createSymbolicLink(at: report1, withDestinationURL: external)
        pending[3](.compiled(compiledRule))
        XCTAssertEqual(changedController.state, .failed(.documentOutsideAllowedRoot))
        XCTAssertEqual(loaded, ["race-2.html"])
        XCTAssertNil(changedView.url)

        var failLoaded = false
        let (failWebView, failController) = makePreview(ruleStore: nil, policy: .enabled) { _, _, _ in failLoaded = true }
        defer { failController.invalidate() }
        failController.load(documentURL: report2, libraryRootURL: libraryRoot)
        XCTAssertEqual(failController.state, .failed(.missingContentRuleStore))
        XCTAssertFalse(failLoaded)
        XCTAssertNil(failWebView.url)
    }
}

private final class LoopbackProbe: Sendable {
    private let listener: NWListener
    private let hits = Mutex(0)
    var acceptedCount: Int { hits.withLock { $0 } }

    init() throws {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        listener = try NWListener(using: params)
        listener.newConnectionHandler = { [weak self] connection in
            self?.hits.withLock { $0 += 1 }
            connection.cancel()
        }
    }

    func start() async throws -> UInt16 {
        try await withCheckedThrowingContinuation { continuation in
            let resumed = Mutex(false)
            listener.stateUpdateHandler = { [listener] state in
                let result: Result<UInt16, any Error>?
                switch state {
                case .ready:
                    if let port = listener.port?.rawValue, port > 0 { result = .success(port) }
                    else { result = .failure(NWError.posix(.EADDRNOTAVAIL)) }
                case .failed(let error): result = .failure(error)
                case .cancelled: result = .failure(CancellationError())
                default: result = nil
                }
                if let result, resumed.withLock({ let first = !$0; $0 = true; return first }) {
                    continuation.resume(with: result)
                }
            }
            listener.start(queue: DispatchQueue(label: "app.neonink.tests.html-loopback-probe"))
        }
    }

    func stop() { listener.cancel() }
    deinit { listener.cancel() }
}
