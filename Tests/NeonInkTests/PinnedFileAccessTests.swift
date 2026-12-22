import Foundation
@testable import NeonInkCore
import XCTest

final class PinnedFileAccessTests: XCTestCase {
    func testPinnedReadPreservesRawBytesAndSizeErrorAcrossMCPBoundary() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = LibraryRecord(displayName: "Private", rootPath: root.path)
        let bytes = Data("# Note\r\n".utf8)
        try bytes.write(to: root.appendingPathComponent("note.md"))

        let document: MCPRawDocument = try PinnedFileAccess.readRaw(
            library: library, path: "note.md", maxBytes: bytes.count
        )
        XCTAssertEqual(document.data, bytes)
        XCTAssertEqual(document.revision, DocumentRevisionHasher.sha256Hex(data: bytes))
        XCTAssertEqual(document.path, "note.md")

        XCTAssertThrowsError(try PinnedFileAccess.readRaw(library: library, path: "note.md", maxBytes: 1)) { error in
            let expected = DocumentReadError.fileTooLarge(path: "note.md", actualBytes: Int64(bytes.count), maxBytes: 1)
            XCTAssertEqual(error as? MCPReadError, expected)
            XCTAssertEqual((error as? MCPReadError)?.code, "file_too_large")
            XCTAssertFalse(error.localizedDescription.contains(root.path))
        }
    }
}
