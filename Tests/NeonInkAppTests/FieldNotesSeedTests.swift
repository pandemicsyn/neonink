import Foundation
@testable import NeonInk
import NeonInkCore
import XCTest

final class FieldNotesSeedTests: XCTestCase {
    private let manager = FileManager.default

    private func workspace() throws -> URL {
        let folder = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: folder) }
        return folder.appendingPathComponent("state.json")
    }

    func testCopiesOriginalFilesAndKeepsEditsAndDeletionsPerWorkspace() throws {
        let state = try workspace()
        let personal = state.deletingLastPathComponent().appendingPathComponent("Field Notes")
        let libraries = [LibraryRecord(displayName: "Field Notes", rootPath: personal.path)]
        let root = try FieldNotesSeed.prepare(stateURL: state, excluding: libraries)
        XCTAssertEqual(root, FieldNotesSeed.root(for: state))
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("demo/Field Notes")
        let paths = [
            "Exposure.html", "Night-Watch.html", "Iceland/Aurora.md", "Iceland/Lagoon.md",
            "Iceland/Lagoon.stl", "Iceland/Reykjavik.md", "Iceland/Shoot-Plan.md",
            "Iceland/Waterfalls.md", "Iceland/sky.png"
        ]
        XCTAssertEqual(try manager.subpathsOfDirectory(atPath: root.path).sorted(), (paths + ["Iceland"]).sorted())
        for path in paths {
            XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(path)), try Data(contentsOf: source.appendingPathComponent(path)))
        }
        let note = root.appendingPathComponent("Iceland/Aurora.md")
        let deleted = root.appendingPathComponent("Iceland/Shoot-Plan.md")
        try Data("Edited".utf8).write(to: note)
        try manager.removeItem(at: deleted)
        XCTAssertEqual(try FieldNotesSeed.prepare(stateURL: state, excluding: libraries), root)
        XCTAssertEqual(try String(contentsOf: note, encoding: .utf8), "Edited")
        XCTAssertFalse(manager.fileExists(atPath: deleted.path))
        let other = try FieldNotesSeed.prepare(stateURL: state.appendingPathExtension("other"), excluding: [])
        XCTAssertNotEqual(root, other)
        XCTAssertEqual(try Data(contentsOf: other.appendingPathComponent("Iceland/Aurora.md")),
                       try Data(contentsOf: source.appendingPathComponent("Iceland/Aurora.md")))
    }

    func testRejectsOverlapBeforeCreatingAnyFiles() throws {
        let state = try workspace()
        let parent = state.deletingLastPathComponent()
        let alias = parent.appendingPathComponent("alias")
        try manager.createSymbolicLink(at: alias, withDestinationURL: parent)
        let root = FieldNotesSeed.root(for: state)
        for path in [parent.path, alias.path, root.path, root.path.uppercased(), root.appendingPathComponent("Iceland").path] {
            let library = LibraryRecord(displayName: "Personal", rootPath: path)
            XCTAssertThrowsError(try FieldNotesSeed.prepare(stateURL: state, excluding: [library]))
        }
        XCTAssertEqual(try manager.contentsOfDirectory(atPath: parent.path), ["alias"])
    }

    func testRejectsUnownedFoldersAndRedirectedWorkspaceOrContainer() throws {
        let state = try workspace()
        let root = FieldNotesSeed.root(for: state)
        let container = root.deletingLastPathComponent()
        let target = state.deletingLastPathComponent().appendingPathComponent("personal")
        try manager.createDirectory(at: target, withIntermediateDirectories: false)
        try manager.createSymbolicLink(at: container, withDestinationURL: target)
        XCTAssertThrowsError(try FieldNotesSeed.prepare(stateURL: state, excluding: []))
        XCTAssertThrowsError(try FieldNotesSeed.prepare(stateURL: container.appendingPathComponent("state.json"), excluding: []))
        XCTAssertEqual(try manager.contentsOfDirectory(atPath: target.path), [])
        try manager.removeItem(at: container)
        try manager.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        XCTAssertThrowsError(try FieldNotesSeed.prepare(stateURL: state, excluding: []))
        XCTAssertEqual(try manager.contentsOfDirectory(atPath: root.path), [])
    }

    func testRejectsRedirectedSamplePathsWithoutModifyingTheirTargets() throws {
        let state = try workspace()
        let root = try FieldNotesSeed.prepare(stateURL: state, excluding: [])
        let note = root.appendingPathComponent("Iceland/Aurora.md")
        try Data("Personal".utf8).write(to: state)
        try manager.removeItem(at: note)
        try manager.createSymbolicLink(at: note, withDestinationURL: state)
        XCTAssertThrowsError(try FieldNotesSeed.prepare(stateURL: state, excluding: []))
        XCTAssertEqual(try String(contentsOf: state, encoding: .utf8), "Personal")
    }

    func testRejectsReplacedRootEvenWithOriginalMarker() throws {
        let state = try workspace()
        let root = try FieldNotesSeed.prepare(stateURL: state, excluding: [])
        let moved = root.appendingPathExtension("moved")
        try manager.moveItem(at: root, to: moved)
        XCTAssertThrowsError(try FieldNotesSeed.prepare(stateURL: state, excluding: []))
        try manager.createSymbolicLink(at: root, withDestinationURL: moved)
        XCTAssertThrowsError(try FieldNotesSeed.prepare(stateURL: state, excluding: []))
        try manager.removeItem(at: root)
        try manager.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        XCTAssertThrowsError(try FieldNotesSeed.prepare(stateURL: state, excluding: []))
    }
}
