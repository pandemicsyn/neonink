import AppKit
@testable import NeonInk
import NeonInkCore
import SwiftUI
import XCTest

/// Inbox warnings must take space from the list, never push the workspace out
/// of the window. The split view sizes each column at narrow widths as well.
@MainActor
final class InboxWarningLayoutTests: XCTestCase, BoolWaitUntilTestSupport {
    func testOfflineLibraryKeepsEveryColumnInTheWindow() async throws {
        try await checkWarning(storageFails: false)
    }

    func testStorageErrorKeepsEveryColumnInTheWindow() async throws {
        try await checkWarning(storageFails: true)
    }

    /// Takes a library offline for real. An unwritable review store then can’t
    /// remember that, so Inbox shows its storage error above the offline notice.
    private func checkWarning(storageFails: Bool) async throws {
        let base = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        let persistence = PersistenceStore(fileURL: base.appendingPathComponent("Profile/state.json"))
        let storage = persistence.reviewStorageDirectoryURL
        let store = AppStore(persistence: persistence, autoLaunchRestore: false)
        addTeardownBlock { @MainActor in
            store.banners.dismissBanner()
            store.shutdownMonitoring()
            await store.changeMonitor.shutdown()
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: storage.path)
            try? FileManager.default.removeItem(at: base)
        }
        let roots = ["Northlight", "Field Notes From the Long Winter Crossing of Vatnajökull"].map { base.appendingPathComponent($0) }
        for root in roots {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try "# Plan\n".write(to: root.appendingPathComponent("Plan.md"), atomically: true, encoding: .utf8)
            XCTAssertNotNil(store.addLibrary(url: root))
        }
        store.middlePane = .reviewInbox

        let host = NSHostingView(rootView: MainContentView(
            store: store, coordinator: AppSceneCoordinator(), initialSettingsTab: nil,
            reviewDraftSession: ReviewInspectorDraftSession(), onEnsureDelegateConfigured: {}
        ))
        host.sizingOptions = []
        let window = NSWindow(contentRect: NSRect(x: -4_000, y: -4_000, width: 1_240, height: 800),
                              styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer {
            window.contentView = nil
            window.close()
        }
        window.contentView = host
        let scanned = await waitUntil {
            store.latestSnapshotsByLibrary.count == 2 && store.scanningLibraryIDs.isEmpty && store.reviewBaselineEstablished
        }
        guard scanned else { return XCTFail("The initial library scans did not finish") }

        // The default and minimum window sizes.
        let sizes = [NSSize(width: 1_240, height: 800), NSSize(width: 920, height: 600)]
        var expected: [[NSRect]] = []
        for size in sizes { try await expected.append(columns(in: window, at: size)) }
        XCTAssertTrue(expected.allSatisfy { $0.count == 3 })

        // The longest notice also explains what reconnecting does to agent access.
        XCTAssertTrue(store.setMCPAccessLevel(.readOnly, for: store.libraries[1].id))
        if storageFails {
            try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: storage.path)
        }
        try FileManager.default.moveItem(at: roots[1], to: base.appendingPathComponent("Moved"))
        store.refreshAllLibraries()
        let warned = await waitUntil {
            store.offlineLibraryIDs.count == 1 && store.scanningLibraryIDs.isEmpty && (!storageFails || store.reviewStoreErrorMessage != nil)
        }
        guard warned else { return XCTFail("Inbox did not report the offline library and expected warnings") }
        let offline = try XCTUnwrap(store.offlineLibraries()?.single)
        XCTAssertTrue(offline.agentAccess)
        XCTAssertTrue(store.listOffersRecovery(for: offline.id))
        // The storage error also shows a workspace notice. Check Inbox alone.
        store.banners.dismissBanner()

        for (size, expected) in zip(sizes, expected) {
            let actual = try await columns(in: window, at: size)
            XCTAssertEqual(actual, expected, "Columns moved at \(size)")
        }
        XCTAssertNil(store.statusBanner)
    }

    private func columns(in window: NSWindow, at size: NSSize) async throws -> [NSRect] {
        window.setContentSize(size)
        // Wait for the resized split view, then measure several consecutive
        // layout passes so a late warning cannot move the columns unnoticed.
        var previous: [NSRect] = []
        var stablePasses = 0
        let settled = await waitUntil {
            window.contentView?.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            guard let content = window.contentView, content.frame.size == size,
                  let split = self.descendants(content).lazy.compactMap({ $0 as? NSSplitView }).first else { return false }
            let frames = split.arrangedSubviews.filter { !$0.isHidden && $0.frame.width > 0 }.map {
                content.convert($0.bounds, from: $0).integral
            }
            stablePasses = frames == previous && frames.count == 3 ? stablePasses + 1 : 0
            previous = frames
            return stablePasses >= 10
        }
        try Task.checkCancellation()
        XCTAssertTrue(settled, "Inbox columns did not settle at \(size)")
        return previous
    }

    private func descendants(_ view: NSView) -> [NSView] { view.subviews.flatMap { [$0] + descendants($0) } }
}
