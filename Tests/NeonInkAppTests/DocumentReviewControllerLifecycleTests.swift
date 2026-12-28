import Foundation
@testable import NeonInk
import NeonInkCore
import XCTest

@MainActor
final class DocumentReviewControllerLifecycleTests: XCTestCase {
    private func withReport(file: String = "report.html", _ test: (AppStore, LoadedDocument, LibraryRecord) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("Reports")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let library = LibraryRecord(displayName: "Reports", rootPath: folder.path)
        let id = DocumentID(libraryID: library.id, relativePath: file)
        let text = file.hasSuffix(".md") ? "# Report" : "<p>Report</p>"
        try Data(text.utf8).write(to: folder.appendingPathComponent(id.relativePath))
        let loaded = try DocumentLoader.load(documentID: id, in: library)
        let store = AppStore(persistence: PersistenceStore(fileURL: root.appendingPathComponent("state.json")), autoLaunchRestore: false)
        defer { store.shutdownMonitoring() }
        store.libraries = [library]
        store.currentDocumentID = id
        store.loadedDocument = loaded
        store.currentDocumentRevision = loaded.contentRevision
        store.showOutline = true
        store.selectedInspectorTab = .review
        await store.documentReview.refresh()
        XCTAssertEqual(store.documentReview.state.document?.availability.isAvailable, true)
        try await test(store, loaded, library)
    }

    func testAlreadyCancelledCallerCannotDisplaceQueuedFeedbackRefresh() async throws {
        try await withReport(file: "report.md") { store, loaded, _ in
            let review = store.documentReview
            store.reRenderPreservingAnchor()
            await store.renderTask?.value
            await review.waitForPendingTasks()
            let text = try XCTUnwrap(store.renderedDocument?.attributedString.string)
            let anchor = try XCTUnwrap(TextQuoteAnchor.capture(
                in: text, range: (text as NSString).range(of: "Report"),
                surface: .renderedMarkdown, revision: loaded.contentRevision
            ))
            let thread = try await store.sharedCommentStore.startThread(
                documentID: loaded.id, anchor: anchor, body: "Verify these totals."
            )
            XCTAssertTrue(review.state.document?.items.isEmpty == true)
            review.agentFeedbackDebounceDuration = .zero
            let abandoned = Task { await review.refresh() }
            abandoned.cancel()
            review.handleAgentFeedbackChange(for: loaded.id)
            await abandoned.value
            await review.waitForPendingTasks()
            guard case .sharedThread(let item) = review.state.document?.items.first else {
                return XCTFail("The cancelled refresh displaced the queued comment update.")
            }
            XCTAssertEqual(item.id, thread.id)
            XCTAssertEqual(item.messages.first?.body, "Verify these totals.")
            XCTAssertFalse(review.state.isLoading)
        }
    }

    func testCancelledReloadDoesNotLeavePreviousRevisionActionable() async throws {
        try await withReport { store, loaded, library in
            let review = store.documentReview
            try Data("<p>Revised report</p>".utf8).write(to: loaded.fileURL)
            let revised = try DocumentLoader.load(documentID: loaded.id, in: library)
            store.loadedDocument = revised
            let reload = Task.immediate { await review.refresh() }
            reload.cancel()
            await reload.value
            XCTAssertNil(review.state.document)
            XCTAssertFalse(review.state.isLoading)

            await review.refresh()
            XCTAssertEqual(review.state.document?.version.currentRevision.revision, revised.contentRevision)
        }
    }

    func testCancellationPreservesPendingRenderWithoutMountedReader() async throws {
        try await withReport(file: "report.md") { store, loaded, _ in
            let review = store.documentReview
            let anchor = try XCTUnwrap(TextQuoteAnchor.capture(
                in: "Report", range: NSRange(location: 0, length: 6),
                surface: .renderedMarkdown, revision: loaded.contentRevision
            ))
            _ = try await store.privateNoteStore.createNote(documentID: loaded.id, anchor: anchor, body: "Check the totals")
            store.isRenderingDocument = true
            await review.refresh()
            XCTAssertTrue(review.state.isLoading)

            let abandoned = Task.immediate { await review.refresh() }
            abandoned.cancel()
            await abandoned.value
            XCTAssertTrue(review.state.isLoading)
            store.reRenderPreservingAnchor()
            await store.renderTask?.value
            await review.waitForPendingTasks()
            XCTAssertFalse(review.state.isLoading)
            guard case .privateNote(let item) = review.state.document?.items.first else {
                return XCTFail("Expected the note after rendering.")
            }
            XCTAssertTrue(item.canNavigate)
        }
    }

    func testDismissedDraftCannotPaintAfterQueuedHighlightOrSurfaceReplacement() async throws {
        try await withReport { store, loaded, _ in
            let review = store.documentReview
            let identity = PassageDocumentIdentity(surface: .isolatedHTML, documentURL: loaded.fileURL,
                                                   contentRevision: loaded.contentRevision, contentToken: "report")
            let adapter = StubHTMLPassageAdapter(visibleText: "Report", identity: identity)
            let bridge = store.passageSelection
            bridge.attachAdapter(adapter, identity: identity, isReady: true)
            await review.waitForPendingTasks()
            let anchor = TextQuoteAnchor(quote: "Report", prefix: "", suffix: "", anchoredRevision: loaded.contentRevision,
                                         surface: .htmlVisibleText, utf16Range: NSRange(location: 0, length: 6))
            review.markDraftQuote(anchor)
            review.markDraftQuote(nil)
            await review.waitForPendingTasks()
            XCTAssertTrue(bridge.persistentHighlights.isEmpty)
            XCTAssertTrue(adapter.appliedHighlightsHistory.allSatisfy(\.isEmpty), "A dismissed draft never reaches the page")

            // The controller records highlights before painting. Check what the page received.
            review.markDraftQuote(anchor)
            await review.waitForPendingTasks()
            XCTAssertEqual(bridge.persistentHighlights.map(\.id), ["draft-original"])
            XCTAssertEqual(adapter.appliedHighlightsHistory.last?.map(\.id), ["draft-original"])
            review.markDraftQuote(nil)
            await review.waitForPendingTasks()
            XCTAssertTrue(bridge.persistentHighlights.isEmpty)
            XCTAssertEqual(adapter.appliedHighlightsHistory.last?.map(\.id), [])

            review.markDraftQuote(anchor)
            let reloaded = StubHTMLPassageAdapter(visibleText: "Report", identity: identity)
            bridge.attachAdapter(reloaded, identity: identity, isReady: true)
            await review.waitForPendingTasks()
            XCTAssertEqual(bridge.persistentHighlights.map(\.id), ["draft-original"])
            XCTAssertEqual(reloaded.appliedHighlightsHistory.last?.map(\.id), ["draft-original"])
            review.markDraftQuote(nil)
            let replacement = StubHTMLPassageAdapter(visibleText: "Report", identity: identity)
            bridge.attachAdapter(replacement, identity: identity, isReady: true)
            await review.waitForPendingTasks()
            XCTAssertTrue(replacement.appliedHighlightsHistory.allSatisfy(\.isEmpty))
            XCTAssertTrue(bridge.persistentHighlights.isEmpty)
        }
    }
}
