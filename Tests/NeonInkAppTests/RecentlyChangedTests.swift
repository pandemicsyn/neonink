import Foundation
@testable import NeonInk
@testable import NeonInkCore
import XCTest

private actor RecentlyChangedAsyncBuildGate: TestRequestGate {
    struct Request: Sendable {
        let inputs: [RecentlyChangedLibraryInput]
    }

    private var requests: [Request] = []
    private var continuations: [Int: CheckedContinuation<RecentlyChangedSnapshot?, Never>] = [:]
    private var closed = false

    func enqueue(inputs: [RecentlyChangedLibraryInput]) async -> RecentlyChangedSnapshot? {
        guard !closed else { return nil }
        let requestIndex = requests.count
        requests.append(Request(inputs: inputs))
        return await withCheckedContinuation { continuation in
            continuations[requestIndex] = continuation
        }
    }

    func requestCount() -> Int {
        requests.count
    }

    func inputs(at index: Int) -> [RecentlyChangedLibraryInput] {
        requests[index].inputs
    }

    func finish(index: Int, with snapshot: RecentlyChangedSnapshot?) {
        guard let continuation = continuations.removeValue(forKey: index) else { return }
        continuation.resume(returning: snapshot)
    }

    func finishBuilt(index: Int) {
        let built = RecentlyChangedPresentation.buildSnapshot(from: requests[index].inputs)
        finish(index: index, with: built)
    }

    func close() {
        closed = true
        for continuation in continuations.values { continuation.resume(returning: nil) }
        continuations.removeAll()
    }
}

@MainActor
final class RecentlyChangedTests: XCTestCase, BoolWaitUntilTestSupport {
    @discardableResult
    private func writeUTF8(
        _ text: String,
        to relativePath: String,
        in root: URL,
        modifiedAt: Date
    ) throws -> URL {
        let url = try writeUTF8(text, to: relativePath, in: root)
        try FileManager.default.setAttributes([.modificationDate: modifiedAt], ofItemAtPath: url.path)
        return url
    }

    private func makeStore(
        appSupportDir: URL,
        libraries: [LibraryRecord] = []
    ) throws -> (store: AppStore, persistence: PersistenceStore, reviewStore: ReviewInboxStore) {
        let persistence = PersistenceStore(fileURL: appSupportDir.appendingPathComponent("state.json"))
        if !libraries.isEmpty {
            try persistence.save(
                AppStateSnapshot(
                    libraries: libraries,
                    selectedSidebar: .allLibraries,
                    currentDocument: nil,
                    appearance: .default
                )
            )
        }
        let reviewStore = try ReviewInboxStore(storageDirectoryURL: persistence.reviewStorageDirectoryURL)
        let store = AppStore(
            persistence: persistence,
            changeMonitor: LibraryChangeMonitor(),
            reviewInboxStore: reviewStore,
            autoLaunchRestore: false
        )
        return (store, persistence, reviewStore)
    }

    func testActivityRefreshWithoutNotificationGroupsByAgentAndSessionAcrossLibraries() async throws {
        let root = try makeTempDirectory(prefix: "ChangesHistory")
        defer { try? FileManager.default.removeItem(at: root) }
        let libraries = try ["Notes", "Project"].map { name in
            let folder = root.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data(name.utf8).write(to: folder.appendingPathComponent("note.md"))
            return LibraryRecord(displayName: name, rootPath: folder.path)
        }
        let (store, persistence, _) = try makeStore(appSupportDir: root.appendingPathComponent("State"), libraries: libraries)
        defer { store.shutdownMonitoring() }
        for library in libraries {
            let snapshot = try await scanSnapshot(for: library)
            await store.applySuccessfulSnapshot(snapshot, reconciliation: nil, isInitialBaseline: true)
        }
        store.selectRecentlyChanged()
        XCTAssertEqual(store.recentFeed.count, 2)
        let file = AgentEditStore(stateURL: persistence.fileURL).fileURL
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        func edit(_ index: Int, _ agent: String, _ session: String?) throws -> AgentEdit {
            let id = DocumentID(libraryID: libraries[index].id, relativePath: "note.md")
            let revision = try XCTUnwrap(store.latestSnapshotsByLibrary[id.libraryID]?.documents[id]?.revision)
            return AgentEdit(id: UUID(), libraryID: id.libraryID, path: id.relativePath, operation: .update,
                             previousRevision: nil, resultingRevision: revision, timestamp: Date(),
                             metadata: .init(agent: agent, session: session.flatMap { .init(provider: "example", id: $0) }))
        }
        let records = try [edit(0, "A", nil), edit(0, "A", nil), edit(0, "B", "one"), edit(0, "A", "one"), edit(1, "A", "one")]
        // A separate process replaces activity.json without posting to this NotificationCenter.
        try JSONEncoder().encode(records).write(to: file, options: .atomic)
        await store.applySuccessfulSnapshot(try scanSnapshot(for: libraries[0]), reconciliation: nil, isInitialBaseline: false)
        let loaded = await waitUntil { store.recentFeed.count == 4 }
        XCTAssertTrue(loaded)
        XCTAssertEqual(store.recentFeed.filter { $0.files.isEmpty }.count, 2)
        XCTAssertEqual(store.recentFeed.first { $0.agentName == "B" }?.files.count, 1)
        let group = try XCTUnwrap(store.recentFeed.first { $0.files.count == 2 })
        XCTAssertEqual(group.agentName, "A")
        XCTAssertTrue(group.files.allSatisfy(\.available))
        XCTAssertEqual(Set(store.recentFeed.map(\.id)).count, 4)
        store.recentChanges.scope = .library(libraries[1].id)
        XCTAssertEqual(store.recentFeed.map(\.files.count), [1])
        store.offlineLibraryIDs.insert(libraries[1].id)
        store.invalidateRecentlyChangedItems(purgeStaleCache: true)
        XCTAssertTrue(store.recentFeed.isEmpty)
        store.removeLibrary(id: libraries[1].id)
        await store.lastRemoveLibraryTask?.value
        let removed = await waitUntil { store.recentFeed.first { $0.agentName == "A" && !$0.files.isEmpty }?.files.count == 1 }
        XCTAssertTrue(removed)
        XCTAssertFalse(store.canOpenChange(try XCTUnwrap(group.files.first { $0.documentID.libraryID == libraries[1].id })))
    }

    func testEqualKeyEditsKeepInputOrder() {
        var first = RecentlyChangedRowItem(documentID: .init(libraryID: UUID(), relativePath: "Plan.md"),
                                           title: "Plan", libraryName: "Notes", modifiedAt: Date(timeIntervalSince1970: 1))
        first.editID = UUID()
        var second = first
        second.editID = UUID()
        for edits in [[first, second], [second, first]] {
            XCTAssertEqual(RecentlyChangedPresentation.buildSnapshot(from: [], agentRows: edits).allItems, edits)
        }
    }

    func testOfflineSessionsAreHiddenFromKeyboardAndVoiceOver() {
        let library = LibraryRecord(displayName: "Notes", rootPath: "/tmp/Notes")
        let rows = sessionRows([(library, "Plan.md", "a", "Check dates", .update)],
                               libraries: [library], offline: [library.id]).allItems
        XCTAssertEqual(rows.first?.sessionTitle(library: { $0.libraryName }), "Check dates")
        let state = RecentlyChangedPresentation.emptyState(
            libraries: [.init(id: library.id, displayName: "Notes", isOffline: true)],
            scope: .allLibraries, visibleItems: rows, scanningLibraryIDs: []
        )
        XCTAssertEqual(state, .allLibrariesOffline)
        XCTAssertTrue(RecentlyChangedView.visibleRows(rows, emptyState: state).isEmpty)
        XCTAssertEqual(RecentlyChangedView.visibleRows(rows, emptyState: nil), rows)
    }

    // MARK: - Telling sessions apart

    private func sessionRows(
        _ edits: [(library: LibraryRecord, path: String, session: String, title: String?, operation: AgentEdit.Operation)],
        libraries: [LibraryRecord], snapshots: [UUID: LibrarySnapshot] = [:], offline: Set<UUID> = []
    ) -> RecentlyChangedSnapshot {
        // One agent and one minute for every edit, oldest first.
        let start = Date(timeIntervalSince1970: 1_760_000_000)
        let records = edits.enumerated().map { index, edit in
            AgentEdit(id: UUID(), libraryID: edit.library.id, path: edit.path, operation: edit.operation, previousRevision: nil,
                      resultingRevision: "revision", timestamp: start.addingTimeInterval(Double(index)),
                      metadata: .init(title: edit.title, agent: "Codex", session: .init(provider: "example", id: edit.session)))
        }
        return RecentlyChangedPresentation.buildSnapshot(from: [], agentRows: RecentlyChangedPresentation.agentRows(
            records, names: Dictionary(uniqueKeysWithValues: libraries.map { ($0.id, $0.displayName) }), snapshots: snapshots, offline: offline
        ))
    }

    func testSessionsWithTheSameAgentMinuteAndCountNameTheirWorkAndLibrary() throws {
        let proofs = LibraryRecord(displayName: "Proofs", rootPath: "/tmp/Proofs")
        let sheets = LibraryRecord(displayName: "Contact Sheets", rootPath: "/tmp/Contact Sheets")
        let trip = LibraryRecord(displayName: "Trip", rootPath: "/tmp/Trip")
        let name: (RecentlyChangedRowItem) -> String = { $0.libraryName }

        let titled = sessionRows([
            (proofs, "Print 1.md", "a", "Check print proofs", .update),
            (sheets, "Roll 1.md", "b", "Label the contact sheets", .update)
        ], libraries: [proofs, sheets]).allItems
        XCTAssertEqual(titled.map { $0.sessionTitle(library: name) }, ["Label the contact sheets", "Check print proofs"])
        XCTAssertEqual(titled.map { $0.sessionDetail(library: name) }, ["Codex · Contact Sheets · 1\u{a0}file", "Codex · Proofs · 1\u{a0}file"])
        XCTAssertEqual(titled.first?.summary(library: name), "Label the contact sheets, Codex · Contact Sheets · 1\u{a0}file")

        // Without a title, say what happened and in which folder.
        let untitled = sessionRows([
            (proofs, "Prints/A/1.md", "a", nil, .create), (proofs, "Prints/B/2.md", "a", nil, .create),
            (sheets, "Rolls/1.md", "b", nil, .update), (sheets, "Rolls/2.md", "b", nil, .update),
            (trip, "a.md", "c", nil, .create), (trip, "Drafts/b.md", "c", nil, .update),
            (trip, "Drafts/c.md", "d", nil, .update)
        ], libraries: [proofs, sheets, trip]).allItems
        XCTAssertEqual(untitled.map { $0.sessionTitle(library: name) },
                       ["Updated c.md in Drafts", "Changed files in Trip", "Updated files in Rolls", "Created files in Prints"])

        // An earlier title still names the work, and a file created then edited was created.
        let refined = try XCTUnwrap(sessionRows([
            (proofs, "Prints/1.md", "a", "First pass", .create), (proofs, "Prints/1.md", "a", nil, .update)
        ], libraries: [proofs]).allItems.first)
        XCTAssertEqual(refined.sessionTitle(library: name), "First pass")
        XCTAssertEqual(refined.files.first?.operation, .create)
        XCTAssertEqual(refined.files.first?.editCount, 2)

        // Several libraries stay named, and one library’s list describes only its own files.
        let several = sessionRows([
            (proofs, "1.md", "a", "Proof work", .update), (sheets, "2.md", "a", nil, .update), (trip, "3.md", "a", nil, .update)
        ], libraries: [proofs, sheets, trip])
        let shared = try XCTUnwrap(several.allItems.first)
        XCTAssertEqual(shared.sessionDetail(library: name), "Codex · Trip and 2 more libraries · 3\u{a0}files")
        XCTAssertEqual(shared.sessionLibraries(library: name), ["Trip", "Contact Sheets", "Proofs"])
        let scoped = try XCTUnwrap(several.itemsByLibraryID[sheets.id]?.first)
        XCTAssertEqual(scoped.sessionTitle(library: name), "Updated 2.md in Contact Sheets")
        XCTAssertEqual(scoped.sessionDetail(library: name), "Codex · Contact Sheets · 1\u{a0}file")
    }

    func testUnavailableFilesSayOnlyWhatIsKnown() async throws {
        let root = try makeTempDirectory(prefix: "ChangesAvailability")
        defer { try? FileManager.default.removeItem(at: root) }
        let connected = LibraryRecord(displayName: "Proofs", rootPath: root.path)
        let other = LibraryRecord(displayName: "Studio", rootPath: "/tmp/Studio")
        _ = try writeUTF8("# Print\n", to: "Moved/Print 1.md", in: root, modifiedAt: Date())
        var snapshot = try await scanSnapshot(for: connected)
        snapshot.pendingPaths["Cloud.md"] = .init()
        func availability(_ library: LibraryRecord, _ path: String, offline: Set<UUID> = []) -> ChangeAvailability? {
            sessionRows([(library, path, "a", nil, .update)], libraries: [connected, other],
                        snapshots: [connected.id: snapshot], offline: offline).allItems.first?.files.first?.availability
        }
        XCTAssertEqual(availability(connected, "Moved/Print 1.md"), .superseded)
        XCTAssertEqual(availability(connected, "Print 1.md"), .missing, "A file with the same name elsewhere is not the same file")
        XCTAssertEqual(availability(other, "Print 1.md"), .checking, "An unscanned library may still have the file")
        XCTAssertEqual(availability(other, "Print 1.md", offline: [other.id]), .offline)
        XCTAssertEqual(availability(connected, "Cloud.md"), .unread, "A file waiting for its contents hasn’t moved")
        snapshot.unlistedFolders = ["Private"]
        XCTAssertEqual(availability(connected, "Private/Rolls/1.md"), .unread, "A folder that can’t be listed may still have the file")
        XCTAssertEqual(availability(connected, "Private Notes/1.md"), .missing)
        snapshot.unlistedFolders = [""]
        XCTAssertEqual(availability(connected, "Print 1.md"), .unread)
        XCTAssertEqual(ChangeAvailability.missing.status, "Unavailable at this path")
        XCTAssertEqual(ChangeAvailability.offline.status, "Library offline")
        XCTAssertNil(ChangeAvailability.current.status)
    }

    func testSessionStaysReadableWhileOneLibraryIsOfflineThenOpensAgain() async throws {
        let root = try makeTempDirectory(prefix: "ChangesOffline")
        defer { try? FileManager.default.removeItem(at: root) }
        let libraries = try ["Proofs", "Studio"].map { name in
            let folder = root.appendingPathComponent(name, isDirectory: true)
            _ = try writeUTF8("# \(name)\n", to: "note.md", in: folder, modifiedAt: Date())
            return LibraryRecord(displayName: name, rootPath: folder.path)
        }
        let (store, _, _) = try makeStore(appSupportDir: root.appendingPathComponent("State"), libraries: libraries)
        defer { store.shutdownMonitoring() }
        var edits: [AgentEdit] = []
        for library in libraries {
            let snapshot = try await scanSnapshot(for: library)
            await store.applySuccessfulSnapshot(snapshot, reconciliation: nil, isInitialBaseline: true)
            let document = try XCTUnwrap(snapshot.documents[DocumentID(libraryID: library.id, relativePath: "note.md")])
            edits.append(AgentEdit(id: UUID(), libraryID: library.id, path: "note.md", operation: .update, previousRevision: nil,
                                   resultingRevision: document.revision, timestamp: Date(),
                                   metadata: .init(title: "Check prints", agent: "Codex", session: .init(provider: "example", id: "a"))))
        }
        store.recentChanges.readHistory = { [edits] _ in edits }
        store.selectRecentlyChanged()
        func files() -> [RecentlyChangedRowItem] { store.recentFeed.first { !$0.files.isEmpty }?.files ?? [] }
        let loaded = await waitUntil { files().count == 2 && files().allSatisfy(\.available) }
        XCTAssertTrue(loaded)

        let studio = libraries[1].id
        store.offlineLibraryIDs.insert(studio)
        store.invalidateRecentlyChangedItems(purgeStaleCache: true)
        let offline = await waitUntil { files().first { $0.documentID.libraryID == studio }?.availability == .offline }
        XCTAssertTrue(offline)
        XCTAssertEqual(files().count, 2)
        XCTAssertEqual(files().filter(\.available).map(\.documentID.libraryID), [libraries[0].id])
        let unreachable = try XCTUnwrap(files().first { $0.documentID.libraryID == studio })
        XCTAssertFalse(store.canOpenChange(unreachable))
        XCTAssertFalse(store.canCompareChange(unreachable))
        store.recentChanges.scope = .library(studio)
        XCTAssertTrue(store.recentFeed.isEmpty)
        store.recentChanges.scope = .allLibraries

        // With nothing connected, reconnecting comes before old history.
        XCTAssertEqual(RecentlyChangedPresentation.emptyState(
            libraries: libraries.map { .init(library: $0, isOffline: true) }, scope: .allLibraries,
            visibleItems: store.recentFeed, scanningLibraryIDs: []
        ), .allLibrariesOffline)

        let returned = try await scanSnapshot(for: libraries[1])
        await store.applySuccessfulSnapshot(returned, reconciliation: nil, isInitialBaseline: false)
        let restored = await waitUntil { files().count == 2 && files().allSatisfy(\.available) }
        XCTAssertTrue(restored)
    }

    func testOpeningASupersededEditSelectsTheNewerVersionInsideItsSession() async throws {
        let root = try makeTempDirectory(prefix: "ChangesNewer")
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("Rolls", isDirectory: true)
        _ = try writeUTF8("# Roll\n", to: "Roll 100.md", in: folder, modifiedAt: Date())
        let library = LibraryRecord(displayName: "Rolls", rootPath: folder.path)
        let (store, _, _) = try makeStore(appSupportDir: root.appendingPathComponent("State"), libraries: [library])
        defer { store.shutdownMonitoring() }
        let snapshot = try await scanSnapshot(for: library)
        await store.applySuccessfulSnapshot(snapshot, reconciliation: nil, isInitialBaseline: true)
        let id = DocumentID(libraryID: library.id, relativePath: "Roll 100.md")
        let revision = try XCTUnwrap(snapshot.documents[id]?.revision)
        let edits = [("older", "earlier"), ("newer", revision)].enumerated().map { index, edit in
            AgentEdit(id: UUID(), libraryID: library.id, path: id.relativePath, operation: .update, previousRevision: nil,
                      resultingRevision: edit.1, timestamp: Date().addingTimeInterval(Double(index)),
                      metadata: .init(agent: "Codex", session: .init(provider: "example", id: edit.0)))
        }
        store.recentChanges.readHistory = { _ in edits }
        store.selectRecentlyChanged()
        let loaded = await waitUntil { store.recentFeed.count == 2 }
        XCTAssertTrue(loaded)
        let older = try XCTUnwrap(store.recentFeed.compactMap { $0.files.first }.first(where: \.superseded))
        XCTAssertFalse(store.canCompareChange(older))
        store.openRecentlyChangedItem(older)
        XCTAssertEqual(store.recentFeed.count, 3, "Only the newer version’s session expands")
        func selectedRow(line: UInt = #line) throws -> RecentlyChangedRowItem {
            let cursor = store.recentCursor
            return try XCTUnwrap(cursor.rows.indices.contains(cursor.index) ? cursor.rows[cursor.index] : nil, line: line)
        }
        let selected = try selectedRow()
        XCTAssertEqual(selected.editID, edits[1].id)
        XCTAssertTrue(selected.available)
        await store.loadTask?.value
        XCTAssertEqual(store.currentDocumentID, id)

        // After a direct save the newer version is the file’s own row, with no agent’s name on it.
        _ = try writeUTF8("# Edited by hand\n", to: "Roll 100.md", in: folder, modifiedAt: Date().addingTimeInterval(5))
        let edited = try await scanSnapshot(for: library)
        await store.applySuccessfulSnapshot(edited, reconciliation: nil, isInitialBaseline: false)
        let direct = await waitUntil { store.recentFeed.contains { $0.files.isEmpty && $0.editID == nil } }
        XCTAssertTrue(direct)
        XCTAssertFalse(store.canCompareChange(selected), "A row built before the save never compares the newer version")
        store.recentCursor.index = 0
        store.openRecentlyChangedItem(try XCTUnwrap(store.recentFeed.first { $0.files.isEmpty && $0.editID == edits[1].id }))
        let current = try selectedRow()
        XCTAssertEqual(current.documentID, id)
        XCTAssertNil(current.editID)
        XCTAssertNil(current.agentName)
    }

    func testDirectSaveRestoringAgentBytesKeepsItsOwnRow() async throws {
        let root = try makeTempDirectory(prefix: "ChangesRestored")
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("Notes", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("report.html")
        try Data("Start".utf8).write(to: file)
        let library = LibraryRecord(displayName: "Notes", rootPath: folder.path)
        let (store, persistence, _) = try makeStore(appSupportDir: root.appendingPathComponent("State"), libraries: [library])
        defer { store.shutdownMonitoring() }
        XCTAssertTrue(store.setMCPAccessLevel(.readWrite, for: library.id))
        let activity = AgentEditStore(stateURL: persistence.fileURL)
        let id = DocumentID(libraryID: library.id, relativePath: "report.html")

        func agentSave(_ content: String) throws {
            let authorized = try store.mcpAccessStore.authorizeWrite(libraryID: library.id)
            let revision = try DocumentRevisionHasher.sha256Hex(data: Data(contentsOf: file))
            let result = try MCPWriteService.apply(
                library: authorized, path: "report.html", expectedRevision: revision, content: content, sectionID: nil,
                preview: false, stateURL: persistence.fileURL, resolveSection: MCPReadService.sectionRange,
                reauthorize: { authorized }
            )
            try activity.append(result, in: authorized, metadata: .init(agent: "A"))
        }
        func rows() async throws -> [RecentlyChangedRowItem] {
            let snapshot = try await scanSnapshot(for: library)
            return try RecentlyChangedPresentation.buildSnapshot(
                from: [.init(libraryID: library.id, displayName: "Notes", items: snapshot.documents.values.map(\.item))],
                agentRows: RecentlyChangedPresentation.agentRows(
                    activity.records(), names: [library.id: "Notes"], snapshots: [library.id: snapshot]
                )
            ).allItems
        }
        func assertAgentRowIsCurrent(_ message: String) async throws {
            let current = try await rows()
            XCTAssertEqual(current.map(\.agentName), ["A"], message)
            XCTAssertEqual(current.first?.available, true, message)
        }
        func assertDirectRow(_ message: String) async throws {
            let current = try await rows()
            XCTAssertEqual(current.count, 2, message)
            XCTAssertEqual(current.first { $0.agentName == nil }?.documentID, id, message)
            XCTAssertEqual(current.first { $0.agentName == "A" }?.superseded, true, message)
        }

        // Metadata changes and moves aren't new saves.
        try agentSave("Agent")
        try await assertAgentRowIsCurrent("after saving")
        let recorded = try XCTUnwrap(activity.records().last)
        // Only usable write counters can distinguish identical bytes with restored dates.
        if DocumentFileStat.verifiable(at: file) != nil {
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_700_000_000)], ofItemAtPath: file.path)
            try FileManager.default.moveItem(at: file, to: folder.appendingPathComponent("moved.html"))
            try FileManager.default.moveItem(at: folder.appendingPathComponent("moved.html"), to: file)
            try await assertAgentRowIsCurrent("after a touch and a move")

            // Edit in place, then restore the same bytes and date.
            let saved = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date)
            for text in ["Reader", "Agent"] {
                let handle = try FileHandle(forWritingTo: file)
                try handle.truncate(atOffset: 0)
                try handle.write(contentsOf: Data(text.utf8))
                try handle.close()
            }
            try FileManager.default.setAttributes([.modificationDate: saved], ofItemAtPath: file.path)
            try await assertDirectRow("after an in-place restore")

            // Most editors replace the file.
            try Data("Reader".utf8).write(to: file, options: .atomic)
            try agentSave("Agent")
            try Data("Agent".utf8).write(to: file, options: .atomic)
            let replaced = try await rows()
            XCTAssertEqual(replaced.filter { $0.agentName == nil }.count, 1)
            XCTAssertFalse(replaced.contains { $0.agentName != nil && $0.available })
        }

        let snapshot = try await scanSnapshot(for: library)
        var document = try XCTUnwrap(snapshot.documents[id])
        let number = try XCTUnwrap(document.filesystemIdentity).fileNumber
        func version(_ generation: UInt32?, seconds: Int = 0) -> DocumentFileVersion {
            .init(modifiedSeconds: 1_700_000_000 + seconds, modifiedNanoseconds: 0, inodeGeneration: 0, writeGeneration: generation)
        }
        var edit = recorded
        document.isUbiquitous = false
        document.fileVersion = version(1)
        edit.savedFile = .init(fileNumber: number, version: version(1))
        XCTAssertFalse(edit.wasSavedOver(by: document))
        edit.savedFile = .init(fileNumber: number ^ 1, version: version(1))
        XCTAssertTrue(edit.wasSavedOver(by: document))
        // Downloading an iCloud file again can change its identity but keep its date.
        document.isUbiquitous = true
        XCTAssertFalse(edit.wasSavedOver(by: document))

        document.isUbiquitous = false
        for generation in [nil, UInt32(0)] {
            document.fileVersion = version(generation)
            for (seconds, savedOver) in [(0, false), (-1, false), (-10, true)] {
                edit.savedFile = .init(fileNumber: number ^ 1, version: version(generation, seconds: seconds))
                XCTAssertEqual(edit.wasSavedOver(by: document), savedOver, "\(seconds)")
            }
        }

        let old = try XCTUnwrap(activity.records().last)
        let earlier = AgentEdit(id: old.id, libraryID: old.libraryID, path: old.path, operation: old.operation,
                                previousRevision: old.previousRevision, resultingRevision: old.resultingRevision,
                                timestamp: old.timestamp, metadata: old.metadata)
        try JSONEncoder().encode([earlier]).write(to: activity.fileURL, options: .atomic)
        try await assertAgentRowIsCurrent("without evidence")
    }

    func testReplacedFolderEditsCannotReturnFromAnEarlierRead() async throws {
        let root = try makeTempDirectory(prefix: "ChangesReplacement")
        defer { try? FileManager.default.removeItem(at: root) }
        let libraries = try ["Replaced", "Kept"].map { name in
            let folder = root.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data(name.utf8).write(to: folder.appendingPathComponent("note.md"))
            return LibraryRecord(displayName: name, rootPath: folder.path)
        }
        let (store, _, _) = try makeStore(appSupportDir: root.appendingPathComponent("State"), libraries: libraries)
        defer { store.shutdownMonitoring() }
        var old: [AgentEdit] = []
        for library in libraries {
            let snapshot = try await scanSnapshot(for: library)
            await store.applySuccessfulSnapshot(snapshot, reconciliation: nil, isInitialBaseline: true)
            let id = DocumentID(libraryID: library.id, relativePath: "note.md")
            try old.append(AgentEdit(id: UUID(), libraryID: library.id, path: id.relativePath, operation: .update, previousRevision: nil,
                                     resultingRevision: XCTUnwrap(snapshot.documents[id]?.revision), timestamp: Date(), metadata: .init(agent: "A")))
        }
        func labeled() -> Set<UUID> { Set(store.recentFeed.filter { $0.agentName != nil }.map(\.documentID.libraryID)) }
        let changes = store.recentChanges
        changes.readHistory = { [old] _ in old }
        store.selectRecentlyChanged()
        let loaded = await waitUntil { labeled() == Set(libraries.map(\.id)) }
        XCTAssertTrue(loaded)

        // Hold a read that already has the old edits, clear them, then let it finish.
        let (started, start) = AsyncStream<Void>.makeStream()
        let (gate, release) = AsyncStream<Void>.makeStream()
        let (finished, finish) = AsyncStream<Void>.makeStream()
        changes.readHistory = { [old] _ in
            start.yield()
            await Task.detached { for await _ in gate { break } }.value
            finish.yield()
            return old
        }
        changes.reloadHistory()
        for await _ in started { break }
        changes.readHistory = { [old] _ in [old[1]] }
        changes.forgetEdits(in: libraries[0].id)
        let forgotten = await waitUntil { store.recentFeed.count == 2 && labeled() == [libraries[1].id] }
        XCTAssertTrue(forgotten)
        release.yield()
        for await _ in finished { break }
        for _ in 0..<20 {
            try await Task.sleep(for: .milliseconds(5))
            XCTAssertEqual(labeled(), [libraries[1].id])
        }
    }

    // MARK: - 1. Pure Sorting, Deterministic Ties & Duplicate Filenames

    func testBuildItemsSortsNewestFirstAcrossLibrariesWithDeterministicTiesAndExcludesOffline() {
        let libAlpha = LibraryRecord(
            id: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!,
            displayName: "Alpha",
            rootPath: "/tmp/alpha"
        )
        let libBeta = LibraryRecord(
            id: UUID(uuidString: "00000000-0000-0000-0000-000000000002")!,
            displayName: "Beta",
            rootPath: "/tmp/beta"
        )
        let libOffline = LibraryRecord(
            id: UUID(uuidString: "00000000-0000-0000-0000-000000000003")!,
            displayName: "OfflineLib",
            rootPath: "/tmp/offline"
        )

        let tOld = Date(timeIntervalSince1970: 1_700_000_000)
        let tMid = Date(timeIntervalSince1970: 1_700_000_500)
        let tNew = Date(timeIntervalSince1970: 1_700_001_000)

        let docNewHTML = DocumentItem(
            id: DocumentID(libraryID: libBeta.id, relativePath: "reports/bench.html"),
            title: "Bench Report",
            fileName: "bench.html",
            relativePath: "reports/bench.html",
            directoryPath: "reports",
            format: .html,
            fileSize: 256,
            modifiedAt: tNew
        )
        let docTieBeta = DocumentItem(
            id: DocumentID(libraryID: libBeta.id, relativePath: "README.md"),
            title: "Beta README",
            fileName: "README.md",
            relativePath: "README.md",
            directoryPath: "",
            format: .markdown,
            fileSize: 128,
            modifiedAt: tMid
        )
        let docTieAlphaB = DocumentItem(
            id: DocumentID(libraryID: libAlpha.id, relativePath: "docs/z.md"),
            title: "Alpha Z",
            fileName: "z.md",
            relativePath: "docs/z.md",
            directoryPath: "docs",
            format: .markdown,
            fileSize: 128,
            modifiedAt: tMid
        )
        let docTieAlphaA = DocumentItem(
            id: DocumentID(libraryID: libAlpha.id, relativePath: "README.md"),
            title: "Alpha README",
            fileName: "README.md",
            relativePath: "README.md",
            directoryPath: "",
            format: .markdown,
            fileSize: 128,
            modifiedAt: tMid
        )
        let docOld = DocumentItem(
            id: DocumentID(libraryID: libAlpha.id, relativePath: "archive.md"),
            title: "Archive",
            fileName: "archive.md",
            relativePath: "archive.md",
            directoryPath: "",
            format: .markdown,
            fileSize: 64,
            modifiedAt: tOld
        )
        let docNilDate = DocumentItem(
            id: DocumentID(libraryID: libBeta.id, relativePath: "undated.md"),
            title: "Undated",
            fileName: "undated.md",
            relativePath: "undated.md",
            directoryPath: "",
            format: .markdown,
            fileSize: 64,
            modifiedAt: nil
        )
        let docOfflineNewest = DocumentItem(
            id: DocumentID(libraryID: libOffline.id, relativePath: "secret.md"),
            title: "Offline Doc",
            fileName: "secret.md",
            relativePath: "secret.md",
            directoryPath: "",
            format: .markdown,
            fileSize: 64,
            modifiedAt: Date(timeIntervalSince1970: 1_800_000_000)
        )

        let snapshot = RecentlyChangedPresentation.buildSnapshot(
            libraries: [libBeta, libOffline, libAlpha],
            documentsByLibrary: [
                libAlpha.id: [docOld, docTieAlphaB, docTieAlphaA],
                libBeta.id: [docNilDate, docTieBeta, docNewHTML],
                libOffline.id: [docOfflineNewest]
            ],
            offlineLibraryIDs: [libOffline.id]
        )
        let built = snapshot.allItems

        XCTAssertEqual(
            built.map(\.documentID),
            [
                docNewHTML.id,
                docTieAlphaB.id,
                docTieAlphaA.id,
                docTieBeta.id,
                docOld.id,
                docNilDate.id
            ],
            "Items must sort newest modifiedAt first, break ties by libraryName then case-insensitive relativePath (docs/z.md before README.md), put nil dates last, and omit offline libraries."
        )
        XCTAssertEqual(built.first?.format, .html)
        XCTAssertEqual(built.first?.libraryName, "Beta")
        XCTAssertEqual(built.first?.relativePath, "reports/bench.html")

        let options = [
            SearchLibraryOption(library: libAlpha, isOffline: false),
            SearchLibraryOption(library: libBeta, isOffline: false),
            SearchLibraryOption(library: libOffline, isOffline: true)
        ]
        XCTAssertEqual(snapshot.allDuplicateFileNames, ["readme.md"])
        XCTAssertEqual(
            snapshot.items(for: .library(libAlpha.id), availableLibraries: options).map(\.documentID),
            [docTieAlphaB.id, docTieAlphaA.id, docOld.id]
        )
        XCTAssertEqual(
            snapshot.items(for: .library(libBeta.id), availableLibraries: options).map(\.documentID),
            [docNewHTML.id, docTieBeta.id, docNilDate.id]
        )
        XCTAssertTrue(snapshot.duplicateFileNames(for: .library(libAlpha.id), availableLibraries: options).isEmpty)
        XCTAssertTrue(snapshot.items(for: .library(libOffline.id), availableLibraries: options).isEmpty)
    }

    func testDeterministicTieBreakByLibraryUUIDWhenLibraryNamesAndPathsMatch() {
        let lowID = UUID(uuidString: "00000000-0000-0000-0000-00000000000A")!
        let highID = UUID(uuidString: "00000000-0000-0000-0000-00000000000B")!
        let lib1 = LibraryRecord(id: lowID, displayName: "Notes", rootPath: "/tmp/notes1")
        let lib2 = LibraryRecord(id: highID, displayName: "Notes", rootPath: "/tmp/notes2")
        let sameDate = Date(timeIntervalSince1970: 1_700_000_000)

        let item1 = DocumentItem(
            id: DocumentID(libraryID: lowID, relativePath: "README.md"),
            title: "README",
            fileName: "README.md",
            relativePath: "README.md",
            directoryPath: "",
            format: .markdown,
            fileSize: 10,
            modifiedAt: sameDate
        )
        let item2 = DocumentItem(
            id: DocumentID(libraryID: highID, relativePath: "README.md"),
            title: "README",
            fileName: "README.md",
            relativePath: "README.md",
            directoryPath: "",
            format: .markdown,
            fileSize: 10,
            modifiedAt: sameDate
        )

        let orderA = RecentlyChangedPresentation.buildSnapshot(
            libraries: [lib2, lib1],
            documentsByLibrary: [lowID: [item1], highID: [item2]],
            offlineLibraryIDs: []
        ).allItems
        let orderB = RecentlyChangedPresentation.buildSnapshot(
            libraries: [lib1, lib2],
            documentsByLibrary: [highID: [item2], lowID: [item1]],
            offlineLibraryIDs: []
        ).allItems

        XCTAssertEqual(orderA.map(\.documentID), [item1.id, item2.id])
        XCTAssertEqual(orderA, orderB)
    }

    // MARK: - 2. Empty States

    func testChangesSinceReadingDoesNotHideReconnectAddLibraryOrProgress() {
        let connected = SearchLibraryOption(id: UUID(), displayName: "Notes", isOffline: false)
        let offline = SearchLibraryOption(id: UUID(), displayName: "Archive", isOffline: true)
        func state(_ libraries: [SearchLibraryOption], scope: FullTextSearchScope = .allLibraries,
                   scanning: Set<UUID> = [], loading: Bool = false) -> RecentlyChangedEmptyStateKind? {
            RecentlyChangedPresentation.emptyState(
                libraries: libraries, scope: scope, visibleItems: [], scanningLibraryIDs: scanning,
                isLoading: loading, showOnlyChangesSinceReading: true
            )
        }

        XCTAssertEqual(state([]), .noLibraries)
        XCTAssertEqual(state([offline]), .allLibrariesOffline)
        XCTAssertEqual(state([connected, offline], scope: .library(offline.id)),
                       .scopedLibraryOffline(libraryID: offline.id, libraryName: "Archive", hasOtherConnectedLibraries: true))
        for scope in [FullTextSearchScope.allLibraries, .library(connected.id)] {
            XCTAssertEqual(state([connected], scope: scope, scanning: [connected.id]), .scanning)
            XCTAssertEqual(state([connected], scope: scope, loading: true), .loading)
            XCTAssertEqual(state([connected], scope: scope), .noNewChanges)
        }
    }

    func testEmptyStatesCoverNoLibrariesScanningOfflineAndEmptyScope() {
        let libA = SearchLibraryOption(id: UUID(), displayName: "Notes", isOffline: false)
        let libB = SearchLibraryOption(id: UUID(), displayName: "Docs", isOffline: true)

        XCTAssertEqual(
            RecentlyChangedPresentation.emptyState(
                libraries: [],
                scope: .allLibraries,
                visibleItems: [],
                scanningLibraryIDs: []
            ),
            .noLibraries
        )

        XCTAssertEqual(
            RecentlyChangedPresentation.emptyState(
                libraries: [libA, libB],
                scope: .library(libB.id),
                visibleItems: [],
                scanningLibraryIDs: []
            ),
            .scopedLibraryOffline(libraryID: libB.id, libraryName: "Docs", hasOtherConnectedLibraries: true)
        )

        XCTAssertEqual(
            RecentlyChangedPresentation.emptyState(
                libraries: [libB],
                scope: .allLibraries,
                visibleItems: [],
                scanningLibraryIDs: []
            ),
            .allLibrariesOffline
        )

        XCTAssertEqual(
            RecentlyChangedPresentation.emptyState(
                libraries: [libA, libB],
                scope: .allLibraries,
                visibleItems: [],
                scanningLibraryIDs: [libA.id]
            ),
            .scanning
        )

        XCTAssertEqual(
            RecentlyChangedPresentation.emptyState(
                libraries: [libA, libB],
                scope: .library(libA.id),
                visibleItems: [],
                scanningLibraryIDs: []
            ),
            .noDocuments(scopedLibraryName: "Notes", canBroadenToAllLibraries: false)
        )

        XCTAssertEqual(
            RecentlyChangedPresentation.emptyState(
                libraries: [libA, libB],
                scope: .allLibraries,
                visibleItems: [],
                scanningLibraryIDs: [],
                isLoading: true
            ),
            .loading
        )

        XCTAssertEqual(
            RecentlyChangedPresentation.emptyState(
                libraries: [libA, libB],
                scope: .library(libA.id),
                visibleItems: [],
                scanningLibraryIDs: [],
                isLoading: true
            ),
            .loading
        )

        XCTAssertEqual(
            RecentlyChangedPresentation.emptyState(
                libraries: [libA, libB],
                scope: .library(libB.id),
                visibleItems: [],
                scanningLibraryIDs: [],
                isLoading: true
            ),
            .scopedLibraryOffline(libraryID: libB.id, libraryName: "Docs", hasOtherConnectedLibraries: true)
        )

        XCTAssertEqual(
            RecentlyChangedPresentation.emptyState(
                libraries: [libB],
                scope: .allLibraries,
                visibleItems: [],
                scanningLibraryIDs: [],
                isLoading: true
            ),
            .allLibrariesOffline
        )

        XCTAssertEqual(
            RecentlyChangedPresentation.emptyState(
                libraries: [],
                scope: .allLibraries,
                visibleItems: [],
                scanningLibraryIDs: [],
                isLoading: true
            ),
            .noLibraries
        )

        let sampleItem = RecentlyChangedRowItem(
            documentID: DocumentID(libraryID: libA.id, relativePath: "README.md"),
            title: "README",
            libraryName: "Notes",
            modifiedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        XCTAssertNil(
            RecentlyChangedPresentation.emptyState(
                libraries: [libA, libB],
                scope: .allLibraries,
                visibleItems: [sampleItem],
                scanningLibraryIDs: [],
                isLoading: true
            )
        )
    }

    // MARK: - 3. AppStore Integration: Caching, Scope Switching, Pane Preservation, Offline & Removal

    func testAppStoreRecentlyChangedCachesSortAcrossScopesPreservesPaneAndHandlesOfflineRemoval() async throws {
        let workspace = try makeTempDirectory(prefix: "RecentlyChangedStore")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let rootA = workspace.appendingPathComponent("Notes", isDirectory: true)
        let rootB = workspace.appendingPathComponent("Project", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: rootA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: rootB, withIntermediateDirectories: true)

        let t1 = Date(timeIntervalSince1970: 1_760_000_100)
        let t2 = Date(timeIntervalSince1970: 1_760_000_200)
        let t3 = Date(timeIntervalSince1970: 1_760_000_300)

        _ = try writeUTF8("# Old Note\n\nEarlier note.\n", to: "README.md", in: rootA, modifiedAt: t1)
        _ = try writeUTF8("<!doctype html><html><body><h1>Benchmark</h1></body></html>", to: "reports/bench.html", in: rootB, modifiedAt: t2)
        _ = try writeUTF8("# Latest Plan\n\nNewest changes.\n", to: "README.md", in: rootB, modifiedAt: t3)

        let beforeA = try directorySnapshot(at: rootA)
        let beforeB = try directorySnapshot(at: rootB)

        let libA = LibraryRecord(displayName: "Notes", rootPath: rootA.path)
        let libB = LibraryRecord(displayName: "Project", rootPath: rootB.path)
        let docA = DocumentID(libraryID: libA.id, relativePath: "README.md")
        let docBReport = DocumentID(libraryID: libB.id, relativePath: "reports/bench.html")
        let docBLatest = DocumentID(libraryID: libB.id, relativePath: "README.md")

        let (store, _, _) = try makeStore(appSupportDir: appSupport, libraries: [libA, libB])
        defer { store.shutdownMonitoring() }

        let snapA = try await scanSnapshot(for: libA)
        let snapB = try await scanSnapshot(for: libB)
        await store.applySuccessfulSnapshot(snapA, reconciliation: nil, isInitialBaseline: true)
        await store.applySuccessfulSnapshot(snapB, reconciliation: nil, isInitialBaseline: true)

        // Baseline scan while Recently Changed is hidden must not sort or populate Inbox.
        XCTAssertTrue(store.reviewInboxEntries.isEmpty)
        XCTAssertEqual(store.recentChanges.rebuildCount, 0)

        // Switching to Recently Changed builds once, then scope switches filter cached snapshot without re-sorting.
        store.selectRecentlyChanged()
        XCTAssertEqual(store.middlePane, .recentlyChanged)
        XCTAssertTrue(store.isRecentlyChangedSelected)
        XCTAssertEqual(
            store.recentChanges.visibleItems.map(\.documentID),
            [docBLatest, docBReport, docA]
        )
        XCTAssertEqual(store.recentChanges.duplicateFileNames, ["readme.md"])

        let rebuildCountAfterOpen = store.recentChanges.rebuildCount
        XCTAssertEqual(rebuildCountAfterOpen, 1)

        store.recentChanges.scope = .library(libB.id)
        XCTAssertEqual(store.recentChanges.visibleItems.map(\.documentID), [docBLatest, docBReport])
        XCTAssertTrue(store.recentChanges.duplicateFileNames.isEmpty)
        XCTAssertEqual(store.recentChanges.rebuildCount, rebuildCountAfterOpen, "Scope switch must filter without re-sorting.")

        store.recentChanges.scope = .allLibraries
        XCTAssertEqual(store.recentChanges.visibleItems.map(\.documentID), [docBLatest, docBReport, docA])
        XCTAssertEqual(store.recentChanges.rebuildCount, rebuildCountAfterOpen, "Returning to All Libraries must not re-sort.")

        let firstItem = try XCTUnwrap(store.recentChanges.visibleItems.first)
        store.openRecentlyChangedItem(firstItem)
        await flushDocumentWork(store)

        XCTAssertEqual(store.middlePane, .recentlyChanged, "Opening a Recently Changed row must preserve the selected pane.")
        XCTAssertEqual(store.currentDocumentID, docBLatest)
        XCTAssertEqual(store.loadedDocument?.id, docBLatest)

        // Next Document navigation stays inside Recently Changed order and preserves the pane.
        store.selectAdjacentDocument(offset: 1)
        await flushDocumentWork(store)
        XCTAssertEqual(store.middlePane, .recentlyChanged)
        XCTAssertEqual(store.currentDocumentID, docBReport)

        store.renameLibrary(id: libA.id, to: "Personal Notes")
        XCTAssertEqual(
            store.recentChanges.visibleItems.first(where: { $0.documentID == docA })?.libraryName,
            "Personal Notes"
        )

        // Going offline removes that library's rows immediately from Recently Changed.
        store.offlineLibraryIDs.insert(libB.id)
        store.invalidateRecentlyChangedItems(purgeStaleCache: true)
        XCTAssertEqual(store.recentChanges.visibleItems.map(\.documentID), [docA])

        // Re-applying snapshot brings it back online cleanly.
        await store.applySuccessfulSnapshot(snapB, reconciliation: nil, isInitialBaseline: false)
        XCTAssertEqual(store.recentChanges.visibleItems.map(\.documentID), [docBLatest, docBReport, docA])

        store.recentChanges.scope = .library(libB.id)
        store.removeLibrary(id: libB.id)
        XCTAssertEqual(store.recentChanges.scope, .allLibraries)
        XCTAssertEqual(store.recentChanges.visibleItems.map(\.documentID), [docA])
        XCTAssertEqual(store.middlePane, .recentlyChanged)
        await store.lastRemoveLibraryTask?.value

        XCTAssertEqual(try directorySnapshot(at: rootA), beforeA)
        XCTAssertEqual(try directorySnapshot(at: rootB), beforeB)
    }

    // MARK: - 4. Lazy Invalidation, Off-Main Async Refresh, Burst Coalescing & Stale-Result Protection

    func testInactivePaneInvalidatesLazilyWithoutSortingUntilVisibleAndCachesAcrossToggles() async throws {
        let workspace = try makeTempDirectory(prefix: "RecentlyChangedInactive")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let rootA = workspace.appendingPathComponent("Notes", isDirectory: true)
        let rootB = workspace.appendingPathComponent("Project", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: rootA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: rootB, withIntermediateDirectories: true)

        let t1 = Date(timeIntervalSince1970: 1_760_000_100)
        let t2 = Date(timeIntervalSince1970: 1_760_000_200)
        let t3 = Date(timeIntervalSince1970: 1_760_000_300)

        _ = try writeUTF8("# Note A\n", to: "a.md", in: rootA, modifiedAt: t1)
        _ = try writeUTF8("# Note B\n", to: "b.md", in: rootB, modifiedAt: t2)

        let libA = LibraryRecord(displayName: "Notes", rootPath: rootA.path)
        let libB = LibraryRecord(displayName: "Project", rootPath: rootB.path)
        let docA = DocumentID(libraryID: libA.id, relativePath: "a.md")
        let docB = DocumentID(libraryID: libB.id, relativePath: "b.md")

        let (store, _, _) = try makeStore(appSupportDir: appSupport, libraries: [libA, libB])
        defer { store.shutdownMonitoring() }

        let snapA = try await scanSnapshot(for: libA)
        let snapB = try await scanSnapshot(for: libB)

        // All startup scans, renames, offline transitions and scope changes while hidden do zero sorting.
        await store.applySuccessfulSnapshot(snapA, reconciliation: nil, isInitialBaseline: true)
        await store.applySuccessfulSnapshot(snapB, reconciliation: nil, isInitialBaseline: true)
        store.renameLibrary(id: libA.id, to: "Personal Notes")
        store.offlineLibraryIDs.insert(libB.id)
        store.invalidateRecentlyChangedItems(purgeStaleCache: true)
        await store.applySuccessfulSnapshot(snapB, reconciliation: nil, isInitialBaseline: false)
        store.recentChanges.scope = .library(libA.id)
        store.recentChanges.scope = .allLibraries

        XCTAssertEqual(store.middlePane, .documents)
        XCTAssertEqual(store.recentChanges.rebuildCount, 0)
        XCTAssertNil(store.recentChanges.refreshTask)
        XCTAssertFalse(store.recentChanges.isLoading)

        // Becoming visible sorts once with all accumulated state.
        store.selectRecentlyChanged()
        XCTAssertEqual(store.recentChanges.rebuildCount, 1)
        XCTAssertEqual(store.recentChanges.visibleItems.map(\.documentID), [docB, docA])
        XCTAssertEqual(
            store.recentChanges.visibleItems.first(where: { $0.documentID == docA })?.libraryName,
            "Personal Notes"
        )

        // Hiding and re-showing without invalidation reuses cache without re-sorting.
        store.middlePane = .documents
        store.selectRecentlyChanged()
        XCTAssertEqual(store.recentChanges.rebuildCount, 1)

        // Updating while hidden invalidates lazily without sorting until reopened.
        store.middlePane = .documents
        _ = try writeUTF8("# Note A Updated\n", to: "a.md", in: rootA, modifiedAt: t3)
        let updatedSnapA = try await scanSnapshot(for: libA)
        await store.applySuccessfulSnapshot(updatedSnapA, reconciliation: nil, isInitialBaseline: false)
        XCTAssertEqual(store.recentChanges.rebuildCount, 1)

        store.selectRecentlyChanged()
        XCTAssertEqual(store.recentChanges.rebuildCount, 2)
        XCTAssertEqual(store.recentChanges.visibleItems.map(\.documentID), [docA, docB])
    }

    func testActiveLargeListRefreshesOffMainShowsLoadingWithoutEmptyFlashAndPreservesScopeChangeDuringLoad() async throws {
        let workspace = try makeTempDirectory(prefix: "RecentlyChangedAsyncRefresh")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let rootA = workspace.appendingPathComponent("Notes", isDirectory: true)
        let rootB = workspace.appendingPathComponent("Project", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: rootA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: rootB, withIntermediateDirectories: true)

        let t1 = Date(timeIntervalSince1970: 1_760_000_100)
        let t2 = Date(timeIntervalSince1970: 1_760_000_200)
        let t3 = Date(timeIntervalSince1970: 1_760_000_300)

        _ = try writeUTF8("# Alpha\n", to: "README.md", in: rootA, modifiedAt: t1)
        _ = try writeUTF8("# Beta 1\n", to: "guide.md", in: rootB, modifiedAt: t2)
        _ = try writeUTF8("# Beta 2\n", to: "README.md", in: rootB, modifiedAt: t3)

        let libA = LibraryRecord(displayName: "Notes", rootPath: rootA.path)
        let libB = LibraryRecord(displayName: "Project", rootPath: rootB.path)
        let docA = DocumentID(libraryID: libA.id, relativePath: "README.md")
        let docBGuide = DocumentID(libraryID: libB.id, relativePath: "guide.md")
        let docBReadme = DocumentID(libraryID: libB.id, relativePath: "README.md")

        let (store, _, _) = try makeStore(appSupportDir: appSupport, libraries: [libA, libB])
        defer { store.shutdownMonitoring() }

        let gate = RecentlyChangedAsyncBuildGate()
        addTeardownBlock { await gate.close() }
        store.recentChanges.syncBuildThreshold = 0
        store.recentChanges.burstCoalesceDuration = .zero
        store.recentChanges.asyncBuilder = { inputs in
            await gate.enqueue(inputs: inputs)
        }

        let snapA = try await scanSnapshot(for: libA)
        let snapB = try await scanSnapshot(for: libB)
        await store.applySuccessfulSnapshot(snapA, reconciliation: nil, isInitialBaseline: true)
        await store.applySuccessfulSnapshot(snapB, reconciliation: nil, isInitialBaseline: true)

        let initialRequests = await gate.requestCount()
        XCTAssertEqual(initialRequests, 0)
        XCTAssertEqual(store.recentChanges.rebuildCount, 0)

        // Opening Recently Changed synchronously enters loading state so UI never flashes `.noDocuments`.
        store.selectRecentlyChanged()
        XCTAssertTrue(store.recentChanges.isLoading)
        XCTAssertTrue(store.recentChanges.visibleItems.isEmpty)
        XCTAssertEqual(
            RecentlyChangedPresentation.emptyState(
                libraries: store.searchLibraryOptions,
                scope: store.recentChanges.scope,
                visibleItems: store.recentChanges.visibleItems,
                scanningLibraryIDs: store.scanningLibraryIDs,
                isLoading: store.recentChanges.isLoading
            ),
            .loading
        )

        try await waitForRequest(1, on: gate)

        // User narrows scope while the initial off-main sort is still running.
        store.recentChanges.scope = .library(libB.id)

        await gate.finishBuilt(index: 0)
        await store.recentChanges.refreshTask?.value

        XCTAssertFalse(store.recentChanges.isLoading)
        XCTAssertEqual(store.recentChanges.rebuildCount, 1)
        XCTAssertEqual(store.recentChanges.scope, .library(libB.id))
        XCTAssertEqual(store.recentChanges.visibleItems.map(\.documentID), [docBReadme, docBGuide])
        XCTAssertTrue(store.recentChanges.duplicateFileNames.isEmpty)

        // Broadening back to All Libraries uses the cached snapshot with zero re-sorting.
        store.recentChanges.scope = .allLibraries
        XCTAssertEqual(store.recentChanges.visibleItems.map(\.documentID), [docBReadme, docBGuide, docA])
        XCTAssertEqual(store.recentChanges.duplicateFileNames, ["readme.md"])
        XCTAssertEqual(store.recentChanges.rebuildCount, 1)

        // Default Task.detached off-main path also completes cleanly.
        store.recentChanges.asyncBuilder = nil
        store.renameLibrary(id: libA.id, to: "Field Notes")
        XCTAssertTrue(store.recentChanges.isLoading)
        await store.recentChanges.refreshTask?.value
        XCTAssertFalse(store.recentChanges.isLoading)
        XCTAssertEqual(store.recentChanges.rebuildCount, 2)
        XCTAssertEqual(
            store.recentChanges.visibleItems.first(where: { $0.documentID == docA })?.libraryName,
            "Field Notes"
        )
    }

    func testActiveBurstCoalescesAndLateSupersededRefreshNeverOverwritesCurrentResultsOrScope() async throws {
        let workspace = try makeTempDirectory(prefix: "RecentlyChangedBurstAndLate")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let rootA = workspace.appendingPathComponent("Notes", isDirectory: true)
        let rootB = workspace.appendingPathComponent("Project", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: rootA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: rootB, withIntermediateDirectories: true)

        let t1 = Date(timeIntervalSince1970: 1_760_000_100)
        let t2 = Date(timeIntervalSince1970: 1_760_000_200)
        let t3 = Date(timeIntervalSince1970: 1_760_000_300)

        _ = try writeUTF8("# Note A\n", to: "a.md", in: rootA, modifiedAt: t1)
        _ = try writeUTF8("# Note B\n", to: "b.md", in: rootB, modifiedAt: t2)

        let libA = LibraryRecord(displayName: "Notes", rootPath: rootA.path)
        let libB = LibraryRecord(displayName: "Project", rootPath: rootB.path)
        let docA = DocumentID(libraryID: libA.id, relativePath: "a.md")
        let docB = DocumentID(libraryID: libB.id, relativePath: "b.md")

        let (store, _, _) = try makeStore(appSupportDir: appSupport, libraries: [libA, libB])
        defer { store.shutdownMonitoring() }

        let gate = RecentlyChangedAsyncBuildGate()
        addTeardownBlock { await gate.close() }
        store.recentChanges.syncBuildThreshold = 0
        store.recentChanges.burstCoalesceDuration = .milliseconds(20)
        store.recentChanges.asyncBuilder = { inputs in
            await gate.enqueue(inputs: inputs)
        }

        let snapA = try await scanSnapshot(for: libA)
        let snapB = try await scanSnapshot(for: libB)
        await store.applySuccessfulSnapshot(snapA, reconciliation: nil, isInitialBaseline: true)
        await store.applySuccessfulSnapshot(snapB, reconciliation: nil, isInitialBaseline: true)

        // Initial load (request 0).
        store.selectRecentlyChanged()
        try await waitForRequest(1, on: gate)
        await gate.finishBuilt(index: 0)
        await store.recentChanges.refreshTask?.value
        XCTAssertEqual(store.recentChanges.visibleItems.map(\.documentID), [docB, docA])

        // Rapid synchronous burst of 3 mutations coalesces into a single off-main build (request 1).
        store.renameLibrary(id: libA.id, to: "Notes v1")
        store.renameLibrary(id: libA.id, to: "Notes v2")
        store.renameLibrary(id: libA.id, to: "Notes v3")
        try await waitForRequest(2, on: gate)

        let countAfterBurst = await gate.requestCount()
        XCTAssertEqual(countAfterBurst, 2, "Burst mutations must coalesce into one refresh instead of building intermediate states.")
        let burstInputs = await gate.inputs(at: 1)
        XCTAssertEqual(burstInputs.first(where: { $0.libraryID == libA.id })?.displayName, "Notes v3")

        // Keep request 1 paused and supersede it with a newer snapshot + scope switch (request 2).
        let supersededTask = store.recentChanges.refreshTask
        store.recentChanges.burstCoalesceDuration = .zero
        _ = try writeUTF8("# Note A Latest\n", to: "a.md", in: rootA, modifiedAt: t3)
        let snapALatest = try await scanSnapshot(for: libA)
        await store.applySuccessfulSnapshot(snapALatest, reconciliation: nil, isInitialBaseline: false)
        try await waitForRequest(3, on: gate)

        store.recentChanges.scope = .library(libA.id)

        await gate.finishBuilt(index: 2)
        await store.recentChanges.refreshTask?.value

        XCTAssertFalse(store.recentChanges.isLoading)
        XCTAssertEqual(store.recentChanges.scope, .library(libA.id))
        XCTAssertEqual(store.recentChanges.visibleItems.map(\.documentID), [docA])
        let rebuildCountAfterLatest = store.recentChanges.rebuildCount

        // Deliver superseded request 1 late — must not replace current scope or results.
        let staleSnapshot = RecentlyChangedPresentation.buildSnapshot(from: burstInputs)
        await gate.finish(index: 1, with: staleSnapshot)
        await supersededTask?.value

        XCTAssertEqual(store.recentChanges.scope, .library(libA.id))
        XCTAssertEqual(store.recentChanges.visibleItems.map(\.documentID), [docA])
        XCTAssertEqual(store.recentChanges.items.map(\.documentID), [docA, docB])
        XCTAssertEqual(store.recentChanges.rebuildCount, rebuildCountAfterLatest)
        XCTAssertFalse(store.recentChanges.isLoading)
    }

    func testLateResultAfterLibraryRemovedOfflineOrPaneHiddenNeverSurfacesStaleEntries() async throws {
        let workspace = try makeTempDirectory(prefix: "RecentlyChangedRemoveOfflineHidden")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let rootA = workspace.appendingPathComponent("Notes", isDirectory: true)
        let rootB = workspace.appendingPathComponent("Project", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: rootA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: rootB, withIntermediateDirectories: true)

        let t1 = Date(timeIntervalSince1970: 1_760_000_100)
        let t2 = Date(timeIntervalSince1970: 1_760_000_200)

        _ = try writeUTF8("# Note A\n", to: "a.md", in: rootA, modifiedAt: t1)
        _ = try writeUTF8("# Note B\n", to: "b.md", in: rootB, modifiedAt: t2)

        let libA = LibraryRecord(displayName: "Notes", rootPath: rootA.path)
        let libB = LibraryRecord(displayName: "Project", rootPath: rootB.path)
        let docA = DocumentID(libraryID: libA.id, relativePath: "a.md")

        let (store, _, _) = try makeStore(appSupportDir: appSupport, libraries: [libA, libB])
        defer { store.shutdownMonitoring() }

        let gate = RecentlyChangedAsyncBuildGate()
        addTeardownBlock { await gate.close() }
        store.recentChanges.syncBuildThreshold = 0
        store.recentChanges.burstCoalesceDuration = .zero
        store.recentChanges.asyncBuilder = { inputs in
            await gate.enqueue(inputs: inputs)
        }

        let snapA = try await scanSnapshot(for: libA)
        let snapB = try await scanSnapshot(for: libB)
        await store.applySuccessfulSnapshot(snapA, reconciliation: nil, isInitialBaseline: true)
        await store.applySuccessfulSnapshot(snapB, reconciliation: nil, isInitialBaseline: true)

        // Initial load (request 0).
        store.selectRecentlyChanged()
        try await waitForRequest(1, on: gate)
        await gate.finishBuilt(index: 0)
        await store.recentChanges.refreshTask?.value

        // A. Remove scoped library while an async refresh containing it (request 1) is in flight.
        store.recentChanges.scope = .library(libB.id)
        store.renameLibrary(id: libB.id, to: "Project Renamed")
        try await waitForRequest(2, on: gate)
        let staleRemoveTask = store.recentChanges.refreshTask

        store.removeLibrary(id: libB.id)
        XCTAssertEqual(store.recentChanges.scope, .allLibraries)
        XCTAssertFalse(store.recentChanges.visibleItems.contains { $0.documentID.libraryID == libB.id })
        XCTAssertTrue(store.recentChanges.isLoading)

        // Replacement refresh for remaining libA starts (request 2).
        try await waitForRequest(3, on: gate)

        // Late delivery of request 1 (containing removed libB) must not surface libB or clear loading.
        await gate.finishBuilt(index: 1)
        await staleRemoveTask?.value
        XCTAssertTrue(store.recentChanges.isLoading)
        XCTAssertFalse(store.recentChanges.visibleItems.contains { $0.documentID.libraryID == libB.id })

        // Finishing request 2 publishes only libA.
        await gate.finishBuilt(index: 2)
        await store.recentChanges.refreshTask?.value
        XCTAssertFalse(store.recentChanges.isLoading)
        XCTAssertEqual(store.recentChanges.visibleItems.map(\.documentID), [docA])
        await store.lastRemoveLibraryTask?.value

        // B. Library goes offline while an async refresh (request 3) is in flight.
        store.renameLibrary(id: libA.id, to: "Notes Online")
        try await waitForRequest(4, on: gate)
        let staleOfflineTask = store.recentChanges.refreshTask

        store.offlineLibraryIDs.insert(libA.id)
        store.invalidateRecentlyChangedItems(purgeStaleCache: true)
        XCTAssertTrue(store.recentChanges.visibleItems.isEmpty)
        XCTAssertFalse(store.recentChanges.isLoading)
        XCTAssertEqual(
            RecentlyChangedPresentation.emptyState(
                libraries: store.searchLibraryOptions,
                scope: store.recentChanges.scope,
                visibleItems: store.recentChanges.visibleItems,
                scanningLibraryIDs: store.scanningLibraryIDs,
                isLoading: store.recentChanges.isLoading
            ),
            .allLibrariesOffline
        )

        // Late delivery of request 3 must never resurrect the offline library.
        await gate.finishBuilt(index: 3)
        await staleOfflineTask?.value
        XCTAssertTrue(store.recentChanges.visibleItems.isEmpty)
        XCTAssertFalse(store.recentChanges.isLoading)

        // C. Pane hidden while an async refresh (request 4) is in flight cancels and preserves dirty state.
        await store.applySuccessfulSnapshot(snapA, reconciliation: nil, isInitialBaseline: false)
        try await waitForRequest(5, on: gate)
        let hiddenTask = store.recentChanges.refreshTask
        let rebuildCountBeforeHide = store.recentChanges.rebuildCount

        store.middlePane = .documents
        XCTAssertFalse(store.recentChanges.isLoading)
        XCTAssertNil(store.recentChanges.refreshTask)

        await gate.finishBuilt(index: 4)
        await hiddenTask?.value
        XCTAssertEqual(store.recentChanges.rebuildCount, rebuildCountBeforeHide)

        // Reopening Recently Changed schedules a fresh build (request 5) because dirty state was preserved.
        store.selectRecentlyChanged()
        XCTAssertTrue(store.recentChanges.isLoading)
        try await waitForRequest(6, on: gate)
        await gate.finishBuilt(index: 5)
        await store.recentChanges.refreshTask?.value

        XCTAssertFalse(store.recentChanges.isLoading)
        XCTAssertEqual(store.recentChanges.visibleItems.map(\.documentID), [docA])
    }
}
