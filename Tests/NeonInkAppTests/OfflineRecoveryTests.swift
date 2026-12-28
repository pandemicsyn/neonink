import AppKit
@testable import NeonInk
@testable import NeonInkCore
import SwiftUI
import XCTest

/// Moves a synthetic library away, then brings it back in place or somewhere else.
@MainActor
final class OfflineRecoveryTests: XCTestCase, AppStoreFactoryTestSupport, BoolWaitUntilTestSupport {
    private struct Trip {
        let workspace: URL
        let root: URL
        let away: URL
        let library: LibraryRecord
        let other: LibraryRecord
        let note: DocumentID
        let collection: SavedSearch
    }

    /// Relaunches with the note and its collection selected while the note’s library is away.
    private func relaunchOffline(note text: String = "# Fresh Snow\n#travel\n") async throws -> (AppStore, Trip) {
        let workspace = try makeTempDirectory(prefix: "OfflineRecovery")
        addTeardownBlock { try? FileManager.default.removeItem(at: workspace) }
        let root = workspace.appendingPathComponent("Northlight", isDirectory: true)
        let otherRoot = workspace.appendingPathComponent("Studio", isDirectory: true)
        _ = try writeUTF8(text, to: "Trips/Fresh Snow.md", in: root)
        _ = try writeUTF8("# Plan\n", to: "Plan.md", in: otherRoot)
        let support = workspace.appendingPathComponent("Support", isDirectory: true)
        let library = LibraryRecord(displayName: "Northlight", rootPath: root.path, rootIdentity: LibraryRootIdentity.capture(at: root))
        let other = LibraryRecord(displayName: "Studio", rootPath: otherRoot.path, rootIdentity: LibraryRootIdentity.capture(at: otherRoot))
        let note = DocumentID(libraryID: library.id, relativePath: "Trips/Fresh Snow.md")
        let collection = SavedSearch(name: "Film journal", query: "tag:travel", scope: .library(library.id))
        do {
            let baseline = try await LibrarySnapshotScanner().scanSnapshot(for: library).get().baseline
            let (store, _, _) = try makeStore(appSupportDir: support, libraries: [library, other], currentDocument: note,
                                              baselines: [library.id: baseline])
            try await LibraryCheckpointStore(persistence: store.persistence).save(baseline, for: library)
            try store.saveCollection(collection)
            store.selectSidebar(.collection(collection.id))
            XCTAssertTrue(store.setMCPAccessLevel(.readOnly, for: library.id))
            await shutdownAppStore(store)
        }
        let away = workspace.appendingPathComponent("Away", isDirectory: true)
        try FileManager.default.moveItem(at: root, to: away)

        let store = AppStore(persistence: PersistenceStore(fileURL: support.appendingPathComponent("state.json")), autoLaunchRestore: true)
        addTeardownBlock { @MainActor in
            store.banners.dismissBanner()
            store.shutdownMonitoring()
            await store.changeMonitor.shutdown()
        }
        await store.restoreOnLaunchTask?.value
        let settled = await waitUntil { store.offlineLibraryIDs == [library.id] && store.scanningLibraryIDs.isEmpty }
        XCTAssertTrue(settled)
        XCTAssertEqual(store.currentDocumentID, note)
        XCTAssertNil(store.loadedDocument)
        return (store, Trip(workspace: workspace, root: root, away: away, library: library, other: other, note: note, collection: collection))
    }

    /// Selects a real folder in the library that stays online. A missing one may fall back to its library.
    private func selectDrafts(in store: AppStore, _ trip: Trip) async throws -> SidebarSelection {
        _ = try writeUTF8("# Idea\n", to: "Drafts/Idea.md", in: trip.other.rootURL)
        await store.changeMonitor.rescan(libraryID: trip.other.id)
        let listed = await waitUntil { store.documentsByLibrary[trip.other.id]?.contains { $0.relativePath == "Drafts/Idea.md" } == true }
        XCTAssertTrue(listed)
        let drafts = SidebarSelection.folder(libraryID: trip.other.id, relativePath: "Drafts")
        store.selectSidebar(drafts)
        XCTAssertEqual(store.selectedSidebar, drafts)
        return drafts
    }

    func testRefreshReopensTheWaitingNoteAndKeepsAgentAccess() async throws {
        let (store, trip) = try await relaunchOffline()
        let waiting = OfflineLibraries.Item(id: trip.library.id, name: "Northlight", agentAccess: true)
        XCTAssertEqual(store.unloadedNote(trip.note), .offline(waiting, listOffersRecovery: true))

        // Looking too early reports back without changing the registration, access or selection.
        store.refreshOfflineLibraries([trip.library.id])
        let warned = await waitUntil { store.statusBanner?.message.contains("still can’t reach “Northlight”") == true }
        XCTAssertTrue(warned)
        XCTAssertEqual(store.library(for: trip.library.id)?.rootPath, trip.library.rootPath)
        XCTAssertEqual(store.unloadedNote(trip.note), .offline(waiting, listOffersRecovery: true))
        let idle = await waitUntil { store.scanningLibraryIDs.isEmpty }
        XCTAssertTrue(idle)

        try FileManager.default.moveItem(at: trip.away, to: trip.root)
        store.refreshOfflineLibraries([trip.library.id])
        let opened = await waitUntil { store.loadedDocument?.id == trip.note }
        XCTAssertTrue(opened)
        XCTAssertTrue(store.offlineLibraryIDs.isEmpty)
        XCTAssertEqual(store.activeCollection, trip.collection)
        let access = await waitUntil { store.mcpGrantStatus(for: trip.library.id) == .active(.readOnly) }
        XCTAssertTrue(access)
    }

    func testRefreshReopensANoteThatChangedWhileAway() async throws {
        let (store, trip) = try await relaunchOffline()
        _ = try writeUTF8("# Fresh Snow\n#travel\n\nMore snow.\n", to: trip.note.relativePath, in: trip.away)
        try FileManager.default.moveItem(at: trip.away, to: trip.root)
        store.refreshOfflineLibraries([trip.library.id])
        let opened = await waitUntil { store.loadedDocument?.sourceText.contains("More snow.") == true }
        XCTAssertTrue(opened)
        XCTAssertEqual(store.currentDocumentID, trip.note)
    }

    func testAutomaticReturnLeavesAnotherLibrarySelected() async throws {
        let (store, trip) = try await relaunchOffline()
        let drafts = try await selectDrafts(in: store, trip)
        XCTAssertEqual(store.unloadedNote(trip.note),
                       .offline(.init(id: trip.library.id, name: "Northlight", agentAccess: true), listOffersRecovery: false))
        try FileManager.default.moveItem(at: trip.away, to: trip.root)
        store.refreshOfflineLibraries([trip.library.id])
        let opened = await waitUntil { store.loadedDocument?.id == trip.note }
        XCTAssertTrue(opened)
        XCTAssertEqual(store.selectedSidebar, drafts)
    }

    func testReconnectFolderLeavesAnotherLibrarySelected() async throws {
        let (store, trip) = try await relaunchOffline()
        let drafts = try await selectDrafts(in: store, trip)
        store.reconnectLibrary(id: trip.library.id, to: trip.away)
        // The reader never blames the file while its folder is still being reconnected.
        let states = await unloadedStates(of: trip.note, in: store)
        XCTAssertFalse(states.contains(.missing))
        XCTAssertEqual(store.loadedDocument?.id, trip.note)
        XCTAssertEqual(store.selectedSidebar, drafts)
        XCTAssertTrue(store.reconnecting.isEmpty)
    }

    /// Observes every main actor turn until the note opens.
    private func unloadedStates(of note: DocumentID, in store: AppStore) async -> [UnloadedNote] {
        var states: [UnloadedNote] = []
        let deadline = Date().addingTimeInterval(5)
        while store.loadedDocument == nil, Date() < deadline {
            // A load in flight has its own view.
            if !store.isLoadingDocument {
                let state = store.unloadedNote(note)
                if states.last != state { states.append(state) }
            }
            await Task.yield()
        }
        await store.lastMonitoringTask?.value
        return states
    }

    /// Scans both libraries, then loses one while the app is running. A relaunch would have no cached notes.
    func testALibraryThatDisappearsLeavesBrowsingUntilItReturns() async throws {
        let (store, trip) = try await relaunchOffline()
        try FileManager.default.moveItem(at: trip.away, to: trip.root)
        store.refreshOfflineLibraries([trip.library.id])
        let opened = await waitUntil { store.loadedDocument?.id == trip.note && store.scanningLibraryIDs.isEmpty }
        XCTAssertTrue(opened)
        store.toggleFavorite(trip.note)
        let plan = DocumentID(libraryID: trip.other.id, relativePath: "Plan.md")
        store.selectSidebar(.allLibraries)
        store.openDocument(plan)
        let switched = await waitUntil { store.loadedDocument?.id == plan && !store.hasPendingReaderOpen }
        XCTAssertTrue(switched)
        XCTAssertEqual(store.visibleDocuments.map(\.id), [trip.note, plan])
        XCTAssertEqual(store.connectedDocumentCount, 2)
        let cached = store.documentsByLibrary[trip.library.id]
        XCTAssertEqual(cached?.count, 1)

        try FileManager.default.moveItem(at: trip.root, to: trip.away)
        store.refreshAllLibraries()
        let lost = await waitUntil { store.offlineLibraryIDs == [trip.library.id] && store.scanningLibraryIDs.isEmpty }
        XCTAssertTrue(lost)
        XCTAssertEqual(store.visibleDocuments.map(\.id), [plan])
        XCTAssertEqual(store.connectedDocumentCount, 1)
        store.selectAdjacentDocument(offset: -1)
        XCTAssertFalse(store.hasPendingReaderOpen)
        XCTAssertEqual(store.loadedDocument?.id, plan)
        for sidebar in [SidebarSelection.favorites, .library(trip.library.id), .folder(libraryID: trip.library.id, relativePath: "Trips")] {
            store.selectSidebar(sidebar)
            XCTAssertTrue(store.visibleDocuments.isEmpty)
        }
        XCTAssertTrue(store.listOffersRecovery(for: trip.library.id))
        // The cache, the star and the baseline wait for the folder.
        XCTAssertEqual(store.documentsByLibrary[trip.library.id], cached)
        XCTAssertNotNil(store.favorites[trip.note])
        XCTAssertNotNil(store.libraryBaselines[trip.library.id])

        try FileManager.default.moveItem(at: trip.away, to: trip.root)
        store.refreshOfflineLibraries([trip.library.id])
        let back = await waitUntil { store.offlineLibraryIDs.isEmpty && store.scanningLibraryIDs.isEmpty }
        XCTAssertTrue(back)
        store.selectSidebar(.allLibraries)
        XCTAssertEqual(store.visibleDocuments.map(\.id), [trip.note, plan])
        XCTAssertEqual(store.connectedDocumentCount, 2)
        XCTAssertTrue(store.isFavorite(trip.note))
        XCTAssertEqual(store.loadedDocument?.id, plan)
        let access = await waitUntil { store.mcpGrantStatus(for: trip.library.id) == .active(.readOnly) }
        XCTAssertTrue(access, "The original grant resumes unchanged")
    }

    /// Mounts the real list and reader, then compares the Refresh buttons someone could press in each.
    private func checkRecovery(in store: AppStore, list: [String], reader: [String], line: UInt = #line) async {
        let coordinator = AppSceneCoordinator()
        let size = CGSize(width: 560, height: 700)
        let listWindow = hiddenWindow(DocumentListView(store: store).environment(coordinator), size: size)
        defer { listWindow.close() }
        let readerWindow = hiddenWindow(
            ReaderContainerView(store: store, reviewDraftSession: ReviewInspectorDraftSession()).environment(coordinator), size: size
        )
        defer { readerWindow.close() }
        func actions(in window: NSWindow) -> [String] {
            guard let host = window.contentView else { return [] }
            host.layoutSubtreeIfNeeded()
            // A draft leaves the covered reader mounted with its buttons turned off.
            return subviews(of: KeyboardButton.self, in: host).filter { $0.title == "Refresh" && $0.canBecomeKeyView }.map {
                (NSAccessibility.unignoredDescendant(of: $0) as? NSAccessibilityProtocol)?.accessibilityLabel() ?? "Unlabeled"
            }
        }
        _ = await waitUntil { actions(in: listWindow) == list && actions(in: readerWindow) == reader }
        XCTAssertEqual(actions(in: listWindow), list, "List", line: line)
        XCTAssertEqual(actions(in: readerWindow), reader, "Reader", line: line)
    }

    func testAllLibrariesExplainsWhenEveryLibraryIsOffline() async throws {
        let workspace = try makeTempDirectory(prefix: "AllOffline")
        defer { try? FileManager.default.removeItem(at: workspace) }
        let libraries = ["Northlight", "Studio"].map { LibraryRecord(displayName: $0, rootPath: "/missing/\($0)") }
        let (store, _, _) = try makeStore(appSupportDir: workspace, libraries: libraries)
        defer { store.shutdownMonitoring() }
        store.selectedSidebar = .allLibraries
        store.offlineLibraryIDs = [libraries[0].id]
        store.currentDocumentID = DocumentID(libraryID: libraries[0].id, relativePath: "Fresh Snow.md")
        XCTAssertNil(store.allLibrariesOffline)
        await checkRecovery(in: store, list: [], reader: ["Refresh Northlight"])

        store.offlineLibraryIDs = Set(libraries.map(\.id))
        XCTAssertEqual(store.allLibrariesOffline?.items.map(\.name), ["Northlight", "Studio"])
        for library in libraries {
            XCTAssertTrue(store.listOffersRecovery(for: library.id))
        }
        await checkRecovery(in: store, list: ["Refresh offline libraries"], reader: [])
        // With no note open, the reader explains the first. The others stay in the sidebar.
        store.currentDocumentID = nil
        XCTAssertNil(store.allLibrariesOffline)
        await checkRecovery(in: store, list: [], reader: ["Refresh Northlight"])
    }

    func testKeyboardLeavesAnOfflineRowForTheOpenNote() {
        let away = UUID(), here = UUID()
        func id(_ name: String, _ library: UUID) -> DocumentID { .init(libraryID: library, relativePath: name) }
        func item(_ id: DocumentID) -> DocumentItem {
            .init(id: id, title: id.fileName, fileName: id.fileName, relativePath: id.relativePath, directoryPath: "",
                  format: .markdown, fileSize: 0, modifiedAt: nil)
        }
        let print3 = id("Print 3.md", here), roll = id("Roll 003.md", away), kiln = id("Kiln.md", here)
        let old = [print3, roll, kiln], new = [print3, kiln]
        func next(open: DocumentID?, offline: Set<UUID>) -> DocumentID? {
            DocumentListView.replacement(for: roll, old: old, new: new, open: open, offline: offline)
        }
        XCTAssertEqual(next(open: print3, offline: [away]), print3)
        XCTAssertEqual(next(open: print3, offline: []), kiln, "A deleted note still hands over to its neighbor")
        XCTAssertEqual(next(open: roll, offline: [away]), kiln)
        XCTAssertNil(DocumentListView.replacement(for: roll, old: old, new: [], open: roll, offline: [away]))

        let rows = new.map(item)
        XCTAssertTrue(DocumentListView.hidesFocusedRow(roll, in: rows, collection: false, offline: [away]))
        XCTAssertFalse(DocumentListView.hidesFocusedRow(roll, in: rows, collection: false, offline: []))
        XCTAssertTrue(DocumentListView.hidesFocusedRow(roll, in: rows, collection: true, offline: []))
        XCTAssertFalse(DocumentListView.hidesFocusedRow(print3, in: rows, collection: false, offline: [away]))
        XCTAssertFalse(DocumentListView.hidesFocusedRow(nil, in: rows, collection: true, offline: [away]))
    }

    func testRefreshExplainsAReplacementUntilTheOriginalIsBack() async throws {
        let (store, trip) = try await relaunchOffline()
        // An unsaved draft must never move to an unrelated folder.
        _ = try await store.editorDraftStore.save(EditorDraft(
            documentID: trip.note, baseRawData: Data("# Fresh Snow\n".utf8), editedText: "# Fresh Snow\n\nDraft\n", version: 1
        ))
        func savedDraft() async -> String? { await store.editorDraftStore.loadDraft(for: trip.note)?.editedText }
        let unrelated = try writeUTF8("# Someone else\n", to: trip.note.relativePath, in: trip.root)
        for _ in 0..<2 {
            store.banners.dismissBanner()
            store.refreshOfflineLibraries([trip.library.id])
            let explained = await waitUntil {
                store.statusBanner != nil && store.statusBanner?.message == store.blockedMismatchedRootByLibrary[trip.library.id]?.message
                    && store.scanningLibraryIDs.isEmpty
            }
            XCTAssertTrue(explained)
            XCTAssertEqual(store.offlineLibrary(trip.library.id)?.unverified, true)
            let draft = await savedDraft()
            XCTAssertEqual(draft, "# Fresh Snow\n\nDraft\n")
            XCTAssertEqual(try Data(contentsOf: unrelated), Data("# Someone else\n".utf8))
        }
        try FileManager.default.moveItem(at: trip.root, to: trip.workspace.appendingPathComponent("Replacement"))
        try FileManager.default.moveItem(at: trip.away, to: trip.root)
        store.banners.dismissBanner()
        store.refreshOfflineLibraries([trip.library.id])
        let back = await waitUntil { store.offlineLibraryIDs.isEmpty }
        XCTAssertTrue(back)
        XCTAssertNil(store.statusBanner)
        let draft = await savedDraft()
        XCTAssertEqual(draft, "# Fresh Snow\n\nDraft\n")
        let access = await waitUntil { store.mcpGrantStatus(for: trip.library.id) == .active(.readOnly) }
        XCTAssertTrue(access, "The original grant resumes unchanged")
    }

    func testReconnectFolderReopensTheNoteAndTurnsOffAgentAccess() async throws {
        let (store, trip) = try await relaunchOffline()
        XCTAssertTrue(store.reconnectPanelMessage(for: trip.library.id).contains("turns off agent access"))
        store.reconnectLibrary(id: trip.library.id, to: trip.away)
        let opened = await waitUntil { store.loadedDocument?.id == trip.note }
        XCTAssertTrue(opened)
        XCTAssertEqual(store.activeCollection, trip.collection)
        XCTAssertEqual(store.mcpGrantStatus(for: trip.library.id), .off)
        XCTAssertFalse(store.reconnectPanelMessage(for: trip.library.id).contains("turns off"))
    }

    func testMissingFileMessageWaitsUntilTheFolderIsBack() async throws {
        for manually in [false, true] {
            let (store, trip) = try await relaunchOffline()
            try FileManager.default.removeItem(at: trip.away.appendingPathComponent(trip.note.relativePath))
            XCTAssertNotEqual(store.unloadedNote(trip.note), .missing)
            if manually {
                store.reconnectLibrary(id: trip.library.id, to: trip.away)
                XCTAssertEqual(store.unloadedNote(trip.note), .checking)
            } else {
                try FileManager.default.moveItem(at: trip.away, to: trip.root)
                store.refreshOfflineLibraries([trip.library.id])
            }
            let missing = await waitUntil { store.unloadedNote(trip.note) == .missing }
            XCTAssertTrue(missing)
            await store.lastMonitoringTask?.value
            XCTAssertTrue(store.offlineLibraryIDs.isEmpty)
            XCTAssertEqual(store.currentDocumentID, trip.note, "Keep the selection so the reader can name the missing file")
            XCTAssertNil(store.loadedDocument)
        }
    }

    func testOnlyOnePlaceOffersRecovery() async throws {
        let workspace = try makeTempDirectory(prefix: "OfflineOwner")
        defer { try? FileManager.default.removeItem(at: workspace) }
        let away = LibraryRecord(displayName: "Northlight", rootPath: "/missing/Northlight")
        let here = LibraryRecord(displayName: "Studio", rootPath: "/missing/Studio")
        let (store, _, _) = try makeStore(appSupportDir: workspace, libraries: [away, here])
        defer { store.shutdownMonitoring() }
        XCTAssertFalse(store.listOffersRecovery(for: away.id))
        store.offlineLibraryIDs = [away.id]

        // With nothing open or listed, the reader offers recovery in All Libraries.
        store.selectedSidebar = .allLibraries
        XCTAssertEqual(store.restingReader, .reconnect(away.id))
        await checkRecovery(in: store, list: [], reader: ["Refresh Northlight"])
        // A waiting note offers it in the reader. A note from another library doesn’t.
        store.currentDocumentID = DocumentID(libraryID: away.id, relativePath: "Fresh Snow.md")
        XCTAssertFalse(store.listOffersRecovery(for: away.id))
        await checkRecovery(in: store, list: [], reader: ["Refresh Northlight"])
        store.currentDocumentID = DocumentID(libraryID: here.id, relativePath: "Plan.md")
        XCTAssertFalse(store.listOffersRecovery(for: away.id))
        await checkRecovery(in: store, list: [], reader: [])
        // Selecting the library in the sidebar brings it up in the list.
        store.selectedSidebar = .library(away.id)
        XCTAssertTrue(store.listOffersRecovery(for: away.id))
        await checkRecovery(in: store, list: ["Refresh Northlight"], reader: [])
        store.selectedSidebar = .allLibraries
        store.currentDocumentID = nil
        // What’s New covers the reader, like a draft does.
        store.isPresentingWhatsNew = true
        await checkRecovery(in: store, list: [], reader: [])
        store.isPresentingWhatsNew = false
        store.noteDrafts.active = NoteDraft(NoteBuffer(id: UUID(), text: "Draft"))
        for sidebar in [SidebarSelection.allLibraries, .library(away.id)] {
            store.selectedSidebar = sidebar
            XCTAssertFalse(store.listOffersRecovery(for: away.id), "A draft covers the list and the reader")
            await checkRecovery(in: store, list: [], reader: [])
        }
        store.noteDrafts.active = nil

        store.selectedSidebar = .library(away.id)
        XCTAssertTrue(store.listOffersRecovery(for: away.id))
        store.isDistractionFree = true
        XCTAssertFalse(store.listOffersRecovery(for: away.id), "Focus hides the list")
        store.isDistractionFree = false
        for sidebar in [SidebarSelection.library(here.id), .allLibraries, .favorites] {
            store.selectedSidebar = sidebar
            XCTAssertFalse(store.listOffersRecovery(for: away.id))
        }

        // A collection explains the library only when it has nothing else to search.
        for (scope, offline, expected) in [
            (FullTextSearchScope.library(away.id), [away.id], true), (.library(here.id), [away.id], false),
            (.allLibraries, [away.id], false), (.allLibraries, [away.id, here.id], true)
        ] as [(FullTextSearchScope, Set<UUID>, Bool)] {
            store.offlineLibraryIDs = offline
            let search = SavedSearch(name: UUID().uuidString, query: "tag:travel", scope: scope)
            try store.saveCollection(search)
            store.selectedSidebar = .collection(search.id)
            XCTAssertEqual(store.listOffersRecovery(for: away.id), expected)
        }

        store.middlePane = .reviewInbox
        store.offlineLibraryIDs = [away.id]
        for (scope, expected) in [(FullTextSearchScope.allLibraries, true), (.library(away.id), true), (.library(here.id), false)] {
            store.reviewInboxScope = scope
            XCTAssertEqual(store.listOffersRecovery(for: away.id), expected)
        }
    }

    func testInboxRowNeverReportsZero() throws {
        let workspace = try makeTempDirectory(prefix: "InboxRow")
        defer { try? FileManager.default.removeItem(at: workspace) }
        let here = LibraryRecord(displayName: "Northlight", rootPath: "/missing/Northlight")
        let away = LibraryRecord(displayName: "Studio", rootPath: "/missing/Studio")
        let (store, _, _) = try makeStore(appSupportDir: workspace, libraries: [here, away])
        defer { store.shutdownMonitoring() }
        func expect(_ label: String, badge: Int? = nil, line: UInt = #line) {
            XCTAssertEqual(store.inboxSidebarStatus.accessibilityLabel, label, line: line)
            XCTAssertEqual(store.inboxSidebarStatus.badge, badge, line: line)
            XCTAssertTrue(store.showsInboxRow, "Selecting Inbox keeps its row", line: line)
        }
        func request(_ name: String, read: ReviewInboxReadState) -> ReviewInboxRowItem {
            .init(documentID: DocumentID(libraryID: here.id, relativePath: name), title: name, libraryName: here.displayName,
                  target: .init(revision: name, revisionGeneration: 1, submittedGeneration: 1),
                  readState: read, reviewState: .needsReview, isReviewRequested: true)
        }
        store.middlePane = .reviewInbox

        store.reviewBaselineEstablished = false
        expect("Inbox, checking for requests")
        store.reviewBaselineEstablished = true
        expect("Inbox")
        store.isRefreshingReviewInbox = true
        expect("Inbox, checking for requests")
        store.isRefreshingReviewInbox = false
        store.scanningLibraryIDs = [here.id]
        expect("Inbox, checking for requests")

        // An error outranks checking, and neither hides an offline library.
        store.reviewStoreErrorMessage = "Could not update Inbox state."
        store.offlineLibraryIDs = [away.id]
        expect("Inbox, may be out of date, “Studio” is offline")
        var unopened = store.inboxSidebarStatus
        unopened.isUnavailable = true
        XCTAssertEqual(unopened.accessibilityLabel, "Inbox, unavailable, “Studio” is offline")
        store.reviewStoreErrorMessage = nil
        expect("Inbox, checking for requests, “Studio” is offline")
        store.scanningLibraryIDs = []
        expect("Inbox, “Studio” is offline")

        // Real requests keep their details in every state.
        store.reviewInboxEntries = [request("Aurora.md", read: .unread)]
        expect("Inbox, 1 to review, 1 unread, “Studio” is offline", badge: 1)
        store.reviewInboxEntries.append(request("Trip.md", read: .read))
        store.isRefreshingReviewInbox = true
        expect("Inbox, 2 to review, 1 unread, 1 already opened, checking for requests, “Studio” is offline", badge: 2)
        store.reviewStoreErrorMessage = "Could not update Inbox state."
        expect("Inbox, 2 to review, 1 unread, 1 already opened, may be out of date, “Studio” is offline", badge: 2)

        // Restored requests wait for the first scan without becoming a zero.
        store.reviewStoreErrorMessage = nil
        store.isRefreshingReviewInbox = false
        store.inbox.awaitingInitialScan = [here.id]
        expect("Inbox, checking for requests, “Studio” is offline")
        store.inbox.awaitingInitialScan = []

        store.reviewInboxEntries = []
        store.reviewBaselineEstablished = false
        store.offlineLibraryIDs = [here.id, away.id]
        expect("Inbox, 2 libraries are offline")
    }

    func testCopyNamesTheScopeAndWarnsBeforeAccessChanges() throws {
        let studio = OfflineLibraries.Item(id: UUID(), name: "Studio")
        XCTAssertNil(OfflineLibraries([]))
        let plain = try XCTUnwrap(OfflineLibraries([studio]))
        XCTAssertEqual(plain.exclusion(of: "requests"), "“Studio” is offline. Its requests aren’t included here.")
        XCTAssertNil(plain.accessWarning)
        XCTAssertFalse(plain.guidance.contains("agent"))

        var shared = studio
        shared.agentAccess = true
        XCTAssertEqual(OfflineLibraries([shared])?.accessWarning, "Reconnect Folder turns off agent access for this library.")
        shared.agentSpending = true
        let spending = try XCTUnwrap(OfflineLibraries([shared]))
        XCTAssertTrue(spending.guidance.contains("choose Refresh to keep agent access"))
        XCTAssertTrue(spending.guidance.hasSuffix("Reconnect Folder turns off agent access and Exa spending for this library."))
        shared.unverified = true
        XCTAssertTrue(try XCTUnwrap(OfflineLibraries([shared])).guidance.contains("can’t confirm"))
        let several = try XCTUnwrap(OfflineLibraries([shared, .init(id: UUID(), name: "Archive")]))
        XCTAssertEqual(several.exclusion(of: "requests"), "2 libraries are offline. Their requests aren’t included here.")
        XCTAssertTrue(several.guidance.hasSuffix("for the library you choose."))

        func option(_ name: String, offline: Bool = false) -> SearchLibraryOption { .init(id: UUID(), displayName: name, isOffline: offline) }
        XCTAssertNil(OfflineLibraries.connectedScope([option("Northlight")]))
        XCTAssertNil(OfflineLibraries.connectedScope([option("Studio", offline: true)]))
        XCTAssertEqual(OfflineLibraries.connectedScope([option("Northlight"), option("Studio", offline: true)]), "Northlight")
        XCTAssertEqual(OfflineLibraries.connectedScope([option("Northlight"), option("Home"), option("Studio", offline: true)]),
                       "2 connected libraries")
    }

    /// The narrowest Inbox column with a long name and the longest explanation.
    func testNoticeStaysCompactInANarrowColumn() throws {
        let name = String(repeating: "Field Notes From the Long Winter Crossing ", count: 6)
        let offline = try XCTUnwrap(OfflineLibraries([.init(id: UUID(), name: name, agentAccess: true, agentSpending: true)]))
        let notice = OfflineInboxNotice(
            libraries: offline, colors: AppearancePreferences.default.snapshot(for: .dark).colors,
            actions: OfflineLibraryActions(libraries: offline, controlSize: .small, refresh: { _ in }, reconnect: { _ in })
        )
        let size = NSHostingController(rootView: notice).sizeThatFits(in: CGSize(width: 260, height: 10_000))
        XCTAssertLessThanOrEqual(size.width, 260)
        XCTAssertLessThan(size.height, 220)
    }
}
