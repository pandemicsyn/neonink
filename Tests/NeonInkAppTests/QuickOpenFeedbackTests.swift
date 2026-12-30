@testable import NeonInk
import NeonInkCore
import XCTest

@MainActor
final class QuickOpenFeedbackTests: XCTestCase, DocumentReviewStoreTestSupport {
    private let quote = "Keep the original index available"
    private let header = "---\ntitle: Hidden project name\n---\n\n# Rollback\n\n"

    private func fixture(at root: URL, current: String) async throws -> (AppStore, SharedCommentThread) {
        let (folder, support) = try makeReviewFolders(in: root, library: "Project")
        let library = LibraryRecord(displayName: "Project", rootPath: folder.path)
        let id = DocumentID(libraryID: library.id, relativePath: "Private filename.md")
        let earlier = header + quote + " until launch.\n\nUnrelated text."
        let authority = DocumentRevisionAuthority(revision: sha256(earlier), revisionGeneration: 1)
        let anchor = try captureAnchor(in: earlier, quote: quote, surface: .markdownSource, revision: authority.revision)
        let file = try writeUTF8(earlier, to: id.relativePath, in: folder)
        let (store, _) = try makeStore(appSupportDir: support, libraries: [library])
        _ = try await reconcileLibrary(library, into: store)
        XCTAssertTrue(store.setMCPAccessLevel(.readOnly, for: id.libraryID))
        let history = try XCTUnwrap(store.revisionReviewStore)
        _ = try await history.captureBaselineIfNeeded(documentID: id, expected: authority, current: authority,
                                                      sourceText: earlier, trigger: .commentCreated)
        _ = try await store.privateNoteStore.createNote(documentID: id, anchor: anchor, body: "Personal reminder")
        let shared = store.sharedCommentStore
        let closed = try await shared.startThread(documentID: id, anchor: anchor, body: "Closed question")
        _ = try await shared.resolveThread(documentID: id, threadID: closed.id)
        _ = try await shared.startThread(documentID: id, anchor: anchor, body: "Look in /Users/test/secret.md")
        let thread = try await shared.startThread(documentID: id, anchor: anchor, body: "How long?")
        _ = try await shared.reply(documentID: id, threadID: thread.id, body: "Unrelated reply", author: .agent)
        let updated = header + current + "\n\nUnrelated text."
        if updated != earlier {
            try updated.write(to: file, atomically: true, encoding: .utf8)
            _ = try await reconcileLibrary(library, into: store)
        }
        store.openDocument(id, recordHistory: false, userInitiated: false)
        await flushDocumentWork(store)
        return (store, thread)
    }

    func testExactLocalInputAndInvalidation() async throws {
        let root = try makeTempDirectory(prefix: "Feedback")
        defer { try? FileManager.default.removeItem(at: root) }
        let (store, thread) = try await fixture(at: root, current: quote + " for 24 hours.")
        let inputs = try await QuickOpenFeedbackInput.choices(in: store).inputs
        XCTAssertEqual(inputs.map(\.text), [
            "Shared comment\nHow long?\n\nEarlier passage\nKeep the original index available until launch.\n\nCurrent passage\nKeep the original index available for 24 hours."
        ])
        let input = try XCTUnwrap(inputs.first)
        XCTAssertEqual(input.threadID, thread.id)
        XCTAssertTrue(input.stillCurrent(in: store))
        store.currentDocumentRevision = "updated"
        XCTAssertFalse(input.stillCurrent(in: store))
        store.currentDocumentRevision = input.revision
        store.currentDocumentID = nil
        XCTAssertFalse(input.stillCurrent(in: store))
        store.currentDocumentID = input.documentID
        XCTAssertTrue(input.stillCurrent(in: store))
        _ = try await store.sharedCommentStore.resolveThread(documentID: input.documentID, threadID: thread.id)
        XCTAssertFalse(input.stillCurrent(in: store))
    }

    func testUnchangedBaseline() async throws {
        let root = try makeTempDirectory(prefix: "FeedbackUnchanged")
        defer { try? FileManager.default.removeItem(at: root) }
        let (store, _) = try await fixture(at: root, current: quote + " until launch.")
        do {
            _ = try await QuickOpenFeedbackInput.choices(in: store)
            XCTFail("The first comment has no later edit to compare yet.")
        } catch QuickOpenFeedbackInput.Unavailable.unchanged {}
    }

    func testNoBaselineAndExcludedDocument() async throws {
        let root = try makeTempDirectory(prefix: "FeedbackExcluded")
        defer { try? FileManager.default.removeItem(at: root) }
        let (store, thread) = try await fixture(at: root, current: quote + " for a day.")
        let inputs = try await QuickOpenFeedbackInput.choices(in: store).inputs
        let input = try XCTUnwrap(inputs.first)
        let history = try XCTUnwrap(store.revisionReviewStore)
        try await history.clearBaseline(for: thread.documentID)
        do {
            _ = try await QuickOpenFeedbackInput.choices(in: store)
            XCTFail("A quote alone cannot replace an unavailable baseline.")
        } catch QuickOpenFeedbackInput.Unavailable.earlier {}
        store.libraries[0].exclusions.append(thread.documentID.relativePath)
        XCTAssertFalse(input.stillCurrent(in: store))
        do {
            _ = try await QuickOpenFeedbackInput.choices(in: store)
            XCTFail("An excluded document should be unavailable.")
        } catch QuickOpenFeedbackInput.Unavailable.document {}
    }

    func testRevocationAndResharingInvalidatePreview() async throws {
        let root = try makeTempDirectory(prefix: "FeedbackGrant")
        defer { try? FileManager.default.removeItem(at: root) }
        let (store, thread) = try await fixture(at: root, current: quote + " for a day.")
        let inputs = try await QuickOpenFeedbackInput.choices(in: store).inputs
        let input = try XCTUnwrap(inputs.first)
        let key = thread.documentID.libraryID
        XCTAssertTrue(store.setMCPAccessLevel(.off, for: key))
        XCTAssertFalse(input.stillCurrent(in: store))
        XCTAssertTrue(store.setMCPAccessLevel(.readOnly, for: key))
        XCTAssertFalse(input.stillCurrent(in: store))
    }

    func testAmbiguousMissingAndHiddenPassagesAreUnavailable() async throws {
        for current in [quote + ".\n\n" + quote + ".", "A different paragraph.", "<!-- " + quote + " -->",
                        "%%\n" + quote + "\n%%", "%%\n\n" + quote + "\n\n%%", "- " + quote, "```\n" + quote + "\n```",
                        quote + " in [the plan](plan.md)", quote + " in /Users/test/secret.md"] {
            let root = try makeTempDirectory(prefix: "FeedbackMissing")
            defer { try? FileManager.default.removeItem(at: root) }
            let (store, _) = try await fixture(at: root, current: current)
            do {
                _ = try await QuickOpenFeedbackInput.choices(in: store)
                XCTFail("Expected no preview for \(current)")
            } catch QuickOpenFeedbackInput.Unavailable.passage {
                XCTAssertFalse(current.contains("secret"))
            } catch QuickOpenFeedbackInput.Unavailable.content {
                XCTAssertTrue(current.contains("secret"))
            }
        }
    }

    func testOmittedCommentsAreCounted() async throws {
        let root = try makeTempDirectory(prefix: "FeedbackOmitted")
        defer { try? FileManager.default.removeItem(at: root) }
        let (store, thread) = try await fixture(at: root, current: quote + " for a day.")
        let old = TextQuoteAnchor(quote: thread.anchor.quote, prefix: thread.anchor.prefix, suffix: thread.anchor.suffix,
                                  anchoredRevision: "older", surface: .markdownSource, utf16Range: thread.anchor.utf16Range)
        _ = try await store.sharedCommentStore.startThread(documentID: thread.documentID, anchor: old, body: "Older question")
        let choices = try await QuickOpenFeedbackInput.choices(in: store)
        XCTAssertEqual(choices.inputs.map(\.comment), ["How long?"])
        XCTAssertEqual(choices.omitted, .init(version: 1, content: 1))
        XCTAssertEqual(choices.omitted.summary, "2 open comments aren’t shown. We left out 1 on a different version and 1 with a link, file path or markup in the comment or passage. You can read them in Review.")
        XCTAssertEqual(QuickOpenFeedbackInput.Omitted(passage: 1).summary,
                       "1 open comment isn’t shown because we couldn’t match its passage. You can read it in Review.")
        XCTAssertNil(QuickOpenFeedbackInput.Omitted().summary)
        _ = try await store.sharedCommentStore.startThread(documentID: thread.documentID, anchor: thread.anchor,
                                                           body: String(repeating: "a", count: 4001))
        let updated = try await QuickOpenFeedbackInput.choices(in: store)
        XCTAssertEqual(updated.omitted, .init(version: 1, content: 1, tooLong: 1))
        XCTAssertEqual(updated.inputs.map(\.comment), ["How long?"])
    }

    // MARK: - Comments made in Read

    private let unrelated = "The index available offline belongs to another project."

    /// Comment on `quote` in Read, then return what each version would share.
    private func readChoices(earlier: String, current: String, quote: String = "index available",
                             surface: AnchorSurfaceKind = .renderedMarkdown) async throws -> [[String]]? {
        let root = try makeTempDirectory(prefix: "FeedbackRead")
        defer { try? FileManager.default.removeItem(at: root) }
        let (folder, support) = try makeReviewFolders(in: root, library: "Project")
        let library = LibraryRecord(displayName: "Project", rootPath: folder.path)
        let id = DocumentID(libraryID: library.id, relativePath: "Plan.md")
        _ = try writeUTF8(earlier, to: id.relativePath, in: folder)
        let (store, _) = try makeStore(appSupportDir: support, libraries: [library])
        _ = try await reconcileLibrary(library, into: store)
        XCTAssertTrue(store.setMCPAccessLevel(.readOnly, for: id.libraryID))
        store.openDocument(id, recordHistory: false, userInitiated: false)
        await flushDocumentWork(store)
        let opened = try XCTUnwrap(store.loadedDocument)
        let text = surface == .markdownSource ? earlier
            : try XCTUnwrap(store.currentRenderedDocument(for: opened)).attributedString.string
        let authority = DocumentRevisionAuthority(revision: sha256(earlier), revisionGeneration: 1)
        let anchor = try captureAnchor(in: text, quote: quote, surface: surface, revision: authority.revision)
        _ = try await XCTUnwrap(store.revisionReviewStore).captureBaselineIfNeeded(
            documentID: id, expected: authority, current: authority, sourceText: earlier, trigger: .commentCreated
        )
        _ = try await store.sharedCommentStore.startThread(documentID: id, anchor: anchor, body: "Which and/or 24/7?")
        try current.write(to: folder.appendingPathComponent(id.relativePath), atomically: true, encoding: .utf8)
        _ = try await reconcileLibrary(library, into: store)
        store.openDocument(id, recordHistory: false, userInitiated: false)
        await flushDocumentWork(store)
        XCTAssertEqual(store.loadedDocument?.contentRevision, sha256(current))
        do {
            return try await QuickOpenFeedbackInput.choices(in: store).inputs.map { [$0.earlier, $0.current] }
        } catch QuickOpenFeedbackInput.Unavailable.passage {
            return nil
        }
    }

    func testReadCommentInterruptedByBoldKeepsItsParagraph() async throws {
        let result = try await readChoices(
            earlier: "# Rollback\n\nKeep the **index** available until launch.\n\n" + unrelated,
            current: "# Rollback\n\nKeep the **index** available until launch, then remove it.\n\n" + unrelated + "\n\nNew."
        )
        XCTAssertEqual(result, [["Keep the index available until launch.", "Keep the index available until launch, then remove it."]])
    }

    func testReadCommentInterruptedByLineWrapKeepsItsParagraph() async throws {
        let result = try await readChoices(
            earlier: "# Rollback\n\nKeep the index\navailable until launch.\n\n" + unrelated,
            current: "# Rollback\n\nKeep the\nindex available for 24 hours.\n\nNew.\n\n" + unrelated.replacingOccurrences(of: "index available", with: "index\navailable for others")
        )
        // The words now appear twice and the text after them changed.
        XCTAssertNil(result)
        let unique = try await readChoices(
            earlier: "# Rollback\n\nKeep the index\navailable until launch.\n\nUnrelated.",
            current: "# Rollback\n\nKeep the\nindex available for 24 hours.\n\nUnrelated."
        )
        XCTAssertEqual(unique, [["Keep the index available until launch.", "Keep the index available for 24 hours."]])
    }

    func testReadCommentNeverMovesToAnUnrelatedParagraph() async throws {
        for earlier in ["Keep the **index** available until launch.", "Keep the index\navailable until launch.",
                        "The **index** available until launch."] {
            for current in ["Retire that list.\n\n" + unrelated, unrelated] {
                let result = try await readChoices(earlier: "# Rollback\n\n" + earlier + "\n\n" + unrelated,
                                                   current: "# Rollback\n\n" + current)
                XCTAssertNil(result, "\(earlier) → \(current)")
            }
        }
    }

    func testDeletingTheFirstOfTwoLongQuotesDoesNotMoveTheComment() async throws {
        let remaining = quote + " for archives."
        for surface in [AnchorSurfaceKind.renderedMarkdown, .markdownSource] {
            let result = try await readChoices(
                earlier: "# Rollback\n\n" + quote + " until launch.\n\n" + remaining,
                current: "# Rollback\n\n" + remaining,
                quote: quote, surface: surface
            )
            XCTAssertNil(result)
        }
    }

    func testIdenticalSurroundingsCannotMoveACommentToASurvivingCopy() async throws {
        let context = String(repeating: "Check the rollback steps. ", count: 4)
        let passage = context + quote + " until launch. " + context
        let remaining = "\n\n# Week two\n\n" + passage
        let earlier = "# Week one\n\n" + passage + remaining
        for surface in [AnchorSurfaceKind.renderedMarkdown, .markdownSource] {
            for replacement in ["", passage.replacingOccurrences(of: quote, with: "Rebuild the index")] {
                let result = try await readChoices(earlier: earlier, current: "# Week one\n\n" + replacement + remaining,
                                                   quote: quote, surface: surface)
                XCTAssertNil(result)
            }
        }
    }

    func testReadCommentInsidePrivateMarkersIsUnavailable() async throws {
        let passage = "Keep the **index** available until launch."
        let result = try await readChoices(earlier: "# Rollback\n\n" + passage + "\n\nEnd.",
                                           current: "# Rollback\n\n%%\n\n" + passage + "\n\n%%\n\nEnd.")
        XCTAssertNil(result)
    }

    func testSourceCommentUsesItsOwnParagraph() async throws {
        let result = try await readChoices(
            earlier: "---\ntitle: Hidden\n---\n# Rollback\nKeep the **index** available until launch.\n\n" + unrelated,
            current: "---\ntitle: Hidden\n---\n# Rollback\nKeep the **index** available for a day.\n\n" + unrelated,
            quote: "**index** available", surface: .markdownSource
        )
        XCTAssertEqual(result, [["Keep the index available until launch.", "Keep the index available for a day."]])
    }

    func testEverydaySlashesAreAllowedAndPathsAreNot() {
        for text in ["Use logs and/or metrics.", "Is this 24/7?", "By 12/24/2026, yes/no?", "(CI/CD)"] {
            XCTAssertTrue(QuickOpenFeedbackInput.shareable(text), text)
        }
        for text in ["/Users/test", "src/config", "~/and/or", "and/or/secret", "and/or.md", "24/7/private", "./24/7", "https://24/7",
                     "file:24/7", #"C:\notes"#, "[[Plan]]", "[plan](a)", "%%private%%", "<!-- private -->"] {
            XCTAssertFalse(QuickOpenFeedbackInput.shareable(text), text)
        }
    }
}
