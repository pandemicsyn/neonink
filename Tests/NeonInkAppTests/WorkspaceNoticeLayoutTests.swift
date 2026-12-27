import AppKit
@testable import NeonInk
import NeonInkCore
import NeonInkRendering
import SwiftUI
import XCTest

/// A notice must take space from the editor, never push the workspace out of
/// the window. The split view sizes each column at narrow widths as well.
@MainActor
final class WorkspaceNoticeLayoutTests: XCTestCase, BoolWaitUntilTestSupport {
    func testLiveFoldLimitNoticesKeepEveryColumnInTheWindow() async throws {
        let section = { (n: Int) in "## Section \(n)\n\n" + (1...1_560).map { "Line \($0) of section \(n)." }.joined(separator: "\n") }
        let source = "# Over the limit\n\nText above.\n\n" + (1...4).map(section).joined(separator: "\n\n")
        var shifts: [Int: CGFloat] = [:]
        for width in [1_240, 920] {
            try await withWorkspace(source, width: CGFloat(width)) { store, window in
                let editor = try XCTUnwrap(self.editor(in: window))
                let before = self.columns(in: window)
                XCTAssertGreaterThanOrEqual(before.count, 2)
                let top = self.top(of: editor)

                let folding = try XCTUnwrap(editor.folding)
                folding.performFold(.all)
                let declined = try XCTUnwrap(store.statusBanner?.message)
                XCTAssertTrue(declined.hasPrefix("These folds would hide more than"))
                shifts[width] = try await self.expectNotice("Fold All at \(width)", in: window, columns: before, editor: editor, top: top)

                store.banners.dismissBanner()
                guard await self.waitUntil(condition: {
                    window.contentView?.layoutSubtreeIfNeeded()
                    return self.top(of: editor) == top
                }) else { return XCTFail("The editor did not return at \(width)") }

                // Read has no limit, so its choices can exceed Live’s.
                store.sourceEditor.selectMode(.read)
                guard await self.waitUntil(condition: {
                    window.contentView?.layoutSubtreeIfNeeded()
                    return store.folds.reader != nil && store.folds.model != nil && !store.folds.isUsingEditor
                }) else { return XCTFail("Read did not mount") }
                store.folds.foldAll()
                store.sourceEditor.selectMode(.live)
                guard await self.waitUntil(condition: {
                    window.contentView?.layoutSubtreeIfNeeded()
                    return store.statusBanner?.message.hasPrefix("These folds hide more than") == true
                }) else { return XCTFail("No message for saved folds") }
                let reopened = try XCTUnwrap(self.editor(in: window))
                _ = try await self.expectNotice("saved folds at \(width)", in: window, columns: before, editor: reopened, top: top)

                store.banners.dismissBanner()
                guard await self.waitUntil(condition: {
                    window.contentView?.layoutSubtreeIfNeeded()
                    return self.top(of: reopened) == top
                }) else { return XCTFail("The editor did not return from Read at \(width)") }
                store.showBanner(String(repeating: "This library is inside a folder you already added. ", count: 5), kind: .warning)
                _ = try await self.expectNotice("long warning at \(width)", in: window, columns: before, editor: reopened, top: top)
            }
        }
        // The message wraps in the narrower column instead of being cut off.
        XCTAssertGreaterThan(shifts[920] ?? 0, shifts[1_240] ?? .infinity)
    }

    private func expectNotice(_ step: String, in window: NSWindow, columns: [NSRect], editor: MarkdownSourceTextView, top: CGFloat, line: UInt = #line) async throws -> CGFloat {
        let appeared = await waitUntil(timeout: 3) {
            window.contentView?.layoutSubtreeIfNeeded()
            return self.top(of: editor) != top
        }
        XCTAssertTrue(appeared, "\(step): no notice", line: line)
        // Let the split view finish measuring before checking the columns.
        for _ in 0..<5 {
            window.contentView?.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(self.columns(in: window), columns, "\(step): columns moved", line: line)
        let shift = self.top(of: editor) - top
        XCTAssertTrue((25...130).contains(shift), "\(step): the message should sit above the editor, moved \(shift)", line: line)
        return shift
    }

    private func descendants(_ view: NSView) -> [NSView] { view.subviews.flatMap { [$0] + descendants($0) } }

    private func editor(in window: NSWindow) -> MarkdownSourceTextView? {
        window.contentView.map(descendants)?.lazy.compactMap { $0 as? MarkdownSourceTextView }.first
    }

    private func frame(_ view: NSView) -> NSRect {
        guard let content = view.window?.contentView else { return .null }
        let rect = content.convert(view.bounds, from: view)
        return content.isFlipped ? rect : NSRect(x: rect.minX, y: content.bounds.height - rect.maxY, width: rect.width, height: rect.height)
    }

    private func top(of editor: MarkdownSourceTextView) -> CGFloat {
        editor.enclosingScrollView.map { round(frame($0).minY) } ?? -.infinity
    }

    /// The hosting view inside each split item carries that column’s content.
    private func columns(in window: NSWindow) -> [NSRect] {
        let views = window.contentView.map(descendants) ?? []
        guard let split = views.lazy.compactMap({ $0 as? NSSplitView }).first else { return [] }
        return split.arrangedSubviews.filter { !$0.isHidden && $0.frame.width > 0 }.flatMap { [$0] + $0.subviews }.map { frame($0).integral }
    }

    private func withWorkspace(_ source: String, width: CGFloat, check: @MainActor (AppStore, NSWindow) async throws -> Void) async throws {
        let base = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let root = base.appendingPathComponent("Notes", isDirectory: true)
        _ = try writeUTF8(source, to: "Over the limit.md", in: root)
        let store = AppStore(persistence: PersistenceStore(fileURL: base.appendingPathComponent("Profile/state.json")), autoLaunchRestore: false)
        let host = NSHostingView(rootView: MainContentView(
            store: store, coordinator: AppSceneCoordinator(), initialSettingsTab: nil,
            reviewDraftSession: ReviewInspectorDraftSession(), onEnsureDelegateConfigured: {}
        ))
        host.sizingOptions = []
        let bounds = NSRect(x: -4_000, y: -4_000, width: width, height: 800)
        let window = NSWindow(contentRect: bounds, styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false

        func closeWorkspace() async {
            store.banners.dismissBanner()
            window.contentView = nil
            window.close()
            store.sourceEditor.selectMode(.read)
            _ = await store.sourceEditor.flushPendingDraft()
            await shutdownAppStore(store)
        }

        do {
            let library = try XCTUnwrap(store.addLibrary(url: root))
            window.contentView = host
            store.openDocument(DocumentID(libraryID: library.id, relativePath: "Over the limit.md"))
            await flushDocumentWork(store)
            let ready = await waitUntil {
                host.layoutSubtreeIfNeeded()
                return store.folds.liveCount == 0 && self.editor(in: window)?.folding != nil
            }
            if ready {
                // Measure the baseline with the same layout pass as the notices.
                host.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                try await check(store, window)
            } else {
                XCTFail("Live did not open")
            }
        } catch {
            await closeWorkspace()
            throw error
        }
        await closeWorkspace()
    }
}
