import Foundation
@testable import NeonInkCore
import XCTest

@MainActor
final class LibraryOrganizationSearchTests: XCTestCase {
    func testTagsAndBacklinksTrackFolderCopiesMovesAndTrashUndo() async throws {
        let files = FileManager.default
        // Use a real directory path. The isolated Trash stand-in rejects symlinked ancestors.
        let base = URL(fileURLWithPath: "/private/tmp", isDirectory: true).appendingPathComponent(UUID().uuidString)
        let root = base.appendingPathComponent("Notes")
        let trash = base.appendingPathComponent("Trash")
        try files.createDirectory(at: base, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: base) }
        for url in [root, trash] { try files.createDirectory(at: url, withIntermediateDirectories: false) }
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path, rootIdentity: LibraryRootIdentity.capture(at: root))
        let state = base.appendingPathComponent("state.json")
        let index = try SearchIndex(databaseURL: base.appendingPathComponent("search.sqlite"))
        let folder = try LibraryCreation.folder.create(name: "Routes", in: "", library: library, stateURL: state) { library }
        let path = try LibraryCreation.note.create(name: "Coast.markdown", in: folder, library: library, stateURL: state) { library }
        let content = Data("---\r\naliases: [Shore]\r\ntags: [trips/west]\r\n---\r\n# Morning\r\n#sunrise".utf8)
        let source = Data("See [[Shore#Morning|the beach]].".utf8)
        let guide = root.appendingPathComponent("Guide.md")
        try content.write(to: root.appendingPathComponent(path))
        try source.write(to: guide)

        // Copying the alias makes the link ambiguous. Only a unique target gets a backlink.
        func checkIndex(_ folders: [String], file: StaticString = #filePath, line: UInt = #line) async throws {
            _ = try await index.syncLibrary(library)
            let paths = Set(folders.map { $0 + "/Coast.markdown" })
            let matches = try await index.search("tag:trips tag:sunrise", in: [library])
            XCTAssertEqual(Set(matches.map(\.relativePath)), paths, file: file, line: line)
            let counts = try await index.tagCounts(in: [library])
            XCTAssertEqual(counts["trips"], folders.count, file: file, line: line)
            let aliases = try await index.aliases(in: library.id)
            XCTAssertEqual(Set(aliases.keys), paths, file: file, line: line)
            for target in ["Routes/Coast.markdown", "Copy/Coast.markdown", "Archive/Coast.markdown"] {
                let refs = try await index.backlinks(libraryID: library.id, relativePath: target, allowedLibraryIDs: [library.id])
                let expected = paths == [target] ? ["Guide.md"] : []
                XCTAssertEqual(refs.map(\.relativePath), expected, "Target \(target), tree \(folders)", file: file, line: line)
            }
            XCTAssertEqual(try Data(contentsOf: guide), source, file: file, line: line)
            for path in paths { XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(path)), content, file: file, line: line) }
        }
        try await checkIndex(["Routes"])
        let copy = try LibraryItemPlan(library: library, source: folder, action: .copy, destination: "Copy")
        _ = try copy.execute(stateURL: state)
        try await checkIndex(["Routes", "Copy"])
        let move = try LibraryItemPlan(library: library, source: folder, action: .move, destination: "Archive")
        _ = try move.execute(stateURL: state)
        try await checkIndex(["Archive", "Copy"])
        let deletion = try LibraryItemPlan(library: library, source: "Copy", action: .trash)
        let receipt = try XCTUnwrap(deletion.commit(stateURL: state, trashDirectory: trash))
        try await checkIndex(["Archive"])
        try receipt.restore(stateURL: state)
        try await checkIndex(["Archive", "Copy"])
    }
}
