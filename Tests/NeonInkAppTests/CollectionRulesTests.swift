import AppKit
@testable import NeonInk
@testable import NeonInkCore
import SwiftUI
import Synchronization
import XCTest

@MainActor
final class CollectionRulesTests: XCTestCase {
    private let base = URL(fileURLWithPath: "/private/tmp", isDirectory: true).appendingPathComponent(UUID().uuidString)
    private var store: AppStore!
    private var library: LibraryRecord!

    override func tearDown() async throws {
        store?.shutdownMonitoring()
        try? FileManager.default.removeItem(at: base)
    }

    private func write(_ text: String, to name: String) throws {
        try Data(text.utf8).write(to: library.rootURL.appendingPathComponent(name))
    }

    private func start(_ notes: [String: String]) async throws {
        let root = base.appendingPathComponent("Northlight")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        library = LibraryRecord(displayName: "Northlight", rootPath: root.path, rootIdentity: LibraryRootIdentity.capture(at: root))
        for (name, text) in notes { try write(text, to: name) }
        let persistence = PersistenceStore(fileURL: base.appendingPathComponent("Profile/state.json"))
        try persistence.save(AppStateSnapshot(libraries: [library]))
        store = AppStore(persistence: persistence, autoLaunchRestore: false)
        try await scan()
    }

    private func scan() async throws {
        try await scan(store, library)
        await store.lastSearchSyncTask?.value
        await store.collectionResults.task?.value
    }

    private func open(_ query: String, reading: ReadingFilter = .init(), note: String) async throws -> DocumentID {
        let search = SavedSearch(name: "Photos to finish", query: query, scope: .library(library.id), reading: reading)
        try store.saveCollection(search)
        store.selectSidebar(.collection(search.id))
        await store.collectionResults.task?.value
        let id = DocumentID(libraryID: library.id, relativePath: note)
        store.openDocument(id)
        await flushDocumentWork(store)
        return id
    }

    private let unfinished = "# Route Cards\n#travel\n\n- [x] Huts\n- [ ] Blue hour\n\n![[map.png]]"
    private var done: String { unfinished.replacingOccurrences(of: "[ ]", with: "[x]") }

    func testLastTaskKeepsTheOpenNoteWithoutCountingIt() async throws {
        try await start(["Route Cards.md": unfinished, "Other.md": "Nothing to do"])
        let id = try await open("has:task has:attachment", note: "Route Cards.md")
        store.documentsCursor = id
        func expectUnfinished(line: UInt = #line) {
            XCTAssertEqual(store.visibleDocuments.map(\.id), [id], line: line)
            XCTAssertNil(store.finishedCollectionNote, line: line)
            XCTAssertEqual(store.collectionRows.map(\.id), [id], line: line)
        }
        expectUnfinished()
        try write(done, to: "Route Cards.md")
        try await scan()
        XCTAssertTrue(store.visibleDocuments.isEmpty)
        XCTAssertEqual(store.finishedCollectionNote, id)
        XCTAssertEqual(store.collectionRows.map(\.id), [id])
        XCTAssertEqual(store.currentDocumentID, id)
        XCTAssertEqual(store.documentsCursor, id)
        // Another index pass must not drop the row.
        store.refreshCollection()
        await store.collectionResults.task?.value
        XCTAssertEqual(store.finishedCollectionNote, id)

        // Reopening the task counts the note again. Finishing it again keeps the row.
        try write(unfinished, to: "Route Cards.md")
        try await scan()
        expectUnfinished()
        try write(done, to: "Route Cards.md")
        try await scan()
        XCTAssertEqual(store.finishedCollectionNote, id)
        store.listFilterQuery = "route"
        XCTAssertNil(store.finishedCollectionNote)
        store.listFilterQuery = ""
        XCTAssertEqual(store.finishedCollectionNote, id)
        store.openDocument(DocumentID(libraryID: library.id, relativePath: "Other.md"))
        await flushDocumentWork(store)
        XCTAssertNil(store.finishedCollectionNote)
        XCTAssertTrue(store.collectionRows.isEmpty)
    }

    func testFinishedRowKeepsItsPlaceAndNextMovesToItsNeighbor() async throws {
        try await start(["A.md": "- [ ] A", "B.md": "- [ ] B", "C.md": "- [ ] C"])
        let id = try await open("has:task", note: "B.md")
        let before = store.visibleDocuments.map(\.id)
        try write("- [x] B", to: "B.md")
        try await scan()
        XCTAssertEqual(store.collectionRows.map(\.id), before)
        XCTAssertEqual(store.visibleDocuments.count, 2)
        store.selectAdjacentDocument(offset: 1)
        await flushDocumentWork(store)
        XCTAssertEqual(store.currentDocumentID, try before[XCTUnwrap(before.firstIndex(of: id)) + 1])
        XCTAssertEqual(store.collectionRows.count, 2)
    }

    func testOtherReasonsToLeaveStayNeutral() async throws {
        for (query, after) in [
            ("has:task tag:travel", "# Route Cards\n\n- [x] Blue hour"), // The tag went too.
            ("has:task", "# Route Cards\n\n```md\n- [x] Example\n```\n\nText\n\n    - [x] Example"), // Deleted, not finished. The rest is only code.
            ("has:attachment", "# Route Cards\n- [x] Blue hour") // Never a task rule.
        ] {
            if store == nil { try await start(["Route Cards.md": unfinished]) } else {
                try write(unfinished, to: "Route Cards.md")
                try await scan()
                try store.removeCollection(XCTUnwrap(store.activeCollection).id)
            }
            _ = try await open(query, note: "Route Cards.md")
            XCTAssertEqual(store.visibleDocuments.count, 1, query)
            try write(after, to: "Route Cards.md")
            try await scan()
            XCTAssertTrue(store.visibleDocuments.isEmpty, query)
            XCTAssertNil(store.finishedCollectionNote, query)
        }
    }

    func testUnstarringAFinishedNoteRemovesItsRow() async throws {
        try await start(["Route Cards.md": unfinished])
        let id = DocumentID(libraryID: library.id, relativePath: "Route Cards.md")
        store.toggleFavorite(id)
        _ = try await open("has:task", reading: .init(status: .unread, favoritesOnly: true), note: "Route Cards.md")
        XCTAssertEqual(store.visibleDocuments.map(\.id), [id])
        try write(done, to: "Route Cards.md")
        try await scan()
        XCTAssertEqual(store.finishedCollectionNote, id)
        store.toggleFavorite(id)
        XCTAssertNil(store.finishedCollectionNote)
        store.toggleFavorite(id)
        store.selectSidebar(.allLibraries)
        XCTAssertNil(store.collectionResults.finished)
    }

    func testCountNeverReportsAFalseZero() async throws {
        try await start(["Route Cards.md": unfinished, "Done.md": "- [x] Done"])
        let search = SavedSearch(name: "", query: "has:task has:attachment", scope: .library(library.id))
        let one = await store.countMatches(search)
        XCTAssertEqual(one, .ready(1))
        XCTAssertEqual(one.label, "1 note matches now")
        let scoped = await store.countMatches(SavedSearch(name: "", query: "", scope: .library(library.id)))
        XCTAssertEqual(scoped, .ready(2))
        let none = await store.countMatches(SavedSearch(name: "", query: "tag:nothing"))
        XCTAssertEqual(none.label, "No notes match yet")

        store.offlineLibraryIDs = [library.id]
        let offline = await store.countMatches(search)
        XCTAssertEqual(offline, .offline)
        store.offlineLibraryIDs = []
        store.isRebuildingSearchIndex = true
        let rebuilding = await store.countMatches(search)
        XCTAssertEqual(rebuilding, .preparing)
        store.isRebuildingSearchIndex = false
        store.scanningLibraryIDs = [library.id]
        let scanning = await store.countMatches(search)
        XCTAssertEqual(scanning, .preparing)
        store.scanningLibraryIDs = []
        let removed = await store.countMatches(SavedSearch(name: "", query: "has:task", scope: .library(UUID())))
        XCTAssertEqual(removed, .unavailable)
        // The folder is gone, but the app hasn't marked the library offline yet.
        try FileManager.default.moveItem(at: library.rootURL, to: base.appendingPathComponent("Moved"))
        let missing = await store.countMatches(search)
        XCTAssertEqual(missing, .offline)
    }

    func testCountWaitsForQueuedIndexWork() async throws {
        try await start(["Route Cards.md": unfinished])
        let search = SavedSearch(name: "", query: "tag:sky", scope: .library(library.id))
        let coordinator = store.searchCoordinator
        let library = library!
        let started = XCTestExpectation(description: "Rebuild scanned the library")
        let (released, release) = AsyncStream.makeStream(of: Void.self)
        await coordinator.setHooks(onRebuildDidScanDisk: {
            started.fulfill()
            for await _ in released {}
        })
        let finished = XCTestExpectation(description: "Rebuild finished")
        let rebuild = Task {
            defer { finished.fulfill() }
            try await coordinator.rebuild(libraries: [library])
        }
        defer {
            rebuild.cancel()
            release.finish()
        }
        let scanned = await XCTWaiter.fulfillment(of: [started], timeout: 5) == .completed
        var workError: Error?
        if scanned {
            do {
                try write(unfinished + "\n#sky", to: "Route Cards.md")
                try await coordinator.enqueueSync(for: library, reconciliation: nil, forceFullSync: true)
                store.indexingStatus.receive(nil)
                await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
                XCTAssertNil(store.countObstacle(for: search))
                let waiting = await store.countMatches(search)
                XCTAssertEqual(waiting, .preparing)
            } catch {
                // Drain the rebuild before teardown removes the index, even if editing failed.
                workError = error
                rebuild.cancel()
            }
        } else {
            // A coalesced rebuild can be waiting for another pass. Cancel before draining it.
            rebuild.cancel()
        }
        release.finish()
        let completed = await XCTWaiter.fulfillment(of: [finished], timeout: 5) == .completed
        XCTAssertTrue(completed, "The rebuild did not finish after release or cancellation.")
        if let workError { throw workError }
        guard completed else { return }
        do {
            try await rebuild.value
        } catch is CancellationError where !scanned {
            // Report the missing hook below. Other errors identify failures before the scan.
        }
        guard scanned else { return XCTFail("The rebuild did not reach the scan hook in time.") }
        store.indexingStatus.receive(nil)
        await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
        let ready = await store.countMatches(search)
        XCTAssertEqual(ready, .ready(1))
    }

    func testCountWaitsForAnOrdinarySyncAfterItsProgressClears() async throws {
        try await start(["Route Cards.md": unfinished])
        let search = SavedSearch(name: "", query: "tag:sky", scope: .library(library.id))
        let coordinator = store.searchCoordinator
        let library = library!
        let index = try await coordinator.openIndex().index
        let reading = expectation(description: "Sync is reading the note")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let firstRead = Mutex(true)
        await index.observeSyncForTesting { event in
            guard event == .read("Route Cards.md"), firstRead.withLock({ first in defer { first = false }; return first }) else { return }
            reading.fulfill()
            XCTAssertEqual(release.wait(timeout: .now() + 10), .success)
        }
        try write(unfinished + "\n#sky", to: "Route Cards.md")
        let sync = Task { try await coordinator.enqueueSync(for: library, reconciliation: nil, forceFullSync: true) }
        await fulfillment(of: [reading], timeout: 5)

        // Only the coordinator knows about this work: nothing is rebuilding and no progress is showing.
        store.indexingStatus.receive(nil)
        await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
        let pending = await coordinator.hasPendingWork(for: library.id)
        XCTAssertTrue(pending)
        XCTAssertFalse(store.isRebuildingSearchIndex)
        XCTAssertNil(store.countObstacle(for: search))
        let waiting = await store.countMatches(search)
        XCTAssertEqual(waiting, .preparing)

        release.signal()
        try await sync.value
        store.indexingStatus.receive(nil)
        await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
        let ready = await store.countMatches(search)
        XCTAssertEqual(ready, .ready(1))
    }

    func testRulesNameTheirScopeAndFilters() async throws {
        try await start([:])
        var search = SavedSearch(name: "Photos", query: "has:task has:attachment modified:7d", scope: .library(library.id),
                                 reading: .init(status: .unread, favoritesOnly: true))
        XCTAssertEqual(search.ruleSummary, "Unfinished tasks · Links to local files · Last 7 days · Unread · Favorites only")
        XCTAssertEqual(store.scopeLabel(for: search), "Northlight")
        search.scope = .allLibraries
        XCTAssertEqual(store.scopeLabel(for: search), "All Libraries")
        search.scope = .library(UUID())
        XCTAssertEqual(store.scopeLabel(for: search), "Library unavailable")
        XCTAssertEqual(SavedSearch(name: "", query: "", scope: .library(library.id)).ruleSummary, "All notes")
    }

    func testEditorAsksAboutUnfinishedFiltersOnlyAfterAnEdit() {
        let old = SavedSearch(name: "Syntax", query: "has:")
        XCTAssertNil(CollectionEditor.unfinishedFilter(in: old, original: old))
        var draft = old
        draft.query = "has: film"
        XCTAssertEqual(CollectionEditor.unfinishedFilter(in: draft, original: old), "has:")
        XCTAssertEqual(CollectionEditor.unfinishedFilter(in: old, original: nil), "has:")
        XCTAssertEqual(CollectionEditor.action(renaming: false, new: true), "Save Collection")
        XCTAssertEqual(DocumentListView.rowAccessibilityLabel(
            for: DocumentItem(id: DocumentID(libraryID: UUID(), relativePath: "A.md"), title: "A", fileName: "A.md", relativePath: "A.md",
                              directoryPath: "", format: .markdown, fileSize: 0, modifiedAt: nil),
            libraryName: "Northlight", finished: true
        ).hasPrefix("No unfinished tasks, A.md"), true)
    }

    private struct Presenter: View {
        let store: AppStore
        let draft: SavedSearch
        @State private var shown = true

        var body: some View {
            Color.clear.frame(width: 300, height: 200).sheet(isPresented: $shown) { CollectionEditor(store: store, draft: draft) }
        }
    }

    func testReturnSelectsADuplicateNameThenSavesOneCollection() async throws {
        _ = NSApplication.shared
        publishAccessibility()
        try await start(["Route Cards.md": unfinished])
        let note = DocumentID(libraryID: library.id, relativePath: "Route Cards.md")
        store.openDocument(note)
        await flushDocumentWork(store)
        try store.saveCollection(SavedSearch(name: "Photos", query: "tag:travel"))
        let draft = SavedSearch(name: "", query: "  has:task has:attachment ", scope: .library(library.id))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200), styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.contentView = NSHostingView(rootView: Presenter(store: store, draft: draft))
        window.orderBack(nil)
        defer { window.close() }
        try await waitFor { window.attachedSheet?.firstResponder is NSTextView }
        let sheet = try XCTUnwrap(window.attachedSheet)
        let editor = try XCTUnwrap(sheet.firstResponder as? NSTextView)
        // The sheet warns about a taken name once it sees the text.
        func warnsAboutName() -> Bool {
            guard let content = sheet.contentView else { return false }
            content.layoutSubtreeIfNeeded()
            return accessibilityStaticText(under: content).contains("You already have a collection with this name.")
        }
        editor.insertText("photos", replacementRange: editor.selectedRange())
        try await waitFor { warnsAboutName() }
        try pressReturnToSave(in: sheet)
        try await waitFor { (sheet.firstResponder as? NSTextView)?.selectedRange() == NSRange(location: 0, length: 6) }
        XCTAssertNotNil(window.attachedSheet)
        XCTAssertEqual(store.savedSearches.count, 1)
        let field = try XCTUnwrap(sheet.firstResponder as? NSTextView)
        field.insertText("To finish", replacementRange: field.selectedRange())
        try await waitFor { !warnsAboutName() }
        try pressReturnToSave(in: sheet)
        try await waitFor { self.store.savedSearches.count == 2 }
        let saved = try XCTUnwrap(store.savedSearches.last)
        XCTAssertEqual(saved.name, "To finish")
        XCTAssertTrue(saved.query.utf8.elementsEqual(draft.query.utf8))
        XCTAssertEqual(saved.scope, draft.scope)
        XCTAssertEqual(saved.reading, draft.reading)
        XCTAssertEqual(store.selectedSidebar, .collection(saved.id))
        XCTAssertEqual(store.currentDocumentID, note)
        XCTAssertEqual(try String(contentsOf: library.rootURL.appendingPathComponent(note.relativePath), encoding: .utf8), unfinished)
    }
}
