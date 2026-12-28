import Foundation
@testable import NeonInkCore
import XCTest

final class AnnotationStoreIsolationAndRecoveryTests: XCTestCase {
    // MARK: - Physical Separation, Permissions & No Leaks

    func testPhysicalSeparationPermissionsNoLeaksAndLibraryUntouched() async throws {
        let (workspace, stateURL) = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libraryRoot = workspace.appendingPathComponent("UserLibrary", isDirectory: true)
        try FileManager.default.createDirectory(at: libraryRoot, withIntermediateDirectories: true)
        let docFileURL = libraryRoot.appendingPathComponent("plan.md", isDirectory: false)
        try Data("# Migration Plan\n\nKeep rollback simple.\n".utf8).write(to: docFileURL, options: .atomic)
        let beforeLibrary = try snapshotDirectoryInventory(at: libraryRoot)

        let libID = UUID()
        let docID = DocumentID(libraryID: libID, relativePath: "plan.md")
        let privateAnchor = try captureAnchor(
            in: "Personal thoughts: verify canary metrics before Friday.",
            substring: "verify canary metrics",
            revision: "rev-1"
        )
        let sharedAnchor = try captureAnchor(
            in: "Rollout steps: keep rollback simple and document the command.",
            substring: "keep rollback simple",
            revision: "rev-1"
        )

        let privateStore = PrivateNoteStore(stateURL: stateURL)
        let sharedStore = SharedCommentStore(stateURL: stateURL)

        // Physically separate directories and files, both strictly outside user library.
        XCTAssertNotEqual(privateStore.storageFileURL, sharedStore.storageFileURL)
        XCTAssertNotEqual(
            privateStore.storageFileURL.deletingLastPathComponent(),
            sharedStore.storageFileURL.deletingLastPathComponent()
        )
        XCTAssertFalse(privateStore.storageFileURL.path.hasPrefix(libraryRoot.path))
        XCTAssertFalse(sharedStore.storageFileURL.path.hasPrefix(libraryRoot.path))

        let secretBody = "TOP-SECRET-PERSONAL-NOTE-9f8e7d"
        let sharedBody = "Please document the rollback command."

        let privateNote = try await privateStore.createNote(
            documentID: docID,
            anchor: privateAnchor,
            body: secretBody
        )
        let sharedThread = try await sharedStore.startThread(
            documentID: docID,
            anchor: sharedAnchor,
            body: sharedBody
        )

        // Verify strict owner-only POSIX permissions (0o600 files, 0o700 store directories).
        for fileURL in [privateStore.storageFileURL, sharedStore.storageFileURL] {
            let fileAttrs = try FileManager.default.attributesOfItem(atPath: fileURL.path)
            XCTAssertEqual((fileAttrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)

            let dirAttrs = try FileManager.default.attributesOfItem(
                atPath: fileURL.deletingLastPathComponent().path
            )
            XCTAssertEqual((dirAttrs[.posixPermissions] as? NSNumber)?.intValue, 0o700)
        }

        // Shared store and its file on disk contain zero traces of private note text, quote, or UUID.
        let loadedShared = try await sharedStore.threads(for: docID)
        XCTAssertEqual(loadedShared, [sharedThread])

        let rawSharedJSON = try String(contentsOf: sharedStore.storageFileURL, encoding: .utf8)
        XCTAssertFalse(rawSharedJSON.contains(secretBody))
        XCTAssertFalse(rawSharedJSON.contains(privateNote.id.uuidString))
        XCTAssertFalse(rawSharedJSON.contains("verify canary metrics"))
        XCTAssertTrue(rawSharedJSON.contains(sharedBody))

        // Private store file contains zero traces of shared thread text or UUID.
        let rawPrivateJSON = try String(contentsOf: privateStore.storageFileURL, encoding: .utf8)
        XCTAssertTrue(rawPrivateJSON.contains(secretBody))
        XCTAssertFalse(rawPrivateJSON.contains(sharedBody))
        XCTAssertFalse(rawPrivateJSON.contains(sharedThread.id.uuidString))

        // User library directory is completely untouched.
        XCTAssertEqual(try snapshotDirectoryInventory(at: libraryRoot), beforeLibrary)

        // Error descriptions never expose note or thread IDs.
        let allErrors: [AnnotationStoreError] = [
            .invalidDocumentPath,
            .invalidDocumentRename,
            .invalidAnchor,
            .emptyBody,
            .invalidBody,
            .bodyTooLong(maxCharacters: 100),
            .capacityExceeded(limit: 10),
            .noteNotFound(privateNote.id),
            .threadNotFound(sharedThread.id),
            .corruptedStorage,
            .persistenceFailed
        ]
        for error in allErrors {
            let message = error.localizedDescription
            XCTAssertFalse(message.contains(privateNote.id.uuidString))
            XCTAssertFalse(message.contains(sharedThread.id.uuidString))
        }
    }

    // MARK: - Corrupted Data & Symlink Fail-Closed Handling (Private Notes)

    func testPrivateStoreFailsClosedOnCorruptedFilesAndRecoversViaReset() async throws {
        let (workspace, stateURL) = try makeWorkspace(prefix: "PrivateCorruption")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libID = UUID()
        let docID = DocumentID(libraryID: libID, relativePath: "notes/plan.md")
        let anchor = try captureAnchor(in: "Private corruption test.", substring: "corruption test", revision: "rev-1")

        let store = PrivateNoteStore(stateURL: stateURL)
        _ = try await store.createNote(documentID: docID, anchor: anchor, body: "Initial")

        // Case 1: Malformed JSON.
        let malformed = Data("{not valid json".utf8)
        try malformed.write(to: store.storageFileURL, options: .atomic)
        await assertThrowsCorrupted { _ = try await store.notes(for: docID) }
        await assertThrowsCorrupted { _ = try await store.createNote(documentID: docID, anchor: anchor, body: "Should not overwrite") }
        // Corrupted file must not have been silently overwritten.
        XCTAssertEqual(try Data(contentsOf: store.storageFileURL), malformed)

        // Case 2: Unsupported schema version (future / 0 / boolean).
        for badPayload in [
            "{\"schemaVersion\": 0, \"notes\": []}",
            "{\"schemaVersion\": 99, \"notes\": []}",
            "{\"schemaVersion\": true, \"notes\": []}"
        ] {
            try Data(badPayload.utf8).write(to: store.storageFileURL, options: .atomic)
            await assertThrowsCorrupted { _ = try await store.notes(for: docID) }
        }

        // Case 3: Duplicate note IDs on disk.
        try await store.resetStorage()
        _ = try await store.createNote(documentID: docID, anchor: anchor, body: "Valid")
        let validData = try Data(contentsOf: store.storageFileURL)
        if var root = try JSONSerialization.jsonObject(with: validData) as? [String: Any],
           let notes = root["notes"] as? [Any],
           let first = notes.first {
            root["notes"] = [first, first]
            let duplicatedData = try JSONSerialization.data(withJSONObject: root)
            try duplicatedData.write(to: store.storageFileURL, options: .atomic)
            await assertThrowsCorrupted { _ = try await store.notes(for: docID) }
        } else {
            XCTFail("Expected notes array in persisted JSON")
        }

        // Case 4: Path traversal injected into persisted JSON.
        let badPathData = try editingFirstRecord("notes", in: validData) { note in
            var persistedID = try XCTUnwrap(note["documentID"] as? [String: Any])
            XCTAssertEqual(persistedID["relativePath"] as? String, docID.relativePath)
            persistedID["relativePath"] = "../secret.md"
            note["documentID"] = persistedID
        }
        try badPathData.write(to: store.storageFileURL, options: .atomic)
        await assertThrowsCorrupted { _ = try await store.notes(for: docID) }

        // Case 5: Symlinked notes.json fails closed and explicit resetStorage replaces it safely.
        let decoyFile = workspace.appendingPathComponent("decoy-notes.json", isDirectory: false)
        try validData.write(to: decoyFile, options: .atomic)
        try FileManager.default.removeItem(at: store.storageFileURL)
        try FileManager.default.createSymbolicLink(at: store.storageFileURL, withDestinationURL: decoyFile)

        await assertThrowsCorrupted { _ = try await store.notes(for: docID) }
        await assertThrowsCorrupted { _ = try await store.createNote(documentID: docID, anchor: anchor, body: "Blocked") }

        try await store.resetStorage()
        let recovered = try await store.notes(for: docID)
        XCTAssertTrue(recovered.isEmpty)
    }

    // MARK: - Corrupted Data, Untrusted Authors & Symlink Handling (Shared Comments)

    func testSharedStoreRejectsUntrustedAuthorsCorruptedDataAndSymlinks() async throws {
        let (workspace, stateURL) = try makeWorkspace(prefix: "SharedCorruption")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libID = UUID()
        let docID = DocumentID(libraryID: libID, relativePath: "docs/plan.md")
        let anchor = try captureAnchor(in: "Shared corruption test.", substring: "corruption test", revision: "rev-1")

        let store = SharedCommentStore(stateURL: stateURL)
        _ = try await store.startThread(documentID: docID, anchor: anchor, body: "Legitimate question")
        let validData = try Data(contentsOf: store.storageFileURL)

        // Case 1: Untrusted arbitrary author string in persisted JSON fails closed.
        for untrustedAuthor in ["admin", "system", "Alice", ""] {
            if var root = try JSONSerialization.jsonObject(with: validData) as? [String: Any],
               var threads = root["threads"] as? [[String: Any]],
               var messages = threads[0]["messages"] as? [[String: Any]] {
                messages[0]["author"] = untrustedAuthor
                threads[0]["messages"] = messages
                root["threads"] = threads
                let tampered = try JSONSerialization.data(withJSONObject: root)
                try tampered.write(to: store.storageFileURL, options: .atomic)
                await assertThrowsCorrupted { _ = try await store.threads(for: docID) }
            } else {
                XCTFail("Expected threads/messages structure in persisted JSON")
            }
        }

        // Case 2: Thread with empty messages array fails closed.
        let withoutMessages = try editingFirstRecord("threads", in: validData) { thread in
            XCTAssertEqual((thread["messages"] as? [Any])?.count, 1)
            thread["messages"] = []
        }
        try withoutMessages.write(to: store.storageFileURL, options: .atomic)
        await assertThrowsCorrupted { _ = try await store.threads(for: docID) }

        // Case 3: Unresolved thread with non-nil resolvedAt fails closed.
        let resolvedDateOnly = try editingFirstRecord("threads", in: validData) { thread in
            XCTAssertEqual(thread["isResolved"] as? Bool, false)
            thread["resolvedAt"] = 1_700_000_000
        }
        try resolvedDateOnly.write(to: store.storageFileURL, options: .atomic)
        await assertThrowsCorrupted { _ = try await store.threads(for: docID) }

        // Case 4: Empty message body injected on disk fails closed.
        let blankMessage = try editingFirstRecord("threads", in: validData) { thread in
            var messages = try XCTUnwrap(thread["messages"] as? [[String: Any]])
            XCTAssertEqual(messages.map { $0["body"] as? String }, ["Legitimate question"])
            messages[0]["body"] = "   "
            thread["messages"] = messages
        }
        try blankMessage.write(to: store.storageFileURL, options: .atomic)
        await assertThrowsCorrupted { _ = try await store.threads(for: docID) }

        // Case 5: Symlinked Shared directory fails closed.
        let sharedDir = store.storageFileURL.deletingLastPathComponent()
        let externalDir = workspace.appendingPathComponent("ExternalShared", isDirectory: true)
        try FileManager.default.createDirectory(at: externalDir, withIntermediateDirectories: true)
        try FileManager.default.removeItem(at: sharedDir)
        try FileManager.default.createSymbolicLink(at: sharedDir, withDestinationURL: externalDir)

        await assertThrowsCorrupted { _ = try await store.threads(for: docID) }
        await assertThrowsCorrupted { _ = try await store.startThread(documentID: docID, anchor: anchor, body: "Blocked") }
    }

    // MARK: - Anchor Validation Guard

    func testInvalidPersistedAnchorRejectedByBothStores() async throws {
        let (workspace, stateURL) = try makeWorkspace(prefix: "AnchorValidation")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libID = UUID()
        let docID = DocumentID(libraryID: libID, relativePath: "notes/anchor.md")
        let anchor = try captureAnchor(in: "Valid quote text here.", substring: "Valid quote", revision: "rev-1")

        let privateStore = PrivateNoteStore(stateURL: stateURL)
        let sharedStore = SharedCommentStore(stateURL: stateURL)
        _ = try await privateStore.createNote(documentID: docID, anchor: anchor, body: "Note")
        _ = try await sharedStore.startThread(documentID: docID, anchor: anchor, body: "Question")

        // Blank only the quote, keeping its length and range valid.
        let blankQuote = String(repeating: " ", count: anchor.quote.utf16.count)
        for (url, key) in [(privateStore.storageFileURL, "notes"), (sharedStore.storageFileURL, "threads")] {
            let tampered = try editingFirstRecord(key, in: Data(contentsOf: url)) { record in
                var persisted = try XCTUnwrap(record["anchor"] as? [String: Any])
                XCTAssertEqual(persisted["quote"] as? String, "Valid quote")
                persisted["quote"] = blankQuote
                record["anchor"] = persisted
            }
            try tampered.write(to: url, options: .atomic)
        }
        let reopenedPrivate = PrivateNoteStore(stateURL: stateURL)
        let reopenedShared = SharedCommentStore(stateURL: stateURL)
        await assertThrowsCorrupted { _ = try await reopenedPrivate.notes(for: docID) }
        await assertThrowsCorrupted { _ = try await reopenedShared.threads(for: docID) }

        // Direct creation rejects the same anchor in clean storage.
        let cleanURL = workspace.appendingPathComponent("Clean/state.json")
        let cleanPrivate = PrivateNoteStore(stateURL: cleanURL)
        let cleanShared = SharedCommentStore(stateURL: cleanURL)
        let blankAnchor = TextQuoteAnchor(
            quote: blankQuote, prefix: anchor.prefix, suffix: anchor.suffix,
            anchoredRevision: anchor.anchoredRevision, surface: anchor.surface, utf16Range: anchor.utf16Range
        )
        await assertThrowsError(.invalidAnchor) {
            _ = try await cleanPrivate.createNote(documentID: docID, anchor: blankAnchor, body: "Blocked")
        }
        await assertThrowsError(.invalidAnchor) {
            _ = try await cleanShared.startThread(documentID: docID, anchor: blankAnchor, body: "Blocked")
        }
    }

    // MARK: - Corrupted Tombstones & Fail-Closed Presence Probes

    func testCorruptedTombstonesAndPresenceProbesFailClosedWhilePreservingPhysicalSeparation() async throws {
        let (workspace, stateURL) = try makeWorkspace(prefix: "TombstoneCorruption")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libID = UUID()
        let docID = DocumentID(libraryID: libID, relativePath: "docs/plan.md")
        let rev = DocumentRevisionHasher.sha256Hex(data: Data("Plan content".utf8))
        let anchor = try captureAnchor(in: "Plan content rollback.", substring: "rollback", revision: rev)

        let privateStore = PrivateNoteStore(stateURL: stateURL)
        let sharedStore = SharedCommentStore(stateURL: stateURL)

        let secretBody = "PRIVATE-TOMBSTONE-SECRET-42"
        let sharedBody = "SHARED-TOMBSTONE-QUESTION-99"
        _ = try await privateStore.createNote(documentID: docID, anchor: anchor, body: secretBody)
        _ = try await sharedStore.startThread(documentID: docID, anchor: anchor, body: sharedBody)
        _ = try await privateStore.applyReconciliation(tombstones: [docID: rev])
        _ = try await sharedStore.applyReconciliation(tombstones: [docID: rev])

        // Physical separation holds for tombstones as well.
        let rawPrivate = try String(contentsOf: privateStore.storageFileURL, encoding: .utf8)
        let rawShared = try String(contentsOf: sharedStore.storageFileURL, encoding: .utf8)
        XCTAssertTrue(rawPrivate.contains(secretBody))
        XCTAssertFalse(rawPrivate.contains(sharedBody))
        XCTAssertTrue(rawShared.contains(sharedBody))
        XCTAssertFalse(rawShared.contains(secretBody))

        let validPrivateData = try Data(contentsOf: privateStore.storageFileURL)
        let validSharedData = try Data(contentsOf: sharedStore.storageFileURL)

        // 1. Invalid "tombstones" container type fails closed on both reads and presence probes.
        for badTombstones in ["\"not-an-array\"", "null", "{}"] {
            let badPrivate = Data("{\"schemaVersion\": 1, \"notes\": [], \"tombstones\": \(badTombstones)}".utf8)
            try badPrivate.write(to: privateStore.storageFileURL, options: .atomic)
            await assertThrowsCorrupted { _ = try await privateStore.notes(for: docID) }
            XCTAssertThrowsError(try privateStore.hasRecords(forLibraryID: libID)) {
                XCTAssertEqual($0 as? AnnotationStoreError, .corruptedStorage)
            }

            let badShared = Data("{\"schemaVersion\": 1, \"threads\": [], \"tombstones\": \(badTombstones)}".utf8)
            try badShared.write(to: sharedStore.storageFileURL, options: .atomic)
            await assertThrowsCorrupted { _ = try await sharedStore.threads(for: docID) }
            XCTAssertThrowsError(try sharedStore.hasRecords(forLibraryID: libID)) {
                XCTAssertEqual($0 as? AnnotationStoreError, .corruptedStorage)
            }
        }

        // 2. Duplicate UUID across active and tombstones fails closed.
        if var root = try JSONSerialization.jsonObject(with: validPrivateData) as? [String: Any],
           let tombstones = root["tombstones"] as? [[String: Any]],
           let record = tombstones.first?["record"] {
            root["notes"] = [record]
            let tampered = try JSONSerialization.data(withJSONObject: root)
            try tampered.write(to: privateStore.storageFileURL, options: .atomic)
            await assertThrowsCorrupted { _ = try await privateStore.notes(for: docID) }
            XCTAssertThrowsError(try privateStore.hasRecords(forLibraryID: libID)) {
                XCTAssertEqual($0 as? AnnotationStoreError, .corruptedStorage)
            }
        } else {
            XCTFail("Expected tombstones array in private storage")
        }

        // 3. Untrusted author or invalid deletedRevision inside a tombstoned shared thread fails closed.
        if var root = try JSONSerialization.jsonObject(with: validSharedData) as? [String: Any],
           var tombstones = root["tombstones"] as? [[String: Any]],
           var record = tombstones[0]["record"] as? [String: Any],
           var messages = record["messages"] as? [[String: Any]] {
            messages[0]["author"] = "system"
            record["messages"] = messages
            tombstones[0]["record"] = record
            root["tombstones"] = tombstones
            let tampered = try JSONSerialization.data(withJSONObject: root)
            try tampered.write(to: sharedStore.storageFileURL, options: .atomic)
            await assertThrowsCorrupted { _ = try await sharedStore.threads(for: docID) }
            XCTAssertThrowsError(try sharedStore.hasRecords(forLibraryID: libID)) {
                XCTAssertEqual($0 as? AnnotationStoreError, .corruptedStorage)
            }
        } else {
            XCTFail("Expected tombstones array in shared storage")
        }

        let blankRevision = try editingFirstRecord("tombstones", in: validSharedData) { tombstone in
            XCTAssertEqual(tombstone["deletedRevision"] as? String, rev)
            tombstone["deletedRevision"] = "   "
        }
        try blankRevision.write(to: sharedStore.storageFileURL, options: .atomic)
        await assertThrowsCorrupted { _ = try await sharedStore.threads(for: docID) }
        XCTAssertThrowsError(try sharedStore.hasRecords(forLibraryID: libID)) {
            XCTAssertEqual($0 as? AnnotationStoreError, .corruptedStorage)
        }
    }

    // MARK: - Helpers

    /// Edits the first persisted record. A changed JSON shape fails the test here.
    private func editingFirstRecord(
        _ key: String,
        in data: Data,
        _ edit: (inout [String: Any]) throws -> Void
    ) throws -> Data {
        var root = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        var records = try XCTUnwrap(root[key] as? [[String: Any]])
        var record = try XCTUnwrap(records.first)
        try edit(&record)
        records[0] = record
        root[key] = records
        return try JSONSerialization.data(withJSONObject: root)
    }

    private func assertThrowsCorrupted(
        file: StaticString = #filePath,
        line: UInt = #line,
        _ operation: () async throws -> Void
    ) async {
        await assertThrowsError(.corruptedStorage, "Expected AnnotationStoreError.corruptedStorage", file: file, line: line, operation)
    }
}
