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

    // MARK: - Durable Scoped Tombstoning & Exact-Revision Restoration

    func testTombstoneAndExactRevisionRestorePreservesMetadataAndIsolatesMismatches() async throws {
        let (workspace, stateURL) = try makeWorkspace(prefix: "TombstoneAndRestore")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libA = UUID()
        let libB = UUID()
        let libEmpty = UUID()
        let docA = DocumentID(libraryID: libA, relativePath: "docs/plan.md")
        let docSibling = DocumentID(libraryID: libA, relativePath: "docs/sibling.md")
        let docOtherLib = DocumentID(libraryID: libB, relativePath: "docs/plan.md")
        let docIncoming = DocumentID(libraryID: libA, relativePath: "docs/incoming.md")

        let revA1 = DocumentRevisionHasher.sha256Hex(data: Data("Plan v1".utf8))
        let revA2 = DocumentRevisionHasher.sha256Hex(data: Data("Plan v2".utf8))
        let revB = DocumentRevisionHasher.sha256Hex(data: Data("Unrelated branch B".utf8))

        let anchorA = try captureAnchor(in: "Plan v1 rollback paragraph.", substring: "rollback paragraph", revision: revA1)
        let anchorB = try captureAnchor(in: "Unrelated branch B passage.", substring: "branch B passage", revision: revB)

        let t1 = Date(timeIntervalSince1970: 1_700_200_000)
        let t2 = Date(timeIntervalSince1970: 1_700_200_020)
        let t3 = Date(timeIntervalSince1970: 1_700_200_040)

        let privateStore = PrivateNoteStore(stateURL: stateURL)
        let sharedStore = SharedCommentStore(stateURL: stateURL)

        let note1 = try await privateStore.createNote(documentID: docA, anchor: anchorA, body: "Private rollback note", createdAt: t1)
        let note2 = try await privateStore.createNote(documentID: docA, anchor: anchorA, body: "", createdAt: t2)
        var thread1 = try await sharedStore.startThread(documentID: docA, anchor: anchorA, body: "Shared rollback question", createdAt: t1)
        thread1 = try await sharedStore.reply(documentID: docA, threadID: thread1.id, body: "Agent reply", author: .agent, createdAt: t2)
        thread1 = try await sharedStore.resolveThread(documentID: docA, threadID: thread1.id, resolvedAt: t3)

        // Tombstone docA under revA2 (simulating edit v1 -> v2 before temporary git checkout delete).
        let tombstonePrivate = try await privateStore.applyReconciliation(tombstones: [docA: revA2])
        let tombstoneShared = try await sharedStore.applyReconciliation(tombstones: [docA: revA2])
        XCTAssertEqual(tombstonePrivate, AnnotationReconciliationResult(deletedCount: 0, renamedCount: 0, tombstonedCount: 2, restoredCount: 0))
        XCTAssertEqual(tombstoneShared, AnnotationReconciliationResult(deletedCount: 0, renamedCount: 0, tombstonedCount: 1, restoredCount: 0))

        // Active queries and direct mutations must hide tombstoned records completely.
        let hiddenNotes = try await privateStore.notes(for: docA)
        let hiddenNote = try await privateStore.note(documentID: docA, noteID: note1.id)
        let hiddenAllNotes = try await privateStore.allNotes(in: libA)
        XCTAssertTrue(hiddenNotes.isEmpty)
        XCTAssertNil(hiddenNote)
        XCTAssertTrue(hiddenAllNotes.isEmpty)

        let hiddenThreads = try await sharedStore.threads(for: docA)
        let hiddenThread = try await sharedStore.thread(documentID: docA, threadID: thread1.id)
        let hiddenAllThreads = try await sharedStore.allThreads(in: libA)
        XCTAssertTrue(hiddenThreads.isEmpty)
        XCTAssertNil(hiddenThread)
        XCTAssertTrue(hiddenAllThreads.isEmpty)

        do {
            _ = try await sharedStore.reply(documentID: docA, threadID: thread1.id, body: "Should fail", author: .agent)
            XCTFail("Expected threadNotFound for tombstoned thread")
        } catch {
            XCTAssertEqual(error as? AnnotationStoreError, .threadNotFound(thread1.id))
        }

        // Per-library presence probes must still detect tombstoned data (both async and synchronous).
        let hasPrivateLibA = try await privateStore.hasRecords(forLibrary: libA)
        let hasSharedLibA = try await sharedStore.hasRecords(forLibrary: libA)
        let hasPrivateEmpty = try await privateStore.hasRecords(forLibrary: libEmpty)
        let hasSharedEmpty = try await sharedStore.hasRecords(forLibrary: libEmpty)
        XCTAssertTrue(hasPrivateLibA)
        XCTAssertTrue(hasSharedLibA)
        XCTAssertTrue(try privateStore.hasRecords(forLibraryID: libA))
        XCTAssertTrue(try sharedStore.hasRecords(forLibraryID: libA))
        XCTAssertFalse(hasPrivateEmpty)
        XCTAssertFalse(hasSharedEmpty)
        XCTAssertFalse(try privateStore.hasRecords(forLibraryID: libEmpty))
        XCTAssertFalse(try sharedStore.hasRecords(forLibraryID: libEmpty))

        // Fresh store instances (relaunch simulation) observe the same durable tombstones.
        let relaunchedPrivate = PrivateNoteStore(stateURL: stateURL)
        let relaunchedShared = SharedCommentStore(stateURL: stateURL)

        // Mismatched restores (wrong rev, empty content rev, wrong path, wrong library, rename destination)
        // must NEVER restore or drop tombstones.
        let mismatchRestores: [(restores: [DocumentID: String], renames: [DocumentID: DocumentID])] = [
            (restores: [docA: revB], renames: [:]),
            (restores: [docA: revA1], renames: [:]),
            (restores: [docA: DocumentRevisionHasher.emptyContentRevision], renames: [:]),
            (restores: [docSibling: revA2], renames: [:]),
            (restores: [docOtherLib: revA2], renames: [:]),
            (restores: [docA: revA2], renames: [docIncoming: docA])
        ]
        for mismatch in mismatchRestores {
            let privRes = try await relaunchedPrivate.applyReconciliation(restores: mismatch.restores, renames: mismatch.renames)
            let sharedRes = try await relaunchedShared.applyReconciliation(restores: mismatch.restores, renames: mismatch.renames)
            XCTAssertEqual(privRes, .empty)
            XCTAssertEqual(sharedRes, .empty)
        }

        // Branch B creates its own annotations on docA@revB, then switches away (tombstoned separately).
        let branchBNote = try await relaunchedPrivate.createNote(documentID: docA, anchor: anchorB, body: "Branch B private")
        let branchBThread = try await relaunchedShared.startThread(documentID: docA, anchor: anchorB, body: "Branch B shared")
        let tombstoneBPrivate = try await relaunchedPrivate.applyReconciliation(tombstones: [docA: revB])
        let tombstoneBShared = try await relaunchedShared.applyReconciliation(tombstones: [docA: revB])
        XCTAssertEqual(tombstoneBPrivate.tombstonedCount, 1)
        XCTAssertEqual(tombstoneBShared.tombstonedCount, 1)

        // Exact (docA, revA2) returns -> restores ONLY revA2 notes & threads with exact metadata.
        let restoreAPrivate = try await relaunchedPrivate.applyReconciliation(restores: [docA: revA2])
        let restoreAShared = try await relaunchedShared.applyReconciliation(restores: [docA: revA2])
        XCTAssertEqual(restoreAPrivate, AnnotationReconciliationResult(deletedCount: 0, renamedCount: 0, tombstonedCount: 0, restoredCount: 2))
        XCTAssertEqual(restoreAShared, AnnotationReconciliationResult(deletedCount: 0, renamedCount: 0, tombstonedCount: 0, restoredCount: 1))

        let restoredNotesA = try await relaunchedPrivate.notes(for: docA)
        let restoredThreadsA = try await relaunchedShared.threads(for: docA)
        XCTAssertEqual(restoredNotesA, [note1, note2])
        XCTAssertEqual(restoredThreadsA, [thread1])

        // Switching back to branch B restores ONLY revB without leaking revA2.
        _ = try await relaunchedPrivate.applyReconciliation(tombstones: [docA: revA2])
        _ = try await relaunchedShared.applyReconciliation(tombstones: [docA: revA2])
        let restoreBPrivate = try await relaunchedPrivate.applyReconciliation(restores: [docA: revB])
        let restoreBShared = try await relaunchedShared.applyReconciliation(restores: [docA: revB])
        XCTAssertEqual(restoreBPrivate.restoredCount, 1)
        XCTAssertEqual(restoreBShared.restoredCount, 1)
        let restoredNotesB = try await relaunchedPrivate.notes(for: docA)
        let restoredThreadsB = try await relaunchedShared.threads(for: docA)
        XCTAssertEqual(restoredNotesB, [branchBNote])
        XCTAssertEqual(restoredThreadsB, [branchBThread])

        // Explicit pruneLibraries removes both active and tombstoned records for omitted libraries.
        let prunedPrivate = try await relaunchedPrivate.pruneLibraries(keeping: [libB])
        let prunedShared = try await relaunchedShared.pruneLibraries(keeping: [libB])
        XCTAssertEqual(prunedPrivate, 3)
        XCTAssertEqual(prunedShared, 2)
        let hasPrivateAfterPrune = try await relaunchedPrivate.hasRecords(forLibrary: libA)
        let hasSharedAfterPrune = try await relaunchedShared.hasRecords(forLibrary: libA)
        XCTAssertFalse(hasPrivateAfterPrune)
        XCTAssertFalse(hasSharedAfterPrune)
    }

    func testSameBatchTombstoneIsNotImmediatelyRestoredAndOtherMutationsPreserveTombstones() async throws {
        let (workspace, stateURL) = try makeWorkspace(prefix: "SameBatchAndPreserveTombstones")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libID = UUID()
        let docA = DocumentID(libraryID: libID, relativePath: "a.md")
        let docB = DocumentID(libraryID: libID, relativePath: "b.md")
        let docC = DocumentID(libraryID: libID, relativePath: "c.md")
        let revA = DocumentRevisionHasher.sha256Hex(data: Data("Alpha".utf8))
        let revB = DocumentRevisionHasher.sha256Hex(data: Data("Beta".utf8))

        let anchorA = try captureAnchor(in: "Alpha text.", substring: "Alpha", revision: revA)
        let anchorB = try captureAnchor(in: "Beta text.", substring: "Beta", revision: revB)

        let privateStore = PrivateNoteStore(stateURL: stateURL)
        let sharedStore = SharedCommentStore(stateURL: stateURL)

        let noteA = try await privateStore.createNote(documentID: docA, anchor: anchorA, body: "Keep tombstoned A")
        let noteB = try await privateStore.createNote(documentID: docB, anchor: anchorB, body: "Active B")
        let threadA = try await sharedStore.startThread(documentID: docA, anchor: anchorA, body: "Keep tombstoned thread A")
        let threadB = try await sharedStore.startThread(documentID: docB, anchor: anchorB, body: "Active thread B")

        // Tombstoning docA while also passing restores:[docA: revA] in the SAME batch must keep docA tombstoned.
        let sameBatchPrivate = try await privateStore.applyReconciliation(tombstones: [docA: revA], restores: [docA: revA])
        let sameBatchShared = try await sharedStore.applyReconciliation(tombstones: [docA: revA], restores: [docA: revA])
        XCTAssertEqual(sameBatchPrivate, AnnotationReconciliationResult(deletedCount: 0, renamedCount: 0, tombstonedCount: 1, restoredCount: 0))
        XCTAssertEqual(sameBatchShared, AnnotationReconciliationResult(deletedCount: 0, renamedCount: 0, tombstonedCount: 1, restoredCount: 0))

        // Unrelated mutations on docB must preserve docA's tombstones intact.
        _ = try await privateStore.updateNote(documentID: docB, noteID: noteB.id, body: "Updated B")
        _ = try await privateStore.renameDocument(from: docB, to: docC)
        _ = try await sharedStore.reply(documentID: docB, threadID: threadB.id, body: "Reply on B", author: .agent)
        _ = try await sharedStore.resolveThread(documentID: docB, threadID: threadB.id)
        _ = try await sharedStore.renameDocument(from: docB, to: docC)

        // Restoring docA in a subsequent batch brings back both records intact.
        let restoredPriv = try await privateStore.applyReconciliation(restores: [docA: revA])
        let restoredShared = try await sharedStore.applyReconciliation(restores: [docA: revA])
        XCTAssertEqual(restoredPriv.restoredCount, 1)
        XCTAssertEqual(restoredShared.restoredCount, 1)
        let finalNotesA = try await privateStore.notes(for: docA)
        let finalThreadsA = try await sharedStore.threads(for: docA)
        XCTAssertEqual(finalNotesA.map(\.id), [noteA.id])
        XCTAssertEqual(finalThreadsA.map(\.id), [threadA.id])

        // Explicit document deletion removes both active and tombstoned records for docA.
        _ = try await privateStore.applyReconciliation(tombstones: [docA: revA])
        _ = try await sharedStore.applyReconciliation(tombstones: [docA: revA])
        let deletedPriv = try await privateStore.deleteNotes(for: docA)
        let deletedShared = try await sharedStore.deleteThreads(for: docA)
        XCTAssertEqual(deletedPriv, 1)
        XCTAssertEqual(deletedShared, 1)
        let afterExplicitDeletePriv = try await privateStore.applyReconciliation(restores: [docA: revA])
        let afterExplicitDeleteShared = try await sharedStore.applyReconciliation(restores: [docA: revA])
        XCTAssertEqual(afterExplicitDeletePriv, .empty)
        XCTAssertEqual(afterExplicitDeleteShared, .empty)
    }

    // MARK: - Unsupported Filesystem Paths Isolation

    func testUnsupportedFilesystemPathsDoNotAbortValidBatchAndPreserveIsolation() async throws {
        let (workspace, stateURL) = try makeWorkspace(prefix: "UnsupportedPathsReconcile")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libID = UUID()
        let otherLibID = UUID()
        let docA = DocumentID(libraryID: libID, relativePath: "a.md")
        let docB = DocumentID(libraryID: libID, relativePath: "b.md")
        let docOverwritten = DocumentID(libraryID: libID, relativePath: "target.md")
        let docMovedToUnsupported = DocumentID(libraryID: libID, relativePath: "moving.md")

        let backslashDoc = DocumentID(libraryID: libID, relativePath: "notes\\draft.md")
        XCTAssertFalse(AnnotationLimits.isSupportedRelativePath("line\r\nbreak.md"))
        let newlineDoc = DocumentID(libraryID: libID, relativePath: "line\nbreak.md")
        let oversizedDoc = DocumentID(
            libraryID: libID,
            relativePath: String(repeating: "nested/", count: 310) + "deep.md"
        )
        let unsupportedDest = DocumentID(libraryID: libID, relativePath: "archive\\moved.md")
        let malformedWithBackslash = DocumentID(libraryID: libID, relativePath: "../weird\\escape.md")
        let otherLibUnsupported = DocumentID(libraryID: otherLibID, relativePath: "notes\\other.md")

        let revA = DocumentRevisionHasher.sha256Hex(data: Data("Alpha".utf8))
        let revB = DocumentRevisionHasher.sha256Hex(data: Data("Beta".utf8))
        let revTarget = DocumentRevisionHasher.sha256Hex(data: Data("Target".utf8))
        let revMoving = DocumentRevisionHasher.sha256Hex(data: Data("Moving".utf8))

        let anchorA = try captureAnchor(in: "Alpha content.", substring: "Alpha", revision: revA)
        let anchorB = try captureAnchor(in: "Beta content.", substring: "Beta", revision: revB)
        let anchorTarget = try captureAnchor(in: "Target content.", substring: "Target", revision: revTarget)
        let anchorMoving = try captureAnchor(in: "Moving content.", substring: "Moving", revision: revMoving)

        let privateStore = PrivateNoteStore(stateURL: stateURL)
        let sharedStore = SharedCommentStore(stateURL: stateURL)

        let noteA = try await privateStore.createNote(documentID: docA, anchor: anchorA, body: "Note A")
        let noteB = try await privateStore.createNote(documentID: docB, anchor: anchorB, body: "Note B")
        _ = try await privateStore.createNote(documentID: docOverwritten, anchor: anchorTarget, body: "Stale target note")
        let noteMoving = try await privateStore.createNote(documentID: docMovedToUnsupported, anchor: anchorMoving, body: "Moving note")

        let threadA = try await sharedStore.startThread(documentID: docA, anchor: anchorA, body: "Thread A")
        let threadB = try await sharedStore.startThread(documentID: docB, anchor: anchorB, body: "Thread B")
        _ = try await sharedStore.startThread(documentID: docOverwritten, anchor: anchorTarget, body: "Stale target thread")
        let threadMoving = try await sharedStore.startThread(documentID: docMovedToUnsupported, anchor: anchorMoving, body: "Moving thread")

        // Mixed batch:
        // - valid swap a.md <-> b.md
        // - unsupported paths in deletes/tombstones/restores (must not abort batch)
        // - unsupported source overwriting valid destination (must clear target.md's stale annotations)
        // - valid source moving to unsupported destination (must tombstone moving.md without silent loss or active leak)
        let privRes = try await privateStore.applyReconciliation(
            deletes: [newlineDoc],
            tombstones: [oversizedDoc: revA],
            restores: [oversizedDoc: revA],
            renames: [
                docA: docB,
                docB: docA,
                backslashDoc: docOverwritten,
                docMovedToUnsupported: unsupportedDest
            ]
        )
        let sharedRes = try await sharedStore.applyReconciliation(
            deletes: [newlineDoc],
            tombstones: [oversizedDoc: revA, docMovedToUnsupported: revMoving],
            restores: [oversizedDoc: revA],
            renames: [
                docA: docB,
                docB: docA,
                backslashDoc: docOverwritten,
                docMovedToUnsupported: unsupportedDest
            ]
        )

        XCTAssertEqual(privRes, AnnotationReconciliationResult(deletedCount: 1, renamedCount: 2, tombstonedCount: 1, restoredCount: 0))
        XCTAssertEqual(sharedRes, AnnotationReconciliationResult(deletedCount: 1, renamedCount: 2, tombstonedCount: 1, restoredCount: 0))

        // Valid swap succeeded.
        let swappedPrivA = try await privateStore.notes(for: docA)
        let swappedPrivB = try await privateStore.notes(for: docB)
        let swappedSharedA = try await sharedStore.threads(for: docA)
        let swappedSharedB = try await sharedStore.threads(for: docB)
        XCTAssertEqual(swappedPrivA.map(\.id), [noteB.id])
        XCTAssertEqual(swappedPrivB.map(\.id), [noteA.id])
        XCTAssertEqual(swappedSharedA.map(\.id), [threadB.id])
        XCTAssertEqual(swappedSharedB.map(\.id), [threadA.id])

        // Overwritten target.md was cleared so unsupported source does not inherit stale annotations.
        let targetNotes = try await privateStore.notes(for: docOverwritten)
        let targetThreads = try await sharedStore.threads(for: docOverwritten)
        XCTAssertTrue(targetNotes.isEmpty)
        XCTAssertTrue(targetThreads.isEmpty)

        // moving.md is hidden from active reads while moved to unsupportedDest, and restores cleanly if returned.
        let movingHiddenNotes = try await privateStore.notes(for: docMovedToUnsupported)
        let movingHiddenThreads = try await sharedStore.threads(for: docMovedToUnsupported)
        XCTAssertTrue(movingHiddenNotes.isEmpty)
        XCTAssertTrue(movingHiddenThreads.isEmpty)

        let restoredMovingPriv = try await privateStore.applyReconciliation(restores: [docMovedToUnsupported: revMoving])
        let restoredMovingShared = try await sharedStore.applyReconciliation(restores: [docMovedToUnsupported: revMoving])
        XCTAssertEqual(restoredMovingPriv.restoredCount, 1)
        XCTAssertEqual(restoredMovingShared.restoredCount, 1)
        let movingRestoredNotes = try await privateStore.notes(for: docMovedToUnsupported)
        let movingRestoredThreads = try await sharedStore.threads(for: docMovedToUnsupported)
        XCTAssertEqual(movingRestoredNotes.map(\.id), [noteMoving.id])
        XCTAssertEqual(movingRestoredThreads.map(\.id), [threadMoving.id])

        // Single-document renames use the batch overwrite policy even at an occupied destination.
        let movedNotes = try await privateStore.renameDocument(from: docMovedToUnsupported, to: docA)
        let movedThreads = try await sharedStore.renameDocument(from: docMovedToUnsupported, to: docA)
        XCTAssertEqual(movedNotes, 1)
        XCTAssertEqual(movedThreads, 1)
        let replacedNotes = try await privateStore.notes(for: docA)
        let replacedThreads = try await sharedStore.threads(for: docA)
        XCTAssertEqual(replacedNotes.map(\.id), [noteMoving.id])
        XCTAssertEqual(replacedThreads.map(\.id), [threadMoving.id])

        // Structurally malformed paths (even with backslashes) and cross-library renames still fail closed.
        do {
            _ = try await privateStore.applyReconciliation(deletes: [malformedWithBackslash])
            XCTFail("Expected invalidDocumentPath for malformed traversal path with backslash")
        } catch {
            XCTAssertEqual(error as? AnnotationStoreError, .invalidDocumentPath)
        }
        do {
            _ = try await sharedStore.applyReconciliation(renames: [backslashDoc: otherLibUnsupported])
            XCTFail("Expected invalidDocumentRename for cross-library unsupported rename")
        } catch {
            XCTAssertEqual(error as? AnnotationStoreError, .invalidDocumentRename)
        }
    }
}
