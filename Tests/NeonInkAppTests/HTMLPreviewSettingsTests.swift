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
        func report(_ revision: String, at library: URL? = nil) throws -> some View {
            let folder = library ?? root
            let url = folder.appending(path: "report.html")
            let html = "<title>Static \(revision)</title><script>document.title = 'Interactive \(revision)'</script>"
            try html.write(to: url, atomically: true, encoding: .utf8)
            return IsolatedHTMLPreviewView(
                documentURL: url, libraryRootURL: folder, contentRevision: revision,
                colors: AppearancePreferences.default.snapshot(for: .light).colors,
                onBlockedNavigation: { XCTFail($0) }, onViewSource: {},
                onStateChange: { state in
                    if case .failed(let failure) = state { XCTFail(failure.message) }
                }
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

        func expectPage(_ title: String, line: UInt = #line) async throws {
            let deadline = ContinuousClock.now + .seconds(5)
            repeat {
                host.layoutSubtreeIfNeeded()
                if webView(in: host)?.title == title { return }
                try await Task.sleep(for: .milliseconds(10))
            } while ContinuousClock.now < deadline
            XCTFail("Expected \(title), saw \(webView(in: host)?.title ?? "no preview")", line: line)
        }
        try await expectPage("Interactive one")
        host.rootView = try report("two")
        try await expectPage("Interactive two")
        let first = try XCTUnwrap(webView(in: host) as? IsolatedHTMLWebView)
        XCTAssertEqual(first.configuration.defaultWebpagePreferences.securityRestrictionMode, .lockdown)
        defaults.set(false, forKey: key)
        try await expectPage("Static two")
        let disabled = try XCTUnwrap(webView(in: host))
        XCTAssertFalse(disabled === first)
        XCTAssertFalse(disabled.configuration.websiteDataStore === first.configuration.websiteDataStore)
        XCTAssertNil(first.navigationDelegate)
        host.rootView = try report("three")
        try await expectPage("Static three")
        defaults.set(true, forKey: key)
        try await expectPage("Interactive three")
        let current = try XCTUnwrap(webView(in: host))
        XCTAssertFalse(current === disabled)
        XCTAssertNil(disabled.navigationDelegate)

        let second = root.appending(path: "Other Library", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: second, withIntermediateDirectories: true)
        host.rootView = try report("other", at: second)
        try await expectPage("Interactive other")
        let next = try XCTUnwrap(webView(in: host))
        XCTAssertFalse(next === current)
        XCTAssertFalse(next.configuration.websiteDataStore === current.configuration.websiteDataStore)
        XCTAssertNil(current.navigationDelegate)
    }
}
