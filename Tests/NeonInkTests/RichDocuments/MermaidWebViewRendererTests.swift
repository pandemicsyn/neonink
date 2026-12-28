import AppKit
import CoreGraphics
import Foundation
@testable import NeonInkCore
@testable import NeonInkRendering
import WebKit
import XCTest

/// The return type picks the property over the renderer's `webView(_:…)` delegate methods.
@MainActor
private func currentView(of renderer: MermaidWebViewSnapshotRenderer) -> WKWebView? {
    renderer.webView
}

final class MermaidWebViewRendererTests: XCTestCase {
    @MainActor
    private final class RuleHarness {
        var callCount = 0
        var lastIdentifier: String?
        var lastRuleJSON: String?
        var staleCompletion: (@MainActor (ContentRuleCompilationResult) -> Void)?
        var onFirstCall: (@MainActor () -> Void)?
        weak var renderer: MermaidWebViewSnapshotRenderer?
        /// The view behind each compilation. Holding them keeps a new view from reusing an old address.
        private(set) var compiledViews: [WKWebView] = []

        func recordView() {
            guard let renderer, let view = currentView(of: renderer) else { return }
            compiledViews.append(view)
        }
    }

    private func makeTestImage(width: Int, height: Int, red: CGFloat = 0.2, green: CGFloat = 0.4, blue: CGFloat = 0.8) throws -> CGImage {
        let cs = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let ctx = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.setFillColor(red: red, green: green, blue: blue, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try XCTUnwrap(ctx.makeImage())
    }

    private struct PixelInspectionFailure: Error {}

    /// Throws when the image cannot be read, so a failed inspection never counts as "no red".
    private func containsStrongRedPixel(
        _ cgImage: CGImage, bottomFraction: Double = 1.0,
        makeContext: (UnsafeMutableRawPointer, _ width: Int, _ height: Int, CGColorSpace) -> CGContext? = { data, width, height, space in
            CGContext(
                data: data, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
        }
    ) throws -> Bool {
        let w = cgImage.width, h = cgImage.height
        guard w > 0, h > 0, let cs = CGColorSpace(name: CGColorSpace.sRGB) else { throw PixelInspectionFailure() }
        let bpr = w * 4
        var buf = [UInt8](repeating: 0, count: bpr * h)
        try buf.withUnsafeMutableBytes { raw in
            guard let ptr = raw.baseAddress, let ctx = makeContext(ptr, w, h, cs) else { throw PixelInspectionFailure() }
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        for y in max(0, Int(Double(h) * (1.0 - bottomFraction)))..<h {
            let row = y * bpr
            for x in 0..<w {
                let i = row + x * 4
                if buf[i] > 180 && buf[i + 1] < 80 && buf[i + 2] < 80 { return true }
            }
        }
        return false
    }

    @MainActor
    private func makeRealRuleCompiler(in dir: URL, harness: RuleHarness? = nil) throws -> ContentRuleCompiler {
        let store = try XCTUnwrap(WKContentRuleListStore(url: dir.appendingPathComponent("RuleStore", isDirectory: true)))
        let real = HTMLIsolation.makeContentRuleCompiler(storeProvider: { store })
        return { id, json, completion in
            harness?.callCount += 1; harness?.lastIdentifier = id; harness?.lastRuleJSON = json
            real(id, json, completion)
        }
    }

    func testRedPixelInspectionReportsItsOwnFailure() throws {
        let red = try makeTestImage(width: 4, height: 4, red: 1, green: 0, blue: 0)
        XCTAssertTrue(try containsStrongRedPixel(red))
        XCTAssertFalse(try containsStrongRedPixel(try makeTestImage(width: 4, height: 4)))
        XCTAssertThrowsError(try containsStrongRedPixel(red, makeContext: { _, _, _, _ in nil })) {
            XCTAssertTrue($0 is PixelInspectionFailure)
        }
    }

    @MainActor
    func testBundledResourcesNavigationPolicyRuleListAndFailClosedIsolation() async throws {
        let res = try XCTUnwrap(MermaidBundledResources.locate(), "Pinned MarkdownKit Mermaid bundle must be discoverable.")
        XCTAssertTrue(FileManager.default.isReadableFile(atPath: res.bootstrapURL.path))
        XCTAssertTrue(FileManager.default.isReadableFile(atPath: res.scriptURL.path))
        XCTAssertEqual(res.bootstrapURL.deletingLastPathComponent(), res.scriptURL.deletingLastPathComponent())

        XCTAssertTrue(MermaidWebViewSnapshotRenderer.isAllowedNavigation(url: URL(string: "about:blank")!, bootstrapURL: res.bootstrapURL))
        XCTAssertTrue(MermaidWebViewSnapshotRenderer.isAllowedNavigation(url: res.bootstrapURL, bootstrapURL: res.bootstrapURL))
        for blocked in ["https://example.com/x.js", "http://127.0.0.1:8080/", "wss://example.com/ws", "\(res.bootstrapURL.absoluteString)?q=1"] {
            XCTAssertFalse(MermaidWebViewSnapshotRenderer.isAllowedNavigation(url: URL(string: blocked)!, bootstrapURL: res.bootstrapURL))
        }
        XCTAssertFalse(MermaidWebViewSnapshotRenderer.isAllowedNavigation(url: URL(fileURLWithPath: "/etc/hosts"), bootstrapURL: res.bootstrapURL))
        XCTAssertNotEqual(MermaidWebViewSnapshotRenderer.blockRemoteRuleListIdentifier, HTMLIsolation.blockRemoteRuleListIdentifier)

        let harness = RuleHarness()
        let missingStore = HTMLIsolation.makeContentRuleCompiler(storeProvider: { nil })
        let failClosed = MermaidWebViewSnapshotRenderer(
            configuration: MermaidSnapshotConfiguration(maxSourceBytes: 64),
            resources: res,
            ruleCompiler: { id, json, completion in
                harness.callCount += 1; harness.lastIdentifier = id; harness.lastRuleJSON = json
                harness.recordView()
                missingStore(id, json, completion)
            }
        )
        harness.renderer = failClosed
        let empty = await failClosed.render(source: "  \n ", theme: .lightDefault, targetWidth: 640, scale: 2)
        let huge = await failClosed.render(source: String(repeating: "A", count: 80), theme: .lightDefault, targetWidth: 640, scale: 2)
        let badDims = await failClosed.render(source: "graph TD\nA-->B", theme: .lightDefault, targetWidth: 0, scale: 2)
        XCTAssertEqual(empty.failureReason, .emptySource)
        XCTAssertEqual(huge.failureReason, .sourceTooLarge(actualBytes: 80, maxBytes: 64))
        XCTAssertEqual(badDims.failureReason, .invalidDimensions)
        XCTAssertEqual(harness.callCount, 0)

        let r1 = await failClosed.render(source: "graph TD\nA-->B", theme: .lightDefault, targetWidth: 640, scale: 2)
        if case .failure(.isolationUnavailable) = r1 {} else { XCTFail("Expected fail-closed isolationUnavailable, got \(r1)") }
        XCTAssertNil(currentView(of: failClosed), "A failed compilation must not leave its view behind.")
        XCTAssertEqual(harness.lastIdentifier, MermaidWebViewSnapshotRenderer.blockRemoteRuleListIdentifier)
        let ruleData = try XCTUnwrap(harness.lastRuleJSON?.data(using: .utf8))
        let rules = try XCTUnwrap(try JSONSerialization.jsonObject(with: ruleData) as? [[String: [String: String]]])
        XCTAssertEqual(rules.first?["trigger"]?["url-filter"], ".*")
        XCTAssertEqual(rules.first?["action"]?["type"], "block")
        XCTAssertTrue(rules.contains { $0["trigger"]?["url-filter"]?.contains("mermaid-bootstrap") == true && $0["action"]?["type"] == "ignore-previous-rules" })
        XCTAssertTrue(rules.contains { $0["trigger"]?["url-filter"]?.contains("mermaid\\.min\\.js") == true && $0["action"]?["type"] == "ignore-previous-rules" })

        _ = await failClosed.render(source: "graph TD\nA-->B", theme: .lightDefault, targetWidth: 640, scale: 2)
        XCTAssertEqual(harness.callCount, 2, "Fail-closed error must retire WebView so next attempt recompiles rules.")
        XCTAssertEqual(harness.compiledViews.count, 2)
        XCTAssertFalse(harness.compiledViews.first === harness.compiledViews.last)
        await failClosed.invalidate()
        let afterInvalidate = await failClosed.render(source: "graph TD\nA-->B", theme: .lightDefault, targetWidth: 640, scale: 2)
        XCTAssertEqual(afterInvalidate.failureReason, .renderFailed("Renderer invalidated"))
    }

    @MainActor
    func testRuleCompilationRespectsDeadlineAndIgnoresLateCallback() async throws {
        let res = try XCTUnwrap(MermaidBundledResources.locate())
        let harness = RuleHarness()
        let renderer = MermaidWebViewSnapshotRenderer(
            configuration: MermaidSnapshotConfiguration(renderTimeout: .milliseconds(150)),
            resources: res,
            ruleCompiler: { _, _, completion in
                harness.callCount += 1
                if harness.callCount == 1 {
                    harness.staleCompletion = completion
                } else {
                    harness.staleCompletion?(.missingStore); harness.staleCompletion = nil
                    Task { @MainActor in completion(.failed("second-op-detail")) }
                }
            }
        )

        let first = await renderer.render(source: "graph TD\nA-->B", theme: .lightDefault, targetWidth: 640, scale: 2)
        XCTAssertEqual(first.failureReason, .timedOut)
        let second = await renderer.render(source: "graph TD\nA-->B", theme: .lightDefault, targetWidth: 640, scale: 2)
        XCTAssertEqual(second.failureReason, .isolationUnavailable("second-op-detail"))
        XCTAssertEqual(harness.callCount, 2)
        await renderer.invalidate()
    }

    @MainActor
    func testCancelledRenderRetiresWebViewAndAllowsNextLiveRender() async throws {
        let res = try XCTUnwrap(MermaidBundledResources.locate())
        let tempDir = try makeAutoCleaningTempDirectory(prefix: "NeonInkMermaidWK")
        let realCompiler = try makeRealRuleCompiler(in: tempDir)
        let harness = RuleHarness()
        let renderer = MermaidWebViewSnapshotRenderer(
            configuration: MermaidSnapshotConfiguration(renderTimeout: .seconds(20)),
            resources: res,
            ruleCompiler: { id, json, completion in
                harness.callCount += 1
                harness.recordView()
                if harness.callCount == 1 {
                    harness.staleCompletion = completion; harness.onFirstCall?(); harness.onFirstCall = nil
                } else {
                    harness.staleCompletion?(.failed("late-cancelled-error")); harness.staleCompletion = nil
                    realCompiler(id, json, completion)
                }
            }
        )

        harness.renderer = renderer

        let started = expectation(description: "First render reached rule compiler")
        harness.onFirstCall = { started.fulfill() }
        let cancelledTask = Task { @MainActor in
            await renderer.render(source: "graph TD\nA-->B", theme: .lightDefault, targetWidth: 640, scale: 2)
        }
        await fulfillment(of: [started], timeout: 5.0)
        cancelledTask.cancel()
        let cancelledResult = await cancelledTask.value
        XCTAssertEqual(cancelledResult.failureReason, .renderFailed("Cancelled"))
        XCTAssertNil(currentView(of: renderer), "Cancelling during compilation must retire the view.")

        let followUp = await renderer.render(source: "flowchart LR\nA[Start] --> B[Recovered]", theme: .lightDefault, targetWidth: 640, scale: 2)
        switch followUp {
        case .success(let snap):
            XCTAssertGreaterThan(snap.intrinsicSize.width, 20)
            XCTAssertGreaterThan(snap.intrinsicSize.height, 20)
            XCTAssertEqual(harness.callCount, 2)
            XCTAssertEqual(harness.compiledViews.count, 2)
            XCTAssertFalse(harness.compiledViews.first === harness.compiledViews.last)
            XCTAssertTrue(currentView(of: renderer) === harness.compiledViews.last)
        case .failure(let reason):
            XCTFail("Follow-up render should succeed after cancelled op #1, got \(reason)")
        }
        await renderer.invalidate()
    }

    @MainActor
    func testRetainedContentRuleListReusedAndEnforcedAcrossRetiredWebViews() async throws {
        let realRes = try XCTUnwrap(MermaidBundledResources.locate())
        let tempDir = try makeAutoCleaningTempDirectory(prefix: "NeonInkMermaidWK")
        let bundleDir = tempDir.appendingPathComponent("Bundle", isDirectory: true).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: bundleDir, withIntermediateDirectories: true)

        let bootstrapURL = bundleDir.appendingPathComponent("mermaid-bootstrap.html")
        let scriptURL = bundleDir.appendingPathComponent("mermaid.min.js")
        let blockedScriptURL = bundleDir.appendingPathComponent("blocked.js")
        try "window.mermaid = { render: async () => ({ svg: '<svg viewBox=\"0 0 40 40\"></svg>' }) };".write(
            to: blockedScriptURL, atomically: true, encoding: .utf8
        )
        try "<!doctype html><html><body><div id=\"mermaid-root\"></div><script src=\"blocked.js\"></script></body></html>".write(
            to: bootstrapURL, atomically: true, encoding: .utf8
        )
        try Data().write(to: scriptURL)

        let harness = RuleHarness()
        let renderer = MermaidWebViewSnapshotRenderer(
            configuration: MermaidSnapshotConfiguration(renderTimeout: .seconds(20)),
            resources: MermaidBundledResources(bootstrapURL: bootstrapURL, scriptURL: scriptURL),
            ruleCompiler: try makeRealRuleCompiler(in: tempDir, harness: harness)
        )

        // WebView #1 compiles rules, blocks `blocked.js`, fails the probe, and retires.
        let first = await renderer.render(source: "graph TD\nA-->B", theme: .lightDefault, targetWidth: 640, scale: 2)
        XCTAssertEqual(first.failureReason, .resourcesUnavailable)
        XCTAssertEqual(harness.callCount, 1)

        // WebView #2 must install the retained rule list before loading (still blocking `blocked.js`) without recompiling.
        let second = await renderer.render(source: "graph TD\nA-->B", theme: .lightDefault, targetWidth: 640, scale: 2)
        XCTAssertEqual(second.failureReason, .resourcesUnavailable)
        XCTAssertEqual(harness.callCount, 1, "Retained content rule list must be reused and enforced on replacement WKWebView.")

        // Restoring the real bundle lets WebView #3 bootstrap and render using the same retained rule list.
        try Data(contentsOf: realRes.bootstrapURL).write(to: bootstrapURL, options: .atomic)
        try Data(contentsOf: realRes.scriptURL).write(to: scriptURL, options: .atomic)
        let third = await renderer.render(source: "flowchart LR\nA[Start] --> B[Reused]", theme: .lightDefault, targetWidth: 640, scale: 2)
        switch third {
        case .success(let snap):
            XCTAssertGreaterThan(snap.intrinsicSize.width, 20)
            XCTAssertGreaterThan(snap.intrinsicSize.height, 20)
            XCTAssertEqual(harness.callCount, 1, "Replacement WKWebView after retirement must not recompile content rules.")
        case .failure(let reason):
            XCTFail("Expected replacement WKWebView render to succeed with retained rule list, got \(reason)")
        }

        await renderer.invalidate()
        let afterInvalidate = await renderer.render(source: "graph TD\nA-->B", theme: .lightDefault, targetWidth: 640, scale: 2)
        XCTAssertEqual(afterInvalidate.failureReason, .renderFailed("Renderer invalidated"))
    }

    @MainActor
    func testStaleCompiledRuleCallbackDoesNotPopulateRetainedRuleList() async throws {
        let res = try XCTUnwrap(MermaidBundledResources.locate())
        let tempDir = try makeAutoCleaningTempDirectory(prefix: "NeonInkMermaidWK")
        let ruleStore = try XCTUnwrap(WKContentRuleListStore(url: tempDir.appendingPathComponent("RuleStore", isDirectory: true)))
        let rawCompiled = try await ruleStore.compileContentRuleList(
            forIdentifier: "neonink-mermaid-stale-rule-test",
            encodedContentRuleList: #"[{"trigger":{"url-filter":".*"},"action":{"type":"block"}}]"#
        )
        let compiledRule = try XCTUnwrap(rawCompiled)

        let harness = RuleHarness()
        let renderer = MermaidWebViewSnapshotRenderer(
            configuration: MermaidSnapshotConfiguration(renderTimeout: .milliseconds(150)),
            resources: res,
            ruleCompiler: { _, _, completion in
                harness.callCount += 1
                if harness.callCount == 1 {
                    harness.staleCompletion = completion
                } else {
                    Task { @MainActor in completion(.failed("fresh-compile-required")) }
                }
            }
        )

        let timedOut = await renderer.render(source: "graph TD\nA-->B", theme: .lightDefault, targetWidth: 640, scale: 2)
        XCTAssertEqual(timedOut.failureReason, .timedOut)

        // Late `.compiled` callback for timed-out op #1 must be ignored and not retained.
        harness.staleCompletion?(.compiled(compiledRule))
        harness.staleCompletion = nil

        let second = await renderer.render(source: "graph TD\nA-->B", theme: .lightDefault, targetWidth: 640, scale: 2)
        XCTAssertEqual(second.failureReason, .isolationUnavailable("fresh-compile-required"))
        XCTAssertEqual(harness.callCount, 2, "Stale rule compilation callback must not populate the retained rule list.")
        await renderer.invalidate()
    }

    @MainActor
    func testSnapshotSizingMathPreservesAspectWithoutCropping() throws {
        XCTAssertEqual(
            MermaidWebViewSnapshotRenderer.layoutLimits(targetWidth: 640, scale: 2.0, maxPixelDimension: 4_096),
            .init(maxContentWidth: 640, maxContentHeight: 2_048, padding: 12)
        )
        let plan = try XCTUnwrap(MermaidWebViewSnapshotRenderer.snapshotPlan(
            measuredSize: CGSize(width: 400, height: 3_000), scale: 2.0, backingScale: 2.0, maxPixelDimension: 4_096
        ))
        XCTAssertEqual(plan.contentSize, CGSize(width: 400, height: 3_000))
        XCTAssertLessThanOrEqual(plan.expectedPixelSize.width, 4_096)
        XCTAssertLessThanOrEqual(plan.expectedPixelSize.height, 4_096)
        XCTAssertEqual(plan.expectedPixelSize.width / plan.expectedPixelSize.height, plan.contentSize.width / plan.contentSize.height, accuracy: 0.01)

        // WebKit takes points, so the same pixels need half the width on a 2x display.
        XCTAssertEqual(plan.expectedPixelSize, CGSize(width: 546, height: 4_096))
        XCTAssertEqual(plan.snapshotWidthPoints, 273)
        let standard = try XCTUnwrap(MermaidWebViewSnapshotRenderer.snapshotPlan(
            measuredSize: CGSize(width: 400, height: 3_000), scale: 2.0, backingScale: 1.0, maxPixelDimension: 4_096
        ))
        XCTAssertEqual(standard.expectedPixelSize, plan.expectedPixelSize)
        XCTAssertEqual(standard.snapshotWidthPoints, 546)

        let bounded = try XCTUnwrap(MermaidWebViewSnapshotRenderer.pixelBoundedImage(try makeTestImage(width: 5_000, height: 1_000), maxPixelDimension: 4_096))
        XCTAssertEqual(bounded.width, 4_096)
        XCTAssertEqual(bounded.height, 819)
    }

    @MainActor
    func testLiveBundledMermaidRendersLightDarkStrictSecurityAndRecoversFromInvalidSyntax() async throws {
        let res = try XCTUnwrap(MermaidBundledResources.locate())
        let tempDir = try makeAutoCleaningTempDirectory(prefix: "NeonInkMermaidWK")
        let harness = RuleHarness()
        let renderer = MermaidWebViewSnapshotRenderer(
            configuration: MermaidSnapshotConfiguration(renderTimeout: .seconds(20)),
            resources: res,
            ruleCompiler: try makeRealRuleCompiler(in: tempDir, harness: harness)
        )
        let service = MermaidSnapshotService(renderer: renderer, cacheDirectoryURL: tempDir.appendingPathComponent("Cache", isDirectory: true))

        let diagram = "flowchart LR\n    A[Reader] --> B[Snapshot]\n    B --> C[Cache]"
        guard case .snapshot(let lightSnap, false) = await service.snapshot(for: .init(source: diagram, theme: .lightDefault, targetWidth: 640, scale: 2)) else {
            await service.invalidate(); return XCTFail("Expected live light Mermaid snapshot")
        }
        XCTAssertGreaterThan(lightSnap.intrinsicSize.width, 20)
        XCTAssertGreaterThan(lightSnap.intrinsicSize.height, 20)
        XCTAssertEqual(lightSnap.makeNSImage().size, lightSnap.intrinsicSize)
        XCTAssertEqual(harness.callCount, 1)
        let firstView = currentView(of: renderer)
        XCTAssertNotNil(firstView)

        guard case .snapshot(let darkSnap, false) = await service.snapshot(for: .init(source: diagram, theme: .darkDefault, targetWidth: 640, scale: 2)) else {
            await service.invalidate(); return XCTFail("Expected live dark Mermaid snapshot")
        }
        XCTAssertNotEqual(lightSnap.pngData, darkSnap.pngData)
        XCTAssertEqual(harness.callCount, 1, "WKWebView should be reused across light and dark renders.")
        XCTAssertTrue(currentView(of: renderer) === firstView)

        let hostileSource = """
        %%{init: {"securityLevel": "loose", "secure": []}}%%
        flowchart LR
            A["Label <img src=x alt=red onerror='document.body.style.background=this.alt'>"] --> B[Safe]
            click A "javascript:document.body.style.background='#FF0000'"
            click B "https://example.com/safe"
        """
        let strictResult = await service.snapshot(for: .init(source: hostileSource, theme: .lightDefault, targetWidth: 640, scale: 2))
        guard case .snapshot(let hostileSnap, false) = strictResult else {
            await service.invalidate(); return XCTFail("Expected strict-sanitized Mermaid snapshot, got \(strictResult)")
        }
        XCTAssertGreaterThan(hostileSnap.intrinsicSize.width, 20)
        XCTAssertFalse(try containsStrongRedPixel(hostileSnap.cgImage), "Strict mode must block inline XSS handlers.")
        // Nobody clicks a snapshot, so read the click targets from the page itself.
        let hostilePage = try XCTUnwrap(currentView(of: renderer))
        let read = try await hostilePage.callAsyncJavaScript(
            "return [...document.querySelectorAll('#mermaid-root *')].flatMap(e => [...e.attributes].map(a => a.name + '=' + a.value));",
            arguments: [:], in: nil, contentWorld: .defaultClient
        )
        let attributes = try XCTUnwrap(read as? [String])
        XCTAssertTrue(attributes.contains { $0.hasSuffix("href=https://example.com/safe") }, "The safe link shows that click targets are read.")
        XCTAssertEqual(attributes.filter { $0.lowercased().contains("javascript:") || $0.lowercased().hasPrefix("on") }, [])
        XCTAssertEqual(harness.callCount, 1)

        let invalidReq = MermaidSnapshotRequest(source: "flowchart LR\n    A --> --> --> B\n    @@invalid@@", theme: .lightDefault, targetWidth: 640, scale: 2)
        if case .fallbackToSource(let src, .renderFailed) = await service.snapshot(for: invalidReq) {
            XCTAssertEqual(src, invalidReq.source)
        } else { XCTFail("Expected fallbackToSource on invalid Mermaid syntax") }
        XCTAssertNil(service.cachedSnapshot(for: invalidReq))

        if case .snapshot(let recovered, false) = await service.snapshot(for: .init(source: "graph TD\n    OK[Recovered] --> Done", theme: .darkDefault, targetWidth: 500, scale: 2)) {
            XCTAssertGreaterThan(recovered.intrinsicSize.width, 20)
            XCTAssertEqual(harness.callCount, 1, "Invalid syntax must not poison or retire the reused WKWebView.")
            XCTAssertTrue(currentView(of: renderer) === firstView)
        } else { XCTFail("Reused WKWebView must remain healthy after an invalid Mermaid diagram") }
        await service.invalidate()
    }

    @MainActor
    func testStrictModeStopsDiagramHandlersThatWouldMarkThePage() async throws {
        let bundled = try XCTUnwrap(MermaidBundledResources.locate())
        let tempDir = try makeAutoCleaningTempDirectory(prefix: "NeonInkMermaidWK")
        // The marker is a red edge inside the diagram's padding, where the snapshot shows it.
        let handler = "document.documentElement.dataset.ran=1"
        @MainActor func render(bodyStart: String) async throws -> MermaidSnapshot {
            let bundle = tempDir.appendingPathComponent(UUID().uuidString, isDirectory: true).resolvingSymlinksInPath()
            try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
            let bootstrapURL = bundle.appendingPathComponent("mermaid-bootstrap.html")
            let scriptURL = bundle.appendingPathComponent("mermaid.min.js")
            try Data(contentsOf: bundled.scriptURL).write(to: scriptURL)
            try Data("""
            <!doctype html><html><head><meta charset="utf-8">
            <style>html[data-ran] #mermaid-root { box-shadow: inset 0 0 0 10px #FF0000; }</style></head>
            <body>\(bodyStart)<div id="mermaid-root"></div><script src="mermaid.min.js"></script></body></html>
            """.utf8).write(to: bootstrapURL)
            let renderer = MermaidWebViewSnapshotRenderer(
                configuration: MermaidSnapshotConfiguration(renderTimeout: .seconds(20)),
                resources: MermaidBundledResources(bootstrapURL: bootstrapURL, scriptURL: scriptURL),
                ruleCompiler: try makeRealRuleCompiler(in: tempDir)
            )
            let source = """
            %%{init: {"securityLevel": "loose", "secure": []}}%%
            flowchart LR
                A["Label <img src=x onerror='\(handler)'>"] --> B[Safe]
            """
            let result = await renderer.render(source: source, theme: .lightDefault, targetWidth: 640, scale: 2)
            await renderer.invalidate()
            return try result.get()
        }

        // The same handler outside the diagram does run, which proves the marker is visible.
        let control = try await render(bodyStart: "<img src=x hidden onerror='\(handler)'>")
        XCTAssertTrue(try containsStrongRedPixel(control.cgImage))
        let strict = try await render(bodyStart: "")
        XCTAssertFalse(try containsStrongRedPixel(strict.cgImage), "A diagram label ran its handler.")
    }

    @MainActor
    func testLiveTallDiagramScalesEntireSVGWithoutCroppingBottomNode() async throws {
        let res = try XCTUnwrap(MermaidBundledResources.locate())
        let tempDir = try makeAutoCleaningTempDirectory(prefix: "NeonInkMermaidWK")
        let renderer = MermaidWebViewSnapshotRenderer(
            configuration: MermaidSnapshotConfiguration(renderTimeout: .seconds(20)),
            resources: res,
            ruleCompiler: try makeRealRuleCompiler(in: tempDir)
        )
        let nodeCount = 34
        let tallSource = (["flowchart TD"]
            + (1..<nodeCount).map { "    N\($0)[Step \($0)] --> N\($0 + 1)[Step \($0 + 1)]" }
            + ["    style N\(nodeCount) fill:#FF0000,stroke:#FF0000,color:#FFFFFF"]).joined(separator: "\n")

        let result = await renderer.render(source: tallSource, theme: .lightDefault, targetWidth: 640, scale: 2)
        await renderer.invalidate()
        switch result {
        case .success(let snap):
            XCTAssertLessThanOrEqual(snap.cgImage.width, MermaidSnapshotConfiguration.maxPixelDimension)
            XCTAssertLessThanOrEqual(snap.cgImage.height, MermaidSnapshotConfiguration.maxPixelDimension)
            XCTAssertGreaterThan(snap.intrinsicSize.height, snap.intrinsicSize.width * 2.0)
            XCTAssertEqual(CGFloat(snap.cgImage.width) / CGFloat(snap.cgImage.height), snap.intrinsicSize.width / snap.intrinsicSize.height, accuracy: 0.05)
            XCTAssertTrue(try containsStrongRedPixel(snap.cgImage, bottomFraction: 0.15), "Bottom node N\(nodeCount) must not be cropped.")
        case .failure(let reason):
            XCTFail("Expected tall diagram snapshot to succeed, got \(reason)")
        }
    }
}

private extension Result where Failure == MermaidFailureReason {
    var failureReason: MermaidFailureReason? {
        if case .failure(let reason) = self { return reason }
        return nil
    }
}
