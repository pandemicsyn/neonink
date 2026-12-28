import AppKit
import Foundation
@testable import NeonInk
@testable import NeonInkCore
import SwiftUI
import XCTest

/// The caller closes the window before it shuts down the store.
@MainActor
func mountMainWindow(_ store: AppStore) -> (host: NSView, window: NSWindow) {
    let host = NSHostingView(rootView: MainContentView(
        store: store, coordinator: AppSceneCoordinator(), initialSettingsTab: nil,
        reviewDraftSession: ReviewInspectorDraftSession(), onEnsureDelegateConfigured: {}
    ))
    let bounds = NSRect(x: 0, y: 0, width: 1120, height: 720)
    let window = NSWindow(contentRect: bounds, styleMask: [.titled, .resizable], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    host.frame = bounds
    window.contentView = host
    return (host, window)
}

@MainActor
final class CreationWindowTests: XCTestCase {
    private func settle(_ host: NSView, file: StaticString = #filePath, line: UInt = #line, until ready: () -> Bool) async throws {
        for _ in 0..<120 {
            host.layoutSubtreeIfNeeded()
            if ready() { return }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTFail("The expected window state did not appear", file: file, line: line)
    }

    private func withDraftWindow(
        _ check: @MainActor (AppStore, NSView, NSWindow, URL, NoteDraft, MarkdownSourceTextView) async throws -> Void
    ) async throws {
        let base = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let root = base.appendingPathComponent("Northlight")
        let journal = root.appendingPathComponent("Journal")
        try FileManager.default.createDirectory(at: journal, withIntermediateDirectories: true)
        let store = AppStore(persistence: PersistenceStore(fileURL: base.appendingPathComponent("Profile/state.json")), autoLaunchRestore: false)
        defer { store.shutdownMonitoring() }
        let library = try XCTUnwrap(store.addLibrary(url: root))
        let (host, window) = mountMainWindow(store)
        defer { window.close() }
        try await settle(host) { store.latestSnapshotsByLibrary[library.id]?.folders.contains("Journal") == true }
        store.expandDestination(libraryID: library.id, directory: "Journal")
        store.selectSidebar(.folder(libraryID: library.id, relativePath: "Journal"))
        store.resumeTestDraft()
        let draft = try XCTUnwrap(store.noteDrafts.active)
        try await settle(host) { draft.editor != nil && window.firstResponder === draft.editor }
        let editor = try XCTUnwrap(draft.editor)
        try await check(store, host, window, journal, draft, editor)
    }

    func testWorkspaceWarningsRemainVisibleOverADraftWithoutTakingFocus() async throws {
        try await withDraftWindow { store, host, window, _, draft, editor in
            let scroll = try XCTUnwrap(editor.enclosingScrollView)
            let baseline = scroll.bounds.height
            XCTAssertGreaterThan(baseline, 100)
            window.alphaValue = 0
            window.orderBack(nil)

            // Everything between the top of the window and the editor, including any message.
            @MainActor func aboveEditor() -> CGRect {
                let frame = scroll.convert(scroll.bounds, to: host)
                let top = host.isFlipped ? frame.minY : host.bounds.height - frame.maxY
                return CGRect(x: frame.minX, y: 0, width: frame.width, height: top)
            }

            // An empty message draws the same icon and close button, so only words can differ from it.
            store.showBanner(" ", kind: .warning)
            try await settle(host) { scroll.bounds.height < baseline - 12 }
            var previous = try bitmap(of: host)
            store.banners.dismissBanner()
            try await settle(host) { abs(scroll.bounds.height - baseline) < 1 }
            for warning in [ReaderWorkspaceCopy.draftFlushFailedQuitMessage, ReaderWorkspaceCopy.draftFlushFailedWindowCloseMessage] {
                store.showBanner(warning, kind: .warning)
                // A message hidden behind the draft leaves its editor at full height.
                try await settle(host) { scroll.bounds.height < baseline - 12 }
                try await settle(host) {
                    guard let shown = try? bitmap(of: host) else { return false }
                    return (try? changedPixels(previous, shown, in: aboveEditor())) ?? 0 > 200
                }
                previous = try bitmap(of: host)
                XCTAssertTrue(store.noteDrafts.active === draft)
                XCTAssertTrue(window.firstResponder === editor)
                store.banners.dismissBanner()
                try await settle(host) { abs(scroll.bounds.height - baseline) < 1 }
            }
        }
    }

    func testNoteRetainsEditorFocusWhenCancellingAnInlineFolder() async throws {
        try await withDraftWindow { store, host, window, journal, draft, editor in
            XCTAssertTrue(editor.insertPlainLFText("# Lens tests\n\nMeet at dawn."))
            let initialSelection = editor.selectedRange()
            draft.editingPath = true
            store.beginCreation(.folder)
            XCTAssertFalse(draft.editingPath)
            try await settle(host) {
                guard let text = window.firstResponder as? NSTextView, text.isFieldEditor else { return false }
                return text.string == "New Folder" && text.selectedRange() == NSRange(location: 0, length: text.string.utf16.count)
            }
            let field = try XCTUnwrap(window.firstResponder as? NSTextView)
            field.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
            try await settle(host) { store.creation == nil && window.firstResponder === editor }
            XCTAssertTrue(store.noteDrafts.active === draft)
            XCTAssertEqual(editor.selectedRange(), initialSelection)
            XCTAssertEqual(draft.buffer.text, "# Lens tests\n\nMeet at dawn.")
            editor.cancelOperation(nil)
            XCTAssertNil(store.noteDrafts.active)
            XCTAssertEqual(store.noteDrafts.items.first?.id, draft.id)

            // Focus mode hides the sidebar. Untouched drafts must leave it hidden on Escape.
            store.isDistractionFree = true
            store.resumeTestDraft()
            let blank = try XCTUnwrap(store.noteDrafts.active)
            try await settle(host) { blank.editor != nil && window.firstResponder === blank.editor }
            // Showing the sidebar remounts the editor. The new field must win focus.
            store.beginCreation(.folder)
            try await settle(host) {
                guard let field = window.firstResponder as? NSTextView, field.isFieldEditor else { return false }
                return field.string == "New Folder" && blank.editor?.window === window
            }
            let remounted = try XCTUnwrap(blank.editor)
            XCTAssertFalse(store.isDistractionFree)
            XCTAssertTrue(blank.buffer.untouched)
            store.cancelFolderCreation()
            try await settle(host) { window.firstResponder === remounted }
            store.isDistractionFree = true
            try await settle(host) { blank.editor?.window === window && window.firstResponder === blank.editor }
            let hiddenEditor = try XCTUnwrap(blank.editor)
            hiddenEditor.cancelOperation(nil)
            XCTAssertTrue(store.isDistractionFree)
            XCTAssertNil(store.noteDrafts.active)
            XCTAssertEqual(store.noteDrafts.items.map(\.id), [draft.id])
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: journal.path).isEmpty)
        }
    }
}
