import Foundation
import NeonInkCore
import NeonInkKit
import XCTest

@MainActor
final class WorkspaceDocumentTests: XCTestCase {
    private func fixture() throws -> (LibraryRecord, DocumentID, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
        return (library, DocumentID(libraryID: library.id, relativePath: "plan.md"), root.appendingPathComponent("plan.md"))
    }

    func testRefreshKeepsLastReadSourceAcrossEditsWithoutMarkingRead() async throws {
        let (library, id, url) = try fixture()
        let storage = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: storage) }
        let store = try ReviewInboxStore(storageDirectoryURL: storage)
        let original = "# Plan"
        try Data(original.utf8).write(to: url)
        let first = try await WorkspaceDocument.read(id, in: library).document
        XCTAssertEqual(first.id, id)
        XCTAssertTrue(first.canRenderRichMarkdown)
        let record = ReviewSnapshotDocument(
            id: id, title: "Plan", format: id.format, contentRevision: first.contentRevision,
            fileSize: first.fileSizeBytes, modifiedAt: nil, filesystemIdentity: nil
        )
        _ = try await store.reconcile(ReviewLibrarySnapshot(libraryID: library.id, documents: [record]))
        _ = try await store.markRead(documentID: id, expectedRevision: first.contentRevision, sourceText: original)
        try Data("Second".utf8).write(to: url, options: .atomic)
        let opened = try await WorkspaceDocument.read(id, in: library, reviewStore: store)
        XCTAssertEqual(opened.comparison?.priorText, original)
        XCTAssertFalse(opened.changedWhileOpen)
        try Data("Third".utf8).write(to: url, options: .atomic)
        let refreshed = try await WorkspaceDocument.read(
            id, in: library, reviewStore: store,
            previous: (opened.document.contentRevision, opened.document.sourceText), comparison: opened.comparison
        )
        XCTAssertEqual(refreshed.comparison?.detectedWhileOpen, true)
        XCTAssertEqual(refreshed.comparison?.priorText, original)
        XCTAssertEqual(refreshed.comparison?.currentText, "Third")
        XCTAssertEqual(refreshed.comparison?.currentRevision, refreshed.document.contentRevision)
        let state = await store.documentState(for: id)
        XCTAssertEqual(state?.lastReadRevision, first.contentRevision)

        try await store.clearRetainedSource(for: id)
        let cached = try await WorkspaceDocument.read(id, in: library, reviewStore: store, comparison: refreshed.comparison)
        XCTAssertEqual(cached.comparison?.priorText, original)

        let second = ReviewSnapshotDocument(
            id: id, title: "Plan", format: id.format, contentRevision: opened.document.contentRevision,
            fileSize: opened.document.fileSizeBytes, modifiedAt: nil, filesystemIdentity: nil
        )
        _ = try await store.reconcile(ReviewLibrarySnapshot(libraryID: library.id, documents: [second]))
        _ = try await store.markRead(documentID: id, expectedRevision: second.contentRevision)
        let advanced = try await WorkspaceDocument.read(id, in: library, reviewStore: store, comparison: cached.comparison)
        XCTAssertEqual(advanced.comparison?.priorRevision, second.contentRevision)
        XCTAssertNil(advanced.comparison?.priorText)
    }

    func testComparisonRequiresTwoCompleteSourcesAcrossReaderLimit() async throws {
        let (library, id, url) = try fixture()
        let storage = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: storage) }
        let store = try ReviewInboxStore(storageDirectoryURL: storage)
        let original = String(repeating: "line\n", count: 16_384)
        var bytes = Data(original.utf8)
        bytes.append(Data(repeating: 65, count: DocumentLoader.defaultMaxRenderBytes - bytes.count))
        try bytes.write(to: url)
        let full = try await WorkspaceDocument.read(id, in: library, reviewStore: store, previous: ("original", original))
        XCTAssertEqual(full.comparison?.canDisplayDiff, true)

        bytes.append(65)
        try bytes.write(to: url)
        let large = try await WorkspaceDocument.read(id, in: library, reviewStore: store, comparison: full.comparison)
        XCTAssertTrue(large.document.isTruncatedExcerpt)
        XCTAssertEqual(large.comparison?.canDisplayDiff, false)
        XCTAssertNotNil(large.comparison?.unavailableDescription)
        XCTAssertEqual(large.comparison?.priorText, original)

        try Data("short".utf8).write(to: url)
        let previous = (revision: large.document.contentRevision, text: nil as String?)
        let restored = try await WorkspaceDocument.read(id, in: library, reviewStore: store, previous: previous, comparison: large.comparison)
        XCTAssertEqual(restored.comparison?.canDisplayDiff, true)
        let uncached = try await WorkspaceDocument.read(id, in: library, reviewStore: store, previous: previous)
        XCTAssertTrue(uncached.changedWhileOpen)
        XCTAssertEqual(uncached.comparison?.canDisplayDiff, false)
    }

    func testOversizedExcerptHasWholeFileRevision() async throws {
        let (library, id, url) = try fixture()
        let bytes = Data(repeating: 65, count: DocumentLoader.defaultMaxRenderBytes + 1)
        try bytes.write(to: url)
        let loaded = try await WorkspaceDocument.read(id, in: library).document
        XCTAssertTrue(loaded.isTruncatedExcerpt)
        XCTAssertTrue(loaded.forcesSourceFallback)
        XCTAssertEqual(loaded.sourceText.utf8.count, DocumentLoader.fallbackExcerptBytes)
        XCTAssertEqual(loaded.contentRevision, DocumentRevisionHasher.sha256Hex(data: bytes))
    }

    func testRejectsWrongLibraryAndCancellation() async throws {
        let (library, id, url) = try fixture()
        try Data("Plan".utf8).write(to: url)
        do {
            _ = try await WorkspaceDocument.read(DocumentID(libraryID: UUID(), relativePath: id.relativePath), in: library)
            XCTFail("Mismatched library accepted")
        } catch let error as CocoaError {
            XCTAssertEqual(error.code, .fileReadNoPermission)
        }
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await WorkspaceDocument.read(id, in: library)
        }
        do {
            _ = try await task.value
            XCTFail("Cancelled read succeeded")
        } catch is CancellationError {}
    }
}
