import Darwin
import Foundation
@testable import NeonInkCore
import XCTest

final class EditorDraftConflictTests: XCTestCase {
    private let library = UUID()
    private let files = FileManager.default

    private func draft(_ path: String, version: UInt64 = 1) -> EditorDraft {
        EditorDraft(documentID: DocumentID(libraryID: library, relativePath: path), baseRawData: Data(),
                    editedText: "\(path)-\(version)", version: version)
    }

    func testFailedCommitDoesNotRollBackOverReplacedTarget() async throws {
        let root = try makeTempDirectory()
        defer { try? files.removeItem(at: root) }
        let state = root.appendingPathComponent("state.json")
        let store = EditorDraftStore(stateURL: state)
        let a = draft("A.md"), b = draft("B.md")
        try await store.save(a)
        try await store.save(b)
        let replacement = try JSONEncoder().encode(draft("B.md", version: 2))
        let slot = store.draftFileURL(for: b.documentID)
        await store.setCycleRenameOperationForTesting { index, from, to in
            if index == 0 { return Darwin.rename(from, to) == 0 ? 0 : errno }
            do { try replacement.write(to: slot, options: .atomic) } catch { return EPERM }
            return EIO
        }
        do {
            try await store.applyRenames([a.documentID: b.documentID, b.documentID: a.documentID])
            XCTFail("Expected failed commit")
        } catch EditorDraftStoreError.persistenceFailed("rename staged cycle draft", _) {}
        let before = try directorySnapshot(at: store.draftsDirectoryURL)
        XCTAssertTrue(before.keys.contains(where: EditorDraftStore.isSafeCycleJournalFileName))
        XCTAssertEqual(try Data(contentsOf: slot), replacement)
        let reopened = EditorDraftStore(stateURL: state)
        let loaded = await reopened.loadDraft(for: a.documentID)
        XCTAssertNil(loaded)
        XCTAssertTrue(try directorySnapshot(at: store.draftsDirectoryURL) == before)
    }

    func testOverlappingStoreCannotPublishOrPurgeDuringCycleCommit() async throws {
        let root = try makeTempDirectory()
        defer { try? files.removeItem(at: root) }
        let state = root.appendingPathComponent("state.json")
        let store = EditorDraftStore(stateURL: state)
        let original = draft("A.md")
        try await store.save(original)
        let dir = store.draftsDirectoryURL
        let before = try directorySnapshot(at: dir)
        let fd = Darwin.open(dir.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { return XCTFail("Could not open test directory") }
        defer { Darwin.close(fd) }
        // Hold the publisher lock before staging. A pure reader needs no mutation lock.
        XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0)
        let read = await EditorDraftStore(stateURL: state).loadDraft(for: original.documentID)
        XCTAssertEqual(read, original)
        let next = draft("A.md", version: 2)
        do {
            try await store.save(next)
            XCTFail("Published during transaction")
        } catch EditorDraftStoreError.persistenceFailed("lock draft storage", _) {}
        do {
            try await store.purgeLibrary(library)
            XCTFail("Purged during transaction")
        } catch EditorDraftStoreError.persistenceFailed("lock draft storage", _) {}
        XCTAssertTrue(try directorySnapshot(at: dir) == before)
        XCTAssertEqual(flock(fd, LOCK_UN), 0)
        let saved = try await store.save(next)
        XCTAssertEqual(saved, .saved(next))
    }
}
