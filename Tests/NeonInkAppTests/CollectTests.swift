import Foundation
@testable import NeonInk
import NeonInkCore
import NeonInkKit
import SwiftUI
import XCTest

private actor CollectFixture: ArticleExtracting, WorkspaceResearch {
    struct PaidRequest: Equatable {
        let url: URL
        let library: UUID
    }

    var paid: [PaidRequest] = []
    var native: [URL] = []
    var fail: Bool
    func recover() { fail = false }
    let canonical: URL?
    let pause: Bool
    nonisolated let entered = XCTestExpectation(description: "Paid preview started")
    private(set) var paidReplies = 0
    private var released = false
    private var pending: CheckedContinuation<Void, Never>?

    init(fail: Bool = false, pause: Bool = false, canonical: URL? = nil) {
        self.canonical = canonical
        self.fail = fail
        self.pause = pause
    }

    /// Also releases a preview that hasn't paused yet.
    func resume() {
        released = true
        pending?.resume()
        pending = nil
    }

    func extract(url: URL) async throws -> ResearchSource {
        native.append(url)
        if fail { throw URLError(.timedOut) }
        return ResearchSource(url: url, title: "Field / Notes", author: "Ava", markdown: "First paragraph.\n\nSecond paragraph.")
    }

    func search(query: String, libraryID: UUID, requester: ResearchRequester) async throws -> [ResearchSource] { [] }

    func preview(url: URL, libraryID: UUID) async throws -> ResearchSource {
        paid.append(PaidRequest(url: url, library: libraryID))
        entered.fulfill()
        if pause, !released { await withCheckedContinuation { pending = $0 } }
        paidReplies += 1
        if fail { throw URLError(.timedOut) }
        return ResearchSource(url: canonical ?? url, title: "Aurora", excerpts: ["<strong>Preview</strong> only"], markdown: "Restricted")
    }
}

@MainActor
final class CollectTests: XCTestCase {
    let base = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
    var root: URL { base.appendingPathComponent("Journal") }
    var folder: URL { root.appendingPathComponent("Trips") }
    let link = URL(string: "https://example.com/aurora")!

    private func fixture(_ service: CollectFixture, exa: Bool = false) throws -> (AppStore, CollectDraft) {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { [base] in try? FileManager.default.removeItem(at: base) }
        let store = AppStore(persistence: PersistenceStore(fileURL: base.appendingPathComponent("Profile/state.json")), autoLaunchRestore: false)
        let library = try XCTUnwrap(store.addLibrary(url: root))
        store.collectDependencies = CollectDependencies(native: service, research: service) { id in
            exa && id == library.id ? .available : .off
        }
        store.resumeTestDraft(at: .folder(libraryID: library.id, relativePath: "Trips"))
        store.noteDrafts.active?.buffer.text = "Keep my draft"
        store.presentCollect(url: link)
        return try (store, XCTUnwrap(store.collectDraft))
    }

    func testSaveExcerptLeavesDraftAndDuplicateUntouched() async throws {
        let (store, draft) = try fixture(CollectFixture())
        defer { store.shutdownMonitoring() }
        await draft.probe?.value
        XCTAssertEqual(draft.location?.directory, "Trips")
        draft.preview()
        await draft.request?.value
        XCTAssertEqual(draft.kind, .article)
        XCTAssertTrue(try XCTUnwrap(draft.markdown).contains("Second paragraph."))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
        draft.kind = .excerpt
        XCTAssertFalse(draft.canSave)
        draft.excerpt = "![photo](file:///private.png)\n<iframe>"
        XCTAssertFalse(try XCTUnwrap(draft.markdown).contains("![photo]"))
        XCTAssertFalse(try XCTUnwrap(draft.markdown).contains("<iframe>"))
        draft.excerpt = "First paragraph."
        draft.tags = "travel, optics"
        let existing = folder.appendingPathComponent("Field Notes.md")
        try "Existing note".write(to: existing, atomically: true, encoding: .utf8)
        await store.saveCollect(draft)
        XCTAssertNotNil(draft.error)
        XCTAssertEqual(try String(contentsOf: existing, encoding: .utf8), "Existing note")
        XCTAssertTrue(store.collectDraft === draft)
        draft.title = "Northern lights"
        await store.saveCollect(draft)
        XCTAssertNil(store.collectDraft)
        XCTAssertEqual(store.noteDrafts.active?.buffer.text, "Keep my draft")
        let saved = try String(contentsOf: folder.appendingPathComponent("Northern lights.md"), encoding: .utf8)
        for value in ["travel", "optics", "Ava", link.absoluteString, "> First paragraph."] { XCTAssertTrue(saved.contains(value)) }
        XCTAssertFalse(saved.contains("Second paragraph"))
    }

    func testCanonicalExaPreviewKeepsOriginalAddressForNativeRequest() async throws {
        let canonical = link.appendingPathComponent("", isDirectory: true)
        XCTAssertNotEqual(canonical, link)
        let service = CollectFixture(canonical: canonical)
        let (store, draft) = try fixture(service, exa: true)
        defer { store.shutdownMonitoring() }
        await draft.probe?.value
        draft.preview()
        await draft.request?.value
        XCTAssertEqual(draft.provider, .exa)
        XCTAssertEqual(draft.source?.url, canonical)
        let paid = await service.paid
        XCTAssertEqual(paid, [.init(url: link, library: try XCTUnwrap(draft.location?.library.id))])
        XCTAssertTrue(try XCTUnwrap(draft.markdown).contains(canonical.absoluteString))
        draft.selectProvider(.native)
        draft.preview()
        await draft.request?.value
        let requested = await service.native
        XCTAssertEqual(requested, [link])
    }

    func testExaIsPreviewOnlyAndNativeNeedsConfirmation() async throws {
        let service = CollectFixture()
        let (store, draft) = try fixture(service, exa: true)
        defer { store.shutdownMonitoring() }
        await draft.probe?.value
        XCTAssertEqual(draft.provider, .exa)
        let before = await service.paid
        XCTAssertTrue(before.isEmpty)
        draft.preview()
        await draft.request?.value
        let paid = await service.paid
        XCTAssertEqual(paid, [.init(url: link, library: try XCTUnwrap(draft.location?.library.id))])
        XCTAssertEqual(draft.previewText, "Preview only")
        XCTAssertEqual(draft.kind, .bookmark)
        let bookmark = try XCTUnwrap(draft.markdown)
        XCTAssertTrue(bookmark.contains(link.absoluteString))
        for restricted in ["Aurora", "Preview", "Restricted", "<strong>"] {
            XCTAssertFalse(bookmark.contains(restricted), restricted)
        }
        draft.kind = .excerpt
        draft.excerpt = "Preview"
        XCTAssertFalse(draft.canSave)
        XCTAssertNil(draft.markdown)
        draft.kind = .article
        XCTAssertNil(draft.markdown)
        draft.selectProvider(.native)
        XCTAssertNil(draft.source)
        let native = await service.native
        XCTAssertTrue(native.isEmpty)
        draft.preview()
        await draft.request?.value
        XCTAssertEqual(draft.kind, .article)
        XCTAssertEqual(draft.title, "Field / Notes")
        draft.link += "/changed"
        XCTAssertNil(draft.source)
        XCTAssertFalse(draft.canSave)
    }

    func testExaFailureDoesNotContactSiteAndNativeFailureOffersBookmark() async throws {
        let service = CollectFixture(fail: true)
        let (store, draft) = try fixture(service, exa: true)
        defer { store.shutdownMonitoring() }
        await draft.probe?.value
        draft.preview()
        await draft.request?.value
        XCTAssertEqual(draft.provider, .native)
        XCTAssertNil(draft.source)
        XCTAssertEqual(draft.notice, "Exa couldn’t get this page. Preview on your Mac or save a bookmark.")
        let paid = await service.paid
        XCTAssertEqual(paid, [.init(url: link, library: try XCTUnwrap(draft.location?.library.id))])
        let untouched = await service.native
        XCTAssertTrue(untouched.isEmpty)
        draft.preview()
        await draft.request?.value
        let native = await service.native
        XCTAssertEqual(native, [link])
        XCTAssertEqual(draft.kind, .bookmark)
        XCTAssertTrue(try XCTUnwrap(draft.markdown).contains(link.absoluteString))
    }

    func testRetryAfterFailureAndBookmarkPreservesEdits() async throws {
        let service = CollectFixture(fail: true)
        let (store, draft) = try fixture(service, exa: true)
        defer { store.shutdownMonitoring() }
        await draft.probe?.value
        draft.preview()
        await draft.request?.value
        XCTAssertEqual(draft.provider, .native)
        let paid = await service.paid
        XCTAssertEqual(paid, [.init(url: link, library: try XCTUnwrap(draft.location?.library.id))])
        draft.link += "/next"
        XCTAssertEqual(draft.provider, .exa)
        draft.selectProvider(.native)
        draft.link += "/last"
        XCTAssertEqual(draft.provider, .native)
        draft.bookmark()
        XCTAssertTrue(draft.canPreview)
        draft.title = "My title"
        draft.tags = "summer"
        draft.preview()
        await draft.request?.value
        XCTAssertTrue(draft.canPreview)
        let failed = await service.native
        let edited = try XCTUnwrap(URL(string: link.absoluteString + "/next/last"))
        XCTAssertEqual(failed, [edited])
        await service.recover()
        draft.preview()
        await draft.request?.value
        let native = await service.native
        XCTAssertEqual(native, [edited, edited])
        XCTAssertEqual(draft.title, "My title")
        XCTAssertEqual(draft.tags, "summer")
        XCTAssertEqual(draft.kind, .article)
        XCTAssertFalse(draft.offersPreview)
    }

    func testSheetExcludesCreationAndQuickOpenInBothDirections() throws {
        let (store, draft) = try fixture(CollectFixture())
        defer { store.shutdownMonitoring() }
        let note = store.noteDrafts.active
        store.beginCreation(.note)
        store.beginCreation(.folder)
        store.quickOpen()
        XCTAssertTrue(store.noteDrafts.active === note)
        XCTAssertNil(store.creation)
        XCTAssertFalse(store.isQuickOpenPresented)
        XCTAssertTrue(store.collectDraft === draft)
        store.collectDraft = nil
        store.beginCreation(.folder)
        let creation = try XCTUnwrap(store.creation)
        store.presentCollect()
        XCTAssertNil(store.collectDraft)
        XCTAssertTrue(store.creation === creation)
        store.cancelFolderCreation()
        XCTAssertNil(store.creation)
        store.quickOpen()
        store.presentCollect()
        XCTAssertNil(store.collectDraft)
        store.isQuickOpenPresented = false
        store.showsTagBrowser = true
        XCTAssertFalse(store.canCollect)
        store.showsTagBrowser = false
        XCTAssertTrue(store.canCollect)
    }

    func testPublishedNoteStillReportedAfterRevocation() async throws {
        let (store, draft) = try fixture(CollectFixture())
        defer { store.shutdownMonitoring() }
        await draft.probe?.value
        let location = try XCTUnwrap(draft.location)
        let permit = LibraryCreationPermit(location.library)
        draft.bookmark()
        let text = try XCTUnwrap(draft.markdown)
        draft.authorization = permit
        _ = try LibraryCreation.note.create(name: draft.filename, in: location.directory, library: location.library,
                                            stateURL: store.persistence.fileURL, markdown: text, expectedParent: draft.parent) {
            try permit.authorize()
        }
        draft.validate([])
        XCTAssertTrue(permit.isRevoked)
        store.finishCollect(draft, location: location, filename: draft.filename, permit: permit)
        XCTAssertNil(store.collectDraft)
        XCTAssertTrue(try XCTUnwrap(store.statusBanner?.message).contains("Saved " + draft.filename))
        XCTAssertEqual(try String(contentsOf: folder.appendingPathComponent(draft.filename), encoding: .utf8), text)
    }

    func testMarkupOnlyPreviewDoesNotOfferAnotherPaidRequest() throws {
        let (store, draft) = try fixture(CollectFixture(), exa: true)
        defer { store.shutdownMonitoring() }
        let id = try XCTUnwrap(draft.location?.library.id)
        let source = ResearchSource(url: link, title: "Sky", excerpts: ["<img>", "<br>"])
        draft.reusePreview(source, libraryID: id)
        XCTAssertEqual(draft.previewText, "")
        XCTAssertFalse(draft.offersPreview)
    }

    func testReuseAfterLastCreditUsesSearchLibrary() async throws {
        let service = CollectFixture()
        let (store, draft) = try fixture(service)
        defer { store.shutdownMonitoring() }
        let id = try XCTUnwrap(draft.location?.library.id)
        store.collectDraft = nil
        let other = base.appendingPathComponent("Other")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        let otherLibrary = try XCTUnwrap(store.addLibrary(url: other))
        store.selectSidebar(.library(otherLibrary.id))
        store.collectDependencies.availability = { $0 == id ? .budgetReached : .off }
        let source = ResearchSource(url: link, title: "Exa title", excerpts: ["From <sub>search</sub>"])
        store.presentCollect(source: source, libraryID: id)
        let reused = try XCTUnwrap(store.collectDraft)
        XCTAssertEqual(reused.location?.library.id, id)
        XCTAssertEqual(reused.previewText, "From search")
        XCTAssertEqual(reused.provider, .exa)
        let paid = await service.paid
        XCTAssertTrue(paid.isEmpty)
    }

    func testSwitchingLibrariesDiscardsLateResponse() async throws {
        let service = CollectFixture(pause: true)
        let (store, draft) = try fixture(service, exa: true)
        defer { store.shutdownMonitoring() }
        let other = base.appendingPathComponent("Personal")
        try FileManager.default.createDirectory(at: other.appendingPathComponent("Trips"), withIntermediateDirectories: true)
        let library = try XCTUnwrap(store.addLibrary(url: other))
        await draft.probe?.value
        draft.preview()
        let request = try XCTUnwrap(draft.request)
        addTeardownBlock { await service.resume() }
        guard await XCTWaiter().fulfillment(of: [service.entered], timeout: 5) == .completed else {
            return XCTFail("The paid preview never started")
        }
        draft.choose(NoteLocation(library, "Trips"))
        await service.resume()
        await request.value
        let replies = await service.paidReplies
        XCTAssertEqual(replies, 1)
        XCTAssertTrue(request.isCancelled)
        XCTAssertNil(draft.source)
        XCTAssertEqual(draft.provider, .native)
        XCTAssertEqual(draft.location?.library.id, library.id)
    }

    func testPreviewReuseAndBudgetDoNotSendLinks() async throws {
        let service = CollectFixture()
        let (store, draft) = try fixture(service, exa: true)
        defer { store.shutdownMonitoring() }
        let location = try XCTUnwrap(draft.location)
        let source = ResearchSource(url: link, title: "Lights", excerpts: ["Already fetched"])
        draft.reusePreview(source, libraryID: UUID())
        XCTAssertNil(draft.source)
        draft.reusePreview(source, libraryID: location.library.id)
        XCTAssertEqual(draft.previewText, "Already fetched")
        draft.link += "?token=private"
        XCTAssertEqual(draft.provider, .native)
        draft.selectProvider(.exa)
        XCTAssertEqual(draft.provider, .native)
        store.collectDraft = nil
        store.collectDependencies.availability = { _ in .budgetReached }
        store.presentCollect(url: link)
        let limited = try XCTUnwrap(store.collectDraft)
        await limited.probe?.value
        XCTAssertEqual(limited.provider, .native)
        let before = await service.native
        XCTAssertTrue(before.isEmpty)
        limited.preview()
        await limited.request?.value
        let native = await service.native
        XCTAssertEqual(native, [link])
        let paid = await service.paid
        XCTAssertTrue(paid.isEmpty)
    }

    func testCollectRespectsDeletedNoteHistory() async throws {
        let (store, draft) = try fixture(CollectFixture())
        defer { store.shutdownMonitoring() }
        await draft.probe?.value
        let id = try XCTUnwrap(draft.location?.library.id)
        let target = DocumentID(libraryID: id, relativePath: "Trips/Old.md")
        _ = try await store.editorDraftStore.save(
            EditorDraft(documentID: target, baseRawData: Data("Prior".utf8), editedText: "Unsaved edit")
        )
        draft.bookmark()
        draft.title = "Old"
        await store.saveCollect(draft)
        XCTAssertTrue(try XCTUnwrap(draft.error).contains("history"))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
        XCTAssertTrue(store.collectDraft === draft)
        let loaded = await store.editorDraftStore.loadDraft(for: target)
        let kept = try XCTUnwrap(loaded)
        XCTAssertEqual(kept.documentID, target)
        XCTAssertEqual(kept.baseRawData, Data("Prior".utf8))
        XCTAssertEqual(kept.editedText, "Unsaved edit")
    }

    func testReadOnlyPreviewSelectionInBothAppearances() async throws {
        let (store, draft) = try fixture(CollectFixture())
        defer { store.shutdownMonitoring() }
        await draft.probe?.value
        draft.preview()
        await draft.request?.value
        draft.kind = .excerpt
        func preview(in view: NSView) -> NSTextView? {
            if let text = view as? NSTextView, text.string == draft.previewText { return text }
            for child in view.subviews {
                if let text = preview(in: child) { return text }
            }
            return nil
        }
        for scheme in [ColorScheme.light, .dark] {
            let host = NSHostingView(rootView: CollectSheet(store: store, draft: draft).preferredColorScheme(scheme))
            host.setFrameSize(host.fittingSize)
            host.layoutSubtreeIfNeeded()
            let text = try XCTUnwrap(preview(in: host))
            XCTAssertFalse(text.isEditable)
            XCTAssertTrue(text.isSelectable)
            text.setSelectedRange(NSRange(location: 0, length: 5))
            XCTAssertEqual(draft.excerpt, "First")
            text.setSelectedRange(NSRange(location: 0, length: 0))
            XCTAssertFalse(draft.canSave)
        }
    }

    func testRejectsPrivateLinksAndReplacementFolders() async throws {
        let service = CollectFixture()
        let (store, draft) = try fixture(service, exa: true)
        defer { store.shutdownMonitoring() }
        await draft.probe?.value
        for value in ["file:///tmp/a", "https://localhost/x", "https://user:pw@example.com", "http://127.0.0.1"] {
            draft.link = value
            draft.preview()
            XCTAssertFalse(draft.canPreview)
            XCTAssertNil(draft.request)
        }
        draft.link = link.absoluteString
        draft.bookmark()
        try FileManager.default.moveItem(at: folder, to: root.appendingPathComponent("Original"))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        await store.saveCollect(draft)
        XCTAssertNotNil(draft.folderError)
        XCTAssertNil(draft.parent)
        XCTAssertFalse(draft.canSave)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
        let paid = await service.paid
        XCTAssertTrue(paid.isEmpty)
    }
}
