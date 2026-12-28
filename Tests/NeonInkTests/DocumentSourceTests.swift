import Foundation
@testable import NeonInkCore
import XCTest

final class DocumentSourceTests: XCTestCase {
    func testSharedReadRequiresOwningLibraryAndContainedRegularFile() throws {
        let files = FileManager.default
        let parent = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let root = parent.appendingPathComponent("Notes")
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: parent) }
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
        let bytes = Data("# Café\r\n".utf8)
        let outside = parent.appendingPathComponent("outside.md")
        try bytes.write(to: outside)
        try bytes.write(to: root.appendingPathComponent("README.md"))
        try files.createSymbolicLink(at: root.appendingPathComponent("escape.md"), withDestinationURL: outside)

        func read(_ path: String, owner: UUID) throws -> DocumentSource {
            try DocumentSource.load(documentID: DocumentID(libraryID: owner, relativePath: path), in: library)
        }

        let source = try read("README.md", owner: library.id)
        XCTAssertEqual(source.id.format, .markdown)
        XCTAssertEqual(Data(source.sourceText.utf8), bytes)
        XCTAssertEqual(source.contentRevision, DocumentRevisionHasher.sha256Hex(data: bytes))
        XCTAssertFalse(source.isTruncatedExcerpt)
        XCTAssertNil(source.fallbackReason)
        XCTAssertThrowsError(try read("README.md", owner: UUID()))
        for path in ["../outside.md", outside.path, "escape.md", "."] {
            XCTAssertThrowsError(try read(path, owner: library.id), path)
        }
    }

    func testExtremeRenderLimitsAndGrowthAfterSizeCheck() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
        let id = DocumentID(libraryID: library.id, relativePath: "note.md")
        let url = root.appendingPathComponent(id.relativePath)
        try Data("A".utf8).write(to: url)
        let unlimited = try DocumentLoader.load(documentID: id, in: library, maxRenderBytes: .max)
        XCTAssertNil(unlimited.fallbackReason)
        XCTAssertEqual(unlimited.sourceText, "A")
        let negative = try DocumentLoader.load(documentID: id, in: library, maxRenderBytes: -1)
        XCTAssertEqual(negative.fallbackReason, .fileTooLarge(actualBytes: 1, limitBytes: 0))

        let bytes = Data(repeating: 65, count: DocumentSource.defaultMaxRenderBytes + 17)
        try bytes.write(to: url)
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        for initialSize: UInt64 in [1, 100] {
            try handle.seek(toOffset: 0)
            let source = try DocumentSource.read(documentID: id, fileURL: url, handle: handle, initialSize: initialSize, maxRenderBytes: 8)
            XCTAssertEqual(source.fileSizeBytes, Int64(bytes.count))
            XCTAssertEqual(source.fallbackReason, .fileTooLarge(actualBytes: Int64(bytes.count), limitBytes: 8))
            XCTAssertEqual(source.contentRevision, DocumentRevisionHasher.sha256Hex(data: bytes))
        }
        let large = try DocumentSource.load(documentID: id, in: library, maxRenderBytes: .max)
        XCTAssertNil(large.fallbackReason)
        XCTAssertEqual(Data(large.sourceText.utf8), bytes)
    }

    func testShrinkAfterSizeProbeRendersAllRemainingBytesWithinBudget() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let id = DocumentID(libraryID: UUID(), relativePath: "note.md")
        for count in [4, DocumentSource.fallbackExcerptBytes + 17] {
            let bytes = Data(repeating: 65, count: count)
            try bytes.write(to: url)
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            let source = try DocumentSource.read(documentID: id, fileURL: url, handle: handle,
                                                 initialSize: UInt64(count + 100), maxRenderBytes: max(8, count))
            XCTAssertNil(source.fallbackReason)
            XCTAssertFalse(source.isTruncatedExcerpt)
            XCTAssertEqual(source.fileSizeBytes, Int64(count))
            XCTAssertEqual(Data(source.sourceText.utf8), bytes)
            XCTAssertEqual(source.contentRevision, DocumentRevisionHasher.sha256Hex(data: bytes))
        }
    }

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
            XCTAssertEqual(source.contentRevision, DocumentRevisionHasher.sha256Hex(data: bytes))
            XCTAssertNotEqual(source.contentRevision, DocumentRevisionHasher.sha256Hex(data: Data(source.sourceText.utf8)))
        }
    }

    func testInvalidMarkdownBannerChangesOnlyBeyondExcerptLimit() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
        let id = DocumentID(libraryID: library.id, relativePath: "note.md")
        var bytes = Data(repeating: 65, count: DocumentLoader.fallbackExcerptBytes - 1)
        bytes.append(0xFF)

        for truncated in [false, true] {
            if truncated { bytes.append(65) }
            try bytes.write(to: root.appendingPathComponent(id.relativePath))
            let loaded = try DocumentLoader.load(documentID: id, in: library)
            XCTAssertEqual(loaded.isTruncatedExcerpt, truncated)
            let reason = try XCTUnwrap(loaded.fallbackReason)
            XCTAssertEqual(reason, .invalidUTF8)
            let banner = reason.bannerMessage(for: loaded.format, isTruncatedExcerpt: loaded.isTruncatedExcerpt)
            XCTAssertTrue(banner.contains(truncated ? "Showing up to the first 64 KiB of source." : "Some characters may look different."))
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
