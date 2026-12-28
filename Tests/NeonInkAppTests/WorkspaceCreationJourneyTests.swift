import AppKit
import Foundation
@testable import NeonInk
@testable import NeonInkCore
import SwiftUI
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
        store.resumeTestDraft()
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
        store.resumeTestDraft()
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
        store.resumeTestDraft(at: .library(library.id))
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
        store.resumeTestDraft(at: parent)
        let note = try XCTUnwrap(store.noteDrafts.active)
        note.buffer.text = "# Forecast"
        await note.probe?.value
        XCTAssertNil(note.accessError)
        let captured = try XCTUnwrap(note.buffer.parent)

        store.beginCreation(.folder, at: parent)
        XCTAssertEqual(store.creation?.directory, "Autumn")
        XCTAssertTrue(store.noteDrafts.active === note)
        store.cancelFolderCreation()
        XCTAssertNil(store.creation)
        XCTAssertTrue(store.noteDrafts.active === note)
        XCTAssertEqual(note.buffer.parent, captured)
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
        store.resumeTestDraft()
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
        store.resumeTestDraft()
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
        XCTAssertEqual(recovery.target, LibraryTarget(id: DocumentID(libraryID: library.id, relativePath: "Archive"), folder: true))
        let receipt = try XCTUnwrap(plan.commit(stateURL: state, trashDirectory: trash))
        store.remapSelection(plan, beforeTrash: recovery)
        XCTAssertTrue(store.noteDrafts.active === note)
        XCTAssertNil(store.itemFeedback.focusRequest)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("Archive").path))
        try receipt.restore(stateURL: state)
        store.itemFeedback.pendingRestore = recovery
        store.scanLibrary(id: library.id, forceFullHash: false)
        // The scan itself has to deliver the recovery, even with a draft open.
        try await waitUntil {
            store.latestSnapshotsByLibrary[library.id]?.folders.contains("Archive/Scouting") == true
                && store.pendingItemScans[library.id] == nil && store.applyingItemScans[library.id, default: 0] == 0
                && store.itemFeedback.pendingRestore == nil
        }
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
        let outcome = try await store.commitReviewedWrites(in: plan.library.id, moving: plan) { [state] openNote in
            let result = try impact.execute([repair.id], stateURL: state, openNote: openNote)
            // Let a monitor scan arrive before the move returns its receipt.
            _ = await store.changeMonitor.rescan(libraryID: library.id, forceFullHash: true)
            return result
        }
        XCTAssertEqual(outcome.remaining, [])
        XCTAssertTrue(outcome.failureReasons.isEmpty)
        await store.reconcileItemChange(library.id)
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
            target: .init(revision: "current", revisionGeneration: 1, submittedGeneration: 1),
            readState: .unread, reviewState: .reviewed, isReviewRequested: true
        )
        XCTAssertEqual(receipt.qualifiedPath(in: store), "x/Work › Route.md")
        store.libraries[2].displayName = "X/work"
        XCTAssertEqual(store.libraryLabel(for: alias.id), "/x/Work")
        XCTAssertEqual(store.libraryLabel(for: work.id), "X/work")
        XCTAssertEqual(receipt.qualifiedPath(in: store), "/x/Work › Route.md")
        let absolute = LibraryRecord(displayName: "/x/Work", rootPath: "/w/Other")
        store.libraries.append(absolute)
        let other = ReviewInboxRowItem(
            documentID: DocumentID(libraryID: absolute.id, relativePath: "Route.md"), title: "Route", libraryName: absolute.displayName,
            target: .init(revision: "current", revisionGeneration: 1, submittedGeneration: 1),
            readState: .unread, reviewState: .reviewed, isReviewRequested: true
        )
        let path = receipt.qualifiedPath(in: store)
        for _ in 0..<2 {
            XCTAssertEqual(Set(store.searchLibraryOptions.map(\.displayName)).count, 4)
            XCTAssertEqual(receipt.qualifiedPath(in: store), path)
            XCTAssertNotEqual(path, other.qualifiedPath(in: store))
            store.libraries.reverse()
        }
        store.libraries.removeAll { $0.id == notes.id }
        XCTAssertEqual(receipt.qualifiedPath(in: store), "Notes › Route.md")
    }

    func testQuickOpenScopeAndExactNamePriority() async throws {
        let (store, library) = try await fixture()
        defer { store.shutdownMonitoring() }
        let search = QuickOpenStore()
        XCTAssertEqual(search.scope.symbol(isCloud: true), "icloud")
        search.scope = .all
        XCTAssertEqual(search.scope.symbol(isCloud: true), "books.vertical")
        search.scope = .local
        XCTAssertEqual(search.scope.symbol(isCloud: true), "icloud")
        XCTAssertEqual(search.scope.symbol(isCloud: false), "folder")
        let query = Array(repeating: "a", count: 31).joined(separator: " ")
        for name in ["a.md", query + ".md"] {
            try Data("Note".utf8).write(to: root.appendingPathComponent(name))
        }
        let items = try LibraryFileSystem.scanLibrary(library).get()
        let matches = QuickOpenMatches(query: query, scope: search.scope, library: library.id,
                                       libraries: [library], catalog: [library.id: items])
        XCTAssertEqual(matches.rows.count, 2)
        XCTAssertEqual(matches.selectedRow(preferred: nil)?.id.fileName, query + ".md")
    }

    func testLibraryRootFolderCannotMasqueradeAsRoot() async throws {
        let (store, library) = try await fixture()
        defer { store.shutdownMonitoring() }
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Library root"), withIntermediateDirectories: true)
        for path in ["Cove.md", "Library root/Cove.md", "Bay.md", "Library root/Bay.md"] {
            try Data("Note".utf8).write(to: root.appendingPathComponent(path))
        }
        let items = try LibraryFileSystem.scanLibrary(library).get()
        let locations = DocumentLocations([library.id: items])
        let filtered = items.filter { $0.fileName == "Cove.md" }
        XCTAssertEqual(filtered.count, 2)
        XCTAssertEqual(Set(filtered.map { locations.subtitle($0.id) }), ["Cove.md", "Library root/Cove.md"])
        let ordinary = DocumentID(libraryID: library.id, relativePath: "Other/Bay.md")
        let rootID = DocumentID(libraryID: library.id, relativePath: "Bay.md")
        XCTAssertEqual(DocumentLocations(groups: [[rootID, ordinary]]).subtitle(rootID), "Library root")
        for folder in ["Library Root", "library root"] {
            let nested = DocumentID(libraryID: library.id, relativePath: folder + "/Bay.md")
            let labels = DocumentLocations(groups: [[nested, rootID]])
            XCTAssertEqual(labels.subtitle(rootID), rootID.relativePath)
            XCTAssertEqual(labels.subtitle(nested), nested.relativePath)
        }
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
        let cursor = QuickOpenStore()
        store.quickOpen()
        cursor.id = matches.selectedRow(preferred: nil)?.id
        let submit = { cursor.submit(in: matches, open: store.openQuickOpenResult) }
        let expected = try XCTUnwrap(matches.rows.last?.id)
        XCTAssertNotEqual(cursor.id, expected)
        XCTAssertEqual(cursor.move(by: 1, in: matches), expected)
        // The submit action was installed before the user moved the highlight.
        submit()
        try await waitUntil { store.loadedDocument?.id == expected }
        XCTAssertEqual(store.currentDocumentID, expected)
        XCTAssertFalse(store.isQuickOpenPresented)
    }

    func testReturnInQuickOpenUsesTheHighlightAndIgnoresAFileThatDisappeared() async throws {
        _ = NSApplication.shared
        let (store, first) = try await fixture()
        defer { store.shutdownMonitoring() }
        let other = base.appendingPathComponent("Studio")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        try Data("Studio".utf8).write(to: other.appendingPathComponent("Route.md"))
        try Data("Journal".utf8).write(to: root.appendingPathComponent("Route.md"))
        let second = try XCTUnwrap(store.addLibrary(url: other))
        _ = await store.changeMonitor.rescan(libraryID: first.id, forceFullHash: true)
        try await waitUntil { [first, second].allSatisfy { store.documentsByLibrary[$0.id]?.count == 1 } }
        store.selectSidebar(.allLibraries)
        let order = QuickOpenMatches(query: "Route", scope: .automatic, library: nil, libraries: store.libraries, catalog: store.documentsByLibrary).rows.map(\.id)
        guard order.count == 2 else { return XCTFail("Expected one matching note in each library: \(order)") }

        func mount() -> NSWindow {
            store.quickOpen()
            let sheet = QuickOpenSheet(
                catalog: { store.quickOpenCatalog }, colors: store.activeColors,
                libraryLabel: store.libraryLabel, displayLocation: store.displayLocation, isCloudLibrary: { _ in false },
                cancel: { store.isQuickOpenPresented = false }, chooseFolder: { XCTFail("Return asked for a folder") },
                searchText: { _, _ in XCTFail("Return searched text") }, reveal: { _ in XCTFail("Return opened Finder") },
                open: store.openQuickOpenResult
            )
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 490), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.alphaValue = 0
            window.contentView = NSHostingView(rootView: sheet)
            window.orderBack(nil)
            return window
        }
        func press(_ code: UInt16, _ text: String, _ flags: NSEvent.ModifierFlags = [], in window: NSWindow) throws {
            window.sendEvent(try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code
            )))
        }
        func settle(_ window: NSWindow) async throws {
            for _ in 0..<10 {
                window.contentView?.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(20))
            }
        }
        func search(in window: NSWindow) async throws {
            try await waitUntil {
                window.contentView?.layoutSubtreeIfNeeded()
                return window.firstResponder is NSTextView
            }
            (window.firstResponder as? NSTextView)?.insertText("Route", replacementRange: NSRange(location: NSNotFound, length: 0))
            try await settle(window)
        }

        // The highlighted file leaves the catalog, and Return arrives before the sheet redraws.
        var window = mount()
        defer { window.close() }
        try await search(in: window)
        let catalog = store.documentsByLibrary
        store.documentsByLibrary[order[0].libraryID] = []
        try press(36, "\r", in: window)
        try await settle(window)
        XCTAssertTrue(store.isQuickOpenPresented)
        XCTAssertNotEqual(store.currentDocumentID, order[0])
        XCTAssertNotEqual(store.currentDocumentID, order[1])
        // The remaining file is highlighted now, so the same key opens it.
        try press(36, "\r", in: window)
        try await waitUntil { store.loadedDocument?.id == order[1] }
        XCTAssertFalse(store.isQuickOpenPresented)
        window.close()

        // Moving to the second row changes what Return opens.
        store.documentsByLibrary = catalog
        store.openDocument(order[0])
        try await waitUntil { store.loadedDocument?.id == order[0] }
        window = mount()
        try await search(in: window)
        try press(125, "\u{F701}", [.function, .numericPad], in: window)
        try await settle(window)
        try press(36, "\r", in: window)
        try await waitUntil { store.loadedDocument?.id == order[1] }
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
        store.resumeTestDraft(at: .library(library.id))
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
        XCTAssertEqual(store.libraries.map(\.id), [library.id])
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
