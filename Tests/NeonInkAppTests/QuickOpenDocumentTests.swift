import AppKit
@testable import NeonInk
import NeonInkCore
import NeonInkKit
import NeonInkLinks
import SwiftUI
import XCTest

@MainActor
final class QuickOpenDocumentTests: XCTestCase, AppStoreFactoryTestSupport, BoolWaitUntilTestSupport {
    private func fixture(_ text: String = "Before\r\n") throws -> (AppStore, DocumentID, URL) {
        let space = try makeEditorScratchWorkspace(prefix: "QuickOpen", libraryName: "Field Notes", bindRoot: true)
        let id = DocumentID(libraryID: space.library.id, relativePath: "Trips/Walk [1] (+).md")
        let file = try writeUTF8(text, to: id.relativePath, in: space.libraryURL)
        let store = try makeStore(appSupportDir: space.stateURL.deletingLastPathComponent(), libraries: [space.library]).store
        return (store, id, file)
    }

    func testPreviewIsLocalAndDoesNotNavigateOrWrite() async throws {
        let (store, id, url) = try fixture()
        defer { store.shutdownMonitoring() }
        try await scan(store, XCTUnwrap(store.library(for: id.libraryID)))
        let inbox = try XCTUnwrap(store.reviewInboxStore)
        _ = try await inbox.applyReviewRequest(documentID: id, expectedRevision: sha256("Before\r\n"))
        let before = await inbox.documentState(for: id)
        XCTAssertNotNil(before?.submissionID)
        let preview = try await CommandDestination.preview(id, in: store)
        let after = await inbox.documentState(for: id)
        XCTAssertEqual(before, after)
        XCTAssertEqual(preview.text, "Before\n")
        XCTAssertNil(preview.addition(" \n"))
        XCTAssertEqual(preview.addition("First\r\nSecond"), "\nFirst\nSecond\n")
        XCTAssertEqual(preview.link.flatMap { NoteLink($0) }, NoteLink(library: id.libraryID, path: id.relativePath, heading: nil))
        XCTAssertNil(store.currentDocumentID)
        XCTAssertEqual(try Data(contentsOf: url), Data("Before\r\n".utf8))
    }

    func testCloudPreviewNeverStartsADownload() async throws {
        let (store, id, _) = try fixture()
        defer { store.shutdownMonitoring() }
        let cloud = ICloudDrive(metadata: { _ in .init(isUbiquitous: true, availability: .cloudOnly) },
                                startDownload: { _ in XCTFail("Preview requested a download") })
        try await ICloudDrive.$current.withValue(cloud) {
            do {
                _ = try await CommandDestination.preview(id, in: store)
                XCTFail("Preview read a placeholder")
            } catch CommandDestination.Failure.cloud {}
        }
        XCTAssertNil(store.currentDocumentID)
    }

    func testStaleRevisionAndIdenticalReplacementCannotReceiveAppend() async throws {
        let (store, id, url) = try fixture("")
        defer { store.shutdownMonitoring() }
        let preview = try await CommandDestination.preview(id, in: store)
        XCTAssertEqual(preview.addition("One"), "One\n")
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        for text in ["Newer", ""] {
            try Data(text.utf8).write(to: url, options: .atomic)
            do {
                try await preview.append("Old", in: store)
                XCTFail("Accepted a changed file")
            } catch CommandDestination.Failure.changed {}
            XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), text)
            XCTAssertNil(store.currentDocumentID)
        }
    }

    func testDraftOrRevokedRegistrationBlocksAppendBeforeNavigation() async throws {
        let (store, id, url) = try fixture("Disk")
        defer { store.shutdownMonitoring() }
        let preview = try await CommandDestination.preview(id, in: store)
        let draft = EditorDraft(documentID: id, baseRawData: Data("Disk".utf8), editedText: "Unsaved")
        _ = try await store.editorDraftStore.save(draft)
        let blocked = try await CommandDestination.preview(id, in: store)
        XCTAssertTrue(blocked.hasDraft)
        XCTAssertFalse(blocked.writable)
        do {
            try await preview.append("Addition", in: store)
            XCTFail("Opened a draft without review")
        } catch CommandDestination.Failure.draft {}
        let kept = await store.editorDraftStore.loadDraft(for: id)
        XCTAssertEqual(kept?.editedText, "Unsaved")
        try store.persistence.save(AppStateSnapshot())
        do {
            try await preview.recheck(in: store)
            XCTFail("Read a removed library")
        } catch CommandDestination.Failure.unavailable {}
        XCTAssertNil(store.currentDocumentID)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "Disk")
    }

    func testLinkUsesCapturedSelectionAndUndoRestoresOriginal() async throws {
        let (store, id, _) = try fixture()
        defer { store.shutdownMonitoring() }
        let source = DocumentID(libraryID: id.libraryID, relativePath: "Today.md")
        let library = try XCTUnwrap(store.library(for: id.libraryID))
        let words = "See 🌲 here"
        store.sourceEditor.session.startAutosaving(after: .seconds(30))
        try writeUTF8(words, to: source.relativePath, in: library.rootURL)
        let window = mount(store)
        defer { window.contentView = nil }
        await openFromStore(source, in: store)
        let ready = await waitUntil {
            window.contentView?.layoutSubtreeIfNeeded()
            return store.sourceEditor.readingPosition.view != nil
        }
        XCTAssertTrue(ready)
        let view = try XCTUnwrap(store.sourceEditor.readingPosition.view)
        XCTAssertTrue(view.insertPlainLFText("!", replacing: NSRange(location: words.utf16.count, length: 0)))
        view.setSelectedRange((words as NSString).range(of: "🌲"))
        let origin = try XCTUnwrap(CommandSelection(store))
        let target = try await CommandDestination.preview(id, in: store)
        do {
            try await target.append("Thought", in: store)
            XCTFail("Left a dirty editor")
        } catch CommandDestination.Failure.currentEdit {}
        await store.sourceEditor.session.flushAutosave()
        XCTAssertNotEqual(origin.revision, store.sourceEditor.session.baseRevision)
        XCTAssertTrue(origin.matches(store))
        view.setSelectedRange(NSRange(location: 0, length: 0))
        do {
            try await target.insertLink(at: origin, in: store)
            XCTFail("Followed a different caret")
        } catch CommandDestination.Failure.editor {}
        XCTAssertEqual(view.string, words + "!")
        view.setSelectedRange(origin.range)
        try await target.insertLink(at: origin, in: store)
        let href = "Trips/Walk%20%5B1%5D%20%28%2B%29.md"
        XCTAssertEqual(view.string, "See [🌲](\(href)) here!")
        XCTAssertEqual(LibraryFileSystem.resolveLink(href: href, from: source, in: library), .libraryDocument(id, fragment: nil))
        XCTAssertEqual(store.currentDocumentID, source)
        view.undoManager?.undo()
        XCTAssertEqual(view.string, words + "!")
        _ = await store.sourceEditor.flushPendingDraft()
    }

    func testPreviewSurvivesOwnSaveButRejectsIdenticalExternalReplacement() async throws {
        let (store, id, url) = try fixture("First")
        defer { store.shutdownMonitoring() }
        store.sourceEditor.session.startAutosaving(after: .seconds(30))
        let window = mount(store)
        defer { window.contentView = nil }
        await openFromStore(id, in: store)
        let ready = await waitUntil {
            window.contentView?.layoutSubtreeIfNeeded()
            return store.sourceEditor.readingPosition.view != nil
        }
        XCTAssertTrue(ready)
        let view = try XCTUnwrap(store.sourceEditor.readingPosition.view)
        XCTAssertTrue(view.insertPlainLFText("New ", replacing: NSRange(location: 0, length: 0)))
        let preview = try await CommandDestination.preview(id, in: store)
        await store.sourceEditor.session.flushAutosave()
        XCTAssertNotEqual(preview.revision, store.sourceEditor.session.baseRevision)
        try await preview.recheck(in: store)
        try await preview.append("More", in: store)
        XCTAssertEqual(view.string, "New First\n\nMore\n")
        let next = try await CommandDestination.preview(id, in: store)
        await store.sourceEditor.session.flushAutosave()
        try await next.recheck(in: store)
        let bytes = try Data(contentsOf: url)
        try bytes.write(to: url, options: .atomic)
        do {
            try await next.append("Wrong file", in: store)
            XCTFail("Accepted a replacement after autosave")
        } catch CommandDestination.Failure.changed {}
        XCTAssertEqual(try Data(contentsOf: url), bytes)
    }

    func testCrossLibraryLinkRejectsReplacedSourceBeforeAutosave() async throws {
        let (store, source, url) = try fixture("Start")
        defer { store.shutdownMonitoring() }
        let (other, target, _) = try fixture("Destination")
        defer { other.shutdownMonitoring() }
        let destination = try await CommandDestination.preview(target, in: other)
        await openFromStore(source, in: store)
        await store.presentDefaultMarkdownMode()
        await store.sourceEditor.waitForEditorOpen()
        store.sourceEditor.text = "Start here"
        store.sourceEditor.selection = EditorSelection(location: 6, length: 4)
        let origin = try XCTUnwrap(CommandSelection(store))
        let href = try XCTUnwrap(destination.link)
        XCTAssertEqual(destination.markdownLink(for: origin), "[here](\(href.absoluteString))")
        let bytes = try Data(contentsOf: url)
        try bytes.write(to: url, options: .atomic)
        do {
            _ = try await CommandDestination.preview(source, in: store, origin: origin)
            XCTFail("Accepted a different file at the captured path")
        } catch CommandDestination.Failure.changed {}
        XCTAssertEqual(store.sourceEditor.text, "Start here")
        _ = await store.sourceEditor.flushPendingDraft()
    }

    func testLinkDoesNotDestroyBlockMarkersOrMetadata() {
        let start = NSRange(location: 0, length: 0)
        for block in ["# Title", "  ## Chapter", "- Buy film", "1. Pack", "> quote", "~~~\ncode\n~~~", "---\ntags:\n  - a\n---\nBody"] {
            XCTAssertFalse(CitationPlacement.allowsLink(start, in: block), block)
        }
        for (block, marker) in [("# Title", "#"), ("- Buy film", "-"), ("1. Pack", "1."), ("~~~\nexample\n~~~", "~~~"), ("---", "---")] {
            for offset in 1...marker.utf16.count {
                XCTAssertFalse(CitationPlacement.allowsLink(NSRange(location: offset, length: 0), in: block), "\(block) at \(offset)")
            }
        }
        XCTAssertTrue(CitationPlacement.allowsLink(NSRange(location: 2, length: 0), in: "- Buy film"))
        for (line, offset) in [("See ", 4), ("See \nnext", 4), ("- ", 2), ("**bold**", 8)] {
            XCTAssertTrue(CitationPlacement.allowsLink(NSRange(location: offset, length: 0), in: line), line)
        }
        XCTAssertFalse(CitationPlacement.allowsLink(NSRange(location: 5, length: 0), in: "---  "))
        for (line, offset) in [("- # Heading", 2), ("- [ ] task", 2), ("- > quote", 2), ("- 1. item", 2),
                               ("[a](b)", 3), ("A &amp; B", 3), ("**bold**", 1), ("`code`", 2)] {
            XCTAssertFalse(CitationPlacement.allowsLink(NSRange(location: offset, length: 0), in: line), line)
        }
        let bullet = "- Buy film"
        XCTAssertFalse(CitationPlacement.allowsLink(NSRange(location: 0, length: bullet.utf16.count), in: bullet))
        XCTAssertTrue(CitationPlacement.allowsLink(NSRange(location: 2, length: 8), in: bullet))
        XCTAssertTrue(CitationPlacement.allowsLink(start, in: "Plain text"))
        XCTAssertTrue(CitationPlacement.allowsLink(start, in: "\n# Title"))
        XCTAssertTrue(CitationPlacement.allowsLink(start, in: ""))
        XCTAssertFalse(CitationPlacement.allowsLink(NSRange(location: 6, length: 0), in: "---\ntags: [test]\n---\nText"))
    }

    func testUnsafeLinkContextsAndFilenameEscaping() async throws {
        let (store, id, _) = try fixture()
        defer { store.shutdownMonitoring() }
        let source = DocumentID(libraryID: id.libraryID, relativePath: "Other/Today.md")
        let text = "Start!\n\n**bold** and `code`\n\n```\nfenced\n```"
        try writeUTF8(text, to: source.relativePath, in: XCTUnwrap(store.library(for: id.libraryID)).rootURL)
        await openFromStore(source, in: store)
        await store.presentDefaultMarkdownMode()
        await store.sourceEditor.waitForEditorOpen()
        let target = try await CommandDestination.preview(id, in: store)
        for word in ["**bold**", "code", "fenced"] {
            store.sourceEditor.selection = EditorSelection((text as NSString).range(of: word))
            XCTAssertNil(target.markdownLink(for: try XCTUnwrap(CommandSelection(store))))
        }
        store.sourceEditor.selection = EditorSelection(NSRange(location: 6, length: 0))
        XCTAssertNil(target.markdownLink(for: try XCTUnwrap(CommandSelection(store))))
        store.sourceEditor.selection = EditorSelection(NSRange(location: 0, length: 0))
        XCTAssertEqual(target.markdownLink(for: try XCTUnwrap(CommandSelection(store))),
                       #"[Walk \[1\] (+)](../Trips/Walk%20%5B1%5D%20%28%2B%29.md)"#)
    }

    func testQuickOpenRevealsTheSameNoteUnderResearchBeforeOpeningOrAppending() async throws {
        let (store, id, _) = try fixture("First\n\nLast")
        defer { store.shutdownMonitoring() }
        let window = mount(store)
        defer { window.contentView = nil }
        await openFromStore(id, in: store)
        for append in [false, true] {
            let ready = await waitUntil {
                window.contentView?.layoutSubtreeIfNeeded()
                return store.sourceEditor.readingPosition.view != nil && store.sourceEditor.canInsertAttachment
            }
            XCTAssertTrue(ready)
            store.readerContainerWidth = 510
            let view = try XCTUnwrap(store.sourceEditor.readingPosition.view)
            view.setSelectedRange(NSRange(location: 1, length: 2))
            store.researchSelection()
            XCTAssertTrue(store.researchCoversReader)
            XCTAssertFalse(QuickOpenStore.canShowHeadings(in: store))
            if append {
                let preview = try await CommandDestination.preview(id, in: store)
                try await preview.append("More", in: store)
                XCTAssertEqual(view.string, "First\n\nLast\n\nMore\n")
                view.undoManager?.undo()
                _ = await store.sourceEditor.flushPendingDraft()
            } else {
                store.openQuickOpenResult(id)
                await store.loadTask?.value
            }
            XCTAssertFalse(store.researchCoversReader)
            XCTAssertEqual(store.currentDocumentID, id)
        }
    }

    func testAppendKeepsTheCurrentParagraphAndNeverOverwritesANewerEdit() async throws {
        let (store, id, _) = try fixture("First\n\nLast")
        defer { store.shutdownMonitoring() }
        let window = mount(store)
        defer { window.contentView = nil }
        await openFromStore(id, in: store)
        let ready = await waitUntil {
            window.contentView?.layoutSubtreeIfNeeded()
            return store.sourceEditor.readingPosition.view != nil
        }
        XCTAssertTrue(ready)
        let view = try XCTUnwrap(store.sourceEditor.readingPosition.view)
        store.sourceEditor.session.startAutosaving(after: .seconds(30))
        let selection = NSRange(location: 1, length: 2)
        view.setSelectedRange(selection)
        let preview = try await CommandDestination.preview(id, in: store)
        try await preview.append("More", in: store)
        XCTAssertEqual(view.selectedRange(), selection)
        XCTAssertEqual(view.string, "First\n\nLast\n\nMore\n")
        do {
            try await preview.append("Duplicate", in: store)
            XCTFail("Reused an old preview")
        } catch CommandDestination.Failure.changed {}
        view.undoManager?.undo()
        XCTAssertEqual(view.string, "First\n\nLast")
        _ = await store.sourceEditor.flushPendingDraft()
    }

    func testAppendOpensDestinationAndUsesEditorAutosave() async throws {
        let (store, id, url) = try fixture()
        defer { store.shutdownMonitoring() }
        store.sourceEditor.session.startAutosaving(after: .seconds(30))
        let window = mount(store)
        defer { window.contentView = nil }
        let preview = try await CommandDestination.preview(id, in: store)
        try await preview.append("Next", in: store)
        let view = try XCTUnwrap(store.sourceEditor.readingPosition.view)
        XCTAssertEqual(view.string, "Before\n\nNext\n")
        XCTAssertEqual(view.undoManager?.undoActionName, "Add to Note")
        await store.sourceEditor.session.flushAutosave()
        XCTAssertEqual(try Data(contentsOf: url), Data("Before\r\n\r\nNext\r\n".utf8))
    }

    func testTagPickerDoesNotOpenAnInactiveNoteUntilConfirmedAndKeepsItsLineEndings() async throws {
        let (store, id, url) = try fixture()
        defer { store.shutdownMonitoring() }
        store.sourceEditor.session.startAutosaving(after: .seconds(30))
        let window = mount(store)
        defer { window.contentView = nil }
        store.presentTagPicker(for: id)
        let request = try XCTUnwrap(store.tagRequest)
        let (note, _) = try await request.load(in: store)
        XCTAssertNil(store.currentDocumentID)
        XCTAssertFalse(store.canPresentWorkspaceSheet)
        XCTAssertEqual(try Data(contentsOf: url), Data("Before\r\n".utf8))
        try await note.addTag("travel/iceland", in: store)
        let view = try XCTUnwrap(store.sourceEditor.readingPosition.view)
        XCTAssertEqual(store.currentDocumentID, id)
        XCTAssertEqual(view.string, "Before\n\n#travel/iceland\n")
        XCTAssertEqual(view.undoManager?.undoActionName, "Add Tag")
        XCTAssertTrue(store.editorAfterSheet === view)
        store.tagRequest = nil
        store.restoreEditorAfterSheet()
        XCTAssertTrue(window.firstResponder === view)
        await store.sourceEditor.session.flushAutosave()
        XCTAssertEqual(try Data(contentsOf: url), Data("Before\r\n\r\n#travel/iceland\r\n".utf8))
    }

    func testAddTagUsesTheLiveBufferAndKeepsSelectionAndUndo() async throws {
        let (store, id, _) = try fixture("---\ntags: [Café]\n---\n\nThe coast\n\n#sea\n")
        defer { store.shutdownMonitoring() }
        store.sourceEditor.session.startAutosaving(after: .seconds(30))
        let window = mount(store)
        defer { window.contentView = nil }
        await openFromStore(id, in: store)
        let ready = await waitUntil {
            window.contentView?.layoutSubtreeIfNeeded()
            return store.sourceEditor.readingPosition.view != nil
        }
        XCTAssertTrue(ready)
        let view = try XCTUnwrap(store.sourceEditor.readingPosition.view)
        let selected = (view.string as NSString).range(of: "The coast")
        XCTAssertTrue(view.insertPlainLFText("Sunset #west", replacing: selected))
        let before = view.string
        let range = (before as NSString).range(of: "Sunset")
        view.setSelectedRange(range)
        let request = try XCTUnwrap(NoteTagRequest(id, in: store, tag: "nature"))
        let (note, options) = try await request.load(in: store)
        XCTAssertEqual(options.existing, ["café", "sea", "west"])
        XCTAssertTrue(options.suggestions("#West").rows.isEmpty)
        try await note.addTag(request.initialTag, in: store)
        XCTAssertTrue(view.string.hasSuffix("Sunset #west\n\n#sea #nature\n"))
        XCTAssertEqual(view.selectedRange(), range)
        do {
            try await note.addTag("other", in: store)
            XCTFail("Reused a stale picker")
        } catch CommandDestination.Failure.changed {}
        view.undoManager?.undo()
        XCTAssertEqual(view.string, before)
        XCTAssertEqual(view.selectedRange(), range)
        _ = await store.sourceEditor.flushPendingDraft()
    }

    func testTagPickerRejectsChangedNotesAndCancelledActions() async throws {
        let (store, id, url) = try fixture()
        defer { store.shutdownMonitoring() }
        let request = try XCTUnwrap(NoteTagRequest(id, in: store))
        let (note, _) = try await request.load(in: store)
        do {
            try await note.addTag("sky", in: store) { false }
            XCTFail("Continued a cancelled action")
        } catch CommandDestination.Failure.changed {}
        XCTAssertNil(store.currentDocumentID)
        try Data("Changed elsewhere".utf8).write(to: url, options: .atomic)
        do {
            try await note.addTag("sky", in: store)
            XCTFail("Edited another version")
        } catch CommandDestination.Failure.changed {}
        XCTAssertEqual(try Data(contentsOf: url), Data("Changed elsewhere".utf8))
        XCTAssertNil(store.currentDocumentID)
        XCTAssertNil(NoteTagRequest(DocumentID(libraryID: id.libraryID, relativePath: "Map.html"), in: store))
    }

    func testChecklistPreviewUsesOnlySelectionSurvivesAutosaveAndCanUndo() async throws {
        let (store, id, _) = try fixture("Private\n\nBring lens\nCheck tide\n\nHidden")
        defer { store.shutdownMonitoring() }
        store.sourceEditor.session.startAutosaving(after: .seconds(30))
        let window = mount(store)
        defer { window.contentView = nil }
        await openFromStore(id, in: store)
        let ready = await waitUntil {
            window.contentView?.layoutSubtreeIfNeeded()
            return store.sourceEditor.readingPosition.view != nil
        }
        XCTAssertTrue(ready)
        let view = try XCTUnwrap(store.sourceEditor.readingPosition.view)
        XCTAssertTrue(view.insertPlainLFText("New ", replacing: NSRange(location: 0, length: 0)))
        let original = view.string
        let body = "Bring lens\nCheck tide\n"
        for partial in ["ring lens\nCheck tide\n", "Bring lens\nCheck"] {
            view.setSelectedRange((original as NSString).range(of: partial))
            let snapshot = try await QuickOpenMaterial.capture(.text(QuickOpenTextInput.capture(.selection, in: store)), in: store)
            XCTAssertFalse(snapshot.outputs(for: .checklist).contains(.replace))
            XCTAssertFalse(snapshot.outputs(for: .meeting).contains(.replace))
            XCTAssertTrue(snapshot.outputs(for: .rewrite).contains(.replace))
        }
        view.setSelectedRange((original as NSString).range(of: body))
        let material = try await QuickOpenMaterial.capture(.text(QuickOpenTextInput.capture(.selection, in: store)), in: store)
        XCTAssertEqual(material.input.text, body)
        XCTAssertEqual(material.outputs.first, .replace)
        XCTAssertNil(store.utilityConfiguration)
        let result = QuickOpenChecklist.render(material.input.text)
        XCTAssertEqual(result, "- [ ] Bring lens\n- [ ] Check tide\n")
        XCTAssertEqual(view.string, original)
        await store.sourceEditor.session.flushAutosave()
        try await material.validateSource(in: store)
        let source = try XCTUnwrap(material.source)
        try await source.replaceSelection(with: result, in: store, action: "Replace Selection")
        XCTAssertEqual(view.string, original.replacingOccurrences(of: body, with: result))
        XCTAssertFalse(material.input.matches(store))
        view.undoManager?.undo()
        XCTAssertEqual(view.string, original)
        _ = await store.sourceEditor.flushPendingDraft()
    }

    func testPreviewSuggestsTheLatestTitleUntilItIsEdited() {
        var choices = QuickOpenReviewChoices()
        choices.suggest("Recap")
        choices.suggest("Decisions")
        XCTAssertEqual(choices.name, "Decisions")
        choices.name = "Monday"
        choices.suggest("Update")
        XCTAssertEqual(choices.name, "Monday")
    }

    func testReplacingIndentedLinesWithAQuoteKeepsWhitespaceInsideTheQuote() throws {
        let source = "\r\n    - Lens\n    - Camera  \r\n"
        let result = try XCTUnwrap(SavedCommand(format: .quote).localResult(source))
        XCTAssertEqual(QuickOpenChecklist.preservingBreaks(of: source, around: result, quote: true),
                       "\r\n>     - Lens\n>     - Camera  \r\n")
    }

    func testLocalChecklistPreservesCompletedItemsAndQuestionIsExplicit() async throws {
        let (store, _, _) = try fixture()
        defer { store.shutdownMonitoring() }
        XCTAssertEqual(QuickOpenChecklist.render("- [x] Check tide\r\n2) Pack lens\n\n+ Buy a map"),
                       "- [x] Check tide\n- [ ] Pack lens\n- [ ] Buy a map")
        XCTAssertEqual(QuickOpenChecklist.render("  \n "), "")
        XCTAssertEqual(QuickOpenChecklist.render("- Pack\n  - Lens\n☑ Charge\n☐ Confirm\n• Walk"),
                       "- [ ] Pack\n  - [ ] Lens\n- [x] Charge\n- [ ] Confirm\n- [ ] Walk")
        for left in ["", "\n", "\n\n", "\t\n  ", " \r\n\t\r\n", "  "] {
            for right in ["", "\n", "\n\n", "\n   \n", "\n  ", "\r\n\t\r\n", " "] {
                let original = left + "First" + right
                XCTAssertEqual(QuickOpenChecklist.render(original), left + "- [ ] First" + right)
                XCTAssertEqual(QuickOpenChecklist.preservingBreaks(of: original, around: "New\n"), left + "New" + right)
            }
        }
        let search = QuickOpenStore()
        search.query = "Blue hour?"
        XCTAssertEqual(QuickOpenQuery(search.query).mode, .files)
        search.query = "? When is the ferry?"
        XCTAssertEqual(search.list(in: store).first, .ask("When is the ferry?"))
        for query in [">utility model", ">questions and rewrites", ">rewrites"] {
            search.query = query
            let list = search.list(in: store)
            XCTAssertEqual(list.first, .settings(.suggestions), query)
            let matches = list.sections.flatMap(\.commands).filter { $0.id == .settings(.suggestions) }
            XCTAssertEqual(matches.map(\.title), ["Questions and Rewrites…"], query)
        }
        for query in [">checklist", ">turn selection into a checklist"] {
            search.query = query
            XCTAssertEqual(search.list(in: store).first, .compose(.checklist), query)
        }
        let memo = try await QuickOpenMaterial.capture(.dictation("Just my words."), in: store)
        XCTAssertEqual(memo.input.text, "Just my words.")
        XCTAssertNil(memo.source)
        XCTAssertFalse(memo.input.canReplace)
        XCTAssertNil(store.utilityConfiguration)
    }

    private func mount(_ store: AppStore) -> NSWindow {
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 640, height: 490), styleMask: .borderless, backing: .buffered, defer: true)
        window.contentView = NSHostingView(rootView: ReaderContainerView(store: store, reviewDraftSession: ReviewInspectorDraftSession())
            .environment(AppSceneCoordinator()))
        window.contentView?.layoutSubtreeIfNeeded()
        return window
    }
}
