import Foundation
@testable import NeonInkCore
import XCTest

final class PrivateNoteStoreTests: XCTestCase {
    // MARK: - Helpers

    private func makeWorkspace(prefix: String = "PrivateNoteStoreTests") throws -> (workspace: URL, stateURL: URL) {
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

    // MARK: - Creation, Highlights & Persistence

    func testCreateHighlightOnlyAndTextNotesAndPersistAcrossReload() async throws {
        let (workspace, stateURL) = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libraryID = UUID()
        let markdownDoc = DocumentID(libraryID: libraryID, relativePath: "plans/migration.md")
        let htmlDoc = DocumentID(libraryID: libraryID, relativePath: "reports/benchmark.html")

        let markdownText = "Step 1: drain connections. Step 2: run rollback script if latency spikes."
        let htmlText = "Benchmark summary: p99 latency dropped from 42ms to 18ms."

        let mdAnchor = try captureAnchor(
            in: markdownText,
            substring: "run rollback script",
            surface: .renderedMarkdown,
            revision: "aaaa1111"
        )
        let htmlAnchor = try captureAnchor(
            in: htmlText,
            substring: "p99 latency dropped",
            surface: .htmlVisibleText,
            revision: "bbbb2222"
        )

        let store = PrivateNoteStore(stateURL: stateURL)

        // Reading before any writes returns empty and does not create files on disk.
        let initial = try await store.notes(for: markdownDoc)
        XCTAssertTrue(initial.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.storageFileURL.path))

        let t1 = Date(timeIntervalSince1970: 1_700_000_000)
        let t2 = Date(timeIntervalSince1970: 1_700_000_010)
        let t3 = Date(timeIntervalSince1970: 1_700_000_020)

        // Highlight-only note (empty body) and whitespace-only highlight-only note.
        let highlight = try await store.createNote(
            documentID: markdownDoc,
            anchor: mdAnchor,
            createdAt: t1
        )
        XCTAssertTrue(highlight.isHighlightOnly)
        XCTAssertEqual(highlight.body, "")
        XCTAssertEqual(highlight.documentID, markdownDoc)
        XCTAssertEqual(highlight.anchor, mdAnchor)
        XCTAssertEqual(highlight.createdAt, t1)
        XCTAssertEqual(highlight.updatedAt, t1)

        let whitespaceHighlight = try await store.createNote(
            documentID: markdownDoc,
            anchor: mdAnchor,
            body: "   \n\t  ",
            createdAt: t2
        )
        XCTAssertTrue(whitespaceHighlight.isHighlightOnly)
        XCTAssertEqual(whitespaceHighlight.body, "")

        // Note with text on HTML report.
        let htmlNote = try await store.createNote(
            documentID: htmlDoc,
            anchor: htmlAnchor,
            body: "  Verify cold-cache run before signoff.  ",
            createdAt: t3
        )
        XCTAssertFalse(htmlNote.isHighlightOnly)
        XCTAssertEqual(htmlNote.body, "Verify cold-cache run before signoff.")

        // Fresh store instance reads persisted notes identically.
        let reloadedStore = PrivateNoteStore(stateURL: stateURL)
        let loadedMD = try await reloadedStore.notes(for: markdownDoc)
        XCTAssertEqual(loadedMD, [highlight, whitespaceHighlight])

        let loadedHTML = try await reloadedStore.notes(for: htmlDoc)
        XCTAssertEqual(loadedHTML, [htmlNote])

        let single = try await reloadedStore.note(documentID: htmlDoc, noteID: htmlNote.id)
        XCTAssertEqual(single, htmlNote)
    }

    // MARK: - Update, Anchor Reattachment & Ownership Enforcement

    func testUpdateReattachDeleteAndOwnershipChecks() async throws {
        let (workspace, stateURL) = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libA = UUID()
        let libB = UUID()
        let docA = DocumentID(libraryID: libA, relativePath: "notes/a.md")
        let docB = DocumentID(libraryID: libA, relativePath: "notes/b.md")
        let otherLibDoc = DocumentID(libraryID: libB, relativePath: "notes/a.md")

        let textV1 = "Alpha section explains retry backoff behavior."
        let textV2 = "Alpha section explains exponential retry backoff behavior."
        let anchorV1 = try captureAnchor(in: textV1, substring: "retry backoff", revision: "rev-1")
        let anchorV2 = try captureAnchor(in: textV2, substring: "exponential retry backoff", revision: "rev-2")

        let store = PrivateNoteStore(stateURL: stateURL)
        let t1 = Date(timeIntervalSince1970: 1_700_001_000)
        let t2 = Date(timeIntervalSince1970: 1_700_001_030)
        let t3 = Date(timeIntervalSince1970: 1_700_001_060)

        let created = try await store.createNote(
            documentID: docA,
            anchor: anchorV1,
            body: "",
            createdAt: t1
        )

        // Ownership checks reject mismatched documentID (same library or different library).
        for wrongDoc in [docB, otherLibDoc] {
            let fetched = try await store.note(documentID: wrongDoc, noteID: created.id)
            XCTAssertNil(fetched)

            do {
                _ = try await store.updateNote(documentID: wrongDoc, noteID: created.id, body: "Hijack", updatedAt: t2)
                XCTFail("Expected noteNotFound")
            } catch {
                XCTAssertEqual(error as? AnnotationStoreError, .noteNotFound(created.id))
            }

            do {
                _ = try await store.reattachAnchor(documentID: wrongDoc, noteID: created.id, anchor: anchorV2, updatedAt: t2)
                XCTFail("Expected noteNotFound")
            } catch {
                XCTAssertEqual(error as? AnnotationStoreError, .noteNotFound(created.id))
            }

            do {
                try await store.deleteNote(documentID: wrongDoc, noteID: created.id)
                XCTFail("Expected noteNotFound")
            } catch {
                XCTAssertEqual(error as? AnnotationStoreError, .noteNotFound(created.id))
            }
        }

        // Update body from highlight-only -> note -> back to highlight-only.
        let withText = try await store.updateNote(
            documentID: docA,
            noteID: created.id,
            body: "Check jitter cap.",
            updatedAt: t2
        )
        XCTAssertEqual(withText.body, "Check jitter cap.")
        XCTAssertFalse(withText.isHighlightOnly)
        XCTAssertEqual(withText.updatedAt, t2)

        // Reattach fresh anchor.
        let reattached = try await store.reattachAnchor(
            documentID: docA,
            noteID: created.id,
            anchor: anchorV2,
            updatedAt: t3
        )
        XCTAssertEqual(reattached.anchor, anchorV2)
        XCTAssertEqual(reattached.body, "Check jitter cap.")
        XCTAssertEqual(reattached.updatedAt, t3)

        let backToHighlight = try await store.updateNote(
            documentID: docA,
            noteID: created.id,
            body: "   ",
            updatedAt: t3
        )
        XCTAssertTrue(backToHighlight.isHighlightOnly)

        // Delete with correct ownership succeeds; second delete throws noteNotFound.
        try await store.deleteNote(documentID: docA, noteID: created.id)
        let remaining = try await store.notes(for: docA)
        XCTAssertTrue(remaining.isEmpty)

        do {
            try await store.deleteNote(documentID: docA, noteID: created.id)
            XCTFail("Expected noteNotFound on second delete")
        } catch {
            XCTAssertEqual(error as? AnnotationStoreError, .noteNotFound(created.id))
        }
    }

    // MARK: - Rename, Bulk Deletion & Library Purge

    func testRenameDocumentDeleteDocumentAndPurgeLibrary() async throws {
        let (workspace, stateURL) = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libA = UUID()
        let libB = UUID()
        let oldDoc = DocumentID(libraryID: libA, relativePath: "drafts/plan.md")
        let newDoc = DocumentID(libraryID: libA, relativePath: "final/rollout.md")
        let siblingDoc = DocumentID(libraryID: libA, relativePath: "final/checklist.md")
        let otherLibDoc = DocumentID(libraryID: libB, relativePath: "drafts/plan.md")

        let anchor = try captureAnchor(in: "Rollout steps for service A.", substring: "Rollout steps", revision: "rev-1")
        let store = PrivateNoteStore(stateURL: stateURL)

        let note1 = try await store.createNote(documentID: oldDoc, anchor: anchor, body: "First note")
        let note2 = try await store.createNote(documentID: oldDoc, anchor: anchor, body: "")
        let siblingNote = try await store.createNote(documentID: siblingDoc, anchor: anchor, body: "Keep sibling")
        let otherLibNote = try await store.createNote(documentID: otherLibDoc, anchor: anchor, body: "Keep lib B")

        // Cross-library rename is rejected.
        do {
            _ = try await store.renameDocument(from: oldDoc, to: otherLibDoc)
            XCTFail("Expected invalidDocumentRename")
        } catch {
            XCTAssertEqual(error as? AnnotationStoreError, .invalidDocumentRename)
        }

        // Self-rename is a safe no-op.
        let selfMoved = try await store.renameDocument(from: oldDoc, to: oldDoc)
        XCTAssertEqual(selfMoved, 0)

        // Same-library rename moves all notes to the new DocumentID.
        let moved = try await store.renameDocument(from: oldDoc, to: newDoc)
        XCTAssertEqual(moved, 2)

        let oldRemaining = try await store.notes(for: oldDoc)
        XCTAssertTrue(oldRemaining.isEmpty)
        let renamedNotes = try await store.notes(for: newDoc)
        XCTAssertEqual(Set(renamedNotes.map(\.id)), Set([note1.id, note2.id]))
        XCTAssertTrue(renamedNotes.allSatisfy { $0.documentID == newDoc })

        // Bulk delete for one document leaves sibling and other library untouched.
        let deletedForDoc = try await store.deleteNotes(for: newDoc)
        XCTAssertEqual(deletedForDoc, 2)
        let afterDocDelete = try await store.notes(for: newDoc)
        XCTAssertTrue(afterDocDelete.isEmpty)
        let siblingAfterDelete = try await store.notes(for: siblingDoc)
        XCTAssertEqual(siblingAfterDelete, [siblingNote])

        // Purge libA removes remaining libA notes while leaving libB intact.
        let purgedCount = try await store.purgeLibrary(libA)
        XCTAssertEqual(purgedCount, 1)
        let libANotes = try await store.allNotes(in: libA)
        XCTAssertTrue(libANotes.isEmpty)
        let libBNotes = try await store.allNotes(in: libB)
        XCTAssertEqual(libBNotes, [otherLibNote])
    }

    // MARK: - Validation & Bounded Capacity

    func testValidationAndCapacityLimits() async throws {
        let (workspace, stateURL) = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libID = UUID()
        let doc = DocumentID(libraryID: libID, relativePath: "notes/guide.md")
        let anchor = try captureAnchor(in: "Sample paragraph for validation.", substring: "Sample paragraph", revision: "rev-1")

        let store = PrivateNoteStore(stateURL: stateURL, maxNotesPerDocument: 2, maxTotalNotes: 3)

        // Invalid document paths are rejected.
        let badPaths = ["", "/abs/path.md", "../escape.md", "a/../b.md", "a//b.md", "a\\b.md", "dir/", "bad\0.md", "line\nbreak.md"]
        for badPath in badPaths {
            let badDoc = DocumentID(libraryID: libID, relativePath: badPath)
            do {
                _ = try await store.createNote(documentID: badDoc, anchor: anchor, body: "hi")
                XCTFail("Expected invalidDocumentPath for \(badPath)")
            } catch {
                XCTAssertEqual(error as? AnnotationStoreError, .invalidDocumentPath)
            }
        }

        // NUL byte in body rejected.
        do {
            _ = try await store.createNote(documentID: doc, anchor: anchor, body: "hello\0world")
            XCTFail("Expected invalidBody")
        } catch {
            XCTAssertEqual(error as? AnnotationStoreError, .invalidBody)
        }

        // Oversized body rejected even if whitespace.
        let tooLong = String(repeating: " ", count: AnnotationLimits.maxBodyCharacters + 1)
        do {
            _ = try await store.createNote(documentID: doc, anchor: anchor, body: tooLong)
            XCTFail("Expected bodyTooLong")
        } catch {
            XCTAssertEqual(
                error as? AnnotationStoreError,
                .bodyTooLong(maxCharacters: AnnotationLimits.maxBodyCharacters)
            )
        }

        // Per-document capacity limit enforced.
        _ = try await store.createNote(documentID: doc, anchor: anchor, body: "One")
        _ = try await store.createNote(documentID: doc, anchor: anchor, body: "Two")
        do {
            _ = try await store.createNote(documentID: doc, anchor: anchor, body: "Three")
            XCTFail("Expected per-document capacityExceeded")
        } catch {
            XCTAssertEqual(error as? AnnotationStoreError, .capacityExceeded(limit: 2))
        }

        // Total capacity limit enforced across documents.
        let doc2 = DocumentID(libraryID: libID, relativePath: "notes/other.md")
        _ = try await store.createNote(documentID: doc2, anchor: anchor, body: "Third overall")
        do {
            _ = try await store.createNote(documentID: doc2, anchor: anchor, body: "Fourth overall")
            XCTFail("Expected total capacityExceeded")
        } catch {
            XCTAssertEqual(error as? AnnotationStoreError, .capacityExceeded(limit: 3))
        }
    }
}
