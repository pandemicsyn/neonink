import Foundation
@testable import NeonInk
@testable import NeonInkCore
import XCTest

@MainActor
final class WorkspaceCreationJourneyTests: XCTestCase {
    private let base = URL(fileURLWithPath: "/private/tmp", isDirectory: true).appendingPathComponent(UUID().uuidString)
    private var root: URL { base.appendingPathComponent("Journal") }
    private var state: URL { base.appendingPathComponent("Profile/state.json") }

    private func fixture() async throws -> (AppStore, LibraryRecord) {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { [base] in try? FileManager.default.removeItem(at: base) }
        let store = AppStore(persistence: PersistenceStore(fileURL: state), autoLaunchRestore: false)
        let library = try XCTUnwrap(store.addLibrary(url: root))
        try await waitUntil { store.latestSnapshotsByLibrary[library.id] != nil }
        return (store, library)
    }

    private func waitUntil(file: StaticString = #filePath, line: UInt = #line, _ ready: () -> Bool) async throws {
        for _ in 0..<400 {
            if ready() { return }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTFail("Timed out waiting for a workspace change", file: file, line: line)
    }

    func testTypingCreatesOneNoteThenAutosavesWithoutRenamingOrLosingSource() async throws {
        let (store, library) = try await fixture()
        defer { store.shutdownMonitoring() }
        store.startAutosaving(after: .milliseconds(30), newNoteDelay: .milliseconds(30))
        store.beginCreation(.note, at: .library(library.id))
        let draft = try XCTUnwrap(store.noteDrafts.active)
        XCTAssertFalse(draft.showsSource)
        draft.showsSource = true
        draft.buffer.text = "# First light\n\nCold air"
        draft.buffer.selection = EditorSelection(location: 7)
        let url = root.appendingPathComponent("First light.md")
        try await waitUntil { store.noteDrafts.presented == nil && store.sourceEditor.isEditing }
        XCTAssertEqual(store.sourceEditor.mode, .source)
        XCTAssertEqual(store.sourceEditor.selection.location, 7)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), draft.buffer.text)
        XCTAssertTrue(store.noteDrafts.items.isEmpty)
        let updated = "# A new title\n\nThrough the clouds."
        store.sourceEditor.text = updated
        try await waitUntil { !store.sourceEditor.session.hasUnsavedChanges }
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), updated)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["First light.md"])
        XCTAssertEqual(store.sourceEditor.mode, .source)
        XCTAssertNil(store.readerChangeNotice)
    }

    func testTypingDuringFirstSaveTransfersOnlyToTheRevisionWeCreated() async throws {
        let (store, library) = try await fixture()
        defer { store.shutdownMonitoring() }
        store.startAutosaving(after: .seconds(30))
        let initial = "# Sky"
        let revision = DocumentRevisionHasher.sha256Hex(data: Data(initial.utf8))
        for changedExternally in [false, true] {
            let id = DocumentID(libraryID: library.id, relativePath: changedExternally ? "Other.md" : "Sky.md")
            let url = root.appendingPathComponent(id.relativePath)
            let onDisk = changedExternally ? "From another editor" : initial
            try onDisk.write(to: url, atomically: true, encoding: .utf8)
            let draft = NoteDraft(NoteBuffer(id: UUID(), location: NoteLocation(library), text: initial + "\n\nStill writing"))
            draft.buffer.selection = EditorSelection(location: draft.buffer.text.utf16.count)
            let destination = NavigationEntry(documentID: id, anchor: nil, mode: .live, revision: revision)
            let transferred = await store.openSavedNote(draft, at: destination, savedText: initial)
            XCTAssertEqual(transferred, !changedExternally)
            if !changedExternally { XCTAssertEqual(store.sourceEditor.selection, draft.buffer.selection) }
            await store.sourceEditor.session.flushAutosave()
            XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), changedExternally ? onDisk : draft.buffer.text)
        }
    }

    func testNewNoteAutosaveSkipsBlankNotesAndFlushesOnNavigationAndQuit() async throws {
        let (store, library) = try await fixture()
        defer { store.shutdownMonitoring() }
        store.startAutosaving(newNoteDelay: .seconds(30))
        store.beginCreation(.note, at: .library(library.id))
        let blank = try XCTUnwrap(store.noteDrafts.active)
        blank.buffer.text = " \n"
        await store.noteDrafts.autosave?.flush()
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
        blank.buffer.text = "# Before switching"
        store.beginCreation(.note)
        let current = try XCTUnwrap(store.noteDrafts.active)
        XCTAssertFalse(current === blank)
        let earlierURL = root.appendingPathComponent("Before switching.md")
        try await waitUntil { FileManager.default.fileExists(atPath: earlierURL.path) && !blank.saving }
        XCTAssertTrue(store.noteDrafts.active === current)
        XCTAssertEqual(try String(contentsOf: earlierURL, encoding: .utf8), "# Before switching")
        current.buffer.text = "# Before quitting"
        XCTAssertTrue(store.needsWorkspaceDraftFlush)
        let flushed = await store.flushWorkspaceDrafts()
        XCTAssertTrue(flushed)
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("Before quitting.md"), encoding: .utf8), "# Before quitting")
    }

    func testFirstSaveWaitsForNameAndDiscardDecisionsAndLeavesRecoveredNotesPrivate() async throws {
        let (store, library) = try await fixture()
        defer { store.shutdownMonitoring() }
        store.startAutosaving(newNoteDelay: .seconds(30))
        let restored = NoteDraft(NoteBuffer(id: UUID(), location: NoteLocation(library), text: "# Recovered"))
        restored.owner = store.noteDrafts
        store.noteDrafts.items.append(restored)
        store.showNote(restored)
        await restored.probe?.value
        await store.noteDrafts.autosave?.flush()
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
        restored.editingPath = true
        restored.buffer.name = "Sunrise"
        await store.noteDrafts.autosave?.flush()
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
        restored.editingPath = false
        restored.confirmingDiscard = true
        await store.noteDrafts.autosave?.flush()
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
        restored.confirmingDiscard = false
        await store.noteDrafts.autosave?.flush()
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("Sunrise.md"), encoding: .utf8), "# Recovered")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["Sunrise.md"])
    }

    func testAutosaveWaitsForDestinationAndNeverOverwritesAnExistingName() async throws {
        let (store, library) = try await fixture()
        defer { store.shutdownMonitoring() }
        store.startAutosaving(newNoteDelay: .seconds(30))
        let existing = root.appendingPathComponent("Lagoon.md")
        try "Original".write(to: existing, atomically: true, encoding: .utf8)
        store.beginCreation(.note, at: .library(library.id))
        let draft = try XCTUnwrap(store.noteDrafts.active)
        await draft.probe?.value
        draft.buffer.requiresChoice = true
        draft.buffer.text = "# Lagoon"
        await store.noteDrafts.autosave?.flush()
        XCTAssertTrue(store.noteDrafts.active === draft)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["Lagoon.md"])
        store.locate(draft, at: NoteLocation(library))
        await draft.probe?.value
        await store.noteDrafts.autosave?.flush()
        XCTAssertEqual(try String(contentsOf: existing, encoding: .utf8), "Original")
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("Lagoon 2.md"), encoding: .utf8), "# Lagoon")
        XCTAssertEqual(store.sourceEditor.mode, .live)
    }

    func testStaleFolderListingRetriesAutomaticNameWithoutAnotherKeystroke() async throws {
        let (store, library) = try await fixture()
        defer { store.shutdownMonitoring() }
        store.startAutosaving(newNoteDelay: .seconds(30))
        store.beginCreation(.note, at: .library(library.id))
        let draft = try XCTUnwrap(store.noteDrafts.active)
        await draft.probe?.value
        let existing = root.appendingPathComponent("Cove.md")
        try Data("Finder".utf8).write(to: existing)
        draft.buffer.text = "# Cove"
        await store.noteDrafts.autosave?.flush()
        XCTAssertEqual(try String(contentsOf: existing, encoding: .utf8), "Finder")
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("Cove 2.md"), encoding: .utf8), "# Cove")
        XCTAssertTrue(store.noteDrafts.items.isEmpty)
    }

    func testManualNameCollisionOnAutosaveDoesNotRedirectTypingOrOverwrite() async throws {
        let (store, library) = try await fixture()
        defer { store.shutdownMonitoring() }
        store.startAutosaving(newNoteDelay: .seconds(30))
        store.beginCreation(.note, at: .library(library.id))
        let draft = try XCTUnwrap(store.noteDrafts.active)
        await draft.probe?.value
        let existing = root.appendingPathComponent("Cove.md")
        try Data("Finder".utf8).write(to: existing)
        draft.buffer.name = "Cove"
        draft.buffer.text = "# First light"
        await store.noteDrafts.autosave?.flush()
        XCTAssertTrue(draft.hasManualConflict)
        XCTAssertFalse(draft.editingPath)
        XCTAssertEqual(draft.focusNameRequest, 0)
        XCTAssertEqual(draft.saveStatus, "Private draft")
        XCTAssertEqual(try String(contentsOf: existing, encoding: .utf8), "Finder")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["Cove.md"])
    }

    func testOnlyLateTypingIsRecoveredAfterPublicationAndCannotCreateADuplicate() async throws {
        let (store, library) = try await fixture()
        defer { store.shutdownMonitoring() }
        store.beginNote(at: .library(library.id))
        let draft = try XCTUnwrap(store.noteDrafts.active)
        await draft.probe?.value
        draft.buffer.text = "# Cove"
        let originalFlush = await store.noteDrafts.flushBeforeClosing()
        XCTAssertTrue(originalFlush)
        XCTAssertEqual(NoteDrafts(state: state).items.count, 1)
        let id = DocumentID(libraryID: library.id, relativePath: "Cove.md")
        let url = root.appendingPathComponent(id.relativePath)
        try Data(draft.buffer.text.utf8).write(to: url)
        draft.didCreateFile(id, revision: DocumentRevisionHasher.sha256Hex(data: Data(draft.buffer.text.utf8)))
        let afterCreation = await store.noteDrafts.flushBeforeClosing()
        XCTAssertTrue(afterCreation)
        XCTAssertTrue(NoteDrafts(state: state).items.isEmpty)
        draft.buffer.text += "\n\nNewer edit"
        let afterEdit = await store.noteDrafts.flushBeforeClosing()
        XCTAssertTrue(afterEdit)
        let restored = AppStore(persistence: PersistenceStore(fileURL: state), autoLaunchRestore: false)
        defer { restored.shutdownMonitoring() }
        restored.startAutosaving()
        let late = try XCTUnwrap(restored.noteDrafts.items.first)
        XCTAssertEqual(late.buffer.createdFile, id)
        XCTAssertTrue(late.buffer.requiresChoice)
        XCTAssertEqual(late.buffer.text, draft.buffer.text)
        restored.showNote(late)
        late.buffer.text += " after relaunch"
        await restored.noteDrafts.autosave?.flush()
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["Cove.md"])
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "# Cove")
    }

    func testReturningToCreatedTextAfterRecoveryDoesNotOfferAnotherDraft() async throws {
        let (store, library) = try await fixture()
        defer { store.shutdownMonitoring() }
        store.beginNote(at: .library(library.id))
        let draft = try XCTUnwrap(store.noteDrafts.active)
        await draft.probe?.value
        let id = DocumentID(libraryID: library.id, relativePath: "Cove.md")
        let original = "# Cove"
        let url = root.appendingPathComponent(id.relativePath)
        try Data(original.utf8).write(to: url)
        draft.buffer.text = original + "\nMore"
        draft.didCreateFile(id, revision: DocumentRevisionHasher.sha256Hex(data: Data(original.utf8)))
        XCTAssertTrue(store.noteDrafts.flush())

        let recovered = NoteDrafts(state: state)
        let late = try XCTUnwrap(recovered.items.first)
        XCTAssertTrue(late.buffer.requiresChoice)
        XCTAssertEqual(late.buffer.text, original + "\nMore")
        late.buffer.text = original
        XCTAssertTrue(recovered.flush())
        XCTAssertTrue(NoteDrafts(state: state).items.isEmpty)
        XCTAssertEqual(try Data(contentsOf: url), Data(original.utf8))

        late.chooseNewDestination()
        XCTAssertTrue(recovered.flush())
        let copy = try XCTUnwrap(NoteDrafts(state: state).items.first)
        XCTAssertNil(copy.buffer.createdFile)
        XCTAssertNil(copy.buffer.createdRevision)
        XCTAssertEqual(copy.buffer.text, original)
    }

    func testRecoverySkipsOnlyKnownPublishedBytesAndKeepsOlderRecordsPrivate() throws {
        try FileManager.default.createDirectory(at: state.deletingLastPathComponent(), withIntermediateDirectories: true)
        addTeardownBlock { [base] in try? FileManager.default.removeItem(at: base) }
        let id = DocumentID(libraryID: UUID(), relativePath: "Cove.md")
        let saved = "Caf\u{00E9}"
        let revision = DocumentRevisionHasher.sha256Hex(data: Data(saved.utf8))
        let unchanged = NoteBuffer(id: UUID(), text: saved, createdFile: id, createdRevision: revision)
        let differentBytes = NoteBuffer(id: UUID(), text: "Cafe\u{0301}", createdFile: id, createdRevision: revision)
        let legacy = NoteBuffer(id: UUID(), text: saved, createdFile: id)
        let data = try JSONEncoder().encode([unchanged, differentBytes, legacy])
        try data.write(to: state.appendingPathExtension("notes"))

        let recovered = NoteDrafts(state: state)
        XCTAssertEqual(recovered.items.map(\.id), [differentBytes.id, legacy.id])
        XCTAssertTrue(recovered.items.allSatisfy { $0.buffer.requiresChoice && !$0.canAutosave })
        XCTAssertEqual(recovered.items.first?.buffer.createdRevision, revision)
    }

    func testLateTypingGoesThroughAnAlreadyOpenedSessionOnlyAtTheCreatedRevision() async throws {
        let (store, library) = try await fixture()
        defer { store.shutdownMonitoring() }
        store.startAutosaving()
        let id = DocumentID(libraryID: library.id, relativePath: "Cove.md")
        let url = root.appendingPathComponent(id.relativePath)
        try Data("# Cove".utf8).write(to: url)
        store.openDocument(id)
        await store.loadTask?.value
        await store.presentDefaultMarkdownMode()
        await store.sourceEditor.waitForEditorOpen()
        let revision = try XCTUnwrap(store.sourceEditor.session.baseRevision)
        store.beginNote(at: .library(library.id))
        let next = try XCTUnwrap(store.noteDrafts.active)
        let first = await store.sourceEditor.saveInterruptedCreation("# Cove\n\nLate typing", revision: revision)
        XCTAssertEqual(first?.revision, DocumentRevisionHasher.sha256Hex(data: Data("# Cove\n\nLate typing".utf8)))
        let stale = await store.sourceEditor.saveInterruptedCreation("Obsolete", revision: revision)
        XCTAssertNil(stale)
        XCTAssertTrue(store.noteDrafts.active === next)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "# Cove\n\nLate typing")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["Cove.md"])
    }

    func testOfflineEditRestartsOnReconnectAndOnlyReportsScheduledWork() async throws {
        let (store, library) = try await fixture()
        defer { store.shutdownMonitoring() }
        store.startAutosaving(newNoteDelay: .seconds(30))
        store.beginCreation(.note, at: .library(library.id))
        let draft = try XCTUnwrap(store.noteDrafts.active)
        await draft.probe?.value
        store.offlineLibraryIDs.insert(library.id)
        draft.buffer.text = "# Home"
        await store.noteDrafts.autosave?.flush()
        XCTAssertEqual(draft.saveStatus, "Private draft")
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
        store.offlineLibraryIDs.remove(library.id)
        await draft.probe?.value
        XCTAssertEqual(draft.saveStatus, "Saving…")
        await store.noteDrafts.autosave?.flush()
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("Home.md"), encoding: .utf8), "# Home")
        XCTAssertTrue(store.noteDrafts.items.isEmpty)
    }

    func testNewNoteRestartsIfTheSaveDetectsAnOutageBeforeTheLibraryScan() async throws {
        let (store, library) = try await fixture()
        defer { store.shutdownMonitoring() }
        store.startAutosaving(newNoteDelay: .seconds(30))
        store.beginNote(at: .library(library.id))
        let draft = try XCTUnwrap(store.noteDrafts.active)
        await draft.probe?.value
        let parent = try XCTUnwrap(draft.buffer.parent)
        draft.buffer.text = "# Jetty"
        let disconnected = base.appendingPathComponent("Offline")
        try FileManager.default.moveItem(at: root, to: disconnected)
        await store.noteDrafts.autosave?.flush()
        XCTAssertTrue(draft.disconnected)
        XCTAssertFalse(draft.buffer.requiresChoice)
        XCTAssertEqual(draft.buffer.parent, parent)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: disconnected.path).isEmpty)
        store.offlineLibraryIDs.insert(library.id)
        try FileManager.default.moveItem(at: disconnected, to: root)
        store.offlineLibraryIDs.remove(library.id)
        await draft.probe?.value
        await store.noteDrafts.autosave?.flush()
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("Jetty.md"), encoding: .utf8), draft.buffer.text)
        XCTAssertTrue(store.noteDrafts.items.isEmpty)
    }

    func testSaveNowDuringFolderCheckStillSavesIfAnotherDraftTakesFocus() async throws {
        try await checkSaveDuringFolderCheck(recovered: false)
    }

    func testSaveNowOnRecoveredDraftSurvivesNavigationDuringFolderCheck() async throws {
        try await checkSaveDuringFolderCheck(recovered: true)
    }

    private func checkSaveDuringFolderCheck(recovered: Bool) async throws {
        let (store, library) = try await fixture()
        defer { store.shutdownMonitoring() }
        store.startAutosaving(newNoteDelay: .seconds(30))
        if recovered {
            let restored = NoteDraft(NoteBuffer(id: UUID(), location: NoteLocation(library), text: "# Right away"))
            restored.owner = store.noteDrafts
            store.noteDrafts.items.append(restored)
            store.showNote(restored)
        } else {
            store.beginNote(at: .library(library.id))
            store.noteDrafts.active?.buffer.text = "# Right away"
        }
        let draft = try XCTUnwrap(store.noteDrafts.active)
        await draft.probe?.value
        XCTAssertEqual(draft.wantsAutosave, !recovered)
        draft.probe = Task { @MainActor in
            draft.probe = nil
            store.beginNote(at: .library(library.id))
        }
        await store.saveNote(draft)
        XCTAssertFalse(store.noteDrafts.active === draft)
        XCTAssertFalse(store.noteDrafts.items.contains { $0 === draft })
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("Right away.md"), encoding: .utf8), draft.buffer.text)
        store.goBack()
        await store.loadTask?.value
        XCTAssertEqual(store.currentDocumentID?.relativePath, "Right away.md")
        XCTAssertTrue(store.backHistory.isEmpty)
    }

    func testBackVisitsConsecutiveNotesInOrderWhenNeitherTimerFired() async throws {
        let (store, library) = try await fixture()
        defer { store.shutdownMonitoring() }
        store.startAutosaving(newNoteDelay: .seconds(30))
        let previous = DocumentID(libraryID: library.id, relativePath: "Original.md")
        try Data("# Original".utf8).write(to: root.appendingPathComponent(previous.relativePath))
        store.openDocument(previous)
        await store.loadTask?.value
        for title in ["Blue", "Golden", "Dusk"] {
            store.beginNote(at: .library(library.id))
            let note = try XCTUnwrap(store.noteDrafts.active)
            note.showsSource = title == "Golden"
            note.buffer.text = "# \(title)"
            note.buffer.selection = EditorSelection(location: 3)
        }
        await store.noteDrafts.autosave?.flush()
        XCTAssertEqual(store.currentDocumentID?.relativePath, "Dusk.md")
        XCTAssertEqual(store.backHistory.map(\.documentID.relativePath), ["Original.md", "Blue.md", "Golden.md"])
        XCTAssertEqual(store.backHistory.last?.mode, .source)
        XCTAssertEqual(store.backHistory.last?.selection?.location, 3)
        for name in ["Golden.md", "Blue.md", "Original.md"] {
            store.goBack()
            await store.loadTask?.value
            XCTAssertEqual(store.loadedDocument?.id.relativePath, name)
        }
        XCTAssertFalse(store.canGoBack)
        for name in ["Blue.md", "Golden.md", "Dusk.md"] {
            store.goForward()
            await store.loadTask?.value
            XCTAssertEqual(store.loadedDocument?.id.relativePath, name)
        }
        XCTAssertFalse(store.canGoForward)
    }

    func testDiscardRetiresTheEditorImmediatelyEvenWhenThePreviousFileIsGone() async throws {
        let (store, library) = try await fixture()
        defer { store.shutdownMonitoring() }
        store.startAutosaving(newNoteDelay: .seconds(30))
        store.beginNote(at: .library(library.id))
        store.noteDrafts.active?.buffer.text = "# Golden"
        store.beginNote(at: .library(library.id))
        await store.noteDrafts.autosave?.flush()
        let discarded = try XCTUnwrap(store.noteDrafts.active)
        discarded.buffer.text = "# Scratch"
        try FileManager.default.removeItem(at: root.appendingPathComponent("Golden.md"))
        store.discardNote(discarded)
        XCTAssertNil(store.noteDrafts.presented)
        XCTAssertTrue(store.noteDrafts.items.isEmpty)
        await store.loadTask?.value
        XCTAssertNil(store.noteDrafts.presented)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
        store.beginNote(at: .library(library.id))
        store.noteDrafts.active?.buffer.text = "# Next"
        await store.noteDrafts.autosave?.flush()
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["Next.md"])
    }

    func testBackFromDraftSkipsAMissingFileWithoutLosingEarlierNotes() async throws {
        try await checkBackBeforeOpenCompletes(missing: true)
    }

    func testDoubleBackFromDraftKeepsTheSkippedNoteInForwardHistory() async throws {
        try await checkBackBeforeOpenCompletes(missing: false)
    }

    private func checkBackBeforeOpenCompletes(missing: Bool) async throws {
        let (store, library) = try await fixture()
        defer { store.shutdownMonitoring() }
        store.startAutosaving(newNoteDelay: .seconds(30))
        for title in ["Blue", "Golden"] {
            store.beginNote(at: .library(library.id))
            store.noteDrafts.active?.buffer.text = "# \(title)"
        }
        store.beginNote(at: .library(library.id))
        await store.noteDrafts.autosave?.flush()
        let draft = try XCTUnwrap(store.noteDrafts.active)
        XCTAssertEqual(store.noteDrafts.savedHistory.map(\.documentID.relativePath), ["Blue.md", "Golden.md"])
        if missing { try FileManager.default.removeItem(at: root.appendingPathComponent("Golden.md")) }
        store.goBack()
        if missing { await store.loadTask?.value }
        XCTAssertTrue(store.noteDrafts.active === draft)
        store.goBack()
        await store.loadTask?.value
        XCTAssertEqual(store.loadedDocument?.id.relativePath, "Blue.md")
        XCTAssertFalse(store.canGoBack)
        XCTAssertEqual(store.forwardHistory.map(\.documentID.relativePath), missing ? [] : ["Golden.md"])
        if !missing {
            store.goForward()
            await store.loadTask?.value
            XCTAssertEqual(store.loadedDocument?.id.relativePath, "Golden.md")
        }
    }

    func testOpeningADocumentIncludesTheNoteStillSavingBehindABlankDraft() async throws {
        let (store, library) = try await fixture()
        defer { store.shutdownMonitoring() }
        store.startAutosaving(newNoteDelay: .seconds(30))
        let original = DocumentID(libraryID: library.id, relativePath: "Original.md")
        let other = DocumentID(libraryID: library.id, relativePath: "Other.md")
        for id in [original, other] { try Data("# Heading".utf8).write(to: root.appendingPathComponent(id.relativePath)) }
        store.openDocument(original)
        await store.loadTask?.value
        store.beginNote(at: .library(library.id))
        let draft = try XCTUnwrap(store.noteDrafts.active)
        draft.buffer.text = "# Before"
        store.beginNote(at: .library(library.id))
        store.openDocument(other)
        await store.loadTask?.value
        XCTAssertEqual(store.loadedDocument?.id, other)
        XCTAssertEqual(store.backHistory.map(\.documentID.relativePath), ["Original.md", "Before.md"])
        store.goBack()
        await store.loadTask?.value
        XCTAssertEqual(store.loadedDocument?.id.relativePath, "Before.md")
        XCTAssertEqual(store.backHistory.map(\.documentID), [original])
    }

    func testPendingNoteHistoryFollowsFinderRenameAndForgetsRemovedLibrary() async throws {
        let (store, library) = try await fixture()
        defer { store.shutdownMonitoring() }
        store.startAutosaving(newNoteDelay: .seconds(30))
        store.beginNote(at: .library(library.id))
        let draft = try XCTUnwrap(store.noteDrafts.active)
        draft.buffer.text = "# Dawn"
        store.beginNote(at: .library(library.id))
        await store.noteDrafts.autosave?.flush()
        let first = try XCTUnwrap(store.noteDrafts.savedHistory.first)
        XCTAssertEqual(first.documentID.relativePath, "Dawn.md")
        let scanner = LibrarySnapshotScanner()
        let before = try await scanner.scanSnapshot(for: library).get()
        try FileManager.default.moveItem(at: root.appendingPathComponent("Dawn.md"), to: root.appendingPathComponent("Daybreak.md"))
        let after = try await scanner.scanSnapshot(for: library).get()
        let reconciliation = LibraryReconciler.reconcile(previous: before, current: after)
        await store.applySuccessfulSnapshot(after, reconciliation: reconciliation, isInitialBaseline: false)
        XCTAssertEqual(store.noteDrafts.savedHistory.first?.documentID.relativePath, "Daybreak.md")
        store.goBack()
        await store.loadTask?.value
        XCTAssertEqual(store.loadedDocument?.id.relativePath, "Daybreak.md")

        store.beginNote(at: .library(library.id))
        let second = try XCTUnwrap(store.noteDrafts.active)
        second.buffer.text = "# Noon"
        store.beginNote(at: .library(library.id))
        await store.noteDrafts.autosave?.flush()
        XCTAssertEqual(store.noteDrafts.savedHistory.count, 1)
        store.removeLibrary(id: library.id)
        await store.lastRemoveLibraryTask?.value
        XCTAssertTrue(store.noteDrafts.savedHistory.isEmpty)
    }

    func testFirstSaveKeepsModeAndSelectionWhenReplacingAnotherEditor() async throws {
        let (store, library) = try await fixture()
        defer { store.shutdownMonitoring() }
        let prior = DocumentID(libraryID: library.id, relativePath: "Previous.md")
        try "# Previous".write(to: root.appendingPathComponent(prior.relativePath), atomically: true, encoding: .utf8)
        store.openDocument(prior)
        await store.loadTask?.value
        await store.presentDefaultMarkdownMode()
        await store.sourceEditor.waitForEditorOpen()
        XCTAssertTrue(store.sourceEditor.isEditing)

        for mode in [MarkdownWorkspaceMode.source, .live] {
            store.beginCreation(.note, at: .library(library.id))
            let draft = try XCTUnwrap(store.noteDrafts.active)
            await draft.probe?.value
            XCTAssertFalse(draft.showsSource)
            draft.showsSource = mode == .source
            let title = mode == .source ? "Sunrise" : "Blue hour"
            let markdown = "# \(title)\n\n🌅 First **light** over the bay."
            let selection = EditorSelection(nsRange: (markdown as NSString).range(of: "light"))
            draft.buffer.text = markdown
            draft.buffer.selection = selection
            let id = DocumentID(libraryID: library.id, relativePath: "\(title).md")
            let url = root.appendingPathComponent(id.relativePath)
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
            await store.saveNote(draft)
            XCTAssertNil(store.noteDrafts.presented)
            XCTAssertTrue(store.noteDrafts.items.isEmpty)
            XCTAssertEqual(store.sourceEditor.session.documentID, id)
            XCTAssertEqual(store.sourceEditor.mode, mode)
            XCTAssertEqual(store.sourceEditor.selection, selection)
            XCTAssertEqual(store.sourceEditor.text, markdown)
            XCTAssertEqual(store.sourceEditor.newNoteFocus, id)
            XCTAssertEqual(try Data(contentsOf: url), Data(markdown.utf8))
        }
    }

    func testFolderToDraftToSearchAndBackPublishesOnlyOnSave() async throws {
        let (store, library) = try await fixture()
        defer { store.shutdownMonitoring() }
        store.beginCreation(.folder, at: .library(library.id))
        let folder = try XCTUnwrap(store.creation)
        folder.name = "Autumn"
        await store.submitCreation()
        let target = DocumentID(libraryID: library.id, relativePath: "Autumn")
        try await waitUntil { store.latestSnapshotsByLibrary[library.id]?.folders.contains(target.relativePath) == true && store.applyingItemScans[library.id] == 0 }
        XCTAssertEqual(store.itemFeedback.focusRequest, LibraryTarget(id: target, folder: true))
        XCTAssertEqual(store.selectedSidebar, .folder(libraryID: library.id, relativePath: target.relativePath))

        // A delayed sidebar focus handoff must not reclaim shortcuts from the new editor.
        store.selectFolderRow(target)
        store.beginCreation(.note)
        let note = try XCTUnwrap(store.noteDrafts.active)
        let text = "---\ntags: [travel/iceland]\n---\n# First light\n\nA quiet cove. #scouting\n"
        note.buffer.text = text
        await store.pendingFolderFocus?.value
        XCTAssertNil(store.focusedLibraryItem)
        XCTAssertEqual(note.buffer.location?.directory, "Autumn")

        store.startTextSearch(filterFocused: false)
        XCTAssertNil(store.noteDrafts.active)
        XCTAssertEqual(store.searchScope, .library(library.id))
        store.closeSearch()
        let studio = base.appendingPathComponent("Studio")
        try FileManager.default.createDirectory(at: studio, withIntermediateDirectories: false)
        let other = try XCTUnwrap(store.addLibrary(url: studio))
        store.selectSidebar(.library(other.id))
        store.showNote(note)
        await note.probe?.value
        XCTAssertEqual(store.documentScope, .folder(libraryID: library.id, relativePath: "Autumn"))
        XCTAssertEqual(store.launchScope, .library(library.id))
        store.beginCreation(.folder)
        XCTAssertEqual(store.creation?.library.id, library.id)
        XCTAssertEqual(store.creation?.directory, "Autumn")
        store.cancelFolderCreation()
        XCTAssertNil(store.creation)
        XCTAssertTrue(store.noteDrafts.active === note)
        store.beginCreation(.note)
        XCTAssertEqual(store.noteDrafts.active?.buffer.location?.directory, "Autumn")
        store.returnFromDraft()
        XCTAssertTrue(store.noteDrafts.active === note)
        store.returnFromDraft()
        XCTAssertEqual(store.documentScope, .library(other.id))
        store.showNote(note)
        await note.probe?.value
        XCTAssertEqual(note.filename, "First light.md")
        let index = try SearchIndex(databaseURL: base.appendingPathComponent("probe.sqlite"))
        _ = try await index.syncLibrary(library)
        let before = try await index.search("tag:travel", in: [library])
        XCTAssertTrue(before.isEmpty)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("Autumn").path).isEmpty)

        await store.saveNote(note)
        let path = "Autumn/First light.md"
        let saved = DocumentID(libraryID: library.id, relativePath: path)
        try await waitUntil { store.loadedDocument?.id == saved }
        XCTAssertTrue(store.noteDrafts.items.isEmpty)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(path)), Data(text.utf8))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: studio.path).isEmpty)
        _ = try await index.syncLibrary(library)
        let after = try await index.search("tag:travel tag:scouting", in: [library])
        XCTAssertEqual(after.map(\.relativePath), [path])

        store.selectSidebar(.allLibraries)
        store.handleLinkTap(rawHref: try XCTUnwrap(TagLink.matches("#scouting").first).href)
        XCTAssertEqual(store.searchQuery, "tag:scouting")
        XCTAssertEqual(store.searchScope, .library(library.id))
        XCTAssertEqual(store.currentDocumentID, saved)
        await store.refreshReviewInboxFromStore()
        XCTAssertTrue(store.reviewInboxEntries.isEmpty)
        XCTAssertEqual(store.mcpGrantStatus(for: library.id), .off)
        XCTAssertEqual(store.mcpGrantStatus(for: other.id), .off)

        store.closeSearch()
        let reader = LibraryTarget(id: saved, folder: false)
        XCTAssertTrue(store.itemValue(for: reader).contains("Currently open"))
        store.beginCreation(.note, at: .library(library.id))
        XCTAssertNotNil(store.noteDrafts.active)
        XCTAssertFalse(store.itemValue(for: reader).contains("Currently open"))
        store.returnFromDraft()
        XCTAssertTrue(store.itemValue(for: reader).contains("Currently open"))
    }

    func testCancellingInlineFolderLeavesDraftInPlaceAndMoveCannotRetargetIt() async throws {
        let (store, library) = try await fixture()
        defer { store.shutdownMonitoring() }
        let directory = root.appendingPathComponent("Autumn")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let parent = SidebarSelection.folder(libraryID: library.id, relativePath: "Autumn")
        store.beginCreation(.note, at: parent)
        let note = try XCTUnwrap(store.noteDrafts.active)
        note.buffer.text = "# Forecast"
        await note.probe?.value
        XCTAssertNil(note.accessError)

        store.beginCreation(.folder, at: parent)
        XCTAssertEqual(store.creation?.directory, "Autumn")
        XCTAssertTrue(store.noteDrafts.active === note)
        store.creation = nil
        XCTAssertTrue(store.noteDrafts.active === note)
        store.returnFromDraft()
        store.saveImmediately()

        let move = try LibraryItemPlan(library: library, source: "Autumn", action: .move, destination: "Archive")
        _ = try move.execute(stateURL: state)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        store.showNote(note)
        await store.saveNote(note)
        XCTAssertTrue(store.noteDrafts.active === note)
        XCTAssertEqual(note.buffer.text, "# Forecast")
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("Archive").path).isEmpty)
        XCTAssertEqual(store.mcpGrantStatus(for: library.id), .off)
    }

    func testInAppMoveKeepsDraftOnItsOriginalFolderAndUpdatesRecentDestinations() async throws {
        let (store, library) = try await fixture()
        defer { store.shutdownMonitoring() }
        let nested = "Autumn/Scouting"
        try FileManager.default.createDirectory(at: root.appendingPathComponent(nested), withIntermediateDirectories: true)
        store.selectSidebar(.folder(libraryID: library.id, relativePath: nested))
        store.beginCreation(.note)
        let note = try XCTUnwrap(store.noteDrafts.active)
        note.buffer.text = "# Forecast"
        await note.probe?.value
        let captured = try XCTUnwrap(note.buffer.parent)
        store.noteDrafts.recent = [NoteLocation(library, nested)]
        store.returnFromDraft()
        let plan = try LibraryItemPlan(library: library, source: "Autumn", action: .move, destination: "Archive")
        _ = try plan.execute(stateURL: state)
        store.remapSelection(plan)
        await note.probe?.value
        XCTAssertEqual(note.buffer.parent, captured)
        XCTAssertEqual(note.buffer.location?.directory, "Archive/Scouting")
        XCTAssertEqual(store.noteDrafts.recent.first?.directory, "Archive/Scouting")

        store.showNote(note)
        await store.saveNote(note)
        let file = root.appendingPathComponent("Archive/Scouting/Forecast.md")
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "# Forecast")
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("Autumn").path))
    }

    func testMovingAndRestoringTheActiveDraftFolderDoesNotTakeFocusOrRecreateIt() async throws {
        let (store, library) = try await fixture()
        defer { store.shutdownMonitoring() }
        let trash = base.appendingPathComponent("Trash")
        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Autumn/Scouting"), withIntermediateDirectories: true)
        store.selectSidebar(.folder(libraryID: library.id, relativePath: "Autumn/Scouting"))
        store.beginCreation(.note)
        let note = try XCTUnwrap(store.noteDrafts.active)
        note.buffer.text = "# Forecast"
        await note.probe?.value
        let captured = try XCTUnwrap(note.buffer.parent)
        let move = try LibraryItemPlan(library: library, source: "Autumn", action: .move, destination: "Archive")
        _ = try move.execute(stateURL: state)
        store.remapSelection(move)
        await note.probe?.value
        let relocated = SidebarSelection.folder(libraryID: library.id, relativePath: "Archive/Scouting")
        XCTAssertEqual(store.documentScope, relocated)
        XCTAssertTrue(store.noteDrafts.active === note)
        XCTAssertEqual(note.buffer.parent, captured)

        let plan = try LibraryItemPlan(library: library, source: "Archive", action: .trash)
        let recovery = TrashRecovery(plan: plan, store: store)
        let receipt = try XCTUnwrap(plan.commit(stateURL: state, trashDirectory: trash))
        store.remapSelection(plan, beforeTrash: recovery)
        XCTAssertTrue(store.noteDrafts.active === note)
        XCTAssertNil(store.itemFeedback.focusRequest)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("Archive").path))
        try receipt.restore(stateURL: state)
        store.itemFeedback.pendingRestore = recovery
        store.scanLibrary(id: library.id, forceFullHash: false)
        try await waitUntil { store.latestSnapshotsByLibrary[library.id]?.folders.contains("Archive/Scouting") == true }
        store.finishItemFeedback(library.id)
        XCTAssertTrue(store.noteDrafts.active === note)
        XCTAssertNil(store.itemFeedback.focusRequest)
        XCTAssertEqual(note.buffer.text, "# Forecast")
        XCTAssertEqual(store.documentScope, relocated)
        XCTAssertEqual(note.buffer.parent, captured)
        let destination = root.appendingPathComponent("Archive/Scouting/Forecast.md")
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        await store.saveNote(note)
        XCTAssertEqual(try String(contentsOf: destination, encoding: .utf8), "# Forecast")
    }

    func testConfirmedRepairRefreshesLiveNoteQuietlyAndNextExternalChangeStillWarns() async throws {
        try await repairAfterExternalChange(markRead: true)
    }

    func testRepairOfNoteWithDismissedUnreadChangesPreservesReadBaseline() async throws {
        try await repairAfterExternalChange(markRead: false)
    }

    private func repairAfterExternalChange(markRead: Bool) async throws {
        let (store, library) = try await fixture()
        defer { store.shutdownMonitoring() }
        let source = root.appendingPathComponent("Route.md")
        let original = "[Plan](West/Brief.md#tide)\n\n[[Brief]]\n"
        let expected = "[Plan](West%20Coast/Brief.md#tide)\n\n[[Brief]]\n"
        let id = DocumentID(libraryID: library.id, relativePath: "Route.md")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("West"), withIntermediateDirectories: false)
        try Data("# Tide\n".utf8).write(to: root.appendingPathComponent("West/Brief.md"))
        try Data("# Route\n".utf8).write(to: source)
        store.scanLibrary(id: library.id)
        try await waitUntil { store.latestSnapshotsByLibrary[library.id]?.documents[id] != nil && store.applyingItemScans[library.id] == 0 }
        store.openDocument(id)
        try await waitUntil { store.loadedDocument?.id == id }
        store.markCurrentDocumentRead()
        await store.markReadTask?.value
        let editor = store.sourceEditor
        editor.beginEditing()
        try await waitUntil { editor.isEditing && editor.text == "# Route\n" }
        let baseline = try XCTUnwrap(store.currentDocumentRevision)
        try Data(original.utf8).write(to: source, options: .atomic)
        store.scanLibrary(id: library.id)
        try await waitUntil { editor.text == original && store.readerChangeNotice != nil && store.applyingItemScans[library.id] == 0 }
        if markRead {
            store.markCurrentDocumentRead()
            await store.markReadTask?.value
            XCTAssertTrue(store.currentDocumentReviewState?.isCurrentRevisionRead == true)
        } else {
            store.dismissReaderChangeNotice()
        }
        XCTAssertNotNil(store.currentDocumentComparison, "The old comparison stays available from the menu")
        XCTAssertNil(store.readerChangeNotice)
        store.saveImmediately()
        let live = try XCTUnwrap(store.library(for: library.id))
        let plan = try LibraryItemPlan(library: live, source: "West", action: .move, destination: "West Coast")
        let impact = try LinkImpact(plan: plan)
        let repair = try XCTUnwrap(impact.rows.first { $0.replacement != nil })
        store.selectSidebar(.folder(libraryID: library.id, relativePath: "West"))
        let outcome = try await store.commitReviewedMove(plan) { [state] openNote in
            let result = try impact.execute([repair.id], stateURL: state, openNote: openNote)
            // Let a monitor scan arrive before the move returns its receipt.
            _ = await store.changeMonitor.rescan(libraryID: library.id, forceFullHash: true)
            return result
        }
        XCTAssertEqual(outcome.remaining, [])
        XCTAssertTrue(outcome.failureReasons.isEmpty)
        try await store.reconcileItemChange(library.id)
        store.finishItemFeedback(library.id)
        try await waitUntil {
            store.pendingEditorSaves[id] == nil && store.applyingItemScans[library.id] == 0 &&
                store.currentDocumentReviewState?.currentRevision == store.currentDocumentRevision
        }
        XCTAssertEqual(store.selectedSidebar, .folder(libraryID: library.id, relativePath: "West Coast"))
        XCTAssertEqual(store.itemFeedback.focusRequest?.id.relativePath, "West Coast")
        XCTAssertEqual(try Data(contentsOf: source), Data(expected.utf8))
        XCTAssertEqual(store.loadedDocument?.sourceText, expected)
        XCTAssertEqual(editor.text, expected)
        XCTAssertTrue(editor.isEditing)
        XCTAssertNil(editor.session.statusMessage)
        if !markRead {
            XCTAssertEqual(store.currentDocumentReviewState?.lastReadRevision, baseline)
            XCTAssertEqual(store.readerChangeNotice?.priorRevision, baseline)
            return
        }
        XCTAssertEqual(store.currentDocumentReviewState?.lastReadRevision, store.currentDocumentRevision)
        XCTAssertNil(store.currentDocumentComparison)
        XCTAssertNil(store.readerChangeNotice)
        XCTAssertNil(store.currentDocumentReviewState?.lastReviewedRevision)

        let external = expected + "\nFrom a different editor.\n"
        try Data(external.utf8).write(to: source, options: .atomic)
        store.scanLibrary(id: library.id)
        try await waitUntil { editor.text == external && store.currentDocumentComparison != nil }
        XCTAssertEqual(editor.session.statusMessage, "Reloaded changes from disk.")
        XCTAssertTrue(store.readerChangeNotice?.detectedWhileOpen == true)
        store.markCurrentDocumentRead()
        await store.markReadTask?.value
        XCTAssertNil(store.readerChangeNotice)
        XCTAssertNil(editor.session.statusMessage)
    }

    func testAliasCannotBorrowAnotherLibrarysNameOrPathInPickers() async throws {
        let (store, _) = try await fixture()
        defer { store.shutdownMonitoring() }
        let alias = LibraryRecord(displayName: "Notes", rootPath: "/x/Work")
        let notes = LibraryRecord(displayName: "Notes", rootPath: "/y/Notes")
        let work = LibraryRecord(displayName: "Work", rootPath: "/z/Work")
        store.libraries = [alias, notes, work]
        XCTAssertEqual(store.searchLibraryOptions.map(\.displayName), ["x/Work", "y/Notes", "Work"])
        let receipt = ReviewInboxRowItem(
            documentID: DocumentID(libraryID: alias.id, relativePath: "Route.md"), title: "Route", libraryName: alias.displayName,
            readState: .unread, reviewState: .reviewed, isReviewRequested: true
        )
        XCTAssertEqual(receipt.qualifiedPath(in: store), "x/Work › Route.md")
        store.libraries[2].displayName = "X/work"
        XCTAssertEqual(store.libraryLabel(for: alias.id), "/x/Work")
        XCTAssertEqual(store.libraryLabel(for: work.id), "X/work")
        XCTAssertEqual(receipt.qualifiedPath(in: store), "/x/Work › Route.md")
        store.libraries.removeAll { $0.id == notes.id }
        XCTAssertEqual(receipt.qualifiedPath(in: store), "Notes › Route.md")
    }

    func testQuickOpenReturnLoadsTheHighlightedFileAcrossLibraries() async throws {
        let (store, first) = try await fixture()
        defer { store.shutdownMonitoring() }
        let other = base.appendingPathComponent("Office/Journal")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        try Data("Office".utf8).write(to: other.appendingPathComponent("Route.md"))
        try Data("Home".utf8).write(to: root.appendingPathComponent("Route.md"))
        let second = try XCTUnwrap(store.addLibrary(url: other))
        _ = await store.changeMonitor.rescan(libraryID: first.id, forceFullHash: true)
        try await waitUntil { [first, second].allSatisfy { store.documentsByLibrary[$0.id]?.count == 1 } }
        let matches = QuickOpenMatches(query: "Route.md", scope: .all, library: first.id,
                                       libraries: store.libraries, catalog: store.documentsByLibrary)
        XCTAssertEqual(matches.rows.count, 2)
        let cursor = QuickOpenCursor()
        store.quickOpen()
        cursor.id = matches.selectedRow(preferred: nil)?.id
        let submit = { cursor.submit(in: matches, to: store) }
        let expected = try XCTUnwrap(matches.rows.last?.id)
        XCTAssertNotEqual(cursor.id, expected)
        XCTAssertEqual(cursor.move(by: 1, in: matches), expected)
        // The submit action was installed before the user moved the highlight.
        submit()
        try await waitUntil { store.loadedDocument?.id == expected }
        XCTAssertEqual(store.currentDocumentID, expected)
        XCTAssertFalse(store.isQuickOpenPresented)
    }

    func testSameNamedVaultsKeepTheParentInCreationAndFileCommands() async throws {
        let (store, first) = try await fixture()
        defer { store.shutdownMonitoring() }
        XCTAssertNil(SidebarView.libraryContext(name: first.displayName, label: store.libraryLabel(for: first.id)))
        let office = base.appendingPathComponent("Office/Journal")
        try FileManager.default.createDirectory(at: office.appendingPathComponent("Prints"), withIntermediateDirectories: true)
        let second = try XCTUnwrap(store.addLibrary(url: office))
        try await waitUntil { store.latestSnapshotsByLibrary[second.id]?.folders.contains("Prints") == true }
        let label = store.libraryLabel(for: second.id)
        XCTAssertEqual(label, "Office/Journal")
        XCTAssertEqual(SidebarView.libraryContext(name: second.displayName, label: label), "Office")
        XCTAssertNotEqual(store.libraryLabel(for: first.id), label)
        let destinations = NoteFolderQuery(store: store, query: "office").results()
        XCTAssertEqual(destinations.map(\.library.id), [second.id, second.id])
        XCTAssertEqual(destinations.map(\.directory), ["", "Prints"])
        XCTAssertEqual(store.notePath(destinations.last), "Office/Journal › Prints")

        let source = DocumentID(libraryID: second.id, relativePath: "Prints")
        let chooser = MoveDestination(library: second, source: source, label: label)
        XCTAssertThrowsError(try chooser.directory(first.rootURL)) { error in
            XCTAssertTrue(error.localizedDescription.contains("Office/Journal"))
        }
        let plan = try LibraryItemPlan(library: second, source: "Prints", action: .trash)
        let alert = store.confirmationAlert(plan)
        XCTAssertTrue(alert.messageText.contains("Office/Journal / Prints"))
        XCTAssertTrue(alert.informativeText.contains("This folder is empty."))
        XCTAssertNil(alert.accessoryView)
        XCTAssertTrue(FileManager.default.fileExists(atPath: office.appendingPathComponent("Prints").path))
    }

    func testOnlyDeliberateNavigationParksTheWriter() async throws {
        let (store, library) = try await fixture()
        defer { store.shutdownMonitoring() }
        store.beginCreation(.note, at: .library(library.id))
        let note = try XCTUnwrap(store.noteDrafts.active)
        note.buffer.text = "# First light"
        await note.probe?.value
        let studio = base.appendingPathComponent("Studio")
        try FileManager.default.createDirectory(at: studio, withIntermediateDirectories: true)
        let other = try XCTUnwrap(store.addLibrary(url: studio))
        XCTAssertNil(store.noteDrafts.active)
        XCTAssertEqual(store.documentScope, .library(other.id))

        store.showNote(note)
        XCTAssertEqual(store.documentScope, .library(library.id))
        store.removeLibrary(id: other.id)
        XCTAssertTrue(store.noteDrafts.active === note)
        XCTAssertEqual(store.documentScope, .library(library.id))
        store.beginCreation(.folder)
        let folder = try XCTUnwrap(store.creation)
        folder.name = "Coast"
        await store.submitCreation()
        XCTAssertTrue(store.noteDrafts.active === note)
        XCTAssertEqual(note.buffer.location?.directory, "")
        XCTAssertEqual(store.documentScope, .library(library.id))
        try await waitUntil { store.latestSnapshotsByLibrary[library.id]?.folders.contains("Coast") == true }
        let target = LibraryTarget(id: DocumentID(libraryID: library.id, relativePath: "Coast"), folder: true)
        store.revealItem(target)
        XCTAssertNil(store.noteDrafts.active)
        XCTAssertEqual(store.itemFeedback.focusRequest, target)
        XCTAssertEqual(store.documentScope, .folder(libraryID: library.id, relativePath: "Coast"))
        XCTAssertEqual(store.noteDrafts.items.first?.buffer.text, "# First light")
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("Coast").path).isEmpty)
    }
}
