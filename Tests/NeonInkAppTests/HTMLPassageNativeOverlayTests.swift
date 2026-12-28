import AppKit
import Foundation
@testable import NeonInk
import NeonInkCore
@testable import NeonInkRendering
import WebKit
import XCTest

@MainActor
final class HTMLPassageNativeOverlayTests: XCTestCase, HTMLPassageHarnessSupport {
    private func makePreview(
        policy: HTMLPreviewJavaScriptPolicy = .enabled,
        ruleDir: URL,
        frame: NSRect = NSRect(x: 0, y: 0, width: 680, height: 360),
        selection: PassageSelectionController = PassageSelectionController()
    ) throws -> (NSView, WKWebView, IsolatedHTMLPreviewController, PassageHTMLWebViewBridge, PassageSelectionController) {
        let ruleStore = try XCTUnwrap(WKContentRuleListStore(url: ruleDir))
        let container = NSView(frame: frame)
        let webView = WKWebView(
            frame: container.bounds,
            configuration: HTMLIsolation.makeIsolatedWebViewConfiguration(javaScriptPolicy: policy)
        )
        container.addSubview(webView)
        let preview = IsolatedHTMLPreviewController(
            ruleListIdentifier: "neonink-native-overlay-\(UUID().uuidString)",
            ruleCompiler: HTMLIsolation.makeContentRuleCompiler(storeProvider: { ruleStore }),
            javaScriptPolicy: policy
        )
        let colors = AppearancePreferences.default.snapshot(for: .light).colors
        let bridge = PassageHTMLWebViewBridge(themeColors: colors)
        connectHTMLPreview(preview, to: bridge, webView: webView, selection: selection, colors: colors)
        return (container, webView, preview, bridge, selection)
    }

    // MARK: - [25.8] Pure Decoder Trust-Boundary Tests

    func testDecodeNativeHighlightRectsValidatesBoundsZoomCapAndUntrustedInputs() {
        let bounds = CGRect(x: 0, y: 0, width: 400, height: 200)
        let slots: Set<Int> = [0, 2]

        // Non-array, empty, and degenerate bounds fail closed.
        XCTAssertTrue(PassageHTMLWebViewBridge.decodeNativeHighlightRects(nil, bounds: bounds, pageZoom: 1, validSlots: slots).isEmpty)
        XCTAssertTrue(PassageHTMLWebViewBridge.decodeNativeHighlightRects("bad", bounds: bounds, pageZoom: 1, validSlots: slots).isEmpty)
        XCTAssertTrue(PassageHTMLWebViewBridge.decodeNativeHighlightRects([], bounds: bounds, pageZoom: 1, validSlots: slots).isEmpty)
        XCTAssertTrue(PassageHTMLWebViewBridge.decodeNativeHighlightRects(
            [["slot": 0, "x": 10, "y": 10, "w": 20, "h": 10]],
            bounds: CGRect(x: 0, y: 0, width: 0, height: 200),
            pageZoom: 1,
            validSlots: slots
        ).isEmpty)
        XCTAssertTrue(PassageHTMLWebViewBridge.decodeNativeHighlightRects(
            [["slot": 0, "x": 10, "y": 10, "w": 20, "h": 10]],
            bounds: CGRect(x: 0, y: 0, width: CGFloat.nan, height: 200),
            pageZoom: 1,
            validSlots: slots
        ).isEmpty)

        // Table of invalid / adversarial entries that must all be rejected.
        let invalidEntries: [[String: Any]] = [
            ["slot": 1, "x": 10, "y": 10, "w": 20, "h": 10], // unknown slot
            ["slot": -1, "x": 10, "y": 10, "w": 20, "h": 10], // negative unknown slot
            ["slot": 0.5, "x": 10, "y": 10, "w": 20, "h": 10], // fractional slot
            ["slot": false, "x": 10, "y": 10, "w": 20, "h": 10], // Bool disguised as the allowed slot 0
            ["slot": 0, "x": false, "y": 10, "w": 20, "h": 10], // Bool coordinate
            ["slot": 0, "x": Double.nan, "y": 10, "w": 20, "h": 10],
            ["slot": 0, "x": 10, "y": Double.infinity, "w": 20, "h": 10],
            ["slot": 0, "x": 10, "y": 10, "w": -Double.infinity, "h": 10],
            ["slot": 0, "x": 10, "y": 10, "w": 0, "h": 10],
            ["slot": 0, "x": 10, "y": 10, "w": -5, "h": 10],
            ["slot": 0, "x": 10, "y": 10, "w": 20, "h": 0],
            ["slot": 0, "x": 10, "y": 10, "w": 20, "h": -4],
            ["slot": 0, "x": -100, "y": 10, "w": 50, "h": 10], // completely left of bounds
            ["slot": 0, "x": 500, "y": 10, "w": 50, "h": 10], // completely right of bounds
            ["slot": 0, "x": 10, "y": 10, "w": Double.greatestFiniteMagnitude, "h": 10] // overflows under zoom 2.0
        ]
        XCTAssertTrue(
            PassageHTMLWebViewBridge.decodeNativeHighlightRects(
                invalidEntries,
                bounds: bounds,
                pageZoom: 2.0,
                validSlots: slots
            ).isEmpty
        )

        // Zoom != 1.0 scales coordinates and clamps partially-overflowing / huge rects to bounds.
        let zoomInput: [[String: Any]] = [
            ["slot": 0, "x": 10, "y": 20, "w": 40, "h": 10],
            ["slot": 2, "x": -10, "y": 100, "w": 1000, "h": 200]
        ]
        let zoomed = PassageHTMLWebViewBridge.decodeNativeHighlightRects(
            zoomInput,
            bounds: bounds,
            pageZoom: 1.5,
            validSlots: slots
        )
        XCTAssertEqual(zoomed.count, 2)
        XCTAssertEqual(zoomed[0], PassageHTMLHighlightRect(rect: CGRect(x: 15, y: 30, width: 60, height: 15), slot: 0))
        XCTAssertEqual(zoomed[1], PassageHTMLHighlightRect(rect: CGRect(x: 0, y: 150, width: 400, height: 50), slot: 2))

        // Invalid pageZoom values fall back safely to 1.0.
        for badZoom in [CGFloat(0), CGFloat(-2), CGFloat.nan, CGFloat.infinity] {
            let fallback = PassageHTMLWebViewBridge.decodeNativeHighlightRects(
                [["slot": 0, "x": 10, "y": 20, "w": 30, "h": 12]],
                bounds: bounds,
                pageZoom: badZoom,
                validSlots: slots
            )
            XCTAssertEqual(fallback, [PassageHTMLHighlightRect(rect: CGRect(x: 10, y: 20, width: 30, height: 12), slot: 0)])
        }

        // Invalid entries use up the scan budget, so later valid ones are never reached.
        let validEntry: [String: Any] = ["slot": 0, "x": 10, "y": 10, "w": 20, "h": 10]
        XCTAssertTrue(
            PassageHTMLWebViewBridge.decodeNativeHighlightRects(
                [invalidEntries[0], invalidEntries[0], validEntry],
                bounds: bounds,
                pageZoom: 1.0,
                validSlots: slots,
                maxRects: 2
            ).isEmpty
        )
        let hugeInput = (0..<600).map { i in
            ["slot": 0, "x": Double(i % 200), "y": 10.0, "w": 10.0, "h": 10.0] as [String: Any]
        }
        let capped = PassageHTMLWebViewBridge.decodeNativeHighlightRects(
            hugeInput,
            bounds: bounds,
            pageZoom: 1.0,
            validSlots: slots
        )
        XCTAssertEqual(capped.count, 512)
    }

    func testWebKitNumericSlotsAndCoordinatesRemainDistinctFromBooleans() async throws {
        let webView = WKWebView()
        let raw = try await webView.callAsyncJavaScript(
            """
            return [0, 1, true, false].flatMap(value => [
              {slot:value, x:0, y:1, w:1, h:10},
              {slot:1, x:value, y:0, w:10, h:1}
            ]);
            """, arguments: [:], in: nil, contentWorld: .defaultClient
        )
        let rects = PassageHTMLWebViewBridge.decodeNativeHighlightRects(
            raw, bounds: CGRect(x: 0, y: 0, width: 100, height: 100), pageZoom: 1, validSlots: [0, 1]
        )
        XCTAssertEqual(rects.map(\.slot), [0, 1, 1, 1])
        XCTAssertEqual(rects.map { $0.rect.minX }, [0, 0, 0, 1])
    }

    // MARK: - [25.4] Legibility & Per-Slot CAShapeLayer Tests

    func testOverlaySlotStylesPreserveLegibilityAndUsePerSlotShapeLayers() {
        for mode in [ThemeAppearance.light, .dark] {
            let colors = AppearancePreferences.default.snapshot(for: mode).colors
            for role in PassageHighlightRole.allCases {
                let normal = PassageHTMLHighlightSlotStyle.overlayStyle(
                    from: PassageHighlightPalette.colors(for: role, isEmphasized: false, themeColors: colors),
                    isEmphasized: false
                )
                let emphasized = PassageHTMLHighlightSlotStyle.overlayStyle(
                    from: PassageHighlightPalette.colors(for: role, isEmphasized: true, themeColors: colors),
                    isEmphasized: true
                )
                XCTAssertLessThanOrEqual(normal.fillAlpha, PassageHTMLHighlightSlotStyle.maxOverlayFillAlpha)
                XCTAssertLessThanOrEqual(emphasized.fillAlpha, PassageHTMLHighlightSlotStyle.maxOverlayFillAlpha)
                XCTAssertGreaterThan(normal.fillAlpha, 0)
                XCTAssertEqual(emphasized.underlineHeight, 2.0)
                XCTAssertGreaterThanOrEqual(emphasized.underlineAlpha, 0.70)
                if role == .activeSelection {
                    XCTAssertEqual(normal.underlineHeight, 2.0)
                    XCTAssertLessThan(normal.fillAlpha, 0.30)
                    XCTAssertLessThan(emphasized.fillAlpha, 0.30)
                }
            }
        }

        let colors = AppearancePreferences.default.snapshot(for: .light).colors
        let style0 = PassageHTMLHighlightSlotStyle.overlayStyle(
            from: PassageHighlightPalette.colors(for: .privateNote, isEmphasized: false, themeColors: colors),
            isEmphasized: false
        )
        let style1 = PassageHTMLHighlightSlotStyle.overlayStyle(
            from: PassageHighlightPalette.colors(for: .activeSelection, isEmphasized: true, themeColors: colors),
            isEmphasized: true
        )

        let overlay = PassageHTMLHighlightOverlayView(frame: NSRect(x: 0, y: 0, width: 320, height: 200))
        XCTAssertNil(overlay.hitTest(NSPoint(x: 10, y: 10)))
        XCTAssertFalse(overlay.isAccessibilityElement())
        XCTAssertEqual(overlay.layerContentsRedrawPolicy, .never)
        XCTAssertTrue(overlay.isHidden)

        overlay.update(
            rects: [
                PassageHTMLHighlightRect(rect: CGRect(x: 10, y: 10, width: 80, height: 18), slot: 0),
                PassageHTMLHighlightRect(rect: CGRect(x: 10, y: 40, width: 0.5, height: 0.5), slot: 1)
            ],
            slotStyles: [0: style0, 1: style1]
        )
        XCTAssertFalse(overlay.isHidden)
        XCTAssertEqual(overlay.activeSlotLayerSlots, Set([0, 1]))

        overlay.clear()
        XCTAssertTrue(overlay.isHidden)
        XCTAssertTrue(overlay.highlightRects.isEmpty)
        XCTAssertTrue(overlay.activeSlotLayerSlots.isEmpty)
    }

    // MARK: - [25.7, 25.8] Sequence Race & Stale-Revision Rejection Tests

    func testApplyHighlightsReplyDoesNotOverwriteNewerScrollSequenceAndDropsStaleRevisions() async throws {
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 680, height: 360))
        let webView = WKWebView(
            frame: container.bounds,
            configuration: HTMLIsolation.makeIsolatedWebViewConfiguration(javaScriptPolicy: .enabled)
        )
        container.addSubview(webView)
        let selection = PassageSelectionController()
        let colors = AppearancePreferences.default.snapshot(for: .light).colors

        @MainActor final class RaceProbe {
            weak var bridge: PassageHTMLWebViewBridge?
            var revision: UInt64 = 0
            var payloadCounts: [Int] = []
        }
        let probe = RaceProbe()
        let newerScrollRect = CGRect(x: 24, y: 88, width: 140, height: 18)

        let bridge = PassageHTMLWebViewBridge(themeColors: colors) { script, arguments, _ in
            if script == PassageHTMLBridgeScripts.activateDocumentScript {
                return ["ok": true]
            }
            if script == PassageHTMLBridgeScripts.applyHighlightsScript {
                let rev = (arguments["highlightRevision"] as? NSNumber)?.uint64Value ?? 0
                probe.revision = rev
                let count = (arguments["highlights"] as? [Any])?.count ?? -1
                probe.payloadCounts.append(count)
                if count == 0 { return ["mode": "overlay", "appliedCount": 0] }
                // Simulate a scroll-driven highlightRects message arriving before the reply resumes.
                let appliedNewer = probe.bridge?.applyNativeHighlightUpdate(
                    revision: rev,
                    sequence: 2,
                    rawRects: [["slot": 0, "x": 24, "y": 88, "w": 140, "h": 18]],
                    in: webView
                )
                XCTAssertEqual(appliedNewer, true)
                return [
                    "mode": "overlay",
                    "appliedCount": 1,
                    "skippedOutOfBoundsCount": 0,
                    "sequence": 1,
                    "rects": [["slot": 0, "x": 24, "y": 20, "w": 140, "h": 18]]
                ]
            }
            return ["ok": true]
        }
        probe.bridge = bridge
        defer { bridge.invalidate() }

        let url = URL(fileURLWithPath: "/tmp/synthetic-race.html")
        bridge.attach(webView: webView, selectionController: selection, themeColors: colors)
        bridge.handleDocumentWillLoad(documentURL: url, contentRevision: "r1", retryNonce: 0)
        bridge.handleDocumentNavigationDidFinish(documentURL: url, contentRevision: "r1")
        let ready = await waitUntil { selection.isReady }
        XCTAssertTrue(ready)

        let result = try await selection.setHighlights([
            PassageHighlight(id: "h1", utf16Range: NSRange(location: 0, length: 12), role: .sharedComment)
        ]).get()
        XCTAssertEqual(result.appliedCount, 1)
        XCTAssertGreaterThan(probe.revision, 0)

        let overlay = try XCTUnwrap(nativeOverlay(in: container))
        XCTAssertEqual(overlay.highlightRects.map(\.rect), [newerScrollRect])

        // Stale revision must be dropped even with a higher sequence number.
        XCTAssertFalse(
            bridge.applyNativeHighlightUpdate(
                revision: probe.revision &- 1,
                sequence: 99,
                rawRects: [["slot": 0, "x": 5, "y": 5, "w": 50, "h": 10]],
                in: webView
            )
        )
        XCTAssertEqual(overlay.highlightRects.map(\.rect), [newerScrollRect])

        // Duplicate or older sequence for the same revision must be dropped.
        XCTAssertFalse(
            bridge.applyNativeHighlightUpdate(
                revision: probe.revision,
                sequence: 2,
                rawRects: [["slot": 0, "x": 5, "y": 5, "w": 50, "h": 10]],
                in: webView
            )
        )
        XCTAssertEqual(overlay.highlightRects.map(\.rect), [newerScrollRect])

        // Next monotonic sequence updates the overlay.
        let nextRect = CGRect(x: 24, y: 120, width: 140, height: 18)
        XCTAssertTrue(
            bridge.applyNativeHighlightUpdate(
                revision: probe.revision,
                sequence: 3,
                rawRects: [["slot": 0, "x": 24, "y": 120, "w": 140, "h": 18]],
                in: webView
            )
        )
        XCTAssertEqual(overlay.highlightRects.map(\.rect), [nextRect])

        // The palette task runs after the queued clear, in the same generation.
        let clear = Task { @MainActor in await selection.setHighlights([]) }
        bridge.syncSelectionController(selection, themeColors: AppearancePreferences.default.snapshot(for: .dark).colors)
        _ = try await clear.value.get()
        let refreshed = await waitUntil { probe.payloadCounts.count >= 3 }
        XCTAssertTrue(refreshed)
        XCTAssertEqual(probe.payloadCounts.suffix(2), [0, 0])
        XCTAssertTrue(overlay.highlightRects.isEmpty)
    }

    // MARK: - [25.0] Text-Only Rects for Inline Markup & Multi-Paragraph Charts

    func testNativeOverlayEmitsTextOnlyRectsForInlineMarkupAndMultiParagraphCharts() async throws {
        let dirs = try makeWorkspace("HTMLNativeTextRects")
        defer { try? FileManager.default.removeItem(at: dirs.workspace) }

        let html = """
        <!doctype html><html><head><meta charset="utf-8"><style>
          body { margin: 16px; font: 15px/1.4 -apple-system, sans-serif; }
          #chart { width: 420px; height: 140px; margin: 12px 0; background: #eee; }
        </style></head><body>
          <p id="inline">Alpha <a href="#ref">linked</a> and <code>inlineCode</code> words.</p>
          <p id="p1">First paragraph before chart.</p>
          <div id="chart"><svg width="420" height="140"><rect width="420" height="140" fill="#446"/></svg></div>
          <p id="p2">Second paragraph after chart.</p>
        </body></html>
        """
        let url = try writeUTF8(html, to: "reports/inline-chart.html", in: dirs.root)
        let (container, webView, preview, bridge, selection) = try makePreview(ruleDir: dirs.ruleDir)
        defer { bridge.invalidate(); preview.invalidate() }

        await load(url, root: dirs.root, revision: "rev-1", preview: preview, bridge: bridge, selection: selection)
        let visible = try await selection.captureVisibleDocumentText().get().visibleText as NSString

        // 1. Inline markup must not emit overlapping element border boxes (no double-tinting).
        let inlineRange = visible.range(of: "Alpha linked and inlineCode words.")
        XCTAssertNotEqual(inlineRange.location, NSNotFound)
        _ = try await selection.setHighlights([
            PassageHighlight(id: "inline", utf16Range: inlineRange, role: .sharedComment)
        ]).get()
        let overlay = try XCTUnwrap(nativeOverlay(in: container))
        XCTAssertGreaterThanOrEqual(overlay.highlightRects.count, 3)
        let inlineRects = overlay.highlightRects.map(\.rect)
        for i in 0..<inlineRects.count {
            for j in (i + 1)..<inlineRects.count {
                let overlap = inlineRects[i].intersection(inlineRects[j])
                let overlapWidth = overlap.isNull ? 0 : overlap.width
                XCTAssertLessThanOrEqual(overlapWidth, 1.0, "Inline rects must not double-tint element border boxes: \(inlineRects[i]) vs \(inlineRects[j])")
            }
        }

        // 2. Multi-paragraph highlight spanning a chart must NOT tint the chart box itself.
        let p1Range = visible.range(of: "First paragraph before chart.")
        let p2Range = visible.range(of: "Second paragraph after chart.")
        XCTAssertNotEqual(p1Range.location, NSNotFound)
        XCTAssertNotEqual(p2Range.location, NSNotFound)
        let spanRange = NSRange(location: p1Range.location, length: NSMaxRange(p2Range) - p1Range.location)
        let span = try await selection.setHighlights([
            PassageHighlight(id: "span", utf16Range: spanRange, role: .privateNote)
        ]).get()
        XCTAssertEqual(span.appliedCount, 1)

        let blocksRaw = try await webView.callAsyncJavaScript(
            """
            return Object.fromEntries(['p1', 'chart', 'p2'].map(id => {
              const r = document.getElementById(id).getBoundingClientRect();
              return [id, { top: r.top, height: r.height }];
            }));
            """,
            arguments: [:],
            in: nil,
            contentWorld: bridge.contentWorld
        )
        let blocks = try XCTUnwrap(blocksRaw as? [String: [String: Double]])
        func frame(_ id: String) throws -> CGRect {
            let block = try XCTUnwrap(blocks[id])
            return try CGRect(x: 0, y: XCTUnwrap(block["top"]), width: 680, height: XCTUnwrap(block["height"]))
        }
        for paragraph in ["p1", "p2"] {
            let target = try frame(paragraph)
            XCTAssertTrue(overlay.highlightRects.contains { $0.rect.intersects(target) }, "Missing highlight on \(paragraph)")
        }
        let chartInterior = try frame("chart").insetBy(dx: 0, dy: 4)
        for item in overlay.highlightRects {
            XCTAssertFalse(
                item.rect.intersects(chartInterior),
                "Highlight rect must not cover intervening chart block: \(item.rect) vs chart \(chartInterior)"
            )
        }
    }

    func testNativeOverlayReachesLastTokenOfLongInlineQuote() async throws {
        let dirs = try makeWorkspace("HTMLLongInline")
        defer { try? FileManager.default.removeItem(at: dirs.workspace) }
        let html = """
        <!doctype html><style>
        body { margin:0; width:120px; font:16px/20px monospace }
        span { display:inline-block; width:20px }
        #tail { position:relative; left:250px }
        </style><body>\(String(repeating: "<span>a</span>", count: 2099))<span id="tail">z</span></body>
        """
        let url = try writeUTF8(html, to: "tokens.html", in: dirs.root)
        let (host, webView, preview, bridge, selection) = try makePreview(ruleDir: dirs.ruleDir)
        defer { bridge.invalidate(); preview.invalidate() }
        await load(url, root: dirs.root, revision: "tokens", preview: preview, bridge: bridge, selection: selection)
        let text = try await selection.captureVisibleDocumentText().get().visibleText
        XCTAssertEqual(text.utf16.count, 2100)
        _ = try await selection.setHighlights([
            PassageHighlight(id: "tokens", utf16Range: NSRange(location: 0, length: 2100), role: .sharedComment)
        ]).get()
        let overlay = try XCTUnwrap(nativeOverlay(in: host))
        XCTAssertFalse(overlay.highlightRects.isEmpty)
        XCTAssertFalse(overlay.highlightRects.contains { $0.rect.minX >= 250 })
        _ = try await webView.callAsyncJavaScript(
            "document.getElementById('tail').scrollIntoView();", arguments: [:], in: nil, contentWorld: bridge.contentWorld
        )
        let painted = await waitUntil { overlay.highlightRects.contains { $0.rect.minX >= 250 } }
        XCTAssertTrue(painted)
    }

    func testJumpSkipsEmptyRectsAndLocatesCollapsedEndOfDocument() async throws {
        let dirs = try makeWorkspace("HTMLJumpEnd")
        defer { try? FileManager.default.removeItem(at: dirs.workspace) }
        let html = """
        <!doctype html><div style="height:1200px"></div>
        <p><span style="font-size:0">x</span><span id="end">Final text</span></p>
        """
        let url = try writeUTF8(html, to: "end.html", in: dirs.root)
        let (_, webView, preview, bridge, selection) = try makePreview(ruleDir: dirs.ruleDir)
        defer { bridge.invalidate(); preview.invalidate() }
        await load(url, root: dirs.root, revision: "end", preview: preview, bridge: bridge, selection: selection)
        let text = try await selection.captureVisibleDocumentText().get().visibleText
        XCTAssertEqual(text, "xFinal text")
        let length = text.utf16.count
        for target in [NSRange(location: 0, length: length), NSRange(location: length, length: 0)] {
            _ = try await webView.callAsyncJavaScript("window.scrollTo(0, 0);", arguments: [:], in: nil, contentWorld: .page)
            let jump = try await selection.jump(to: target).get()
            XCTAssertTrue(jump.didScroll)
            XCTAssertEqual(jump.resolvedRange, target)
            let visible = try await webView.callAsyncJavaScript(
                """
                const r = document.getElementById('end').getBoundingClientRect();
                return r.top >= 0 && r.bottom <= innerHeight;
                """, arguments: [:], in: nil, contentWorld: .page
            )
            XCTAssertEqual(visible as? Bool, true)
        }
    }

    func testJumpPastHiddenHorizontalOverflowAndUnpaintedBoundaries() async throws {
        let dirs = try makeWorkspace("HTMLJumpBoundaries")
        defer { try? FileManager.default.removeItem(at: dirs.workspace) }
        let html = """
        <!doctype html><style>
        #panel { overflow-x: hidden; width: 300px; padding-left: 16px }
        #wide, #indent { white-space: nowrap; font: 16px monospace }
        #indent { padding-left: 160px }
        .gap { height: 1200px }
        </style>
        <div id="panel"><div class="gap"></div>
          <p id="wide">This single line of code is wider than the padded panel.</p>
          <p id="indent">Indented code example</p>
        </div>
        <div class="gap"></div><p>Alpha</p><p id="next">Beta</p>
        <div class="gap"></div><p id="space">Before&#8203;After</p>
        <div class="gap"></div><p id="last">Final text<span style="font-size:0">x</span></p>
        """
        let url = try writeUTF8(html, to: "boundaries.html", in: dirs.root)
        let (_, webView, preview, bridge, selection) = try makePreview(policy: .disabled, ruleDir: dirs.ruleDir)
        defer { bridge.invalidate(); preview.invalidate() }
        await load(url, root: dirs.root, revision: "boundaries", preview: preview, bridge: bridge, selection: selection)
        let text = try await selection.captureVisibleDocumentText().get().visibleText as NSString
        let wide = text.range(of: "This single line of code is wider than the padded panel.")
        let indent = text.range(of: "Indented code example")
        let space = text.range(of: "\u{200B}")
        let boundary = text.range(of: "\nBeta")
        XCTAssertNotEqual(wide.location, NSNotFound)
        XCTAssertNotEqual(indent.location, NSNotFound)
        XCTAssertNotEqual(space.location, NSNotFound)
        XCTAssertNotEqual(boundary.location, NSNotFound)
        XCTAssertTrue(text.hasSuffix("Final textx"))
        let targets: [(String, NSRange)] = [
            ("wide", wide),
            ("indent", indent),
            ("space", NSRange(location: space.location, length: 0)),
            ("last", NSRange(location: text.length - 1, length: 0)),
            ("next", NSRange(location: boundary.location, length: 0)),
            ("next", NSRange(location: boundary.location, length: 1)),
            ("last", NSRange(location: text.length, length: 0))
        ]
        for (id, target) in targets {
            _ = try await webView.callAsyncJavaScript("window.scrollTo(0, 0);", arguments: [:], in: nil, contentWorld: bridge.contentWorld)
            let jump = try await selection.jump(to: target).get()
            XCTAssertTrue(jump.didScroll, id)
            XCTAssertEqual(jump.resolvedRange, target)
            let visible = try await webView.callAsyncJavaScript(
                """
                const panel = document.getElementById('panel');
                const target = document.getElementById(id);
                const r = target.getBoundingClientRect();
                if (id === 'indent') {
                  const range = document.createRange();
                  range.selectNodeContents(target);
                  const line = range.getBoundingClientRect();
                  const edge = panel.getBoundingClientRect().right;
                  if (!(line.width < panel.clientWidth && line.left < edge && line.right > edge + 1)) return false;
                }
                return panel.scrollWidth > panel.clientWidth && panel.scrollLeft === 0 &&
                  r.top >= 0 && r.bottom <= innerHeight;
                """, arguments: ["id": id], in: nil, contentWorld: bridge.contentWorld
            )
            XCTAssertEqual(visible as? Bool, true, id)
        }
    }

    // MARK: - [25.1, 25.2] Overflow Container Clipping, Sticky Header Occlusion & Viewport Client Bounds

    func testNativeOverlayClipsToOverflowContainerAndStickyHeader() async throws {
        let dirs = try makeWorkspace("HTMLNativeClipOcclude")
        defer { try? FileManager.default.removeItem(at: dirs.workspace) }

        let html = """
        <!doctype html><html><head><meta charset="utf-8"><style>
          body { margin: 0; font: 15px/1.4 -apple-system, sans-serif; }
          #sticky { position: fixed; top: 0; left: 0; right: 0; height: 48px; background: #fff; z-index: 20; }
          #box { margin: 64px 16px 16px; width: 240px; height: 80px; overflow: auto; border: 2px solid #999; }
        </style></head><body>
          <header id="sticky"><span>Pinned Header</span></header>
          <div id="box">
            <div style="height: 180px;">Above fold</div>
            <p id="clipped">Passage inside scrollable container.</p>
            <div style="height: 180px;">Below fold</div>
          </div>
          <p id="under" style="margin: 16px;">Passage that scrolls beneath sticky header.</p>
          <div style="height: 900px;"></div>
        </body></html>
        """
        let url = try writeUTF8(html, to: "reports/clip.html", in: dirs.root)
        let (container, webView, preview, bridge, selection) = try makePreview(ruleDir: dirs.ruleDir)
        defer { bridge.invalidate(); preview.invalidate() }

        await load(url, root: dirs.root, revision: "rev-1", preview: preview, bridge: bridge, selection: selection)
        let visible = try await selection.captureVisibleDocumentText().get().visibleText as NSString

        // 1. Highlight scrolled out of an overflow container emits no rects until scrolled into view.
        let clippedRange = visible.range(of: "Passage inside scrollable container.")
        XCTAssertNotEqual(clippedRange.location, NSNotFound)
        _ = try await selection.setHighlights([
            PassageHighlight(id: "clip", utf16Range: clippedRange, role: .sharedComment)
        ]).get()
        XCTAssertTrue(nativeOverlay(in: container)?.highlightRects.isEmpty ?? true)

        let jump = try await selection.jump(to: clippedRange).get()
        XCTAssertTrue(jump.didScroll)
        let inside = try await webView.callAsyncJavaScript(
            """
            const panel = document.getElementById('box');
            const top = panel.getBoundingClientRect().top + panel.clientTop;
            const range = document.createRange();
            range.selectNodeContents(document.getElementById('clipped'));
            const r = range.getBoundingClientRect();
            return panel.scrollTop > 0 && r.top >= Math.max(top, 0) &&
              r.bottom <= Math.min(top + panel.clientHeight, innerHeight);
            """, arguments: [:], in: nil, contentWorld: bridge.contentWorld
        )
        XCTAssertEqual(inside as? Bool, true)
        let revealed = await waitUntil { !(self.nativeOverlay(in: container)?.highlightRects.isEmpty ?? true) }
        XCTAssertTrue(revealed)
        let overlay = try XCTUnwrap(nativeOverlay(in: container))

        let boxRaw = try await webView.callAsyncJavaScript(
            """
            const b = document.getElementById('box');
            const r = b.getBoundingClientRect();
            const cw = document.documentElement.clientWidth;
            const ch = document.documentElement.clientHeight;
            return { left: r.left + b.clientLeft, top: r.top + b.clientTop, width: b.clientWidth, height: b.clientHeight, cw: cw, ch: ch };
            """,
            arguments: [:],
            in: nil,
            contentWorld: bridge.contentWorld
        )
        let boxInfo = try XCTUnwrap(boxRaw as? [String: Any])
        let boxClip = CGRect(
            x: (boxInfo["left"] as? NSNumber)?.doubleValue ?? 0,
            y: (boxInfo["top"] as? NSNumber)?.doubleValue ?? 0,
            width: (boxInfo["width"] as? NSNumber)?.doubleValue ?? 0,
            height: (boxInfo["height"] as? NSNumber)?.doubleValue ?? 0
        ).insetBy(dx: -1, dy: -1)
        let clientW = CGFloat((boxInfo["cw"] as? NSNumber)?.doubleValue ?? 680)
        let clientH = CGFloat((boxInfo["ch"] as? NSNumber)?.doubleValue ?? 360)

        for item in overlay.highlightRects {
            XCTAssertTrue(boxClip.contains(item.rect), "Clipped rect \(item.rect) escaped overflow padding box \(boxClip)")
            XCTAssertLessThanOrEqual(item.rect.maxX, clientW + 0.5)
            XCTAssertLessThanOrEqual(item.rect.maxY, clientH + 0.5)
        }

        // Script can scroll hidden overflow, but readers cannot scroll it back.
        for overflow in ["clip", "hidden"] {
            _ = try await webView.callAsyncJavaScript(
                """
                const box = document.getElementById('box');
                box.scrollTop = 0;
                box.style.overflow = overflow;
                """, arguments: ["overflow": overflow], in: nil, contentWorld: .page
            )
            let blocked = try await selection.jump(to: clippedRange).get()
            XCTAssertFalse(blocked.didScroll, overflow)
            let offset = try await webView.callAsyncJavaScript(
                "return document.getElementById('box').scrollTop;", arguments: [:], in: nil, contentWorld: .page
            )
            XCTAssertEqual(offset as? Int, 0, overflow)
        }
        _ = try await webView.callAsyncJavaScript("window.scrollTo(0, 0);", arguments: [:], in: nil, contentWorld: .page)

        // 2. Highlight scrolled completely behind the sticky header is occluded and hidden.
        let underRange = visible.range(of: "Passage that scrolls beneath sticky header.")
        XCTAssertNotEqual(underRange.location, NSNotFound)
        _ = try await selection.setHighlights([
            PassageHighlight(id: "under", utf16Range: underRange, role: .privateNote)
        ]).get()
        XCTAssertFalse(overlay.highlightRects.isEmpty)

        _ = try await webView.callAsyncJavaScript(
            """
            const el = document.getElementById('under');
            const r = el.getBoundingClientRect();
            window.scrollTo(0, Math.max(0, window.scrollY + r.top - 10));
            """,
            arguments: [:],
            in: nil,
            contentWorld: .page
        )
        let occluded = await waitUntil { overlay.highlightRects.isEmpty && overlay.isHidden }
        XCTAssertTrue(occluded, "Highlight completely behind sticky header must not paint over it.")
    }

    // MARK: - [25.3] Layout Refresh Without Scroll or DOM Mutation

    func testNativeOverlayRefreshesOnCSSOMReflowTransitionEndImageLoadAndDetailsToggle() async throws {
        let dirs = try makeWorkspace("HTMLNativeLayoutRefresh")
        defer { try? FileManager.default.removeItem(at: dirs.workspace) }

        let html = """
        <!doctype html><html><head><meta charset="utf-8"><style>
          body { margin: 16px; font: 15px/1.4 -apple-system, sans-serif; }
          #cssom-spacer { height: 0px; }
          #anim-spacer { height: 0px; transition: height 80ms linear; }
          #media { display: block; }
        </style></head><body>
          <div id="cssom-spacer"></div>
          <div id="anim-spacer"></div>
          <img id="media" alt="">
          <details id="acc"><summary>Expandable</summary><div style="height: 80px;">Expanded body</div></details>
          <p id="target">Target passage tracked across layout changes.</p>
          <div style="height: 600px;"></div>
        </body></html>
        """
        let url = try writeUTF8(html, to: "reports/layout-refresh.html", in: dirs.root)
        let (container, webView, preview, bridge, selection) = try makePreview(ruleDir: dirs.ruleDir)
        defer { bridge.invalidate(); preview.invalidate() }

        await load(url, root: dirs.root, revision: "rev-1", preview: preview, bridge: bridge, selection: selection)
        let visible = try await selection.captureVisibleDocumentText().get().visibleText as NSString
        let targetRange = visible.range(of: "Target passage tracked across layout changes.")
        XCTAssertNotEqual(targetRange.location, NSNotFound)

        _ = try await selection.setHighlights([
            PassageHighlight(id: "target", utf16Range: targetRange, role: .sharedComment)
        ]).get()
        let overlay = try XCTUnwrap(nativeOverlay(in: container))
        let y0 = try XCTUnwrap(overlay.highlightRects.map(\.rect.minY).min())

        // 1. CSSOM rule edit produces ZERO DOM mutations; ResizeObserver must refresh rects.
        _ = try await webView.callAsyncJavaScript(
            "document.styleSheets[0].cssRules[1].style.height = '50px';",
            arguments: [:],
            in: nil,
            contentWorld: .page
        )
        let moved1 = await waitUntil { (overlay.highlightRects.map(\.rect.minY).min() ?? 0) >= y0 + 40 }
        XCTAssertTrue(moved1, "CSSOM reflow without DOM mutation should refresh overlay rects.")
        let y1 = try XCTUnwrap(overlay.highlightRects.map(\.rect.minY).min())

        // Offscreen WebKit can suspend its animation clock. Finish the real CSS
        // transition explicitly and let the bridge observe the resulting layout.
        _ = try await webView.callAsyncJavaScript(
            """
            const spacer = document.getElementById("anim-spacer");
            document.styleSheets[0].cssRules[2].style.height = '60px';
            for (const transition of spacer.getAnimations()) transition.finish();
            if (spacer.offsetHeight !== 60) throw new Error('Spacer did not reach its final size');
            """,
            arguments: [:],
            in: nil,
            contentWorld: .page
        )
        let moved2 = await waitUntil { (overlay.highlightRects.map(\.rect.minY).min() ?? 0) >= y1 + 50 }
        XCTAssertTrue(moved2, "CSS transition completion should refresh overlay rects.")
        let y2 = try XCTUnwrap(overlay.highlightRects.map(\.rect.minY).min())

        // 3. Inline SVG image load without explicit attributes must refresh rects via capturing load/ResizeObserver.
        _ = try await webView.callAsyncJavaScript(
            """
            const svg = "<svg xmlns='http://www.w3.org/2000/svg' width='160' height='70'><rect width='160' height='70' fill='#246'/></svg>";
            document.getElementById('media').src = 'data:image/svg+xml;charset=utf-8,' + encodeURIComponent(svg);
            """,
            arguments: [:],
            in: nil,
            contentWorld: .page
        )
        let moved3 = await waitUntil { (overlay.highlightRects.map(\.rect.minY).min() ?? 0) >= y2 + 60 }
        XCTAssertTrue(moved3, "Image load should refresh overlay rects without scrolling.")
        let y3 = try XCTUnwrap(overlay.highlightRects.map(\.rect.minY).min())

        // 4. <details> toggle must refresh rects.
        _ = try await webView.callAsyncJavaScript(
            "document.getElementById('acc').open = true;",
            arguments: [:],
            in: nil,
            contentWorld: .page
        )
        let moved4 = await waitUntil { (overlay.highlightRects.map(\.rect.minY).min() ?? 0) >= y3 + 60 }
        XCTAssertTrue(moved4, "Details toggle should refresh overlay rects.")
    }
}
