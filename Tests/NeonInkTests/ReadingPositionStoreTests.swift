import Foundation
@testable import NeonInkCore
import XCTest

final class ReadingPositionStoreTests: XCTestCase {
    func testWorkspaceIgnoresAnchorPayloadAndNeverSerializesIt() throws {
        let library = LibraryRecord(displayName: "Notes", rootPath: "/synthetic", lastDocumentPath: "Plan.md")
        let encoder = JSONEncoder()
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: encoder.encode(library)) as? [String: Any])
        XCTAssertNil(json["readingPositions"])
        // Invalid as an anchor. A workspace or grant lookup must not try to decode it.
        json["readingPositions"] = ["Plan.md": ["snippet": "private", "characterOffset": "broken"]]
        let decoded = try JSONDecoder().decode(LibraryRecord.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertEqual(decoded, library)
        let workspace = try encoder.encode(AppStateSnapshot(libraries: [decoded]))
        XCTAssertFalse(String(decoding: workspace, as: UTF8.self).contains("readingPositions"))
        XCTAssertFalse(String(decoding: workspace, as: UTF8.self).contains("private"))
    }

    func testLazyStorageAndDistinctCustomRegistries() async throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("Support")
        let workspace = PersistenceStore(fileURL: folder.appendingPathComponent("state.json"))
        let custom = PersistenceStore(fileURL: folder.appendingPathComponent("alternate.json"))
        let other = PersistenceStore(fileURL: folder.appendingPathComponent("alternate.test"))
        XCTAssertEqual(workspace.positionsDatabaseURL, folder.appendingPathComponent("positions.sqlite"))
        XCTAssertNotEqual(custom.positionsDatabaseURL, workspace.positionsDatabaseURL)
        XCTAssertNotEqual(custom.positionsDatabaseURL, other.positionsDatabaseURL)
        let positions = ReadingPositionStore(databaseURL: custom.positionsDatabaseURL)
        let id = DocumentID(libraryID: UUID(), relativePath: "One.md")
        let next = DocumentID(libraryID: id.libraryID, relativePath: "Two.md")
        let missing = try await positions.anchor(for: id)
        let occupied = try await positions.contains(id)
        XCTAssertNil(missing)
        XCTAssertFalse(occupied)
        try await positions.applyRenames(.init([id: next], in: id.libraryID, operationID: UUID(), stagedAt: nil))
        try await positions.removeLibrary(id.libraryID)
        try await positions.save([:])
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))

        try await positions.save([id: ReadingAnchor(characterOffset: 11)])
        XCTAssertTrue(FileManager.default.fileExists(atPath: custom.positionsDatabaseURL.path))
        let attributes = try FileManager.default.attributesOfItem(atPath: custom.positionsDatabaseURL.path)
        XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o600)
        let isolated = try await ReadingPositionStore(databaseURL: workspace.positionsDatabaseURL).anchor(for: id)
        XCTAssertNil(isolated)
        XCTAssertFalse(FileManager.default.fileExists(atPath: workspace.positionsDatabaseURL.path))
    }

    func testOneChangedAnchorUpdatesOneRowAndReadsOnlyTheRequestedNote() async throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("positions.sqlite")
        let positions = ReadingPositionStore(databaseURL: url)
        let id = DocumentID(libraryID: UUID(), relativePath: "Café/読書.md")
        let equivalent = DocumentID(libraryID: id.libraryID, relativePath: "Cafe\u{301}/読書.md")
        let other = DocumentID(libraryID: UUID(), relativePath: id.relativePath)
        var first = ReadingAnchor(headingPath: ["海", "🌊"], snippet: "Before\u{0}after", characterOffset: 37, scrollFraction: 0.45)
        first.viewport = .init(revision: "rendered", length: 80, lineY: -12.25)
        var edited = ReadingAnchor(snippet: "Editor", characterOffset: 90, scrollFraction: 0.7)
        edited.coordinateSpace = .editor
        try await positions.save([id: first, other: edited])
        let restored = try await ReadingPositionStore(databaseURL: url).anchor(for: equivalent)
        XCTAssertEqual(restored, first)

        let sql = try SearchDatabase(url: url)
        try sql.run("UPDATE positions SET anchor = 'damaged' WHERE library = ?", [other.libraryID.uuidString])
        try sql.run("CREATE TABLE writes(path TEXT)")
        for operation in ["INSERT", "UPDATE", "DELETE"] {
            let path = operation == "DELETE" ? "OLD.path" : "NEW.path"
            try sql.run("CREATE TRIGGER track_\(operation) AFTER \(operation) ON positions BEGIN INSERT INTO writes VALUES (\(path)); END")
        }
        try await positions.save([equivalent: first])
        try await positions.save([equivalent: edited])
        try await positions.save([id: edited])
        var rows: [String] = []
        try sql.run("SELECT path FROM writes") { rows.append(SearchDatabase.text($0, 0)) }
        XCTAssertEqual(rows, [id.relativePath])
        let reopened = ReadingPositionStore(databaseURL: url)
        let selected = try await reopened.anchor(for: id)
        XCTAssertEqual(selected, edited)
        let occupied = try await reopened.contains(other)
        XCTAssertTrue(occupied, "Even a damaged anchor reserves its path.")
        do {
            _ = try await reopened.anchor(for: other)
            XCTFail("A damaged anchor must not silently become an empty position.")
        } catch is DecodingError {}
    }

    func testInterruptedFirstWriteIsEmptyOnlyWithoutSchemaObjects() async throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let id = DocumentID(libraryID: UUID(), relativePath: "One.md")
        let sample = ReadingAnchor(characterOffset: 37)
        for name in ["empty", "wal", "unknown"] {
            let url = root.appendingPathComponent(name + ".sqlite")
            try Data().write(to: url)
            let positions = ReadingPositionStore(databaseURL: url)
            if name == "wal" { try SearchDatabase(url: url).run("PRAGMA journal_mode = WAL") }
            if name == "unknown" {
                let sql = try SearchDatabase(url: url)
                try sql.run("CREATE TABLE existing(value TEXT)")
                do {
                    _ = try await positions.anchor(for: id)
                    XCTFail("A nonempty unversioned schema must not be used as a new database.")
                } catch let error as CocoaError {
                    XCTAssertEqual(error.code, .fileReadCorruptFile)
                }
                var names: [String] = []
                try sql.run("SELECT name FROM sqlite_schema") { names.append(SearchDatabase.text($0, 0)) }
                XCTAssertEqual(names, ["existing"])
                continue
            }
            let anchor = try await positions.anchor(for: id)
            let occupied = try await positions.contains(id)
            XCTAssertNil(anchor)
            XCTAssertFalse(occupied)
            var objects = 0
            try SearchDatabase(url: url).run("SELECT 1 FROM sqlite_schema") { _ in objects += 1 }
            XCTAssertEqual(objects, 0, "A read must leave the empty file alone.")
            try await positions.save([id: sample])
            let restored = try await ReadingPositionStore(databaseURL: url).anchor(for: id)
            XCTAssertEqual(restored, sample)
        }
    }

    func testEarlierOperationRemainsCommittedAfterLaterMovesAndReopen() async throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("positions.sqlite")
        let positions = ReadingPositionStore(databaseURL: url)
        let library = UUID()
        func id(_ path: String) -> DocumentID { DocumentID(libraryID: library, relativePath: path) }
        let first = ReadingPositionStore.Rename([id("A"): id("B"), id("B"): id("A")], in: library, operationID: UUID(), stagedAt: nil)
        let next = ReadingPositionStore.Rename([id("B"): id("C")], in: library, operationID: UUID(), stagedAt: nil)
        let a = ReadingAnchor(snippet: "A")
        let b = ReadingAnchor(snippet: "B")
        let latest = ReadingAnchor(snippet: "Replacement at B")
        try await positions.save([id("A"): a, id("B"): b])
        try await positions.applyRenames(first)
        try await positions.applyRenames(next)
        try await positions.save([id("B"): latest])
        let reopened = ReadingPositionStore(databaseURL: url)
        try await reopened.applyRenames(first)
        try await reopened.applyRenames(next)
        do {
            try await reopened.applyRenames(.init(first.paths, in: library, operationID: nil, stagedAt: nil))
            XCTFail("A move without an operation ID cannot safely replay.")
        } catch let error as CocoaError {
            XCTAssertEqual(error.code, .fileReadCorruptFile)
        }
        for (path, expected) in ["A": b, "B": latest, "C": a] {
            let restored = try await reopened.anchor(for: id(path))
            XCTAssertEqual(restored, expected)
        }
    }

    func testHeldVisitUsesItsSampleTimeAndAnAlreadyCommittedMoveDoesNotStrandIt() async throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = UUID()
        let a = DocumentID(libraryID: library, relativePath: "A")
        let b = DocumentID(libraryID: library, relativePath: "B")
        let c = DocumentID(libraryID: library, relativePath: "C")
        let start = Date().addingTimeInterval(-100)
        let first = ReadingPositionStore.Rename([a: b, b: a], in: library, operationID: UUID(), stagedAt: start)
        let next = ReadingPositionStore.Rename([b: c], in: library, operationID: UUID(), stagedAt: start.addingTimeInterval(20))
        for committed in [true, false] {
            let url = root.appendingPathComponent("positions-\(committed).sqlite")
            let positions = ReadingPositionStore(databaseURL: url)
            let earlier = ReadingAnchor(snippet: "B before swap")
            let latest = ReadingAnchor(snippet: "After swap but before the next move")
            try await positions.save([b: earlier], at: start.addingTimeInterval(-10))
            if committed { try await positions.applyRenames(first) }
            positions.enqueueHeld([b: ((latest, start.addingTimeInterval(10)), first)], retrying: []) { error in
                XCTFail(error.localizedDescription)
            }
            positions.waitForWrites()
            let resumed = ReadingPositionStore(databaseURL: url)
            if !committed { try await resumed.applyRenames(first) }
            try await resumed.applyRenames(next)
            let original = try await resumed.anchor(for: a)
            let moved = try await resumed.anchor(for: c)
            let remaining = try await resumed.heldMoves(in: library)
            XCTAssertEqual(original, earlier)
            XCTAssertEqual(moved, latest)
            XCTAssertTrue(remaining.isEmpty)
        }
    }

    func testThePriorSingleMarkerAndAllPositionsSurviveTheSchemaChange() async throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("positions.sqlite")
        let library = UUID(), operation = UUID()
        let a = DocumentID(libraryID: library, relativePath: "A")
        let b = DocumentID(libraryID: library, relativePath: "B")
        let expected = ReadingAnchor(snippet: "Already at B")
        do {
            let sql = try SearchDatabase(url: url)
            try sql.run("CREATE TABLE positions(library TEXT, path TEXT, anchor TEXT, written INTEGER, PRIMARY KEY(library, path)) WITHOUT ROWID")
            try sql.run("CREATE TABLE position_moves(library TEXT PRIMARY KEY, operation TEXT NOT NULL) WITHOUT ROWID")
            let payload = try String(decoding: JSONEncoder().encode(expected), as: UTF8.self)
            try sql.run("INSERT INTO positions VALUES (?, 'B', ?, 0)", [library.uuidString, payload])
            try sql.run("INSERT INTO position_moves VALUES (?, ?)", [library.uuidString, operation.uuidString])
            try sql.run("PRAGMA user_version = 1")
        }
        let positions = ReadingPositionStore(databaseURL: url)
        try await positions.applyRenames(.init([a: b, b: a], in: library, operationID: operation, stagedAt: Date()))
        let saved = try await positions.anchor(for: b)
        XCTAssertEqual(saved, expected)
        let next = UUID()
        try await positions.applyRenames(.init([b: a], in: library, operationID: next, stagedAt: Date()))
        let markers = try await positions.completedMoves(in: library, among: [operation, next])
        XCTAssertEqual(markers, [operation, next])
    }

    func testSwapChainAndOverwriteAreAtomicAndReplaySafe() async throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("positions.sqlite")
        let positions = ReadingPositionStore(databaseURL: url)
        let library = UUID()
        func id(_ path: String) -> DocumentID { DocumentID(libraryID: library, relativePath: path) }
        let operation = UUID()
        let moves = [id("A"): id("B"), id("B"): id("A"), id("C"): id("D"), id("D"): id("E"), id("F"): id("G")]
        let original = Dictionary(uniqueKeysWithValues: ["A", "B", "C", "D", "E", "G"].map { (id($0), ReadingAnchor(snippet: $0)) })
        try await positions.save(original)
        let sql = try SearchDatabase(url: url)
        try sql.run("CREATE TRIGGER interrupt BEFORE INSERT ON positions WHEN NEW.path = 'D' BEGIN SELECT RAISE(ABORT, 'test'); END")
        do {
            try await positions.applyRenames(.init(moves, in: library, operationID: operation, stagedAt: nil))
            XCTFail("The injected failure must roll back the entire move.")
        } catch is SearchDatabaseError {}
        for (key, expected) in original {
            let after = try await positions.anchor(for: key)
            XCTAssertEqual(after, expected)
        }
        try sql.run("DROP TRIGGER interrupt")
        try await positions.applyRenames(.init(moves, in: library, operationID: operation, stagedAt: nil))
        let reopened = ReadingPositionStore(databaseURL: url)
        try await reopened.applyRenames(.init(moves, in: library, operationID: operation, stagedAt: nil))
        for (source, target) in moves {
            let moved = try await reopened.anchor(for: target)
            XCTAssertEqual(moved, original[source])
        }
        let vacated = try await reopened.anchor(for: id("C"))
        XCTAssertNil(vacated)
    }

    func testInterruptedMovePreservesLaterVisitsAndPurgeIsScoped() async throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("positions.sqlite")
        let positions = ReadingPositionStore(databaseURL: url)
        let library = UUID()
        func id(_ path: String) -> DocumentID { DocumentID(libraryID: library, relativePath: path) }
        let other = DocumentID(libraryID: UUID(), relativePath: "A")
        let old = ReadingAnchor(snippet: "Before")
        let new = ReadingAnchor(snippet: "After")
        let staged = Date()
        let operation = UUID()
        try await positions.save([id("A"): old, id("C"): old, other: old], at: staged.addingTimeInterval(-1))
        try await positions.save([id("A"): new, id("D"): new], at: staged.addingTimeInterval(1))
        try await positions.applyRenames(.init([id("A"): id("B"), id("C"): id("D")], in: library, operationID: operation, stagedAt: staged))
        let completed = try await positions.completedMoves(in: library, among: [operation])
        XCTAssertEqual(completed, [operation])
        for path in ["A", "D"] {
            let result = try await positions.anchor(for: id(path))
            XCTAssertEqual(result, new)
        }
        for path in ["B", "C"] {
            let result = try await positions.anchor(for: id(path))
            XCTAssertNil(result)
        }
        positions.enqueue(samples: [id("A"): (old, Date())]) { error in XCTFail(error.localizedDescription) }
        try await positions.removeLibrary(library)
        let reopened = ReadingPositionStore(databaseURL: url)
        for path in ["A", "D"] {
            let remains = try await reopened.contains(id(path))
            XCTAssertFalse(remains, path)
        }
        let forgotten = try await reopened.completedMoves(in: library, among: [operation])
        XCTAssertTrue(forgotten.isEmpty)
        let untouched = try await reopened.anchor(for: other)
        XCTAssertEqual(untouched, old)
    }

    func testPositionDatabaseRefusesAliasesAndInvalidReceiptDates() async throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("positions.sqlite")
        let protected = root.appendingPathComponent("User.md")
        let content = Data("# Keep me".utf8)
        try content.write(to: protected)
        let positions = ReadingPositionStore(databaseURL: url)
        let id = DocumentID(libraryID: UUID(), relativePath: "One.md")
        let target = DocumentID(libraryID: id.libraryID, relativePath: "Moved.md")
        let saved = ReadingAnchor(snippet: "Uncommitted")
        let alias = root.appendingPathComponent("Alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: root)
        do {
            try await ReadingPositionStore(databaseURL: alias.appendingPathComponent("positions.sqlite")).save([id: saved])
            XCTFail("The workspace directory must not be a symlink.")
        } catch is AppStateFileStorageError {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        for symbolic in [true, false] {
            if symbolic {
                try FileManager.default.createSymbolicLink(at: url, withDestinationURL: protected)
            } else {
                try FileManager.default.linkItem(at: protected, to: url)
            }
            do {
                try await positions.save([id: saved])
                XCTFail("Positions must never be written through a link.")
            } catch let error as CocoaError {
                XCTAssertEqual(error.code, .fileReadUnknown)
            }
            XCTAssertEqual(try Data(contentsOf: protected), content)
            try FileManager.default.removeItem(at: url)
        }
        try await positions.save([:])
        do {
            try await positions.applyRenames(.init([id: target], in: id.libraryID, operationID: UUID(),
                                                   stagedAt: Date(timeIntervalSinceReferenceDate: .greatestFiniteMagnitude)))
            XCTFail("A corrupt receipt must fail without moving positions.")
        } catch let error as CocoaError {
            XCTAssertEqual(error.code, .fileReadCorruptFile)
        }
        let before = try await positions.anchor(for: id)
        XCTAssertEqual(before, saved)
    }

    func testCorruptionIsPreservedAndFailedWritesRetryAfterRepair() async throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("positions.sqlite")
        let corrupt = Data("damaged current workspace".utf8)
        try corrupt.write(to: url)
        let positions = ReadingPositionStore(databaseURL: url)
        let id = DocumentID(libraryID: UUID(), relativePath: "Note.md")
        let stale = DocumentID(libraryID: UUID(), relativePath: "Other.md")
        let latest = ReadingAnchor(characterOffset: 97)
        do {
            try await positions.save([id: latest, stale: ReadingAnchor()])
            XCTFail("A damaged positions database must not be rebuilt as a cache.")
        } catch is SearchDatabaseError {}
        let unsaved = try await positions.anchor(for: id)
        XCTAssertEqual(unsaved, latest)
        XCTAssertEqual(try Data(contentsOf: url), corrupt)
        try FileManager.default.moveItem(at: url, to: root.appendingPathComponent("preserved"))
        try await positions.removeLibrary(stale.libraryID)
        try await positions.save([:])
        let reopened = ReadingPositionStore(databaseURL: url)
        let committed = try await reopened.anchor(for: id)
        let removed = try await reopened.anchor(for: stale)
        XCTAssertEqual(committed, latest)
        XCTAssertNil(removed)
    }
}
