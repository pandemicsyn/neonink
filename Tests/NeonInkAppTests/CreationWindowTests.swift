import AppKit
import Foundation
@testable import NeonInk
@testable import NeonInkCore
import SwiftUI
import XCTest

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
        overLiveEditor: Bool = false,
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
        let host = NSHostingView(rootView: MainContentView(
            store: store, coordinator: AppSceneCoordinator(), initialSettingsTab: nil,
            reviewDraftSession: ReviewInspectorDraftSession(), onEnsureDelegateConfigured: {}
        ))
        let bounds = NSRect(x: 0, y: 0, width: 1120, height: 720)
        let window = NSWindow(contentRect: bounds, styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        host.frame = bounds
        window.contentView = host
        try await settle(host) { store.latestSnapshotsByLibrary[library.id]?.folders.contains("Journal") == true }
        store.expandDestination(libraryID: library.id, directory: "Journal")
        store.selectSidebar(.folder(libraryID: library.id, relativePath: "Journal"))
        if overLiveEditor {
            try Data("# Previous".utf8).write(to: journal.appendingPathComponent("Previous.md"))
            store.openDocument(DocumentID(libraryID: library.id, relativePath: "Journal/Previous.md"))
            await store.loadTask?.value
            await store.presentDefaultMarkdownMode()
            try await settle(host) {
                store.sourceEditor.mode == .live && store.sourceEditor.readingPosition.view?.window === window
            }
        }
        store.beginCreation(.note)
        let draft = try XCTUnwrap(store.noteDrafts.active)
        try await settle(host) { draft.editor != nil && window.firstResponder === draft.editor }
        let editor = try XCTUnwrap(draft.editor)
        try await check(store, host, window, journal, draft, editor)
    }

    func testFirstAutosaveKeepsTheFocusedEditorAndItsUndoHistory() async throws {
        try await checkFirstAutosave(overLiveEditor: false)
    }

    func testFirstAutosaveKeepsTheNewUndoStackWhenAnotherEditorIsMounted() async throws {
        try await checkFirstAutosave(overLiveEditor: true)
    }

    private func checkFirstAutosave(overLiveEditor: Bool) async throws {
        try await withDraftWindow(overLiveEditor: overLiveEditor) { store, host, window, journal, draft, editor in
            store.startAutosaving(after: .milliseconds(20), newNoteDelay: .milliseconds(30))
            let content = "# Lens tests\n\nMeet at dawn."
            let file = journal.appendingPathComponent("Lens tests.md")
            XCTAssertTrue(editor.insertPlainLFText(content))
            let selection = editor.selectedRange()
            let undo = try XCTUnwrap(editor.undoManager)
            XCTAssertTrue(undo.canUndo)

            try await settle(host) {
                store.noteDrafts.presented == nil && store.sourceEditor.isEditing &&
                    window.firstResponder === editor && editor.window === window
            }
            XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), content)
            XCTAssertEqual(store.sourceEditor.mode, .live)
            XCTAssertEqual(editor.selectedRange(), selection)
            XCTAssertTrue(editor.undoManager === undo)
            XCTAssertTrue(undo.canUndo)
            undo.undo()
            try await settle(host) { store.sourceEditor.text.isEmpty && !store.sourceEditor.session.hasUnsavedChanges }
            XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "")
            XCTAssertTrue(undo.canRedo)
            undo.redo()
            try await settle(host) { store.sourceEditor.text == content && !store.sourceEditor.session.hasUnsavedChanges }
            XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), content)
            XCTAssertTrue(window.firstResponder === editor)
            XCTAssertNil(store.readerChangeNotice)
            XCTAssertFalse(store.noteDrafts.items.contains { $0 === draft })
        }
    }

    func testFirstAutosaveLeavesTheFilterAndFolderNameFieldAlone() async throws {
        try await withDraftWindow { store, host, window, journal, _, editor in
            store.startAutosaving(newNoteDelay: .seconds(30))
            XCTAssertTrue(editor.insertPlainLFText("# Ferry"))
            store.listFilterQuery = "Ferry"
            store.beginCreation(.folder)
            try await settle(host) {
                guard let text = window.firstResponder as? NSTextView, text.isFieldEditor else { return false }
                return text.string == "New Folder"
            }
            let field = try XCTUnwrap(window.firstResponder as? NSTextView)
            await store.noteDrafts.autosave?.flush()
            try await settle(host) { store.sourceEditor.readingPosition.view === editor && editor.window === window }
            XCTAssertTrue(window.firstResponder === field)
            XCTAssertEqual(field.string, "New Folder")
            XCTAssertEqual(store.listFilterQuery, "Ferry")
            XCTAssertEqual(try String(contentsOf: journal.appendingPathComponent("Ferry.md"), encoding: .utf8), "# Ferry")
            XCTAssertTrue(editor.undoManager?.canUndo == true)
        }
    }

    func testWorkspaceWarningsRemainVisibleOverADraftWithoutTakingFocus() async throws {
        try await withDraftWindow { store, host, window, _, draft, editor in
            let scroll = try XCTUnwrap(editor.enclosingScrollView)
            let baseline = scroll.bounds.height
            XCTAssertGreaterThan(baseline, 100)
            for warning in [ReaderWorkspaceCopy.draftFlushFailedQuitMessage, ReaderWorkspaceCopy.draftFlushFailedWindowCloseMessage] {
                store.showBanner(warning, kind: .warning)
                // A message hidden behind the draft leaves its editor at full height.
                try await settle(host) { scroll.bounds.height < baseline - 12 }
                XCTAssertTrue(store.noteDrafts.active === draft)
                XCTAssertTrue(window.firstResponder === editor)
                store.dismissBanner()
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
            store.beginCreation(.note)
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
