import Darwin
import Foundation
@testable import NeonInkCore
import XCTest

final class AnnotationStoreReadTests: XCTestCase {
    private enum ProbeError: Error, Equatable {
        case aborted
    }

    // MARK: - Helpers

    private func makeWorkspace(prefix: String = "AnnotationReadTests") throws -> (workspace: URL, stateURL: URL) {
        let workspace = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        let stateURL = workspace
            .appendingPathComponent("AppSupport", isDirectory: true)
            .appendingPathComponent("state.json", isDirectory: false)
        return (workspace, stateURL)
    }

    private func captureAnchor(
        in text: String,
        substring: String,
        surface: AnchorSurfaceKind = .renderedMarkdown,
        revision: String = "rev-1"
    ) throws -> TextQuoteAnchor {
        let nsRange = (text as NSString).range(of: substring)
        XCTAssertNotEqual(nsRange.location, NSNotFound)
        return try XCTUnwrap(
            TextQuoteAnchor.capture(
                in: text,
                range: nsRange,
                surface: surface,
                revision: revision
            )
        )
    }

    private func statInfo(at url: URL) throws -> stat {
        var st = stat()
        guard Darwin.lstat(url.path, &st) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        return st
    }

    private func rewritePreservingSizeAndMtime(
        at url: URL,
        replacing target: String,
        with replacement: String
    ) throws {
        XCTAssertEqual(target.utf8.count, replacement.utf8.count)
        let beforeStat = try statInfo(at: url)
        let raw = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(raw.contains(target))
        let updated = raw.replacingOccurrences(of: target, with: replacement)
        let updatedData = Data(updated.utf8)
        XCTAssertEqual(Int64(updatedData.count), beforeStat.st_size)

        try updatedData.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)

        var times = [beforeStat.st_atimespec, beforeStat.st_mtimespec]
        let setResult = times.withUnsafeMutableBufferPointer { buffer in
            Darwin.utimensat(AT_FDCWD, url.path, buffer.baseAddress, AT_SYMLINK_NOFOLLOW)
        }
        XCTAssertEqual(setResult, 0)

        let afterStat = try statInfo(at: url)
        XCTAssertEqual(afterStat.st_size, beforeStat.st_size)
        XCTAssertEqual(afterStat.st_mtimespec.tv_sec, beforeStat.st_mtimespec.tv_sec)
        XCTAssertEqual(afterStat.st_mtimespec.tv_nsec, beforeStat.st_mtimespec.tv_nsec)
    }

    // MARK: - Cache Hit Behavior

    func testUnchangedOrdinaryReadsReuseCachedSnapshotWithoutRedundantDecodes() async throws {
        let (workspace, stateURL) = try makeWorkspace(prefix: "ReadCacheHit")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libraryID = UUID()
        let annotatedDoc = DocumentID(libraryID: libraryID, relativePath: "docs/plan.md")
        let emptyDoc = DocumentID(libraryID: libraryID, relativePath: "docs/ordinary.md")
        let anchor = try captureAnchor(
            in: "Rollback requires checking schema versions before switching traffic.",
            substring: "checking schema versions",
            revision: "rev-1"
        )

        let writerPrivate = PrivateNoteStore(stateURL: stateURL)
        let writerShared = SharedCommentStore(stateURL: stateURL)
        let note1 = try await writerPrivate.createNote(
            documentID: annotatedDoc,
            anchor: anchor,
            body: "First note",
            createdAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        let note2 = try await writerPrivate.createNote(
            documentID: annotatedDoc,
            anchor: anchor,
            body: "Second note",
            createdAt: Date(timeIntervalSince1970: 1_700_000_010)
        )
        let thread = try await writerShared.startThread(
            documentID: annotatedDoc,
            anchor: anchor,
            body: "Please clarify rollback order.",
            createdAt: Date(timeIntervalSince1970: 1_700_000_020)
        )

        let readerPrivate = PrivateNoteStore(stateURL: stateURL)
        let readerShared = SharedCommentStore(stateURL: stateURL)

        let emptyNotes = try await readerPrivate.notes(for: emptyDoc)
        let emptyThreads = try await readerShared.threads(for: emptyDoc)
        XCTAssertTrue(emptyNotes.isEmpty)
        XCTAssertTrue(emptyThreads.isEmpty)

        let privateDecodesAfterCold = await readerPrivate.debugDecodeCount
        let sharedDecodesAfterCold = await readerShared.debugDecodeCount
        let privateCachedBytes = await readerPrivate.debugCachedByteCount
        let sharedCachedBytes = await readerShared.debugCachedByteCount
        XCTAssertEqual(privateDecodesAfterCold, 1)
        XCTAssertEqual(sharedDecodesAfterCold, 1)
        XCTAssertGreaterThan(privateCachedBytes, 0)
        XCTAssertGreaterThan(sharedCachedBytes, 0)

        for _ in 0..<5 {
            let emptyN = try await readerPrivate.notes(for: emptyDoc)
            let docN = try await readerPrivate.notes(for: annotatedDoc)
            let singleN = try await readerPrivate.note(documentID: annotatedDoc, noteID: note2.id)
            let allN = try await readerPrivate.allNotes(in: libraryID)
            XCTAssertTrue(emptyN.isEmpty)
            XCTAssertEqual(docN, [note1, note2])
            XCTAssertEqual(singleN, note2)
            XCTAssertEqual(allN, [note1, note2])

            let emptyT = try await readerShared.threads(for: emptyDoc)
            let docT = try await readerShared.threads(for: annotatedDoc)
            let singleT = try await readerShared.thread(documentID: annotatedDoc, threadID: thread.id)
            let allT = try await readerShared.allThreads(in: libraryID)
            XCTAssertTrue(emptyT.isEmpty)
            XCTAssertEqual(docT, [thread])
            XCTAssertEqual(singleT, thread)
            XCTAssertEqual(allT, [thread])
        }

        let privateDecodesAfterWarm = await readerPrivate.debugDecodeCount
        let sharedDecodesAfterWarm = await readerShared.debugDecodeCount
        XCTAssertEqual(privateDecodesAfterWarm, 1)
        XCTAssertEqual(sharedDecodesAfterWarm, 1)
    }

    // MARK: - Interleaved Actor Writes & Deleted Thread Visibility

    func testInterleavedActorWritesAndThreadDeletionStayFreshForMCPReaders() async throws {
        let (workspace, stateURL) = try makeWorkspace(prefix: "InterleavedActors")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libraryID = UUID()
        let docA = DocumentID(libraryID: libraryID, relativePath: "docs/plan-a.md")
        let docB = DocumentID(libraryID: libraryID, relativePath: "docs/plan-b.md")
        let anchor = try captureAnchor(
            in: "Confirm rollback invariants before shipping.",
            substring: "rollback invariants",
            revision: "rev-1"
        )

        let appPrivate = PrivateNoteStore(stateURL: stateURL)
        let observerPrivate = PrivateNoteStore(stateURL: stateURL)
        let appShared = SharedCommentStore(stateURL: stateURL)
        let mcpShared = SharedCommentStore(stateURL: stateURL)

        let note = try await appPrivate.createNote(documentID: docA, anchor: anchor, body: "Initial private")
        let threadA = try await appShared.startThread(documentID: docA, anchor: anchor, body: "Initial shared A")
        let threadB = try await appShared.startThread(documentID: docB, anchor: anchor, body: "Initial shared B")

        // Warm caches on the observer and MCP actor instances.
        let initialObservedNotes = try await observerPrivate.notes(for: docA)
        let initialMCPThreadsA = try await mcpShared.threads(for: docA)
        let initialMCPThreadsB = try await mcpShared.threads(for: docB)
        XCTAssertEqual(initialObservedNotes, [note])
        XCTAssertEqual(initialMCPThreadsA, [threadA])
        XCTAssertEqual(initialMCPThreadsB, [threadB])

        let observerDecodesBefore = await observerPrivate.debugDecodeCount
        let mcpDecodesBefore = await mcpShared.debugDecodeCount
        XCTAssertEqual(observerDecodesBefore, 1)
        XCTAssertEqual(mcpDecodesBefore, 1)

        // Mutate via the app actor instances.
        let updatedNote = try await appPrivate.updateNote(
            documentID: docA,
            noteID: note.id,
            body: "Updated private"
        )
        let repliedThread = try await appShared.reply(
            documentID: docA,
            threadID: threadA.id,
            body: "Follow-up reply",
            author: .human
        )

        // Observer and MCP instances must immediately see fresh disk state.
        let freshNotes = try await observerPrivate.notes(for: docA)
        XCTAssertEqual(freshNotes, [updatedNote])
        let observerDecodesAfterUpdate = await observerPrivate.debugDecodeCount
        XCTAssertEqual(observerDecodesAfterUpdate, 2)

        let freshThreadsA = try await mcpShared.threads(for: docA)
        XCTAssertEqual(freshThreadsA, [repliedThread])
        let mcpDecodesAfterReply = await mcpShared.debugDecodeCount
        XCTAssertEqual(mcpDecodesAfterReply, 2)

        // Delete threadA directly via app store and delete docB via reconciliation.
        try await appShared.deleteThread(documentID: docA, threadID: threadA.id)
        let mcpAfterSingleDelete = try await mcpShared.threads(for: docA)
        let mcpLookupDeleted = try await mcpShared.thread(documentID: docA, threadID: threadA.id)
        XCTAssertTrue(mcpAfterSingleDelete.isEmpty)
        XCTAssertNil(mcpLookupDeleted)

        do {
            _ = try await mcpShared.reply(
                documentID: docA,
                threadID: threadA.id,
                body: "Should not attach to deleted thread",
                author: .agent
            )
            XCTFail("Expected threadNotFound for deleted thread")
        } catch {
            XCTAssertEqual(error as? AnnotationStoreError, .threadNotFound(threadA.id))
        }

        _ = try await appShared.applyReconciliation(deletes: [docB])
        let mcpAllAfterReconcile = try await mcpShared.allThreads(in: libraryID)
        XCTAssertTrue(mcpAllAfterReconcile.isEmpty)
    }

    // MARK: - Same-Mtime & Same-Size External Invalidation

    func testSameMtimeAndSameSizeExternalEditInvalidatesCache() async throws {
        let (workspace, stateURL) = try makeWorkspace(prefix: "SameMtimeInvalidation")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libraryID = UUID()
        let docID = DocumentID(libraryID: libraryID, relativePath: "docs/mtime.md")
        let anchor = try captureAnchor(
            in: "Exact content equality must not rely on file mtime.",
            substring: "Exact content equality",
            revision: "rev-1"
        )

        let privateStore = PrivateNoteStore(stateURL: stateURL)
        let sharedStore = SharedCommentStore(stateURL: stateURL)

        let note = try await privateStore.createNote(documentID: docID, anchor: anchor, body: "private-token-AAAA")
        let thread = try await sharedStore.startThread(documentID: docID, anchor: anchor, body: "shared-token-AAAA")

        // Confirm warm cache hits before external edit.
        let warmNote = try await privateStore.note(documentID: docID, noteID: note.id)
        let warmThread = try await sharedStore.thread(documentID: docID, threadID: thread.id)
        XCTAssertEqual(warmNote?.body, "private-token-AAAA")
        XCTAssertEqual(warmThread?.messages.first?.body, "shared-token-AAAA")
        let privDecodesBefore = await privateStore.debugDecodeCount
        let sharedDecodesBefore = await sharedStore.debugDecodeCount

        // Rewrite both files with identical byte length and identical mtime.
        try rewritePreservingSizeAndMtime(
            at: privateStore.storageFileURL,
            replacing: "private-token-AAAA",
            with: "private-token-BBBB"
        )
        try rewritePreservingSizeAndMtime(
            at: sharedStore.storageFileURL,
            replacing: "shared-token-AAAA",
            with: "shared-token-BBBB"
        )

        let refreshedNote = try await privateStore.note(documentID: docID, noteID: note.id)
        let refreshedThread = try await sharedStore.thread(documentID: docID, threadID: thread.id)
        XCTAssertEqual(refreshedNote?.body, "private-token-BBBB")
        XCTAssertEqual(refreshedThread?.messages.first?.body, "shared-token-BBBB")

        let privDecodesAfter = await privateStore.debugDecodeCount
        let sharedDecodesAfter = await sharedStore.debugDecodeCount
        XCTAssertEqual(privDecodesAfter, privDecodesBefore + 1)
        XCTAssertEqual(sharedDecodesAfter, sharedDecodesBefore + 1)
    }

    // MARK: - Fail-Closed Invalidation on Corruption, Symlinks, Permissions & Deletion

    func testCachedReadsFailClosedOnCorruptionSymlinkPermissionsAndDeletion() async throws {
        let (workspace, stateURL) = try makeWorkspace(prefix: "FailClosedCache")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libraryID = UUID()
        let docID = DocumentID(libraryID: libraryID, relativePath: "docs/safety.md")
        let anchor = try captureAnchor(
            in: "Never return stale cache entries when storage fails validation.",
            substring: "stale cache entries",
            revision: "rev-1"
        )

        let privateStore = PrivateNoteStore(stateURL: stateURL)
        let sharedStore = SharedCommentStore(stateURL: stateURL)

        let note = try await privateStore.createNote(documentID: docID, anchor: anchor, body: "Safe private note")
        let thread = try await sharedStore.startThread(documentID: docID, anchor: anchor, body: "Safe shared thread")

        let validPrivateData = try Data(contentsOf: privateStore.storageFileURL)
        let validSharedData = try Data(contentsOf: sharedStore.storageFileURL)

        // Warm both caches and verify retained bytes > 0.
        let initialNotes = try await privateStore.notes(for: docID)
        let initialThreads = try await sharedStore.threads(for: docID)
        XCTAssertEqual(initialNotes, [note])
        XCTAssertEqual(initialThreads, [thread])
        let initialPrivateCache = await privateStore.debugCachedByteCount
        let initialSharedCache = await sharedStore.debugCachedByteCount
        XCTAssertGreaterThan(initialPrivateCache, 0)
        XCTAssertGreaterThan(initialSharedCache, 0)

        // 1. Corruption invalidates cache and fails closed.
        try Data("{corrupt".utf8).write(to: privateStore.storageFileURL, options: .atomic)
        try Data("{corrupt".utf8).write(to: sharedStore.storageFileURL, options: .atomic)
        await assertThrowsError(.corruptedStorage) { _ = try await privateStore.notes(for: docID) }
        await assertThrowsError(.corruptedStorage) { _ = try await sharedStore.threads(for: docID) }
        let privateCacheAfterCorrupt = await privateStore.debugCachedByteCount
        let sharedCacheAfterCorrupt = await sharedStore.debugCachedByteCount
        XCTAssertEqual(privateCacheAfterCorrupt, 0)
        XCTAssertEqual(sharedCacheAfterCorrupt, 0)

        // Restore valid files and re-warm caches.
        try validPrivateData.write(to: privateStore.storageFileURL, options: .atomic)
        try validSharedData.write(to: sharedStore.storageFileURL, options: .atomic)
        let restoredNotes = try await privateStore.notes(for: docID)
        let restoredThreads = try await sharedStore.threads(for: docID)
        XCTAssertEqual(restoredNotes, [note])
        XCTAssertEqual(restoredThreads, [thread])

        // 2. Symlink replacement invalidates cache and fails closed.
        let decoyPrivate = workspace.appendingPathComponent("decoy-private.json")
        let decoyShared = workspace.appendingPathComponent("decoy-shared.json")
        try validPrivateData.write(to: decoyPrivate, options: .atomic)
        try validSharedData.write(to: decoyShared, options: .atomic)
        try FileManager.default.removeItem(at: privateStore.storageFileURL)
        try FileManager.default.removeItem(at: sharedStore.storageFileURL)
        try FileManager.default.createSymbolicLink(at: privateStore.storageFileURL, withDestinationURL: decoyPrivate)
        try FileManager.default.createSymbolicLink(at: sharedStore.storageFileURL, withDestinationURL: decoyShared)

        await assertThrowsError(.corruptedStorage) { _ = try await privateStore.notes(for: docID) }
        await assertThrowsError(.corruptedStorage) { _ = try await sharedStore.threads(for: docID) }
        let privateCacheAfterSymlink = await privateStore.debugCachedByteCount
        let sharedCacheAfterSymlink = await sharedStore.debugCachedByteCount
        XCTAssertEqual(privateCacheAfterSymlink, 0)
        XCTAssertEqual(sharedCacheAfterSymlink, 0)

        // Restore regular files and re-warm caches.
        try FileManager.default.removeItem(at: privateStore.storageFileURL)
        try FileManager.default.removeItem(at: sharedStore.storageFileURL)
        try validPrivateData.write(to: privateStore.storageFileURL, options: .atomic)
        try validSharedData.write(to: sharedStore.storageFileURL, options: .atomic)
        _ = try await privateStore.notes(for: docID)
        _ = try await sharedStore.threads(for: docID)

        // 3. Unreadable file permissions invalidate cache and fail closed (non-root only).
        if Darwin.geteuid() != 0 {
            try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: privateStore.storageFileURL.path)
            try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: sharedStore.storageFileURL.path)
            defer {
                try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: privateStore.storageFileURL.path)
                try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: sharedStore.storageFileURL.path)
            }

            await assertThrowsError(.persistenceFailed) { _ = try await privateStore.notes(for: docID) }
            await assertThrowsError(.persistenceFailed) { _ = try await sharedStore.threads(for: docID) }
            let privateCacheAfterPerm = await privateStore.debugCachedByteCount
            let sharedCacheAfterPerm = await sharedStore.debugCachedByteCount
            XCTAssertEqual(privateCacheAfterPerm, 0)
            XCTAssertEqual(sharedCacheAfterPerm, 0)

            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: privateStore.storageFileURL.path)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: sharedStore.storageFileURL.path)
            _ = try await privateStore.notes(for: docID)
            _ = try await sharedStore.threads(for: docID)
        }

        // 4. External file deletion returns empty and drops cached memory.
        try FileManager.default.removeItem(at: privateStore.storageFileURL)
        try FileManager.default.removeItem(at: sharedStore.storageFileURL)
        let notesAfterDelete = try await privateStore.notes(for: docID)
        let threadsAfterDelete = try await sharedStore.threads(for: docID)
        XCTAssertTrue(notesAfterDelete.isEmpty)
        XCTAssertTrue(threadsAfterDelete.isEmpty)
        let privateCacheAfterDelete = await privateStore.debugCachedByteCount
        let sharedCacheAfterDelete = await sharedStore.debugCachedByteCount
        XCTAssertEqual(privateCacheAfterDelete, 0)
        XCTAssertEqual(sharedCacheAfterDelete, 0)
    }

    // MARK: - Memory Cap & Aborted Reply Isolation

    func testOversizedPayloadExceedingCacheCapReadsAccuratelyWithoutRetainingMemory() async throws {
        let (workspace, stateURL) = try makeWorkspace(prefix: "CacheMemoryCap")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libraryID = UUID()
        let docID = DocumentID(libraryID: libraryID, relativePath: "docs/capped.md")
        let anchor = try captureAnchor(
            in: "Oversized payloads bypass cache retention cleanly.",
            substring: "Oversized payloads",
            revision: "rev-1"
        )

        let privateStore = PrivateNoteStore(
            stateURL: stateURL,
            maxNotesPerDocument: AnnotationLimits.maxNotesPerDocument,
            maxTotalNotes: AnnotationLimits.maxTotalNotes,
            maxCachedBytes: 64
        )
        let sharedStore = SharedCommentStore(
            stateURL: stateURL,
            maxThreadsPerDocument: AnnotationLimits.maxThreadsPerDocument,
            maxMessagesPerThread: AnnotationLimits.maxMessagesPerThread,
            maxTotalThreads: AnnotationLimits.maxTotalThreads,
            maxCachedBytes: 64
        )

        let note = try await privateStore.createNote(documentID: docID, anchor: anchor, body: "Uncached private note")
        let thread = try await sharedStore.startThread(documentID: docID, anchor: anchor, body: "Uncached shared thread")

        let privCachedAfterWrite = await privateStore.debugCachedByteCount
        let sharedCachedAfterWrite = await sharedStore.debugCachedByteCount
        XCTAssertEqual(privCachedAfterWrite, 0)
        XCTAssertEqual(sharedCachedAfterWrite, 0)

        let n1 = try await privateStore.notes(for: docID)
        let n2 = try await privateStore.note(documentID: docID, noteID: note.id)
        let t1 = try await sharedStore.threads(for: docID)
        let t2 = try await sharedStore.thread(documentID: docID, threadID: thread.id)
        XCTAssertEqual(n1, [note])
        XCTAssertEqual(n2, note)
        XCTAssertEqual(t1, [thread])
        XCTAssertEqual(t2, thread)

        let privDecodes = await privateStore.debugDecodeCount
        let sharedDecodes = await sharedStore.debugDecodeCount
        let privCachedAfterRead = await privateStore.debugCachedByteCount
        let sharedCachedAfterRead = await sharedStore.debugCachedByteCount
        XCTAssertEqual(privDecodes, 2)
        XCTAssertEqual(sharedDecodes, 2)
        XCTAssertEqual(privCachedAfterRead, 0)
        XCTAssertEqual(sharedCachedAfterRead, 0)
    }

    func testAbortedReplyBeforePersistDoesNotPolluteCache() async throws {
        let (workspace, stateURL) = try makeWorkspace(prefix: "AbortedReplyCache")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libraryID = UUID()
        let docID = DocumentID(libraryID: libraryID, relativePath: "docs/aborted.md")
        let anchor = try captureAnchor(
            in: "Aborted writes must leave cache and disk untouched.",
            substring: "Aborted writes",
            revision: "rev-1"
        )

        let store = SharedCommentStore(stateURL: stateURL)
        let thread = try await store.startThread(documentID: docID, anchor: anchor, body: "Original question")

        do {
            _ = try await store.reply(
                documentID: docID,
                threadID: thread.id,
                body: "Uncommitted reply",
                author: .agent,
                beforePersist: {
                    throw ProbeError.aborted
                }
            )
            XCTFail("Expected ProbeError.aborted")
        } catch {
            XCTAssertEqual(error as? ProbeError, .aborted)
        }

        let loaded = try await store.threads(for: docID)
        XCTAssertEqual(loaded, [thread])
    }

    func testTombstoneAndRestoreInvalidateInterleavedMCPReadersAndPresenceProbeHitsCache() async throws {
        let (workspace, stateURL) = try makeWorkspace(prefix: "TombstoneCacheAndMCP")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libraryID = UUID()
        let otherLibraryID = UUID()
        let docA = DocumentID(libraryID: libraryID, relativePath: "docs/plan.md")
        let revA = DocumentRevisionHasher.sha256Hex(data: Data("Plan content".utf8))
        let anchor = try captureAnchor(
            in: "Plan content with rollback details.",
            substring: "rollback details",
            revision: revA
        )

        let appShared = SharedCommentStore(stateURL: stateURL)
        let mcpShared = SharedCommentStore(stateURL: stateURL)

        let thread = try await appShared.startThread(documentID: docA, anchor: anchor, body: "Explain rollback.")
        let initialMCPThreads = try await mcpShared.threads(for: docA)
        XCTAssertEqual(initialMCPThreads, [thread])
        let decodesBeforeTombstone = await mcpShared.debugDecodeCount
        XCTAssertEqual(decodesBeforeTombstone, 1)

        // Tombstone via app actor -> MCP actor immediately hides the thread on read and rejects reply.
        let tombstoneRes = try await appShared.applyReconciliation(tombstones: [docA: revA])
        XCTAssertEqual(tombstoneRes.tombstonedCount, 1)

        let mcpHiddenThreads = try await mcpShared.threads(for: docA)
        let mcpHiddenSingle = try await mcpShared.thread(documentID: docA, threadID: thread.id)
        let mcpHiddenAll = try await mcpShared.allThreads(in: libraryID)
        XCTAssertTrue(mcpHiddenThreads.isEmpty)
        XCTAssertNil(mcpHiddenSingle)
        XCTAssertTrue(mcpHiddenAll.isEmpty)

        let decodesAfterTombstone = await mcpShared.debugDecodeCount
        XCTAssertEqual(decodesAfterTombstone, 2)

        // Presence probe detects tombstoned data and reuses the warm read cache without extra decodes.
        for _ in 0..<3 {
            let hasLib = try await mcpShared.hasRecords(forLibrary: libraryID)
            let hasOther = try await mcpShared.hasRecords(forLibrary: otherLibraryID)
            XCTAssertTrue(hasLib)
            XCTAssertFalse(hasOther)
        }
        let decodesAfterPresenceProbes = await mcpShared.debugDecodeCount
        XCTAssertEqual(decodesAfterPresenceProbes, 2)

        do {
            _ = try await mcpShared.reply(
                documentID: docA,
                threadID: thread.id,
                body: "Must not attach while tombstoned",
                author: .agent
            )
            XCTFail("Expected threadNotFound for tombstoned thread")
        } catch {
            XCTAssertEqual(error as? AnnotationStoreError, .threadNotFound(thread.id))
        }

        // Restore exact revision -> MCP actor immediately sees the thread again and can reply.
        let restoreRes = try await appShared.applyReconciliation(restores: [docA: revA])
        XCTAssertEqual(restoreRes.restoredCount, 1)

        let mcpRestoredThreads = try await mcpShared.threads(for: docA)
        XCTAssertEqual(mcpRestoredThreads, [thread])
        let replied = try await mcpShared.reply(
            documentID: docA,
            threadID: thread.id,
            body: "Added rollback steps.",
            author: .agent
        )
        XCTAssertEqual(replied.messages.count, 2)
    }

    // MARK: - Helper Assertion

    private func assertThrowsError(
        _ expected: AnnotationStoreError,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ operation: () async throws -> Void
    ) async {
        do {
            try await operation()
            XCTFail("Expected \(expected)", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? AnnotationStoreError, expected, file: file, line: line)
        }
    }
}
