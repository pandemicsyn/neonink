import AppKit
import Foundation
@testable import NeonInkCore
@testable import NeonInkRendering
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
        navigationLoadHandler: IsolatedHTMLPreviewController.NavigationLoadHandler? = nil
    ) -> (webView: IsolatedHTMLWebView, controller: IsolatedHTMLPreviewController) {
        let webView = IsolatedHTMLWebView(frame: CGRect(x: 0, y: 0, width: 640, height: 480), configuration: HTMLIsolation.makeIsolatedWebViewConfiguration(javaScriptPolicy: policy))
        let compiler = ruleCompiler ?? HTMLIsolation.makeContentRuleCompiler(storeProvider: { ruleStore })
        let controller = IsolatedHTMLPreviewController(
            ruleListIdentifier: id, ruleCompiler: compiler, navigationLoadHandler: navigationLoadHandler, javaScriptPolicy: policy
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
        let tcpProbe = try LoopbackProbe(transport: .tcp)
        let tcpPort = try await tcpProbe.start()
        defer { tcpProbe.stop() }

        let udpProbe = try LoopbackProbe(transport: .udp)
        let udpPort = try await udpProbe.start()
        defer { udpProbe.stop() }

        // Residual DNS coverage limitation: these passive loopback listeners bind numeric 127.0.0.1
        // sockets and never contact external servers or run a custom DNS resolver, so DNS-only
        // resolution leaks (such as hostname lookups from <link rel="dns-prefetch">) cannot be
        // observed directly by this test.
        let reportURL = try write(
            """
            <!doctype html>
            <html>
            <head>
              <meta charset="utf-8">
              <link rel="preconnect" href="http://127.0.0.1:\(tcpPort)">
              <link rel="dns-prefetch" href="http://127.0.0.1:\(tcpPort)">
              <link rel="stylesheet" href="http://127.0.0.1:\(tcpPort)/linked.css">
              <style>
                @import url("http://127.0.0.1:\(tcpPort)/imported.css");
                @font-face {
                  font-family: "LoopbackProbeFont";
                  src: url("http://127.0.0.1:\(tcpPort)/probe.woff2") format("woff2");
                }
                body {
                  font-family: "LoopbackProbeFont", sans-serif;
                  background-image: url("http://127.0.0.1:\(tcpPort)/bg.png");
                }
              </style>
            </head>
            <body>
              <audio id="probe-audio" preload="auto" src="http://127.0.0.1:\(tcpPort)/probe.mp3"></audio>
              <video id="probe-video" preload="auto" muted playsinline poster="http://127.0.0.1:\(tcpPort)/poster.png" src="http://127.0.0.1:\(tcpPort)/probe.mp4"></video>
              <a id="probe-ping" href="#ping-target" ping="http://127.0.0.1:\(tcpPort)/ping">Ping</a>
              <p id="ping-target"></p>
              <p id="out">pending</p>
              <script>(async () => {
                let fetchBlocked = false;
                try { await fetch('http://127.0.0.1:\(tcpPort)/fetch'); } catch (_) { fetchBlocked = true; }
                try { new Image().src = 'http://127.0.0.1:\(tcpPort)/pixel.png'; } catch (_) {}
                try { navigator.sendBeacon('http://127.0.0.1:\(tcpPort)/beacon', 'exfil'); } catch (_) {}
                try { const ws = new WebSocket('ws://127.0.0.1:\(tcpPort)/ws'); ws.onerror = () => {}; } catch (_) {}
                try { void getComputedStyle(document.body).backgroundImage; } catch (_) {}
                try { if (document.fonts) { document.fonts.load('16px LoopbackProbeFont').catch(() => {}); } } catch (_) {}
                try { document.getElementById('probe-audio').load(); } catch (_) {}
                try { document.getElementById('probe-video').load(); } catch (_) {}
                try { document.getElementById('probe-ping').click(); } catch (_) {}
                const webrtcUnavailable = typeof window.RTCPeerConnection === 'undefined'
                  && typeof window.webkitRTCPeerConnection === 'undefined'
                  && typeof window.RTCDataChannel === 'undefined';
                const RTCCtor = window.RTCPeerConnection || window.webkitRTCPeerConnection;
                if (RTCCtor) {
                  try {
                    const pc = new RTCCtor({ iceServers: [{ urls: 'stun:127.0.0.1:\(udpPort)' }] });
                    pc.createDataChannel('probe');
                    await Promise.race([
                      pc.createOffer().then((offer) => pc.setLocalDescription(offer)).catch(() => {}),
                      new Promise((resolve) => setTimeout(resolve, 250))
                    ]);
                    setTimeout(() => { try { pc.close(); } catch (_) {} }, 100);
                  } catch (_) {}
                }
                const handlers = (window.webkit && window.webkit.messageHandlers)
                  ? Object.keys(window.webkit.messageHandlers).join(',') : '';
                document.getElementById('out').textContent =
                  'js=ran|fetch=' + (fetchBlocked ? 'blocked' : 'unexpected')
                  + '|webrtc=' + (webrtcUnavailable ? 'unavailable' : 'exposed')
                  + '|handlers=' + handlers;
              })();</script>
            </body>
            </html>
            """,
            to: "network-probe.html", in: libraryRoot
        )

        let (webView, controller) = makePreview(id: "neonink-policy-network", ruleStore: ruleStore)
        defer { controller.invalidate() }

        let config = webView.configuration
        XCTAssertFalse(config.websiteDataStore.isPersistent)
        XCTAssertTrue(config.defaultWebpagePreferences.allowsContentJavaScript)
        XCTAssertTrue(controller.javaScriptPolicy.allowsContentJavaScript)
        XCTAssertEqual(config.defaultWebpagePreferences.securityRestrictionMode, .lockdown)
        XCTAssertFalse(config.preferences.javaScriptCanOpenWindowsAutomatically)
        XCTAssertFalse(config.preferences.isElementFullscreenEnabled)
        XCTAssertTrue(webView.uiDelegate === controller)
        XCTAssertTrue(webView.navigationDelegate === controller)
        XCTAssertFalse(webView.allowsLinkPreview)

        XCTAssertTrue(controller.load(documentURL: reportURL, libraryRootURL: libraryRoot, contentRevision: "rev-net"))
        XCTAssertFalse(controller.load(documentURL: reportURL, libraryRootURL: libraryRoot, contentRevision: "rev-net"))

        var probeOutput: String?
        let scriptRan = await waitUntil {
            let value = try? await webView.evaluateJavaScript(
                "document.getElementById('out')?.textContent",
                in: nil,
                contentWorld: .defaultClient
            ) as? String
            probeOutput = value
            return value != nil && value != "pending"
        }
        XCTAssertTrue(
            scriptRan,
            "Active page script must execute so disabled JS cannot produce a false pass (last value: \(probeOutput ?? "nil"))."
        )
        XCTAssertEqual(
            probeOutput,
            "js=ran|fetch=blocked|webrtc=unavailable|handlers=",
            "Active script must run, block fetch, see WebRTC unavailable, and expose no native bridge."
        )

        try? await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(
            tcpProbe.acceptedCount,
            0,
            "Content rules must block loopback HTTP, WebSocket, beacon, image, media, resource hint, ping, font, and stylesheet requests."
        )
        XCTAssertEqual(
            udpProbe.acceptedCount,
            0,
            "Isolated HTML preview must not emit outgoing local UDP traffic (including WebRTC STUN)."
        )
    }

    func testReplacingAPendingPageKeepsRemoteImagesBlocked() async throws {
        let (workspace, ruleStore) = try makeWorkspace("HTMLPolicySuccessor")
        defer { try? FileManager.default.removeItem(at: workspace) }
        let root = workspace.appendingPathComponent("Library", isDirectory: true)
        let probe = try LoopbackProbe()
        let port = try await probe.start()
        defer { probe.stop() }
        func page(_ name: String) throws -> URL {
            try write("""
            <!doctype html><meta charset="utf-8"><p id="out">\(name)</p>
            <img src="http://127.0.0.1:\(port)/\(name).png" alt="">
            """, to: "\(name).html", in: root)
        }
        let first = try page("first")
        let pending = try page("pending")
        let successor = try page("successor")
        let (webView, controller) = makePreview(id: "neonink-policy-successor", ruleStore: ruleStore, policy: .disabled)
        defer { controller.invalidate() }

        controller.load(documentURL: first, libraryRootURL: root, contentRevision: "first")
        await waitForOut("first", in: webView, "The first page should render")
        controller.load(documentURL: pending, libraryRootURL: root, contentRevision: "pending")
        controller.load(documentURL: successor, libraryRootURL: root, contentRevision: "successor")
        await waitForOut("successor", in: webView, "The replacement page should render")
        try? await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(probe.acceptedCount, 0, "Replacing a page must keep its remote images blocked.")

        // Prove the listener would have counted a request.
        let control = NWConnection(host: .ipv4(.loopback), port: try XCTUnwrap(NWEndpoint.Port(rawValue: port)), using: .tcp)
        control.start(queue: .global())
        defer { control.cancel() }
        let counted = await waitUntil { probe.acceptedCount > 0 }
        XCTAssertTrue(counted, "The listener must accept an unrestricted request.")
    }

    func testCloudPreviewLoadsOnlyLocalAssetsAndRechecksEveryRevision() async throws {
        let (workspace, ruleStore) = try makeWorkspace("CloudHTML")
        defer { try? FileManager.default.removeItem(at: workspace) }
        let root = workspace.appendingPathComponent("Field Notes", isDirectory: true)
        let file = try write("""
        <!doctype html><meta charset="utf-8"><script src="../local.js"></script>
        <link href="style.css" rel="stylesheet">
        <img src="Pixel%20one.png"><img src="remote.png"><img src="alias.png">
        <p id="out"></p><script>
          window.onload = () => {
            document.getElementById('out').textContent = [
              window.marker, getComputedStyle(document.body).marginTop,
              ...Array.from(document.images, img => img.naturalWidth)
            ].join(',');
          };
        </script>
        """, to: "Notes/Winter #1.html", in: root)
        try write("window.marker = 'local';", to: "local.js", in: root)
        try write("body{margin-top:17px}", to: "Notes/style.css", in: root)
        let assets = file.deletingLastPathComponent()
        for name in ["Pixel one.png", "remote.png"] {
            try Self.tinyPNG.write(to: assets.appendingPathComponent(name))
        }
        try FileManager.default.createSymbolicLink(at: assets.appendingPathComponent("alias.png"), withDestinationURL: assets.appendingPathComponent("Pixel one.png"))
        let offline = Mutex<Set<String>>(["remote.png"])
        let cloudRoot = Mutex(false)
        let seen = Mutex<Set<String>>([])
        let drive = ICloudDrive(metadata: { url in
            let pending = offline.withLock { $0.contains(url.lastPathComponent) }
            _ = seen.withLock { $0.insert(url.lastPathComponent) }
            return ICloudMetadata(isUbiquitous: pending || cloudRoot.withLock { $0 }, availability: pending ? .cloudOnly : .local)
        }, startDownload: { _ in XCTFail("An HTML preview must never initiate a download") })
        let (webView, controller) = makePreview(ruleStore: ruleStore)
        defer { controller.invalidate() }
        var finished: URL?
        controller.onDocumentNavigationDidFinish = { url, _ in finished = url }
        await ICloudDrive.$current.withValue(drive) {
            controller.load(documentURL: file, libraryRootURL: root, contentRevision: "first")
            await waitForOut("local,17px,1,0,0", in: webView, "Only local assets should render")
            XCTAssertEqual(finished, file)
            XCTAssertTrue(seen.withLock { $0.contains("remote.png") })
            XCTAssertEqual(webView.url?.scheme, HTMLIsolation.resourceScheme)
            XCTAssertEqual(controller.navigationDecision(in: webView, url: file, isMainFrame: true, download: false, type: .other).policy, .cancel)
            let firstOrigin = webView.url
            cloudRoot.withLock { $0 = true }
            offline.withLock { $0 = ["Pixel one.png"] }
            controller.load(documentURL: file, libraryRootURL: root, contentRevision: "second")
            await waitForOut("local,17px,0,1,0", in: webView, "The previous load must not grant continued access to evicted files")
            XCTAssertNotEqual(firstOrigin?.host, webView.url?.host)
            XCTAssertEqual(controller.navigationDecision(in: webView, url: firstOrigin, isMainFrame: true, download: false, type: .other).policy, .cancel)
            offline.withLock { $0 = [file.lastPathComponent] }
            controller.load(documentURL: file, libraryRootURL: root, contentRevision: "third")
            let failed = await waitUntil { if case .failed = controller.state { true } else { false } }
            XCTAssertTrue(failed, "An evicted page must not fall back to a file load")
        }
    }

    func testPartiallyAvailablePageExplainsBlockedAssetsOncePerLoadWithScriptsOff() async throws {
        let (workspace, ruleStore) = try makeWorkspace("PageLocalAssets")
        defer { try? FileManager.default.removeItem(at: workspace) }
        let root = workspace.appendingPathComponent("Library", isDirectory: true)
        try write("body{margin-top:21px}", to: "site.css", in: root)
        for name in ["pixel", "remote.png", "vendor/chart.png", ".hidden/pixel.png"] {
            let url = try write("", to: name, in: root)
            try Self.tinyPNG.write(to: url)
        }
        let fileURL = root.appendingPathComponent("pixel").absoluteString
        let pages = [
            ("cloud", #"<img src="remote.png">"#, "1,0"),
            ("excluded", #"<img src="vendor/chart.png"><img src=".hidden/pixel.png">"#, "1,0,0"),
            ("absolute", "<img src=\"\(fileURL)\">", "1,0"),
            ("complete", "", "1")
        ]
        let (webView, controller) = makePreview(ruleStore: ruleStore, policy: .disabled)
        defer { controller.invalidate() }
        let drive = ICloudDrive(metadata: { url in
            let remote = url.lastPathComponent == "remote.png"
            return ICloudMetadata(isUbiquitous: remote, availability: remote ? .cloudOnly : .local)
        }, startDownload: { _ in XCTFail("Inspecting an HTML resource must never request its download") })
        var messages: [String] = []
        var finished: URL?
        controller.onBlockedNavigation = { messages.append($0) }
        controller.onDocumentNavigationDidFinish = { url, _ in finished = url }
        for (name, otherImages, widths) in pages {
            let file = try write("""
            <!doctype html><meta charset="utf-8"><link rel="stylesheet" href="site.css">
            <img src="pixel">\(otherImages)<p id="out">static</p>
            <script>document.getElementById("out").textContent="ran"</script>
            """, to: name + ".html", in: root)
            // Exercise both the legacy notification and the reader’s separate author tip.
            var tips: [String] = []
            if name != "cloud" {
                controller.onMissingAssets = { message, detail in
                    messages.append(message)
                    tips.append(detail)
                }
            }
            messages.removeAll()
            _ = ICloudDrive.$current.withValue(drive) { controller.load(documentURL: file, libraryRootURL: root) }
            let loaded = await waitUntil { finished == file && (otherImages.isEmpty || !messages.isEmpty) }
            XCTAssertTrue(loaded, name)
            let check = """
            [document.getElementById("out").textContent, getComputedStyle(document.body).marginTop,
             ...Array.from(document.images, image => image.naturalWidth)].join(",")
            """
            let result = try await webView.evaluateJavaScript(check, in: nil, contentWorld: .defaultClient) as? String
            XCTAssertEqual(result, "static,21px," + widths, name)
            XCTAssertEqual(messages.count, otherImages.isEmpty ? 0 : 1, name)
            XCTAssertTrue(messages.allSatisfy {
                $0 == IsolatedHTMLPreviewController.missingAssetsMessage && !$0.contains(root.path)
            })
            let expectsTip = !otherImages.isEmpty && name != "cloud"
            XCTAssertEqual(tips, expectsTip ? ["Use relative paths, such as images/sky.png."] : [])
        }
    }

    func testDelayedMainRequestCannotFinishWithAnotherRevision() async throws {
        let (root, store) = try makeWorkspace("DelayedHTML")
        defer { try? FileManager.default.removeItem(at: root) }
        let first = "<title>First</title>"
        let second = "<title>Other</title>"
        let file = try write(first, to: "report.html", in: root)
        let (webView, controller) = makePreview(ruleStore: store)
        defer { controller.invalidate() }
        var receipts: [String?] = []
        controller.onDocumentNavigationDidFinish = { _, revision in receipts.append(revision) }
        controller.load(documentURL: file, libraryRootURL: root, contentRevision: DocumentRevisionHasher.sha256Hex(data: Data(first.utf8)))
        // Replace before yielding the main actor to the scheme handler.
        try write(second, to: "report.html", in: root)
        let rejected = await waitUntil { controller.state == .failed(.loadFailed) || !receipts.isEmpty }
        XCTAssertTrue(rejected)
        XCTAssertEqual(controller.state, .failed(.loadFailed))
        XCTAssertTrue(receipts.isEmpty)

        let revision = DocumentRevisionHasher.sha256Hex(data: Data(second.utf8))
        controller.load(documentURL: file, libraryRootURL: root, contentRevision: revision)
        let finished = await waitUntil { !receipts.isEmpty }
        XCTAssertTrue(finished)
        XCTAssertEqual(receipts, [revision])
        XCTAssertEqual(webView.title, "Other")
    }

    func testRootCombiningMarkPathsAndVerifiedResponseBytes() throws {
        let (root, _) = try makeWorkspace("CombiningHTML")
        defer { try? FileManager.default.removeItem(at: root) }
        let html = Data("<p>first</p>".utf8)
        let file = try write(String(decoding: html, as: UTF8.self), to: "\u{301}index.html", in: root)
        try write("plain", to: "Sky.png", in: root)
        try write("marked", to: "\u{301}Sky.png", in: root)
        let target = try XCTUnwrap(IsolatedHTMLLoadTarget(documentURL: file, libraryRootURL: root))
        let page = try XCTUnwrap(LocalHTMLPage(target: target, library: nil, drive: .current, contentRevision: DocumentRevisionHasher.sha256Hex(data: html)))
        let response = try XCTUnwrap(page.open(URLRequest(url: page.url)))
        try Data("<p>other</p>".utf8).write(to: file)
        XCTAssertEqual(try response.read(response.body), html)
        XCTAssertNil(page.open(URLRequest(url: page.url)))
        for (path, text) in [("/Sky.png", "plain"), ("/%CC%81Sky.png", "marked")] {
            let url = try XCTUnwrap(URL(string: path, relativeTo: page.url)?.absoluteURL)
            let image = try XCTUnwrap(page.open(URLRequest(url: url)))
            XCTAssertEqual(try image.read(image.body), Data(text.utf8))
        }
    }

    func testLocalHTMLAssetsServeBoundedMediaRangesAndEmptyStylesheets() throws {
        let (workspace, _) = try makeWorkspace("LocalPageAssets")
        defer { try? FileManager.default.removeItem(at: workspace) }
        let root = workspace.appendingPathComponent("Library", isDirectory: true)
        let file = try write("<video src='clip.mp4'></video>", to: "index.html", in: root)
        try write("", to: "empty.css", in: root)
        try write("0123456789", to: "clip.mp4", in: root)
        try write("Private", to: "note.md", in: root)
        try write("Private", to: "credentials", in: root)
        try write("window.ready = true", to: "saved.js.download", in: root)
        try write("Hidden", to: "images/pixel.png", in: root)
        let target = try XCTUnwrap(IsolatedHTMLLoadTarget(documentURL: file, libraryRootURL: root))
        let page = try XCTUnwrap(LocalHTMLPage(target: target, library: nil, drive: .current))
        func request(_ path: String) throws -> URLRequest {
            try URLRequest(url: XCTUnwrap(URL(string: path, relativeTo: page.url)?.absoluteURL))
        }
        let empty = try XCTUnwrap(page.open(request("empty.css")))
        XCTAssertEqual(empty.response.mimeType, "text/css")
        XCTAssertEqual(empty.response.expectedContentLength, 0)
        XCTAssertEqual(try empty.read(empty.body), Data())
        XCTAssertEqual(try page.open(request("saved.js.download"))?.response.mimeType, "text/javascript")
        for path in ["note.md", "credentials", "images%2Fpixel.png", "//another-host/clip.mp4", "file:///clip.mp4"] {
            XCTAssertNil(try page.open(request(path)), path)
        }
        var media = try request("clip.mp4")
        media.setValue("bytes=2-5", forHTTPHeaderField: "Range")
        let result = try XCTUnwrap(page.open(media))
        XCTAssertEqual(result.response.statusCode, 206)
        XCTAssertEqual(result.response.mimeType, "video/mp4")
        XCTAssertEqual(result.response.value(forHTTPHeaderField: "Content-Range"), "bytes 2-5/10")
        XCTAssertEqual(try result.read(result.body), Data("2345".utf8))
        XCTAssertThrowsError(try result.read(9..<11))
        media.httpMethod = "HEAD"
        let head = try XCTUnwrap(page.open(media))
        XCTAssertEqual(head.response.expectedContentLength, 4)
        XCTAssertTrue(head.body.isEmpty)
        media.httpMethod = "POST"
        XCTAssertNil(page.open(media))
        XCTAssertEqual(LocalHTMLResponse.byteRange("bytes=-2", length: 10), 8..<10)
        XCTAssertEqual(LocalHTMLResponse.byteRange("bytes=2-", length: 10), 2..<10)
        XCTAssertEqual(LocalHTMLResponse.byteRange("bytes=3-\(Int.max)", length: 10), 3..<10)
        for head in ["bytes=1-0", "bytes=-0", "bytes=10-", "bytes=0-1,3-4", "bytes=0-\(Int.max)0", "bytes=+1-2", "bytes=-"] {
            XCTAssertNil(LocalHTMLResponse.byteRange(head, length: 10), head)
        }
    }

    func testLocalVideoMetadataSurvivesGuardedLoadingAndNavigation() async throws {
        let (workspace, ruleStore) = try makeWorkspace("LocalVideo")
        defer { try? FileManager.default.removeItem(at: workspace) }
        let root = workspace.appendingPathComponent("Library", isDirectory: true)
        let file = try write("<video id='movie' muted preload='metadata' src='Lagoon.mp4'></video>", to: "video.html", in: root)
        let next = try write("<p id='out'>next</p>", to: "next.html", in: root)
        let demo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("demo/media/Neon-Ink-Lagoon.mp4")
        try FileManager.default.copyItem(at: demo, to: root.appendingPathComponent("Lagoon.mp4"))
        let (webView, controller) = makePreview(ruleStore: ruleStore, policy: .disabled)
        let window = NSWindow(contentRect: webView.frame, styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = webView
        defer {
            controller.invalidate()
            window.contentView = nil
            window.close()
        }
        controller.load(documentURL: file, libraryRootURL: root)
        let ready = await waitUntil {
            let check = "document.getElementById('movie')?.videoWidth > 0"
            return await (try? webView.evaluateJavaScript(check, in: nil, contentWorld: .defaultClient) as? Bool) == true
        }
        XCTAssertTrue(ready)
        if ready {
            _ = try await webView.evaluateJavaScript("document.getElementById('movie').currentTime = 1", in: nil, contentWorld: .defaultClient)
        }
        controller.load(documentURL: next, libraryRootURL: root)
        await waitForOut("next", in: webView, "Navigating during a seek must stop the old media request.")
    }

    func testLocalAssetCancellationStopsBeforeTheNextWebKitCallback() async throws {
        final class Request: NSObject, WKURLSchemeTask {
            let request: URLRequest
            var onChunk: (() -> Void)?
            var events: [String] = []
            init(url: URL) { self.request = URLRequest(url: url) }
            func didReceive(_ response: URLResponse) { events.append("response") }
            func didReceive(_ data: Data) {
                events.append("chunk")
                onChunk?()
            }

            func didFinish() { events.append("finish") }
            func didFailWithError(_ error: Error) { events.append("fail") }
        }

        let (workspace, _) = try makeWorkspace("CancelHTMLAsset")
        defer { try? FileManager.default.removeItem(at: workspace) }
        let root = workspace.appendingPathComponent("Library", isDirectory: true)
        let file = try write("<video src='clip.mp4'></video>", to: "index.html", in: root)
        try Data(repeating: 0, count: 1024 * 1024).write(to: root.appendingPathComponent("clip.mp4"))
        let target = try XCTUnwrap(IsolatedHTMLLoadTarget(documentURL: file, libraryRootURL: root))
        let page = try XCTUnwrap(LocalHTMLPage(target: target, library: nil, drive: .current))
        let handler = LocalHTMLResources()
        handler.page = page
        let webView = WKWebView()
        let asset = try XCTUnwrap(URL(string: "clip.mp4", relativeTo: page.url)?.absoluteURL)
        let early = Request(url: asset)
        handler.webView(webView, start: early)
        handler.webView(webView, stop: early)
        let middle = Request(url: asset)
        middle.onChunk = { [weak middle] in
            if let middle { handler.webView(webView, stop: middle) }
        }
        handler.webView(webView, start: middle)
        let stopped = await waitUntil { middle.events.contains("chunk") }
        XCTAssertTrue(stopped)
        let complete = Request(url: asset)
        handler.webView(webView, start: complete)
        let finished = await waitUntil { complete.events.last == "finish" }
        XCTAssertTrue(finished)
        XCTAssertGreaterThan(complete.events.count(where: { $0 == "chunk" }), 1)
        XCTAssertTrue(early.events.isEmpty)
        XCTAssertEqual(middle.events, ["response", "chunk"])
    }

    func testLocalAssetsStayConfinedAcrossRootsAndSymlinksFailClosed() async throws {
        let (workspace, ruleStore) = try makeWorkspace("HTMLPolicyConfinement")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libraryA = workspace.appendingPathComponent("LibraryA", isDirectory: true)
        let libraryB = workspace.appendingPathComponent("LibraryB", isDirectory: true)
        let outsideDir = workspace.appendingPathComponent("Outside", isDirectory: true)

        let localAJS = try write("window.__inRootOK = true;", to: "assets/local.js", in: libraryA)
        let pixelA = libraryA.appendingPathComponent("assets/pixel.png")
        try Self.tinyPNG.write(to: pixelA, options: .atomic)
        try write("window.__inRootB = true;", to: "assets/local-b.js", in: libraryB)
        let pixelB = libraryB.appendingPathComponent("assets/pixel-b.png")
        try Self.tinyPNG.write(to: pixelB, options: .atomic)
        let outsideJS = try write("window.__outsideLeaked = true;", to: "secret.js", in: outsideDir)
        let outsideDoc = try write("<html><body>Outside Secret</body></html>", to: "secret.html", in: outsideDir)
        try FileManager.default.createSymbolicLink(at: libraryA.appendingPathComponent("assets/escape.js"), withDestinationURL: outsideJS)
        try FileManager.default.createSymbolicLink(at: libraryB.appendingPathComponent("assets/symlink-to-a.js"), withDestinationURL: localAJS)
        try FileManager.default.createSymbolicLink(at: libraryB.appendingPathComponent("assets/symlink-to-a.png"), withDestinationURL: pixelA)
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
            <!doctype html><meta charset="utf-8">
            <script src="assets/local-b.js"></script>
            <script src="../LibraryA/assets/local.js"></script>
            <script src="assets/symlink-to-a.js"></script>
            <script src="..%2FLibraryA/assets/local.js"></script>
            <img id="imgB" src="assets/pixel-b.png">
            <img id="symImg" src="assets/symlink-to-a.png">
            <img id="encImg" src="..%2FLibraryA/assets/pixel.png">
            <p id="out">pending</p>
            <script>
              const imgB = document.getElementById('imgB');
              const symImg = document.getElementById('symImg');
              const encImg = document.getElementById('encImg');
              const imgs = [imgB, symImg, encImg];
              let reported = false;
              const check = () => {
                if (reported || !imgs.every(i => i.complete)) return;
                reported = true;
                document.getElementById('out').textContent = 'localB=' + (window.__inRootB === true)
                  + ';imgB=' + (imgB.naturalWidth === 1)
                  + ';leakedJS=' + (window.__inRootOK === true)
                  + ';symImg=' + (symImg.naturalWidth > 0)
                  + ';encImg=' + (encImg.naturalWidth > 0);
              };
              for (const img of imgs) { img.onload = check; img.onerror = check; }
              window.addEventListener('load', check);
              check();
            </script>
            """,
            to: "report-b.html", in: libraryB
        )

        var compileCount = 0
        var compiledRulePayloads: [String] = []
        let baseCompiler = HTMLIsolation.makeContentRuleCompiler(storeProvider: { ruleStore })
        let (webViewA, controller) = makePreview(
            id: "neonink-policy-confinement",
            ruleCompiler: { id, json, done in
                compileCount += 1
                compiledRulePayloads.append(json)
                baseCompiler(id, json, done)
            }
        )
        defer { controller.invalidate() }

        controller.load(documentURL: reportA, libraryRootURL: libraryA, contentRevision: "rev-a")
        await waitForOut("local=true;img=true;leaked=false", in: webViewA, "In-root assets must load; outside/symlink scripts stay blocked.")
        XCTAssertEqual(compileCount, 1)
        let firstPayload = try XCTUnwrap(compiledRulePayloads.last)
        XCTAssertFalse(firstPayload.contains(#""^file:///""#), "Per-root rules must never allow unscoped file:/// URLs.")
        XCTAssertTrue(firstPayload.contains("%2f"), "Per-root rules must defend against percent-encoded slash traversal.")
        XCTAssertTrue(firstPayload.contains("%2e%2e"), "Per-root rules must defend against percent-encoded dot traversal.")

        // Reusing a WKWebView bound to LibraryA for LibraryB must fail closed instead of carrying over read grants.
        controller.load(documentURL: reportB, libraryRootURL: libraryB, contentRevision: "rev-b")
        XCTAssertEqual(controller.state, .failed(.webViewBoundToDifferentRoot))
        XCTAssertFalse(controller.hasInstalledContentRules)
        XCTAssertEqual(compileCount, 1, "Cross-root reuse on the same WKWebView must fail before compiling rules.")
        let failureMessage = IsolatedHTMLPreviewFailure.webViewBoundToDifferentRoot.message
        XCTAssertTrue(failureMessage.contains("Reopen"))
        let crossRootUnloaded = await waitUntil { webViewA.url?.absoluteString.lowercased() == "about:blank" }
        XCTAssertTrue(crossRootUnloaded, "Cross-root failure must unload the prior page to about:blank.")

        controller.retry()
        XCTAssertEqual(controller.state, .failed(.webViewBoundToDifferentRoot))
        XCTAssertEqual(compileCount, 1, "Retrying on the same bound WKWebView must remain fail-closed.")

        // Retrying with a fresh WKWebView and non-persistent configuration loads LibraryB while keeping LibraryA inaccessible.
        let freshConfigB = HTMLIsolation.makeIsolatedWebViewConfiguration(javaScriptPolicy: .enabled)
        XCTAssertFalse(freshConfigB.websiteDataStore.isPersistent)
        let webViewB = WKWebView(frame: CGRect(x: 0, y: 0, width: 640, height: 480), configuration: freshConfigB)
        controller.attach(webView: webViewB)
        controller.load(documentURL: reportB, libraryRootURL: libraryB, contentRevision: "rev-b")
        await waitForOut(
            "localB=true;imgB=true;leakedJS=false;symImg=false;encImg=false",
            in: webViewB,
            "Fresh WKWebView for LibraryB must load in-root assets while blocking relative, symlink, and percent-encoded access to LibraryA."
        )
        XCTAssertEqual(compileCount, 2)

        controller.load(documentURL: symlinkDoc, libraryRootURL: libraryA, contentRevision: "rev-escape")
        XCTAssertEqual(controller.state, .failed(.documentOutsideAllowedRoot))
        let unloaded = await waitUntil { webViewB.url?.absoluteString.lowercased() == "about:blank" }
        XCTAssertTrue(unloaded, "Failing closed after an active page must unload it to about:blank.")

        controller.load(documentURL: libraryA, libraryRootURL: libraryA, contentRevision: "rev-dir")
        XCTAssertEqual(controller.state, .failed(.documentOutsideAllowedRoot))
    }

    /// Lists every asset that loads. The foreign folder must exist, or isolation would pass on a missing file.
    private func writeAssetReport(_ name: String, tag: String, foreignFolder: String, in root: URL) throws -> URL {
        let foreignAsset = root.deletingLastPathComponent().appendingPathComponent("\(foreignFolder)/asset.js")
        XCTAssertTrue(FileManager.default.fileExists(atPath: foreignAsset.path))
        return try write(
            """
            <!doctype html><p id="out"></p><script>window.loaded = [];</script>
            <script src="asset.js"></script><script src="../\(foreignFolder)/asset.js"></script>
            <script>document.getElementById("out").textContent = window.loaded.join(",") + "|\(tag)";</script>
            """,
            to: name, in: root
        )
    }

    func testReattachingRetiredWebViewReplacesItsPreviousLibraryRules() async throws {
        let (workspace, rules) = try makeWorkspace("HTMLReattach")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let rootA = workspace.appendingPathComponent("A", isDirectory: true)
        let rootB = workspace.appendingPathComponent("B", isDirectory: true)
        try write("window.loaded.push('A');", to: "asset.js", in: rootA)
        try write("window.loaded.push('B');", to: "asset.js", in: rootB)

        let reportA1 = try writeAssetReport("report-1.html", tag: "1", foreignFolder: "B", in: rootA)
        let reportA2 = try writeAssetReport("report-2.html", tag: "2", foreignFolder: "B", in: rootA)
        let reportB = try writeAssetReport("report.html", tag: "B", foreignFolder: "A", in: rootB)

        let (webView, controller) = makePreview(ruleStore: rules)
        defer { controller.invalidate() }

        // Same-root reattachment across invalidate() must replace rules cleanly and succeed.
        for (report, expected) in [(reportA1, "A|1"), (reportA2, "A|2")] {
            controller.attach(webView: webView)
            controller.load(documentURL: report, libraryRootURL: rootA)
            await waitForOut(expected, in: webView, "Same-root reattachment must succeed with only root A assets allowed.")
            controller.invalidate()
            let unloaded = await waitUntil { webView.url?.absoluteString == "about:blank" }
            XCTAssertTrue(unloaded)
        }

        // Reattaching the same retired WKWebView to a brand-new controller for the same root still succeeds.
        let secondController = IsolatedHTMLPreviewController(
            ruleCompiler: HTMLIsolation.makeContentRuleCompiler(storeProvider: { rules }),
            javaScriptPolicy: .enabled
        )
        defer { secondController.invalidate() }
        secondController.attach(webView: webView)
        secondController.load(documentURL: reportA1, libraryRootURL: rootA)
        await waitForOut("A|1", in: webView, "New controller reattached to retired WKWebView for the same root must succeed.")
        secondController.invalidate()
        let unloadedAgain = await waitUntil { webView.url?.absoluteString == "about:blank" }
        XCTAssertTrue(unloadedAgain)

        // Reattaching that retired WKWebView to any controller for a different root must fail closed.
        let crossRootController = IsolatedHTMLPreviewController(
            ruleCompiler: HTMLIsolation.makeContentRuleCompiler(storeProvider: { rules }),
            javaScriptPolicy: .enabled
        )
        defer { crossRootController.invalidate() }
        crossRootController.attach(webView: webView)
        crossRootController.load(documentURL: reportB, libraryRootURL: rootB)
        XCTAssertEqual(crossRootController.state, .failed(.webViewBoundToDifferentRoot))
        XCTAssertFalse(crossRootController.hasInstalledContentRules)

        // A second WKWebView sharing the bound userContentController must also fail closed for a different root.
        let sharedControllerView = WKWebView(frame: CGRect(x: 0, y: 0, width: 640, height: 480), configuration: webView.configuration)
        crossRootController.attach(webView: sharedControllerView)
        crossRootController.load(documentURL: reportB, libraryRootURL: rootB)
        XCTAssertEqual(crossRootController.state, .failed(.webViewBoundToDifferentRoot))
        XCTAssertFalse(crossRootController.hasInstalledContentRules)
    }

    func testPersistedPerRootRuleListsCleanUpWithoutDisturbingInUseRulesOrOtherClients() async throws {
        let (workspace, ruleStore) = try makeWorkspace("HTMLRuleCleanup")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let foreignIdentifier = "com.example.other-client.rule-list"
        let foreignRuleJSON = #"[{"trigger":{"url-filter":"^https://example\\.com/"},"action":{"type":"block"}}]"#
        _ = try await ruleStore.compileContentRuleList(
            forIdentifier: foreignIdentifier,
            encodedContentRuleList: foreignRuleJSON
        )
        let initialIdentifiers = await ruleStore.availableIdentifiers() ?? []
        XCTAssertEqual(initialIdentifiers, [foreignIdentifier])

        let libraryA = workspace.appendingPathComponent("LibraryA", isDirectory: true)
        let libraryB = workspace.appendingPathComponent("LibraryB", isDirectory: true)
        try write("window.loaded.push('A');", to: "asset.js", in: libraryA)
        try write("window.loaded.push('B');", to: "asset.js", in: libraryB)

        let reportA1 = try writeAssetReport("report-a1.html", tag: "A1", foreignFolder: "LibraryB", in: libraryA)
        let reportA2 = try writeAssetReport("report-a2.html", tag: "A2", foreignFolder: "LibraryB", in: libraryA)
        let reportB = try writeAssetReport("report-b.html", tag: "B1", foreignFolder: "LibraryA", in: libraryB)

        var compileCountA = 0
        let baseCompiler = HTMLIsolation.makeContentRuleCompiler(storeProvider: { ruleStore })
        let (webViewA, controllerA) = makePreview(
            id: "neonink-cleanup-a",
            ruleCompiler: { id, json, done in
                compileCountA += 1
                baseCompiler(id, json, done)
            }
        )
        let (webViewB, controllerB) = makePreview(id: "neonink-cleanup-b", ruleStore: ruleStore)
        let (staleView, staleController) = makePreview(id: "neonink-cleanup-stale", ruleStore: ruleStore)
        defer {
            controllerA.invalidate()
            controllerB.invalidate()
            staleController.invalidate()
        }

        // Launch concurrent compilations plus an immediately invalidated (stale) compilation on the shared store.
        controllerA.load(documentURL: reportA1, libraryRootURL: libraryA, contentRevision: "rev-a1")
        controllerB.load(documentURL: reportB, libraryRootURL: libraryB, contentRevision: "rev-b1")
        staleController.load(documentURL: reportA1, libraryRootURL: libraryA, contentRevision: "rev-stale")
        staleController.invalidate()
        withExtendedLifetime(staleView) {}

        await waitForOut("A|A1", in: webViewA, "Concurrent preview A must load with root-A rules intact.")
        await waitForOut("B|B1", in: webViewB, "Concurrent preview B must load with root-B rules intact.")
        XCTAssertEqual(compileCountA, 1)

        // All NeonInk persisted rule lists (active and stale) must be removed while the foreign client's list remains.
        let cleanedUp = await waitUntil {
            let identifiers = await ruleStore.availableIdentifiers() ?? []
            return identifiers == [foreignIdentifier]
        }
        let remainingIdentifiers = await ruleStore.availableIdentifiers() ?? []
        XCTAssertTrue(cleanedUp, "Expected only foreign rule list to remain in store, found: \(remainingIdentifiers)")

        // In-use rules on preview A must remain active across same-root navigation without recompiling.
        controllerA.load(documentURL: reportA2, libraryRootURL: libraryA, contentRevision: "rev-a2")
        await waitForOut("A|A2", in: webViewA, "In-use rules must stay active after store cleanup.")
        XCTAssertEqual(compileCountA, 1, "Same-root load must reuse the already-installed in-memory rule list.")
    }

    func testSubframesPopupsDownloadsDialogsNavigationPolicyAndProcessTermination() async throws {
        let (workspace, ruleStore) = try makeWorkspace("HTMLPolicyRestrictions")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libraryRoot = workspace.appendingPathComponent("Library", isDirectory: true)
        try write(
            "<html><body>SIBLING_SECRET<script>window.parent.__siblingLeaked = true;</script></body></html>",
            to: "sibling.html", in: libraryRoot
        )
        let reportURL = try write(
            """
            <!doctype html><meta charset="utf-8"><iframe id="frame" src="sibling.html"></iframe>
            <a id="dl" download="leak.txt" href="data:text/plain,hello">Download</a>
            <a id="dl-local" download="leak.html" href="sibling.html">Download Local</a>
            <a id="popup-link" target="_blank" href="https://example.com/secret?token=TOPSECRET">Popup</a>
            <p id="out">pending</p><script>
              const c = confirm('no'), p = prompt('no', 'default'); alert('no');
              const popup = window.open('https://example.com/secret?token=TOPSECRET');
              document.getElementById('out').textContent = 'confirm=' + c + ';prompt=' + (p === null) + ';popup=' + (popup === null);
            </script>
            """,
            to: "restricted.html", in: libraryRoot
        )

        let (webView, controller) = makePreview(id: "neonink-policy-restrictions", ruleStore: ruleStore)
        defer { controller.invalidate() }

        var blockedMessages: [String] = []
        var finishedDocument = false
        controller.onBlockedNavigation = { blockedMessages.append($0) }
        controller.onDocumentNavigationDidFinish = { url, _ in
            if url == reportURL { finishedDocument = true }
        }
        controller.load(documentURL: reportURL, libraryRootURL: libraryRoot, contentRevision: "rev-r1")

        await waitForOut("confirm=false;prompt=true;popup=true", in: webView, "Dialogs and popups must be suppressed.")
        let finished = await waitUntil { finishedDocument }
        XCTAssertTrue(finished, "Main document must finish loading while subframes are blocked.")
        let sawIframeBlock = await waitUntil {
            blockedMessages.contains("Blocked navigation in isolated HTML preview.")
        }
        XCTAssertTrue(sawIframeBlock, "Same-root sibling iframe must be blocked by the main-frame check.")

        let iframeInspectionJSON = try await webView.evaluateJavaScript(
            """
            (() => {
              const f = document.getElementById('frame');
              let text = '';
              let href = '';
              try { text = f?.contentDocument?.body?.textContent ?? ''; } catch (_) {}
              try { href = f?.contentWindow?.location?.href ?? ''; } catch (_) {}
              return JSON.stringify({ leaked: window.__siblingLeaked === true, text, href });
            })()
            """,
            in: nil,
            contentWorld: .defaultClient
        ) as? String
        let iframeData = try XCTUnwrap(iframeInspectionJSON?.data(using: .utf8))
        let iframeState = try XCTUnwrap(JSONSerialization.jsonObject(with: iframeData) as? [String: Any])
        XCTAssertEqual(iframeState["leaked"] as? Bool, false, "Blocked iframe script must never run.")
        let iframeText = iframeState["text"] as? String ?? ""
        let iframeHref = iframeState["href"] as? String ?? ""
        XCTAssertFalse(iframeText.contains("SIBLING_SECRET"), "Same-root iframe must not load sibling content.")
        XCTAssertTrue(iframeText.isEmpty, "Blocked iframe contentDocument body must stay empty.")
        XCTAssertFalse(iframeHref.contains("sibling.html"), "Blocked iframe must not navigate to sibling.html.")

        blockedMessages.removeAll()
        _ = try? await webView.evaluateJavaScript(
            "document.getElementById('popup-link').click()",
            in: nil,
            contentWorld: .defaultClient
        )
        let sawPopupBlock = await waitUntil { !blockedMessages.isEmpty }
        XCTAssertTrue(sawPopupBlock, "Target=_blank popup link must be blocked.")
        for message in blockedMessages {
            XCTAssertFalse(
                message.contains("TOPSECRET") || message.contains("example.com") || message.contains(libraryRoot.path),
                "Blocked banner leaked sensitive details: \(message)"
            )
        }

        // Each link must explain its own block.
        for link in ["dl-local", "dl"] {
            blockedMessages.removeAll()
            _ = try? await webView.evaluateJavaScript(
                "document.getElementById('\(link)').click();",
                in: nil,
                contentWorld: .defaultClient
            )
            let sawDownloadBlock = await waitUntil { !blockedMessages.isEmpty }
            XCTAssertTrue(sawDownloadBlock, "Download anchor '\(link)' must be blocked and reported.")
            try? await Task.sleep(for: .milliseconds(100))
            XCTAssertFalse(
                blockedMessages.contains("Blocked file destination in isolated HTML preview."),
                "No download may reach the delegate's destination callback."
            )
            for message in blockedMessages {
                XCTAssertFalse(
                    message.contains("TOPSECRET") || message.contains("example.com") || message.contains(libraryRoot.path),
                    "Blocked banner leaked sensitive details: \(message)"
                )
            }
        }

        func decide(_ url: URL?, mainFrame: Bool = true, download: Bool = false, type: WKNavigationType = .other)
            -> (policy: WKNavigationActionPolicy, allowsJavaScript: Bool) {
            controller.navigationDecision(in: webView, url: url, isMainFrame: mainFrame, download: download, type: type)
        }

        // Reports arrive asynchronously, so check this one before any other decision can queue its own.
        blockedMessages.removeAll()
        XCTAssertEqual(decide(URL(string: "data:text/plain,hello"), download: true).policy, .cancel)
        let reportedDataDownload = await waitUntil { !blockedMessages.isEmpty }
        XCTAssertTrue(reportedDataDownload, "A blocked data: download must be reported.")

        let page = try XCTUnwrap(webView.url)
        XCTAssertEqual(page.scheme, HTMLIsolation.resourceScheme)
        XCTAssertEqual(decide(reportURL).policy, .cancel)
        let fragment = try XCTUnwrap(URL(string: page.absoluteString + "#section-2"))
        let allowed = decide(fragment, type: .linkActivated)
        XCTAssertEqual(allowed.policy, .allow)
        XCTAssertTrue(allowed.allowsJavaScript)
        let blank = decide(URL(string: "about:blank"))
        XCTAssertEqual(blank.policy, .allow)
        XCTAssertFalse(blank.allowsJavaScript, "about:blank must keep JS disabled.")
        XCTAssertEqual(decide(nil).policy, .cancel)
        XCTAssertEqual(decide(page, mainFrame: false).policy, .cancel)
        XCTAssertEqual(decide(page, download: true).policy, .cancel)
        for blockedType: WKNavigationType in [.backForward, .formSubmitted, .formResubmitted] {
            XCTAssertEqual(decide(page, type: blockedType).policy, .cancel)
        }

        controller.webViewWebContentProcessDidTerminate(webView)
        XCTAssertEqual(controller.state, .failed(.webContentProcessTerminated))
    }

    func testLinkPreviewsDisabledAndContextMenuStripsExternalLinkAndDownloadActions() throws {
        let webView = IsolatedHTMLWebView(
            frame: CGRect(x: 0, y: 0, width: 640, height: 480),
            configuration: HTMLIsolation.makeIsolatedWebViewConfiguration()
        )
        XCTAssertFalse(webView.allowsLinkPreview)
        XCTAssertFalse(webView.allowsBackForwardNavigationGestures)
        webView.allowsLinkPreview = true
        XCTAssertFalse(webView.allowsLinkPreview, "IsolatedHTMLWebView must keep link previews disabled.")

        let event = try XCTUnwrap(NSEvent.mouseEvent(
            with: .rightMouseDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
            context: nil, eventNumber: 0, clickCount: 1, pressure: 1
        ))
        let menu = NSMenu()
        for name in ["OpenLink", "DownloadLinkedFile", "CopyLink", "DownloadImage", "DownloadMedia",
                     "InspectElement", "SearchWeb", "PreviewLink", "Copy", "SelectAll"] {
            let item = menu.addItem(withTitle: name, action: nil, keyEquivalent: "")
            item.identifier = NSUserInterfaceItemIdentifier("WKMenuItemIdentifier" + name)
        }
        menu.addItem(.separator())
        menu.addItem(withTitle: "Copy Selection", action: #selector(NSText.copy(_:)), keyEquivalent: "")
        menu.addItem(withTitle: "Select All", action: #selector(NSResponder.selectAll(_:)), keyEquivalent: "")
        menu.addItem(withTitle: "Unknown", action: #selector(NSObject.copy), keyEquivalent: "")
        menu.addItem(withTitle: "Share", action: #selector(NSText.copy(_:)), keyEquivalent: "").submenu = NSMenu()

        webView.willOpenMenu(menu, with: event)
        XCTAssertFalse(menu.allowsContextMenuPlugIns)
        XCTAssertFalse(menu.automaticallyInsertsWritingToolsItems)
        XCTAssertEqual(menu.items.map(\.title), ["Copy", "SelectAll", "Copy Selection", "Select All"])
    }

    func testInvalidFinalURLFailsTheMatchingNavigationAndAllowsRetry() async throws {
        final class FinalURLWebView: WKWebView {
            var finalURL: URL?
            override var url: URL? { finalURL ?? super.url }
        }
        let (workspace, ruleStore) = try makeWorkspace("InvalidFinalURL")
        defer { try? FileManager.default.removeItem(at: workspace) }
        let root = workspace.appendingPathComponent("Library", isDirectory: true)
        let file = try write("<p>Ready</p>", to: "page.html", in: root)
        // Produce real navigation identities without racing the manually delivered callbacks.
        let tokenSource = WKWebView(frame: .zero, configuration: HTMLIsolation.makeIsolatedWebViewConfiguration())
        var submittedNavigation: WKNavigation?
        let webView = FinalURLWebView(frame: .zero, configuration: HTMLIsolation.makeIsolatedWebViewConfiguration())
        let controller = IsolatedHTMLPreviewController(
            ruleCompiler: HTMLIsolation.makeContentRuleCompiler(storeProvider: { ruleStore }),
            navigationLoadHandler: { _, url, _ in
                submittedNavigation = tokenSource.loadHTMLString("<p>Ready</p>", baseURL: url)
                return submittedNavigation
            }
        )
        controller.attach(webView: webView)
        defer { controller.invalidate() }
        var failures = 0
        var finished: [URL] = []
        controller.onNavigationDidFail = { _ in failures += 1 }
        controller.onDocumentNavigationDidFinish = { url, _ in finished.append(url) }
        controller.load(documentURL: file, libraryRootURL: root)
        let submitted = await waitUntil { controller.state == .loaded(file) }
        XCTAssertTrue(submitted)
        webView.finalURL = file.appending(queryItems: [URLQueryItem(name: "tab", value: "2")])
        let first = try XCTUnwrap(submittedNavigation)
        controller.webView(webView, didFinish: first)
        XCTAssertEqual(controller.state, .failed(.loadFailed))
        XCTAssertEqual(failures, 1)
        XCTAssertTrue(finished.isEmpty)
        // Retry immediately, before WebKit can finish unloading the rejected page.
        controller.retry()
        XCTAssertEqual(controller.state, .preparing)
        let reload = controller.navigationDecision(in: webView, url: file, isMainFrame: true, download: false, type: .reload)
        XCTAssertEqual(reload.policy, .cancel)
        let resubmitted = await waitUntil { controller.state == .loaded(file) }
        XCTAssertTrue(resubmitted)
        webView.finalURL = file
        let retry = try XCTUnwrap(submittedNavigation)
        XCTAssertFalse(first === retry)
        for stale in [nil, first] {
            controller.webView(webView, didFinish: stale)
            controller.webView(webView, didFail: stale, withError: URLError(.cancelled))
            controller.webView(webView, didFailProvisionalNavigation: stale, withError: URLError(.cancelled))
        }
        XCTAssertTrue(finished.isEmpty)
        XCTAssertEqual(failures, 1)
        controller.webView(webView, didFinish: retry)
        XCTAssertEqual(finished, [file])
        XCTAssertEqual(controller.state, .loaded(file))
    }

    func testRecoveryRevalidatesOnlyTheLatestQueuedReportAfterTeardown() async throws {
        let (workspace, ruleStore) = try makeWorkspace("QueuedReport")
        defer { try? FileManager.default.removeItem(at: workspace) }
        let root = workspace.appendingPathComponent("Library", isDirectory: true)
        let first = try write("<p id='out'>first</p>", to: "first.html", in: root)
        let next = try write("<p>next</p>", to: "next.html", in: root)
        let outside = try write("<p>outside</p>", to: "outside.html", in: workspace)
        var submitted: [URL] = []
        let (webView, controller) = makePreview(ruleStore: ruleStore, navigationLoadHandler: { view, file, library in
            submitted.append(file)
            return view.loadFileURL(file, allowingReadAccessTo: library)
        })
        defer { controller.invalidate() }
        controller.load(documentURL: first, libraryRootURL: root)
        await waitForOut("first", in: webView, "Initial report must load.")

        controller.load(documentURL: outside, libraryRootURL: root)
        XCTAssertEqual(controller.state, .failed(.documentOutsideAllowedRoot))
        controller.load(documentURL: first, libraryRootURL: root)
        controller.load(documentURL: next, libraryRootURL: root)
        XCTAssertEqual(controller.state, .preparing)
        try FileManager.default.removeItem(at: next)
        try FileManager.default.createSymbolicLink(at: next, withDestinationURL: outside)

        let rejected = await waitUntil { controller.state == .failed(.documentOutsideAllowedRoot) }
        XCTAssertTrue(rejected)
        XCTAssertEqual(submitted, [first])
    }

    func testRefusedComparisonNavigationFailsImmediatelyAndRetriesInMemory() async throws {
        let (workspace, ruleStore) = try makeWorkspace("RefusedComparison")
        defer { try? FileManager.default.removeItem(at: workspace) }
        let file = workspace.appendingPathComponent("revision.html")
        var attempts = 0
        let (webView, controller) = makePreview(ruleStore: ruleStore, navigationLoadHandler: { view, url, _ in
            attempts += 1
            guard attempts > 1 else { return nil }
            return view.loadHTMLString("<p>Revision</p>", baseURL: url)
        })
        defer { controller.invalidate() }
        var failures = 0
        var finished: [String?] = []
        var states: [IsolatedHTMLPreviewState] = []
        controller.onStateChange = { states.append($0) }
        controller.onNavigationDidFail = { _ in failures += 1 }
        controller.onDocumentNavigationDidFinish = { url, revision in
            XCTAssertEqual(url, file)
            finished.append(revision)
        }
        controller.load(documentURL: file, libraryRootURL: workspace, contentRevision: "prior")
        let failed = await waitUntil { controller.state == .failed(.loadFailed) }
        XCTAssertTrue(failed)
        XCTAssertFalse(states.contains(.loaded(file)))
        XCTAssertEqual(failures, 1)
        XCTAssertTrue(finished.isEmpty)
        controller.retry()
        let recovered = await waitUntil { !finished.isEmpty }
        XCTAssertTrue(recovered)
        XCTAssertEqual(finished, ["prior"])
        XCTAssertEqual(attempts, 2)
        XCTAssertEqual(failures, 1)
        XCTAssertEqual(controller.state, .loaded(file))
        XCTAssertEqual(webView.url, file)
    }

    func testRefusedFileNavigationFailsWithoutWaitingForADelegateCallbackAndCanRetry() async throws {
        final class RefusingWebView: WKWebView {
            var refuseNextLoad = true

            override func load(_ request: URLRequest) -> WKNavigation? {
                if refuseNextLoad {
                    refuseNextLoad = false
                    return nil
                }
                return super.load(request)
            }
        }

        let (workspace, ruleStore) = try makeWorkspace("RefusedHTMLNavigation")
        defer { try? FileManager.default.removeItem(at: workspace) }
        let root = workspace.appendingPathComponent("Library", isDirectory: true)
        let file = try write("<p>Ready</p>", to: "page.html", in: root)
        let webView = RefusingWebView(
            frame: CGRect(x: 0, y: 0, width: 640, height: 480),
            configuration: HTMLIsolation.makeIsolatedWebViewConfiguration()
        )
        let controller = IsolatedHTMLPreviewController(
            ruleCompiler: HTMLIsolation.makeContentRuleCompiler(storeProvider: { ruleStore })
        )
        controller.attach(webView: webView)
        defer { controller.invalidate() }
        var failures = 0
        var finished: [URL] = []
        controller.onNavigationDidFail = { _ in failures += 1 }
        controller.onDocumentNavigationDidFinish = { url, _ in finished.append(url) }
        controller.load(documentURL: file, libraryRootURL: root)
        let failed = await waitUntil { controller.state == .failed(.loadFailed) }
        XCTAssertTrue(failed)
        XCTAssertEqual(failures, 1)
        XCTAssertTrue(finished.isEmpty)
        controller.retry()
        let recovered = await waitUntil { finished == [file] }
        XCTAssertTrue(recovered)
        XCTAssertEqual(controller.state, .loaded(file))
        XCTAssertEqual(failures, 1)
    }

    func testActiveLoadFailureAndNavigationResponseCancellationFailAndRecoverOnRetry() async throws {
        let (workspace, ruleStore) = try makeWorkspace("HTMLPolicyLoadFailure")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libraryRoot = workspace.appendingPathComponent("Library", isDirectory: true)
        let existingURL = try write(
            "<!doctype html><meta charset=\"utf-8\"><p id=\"out\">existing</p>",
            to: "existing.html", in: libraryRoot
        )
        let missingURL = libraryRoot.appendingPathComponent("deleted-report.html", isDirectory: false)
        let archiveURL = libraryRoot.appendingPathComponent("archive.zip", isDirectory: false)
        try Data([0x50, 0x4B, 0x03, 0x04, 0x14, 0x00, 0x00, 0x00]).write(to: archiveURL, options: .atomic)

        let (webView, controller) = makePreview(id: "neonink-policy-load-failure", ruleStore: ruleStore)
        defer { controller.invalidate() }

        var blockedMessages: [String] = []
        var failureCallbacks = 0
        var finishedURLs: [URL] = []
        controller.onBlockedNavigation = { blockedMessages.append($0) }
        controller.onNavigationDidFail = { _ in failureCallbacks += 1 }
        controller.onDocumentNavigationDidFinish = { url, _ in finishedURLs.append(url) }

        controller.load(documentURL: existingURL, libraryRootURL: libraryRoot, contentRevision: "rev-1")
        await waitForOut("existing", in: webView, "Initial valid report must load.")

        // 1. Deleted/missing authorized report fails to generic .failed(.loadFailed) and unloads prior page.
        controller.load(documentURL: missingURL, libraryRootURL: libraryRoot, contentRevision: "rev-missing")
        let enteredMissingFailure = await waitUntil { controller.state == .failed(.loadFailed) && failureCallbacks >= 1 }
        XCTAssertTrue(enteredMissingFailure, "Missing authorized document must transition to .failed(.loadFailed).")
        // WebKit publishes the provisional about:blank URL before committing
        // teardown. Wait for the old report to finish unloading before retrying.
        let unloadedAfterMissing = await waitUntil {
            webView.url?.absoluteString.lowercased() == "about:blank" && !webView.isLoading
        }
        XCTAssertTrue(unloadedAfterMissing, "Failed load must unload prior active page to about:blank.")

        // Recreate the report and recover via retry().
        try write("<!doctype html><meta charset=\"utf-8\"><p id=\"out\">recovered</p>", to: "deleted-report.html", in: libraryRoot)
        controller.retry()
        await waitForOut("recovered", in: webView, "Retrying after recreating the report must recover cleanly.")
        let finishedRetry = await waitUntil { finishedURLs.last == missingURL }
        XCTAssertTrue(finishedRetry)
        XCTAssertEqual(failureCallbacks, 1, "The recreated report should load without a second navigation failure.")
        XCTAssertEqual(controller.state, .loaded(missingURL))

        // 2. Navigation response cancellation (unshowable MIME type) also transitions to .failed(.loadFailed) and recovers.
        blockedMessages.removeAll()
        controller.load(documentURL: archiveURL, libraryRootURL: libraryRoot, contentRevision: "rev-zip")
        let enteredResponseFailure = await waitUntil {
            controller.state == .failed(.loadFailed)
                && blockedMessages.contains("Blocked response in isolated HTML preview.")
        }
        XCTAssertTrue(enteredResponseFailure, "Cancelled navigation response must transition to .failed(.loadFailed).")

        // Recover by loading a valid HTML report again.
        controller.load(documentURL: existingURL, libraryRootURL: libraryRoot, contentRevision: "rev-recover")
        await waitForOut("existing", in: webView, "Loading a valid report after response cancellation must recover.")
        let finishedRecovered = await waitUntil { finishedURLs.last == existingURL }
        XCTAssertTrue(finishedRecovered)
        XCTAssertEqual(controller.state, .loaded(existingURL))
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

            // On-disk pages use the constant local-only list, so check the root-scoped one directly.
            let json = HTMLIsolation.makeContentRuleListJSON(allowingLocalRoot: specialRoot)
            let compiled = try await ruleStore.compileContentRuleList(
                forIdentifier: "neonink-special-root", encodedContentRuleList: json
            )
            XCTAssertNotNil(compiled, folderName)
            let rules = try contentRules(in: json)
            let folder = URL(fileURLWithPath: specialRoot.path, isDirectory: true).standardizedFileURL.absoluteString
            let address = folder + "report.html"
            let literal = address.replacingOccurrences(of: "%5B", with: "[").replacingOccurrences(of: "%5D", with: "]")
            XCTAssertTrue(rulesAllow(address, in: rules), address)
            XCTAssertTrue(rulesAllow(literal, in: rules), literal)
            let sibling = String(folder.dropLast()) + "%20copy/report.html"
            XCTAssertFalse(rulesAllow(sibling, in: rules), sibling)
        }

        let libraryRoot = workspace.appendingPathComponent("Library", isDirectory: true)
        let report1 = try write("<html><body>v1</body></html>", to: "race-1.html", in: libraryRoot)
        let report2 = try write("<html><body>v2</body></html>", to: "race-2.html", in: libraryRoot)
        let rawRule = try await ruleStore.compileContentRuleList(
            forIdentifier: "neonink-race-rule",
            encodedContentRuleList: HTMLIsolation.makeContentRuleListJSON(allowingLocalRoot: libraryRoot)
        )
        let compiledRule = try XCTUnwrap(rawRule)

        var pending: [@MainActor (ContentRuleCompilationResult) -> Void] = []
        var loaded: [String] = []
        let deferCompiler: ContentRuleCompiler = { _, _, completion in pending.append(completion) }

        // Recreating controller/webView drops invalidated compiles; replacing a pending load drops the stale revision.
        let (oldWebView, oldController) = makePreview(ruleCompiler: deferCompiler, policy: .enabled) { _, _, _ in
            loaded.append("stale-enabled")
            return nil
        }
        oldController.load(documentURL: report1, libraryRootURL: libraryRoot, contentRevision: "rev-1")
        oldController.invalidate()
        XCTAssertNil(oldWebView.navigationDelegate)

        let (newWebView, newController) = makePreview(ruleCompiler: deferCompiler, policy: .disabled) { view, url, _ in
            loaded.append(url.lastPathComponent)
            return view.loadHTMLString("<p>Report</p>", baseURL: url)
        }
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
        XCTAssertFalse(newController.javaScriptPolicy.allowsContentJavaScript)
        XCTAssertFalse(newWebView.configuration.defaultWebpagePreferences.allowsContentJavaScript)

        let external = try write("external", to: "outside.html", in: workspace)
        let (changedView, changedController) = makePreview(ruleCompiler: deferCompiler) { _, _, _ in
            loaded.append("wrong-file")
            return nil
        }
        defer { changedController.invalidate() }
        changedController.load(documentURL: report1, libraryRootURL: libraryRoot)
        try FileManager.default.removeItem(at: report1)
        try FileManager.default.createSymbolicLink(at: report1, withDestinationURL: external)
        pending[3](.compiled(compiledRule))
        XCTAssertEqual(changedController.state, .failed(.documentOutsideAllowedRoot))
        XCTAssertEqual(loaded, ["race-2.html"])
        XCTAssertNil(changedView.url)

        var failLoaded = false
        let (failWebView, failController) = makePreview(ruleStore: nil, policy: .enabled) { _, _, _ in
            failLoaded = true
            return nil
        }
        defer { failController.invalidate() }
        failController.load(documentURL: report2, libraryRootURL: libraryRoot)
        XCTAssertEqual(failController.state, .failed(.missingContentRuleStore))
        XCTAssertFalse(failLoaded)
        XCTAssertNil(failWebView.url)
    }
}

private final class LoopbackProbe: Sendable {
    enum Transport: String, Sendable {
        case tcp
        case udp
    }

    private let transport: Transport
    private let listener: NWListener
    private let hits = Mutex(0)
    var acceptedCount: Int { hits.withLock { $0 } }

    init(transport: Transport = .tcp) throws {
        self.transport = transport
        let params: NWParameters
        switch transport {
        case .tcp: params = .tcp
        case .udp: params = .udp
        }
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        listener = try NWListener(using: params)
        listener.newConnectionHandler = { [weak self] connection in
            self?.hits.withLock { $0 += 1 }
            connection.cancel()
        }
    }

    func start() async throws -> UInt16 {
        let queueLabel = "app.neonink.tests.html-loopback-probe.\(transport.rawValue)"
        return try await withCheckedThrowingContinuation { continuation in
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
            listener.start(queue: DispatchQueue(label: queueLabel))
        }
    }

    func stop() { listener.cancel() }
    deinit { listener.cancel() }
}
