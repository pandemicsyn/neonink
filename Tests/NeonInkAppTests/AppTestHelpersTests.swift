import Foundation
import XCTest

/// The library-safety checks in other suites rely on these helpers noticing every change.
@MainActor
final class AppTestHelpersTests: XCTestCase, AppStoreFactoryTestSupport {
    func testDirectorySnapshotNoticesFoldersLinksAndEditedFiles() throws {
        let root = try makeTempDirectory(prefix: "SnapshotHelper")
        defer { try? FileManager.default.removeItem(at: root) }
        try writeUTF8("# Plan", to: "plan.md", in: root)
        var last = try directorySnapshot(at: root)
        XCTAssertEqual(try directorySnapshot(at: root), last)

        func assertNoticed(_ change: String, line: UInt = #line, _ apply: () throws -> Void) throws {
            try apply()
            let next = try directorySnapshot(at: root)
            XCTAssertNotEqual(next, last, change, line: line)
            last = next
        }
        try assertNoticed("empty folder") {
            try FileManager.default.createDirectory(at: root.appendingPathComponent("Empty"), withIntermediateDirectories: false)
        }
        try assertNoticed("symbolic link") {
            try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("Link"), withDestinationURL: root.appendingPathComponent("plan.md"))
        }
        try assertNoticed("nested file") {
            try writeUTF8("Inside", to: "Empty/plan.md", in: root)
        }
        XCTAssertEqual(Set(last.keys), ["plan.md", "Empty/", "Empty/plan.md", "Link@"])
        try assertNoticed("edited file") {
            try writeUTF8("# Edit", to: "plan.md", in: root)
        }
    }

    func testDirectorySnapshotThrowsForAMissingFolder() throws {
        let parent = try makeTempDirectory(prefix: "SnapshotHelper")
        defer { try? FileManager.default.removeItem(at: parent) }
        XCTAssertThrowsError(try directorySnapshot(at: parent.appendingPathComponent("Missing")))
    }

    func testMetadataCheckReportsDraftsAndDatabaseSidecars() throws {
        for name in ["Drafts/copy.json", "positions.sqlite-wal"] {
            let root = try makeTempDirectory(prefix: "MetadataHelper")
            defer { try? FileManager.default.removeItem(at: root) }
            try writeUTF8("# Plan", to: "plan.md", in: root)
            try assertNoMetadataLeaked(inside: [root])
            try writeUTF8("planted", to: name, in: root)
            try XCTExpectFailure("\(name) must be reported") {
                try assertNoMetadataLeaked(inside: [root])
            }
        }
    }
}
