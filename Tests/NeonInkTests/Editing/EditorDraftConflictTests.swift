import Darwin
import Foundation
@testable import NeonInkCore
import XCTest

final class EditorDraftConflictTests: XCTestCase {
    private let library = UUID()
    private let files = FileManager.default

    private func draft(_ path: String, version: UInt64 = 1, schema: Int = 1) -> EditorDraft {
        EditorDraft(documentID: DocumentID(libraryID: library, relativePath: path), baseRawData: Data(),
                    editedText: "\(path)-\(version)-\(schema)", version: version, schemaVersion: schema)
    }

    func testConflictingSwapPreservesEveryFileAcrossRestarts() async throws {
        let root = try makeTempDirectory()
        defer { try? files.removeItem(at: root) }
        let a = draft("A.md"), b = draft("B.md")
        for point in 0...2 {
            for replacement in [draft("B.md", version: 2), draft("B.md", version: 3), draft("B.md", schema: 99)] {
                let state = root.appendingPathComponent("\(point)-\(replacement.editedText)/state.json")
                let store = EditorDraftStore(stateURL: state)
                try await store.save(a)
                try await store.save(b)
                let other = EditorDraftStore(stateURL: state)
                _ = await other.loadDraft(for: b.documentID)
                await store.setCycleCrashAfterRenamesForTesting(point)
                do {
                    try await store.applyRenames([a.documentID: b.documentID, b.documentID: a.documentID])
                    XCTFail("Expected interruption")
                } catch EditorDraftStoreError.persistenceFailed("simulated cycle commit crash", _) {}
                if replacement.schemaVersion == 1, point == 0 || replacement.version > 2 {
                    let result = try await other.save(replacement)
                    XCTAssertEqual(result, .saved(replacement))
                } else {
                    try JSONEncoder().encode(replacement).write(to: store.draftFileURL(for: b.documentID), options: .atomic)
                }
                let before = try directorySnapshot(at: store.draftsDirectoryURL)
                for _ in 0..<2 {
                    let reopened = EditorDraftStore(stateURL: state)
                    let loaded = await reopened.loadDraft(for: a.documentID)
                    XCTAssertNil(loaded)
                    XCTAssertTrue(try directorySnapshot(at: store.draftsDirectoryURL) == before)
                }
            }
        }
    }

    func testLegacyJournalRequiresMoveProvenanceAfterStageConsumed() async throws {
        let root = try makeTempDirectory()
        defer { try? files.removeItem(at: root) }
        let a = draft("A.md"), b = draft("B.md")
        for conflict in [false, true] {
            let state = root.appendingPathComponent("\(conflict)/state.json")
            let store = EditorDraftStore(stateURL: state)
            try await store.save(a)
            try await store.save(b)
            await store.setCycleCrashAfterRenamesForTesting(1)
            do {
                try await store.applyRenames([a.documentID: b.documentID, b.documentID: a.documentID])
                XCTFail("Expected interruption")
            } catch EditorDraftStoreError.persistenceFailed("simulated cycle commit crash", _) {}
            let dir = store.draftsDirectoryURL
            let names = try files.contentsOfDirectory(atPath: dir.path)
            let url = dir.appendingPathComponent(try XCTUnwrap(names.first(where: EditorDraftStore.isSafeCycleJournalFileName)))
            var journal = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
            journal["schemaVersion"] = 1
            let entries = try XCTUnwrap(journal["entries"] as? [[String: Any]])
            journal["entries"] = entries.map { $0.filter { !["originalDigest", "stagedDigest"].contains($0.key) } }
            try JSONSerialization.data(withJSONObject: journal).write(to: url, options: .atomic)
            if conflict {
                let slot = store.draftFileURL(for: b.documentID)
                var moved = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: slot)) as? [String: Any])
                moved["editedText"] = "Other edit"
                try JSONSerialization.data(withJSONObject: moved).write(to: slot, options: .atomic)
            }
            let before = try directorySnapshot(at: dir)
            let reopened = EditorDraftStore(stateURL: state)
            let loaded = await reopened.loadDraft(for: b.documentID)
            if conflict {
                XCTAssertNil(loaded)
                XCTAssertTrue(try directorySnapshot(at: dir) == before)
            } else {
                XCTAssertEqual(loaded?.editedText, a.editedText)
                let restored = await reopened.loadDraft(for: a.documentID)
                XCTAssertEqual(restored?.editedText, b.editedText)
                XCTAssertEqual(try files.contentsOfDirectory(atPath: dir.path).count, 2)
            }
        }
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

    func testColdReadDuringStagingAndOrphanCleanupContention() async throws {
        let root = try makeTempDirectory()
        defer { try? files.removeItem(at: root) }
        let state = root.appendingPathComponent("state.json")
        let store = EditorDraftStore(stateURL: state)
        let original = draft("A.md")
        try await store.save(original)
        let dir = store.draftsDirectoryURL
        let fd = try await store.openSafeDraftsDirectoryForWrite()
        defer { Darwin.close(fd) }
        try await store.lockDraftDirectory(fd)

        let transaction = UUID().uuidString.lowercased()
        for (name, stale) in [(".draft.\(UUID().uuidString).tmp", false), (".draft.backup.\(transaction).0.tmp", true),
                              (".draft.stage.\(transaction).0.tmp", true), (".draft.\(UUID().uuidString).tmp", true)] {
            let url = dir.appendingPathComponent(name)
            _ = try await store.stageDraftTempFile(draft("A.md", version: 2), fileName: name, inDirectoryFD: fd)
            if stale { try files.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1)], ofItemAtPath: url.path) }
            let before = try directorySnapshot(at: dir)
            let loaded = await EditorDraftStore(stateURL: state).loadResult(for: original.documentID)
            XCTAssertEqual(loaded, .loaded(original), name)
            let listed = await EditorDraftStore(stateURL: state).listDrafts()
            XCTAssertEqual(listed, [original], name)
            XCTAssertEqual(try directorySnapshot(at: dir), before)
            try files.removeItem(at: url)
        }
    }

    func testColdReadWaitsForLockedCycleJournalBeforeRecovery() async throws {
        let root = try makeTempDirectory()
        defer { try? files.removeItem(at: root) }
        let state = root.appendingPathComponent("state.json")
        let store = EditorDraftStore(stateURL: state)
        let a = draft("A.md"), b = draft("B.md")
        try await store.save(a)
        try await store.save(b)
        await store.setCycleCrashAfterRenamesForTesting(1)
        do {
            try await store.applyRenames([a.documentID: b.documentID, b.documentID: a.documentID])
            XCTFail("Expected interruption")
        } catch EditorDraftStoreError.persistenceFailed("simulated cycle commit crash", _) {}
        let fd = try await store.openSafeDraftsDirectoryForWrite()
        defer { Darwin.close(fd) }
        try await store.lockDraftDirectory(fd)
        let before = try directorySnapshot(at: store.draftsDirectoryURL)
        let reader = EditorDraftStore(stateURL: state)
        let blocked = await reader.loadResult(for: a.documentID)
        guard case .invalid(.unreadableFile) = blocked else { return XCTFail("Read an unfinished swap") }
        XCTAssertEqual(try directorySnapshot(at: store.draftsDirectoryURL), before)
        XCTAssertEqual(flock(fd, LOCK_UN), 0)
        let recovered = await reader.loadDraft(for: a.documentID)
        XCTAssertEqual(recovered?.editedText, b.editedText)
        let other = await reader.loadDraft(for: b.documentID)
        XCTAssertEqual(other?.editedText, a.editedText)
    }

    func testPublicSavePreservesUnsupportedSlotUntilDiscard() async throws {
        let root = try makeTempDirectory()
        defer { try? files.removeItem(at: root) }
        let state = root.appendingPathComponent("state.json")
        let store = EditorDraftStore(stateURL: state)
        let next = draft("A.md", version: 2)
        try await store.save(draft("A.md"))
        let slot = store.draftFileURL(for: next.documentID)
        let future = try JSONEncoder().encode(draft("A.md", schema: 99))
        try future.write(to: slot, options: .atomic)
        let fresh = EditorDraftStore(stateURL: state)
        do {
            try await fresh.save(next)
            XCTFail("Replaced future record")
        } catch EditorDraftStoreError.invalidDraft(.unsupportedSchemaVersion(found: 99, supported: _)) {}
        XCTAssertEqual(try Data(contentsOf: slot), future)
        try await fresh.discard(for: next.documentID)
        let saved = try await fresh.save(next)
        XCTAssertEqual(saved, .saved(next))
    }

    func testASCIIEquivalentBetaSlotAndCollision() async throws {
        let root = try makeTempDirectory()
        defer { try? files.removeItem(at: root) }
        for collision in [true, false] {
            let state = root.appendingPathComponent("\(collision)/state.json")
            let store = EditorDraftStore(stateURL: state)
            let old = draft("K.md"), current = draft("K.md", version: 2)
            try await store.save(current)
            let beta = store.draftsDirectoryURL.appendingPathComponent(EditorDraftStore.betaFileName(for: old.documentID))
            try JSONEncoder().encode(old).write(to: beta)
            if !collision { try files.removeItem(at: store.draftFileURL(for: current.documentID)) }
            let before = try directorySnapshot(at: store.draftsDirectoryURL)
            let reopened = EditorDraftStore(stateURL: state)
            let result = await reopened.loadResult(for: current.documentID)
            XCTAssertEqual(result, collision ? .invalid(.ambiguousDocument) : .loaded(old))
            if collision {
                XCTAssertEqual(try directorySnapshot(at: store.draftsDirectoryURL), before)
            } else {
                XCTAssertFalse(files.fileExists(atPath: beta.path))
                let migrated = await EditorDraftStore(stateURL: state).loadDraft(for: current.documentID)
                XCTAssertEqual(migrated, old)
            }
        }
    }

    func testInvalidCacheDoesNotChangeOwnershipOrPurgeFloor() async throws {
        let root = try makeTempDirectory()
        defer { try? files.removeItem(at: root) }
        for warm in [true, false] {
            let state = root.appendingPathComponent("\(warm)/state.json")
            let store = EditorDraftStore(stateURL: state)
            let original = draft("A.md", version: 5)
            try await store.save(original)
            let slot = store.draftFileURL(for: original.documentID)
            let misplaced = store.draftFileURL(for: DocumentID(libraryID: UUID(), relativePath: "B.md"))
            try files.copyItem(at: slot, to: misplaced)
            var header = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: slot)) as? [String: Any])
            header["editedText"] = nil
            try JSONSerialization.data(withJSONObject: header).write(to: slot, options: .atomic)
            let reopened = EditorDraftStore(stateURL: state)
            if warm { _ = await reopened.listDrafts() }
            let pruned = try await reopened.pruneLibraries(keeping: [library])
            XCTAssertEqual(pruned, 0)
            XCTAssertTrue(files.fileExists(atPath: misplaced.path))
            let purged = try await reopened.purgeLibrary(library)
            XCTAssertEqual(purged, 1)
            let saved = try await reopened.save(draft("A.md", version: 4))
            XCTAssertEqual(saved, .ignoredStale(currentVersion: 5))
            XCTAssertFalse(files.fileExists(atPath: slot.path))
        }
    }

    func testExplicitPurgeRemovesOnlyVerifiedOrphans() async throws {
        let root = try makeTempDirectory()
        defer { try? files.removeItem(at: root) }
        let state = root.appendingPathComponent("state.json")
        let store = EditorDraftStore(stateURL: state)
        let original = draft("A.md")
        try await store.save(original)
        let dir = store.draftsDirectoryURL
        let prefix = ".draft.backup.\(UUID().uuidString.lowercased())."
        let backup = dir.appendingPathComponent(prefix + "0.tmp")
        try files.copyItem(at: store.draftFileURL(for: original.documentID), to: backup)
        let other = EditorDraft(documentID: DocumentID(libraryID: UUID(), relativePath: "B.md"), baseRawData: Data(), editedText: "kept")
        try JSONEncoder().encode(other).write(to: dir.appendingPathComponent(prefix + "1.tmp"))
        try JSONEncoder().encode(draft("A.md", schema: 99)).write(to: dir.appendingPathComponent(prefix + "2.tmp"))
        try JSONEncoder().encode(original).write(to: dir.appendingPathComponent(prefix + "bad.tmp"))
        _ = try await store.sweepStaleTemporaryFiles(olderThan: 0)
        _ = try await store.pruneLibraries(keeping: [library])
        XCTAssertTrue(files.fileExists(atPath: backup.path))
        _ = try await EditorDraftStore(stateURL: state).purgeLibrary(library)
        XCTAssertEqual(Set(try files.contentsOfDirectory(atPath: dir.path)), Set(["1", "2", "bad"].map { prefix + $0 + ".tmp" }))
    }
}
