import Foundation
@testable import NeonInkCore
import NeonInkDesktop
import XCTest

final class LibraryCheckpointTests: XCTestCase {
    private func fixture() throws -> (PersistenceStore, LibraryRecord) {
        let root = try makeAutoCleaningTempDirectory(prefix: "Checkpoint")
        let library = LibraryRecord(displayName: "Notes", rootPath: root.appending(path: "Notes").path,
                                    rootIdentity: LibraryRootIdentity(systemNumber: 4, fileNumber: 77))
        let persistence = PersistenceStore(fileURL: WorkspaceLocation.stateURL(in: root))
        try persistence.save(AppStateSnapshot(libraries: [library]))
        return (persistence, library)
    }

    private func baseline(_ library: LibraryRecord, _ texts: [String: String]) -> LibraryBaseline {
        let rows = texts.map { path, text in
            var row = DocumentRevisionMetadata(
                documentID: DocumentID(libraryID: library.id, relativePath: path),
                revision: DocumentRevisionHasher.sha256Hex(data: Data(text.utf8)),
                filesystemIdentity: FilesystemIdentity(systemNumber: UInt64.max - 1, fileNumber: UInt64.max),
                fileSize: Int64(text.utf8.count), modifiedAt: Date(timeIntervalSince1970: 1_801_003_287.45)
            )
            row.fileVersion = DocumentFileVersion(modifiedSeconds: 1_801_003_287, modifiedNanoseconds: 450_000_002,
                                                  inodeGeneration: .max, writeGeneration: 84)
            return row
        }
        return LibraryBaseline(libraryID: library.id, metadata: rows)
    }

    func testVersionedRootLeavesBetaStateAloneAndDetectsStrandedRecords() throws {
        let root = try makeAutoCleaningTempDirectory(prefix: "WorkspaceCut")
        let old = root.appending(path: "NeonInk")
        let oldJSON = try writeUTF8(#"{"schemaVersion":2,"libraries":[]}"#, to: "state.json", in: old)
        let oldDraft = try writeUTF8("Unsaved edits", to: "Drafts/old.md", in: old)
        let workspace = PersistenceStore(fileURL: WorkspaceLocation.stateURL(in: root))
        XCTAssertEqual(workspace.fileURL.path, old.appending(path: "Workspace-v3/state.json").path)
        XCTAssertEqual(DesktopEndpoint.defaultState, PersistenceStore().fileURL)
        XCTAssertEqual(ReviewInboxStore.defaultStorageDirectoryURL(), PersistenceStore().reviewStorageDirectoryURL)
        XCTAssertEqual(workspace.launchState(), .missing)
        XCTAssertEqual(PersistenceStore(fileURL: oldJSON).loadResult(), .invalid)
        try workspace.save(AppStateSnapshot())
        XCTAssertEqual(try String(contentsOf: oldDraft, encoding: .utf8), "Unsaved edits")
        XCTAssertEqual(try String(contentsOf: oldJSON, encoding: .utf8), #"{"schemaVersion":2,"libraries":[]}"#)
        try FileManager.default.removeItem(at: workspace.fileURL)
        _ = try writeUTF8("existing Inbox", to: "review.sqlite", in: workspace.reviewStorageDirectoryURL)
        XCTAssertEqual(workspace.launchState(), .invalid)
    }

    func testBulkChangeOnlyTouchesChangedRowsAndLeavesRegistryAlone() async throws {
        let (persistence, library) = try fixture()
        let registry = try Data(contentsOf: persistence.fileURL)
        let checkpoints = LibraryCheckpointStore(persistence: persistence)
        let empty = try await checkpoints.load(for: library)
        XCTAssertNil(empty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: persistence.checkpointURL.path))
        let first = baseline(library, ["a.md": "plain", "Leaf/冬.md": "old", "Page.html": "HTML"])
        let stamp = try await checkpoints.save(first, for: library)
        let reopened = LibraryCheckpointStore(persistence: persistence)
        let initial = try await reopened.load(for: library)
        XCTAssertEqual(initial?.baseline, first)
        XCTAssertEqual(initial?.generation, stamp)
        let db = try SQLiteConnection(url: persistence.checkpointURL)
        try db.run("CREATE TABLE audit(path TEXT)")
        try db.run("CREATE TRIGGER changed AFTER INSERT ON files BEGIN INSERT INTO audit VALUES (NEW.path); END")
        let unchanged = try await reopened.save(first, for: library, replacing: stamp, previous: initial?.baseline)
        XCTAssertEqual(unchanged, stamp)
        let next = baseline(library, ["a.md": "new", "Leaf/冬.md": "more", "Page.html": "HTML"])
        let ids = Set(next.documents.keys.filter { $0.relativePath != "Page.html" })
        let saved = try await reopened.save(next, for: library, replacing: stamp, replacements: ids)
        XCTAssertNotEqual(saved, stamp)
        var updated: [String] = []
        try db.run("SELECT path FROM audit") { updated.append(SQLiteConnection.text($0, 0)) }
        XCTAssertEqual(updated.sorted(), ["Leaf/冬.md", "a.md"])
        let persisted = try await checkpoints.load(for: library)
        XCTAssertEqual(persisted?.baseline, next)
        let last = baseline(library, ["b.md": "another", "Page.html": "HTML"])
        try db.run("DELETE FROM audit")
        try db.run("CREATE TABLE removals(path TEXT)")
        try db.run("CREATE TRIGGER removed AFTER DELETE ON files BEGIN INSERT INTO removals VALUES (OLD.path); END")
        try await checkpoints.save(last, for: library, replacing: saved, previous: next)
        updated = []
        try db.run("SELECT path FROM audit") { updated.append(SQLiteConnection.text($0, 0)) }
        XCTAssertEqual(updated, ["b.md"])
        var removed: [String] = []
        try db.run("SELECT path FROM removals") { removed.append(SQLiteConnection.text($0, 0)) }
        XCTAssertEqual(removed.sorted(), ["Leaf/冬.md", "a.md"])
        let actual = try await reopened.load(for: library)
        XCTAssertEqual(actual?.baseline, last)
        XCTAssertEqual(try Data(contentsOf: persistence.fileURL), registry)
        XCTAssertFalse(String(decoding: registry, as: UTF8.self).contains("libraryBaselines"))
    }

    func testInterruptedWriteRollsBackAndRemovalFencesLateSaves() async throws {
        let (persistence, library) = try fixture()
        let store = LibraryCheckpointStore(persistence: persistence)
        let original = baseline(library, ["A.md": "one", "B.md": "two"])
        let generation = try await store.save(original, for: library)
        let failed = LibraryCheckpointStore(persistence: persistence, beforeCommit: { throw CocoaError(.fileWriteOutOfSpace) })
        let edited = baseline(library, ["A.md": "ONE", "B.md": "TWO"])
        do {
            try await failed.save(edited, for: library, replacing: generation, replacements: Set(edited.documents.keys))
            XCTFail("Expected a failed commit")
        } catch CocoaError.fileWriteOutOfSpace {}
        let restored = try await store.load(for: library)
        XCTAssertEqual(restored?.baseline, original)
        XCTAssertEqual(restored?.generation, generation)
        try await store.remove(library.id)
        let late = try await store.save(edited, for: library)
        XCTAssertNil(late)
        let afterRemoval = try await failed.load(for: library)
        XCTAssertNil(afterRemoval)
    }

    func testRemountedVolumeKeepsTheCheckpointAndRefreshesItsScope() async throws {
        let (persistence, original) = try fixture()
        let store = LibraryCheckpointStore(persistence: persistence)
        let volume = UUID().uuidString
        var library = original
        library.rootIdentity = LibraryRootIdentity(systemNumber: 4, fileNumber: 77, volumeUUID: volume)
        let first = baseline(library, ["Old.md": "first", "Keep.md": "second"])
        let saved = try await store.save(first, for: library)
        library.rootIdentity = LibraryRootIdentity(systemNumber: 9, fileNumber: 77, volumeUUID: volume)
        let recovered = try await store.load(for: library)
        XCTAssertEqual(recovered?.generation, saved)
        XCTAssertEqual(recovered?.baseline, first)
        let updated = try await store.save(first, for: library, replacing: saved, previous: first)
        XCTAssertNotNil(updated)
        XCTAssertNotEqual(saved, updated)

        // Without a volume ID, only the newly committed device should match.
        library.rootIdentity = LibraryRootIdentity(systemNumber: 9, fileNumber: 77)
        let current = try await store.load(for: library)
        XCTAssertEqual(current?.generation, updated)
        let stale = try await store.load(for: original)
        XCTAssertNil(stale)
        library.rootIdentity = LibraryRootIdentity(systemNumber: 9, fileNumber: 77, volumeUUID: UUID().uuidString)
        let other = try await store.load(for: library)
        XCTAssertNil(other)
    }

    func testDifferentRootOrScopeAndMissingCacheForceFreshVerification() async throws {
        let (persistence, library) = try fixture()
        let store = LibraryCheckpointStore(persistence: persistence)
        let initial = baseline(library, ["A.md": "one", "B.md": "two"])
        let saved = try await store.save(initial, for: library)
        var changed = library
        changed.exclusions.append("Private")
        let scoped = try await store.load(for: changed)
        XCTAssertNil(scoped)
        changed = library
        changed.rootIdentity = LibraryRootIdentity(systemNumber: 4, fileNumber: 99)
        let swapped = try await store.load(for: changed)
        XCTAssertNil(swapped)
        try FileManager.default.removeItem(at: persistence.checkpointURL)
        let latest = baseline(library, ["A.md": "three", "B.md": "two"])
        let one = DocumentID(libraryID: library.id, relativePath: "A.md")
        try await store.save(latest, for: library, replacing: saved, replacements: [one])
        let result = try await store.load(for: library)
        XCTAssertEqual(result?.baseline, latest)
    }

    func testPendingCloudEvidenceAndMissingRows() async throws {
        let (persistence, library) = try fixture()
        var snapshot = LibrarySnapshot(libraryID: library.id, rootPath: library.rootPath, documents: [:])
        snapshot.unlistedFolders = ["Offline"]
        snapshot.pendingPaths["Offline/File.md"] = .init(lastRevision: DocumentRevisionHasher.emptyContentRevision)
        let store = LibraryCheckpointStore(persistence: persistence)
        try await store.save(snapshot.baseline, for: library)
        let recovered = try await store.load(for: library)
        XCTAssertEqual(recovered?.baseline, snapshot.baseline)

        let rows = baseline(library, ["One.md": "one", "Two.md": "two"])
        try await store.save(rows, for: library)
        try SQLiteConnection(url: persistence.checkpointURL).run("DELETE FROM files WHERE path=?", ["One.md"])
        do {
            _ = try await store.load(for: library)
            XCTFail("A partial inventory must never be presented as a complete scan.")
        } catch {}
        try await store.save(rows, for: library)
        let full = try await store.load(for: library)
        XCTAssertEqual(full?.baseline, rows)
    }

    func testCorruptCheckpointAndLinksCannotAffectPrivateData() async throws {
        let (persistence, library) = try fixture()
        let url = persistence.checkpointURL
        let registry = try Data(contentsOf: persistence.fileURL)
        let store = LibraryCheckpointStore(persistence: persistence)
        let inventory = baseline(library, ["One.md": "one"])
        try Data("damaged file".utf8).write(to: url)
        let damaged = try await store.load(for: library)
        XCTAssertNil(damaged)
        try await store.save(inventory, for: library)
        let recovered = try await store.load(for: library)
        XCTAssertEqual(recovered?.baseline, inventory)
        for symbolic in [true, false] {
            try FileManager.default.removeItem(at: url)
            if symbolic {
                try FileManager.default.createSymbolicLink(at: url, withDestinationURL: persistence.fileURL)
            } else {
                try FileManager.default.linkItem(at: persistence.fileURL, to: url)
            }
            do {
                try await store.save(inventory, for: library)
                XCTFail("Linked file used as scan history")
            } catch {}
            try await LibraryCheckpointStore(persistence: persistence).remove(library.id)
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
            XCTAssertEqual(try Data(contentsOf: persistence.fileURL), registry)
            try await store.save(inventory, for: library)
        }
    }

    func testDamagedPageOrSchemaCanBeRebuiltAndRemoved() async throws {
        for damage in ["DROP TABLE files", "PRAGMA user_version=99", "page"] {
            let (persistence, library) = try fixture()
            let url = persistence.checkpointURL
            let inventory = baseline(library, Dictionary(uniqueKeysWithValues: (0..<500).map { ("note-\($0).md", "text-\($0)") }))
            let store = LibraryCheckpointStore(persistence: persistence)
            let initial = try await store.save(inventory, for: library)
            func corrupt() throws {
                if damage == "page" {
                    var offset: Int64 = 0
                    try SQLiteConnection(url: url).run("SELECT (rootpage - 1) * page_size FROM sqlite_master, pragma_page_size WHERE name='files'") {
                        offset = SQLiteConnection.int64($0, 0)
                    }
                    XCTAssertGreaterThan(offset, 0)
                    let file = try FileHandle(forWritingTo: url)
                    defer { try? file.close() }
                    try file.seek(toOffset: UInt64(offset))
                    try file.write(contentsOf: Data(repeating: 0, count: 128))
                } else {
                    try SQLiteConnection(url: url).run(damage)
                }
            }
            try corrupt()
            try await store.save(inventory, for: library, replacing: initial, replacements: [try XCTUnwrap(inventory.documents.keys.first)])
            let complete = try await store.load(for: library)
            XCTAssertEqual(complete?.baseline, inventory)
            try corrupt()
            try await store.remove(library.id)
            // Read the rows directly. Loading repairs a damaged file, which would hide a skipped removal.
            if FileManager.default.fileExists(atPath: url.path) {
                for table in ["files", "checkpoints"] {
                    var rows: Int64 = -1
                    try SQLiteConnection(url: url).run("SELECT COUNT(*) FROM \(table) WHERE library=?", [library.id.uuidString]) {
                        rows = SQLiteConnection.int64($0, 0)
                    }
                    XCTAssertEqual(rows, 0, "\(damage): \(table)")
                }
            }
            let reopened = try await LibraryCheckpointStore(persistence: persistence).load(for: library)
            XCTAssertNil(reopened)
        }
    }

    func testMissingRegistryDoesNotAbandonReadingPositions() async throws {
        let (store, library) = try fixture()
        let id = DocumentID(libraryID: library.id, relativePath: "note.md")
        try await ReadingPositionStore(databaseURL: store.positionsDatabaseURL).save([id: ReadingAnchor(characterOffset: 42)])
        try FileManager.default.removeItem(at: store.fileURL)
        XCTAssertEqual(store.launchState(), .invalid)
    }

    func testMissingRegistryDoesNotAbandonCheckpoints() async throws {
        let (persistence, library) = try fixture()
        try await LibraryCheckpointStore(persistence: persistence).save(baseline(library, ["file.md": "one"]), for: library)
        try FileManager.default.removeItem(at: persistence.fileURL)
        XCTAssertEqual(persistence.launchState(), .invalid)
    }
}
