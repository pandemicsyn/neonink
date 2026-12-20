import AppKit
@testable import NeonInk
import NeonInkCore
import SwiftUI
import WebKit
import XCTest

@MainActor
final class HTMLPreviewSettingsTests: XCTestCase {
    func testOpenReportTracksAppStorageAcrossTogglesAndRevisions() async throws {
        let suite = "app.neonink.tests.html.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }

        let key = HTMLPreviewPreferences.javaScriptEnabledKey
        XCTAssertNil(defaults.object(forKey: key))
        var finishedRevision: String?
        func report(_ revision: String, at library: URL? = nil) throws -> some View {
            let folder = library ?? root
            let url = folder.appending(path: "report.html")
            let html = "<title>Static \(revision)</title><script>document.title = 'Interactive \(revision)'</script>"
            try html.write(to: url, atomically: true, encoding: .utf8)
            return IsolatedHTMLPreviewView(
                documentURL: url, libraryRootURL: folder, contentRevision: revision,
                themeSnapshot: AppearancePreferences.default.snapshot(for: .light),
                onBlockedNavigation: { XCTFail($0) }, onViewSource: {},
                onStateChange: { state in
                    if case .failed(let failure) = state { XCTFail(failure.message) }
                },
                onDocumentNavigationDidFinish: { _, revision in finishedRevision = revision }
            ).defaultAppStorage(defaults)
        }

        let host = try NSHostingView(rootView: report("one"))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 460),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        func webView(in view: NSView) -> WKWebView? {
            if let web = view as? WKWebView { return web }
            for child in view.subviews {
                if let web = webView(in: child) { return web }
            }
            return nil
        }

        // The script can set the title before WebKit finishes the navigation.
        // Wait for both signals before replacing a report or its WebContent process.
        func expectPage(
            _ revision: String,
            scriptsEnabled: Bool = true,
            replacing previous: WKWebView? = nil,
            line: UInt = #line
        ) async throws -> IsolatedHTMLWebView {
            let title = (scriptsEnabled ? "Interactive " : "Static ") + revision
            let deadline = ContinuousClock.now + .seconds(10)
            var ready: IsolatedHTMLWebView?
            repeat {
                host.layoutSubtreeIfNeeded()
                if finishedRevision == revision, let page = webView(in: host) as? IsolatedHTMLWebView, page.title == title {
                    ready = page
                    break
                }
                try await Task.sleep(for: .milliseconds(25))
            } while ContinuousClock.now < deadline

            let current = webView(in: host)
            let page = try XCTUnwrap(
                ready, "Expected \(title), saw \(current?.title ?? "no preview"), "
                    + "loading=\(current?.isLoading ?? false), finished=\(finishedRevision ?? "none")",
                line: line
            )
            finishedRevision = nil
            XCTAssertEqual(page.configuration.defaultWebpagePreferences.allowsContentJavaScript, scriptsEnabled, line: line)
            if let previous {
                XCTAssertFalse(page === previous, line: line)
                XCTAssertFalse(page.configuration.websiteDataStore === previous.configuration.websiteDataStore, line: line)
                XCTAssertNil(previous.navigationDelegate, line: line)
            }
            return page
        }
        _ = try await expectPage("one")
        host.rootView = try report("two")
        var current = try await expectPage("two")
        XCTAssertEqual(current.configuration.defaultWebpagePreferences.securityRestrictionMode, .lockdown)
        defaults.set(false, forKey: key)
        current = try await expectPage("two", scriptsEnabled: false, replacing: current)
        host.rootView = try report("three")
        let sameView = try await expectPage("three", scriptsEnabled: false)
        XCTAssertTrue(current === sameView)
        defaults.set(true, forKey: key)
        current = try await expectPage("three", replacing: current)

        let second = root.appending(path: "Other Library", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: second, withIntermediateDirectories: true)
        host.rootView = try report("other", at: second)
        _ = try await expectPage("other", replacing: current)
    }
}
