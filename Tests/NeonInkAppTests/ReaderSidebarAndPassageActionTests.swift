import AppKit
import Foundation
@testable import NeonInk
import NeonInkCore
import XCTest

@MainActor
final class ReaderSidebarAndPassageActionTests: XCTestCase, SelectableReaderTestSupport {
    // MARK: - Helpers

    private func makeDocumentContext(
        documentID: String = "lib:plan.md",
        revision: String = "rev-1",
        canCreatePrivateNote: Bool = true,
        canCreateSharedComment: Bool = true
    ) -> ReviewDocumentContext {
        ReviewDocumentContext(
            documentID: documentID,
            title: "Plan",
            format: .markdown,
            availability: .available,
            version: ReviewVersionSummary(
                currentRevision: ReviewRevisionToken(revision: revision, revisionGeneration: 1)
            ),
            canCreatePrivateNote: canCreatePrivateNote,
            canCreateSharedComment: canCreateSharedComment
        )
    }

    private func makeSelection(
        documentID: String = "lib:plan.md",
        revision: String = "rev-1",
        quote: String = "Verify rollback steps"
    ) -> ReviewSelectionContext {
        ReviewSelectionContext(
            selectionID: "sel-\(quote.count)",
            documentID: documentID,
            revision: ReviewRevisionToken(revision: revision, revisionGeneration: 1),
            quote: quote,
            sectionHeading: "Rollback"
        )
    }

    // MARK: - F114: Sidebar Removal Confirmation Disables Remove When Blocked

    func testSidebarRemovalConfirmationStateReflectsBlockerAndDisablesRemove() {
        let library = LibraryRecord(displayName: "Project Docs", rootPath: "/tmp/project-docs")
        let docID = DocumentID(libraryID: library.id, relativePath: "plan.md")

        let unblocked = SidebarView.removalConfirmationState(for: library, blocker: nil)
        XCTAssertFalse(unblocked.hasActiveEdits)
        XCTAssertEqual(
            unblocked.message,
            SidebarView.removalConfirmationMessage(for: "Project Docs", hasActiveEdits: false)
        )

        let blockers: [AppEditorController.LibraryRemovalBlocker] = [
            .activeUnsavedEdits(docID),
            .saveInFlight(docID),
            .pendingClose(docID),
            .unpersistedClosedBuffer(docID),
            .editorOperationInFlight(docID)
        ]

        let duplicateName = "Team/Project Docs"
        for blocker in [nil, AppEditorController.LibraryRemovalBlocker.saveInFlight(docID)] {
            let labeled = SidebarView.removalConfirmationState(for: library, blocker: blocker, label: duplicateName)
            XCTAssertTrue(labeled.message.contains("“\(duplicateName)”"))
            XCTAssertEqual(labeled.message.contains("Save or discard your edits"), blocker != nil)
        }

        for blocker in blockers {
            let blocked = SidebarView.removalConfirmationState(for: library, blocker: blocker)
            XCTAssertTrue(blocked.hasActiveEdits)
            XCTAssertEqual(
                blocked.message,
                SidebarView.removalConfirmationMessage(for: "Project Docs", hasActiveEdits: true)
            )
        }
    }

    // MARK: - F87: Passage Action Opens Private-by-Default Composer Without Clobbering Drafts

    func testOpenPrivateNoteComposerIfEligibleOpensPrivateByDefault() {
        let session = ReviewInspectorDraftSession()
        let document = makeDocumentContext()
        let selection = makeSelection()
        let state = ReviewInspectorState(document: document, currentSelection: selection)

        let outcome = ReaderContainerView.openPrivateNoteComposerIfEligible(in: session, state: state)
        XCTAssertEqual(outcome, .opened)
        XCTAssertEqual(session.requestedPrivateNoteFocus, document.documentID)

        let composer = session.draftStore.bucket(for: document.documentID).composer
        XCTAssertTrue(composer.isExpanded)
        XCTAssertEqual(composer.audience, .privateNote)
        XCTAssertEqual(composer.capturedQuote, "Verify rollback steps")
        session.handleDocumentChange(from: document.documentID, to: "another-document")
        XCTAssertNil(session.requestedPrivateNoteFocus)
    }

    func testComposerAudienceUsesItsOwnPermission() {
        let privateOnly = makeDocumentContext(canCreateSharedComment: false)
        let sharedOnly = makeDocumentContext(canCreatePrivateNote: false)
        let cases: [(ReviewDocumentContext, ReviewAnnotationAudience, Bool)] = [
            (privateOnly, .privateNote, true),
            (privateOnly, .sharedComment, false),
            (sharedOnly, .privateNote, false),
            (sharedOnly, .sharedComment, true)
        ]
        for (document, audience, isAllowed) in cases {
            let session = ReviewInspectorDraftSession()
            let state = ReviewInspectorState(document: document, currentSelection: makeSelection())
            let outcome = ReaderContainerView.openPrivateNoteComposerIfEligible(in: session, state: state, audience: audience)
            XCTAssertEqual(outcome, isAllowed ? .opened : .unavailable)
            let composer = session.draftStore.bucket(for: document.documentID).composer
            XCTAssertEqual(composer.isExpanded, isAllowed)
            if isAllowed { XCTAssertEqual(composer.audience, audience) }
        }
    }

    func testOpenPrivateNoteComposerPreservesExistingUnsentDraft() {
        let session = ReviewInspectorDraftSession()
        let document = makeDocumentContext()
        let firstSelection = makeSelection(quote: "Initial passage")
        let secondSelection = makeSelection(quote: "Newer passage")

        session.draftStore.openComposer(
            for: document.documentID,
            selection: firstSelection,
            audience: .sharedComment
        )
        session.draftStore.updateComposerBody("Unsent feedback", for: document.documentID)

        let state = ReviewInspectorState(document: document, currentSelection: secondSelection)
        let outcome = ReaderContainerView.openPrivateNoteComposerIfEligible(in: session, state: state)
        XCTAssertEqual(outcome, .alreadyOpenWithUnsentDraft)
        XCTAssertNil(session.requestedPrivateNoteFocus)

        let composer = session.draftStore.bucket(for: document.documentID).composer
        XCTAssertTrue(composer.isExpanded)
        XCTAssertEqual(composer.audience, .sharedComment)
        XCTAssertEqual(composer.body, "Unsent feedback")
        XCTAssertEqual(composer.capturedQuote, "Initial passage")
    }

    func testOpenPrivateNoteComposerRespectsUnavailabilityInFlightAndMissingSelection() {
        let session = ReviewInspectorDraftSession()
        let selection = makeSelection()

        // The shared permission stays on, so only the private one can refuse the note.
        let unavailableDoc = makeDocumentContext(canCreatePrivateNote: false)
        let unavailableState = ReviewInspectorState(document: unavailableDoc, currentSelection: selection)
        XCTAssertEqual(
            ReaderContainerView.openPrivateNoteComposerIfEligible(in: session, state: unavailableState),
            .unavailable
        )
        XCTAssertFalse(session.draftStore.bucket(for: unavailableDoc.documentID).composer.isExpanded)

        let availableDoc = makeDocumentContext(canCreatePrivateNote: true)
        let noSelectionState = ReviewInspectorState(document: availableDoc, currentSelection: nil)
        XCTAssertEqual(
            ReaderContainerView.openPrivateNoteComposerIfEligible(in: session, state: noSelectionState),
            .awaitingSelection
        )
        XCTAssertFalse(session.draftStore.bucket(for: availableDoc.documentID).composer.isExpanded)

        let pendingOp = UUID()
        session.draftStore.openComposer(for: availableDoc.documentID, selection: selection)
        _ = session.draftStore.prepareCreateAnnotationAction(
            state: ReviewInspectorState(document: availableDoc, currentSelection: selection),
            operationID: pendingOp
        )
        let inFlightState = ReviewInspectorState(
            document: availableDoc,
            currentSelection: makeSelection(quote: "Different passage"),
            operations: ReviewInspectorOperationState(inFlightOperationIDs: [pendingOp])
        )
        XCTAssertEqual(
            ReaderContainerView.openPrivateNoteComposerIfEligible(in: session, state: inFlightState),
            .unavailable
        )
        XCTAssertEqual(
            session.draftStore.bucket(for: availableDoc.documentID).composer.capturedQuote,
            "Verify rollback steps"
        )
    }

    // MARK: - F96: Unified PassageSurfaceAdapter Guards and Selection Publishing

    func testPassageAdapterRejectsStaleGenerationAndPreparingSurfaceAcrossAllOperations() async {
        let controller = PassageSelectionController()
        let (_, coordinator, _) = makeSelectableReaderHarness(
            documentID: DocumentID(libraryID: UUID(), relativePath: "plan.md"),
            documentURL: URL(fileURLWithPath: "/tmp/plan.md"),
            renderedDocument: nil,
            sourceText: nil,
            sourceRevision: "rev-loading",
            isSourceMode: true,
            controller: controller
        )
        let currentGeneration = controller.documentGeneration
        let staleGeneration = currentGeneration + 99
        let targetRange = NSRange(location: 0, length: 4)
        let highlight = PassageHighlight(id: "h1", utf16Range: targetRange, role: .privateNote)
        let jumpTarget = PassageParagraphJumpTarget(paragraphText: "Verify rollback steps")

        if case .failure(.staleDocumentGeneration(let expected, let current)) =
            await coordinator.capturePassageSnapshot(expectedGeneration: staleGeneration) {
            XCTAssertEqual(expected, staleGeneration)
            XCTAssertEqual(current, currentGeneration)
        } else {
            XCTFail("Expected staleDocumentGeneration from capturePassageSnapshot")
        }

        if case .failure(.staleDocumentGeneration) =
            await coordinator.captureVisibleDocumentText(expectedGeneration: staleGeneration) {} else {
            XCTFail("Expected staleDocumentGeneration from captureVisibleDocumentText")
        }

        if case .failure(.staleDocumentGeneration) =
            await coordinator.applyHighlights([highlight], expectedGeneration: staleGeneration) {} else {
            XCTFail("Expected staleDocumentGeneration from applyHighlights")
        }

        if case .failure(.staleDocumentGeneration) =
            await coordinator.jump(to: targetRange, expectedGeneration: staleGeneration) {} else {
            XCTFail("Expected staleDocumentGeneration from jump")
        }

        if case .failure(.staleDocumentGeneration) =
            await coordinator.jumpToRenderedParagraph(jumpTarget, expectedGeneration: staleGeneration) {} else {
            XCTFail("Expected staleDocumentGeneration from jumpToRenderedParagraph")
        }

        if case .failure(.surfaceNotReady(let surface, _)) =
            await coordinator.capturePassageSnapshot(expectedGeneration: currentGeneration) {
            XCTAssertEqual(surface, .markdownSource)
        } else {
            XCTFail("Expected surfaceNotReady from capturePassageSnapshot while loading")
        }

        if case .failure(.surfaceNotReady) =
            await coordinator.captureVisibleDocumentText(expectedGeneration: currentGeneration) {} else {
            XCTFail("Expected surfaceNotReady from captureVisibleDocumentText while loading")
        }

        if case .failure(.surfaceNotReady) =
            await coordinator.applyHighlights([highlight], expectedGeneration: currentGeneration) {} else {
            XCTFail("Expected surfaceNotReady from applyHighlights while loading")
        }

        if case .failure(.surfaceNotReady) =
            await coordinator.jump(to: targetRange, expectedGeneration: currentGeneration) {} else {
            XCTFail("Expected surfaceNotReady from jump while loading")
        }

        if case .failure(.surfaceNotReady) =
            await coordinator.jumpToRenderedParagraph(jumpTarget, expectedGeneration: currentGeneration) {} else {
            XCTFail("Expected surfaceNotReady from jumpToRenderedParagraph while loading")
        }
    }
}
