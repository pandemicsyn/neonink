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
    /// remember that. With a request to list, Inbox shows the storage error above the offline notice.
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
        // The first library can establish the Inbox baseline while the other is still publishing.
        let scanned = await waitUntil {
            store.latestSnapshotsByLibrary.count == 2 && store.scanningLibraryIDs.isEmpty && store.reviewBaselineEstablished
                && store.libraries.allSatisfy { !store.isPublishingSnapshot(for: $0.id) }
        }
        guard scanned else { return XCTFail("The initial library scans did not finish") }

        if storageFails {
            // An empty list shows the error in its place, below the offline notice.
            let id = DocumentID(libraryID: store.libraries[0].id, relativePath: "Plan.md")
            let outcome = try await XCTUnwrap(store.reviewInboxStore).applyReviewRequest(documentID: id, expectedRevision: sha256("# Plan\n"))
            guard case .requested = outcome else { return XCTFail("Could not seed the Inbox: \(outcome)") }
            await store.refreshReviewInboxFromStore()
            XCTAssertEqual(store.visibleInbox.map(\.documentID), [id])
        }

        // The default and minimum window sizes. The workspace needs 600 points below the toolbar,
        // which covers the top of the content view.
        var sizes = [NSSize(width: 1_240, height: 800)]
        var expected = try await [columns(in: window, at: sizes[0])]
        let toolbarHeight = host.bounds.height - window.contentLayoutRect.height
        XCTAssertGreaterThan(toolbarHeight, 0)
        sizes.append(NSSize(width: 920, height: 600 + toolbarHeight))
        try await expected.append(columns(in: window, at: sizes[1]))

        // The longest notice also explains what reconnecting does to agent access.
        XCTAssertTrue(store.setMCPAccessLevel(.readOnly, for: store.libraries[1].id))
        if storageFails {
            try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: storage.path)
        }
        try FileManager.default.moveItem(at: roots[1], to: base.appendingPathComponent("Moved"))
        // Scanning the connected library could clear the storage error.
        store.scanLibrary(id: store.libraries[1].id)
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
            let bounds = try XCTUnwrap(window.contentView).bounds
            for column in actual { XCTAssertTrue(bounds.insetBy(dx: -1, dy: -1).contains(column), "\(column) leaves the window at \(size)") }
            let notice = try offlineNotice(in: window, column: XCTUnwrap(actual.dropFirst().first))
            if !storageFails { continue }

            // The storage error sits above the offline notice. Without it, the notice moves up.
            let error = try XCTUnwrap(store.reviewStoreErrorMessage)
            XCTAssertFalse(store.visibleInbox.isEmpty)
            store.reviewStoreErrorMessage = nil
            let unwarned = try await columns(in: window, at: size)
            XCTAssertEqual(unwarned, expected)
            let raised = try offlineNotice(in: window, column: XCTUnwrap(unwarned.dropFirst().first))
            XCTAssertLessThan(raised.minY + 20, notice.minY, "Inbox didn’t show its storage error at \(size)")
            store.reviewStoreErrorMessage = error
        }
        XCTAssertNil(store.statusBanner)
    }

    /// Where the offline notice’s Refresh button is, measured down from the top of the window.
    private func offlineNotice(in window: NSWindow, column: NSRect) throws -> NSRect {
        let content = try XCTUnwrap(window.contentView)
        let frames = descendants(content).compactMap { $0 as? KeyboardButton }
            .filter { $0.title == "Refresh" && !$0.isHiddenOrHasHiddenAncestor }
            .map { content.convert($0.bounds, from: $0) }
            .filter { column.contains($0) }
        XCTAssertEqual(frames.count, 1, "Inbox shows one offline notice")
        let frame = try XCTUnwrap(frames.first)
        guard !content.isFlipped else { return frame }
        return NSRect(x: frame.minX, y: content.bounds.maxY - frame.maxY, width: frame.width, height: frame.height)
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
