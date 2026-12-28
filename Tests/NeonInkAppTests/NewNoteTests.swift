import AppKit
@testable import NeonInk
@testable import NeonInkCore
import NeonInkKit
import SwiftUI
import XCTest

@MainActor
final class NewNoteTests: XCTestCase {
    func testEditNameAndConfirmLinkReviewWithBodyAwaitingAutosave() async throws {
        let link = root.appendingPathComponent("Index.md")
        let text = "[Open](Journal/Untitled.md)"
        try await withNewNoteWindow(prepare: { store in
            try text.write(to: link, atomically: true, encoding: .utf8)
            let library = try XCTUnwrap(store.libraries.first)
            store.scanLibrary(id: library.id)
            let id = DocumentID(libraryID: library.id, relativePath: "Index.md")
            try await waitFor { store.latestSnapshotsByLibrary[library.id]?.documents[id] != nil }
        }) { store, window, field, body in
            field.insertText("First name", replacementRange: field.selectedRange())
            field.doCommand(by: #selector(NSResponder.insertNewline(_:)))
            XCTAssertTrue(body.insertPlainLFText("Written before the scan finished."))
            try await waitFor { window.attachedSheet != nil }
            let host = try XCTUnwrap(window.attachedSheet?.contentView as? NSHostingView<LinkImpactSheet>)
            let sheet = host.rootView
            let model = sheet.model
            defer {
                if let panel = window.attachedSheet { window.endSheet(panel, returnCode: .cancel) }
            }
            XCTAssertNotNil(store.sourceEditor.session.pendingFileMove)
            model.impact = nil
            model.stem = "Second name"
            model.review()
            await model.task?.value
            let impact = try XCTUnwrap(model.impact, model.error ?? "")
            model.repairs = [try XCTUnwrap(impact.rows.first).id]
            model.confirm { XCTFail("Repairs must still wait for unsaved edits") }
            await model.task?.value
            XCTAssertEqual(model.error?.contains("Finish editing and wait for saves"), true, model.error ?? "No error")
            model.repairs.removeAll()
            model.confirm { sheet.finish(true) }
            await model.task?.value
            XCTAssertNil(model.error)
            let renamed = folder.appendingPathComponent("Second name.md")
            try await waitFor { (try? String(contentsOf: renamed, encoding: .utf8)) == "Written before the scan finished." }
            XCTAssertEqual(try String(contentsOf: link, encoding: .utf8), text)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["Second name.md"])
        }
    }

    func testLinkRepairsCanBeConfirmedWhenTheNewNoteHasNoUnsavedText() async throws {
        let link = root.appendingPathComponent("Index.md")
        try await withNewNoteWindow(prepare: { store in
            try "[Open](Journal/Untitled.md)".write(to: link, atomically: true, encoding: .utf8)
            let library = try XCTUnwrap(store.libraries.first)
            store.scanLibrary(id: library.id)
            let id = DocumentID(libraryID: library.id, relativePath: "Index.md")
            try await waitFor { store.latestSnapshotsByLibrary[library.id]?.documents[id] != nil }
        }) { _, window, field, _ in
            field.insertText("First name", replacementRange: field.selectedRange())
            field.doCommand(by: #selector(NSResponder.insertNewline(_:)))
            try await waitFor { window.attachedSheet != nil }
            defer {
                if let panel = window.attachedSheet { window.endSheet(panel, returnCode: .cancel) }
            }
            let host = try XCTUnwrap(window.attachedSheet?.contentView as? NSHostingView<LinkImpactSheet>)
            let model = host.rootView.model
            await model.task?.value
            let impact = try XCTUnwrap(model.impact, model.error ?? "")
            model.repairs = [try XCTUnwrap(impact.rows.first).id]
            var confirmed = false
            model.confirm { confirmed = true }
            await model.task?.value
            XCTAssertNil(model.error)
            XCTAssertTrue(confirmed)
        }
    }

    func testRecentLocationsOmitOfflineLibraryAndDisappearWhileFiltering() async throws {
        let (store, library) = try await fixture()
        defer { store.shutdownMonitoring() }
        let recent = [NoteLocation(library, "Journal")]
        XCTAssertEqual(NoteFolderQuery(store: store, query: "").recentLocations(recent), recent)
        XCTAssertTrue(NoteFolderQuery(store: store, query: "Jour").recentLocations(recent).isEmpty)
        store.offlineLibraryIDs = [library.id]
        XCTAssertTrue(NoteFolderQuery(store: store, query: "").recentLocations(recent).isEmpty)
    }

    func testEmptyOutlineWhileEditingFromSource() async throws {
        let (store, _) = try await fixture()
        defer { store.shutdownMonitoring() }
        _ = try await openNewNote(store)
        _ = store.setShowSourceView(true)
        XCTAssertTrue(store.showSourceView)
        XCTAssertTrue(store.sourceEditor.isEditing)
        let reader = ReaderContainerView(store: store, reviewDraftSession: ReviewInspectorDraftSession())
        XCTAssertFalse(reader.outlineHiddenForSource)
    }

    private let base = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
    private var root: URL { base.appendingPathComponent("Northlight") }
    private var folder: URL { root.appendingPathComponent("Journal") }

    private func fixture() async throws -> (AppStore, LibraryRecord) {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { [base] in try? FileManager.default.removeItem(at: base) }
        let store = AppStore(persistence: PersistenceStore(fileURL: base.appendingPathComponent("Profile/state.json")), autoLaunchRestore: false)
        let library = try XCTUnwrap(store.addLibrary(url: root))
        store.sourceEditor.session.startAutosaving(after: .milliseconds(100))
        try await waitFor { store.latestSnapshotsByLibrary[library.id]?.folders.contains("Journal") == true }
        store.selectSidebar(.folder(libraryID: library.id, relativePath: "Journal"))
        return (store, library)
    }

    private func openNewNote(_ store: AppStore) async throws -> NewNoteTitle {
        store.beginCreation(.note)
        await store.newNoteTask?.value
        let title = try XCTUnwrap(store.newNoteTitle, store.statusBanner?.message ?? "No file")
        await store.loadTask?.value
        await store.presentDefaultMarkdownMode()
        await store.sourceEditor.waitForEditorOpen()
        XCTAssertEqual(store.currentDocumentID, title.id)
        XCTAssertEqual(store.sourceEditor.mode, .live)
        XCTAssertEqual(store.sourceEditor.session.documentID, title.id)
        XCTAssertNotNil(store.sourceEditor.livePreviewDocument)
        XCTAssertNil(store.noteDrafts.active)
        return title
    }

    func testCreatesEmptyMarkdownBeforeTypingAndKeepsItWhenLeaving() async throws {
        let (store, library) = try await fixture()
        defer { store.shutdownMonitoring() }
        let first = try await openNewNote(store)
        let untitled = folder.appendingPathComponent("Untitled.md")
        XCTAssertEqual(first.id, DocumentID(libraryID: library.id, relativePath: "Journal/Untitled.md"))
        XCTAssertEqual(try Data(contentsOf: untitled), Data())
        XCTAssertTrue(store.noteDrafts.items.isEmpty)
        let second = try await openNewNote(store)
        XCTAssertEqual(second.id.fileName, "Untitled 1.md")
        XCTAssertEqual(try Data(contentsOf: untitled), Data())
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("Untitled 1.md")), Data())
    }

    func testCreateScanWaitsForItsChangeEventButDoesNotBlockOnARedundantScan() async throws {
        let (store, library) = try await fixture()
        defer { store.shutdownMonitoring() }
        let before = try XCTUnwrap(store.latestSnapshotsByLibrary[library.id])
        let title = try await openNewNote(store)
        try await waitFor { store.latestSnapshotsByLibrary[library.id]?.documents[title.id] != nil }
        await store.settleNewNoteChanges(title.id)
        let created = try XCTUnwrap(store.latestSnapshotsByLibrary[library.id])
        let changes = LibraryReconciler.reconcile(previous: before, current: created)
        let outcome = LibraryScanOutcome(snapshot: created, reconciliation: changes)
        // Reproduce the monitor returning before the event reaches the workspace.
        store.latestSnapshotsByLibrary[library.id] = before
        store.trackNewNoteScan(.success(outcome))
        XCTAssertEqual(store.pendingItemScans[library.id]?.capturedAt, created.capturedAt)
        await store.applySuccessfulSnapshot(created, reconciliation: changes, isInitialBaseline: false)
        XCTAssertNil(store.pendingItemScans[library.id])
        store.trackNewNoteScan(.success(outcome))
        XCTAssertNil(store.pendingItemScans[library.id])
        // A later scan of the same file has nothing left for the title to wait on.
        let later = LibrarySnapshot(
            libraryID: created.libraryID, rootPath: created.rootPath, capturedAt: created.capturedAt.addingTimeInterval(1),
            documents: created.documents, scannedRootIdentity: created.scannedRootIdentity
        )
        store.trackNewNoteScan(.success(LibraryScanOutcome(
            snapshot: later, reconciliation: LibraryReconciler.reconcile(previous: created, current: later)
        )))
        XCTAssertNil(store.pendingItemScans[library.id])
    }

    func testAutosavesBodyInBothModesAndFlushesOnNavigation() async throws {
        let (store, _) = try await fixture()
        defer { store.shutdownMonitoring() }
        let first = try await openNewNote(store)
        let url = folder.appendingPathComponent(first.id.fileName)
        let editor = store.sourceEditor
        editor.text = "# New title\n\nA quiet cove."
        try await waitFor { (try? String(contentsOf: url, encoding: .utf8)) == "# New title\n\nA quiet cove." }
        XCTAssertEqual(store.currentDocumentID, first.id)
        XCTAssertEqual(editor.mode, .live)
        editor.selectMode(.source)
        XCTAssertEqual(editor.mode, .source)
        editor.text += "\n#coast"
        try await waitFor { (try? String(contentsOf: url, encoding: .utf8)) == "# New title\n\nA quiet cove.\n#coast" }

        // With no save due soon, only leaving the note can write this edit.
        await editor.session.flushAutosave()
        editor.session.startAutosaving(after: .seconds(60))
        editor.text += "\nLow tide."
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "# New title\n\nA quiet cove.\n#coast")
        let second = try await openNewNote(store)
        try await waitFor { (try? String(contentsOf: url, encoding: .utf8)) == "# New title\n\nA quiet cove.\n#coast\nLow tide." }
        XCTAssertEqual(second.id.fileName, "Untitled 1.md")
        XCTAssertEqual(editor.text, "")
        XCTAssertEqual(editor.mode, .live)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("New title.md").path))
    }

    func testDoesNotOverwritePriorFilesOrInheritAnEarlierDraft() async throws {
        let (store, library) = try await fixture()
        defer { store.shutdownMonitoring() }
        let existing = folder.appendingPathComponent("UNTITLED.md")
        try "Original".write(to: existing, atomically: true, encoding: .utf8)
        let old = DocumentID(libraryID: library.id, relativePath: "Journal/Untitled 1.md")
        _ = try await store.editorDraftStore.save(EditorDraft(documentID: old, baseRawData: Data(), editedText: "Unpublished"))
        let title = try await openNewNote(store)
        XCTAssertEqual(title.name, "Untitled 2")
        let earlier = await store.editorDraftStore.loadDraft(for: old)
        XCTAssertEqual(earlier?.documentID, old)
        XCTAssertEqual(earlier?.editedText, "Unpublished")
        XCTAssertEqual(try String(contentsOf: existing, encoding: .utf8), "Original")
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent(old.fileName).path))
        XCTAssertFalse(store.sourceEditor.hasRecoverableDraft)
        XCTAssertTrue(store.sourceEditor.text.isEmpty)
    }

    func testDoesNotRedirectFromAMissingFolderOrOfflineLibrary() async throws {
        let (store, library) = try await fixture()
        defer { store.shutdownMonitoring() }
        try FileManager.default.removeItem(at: folder)
        store.beginCreation(.note, at: .folder(libraryID: library.id, relativePath: "Journal"))
        await store.newNoteTask?.value
        XCTAssertNotNil(store.statusBanner)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
        store.banners.dismissBanner()
        store.offlineLibraryIDs = [library.id]
        store.beginCreation(.note, at: .library(library.id))
        await store.newNoteTask?.value
        XCTAssertNotNil(store.statusBanner)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
        XCTAssertNil(store.newNoteTitle)
    }

    func testUnavailableDraftStorageDoesNotTreatEveryFilenameAsTaken() async throws {
        let (store, _) = try await fixture()
        defer { store.shutdownMonitoring() }
        let path = store.editorDraftStore.draftsDirectoryURL
        guard path.path.hasPrefix(base.path + "/") else { return XCTFail("Expected an isolated draft directory") }
        try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: path.path) {
            try FileManager.default.moveItem(at: path, to: base.appendingPathComponent("Earlier drafts"))
        }
        try Data().write(to: path)
        store.beginCreation(.note)
        try await waitFor { store.statusBanner?.detail?.contains("unsaved changes") == true }
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
        XCTAssertNil(store.newNoteTitle)
    }

    func testAmbiguousLocationAsksOnceAndCancellationDoesNotWrite() async throws {
        let (store, library) = try await fixture()
        defer { store.shutdownMonitoring() }
        let second = base.appendingPathComponent("Studio")
        try FileManager.default.createDirectory(at: second, withIntermediateDirectories: false)
        XCTAssertNotNil(store.addLibrary(url: second))
        store.selectSidebar(.allLibraries)
        store.beginCreation(.note)
        XCTAssertEqual(store.choosingLibraryFor, .note)
        store.choosingLibraryFor = nil
        store.beginCreation(.note, at: .library(library.id))
        let permit = try XCTUnwrap(store.newNotePermit)
        let request = try XCTUnwrap(store.newNoteTask)
        store.selectSidebar(.allLibraries)
        XCTAssertTrue(permit.isRevoked)
        await request.value
        XCTAssertNil(store.newNoteTitle)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["Journal"])
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: second.path).isEmpty)
    }

    private func withNewNoteWindow(
        prepare: (AppStore) async throws -> Void = { _ in },
        _ check: @MainActor (AppStore, NSWindow, NSTextView, MarkdownSourceTextView) async throws -> Void
    ) async throws {
        let (store, library) = try await fixture()
        defer { store.shutdownMonitoring() }
        try await prepare(store)
        store.selectSidebar(.folder(libraryID: library.id, relativePath: "Journal"))
        let (host, window) = mountMainWindow(store)
        defer { window.close() }
        store.beginCreation(.note)
        try await waitFor {
            host.layoutSubtreeIfNeeded()
            guard let title = window.firstResponder as? NSTextView, title.isFieldEditor,
                  store.sourceEditor.readingPosition.view != nil else { return false }
            return title.string == "Untitled" && title.selectedRange() == NSRange(location: 0, length: 8)
        }
        let field = try XCTUnwrap(window.firstResponder as? NSTextView)
        let body = try XCTUnwrap(store.sourceEditor.readingPosition.view)
        XCTAssertTrue(field.isFieldEditor)
        XCTAssertEqual(store.sourceEditor.mode, .live)
        XCTAssertNotNil(store.itemReaderWindow)
        try await check(store, window, field, body)
    }

    func testEscapeKeepsTheEmptyFileAndFocusesTheLiveEditor() async throws {
        try await withNewNoteWindow { store, window, field, body in
            field.insertText("Changed my mind", replacementRange: field.selectedRange())
            field.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
            try await waitFor { store.newNoteTitle == nil && window.firstResponder === body }
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["Untitled.md"])
            XCTAssertTrue(body.insertPlainLFText("First line"))
            try await waitFor { (try? String(contentsOf: folder.appendingPathComponent("Untitled.md"), encoding: .utf8)) == "First line" }
            XCTAssertTrue(window.firstResponder === body)
        }
    }

    func testNamingAndTypingImmediatelyAfterReturnKeepsOneEditorAndSavesText() async throws {
        try await withNewNoteWindow { store, window, field, body in
            field.insertText("Northern lights", replacementRange: field.selectedRange())
            field.doCommand(by: #selector(NSResponder.insertNewline(_:)))
            try await waitFor { window.firstResponder === body }
            XCTAssertTrue(body.insertPlainLFText("Written while naming."))
            try await waitFor { !store.organizingItem }
            XCTAssertNil(store.newNoteTitle?.error)
            let file = folder.appendingPathComponent("Northern lights.md")
            try await waitFor { (try? String(contentsOf: file, encoding: .utf8)) == "Written while naming." }
            XCTAssertEqual(store.currentDocumentID?.fileName, "Northern lights.md")
            XCTAssertEqual(store.sourceEditor.session.documentID, store.currentDocumentID)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["Northern lights.md"])
            XCTAssertTrue(window.firstResponder === body)
            XCTAssertTrue(store.sourceEditor.readingPosition.view === body)
            XCTAssertEqual(store.sourceEditor.mode, .live)
            XCTAssertEqual(body.string, "Written while naming.")
            XCTAssertTrue(body.undoManager?.canUndo == true)
            XCTAssertNil(store.statusBanner)
            body.undoManager?.undo()
            try await waitFor { (try? Data(contentsOf: file)) == Data() }
            body.undoManager?.redo()
            try await waitFor { (try? String(contentsOf: file, encoding: .utf8)) == "Written while naming." }
        }
    }

    func testTitleConflictPreservesBothFilesAndTheProposedName() async throws {
        try await withNewNoteWindow { store, _, field, _ in
            let taken = folder.appendingPathComponent("Taken.md")
            try "Original".write(to: taken, atomically: true, encoding: .utf8)
            field.insertText("Taken.md", replacementRange: field.selectedRange())
            field.doCommand(by: #selector(NSResponder.insertNewline(_:)))
            try await waitFor { store.newNoteTitle?.error != nil }
            XCTAssertEqual(store.newNoteTitle?.name, "Taken")
            XCTAssertEqual(try String(contentsOf: taken, encoding: .utf8), "Original")
            XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("Untitled.md")), Data())
            XCTAssertEqual(store.currentDocumentID?.fileName, "Untitled.md")
        }
    }

    func testTitleCanBeCorrectedAfterASaveReplacesTheFile() async throws {
        try await withNewNoteWindow { store, window, field, body in
            let existing = folder.appendingPathComponent("Existing.md")
            try "Keep me".write(to: existing, atomically: true, encoding: .utf8)
            field.insertText("Existing", replacementRange: field.selectedRange())
            field.doCommand(by: #selector(NSResponder.insertNewline(_:)))
            try await waitFor { store.newNoteTitle?.error != nil && window.firstResponder === body }
            XCTAssertTrue(body.insertPlainLFText("Saved while correcting the name."))
            let original = folder.appendingPathComponent("Untitled.md")
            try await waitFor { (try? String(contentsOf: original, encoding: .utf8)) == body.string }
            let title = try XCTUnwrap(store.newNoteTitle)
            title.name = "A better name"
            store.submitNewNoteTitle(title)
            try await waitFor { !store.organizingItem }
            XCTAssertNil(title.error)
            try await waitFor { store.currentDocumentID?.fileName == "A better name.md" }
            XCTAssertEqual(try String(contentsOf: existing, encoding: .utf8), "Keep me")
            XCTAssertEqual(try String(contentsOf: folder.appendingPathComponent("A better name.md"), encoding: .utf8),
                           "Saved while correcting the name.")
        }
    }

    func testTypingThroughANameConflictDoesNotReplaceNewerKeystrokes() async throws {
        try await withNewNoteWindow { store, window, field, body in
            let existing = folder.appendingPathComponent("Existing.md")
            try "Keep me".write(to: existing, atomically: true, encoding: .utf8)
            field.insertText("Existing", replacementRange: field.selectedRange())
            field.doCommand(by: #selector(NSResponder.insertNewline(_:)))
            try await waitFor { store.newNoteTitle?.error != nil && window.firstResponder === body }
            var expected = ""
            for mode in [MarkdownWorkspaceMode.live, .source] {
                store.sourceEditor.selectMode(mode)
                XCTAssertEqual(store.sourceEditor.mode, mode)
                for character in "Black sand on the north shore. 1234567890" {
                    expected.append(character)
                    body.insertText(String(character), replacementRange: NSRange(location: NSNotFound, length: 0))
                    window.contentView?.layoutSubtreeIfNeeded()
                    await Task.yield()
                    guard body.string == expected, store.sourceEditor.text == expected else {
                        return XCTFail("Expected \(expected), got \(body.string) in the editor and \(store.sourceEditor.text) in the session.")
                    }
                }
            }
            try await waitFor { (try? String(contentsOf: folder.appendingPathComponent("Untitled.md"), encoding: .utf8)) == expected }
            XCTAssertEqual(try String(contentsOf: existing, encoding: .utf8), "Keep me")
        }
    }

    func testAnotherNewNoteCommitsTheTypedTitleWithoutPressingReturn() async throws {
        try await withNewNoteWindow { store, _, field, _ in
            field.insertText("First walk", replacementRange: field.selectedRange())
            let first = try XCTUnwrap(store.newNoteTitle)
            XCTAssertEqual(first.name, "First walk")
            store.beginCreation(.note)
            await store.newNoteTask?.value
            XCTAssertNil(first.error)
            XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("First walk.md").path))
            try await waitFor { store.newNoteTitle != nil && store.newNoteTitle !== first && store.sourceEditor.mode == .live }
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).count, 2)
        }
    }

    func testRenameDoesNotTakeAnExternalReplacement() async throws {
        try await withNewNoteWindow { store, _, field, _ in
            let url = folder.appendingPathComponent("Untitled.md")
            try "External text".write(to: url, atomically: true, encoding: .utf8)
            field.insertText("Different note", replacementRange: field.selectedRange())
            field.doCommand(by: #selector(NSResponder.insertNewline(_:)))
            try await waitFor { store.newNoteTitle?.error != nil }
            XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "External text")
            XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("Different note.md").path))
        }
    }

    func testBodyWaitsForASlowRenameEvenWhenAutosaveIsDue() async throws {
        try await withNewNoteWindow { store, window, field, body in
            let (pause, handle) = AsyncStream<Void>.makeStream()
            defer { handle.finish() }
            let initial = store.lastMonitoringTask
            store.lastMonitoringTask = Task {
                await initial?.value
                for await _ in pause {}
            }
            store.sourceEditor.session.startAutosaving(after: .milliseconds(10))
            field.insertText("Slow scan", replacementRange: field.selectedRange())
            field.doCommand(by: #selector(NSResponder.insertNewline(_:)))
            try await waitFor { window.firstResponder === body && store.organizingItem }
            XCTAssertTrue(body.insertPlainLFText("Still here"))
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("Untitled.md")), Data())
            handle.finish()
            let url = folder.appendingPathComponent("Slow scan.md")
            try await waitFor { (try? String(contentsOf: url, encoding: .utf8)) == "Still here" }
            XCTAssertTrue(window.firstResponder === body)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["Slow scan.md"])
        }
    }

    func testOpeningAnotherDocumentCommitsTheTitleAndKeepsBackHistory() async throws {
        try await withNewNoteWindow { store, _, field, _ in
            let library = try XCTUnwrap(store.libraries.first)
            let other = DocumentID(libraryID: library.id, relativePath: "Journal/Another.md")
            try "Other note".write(to: folder.appendingPathComponent("Another.md"), atomically: true, encoding: .utf8)
            field.insertText("First page", replacementRange: field.selectedRange())
            store.openDocument(other)
            await store.loadTask?.value
            try await waitFor { store.currentDocumentID == other && store.sourceEditor.text == "Other note" }
            XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("First page.md")), Data())
            store.goBack()
            try await waitFor { store.currentDocumentID?.fileName == "First page.md" && store.sourceEditor.mode == .live }
            XCTAssertNil(store.newNoteTitle)
        }
    }

    func testSaveShortcutDuringRenameWritesUnderTheChosenTitle() async throws {
        try await withNewNoteWindow { store, window, field, body in
            // Leave the automatic five-second deadline well outside this check.
            store.sourceEditor.session.startAutosaving(after: .seconds(60))
            let (pause, handle) = AsyncStream<Void>.makeStream()
            defer { handle.finish() }
            let initial = store.lastMonitoringTask
            store.lastMonitoringTask = Task {
                await initial?.value
                for await _ in pause {}
            }
            field.insertText("Save now", replacementRange: field.selectedRange())
            field.doCommand(by: #selector(NSResponder.insertNewline(_:)))
            try await waitFor { window.firstResponder === body && store.organizingItem }
            XCTAssertTrue(body.insertPlainLFText("Last light"))
            let start = ContinuousClock.now
            store.sourceEditor.save()
            handle.finish()
            try await waitFor { !store.organizingItem }
            XCTAssertNil(store.newNoteTitle?.error)
            let url = folder.appendingPathComponent("Save now.md")
            try await waitFor { (try? String(contentsOf: url, encoding: .utf8)) == "Last light" }
            XCTAssertLessThan(start.duration(to: .now), .seconds(4))
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["Save now.md"])
        }
    }

    func testTitleWaitsForPreviousNotesSaveReceiptInSameLibrary() async throws {
        try await withNewNoteWindow { store, _, field, _ in
            let title = try XCTUnwrap(store.newNoteTitle)
            await store.lastMonitoringTask?.value
            await store.settleNewNoteChanges(title.id)
            let prior = DocumentID(libraryID: title.id.libraryID, relativePath: "Previous.md")
            store.pendingEditorSaves[prior] = EditorSaveReceipt(revision: "pending", data: Data())
            field.insertText("Next note", replacementRange: field.selectedRange())
            field.doCommand(by: #selector(NSResponder.insertNewline(_:)))
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertTrue(store.organizingItem)
            store.pendingEditorSaves[prior] = nil
            try await waitFor { !store.organizingItem }
            XCTAssertNil(title.error)
            XCTAssertEqual(store.currentDocumentID?.fileName, "Next note.md")
        }
    }

    func testCancellingLinkReviewKeepsOriginalNameThroughSaveAndQuit() async throws {
        try await checkLinkReview(.cancel)
    }

    func testQuittingKeepsTheOriginalNameWhenLinksWouldNeedReview() async throws {
        try await checkLinkReview(.closeBeforeReview)
    }

    func testQuittingWithLinkReviewOpenDoesNotBlockOnTheSheet() async throws {
        try await checkLinkReview(.closeDuringReview)
    }

    private enum ReviewExit { case cancel, closeBeforeReview, closeDuringReview }

    private func checkLinkReview(_ exit: ReviewExit) async throws {
        let link = root.appendingPathComponent("Index.md")
        let text = "[Open](Journal/Untitled.md)"
        try await withNewNoteWindow(prepare: { store in
            try text.write(to: link, atomically: true, encoding: .utf8)
            let library = try XCTUnwrap(store.libraries.first)
            store.scanLibrary(id: library.id)
            let id = DocumentID(libraryID: library.id, relativePath: "Index.md")
            try await waitFor { store.latestSnapshotsByLibrary[library.id]?.documents[id] != nil }
        }) { store, window, field, _ in
            field.insertText("Needs review", replacementRange: field.selectedRange())
            if exit != .closeBeforeReview {
                field.doCommand(by: #selector(NSResponder.insertNewline(_:)))
                try await waitFor { window.attachedSheet != nil }
            }
            if exit == .cancel {
                let panel = try XCTUnwrap(window.attachedSheet)
                window.endSheet(panel, returnCode: .cancel)
                try await waitFor { !store.organizingItem }
                XCTAssertNil(store.newNoteTitle)
                store.sourceEditor.save()
            }
            var flushed: Bool?
            Task { flushed = await store.flushWorkspaceDrafts() }
            try await waitFor { flushed != nil || (exit != .closeDuringReview && window.attachedSheet != nil) }
            if let unexpected = window.attachedSheet {
                window.endSheet(unexpected, returnCode: .cancel)
                XCTFail("Closing should never present a new review sheet")
            }
            XCTAssertEqual(flushed, true)
            XCTAssertNil(store.newNoteTitle)
            XCTAssertEqual(try String(contentsOf: link, encoding: .utf8), text)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["Untitled.md"])
        }
    }

    func testQuitCommitsAnOrdinaryTitleEvenWithoutReturn() async throws {
        try await withNewNoteWindow { store, _, field, _ in
            field.insertText("Tomorrow", replacementRange: field.selectedRange())
            XCTAssertTrue(store.needsWorkspaceDraftFlush)
            let flushed = await store.flushWorkspaceDrafts()
            XCTAssertTrue(flushed)
            XCTAssertNil(store.newNoteTitle)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["Tomorrow.md"])
        }
    }

    func testReturningToReadCommitsTheTitleBeforeClosingTheEditor() async throws {
        try await withNewNoteWindow { store, _, field, _ in
            field.insertText("Reading", replacementRange: field.selectedRange())
            store.sourceEditor.returnToReader()
            try await waitFor { !store.sourceEditor.isEditing && !store.organizingItem }
            XCTAssertEqual(store.currentDocumentID?.fileName, "Reading.md")
            XCTAssertNil(store.newNoteTitle)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["Reading.md"])
        }
    }

    func testSwitchingToAnEmptyLibraryCommitsTheTitle() async throws {
        try await checkLibrarySwitch(restoring: false)
    }

    func testSwitchingToALibraryWithALastDocumentCommitsTheTitle() async throws {
        try await checkLibrarySwitch(restoring: true)
    }

    private func checkLibrarySwitch(restoring: Bool) async throws {
        let destination = base.appendingPathComponent("Studio")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        if restoring { try "Other".write(to: destination.appendingPathComponent("Other.md"), atomically: true, encoding: .utf8) }
        try await withNewNoteWindow(prepare: { store in
            let second = try XCTUnwrap(store.addLibrary(url: destination))
            try await waitFor { store.latestSnapshotsByLibrary[second.id] != nil }
            if restoring {
                let index = try XCTUnwrap(store.libraries.firstIndex { $0.id == second.id })
                store.libraries[index].lastDocumentPath = "Other.md"
            }
        }) { store, _, field, _ in
            let library = try XCTUnwrap(store.libraries.first { $0.displayName == "Studio" })
            field.insertText("Before leaving", replacementRange: field.selectedRange())
            store.selectSidebar(.library(library.id))
            try await waitFor {
                !store.organizingItem && (restoring ? store.currentDocumentID?.fileName == "Other.md" : store.currentDocumentID == nil)
            }
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["Before leaving.md"])
            XCTAssertEqual(store.selectedSidebar, .library(library.id))
            XCTAssertNil(store.newNoteTitle)
        }
    }
}
