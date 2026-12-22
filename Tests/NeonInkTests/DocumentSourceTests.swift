import Foundation
@testable import NeonInkCore
import XCTest

final class DocumentSourceTests: XCTestCase {
    func testFallbackRevisionIncludesBytesBeyondExcerpt() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
        let id = DocumentID(libraryID: library.id, relativePath: "note.md")
        var bytes = Data(repeating: 65, count: DocumentSource.fallbackExcerptBytes)
        bytes.append(0xFF)
        try bytes.write(to: root.appendingPathComponent(id.relativePath))

        let oversized = try DocumentSource.load(documentID: id, in: library, maxRenderBytes: bytes.count - 1)
        let invalid = try DocumentSource.load(documentID: id, in: library, maxRenderBytes: bytes.count)
        XCTAssertEqual(oversized.fallbackReason, .fileTooLarge(actualBytes: Int64(bytes.count), limitBytes: bytes.count - 1))
        XCTAssertEqual(invalid.fallbackReason, .invalidUTF8)
        for source in [oversized, invalid] {
            XCTAssertTrue(source.isTruncatedExcerpt)
            XCTAssertEqual(source.sourceText.utf8.count, DocumentSource.fallbackExcerptBytes)
            XCTAssertEqual(source.contentRevision, SearchRecord.contentRevision(for: bytes))
            XCTAssertNotEqual(source.contentRevision, SearchRecord.contentRevision(for: source.sourceText))
        }
    }

    func testMarkdownMetadataPreservesLinkOrderAndRepeatedHeadingSlugs() {
        var links: [String] = []
        let metadata = MarkdownRecordExtractor.extract(
            source: "# **Plan**\n\n[one](a.md)\n\n## Plan\n\n[two](b.md) [again](a.md)",
            fallbackTitle: "note",
            recordLink: { links.append($0) }
        )
        XCTAssertEqual(metadata.title, "Plan")
        XCTAssertEqual(metadata.headings, ["Plan", "Plan"])
        XCTAssertEqual(metadata.body, "one\ntwo again")
        XCTAssertEqual(links, ["a.md", "b.md", "a.md"])
        XCTAssertEqual(metadata.references["a.md"]?.map(\.slug), ["plan", "plan-1"])
        XCTAssertEqual(metadata.references["a.md"]?.map(\.order), [0, 2])
    }
}
