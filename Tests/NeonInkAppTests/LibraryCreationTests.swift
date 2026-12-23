import Foundation
@testable import NeonInk
@testable import NeonInkCore
import XCTest

@MainActor
final class LibraryCreationTests: XCTestCase {
    private let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var root: URL { base.appendingPathComponent("Journal") }
    private var state: URL { base.appendingPathComponent("state.json") }

    private func fixture() throws -> LibraryRecord {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { [base] in try? FileManager.default.removeItem(at: base) }
        return LibraryRecord(displayName: "Journal", rootPath: root.path, rootIdentity: LibraryRootIdentity.capture(at: root))
    }

    func testNewNotePreservesMarkdownExtensionsAndAppendsMDToOtherTitles() throws {
        let library = try fixture()
        let cases = [
            ("Field.markdown", "Field.markdown"),
            ("Route.MDown", "Route.MDown"),
            ("Journal.MKD", "Journal.MKD"),
            ("Notes.MD", "Notes.MD"),
            ("Overview", "Overview.md"),
            ("Plan.v2", "Plan.v2.md"),
            ("Report.html", "Report.html.md"),
            ("Preview.HTM", "Preview.HTM.md")
        ]
        for (name, expected) in cases {
            let path = try LibraryCreation.note.create(name: name, in: "", library: library, stateURL: state) { library }
            XCTAssertEqual(path, expected)
        }
        let items = try LibraryFileSystem.scanLibrary(library).get()
        XCTAssertEqual(Set(items.map(\.relativePath)), Set(cases.map(\.1)))
        XCTAssertTrue(items.allSatisfy { $0.format == .markdown })
    }

    func testCombiningMarksKeepEachCreatedItemInItsParent() throws {
        let library = try fixture()
        let fm = FileManager.default
        let trips = root.appendingPathComponent("Trips")
        try fm.createDirectory(at: trips, withIntermediateDirectories: false)
        let album = "\u{0301}Photos"
        let folder = try LibraryCreation.folder.create(name: album, in: "Trips", library: library, stateURL: state) { library }
        XCTAssertEqual(folder, "Trips/" + album)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: root.path), ["Trips"])
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: trips.path), [album])

        let title = "\u{0301}Cafe\u{0301} 東京"
        let note = try LibraryCreation.note.create(name: title, in: folder, library: library, stateURL: state) { library }
        XCTAssertEqual(note, folder + "/" + title + ".md")
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: trips.appendingPathComponent(album).path), [title + ".md"])
        let read = try HumanMarkdownReadService.read(library: library, path: note, maxBytes: 1024) { library }
        XCTAssertEqual(read.onDiskFileName, title + ".md")
        let bytes = Data("First entry".utf8)
        _ = try HumanMarkdownSaveService.save(library: library, path: note, expectedRevision: read.revision,
                                              data: bytes, stateURL: state) { library }
        XCTAssertEqual(try Data(contentsOf: trips.appendingPathComponent(album).appendingPathComponent(title + ".md")), bytes)
    }

    func testCombiningMarksCannotHideSeparatorsOrBypassParentChecks() throws {
        var record = try fixture()
        record.exclusions += ["Trips/Private/**", "\u{0301}Blocked*"]
        let library = record
        let fm = FileManager.default
        let trips = root.appendingPathComponent("Trips")
        let outside = base.appendingPathComponent("Outside")
        try fm.createDirectory(at: outside, withIntermediateDirectories: false)
        for name in ["Private", ".\u{0301}Hidden", "Box.bundle", "A:\u{0301}B", "A\\\u{0301}B"] {
            try fm.createDirectory(at: trips.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        try fm.createSymbolicLink(at: trips.appendingPathComponent("Alias"), withDestinationURL: outside)
        for kind in [LibraryCreation.folder, .note] {
            for name in [".", "..", ".\u{0301}Hidden", "Alias/\u{0301}Escape", "X:\u{0301}Y", "X\\\u{0301}Y", "\u{0301}Blocked"] {
                XCTAssertThrowsError(try kind.create(name: name, in: "Trips", library: library, stateURL: state) { library }, name)
            }
            for parent in ["Alias", "Private", ".\u{0301}Hidden", "Box.bundle", "A\\\u{0301}B", ".", "..", ""] {
                XCTAssertThrowsError(try kind.create(name: "\u{0301}Entry", in: "Trips/" + parent,
                                                     library: library, stateURL: state) { library }, parent)
            }
        }
        // Finder can represent a slash in an existing folder name as a POSIX colon.
        let existing = "Trips/A:\u{0301}B"
        _ = try LibraryCreation.note.create(name: "Entry", in: existing, library: library, stateURL: state) { library }
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: root.appendingPathComponent(existing).path), ["Entry.md"])
        XCTAssertTrue(try fm.contentsOfDirectory(atPath: outside.path).isEmpty)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: root.path), ["Trips"])
    }

    func testSidebarKeepsCombiningMarkFolderUnderItsParent() async throws {
        _ = try fixture()
        let child = "\u{0301}Iceland"
        let folder = "Trips/" + child
        let decomposed = "Cafe\u{0301}/\u{0301}Shelf"
        for directory in [folder, "TripsArchive", decomposed] {
            let url = root.appendingPathComponent(directory)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            try Data().write(to: url.appendingPathComponent("\u{0301}Route.md"))
        }
        let store = AppStore(persistence: PersistenceStore(fileURL: state), autoLaunchRestore: false)
        defer { store.shutdownMonitoring() }
        let id = try XCTUnwrap(store.addLibrary(url: root)).id
        try await waitUntil { store.latestSnapshotsByLibrary[id] != nil }
        let trips = try XCTUnwrap(store.folderTreesByLibrary[id]?.first { $0.name == "Trips" })
        XCTAssertEqual(trips.children.map(\.name), [child])
        let nested = try XCTUnwrap(trips.children.first)
        store.expandDestination(libraryID: id, directory: folder)
        XCTAssertTrue(store.expandedFolderIDs.isSuperset(of: [trips.id, nested.id]))
        store.selectSidebar(.folder(libraryID: id, relativePath: "Café"))
        XCTAssertEqual(store.visibleDocuments.map(\.relativePath), [decomposed + "/\u{0301}Route.md"])
        for path in ["Trips", folder] {
            store.selectSidebar(.folder(libraryID: id, relativePath: path))
            XCTAssertEqual(store.visibleDocuments.map(\.relativePath), [folder + "/\u{0301}Route.md"])
        }
        store.selectSidebar(.folder(libraryID: id, relativePath: "Trips"))
        let sibling = DocumentID(libraryID: id, relativePath: "TripsArchive/\u{0301}Route.md")
        store.openDocument(sibling)
        try await waitUntil { store.currentDocumentID == sibling }
        XCTAssertEqual(store.selectedSidebar, .library(id))
    }

    func testBoundariesAndNoClobber() throws {
        let library = try fixture()
        let fm = FileManager.default
        try fm.createSymbolicLink(at: root.appendingPathComponent("Alias"), withDestinationURL: base)
        try fm.createDirectory(at: root.appendingPathComponent("Vault.bundle"), withIntermediateDirectories: true)
        let file = root.appendingPathComponent("Entry.md")
        try Data("Keep".utf8).write(to: file)
        for kind in [LibraryCreation.folder, .note] {
            for dir in ["Missing", "Alias", "Vault.bundle", "vendor", ".."] {
                XCTAssertThrowsError(try kind.create(name: "Item", in: dir, library: library, stateURL: state) { library })
            }
            for name in ["Entry.md", ".hidden", "a/b", " ", ".."] {
                XCTAssertThrowsError(try kind.create(name: name, in: "", library: library, stateURL: state) { library })
            }
        }
        for name in ["vendor", "Notes.app"] {
            XCTAssertThrowsError(try LibraryCreation.folder.create(name: name, in: "", library: library, stateURL: state) { library })
        }
        XCTAssertEqual(try Data(contentsOf: file), Data("Keep".utf8))
        XCTAssertFalse(fm.fileExists(atPath: root.appendingPathComponent("Missing").path))
        try fm.moveItem(at: root, to: base.appendingPathComponent("Original"))
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        for kind in [LibraryCreation.folder, .note] {
            XCTAssertThrowsError(try kind.create(name: "Item", in: "", library: library, stateURL: state) { library })
        }
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: root.path), [])
    }

    func testRootConflictAndStaleDestination() async throws {
        let library = try fixture()
        let store = AppStore(persistence: PersistenceStore(fileURL: state), autoLaunchRestore: false)
        defer { store.shutdownMonitoring() }
        let second = base.appendingPathComponent("Studio")
        try FileManager.default.createDirectory(at: second, withIntermediateDirectories: false)
        store.libraries = [library, LibraryRecord(displayName: "Studio", rootPath: second.path, rootIdentity: LibraryRootIdentity.capture(at: second))]
        store.beginCreation(.note)
        XCTAssertEqual(store.creation?.chooseLibrary, true)
        let file = root.appendingPathComponent("Untitled.md")
        try Data("Keep".utf8).write(to: file)
        await store.submitCreation()
        XCTAssertNotNil(store.creation?.error)
        XCTAssertEqual(try Data(contentsOf: file), Data("Keep".utf8))
        store.creation?.name = "Other"
        store.libraries[0].exclusions.append("Other.md")
        await store.submitCreation()
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("Other.md").path))
        store.creation = nil
        store.beginCreation(.note, at: .library(library.id))
        XCTAssertEqual(store.creation?.chooseLibrary, false)
        store.creation?.name = "Start"
        await store.submitCreation()
        XCTAssertNil(store.creation)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("Start.md")), Data())
    }

    func testInlineFolderParentCancellationAndCorrection() async throws {
        let library = try fixture()
        let store = AppStore(persistence: PersistenceStore(fileURL: state), autoLaunchRestore: false)
        defer { store.shutdownMonitoring() }
        let fm = FileManager.default
        let parent = root.appendingPathComponent("Trips")
        try fm.createDirectory(at: parent, withIntermediateDirectories: false)
        store.libraries = [library, LibraryRecord(displayName: "Offline", rootPath: base.appendingPathComponent("Offline").path)]
        store.beginCreation(.folder)
        XCTAssertTrue(store.choosingFolderParent)
        XCTAssertNil(store.creation)
        store.choosingFolderParent = false
        let destination = SidebarSelection.folder(libraryID: library.id, relativePath: "Trips")
        store.beginCreation(.folder, at: destination)
        XCTAssertTrue(store.expandedLibraryIDs.contains(library.id))
        XCTAssertTrue(store.expandedFolderIDs.contains("\(library.id)::Trips"))
        store.creation = nil
        await store.submitCreation()
        XCTAssertTrue(try fm.contentsOfDirectory(atPath: parent.path).isEmpty)

        store.beginCreation(.folder, at: destination)
        let draft = try XCTUnwrap(store.creation)
        draft.name = " "
        await store.submitCreation()
        XCTAssertEqual(draft.error, "Enter a folder name.")
        draft.name = "A/B"
        XCTAssertEqual(draft.error, "Choose a name without / or :.")
        draft.name = "Negatives"
        XCTAssertNil(draft.error)
        try Data().write(to: parent.appendingPathComponent(draft.name))
        await store.submitCreation()
        XCTAssertEqual(store.creation?.name, "Negatives")
        XCTAssertNotNil(draft.error)
        draft.name = "North coast selects"
        XCTAssertNil(draft.error)
        await store.submitCreation()
        XCTAssertEqual(store.selectedSidebar, .folder(libraryID: library.id, relativePath: "Trips/North coast selects"))
        XCTAssertTrue(fm.fileExists(atPath: parent.appendingPathComponent(draft.name).path))
    }

    func testFolderInventoryChecksVisibilityAndRevalidatesForFinder() throws {
        var library = try fixture()
        library.exclusions.append("Media/private.csv")
        let fm = FileManager.default
        let media = root.appendingPathComponent("Media")
        try fm.createDirectory(at: media.appendingPathComponent("Nested"), withIntermediateDirectories: true)
        let context = WikiLibrary(library: library, source: DocumentID(libraryID: library.id, relativePath: "Media"))
        XCTAssertEqual(context.folderInventory()?.count, 0)
        for name in ["Blue hour.png", "Tide chart.csv", "private.csv", ".secret", "Log.md", "Nested/image.png"] {
            try Data().write(to: media.appendingPathComponent(name))
        }
        let file = media.appendingPathComponent("Tide chart.csv")
        let result = try XCTUnwrap(context.folderInventory())
        XCTAssertEqual(result.count, 2)
        XCTAssertEqual(result.names, ["Blue hour.png", "Tide chart.csv"])
        XCTAssertNotNil(context.folderURL())
        XCTAssertNotNil(context.attachmentURL(named: "Tide chart.csv"))
        XCTAssertNil(context.attachmentURL(named: "Nested/image.png"))
        try fm.removeItem(at: file)
        try fm.createSymbolicLink(at: file, withDestinationURL: media.appendingPathComponent("private.csv"))
        XCTAssertNil(context.attachmentURL(named: "Tide chart.csv"))
        try fm.moveItem(at: media, to: root.appendingPathComponent("Moved"))
        try fm.createSymbolicLink(at: media, withDestinationURL: base)
        XCTAssertNil(context.folderURL())
        XCTAssertNil(context.folderInventory())
    }

    func testLargeInventoryLimitsPreviewAndOmitsPartialTotals() throws {
        let library = try fixture()
        let context = WikiLibrary(library: library, source: DocumentID(libraryID: library.id, relativePath: ""))
        for number in 0..<260 {
            try Data().write(to: root.appendingPathComponent("Image-\(number).png"))
        }
        let inventory = try XCTUnwrap(context.folderInventory())
        XCTAssertEqual(inventory.names.count, 8)
        XCTAssertNil(inventory.count)
    }

    func testFolderDraftRemainsCancellableAfterParentOrLibraryDisappears() async throws {
        _ = try fixture()
        let parent = root.appendingPathComponent("Trips")
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false)
        let store = AppStore(persistence: PersistenceStore(fileURL: state), autoLaunchRestore: false)
        defer { store.shutdownMonitoring() }
        let library = try XCTUnwrap(store.addLibrary(url: root))
        try await waitUntil { store.latestSnapshotsByLibrary[library.id] != nil }
        store.beginCreation(.folder, at: .folder(libraryID: library.id, relativePath: "Trips"))
        store.creation?.name = "Negatives"
        XCTAssertNil(store.missingFolderParent)
        try FileManager.default.removeItem(at: parent)
        store.refreshAllLibraries()
        try await waitUntil { store.missingFolderParent?.name == "Negatives" }
        store.creation = nil
        store.beginCreation(.folder, at: .library(library.id))
        store.libraries = []
        XCTAssertNotNil(store.missingFolderParent)
    }

    func testAttachmentOnlyChangesRefreshFolderInventory() async throws {
        let library = try fixture()
        let context = WikiLibrary(library: library, source: DocumentID(libraryID: library.id, relativePath: ""))
        var names: [String]?
        let observer = Task {
            await context.observeFolder { names = $0?.names }
        }
        defer { observer.cancel() }
        try await waitUntil { names == [] }
        let file = root.appendingPathComponent("Tide chart.csv")
        try Data().write(to: file)
        try await waitUntil { names == ["Tide chart.csv"] }
        try FileManager.default.removeItem(at: file)
        try await waitUntil { names == [] }
    }

    private func waitUntil(file: StaticString = #filePath, line: UInt = #line, _ condition: () -> Bool) async throws {
        for _ in 0..<200 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTFail("Timed out waiting for library updates", file: file, line: line)
    }

    func testOtherLibraryScansPreserveFolderSelection() async throws {
        let first = try fixture()
        let files = FileManager.default
        let studio = base.appendingPathComponent("Studio")
        try files.createDirectory(at: studio, withIntermediateDirectories: false)
        let second = LibraryRecord(displayName: "Studio", rootPath: studio.path, rootIdentity: LibraryRootIdentity.capture(at: studio))
        let selection = SidebarSelection.folder(libraryID: first.id, relativePath: "Trips")
        let store = AppStore(persistence: PersistenceStore(fileURL: state), autoLaunchRestore: false)
        defer { store.shutdownMonitoring() }
        store.libraries = [first, second]
        let scanner = LibrarySnapshotScanner()

        func scan(_ library: LibraryRecord, hasTrips: Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
            let previous = store.latestSnapshotsByLibrary[library.id]
            let scanned = try await scanner.scanSnapshot(for: library).get()
            let change = previous.map { LibraryReconciler.reconcile(previous: $0, current: scanned) }
            await store.applySuccessfulSnapshot(scanned, reconciliation: change, isInitialBaseline: previous == nil)
            let applied = try XCTUnwrap(store.latestSnapshotsByLibrary[library.id], file: file, line: line)
            XCTAssertEqual(applied.folders.contains("Trips"), hasTrips, file: file, line: line)
        }

        let original = root.appendingPathComponent("Trips")
        let other = studio.appendingPathComponent("Trips")
        try files.createDirectory(at: original, withIntermediateDirectories: false)
        try await scan(first, hasTrips: true)
        store.selectedSidebar = selection
        try await scan(second, hasTrips: false)
        XCTAssertEqual(store.selectedSidebar, selection)
        try files.createDirectory(at: other, withIntermediateDirectories: false)
        try await scan(second, hasTrips: true)
        store.selectedSidebar = selection
        try files.removeItem(at: other)
        try await scan(second, hasTrips: false)
        XCTAssertEqual(store.selectedSidebar, selection)
        try files.removeItem(at: original)
        try await scan(first, hasTrips: false)
        XCTAssertEqual(store.selectedSidebar, .library(first.id))
    }

    func testPrivateCreationAndExternalFolderChanges() async throws {
        _ = try fixture()
        let store = AppStore(persistence: PersistenceStore(fileURL: state), autoLaunchRestore: false)
        defer { store.shutdownMonitoring() }
        let library = try XCTUnwrap(store.addLibrary(url: root))
        let id = library.id
        try await waitUntil { store.latestSnapshotsByLibrary[id] != nil }
        XCTAssertEqual(store.focusFirstResultIn, id)
        store.beginCreation(.note)
        XCTAssertNil(store.focusFirstResultIn)
        store.creation = nil
        await store.submitCreation()
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
        store.focusFirstResultIn = id
        store.beginCreation(.folder)
        XCTAssertNil(store.focusFirstResultIn)
        store.creation?.name = "Trips"
        await store.submitCreation()
        try await waitUntil { store.folderTreesByLibrary[id]?.first?.name == "Trips" }
        XCTAssertEqual(store.selectedSidebar, .folder(libraryID: id, relativePath: "Trips"))
        let nested = root.appendingPathComponent("Trips/Winter")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: false)
        try await waitUntil { store.folderTreesByLibrary[id]?.first?.children.first?.name == "Winter" }
        let fresh = try await LibrarySnapshotScanner().scanSnapshot(for: library).get()
        XCTAssertEqual(fresh.folders, ["Trips", "Trips/Winter"])
        XCTAssertTrue(fresh.documents.isEmpty)
        try FileManager.default.removeItem(at: nested)
        try await waitUntil { store.folderTreesByLibrary[id]?.first?.children.isEmpty == true }
        store.openFind()
        store.setItemFocus(LibraryTarget(id: DocumentID(libraryID: id, relativePath: "Trips"), folder: true), active: true)
        store.beginCreation(.note)
        XCTAssertNil(store.focusedLibraryItem)
        store.creation?.name = "Route.md"
        await store.submitCreation()
        XCTAssertNil(store.focusFirstResultIn)
        try await waitUntil { store.loadedDocument?.id.relativePath == "Trips/Route.md" }
        await store.presentDefaultMarkdownMode()
        try await waitUntil { store.sourceEditor.isEditing && store.currentDocumentID?.relativePath == "Trips/Route.md" }
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("Trips/Route.md")), Data())
        try await waitUntil { store.latestSnapshotsByLibrary[id]?.documents.count == 1 }
        await store.refreshReviewInboxFromStore()
        XCTAssertTrue(store.reviewInboxEntries.isEmpty)
        XCTAssertEqual(store.mcpGrantStatus(for: id), .off)
    }
}
