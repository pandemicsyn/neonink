import AppKit
import Foundation
import MarkdownKit
@testable import NeonInk
import NeonInkCore
@testable import NeonInkRendering
import Synchronization
import WebKit
import XCTest

@MainActor
final class AppStoreReaderAndReviewTests: XCTestCase, AppStoreFactoryTestSupport {
    // MARK: - Helpers

    @discardableResult
    private func writeTinyPNG(to relativePath: String, in root: URL) throws -> URL {
        let rep = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: 1,
            pixelsHigh: 1,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .calibratedRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ))
        let data = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        return try writeData(data, to: relativePath, in: root)
    }

    private func extractImageSources(from document: DocumentNode) -> [String?] {
        var sources: [String?] = []
        func walk(_ node: MarkdownNode) {
            if let img = node as? ImageNode {
                sources.append(img.source)
            }
            for child in node.children {
                walk(child)
            }
        }
        walk(document)
        return sources
    }

    func testFindInHTMLShowsSourceAndClosesOnReturnToPreview() async throws {
        let workspace = try makeTempDirectory(prefix: "HTMLFind")
        defer { try? FileManager.default.removeItem(at: workspace) }
        let root = workspace.appendingPathComponent("Reports")
        let html = "<!-- HiddenToken -->" + String(repeating: "<p>Line</p>\n", count: 100) + "<p>VisibleToken</p>"
        _ = try writeUTF8(html, to: "Report.html", in: root)
        let library = LibraryRecord(displayName: "Reports", rootPath: root.path)
        let (store, _, _) = try makeStore(appSupportDir: workspace.appendingPathComponent("Support"), libraries: [library])
        defer { store.shutdownMonitoring() }
        store.openDocument(DocumentID(libraryID: library.id, relativePath: "Report.html"))
        await flushDocumentWork(store)
        XCTAssertEqual(store.presentationMode, .isolatedHTML)
        XCTAssertEqual(store.findActionTitle, "Find in HTML Source")
        XCTAssertNil(store.find.searchableText())
        store.openFind()
        XCTAssertEqual(store.presentationMode, .source(isForcedFallback: false))
        XCTAssertTrue(store.find.isPresented)
        for token in ["HiddenToken", "VisibleToken"] {
            store.find.updateQuery(token)
            let range = (html as NSString).range(of: token)
            XCTAssertEqual(store.find.matches, [range])
            XCTAssertEqual(store.pendingScrollTarget, .range(range))
        }
        XCTAssertTrue(store.toggleSourceView())
        XCTAssertEqual(store.presentationMode, .isolatedHTML)
        XCTAssertFalse(store.find.isPresented)
        XCTAssertFalse(store.find.canNavigate)
        store.openFind()
        XCTAssertEqual(store.find.matches, [(html as NSString).range(of: "VisibleToken")])
    }

    func testShowDiagramInDocumentDismissesReviewComparisonAndOnlyCoveringResearch() async throws {
        let workspace = try makeTempDirectory(prefix: "DiagramOverlays")
        defer { try? FileManager.default.removeItem(at: workspace) }
        let library = LibraryRecord(displayName: "Notes", rootPath: workspace.appendingPathComponent("Notes").path)
        let id = DocumentID(libraryID: library.id, relativePath: "Plan.md")
        let markdown = "# Plan\n\n```mermaid\ngraph LR\nA --> B\n```\n"
        _ = try writeUTF8(markdown, to: id.relativePath, in: library.rootURL)
        let (store, _, _) = try makeStore(appSupportDir: workspace, libraries: [library])
        defer { store.shutdownMonitoring() }
        store.openDocument(id, targetSlug: "plan")
        await flushDocumentWork(store)
        let loaded = try XCTUnwrap(store.loadedDocument)
        let rendered = try XCTUnwrap(store.renderedDocument)
        let first = try XCTUnwrap(rendered.mermaidDiagrams.first)
        let origin = DiagramWindowOrigin(document: id, revision: loaded.contentRevision, diagramID: first.id,
                                         ordinal: 1, source: first.source, section: nil)
        let token = store.activeLoadToken
        store.documentReview.comparison = ReviewBaselineSheet(
            title: "Plan", relativePath: id.relativePath, format: .markdown, priorText: "# Earlier",
            currentText: markdown, priorLabel: "Review version", currentLabel: "Current"
        )
        XCTAssertFalse(store.isDocumentChangesPresented)
        await store.showDiagramInDocument(origin)
        XCTAssertNil(store.documentReview.comparison)
        XCTAssertEqual(store.pendingScrollTarget, .diagram(first.id))

        let visible = rendered.attributedString.string
        let research = PassageResearch(document: loaded, visible: visible, selection: (visible as NSString).range(of: "Plan"),
                                       generation: store.passageSelection.documentGeneration, viewport: nil)
        store.readerContainerWidth = 760
        store.passageResearch = research
        await store.showDiagramInDocument(origin)
        XCTAssertTrue(store.passageResearch === research)
        store.readerContainerWidth = 759
        store.pendingScrollTarget = nil
        await store.showDiagramInDocument(origin)
        XCTAssertNil(store.passageResearch)
        XCTAssertEqual(store.pendingScrollTarget, .diagram(first.id))

        let previous = DiagramWindowOrigin(document: id, revision: "earlier", diagramID: first.id,
                                           ordinal: 1, source: "graph LR\nA --> C", section: nil)
        store.passageResearch = research
        XCTAssertTrue(store.researchCoversReader)
        store.pendingScrollTarget = nil
        await store.showDiagramInDocument(previous)
        XCTAssertNil(store.passageResearch)
        XCTAssertNil(store.pendingScrollTarget)
        XCTAssertEqual(store.statusBanner?.kind, .warning)
        XCTAssertEqual(store.statusBanner?.message, "The original diagram has changed. Check the current document.")
        XCTAssertEqual(store.activeLoadToken, token, "Same-note Read navigation must not reload or reset review state")
    }

    private struct DiagramJump {
        let store: AppStore
        let root: URL
        let fence: String
        let markdown: String
        let photo: DocumentID
        let other: DocumentID
        let first: RenderedMermaidDiagram
        let origin: DiagramWindowOrigin
    }

    /// Opens `Photo.md`, whose only diagram is `origin`, beside `Other.md` with the same diagram.
    private func makeDiagramJump(in workspace: URL) async throws -> DiagramJump {
        let root = workspace.appendingPathComponent("Guides", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let fence = String(repeating: "\u{0060}", count: 3)
        let markdown = "# Exposure\n\n\(fence)mermaid\nflowchart LR\nA --> B\n\(fence)\n"
        _ = try writeUTF8(markdown, to: "Photo.md", in: root)
        _ = try writeUTF8(markdown.replacingOccurrences(of: "Exposure", with: "Another"), to: "Other.md", in: root)
        let library = LibraryRecord(displayName: "Guides", rootPath: root.path)
        let photo = DocumentID(libraryID: library.id, relativePath: "Photo.md")
        let other = DocumentID(libraryID: library.id, relativePath: "Other.md")
        let (store, _, _) = try makeStore(appSupportDir: workspace.appendingPathComponent("Support"), libraries: [library])
        store.openDocument(photo)
        await flushDocumentWork(store)
        let first = try XCTUnwrap(store.renderedDocument?.mermaidDiagrams.first)
        let origin = DiagramWindowOrigin(document: photo, revision: store.currentDocumentRevision,
                                         diagramID: first.id, ordinal: 1, source: first.source, section: "Exposure")
        return DiagramJump(store: store, root: root, fence: fence, markdown: markdown, photo: photo, other: other, first: first, origin: origin)
    }

    func testShowDiagramInDocumentLeavesOtherSurfacesAndKeepsDrafts() async throws {
        let workspace = try makeTempDirectory(prefix: "DiagramJump")
        defer { try? FileManager.default.removeItem(at: workspace) }
        let jump = try await makeDiagramJump(in: workspace)
        let (store, photo, other, first, origin) = (jump.store, jump.photo, jump.other, jump.first, jump.origin)
        for showingReleaseNotes in [false, true] {
            store.openDocument(other)
            await flushDocumentWork(store)
            XCTAssertEqual(store.currentDocumentID, other)
            store.isPresentingWhatsNew = showingReleaseNotes
            await store.showDiagramInDocument(origin)
            XCTAssertFalse(store.isPresentingWhatsNew)
            await store.presentDefaultMarkdownMode()
            await store.sourceEditor.waitForEditorOpen()
            XCTAssertEqual(store.sourceEditor.mode, .read)
            XCTAssertEqual(store.currentDocumentID, photo)
            XCTAssertEqual(store.pendingScrollTarget, .diagram(first.id))
        }
        let parked = store.resumeTestDraft()
        parked.buffer.text = "Keep this private note"
        await parked.probe?.value
        store.openDocument(other)
        let superseded = store.loadTask
        await store.showDiagramInDocument(origin)
        await superseded?.value
        XCTAssertEqual(store.currentDocumentID, photo)
        XCTAssertNil(store.noteDrafts.active)
        XCTAssertTrue(store.noteDrafts.items.contains { $0 === parked && $0.buffer.text == "Keep this private note" })
        store.isPresentingWhatsNew = true
        store.isDocumentChangesPresented = true
        await store.showDiagramInDocument(origin)
        XCTAssertFalse(store.isPresentingWhatsNew)
        XCTAssertFalse(store.isDocumentChangesPresented)
        XCTAssertEqual(store.pendingScrollTarget, .diagram(first.id))

        let editor = store.sourceEditor
        editor.selectMode(.live)
        await editor.waitForEditorOpen()
        XCTAssertEqual(editor.mode, .live)
        let edited = editor.text + "\nKeep this draft"
        editor.text = edited
        store.readerContainerWidth = 600
        editor.selection = EditorSelection(location: 2, length: 8)
        store.researchSelection()
        XCTAssertEqual(store.passageResearch?.query, "Exposure")
        await store.showDiagramInDocument(origin)
        XCTAssertNil(store.passageResearch)
        await editor.waitForDraftProbe()
        await store.presentDefaultMarkdownMode()
        XCTAssertEqual(editor.mode, .read)
        XCTAssertTrue(editor.hasRecoverableDraft)
        let draft = await store.editorDraftStore.loadDraft(for: photo)
        XCTAssertEqual(draft?.editedText, edited)
        XCTAssertEqual(store.pendingScrollTarget, .diagram(first.id))
    }

    func testShowDiagramInDocumentResolvesTheOriginalFileAndContent() async throws {
        let workspace = try makeTempDirectory(prefix: "DiagramJump")
        defer { try? FileManager.default.removeItem(at: workspace) }
        let jump = try await makeDiagramJump(in: workspace)
        let (store, root, fence, markdown) = (jump.store, jump.root, jump.fence, jump.markdown)
        let (photo, other, first, origin) = (jump.photo, jump.other, jump.first, jump.origin)
        func leavePhoto() async {
            store.openDocument(other)
            await flushDocumentWork(store)
            XCTAssertEqual(store.currentDocumentID, other)
        }
        await leavePhoto()
        await store.showDiagramInDocument(origin)
        XCTAssertEqual(store.currentDocumentID, photo)
        XCTAssertEqual(store.pendingScrollTarget, .diagram(first.id))

        // A different diagram now comes first, so the original ordinal points at the wrong one.
        let heading = "# Exposure\n\n"
        let unrelated = "\(fence)mermaid\nflowchart TD\nC --> D\n\(fence)\n\n"
        _ = try writeUTF8(markdown.replacingOccurrences(of: heading, with: heading + unrelated), to: "Photo.md", in: root)
        await leavePhoto()
        await store.showDiagramInDocument(origin)
        XCTAssertEqual(store.currentDocumentID, photo)
        let moved = try XCTUnwrap(store.renderedDocument?.mermaidDiagrams.last)
        XCTAssertNotEqual(moved.id, first.id)
        XCTAssertEqual(moved.source, first.source)
        XCTAssertEqual(store.pendingScrollTarget, .diagram(moved.id))

        // Two matching diagrams leave no safe place to jump.
        let copy = markdown.replacingOccurrences(of: heading, with: "\n")
        _ = try writeUTF8(markdown + copy, to: "Photo.md", in: root)
        await leavePhoto()
        await store.showDiagramInDocument(origin)
        XCTAssertEqual(store.currentDocumentID, photo)
        XCTAssertEqual(store.renderedDocument?.mermaidDiagrams.map(\.source), [first.source, first.source])
        XCTAssertEqual(store.statusBanner?.message, "The original diagram has changed. Check the current document.")
        if case .diagram = store.pendingScrollTarget { XCTFail("Opening the note must not guess a diagram") }

        // Once the note is open in Read, asking again leaves it where it is.
        await store.presentDefaultMarkdownMode()
        await store.sourceEditor.waitForEditorOpen()
        XCTAssertEqual(store.sourceEditor.mode, .read)
        XCTAssertNil(store.openingMode)
        store.banners.dismissBanner()
        XCTAssertNil(store.statusBanner)
        let request = store.scrollRequestRevision
        let target = store.pendingScrollTarget
        await store.showDiagramInDocument(origin)
        XCTAssertEqual(store.statusBanner?.message, "The original diagram has changed. Check the current document.")
        XCTAssertEqual(store.statusBanner?.kind, .warning)
        XCTAssertEqual(store.scrollRequestRevision, request)
        XCTAssertEqual(store.pendingScrollTarget, target)

        let untitled = DiagramWindowOrigin(document: other, revision: nil, diagramID: first.id, ordinal: 1, source: first.source, section: nil)
        XCTAssertEqual(untitled.title, "Diagram 1")
        let elsewhere = DiagramWindowOrigin(document: other, revision: origin.revision, diagramID: origin.diagramID,
                                            ordinal: origin.ordinal, source: origin.source, section: origin.section)
        let viewer = store.diagramWindows.viewer(for: origin, show: {})
        XCTAssertTrue(store.diagramWindows.viewer(for: origin, show: {}) === viewer)
        XCTAssertFalse(store.diagramWindows.viewer(for: elsewhere, show: {}) === viewer)
    }

    // MARK: - B2 (P0): Exact Revision Read Replay

    func testB2OpenModifiedDocumentBeforeReconciliationReplaysExactRevisionReadAndRetainsDiffSource() async throws {
        let workspace = try makeTempDirectory(prefix: "B2ModifiedBeforeReconcile")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libRoot = workspace.appendingPathComponent("Lib", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: libRoot, withIntermediateDirectories: true)

        let textV1 = "# Migration Plan\n\nVersion one rollout steps.\n"
        let textV2 = "# Migration Plan\n\nVersion two rollout steps with rollback checklist.\n"
        let textV3 = "# Migration Plan\n\nVersion three rollout steps with telemetry verification.\n"

        _ = try writeUTF8(textV1, to: "plan.md", in: libRoot)
        let library = LibraryRecord(displayName: "Workspace", rootPath: libRoot.path)
        let planID = DocumentID(libraryID: library.id, relativePath: "plan.md")

        let (store, _, reviewStore) = try makeStore(appSupportDir: appSupport, libraries: [library])
        defer { store.shutdownMonitoring() }

        // 1. Establish baseline at R1 and read R1.
        let snap1 = try await reconcileLibrary(library, into: store)

        store.openDocument(planID, userInitiated: true)
        await flushDocumentWork(store)

        let stateR1 = await reviewStore.documentState(for: planID)
        XCTAssertEqual(stateR1?.status, .baseline)
        XCTAssertEqual(stateR1?.isCurrentRevisionRead, true)
        let retainedR1 = await reviewStore.retainedLastReadSource(for: planID)
        XCTAssertEqual(retainedR1?.text, textV1)

        // 2. Write R2 externally and open plan.md BEFORE watcher reconciles R2!
        _ = try writeUTF8(textV2, to: "plan.md", in: libRoot)
        let expectedRev2 = DocumentRevisionHasher.sha256Hex(data: Data(textV2.utf8))

        store.openDocument(planID, userInitiated: true)
        await flushDocumentWork(store)

        XCTAssertEqual(store.loadedDocument?.contentRevision, expectedRev2)
        XCTAssertEqual(store.currentDocumentRevision, expectedRev2)
        XCTAssertTrue(store.hasDeferredReadReceipt, "Rejected staleRevision markRead must stash a deferred read receipt.")
        XCTAssertEqual(store.currentDocumentComparison?.priorText, textV1)
        XCTAssertEqual(store.currentDocumentComparison?.currentText, textV2)

        // 3. Reconcile R2 snapshot -> deferred read receipt must replay once for exact R2,
        //    while passive watcher-only edits stay out of Inbox.
        let snap2 = try await scanSnapshot(for: library)
        let rec12 = LibraryReconciler.reconcile(previous: snap1, current: snap2)
        XCTAssertEqual(rec12.modified, [planID])

        await store.applySuccessfulSnapshot(snap2, reconciliation: rec12, isInitialBaseline: false)

        XCTAssertFalse(store.hasDeferredReadReceipt, "Deferred read receipt must clear after replay.")
        let stateR2 = await reviewStore.documentState(for: planID)
        XCTAssertEqual(stateR2?.currentRevision, expectedRev2)
        XCTAssertEqual(stateR2?.status, .baseline, "Passive external edit must not enter Inbox even after deferred read replay.")
        XCTAssertEqual(stateR2?.isPendingInInbox, false)
        XCTAssertTrue(store.reviewInboxEntries.isEmpty)
        XCTAssertEqual(stateR2?.isCurrentRevisionRead, true)
        XCTAssertEqual(stateR2?.isCurrentRevisionReviewed, false)
        let retainedR2 = await reviewStore.retainedLastReadSource(for: planID)
        XCTAssertEqual(retainedR2?.revision, expectedRev2)
        XCTAssertEqual(retainedR2?.text, textV2)

        // 4. Next passive revision R3 arrives -> Compare Changes Since Last Read has R2 -> R3,
        //    R3 is not auto-marked read, and passive edit stays out of Inbox.
        _ = try writeUTF8(textV3, to: "plan.md", in: libRoot)
        let expectedRev3 = DocumentRevisionHasher.sha256Hex(data: Data(textV3.utf8))
        let snap3 = try await scanSnapshot(for: library)
        let rec23 = LibraryReconciler.reconcile(previous: snap2, current: snap3)
        await store.applySuccessfulSnapshot(snap3, reconciliation: rec23, isInitialBaseline: false)
        await flushDocumentWork(store)

        let stateR3 = await reviewStore.documentState(for: planID)
        XCTAssertEqual(stateR3?.currentRevision, expectedRev3)
        XCTAssertEqual(stateR3?.status, .baseline, "Passive external edit must not create an Inbox entry.")
        XCTAssertEqual(stateR3?.isPendingInInbox, false)
        XCTAssertEqual(stateR3?.isCurrentRevisionRead, false, "External reload of R3 must not auto-mark R3 read.")
        XCTAssertEqual(stateR3?.canDiffSinceLastRead, true)
        XCTAssertEqual(store.currentDocumentComparison?.priorText, textV2)
        XCTAssertEqual(store.currentDocumentComparison?.currentText, textV3)
        XCTAssertEqual(store.readerChangeNotice?.currentRevision, expectedRev3)

        // 5. Explicit review request enters Inbox as unread, and explicit Mark Read preserves read vs reviewed.
        let requestOutcome = try await reviewStore.applyReviewRequest(
            documentID: planID,
            expectedRevision: expectedRev3
        )
        guard case .requested = requestOutcome else {
            return XCTFail("Expected explicit fixture review request to enter Inbox.")
        }
        await store.refreshReviewInboxFromStore()

        let stateR3Requested = await reviewStore.documentState(for: planID)
        XCTAssertEqual(stateR3Requested?.status, .unread)
        XCTAssertEqual(stateR3Requested?.isPendingInInbox, true)
        XCTAssertEqual(stateR3Requested?.isCurrentRevisionRead, false)
        XCTAssertEqual(stateR3Requested?.isCurrentRevisionReviewed, false)

        store.markCurrentDocumentRead()
        await flushDocumentWork(store)

        let stateR3Read = await reviewStore.documentState(for: planID)
        XCTAssertEqual(stateR3Read?.status, .readPendingReview, "Marking R3 read must keep it pending review, never reviewed.")
        XCTAssertEqual(stateR3Read?.isCurrentRevisionRead, true)
        XCTAssertEqual(stateR3Read?.isCurrentRevisionReviewed, false)
        XCTAssertNil(store.readerChangeNotice)
        XCTAssertTrue(store.canCompareCurrentDocumentChanges)
        XCTAssertEqual(store.currentDocumentComparison?.priorText, textV2)

        _ = try writeUTF8(textV1, to: "plan.md", in: libRoot)
        let snap4 = try await scanSnapshot(for: library)
        await store.applySuccessfulSnapshot(
            snap4, reconciliation: LibraryReconciler.reconcile(previous: snap3, current: snap4), isInitialBaseline: false
        )
        await flushDocumentWork(store)
        XCTAssertEqual(store.readerChangeNotice?.priorText, textV3)
        store.dismissReaderChangeNotice()
        XCTAssertNil(store.readerChangeNotice)
        XCTAssertTrue(store.canCompareCurrentDocumentChanges)
        XCTAssertEqual(store.currentDocumentReviewState?.isCurrentRevisionRead, false)
    }

    func testB2OpenBaselineDocumentBeforeInitialBaselineReconciliationCapturesRetainedLastReadSource() async throws {
        let workspace = try makeTempDirectory(prefix: "B2BaselineBeforeReconcile")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libRoot = workspace.appendingPathComponent("Lib", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: libRoot, withIntermediateDirectories: true)

        let baseText = "# Existing Personal Note\n\nBaseline content before initial scan completes.\n"
        _ = try writeUTF8(baseText, to: "note.md", in: libRoot)
        let library = LibraryRecord(displayName: "Notes", rootPath: libRoot.path)
        let noteID = DocumentID(libraryID: library.id, relativePath: "note.md")

        let (store, _, reviewStore) = try makeStore(appSupportDir: appSupport, libraries: [library])
        defer { store.shutdownMonitoring() }

        // Mark library as currently scanning (simulating addLibrary / launch before initial baseline arrives).
        store.scanningLibraryIDs.insert(library.id)

        store.openDocument(noteID, userInitiated: true)
        await flushDocumentWork(store)

        XCTAssertTrue(store.hasDeferredReadReceipt, "Opening before initial baseline must stash deferred receipt on unknownDocument.")
        let preState = await reviewStore.documentState(for: noteID)
        XCTAssertNil(preState)

        // Initial baseline scan completes.
        _ = try await reconcileLibrary(library, into: store)

        XCTAssertFalse(store.hasDeferredReadReceipt)
        let postState = await reviewStore.documentState(for: noteID)
        XCTAssertEqual(postState?.status, .baseline, "Initial baseline document must stay silent (.baseline).")
        XCTAssertEqual(postState?.isPendingInInbox, false)
        XCTAssertEqual(postState?.isCurrentRevisionRead, true)
        let retained = await reviewStore.retainedLastReadSource(for: noteID)
        XCTAssertEqual(retained?.text, baseText, "Retained last-read source must be captured after baseline reconciliation.")
    }

    func testB2DeferredReceiptClearedOnNavigationOrRevisionAdvanceAndSurvivesSingleStaleSnapshot() async throws {
        let workspace = try makeTempDirectory(prefix: "B2DeferredGuards")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libRoot = workspace.appendingPathComponent("Lib", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: libRoot, withIntermediateDirectories: true)

        let v1 = "# Plan\n\nVersion 1.\n"
        let v2 = "# Plan\n\nVersion 2.\n"
        let v3 = "# Plan\n\nVersion 3.\n"
        let other = "# Other\n\nUnrelated document.\n"
        _ = try writeUTF8(v1, to: "plan.md", in: libRoot)
        _ = try writeUTF8(other, to: "other.md", in: libRoot)

        let library = LibraryRecord(displayName: "Lib", rootPath: libRoot.path)
        let planID = DocumentID(libraryID: library.id, relativePath: "plan.md")
        let otherID = DocumentID(libraryID: library.id, relativePath: "other.md")

        let (store, _, reviewStore) = try makeStore(appSupportDir: appSupport, libraries: [library])
        defer { store.shutdownMonitoring() }

        let snap1 = try await reconcileLibrary(library, into: store)

        // Case A: Navigate away before R2 reconciles -> deferred receipt cleared, R2 stays unread.
        _ = try writeUTF8(v2, to: "plan.md", in: libRoot)
        store.openDocument(planID, userInitiated: true)
        await flushDocumentWork(store)
        XCTAssertTrue(store.hasDeferredReadReceipt)

        store.openDocument(otherID, userInitiated: true)
        await flushDocumentWork(store)
        XCTAssertFalse(store.hasDeferredReadReceipt, "Navigating away must clear deferred read receipt.")

        let snap2 = try await scanSnapshot(for: library)
        let rec12 = LibraryReconciler.reconcile(previous: snap1, current: snap2)
        await store.applySuccessfulSnapshot(snap2, reconciliation: rec12, isInitialBaseline: false)

        let planAfterNavAway = await reviewStore.documentState(for: planID)
        XCTAssertEqual(planAfterNavAway?.isCurrentRevisionRead, false, "R2 must remain unread after navigating away before reconciliation.")
        XCTAssertEqual(planAfterNavAway?.isPendingInInbox, false, "Passive edit must not enter Inbox.")
        XCTAssertEqual(planAfterNavAway?.status, .baseline)

        // Case B: Open plan at R3 before reconcile, disk advances to R4 -> deferred receipt cleared, R4 NOT auto-read.
        let v4 = "# Plan\n\nVersion 4.\n"
        _ = try writeUTF8(v3, to: "plan.md", in: libRoot)
        store.openDocument(planID, userInitiated: true)
        await flushDocumentWork(store)
        XCTAssertTrue(store.hasDeferredReadReceipt)

        _ = try writeUTF8(v4, to: "plan.md", in: libRoot)
        let snap4 = try await scanSnapshot(for: library)
        let rec24 = LibraryReconciler.reconcile(previous: snap2, current: snap4)
        await store.applySuccessfulSnapshot(snap4, reconciliation: rec24, isInitialBaseline: false)
        await flushDocumentWork(store)

        XCTAssertFalse(store.hasDeferredReadReceipt)
        let planAfterAdvance = await reviewStore.documentState(for: planID)
        XCTAssertEqual(planAfterAdvance?.isCurrentRevisionRead, false, "Advancing past the opened revision must never mark the newer revision read.")
        XCTAssertEqual(planAfterAdvance?.isPendingInInbox, false, "Passive edit must not enter Inbox.")
        XCTAssertEqual(planAfterAdvance?.status, .baseline)
        XCTAssertEqual(store.loadedDocument?.sourceText, v4)

        // Case C: Stale in-flight snapshot (snap4) arrives before snap5 -> deferred receipt for v5 survives once and replays on snap5!
        let v5 = "# Plan\n\nVersion 5.\n"
        let expectedRev5 = DocumentRevisionHasher.sha256Hex(data: Data(v5.utf8))
        _ = try writeUTF8(v5, to: "plan.md", in: libRoot)
        store.openDocument(planID, userInitiated: true)
        await flushDocumentWork(store)
        XCTAssertTrue(store.hasDeferredReadReceipt)

        // Deliver a stale snapshot still at v4 (same revision that caused rejection)
        await store.applySuccessfulSnapshot(snap4, reconciliation: .empty(libraryID: library.id), isInitialBaseline: false)
        XCTAssertTrue(store.hasDeferredReadReceipt, "First stale snapshot matching rejectedStoreRevision must not drop deferred receipt.")

        // Deliver actual v5 snapshot -> replays exact v5 read while staying out of Inbox until explicitly requested!
        let snap5 = try await scanSnapshot(for: library)
        let rec45 = LibraryReconciler.reconcile(previous: snap4, current: snap5)
        await store.applySuccessfulSnapshot(snap5, reconciliation: rec45, isInitialBaseline: false)
        XCTAssertFalse(store.hasDeferredReadReceipt)
        let planAtV5 = await reviewStore.documentState(for: planID)
        XCTAssertEqual(planAtV5?.currentRevision, expectedRev5)
        XCTAssertEqual(planAtV5?.isCurrentRevisionRead, true)
        XCTAssertEqual(planAtV5?.isCurrentRevisionReviewed, false)
        XCTAssertEqual(planAtV5?.isPendingInInbox, false)
        XCTAssertEqual(planAtV5?.status, .baseline)
        let retainedV5 = await reviewStore.retainedLastReadSource(for: planID)
        XCTAssertEqual(retainedV5?.text, v5)

        // Explicit review request for already-read v5 enters Inbox as readPendingReview (never reviewed).
        let outcomeV5 = try await reviewStore.applyReviewRequest(
            documentID: planID,
            expectedRevision: expectedRev5
        )
        XCTAssertEqual(outcomeV5.documentState?.status, .readPendingReview)
        XCTAssertEqual(outcomeV5.documentState?.isCurrentRevisionRead, true)
        XCTAssertEqual(outcomeV5.documentState?.isCurrentRevisionReviewed, false)
    }

    // MARK: - B3 (P1): Cold-Start & Live Rename (Markdown + HTML + Relative Assets)

    func testB3ColdStartRenameOfMarkdownAndHTMLDocumentsLoadsRenamedPathPreservesAnchorAndDoesNotAutoRead() async throws {
        let workspace = try makeTempDirectory(prefix: "B3ColdStartRename")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libRoot = workspace.appendingPathComponent("Lib", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: libRoot, withIntermediateDirectories: true)

        let mdText = """
        # Rollout Plan

        Introductory context paragraph.

        ## Rollback Checklist

        Verify canary health before promoting traffic to the primary cluster.
        """
        let htmlText = "<!doctype html><html><body><h1>Benchmark</h1><p>Latency 11ms</p></body></html>"

        let oldMDURL = try writeUTF8(mdText, to: "plans/migration.md", in: libRoot)
        let oldHTMLURL = try writeUTF8(htmlText, to: "reports/bench.html", in: libRoot)

        let savedAnchor = ReadingAnchor(
            headingPath: ["Rollout Plan", "Rollback Checklist"],
            snippet: "Verify canary health before promoting traffic",
            characterOffset: 78,
            scrollFraction: 0.62
        )

        let library = LibraryRecord(
            displayName: "Projects",
            rootPath: libRoot.path,
            lastDocumentPath: "plans/migration.md"
        )
        let oldMDID = DocumentID(libraryID: library.id, relativePath: "plans/migration.md")
        let newMDID = DocumentID(libraryID: library.id, relativePath: "plans/migration-v2.md")
        let oldHTMLID = DocumentID(libraryID: library.id, relativePath: "reports/bench.html")
        let newHTMLID = DocumentID(libraryID: library.id, relativePath: "reports/bench-final.html")

        // Capture pre-quit baseline snapshot and reconcile ReviewInboxStore before "quitting".
        let baselineSnap = try await scanSnapshot(for: library)
        do {
            let (preQuitStore, _, _) = try makeStore(
                appSupportDir: appSupport,
                libraries: [library],
                currentDocument: oldMDID,
                baselines: [library.id: baselineSnap.baseline]
            )
            try await preQuitStore.readingPositions.database.save([oldMDID: savedAnchor])
            await preQuitStore.applySuccessfulSnapshot(baselineSnap, reconciliation: nil, isInitialBaseline: true)
            preQuitStore.shutdownMonitoring()
        }

        // Rename both files while app is closed (and edit the HTML file in-place during rename, preserving inode).
        let newMDURL = libRoot.appendingPathComponent("plans/migration-v2.md")
        try FileManager.default.moveItem(at: oldMDURL, to: newMDURL)
        let newHTMLURL = libRoot.appendingPathComponent("reports/bench-final.html")
        try FileManager.default.moveItem(at: oldHTMLURL, to: newHTMLURL)
        let updatedHTMLText = "<!doctype html><html><body><h1>Benchmark</h1><p>Latency 9ms</p></body></html>"
        try Data(updatedHTMLText.utf8).write(to: newHTMLURL, options: [])

        // Part 1: Cold-start relaunch with renamed Markdown document.
        let (storeMD, _, reviewStoreMD) = try makeStore(
            appSupportDir: appSupport,
            libraries: [library],
            currentDocument: oldMDID,
            baselines: [library.id: baselineSnap.baseline]
        )
        defer { storeMD.shutdownMonitoring() }

        // Simulate restoreOnLaunch opening old path (fails -> loadedDocument == nil).
        storeMD.openDocument(oldMDID, recordHistory: false, userInitiated: false)
        await flushDocumentWork(storeMD)
        XCTAssertNil(storeMD.loadedDocument)

        let coldStartSnap = try await scanSnapshot(for: library)
        let coldStartRec = LibraryReconciler.reconcile(baseline: baselineSnap.baseline, current: coldStartSnap)
        XCTAssertEqual(coldStartRec.renamed[oldMDID], newMDID)
        XCTAssertEqual(coldStartRec.renamed[oldHTMLID], newHTMLID)

        await storeMD.applySuccessfulSnapshot(coldStartSnap, reconciliation: coldStartRec, isInitialBaseline: false)
        await flushDocumentWork(storeMD)

        XCTAssertEqual(storeMD.currentDocumentID, newMDID)
        XCTAssertEqual(storeMD.loadedDocument?.id, newMDID)
        XCTAssertEqual(
            storeMD.loadedDocument?.fileURL.resolvingSymlinksInPath().path,
            newMDURL.resolvingSymlinksInPath().path
        )
        XCTAssertNotNil(storeMD.renderedDocument)
        XCTAssertFalse(storeMD.isLoadingDocument)
        let restoredAnchor = try await storeMD.readingPositions.database.anchor(for: newMDID)
        XCTAssertEqual(restoredAnchor, savedAnchor)
        XCTAssertEqual(storeMD.currentLiveAnchor, savedAnchor)

        // Modified HTML must remain unread and out of Inbox under passive watcher reconciliation.
        let htmlReviewState = await reviewStoreMD.documentState(for: newHTMLID)
        XCTAssertEqual(htmlReviewState?.isCurrentRevisionRead, false)
        XCTAssertEqual(htmlReviewState?.isPendingInInbox, false)
        XCTAssertEqual(htmlReviewState?.status, .baseline)

        // Part 2: Cold-start relaunch with renamed + modified HTML document.
        let appSupport2 = workspace.appendingPathComponent("AppSupport2", isDirectory: true)
        let htmlLib = LibraryRecord(
            displayName: "ProjectsHTML",
            rootPath: libRoot.path,
            lastDocumentPath: "reports/bench.html"
        )
        let htmlOldID2 = DocumentID(libraryID: htmlLib.id, relativePath: "reports/bench.html")
        let htmlNewID2 = DocumentID(libraryID: htmlLib.id, relativePath: "reports/bench-final.html")
        let fakeOldBaseline = LibraryBaseline(
            libraryID: htmlLib.id,
            metadata: [
                DocumentRevisionMetadata(
                    documentID: htmlOldID2,
                    revision: DocumentRevisionHasher.sha256Hex(data: Data(htmlText.utf8)),
                    filesystemIdentity: LibraryFileSystem.fileIdentity(of: newHTMLURL),
                    fileSize: Int64(htmlText.utf8.count),
                    modifiedAt: nil
                )
            ]
        )

        let (storeHTML, _, reviewStoreHTML) = try makeStore(
            appSupportDir: appSupport2,
            libraries: [htmlLib],
            currentDocument: htmlOldID2,
            baselines: [htmlLib.id: fakeOldBaseline]
        )
        defer { storeHTML.shutdownMonitoring() }

        // Seed ReviewInboxStore with old baseline before cold start.
        _ = try await reviewStoreHTML.reconcile(
            ReviewLibrarySnapshot(
                libraryID: htmlLib.id,
                documents: [
                    ReviewSnapshotDocument(
                        id: htmlOldID2,
                        title: "bench",
                        format: .html,
                        contentRevision: DocumentRevisionHasher.sha256Hex(data: Data(htmlText.utf8)),
                        filesystemIdentity: LibraryFileSystem.fileIdentity(of: newHTMLURL)
                    )
                ]
            )
        )

        storeHTML.openDocument(htmlOldID2, recordHistory: false, userInitiated: false)
        await flushDocumentWork(storeHTML)
        XCTAssertNil(storeHTML.loadedDocument)

        let snapHTML = try await scanSnapshot(for: htmlLib)
        let recHTML = LibraryReconciler.reconcile(baseline: fakeOldBaseline, current: snapHTML)
        XCTAssertEqual(recHTML.renamed[htmlOldID2], htmlNewID2)
        XCTAssertTrue(recHTML.modified.contains(htmlNewID2))

        await storeHTML.applySuccessfulSnapshot(snapHTML, reconciliation: recHTML, isInitialBaseline: false)
        await flushDocumentWork(storeHTML)

        XCTAssertEqual(storeHTML.currentDocumentID, htmlNewID2)
        XCTAssertEqual(storeHTML.loadedDocument?.id, htmlNewID2)
        XCTAssertEqual(
            storeHTML.loadedDocument?.fileURL.resolvingSymlinksInPath().path,
            newHTMLURL.resolvingSymlinksInPath().path
        )
        XCTAssertEqual(storeHTML.presentationMode, .isolatedHTML)
        XCTAssertFalse(storeHTML.isLoadingDocument)

        // A renamed and edited report stays unread and out of Inbox, even after its page finishes loading.
        storeHTML.handleIsolatedHTMLNavigationDidFinish(
            url: newHTMLURL, contentRevision: storeHTML.currentDocumentRevision, for: htmlNewID2
        )
        await flushDocumentWork(storeHTML)
        let htmlState2 = await reviewStoreHTML.documentState(for: htmlNewID2)
        XCTAssertEqual(htmlState2?.isCurrentRevisionRead, false)
        XCTAssertEqual(htmlState2?.isPendingInInbox, false)
        XCTAssertEqual(htmlState2?.status, .baseline)
    }

    func testB3LiveRenameUpdatesLoadedDocumentRelativeAssetsAndHTMLPreviewWithoutAutoRead() async throws {
        let workspace = try makeTempDirectory(prefix: "B3LiveRename")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libRoot = workspace.appendingPathComponent("Lib", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: libRoot, withIntermediateDirectories: true)

        let mdContent = """
        # Architecture Note

        ![Diagram](chart.png)

        See [Sibling](sibling.md) for follow-up details.
        """
        let oldMDURL = try writeUTF8(mdContent, to: "dirA/note.md", in: libRoot)
        let pngA = try writeTinyPNG(to: "dirA/chart.png", in: libRoot)
        let pngB = try writeTinyPNG(to: "dirB/chart.png", in: libRoot)
        _ = try writeUTF8("# Sibling A\n", to: "dirA/sibling.md", in: libRoot)
        _ = try writeUTF8("# Sibling B\n", to: "dirB/sibling.md", in: libRoot)

        let htmlV1 = "<!doctype html><html><body><p>Bench v1</p></body></html>"
        let oldHTMLURL = try writeUTF8(htmlV1, to: "reports/bench.html", in: libRoot)

        let library = LibraryRecord(displayName: "Workspace", rootPath: libRoot.path)
        let oldMDID = DocumentID(libraryID: library.id, relativePath: "dirA/note.md")
        let newMDID = DocumentID(libraryID: library.id, relativePath: "dirB/note.md")
        let siblingBID = DocumentID(libraryID: library.id, relativePath: "dirB/sibling.md")
        let oldHTMLID = DocumentID(libraryID: library.id, relativePath: "reports/bench.html")
        let newHTMLID = DocumentID(libraryID: library.id, relativePath: "reports/bench-final.html")

        let (store, _, reviewStore) = try makeStore(appSupportDir: appSupport, libraries: [library])
        defer { store.shutdownMonitoring() }

        let snap1 = try await reconcileLibrary(library, into: store)

        // Open dirA/note.md and verify image resolves to dirA/chart.png.
        store.openDocument(oldMDID, userInitiated: true)
        await flushDocumentWork(store)

        let initialSources = extractImageSources(from: try XCTUnwrap(store.loadedDocument?.parsedDocument))
        XCTAssertEqual(initialSources, [pngA.resolvingSymlinksInPath().standardizedFileURL.absoluteString])

        // Move dirA/note.md -> dirB/note.md live!
        let newMDURL = libRoot.appendingPathComponent("dirB/note.md")
        try FileManager.default.moveItem(at: oldMDURL, to: newMDURL)

        let snap2 = try await scanSnapshot(for: library)
        let rec12 = LibraryReconciler.reconcile(previous: snap1, current: snap2)
        XCTAssertEqual(rec12.renamed[oldMDID], newMDID)
        XCTAssertTrue(rec12.modified.isEmpty)

        await store.applySuccessfulSnapshot(snap2, reconciliation: rec12, isInitialBaseline: false)
        await flushDocumentWork(store)

        XCTAssertEqual(store.currentDocumentID, newMDID)
        XCTAssertEqual(store.loadedDocument?.id, newMDID)
        XCTAssertEqual(
            store.loadedDocument?.fileURL.resolvingSymlinksInPath().path,
            newMDURL.resolvingSymlinksInPath().path
        )
        let movedSources = extractImageSources(from: try XCTUnwrap(store.loadedDocument?.parsedDocument))
        XCTAssertEqual(
            movedSources,
            [pngB.resolvingSymlinksInPath().standardizedFileURL.absoluteString],
            "Live move to another directory must re-resolve relative local image paths against the new folder."
        )

        // Relative link tap now resolves against dirB/note.md -> dirB/sibling.md!
        store.handleLinkTap(rawHref: "sibling.md")
        await flushDocumentWork(store)
        XCTAssertEqual(store.currentDocumentID, siblingBID)

        // Live rename + edit of an open HTML report: updates loadedDocument.id/fileURL without auto-reading!
        store.openDocument(oldHTMLID, userInitiated: true)
        await flushDocumentWork(store)
        store.handleIsolatedHTMLNavigationDidFinish(
            url: oldHTMLURL,
            contentRevision: store.currentDocumentRevision,
            for: oldHTMLID
        )
        await flushDocumentWork(store)
        let openedState = await reviewStore.documentState(for: oldHTMLID)
        XCTAssertEqual(openedState?.isCurrentRevisionRead, true)

        let newHTMLURL = libRoot.appendingPathComponent("reports/bench-final.html")
        try FileManager.default.moveItem(at: oldHTMLURL, to: newHTMLURL)
        let htmlV2 = "<!doctype html><html><body><p>Bench v2</p></body></html>"
        try Data(htmlV2.utf8).write(to: newHTMLURL, options: [])

        let snap3 = try await scanSnapshot(for: library)
        let rec23 = LibraryReconciler.reconcile(previous: snap2, current: snap3)
        XCTAssertEqual(rec23.renamed[oldHTMLID], newHTMLID)
        XCTAssertEqual(rec23.modified, [newHTMLID])

        await store.applySuccessfulSnapshot(snap3, reconciliation: rec23, isInitialBaseline: false)
        await flushDocumentWork(store)

        XCTAssertEqual(store.currentDocumentID, newHTMLID)
        XCTAssertEqual(store.loadedDocument?.id, newHTMLID)
        XCTAssertEqual(
            store.loadedDocument?.fileURL.resolvingSymlinksInPath().path,
            newHTMLURL.resolvingSymlinksInPath().path
        )
        store.handleIsolatedHTMLNavigationDidFinish(
            url: newHTMLURL, contentRevision: store.currentDocumentRevision, for: newHTMLID
        )
        await flushDocumentWork(store)
        let htmlState = await reviewStore.documentState(for: newHTMLID)
        XCTAssertEqual(htmlState?.isCurrentRevisionRead, false, "Live rename+edit of HTML report must not auto-mark the new revision read.")
        XCTAssertEqual(htmlState?.isPendingInInbox, false, "Passive live rename+edit must not enter Inbox.")
        XCTAssertEqual(htmlState?.status, .baseline)
    }

    func testB3CrossFormatIdentityRenameRejectedConsistentlyInReconcilerAndReviewStore() async throws {
        let workspace = try makeTempDirectory(prefix: "B3CrossFormat")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libRoot = workspace.appendingPathComponent("Lib", isDirectory: true)
        let reviewDir = workspace.appendingPathComponent("Review", isDirectory: true)
        try FileManager.default.createDirectory(at: libRoot, withIntermediateDirectories: true)

        let mdURL = try writeUTF8("<p>Converted file</p>\n", to: "note.md", in: libRoot)
        let library = LibraryRecord(displayName: "Lib", rootPath: libRoot.path)
        let mdID = DocumentID(libraryID: library.id, relativePath: "note.md")
        let htmlID = DocumentID(libraryID: library.id, relativePath: "note.html")

        let snap1 = try await scanSnapshot(for: library)
        let reviewStore = try ReviewInboxStore(storageDirectoryURL: reviewDir)
        _ = try await reviewStore.reconcile(
            ReviewSnapshotAdapter.makeReviewLibrarySnapshot(from: snap1, activeExclusions: library.exclusions)
        )

        // Rename note.md -> note.html in place (same inode!).
        let htmlURL = libRoot.appendingPathComponent("note.html")
        try FileManager.default.moveItem(at: mdURL, to: htmlURL)

        let snap2 = try await scanSnapshot(for: library)
        let rec = LibraryReconciler.reconcile(previous: snap1, current: snap2)

        XCTAssertTrue(rec.renamed.isEmpty, "Pass 1 identity match must enforce oldID.format == newID.format.")
        XCTAssertEqual(rec.removed, [mdID])
        XCTAssertEqual(rec.added, [htmlID])

        let reviewSummary = try await reviewStore.reconcile(
            ReviewSnapshotAdapter.makeReviewLibrarySnapshot(from: snap2, reconciliation: rec, activeExclusions: library.exclusions)
        )
        XCTAssertTrue(reviewSummary.renamedDocuments.isEmpty, "ReviewInboxStore offline identity matching must also enforce format equality.")
        XCTAssertEqual(reviewSummary.deletedDocuments, [mdID])
        XCTAssertEqual(reviewSummary.addedDocuments, [htmlID])
    }

    // MARK: - No Auto-Read & Stale Completions

    func testNoAutoReadOnSidebarLibrarySwitchAndSourceToggleAfterRestore() async throws {
        let workspace = try makeTempDirectory(prefix: "NoAutoRead")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let rootA = workspace.appendingPathComponent("LibA", isDirectory: true)
        let rootB = workspace.appendingPathComponent("LibB", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: rootA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: rootB, withIntermediateDirectories: true)

        _ = try writeUTF8("# Doc A\n\nAlpha.\n", to: "a.md", in: rootA)
        _ = try writeUTF8("# Doc B\n\nBeta v1.\n", to: "b.md", in: rootB)

        let libA = LibraryRecord(displayName: "A", rootPath: rootA.path, lastDocumentPath: "a.md")
        let libB = LibraryRecord(displayName: "B", rootPath: rootB.path, lastDocumentPath: "b.md")
        let docBID = DocumentID(libraryID: libB.id, relativePath: "b.md")

        let (store, _, reviewStore) = try makeStore(appSupportDir: appSupport, libraries: [libA, libB])
        defer { store.shutdownMonitoring() }

        let snapA = try await scanSnapshot(for: libA)
        let snapB1 = try await scanSnapshot(for: libB)
        await store.applySuccessfulSnapshot(snapA, reconciliation: nil, isInitialBaseline: true)
        await store.applySuccessfulSnapshot(snapB1, reconciliation: nil, isInitialBaseline: true)

        // Update b.md to v2 passively (stays out of Inbox), then submit an explicit fixture review request.
        let textB2 = "# Doc B\n\nBeta v2 unread.\n"
        _ = try writeUTF8(textB2, to: "b.md", in: rootB)
        let revB2 = DocumentRevisionHasher.sha256Hex(data: Data(textB2.utf8))
        let snapB2 = try await scanSnapshot(for: libB)
        let recB = LibraryReconciler.reconcile(previous: snapB1, current: snapB2)
        await store.applySuccessfulSnapshot(snapB2, reconciliation: recB, isInitialBaseline: false)

        let passiveStateB2 = await reviewStore.documentState(for: docBID)
        XCTAssertEqual(passiveStateB2?.status, .baseline, "Passive watcher update must not enter Inbox.")
        XCTAssertEqual(passiveStateB2?.isPendingInInbox, false)
        XCTAssertEqual(passiveStateB2?.isCurrentRevisionRead, false)

        let requestB2 = try await reviewStore.applyReviewRequest(documentID: docBID, expectedRevision: revB2)
        guard case .requested = requestB2 else {
            return XCTFail("Expected explicit review request for b.md v2 to enter Inbox.")
        }
        await store.refreshReviewInboxFromStore()

        let stateBeforeSwitch = await reviewStore.documentState(for: docBID)
        XCTAssertEqual(stateBeforeSwitch?.status, .unread)
        XCTAssertEqual(stateBeforeSwitch?.isPendingInInbox, true)

        // Switch sidebar from LibA to LibB -> automatically restores b.md, MUST NOT auto-mark-read!
        store.selectSidebar(.library(libB.id))
        await flushDocumentWork(store)

        XCTAssertEqual(store.currentDocumentID, docBID)
        XCTAssertEqual(store.loadedDocument?.id, docBID)
        let stateAfterSwitch = await reviewStore.documentState(for: docBID)
        XCTAssertEqual(stateAfterSwitch?.status, .unread, "Sidebar library switch restoring lastDocumentID must not auto-mark unread revisions read.")

        // Toggling source view on a restored (userInitiated: false) doc must also not auto-mark read.
        XCTAssertTrue(store.toggleSourceView())
        await flushDocumentWork(store)
        let stateAfterToggle = await reviewStore.documentState(for: docBID)
        XCTAssertEqual(stateAfterToggle?.status, .unread)
    }

    func testReturningToANoteShowsReplacedImages() async throws {
        let workspace = try makeTempDirectory(prefix: "ReplacedImages")
        defer { try? FileManager.default.removeItem(at: workspace) }
        let root = workspace.appendingPathComponent("Lib", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        _ = try writeUTF8("![Chart](chart.png)\n", to: "markdown.md", in: root)
        _ = try writeUTF8("![[chart.png]]\n", to: "wiki.md", in: root)
        let library = LibraryRecord(displayName: "Lib", rootPath: root.path)
        let (store, _, _) = try makeStore(appSupportDir: workspace.appendingPathComponent("AppSupport"), libraries: [library])
        defer { store.shutdownMonitoring() }

        func writeChart(width: Int) throws {
            let bitmap = try XCTUnwrap(NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: 20, bitsPerSample: 8, samplesPerPixel: 4,
                hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
            ))
            try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: root.appendingPathComponent("chart.png"))
        }
        func shownWidth() throws -> CGFloat? {
            let text = try XCTUnwrap(store.renderedDocument).attributedString
            var width: CGFloat?
            text.enumerateAttribute(.attachment, in: NSRange(location: 0, length: text.length)) { value, _, _ in
                if let attachment = value as? NSTextAttachment { width = attachment.bounds.width }
            }
            return width
        }

        for name in ["markdown.md", "wiki.md"] {
            try writeChart(width: 40)
            store.openDocument(DocumentID(libraryID: library.id, relativePath: name), userInitiated: true)
            await flushDocumentWork(store)
            store.reRenderPreservingAnchor(contentWidth: 680)
            await flushDocumentWork(store)
            XCTAssertEqual(try shownWidth(), 40, name)

            try writeChart(width: 80)
            store.reRenderPreservingAnchor(contentWidth: 680)
            await flushDocumentWork(store)
            XCTAssertEqual(try shownWidth(), 80, name)

            // The render under way may already have read the old image.
            store.reRenderPreservingAnchor()
            let underWay = store.renderTask
            store.reRenderPreservingAnchor(contentWidth: 680)
            XCTAssertNotEqual(store.renderTask, underWay, name)
            await flushDocumentWork(store)
        }
    }

    func testStaleCompletionsAndClearActiveDocumentNeverLeaveLoadingOrRenderingStuck() async throws {
        let workspace = try makeTempDirectory(prefix: "StaleCompletions")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libRoot = workspace.appendingPathComponent("Lib", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: libRoot, withIntermediateDirectories: true)

        let largeA = "# Doc A\n\n" + String(repeating: "Alpha paragraph content for render timing.\n\n", count: 80)
        let docBText = "# Doc B\n\nFinal selected document.\n"
        _ = try writeUTF8(largeA, to: "a.md", in: libRoot)
        _ = try writeUTF8(docBText, to: "b.md", in: libRoot)

        let library = LibraryRecord(displayName: "Lib", rootPath: libRoot.path)
        let docAID = DocumentID(libraryID: library.id, relativePath: "a.md")
        let docBID = DocumentID(libraryID: library.id, relativePath: "b.md")

        let (store, _, _) = try makeStore(appSupportDir: appSupport, libraries: [library])
        defer { store.shutdownMonitoring() }

        // Fire rapid opens: A -> B without awaiting A.
        store.openDocument(docAID, userInitiated: true)
        store.openDocument(docBID, userInitiated: true)
        await flushDocumentWork(store)

        XCTAssertEqual(store.currentDocumentID, docBID)
        XCTAssertEqual(store.loadedDocument?.id, docBID)
        XCTAssertTrue(store.renderedDocument?.attributedString.string.contains("Final selected document.") == true)
        XCTAssertFalse(store.isLoadingDocument)
        XCTAssertFalse(store.isRenderingDocument)

        // Rapid overlapping re-renders with changing widths -> latest wins cleanly.
        store.reRenderPreservingAnchor(contentWidth: 520)
        store.reRenderPreservingAnchor(contentWidth: 680)
        await flushDocumentWork(store)
        XCTAssertFalse(store.isRenderingDocument)
        XCTAssertNotNil(store.renderedDocument)

        // A new view reporting the width already in use keeps the finished render.
        store.reRenderPreservingAnchor(contentWidth: 680)
        XCTAssertFalse(store.isRenderingDocument)
        store.reRenderPreservingAnchor()
        XCTAssertTrue(store.isRenderingDocument)
        await flushDocumentWork(store)

        // A failed reload cancels the new width and keeps the old render on screen.
        store.reRenderPreservingAnchor(contentWidth: 520)
        XCTAssertTrue(store.isRenderingDocument)
        try FileManager.default.removeItem(at: libRoot.appendingPathComponent("b.md"))
        store.reloadCurrentDocumentPreservingAnchor(for: docBID)
        await flushDocumentWork(store)
        XCTAssertFalse(store.isRenderingDocument)
        XCTAssertNotNil(store.renderedDocument)
        store.reRenderPreservingAnchor(contentWidth: 520)
        XCTAssertTrue(store.isRenderingDocument, "The rendered width still needs to catch up.")
        await flushDocumentWork(store)
        store.reRenderPreservingAnchor(contentWidth: 520)
        XCTAssertFalse(store.isRenderingDocument)

        // Clearing before the queued open starts drops it.
        store.openDocument(docAID, userInitiated: true)
        let queuedOpen = try XCTUnwrap(store.loadTask)
        store.clearActiveDocument()
        XCTAssertFalse(store.isLoadingDocument)
        XCTAssertFalse(store.isRenderingDocument)
        XCTAssertNil(store.currentDocumentID)
        await queuedOpen.value
        await flushDocumentWork(store)
        XCTAssertNil(store.currentDocumentID)
        XCTAssertNil(store.loadedDocument)
        XCTAssertNil(store.renderedDocument)
        XCTAssertFalse(store.isLoadingDocument)
        XCTAssertFalse(store.isRenderingDocument)

        // Clearing during a render drops its result.
        store.openDocument(docAID, userInitiated: true)
        await flushDocumentWork(store)
        XCTAssertNotNil(store.renderedDocument)
        store.reRenderPreservingAnchor()
        let activeRender = try XCTUnwrap(store.renderTask)
        XCTAssertTrue(store.isRenderingDocument)
        store.clearActiveDocument()
        XCTAssertFalse(store.isRenderingDocument)
        XCTAssertNil(store.renderedDocument)
        await activeRender.value
        XCTAssertFalse(store.isRenderingDocument)
        XCTAssertNil(store.loadedDocument)
        XCTAssertNil(store.renderedDocument)
    }

    // MARK: - Relative URLs

    func testWikiHeadingWarningOnlyAppliesToInitialNavigation() async throws {
        let workspace = try makeTempDirectory(prefix: "WikiHeading")
        defer { try? FileManager.default.removeItem(at: workspace) }
        let folder = workspace.appendingPathComponent("Library")
        let file = try writeUTF8("# Plan", to: "Plan.md", in: folder)
        let library = LibraryRecord(displayName: "Notes", rootPath: folder.path)
        let (store, _, _) = try makeStore(appSupportDir: workspace.appendingPathComponent("Profile"), libraries: [library])
        let plan = DocumentID(libraryID: library.id, relativePath: "Plan.md")
        store.openDocument(plan)
        await flushDocumentWork(store)
        store.jumpToHeading(try XCTUnwrap(store.loadedDocument?.outline.first))
        try "# Revised".write(to: file, atomically: true, encoding: .utf8)
        store.reloadCurrentDocumentPreservingAnchor(for: plan)
        await flushDocumentWork(store)
        XCTAssertNotNil(store.renderedDocument?.heading(forSlug: "revised"))
        XCTAssertNil(store.statusBanner)

        store.openDocument(plan, targetSlug: "missing")
        await flushDocumentWork(store)
        XCTAssertEqual(store.statusBanner?.message, "We couldn’t find “missing”. Check the outline for a new title.")
        store.banners.dismissBanner()
        store.reloadCurrentDocumentPreservingAnchor(for: plan)
        await flushDocumentWork(store)
        XCTAssertNil(store.statusBanner)

        try "Plain paragraph without headings.".write(to: file, atomically: true, encoding: .utf8)
        store.openDocument(plan, targetSlug: "missing")
        await flushDocumentWork(store)
        XCTAssertEqual(store.statusBanner?.message, "We couldn’t find “missing”. Try Find in Document.")
    }

    func testWikiExtensionlessAttachmentsAreRevealOnlyAndYieldToNotesAndAliases() async throws {
        let workspace = try makeTempDirectory(prefix: "WikiAttachment")
        defer { try? FileManager.default.removeItem(at: workspace) }
        let folder = workspace.appendingPathComponent("Library")
        try writeUTF8("# Start", to: "Start.md", in: folder)
        try writeUTF8("# Plan", to: "Plan.md", in: folder)
        try writeUTF8("---\naliases: [Guide]\n---\n# Routes", to: "Routes.md", in: folder)
        for path in ["Files/README", "Private/README", "Plan", "Guide"] {
            try writeUTF8("attachment", to: path, in: folder)
        }
        let library = LibraryRecord(displayName: "Notes", rootPath: folder.path, exclusions: ["Private"])
        let (store, _, _) = try makeStore(appSupportDir: workspace.appendingPathComponent("Profile"), libraries: [library])
        store.documentsByLibrary[library.id] = try LibraryFileSystem.scanLibrary(library).get()
        let start = DocumentID(libraryID: library.id, relativePath: "Start.md")
        store.openDocument(start)
        await flushDocumentWork(store)
        let index = try await store.searchCoordinator.openIndex().index
        _ = try await index.syncLibrary(library)
        func follow(_ raw: String) async throws {
            store.handleLinkTap(rawHref: try XCTUnwrap(WikiLink.matches(raw).first).href)
            await store.wikiTask?.value
            await flushDocumentWork(store)
        }

        try await follow("[[README]]")
        let attachment = try XCTUnwrap(store.pendingLinkChoice?.candidates.first)
        XCTAssertEqual(store.pendingLinkChoice?.candidates.map(\.relativePath), ["Files/README"])
        XCTAssertTrue(attachment.isWikiAttachment)
        XCTAssertFalse(attachment.canOpenWikiAttachment)
        XCTAssertEqual(store.currentDocumentID, start)
        let choice = try XCTUnwrap(store.pendingLinkChoice)
        XCTAssertEqual(choice.singleAttachment, attachment)
        try FileManager.default.removeItem(at: folder.appendingPathComponent("Files/README"))
        store.followLink(attachment, from: choice, reveal: true)
        XCTAssertNil(store.pendingLinkChoice)
        let missing = try XCTUnwrap(store.linkFeedback.reference)
        XCTAssertEqual(missing.name, "README")
        XCTAssertEqual(missing.kind, "Attachment")
        XCTAssertEqual(missing.source, start)
        XCTAssertEqual(missing.href, choice.href)
        XCTAssertEqual(store.currentDocumentID, start)
        try await follow("[[Plan]]")
        XCTAssertNil(store.pendingLinkChoice)
        XCTAssertEqual(store.currentDocumentID?.relativePath, "Plan.md")
        try await follow("[[Guide]]")
        XCTAssertNil(store.pendingLinkChoice)
        XCTAssertEqual(store.currentDocumentID?.relativePath, "Routes.md")
    }

    func testQuickOpenThenInlineImageDownloadsOnlyTheTwoChosenFilesInLibraryAndVault() async throws {
        for vault in [false, true] {
            let folder = try makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: folder) }
            let root = folder.appendingPathComponent("Field Notes", isDirectory: true)
            let markdown = vault ? "![[Sky.png]]" : "![Sky](Sky.png)"
            if vault { try writeUTF8("{}", to: ".obsidian/app.json", in: root) }
            try writeUTF8("# Start", to: "Iceland/Start.md", in: root)
            try writeUTF8("# Waterfalls", to: "Iceland/Waterfalls.md", in: root)
            let file = try writeUTF8(markdown, to: "Iceland/Lagoon.md", in: root)
            try writeTinyPNG(to: "Iceland/Sky.png", in: root)
            let requests = Mutex<[String]>([])
            let metadata: @Sendable (URL) -> ICloudMetadata = { url in
                let name = url.lastPathComponent
                let offline = ["Lagoon.md", "Waterfalls.md", "Sky.png"].contains(name) && !requests.withLock { $0.contains(name) }
                return ICloudMetadata(isUbiquitous: true, availability: offline ? .cloudOnly : .local)
            }
            let drive = ICloudDrive(metadata: metadata, startDownload: { url in requests.withLock { $0.append(url.lastPathComponent) } })
            let (store, _, _) = try makeStore(appSupportDir: folder.appendingPathComponent("Profile"))
            defer { store.shutdownMonitoring() }
            try await ICloudDrive.$current.withValue(drive) {
                if vault {
                    let preview = await VaultPreview.inspect(root, libraries: [])
                    XCTAssertEqual(preview.cloudDocuments, 2)
                    XCTAssertTrue(preview.open(in: store))
                } else {
                    XCTAssertNotNil(store.addLibrary(url: root))
                }
                let library = try XCTUnwrap(store.libraries.first)
                for _ in 0..<200 where store.latestSnapshotsByLibrary[library.id] == nil {
                    try await Task.sleep(for: .milliseconds(20))
                }
                let snapshot = try XCTUnwrap(store.latestSnapshotsByLibrary[library.id])
                XCTAssertTrue(snapshot.isICloudDrive)
                let matches = QuickOpenEngine.search(
                    query: "Iceland/Lagoon.md", libraries: [library],
                    documentsByLibrary: store.documentsByLibrary, scopeLibraryID: library.id
                )
                let result = try XCTUnwrap(matches.first)
                XCTAssertEqual(result.id.relativePath, "Iceland/Lagoon.md")
                XCTAssertTrue(result.item.isCloudOnly)
                XCTAssertTrue(requests.withLock { $0.isEmpty })
                store.openDocument(result.id)
                await flushDocumentWork(store)
                XCTAssertEqual(requests.withLock { $0 }, ["Lagoon.md"])
                let text = try XCTUnwrap(store.renderedDocument?.attributedString)
                let action = try XCTUnwrap(text.attribute(.link, at: 0, effectiveRange: nil) as? URL)
                store.handleLinkTap(rawHref: action.absoluteString)
                let choice = try XCTUnwrap(store.pendingLinkChoice)
                XCTAssertEqual(choice.inlineImageDownload?.relativePath, "Iceland/Sky.png")
                await AttachmentTransfer().downloadInlineImage(store: store, choice: choice)
                await store.renderTask?.value
                XCTAssertTrue(store.renderedDocument?.attributedString.string.contains("\u{fffc}") == true)
                XCTAssertEqual(requests.withLock { $0 }, ["Lagoon.md", "Sky.png"])
                XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), markdown)

                // A fresh reader has no cached render and no network access.
                let offline = ICloudDrive(metadata: metadata, startDownload: { _ in
                    XCTFail("An offline reopen should use both local copies")
                    throw ICloudDownloadError.unavailable
                })
                try await ICloudDrive.$current.withValue(offline) {
                    let (reader, _, _) = try makeStore(appSupportDir: folder.appendingPathComponent("Offline"), libraries: [library])
                    defer { reader.shutdownMonitoring() }
                    reader.openDocument(result.id)
                    await flushDocumentWork(reader)
                    XCTAssertEqual(reader.loadedDocument?.sourceText, markdown)
                    XCTAssertTrue(reader.renderedDocument?.attributedString.string.contains("\u{fffc}") == true)
                    XCTAssertNil(reader.documentDownload)
                }
            }
        }
    }

    func testAttachmentDownloadRetriesOnlyExplicitTargetAndRefreshesBothReferences() async throws {
        let folder = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let root = folder.appendingPathComponent("Travel")
        let source = "![[Blue hour.png]]\n\n![View](Blue%20hour.png)\n\n![[/Route.pdf]]"
        let file = try writeUTF8(source, to: "Start.md", in: root)
        try writeTinyPNG(to: "Blue hour.png", in: root)
        try writeUTF8("unrelated", to: "Route.pdf", in: root)
        try writeUTF8("model", to: "Model.stl", in: root)
        try writeUTF8("another", to: "Maps/Route.pdf", in: root)
        let library = LibraryRecord(displayName: "Travel", rootPath: root.path, rootIdentity: LibraryRootIdentity.capture(at: root))
        let start = DocumentID(libraryID: library.id, relativePath: "Start.md")
        let attempts = Mutex<[String]>([])
        let drive = ICloudDrive(metadata: { url in
            guard ["Blue hour.png", "Route.pdf", "Model.stl"].contains(url.lastPathComponent) else {
                return ICloudMetadata(isUbiquitous: true, availability: .local)
            }
            let ready = url.lastPathComponent == "Blue hour.png" && attempts.withLock { $0.count == 2 }
            return ICloudMetadata(isUbiquitous: true, availability: ready ? .local : .cloudOnly)
        }, startDownload: { url in
            let count = attempts.withLock { $0.append(url.lastPathComponent); return $0.count }
            if count == 1 { throw ICloudDownloadError.failed }
        })
        let (store, _, _) = try makeStore(appSupportDir: folder.appendingPathComponent("Profile"), libraries: [library])
        defer { store.shutdownMonitoring() }
        try await ICloudDrive.$current.withValue(drive) {
            store.openDocument(start)
            await flushDocumentWork(store)
            let text = try XCTUnwrap(store.renderedDocument?.attributedString)
            let action = try XCTUnwrap(text.attribute(.link, at: 0, effectiveRange: nil) as? URL)
            XCTAssertEqual(AttachmentAction.target(action.absoluteString, from: start), "Blue hour.png")
            store.handleLinkTap(rawHref: "Blue%20hour.png")
            XCTAssertEqual(store.linkSheet?.singleAttachment?.relativePath, "Blue hour.png")
            XCTAssertNil(store.pendingLinkChoice?.inlineImageDownload)
            store.linkSheet = nil
            store.handleLinkTap(rawHref: action.absoluteString)
            XCTAssertNil(store.linkSheet)
            store.cancelPendingOpen()
            XCTAssertNil(store.pendingLinkChoice)
            store.handleLinkTap(rawHref: action.absoluteString)
            store.linkSheet = nil
            let choice = try XCTUnwrap(store.pendingLinkChoice)
            let target = try XCTUnwrap(choice.singleAttachment)
            XCTAssertEqual(choice.inlineImageDownload, target)
            let transfer = AttachmentTransfer()
            await transfer.update(store: store, choice: choice, target: target, download: false)
            XCTAssertEqual(transfer.state, .cloudOnly)
            XCTAssertTrue(attempts.withLock { $0.isEmpty })
            await transfer.downloadInlineImage(store: store, choice: choice)
            XCTAssertEqual(transfer.state, .failed)
            XCTAssertEqual(store.pendingLinkChoice?.id, choice.id)
            await transfer.downloadInlineImage(store: store, choice: choice)
            XCTAssertEqual(transfer.state, .local)
            await store.renderTask?.value
            XCTAssertNil(store.pendingLinkChoice)
            let updated = try XCTUnwrap(store.renderedDocument?.attributedString.string)
            XCTAssertEqual(updated.filter { $0 == "\u{fffc}" }.count, 2, updated)
            XCTAssertTrue(updated.contains("Route.pdf  ·  Download"), updated)
            XCTAssertEqual(store.currentDocumentID, start)
            XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), source)
            store.handleLinkTap(rawHref: "Model.stl")
            XCTAssertNil(store.activeSTLPreview)
            XCTAssertEqual(store.linkSheet?.singleAttachment?.relativePath, "Model.stl")
            store.pendingLinkChoice = nil
            store.handleLinkTap(rawHref: try XCTUnwrap(WikiLink.matches("![[Route.pdf]]").first).href)
            await store.wikiTask?.value
            let ambiguous = try XCTUnwrap(store.pendingLinkChoice)
            XCTAssertEqual(ambiguous.candidates.map(\.relativePath), ["Maps/Route.pdf", "Route.pdf"])
            store.followLink(ambiguous.candidates[0], from: ambiguous)
            XCTAssertEqual(store.pendingLinkChoice?.singleAttachment?.relativePath, "Maps/Route.pdf")
            store.handleLinkTap(rawHref: "Route.pdf")
            let other = try XCTUnwrap(store.pendingLinkChoice)
            store.pendingLinkChoice = nil
            await transfer.update(store: store, choice: other, target: try XCTUnwrap(other.singleAttachment), download: true)
            XCTAssertEqual(transfer.state, .changed)
            XCTAssertEqual(attempts.withLock { $0 }, ["Blue hour.png", "Blue hour.png"])
        }
    }

    func testWikiChoiceRevalidatesBeforeNavigation() async throws {
        let workspace = try makeTempDirectory(prefix: "WikiChoice")
        defer { try? FileManager.default.removeItem(at: workspace) }
        let folder = workspace.appendingPathComponent("Library")
        try writeUTF8("# Start\n\n[[Plan#Status]]", to: "Start.md", in: folder)
        let removed = try writeUTF8("# First", to: "A/Plan.md", in: folder)
        try writeUTF8("---\r\naliases: [Current]\r\ntags: [travel]\r\n---\r\n# Second\r\n\r\n## Status", to: "B/Plan.md", in: folder)
        try writeUTF8("attachment", to: "Files/Notes.txt", in: folder)
        let library = LibraryRecord(displayName: "Notes", rootPath: folder.path)
        let (store, _, _) = try makeStore(appSupportDir: workspace.appendingPathComponent("Profile"), libraries: [library])
        store.documentsByLibrary[library.id] = try LibraryFileSystem.scanLibrary(library).get()
        let start = DocumentID(libraryID: library.id, relativePath: "Start.md")
        store.openDocument(start)
        await flushDocumentWork(store)
        func follow(_ raw: String) async throws {
            store.handleLinkTap(rawHref: try XCTUnwrap(WikiLink.matches(raw).first).href)
            await store.wikiTask?.value
        }
        let index = try await store.searchCoordinator.openIndex().index
        _ = try await index.syncLibrary(library)
        try await follow("![[Notes.txt]]")
        XCTAssertEqual(store.pendingLinkChoice?.candidates.first?.relativePath, "Files/Notes.txt")
        store.pendingLinkChoice = nil
        try await follow("[[Plan#Status]]")
        let choice = try XCTUnwrap(store.pendingLinkChoice)
        XCTAssertEqual(choice.candidates.map(\.relativePath), ["A/Plan.md", "B/Plan.md"])
        try FileManager.default.removeItem(at: removed)
        store.followLink(choice.candidates[0], from: choice)
        await store.wikiTask?.value
        await flushDocumentWork(store)
        XCTAssertNil(store.pendingLinkChoice)
        XCTAssertEqual(store.linkFeedback.reference?.href, choice.href)
        XCTAssertEqual(store.currentDocumentID, start)
        try await follow("[[Current#Status|Today]]")
        await flushDocumentWork(store)
        XCTAssertEqual(store.currentDocumentID?.relativePath, "B/Plan.md")
        XCTAssertTrue(store.canGoBack)
    }

    func testImplicitLinkAsksBeforeOpeningAndNeverSubstitutesAnotherTarget() async throws {
        let workspace = try makeTempDirectory(prefix: "LinkChoice")
        defer { try? FileManager.default.removeItem(at: workspace) }
        let folder = workspace.appendingPathComponent("Library")
        try writeUTF8("# Start\n\n[Plan](Plan#status)", to: "Start.md", in: folder)
        let preferred = try writeUTF8("# First\n\n## Status", to: "Plan.md", in: folder)
        try writeUTF8("# Second\n\n## Status", to: "Plan.markdown", in: folder)
        let library = LibraryRecord(displayName: "Field Notes", rootPath: folder.path)
        let (store, _, _) = try makeStore(appSupportDir: workspace.appendingPathComponent("Profile"), libraries: [library])
        let start = DocumentID(libraryID: library.id, relativePath: "Start.md")
        store.openDocument(start)
        await flushDocumentWork(store)
        store.handleLinkTap(rawHref: "Plan#status")
        let stale = try XCTUnwrap(store.pendingLinkChoice)
        XCTAssertEqual(stale.candidates.map(\.relativePath), ["Plan.md", "Plan.markdown"])
        XCTAssertEqual(stale.fragment, "status")
        XCTAssertEqual(store.currentDocumentID, start)
        try FileManager.default.removeItem(at: preferred)
        store.followLink(stale.candidates[0], from: stale)
        await flushDocumentWork(store)
        XCTAssertEqual(store.currentDocumentID, start)
        XCTAssertNil(store.pendingLinkChoice)
        try writeUTF8("# First", to: "Plan.md", in: folder)
        store.handleLinkTap(rawHref: "Plan#status")
        let choice = try XCTUnwrap(store.pendingLinkChoice)
        store.followLink(choice.candidates[1], from: choice)
        await flushDocumentWork(store)
        XCTAssertEqual(store.currentDocumentID?.relativePath, "Plan.markdown")
        XCTAssertEqual(store.loadedDocument?.sourceText, "# Second\n\n## Status")
        let status = try XCTUnwrap(store.renderedDocument?.heading(forSlug: "status"))
        XCTAssertGreaterThan(status.range.location, 0)
        XCTAssertEqual(store.currentLiveAnchor.characterOffset, status.range.location)
        XCTAssertEqual(store.pendingScrollTarget, .headingSlug("status"))
        XCTAssertTrue(store.canGoBack)
    }

    func testRelativeAssetAndLinkResolutionHandlesNonCanonicalPathsAndQueries() throws {
        let workspace = try makeTempDirectory(prefix: "RelativeURLs")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libRoot = workspace.appendingPathComponent("Lib", isDirectory: true)
        try FileManager.default.createDirectory(at: libRoot, withIntermediateDirectories: true)

        let docURL = try writeUTF8("# Guide\n", to: "docs/guide.md", in: libRoot)
        let imgURL = try writeTinyPNG(to: "docs/assets/pic.png", in: libRoot)
        _ = try writeUTF8("# Target\n\n## Details\n", to: "docs/target.md", in: libRoot)

        // The same document reached through another folder.
        let alias = workspace.appendingPathComponent("Alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: libRoot)
        let aliasedDocURL = alias.appendingPathComponent("docs/guide.md")
        XCTAssertNotEqual(aliasedDocURL.path, docURL.path)
        XCTAssertEqual(aliasedDocURL.resolvingSymlinksInPath().path, docURL.resolvingSymlinksInPath().path)

        let resolvedImg = LibraryFileSystem.resolveLocalAssetURL(
            source: "assets/pic.png?v=1#top",
            relativeTo: aliasedDocURL,
            in: libRoot
        )
        XCTAssertEqual(
            resolvedImg?.resolvingSymlinksInPath().path,
            imgURL.resolvingSymlinksInPath().path
        )

        let library = LibraryRecord(displayName: "Lib", rootPath: libRoot.path)
        let guideID = DocumentID(libraryID: library.id, relativePath: "docs/guide.md")
        let targetID = DocumentID(libraryID: library.id, relativePath: "docs/target.md")

        XCTAssertEqual(
            LibraryFileSystem.resolveLink(href: "./target.md?ref=nav#details", from: guideID, in: library),
            .libraryDocument(targetID, fragment: "details")
        )
    }

    // MARK: - Source Position Preservation

    func testSourcePositionReportedPersistedRemappedOnExternalEditAndPreservedAcrossToggle() async throws {
        let workspace = try makeTempDirectory(prefix: "SourcePosition")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libRoot = workspace.appendingPathComponent("Lib", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: libRoot, withIntermediateDirectories: true)

        let targetPassage = "Unique checkpoint verification sentence anchored inside source mode."
        let docV1 = """
        # Runbook

        Opening summary paragraph.

        ## Phase Two

        \(targetPassage)

        Closing notes.
        """
        _ = try writeUTF8(docV1, to: "runbook.md", in: libRoot)

        let library = LibraryRecord(displayName: "Ops", rootPath: libRoot.path)
        let docID = DocumentID(libraryID: library.id, relativePath: "runbook.md")

        let (store, _, _) = try makeStore(appSupportDir: appSupport, libraries: [library])
        defer { store.shutdownMonitoring() }

        let snap1 = try await reconcileLibrary(library, into: store)

        store.openDocument(docID, userInitiated: true)
        await flushDocumentWork(store)

        // Enter source mode and report a scroll position at `targetPassage`.
        XCTAssertTrue(store.toggleSourceView())
        XCTAssertTrue(store.showSourceView)

        let v1NS = docV1 as NSString
        let v1Range = v1NS.range(of: targetPassage)
        XCTAssertNotEqual(v1Range.location, NSNotFound)

        store.reportReadingPosition(characterOffset: v1Range.location, scrollFraction: 0.65)
        XCTAssertTrue(
            store.currentLiveAnchor.snippet.contains("Unique checkpoint verification"),
            "reportReadingPosition must capture source anchor while in source view."
        )
        store.flushReadingPositions()
        let saved = try await store.readingPositions.database.anchor(for: docID)
        XCTAssertEqual(saved, store.currentLiveAnchor)

        // Insert a large section ABOVE `targetPassage` externally while STILL in source mode!
        let insertedPrefix = """
        # Runbook

        ## Newly Inserted Emergency Banner

        \(String(repeating: "Additional operational context inserted above the reader position.\n\n", count: 8))
        """
        let docV2 = insertedPrefix + """
        Opening summary paragraph.

        ## Phase Two

        \(targetPassage)

        Closing notes.
        """
        _ = try writeUTF8(docV2, to: "runbook.md", in: libRoot)

        let snap2 = try await scanSnapshot(for: library)
        let rec12 = LibraryReconciler.reconcile(previous: snap1, current: snap2)
        await store.applySuccessfulSnapshot(snap2, reconciliation: rec12, isInitialBaseline: false)
        await flushDocumentWork(store)

        XCTAssertTrue(store.showSourceView, "External edit must preserve source view mode.")
        let v2NS = docV2 as NSString
        let expectedV2Range = v2NS.range(of: targetPassage)
        XCTAssertGreaterThan(expectedV2Range.location, v1Range.location + 200)

        guard case .characterOffset(let remappedSourceOffset) = store.pendingScrollTarget else {
            return XCTFail("Expected .characterOffset pendingScrollTarget after source reload, got \(String(describing: store.pendingScrollTarget))")
        }
        XCTAssertEqual(
            remappedSourceOffset,
            expectedV2Range.location,
            "Reloading while in source mode must remap onto the updated SOURCE UTF-16 offset (not rendered offset or 0)."
        )

        // Toggling back from source view -> rendered Markdown preserves the passage offset!
        XCTAssertTrue(store.toggleSourceView())
        XCTAssertFalse(store.showSourceView)
        let renderedText = try XCTUnwrap(store.renderedDocument?.attributedString.string) as NSString
        let expectedRenderedRange = renderedText.range(of: targetPassage)
        XCTAssertNotEqual(expectedRenderedRange.location, NSNotFound)
        guard case .characterOffset(let remappedRenderedOffset) = store.pendingScrollTarget else {
            return XCTFail("Expected .characterOffset after toggling back to rendered view.")
        }
        XCTAssertEqual(remappedRenderedOffset, expectedRenderedRange.location)
    }

    // MARK: - HTML Gating (AppStore + Controller Failure/Stale Guards)

    func testHTMLReadReceiptStrictlyGatedOnMatchingDidFinishAndDeferredReplay() async throws {
        let workspace = try makeTempDirectory(prefix: "HTMLGatingAppStore")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libRoot = workspace.appendingPathComponent("Lib", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: libRoot, withIntermediateDirectories: true)

        let htmlV1 = "<!doctype html><html><body><h1>Report</h1><p>V1</p></body></html>"
        let htmlV2 = "<!doctype html><html><body><h1>Report</h1><p>V2</p></body></html>"
        let reportURL = try writeUTF8(htmlV1, to: "report.html", in: libRoot)
        let otherURL = try writeUTF8("<!doctype html><html><body>Other</body></html>", to: "other.html", in: libRoot)

        let library = LibraryRecord(displayName: "Reports", rootPath: libRoot.path)
        let reportID = DocumentID(libraryID: library.id, relativePath: "report.html")
        let otherID = DocumentID(libraryID: library.id, relativePath: "other.html")

        let (store, _, reviewStore) = try makeStore(appSupportDir: appSupport, libraries: [library])
        defer { store.shutdownMonitoring() }

        let snap1 = try await reconcileLibrary(library, into: store)

        // Update report.html to V2 passively (stays out of Inbox), then explicitly request review so it is .unread in Inbox.
        _ = try writeUTF8(htmlV2, to: "report.html", in: libRoot)
        let rev2 = DocumentRevisionHasher.sha256Hex(data: Data(htmlV2.utf8))
        let snap2 = try await scanSnapshot(for: library)
        let rec12 = LibraryReconciler.reconcile(previous: snap1, current: snap2)
        await store.applySuccessfulSnapshot(snap2, reconciliation: rec12, isInitialBaseline: false)

        let passiveV2 = await reviewStore.documentState(for: reportID)
        XCTAssertEqual(passiveV2?.status, .baseline, "Passive HTML update must not enter Inbox.")
        XCTAssertEqual(passiveV2?.isPendingInInbox, false)

        let requestV2 = try await reviewStore.applyReviewRequest(documentID: reportID, expectedRevision: rev2)
        guard case .requested = requestV2 else {
            return XCTFail("Expected explicit fixture review request for report.html V2 to enter Inbox.")
        }
        await store.refreshReviewInboxFromStore()

        // Open report.html -> must NOT mark read until exact didFinish!
        store.openDocument(reportID, userInitiated: true)
        await flushDocumentWork(store)

        XCTAssertEqual(store.presentationMode, .isolatedHTML)
        XCTAssertTrue(store.hasPendingViewReceipt)
        let beforeFinish = await reviewStore.documentState(for: reportID)
        XCTAssertEqual(beforeFinish?.status, .unread, "HTML report must stay unread before WKNavigation didFinish.")

        // Reject mismatched callbacks: wrong revision, nil revision, wrong file URL, non-file https URL, wrong docID.
        store.handleIsolatedHTMLNavigationDidFinish(url: reportURL, contentRevision: "stale-rev", for: reportID)
        store.handleIsolatedHTMLNavigationDidFinish(url: reportURL, contentRevision: nil, for: reportID)
        store.handleIsolatedHTMLNavigationDidFinish(url: otherURL, contentRevision: rev2, for: reportID)
        let spoofedHTTPS = try XCTUnwrap(URL(string: "https://evil.example" + reportURL.resolvingSymlinksInPath().path))
        store.handleIsolatedHTMLNavigationDidFinish(url: spoofedHTTPS, contentRevision: rev2, for: reportID)
        store.handleIsolatedHTMLNavigationDidFinish(url: reportURL, contentRevision: rev2, for: otherID)
        await flushDocumentWork(store)

        let afterRejected = await reviewStore.documentState(for: reportID)
        XCTAssertEqual(afterRejected?.status, .unread, "Mismatched or spoofed HTML callbacks must never mark read.")
        XCTAssertTrue(store.hasPendingViewReceipt)

        // Matching canonical file URL + revision + docID completes the read receipt!
        store.handleIsolatedHTMLNavigationDidFinish(url: reportURL, contentRevision: rev2, for: reportID)
        await flushDocumentWork(store)

        XCTAssertFalse(store.hasPendingViewReceipt)
        let afterValidFinish = await reviewStore.documentState(for: reportID)
        XCTAssertEqual(afterValidFinish?.status, .readPendingReview)
        XCTAssertEqual(afterValidFinish?.isCurrentRevisionRead, true)
        XCTAssertEqual(afterValidFinish?.isCurrentRevisionReviewed, false)
        let retainedHTML = await reviewStore.retainedLastReadSource(for: reportID)
        XCTAssertEqual(retainedHTML?.text, htmlV2)

        // Deferred HTML exact-revision replay: edit to V3, open + didFinish BEFORE watcher reconciles V3!
        let htmlV3 = "<!doctype html><html><body><h1>Report</h1><p>V3</p></body></html>"
        _ = try writeUTF8(htmlV3, to: "report.html", in: libRoot)
        let rev3 = DocumentRevisionHasher.sha256Hex(data: Data(htmlV3.utf8))
        store.openDocument(reportID, userInitiated: true)
        await flushDocumentWork(store)
        store.handleIsolatedHTMLNavigationDidFinish(url: reportURL, contentRevision: rev3, for: reportID)
        await flushDocumentWork(store)
        XCTAssertTrue(store.hasDeferredReadReceipt, "HTML didFinish before reconciliation must stash deferred read receipt.")

        let snap3 = try await scanSnapshot(for: library)
        let rec23 = LibraryReconciler.reconcile(previous: snap2, current: snap3)
        await store.applySuccessfulSnapshot(snap3, reconciliation: rec23, isInitialBaseline: false)

        XCTAssertFalse(store.hasDeferredReadReceipt)
        let stateV3 = await reviewStore.documentState(for: reportID)
        XCTAssertEqual(stateV3?.currentRevision, rev3)
        XCTAssertEqual(stateV3?.status, .readPendingReview)
        XCTAssertEqual(stateV3?.isPendingInInbox, true)
        XCTAssertEqual(stateV3?.isCurrentRevisionRead, true)
        XCTAssertEqual(stateV3?.isCurrentRevisionReviewed, false)
        let retainedV3 = await reviewStore.retainedLastReadSource(for: reportID)
        XCTAssertEqual(retainedV3?.text, htmlV3)

        // Oversized HTML (> 2 MiB) locks in forced source view and refuses toggling into WebKit.
        let oversizedHTML = "<!doctype html><html><body>" + String(repeating: "a", count: 2 * 1024 * 1024 + 32) + "</body></html>"
        _ = try writeUTF8(oversizedHTML, to: "huge.html", in: libRoot)
        let hugeID = DocumentID(libraryID: library.id, relativePath: "huge.html")
        store.openDocument(hugeID, userInitiated: true)
        await flushDocumentWork(store)

        XCTAssertEqual(store.presentationMode, .source(isForcedFallback: true))
        XCTAssertFalse(store.canToggleSourceView)
        XCTAssertFalse(store.toggleSourceView())
        XCTAssertFalse(store.setShowSourceView(false))
        XCTAssertEqual(store.presentationMode, .source(isForcedFallback: true))
    }

    func testIsolatedHTMLControllerIgnoresDidFinishAfterNavigationFailureAndDuplicateDidFinish() async throws {
        let workspace = try makeTempDirectory(prefix: "HTMLControllerPostFailure")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libRoot = workspace.appendingPathComponent("Lib", isDirectory: true)
        let ruleStoreDir = workspace.appendingPathComponent("Rules", isDirectory: true)
        try FileManager.default.createDirectory(at: libRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: ruleStoreDir, withIntermediateDirectories: true)

        let reportURL = try writeUTF8("<!doctype html><html><body><p>OK</p></body></html>", to: "report.html", in: libRoot)
        let ruleStore = try XCTUnwrap(WKContentRuleListStore(url: ruleStoreDir))
        let webView = WKWebView(
            frame: NSRect(x: 0, y: 0, width: 400, height: 300),
            configuration: HTMLIsolation.makeIsolatedWebViewConfiguration()
        )
        var submittedNavigation: WKNavigation?
        let controller = IsolatedHTMLPreviewController(
            ruleListIdentifier: "neonink-app-test-post-fail",
            ruleCompiler: HTMLIsolation.makeContentRuleCompiler(storeProvider: { ruleStore }),
            navigationLoadHandler: { view, url, root in
                submittedNavigation = view.loadFileURL(url, allowingReadAccessTo: root)
                return submittedNavigation
            }
        )

        var receipts: [(URL, String?)] = []
        let firstFinish = expectation(description: "First valid navigation finishes")
        controller.onDocumentNavigationDidFinish = { url, rev in
            receipts.append((url, rev))
            if receipts.count == 1 {
                firstFinish.fulfill()
            }
        }

        controller.attach(webView: webView)
        controller.load(documentURL: reportURL, libraryRootURL: libRoot, contentRevision: "rev-a")
        await fulfillment(of: [firstFinish], timeout: 5.0)
        XCTAssertEqual(receipts.count, 1)

        let first = try XCTUnwrap(submittedNavigation)
        controller.webView(webView, didFinish: first)
        XCTAssertEqual(receipts.count, 1, "Duplicate didFinish must not re-fire onDocumentNavigationDidFinish.")

        controller.load(documentURL: reportURL, libraryRootURL: libRoot, contentRevision: "rev-b")
        let reload = try XCTUnwrap(submittedNavigation)
        XCTAssertFalse(first === reload)
        controller.webView(webView, didFailProvisionalNavigation: reload, withError: URLError(.cancelled))
        XCTAssertEqual(controller.state, .failed(.loadFailed))
        controller.webView(webView, didFinish: reload)
        XCTAssertEqual(receipts.count, 1, "didFinish after navigation failure must never fire onDocumentNavigationDidFinish.")
    }

    // MARK: - Offline Library & Stale Persisted Inbox State

    func testOfflineRegisteredLibraryExcludedFromInboxRowsAndCountsDespiteStalePersistedState() async throws {
        let workspace = try makeTempDirectory(prefix: "OfflineInboxStaleState")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let rootOnline = workspace.appendingPathComponent("OnlineLib", isDirectory: true)
        let rootOffline = workspace.appendingPathComponent("OfflineLib", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: rootOnline, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: rootOffline, withIntermediateDirectories: true)

        let onlineText = "# Online Plan\n\nReady for review.\n"
        let offlineText = "# Offline Plan\n\nPersisted while library was mounted.\n"
        _ = try writeUTF8(onlineText, to: "online.md", in: rootOnline)
        _ = try writeUTF8(offlineText, to: "offline.md", in: rootOffline)

        let libOnline = LibraryRecord(displayName: "Online", rootPath: rootOnline.path)
        let libOffline = LibraryRecord(displayName: "Offline", rootPath: rootOffline.path)
        let onlineDocID = DocumentID(libraryID: libOnline.id, relativePath: "online.md")
        let offlineDocID = DocumentID(libraryID: libOffline.id, relativePath: "offline.md")

        let (store, _, reviewStore) = try makeStore(
            appSupportDir: appSupport,
            libraries: [libOnline, libOffline]
        )
        defer { store.shutdownMonitoring() }

        let snapOnline = try await scanSnapshot(for: libOnline)
        let snapOffline = try await scanSnapshot(for: libOffline)
        await store.applySuccessfulSnapshot(snapOnline, reconciliation: nil, isInitialBaseline: true)
        await store.applySuccessfulSnapshot(snapOffline, reconciliation: nil, isInitialBaseline: true)

        let onlineRev = DocumentRevisionHasher.sha256Hex(data: Data(onlineText.utf8))
        let offlineRev = DocumentRevisionHasher.sha256Hex(data: Data(offlineText.utf8))
        _ = try await reviewStore.applyReviewRequest(documentID: onlineDocID, expectedRevision: onlineRev)
        _ = try await reviewStore.applyReviewRequest(documentID: offlineDocID, expectedRevision: offlineRev)
        await store.refreshReviewInboxFromStore()

        XCTAssertEqual(Set(store.reviewInboxEntries.map(\.documentID)), [onlineDocID, offlineDocID])
        XCTAssertEqual(store.reviewInboxCounts.needsReview, 2)
        XCTAssertTrue(store.reviewBaselineEstablished)

        // Simulate stale persisted state (reviewStore still has offlineDocID as .present & baselined)
        // while AppStore knows libOffline is offline.
        store.offlineLibraryIDs.insert(libOffline.id)
        await store.refreshReviewInboxFromStore()

        let stillPersistedPresent = await reviewStore.documents(in: libOffline.id, filter: .allPresent)
        XCTAssertEqual(stillPersistedPresent.map(\.id), [offlineDocID], "Precondition: persisted store still holds stale .present row.")
        XCTAssertEqual(store.reviewInboxEntries.map(\.documentID), [onlineDocID])
        XCTAssertEqual(store.reviewInboxCounts.needsReview, 1)
        XCTAssertEqual(store.reviewInboxCounts.total, 1)
        XCTAssertTrue(store.reviewBaselineEstablished, "Remaining connected baselined library still satisfies baseline.")

        // When all registered libraries are offline, Inbox exposes zero rows/counts and baselineEstablished is false.
        store.offlineLibraryIDs.insert(libOnline.id)
        await store.refreshReviewInboxFromStore()

        XCTAssertTrue(store.reviewInboxEntries.isEmpty)
        XCTAssertEqual(store.reviewInboxCounts.needsReview, 0)
        XCTAssertEqual(store.reviewInboxCounts.total, 0)
        XCTAssertFalse(store.reviewBaselineEstablished)

        // Reconnecting libOffline restores its preserved persisted submission cleanly.
        await store.applySuccessfulSnapshot(snapOffline, reconciliation: nil, isInitialBaseline: false)

        XCTAssertFalse(store.offlineLibraryIDs.contains(libOffline.id))
        XCTAssertEqual(store.reviewInboxEntries.map(\.documentID), [offlineDocID])
        XCTAssertEqual(store.reviewInboxCounts.needsReview, 1)
        XCTAssertTrue(store.reviewBaselineEstablished)
    }

    func testDisconnectedEventExcludesOfflineLibraryFromInboxEvenWhenMarkDisconnectedPersistenceFails() async throws {
        let workspace = try makeTempDirectory(prefix: "OfflineDisconnectPersistFail")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let rootOnline = workspace.appendingPathComponent("OnlineLib", isDirectory: true)
        let rootOffline = workspace.appendingPathComponent("OfflineLib", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: rootOnline, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: rootOffline, withIntermediateDirectories: true)

        let onlineText = "# Online Plan\n\nConnected submission.\n"
        let offlineText = "# Disconnected Plan\n\nShould not leak if markLibraryDisconnected fails.\n"
        _ = try writeUTF8(onlineText, to: "online.md", in: rootOnline)
        _ = try writeUTF8(offlineText, to: "offline.md", in: rootOffline)

        let libOnline = LibraryRecord(displayName: "Online", rootPath: rootOnline.path)
        let libOffline = LibraryRecord(displayName: "Offline", rootPath: rootOffline.path)
        let onlineDocID = DocumentID(libraryID: libOnline.id, relativePath: "online.md")
        let offlineDocID = DocumentID(libraryID: libOffline.id, relativePath: "offline.md")

        let (store, persistence, reviewStore) = try makeStore(
            appSupportDir: appSupport,
            libraries: [libOnline, libOffline]
        )
        defer { store.shutdownMonitoring() }

        let snapOnline = try await scanSnapshot(for: libOnline)
        let snapOffline = try await scanSnapshot(for: libOffline)
        await store.applySuccessfulSnapshot(snapOnline, reconciliation: nil, isInitialBaseline: true)
        await store.applySuccessfulSnapshot(snapOffline, reconciliation: nil, isInitialBaseline: true)

        let onlineRev = DocumentRevisionHasher.sha256Hex(data: Data(onlineText.utf8))
        let offlineRev = DocumentRevisionHasher.sha256Hex(data: Data(offlineText.utf8))
        _ = try await reviewStore.applyReviewRequest(documentID: onlineDocID, expectedRevision: onlineRev)
        _ = try await reviewStore.applyReviewRequest(documentID: offlineDocID, expectedRevision: offlineRev)
        await store.refreshReviewInboxFromStore()
        XCTAssertEqual(store.reviewInboxCounts.needsReview, 2)

        // Start monitoring while reviewDir is writable so both libraries are actively monitored
        // before we lock persistence for the disconnect test.
        store.refreshReviewInbox()
        await store.refreshReviewInboxTask?.value
        XCTAssertEqual(store.reviewInboxCounts.needsReview, 2)
        XCTAssertNil(store.reviewStoreErrorMessage)

        // Lock the durable review directory so ReviewInboxStore.markLibraryDisconnected cannot persist,
        // then remove rootOffline and rescan libOffline so monitoring emits .unavailable.
        let reviewDir = persistence.reviewStorageDirectoryURL
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: reviewDir.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: reviewDir.path)
        }
        try FileManager.default.removeItem(at: rootOffline)

        _ = await store.changeMonitor.rescan(libraryID: libOffline.id, forceFullHash: true)

        let deadline = Date().addingTimeInterval(2.0)
        while Date() < deadline {
            if store.offlineLibraryIDs.contains(libOffline.id),
               store.reviewStoreErrorMessage?.contains("couldn’t remember that “\(libOffline.displayName)” is offline") == true,
               store.reviewInboxEntries.map(\.documentID) == [onlineDocID] {
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        }

        XCTAssertTrue(store.offlineLibraryIDs.contains(libOffline.id))
        XCTAssertTrue(
            store.reviewStoreErrorMessage?.contains("couldn’t remember that “\(libOffline.displayName)” is offline") == true,
            "Expected markLibraryDisconnected failure message, got \(String(describing: store.reviewStoreErrorMessage))"
        )
        let stalePersistedPresent = await reviewStore.documents(in: libOffline.id, filter: .allPresent)
        XCTAssertEqual(
            stalePersistedPresent.map(\.id),
            [offlineDocID],
            "Persisted review store should retain stale .present row after markLibraryDisconnected throws."
        )
        XCTAssertEqual(store.reviewInboxEntries.map(\.documentID), [onlineDocID])
        XCTAssertEqual(store.reviewInboxCounts.needsReview, 1)
        XCTAssertEqual(store.reviewInboxCounts.total, 1)

        // Even a subsequent manual refresh keeps the offline library excluded despite stale persisted state.
        await store.refreshReviewInboxFromStore()
        XCTAssertEqual(store.reviewInboxEntries.map(\.documentID), [onlineDocID])
        XCTAssertEqual(store.reviewInboxCounts.needsReview, 1)
    }

    func testInboxFilterCountsMatchTheirListsAndPendingStaysSeparate() {
        let library = UUID(), other = UUID()
        func entry(_ path: String, _ read: ReviewInboxReadState, _ review: ReviewInboxReviewState, in id: UUID) -> ReviewInboxRowItem {
            ReviewInboxRowItem(documentID: .init(libraryID: id, relativePath: path), title: "Label the contact sheets", libraryName: "Proofs",
                               target: .init(revision: path, revisionGeneration: 1, submittedGeneration: 1), readState: read, reviewState: review)
        }
        let reviewed = [entry("Print 1.md", .read, .reviewed, in: library), entry("Print 3.md", .unread, .reviewed, in: library)]
        let mixed = reviewed + [entry("a.md", .unread, .needsReview, in: library), entry("b.md", .read, .needsReview, in: library),
                                entry("c.md", .read, .needsReview, in: other)]
        for (entries, scope) in [(reviewed, nil), (mixed, nil), (mixed, library), (mixed, other)] as [([ReviewInboxRowItem], UUID?)] {
            let counts = ReviewInboxPresentation.counts(for: entries, scopeLibraryID: scope)
            for filter in ReviewInboxPresentationFilter.allCases {
                XCTAssertEqual(counts.count(for: filter),
                               ReviewInboxPresentation.filteredEntries(entries, filter: filter, scopeLibraryID: scope).count, "\(filter)")
            }
        }
        let done = ReviewInboxPresentation.counts(for: reviewed)
        XCTAssertEqual(ReviewInboxView.filterLabel(.reviewed, counts: done, zeroIsKnown: true), "Reviewed · 2")
        XCTAssertEqual(ReviewInboxView.filterLabel(.needsReview, counts: done, zeroIsKnown: true), "Needs Review · 0")
        XCTAssertEqual(ReviewInboxView.pendingSummary(done, zeroIsKnown: true), "No pending requests")
        XCTAssertEqual(ReviewInboxView.pendingSummary(ReviewInboxPresentation.counts(for: mixed), zeroIsKnown: false), "3 pending")
        // Requests may still be out of reach. Keep counts that match the list and leave out the zeros.
        XCTAssertEqual(ReviewInboxView.filterLabel(.reviewed, counts: done, zeroIsKnown: false), "Reviewed · 2")
        XCTAssertEqual(ReviewInboxView.filterLabel(.needsReview, counts: done, zeroIsKnown: false), "Needs Review")
        XCTAssertNil(ReviewInboxView.pendingSummary(done, zeroIsKnown: false))

        let online = SearchLibraryOption(id: library, displayName: "Proofs")
        let offline = SearchLibraryOption(id: other, displayName: "Studio", isOffline: true)
        func known(_ scope: FullTextSearchScope, libraries: [SearchLibraryOption], baseline: Bool = true, error: String? = nil) -> Bool {
            ReviewInboxView.zeroIsKnown(libraries: libraries, scope: scope, hasConnectedLibraries: true,
                                        baselineEstablished: baseline, errorMessage: error)
        }
        XCTAssertTrue(known(.allLibraries, libraries: [online]))
        XCTAssertTrue(known(.library(library), libraries: [online, offline]))
        XCTAssertFalse(known(.allLibraries, libraries: [online, offline]))
        XCTAssertFalse(known(.library(other), libraries: [online, offline]))
        XCTAssertFalse(known(.library(UUID()), libraries: [online, offline]))
        XCTAssertFalse(known(.allLibraries, libraries: [offline]))
        XCTAssertFalse(known(.allLibraries, libraries: [online], baseline: false))
        XCTAssertFalse(known(.allLibraries, libraries: [online], error: "Can’t read Inbox"))
    }

    func testReviewInboxOfflineScopeLabelsAndStatesDistinguishOfflineFromClearInbox() {
        let onlineID = UUID()
        let offlineID = UUID()
        let onlineLib = SearchLibraryOption(id: onlineID, displayName: "Notes", isOffline: false)
        let offlineLib = SearchLibraryOption(id: offlineID, displayName: "Archive", isOffline: true)

        XCTAssertEqual(ReviewInboxView.scopeOptionLabel(for: onlineLib), "Notes")
        XCTAssertEqual(ReviewInboxView.scopeOptionLabel(for: offlineLib), "Archive (Offline)")

        XCTAssertNil(ReviewInboxView.offlineState(libraries: [onlineLib], scope: .allLibraries))

        // Scoped to an offline library shows scoped offline state (not "Inbox is clear").
        XCTAssertEqual(
            ReviewInboxView.offlineState(libraries: [onlineLib, offlineLib], scope: .library(offlineID)),
            .scopedLibraryOffline(libraryID: offlineID, libraryName: "Archive", hasOtherConnectedLibraries: true)
        )

        XCTAssertNil(
            ReviewInboxView.offlineState(libraries: [onlineLib, offlineLib], scope: .library(onlineID))
        )

        // All Libraries with mixed online + offline keeps the list. OfflineRecoveryTests covers its notice.
        XCTAssertNil(
            ReviewInboxView.offlineState(libraries: [onlineLib, offlineLib], scope: .allLibraries)
        )

        XCTAssertEqual(
            ReviewInboxView.offlineState(libraries: [offlineLib], scope: .allLibraries),
            .allLibrariesOffline(singleLibraryID: offlineID, singleLibraryName: "Archive")
        )

        let secondOffline = SearchLibraryOption(id: UUID(), displayName: "Specs", isOffline: true)
        XCTAssertEqual(
            ReviewInboxView.offlineState(libraries: [offlineLib, secondOffline], scope: .allLibraries),
            .allLibrariesOffline(singleLibraryID: nil, singleLibraryName: nil)
        )
    }
}
