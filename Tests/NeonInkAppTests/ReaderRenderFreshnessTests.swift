import AppKit
import Foundation
@testable import NeonInk
import NeonInkCore
@testable import NeonInkRendering
import XCTest

@MainActor
final class ReaderRenderFreshnessTests: XCTestCase, DocumentReviewStoreTestSupport, BoolWaitUntilTestSupport {
    // MARK: - Helpers

    private func makeReaderView(
        for store: AppStore,
        loaded: LoadedDocument,
        isSourceMode: Bool = false,
        useRawStoreRender: Bool = false,
        folds: Bool = false
    ) -> SelectableReaderView {
        let renderedDocument: RenderedMarkdownDocument? = if isSourceMode {
            nil
        } else if useRawStoreRender {
            store.renderedDocument
        } else {
            store.currentRenderedDocument(for: loaded)
        }
        return SelectableReaderView(
            documentID: loaded.id,
            documentURL: loaded.fileURL,
            renderedDocument: renderedDocument,
            renderedDocumentBinding: isSourceMode ? nil : store.renderedDocumentBinding,
            sourceText: loaded.sourceText,
            sourceRevision: loaded.contentRevision,
            documentFormat: loaded.format,
            isSourceMode: isSourceMode,
            themeSnapshot: store.activeThemeSnapshot,
            foldState: folds ? store.folds : nil,
            findMatches: store.find.matches,
            activeFindMatchIndex: store.find.currentIndex,
            findRevision: store.find.revision,
            scrollTarget: store.pendingScrollTarget,
            scrollRequestRevision: store.scrollRequestRevision,
            passageSelectionController: store.passageSelection,
            onContentWidthChange: { _ in },
            onReadingPositionChange: { _, _ in },
            onJump: { offset, lineY in
                guard let renderedDocument else { return }
                store.readerDidJump(to: offset, lineY: lineY, in: renderedDocument)
            },
            onLinkTap: { _ in }
        )
    }

    func testRemovedLibraryCannotReturnThroughPendingRenderLateScanOrInboxRefresh() async throws {
        let root = try makeTempDirectory(prefix: "ReaderRemoval")
        defer { try? FileManager.default.removeItem(at: root) }
        let docs = root.appendingPathComponent("Docs", isDirectory: true)
        let support = root.appendingPathComponent("Support", isDirectory: true)
        try writeUTF8("# Before", to: "Note.md", in: docs)
        let library = LibraryRecord(displayName: "Docs", rootPath: docs.path)
        let id = DocumentID(libraryID: library.id, relativePath: "Note.md")
        let (store, review) = try makeStore(appSupportDir: support, libraries: [library])
        defer { store.shutdownMonitoring() }
        let baseline = try await reconcileLibrary(library, into: store)
        try writeUTF8("# After", to: "Note.md", in: docs)
        let changed = try await reconcileLibrary(library, into: store, previousSnapshot: baseline)
        let revision = try XCTUnwrap(changed.documents[id]?.revision)
        _ = try await review.applyReviewRequest(documentID: id, expectedRevision: revision)
        await store.refreshReviewInboxFromStore()
        XCTAssertTrue(store.reviewInboxEntries.contains { $0.documentID == id })
        store.openDocument(id, recordHistory: false, userInitiated: false)
        await flushDocumentWork(store)
        XCTAssertEqual(store.renderedDocumentBinding?.documentID, id)

        store.reRenderPreservingAnchor()
        let pending = try XCTUnwrap(store.renderTask)
        store.removeLibrary(id: library.id)
        await pending.value
        await store.applySuccessfulSnapshot(changed, reconciliation: nil, isInitialBaseline: false)
        await store.refreshReviewInboxFromStore()

        XCTAssertNil(store.currentDocumentID)
        XCTAssertNil(store.loadedDocument)
        XCTAssertNil(store.renderedDocumentBinding)
        XCTAssertFalse(store.isRenderingDocument)
        XCTAssertNil(store.documentsByLibrary[library.id])
        XCTAssertTrue(store.reviewInboxEntries.isEmpty)
    }

    /// The caller owns `root`, so its folder outlives the search tasks.
    private func openFind(in root: URL, markdown: String) async throws -> AppStore {
        let docs = root.appendingPathComponent("Docs")
        try writeUTF8(markdown, to: "find.md", in: docs)
        let library = LibraryRecord(displayName: "Docs", rootPath: docs.path)
        let (store, _) = try makeStore(appSupportDir: root, libraries: [library])
        _ = try await reconcileLibrary(library, into: store)
        store.openDocument(DocumentID(libraryID: library.id, relativePath: "find.md"), recordHistory: false, userInitiated: false)
        await flushDocumentWork(store)
        store.openFind()
        return store
    }

    /// Leaves the store between a loaded revision and its render, as a reload does.
    private func beginReload(_ id: DocumentID, to text: String, in library: LibraryRecord, store: AppStore) throws -> LoadedDocument {
        _ = try writeUTF8(text, to: id.relativePath, in: library.rootURL)
        let loaded = try DocumentLoader.load(documentID: id, in: library)
        store.loadedDocument = loaded
        store.currentDocumentRevision = loaded.contentRevision
        store.isRenderingDocument = true
        return loaded
    }

    func testLargeFindSupersessionNavigationAndClose() async throws {
        let root = try makeTempDirectory(prefix: "ReaderFind")
        defer { try? FileManager.default.removeItem(at: root) }
        let markdown = "# Café\n\n" + String(repeating: "ordinary text ", count: 5000) + "cafe CAFÉ"
        let store = try await openFind(in: root, markdown: markdown)
        store.find.updateQuery("ordinary")
        let obsolete = try XCTUnwrap(store.find.task)
        store.find.updateQuery("cafe")
        XCTAssertTrue(obsolete.isCancelled)
        XCTAssertTrue(store.find.matches.isEmpty)
        XCTAssertTrue(store.find.canNavigate)
        store.pendingScrollTarget = .characterOffset(24)
        store.scrollRequestRevision += 1
        store.find.previous()
        await store.find.task?.value
        await obsolete.value
        XCTAssertEqual(store.find.matches.count, 3)
        XCTAssertEqual(store.find.currentIndex, 2)
        XCTAssertEqual(store.pendingScrollTarget, .range(try XCTUnwrap(store.find.matches.last)))
        let revision = store.find.revision
        store.find.next()
        XCTAssertEqual(store.find.revision, revision)
        XCTAssertEqual(store.find.currentIndex, 0)
        XCTAssertEqual(store.pendingScrollTarget, .range(try XCTUnwrap(store.find.matches.first)))

        store.find.previous()
        store.reRenderPreservingAnchor(contentWidth: 461)
        await store.renderTask?.value
        XCTAssertEqual(store.find.revision, revision)
        XCTAssertEqual(store.find.currentIndex, 2)

        store.find.toggleCaseSensitive()
        store.pendingScrollTarget = .characterOffset(42)
        store.scrollRequestRevision += 1
        await store.find.task?.value
        XCTAssertEqual(store.find.matches.count, 1)
        XCTAssertEqual(store.pendingScrollTarget, .characterOffset(42))

        store.find.updateQuery("# Café")
        let formatted = try XCTUnwrap(store.find.task)
        XCTAssertTrue(store.setShowSourceView(true))
        await store.find.task?.value
        await formatted.value
        XCTAssertTrue(formatted.isCancelled)
        XCTAssertEqual(store.find.matches, [NSRange(location: 0, length: 6)])

        store.find.updateQuery("ordinary")
        let closing = try XCTUnwrap(store.find.task)
        store.find.close()
        await closing.value
        XCTAssertTrue(closing.isCancelled)
        XCTAssertFalse(store.find.canNavigate)
        XCTAssertNil(store.pendingScrollTarget)

        store.openFind()
        let replaced = try XCTUnwrap(store.find.task)
        store.loadedDocument = nil
        await replaced.value
        XCTAssertTrue(replaced.isCancelled)
        XCTAssertFalse(store.find.canNavigate)
    }

    func testPendingFindAcrossPassiveReflowRespectsLatestNavigation() async throws {
        let root = try makeTempDirectory(prefix: "ReaderFindReflow")
        defer { try? FileManager.default.removeItem(at: root) }
        let markdown = "start needle " + String(repeating: "ordinary text ", count: 5000) + "needle"
        let store = try await openFind(in: root, markdown: markdown)

        for superseded in [false, true] {
            let gate = AsyncStream<Void>.makeStream()
            store.find.runSearch = { search in
                for await _ in gate.stream {}
                return await search.backgroundMatches()
            }
            store.find.updateQuery("needle")
            let pending = try XCTUnwrap(store.find.task)
            store.pendingScrollTarget = .characterOffset(42)
            store.scrollRequestRevision += 1
            store.find.next()
            store.reRenderPreservingAnchor(contentWidth: superseded ? 560 : 460)
            if superseded {
                store.pendingScrollTarget = .characterOffset(73)
                store.scrollRequestRevision += 1
            }
            let revision = store.scrollRequestRevision
            await store.renderTask?.value
            XCTAssertGreaterThan(store.scrollRequestRevision, revision)
            XCTAssertFalse(pending.isCancelled)
            gate.continuation.finish()
            await pending.value
            XCTAssertEqual(store.find.currentIndex, 1)
            let last = try XCTUnwrap(store.find.matches.last)
            XCTAssertEqual(store.pendingScrollTarget, superseded ? .characterOffset(73) : .range(last))
        }

        store.find.updateQuery("missing")
        try await XCTUnwrap(store.find.task).value
        XCTAssertTrue(store.find.matches.isEmpty)
        XCTAssertTrue(store.find.hasSearchState)
        store.find.runSearch = { _ in
            XCTFail("A passive reflow must reuse an empty result set")
            return []
        }
        let revision = store.scrollRequestRevision
        store.reRenderPreservingAnchor(contentWidth: 490)
        try await XCTUnwrap(store.renderTask).value
        XCTAssertGreaterThan(store.scrollRequestRevision, revision, "The narrower page never rendered")
        XCTAssertNil(store.find.task)
        XCTAssertTrue(store.find.hasSearchState)
        XCTAssertTrue(store.find.matches.isEmpty)
    }

    func testFindUsesUTF16AndNonOverlappingRanges() {
        let search = ReaderFind(text: "🍐aaaaa", query: "aa", caseSensitive: false)
        XCTAssertEqual(search.matches(), [NSRange(location: 2, length: 2), NSRange(location: 4, length: 2)])
    }

    // MARK: - 1. Mid-Render Stale Selection & Annotation Guard

    func testChangesJumpWaitsForMatchingRenderAndYieldsToLaterNavigation() async throws {
        for scenario in ["first", "reload", "superseded"] {
            let root = try makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            let folder = root.appendingPathComponent("Docs")
            let library = LibraryRecord(displayName: "Docs", rootPath: folder.path)
            let id = DocumentID(libraryID: library.id, relativePath: "Notes.md")
            try writeUTF8("# Old\n\nShort.\n", to: id.relativePath, in: folder)
            let (store, _) = try makeStore(appSupportDir: root.appendingPathComponent("Support"), libraries: [library])
            defer { store.shutdownMonitoring() }
            store.currentDocumentID = id
            if scenario != "first" {
                store.loadedDocument = try DocumentLoader.load(documentID: id, in: library)
                store.reRenderPreservingAnchor()
                await store.renderTask?.value
                XCTAssertNotNil(store.renderedDocument)
            }
            let text = "# Opening\n\n" + String(repeating: "More words. ", count: 30) + "\n\n## Next\n\nJump here.\n"
            try writeUTF8(text, to: id.relativePath, in: folder)
            let loaded = try DocumentLoader.load(documentID: id, in: library)
            store.loadedDocument = loaded
            store.currentDocumentRevision = loaded.contentRevision
            store.reRenderPreservingAnchor()
            XCTAssertNil(store.currentRenderedDocument(for: loaded))
            let offset = (text as NSString).range(of: "Jump here").location
            store.jumpFromChangesView(lineNumber: 7, utf16Offset: offset, comparedText: text)
            if scenario == "superseded" {
                store.pendingScrollTarget = .characterOffset(5)
                store.scrollRequestRevision += 1
            }
            await store.renderTask?.value
            let rendered = try XCTUnwrap(store.currentRenderedDocument(for: loaded))
            if scenario == "superseded" {
                XCTAssertEqual(store.pendingScrollTarget, .characterOffset(5))
            } else {
                let target = store.pendingScrollTarget
                store.jumpFromChangesView(lineNumber: 7, utf16Offset: offset, comparedText: text)
                XCTAssertEqual(target, store.pendingScrollTarget)
                guard case .characterOffset(let position) = target else { return XCTFail("Missing jump") }
                XCTAssertGreaterThan(position, try XCTUnwrap(rendered.heading(forSlug: "next")).range.location)
            }
        }
    }

    func testMidRenderReloadRejectsStaleSelectionAndAnnotationAsNewRevision() async throws {
        let tempRoot = try makeTempDirectory(prefix: "ReaderFreshnessAnnotation")
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let libraryDir = tempRoot.appendingPathComponent("Docs", isDirectory: true)
        let appSupportDir = tempRoot.appendingPathComponent("AppSupport", isDirectory: true)

        let v1 = """
        # Rollout Plan

        Legacy v1 canary checklist paragraph.
        """
        let v2 = """
        # Rollout Plan

        Updated v2 automated rollback verification paragraph.
        """
        _ = try writeUTF8(v1, to: "plan.md", in: libraryDir)

        let library = LibraryRecord(displayName: "Docs", rootPath: libraryDir.path)
        let docID = DocumentID(libraryID: library.id, relativePath: "plan.md")
        let (store, _) = try makeStore(appSupportDir: appSupportDir, libraries: [library])
        let snapshotV1 = try await reconcileLibrary(library, into: store)

        store.selectedInspectorTab = .review
        store.showOutline = true
        store.openDocument(docID, recordHistory: false, userInitiated: false)
        await flushDocumentWork(store)

        let loadedV1 = try XCTUnwrap(store.loadedDocument)
        let renderedV1 = try XCTUnwrap(store.currentRenderedDocument(for: loadedV1))
        XCTAssertEqual(store.renderedDocumentBinding?.documentID, docID)
        XCTAssertEqual(store.renderedDocumentBinding?.contentRevision, loadedV1.contentRevision)

        let initialView = makeReaderView(for: store, loaded: loadedV1)
        let coordinator = initialView.makeCoordinator()
        let scrollView = coordinator.makeScrollView()
        scrollView.frame = NSRect(x: 0, y: 0, width: 720, height: 320)
        coordinator.applyViewUpdate(initialView)
        let textView = try XCTUnwrap(coordinator.textView)
        defer { withExtendedLifetime((coordinator, scrollView)) {} }

        let controller = store.documentReview
        await controller.refresh()
        await controller.waitForPendingTasks()

        let v1NS = renderedV1.attributedString.string as NSString
        let v1Range = v1NS.range(of: "Legacy v1 canary checklist paragraph.")
        XCTAssertNotEqual(v1Range.location, NSNotFound)
        textView.setSelectedRange(v1Range)

        let docV1 = try XCTUnwrap(controller.state.document)
        let staleSelV1 = try XCTUnwrap(controller.state.activeSelectionForCurrentDocument)
        XCTAssertTrue(store.passageSelection.isReady)

        // Reload disk to v2 and enter the mid-render window: loadedDocument is v2 while renderedDocument is still v1.
        let loadedV2 = try beginReload(docID, to: v2, in: library, store: store)
        XCTAssertNotEqual(loadedV2.contentRevision, loadedV1.contentRevision)
        _ = try await reconcileLibrary(library, into: store, previousSnapshot: snapshotV1)

        XCTAssertNil(store.currentRenderedDocument(for: loadedV2))

        // Even if a caller feeds raw store.renderedDocument (v1) alongside store.renderedDocumentBinding (v1)
        // and loadedV2's revision, SelectableReaderView must reject the stale render and stay preparing.
        let midRenderRawView = makeReaderView(for: store, loaded: loadedV2, useRawStoreRender: true)
        XCTAssertNil(midRenderRawView.effectiveRenderedDocument)
        coordinator.applyViewUpdate(midRenderRawView)

        XCTAssertEqual(textView.textStorage?.string, "")
        XCTAssertFalse(store.passageSelection.isReady)
        XCTAssertFalse(store.passageSelection.hasActionableSelection)
        XCTAssertNil(controller.state.currentSelection)

        let midRenderCapture = await store.passageSelection.capturePassageSnapshot()
        guard case .failure(.surfaceNotReady) = midRenderCapture else {
            return XCTFail("Expected surfaceNotReady during mid-render reload, got \(midRenderCapture)")
        }

        // Refreshing review controller during mid-render (and even if isRenderingDocument drops transiently)
        // must not accept v1 text or allow annotating stale v1 as v2.
        await controller.refresh()
        XCTAssertNil(controller.state.currentSelection)

        store.isRenderingDocument = false
        XCTAssertNil(store.currentRenderedDocument(for: loadedV2))
        await controller.refresh()
        XCTAssertNil(controller.state.currentSelection)

        let docV2MidRender = try XCTUnwrap(controller.state.document)
        XCTAssertEqual(docV2MidRender.availability, .available)
        XCTAssertEqual(docV2MidRender.version.currentRevision.revision, loadedV2.contentRevision)

        let staleCreateOp = UUID()
        controller.send(
            .createAnnotation(
                ReviewCreateAnnotationRequest(
                    operationID: staleCreateOp,
                    documentID: docV1.documentID,
                    revision: docV2MidRender.version.currentRevision,
                    selectionID: staleSelV1.selectionID,
                    audience: .privateNote,
                    body: "Must not attach v1 text to v2"
                )
            )
        )
        await controller.waitForPendingTasks()

        XCTAssertFalse(controller.state.operations.isCompleted(staleCreateOp))
        let notesMidRender = try await store.privateNoteStore.notes(for: docID)
        XCTAssertTrue(notesMidRender.isEmpty, "Stale v1 selection must never persist an annotation on v2.")

        // Finish rendering v2 and apply the fresh view update.
        store.reRenderPreservingAnchor()
        await store.renderTask?.value
        await controller.waitForPendingTasks()

        let renderedV2 = try XCTUnwrap(store.currentRenderedDocument(for: loadedV2))
        XCTAssertEqual(store.renderedDocumentBinding?.contentRevision, loadedV2.contentRevision)
        XCTAssertTrue(renderedV2.attributedString !== renderedV1.attributedString)

        let freshV2View = makeReaderView(for: store, loaded: loadedV2)
        coordinator.applyViewUpdate(freshV2View)
        await controller.refresh()
        await controller.waitForPendingTasks()

        XCTAssertTrue(store.passageSelection.isReady)
        let v2NS = renderedV2.attributedString.string as NSString
        let v2Range = v2NS.range(of: "Updated v2 automated rollback verification paragraph.")
        XCTAssertNotEqual(v2Range.location, NSNotFound)
        textView.setSelectedRange(v2Range)

        let docV2 = try XCTUnwrap(controller.state.document)
        let freshSelV2 = try XCTUnwrap(controller.state.activeSelectionForCurrentDocument)
        let validCreateOp = UUID()
        controller.send(
            .createAnnotation(
                ReviewCreateAnnotationRequest(
                    operationID: validCreateOp,
                    documentID: docV2.documentID,
                    revision: docV2.version.currentRevision,
                    selectionID: freshSelV2.selectionID,
                    audience: .privateNote,
                    body: "Anchored on fresh v2 render"
                )
            )
        )
        await controller.waitForPendingTasks()

        XCTAssertTrue(controller.state.operations.isCompleted(validCreateOp))
        let notesAfterV2 = try await store.privateNoteStore.notes(for: docID)
        XCTAssertEqual(notesAfterV2.count, 1)
        XCTAssertEqual(notesAfterV2.first?.anchor.anchoredRevision, loadedV2.contentRevision)
        XCTAssertEqual(notesAfterV2.first?.anchor.quote, "Updated v2 automated rollback verification paragraph.")
    }

    // MARK: - 2. Delayed Post-Save Jump Lands on Correct Revision

    func testMidRenderReloadDefersPostSaveParagraphJumpUntilNewRevisionRenderCompletes() async throws {
        let tempRoot = try makeTempDirectory(prefix: "ReaderFreshnessJump")
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let libraryDir = tempRoot.appendingPathComponent("Docs", isDirectory: true)
        let appSupportDir = tempRoot.appendingPathComponent("AppSupport", isDirectory: true)

        let v1 = """
        # Service Migration

        ## Overview

        Initial v1 summary before rollback steps were written.
        """
        let v2 = """
        # Service Migration

        ## Overview

        Initial v1 summary before rollback steps were written.

        ## Rollback

        Drain canary traffic first and restore snapshot alpha-42 before reopening writes.
        """
        _ = try writeUTF8(v1, to: "migration.md", in: libraryDir)

        let library = LibraryRecord(displayName: "Docs", rootPath: libraryDir.path)
        let docID = DocumentID(libraryID: library.id, relativePath: "migration.md")
        let (store, _) = try makeStore(appSupportDir: appSupportDir, libraries: [library])
        _ = try await reconcileLibrary(library, into: store)

        store.openDocument(docID, recordHistory: false, userInitiated: false)
        await flushDocumentWork(store)

        let loadedV1 = try XCTUnwrap(store.loadedDocument)
        let v1View = makeReaderView(for: store, loaded: loadedV1)
        let coordinator = v1View.makeCoordinator()
        let scrollView = coordinator.makeScrollView()
        scrollView.frame = NSRect(x: 0, y: 0, width: 720, height: 320)
        coordinator.applyViewUpdate(v1View)
        defer { withExtendedLifetime((coordinator, scrollView)) {} }
        XCTAssertTrue(store.passageSelection.isReady)

        // Write v2 and simulate post-save reload entering mid-render before v2 render finishes.
        let loadedV2 = try beginReload(docID, to: v2, in: library, store: store)

        let targetNeedle = "restore snapshot alpha-42"
        let utf16Offset = (v2 as NSString).range(of: targetNeedle).location
        XCTAssertNotEqual(utf16Offset, NSNotFound)
        let jumpTarget = PassageParagraphJumpTarget(sourceText: v2, sourceUTF16Offset: utf16Offset)

        store.passageSelection.scheduleJumpToRenderedParagraph(
            jumpTarget,
            expectedRevision: loadedV2.contentRevision,
            expectedDocumentURL: loadedV2.fileURL
        )

        // Apply mid-render view update (loadedV2 with stale v1 renderedDocument still on store).
        let midRenderView = makeReaderView(for: store, loaded: loadedV2, useRawStoreRender: true)
        coordinator.applyViewUpdate(midRenderView)

        await Task.yield()
        await Task.yield()
        XCTAssertFalse(store.passageSelection.isReady)
        XCTAssertNil(
            store.passageSelection.lastNavigationResult,
            "Mid-render stale v1 view must not consume pending v2 paragraph jump."
        )

        // Now finish rendering v2 and apply the fresh view update: deferred jump executes on v2.
        store.reRenderPreservingAnchor()
        await store.renderTask?.value

        let renderedV2 = try XCTUnwrap(store.currentRenderedDocument(for: loadedV2))
        let readyV2View = makeReaderView(for: store, loaded: loadedV2)
        coordinator.applyViewUpdate(readyV2View)

        let jumped = await waitUntil { store.passageSelection.lastNavigationResult != nil }
        XCTAssertTrue(jumped, "Deferred post-save jump must execute once v2 render completes.")

        let navResult = try XCTUnwrap(store.passageSelection.lastNavigationResult)
        XCTAssertEqual(navResult.surface, .renderedMarkdown)
        let landedText = (renderedV2.attributedString.string as NSString).substring(with: navResult.resolvedRange)
        XCTAssertTrue(landedText.contains(targetNeedle))
        XCTAssertEqual(store.passageSelection.transientHighlight?.utf16Range, navResult.resolvedRange)
    }

    /// Return to Read queues a jump, which waits for a render or a reload. Whatever
    /// the reader is asked to show after that must win.
    func testNavigationSupersedesAQueuedParagraphJump() async throws {
        enum Navigation { case none, openFindRefreshes, find, findNext, noteLink, searchResult, headingWhileFoldsLoad }
        let section = { (name: String) in "## \(name)\n\n" + (1...60).map { "\(name) line \($0)." }.joined(separator: "\n\n") }
        let source = "# Queue\n\n" + ["One", "Two", "Three", "Four"].map(section).joined(separator: "\n\n") + "\n"
        for navigation in [Navigation.none, .openFindRefreshes, .find, .findNext, .noteLink, .searchResult, .headingWhileFoldsLoad] {
            let root = try makeTempDirectory(prefix: "ReaderQueuedJump")
            defer { try? FileManager.default.removeItem(at: root) }
            let docs = root.appendingPathComponent("Docs", isDirectory: true)
            _ = try writeUTF8(source, to: "queue.md", in: docs)
            let library = LibraryRecord(displayName: "Docs", rootPath: docs.path)
            let id = DocumentID(libraryID: library.id, relativePath: "queue.md")
            let (store, _) = try makeStore(appSupportDir: root.appendingPathComponent("Support", isDirectory: true), libraries: [library])
            defer { store.shutdownMonitoring() }
            _ = try await reconcileLibrary(library, into: store)
            store.openDocument(id, navigation: NavigationEntry(documentID: id, anchor: nil, mode: .read))
            await flushDocumentWork(store)
            XCTAssertFalse(store.sourceEditor.isEditing)
            let loaded = try XCTUnwrap(store.loadedDocument)
            await store.folds.pending?.value
            // The first region is the whole note. The second is section One.
            try store.folds.toggle(XCTUnwrap(store.folds.model?.regions.dropFirst().first).id)
            let saved = store.folds.closed
            XCTAssertEqual(saved.count, 1)

            let four = try XCTUnwrap(store.renderedDocument?.heading(forSlug: "four")).outline

            if navigation == .openFindRefreshes || navigation == .findNext {
                store.openFind()
                store.find.updateQuery("line 40.")
            }

            // No reader is ready yet, so the jump waits.
            store.passageSelection.scheduleJumpToRenderedParagraph(
                PassageParagraphJumpTarget(sourceText: source, sourceUTF16Offset: (source as NSString).range(of: "Two line 30.").location),
                expectedRevision: loaded.contentRevision, expectedDocumentURL: loaded.fileURL
            )
            switch navigation {
            case .noteLink:
                try await store.openNoteLink(XCTUnwrap(store.noteLink(for: id, heading: four)))
                await flushDocumentWork(store)
            case .searchResult:
                // A search result opens the same note at its matched heading.
                store.openDocument(id, targetSlug: "four", keepMiddlePane: true)
                await flushDocumentWork(store)
            case .openFindRefreshes:
                // Find repeats its search after a render. The reader didn't ask to move.
                store.find.clearMatches()
                store.reRenderPreservingAnchor()
                await store.renderTask?.value
                XCTAssertFalse(store.find.matches.isEmpty)
            case .find:
                store.openFind()
                store.find.updateQuery("Four line 40.")
            case .findNext:
                store.find.next()
            case .none, .headingWhileFoldsLoad: break
            }

            // Mount while the saved fold is still loading.
            store.folds.update(id, source: source, dialect: loaded.dialect, editing: true)
            XCTAssertNil(store.folds.model)
            let current = try XCTUnwrap(store.loadedDocument)
            let coordinator = makeReaderView(for: store, loaded: current, folds: true).makeCoordinator()
            let scroll = coordinator.makeScrollView()
            scroll.frame = NSRect(x: 0, y: 0, width: 720, height: 320)
            func update() { coordinator.applyRepresentableUpdate(makeReaderView(for: store, loaded: current, folds: true)) }
            func settle() async { for _ in 0..<3 { await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } } } }
            update()
            if navigation == .headingWhileFoldsLoad {
                // The jump is queued but hasn't run. SwiftUI delivers the heading first.
                store.jumpToHeading(four)
                update()
            }
            await settle()
            await store.folds.pending?.value
            update()
            await settle()

            let text = try XCTUnwrap(coordinator.textView)
            let layout = try XCTUnwrap(coordinator.layoutManager)
            let keepsJump = navigation == .none || navigation == .openFindRefreshes
            let expected = switch navigation {
            case .none, .openFindRefreshes: "Two line 30."
            case .find: "Four line 40."
            case .findNext: "Two line 40."
            case .noteLink, .searchResult, .headingWhileFoldsLoad: "Four"
            }
            let offset = (text.string as NSString).range(of: expected).location
            XCTAssertNotEqual(offset, NSNotFound)
            let line = layout.lineFragmentRect(forGlyphAt: layout.glyphIndexForCharacter(at: offset), effectiveRange: nil)
            let y = line.minY + text.textContainerOrigin.y - text.visibleRect.minY
            XCTAssertEqual(y, expected == "Four" ? 16 : 64, accuracy: 2, "\(navigation)")
            XCTAssertEqual(store.passageSelection.lastNavigationResult != nil, keepsJump, "\(navigation)")
            XCTAssertEqual(store.folds.closed, saved)
        }
    }

    // MARK: - 3. Same-Revision Reflow Preserves Selection, Highlights & Generation

    func testSameRevisionReflowPreservesSelectionHighlightsAndGeneration() async throws {
        let tempRoot = try makeTempDirectory(prefix: "ReaderFreshnessReflow")
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let libraryDir = tempRoot.appendingPathComponent("Docs", isDirectory: true)
        let appSupportDir = tempRoot.appendingPathComponent("AppSupport", isDirectory: true)

        let markdown = """
        # Reflow Check

        Preserve this selected passage across theme and width reflows.
        """
        _ = try writeUTF8(markdown, to: "reflow.md", in: libraryDir)

        let library = LibraryRecord(displayName: "Docs", rootPath: libraryDir.path)
        let docID = DocumentID(libraryID: library.id, relativePath: "reflow.md")
        let (store, _) = try makeStore(appSupportDir: appSupportDir, libraries: [library])
        _ = try await reconcileLibrary(library, into: store)

        // Start light on every Mac, so the change to dark below is real.
        store.themes.systemColorScheme = .light
        store.openDocument(docID, recordHistory: false, userInitiated: false)
        await flushDocumentWork(store)

        let loaded = try XCTUnwrap(store.loadedDocument)
        let renderedLight = try XCTUnwrap(store.currentRenderedDocument(for: loaded))

        let lightView = makeReaderView(for: store, loaded: loaded)
        let coordinator = lightView.makeCoordinator()
        let scrollView = coordinator.makeScrollView()
        scrollView.frame = NSRect(x: 0, y: 0, width: 720, height: 320)
        coordinator.applyViewUpdate(lightView)
        let textView = try XCTUnwrap(coordinator.textView)
        defer { withExtendedLifetime((coordinator, scrollView)) {} }

        let targetRange = (renderedLight.attributedString.string as NSString).range(of: "selected passage")
        XCTAssertNotEqual(targetRange.location, NSNotFound)
        let noteAnchor = try XCTUnwrap(
            TextQuoteAnchor.capture(
                in: renderedLight.attributedString.string,
                range: targetRange,
                surface: .renderedMarkdown,
                revision: loaded.contentRevision
            )
        )
        let seededNote = try await store.privateNoteStore.createNote(
            documentID: docID,
            anchor: noteAnchor,
            body: "Preserve across reflow"
        )
        await store.documentReview.refresh()
        await store.documentReview.waitForPendingTasks()

        let expectedHighlightID = "private:\(seededNote.id.uuidString)"
        XCTAssertEqual(store.passageSelection.persistentHighlights.count, 1)
        XCTAssertEqual(store.passageSelection.persistentHighlights.first?.id, expectedHighlightID)
        XCTAssertEqual(store.passageSelection.persistentHighlights.first?.utf16Range, targetRange)
        textView.setSelectedRange(targetRange)

        let generationBeforeReflow = store.passageSelection.documentGeneration
        XCTAssertTrue(store.passageSelection.hasActionableSelection)

        // While a same-revision reflow is in flight, currentRenderedDocument(for:) stays fresh (non-nil).
        store.isRenderingDocument = true
        XCTAssertNotNil(store.currentRenderedDocument(for: loaded))
        let midReflowView = makeReaderView(for: store, loaded: loaded)
        coordinator.applyViewUpdate(midReflowView)
        XCTAssertEqual(store.passageSelection.documentGeneration, generationBeforeReflow)
        XCTAssertTrue(store.passageSelection.hasActionableSelection)

        // Complete same-revision theme reflow and apply updated renderedDocument.
        store.themes.systemColorScheme = .dark
        store.reRenderPreservingAnchor()
        await store.renderTask?.value
        await store.documentReview.waitForPendingTasks()

        let renderedDark = try XCTUnwrap(store.currentRenderedDocument(for: loaded))
        XCTAssertTrue(renderedDark.attributedString !== renderedLight.attributedString)
        XCTAssertEqual(store.renderedDocumentBinding?.contentRevision, loaded.contentRevision)

        let darkView = makeReaderView(for: store, loaded: loaded)
        XCTAssertNotEqual(darkView.themeSnapshot, lightView.themeSnapshot)
        coordinator.applyViewUpdate(darkView)
        await store.documentReview.waitForPendingTasks()

        XCTAssertEqual(store.passageSelection.documentGeneration, generationBeforeReflow)
        XCTAssertTrue(store.passageSelection.hasActionableSelection)
        XCTAssertEqual(textView.selectedRange(), targetRange)
        XCTAssertEqual(store.passageSelection.persistentHighlights.count, 1)
        XCTAssertEqual(store.passageSelection.persistentHighlights.first?.id, expectedHighlightID)
        XCTAssertEqual(store.passageSelection.persistentHighlights.first?.utf16Range, targetRange)
        XCTAssertNotNil(
            coordinator.layoutManager?.temporaryAttribute(
                .backgroundColor,
                atCharacterIndex: targetRange.location,
                effectiveRange: nil
            )
        )
    }

    // MARK: - 4. Source Mode & Deferred Scroll Preservation

    func testSourceModeStaysReadyDuringStaleRichRenderAndDeferredScrollAppliesOnReady() async throws {
        let tempRoot = try makeTempDirectory(prefix: "ReaderFreshnessSourceScroll")
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let libraryDir = tempRoot.appendingPathComponent("Docs", isDirectory: true)
        let appSupportDir = tempRoot.appendingPathComponent("AppSupport", isDirectory: true)

        let v1 = "# Title\n\nFirst revision body.\n"
        let v2 = "# Title\n\n" + (1...80).map { "Second revision, paragraph \($0).\n\n" }.joined()
        _ = try writeUTF8(v1, to: "notes.md", in: libraryDir)

        let library = LibraryRecord(displayName: "Docs", rootPath: libraryDir.path)
        let docID = DocumentID(libraryID: library.id, relativePath: "notes.md")
        let (store, _) = try makeStore(appSupportDir: appSupportDir, libraries: [library])
        _ = try await reconcileLibrary(library, into: store)

        store.openDocument(docID, recordHistory: false, userInitiated: false)
        await flushDocumentWork(store)

        // Reload to v2 while store.renderedDocument is still stale v1.
        let loadedV2 = try beginReload(docID, to: v2, in: library, store: store)

        // 1. Source mode stays immediately ready with v2 source text regardless of stale rich render.
        let sourceView = makeReaderView(for: store, loaded: loadedV2, isSourceMode: true)
        let coordinator = sourceView.makeCoordinator()
        let scrollView = coordinator.makeScrollView()
        scrollView.frame = NSRect(x: 0, y: 0, width: 720, height: 320)
        coordinator.applyViewUpdate(sourceView)
        let textView = try XCTUnwrap(coordinator.textView)
        defer { withExtendedLifetime((coordinator, scrollView)) {} }

        XCTAssertTrue(store.passageSelection.isReady)
        XCTAssertEqual(store.passageSelection.activeSurface, .markdownSource)
        XCTAssertEqual(textView.textStorage?.string, v2)

        // 2. Switching to rich mode while v2 render is still pending defers scroll consumption until v2 is ready.
        // The jump arrives after the render starts, so finishing must not replace it.
        store.reRenderPreservingAnchor()
        let render = try XCTUnwrap(store.renderTask)
        let destination = 1500
        store.pendingScrollTarget = .characterOffset(destination)
        store.scrollRequestRevision += 1
        let pendingScrollRevision = store.scrollRequestRevision

        let pendingRichView = makeReaderView(for: store, loaded: loadedV2, isSourceMode: false, useRawStoreRender: true)
        coordinator.applyViewUpdate(pendingRichView)
        XCTAssertFalse(store.passageSelection.isReady)
        XCTAssertNotEqual(
            coordinator.lastScrollRequestRevision,
            pendingScrollRevision,
            "Scroll request must not be consumed while rich Markdown render is still pending."
        )

        await render.value
        XCTAssertEqual(store.pendingScrollTarget, .characterOffset(destination))

        let readyRichView = makeReaderView(for: store, loaded: loadedV2, isSourceMode: false)
        coordinator.applyViewUpdate(readyRichView)
        XCTAssertTrue(store.passageSelection.isReady)
        XCTAssertEqual(coordinator.lastScrollRequestRevision, store.scrollRequestRevision)
        // The reader accepts the request now and moves the page on the next main-queue turn.
        await mainQueueTurn()
        XCTAssertGreaterThan(textView.visibleRect.minY, 0)
        XCTAssertTrue(NSLocationInRange(destination, coordinator.visibleCharacters()), "The deferred jump never moved the page")
    }
}
