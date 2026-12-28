import AppKit
import Foundation
@testable import NeonInk
@testable import NeonInkCore
import SwiftUI
import XCTest

@MainActor
final class ReviewInspectorTests: XCTestCase {
    // MARK: - Compact Fixtures

    private static let rev1 = ReviewRevisionToken(revision: "a1b2c3d4e5f6", revisionGeneration: 1)
    private static let rev2 = ReviewRevisionToken(revision: "9f8e7d6c5b4a", revisionGeneration: 2)
    private static let rev1Reverted = ReviewRevisionToken(revision: "a1b2c3d4e5f6", revisionGeneration: 3)

    private func makeDocument(
        id: String = "doc-a",
        format: DocumentFormat = .markdown,
        availability: ReviewDocumentAvailability = .available,
        version: ReviewVersionSummary? = nil,
        items: [ReviewAnnotationItem] = [],
        canCreatePrivateNote: Bool = true,
        canCreateSharedComment: Bool = true
    ) -> ReviewDocumentContext {
        ReviewDocumentContext(
            documentID: id,
            title: "Migration Plan",
            format: format,
            availability: availability,
            version: version ?? ReviewVersionSummary(currentRevision: Self.rev1),
            items: items,
            canCreatePrivateNote: canCreatePrivateNote,
            canCreateSharedComment: canCreateSharedComment
        )
    }

    private func makeSelection(
        id: String = "sel-1",
        documentID: String = "doc-a",
        revision: ReviewRevisionToken = ReviewInspectorTests.rev1,
        quote: String = "Roll out in two phases."
    ) -> ReviewSelectionContext {
        ReviewSelectionContext(
            selectionID: id,
            documentID: documentID,
            revision: revision,
            quote: quote,
            sectionHeading: "Rollout"
        )
    }

    // MARK: - Composer: Private by Default & Explicit Sharing

    func testSelectionChangeRequiresExplicitRetargeting() {
        let doc = makeDocument()
        let original = makeSelection()
        let other = makeSelection(id: "other", quote: "Another paragraph")
        let state = ReviewInspectorState(document: doc, currentSelection: other)
        var store = ReviewInspectorDraftStore()
        store.openComposer(for: doc.documentID, selection: original)
        store.updateComposerBody("Private question", for: doc.documentID)
        store.openComposer(for: doc.documentID, selection: other, audience: .sharedComment)
        XCTAssertNil(store.prepareCreateAnnotationAction(state: state))
        XCTAssertEqual(store.bucket(for: doc.documentID).composer.capturedSelection, original)
        store.useCurrentSelection(state: state)
        guard case .createAnnotation(let request) = store.prepareCreateAnnotationAction(state: state) else {
            return XCTFail("Expected retargeted note")
        }
        XCTAssertEqual(request.selectionID, other.selectionID)
        XCTAssertEqual(request.audience, .privateNote)
        XCTAssertEqual(request.body, "Private question")
    }

    func testPrivateDraftNeedsExactReviewAndIsRecoverableAfterCollapseOrDiscard() throws {
        let doc = makeDocument()
        let id = doc.documentID
        let selection = makeSelection()
        var store = ReviewInspectorDraftStore()
        store.openComposer(for: id, selection: selection)
        store.updateComposerBody("Private", for: id)
        let first = store.bucket(for: id).composer
        XCTAssertFalse(store.setComposerAudience(.sharedComment, for: id))
        store.cancelComposer(for: id)
        XCTAssertFalse(store.bucket(for: id).composer.isExpanded)
        store.openComposer(for: id, selection: makeSelection(id: "moved"), audience: .sharedComment)
        XCTAssertEqual(store.bucket(for: id).composer, first)
        store.updateComposerBody("New text", for: id)
        XCTAssertFalse(store.setComposerAudience(.sharedComment, for: id, reviewedDraft: first))
        let unverified = store.bucket(for: id).composer
        XCTAssertFalse(store.setComposerAudience(.sharedComment, for: id, reviewedDraft: unverified))
        let anchor = try captureAnchor(in: selection.quote, quote: selection.quote,
                                       surface: .renderedMarkdown, revision: selection.revision.revision)
        store.rememberAnchor(anchor, for: selection)
        // An approval covers only the exact text that was reviewed, down to its bytes.
        for (reviewed, typed) in [("New text", "New text, still typing"), ("Caf\u{E9}", "Cafe\u{301}")] {
            store.updateComposerBody(reviewed, for: id)
            let saved = store.bucket(for: id).composer
            XCTAssertEqual(saved.anchor, anchor)
            store.updateComposerBody(typed, for: id)
            XCTAssertFalse(store.setComposerAudience(.sharedComment, for: id, reviewedDraft: saved), typed)
            XCTAssertEqual(store.bucket(for: id).composer.audience, .privateNote, typed)
        }
        store.updateComposerBody("New text", for: id)
        let final = store.bucket(for: id).composer
        XCTAssertTrue(store.setComposerAudience(.sharedComment, for: id, reviewedDraft: final))
        store.discardComposer(for: id)
        XCTAssertFalse(store.bucket(for: id).composer.hasUnsentText)
        store.undoDiscard(for: "another")
        XCTAssertFalse(store.bucket(for: "another").composer.hasUnsentText)
        store.undoDiscard(for: id)
        let recovered = store.bucket(for: id).composer
        XCTAssertEqual(recovered.body, "New text")
        XCTAssertEqual(recovered.audience, .sharedComment)
        XCTAssertEqual(recovered.capturedSelection, selection)
        XCTAssertNil(store.bucket(for: id).discardedComposer)
    }

    func testAudienceChangeShowsTheLatestDraftAndSharesNothingUntilSaved() throws {
        let doc = ReviewDocumentContext(documentID: "doc-a", title: "Plan", version: .init(currentRevision: Self.rev1),
                                        agentAccessEnabled: true, libraryName: "Northlight")
        let id = doc.documentID
        let selection = makeSelection()
        let state = ReviewInspectorState(document: doc, currentSelection: selection)
        var store = ReviewInspectorDraftStore()
        store.openComposer(for: id, selection: selection)
        store.updateComposerBody("Try the pier after sunse", for: id)
        let opened = store.bucket(for: id).composer
        // The last character and the verified passage arrive after the confirmation opens.
        store.updateComposerBody("Try the pier after sunset", for: id)
        try store.rememberAnchor(captureAnchor(in: selection.quote, quote: selection.quote,
                                               surface: .renderedMarkdown, revision: selection.revision.revision), for: selection)
        let shown = ReviewInspectorPresentation.draftToConfirm(opened: opened, current: store.bucket(for: id).composer)
        XCTAssertEqual(shown.body, "Try the pier after sunset")
        XCTAssertFalse(store.setComposerAudience(.sharedComment, for: id, reviewedDraft: opened))
        XCTAssertEqual(store.bucket(for: id).composer, shown, "Declining or a stale approval leaves the private draft exactly as it was")

        XCTAssertTrue(store.setComposerAudience(.sharedComment, for: id, reviewedDraft: shown))
        XCTAssertNil(store.bucket(for: id).composer.pendingOperationID, "Continuing only changes the draft")
        XCTAssertEqual(store.bucket(for: id).composer.body, shown.body)
        guard case .createAnnotation(let request) = store.prepareCreateAnnotationAction(state: state) else {
            return XCTFail("Saving should create the comment")
        }
        XCTAssertEqual(request.audience, .sharedComment)
        XCTAssertEqual(request.body, shown.body)

        // A confirmation never moves to a different passage.
        var moved = shown
        moved.capturedSelection = makeSelection(id: "other")
        XCTAssertEqual(ReviewInspectorPresentation.draftToConfirm(opened: opened, current: moved), opened)
    }

    func testSharingDisclosureNamesTheLibraryAndTheButtonThatShares() {
        func disclosure(_ access: Bool, library: String = "Northlight") -> String {
            ReviewInspectorPresentation.sharingDisclosure(for: ReviewDocumentContext(
                documentID: "a", title: "Plan", version: .init(currentRevision: Self.rev1), agentAccessEnabled: access, libraryName: library
            ))
        }
        XCTAssertEqual(disclosure(true), "Your draft stays private until you choose Share with Agents. "
            + "Agents with access to “Northlight” can then read this quote and your comment.")
        XCTAssertEqual(disclosure(false), "Your draft stays private until you choose Save for future sharing. "
            + "Agents can’t read “Northlight” now. If you turn on access later, they can read saved comments.")
        XCTAssertTrue(disclosure(true, library: "").contains("access to this library"))
    }

    /// Agent access changes nothing else in the open comment editor, so its drawing must differ only by the button.
    func testShareButtonFollowsAgentAccess() async throws {
        let selection = makeSelection()
        func document(_ access: Bool) -> ReviewDocumentContext {
            ReviewDocumentContext(documentID: "doc-a", title: "Plan", version: .init(currentRevision: Self.rev1),
                                  agentAccessEnabled: access, libraryName: "Northlight")
        }
        XCTAssertEqual(ReviewInspectorPresentation.shareTitle(for: document(true)), "Share with Agents")
        XCTAssertEqual(ReviewInspectorPresentation.shareTitle(for: document(false)), "Save for future sharing")

        func draw(_ access: Bool) async throws -> [UInt8] {
            let session = ReviewInspectorDraftSession()
            session.draftStore.openComposer(for: "doc-a", selection: selection, audience: .sharedComment)
            session.draftStore.updateComposerBody("How do we roll back?", for: "doc-a")
            let state = ReviewInspectorState(document: document(access), currentSelection: selection)
            XCTAssertTrue(session.draftStore.canSubmitComposer(state: state))
            let (host, window) = hostInspector(state, session: session)
            defer { window.close() }
            try await settle(host)
            let image = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: image)
            let bytes = try XCTUnwrap(image.bitmapData)
            return Array(UnsafeBufferPointer(start: bytes, count: image.bytesPerRow * image.pixelsHigh))
        }
        func changes(_ a: [UInt8], _ b: [UInt8]) -> Int {
            XCTAssertEqual(a.count, b.count)
            return zip(a, b).reduce(0) { $0 + (abs(Int($1.0) - Int($1.1)) > 15 ? 1 : 0) }
        }
        let shared = try await draw(true)
        let repeated = try await draw(true)
        let saved = try await draw(false)
        XCTAssertEqual(changes(shared, repeated), 0, "The same editor draws the same way twice")
        XCTAssertGreaterThan(changes(shared, saved), 100, "The button kept its title when agent access changed")
    }

    func testKeepOriginalRequiresExactAnchoredRevisionAndExplicitChoice() throws {
        let doc = makeDocument()
        let selection = makeSelection(quote: "a unique quote")
        let revision = Self.rev1.revision
        let anchor = try captureAnchor(in: selection.quote, quote: selection.quote, surface: .renderedMarkdown, revision: revision)
        var store = ReviewInspectorDraftStore()
        store.openComposer(for: doc.documentID, selection: selection)
        store.updateComposerBody("Check", for: doc.documentID)
        let state = ReviewInspectorState(document: doc, currentSelection: makeSelection(id: "moved"))
        store.keepOriginalQuote(in: state)
        XCTAssertFalse(store.canSubmitComposer(state: state))
        store.rememberAnchor(anchor, for: selection)
        XCTAssertFalse(store.canSubmitComposer(state: state))
        store.keepOriginalQuote(in: state)
        XCTAssertTrue(store.canSubmitComposer(state: state))
        let stale = makeDocument(version: .init(currentRevision: Self.rev1Reverted))
        XCTAssertFalse(store.canSubmitComposer(state: .init(document: stale)))
        guard case .createAnnotation(let request) = store.prepareCreateAnnotationAction(state: state) else {
            return XCTFail("Original quote should be verifiable")
        }
        XCTAssertEqual(request.originalAnchor, anchor)
        XCTAssertEqual(request.selectionID, selection.selectionID)
        XCTAssertTrue(DocumentReviewAnchorEngine.verifiesOriginalQuote(anchor, in: selection.quote, revision: revision))
        XCTAssertFalse(DocumentReviewAnchorEngine.verifiesOriginalQuote(anchor, in: selection.quote, revision: "new"))
        let padding = String(repeating: "a", count: 600)
        let passage = padding + selection.quote + padding
        let duplicate = passage + passage
        let ambiguous = try captureAnchor(in: duplicate, quote: selection.quote, surface: .renderedMarkdown, revision: revision)
        XCTAssertFalse(DocumentReviewAnchorEngine.verifiesOriginalQuote(ambiguous, in: duplicate, revision: revision))
    }

    func testComposerDefaultsToPrivateAndAllowsHighlightOnly() {
        let doc = makeDocument()
        let selection = makeSelection()
        let state = ReviewInspectorState(document: doc, currentSelection: selection)
        var store = ReviewInspectorDraftStore()

        store.openComposer(for: doc.documentID, selection: selection)

        let draft = store.bucket(for: doc.documentID).composer
        XCTAssertTrue(draft.isExpanded)
        XCTAssertEqual(draft.audience, .privateNote)
        XCTAssertEqual(store.composerSubmitTitle(for: doc.documentID), "Save Highlight")
        XCTAssertTrue(store.canSubmitComposer(state: state))

        let opID = UUID()
        let action = store.prepareCreateAnnotationAction(state: state, operationID: opID)
        XCTAssertEqual(
            action,
            .createAnnotation(
                ReviewCreateAnnotationRequest(
                    operationID: opID,
                    documentID: doc.documentID,
                    revision: Self.rev1,
                    selectionID: selection.selectionID,
                    audience: .privateNote,
                    body: ""
                )
            )
        )

        store.updateComposerBody("Check staging metrics", for: doc.documentID)
        XCTAssertEqual(store.composerSubmitTitle(for: doc.documentID), "Save Private Note")
    }

    func testSharedCommentRequiresExplicitAudienceNonEmptyTextAndPermission() {
        let doc = makeDocument()
        let selection = makeSelection()
        let state = ReviewInspectorState(document: doc, currentSelection: selection)
        var store = ReviewInspectorDraftStore()

        store.openComposer(for: doc.documentID, selection: selection)
        store.setComposerAudience(.sharedComment, for: doc.documentID)

        XCTAssertEqual(store.composerSubmitTitle(for: doc.documentID), "Share Comment")
        XCTAssertFalse(store.canSubmitComposer(state: state))

        store.updateComposerBody("   \n  ", for: doc.documentID)
        XCTAssertFalse(store.canSubmitComposer(state: state))

        store.updateComposerBody("How do we roll back if the migration fails?", for: doc.documentID)
        XCTAssertTrue(store.canSubmitComposer(state: state))

        let sharingDisabledState = ReviewInspectorState(
            document: makeDocument(canCreateSharedComment: false),
            currentSelection: selection
        )
        XCTAssertFalse(store.canSubmitComposer(state: sharingDisabledState))
    }

    // MARK: - Draft Preservation Across Failure & Completion

    func testDocumentSwitchReleasesCancelledSubmissionAndPreservesComposer() {
        let doc = makeDocument()
        let selection = makeSelection()
        let state = ReviewInspectorState(document: doc, currentSelection: selection)
        var store = ReviewInspectorDraftStore()
        store.openComposer(for: doc.documentID, selection: selection, audience: .sharedComment)
        store.updateComposerBody("Keep this question", for: doc.documentID)
        let id = UUID()
        XCTAssertNotNil(store.prepareCreateAnnotationAction(state: state, operationID: id))
        store.reconcile(with: ReviewInspectorState(document: doc, operations: .init(inFlightOperationIDs: [id])))
        XCTAssertEqual(store.bucket(for: doc.documentID).composer.pendingOperationID, id)

        store.handleDocumentChange(from: doc.documentID, to: "doc-b")
        store.reconcile(with: ReviewInspectorState(document: makeDocument(id: "doc-b")))
        store.reconcile(with: state)
        let draft = store.bucket(for: doc.documentID).composer
        XCTAssertNil(draft.pendingOperationID)
        XCTAssertEqual(draft.body, "Keep this question")
        XCTAssertEqual(draft.audience, .sharedComment)
        XCTAssertEqual(draft.capturedSelection, selection)
        store.cancelComposer(for: doc.documentID)
        store.resumeComposer(for: doc.documentID)
        XCTAssertTrue(store.canSubmitComposer(state: state))
        store.discardComposer(for: doc.documentID)
        XCTAssertFalse(store.bucket(for: doc.documentID).composer.hasUnsentText)
    }

    func testReviewLoadingAndUnavailableActions() {
        XCTAssertTrue(ReviewInspectorState(isLoading: true).isLoadingDocument)
        XCTAssertFalse(ReviewInspectorState.empty.isLoadingDocument)
        XCTAssertFalse(ReviewInspectorState(document: makeDocument(), isLoading: true).isLoadingDocument)
        XCTAssertTrue(ReviewDocumentAvailability.available.isAvailable)
        XCTAssertFalse(ReviewDocumentAvailability.unavailable(reason: "Offline").isAvailable)
        XCTAssertFalse(ReviewDocumentAvailability.staleOnDisk(detail: "Changed").isAvailable)
        let statuses: [ReviewAnchorStatus] = [.attached(locationLabel: "Locating…"), .ambiguous(matchCount: 2),
                                              .missing(), .unavailable(detail: "Too long")]
        for status in statuses {
            XCTAssertEqual(status.disabledNavigationHelp, status.detailMessage)
        }
        XCTAssertFalse(ReviewAnchorStatus.attached().disabledNavigationHelp.contains("missing"))
    }

    func testLastReadAloneProvidesComparisonMenu() {
        let pinned = makeDocument(version: .init(
            currentRevision: Self.rev1,
            baseline: .init(id: "pinned", label: "Pinned", revision: Self.rev1, hasChangesSinceBaseline: false, canCompare: false),
            baselineOptions: [.init(id: "pinned", title: "Pinned", revision: Self.rev1, isSelected: true)]
        ))
        XCTAssertEqual(ReviewInspectorPresentation.comparisonLabel(for: pinned.version, hasMenu: false), "Pinned · \(Self.rev1.displayLabel)")
        XCTAssertEqual(ReviewInspectorPresentation.comparisonLabel(for: pinned.version, hasMenu: true), "Comparison options")
        XCTAssertNil(ReviewInspectorPresentation.comparisonLabel(for: .init(currentRevision: Self.rev1), hasMenu: false))
        XCTAssertFalse(ReviewInspectorPresentation.hasBaselineMenuChoices(
            document: pinned, canAdvanceBaseline: false, canCompareLastRead: false
        ))
        XCTAssertTrue(ReviewInspectorPresentation.hasBaselineMenuChoices(
            document: pinned, canAdvanceBaseline: false, canCompareLastRead: true
        ))
        let doc = makeDocument()
        XCTAssertFalse(ReviewInspectorPresentation.hasBaselineMenuChoices(
            document: doc, canAdvanceBaseline: false, canCompareLastRead: false
        ))
        XCTAssertTrue(ReviewInspectorPresentation.hasBaselineMenuChoices(
            document: doc, canAdvanceBaseline: false, canCompareLastRead: true
        ))
    }

    func testFailedComposerSubmissionPreservesDraftAndAudienceUntilSuccess() {
        let doc = makeDocument()
        let selection = makeSelection()
        let baseState = ReviewInspectorState(document: doc, currentSelection: selection)
        var store = ReviewInspectorDraftStore()

        store.openComposer(for: doc.documentID, selection: selection, audience: .sharedComment)
        store.updateComposerBody("Add rollback checkpoints before cutover.", for: doc.documentID)

        let op1 = UUID()
        let action = store.prepareCreateAnnotationAction(state: baseState, operationID: op1)
        XCTAssertNotNil(action)

        // Draft must remain intact while in flight and duplicate submit must be disabled.
        let inFlightState = ReviewInspectorState(
            document: doc,
            currentSelection: selection,
            operations: ReviewInspectorOperationState(inFlightOperationIDs: [op1])
        )
        XCTAssertFalse(store.canSubmitComposer(state: inFlightState))
        XCTAssertEqual(
            store.bucket(for: doc.documentID).composer.body,
            "Add rollback checkpoints before cutover."
        )

        // Failed submission releases in-flight lock without erasing entered text or audience.
        let failedState = ReviewInspectorState(
            document: doc,
            currentSelection: selection,
            operations: ReviewInspectorOperationState(
                failure: ReviewInspectorFailure(
                    operationID: op1,
                    documentID: doc.documentID,
                    scope: .composer,
                    message: "Could not save shared comment."
                )
            )
        )
        store.reconcile(with: failedState)

        let afterFailure = store.bucket(for: doc.documentID).composer
        XCTAssertTrue(afterFailure.isExpanded)
        XCTAssertEqual(afterFailure.audience, .sharedComment)
        XCTAssertEqual(afterFailure.body, "Add rollback checkpoints before cutover.")
        XCTAssertNil(afterFailure.pendingOperationID)
        XCTAssertTrue(store.canSubmitComposer(state: failedState))

        // Retrying and succeeding clears draft and resets default audience back to private.
        let op2 = UUID()
        XCTAssertNotNil(store.prepareCreateAnnotationAction(state: failedState, operationID: op2))
        let completedState = ReviewInspectorState(
            document: doc,
            currentSelection: selection,
            operations: ReviewInspectorOperationState(completedOperationIDs: [op2])
        )
        store.reconcile(with: completedState)

        let afterSuccess = store.bucket(for: doc.documentID).composer
        XCTAssertFalse(afterSuccess.isExpanded)
        XCTAssertEqual(afterSuccess.audience, .privateNote)
        XCTAssertEqual(afterSuccess.body, "")
    }

    func testThreadReplyAndNoteEditPreserveDraftsOnFailureAndClearOnCompletion() throws {
        let noteID = UUID()
        let threadID = UUID()
        let note = ReviewPrivateNoteItem(
            id: noteID,
            quote: "Phase 1",
            body: "Original note",
            timestampLabel: "2m ago"
        )
        let thread = ReviewSharedThreadItem(
            id: threadID,
            quote: "Phase 2",
            messages: [
                ReviewThreadMessageItem(
                    id: UUID(),
                    author: .agent,
                    body: "Added rollback section.",
                    timestampLabel: "1m ago"
                )
            ],
            updatedAtLabel: "1m ago"
        )
        let doc = makeDocument(items: [.privateNote(note), .sharedThread(thread)])
        let state = ReviewInspectorState(document: doc)
        var store = ReviewInspectorDraftStore()

        // Private note edit requires actual change.
        store.beginEditingNote(note, documentID: doc.documentID)
        XCTAssertFalse(store.canSubmitNoteEdit(note: note, state: state))
        store.updateNoteEditBody("Updated private reminder", noteID: noteID, documentID: doc.documentID)
        XCTAssertTrue(store.canSubmitNoteEdit(note: note, state: state))

        let editOp = UUID()
        XCTAssertEqual(
            store.prepareEditPrivateNoteAction(note: note, state: state, operationID: editOp),
            .editPrivateNote(
                ReviewEditPrivateNoteRequest(
                    operationID: editOp,
                    documentID: doc.documentID,
                    noteID: noteID,
                    body: "Updated private reminder"
                )
            )
        )

        // Reply requires non-empty text.
        store.openReply(for: threadID, documentID: doc.documentID)
        XCTAssertFalse(store.canSubmitReply(thread: thread, state: state))
        store.updateReplyBody("Verified rollback command.", threadID: threadID, documentID: doc.documentID)
        XCTAssertTrue(store.canSubmitReply(thread: thread, state: state))

        let replyOp = UUID()
        XCTAssertEqual(
            store.prepareReplyAction(thread: thread, state: state, operationID: replyOp),
            .replyToThread(
                ReviewReplyRequest(
                    operationID: replyOp,
                    documentID: doc.documentID,
                    threadID: threadID,
                    body: "Verified rollback command."
                )
            )
        )

        // Failure keeps reply draft intact while edit succeeds and clears.
        let partialState = ReviewInspectorState(
            document: doc,
            operations: ReviewInspectorOperationState(
                completedOperationIDs: [editOp],
                failure: ReviewInspectorFailure(
                    operationID: replyOp,
                    documentID: doc.documentID,
                    scope: .sharedThread(threadID),
                    message: "Disk full"
                )
            )
        )
        store.reconcile(with: partialState)

        XCTAssertNil(store.bucket(for: doc.documentID).noteEdits[noteID])
        XCTAssertEqual(store.bucket(for: doc.documentID).replies[threadID]?.body, "Verified rollback command.")
        XCTAssertNil(store.bucket(for: doc.documentID).replies[threadID]?.pendingOperationID)

        // Then the retried reply succeeds while a second edit fails.
        store.beginEditingNote(note, documentID: doc.documentID)
        store.updateNoteEditBody("Second reminder", noteID: noteID, documentID: doc.documentID)
        let failedEditOp = UUID()
        let retriedReplyOp = UUID()
        XCTAssertNotNil(store.prepareEditPrivateNoteAction(note: note, state: state, operationID: failedEditOp))
        XCTAssertNotNil(store.prepareReplyAction(thread: thread, state: state, operationID: retriedReplyOp))
        XCTAssertEqual(store.bucket(for: doc.documentID).noteEdits[noteID]?.pendingOperationID, failedEditOp)
        let savingState = ReviewInspectorState(
            document: doc, operations: ReviewInspectorOperationState(inFlightOperationIDs: [failedEditOp, retriedReplyOp])
        )
        XCTAssertFalse(store.canSubmitNoteEdit(note: note, state: savingState))
        store.reconcile(with: ReviewInspectorState(
            document: doc,
            operations: ReviewInspectorOperationState(
                completedOperationIDs: [retriedReplyOp],
                failure: ReviewInspectorFailure(
                    operationID: failedEditOp,
                    documentID: doc.documentID,
                    scope: .privateNote(noteID),
                    message: "Disk full"
                )
            )
        ))
        XCTAssertNil(store.bucket(for: doc.documentID).replies[threadID])
        let failedEdit = try XCTUnwrap(store.bucket(for: doc.documentID).noteEdits[noteID])
        XCTAssertEqual(failedEdit.body, "Second reminder")
        XCTAssertNil(failedEdit.pendingOperationID)
        XCTAssertTrue(store.canSubmitNoteEdit(note: note, state: state))
    }

    // MARK: - Cross-Document Isolation & Exact Revision Selection Guard

    func testRenameStagesChainedMovesAndKeepsDisplacedTextReadOnly() {
        let library = UUID()
        let ids = ["A", "B", "C"].map { DocumentID(libraryID: library, relativePath: $0 + ".md") }
        let keys = ids.map { DocumentReviewFormatting.documentKey(for: $0) }
        var drafts = ReviewInspectorDraftStore()
        for key in keys {
            drafts.openComposer(for: key, selection: makeSelection(documentID: key))
            drafts.updateComposerBody(key, for: key)
        }
        drafts.remap([ids[0]: ids[1], ids[1]: ids[2]])
        XCTAssertTrue(drafts.bucket(for: keys[0]).isEmpty)
        XCTAssertEqual(drafts.bucket(for: keys[1]).composer.body, keys[0])
        XCTAssertEqual(drafts.bucket(for: keys[2]).composer.body, keys[1])
        XCTAssertEqual(drafts.bucket(for: keys[2]).displacedText, [keys[2]])
        let state = ReviewInspectorState(document: makeDocument(id: keys[2]), currentSelection: makeSelection(documentID: keys[2]))
        XCTAssertFalse(drafts.canSubmitComposer(state: state))
        XCTAssertFalse(drafts.setComposerAudience(.sharedComment, for: keys[2]))
        drafts.useCurrentSelection(state: state)
        XCTAssertTrue(drafts.canSubmitComposer(state: state))
        XCTAssertEqual(drafts.bucket(for: keys[2]).composer.body, keys[1])
    }

    func testDraftsAndSelectionsNeverLeakAcrossDocumentsOrRevisions() {
        let docA = makeDocument(id: "doc-a")
        let docB = makeDocument(id: "doc-b")
        let selA = makeSelection(id: "sel-a", documentID: "doc-a", revision: Self.rev1)
        let selB = makeSelection(id: "sel-b", documentID: "doc-b", revision: Self.rev1)

        var store = ReviewInspectorDraftStore()
        store.openComposer(for: docA.documentID, selection: selA, audience: .sharedComment)
        store.updateComposerBody("Only for doc A", for: docA.documentID)

        let noteTarget = ReviewAnnotationTarget(id: UUID(), kind: .privateNote)
        store.requestDeleteConfirmation(target: noteTarget, documentID: docA.documentID)

        store.handleDocumentChange(from: docA.documentID, to: docB.documentID)

        // Doc B sees a clean default composer and no confirmation from doc A.
        let bucketB = store.bucket(for: docB.documentID)
        XCTAssertFalse(bucketB.composer.isExpanded)
        XCTAssertEqual(bucketB.composer.audience, .privateNote)
        XCTAssertEqual(bucketB.composer.body, "")
        XCTAssertNil(bucketB.pendingDelete)

        // Doc A retains its unsent draft safely, but its transient delete confirmation was cleared.
        let bucketA = store.bucket(for: docA.documentID)
        XCTAssertEqual(bucketA.composer.body, "Only for doc A")
        XCTAssertNil(bucketA.pendingDelete)

        // Stale selection from doc A cannot be used on doc B.
        let crossDocState = ReviewInspectorState(document: docB, currentSelection: selA)
        XCTAssertNil(crossDocState.activeSelectionForCurrentDocument)

        // Reverted-content selection with earlier revisionGeneration cannot bind to newer generation.
        let revertedDoc = makeDocument(
            id: "doc-a",
            version: ReviewVersionSummary(currentRevision: Self.rev1Reverted)
        )
        let staleGenState = ReviewInspectorState(document: revertedDoc, currentSelection: selA)
        XCTAssertNil(staleGenState.activeSelectionForCurrentDocument)

        // Valid selection on doc B works independently of doc A's draft.
        let stateB = ReviewInspectorState(document: docB, currentSelection: selB)
        XCTAssertEqual(stateB.activeSelectionForCurrentDocument, selB)
    }

    // MARK: - Reattachment & Delete Confirmation

    func testExplicitReattachmentRequiresMatchingSelectionAndClearsOnlyOnSuccess() {
        let threadID = UUID()
        let thread = ReviewSharedThreadItem(
            id: threadID,
            quote: "Old missing passage",
            messages: [
                ReviewThreadMessageItem(
                    id: UUID(),
                    author: .human,
                    body: "Please clarify timeout.",
                    timestampLabel: "10m ago"
                )
            ],
            anchorStatus: .missing(),
            updatedAtLabel: "10m ago"
        )
        let doc = makeDocument(items: [.sharedThread(thread)])
        var store = ReviewInspectorDraftStore()

        store.beginReattach(target: thread.target, documentID: doc.documentID)
        XCTAssertTrue(store.isReattaching(target: thread.target, documentID: doc.documentID))

        // Without selection, confirm is disabled.
        let noSelectionState = ReviewInspectorState(document: doc, currentSelection: nil)
        XCTAssertFalse(store.canConfirmReattach(target: thread.target, state: noSelectionState))
        XCTAssertNil(store.prepareReattachAction(target: thread.target, state: noSelectionState))

        // With valid selection, emits explicit reattach request.
        let selection = makeSelection(id: "sel-new", documentID: doc.documentID, revision: Self.rev1)
        let readyState = ReviewInspectorState(document: doc, currentSelection: selection)
        XCTAssertTrue(store.canConfirmReattach(target: thread.target, state: readyState))

        let opID = UUID()
        XCTAssertEqual(
            store.prepareReattachAction(target: thread.target, state: readyState, operationID: opID),
            .reattachAnnotation(
                ReviewReattachRequest(
                    operationID: opID,
                    documentID: doc.documentID,
                    target: thread.target,
                    selectionID: "sel-new",
                    revision: Self.rev1
                )
            )
        )

        // While in flight, duplicate confirmation is locked while reattach draft remains active.
        let inFlightState = ReviewInspectorState(
            document: doc,
            currentSelection: selection,
            operations: ReviewInspectorOperationState(inFlightOperationIDs: [opID])
        )
        XCTAssertTrue(store.isReattaching(target: thread.target, documentID: doc.documentID))
        XCTAssertFalse(store.canConfirmReattach(target: thread.target, state: inFlightState))
        XCTAssertNil(store.prepareReattachAction(target: thread.target, state: inFlightState))

        // Failure keeps reattach draft active and releases retry lock.
        let failedState = ReviewInspectorState(
            document: doc,
            currentSelection: selection,
            operations: ReviewInspectorOperationState(
                failure: ReviewInspectorFailure(
                    operationID: opID,
                    documentID: doc.documentID,
                    scope: .sharedThread(threadID),
                    message: "Reattach failed"
                )
            )
        )
        store.reconcile(with: failedState)
        XCTAssertTrue(store.isReattaching(target: thread.target, documentID: doc.documentID))
        XCTAssertNil(store.bucket(for: doc.documentID).activeReattach?.pendingOperationID)
        XCTAssertTrue(store.canConfirmReattach(target: thread.target, state: failedState))

        // Stale completion for the failed operation cannot clear the active reattach draft.
        let staleCompletedState = ReviewInspectorState(
            document: doc,
            currentSelection: selection,
            operations: ReviewInspectorOperationState(completedOperationIDs: [opID])
        )
        store.reconcile(with: staleCompletedState)
        XCTAssertTrue(store.isReattaching(target: thread.target, documentID: doc.documentID))
        XCTAssertNil(store.bucket(for: doc.documentID).activeReattach?.pendingOperationID)

        // Retrying submits a fresh operation ID; stale completion cannot clear the retry,
        // and only completion of the retry operation clears the reattach draft.
        let retryOpID = UUID()
        XCTAssertEqual(
            store.prepareReattachAction(target: thread.target, state: failedState, operationID: retryOpID),
            .reattachAnnotation(
                ReviewReattachRequest(
                    operationID: retryOpID,
                    documentID: doc.documentID,
                    target: thread.target,
                    selectionID: "sel-new",
                    revision: Self.rev1
                )
            )
        )
        XCTAssertEqual(store.bucket(for: doc.documentID).activeReattach?.pendingOperationID, retryOpID)

        let staleCompletedDuringRetryState = ReviewInspectorState(
            document: doc,
            currentSelection: selection,
            operations: ReviewInspectorOperationState(
                inFlightOperationIDs: [retryOpID],
                completedOperationIDs: [opID]
            )
        )
        store.reconcile(with: staleCompletedDuringRetryState)
        XCTAssertTrue(store.isReattaching(target: thread.target, documentID: doc.documentID))
        XCTAssertEqual(store.bucket(for: doc.documentID).activeReattach?.pendingOperationID, retryOpID)
        XCTAssertFalse(store.canConfirmReattach(target: thread.target, state: staleCompletedDuringRetryState))

        let completedRetryState = ReviewInspectorState(
            document: doc,
            currentSelection: selection,
            operations: ReviewInspectorOperationState(completedOperationIDs: [retryOpID])
        )
        store.reconcile(with: completedRetryState)
        XCTAssertFalse(store.isReattaching(target: thread.target, documentID: doc.documentID))
        XCTAssertNil(store.bucket(for: doc.documentID).activeReattach)
    }

    func testCancelledOperationsReleaseLocksAndDismissConfirmationsWithoutLosingText() {
        let id = UUID()
        let bucket = ReviewDocumentDraftBucket(
            noteEdits: [id: .init(body: "Edit", originalBody: "Original", pendingOperationID: UUID())],
            replies: [id: .init(body: "Reply", pendingOperationID: UUID())],
            activeReattach: .init(target: .init(id: id, kind: .privateNote), pendingOperationID: UUID()),
            pendingResolutionOperationIDs: [id: UUID()], pendingVersionOperationID: UUID()
        )
        var drafts = ReviewInspectorDraftStore(buckets: ["A": bucket])
        drafts.reconcile(with: .empty)
        let released = drafts.bucket(for: "A")
        XCTAssertEqual(released.noteEdits[id], .init(body: "Edit", originalBody: "Original"))
        XCTAssertEqual(released.replies[id], .init(body: "Reply"))
        XCTAssertNil(released.activeReattach)
        XCTAssertTrue(released.pendingResolutionOperationIDs.isEmpty)
        XCTAssertNil(released.pendingVersionOperationID)
    }

    func testDeleteRequiresConfirmationAndCancelsConflictingReattach() {
        let noteID = UUID()
        let note = ReviewPrivateNoteItem(id: noteID, quote: "Key metric", body: "Private", timestampLabel: "Now")
        let doc = makeDocument(items: [.privateNote(note)])
        let state = ReviewInspectorState(document: doc)
        var store = ReviewInspectorDraftStore()

        // Cannot confirm delete before explicit confirmation request.
        XCTAssertFalse(store.canConfirmDelete(target: note.target, state: state))
        XCTAssertNil(store.prepareConfirmDeleteAction(target: note.target, state: state))

        store.beginReattach(target: note.target, documentID: doc.documentID)
        store.requestDeleteConfirmation(target: note.target, documentID: doc.documentID)
        XCTAssertFalse(store.isReattaching(target: note.target, documentID: doc.documentID))
        XCTAssertTrue(store.isAwaitingDeleteConfirmation(target: note.target, documentID: doc.documentID))
        XCTAssertTrue(store.canConfirmDelete(target: note.target, state: state))

        // The document must still be available and still hold that exact kind of annotation.
        let offline = makeDocument(availability: .unavailable(reason: "Offline"), items: doc.items)
        XCTAssertFalse(store.canConfirmDelete(target: note.target, state: ReviewInspectorState(document: offline)))
        let sameIDThread = ReviewSharedThreadItem(id: noteID, quote: "Key metric", messages: [], updatedAtLabel: "Now")
        let replaced = makeDocument(items: [.sharedThread(sameIDThread)])
        XCTAssertFalse(store.canConfirmDelete(target: note.target, state: ReviewInspectorState(document: replaced)))

        let deleteOp = UUID()
        XCTAssertEqual(
            store.prepareConfirmDeleteAction(target: note.target, state: state, operationID: deleteOp),
            .deleteAnnotation(
                operationID: deleteOp,
                documentID: doc.documentID,
                target: note.target
            )
        )

        let doneState = ReviewInspectorState(
            document: doc,
            operations: ReviewInspectorOperationState(completedOperationIDs: [deleteOp])
        )
        store.reconcile(with: doneState)
        XCTAssertFalse(store.isAwaitingDeleteConfirmation(target: note.target, documentID: doc.documentID))
    }

    func testRevisionLabelTrimsShortensAndFallsBackToGeneration() {
        XCTAssertEqual(ReviewRevisionToken(revision: " a1b2c3d4e5 ", revisionGeneration: 1).displayLabel, "a1b2c3d")
        XCTAssertEqual(ReviewRevisionToken(revision: "abc", revisionGeneration: 1).displayLabel, "abc")
        XCTAssertEqual(ReviewRevisionToken(revision: " ", revisionGeneration: 4).displayLabel, "rev 4")
        XCTAssertNotEqual(Self.rev1, Self.rev1Reverted)
    }

    // MARK: - Version Header: Exact Approval, Invalidation & Separate Read/Reviewed

    func testApprovalEnforcesExactCurrentRevisionAndClearInvalidation() {
        var store = ReviewInspectorDraftStore()

        let invalidatedVersion = ReviewVersionSummary(
            currentRevision: Self.rev2,
            baseline: ReviewBaselineSummary(
                id: "comment-baseline",
                label: "Commented",
                revision: Self.rev1,
                hasChangesSinceBaseline: true,
                canCompare: true
            ),
            baselineOptions: [
                ReviewBaselineOption(id: "comment-baseline", title: "Commented", revision: Self.rev1, isSelected: true),
                ReviewBaselineOption(id: "last-read", title: "Last Read", revision: Self.rev1, isSelected: false)
            ],
            canAdvanceBaselineToCurrent: true,
            approval: .invalidatedByChange(
                previousRevisionLabel: Self.rev1.displayLabel,
                approvedAtLabel: "Yesterday",
                detail: nil
            ),
            readingStatus: .unread,
            inboxReviewStatus: .pendingReview,
            submittedGeneration: 7
        )
        let doc = makeDocument(version: invalidatedVersion)
        let state = ReviewInspectorState(document: doc)

        XCTAssertTrue(
            ReviewInspectorPresentation.canApproveCurrentRevision(
                document: doc,
                operations: state.operations,
                pendingVersionOperationID: nil
            )
        )
        XCTAssertTrue(ReviewInspectorPresentation.canCompareWithBaseline(document: doc))

        // Separate read / inbox review actions never approve the revision.
        let readOp = UUID()
        XCTAssertEqual(
            store.prepareMarkReadAction(state: state, operationID: readOp),
            .markRevisionRead(operationID: readOp, documentID: doc.documentID, revision: Self.rev2)
        )
        XCTAssertEqual(store.bucket(for: doc.documentID).pendingVersionAction, .markRead)
        let reviewedOp = UUID()
        XCTAssertEqual(
            store.prepareMarkInboxReviewedAction(state: state, operationID: reviewedOp),
            .markInboxReviewed(operationID: reviewedOp, documentID: doc.documentID, revision: Self.rev2, submittedGeneration: 7)
        )

        // Explicit approval binds to exact current revision token.
        let approveOp = UUID()
        XCTAssertEqual(
            store.prepareApproveCurrentRevisionAction(state: state, operationID: approveOp),
            .approveCurrentRevision(operationID: approveOp, documentID: doc.documentID, revision: Self.rev2)
        )

        XCTAssertEqual(store.bucket(for: doc.documentID).pendingVersionAction, .approve)

        // Stale revision or already approved revision disallows fresh approval.
        let staleDoc = makeDocument(
            version: ReviewVersionSummary(
                currentRevision: Self.rev2,
                approval: .staleRevision(detail: "Newer revision on disk.")
            )
        )
        XCTAssertFalse(
            ReviewInspectorPresentation.canApproveCurrentRevision(
                document: staleDoc,
                operations: .idle,
                pendingVersionOperationID: nil
            )
        )

        let approvedDoc = makeDocument(
            version: ReviewVersionSummary(
                currentRevision: Self.rev2,
                approval: .approved(revision: Self.rev2, approvedAtLabel: "Just now", canRevoke: true)
            )
        )
        XCTAssertFalse(
            ReviewInspectorPresentation.canApproveCurrentRevision(
                document: approvedDoc,
                operations: .idle,
                pendingVersionOperationID: nil
            )
        )
        XCTAssertTrue(
            ReviewInspectorPresentation.canRevokeApproval(
                document: approvedDoc,
                operations: .idle,
                pendingVersionOperationID: nil
            )
        )
    }

    func testInboxActionsCarryTheSubmissionTheyShowOrNone() {
        // Neither value matches the revision's own generation, so a substitute can't pass.
        for generation in [nil, 7] as [UInt64?] {
            func state(_ status: ReviewInboxStatus) -> ReviewInspectorState {
                ReviewInspectorState(document: makeDocument(version: ReviewVersionSummary(
                    currentRevision: Self.rev2,
                    inboxReviewStatus: status,
                    submittedGeneration: generation
                )))
            }
            var store = ReviewInspectorDraftStore()
            let reviewedOp = UUID()
            XCTAssertEqual(
                store.prepareMarkInboxReviewedAction(state: state(.pendingReview), operationID: reviewedOp),
                .markInboxReviewed(operationID: reviewedOp, documentID: "doc-a", revision: Self.rev2, submittedGeneration: generation)
            )
            store = ReviewInspectorDraftStore()
            let reopenOp = UUID()
            XCTAssertEqual(
                store.prepareReopenInboxReviewAction(state: state(.reviewed), operationID: reopenOp),
                .reopenInboxReview(operationID: reopenOp, documentID: "doc-a", revision: Self.rev2, submittedGeneration: generation)
            )
        }
    }

    func testVersionHeaderPrepareActionsPreservePredicatesInFlightLockAndAvailability() {
        var store = ReviewInspectorDraftStore()
        let selectedOption = ReviewBaselineOption(
            id: "comment-baseline",
            title: "Commented",
            revision: Self.rev1,
            isSelected: true
        )
        let selectableOption = ReviewBaselineOption(
            id: "last-read",
            title: "Last Read",
            revision: Self.rev1,
            isSelected: false
        )

        let approvedVersion = ReviewVersionSummary(
            currentRevision: Self.rev2,
            baselineOptions: [selectedOption, selectableOption],
            canAdvanceBaselineToCurrent: true,
            approval: .approved(revision: Self.rev2, approvedAtLabel: "Just now", canRevoke: true),
            readingStatus: .read,
            inboxReviewStatus: .reviewed,
            submittedGeneration: 7
        )
        let approvedDoc = makeDocument(version: approvedVersion)
        let approvedState = ReviewInspectorState(document: approvedDoc)

        // Revoke, select non-selected baseline, advance baseline, and reopen inbox review all succeed.
        let revokeOp = UUID()
        XCTAssertEqual(
            store.prepareRevokeApprovalAction(state: approvedState, operationID: revokeOp),
            .revokeApproval(operationID: revokeOp, documentID: approvedDoc.documentID, revision: Self.rev2)
        )
        XCTAssertEqual(store.bucket(for: approvedDoc.documentID).pendingVersionOperationID, revokeOp)
        XCTAssertEqual(store.bucket(for: approvedDoc.documentID).pendingVersionAction, .revoke)

        // While that version operation is in flight, every version action is blocked.
        let inFlightState = ReviewInspectorState(
            document: approvedDoc,
            operations: ReviewInspectorOperationState(inFlightOperationIDs: [revokeOp])
        )
        XCTAssertNil(store.prepareRevokeApprovalAction(state: inFlightState))
        XCTAssertNil(store.prepareSelectBaselineAction(option: selectableOption, state: inFlightState))
        XCTAssertNil(store.prepareAdvanceBaselineAction(state: inFlightState))
        XCTAssertNil(store.prepareReopenInboxReviewAction(state: inFlightState))

        // Reconciling completion unlocks version actions again.
        store.reconcile(
            with: ReviewInspectorState(
                document: approvedDoc,
                operations: ReviewInspectorOperationState(completedOperationIDs: [revokeOp])
            )
        )
        XCTAssertNil(store.bucket(for: approvedDoc.documentID).pendingVersionOperationID)

        // Already-selected baseline option stays disallowed; unselected option emits .selectBaseline.
        XCTAssertNil(store.prepareSelectBaselineAction(option: selectedOption, state: approvedState))
        let selectOp = UUID()
        XCTAssertEqual(
            store.prepareSelectBaselineAction(option: selectableOption, state: approvedState, operationID: selectOp),
            .selectBaseline(operationID: selectOp, documentID: approvedDoc.documentID, baselineID: selectableOption.id)
        )

        let advanceOp = UUID()
        XCTAssertEqual(
            store.prepareAdvanceBaselineAction(state: approvedState, operationID: advanceOp),
            .advanceBaselineToCurrent(operationID: advanceOp, documentID: approvedDoc.documentID, revision: Self.rev2)
        )

        let reopenOp = UUID()
        XCTAssertEqual(
            store.prepareReopenInboxReviewAction(state: approvedState, operationID: reopenOp),
            .reopenInboxReview(operationID: reopenOp, documentID: approvedDoc.documentID, revision: Self.rev2, submittedGeneration: 7)
        )

        // Unavailable document blocks every version action.
        let unavailableState = ReviewInspectorState(
            document: makeDocument(availability: .unavailable(reason: "The file was deleted."), version: approvedVersion)
        )
        XCTAssertNil(store.prepareRevokeApprovalAction(state: unavailableState))
        XCTAssertNil(store.prepareSelectBaselineAction(option: selectableOption, state: unavailableState))
        XCTAssertNil(store.prepareAdvanceBaselineAction(state: unavailableState))
        XCTAssertNil(store.prepareReopenInboxReviewAction(state: unavailableState))
    }

    // MARK: - Partitioning, Filtering, Quote Bounding & Hosted Layout

    func testPartitionSeparatesPrivateSharedResolvedAndAttentionItems() {
        let privateNote = ReviewPrivateNoteItem(
            id: UUID(),
            quote: "Private excerpt",
            body: "Keep private",
            anchorStatus: .ambiguous(matchCount: 2),
            timestampLabel: "5m ago"
        )
        let openThread = ReviewSharedThreadItem(
            id: UUID(),
            quote: "Open question",
            messages: [
                ReviewThreadMessageItem(id: UUID(), author: .human, body: "Why?", timestampLabel: "4m ago")
            ],
            isResolved: false,
            updatedAtLabel: "4m ago"
        )
        let resolvedThread = ReviewSharedThreadItem(
            id: UUID(),
            quote: "Resolved passage",
            messages: [
                ReviewThreadMessageItem(id: UUID(), author: .human, body: "Fix typo", timestampLabel: "1h ago"),
                ReviewThreadMessageItem(id: UUID(), author: .agent, body: "Fixed.", timestampLabel: "30m ago")
            ],
            anchorStatus: .missing(),
            isResolved: true,
            updatedAtLabel: "30m ago"
        )

        let doc = makeDocument(
            items: [.privateNote(privateNote), .sharedThread(openThread), .sharedThread(resolvedThread)]
        )

        let allPartition = ReviewInspectorPresentation.partition(document: doc, filter: .all)
        XCTAssertEqual(allPartition.activeItems.map(\.id), [privateNote.target, openThread.target])
        XCTAssertEqual(allPartition.resolvedThreads.map(\.id), [resolvedThread.id])

        let privatePartition = ReviewInspectorPresentation.partition(document: doc, filter: .privateNotes)
        XCTAssertEqual(privatePartition.activeItems.map(\.id), [privateNote.target])
        XCTAssertTrue(privatePartition.resolvedThreads.isEmpty)

        let sharedPartition = ReviewInspectorPresentation.partition(document: doc, filter: .shared)
        XCTAssertEqual(sharedPartition.activeItems.map(\.id), [openThread.target])
        XCTAssertEqual(sharedPartition.resolvedThreads.map(\.id), [resolvedThread.id])

        // Attention filter surfaces every broken anchor, including resolved threads.
        let attentionPartition = ReviewInspectorPresentation.partition(document: doc, filter: .needsAttention)
        XCTAssertEqual(attentionPartition.activeItems.map(\.id), [privateNote.target, resolvedThread.target])
        XCTAssertTrue(attentionPartition.resolvedThreads.isEmpty)

        func showsBanner(_ scope: ReviewInspectorErrorScope, in partition: ReviewInspectorPartition, expanded: Bool = false) -> Bool {
            ReviewInspectorPresentation.shouldShowTopLevelBanner(
                for: ReviewInspectorFailure(scope: scope, message: "Failed"),
                partition: partition, showResolvedThreads: expanded, bucket: ReviewDocumentDraftBucket()
            )
        }
        XCTAssertTrue(showsBanner(.privateNote(privateNote.id), in: sharedPartition))
        XCTAssertFalse(showsBanner(.privateNote(privateNote.id), in: allPartition))
        XCTAssertTrue(showsBanner(.sharedThread(openThread.id), in: privatePartition))
        XCTAssertTrue(showsBanner(.sharedThread(resolvedThread.id), in: sharedPartition))
        XCTAssertFalse(showsBanner(.sharedThread(resolvedThread.id), in: sharedPartition, expanded: true))
        XCTAssertFalse(showsBanner(.sharedThread(resolvedThread.id), in: attentionPartition))

        // When no anchors need attention, attention filter falls back cleanly to `.all`.
        let cleanDoc = makeDocument(items: [.sharedThread(openThread)])
        XCTAssertEqual(ReviewInspectorPresentation.effectiveFilter(.needsAttention, for: cleanDoc), .all)
    }

    func testBoundedQuoteCollapsesWhitespaceAndTruncatesLongText() {
        XCTAssertEqual(
            ReviewInspectorPresentation.boundedQuote("  First line\n\n  second\tline  ", maxCharacters: 40),
            "First line second line"
        )
        XCTAssertEqual(
            ReviewInspectorPresentation.boundedQuote("One two three four five", maxCharacters: 12),
            "One two thr…"
        )
        // Exact-length string with trailing whitespace must not truncate.
        XCTAssertEqual(
            ReviewInspectorPresentation.boundedQuote("One two three   \r\n", maxCharacters: 13),
            "One two three"
        )
        // Truncation landing on a space trims trailing space before ellipsis.
        XCTAssertEqual(
            ReviewInspectorPresentation.boundedQuote("1234567890 abc", maxCharacters: 12),
            "1234567890…"
        )
        // Large input with leading whitespace still produces exact truncated output without full split.
        let huge = String(repeating: " \n\t", count: 500) + String(repeating: "word ", count: 2000)
        XCTAssertEqual(
            ReviewInspectorPresentation.boundedQuote(huge, maxCharacters: 20),
            "word word word word…"
        )
        // Grapheme-safe truncation on multi-scalar Unicode characters.
        XCTAssertEqual(
            ReviewInspectorPresentation.boundedQuote("🔥🚀👩‍🚀🎉👍", maxCharacters: 4),
            "🔥🚀👩‍🚀…"
        )
        // Normalizing a newline can join the inserted space and the following mark.
        for limit in [64, 160, 180] {
            let raw = String(repeating: "a\n\u{301}b", count: limit / 4)
            // Foundation's nonliteral replacement can leave a newline before a combining mark.
            let normalized = String(repeating: "a \u{301}b", count: limit / 4)
            XCTAssertEqual(normalized.count, 3 * (limit / 4))
            let exact = normalized + String(repeating: "x", count: limit - normalized.count)
            let input = raw + String(repeating: "x", count: limit - normalized.count)
            XCTAssertEqual(exact.count, limit)
            XCTAssertGreaterThan(input.count, limit)
            XCTAssertEqual(ReviewInspectorPresentation.boundedQuote(input, maxCharacters: limit), exact)
            XCTAssertEqual(ReviewInspectorPresentation.boundedQuote(input + "y", maxCharacters: limit), String(exact.dropLast()) + "…")
        }
        XCTAssertEqual(ReviewInspectorPresentation.boundedQuote("  \r\n\t "), "")
    }

    func testPrivateNoteShortcutFocusesNewEditorAndAcceptsTyping() async throws {
        let document = makeDocument()
        let selection = makeSelection()
        let session = ReviewInspectorDraftSession()
        let host = NSHostingView(rootView: ReviewInspectorView(
            colors: AppearancePreferences.default.resolvedColors(for: .light),
            state: ReviewInspectorState(document: document, currentSelection: selection),
            draftSession: session
        ) { _ in })
        let window = mountFocused(host, size: CGSize(width: 320, height: 640))
        defer { window.close() }

        session.draftStore.openComposer(for: document.documentID, selection: selection)
        session.requestedPrivateNoteFocus = document.documentID
        let deadline = ContinuousClock.now + .seconds(2)
        while !(window.firstResponder is NSTextView), ContinuousClock.now < deadline {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(10))
        }
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
        XCTAssertTrue(editor.isEditable)
        XCTAssertNil(session.requestedPrivateNoteFocus)
        try window.sendPaneKey("x", 7)
        XCTAssertEqual(session.draftStore.bucket(for: document.documentID).composer.body, "x")
    }

    func testFastTypingKeepsEveryCharacterInReviewEditors() async throws {
        let note = ReviewPrivateNoteItem(id: UUID(), quote: "Roll out", body: "Old note", timestampLabel: "Now")
        let thread = ReviewSharedThreadItem(
            id: UUID(), quote: "Two phases",
            messages: [ReviewThreadMessageItem(id: UUID(), author: .human, body: "Why two?", timestampLabel: "Now")],
            updatedAtLabel: "Now"
        )
        let document = makeDocument(items: [.privateNote(note), .sharedThread(thread)])
        let id = document.documentID
        let selection = makeSelection()

        // Queue the whole burst before SwiftUI can render again, as fast typing or dictation does.
        func check(
            _ name: String, open: (inout ReviewInspectorDraftStore) -> Void, body: (ReviewDocumentDraftBucket) -> String?
        ) async throws {
            let session = ReviewInspectorDraftSession()
            open(&session.draftStore)
            let host = NSHostingView(rootView: ReviewInspectorView(
                colors: AppearancePreferences.default.resolvedColors(for: .light),
                state: ReviewInspectorState(document: document, currentSelection: selection),
                draftSession: session
            ) { _ in })
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 320, height: 900),
                styleMask: [.titled], backing: .buffered, defer: false
            )
            window.isReleasedWhenClosed = false
            window.contentView = host
            defer { window.close() }

            func editor(in view: NSView) -> NSTextView? {
                if let text = view as? NSTextView, text.isEditable { return text }
                return view.subviews.lazy.compactMap { editor(in: $0) }.first
            }
            func settle() async throws {
                for _ in 0..<5 {
                    host.layoutSubtreeIfNeeded()
                    try await Task.sleep(for: .milliseconds(10))
                }
            }
            func type(_ text: String) throws {
                for character in text.map(String.init) {
                    let event = try XCTUnwrap(NSEvent.keyEvent(
                        with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                        windowNumber: window.windowNumber, context: nil,
                        characters: character, charactersIgnoringModifiers: character, isARepeat: false, keyCode: 7
                    ))
                    window.sendEvent(event)
                }
            }
            func expect(_ expected: String, _ text: NSTextView, caret: Int, line: UInt = #line) async throws {
                XCTAssertEqual(body(session.draftStore.bucket(for: id)), expected, name, line: line)
                try await settle()
                XCTAssertEqual(text.string, expected, "\(name) after rendering", line: line)
                XCTAssertEqual(body(session.draftStore.bucket(for: id)), expected, name, line: line)
                XCTAssertEqual(text.selectedRange(), NSRange(location: caret, length: 0), name, line: line)
            }

            let deadline = ContinuousClock.now + .seconds(2)
            repeat { try await settle() } while editor(in: host) == nil && ContinuousClock.now < deadline
            let text = try XCTUnwrap(editor(in: host), name)
            XCTAssertTrue(window.makeFirstResponder(text), name)
            try await settle()

            text.selectAll(nil)
            let first = "Try the pier after sunset."
            try type(first)
            try await expect(first, text, caret: first.utf16.count)

            text.selectAll(nil)
            try type("abcdefghijklmno")
            try await expect("abcdefghijklmno", text, caret: 15)

            // Replace a selection in the middle, then keep typing at the caret.
            text.setSelectedRange(NSRange(location: 3, length: 9))
            try type("é漢👩‍🚀!")
            let replaced = "abcé漢👩‍🚀!mno"
            try await expect(replaced, text, caret: "abcé漢👩‍🚀!".utf16.count)
        }

        try await check("composer", open: { $0.openComposer(for: id, selection: selection) }, body: { $0.composer.body })
        try await check("note edit", open: { $0.beginEditingNote(note, documentID: id) }, body: { $0.noteEdits[note.id]?.body })
        try await check("reply", open: { $0.updateReplyBody("", threadID: thread.id, documentID: id) }, body: { $0.replies[thread.id]?.body })
    }

    func testInlineEditorRetriesFocusAfterSavingAndHonorsWithdrawal() async throws {
        var requested = true
        var draft = ""
        func editor(disabled: Bool) -> ReviewInlineTextEditor {
            ReviewInlineTextEditor(
                text: Binding(get: { draft }, set: { draft = $0 }),
                placeholder: "Write a reply",
                accessibilityLabel: "Reply",
                isDisabled: disabled,
                colors: AppearancePreferences.default.resolvedColors(for: .light),
                isFocused: Binding(get: { requested }, set: { requested = $0 })
            )
        }

        let host = NSHostingView(rootView: editor(disabled: true))
        let window = mountFocused(host, size: CGSize(width: 320, height: 112))
        defer { window.close() }

        func waitForFocus(_ expected: Bool, line: UInt = #line) async throws {
            let deadline = ContinuousClock.now + .seconds(2)
            repeat {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(10))
                if (window.firstResponder is NSTextView) == expected { return }
            } while ContinuousClock.now < deadline
            XCTFail("Expected text editor focus to be \(expected)", line: line)
        }

        try await waitForFocus(false)
        XCTAssertTrue(requested)
        host.rootView = editor(disabled: false)
        try await waitForFocus(true)
        try window.sendPaneKey("x", 7)
        XCTAssertEqual(draft, "x")

        // Disabling a focused editor must not cancel the pending request.
        host.rootView = editor(disabled: true)
        try await waitForFocus(false)
        XCTAssertTrue(requested)
        host.rootView = editor(disabled: false)
        try await waitForFocus(true)

        requested = false
        host.rootView = editor(disabled: false)
        try await waitForFocus(false)

        // Withdrawing a request while saving must prevent a later refocus.
        requested = true
        host.rootView = editor(disabled: true)
        try await waitForFocus(false)
        requested = false
        host.rootView = editor(disabled: false)
        try await waitForFocus(false)
        XCTAssertFalse(requested)
        XCTAssertEqual(draft, "x")
    }

    func testSelectionActionsRespectPermissionsAndResearchDoesNotStartAComment() {
        let document = makeDocument(canCreateSharedComment: false)
        let selection = makeSelection()
        let session = ReviewInspectorDraftSession()
        var researched = false
        let inspector = ReviewInspectorView(
            colors: AppearancePreferences.default.resolvedColors(for: .light),
            state: ReviewInspectorState(document: document, currentSelection: selection),
            draftSession: session, researchSelection: { researched = true }
        ) { _ in XCTFail("Research must not create an annotation") }
        let actions = inspector.selectionActions(document: document, selection: selection)
        XCTAssertTrue(actions.canNote)
        XCTAssertFalse(actions.canComment)
        XCTAssertTrue(actions.canResearch)
        XCTAssertEqual(actions.commentHelp, "Shared comments aren’t available in this view.")
        actions.onAction(.research)
        XCTAssertTrue(researched)
        XCTAssertFalse(session.draftStore.bucket(for: document.documentID).composer.isExpanded)

        let withoutResearch = ReviewInspectorView(
            colors: AppearancePreferences.default.resolvedColors(for: .light),
            state: ReviewInspectorState(document: document, currentSelection: selection), draftSession: session
        ) { _ in XCTFail("Unexpected annotation") }
        XCTAssertFalse(withoutResearch.selectionActions(document: document, selection: selection).canResearch)
        let unavailable = PassageActions(document: nil, canResearch: true) { _ in }
        XCTAssertTrue(unavailable.canResearch)
        XCTAssertFalse(unavailable.canNote)
        XCTAssertFalse(unavailable.canComment)
        let offline = makeDocument(availability: .unavailable(reason: "Reconnect the drive."), canCreatePrivateNote: false, canCreateSharedComment: false)
        let disabled = PassageActions(document: offline, canResearch: false) { _ in }
        XCTAssertEqual(disabled.noteHelp, "Reconnect the drive.")
        XCTAssertEqual(disabled.commentHelp, "Reconnect the drive.")
        let ordinary = PassageActions(document: makeDocument(), canResearch: true) { _ in }
        XCTAssertTrue(ordinary.canNote)
        XCTAssertTrue(ordinary.canComment)
    }

    func testReviewInspectorViewHostsHTMLReportWithBoundedRailLayout() {
        let colors = AppearancePreferences.default.resolvedColors(for: .light)
        let state = ReviewInspectorState(
            document: makeDocument(format: .html),
            currentSelection: makeSelection()
        )
        let host = NSHostingView(rootView: ReviewInspectorView(colors: colors, state: state, draftSession: ReviewInspectorDraftSession()) { _ in })
        host.frame = NSRect(x: 0, y: 0, width: 320, height: 640)
        host.layoutSubtreeIfNeeded()

        let fitting = host.fittingSize
        XCTAssertGreaterThan(fitting.width, 0)
        XCTAssertGreaterThan(fitting.height, 0)
        XCTAssertLessThan(fitting.height, 640)
        // Offered the rail’s width, the inspector must not need more.
        let sized = NSHostingController(rootView: host.rootView).sizeThatFits(in: NSSize(width: 320, height: 640))
        XCTAssertGreaterThan(sized.width, 0)
        XCTAssertLessThanOrEqual(sized.width, 320.5)
    }

    /// The feed’s height shows which strip a row has. Reattaching takes more room than confirming a delete.
    func testRowShowsOnlyItsOwnReattachOrDeleteStrip() async throws {
        // A long note always overflows the feed, so the scroll content is as tall as the row.
        let body = Array(repeating: "Check the rollout.", count: 80).joined(separator: "\n")
        let note = ReviewPrivateNoteItem(id: UUID(), quote: "Roll out", body: body, timestampLabel: "Now")
        let thread = ReviewSharedThreadItem(
            id: UUID(), quote: "Roll out",
            messages: [ReviewThreadMessageItem(id: UUID(), author: .human, body: body, timestampLabel: "Now")],
            updatedAtLabel: "Now"
        )
        let elsewhere = ReviewAnnotationTarget(id: UUID(), kind: .privateNote)
        for item in [ReviewAnnotationItem.privateNote(note), .sharedThread(thread)] {
            let document = makeDocument(items: [item])
            let id = document.documentID
            func height(_ prepare: (inout ReviewInspectorDraftStore) -> Void) async throws -> CGFloat {
                try await feedHeight(for: document, prepare)
            }
            let plain = try await height { _ in }
            let deleting = try await height { $0.requestDeleteConfirmation(target: item.id, documentID: id) }
            let reattaching = try await height { $0.beginReattach(target: item.id, documentID: id) }
            XCTAssertGreaterThan(deleting, plain + 10)
            XCTAssertGreaterThan(reattaching, deleting + 10)

            for (name, prepare) in [
                ("another target’s delete", { $0.requestDeleteConfirmation(target: elsewhere, documentID: id) }),
                ("another target’s reattach", { $0.beginReattach(target: elsewhere, documentID: id) }),
                ("another document’s delete", { $0.requestDeleteConfirmation(target: item.id, documentID: "doc-b") }),
                ("another document’s reattach", { $0.beginReattach(target: item.id, documentID: "doc-b") }),
                ("a cancelled delete", {
                    $0.requestDeleteConfirmation(target: item.id, documentID: id)
                    $0.cancelDeleteConfirmation(documentID: id)
                }),
                ("a cancelled reattach", {
                    $0.beginReattach(target: item.id, documentID: id)
                    $0.cancelReattach(documentID: id)
                })
            ] as [(String, (inout ReviewInspectorDraftStore) -> Void)] {
                let unchanged = try await height(prepare)
                XCTAssertEqual(unchanged, plain, accuracy: 0.5, name)
            }
        }
    }

    private func feedHeight(
        for document: ReviewDocumentContext, _ prepare: (inout ReviewInspectorDraftStore) -> Void
    ) async throws -> CGFloat {
        let session = ReviewInspectorDraftSession()
        prepare(&session.draftStore)
        let (host, window) = hostInspector(ReviewInspectorState(document: document), session: session)
        defer { window.close() }
        try await settle(host)
        func scrollViews(in view: NSView) -> [NSScrollView] {
            view.subviews.flatMap { ($0 as? NSScrollView).map { [$0] } ?? scrollViews(in: $0) }
        }
        let feed = try XCTUnwrap(scrollViews(in: host).max { $0.frame.height < $1.frame.height })
        let height = try XCTUnwrap(feed.documentView).frame.height
        XCTAssertGreaterThan(height, feed.contentView.frame.height, "The note should overflow the feed")
        return height
    }

    private func hostInspector(_ state: ReviewInspectorState, session: ReviewInspectorDraftSession) -> (host: NSView, window: NSWindow) {
        let host = NSHostingView(rootView: ReviewInspectorView(
            colors: AppearancePreferences.default.resolvedColors(for: .light), state: state, draftSession: session
        ) { _ in })
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 640),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        return (host, window)
    }

    private func settle(_ host: NSView) async throws {
        for _ in 0..<5 {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}
