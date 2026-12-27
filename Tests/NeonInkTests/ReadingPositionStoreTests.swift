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
        try await positions.save([id("A"): old, id("C"): old, other: old], at: staged.addingTimeInterval(-1))
        try await positions.save([id("A"): new, id("D"): new], at: staged.addingTimeInterval(1))
        try await positions.applyRenames(.init([id("A"): id("B"), id("C"): id("D")], in: library, operationID: UUID(), stagedAt: staged))
        for path in ["A", "D"] {
            let result = try await positions.anchor(for: id(path))
            XCTAssertEqual(result, new)
        }
        for path in ["B", "C"] {
            let result = try await positions.anchor(for: id(path))
            XCTAssertNil(result)
        }
        positions.enqueue([id("A"): old]) { error in XCTFail(error.localizedDescription) }
        try await positions.removeLibrary(library)
        let reopened = ReadingPositionStore(databaseURL: url)
        let removed = try await reopened.contains(id("A"))
        let untouched = try await reopened.anchor(for: other)
        XCTAssertFalse(removed)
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
