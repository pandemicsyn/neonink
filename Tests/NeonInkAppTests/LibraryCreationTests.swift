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

    func testFolderCreationRejectsReplacedParent() throws {
        let library = try fixture()
        let trips = root.appendingPathComponent("Trips")
        let fm = FileManager.default
        try fm.createDirectory(at: trips, withIntermediateDirectories: false)
        let identity = try LibraryCreation.existingNames(in: "Trips", library: library).identity
        try fm.moveItem(at: trips, to: base.appendingPathComponent("Original"))
        try fm.createDirectory(at: trips, withIntermediateDirectories: false)
        XCTAssertThrowsError(try LibraryCreation.folder.create(name: "June", in: "Trips", library: library, stateURL: state, expectedParent: identity) { library }) {
            XCTAssertEqual($0 as? DocumentWriteError, .ioFailure(operation: "parent_identity", errno: ESTALE))
        }
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: trips.path), [])
    }

    func testFailedDirectoryReadDoesNotReturnPartialNames() throws {
        _ = try fixture()
        let fd = open(root.path, O_RDONLY | O_DIRECTORY)
        XCTAssertGreaterThanOrEqual(fd, 0)
        let stream = try XCTUnwrap(fdopendir(fd))
        defer { closedir(stream) }
        var calls = 0
        XCTAssertThrowsError(try LibraryCreation.readNames(parentFD: fd) {
            calls += 1
            if calls == 1 { return readdir(stream) }
            errno = EIO
            return nil
        }) {
            XCTAssertEqual($0 as? DocumentWriteError, .ioFailure(operation: "readdir", errno: EIO))
        }
        XCTAssertEqual(calls, 2)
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

    func testNamesWithASlashAreRefusedEvenWhenTheFolderExists() throws {
        let library = try fixture()
        let fm = FileManager.default
        let folder = root.appendingPathComponent("a")
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        for kind in [LibraryCreation.folder, .note] {
            for name in ["a/b", "a/\u{0301}Escape"] {
                XCTAssertThrowsError(try kind.create(name: name, in: "", library: library, stateURL: state) { library }, name) { error in
                    guard case .invalidPath? = error as? DocumentWriteError else { return XCTFail("Unexpected error for \(name): \(error)") }
                }
            }
        }
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: folder.path), [])
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: root.path), ["a"])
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
        store.resumeTestDraft()
        let draft = try XCTUnwrap(store.noteDrafts.active)
        draft.buffer.text = "# Log\nKeep this"
        await store.saveNote(draft)
        XCTAssertTrue(draft.editingPath)
        XCTAssertNil(draft.buffer.location)
        store.locate(draft, at: NoteLocation(library))
        let file = root.appendingPathComponent("Log.md")
        try Data("Keep".utf8).write(to: file)
        await store.saveNote(draft)
        XCTAssertNotNil(draft.warningMessage())
        XCTAssertEqual(try Data(contentsOf: file), Data("Keep".utf8))
        draft.buffer.name = "Other"
        XCTAssertNil(draft.warningMessage())
        store.libraries[0].exclusions.append("Other.md")
        await store.saveNote(draft)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("Other.md").path))
        XCTAssertEqual(draft.buffer.text, "# Log\nKeep this")
    }

    func testOpenDestinationPickerFollowsScansAndAccessWithAnUnchangedFilter() async throws {
        let library = try fixture()
        let store = AppStore(persistence: PersistenceStore(fileURL: state), autoLaunchRestore: false)
        defer { store.shutdownMonitoring() }
        store.libraries = [library]
        let before = NoteFolderQuery(store: store, query: "trip")
        XCTAssertTrue(before.results().isEmpty)

        try FileManager.default.createDirectory(at: root.appendingPathComponent("Trips"), withIntermediateDirectories: false)
        store.scanLibrary(id: library.id, forceFullHash: false)
        try await waitUntil { store.latestSnapshotsByLibrary[library.id] != nil }
        let after = NoteFolderQuery(store: store, query: "trip")
        XCTAssertNotEqual(before, after)
        XCTAssertEqual(after.results(), [NoteLocation(library, "Trips")])
        store.offlineLibraryIDs.insert(library.id)
        let offline = NoteFolderQuery(store: store, query: "trip")
        XCTAssertNotEqual(after, offline)
        XCTAssertTrue(offline.results().isEmpty)
        store.offlineLibraryIDs.remove(library.id)
        XCTAssertEqual(NoteFolderQuery(store: store, query: "trip"), after)
    }

    func testBackChecksTheCapturedParentAfterAReconnectionWhileParked() async throws {
        let library = try fixture()
        let store = AppStore(persistence: PersistenceStore(fileURL: state), autoLaunchRestore: false)
        defer { store.shutdownMonitoring() }
        store.libraries = [library]
        store.resumeTestDraft()
        let first = try XCTUnwrap(store.noteDrafts.active)
        first.buffer.text = "Forecast"
        await first.probe?.value
        let parent = try XCTUnwrap(first.buffer.parent)
        store.resumeTestDraft()
        store.offlineLibraryIDs.insert(library.id)
        store.offlineLibraryIDs.remove(library.id)
        XCTAssertTrue(first.disconnected)
        store.goBack()
        await first.probe?.value
        XCTAssertTrue(first === store.noteDrafts.active)
        XCTAssertFalse(first.disconnected)
        XCTAssertNil(first.accessError)
        XCTAssertEqual(first.buffer.parent, parent)
        await store.saveNote(first)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("Forecast.md")), Data("Forecast".utf8))
    }

    func testLocalNotesRecoverAcrossNavigationAndRelaunch() async throws {
        let library = try fixture()
        let store = AppStore(persistence: PersistenceStore(fileURL: state), autoLaunchRestore: false)
        defer { store.shutdownMonitoring() }
        store.libraries = [library]
        store.resumeTestDraft()
        store.goBack()
        XCTAssertTrue(store.noteDrafts.items.isEmpty)
        store.resumeTestDraft()
        let first = try XCTUnwrap(store.noteDrafts.active)
        let markdown = "---\ntags: demo\n---\n# Lens tests\nTomorrow at 4pm p2 #Inbox"
        first.buffer.text = markdown
        first.buffer.selection = EditorSelection(location: 9)
        await first.probe?.value
        XCTAssertEqual(first.filename, "Lens tests.md")
        store.resumeTestDraft()
        store.noteDrafts.active?.buffer.text = "Second"
        store.goBack()
        XCTAssertTrue(first === store.noteDrafts.active)
        store.selectSidebar(.library(library.id))
        XCTAssertNil(store.noteDrafts.active)
        store.noteDrafts.flush()
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
        let restored = AppStore(persistence: PersistenceStore(fileURL: state), autoLaunchRestore: false)
        defer { restored.shutdownMonitoring() }
        restored.libraries = [library]
        let note = try XCTUnwrap(restored.noteDrafts.items.first { $0.id == first.id })
        XCTAssertEqual(note.buffer.selection.location, 9)
        restored.showNote(note)
        await restored.saveNote(note)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("Lens tests.md")), Data(markdown.utf8))
        XCTAssertEqual(restored.noteDrafts.items.map(\.buffer.text), ["Second"])
    }

    func testReplacedParentRequiresExplicitChoice() async throws {
        let library = try fixture()
        let fm = FileManager.default
        let folder = root.appendingPathComponent("Trips")
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        let store = AppStore(persistence: PersistenceStore(fileURL: state), autoLaunchRestore: false)
        defer { store.shutdownMonitoring() }
        store.libraries = [library]
        store.resumeTestDraft(at: .folder(libraryID: library.id, relativePath: "Trips"))
        let note = try XCTUnwrap(store.noteDrafts.active)
        note.buffer.text = "Journey"
        await note.probe?.value
        let parent = try XCTUnwrap(note.buffer.parent)
        store.goBack()
        try fm.moveItem(at: folder, to: root.appendingPathComponent("Old"))
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        XCTAssertThrowsError(try LibraryCreation.note.create(
            name: "Journey.md", in: "Trips", library: library, stateURL: state,
            markdown: "Journey", expectedParent: parent.filesystemIdentity
        ) { library })
        store.showNote(note)
        await store.saveNote(note)
        XCTAssertEqual(note.buffer.parent, parent)
        XCTAssertNotNil(note.accessError)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: folder.path), [])
        store.locate(note, at: NoteLocation(library, "Trips"))
        await store.saveNote(note)
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("Journey.md")), Data("Journey".utf8))
    }

    func testCorruptRecoveryIsKeptAndNewWorkIsRecoverable() throws {
        _ = try fixture()
        let broken = Data("unreadable".utf8)
        try broken.write(to: state.appendingPathExtension("notes"))
        let drafts = NoteDrafts(state: state)
        let warning = try XCTUnwrap(drafts.launchNotice?.message)
        drafts.items = [NoteDraft(NoteBuffer(id: UUID(), text: "Fresh"))]
        XCTAssertTrue(drafts.flush())
        XCTAssertEqual(drafts.launchNotice?.message, warning)
        let next = NoteDrafts(state: state)
        XCTAssertNil(next.launchNotice?.message)
        XCTAssertEqual(next.items.first?.buffer.text, "Fresh")
        let files = try FileManager.default.contentsOfDirectory(at: base, includingPropertiesForKeys: nil)
        XCTAssertTrue(files.contains { (try? Data(contentsOf: $0)) == broken })
    }

    func testQuitRefusesUnwrittenParkedNotesAndRetriesAllDrafts() async throws {
        let library = try fixture()
        let file = state.appendingPathExtension("notes")
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        let store = AppStore(persistence: PersistenceStore(fileURL: state), autoLaunchRestore: false)
        defer { store.shutdownMonitoring() }
        store.libraries = [library]
        for text in ["First", "Second"] {
            store.resumeTestDraft()
            store.noteDrafts.active?.buffer.text = text
            store.noteDrafts.park()
        }
        XCTAssertFalse(store.sourceEditor.needsDraftFlush)
        XCTAssertTrue(store.needsWorkspaceDraftFlush)
        let quit = ReaderWorkspaceQuitCoordinator()
        let scene = AppSceneCoordinator()
        var replies: [Bool] = []
        var preparations = 0
        var failures = 0
        func attempt() {
            let result = quit.handleApplicationShouldTerminate(
                sceneCoordinator: scene, needsDraftFlush: store.needsWorkspaceDraftFlush,
                isDraftFlushCurrent: { store.workspaceDraftFlushIsCurrent },
                flushDraft: { await store.flushWorkspaceDrafts() },
                onDraftFlushFailed: { failures += 1 },
                prepareShutdown: { preparations += 1; return false },
                runShutdownCleanup: {}, reply: { replies.append($0) }
            )
            XCTAssertEqual(result, .terminateLater)
        }
        attempt()
        try await waitUntil { replies == [false] }
        XCTAssertEqual(failures, 1)
        XCTAssertEqual(preparations, 0)
        XCTAssertNotNil(store.noteDrafts.recoveryError)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        try FileManager.default.removeItem(at: file)
        attempt()
        try await waitUntil { replies == [false, true] }
        XCTAssertEqual(preparations, 1)
        XCTAssertNil(store.noteDrafts.recoveryError)
        XCTAssertEqual(NoteDrafts(state: state).items.map(\.buffer.text), ["Second", "First"])
    }

    func testInaccessibleProfilePreservesOldDraftsAndMergesOnRetry() async throws {
        _ = try fixture()
        let fm = FileManager.default
        let profile = base.appendingPathComponent("Profile")
        let path = profile.appendingPathComponent("state.json")
        let first = NoteDrafts(state: path)
        first.items = [NoteDraft(NoteBuffer(id: UUID(), text: "Previous"))]
        XCTAssertTrue(first.flush())
        try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: profile.path)
        defer { try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: profile.path) }
        guard !fm.isExecutableFile(atPath: profile.path) else { throw XCTSkip("Profile remains searchable") }
        let current = NoteDrafts(state: path)
        XCTAssertNotNil(current.launchNotice?.message)
        current.items = [NoteDraft(NoteBuffer(id: UUID(), text: "Today"))]
        let blocked = await current.flushBeforeClosing()
        XCTAssertFalse(blocked)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: profile.path)
        let retried = await current.flushBeforeClosing()
        XCTAssertTrue(retried)
        XCTAssertEqual(NoteDrafts(state: path).items.map(\.buffer.text), ["Today", "Previous"])
    }

    func testReactivationRecoversPriorWritingAndResumesAutosaveBeforeQuit() async throws {
        _ = try fixture()
        let fm = FileManager.default
        let path = state.appendingPathExtension("notes")
        let previous = NoteDrafts(state: state)
        previous.items = [NoteDraft(NoteBuffer(id: UUID(), text: "Before"))]
        XCTAssertTrue(previous.flush())
        let backup = base.appendingPathComponent("protected")
        try fm.moveItem(at: path, to: backup)
        try fm.createDirectory(at: path, withIntermediateDirectories: false)
        let current = NoteDrafts(state: state)
        XCTAssertNotNil(current.recoveryError)
        current.items = [NoteDraft(NoteBuffer(id: UUID(), text: "During"))]
        XCTAssertFalse(current.flush())
        try fm.removeItem(at: path)
        try fm.moveItem(at: backup, to: path)
        await current.retryRecovery()
        try await waitUntil { !current.needsFlush }
        XCTAssertNil(current.recoveryError)
        XCTAssertEqual(NoteDrafts(state: state).items.map(\.buffer.text), ["During", "Before"])
    }

    func testDraftDestinationDefinesBothSearchEntryPoints() throws {
        let library = try fixture()
        let store = AppStore(persistence: PersistenceStore(fileURL: state), autoLaunchRestore: false)
        defer { store.shutdownMonitoring() }
        let other = base.appendingPathComponent("Studio")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: false)
        let studio = LibraryRecord(displayName: "Studio", rootPath: other.path, rootIdentity: LibraryRootIdentity.capture(at: other))
        store.libraries = [library, studio]
        store.selectSidebar(.library(library.id))
        store.resumeTestDraft(at: .library(studio.id))
        store.selectSearch()
        XCTAssertEqual(store.searchScope, .library(studio.id))
        store.selectSidebar(.library(library.id))
        store.resumeTestDraft(at: .library(studio.id))
        // The last search looked somewhere else. The draft still decides.
        store.updateSearchScope(.library(library.id))
        XCTAssertNotEqual(store.searchScope, .library(studio.id))
        store.listFilterQuery = "camera"
        store.searchFilteredText()
        XCTAssertEqual(store.searchScope, .library(studio.id))
        XCTAssertEqual(store.searchQuery, "camera")
    }

    func testLastWindowFailureAndExplicitDiscard() async throws {
        let library = try fixture()
        let store = AppStore(persistence: PersistenceStore(fileURL: state), autoLaunchRestore: false)
        defer { store.shutdownMonitoring() }
        store.libraries = [library]
        try FileManager.default.createDirectory(at: state.appendingPathExtension("notes"), withIntermediateDirectories: false)
        store.resumeTestDraft()
        store.noteDrafts.active?.buffer.text = "Parked"
        store.noteDrafts.park()
        let quit = ReaderWorkspaceQuitCoordinator()
        var failed = false
        quit.scheduleWindowCloseDraftFlush(flush: { await store.flushWorkspaceDrafts() }, onFailure: { failed = true })
        try await waitUntil { failed }
        XCTAssertTrue(store.noteDrafts.needsFlush)
        store.noteDrafts.items.removeAll()
        XCTAssertFalse(store.needsWorkspaceDraftFlush)
        let ok = await store.flushWorkspaceDrafts()
        XCTAssertTrue(ok)
    }

    func testLatestFlushWinsAndSuccessfulSaveClearsFilter() async throws {
        let library = try fixture()
        let store = AppStore(persistence: PersistenceStore(fileURL: state), autoLaunchRestore: false)
        defer { store.shutdownMonitoring() }
        store.libraries = [library]
        store.listFilterQuery = "foo"
        store.resumeTestDraft()
        let note = try XCTUnwrap(store.noteDrafts.active)
        note.buffer.text = "Old"
        let file = state.appendingPathExtension("notes")
        store.noteDrafts.persist()
        XCTAssertTrue(store.noteDrafts.flush())
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        note.buffer.text = "Bar"
        XCTAssertFalse(store.noteDrafts.flush())
        await Task.yield()
        XCTAssertTrue(store.noteDrafts.needsFlush)
        XCTAssertNotNil(store.noteDrafts.recoveryError)
        note.buffer.name = "Not/valid"
        await store.saveNote(note)
        XCTAssertEqual(store.listFilterQuery, "foo")
        note.buffer.name = ""
        await store.saveNote(note)
        XCTAssertEqual(store.listFilterQuery, "")
        XCTAssertFalse(store.noteDrafts.needsFlush)
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("Bar.md"), encoding: .utf8), "Bar")
    }

    func testDestinationPrecedenceAndOfflineSafety() async throws {
        let first = try fixture()
        let second = base.appendingPathComponent("Studio")
        try FileManager.default.createDirectory(at: second.appendingPathComponent("Prints"), withIntermediateDirectories: true)
        let studio = LibraryRecord(displayName: "Studio", rootPath: second.path, rootIdentity: LibraryRootIdentity.capture(at: second))
        let store = AppStore(persistence: PersistenceStore(fileURL: state), autoLaunchRestore: false)
        defer { store.shutdownMonitoring() }
        store.libraries = [first, studio]
        store.currentDocumentID = DocumentID(libraryID: studio.id, relativePath: "Prints/Log.md")
        store.resumeTestDraft()
        let note = try XCTUnwrap(store.noteDrafts.active)
        XCTAssertEqual(note.buffer.location, NoteLocation(studio, "Prints"))
        note.buffer.text = "Location"
        store.offlineLibraryIDs = [studio.id]
        await store.saveNote(note)
        XCTAssertEqual(note.buffer.text, "Location")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: second.appendingPathComponent("Prints").path), [])
        store.offlineLibraryIDs = []
        await note.probe?.value
        XCTAssertNil(note.accessError)
        XCTAssertEqual(note.buffer.location, NoteLocation(studio, "Prints"))
        store.selectedSidebar = .library(first.id)
        store.resumeTestDraft()
        XCTAssertEqual(store.noteDrafts.active?.buffer.location, NoteLocation(first))
        store.resumeTestDraft(at: .library(studio.id))
        XCTAssertEqual(store.noteDrafts.active?.buffer.location, NoteLocation(studio))
        store.goBack()
        XCTAssertTrue(store.noteDrafts.active === note)
    }

    func testMissingActiveParentRequiresExplicitChoiceWithoutRelocating() async throws {
        let library = try fixture()
        let store = AppStore(persistence: PersistenceStore(fileURL: state), autoLaunchRestore: false)
        defer { store.shutdownMonitoring() }
        store.libraries = [library]
        store.currentDocumentID = DocumentID(libraryID: library.id, relativePath: "Missing/Log.md")
        store.resumeTestDraft()
        let draft = try XCTUnwrap(store.noteDrafts.active)
        draft.buffer.text = "Notes"
        await store.saveNote(draft)
        XCTAssertTrue(draft.editingPath)
        XCTAssertEqual(draft.buffer.location, NoteLocation(library, "Missing"))
        XCTAssertTrue(draft.buffer.requiresChoice)
        XCTAssertNotNil(draft.accessError)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
    }

    func testProtectedHistoryAndLiteralBody() async throws {
        let library = try fixture()
        let store = AppStore(persistence: PersistenceStore(fileURL: state), autoLaunchRestore: false)
        defer { store.shutdownMonitoring() }
        store.libraries = [library]
        try await store.readingPositions.database.save([DocumentID(libraryID: library.id, relativePath: "Notes.md"): ReadingAnchor()])
        store.resumeTestDraft()
        let note = try XCTUnwrap(store.noteDrafts.active)
        note.buffer.text = "Notes"
        await store.saveNote(note)
        XCTAssertNotNil(note.warningMessage())
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
        let body = "```swift\nprint(1)\n```"
        note.buffer.text = body
        XCTAssertEqual(note.filename, "Untitled.md")
        note.buffer.name = "version.2"
        await store.saveNote(note)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("version.2.md")), Data(body.utf8))
    }

    func testInferredDuplicateAndLateCollision() async throws {
        let library = try fixture()
        let store = AppStore(persistence: PersistenceStore(fileURL: state), autoLaunchRestore: false)
        defer { store.shutdownMonitoring() }
        store.libraries = [library]
        try Data("Existing".utf8).write(to: root.appendingPathComponent("log.md"))
        store.resumeTestDraft()
        let note = try XCTUnwrap(store.noteDrafts.active)
        note.buffer.text = "# Log\n- One\n- Two"
        await note.probe?.value
        XCTAssertEqual(note.filename, "Log 2.md")
        let other = root.appendingPathComponent("Log 2.md")
        try Data("Another".utf8).write(to: other)
        await store.saveNote(note)
        XCTAssertEqual(try Data(contentsOf: other), Data("Another".utf8))
        XCTAssertEqual(note.filename, "Log 3.md")
        XCTAssertNotNil(note.warningMessage())
        note.buffer.name = "Log"
        XCTAssertNotNil(note.warningMessage())
        note.buffer.name = "Report.html"
        XCTAssertNil(note.warningMessage())
        XCTAssertEqual(note.filename, "Report.html.md")
        XCTAssertEqual(DocumentLocations().title(DocumentID(libraryID: library.id, relativePath: note.filename)), note.filename)
        note.buffer.name = "Plan.markdown"
        await store.saveNote(note)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("Plan.markdown")), Data(note.buffer.text.utf8))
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
        XCTAssertEqual(store.choosingLibraryFor, .folder)
        XCTAssertNil(store.creation)
        store.choosingLibraryFor = nil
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
        XCTAssertEqual(draft.error, "Leave out slashes and colons.")
        draft.name = "A:B"
        XCTAssertEqual(draft.error, "Leave out slashes and colons.")
        draft.name = "A\\B"
        XCTAssertEqual(draft.error, "Leave out backslashes.")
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

    func testUnlistedFolderGuidanceFollowsSelectionAndRefresh() async throws {
        let library = try fixture()
        let store = AppStore(persistence: PersistenceStore(fileURL: state), autoLaunchRestore: false)
        defer { store.shutdownMonitoring() }
        store.libraries = [library]
        let scanner = LibrarySnapshotScanner()
        for path in ["Trips/Iceland", "Trips Extra"] {
            try FileManager.default.createDirectory(at: root.appending(path: path), withIntermediateDirectories: true)
        }
        let drive = ICloudDrive { url in
            ICloudMetadata(isUbiquitous: true, availability: url.lastPathComponent == "Iceland" ? .cloudOnly : .local)
        }
        let snapshot = try await ICloudDrive.$current.withValue(drive) {
            try await scanner.scanSnapshot(for: library).get()
        }
        store.latestSnapshotsByLibrary[library.id] = snapshot
        store.selectedSidebar = .folder(libraryID: library.id, relativePath: "Trips Extra")
        XCTAssertNil(store.unlistedFolderContexts.first)
        for path in ["Trips", "Trips/Iceland"] {
            store.selectedSidebar = .folder(libraryID: library.id, relativePath: path)
            let pending = try XCTUnwrap(store.unlistedFolderContexts.first)
            XCTAssertEqual(pending.source.relativePath, "Trips/Iceland")
            XCTAssertEqual(pending.folderURL()?.lastPathComponent, "Iceland")
        }
        store.latestSnapshotsByLibrary[library.id] = try await scanner.scanSnapshot(for: library).get()
        XCTAssertNil(store.unlistedFolderContexts.first)

        let unavailable = ICloudDrive { _ in ICloudMetadata(isUbiquitous: true, availability: .cloudOnly) }
        store.latestSnapshotsByLibrary[library.id] = try await ICloudDrive.$current.withValue(unavailable) {
            try await scanner.scanSnapshot(for: library).get()
        }
        store.selectedSidebar = .library(library.id)
        let pendingRoot = try XCTUnwrap(store.unlistedFolderContexts.first)
        XCTAssertEqual(pendingRoot.source.relativePath, "")
        XCTAssertEqual(pendingRoot.folderURL()?.lastPathComponent, "Journal")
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

    func testFolderExclusionsRespectVolumeCaseSensitivity() throws {
        var library = try fixture()
        library.exclusions += ["*.pdf", "Private"]
        try Data().write(to: root.appendingPathComponent("Report.PDF"))
        try FileManager.default.createDirectory(at: root.appendingPathComponent("private"), withIntermediateDirectories: false)
        let context = WikiLibrary(library: library, source: DocumentID(libraryID: library.id, relativePath: ""))
        let sensitive = try XCTUnwrap(root.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]).volumeSupportsCaseSensitiveNames)
        let inventory = try XCTUnwrap(context.folderInventory())
        XCTAssertEqual(inventory.count, sensitive ? 1 : 0)
        XCTAssertEqual(inventory.names, sensitive ? ["Report.PDF"] : [])
        XCTAssertEqual(context.isDirectory("private"), sensitive)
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
        store.cancelFolderCreation()
        XCTAssertNil(store.creation)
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

    func testCancellationDuringInitialFolderListingDoesNotPublishUnavailable() async throws {
        let library = try fixture()
        try Data().write(to: root.appendingPathComponent("first.csv"))
        let context = WikiLibrary(library: library, source: DocumentID(libraryID: library.id, relativePath: ""))
        let drive = ICloudDrive { url in
            if url.lastPathComponent == "first.csv" {
                withUnsafeCurrentTask { $0?.cancel() }
            }
            return ICloudMetadata(isUbiquitous: false, availability: .local)
        }
        var published = false
        let observer = Task {
            await ICloudDrive.$current.withValue(drive) {
                await context.observeFolder { _ in published = true }
            }
        }
        defer { observer.cancel() }
        try await waitUntil { observer.isCancelled || published }
        guard observer.isCancelled else { return XCTFail("The listing never reached the attachment") }
        await observer.value
        XCTAssertFalse(published)
    }

    func testAttachmentInventoryFollowsReplacementAndRejectsSymlink() async throws {
        let library = try fixture()
        let media = root.appendingPathComponent("Media")
        let old = base.appendingPathComponent("Old")
        let replacement = base.appendingPathComponent("Replacement")
        let fm = FileManager.default
        for directory in [media, replacement] {
            try fm.createDirectory(at: directory, withIntermediateDirectories: false)
        }
        try Data().write(to: replacement.appendingPathComponent("first.csv"))
        let context = WikiLibrary(library: library, source: DocumentID(libraryID: library.id, relativePath: "Media"))
        var names: [String]?
        let observer = Task {
            await context.observeFolder { names = $0?.names }
        }
        defer { observer.cancel() }
        try await waitUntil { names == [] }
        try fm.moveItem(at: media, to: old)
        try fm.moveItem(at: replacement, to: media)
        try await waitUntil { names == ["first.csv"] }
        let second = media.appendingPathComponent("second.csv")
        try Data().write(to: second)
        try await waitUntil { names == ["first.csv", "second.csv"] }
        try fm.removeItem(at: second)
        try await waitUntil { names == ["first.csv"] }
        try fm.moveItem(at: media, to: replacement)
        try fm.createSymbolicLink(at: media, withDestinationURL: replacement)
        try await waitUntil { names == nil }
        XCTAssertNil(context.folderInventory())
        try fm.removeItem(at: media)
        try fm.moveItem(at: old, to: media)
        try await waitUntil { names == [] }
        observer.cancel()
        await observer.value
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

        func scan(_ library: LibraryRecord, hasTrips: Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
            let previous = store.latestSnapshotsByLibrary[library.id]
            _ = try await reconcileLibrary(library, into: store, previousSnapshot: previous)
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
        XCTAssertEqual(store.selectedSidebar, selection)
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
        store.resumeTestDraft()
        XCTAssertNil(store.focusFirstResultIn)
        store.goBack()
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
        store.resumeTestDraft()
        XCTAssertNil(store.focusedLibraryItem)
        let draft = try XCTUnwrap(store.noteDrafts.active)
        draft.buffer.text = "# Route"
        draft.buffer.selection = EditorSelection(location: 7)
        await store.saveNote(draft)
        XCTAssertNil(store.focusFirstResultIn)
        try await waitUntil { store.loadedDocument?.id.relativePath == "Trips/Route.md" }
        await store.presentDefaultMarkdownMode()
        try await waitUntil { store.sourceEditor.isEditing && store.currentDocumentID?.relativePath == "Trips/Route.md" }
        XCTAssertEqual(store.sourceEditor.selection.location, 7)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("Trips/Route.md")), Data("# Route".utf8))
        try await waitUntil { store.latestSnapshotsByLibrary[id]?.documents.count == 1 }
        await store.refreshReviewInboxFromStore()
        XCTAssertTrue(store.reviewInboxEntries.isEmpty)
        XCTAssertEqual(store.mcpGrantStatus(for: id), .off)
    }

    func testDraftNamingDistinguishesSuggestionsConflictsBlankAndHTMLExtensions() async throws {
        let library = try fixture()
        let trips = root.appendingPathComponent("Trips")
        try FileManager.default.createDirectory(at: trips, withIntermediateDirectories: false)
        try Data("Original cove".utf8).write(to: trips.appendingPathComponent("Cove.md"))
        let store = AppStore(persistence: PersistenceStore(fileURL: state), autoLaunchRestore: false)
        defer { store.shutdownMonitoring() }
        store.libraries = [library]
        store.resumeTestDraft(at: .folder(libraryID: library.id, relativePath: "Trips"))
        let draft = try XCTUnwrap(store.noteDrafts.active)
        await draft.probe?.value

        // Automatic suggestion is informational, not a warning.
        draft.buffer.text = "# Cove\nBody"
        XCTAssertEqual(draft.filename, "Cove 2.md")
        XCTAssertNil(draft.warningMessage())
        XCTAssertFalse(draft.isNameBlocked)
        XCTAssertEqual(draft.suggestionNotice, "“Cove.md” is taken. We’ll use “Cove 2.md”.")

        // Changing the first line updates the suggestion dynamically.
        draft.buffer.text = "# Harbor\nBody"
        XCTAssertEqual(draft.filename, "Harbor.md")
        XCTAssertNil(draft.suggestionNotice)

        // Manual duplicate conflict blocks preview and keeps the same message after Save.
        draft.buffer.name = "Cove"
        XCTAssertTrue(draft.hasManualConflict)
        XCTAssertTrue(draft.isNameBlocked)
        XCTAssertNil(draft.suggestionNotice)
        let folderName = store.noteFolderName(draft.buffer.location)
        XCTAssertEqual(folderName, "Trips")
        XCTAssertEqual(draft.nameWarning(folderName: folderName), "“Cove.md” is taken in Trips.")
        let beforeFocus = draft.focusNameRequest
        await store.saveNote(draft)
        XCTAssertTrue(draft.editingPath)
        XCTAssertGreaterThan(draft.focusNameRequest, beforeFocus)
        XCTAssertEqual(draft.nameWarning(folderName: folderName), "“Cove.md” is taken in Trips.")
        XCTAssertEqual(draft.buffer.text, "# Harbor\nBody")
        XCTAssertEqual(try Data(contentsOf: trips.appendingPathComponent("Cove.md")), Data("Original cove".utf8))

        // Blank whitespace manual names get their own guidance and are never treated as duplicates.
        for blank in [" ", "\t", "  \n "] {
            draft.buffer.name = blank
            XCTAssertTrue(draft.hasBlankManualName)
            XCTAssertFalse(draft.hasManualConflict)
            XCTAssertTrue(draft.isNameBlocked)
            XCTAssertEqual(draft.displayTitle, "Choose a file name")
            XCTAssertEqual(draft.nameWarning(folderName: folderName), "Type a name or choose Use First Line.")
            draft.editingPath = false
            let focus = draft.focusNameRequest
            await store.saveNote(draft)
            XCTAssertTrue(draft.editingPath)
            XCTAssertGreaterThan(draft.focusNameRequest, focus)
            XCTAssertEqual(draft.nameWarning(folderName: folderName), "Type a name or choose Use First Line.")
        }

        for invalid in ["Trips/Cove", "Trips:Cove", "Trips\\Cove", ".hidden", String(repeating: "é", count: 127)] {
            draft.buffer.name = invalid
            XCTAssertTrue(draft.isNameBlocked)
            XCTAssertNotNil(draft.nameWarning())
            draft.editingPath = false
            let focus = draft.focusNameRequest
            await store.saveNote(draft)
            XCTAssertTrue(draft.editingPath, invalid)
            XCTAssertGreaterThan(draft.focusNameRequest, focus, invalid)
            XCTAssertEqual(draft.buffer.name, invalid)
            XCTAssertTrue(store.noteDrafts.active === draft)
        }

        // Clearing back to empty restores automatic naming (Use First Line).
        draft.buffer.name = ""
        XCTAssertFalse(draft.hasBlankManualName)
        XCTAssertFalse(draft.isNameBlocked)
        XCTAssertEqual(draft.filename, "Harbor.md")

        // HTML double extensions suggest a concrete Markdown name following duplicate rules.
        draft.buffer.name = "Sketch.html"
        XCTAssertEqual(draft.filename, "Sketch.html.md")
        XCTAssertEqual(draft.markdownExtensionSuggestion, "Sketch.md")
        draft.buffer.name = "Sketch.htm"
        XCTAssertEqual(draft.markdownExtensionSuggestion, "Sketch.md")
        draft.taken.insert("sketch.md")
        XCTAssertEqual(draft.markdownExtensionSuggestion, "Sketch 2.md")
        draft.buffer.name = "Sketch.markdown"
        XCTAssertNil(draft.markdownExtensionSuggestion)

        // Accepting the manual duplicate suggestion restores preview and saves safely.
        draft.buffer.name = "Cove"
        XCTAssertEqual(draft.available, "Cove 2.md")
        draft.buffer.name = draft.available
        XCTAssertFalse(draft.isNameBlocked)
        await store.saveNote(draft)
        XCTAssertEqual(try Data(contentsOf: trips.appendingPathComponent("Cove 2.md")), Data("# Harbor\nBody".utf8))
        XCTAssertEqual(try Data(contentsOf: trips.appendingPathComponent("Cove.md")), Data("Original cove".utf8))
    }

    func testDraftFolderHistoryAndAccessMessages() async throws {
        let library = try fixture()
        let trips = root.appendingPathComponent("Trips")
        try FileManager.default.createDirectory(at: trips, withIntermediateDirectories: false)
        let store = AppStore(persistence: PersistenceStore(fileURL: state), autoLaunchRestore: false)
        defer { store.shutdownMonitoring() }
        store.libraries = [library]
        try await store.readingPositions.database.save([DocumentID(libraryID: library.id, relativePath: "Earlier.md"): ReadingAnchor()])

        // Reading position history.
        store.resumeTestDraft(at: .library(library.id))
        let draft = try XCTUnwrap(store.noteDrafts.active)
        await draft.probe?.value
        draft.buffer.text = "Draft content"
        draft.buffer.name = "Earlier"
        await store.saveNote(draft)
        XCTAssertEqual(draft.nameWarning(), "“Earlier.md” has history from an earlier note here. Try “Earlier 2.md”.")
        XCTAssertTrue(draft.isNameBlocked)
        XCTAssertTrue(draft.editingPath)

        // Editor draft history with no file on disk.
        let draftDoc = DocumentID(libraryID: library.id, relativePath: "Unsaved.md")
        _ = try await store.editorDraftStore.save(
            EditorDraft(documentID: draftDoc, baseRawData: Data("Prior".utf8), editedText: "Unsaved edit")
        )
        draft.buffer.name = "Unsaved"
        await store.saveNote(draft)
        XCTAssertEqual(draft.nameWarning(), "“Unsaved.md” has history from an earlier note here. Try “Unsaved 2.md”.")

        // Review history with no file on disk.
        let reviewedDoc = DocumentID(libraryID: library.id, relativePath: "Reviewed.md")
        let anchor = TextQuoteAnchor(
            quote: "Note", prefix: "", suffix: "",
            anchoredRevision: DocumentRevisionHasher.sha256Hex(data: Data("Note".utf8)),
            surface: .markdownSource, utf16Range: NSRange(location: 0, length: 4)
        )
        _ = try await store.privateNoteStore.createNote(documentID: reviewedDoc, anchor: anchor)
        draft.buffer.name = "Reviewed"
        await store.saveNote(draft)
        XCTAssertEqual(draft.nameWarning(), "“Reviewed.md” has history from an earlier note here. Try “Reviewed 2.md”.")

        // Unconfirmed folder vs folder changed during Save vs filename changed during Save.
        draft.buffer.requiresChoice = true
        XCTAssertEqual(draft.folderWarning, "Choose where to save this note.")
        draft.buffer.requiresChoice = false

        draft.buffer.name = ""
        draft.buffer.text = "# Coastal"
        let rootParent = try XCTUnwrap(draft.buffer.parent)
        draft.probe = Task { @MainActor in
            draft.probe = nil
            draft.buffer.location = NoteLocation(library, "Trips")
            draft.buffer.parent = rootParent
        }
        await store.saveNote(draft)
        XCTAssertEqual(draft.accessError, "The folder changed to “Journal › Trips”. Check it, then save again.")
        XCTAssertFalse(FileManager.default.fileExists(atPath: trips.appendingPathComponent("Coastal.md").path))

        draft.accessError = nil
        draft.probe = Task { @MainActor in
            draft.probe = nil
            draft.taken.insert("coastal.md")
        }
        await store.saveNote(draft)
        XCTAssertEqual(draft.nameError, "The name changed to “Coastal 2.md”. Save again to use it.")
        XCTAssertFalse(FileManager.default.fileExists(atPath: trips.appendingPathComponent("Coastal 2.md").path))
        store.locate(draft, at: NoteLocation(library))
        await draft.probe?.value

        // Disconnected library vs replaced folder vs removed library.
        store.offlineLibraryIDs.insert(library.id)
        XCTAssertEqual(draft.accessError, "We can’t reach this folder. Choose another folder or reconnect the library.")
        XCTAssertTrue(store.canReconnectDraftLibrary(draft))

        store.offlineLibraryIDs.remove(library.id)
        await draft.probe?.value
        store.locate(draft, at: NoteLocation(library, "Trips"))
        await draft.probe?.value
        try FileManager.default.moveItem(at: trips, to: root.appendingPathComponent("MovedTrips"))
        try FileManager.default.createDirectory(at: trips, withIntermediateDirectories: false)
        store.locate(draft, at: NoteLocation(library, "Trips"), explicit: false)
        await draft.probe?.value
        XCTAssertEqual(draft.accessError, "This folder changed. Check where to save your note and choose the folder again.")
        XCTAssertFalse(store.canReconnectDraftLibrary(draft))

        store.libraries = []
        XCTAssertEqual(draft.accessError, "Choose a folder for this note.")
        XCTAssertFalse(store.canReconnectDraftLibrary(draft))

        // Unavailable review storage blocks save with clear guidance while keeping draft open.
        let blockedState = base.appendingPathComponent("BlockedReview/state.json")
        let blockedPersistence = PersistenceStore(fileURL: blockedState)
        let review = try ReviewInboxStore(storageDirectoryURL: blockedPersistence.reviewStorageDirectoryURL)
        try FileManager.default.createDirectory(at: review.storageDirectoryURL, withIntermediateDirectories: true)
        try Data("invalid review data".utf8).write(to: review.stateFileURL)
        let blockedStore = AppStore(persistence: blockedPersistence, autoLaunchRestore: false)
        defer { blockedStore.shutdownMonitoring() }
        XCTAssertNil(blockedStore.reviewInboxStore)
        XCTAssertNotNil(blockedStore.reviewStoreErrorMessage)
        blockedStore.libraries = [library]
        blockedStore.resumeTestDraft(at: .library(library.id))
        let blockedDraft = try XCTUnwrap(blockedStore.noteDrafts.active)
        await blockedDraft.probe?.value
        blockedDraft.buffer.text = "# Keep me"
        await blockedStore.saveNote(blockedDraft)
        XCTAssertEqual(
            blockedDraft.accessError,
            "Your note hasn’t been saved. We couldn’t check for earlier reviews under this name. Try saving again once reviews are available."
        )
        XCTAssertEqual(blockedDraft.buffer.text, "# Keep me")
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("Keep me.md").path))
    }

    func testDraftRecoveryNoticesDetailsAndCleanupOnceOnly() async throws {
        _ = try fixture()
        let fm = FileManager.default

        // Corrupt recovery preserves original file with verified revealURL and selectable path.
        let corruptState = base.appendingPathComponent("Corrupt/state.json")
        try fm.createDirectory(at: corruptState.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("corrupt".utf8).write(to: corruptState.appendingPathExtension("notes"))
        let corruptDrafts = NoteDrafts(state: corruptState)
        let preservedNotice = try XCTUnwrap(corruptDrafts.launchNotice)
        XCTAssertEqual(preservedNotice.message, "We couldn’t reopen your unsaved notes. We kept the original file.")
        let revealURL = try XCTUnwrap(preservedNotice.revealURL)
        XCTAssertEqual(preservedNotice.detailPath, revealURL.path)
        XCTAssertTrue(NoteDrafts.isVerifiedRegularFile(revealURL))

        // Blocked access offers no Show in Finder, keeps detail path, and survives draft switching.
        let blockedState = base.appendingPathComponent("Blocked/state.json")
        let blockedNotes = blockedState.appendingPathExtension("notes")
        try fm.createDirectory(at: blockedNotes, withIntermediateDirectories: true)
        let blockedDrafts = NoteDrafts(state: blockedState)
        let blockedNotice = try XCTUnwrap(blockedDrafts.launchNotice)
        XCTAssertNil(blockedNotice.revealURL)
        XCTAssertEqual(blockedNotice.detailPath, blockedNotes.path)
        XCTAssertEqual(
            blockedDrafts.recoveryError,
            "We can’t keep a copy of your unsaved notes. Save each note or copy its text before quitting."
        )
        XCTAssertEqual(blockedDrafts.recoveryDetailPath, blockedNotes.path)
        let first = NoteDraft(NoteBuffer(id: UUID(), text: "First"))
        first.owner = blockedDrafts
        blockedDrafts.items = [first]
        blockedDrafts.active = first
        blockedDrafts.park()
        XCTAssertFalse(blockedDrafts.flush())
        XCTAssertEqual(
            blockedDrafts.recoveryError,
            "We can’t keep a copy of your unsaved notes. Save each note or copy its text before quitting."
        )
        await blockedDrafts.retryRecovery()
        XCTAssertTrue(fm.fileExists(atPath: blockedNotes.path))
        XCTAssertEqual(
            blockedDrafts.recoveryError,
            "We can’t keep a copy of your unsaved notes. Save each note or copy its text before quitting."
        )

        // Normal write failure and once-only cleanup warning after discard.
        let writeState = base.appendingPathComponent("WriteFail/state.json")
        try fm.createDirectory(at: writeState.deletingLastPathComponent(), withIntermediateDirectories: true)
        let writeDrafts = NoteDrafts(state: writeState)
        let item = NoteDraft(NoteBuffer(id: UUID(), text: "Pending"))
        item.owner = writeDrafts
        writeDrafts.items = [item]
        XCTAssertTrue(writeDrafts.flush())
        let writeNotes = writeState.appendingPathExtension("notes")
        try fm.removeItem(at: writeNotes)
        try fm.createDirectory(at: writeNotes, withIntermediateDirectories: false)
        item.buffer.text = "Edited"
        XCTAssertFalse(writeDrafts.flush())
        XCTAssertEqual(
            writeDrafts.recoveryError,
            "We couldn’t keep a copy of your latest edits. Save your notes or choose Retry before quitting."
        )
        writeDrafts.items.removeAll()
        XCTAssertTrue(writeDrafts.flush())
        XCTAssertEqual(
            writeDrafts.launchNotice?.message,
            "We couldn’t remove an old recovery copy. You might see it again the next time you open Neon Ink, even if you saved or discarded it."
        )
        writeDrafts.launchNotice = nil
        writeDrafts.schedule()
        XCTAssertTrue(writeDrafts.flush())
        XCTAssertNil(writeDrafts.launchNotice)
    }

    func testFolderAndNoteValidationExclusionAndContentsSummaryMessages() async throws {
        var library = try fixture()
        library.exclusions += ["Trips/Private/**", "Other.md"]
        let fm = FileManager.default
        let trips = root.appendingPathComponent("Trips")
        let privateDir = trips.appendingPathComponent("Private")
        try fm.createDirectory(at: privateDir, withIntermediateDirectories: true)
        let store = AppStore(persistence: PersistenceStore(fileURL: state), autoLaunchRestore: false)
        defer { store.shutdownMonitoring() }
        store.libraries = [library]

        // F01: long accented and emoji folder/note names and too-long parent path.
        store.beginCreation(.folder, at: .folder(libraryID: library.id, relativePath: "Trips"))
        let folder = try XCTUnwrap(store.creation)
        folder.name = String(repeating: "é🏔️", count: 40)
        XCTAssertEqual(folder.error, "That name is too long. Try a shorter one.")
        XCTAssertEqual(
            LibraryCreationMessage.invalidPath(
                name: String(repeating: "é🏔️", count: 40),
                directory: "Trips",
                kind: .note
            ),
            "That file name is too long. Try a shorter one."
        )
        XCTAssertEqual(
            LibraryCreationMessage.invalidPath(
                name: "Short",
                directory: "Trips/" + String(repeating: "a", count: 260),
                kind: .folder
            ),
            "This folder path is too long. Cancel, then create the folder closer to the top of the library."
        )
        XCTAssertEqual(
            LibraryCreationMessage.invalidPath(
                name: "Short",
                directory: Array(repeating: "Trips", count: 64).joined(separator: "/"),
                kind: .note
            ),
            "This folder path is too long. Choose a folder closer to the top of the library."
        )

        // F04: leading dot vs excluded name vs skipped parent folder.
        folder.name = ".Trips"
        XCTAssertEqual(folder.error, "Leave off the period at the start.")
        folder.name = "vendor"
        XCTAssertNil(folder.error)
        await store.submitCreation()
        XCTAssertEqual(folder.error, "Neon Ink skips folders with this name. Try another name.")
        XCTAssertEqual(folder.name, "vendor")
        XCTAssertEqual(
            LibraryCreationMessage.excludedPath(directory: "Trips", library: library, kind: .note).message,
            "Neon Ink skips files with this name. Try another name."
        )
        XCTAssertEqual(
            LibraryCreationMessage.excludedPath(directory: "Trips/Private", library: library, kind: .folder).message,
            "Neon Ink skips this folder. Choose another one."
        )
        XCTAssertEqual(
            LibraryCreationMessage.excludedPath(directory: "Trips/Private", library: library, kind: .note).message,
            "Neon Ink skips this folder. Choose another one."
        )

        // F05: library changed while naming a folder.
        store.libraries[0].exclusions.append("Extra")
        XCTAssertEqual(folder.error, "This library changed. Cancel, then choose New Folder again where you want it.")
        store.cancelFolderCreation()

        // F03: duplicate folder keeps familiar message.
        let live = try XCTUnwrap(store.libraries.first)
        store.beginCreation(.folder, at: .library(live.id))
        let duplicate = try XCTUnwrap(store.creation)
        duplicate.name = "Trips"
        await store.submitCreation()
        XCTAssertEqual(duplicate.error, "That name is taken. Choose another name.")
        store.cancelFolderCreation()

        // F06, N17 & N19: read-only parent guidance for folders, probes, and notes.
        let readOnly = root.appendingPathComponent("Locked")
        try fm.createDirectory(at: readOnly, withIntermediateDirectories: false)
        store.resumeTestDraft(at: .folder(libraryID: live.id, relativePath: "Locked"))
        let lockedNote = try XCTUnwrap(store.noteDrafts.active)
        await lockedNote.probe?.value
        lockedNote.buffer.text = "# Locked note"
        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: readOnly.path)
        defer { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: readOnly.path) }
        if !fm.isWritableFile(atPath: readOnly.path) {
            await store.saveNote(lockedNote)
            XCTAssertEqual(lockedNote.accessError, "We couldn’t save this note. Check that you can add files to this folder in Finder.")
            XCTAssertEqual(lockedNote.buffer.text, "# Locked note")

            store.locate(lockedNote, at: NoteLocation(live, "Locked"))
            await lockedNote.probe?.value
            XCTAssertEqual(
                lockedNote.accessError,
                "We can’t reach this folder. Check that you can add files to it in Finder, or choose another folder."
            )
            XCTAssertFalse(store.canReconnectDraftLibrary(lockedNote))

            store.beginCreation(.folder, at: .folder(libraryID: live.id, relativePath: "Locked"))
            let lockedFolder = try XCTUnwrap(store.creation)
            lockedFolder.name = "Sub"
            await store.submitCreation()
            XCTAssertEqual(lockedFolder.error, "We couldn’t create this folder. Check that you can add files here in Finder.")
            store.cancelFolderCreation()
        }
        store.returnFromDraft()

        // F07: FolderContentsView summary strings.
        XCTAssertNil(FolderContentsView.summaryText(count: 0))
        XCTAssertEqual(FolderContentsView.summaryText(count: 1), "1 other file here")
        XCTAssertEqual(FolderContentsView.summaryText(count: 4), "4 other files here")
        XCTAssertEqual(FolderContentsView.summaryText(count: nil), "For a full list, check Finder.")
    }
}
