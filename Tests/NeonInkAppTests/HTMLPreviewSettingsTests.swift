import AppKit
@testable import NeonInk
import NeonInkCore
@testable import NeonInkRendering
import SwiftUI
import WebKit
import XCTest

@MainActor
final class HTMLPreviewSettingsTests: XCTestCase, BoolWaitUntilTestSupport {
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
        var loadedRevisions: [String] = []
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
                    if case .loaded(let loadedURL) = state {
                        XCTAssertEqual(loadedURL.standardizedFileURL, url.standardizedFileURL)
                        loadedRevisions.append(revision)
                    }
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
            XCTAssertEqual(loadedRevisions, [revision], line: line)
            loadedRevisions.removeAll()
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
        // Observe WebKit independently on the reused view. Submitting the next
        // revision to the same file URL must not make it ready for the reader.
        let controller = try XCTUnwrap(current.navigationDelegate as? IsolatedHTMLPreviewController)
        var webKitFinishedRevision: String?
        controller.onNavigationDidFinish = { [weak controller] _ in
            XCTAssertTrue(loadedRevisions.isEmpty, "The preview announced readiness before WebKit finished")
            webKitFinishedRevision = controller?.activeContentRevision
        }
        host.rootView = try report("three")
        let sameView = try await expectPage("three", scriptsEnabled: false)
        XCTAssertEqual(webKitFinishedRevision, "three")
        XCTAssertTrue(current === sameView)
        defaults.set(true, forKey: key)
        current = try await expectPage("three", replacing: current)

        let second = root.appending(path: "Other Library", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: second, withIntermediateDirectories: true)
        host.rootView = try report("other", at: second)
        _ = try await expectPage("other", replacing: current)
    }

    func testRetryButtonLoadsARestoredReportInAFreshView() async throws {
        let suite = "app.neonink.tests.html.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }

        let report = root.appending(path: "report.html")
        var state = IsolatedHTMLPreviewState.idle
        var finished: [URL] = []
        let host = NSHostingView(rootView: IsolatedHTMLPreviewView(
            documentURL: report, libraryRootURL: root, contentRevision: "one",
            themeSnapshot: AppearancePreferences.default.snapshot(for: .light),
            onBlockedNavigation: { _ in }, onViewSource: {},
            onStateChange: { state = $0 },
            onDocumentNavigationDidFinish: { url, _ in finished.append(url) }
        ).defaultAppStorage(defaults))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 460),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.contentView = host
        window.orderBack(nil)
        defer { window.close() }
        // SwiftUI publishes its accessibility tree only while an assistive client is active.
        func setAssistiveClientActive(_ active: Bool) {
            NSApplication.shared.perform(
                NSSelectorFromString("accessibilitySetValue:forAttribute:"),
                with: NSNumber(value: active), with: "AXEnhancedUserInterface" as NSString
            )
        }
        setAssistiveClientActive(true)
        defer { setAssistiveClientActive(false) }

        func page(in view: NSView) -> IsolatedHTMLWebView? {
            (view as? IsolatedHTMLWebView) ?? view.subviews.lazy.compactMap(page(in:)).first
        }
        // SwiftUI's nodes answer the accessibility methods without declaring NSAccessibilityProtocol.
        func button(_ label: String, in element: Any) -> AnyObject? {
            let element = element as AnyObject
            if element.accessibilityRole?() == .button, element.accessibilityLabel?() == label { return element }
            return (element.accessibilityChildren?() ?? []).lazy.compactMap { button(label, in: $0) }.first
        }

        // The report is missing, so the preview offers Retry.
        var retry: AnyObject?
        let offered = await waitUntil(timeout: 10) {
            host.layoutSubtreeIfNeeded()
            guard case .failed = state else { return false }
            retry = button("Retry Isolated Preview", in: host)
            return retry != nil
        }
        XCTAssertTrue(offered, "No Retry button after \(state)")
        let press = try XCTUnwrap(retry)
        let failedPage = try XCTUnwrap(page(in: host))
        let oldDelegate = try XCTUnwrap(failedPage.navigationDelegate)
        XCTAssertEqual(finished, [])

        // Only the press may start another attempt. The address, revision and script setting stay the same.
        try "<title>Restored</title>".write(to: report, atomically: true, encoding: .utf8)
        XCTAssertEqual(press.accessibilityPerformPress?(), true)
        let loaded = await waitUntil(timeout: 10) {
            host.layoutSubtreeIfNeeded()
            if case .loaded = state { return !finished.isEmpty }
            return false
        }
        XCTAssertTrue(loaded, "Retry left the preview at \(state)")
        let freshPage = try XCTUnwrap(page(in: host))
        XCTAssertFalse(freshPage === failedPage)
        XCTAssertFalse(freshPage.configuration.websiteDataStore === failedPage.configuration.websiteDataStore)
        XCTAssertNil(failedPage.navigationDelegate)
        XCTAssertFalse(freshPage.navigationDelegate === oldDelegate)
        XCTAssertEqual(finished, [report])
    }
}
