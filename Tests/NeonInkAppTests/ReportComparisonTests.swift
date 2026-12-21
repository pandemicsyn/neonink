import AppKit
@testable import NeonInk
import NeonInkCore
import WebKit
import XCTest

@MainActor
final class ReportComparisonTests: XCTestCase {
    func testLinkedRevisionsUseIndependentIsolatedPagesWithoutWritingFiles() async throws {
        try await checkRevisions(scripts: false)
        try await checkRevisions(scripts: true)
    }

    func testAccessibleOnlyEditRemainsDiscoverable() {
        let prior = "<svg role='img' aria-label='Before'></svg>"
        let current = "<svg role='img' aria-label='After'></svg>"
        let result = DocumentDiffEngine.diff(prior: prior, current: current, format: .html)
        XCTAssertEqual(ReportComparisonView.sourceLabel(count: result.summary.totalHunks), "1 source change")
        XCTAssertEqual(ReportComparisonView.sourceLabel(count: 3), "3 source changes")
        XCTAssertEqual(result.hunks.first?.lines.last?.displayText, current)
    }

    private func checkRevisions(scripts: Bool) async throws {
        let policy = HTMLPreviewJavaScriptPolicy(isEnabled: scripts)
        func preview(_ name: String) -> ReportRevisionPreview {
            ReportRevisionPreview(source: """
            <!DOCTYPE html><html><body style="height:4000px">
            <h1>\(name)</h1>
            <script>document.querySelector("h1").textContent += " active"</script>
            </body></html>
            """, revision: name, policy: policy)
        }
        let prior = preview("Earlier")
        let current = preview("Later")
        let host = ReportPairHost(prior: prior, current: current)
        host.frame = NSRect(x: 0, y: 0, width: 920, height: 440)
        host.layoutSubtreeIfNeeded()
        var completed = Set<String>()
        var failed = false
        for pane in [prior, current] {
            pane.isolation.onDocumentNavigationDidFinish = { _, revision in
                if let revision { completed.insert(revision) }
            }
        }
        host.start { failed = true }
        defer { host.stop() }
        let deadline = ContinuousClock.now.advanced(by: .seconds(7))
        while completed.count < 2, !failed, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertFalse(failed)
        XCTAssertEqual(completed, ["Earlier", "Later"])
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
        func offset(_ pane: ReportRevisionPreview) async throws -> Double {
            try await pane.webView.callAsyncJavaScript(
                "return document.scrollingElement.scrollTop", arguments: [:], in: nil, contentWorld: .defaultClient
            ) as? Double ?? -1
        }
        _ = try await prior.webView.callAsyncJavaScript("window.scrollTo(0, 640)", arguments: [:], in: nil, contentWorld: .defaultClient)
        await host.synchronize(from: .prior)
        let linked = try await offset(current)
        XCTAssertEqual(linked, 640, accuracy: 2)
        host.update(linked: false, singleSide: .current)
        host.layoutSubtreeIfNeeded()
        XCTAssertTrue(prior.webView.isHidden)
        XCTAssertEqual(current.webView.frame.width, host.bounds.width)
        _ = try await current.webView.callAsyncJavaScript("window.scrollTo(0, 100)", arguments: [:], in: nil, contentWorld: .defaultClient)
        await host.synchronize(from: .current)
        let unlinked = try await offset(prior)
        XCTAssertEqual(unlinked, 640, accuracy: 2)
    }
}
