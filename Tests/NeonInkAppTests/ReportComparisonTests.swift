import AppKit
@testable import NeonInk
import NeonInkCore
import NeonInkRendering
import SwiftUI
import WebKit
import XCTest

@MainActor
final class ReportComparisonTests: XCTestCase {
    func testComparisonIdentitySeparatesEqualLengthCanonicalEditsEvenWithMatchingHashes() {
        let a = "a\u{301}\u{323}"
        let b = "a\u{323}\u{301}"
        func key(_ prior: String, _ current: String) -> DiffInputKey {
            DiffInputKey(prior: prior, current: current, format: .html, limits: .default)
        }
        let original = key(a, a)
        XCTAssertEqual(original, key(a, a))
        XCTAssertEqual(original.hashValue, key(a, b).hashValue)
        XCTAssertEqual(Set([original, key(a, b), key(b, a)]).count, 3)
    }

    func testChangeNavigationNamesDestinationAndLineOnce() {
        XCTAssertEqual(DocumentFormat.html.changeJumpDestination, "Source")
        XCTAssertEqual(DocumentFormat.markdown.changeJumpDestination, "Reader")
        let body = "\n" + String(repeating: "same\n", count: 8) + "# Rollout\n"
        let result = DocumentDiffEngine.diff(prior: "old" + body + "before", current: "new" + body + "after")
        XCTAssertEqual(result.hunks.map(\.changeTitle), ["Line 1", "Rollout"])
        XCTAssertEqual(result.hunks.first?.changeMenuTitle(number: 1), "1. Line 1")
        XCTAssertEqual(result.hunks.last?.changeMenuTitle(number: 2), "2. Rollout · line 11")
    }

    func testOnlyRenderedReportsNeedBannerWhenSourceAlreadyExplainsEmptyDiff() {
        let tail = String(repeating: "x", count: 2_000)
        let limits = DocumentDiffLimits(maxInputBytes: 1_024, fallbackPreviewBytes: 1_024)
        for format in [DocumentFormat.markdown, .html] {
            for (before, after) in [("a\n", "a\r\n"), (tail + "a", tail + "b")] {
                let result = DocumentDiffEngine.diff(prior: before, current: after, format: format, limits: limits)
                XCTAssertTrue(result.hunks.isEmpty)
                XCTAssertNotNil(result.fallbackMessage)
                XCTAssertNil(result.comparisonBanner(showReportSource: true))
                XCTAssertEqual(result.comparisonBanner(showReportSource: false), format == .html ? result.fallbackMessage : nil)
            }
            let preview = DocumentDiffEngine.diff(prior: "a\n" + tail, current: "b\n" + tail, format: format, limits: limits)
            XCTAssertNotNil(preview.comparisonBanner(showReportSource: true))
            XCTAssertNotNil(preview.comparisonBanner(showReportSource: false))
        }
    }

    func testCancelledComparisonTaskThrowsInsideBackgroundDiff() async throws {
        let body = String(repeating: "a", count: 150_000)
        let task = Task { @MainActor in
            try await DocumentDiffResult.computeDiff(prior: body, current: body + "b", format: .markdown, limits: .default)
        }
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("The worker lost the comparison task’s cancellation")
        } catch is CancellationError {}
    }

    func testLinkedRevisionsUseIndependentIsolatedPagesWithoutWritingFiles() async throws {
        try await checkRevisions(scripts: false)
        try await checkRevisions(scripts: true)
    }

    func testRenderedContinuityAcrossSourceAndWindowSizes() async throws {
        XCTAssertEqual(ReportSheetSizing(parentWidth: 1562).width, 1040)
        XCTAssertEqual(ReportSheetSizing(parentWidth: 920).width, 856)
        XCTAssertEqual(ReportSheetSizing(parentWidth: 820).width, 760)
        let comparison = DocumentChangesView(
            title: "Exposure", relativePath: "Exposure.html", format: .html,
            priorText: "<!doctype html><body style='height:4000px'>Night 01</body>",
            currentText: "<!doctype html><body style='height:7000px'>Night 02</body>",
            priorLabel: "Review version (f14145c)", currentLabel: "Current version (b67eddf)",
            themeSnapshot: AppearancePreferences.default.snapshot(for: .light), pair: .reviewBaseline, onClose: {}
        )
        let host = NSHostingView(rootView: comparison)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1040, height: 680),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.contentView = nil; window.close() }

        func settle(_ width: CGFloat) async throws {
            window.setContentSize(NSSize(width: width, height: 680))
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(80))
            host.layoutSubtreeIfNeeded()
        }
        func descendants(_ view: NSView) -> [NSView] {
            [view] + view.subviews.flatMap { descendants($0) }
        }
        func picker(_ prefix: String) throws -> NSSegmentedControl {
            try XCTUnwrap(descendants(host).compactMap { $0 as? NSSegmentedControl }.first {
                $0.segmentCount > 0 && $0.label(forSegment: 0)?.hasPrefix(prefix) == true
            }, prefix)
        }
        func select(_ prefix: String, _ index: Int) throws {
            let control = try picker(prefix)
            control.selectedSegment = index
            XCTAssertTrue(control.sendAction(control.action, to: control.target))
            host.layoutSubtreeIfNeeded()
        }
        func modeFrame() throws -> NSRect {
            let mode = try picker("Rendered")
            return mode.convert(mode.bounds, to: host)
        }
        try await settle(1040)
        let pair = try XCTUnwrap(descendants(host).compactMap { $0 as? ReportPairHost }.first)
        let pages = pair.subviews.compactMap { $0 as? WKWebView }
        guard pages.count == 2 else { return XCTFail("Expected two comparison panes, found \(pages.count)") }
        for page in pages {
            XCTAssertEqual(page.frame.width, 520, accuracy: 1)
            XCTAssertFalse(page.isHidden)
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while pages.contains(where: { $0.url == nil || $0.isLoading }), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(40))
        }
        XCTAssertTrue(pages.allSatisfy { $0.url != nil && !$0.isLoading })
        pair.preferences.linked = false
        try await settle(760)
        try select("Review", 0)
        try await settle(760)
        let offsets = [640.0, 2100.0]
        for (page, offset) in zip(pages, offsets) {
            _ = try await page.callAsyncJavaScript("window.scrollTo(0, y)", arguments: ["y": offset], in: nil, contentWorld: .defaultClient)
        }
        for _ in 0..<2 {
            let frame = try modeFrame()
            try select("Rendered", 1)
            try await settle(760)
            XCTAssertTrue(pair.isHiddenOrHasHiddenAncestor)
            XCTAssertEqual(try modeFrame(), frame)
            try select("Rendered", 0)
            try await settle(760)
            XCTAssertEqual(try picker("Review").selectedSegment, 0)
            XCTAssertIdentical(descendants(host).compactMap { $0 as? ReportPairHost }.first, pair)
            XCTAssertFalse(pair.preferences.linked)
            XCTAssertFalse(pages[0].isHiddenOrHasHiddenAncestor)
            XCTAssertTrue(pages[1].isHidden)
            try await settle(1040)
            XCTAssertEqual(try picker("One at a time").selectedSegment, 1)
            XCTAssertFalse(pages[1].isHidden)
            for (page, offset) in zip(pages, offsets) {
                let value = try await page.callAsyncJavaScript("return window.scrollY", arguments: [:], in: nil, contentWorld: .defaultClient)
                XCTAssertEqual(value as? Double, offset)
            }
            try await settle(760)
        }
        try await settle(1040)

        // The toggle alone must resynchronize the panes, without a resize,
        // mode switch or scroll event to trigger another representable update.
        func fraction(_ page: WKWebView) async throws -> Double {
            let value = try await page.callAsyncJavaScript(
                "return window.scrollY / (document.scrollingElement.scrollHeight - document.scrollingElement.clientHeight)",
                arguments: [:], in: nil, contentWorld: .defaultClient
            )
            return try XCTUnwrap(value as? Double)
        }
        let original = try await fraction(pages[0])
        let destination = try await fraction(pages[1])
        XCTAssertGreaterThan(abs(original - destination), 0.02)
        pair.preferences.linked = true
        let timeout = ContinuousClock.now.advanced(by: .seconds(3))
        var synced = original
        while abs(synced - destination) > 0.002, ContinuousClock.now < timeout {
            try await Task.sleep(for: .milliseconds(50))
            synced = try await fraction(pages[0])
        }
        XCTAssertEqual(synced, destination, accuracy: 0.002)
        try select("One at a time", 0)
        try await settle(760)
        try await settle(1040)
        XCTAssertEqual(try picker("One at a time").selectedSegment, 0)
        XCTAssertEqual(try picker("Review").selectedSegment, 0)
    }

    func testAccessibleOnlyEditRemainsDiscoverable() {
        let prior = "<svg role='img' aria-label='Before'></svg>"
        let current = "<svg role='img' aria-label='After'></svg>"
        let result = DocumentDiffEngine.diff(prior: prior, current: current, format: .html)
        XCTAssertEqual(ReportComparisonView.sourceLabel(count: result.summary.totalHunks), "1 source change")
        XCTAssertEqual(ReportComparisonView.sourceLabel(count: 3), "3 source changes")
        XCTAssertEqual(result.hunks.first?.lines.last?.displayText, current)
    }

    /// Keeps a synthetic wheel event away from WebKit after the app's monitors see it.
    private final class WheelSinkWindow: NSWindow {
        override func sendEvent(_ event: NSEvent) {
            if event.type != .scrollWheel { super.sendEvent(event) }
        }
    }

    func testWheelOverOnePageMovesTheOtherOnlyWhileLinked() async throws {
        let prior = preview("Earlier", scripts: false)
        let current = preview("Later", scripts: false)
        let host = ReportPairHost(prior: prior, current: current)
        host.frame = NSRect(x: 0, y: 0, width: 920, height: 440)
        let window = WheelSinkWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let content = NSView(frame: host.frame)
        window.contentView = content
        content.addSubview(host)
        defer { window.close() }
        defer { host.stop() }
        try await load(host, [prior, current])

        func turnWheel(over pane: ReportRevisionPreview) throws {
            let wheel = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: -40, wheel2: 0, wheel3: 0))
            // The window number. Without it the event belongs to no window.
            try wheel.setIntegerValueField(XCTUnwrap(CGEventField(rawValue: 51)), value: Int64(window.windowNumber))
            let event = try XCTUnwrap(NSEvent(cgEvent: wheel))
            XCTAssertEqual(event.type, .scrollWheel)
            guard event.window === window else {
                XCTFail("AppKit did not deliver the wheel event to the test window")
                throw CancellationError()
            }
            // AppKit picks the event's place in the window, so bring the page to it.
            let page = pane.webView
            let center = page.convert(NSPoint(x: page.bounds.midX, y: page.bounds.midY), to: nil)
            host.setFrameOrigin(NSPoint(x: host.frame.minX + event.locationInWindow.x - center.x,
                                        y: host.frame.minY + event.locationInWindow.y - center.y))
            XCTAssertTrue(page.bounds.contains(page.convert(event.locationInWindow, from: nil)))
            NSApplication.shared.sendEvent(event)
        }

        try await scroll(prior, to: 640)
        let untouched = try await offset(current)
        XCTAssertEqual(untouched, 0, "The other page moved before any input")
        try turnWheel(over: prior)
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while try await abs(offset(current) - 640) > 2, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        let linked = try await offset(current)
        XCTAssertEqual(linked, 640, accuracy: 2, "The wheel did not move the linked page")

        host.preferences.linked = false
        host.update(singleSide: nil, linked: false)
        try await scroll(prior, to: 1200)
        try turnWheel(over: prior)
        // Linked scrolling follows for 350 ms after the last input.
        try await Task.sleep(for: .milliseconds(500))
        let source = try await offset(prior)
        let unlinked = try await offset(current)
        XCTAssertEqual(source, 1200, accuracy: 2)
        XCTAssertEqual(unlinked, 640, accuracy: 2)
    }

    private func preview(_ name: String, scripts: Bool) -> ReportRevisionPreview {
        ReportRevisionPreview(source: """
        <!DOCTYPE html><html><body style="height:4000px">
        <h1>\(name)</h1>
        <script>document.querySelector("h1").textContent += " active"</script>
        </body></html>
        """, revision: name, policy: HTMLPreviewJavaScriptPolicy(isEnabled: scripts))
    }

    private func load(_ host: ReportPairHost, _ panes: [ReportRevisionPreview]) async throws {
        host.layoutSubtreeIfNeeded()
        var completed = Set<String>()
        var failed = false
        for pane in panes {
            pane.isolation.onDocumentNavigationDidFinish = { _, revision in
                if let revision { completed.insert(revision) }
            }
        }
        host.start { failed = true }
        let deadline = ContinuousClock.now.advanced(by: .seconds(7))
        while completed.count < 2, !failed, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertFalse(failed)
        XCTAssertEqual(completed, Set(panes.map(\.revision)))
    }

    private func offset(_ pane: ReportRevisionPreview) async throws -> Double {
        try await pane.webView.callAsyncJavaScript(
            "return document.scrollingElement.scrollTop", arguments: [:], in: nil, contentWorld: .defaultClient
        ) as? Double ?? -1
    }

    private func scroll(_ pane: ReportRevisionPreview, to offset: Int) async throws {
        _ = try await pane.webView.callAsyncJavaScript(
            "window.scrollTo(0, y)", arguments: ["y": offset], in: nil, contentWorld: .defaultClient
        )
    }

    private func checkRevisions(scripts: Bool) async throws {
        let prior = preview("Earlier", scripts: scripts)
        let current = preview("Later", scripts: scripts)
        let host = ReportPairHost(prior: prior, current: current)
        host.frame = NSRect(x: 0, y: 0, width: 920, height: 440)
        defer { host.stop() }
        try await load(host, [prior, current])
        XCTAssertEqual(prior.webView.frame.width, current.webView.frame.width)
        XCTAssertFalse(prior.webView.isHidden)
        for pane in [prior, current] {
            XCTAssertTrue(pane.isolation.hasInstalledContentRules)
            XCTAssertFalse(FileManager.default.fileExists(atPath: pane.documentURL.path))
            XCTAssertFalse(pane.webView.configuration.websiteDataStore.isPersistent)
            let heading = try await pane.webView.callAsyncJavaScript(
                "return document.querySelector('h1').textContent", arguments: [:], in: nil, contentWorld: .defaultClient
            )
            XCTAssertEqual(heading as? String, pane.revision + (scripts ? " active" : ""))
        }
        try await scroll(prior, to: 640)
        await host.synchronize(from: .prior)
        let linked = try await offset(current)
        XCTAssertEqual(linked, 640, accuracy: 2)
        let fits = try await prior.webView.callAsyncJavaScript("""
        document.body.style.height = "auto";
        return document.scrollingElement.scrollHeight <= document.scrollingElement.clientHeight;
        """, arguments: [:], in: nil, contentWorld: .defaultClient)
        XCTAssertEqual(fits as? Bool, true)
        await host.synchronize(from: .prior)
        let preserved = try await offset(current)
        XCTAssertEqual(preserved, linked, accuracy: 2)
        _ = try await prior.webView.callAsyncJavaScript("""
        document.body.style.height = "4000px";
        window.scrollTo(0, 0);
        """, arguments: [:], in: nil, contentWorld: .defaultClient)
        await host.synchronize(from: .prior)
        let reset = try await offset(current)
        XCTAssertEqual(reset, 0)
        _ = try await prior.webView.callAsyncJavaScript("window.scrollTo(0, 640)", arguments: [:], in: nil, contentWorld: .defaultClient)
        host.preferences.linked = false
        host.update(singleSide: .current, linked: false)
        host.layoutSubtreeIfNeeded()
        XCTAssertTrue(prior.webView.isHidden)
        XCTAssertEqual(current.webView.frame.width, host.bounds.width)
        try await scroll(current, to: 100)
        await host.synchronize(from: .current)
        let unlinked = try await offset(prior)
        XCTAssertEqual(unlinked, 640, accuracy: 2)
        host.preferences.linked = true
        host.update(singleSide: .current, active: false, linked: true)
        host.update(singleSide: .current, active: true, linked: true)
        let resumed = ContinuousClock.now.advanced(by: .seconds(3))
        while try await offset(prior) != 100, ContinuousClock.now < resumed {
            try await Task.sleep(for: .milliseconds(50))
        }
        let relinked = try await offset(prior)
        XCTAssertEqual(relinked, 100, accuracy: 2)
    }
}
