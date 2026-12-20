import Foundation
@testable import NeonInkCore
import XCTest

final class SharedCommentStoreTests: XCTestCase {
    // MARK: - Helpers

    private func makeWorkspace(prefix: String = "SharedCommentStoreTests") throws -> (workspace: URL, stateURL: URL) {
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

    // MARK: - MCP Shared Contract, Lifecycle & Persistence

    func testStartReplyResolveReopenReattachAndPersistAcrossReload() async throws {
        let (workspace, stateURL) = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libraryID = UUID()
        let docID = DocumentID(libraryID: libraryID, relativePath: "plans/migration.md")
        let htmlDocID = DocumentID(libraryID: libraryID, relativePath: "reports/metrics.html")

        let textV1 = "Rollout phase 2 switches primary traffic over 10 minutes."
        let textV2 = "Rollout phase 2 switches primary traffic over 10 minutes with an automated rollback trigger."
        let htmlText = "Error budget remained below 0.1% across all shards."

        let anchorV1 = try captureAnchor(in: textV1, substring: "switches primary traffic", revision: "rev-1")
        let anchorV2 = try captureAnchor(in: textV2, substring: "automated rollback trigger", revision: "rev-2")
        let htmlAnchor = try captureAnchor(
            in: htmlText,
            substring: "below 0.1%",
            surface: .htmlVisibleText,
            revision: "html-rev-1"
        )

        let store = SharedCommentStore(stateURL: stateURL)

        // Author enum is closed to .human and .agent.
        XCTAssertEqual(SharedCommentAuthor.allCases, [.human, .agent])
        XCTAssertEqual(SharedCommentAuthor.human.rawValue, "human")
        XCTAssertEqual(SharedCommentAuthor.agent.rawValue, "agent")

        // Empty read does not create storage on disk.
        let initialThreads = try await store.threads(for: docID)
        XCTAssertTrue(initialThreads.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.storageFileURL.path))

        let t1 = Date(timeIntervalSince1970: 1_700_010_000)
        let t2 = Date(timeIntervalSince1970: 1_700_010_020)
        let t3 = Date(timeIntervalSince1970: 1_700_010_040)
        let t4 = Date(timeIntervalSince1970: 1_700_010_060)
        let t5 = Date(timeIntervalSince1970: 1_700_010_080)

        // Human starts shared comment thread.
        let started = try await store.startThread(
            documentID: docID,
            anchor: anchorV1,
            body: "  How do we roll back if the migration fails?  ",
            createdAt: t1
        )
        XCTAssertEqual(started.documentID, docID)
        XCTAssertEqual(started.anchor, anchorV1)
        XCTAssertFalse(started.isResolved)
        XCTAssertNil(started.resolvedAt)
        XCTAssertEqual(started.messages.count, 1)
        XCTAssertEqual(started.messages[0].author, .human)
        XCTAssertEqual(started.messages[0].body, "How do we roll back if the migration fails?")
        XCTAssertEqual(started.messages[0].createdAt, t1)

        // Agent replies using exact MCP 4-argument signature.
        let afterAgentReply = try await store.reply(
            documentID: docID,
            threadID: started.id,
            body: "Added an automated rollback trigger and runbook link in phase 2.",
            author: .agent
        )
        XCTAssertEqual(afterAgentReply.messages.count, 2)
        XCTAssertEqual(afterAgentReply.messages[1].author, .agent)
        XCTAssertEqual(afterAgentReply.messages[1].body, "Added an automated rollback trigger and runbook link in phase 2.")
        XCTAssertFalse(afterAgentReply.isResolved)

        // Human replies with explicit timestamp.
        let afterHumanReply = try await store.reply(
            documentID: docID,
            threadID: started.id,
            body: "Looks good once reanchored.",
            author: .human,
            createdAt: t2
        )
        XCTAssertEqual(afterHumanReply.messages.count, 3)
        XCTAssertEqual(afterHumanReply.messages[2].author, .human)
        XCTAssertEqual(afterHumanReply.updatedAt, t2)

        // Reattach fresh anchor after document revision.
        let reattached = try await store.reattachAnchor(
            documentID: docID,
            threadID: started.id,
            anchor: anchorV2,
            updatedAt: t3
        )
        XCTAssertEqual(reattached.anchor, anchorV2)
        XCTAssertEqual(reattached.updatedAt, t3)

        // Resolve thread.
        let resolved = try await store.resolveThread(
            documentID: docID,
            threadID: started.id,
            resolvedAt: t4
        )
        XCTAssertTrue(resolved.isResolved)
        XCTAssertEqual(resolved.resolvedAt, t4)

        // Agent reply does not flip human resolution state.
        let repliedWhileResolved = try await store.reply(
            documentID: docID,
            threadID: started.id,
            body: "Noted, thank you.",
            author: .agent,
            createdAt: t4.addingTimeInterval(5)
        )
        XCTAssertTrue(repliedWhileResolved.isResolved)
        XCTAssertEqual(repliedWhileResolved.resolvedAt, t4)
        XCTAssertEqual(repliedWhileResolved.messages.count, 4)

        // Reopen thread.
        let reopened = try await store.reopenThread(
            documentID: docID,
            threadID: started.id,
            updatedAt: t5
        )
        XCTAssertFalse(reopened.isResolved)
        XCTAssertNil(reopened.resolvedAt)
        XCTAssertEqual(reopened.updatedAt, t5)

        // Also support HTML report shared threads.
        let htmlThread = try await store.startThread(
            documentID: htmlDocID,
            anchor: htmlAnchor,
            body: "Include shard breakdown.",
            createdAt: t5
        )

        // Fresh store instance (simulating MCP server or relaunch) sees identical state.
        let reloadedStore = SharedCommentStore(stateURL: stateURL)
        let loadedMD = try await reloadedStore.threads(for: docID)
        XCTAssertEqual(loadedMD, [reopened])

        let loadedHTML = try await reloadedStore.threads(for: htmlDocID)
        XCTAssertEqual(loadedHTML, [htmlThread])
    }

    // MARK: - Thread Ownership Checks

    func testThreadOwnershipEnforcedAcrossDocumentsAndLibraries() async throws {
        let (workspace, stateURL) = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libA = UUID()
        let libB = UUID()
        let docA = DocumentID(libraryID: libA, relativePath: "docs/plan.md")
        let docB = DocumentID(libraryID: libA, relativePath: "docs/other.md")
        let otherLibDoc = DocumentID(libraryID: libB, relativePath: "docs/plan.md")

        let anchor = try captureAnchor(in: "Plan step one.", substring: "step one", revision: "rev-1")
        let freshAnchor = try captureAnchor(in: "Plan step two.", substring: "step two", revision: "rev-2")

        let store = SharedCommentStore(stateURL: stateURL)
        let thread = try await store.startThread(documentID: docA, anchor: anchor, body: "Question on doc A.")

        for wrongDoc in [docB, otherLibDoc] {
            let queried = try await store.thread(documentID: wrongDoc, threadID: thread.id)
            XCTAssertNil(queried)

            do {
                _ = try await store.reply(
                    documentID: wrongDoc,
                    threadID: thread.id,
                    body: "Cross-document spoofed reply",
                    author: .agent
                )
                XCTFail("Expected threadNotFound for wrong document reply")
            } catch {
                XCTAssertEqual(error as? AnnotationStoreError, .threadNotFound(thread.id))
            }

            do {
                _ = try await store.resolveThread(documentID: wrongDoc, threadID: thread.id)
                XCTFail("Expected threadNotFound for wrong document resolve")
            } catch {
                XCTAssertEqual(error as? AnnotationStoreError, .threadNotFound(thread.id))
            }

            do {
                _ = try await store.reopenThread(documentID: wrongDoc, threadID: thread.id)
                XCTFail("Expected threadNotFound for wrong document reopen")
            } catch {
                XCTAssertEqual(error as? AnnotationStoreError, .threadNotFound(thread.id))
            }

            do {
                _ = try await store.reattachAnchor(documentID: wrongDoc, threadID: thread.id, anchor: freshAnchor)
                XCTFail("Expected threadNotFound for wrong document reattach")
            } catch {
                XCTAssertEqual(error as? AnnotationStoreError, .threadNotFound(thread.id))
            }

            do {
                try await store.deleteThread(documentID: wrongDoc, threadID: thread.id)
                XCTFail("Expected threadNotFound for wrong document delete")
            } catch {
                XCTAssertEqual(error as? AnnotationStoreError, .threadNotFound(thread.id))
            }
        }

        // Original thread remains intact with only its initial message.
        let unchanged = try await store.thread(documentID: docA, threadID: thread.id)
        XCTAssertEqual(unchanged, thread)
    }

    // MARK: - Rename, Deletion & Library Purge

    func testRenameDocumentDeleteThreadsAndPurgeLibrary() async throws {
        let (workspace, stateURL) = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libA = UUID()
        let libB = UUID()
        let oldDoc = DocumentID(libraryID: libA, relativePath: "wip/spec.md")
        let newDoc = DocumentID(libraryID: libA, relativePath: "specs/final.md")
        let siblingDoc = DocumentID(libraryID: libA, relativePath: "specs/notes.md")
        let otherLibDoc = DocumentID(libraryID: libB, relativePath: "wip/spec.md")

        let anchor = try captureAnchor(in: "Spec section 1.", substring: "section 1", revision: "rev-1")
        let store = SharedCommentStore(stateURL: stateURL)

        let thread1 = try await store.startThread(documentID: oldDoc, anchor: anchor, body: "Thread 1")
        let thread2 = try await store.startThread(documentID: oldDoc, anchor: anchor, body: "Thread 2")
        let siblingThread = try await store.startThread(documentID: siblingDoc, anchor: anchor, body: "Sibling")
        let otherLibThread = try await store.startThread(documentID: otherLibDoc, anchor: anchor, body: "Other library")

        // Cross-library rename fails closed.
        do {
            _ = try await store.renameDocument(from: oldDoc, to: otherLibDoc)
            XCTFail("Expected invalidDocumentRename")
        } catch {
            XCTAssertEqual(error as? AnnotationStoreError, .invalidDocumentRename)
        }

        // Same-library rename moves threads.
        let moved = try await store.renameDocument(from: oldDoc, to: newDoc)
        XCTAssertEqual(moved, 2)
        let oldThreads = try await store.threads(for: oldDoc)
        XCTAssertTrue(oldThreads.isEmpty)

        let renamedThreads = try await store.threads(for: newDoc)
        XCTAssertEqual(Set(renamedThreads.map(\.id)), Set([thread1.id, thread2.id]))
        XCTAssertTrue(renamedThreads.allSatisfy { $0.documentID == newDoc })

        // Single delete removes one thread.
        try await store.deleteThread(documentID: newDoc, threadID: thread1.id)
        let afterSingleDelete = try await store.threads(for: newDoc)
        XCTAssertEqual(afterSingleDelete.map(\.id), [thread2.id])

        // Bulk delete removes remaining threads for that document.
        let deletedBulk = try await store.deleteThreads(for: newDoc)
        XCTAssertEqual(deletedBulk, 1)
        let afterBulkDelete = try await store.threads(for: newDoc)
        XCTAssertTrue(afterBulkDelete.isEmpty)

        // Purge libA removes siblingThread while preserving libB.
        let purged = try await store.purgeLibrary(libA)
        XCTAssertEqual(purged, 1)
        let remainingLibA = try await store.allThreads(in: libA)
        XCTAssertTrue(remainingLibA.isEmpty)
        let remainingLibB = try await store.allThreads(in: libB)
        XCTAssertEqual(remainingLibB, [otherLibThread])
        XCTAssertNotEqual(siblingThread.id, otherLibThread.id)
    }

    // MARK: - Validation & Capacity Bounds

    func testSharedValidationRejectsEmptyBodiesAndEnforcesCapacityBounds() async throws {
        let (workspace, stateURL) = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libID = UUID()
        let doc = DocumentID(libraryID: libID, relativePath: "docs/plan.md")
        let anchor = try captureAnchor(in: "Plan content.", substring: "Plan content", revision: "rev-1")

        let store = SharedCommentStore(
            stateURL: stateURL,
            maxThreadsPerDocument: 1,
            maxMessagesPerThread: 2,
            maxTotalThreads: 2
        )

        // Shared threads require non-empty bodies (unlike private highlight-only notes).
        for empty in ["", "   \n\t  "] {
            do {
                _ = try await store.startThread(documentID: doc, anchor: anchor, body: empty)
                XCTFail("Expected emptyBody")
            } catch {
                XCTAssertEqual(error as? AnnotationStoreError, .emptyBody)
            }
        }

        // Oversized body rejected.
        let oversized = String(repeating: "x", count: AnnotationLimits.maxBodyCharacters + 1)
        do {
            _ = try await store.startThread(documentID: doc, anchor: anchor, body: oversized)
            XCTFail("Expected bodyTooLong")
        } catch {
            XCTAssertEqual(
                error as? AnnotationStoreError,
                .bodyTooLong(maxCharacters: AnnotationLimits.maxBodyCharacters)
            )
        }

        // Start 1st thread (fills per-doc limit of 1).
        let thread = try await store.startThread(documentID: doc, anchor: anchor, body: "First question")

        // Empty reply rejected.
        do {
            _ = try await store.reply(documentID: doc, threadID: thread.id, body: "   ", author: .agent)
            XCTFail("Expected emptyBody on reply")
        } catch {
            XCTAssertEqual(error as? AnnotationStoreError, .emptyBody)
        }

        // NUL byte in reply rejected.
        do {
            _ = try await store.reply(documentID: doc, threadID: thread.id, body: "bad\0reply", author: .agent)
            XCTFail("Expected invalidBody on reply")
        } catch {
            XCTAssertEqual(error as? AnnotationStoreError, .invalidBody)
        }

        // 2nd message fills maxMessagesPerThread (2); 3rd throws capacityExceeded.
        _ = try await store.reply(documentID: doc, threadID: thread.id, body: "Answer", author: .agent)
        do {
            _ = try await store.reply(documentID: doc, threadID: thread.id, body: "Overflow", author: .human)
            XCTFail("Expected message capacityExceeded")
        } catch {
            XCTAssertEqual(error as? AnnotationStoreError, .capacityExceeded(limit: 2))
        }

        // 2nd thread on same doc hits maxThreadsPerDocument (1).
        do {
            _ = try await store.startThread(documentID: doc, anchor: anchor, body: "Second thread")
            XCTFail("Expected per-document thread capacityExceeded")
        } catch {
            XCTAssertEqual(error as? AnnotationStoreError, .capacityExceeded(limit: 1))
        }

        // 2nd thread on different doc fills maxTotalThreads (2); 3rd fails.
        let doc2 = DocumentID(libraryID: libID, relativePath: "docs/two.md")
        let doc3 = DocumentID(libraryID: libID, relativePath: "docs/three.md")
        _ = try await store.startThread(documentID: doc2, anchor: anchor, body: "Doc 2 thread")
        do {
            _ = try await store.startThread(documentID: doc3, anchor: anchor, body: "Doc 3 thread")
            XCTFail("Expected total thread capacityExceeded")
        } catch {
            XCTAssertEqual(error as? AnnotationStoreError, .capacityExceeded(limit: 2))
        }
    }
}
