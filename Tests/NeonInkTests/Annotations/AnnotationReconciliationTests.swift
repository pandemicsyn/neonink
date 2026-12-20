import Foundation
@testable import NeonInkCore
import XCTest

final class AnnotationReconciliationTests: XCTestCase {
    // MARK: - Helpers

    private func makeWorkspace(prefix: String = "AnnotationReconciliationTests") throws -> (workspace: URL, stateURL: URL) {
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
        XCTAssertNotEqual(nsRange.location, NSNotFound, "Expected substring in sample text")
        return try XCTUnwrap(
            TextQuoteAnchor.capture(
                in: text,
                range: nsRange,
                surface: surface,
                revision: revision
            )
        )
    }

    // MARK: - Swaps, Cycles & Metadata Preservation

    func testSwapsAndThreeWayCyclesPreserveIDsTimestampsMessagesAndUntouchedDocs() async throws {
        let (workspace, stateURL) = try makeWorkspace(prefix: "SwapAndCycle")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libID = UUID()
        let otherLibID = UUID()
        let docA = DocumentID(libraryID: libID, relativePath: "a.md")
        let docB = DocumentID(libraryID: libID, relativePath: "b.md")
        let docC = DocumentID(libraryID: libID, relativePath: "c.md")
        let docKeep = DocumentID(libraryID: libID, relativePath: "keep.md")
        let docOtherLib = DocumentID(libraryID: otherLibID, relativePath: "a.md")

        let anchorA = try captureAnchor(in: "Alpha passage text.", substring: "Alpha passage", revision: "rev-a")
        let anchorB = try captureAnchor(in: "Beta passage text.", substring: "Beta passage", revision: "rev-b")
        let anchorC = try captureAnchor(in: "Gamma passage text.", substring: "Gamma passage", revision: "rev-c")
        let anchorKeep = try captureAnchor(in: "Keep passage text.", substring: "Keep passage", revision: "rev-k")

        let t1 = Date(timeIntervalSince1970: 1_700_100_000)
        let t2 = Date(timeIntervalSince1970: 1_700_100_020)
        let t3 = Date(timeIntervalSince1970: 1_700_100_040)
        let t4 = Date(timeIntervalSince1970: 1_700_100_060)

        let privateStore = PrivateNoteStore(stateURL: stateURL)
        let sharedStore = SharedCommentStore(stateURL: stateURL)

        let noteA = try await privateStore.createNote(documentID: docA, anchor: anchorA, body: "Note A", createdAt: t1)
        let noteB = try await privateStore.createNote(documentID: docB, anchor: anchorB, body: "Note B", createdAt: t2)
        let noteC = try await privateStore.createNote(documentID: docC, anchor: anchorC, body: "", createdAt: t3)
        let noteKeep = try await privateStore.createNote(documentID: docKeep, anchor: anchorKeep, body: "Keep", createdAt: t4)
        let noteOther = try await privateStore.createNote(documentID: docOtherLib, anchor: anchorA, body: "Other lib", createdAt: t1)

        var threadA = try await sharedStore.startThread(documentID: docA, anchor: anchorA, body: "Question A", createdAt: t1)
        threadA = try await sharedStore.reply(
            documentID: docA,
            threadID: threadA.id,
            body: "Agent reply A",
            author: .agent,
            createdAt: t2
        )
        threadA = try await sharedStore.resolveThread(documentID: docA, threadID: threadA.id, resolvedAt: t3)
        let threadB = try await sharedStore.startThread(documentID: docB, anchor: anchorB, body: "Question B", createdAt: t2)
        let threadC = try await sharedStore.startThread(documentID: docC, anchor: anchorC, body: "Question C", createdAt: t3)
        let threadKeep = try await sharedStore.startThread(documentID: docKeep, anchor: anchorKeep, body: "Keep Q", createdAt: t4)
        let threadOther = try await sharedStore.startThread(documentID: docOtherLib, anchor: anchorA, body: "Other Q", createdAt: t1)

        // 2-way swap: A <-> B
        let swapPrivateResult = try await privateStore.applyReconciliation(
            deletes: [],
            renames: [docA: docB, docB: docA]
        )
        XCTAssertEqual(swapPrivateResult, AnnotationReconciliationResult(deletedCount: 0, renamedCount: 2))

        let swapSharedResult = try await sharedStore.applyReconciliation(
            deletes: [],
            renames: [docA: docB, docB: docA]
        )
        XCTAssertEqual(swapSharedResult, AnnotationReconciliationResult(deletedCount: 0, renamedCount: 2))

        let privateAtA = try await privateStore.notes(for: docA)
        let privateAtB = try await privateStore.notes(for: docB)
        XCTAssertEqual(privateAtA.count, 1)
        XCTAssertEqual(privateAtA[0].id, noteB.id)
        XCTAssertEqual(privateAtA[0].createdAt, noteB.createdAt)
        XCTAssertEqual(privateAtA[0].updatedAt, noteB.updatedAt)
        XCTAssertEqual(privateAtA[0].body, noteB.body)
        XCTAssertEqual(privateAtB.count, 1)
        XCTAssertEqual(privateAtB[0].id, noteA.id)
        XCTAssertEqual(privateAtB[0].createdAt, noteA.createdAt)

        let sharedAtA = try await sharedStore.threads(for: docA)
        let sharedAtB = try await sharedStore.threads(for: docB)
        XCTAssertEqual(sharedAtA.count, 1)
        XCTAssertEqual(sharedAtA[0].id, threadB.id)
        XCTAssertEqual(sharedAtA[0].messages, threadB.messages)
        XCTAssertEqual(sharedAtB.count, 1)
        XCTAssertEqual(sharedAtB[0].id, threadA.id)
        XCTAssertEqual(sharedAtB[0].messages, threadA.messages)
        XCTAssertEqual(sharedAtB[0].isResolved, true)
        XCTAssertEqual(sharedAtB[0].resolvedAt, t3)
        XCTAssertEqual(sharedAtB[0].createdAt, threadA.createdAt)
        XCTAssertEqual(sharedAtB[0].updatedAt, threadA.updatedAt)

        // 3-way cycle: A -> B -> C -> A (noteB at A -> B, noteA at B -> C, noteC at C -> A)
        let cyclePrivateResult = try await privateStore.applyReconciliation(
            deletes: [],
            renames: [docA: docB, docB: docC, docC: docA]
        )
        XCTAssertEqual(cyclePrivateResult, AnnotationReconciliationResult(deletedCount: 0, renamedCount: 3))

        let cycleSharedResult = try await sharedStore.applyReconciliation(
            deletes: [],
            renames: [docA: docB, docB: docC, docC: docA]
        )
        XCTAssertEqual(cycleSharedResult, AnnotationReconciliationResult(deletedCount: 0, renamedCount: 3))

        let cycledPrivateA = try await privateStore.notes(for: docA)
        let cycledPrivateB = try await privateStore.notes(for: docB)
        let cycledPrivateC = try await privateStore.notes(for: docC)
        let keptPrivate = try await privateStore.notes(for: docKeep)
        let otherPrivate = try await privateStore.notes(for: docOtherLib)
        XCTAssertEqual(cycledPrivateA.map(\.id), [noteC.id])
        XCTAssertEqual(cycledPrivateB.map(\.id), [noteB.id])
        XCTAssertEqual(cycledPrivateC.map(\.id), [noteA.id])
        XCTAssertEqual(keptPrivate, [noteKeep])
        XCTAssertEqual(otherPrivate, [noteOther])

        let cycledSharedA = try await sharedStore.threads(for: docA)
        let cycledSharedB = try await sharedStore.threads(for: docB)
        let cycledSharedC = try await sharedStore.threads(for: docC)
        let keptShared = try await sharedStore.threads(for: docKeep)
        let otherShared = try await sharedStore.threads(for: docOtherLib)
        XCTAssertEqual(cycledSharedA.map(\.id), [threadC.id])
        XCTAssertEqual(cycledSharedB.map(\.id), [threadB.id])
        XCTAssertEqual(cycledSharedC.map(\.id), [threadA.id])
        XCTAssertEqual(keptShared, [threadKeep])
        XCTAssertEqual(otherShared, [threadOther])

        // Persisted JSON never contains staging paths.
        let rawPrivate = try String(contentsOf: privateStore.storageFileURL, encoding: .utf8)
        let rawShared = try String(contentsOf: sharedStore.storageFileURL, encoding: .utf8)
        XCTAssertFalse(rawPrivate.contains("__neonink_rename_staging__"))
        XCTAssertFalse(rawShared.contains("__neonink_rename_staging__"))
    }

    // MARK: - Chains, Overwritten Targets & Unannotated Sources

    func testChainsAndOverwrittenTargetsDeleteStaleDestinationEvenWhenSourceIsUnannotated() async throws {
        let (workspace, stateURL) = try makeWorkspace(prefix: "ChainsAndOverwrites")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libID = UUID()
        let docA = DocumentID(libraryID: libID, relativePath: "chain/a.md")
        let docB = DocumentID(libraryID: libID, relativePath: "chain/b.md")
        let docC = DocumentID(libraryID: libID, relativePath: "chain/c.md")
        let unannotatedSrc = DocumentID(libraryID: libID, relativePath: "overwrite/unannotated.md")
        let staleTarget = DocumentID(libraryID: libID, relativePath: "overwrite/stale.md")

        let anchor = try captureAnchor(in: "Sample paragraph for overwrite test.", substring: "Sample paragraph", revision: "rev-1")
        let privateStore = PrivateNoteStore(stateURL: stateURL)
        let sharedStore = SharedCommentStore(stateURL: stateURL)

        // Chain A -> B -> C where A is annotated, B is unannotated, and C has stale annotations.
        // Plus unannotatedSrc -> staleTarget where staleTarget has stale annotations.
        let noteA = try await privateStore.createNote(documentID: docA, anchor: anchor, body: "From A")
        _ = try await privateStore.createNote(documentID: docC, anchor: anchor, body: "Stale C")
        _ = try await privateStore.createNote(documentID: staleTarget, anchor: anchor, body: "Stale Target")

        let threadA = try await sharedStore.startThread(documentID: docA, anchor: anchor, body: "Thread from A")
        _ = try await sharedStore.startThread(documentID: docC, anchor: anchor, body: "Stale thread C")
        _ = try await sharedStore.startThread(documentID: staleTarget, anchor: anchor, body: "Stale target thread")

        let renames: [DocumentID: DocumentID] = [
            docA: docB,
            docB: docC,
            unannotatedSrc: staleTarget
        ]

        let privateResult = try await privateStore.applyReconciliation(deletes: [], renames: renames)
        XCTAssertEqual(privateResult, AnnotationReconciliationResult(deletedCount: 2, renamedCount: 1))

        let sharedResult = try await sharedStore.applyReconciliation(deletes: [], renames: renames)
        XCTAssertEqual(sharedResult, AnnotationReconciliationResult(deletedCount: 2, renamedCount: 1))

        let privateA = try await privateStore.notes(for: docA)
        let privateB = try await privateStore.notes(for: docB)
        let privateC = try await privateStore.notes(for: docC)
        let privateTarget = try await privateStore.notes(for: staleTarget)
        XCTAssertTrue(privateA.isEmpty)
        XCTAssertEqual(privateB.map(\.id), [noteA.id])
        XCTAssertTrue(privateC.isEmpty, "Unannotated B moving onto C must drop C's stale notes.")
        XCTAssertTrue(privateTarget.isEmpty, "Unannotated source overwriting target must drop stale target notes.")

        let sharedA = try await sharedStore.threads(for: docA)
        let sharedB = try await sharedStore.threads(for: docB)
        let sharedC = try await sharedStore.threads(for: docC)
        let sharedTarget = try await sharedStore.threads(for: staleTarget)
        XCTAssertTrue(sharedA.isEmpty)
        XCTAssertEqual(sharedB.map(\.id), [threadA.id])
        XCTAssertTrue(sharedC.isEmpty, "Unannotated B moving onto C must drop C's stale threads.")
        XCTAssertTrue(sharedTarget.isEmpty, "Unannotated source overwriting target must drop stale target threads.")
    }

    // MARK: - Recreation & New File at Old Path

    func testRecreationAndNewFileAtOldPathNeverDropsIncomingRenameSources() async throws {
        let (workspace, stateURL) = try makeWorkspace(prefix: "RecreationAndRename")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libID = UUID()
        let oldPath = DocumentID(libraryID: libID, relativePath: "old.md")
        let movedPath = DocumentID(libraryID: libID, relativePath: "moved.md")
        let overwrittenPath = DocumentID(libraryID: libID, relativePath: "overwritten.md")
        let incomingPath = DocumentID(libraryID: libID, relativePath: "incoming.md")
        let recreatedPath = DocumentID(libraryID: libID, relativePath: "recreated.md")

        let anchor = try captureAnchor(in: "Document text for recreation checks.", substring: "recreation checks", revision: "rev-1")
        let privateStore = PrivateNoteStore(stateURL: stateURL)
        let sharedStore = SharedCommentStore(stateURL: stateURL)

        let movedNote = try await privateStore.createNote(documentID: oldPath, anchor: anchor, body: "Moves to moved.md")
        let incomingNote = try await privateStore.createNote(documentID: incomingPath, anchor: anchor, body: "Moves to overwritten.md")
        _ = try await privateStore.createNote(documentID: overwrittenPath, anchor: anchor, body: "Stale overwritten")
        _ = try await privateStore.createNote(documentID: recreatedPath, anchor: anchor, body: "Stale recreated")

        let movedThread = try await sharedStore.startThread(documentID: oldPath, anchor: anchor, body: "Thread moves")
        let incomingThread = try await sharedStore.startThread(documentID: incomingPath, anchor: anchor, body: "Thread incoming")
        _ = try await sharedStore.startThread(documentID: overwrittenPath, anchor: anchor, body: "Thread stale overwritten")
        _ = try await sharedStore.startThread(documentID: recreatedPath, anchor: anchor, body: "Thread stale recreated")

        // Batch combines:
        // - oldPath -> movedPath while oldPath is also listed in deletes (new file at old path)
        // - incomingPath -> overwrittenPath while overwrittenPath is also listed in deletes
        // - recreatedPath in deletes with no incoming rename
        let deletes: Set<DocumentID> = [oldPath, overwrittenPath, recreatedPath]
        let renames: [DocumentID: DocumentID] = [
            oldPath: movedPath,
            incomingPath: overwrittenPath
        ]

        let privateResult = try await privateStore.applyReconciliation(deletes: deletes, renames: renames)
        XCTAssertEqual(privateResult, AnnotationReconciliationResult(deletedCount: 2, renamedCount: 2))

        let sharedResult = try await sharedStore.applyReconciliation(deletes: deletes, renames: renames)
        XCTAssertEqual(sharedResult, AnnotationReconciliationResult(deletedCount: 2, renamedCount: 2))

        let privateOld = try await privateStore.notes(for: oldPath)
        let privateMoved = try await privateStore.notes(for: movedPath)
        let privateIncoming = try await privateStore.notes(for: incomingPath)
        let privateOverwritten = try await privateStore.notes(for: overwrittenPath)
        let privateRecreated = try await privateStore.notes(for: recreatedPath)
        XCTAssertTrue(privateOld.isEmpty)
        XCTAssertEqual(privateMoved.map(\.id), [movedNote.id])
        XCTAssertTrue(privateIncoming.isEmpty)
        XCTAssertEqual(privateOverwritten.map(\.id), [incomingNote.id])
        XCTAssertTrue(privateRecreated.isEmpty)

        let sharedOld = try await sharedStore.threads(for: oldPath)
        let sharedMoved = try await sharedStore.threads(for: movedPath)
        let sharedIncoming = try await sharedStore.threads(for: incomingPath)
        let sharedOverwritten = try await sharedStore.threads(for: overwrittenPath)
        let sharedRecreated = try await sharedStore.threads(for: recreatedPath)
        XCTAssertTrue(sharedOld.isEmpty)
        XCTAssertEqual(sharedMoved.map(\.id), [movedThread.id])
        XCTAssertTrue(sharedIncoming.isEmpty)
        XCTAssertEqual(sharedOverwritten.map(\.id), [incomingThread.id])
        XCTAssertTrue(sharedRecreated.isEmpty)
    }

    // MARK: - Invalid Batches Never Half-Applied

    func testInvalidBatchesFailBeforeMutationAndLeaveBothStoresUntouched() async throws {
        let (workspace, stateURL) = try makeWorkspace(prefix: "InvalidBatch")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libA = UUID()
        let libB = UUID()
        let docA = DocumentID(libraryID: libA, relativePath: "a.md")
        let docB = DocumentID(libraryID: libA, relativePath: "b.md")
        let docC = DocumentID(libraryID: libA, relativePath: "c.md")
        let docOtherLib = DocumentID(libraryID: libB, relativePath: "x.md")
        let badDoc = DocumentID(libraryID: libA, relativePath: "../escape.md")

        let privateStore = PrivateNoteStore(stateURL: stateURL)
        let sharedStore = SharedCommentStore(stateURL: stateURL)

        // Even before any storage file exists, invalid batches fail closed and create no files.
        do {
            _ = try await privateStore.applyReconciliation(renames: [docA: docOtherLib])
            XCTFail("Expected invalidDocumentRename on empty private store")
        } catch {
            XCTAssertEqual(error as? AnnotationStoreError, .invalidDocumentRename)
        }
        do {
            _ = try await sharedStore.applyReconciliation(renames: [docA: docC, docB: docC])
            XCTFail("Expected invalidDocumentRename on empty shared store")
        } catch {
            XCTAssertEqual(error as? AnnotationStoreError, .invalidDocumentRename)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: privateStore.storageFileURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: sharedStore.storageFileURL.path))

        // Seed durable records in both stores.
        let anchor = try captureAnchor(in: "Validation anchor text.", substring: "Validation anchor", revision: "rev-1")
        _ = try await privateStore.createNote(documentID: docA, anchor: anchor, body: "Private A")
        _ = try await privateStore.createNote(documentID: docB, anchor: anchor, body: "Private B")
        _ = try await sharedStore.startThread(documentID: docA, anchor: anchor, body: "Shared A")
        _ = try await sharedStore.startThread(documentID: docB, anchor: anchor, body: "Shared B")

        let initialPrivateBytes = try Data(contentsOf: privateStore.storageFileURL)
        let initialSharedBytes = try Data(contentsOf: sharedStore.storageFileURL)

        let invalidBatches: [(deletes: Set<DocumentID>, renames: [DocumentID: DocumentID], expected: AnnotationStoreError)] = [
            // Cross-library move mixed with a valid delete and valid rename.
            (deletes: [docA], renames: [docB: docC, docC: docOtherLib], expected: .invalidDocumentRename),
            // Ambiguous many-to-one destinations mixed with a valid delete.
            (deletes: [docA], renames: [docA: docC, docB: docC], expected: .invalidDocumentRename),
            // Ambiguous many-to-one involving a self-rename.
            (deletes: [], renames: [docA: docA, docB: docA], expected: .invalidDocumentRename),
            // Malformed delete path mixed with a valid rename.
            (deletes: [docA, badDoc], renames: [docB: docC], expected: .invalidDocumentPath),
            // Malformed rename destination mixed with a valid delete.
            (deletes: [docA], renames: [docB: badDoc], expected: .invalidDocumentPath)
        ]

        for batch in invalidBatches {
            do {
                _ = try await privateStore.applyReconciliation(deletes: batch.deletes, renames: batch.renames)
                XCTFail("Expected private store error \(batch.expected)")
            } catch {
                XCTAssertEqual(error as? AnnotationStoreError, batch.expected)
            }

            do {
                _ = try await sharedStore.applyReconciliation(deletes: batch.deletes, renames: batch.renames)
                XCTFail("Expected shared store error \(batch.expected)")
            } catch {
                XCTAssertEqual(error as? AnnotationStoreError, batch.expected)
            }

            // Verify zero partial mutations on disk.
            XCTAssertEqual(try Data(contentsOf: privateStore.storageFileURL), initialPrivateBytes)
            XCTAssertEqual(try Data(contentsOf: sharedStore.storageFileURL), initialSharedBytes)
        }
    }

    // MARK: - No-Op Batches Avoid Unnecessary File Creation & Writes

    func testNoOpReconciliationDoesNotCreateStorageOrRewriteUnaffectedFiles() async throws {
        let (workspace, stateURL) = try makeWorkspace(prefix: "NoOpReconcile")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libID = UUID()
        let docA = DocumentID(libraryID: libID, relativePath: "a.md")
        let docUnannotated = DocumentID(libraryID: libID, relativePath: "unannotated.md")

        let privateStore = PrivateNoteStore(stateURL: stateURL)
        let sharedStore = SharedCommentStore(stateURL: stateURL)

        // When no files exist, valid non-empty reconciliation returns .empty without creating files.
        let emptyPrivate = try await privateStore.applyReconciliation(deletes: [docA], renames: [docUnannotated: docA])
        let emptyShared = try await sharedStore.applyReconciliation(deletes: [docA], renames: [docUnannotated: docA])
        XCTAssertEqual(emptyPrivate, .empty)
        XCTAssertEqual(emptyShared, .empty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: privateStore.storageFileURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: sharedStore.storageFileURL.path))

        // Seed docA, then run empty, self-rename, and unrelated delete batches -> file inode stays unchanged.
        let anchor = try captureAnchor(in: "No-op test passage.", substring: "No-op test", revision: "rev-1")
        _ = try await privateStore.createNote(documentID: docA, anchor: anchor, body: "Keep")
        _ = try await sharedStore.startThread(documentID: docA, anchor: anchor, body: "Keep")

        let privateInodeBefore = try FileManager.default.attributesOfItem(atPath: privateStore.storageFileURL.path)[.systemFileNumber] as? NSNumber
        let sharedInodeBefore = try FileManager.default.attributesOfItem(atPath: sharedStore.storageFileURL.path)[.systemFileNumber] as? NSNumber

        let selfPrivate = try await privateStore.applyReconciliation(deletes: [], renames: [docA: docA])
        let unannotatedPrivate = try await privateStore.applyReconciliation(deletes: [docUnannotated], renames: [:])
        let selfShared = try await sharedStore.applyReconciliation(deletes: [], renames: [docA: docA])
        let unannotatedShared = try await sharedStore.applyReconciliation(deletes: [docUnannotated], renames: [:])
        XCTAssertEqual(selfPrivate, .empty)
        XCTAssertEqual(unannotatedPrivate, .empty)
        XCTAssertEqual(selfShared, .empty)
        XCTAssertEqual(unannotatedShared, .empty)

        let privateInodeAfter = try FileManager.default.attributesOfItem(atPath: privateStore.storageFileURL.path)[.systemFileNumber] as? NSNumber
        let sharedInodeAfter = try FileManager.default.attributesOfItem(atPath: sharedStore.storageFileURL.path)[.systemFileNumber] as? NSNumber
        XCTAssertEqual(privateInodeAfter, privateInodeBefore)
        XCTAssertEqual(sharedInodeAfter, sharedInodeBefore)
    }

    // MARK: - Concurrent MCP Updates & Atomic Visibility

    func testConcurrentSwapsAndMCPReplyPreserveAtomicVisibilityAndMessages() async throws {
        let (workspace, stateURL) = try makeWorkspace(prefix: "ConcurrentMCPSwap")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libID = UUID()
        let docA = DocumentID(libraryID: libID, relativePath: "a.md")
        let docB = DocumentID(libraryID: libID, relativePath: "b.md")
        let docUnrelated = DocumentID(libraryID: libID, relativePath: "unrelated.md")

        let anchorA = try captureAnchor(in: "Alpha section content.", substring: "Alpha section", revision: "rev-a")
        let anchorB = try captureAnchor(in: "Beta section content.", substring: "Beta section", revision: "rev-b")
        let anchorU = try captureAnchor(in: "Unrelated section content.", substring: "Unrelated section", revision: "rev-u")

        let reconcilerStore = SharedCommentStore(stateURL: stateURL)
        let mcpStore = SharedCommentStore(stateURL: stateURL)

        let threadA = try await reconcilerStore.startThread(documentID: docA, anchor: anchorA, body: "Thread A")
        let threadB = try await reconcilerStore.startThread(documentID: docB, anchor: anchorB, body: "Thread B")
        let threadU = try await reconcilerStore.startThread(documentID: docUnrelated, anchor: anchorU, body: "Thread U")

        let swapCount = 12
        let replyCount = 8
        let expectedSwapIDs = Set([threadA.id, threadB.id])
        let expectedDocs = Set([docA, docB, docUnrelated])

        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                for _ in 0..<swapCount {
                    let result = try await reconcilerStore.applyReconciliation(
                        deletes: [],
                        renames: [docA: docB, docB: docA]
                    )
                    XCTAssertEqual(result, AnnotationReconciliationResult(deletedCount: 0, renamedCount: 2))
                }
            }

            group.addTask {
                for index in 0..<replyCount {
                    _ = try await mcpStore.reply(
                        documentID: docUnrelated,
                        threadID: threadU.id,
                        body: "Agent reply #\(index)",
                        author: .agent
                    )
                }
            }

            group.addTask {
                for _ in 0..<40 {
                    let snapshot = try await mcpStore.allThreads(in: libID)
                    XCTAssertEqual(snapshot.count, 3)
                    XCTAssertEqual(Set(snapshot.map(\.documentID)), expectedDocs)
                    XCTAssertFalse(snapshot.contains { $0.documentID.relativePath.contains("__neonink_rename_staging__") })
                    let swappedIDs = Set(snapshot.filter { $0.documentID == docA || $0.documentID == docB }.map(\.id))
                    XCTAssertEqual(swappedIDs, expectedSwapIDs)
                }
            }

            try await group.waitForAll()
        }

        // Even number of swaps restores original positions, and every concurrent MCP reply survived.
        let finalA = try await mcpStore.threads(for: docA)
        let finalB = try await mcpStore.threads(for: docB)
        let finalU = try await mcpStore.threads(for: docUnrelated)
        XCTAssertEqual(finalA.map(\.id), [threadA.id])
        XCTAssertEqual(finalB.map(\.id), [threadB.id])
        XCTAssertEqual(finalU.count, 1)
        XCTAssertEqual(finalU[0].id, threadU.id)
        XCTAssertEqual(finalU[0].messages.count, 1 + replyCount)
        let agentReplies = finalU[0].messages.dropFirst().map(\.body)
        XCTAssertEqual(Set(agentReplies), Set((0..<replyCount).map { "Agent reply #\($0)" }))
    }
}
