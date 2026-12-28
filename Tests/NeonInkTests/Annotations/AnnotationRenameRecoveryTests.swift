import Foundation
@testable import NeonInkCore
import XCTest

final class AnnotationRenameRecoveryTests: XCTestCase {
    private struct IDs {
        let note: UUID
        let thread: UUID
    }

    private struct Stores {
        let notes: PrivateNoteStore
        let comments: SharedCommentStore

        init(_ url: URL, limit: Int = 1) {
            notes = PrivateNoteStore(stateURL: url, maxNotesPerDocument: limit, maxTotalNotes: 20)
            comments = SharedCommentStore(stateURL: url, maxThreadsPerDocument: limit, maxMessagesPerThread: 10, maxTotalThreads: 20)
        }

        func add(_ document: DocumentID, at time: TimeInterval = 1) async throws -> IDs {
            let anchor = try captureAnchor(in: "Plan", substring: "Plan")
            let date = Date(timeIntervalSince1970: time)
            let note = try await notes.createNote(documentID: document, anchor: anchor, body: "Private", createdAt: date)
            let thread = try await comments.startThread(documentID: document, anchor: anchor, body: "Shared", createdAt: date)
            return IDs(note: note.id, thread: thread.id)
        }

        func check(_ document: DocumentID, _ expected: [IDs], line: UInt = #line) async throws {
            let privateIDs = try await notes.notes(for: document).map(\.id)
            let sharedIDs = try await comments.threads(for: document).map(\.id)
            XCTAssertEqual(privateIDs, expected.map(\.note), line: line)
            XCTAssertEqual(sharedIDs, expected.map(\.thread), line: line)
        }

        func rename(_ pairs: [DocumentID: DocumentID], operation: UUID, count: Int, line: UInt = #line) async throws {
            let staged = Date(timeIntervalSince1970: 2)
            let privateResult = try await notes.applyReconciliation(operationID: operation, stagedAt: staged, renames: pairs)
            let sharedResult = try await comments.applyReconciliation(operationID: operation, stagedAt: staged, renames: pairs)
            XCTAssertEqual(privateResult.renamedCount, count, line: line)
            XCTAssertEqual(sharedResult.renamedCount, count, line: line)
        }
    }

    private let a = DocumentID(libraryID: UUID(), relativePath: "a.md")
    private var b: DocumentID { DocumentID(libraryID: a.libraryID, relativePath: "b.md") }
    private let other = DocumentID(libraryID: UUID(), relativePath: "a.md")

    func testStagedOverflowLeavesBothStoresAndLibrariesIntactAndRetryable() async throws {
        let (root, url) = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("b.md")
        let content = Data("# Plan".utf8)
        try content.write(to: file)
        let stores = Stores(url)
        let source = try await stores.add(a)
        let late = try await stores.add(b, at: 3)
        let separate = try await stores.add(other)
        let files = [stores.notes.storageFileURL, stores.comments.storageFileURL]
        let before = try files.map { try Data(contentsOf: $0) }
        let operation = UUID()
        let staged = Date(timeIntervalSince1970: 2)
        do {
            try await stores.notes.applyReconciliation(operationID: operation, stagedAt: staged, renames: [a: b])
            XCTFail("Expected private capacity error")
        } catch { XCTAssertEqual(error as? AnnotationStoreError, .capacityExceeded(limit: 1)) }
        do {
            try await stores.comments.applyReconciliation(operationID: operation, stagedAt: staged, renames: [a: b])
            XCTFail("Expected shared capacity error")
        } catch { XCTAssertEqual(error as? AnnotationStoreError, .capacityExceeded(limit: 1)) }
        XCTAssertEqual(try files.map { try Data(contentsOf: $0) }, before)
        for reader in [stores, Stores(url)] {
            try await reader.check(a, [source])
            try await reader.check(b, [late])
            try await reader.check(other, [separate])
        }
        try await Stores(url, limit: 2).rename([a: b], operation: operation, count: 1)
        try await Stores(url, limit: 2).check(b, [source, late])
        XCTAssertEqual(try Data(contentsOf: file), content)
    }

    func testRecoverLegacyStagedMergeWithoutRelaxingCreationOrCorruptionChecks() async throws {
        let (root, url) = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: root) }
        // A larger writer produces the bytes a pre-fix staged rename could leave behind.
        let writer = Stores(url, limit: 2)
        let source = try await writer.add(a)
        let late = try await writer.add(b, at: 3)
        let separate = try await writer.add(other)
        try await writer.rename([a: b], operation: UUID(), count: 1)
        let reader = Stores(url)
        try await reader.check(b, [source, late])
        try await reader.check(other, [separate])
        XCTAssertTrue(try reader.notes.hasRecords(forLibraryID: a.libraryID))
        XCTAssertTrue(try reader.comments.hasRecords(forLibraryID: a.libraryID))
        let anchor = try captureAnchor(in: "Plan", substring: "Plan")
        do {
            try await reader.notes.createNote(documentID: b, anchor: anchor)
            XCTFail("Expected private capacity error")
        } catch { XCTAssertEqual(error as? AnnotationStoreError, .capacityExceeded(limit: 1)) }
        do {
            try await reader.comments.startThread(documentID: b, anchor: anchor, body: "Shared")
            XCTFail("Expected shared capacity error")
        } catch { XCTAssertEqual(error as? AnnotationStoreError, .capacityExceeded(limit: 1)) }
        try await reader.notes.deleteNote(documentID: b, noteID: late.note)
        try await reader.comments.deleteThread(documentID: b, threadID: late.thread)
        try await Stores(url).check(b, [source])

        // A staged rename cannot combine two records created at the very same instant.
        _ = try await writer.add(b)
        XCTAssertThrowsError(try reader.notes.hasRecords(forLibraryID: a.libraryID))
        XCTAssertThrowsError(try reader.comments.hasRecords(forLibraryID: a.libraryID))
    }

    func testMixedLibrarySwapReceiptsSurviveSubsetAndPartialReplay() async throws {
        let (root, url) = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: root) }
        let second = DocumentID(libraryID: other.libraryID, relativePath: "b.md")
        let stores = Stores(url)
        let firstA = try await stores.add(a)
        let firstB = try await stores.add(b)
        let secondA = try await stores.add(other)
        let secondB = try await stores.add(second)
        let operation = UUID()
        let both = [a: b, b: a, other: second, second: other]
        try await stores.rename(both, operation: operation, count: 4)
        try await Stores(url).rename([a: b, b: a], operation: operation, count: 0)
        try await Stores(url).rename([other: second, second: other], operation: operation, count: 0)
        let reader = Stores(url)
        try await reader.check(a, [firstB])
        try await reader.check(b, [firstA])
        try await reader.check(other, [secondB])
        try await reader.check(second, [secondA])
        let next = UUID()
        try await reader.rename([a: b, b: a], operation: next, count: 2)
        try await Stores(url).rename(both, operation: next, count: 2)
        try await reader.check(a, [firstA])
        try await reader.check(other, [secondA])
    }

    func testLegacyPaddedRevisionRemainsReadableWithoutMatchingTrimmedRevision() async throws {
        let (root, url) = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: root) }
        let stores = Stores(url)
        let ids = try await stores.add(a)
        for file in [stores.notes.storageFileURL, stores.comments.storageFileURL] {
            let data = try String(contentsOf: file, encoding: .utf8)
            try data.replacingOccurrences(of: "rev-1", with: " rev-1 ").write(to: file, atomically: true, encoding: .utf8)
        }
        try await stores.check(a, [ids])
        try await stores.notes.applyReconciliation(recreated: [a])
        try await stores.comments.applyReconciliation(recreated: [a])
        let reopened = Stores(url)
        try await reopened.notes.applyReconciliation(restores: [a: "rev-1"])
        try await reopened.comments.applyReconciliation(restores: [a: "rev-1"])
        try await reopened.check(a, [])
        XCTAssertTrue(try reopened.notes.hasRecords(forLibraryID: a.libraryID))
        XCTAssertTrue(try reopened.comments.hasRecords(forLibraryID: a.libraryID))
    }

    func testRejectPaddedAnchorRevisionBeforeRecreation() async throws {
        let (root, url) = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: root) }
        let stores = Stores(url)
        let anchor = TextQuoteAnchor(quote: "Plan", prefix: "", suffix: "", anchoredRevision: " v1 ", surface: .markdownSource, utf16Range: NSRange(location: 0, length: 4))
        do {
            try await stores.notes.createNote(documentID: a, anchor: anchor)
            XCTFail("Expected invalid anchor")
        } catch { XCTAssertEqual(error as? AnnotationStoreError, .invalidAnchor) }
        do {
            try await stores.comments.startThread(documentID: a, anchor: anchor, body: "Shared")
            XCTFail("Expected invalid anchor")
        } catch { XCTAssertEqual(error as? AnnotationStoreError, .invalidAnchor) }
        let valid = try await stores.add(a)
        try await stores.notes.applyReconciliation(recreated: [a])
        try await stores.comments.applyReconciliation(recreated: [a])
        let reopened = Stores(url)
        try await reopened.check(a, [])
        try await reopened.notes.applyReconciliation(restores: [a: "rev-1"])
        try await reopened.comments.applyReconciliation(restores: [a: "rev-1"])
        try await Stores(url).check(a, [valid])
    }
}
