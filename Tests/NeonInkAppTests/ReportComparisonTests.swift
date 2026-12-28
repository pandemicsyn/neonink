import AppKit
@testable import NeonInk
import NeonInkCore
import NeonInkRendering
import SwiftUI
import WebKit
import XCTest

@MainActor
final class ReportComparisonTests: XCTestCase {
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

        func resize(_ width: CGFloat, line: UInt = #line, until ready: () -> Bool) async throws {
            window.setContentSize(NSSize(width: width, height: 680))
            try await waitFor({
                host.layoutSubtreeIfNeeded()
                return ready()
            }, message: "Comparison layout didn't update at \(width)", line: line)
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
        try await resize(1040) { self.firstSubview(of: ReportPairHost.self, in: host)?.bounds.width == 1040 }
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
        try await resize(760) { pages[0].isHidden && pages[1].frame.width == 760 }
        try select("Review", 0)
        try await waitFor {
            host.layoutSubtreeIfNeeded()
            return !pages[0].isHidden && pages[1].isHidden
        }
        let offsets = [640.0, 2100.0]
        for (page, offset) in zip(pages, offsets) {
            _ = try await page.callAsyncJavaScript("window.scrollTo(0, y)", arguments: ["y": offset], in: nil, contentWorld: .defaultClient)
        }
        let frame = try modeFrame()
        try select("Rendered", 1)
        try await waitFor {
            host.layoutSubtreeIfNeeded()
            return pair.isHiddenOrHasHiddenAncestor
        }
        XCTAssertEqual(try modeFrame(), frame)
        try select("Rendered", 0)
        try await waitFor {
            host.layoutSubtreeIfNeeded()
            return !pages[0].isHiddenOrHasHiddenAncestor && pages[1].isHidden
        }
        XCTAssertEqual(try picker("Review").selectedSegment, 0)
        XCTAssertIdentical(firstSubview(of: ReportPairHost.self, in: host), pair)
        XCTAssertFalse(pair.preferences.linked)
        try await resize(1040) { !pages[1].isHidden && pages[1].frame.width == 520 }
        XCTAssertEqual(try picker("One at a time").selectedSegment, 1)
        for (page, offset) in zip(pages, offsets) {
            let value = try await page.callAsyncJavaScript("return window.scrollY", arguments: [:], in: nil, contentWorld: .defaultClient)
            XCTAssertEqual(value as? Double, offset)
        }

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
        try await resize(760) { pages[0].frame.width == 760 && pages[1].isHidden }
        try await resize(1040) { pages[0].frame.width == 1040 && pages[1].isHidden }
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
