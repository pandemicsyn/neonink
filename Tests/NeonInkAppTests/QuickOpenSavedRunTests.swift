import AppKit
@testable import NeonInk
import NeonInkCore
import NeonInkKit
import SwiftUI
import XCTest

@MainActor
final class QuickOpenSavedRunTests: XCTestCase, AppStoreFactoryTestSupport, BoolWaitUntilTestSupport {
    private let text = "Private heading\nPack boots\nCheck tide\n"

    private func fixture(_ contents: String? = nil) async throws -> (AppStore, DocumentID, URL) {
        let space = try makeEditorScratchWorkspace(prefix: "SavedRun", libraryName: "Trips", bindRoot: true)
        let id = DocumentID(libraryID: space.library.id, relativePath: "Plans.md")
        let url = try writeUTF8(contents ?? text, to: id.relativePath, in: space.libraryURL)
        let store = try makeStore(appSupportDir: space.stateURL.deletingLastPathComponent(), libraries: [space.library]).store
        try await scan(store, space.library)
        store.sourceEditor.session.startAutosaving(after: .seconds(30))
        return (store, id, url)
    }

    private func open(_ id: DocumentID, in store: AppStore) async throws -> (NSWindow, MarkdownSourceTextView) {
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 640, height: 490), styleMask: .borderless, backing: .buffered, defer: true)
        window.contentView = NSHostingView(rootView: ReaderContainerView(store: store, reviewDraftSession: ReviewInspectorDraftSession())
            .environment(AppSceneCoordinator()))
        await openFromStore(id, in: store)
        _ = await waitUntil {
            window.contentView?.layoutSubtreeIfNeeded()
            return store.sourceEditor.readingPosition.view != nil
        }
        return try (window, XCTUnwrap(store.sourceEditor.readingPosition.view))
    }

    func testNotePreviewRecognizesOnlyTheGeneratedSourceAndPreservesExtras() {
        let link = "[Source](<neonink://open?path=Blue%20hour.md&library=123>)"
        let markdown = "First line\n\n" + link + " · Friday · #trip"
        let preview = QuickOpenNotePreview(markdown: markdown, sourceLink: link, sourceName: "Blue hour.md")
        XCTAssertEqual(preview.sourceCaption(for: link[...]), "Blue hour.md")
        XCTAssertEqual(preview.sourceCaption(for: (link + " · Friday · #trip")[...]), "Blue hour.md · Friday · #trip")
        XCTAssertNil(preview.sourceCaption(for: "[Source](<https://example.org>)"))
        XCTAssertNil(preview.sourceCaption(for: (link + "extra")[...]))
        XCTAssertNil(QuickOpenNotePreview(markdown: markdown).sourceCaption(for: link[...]))
        XCTAssertEqual(preview.markdown, markdown)
    }

    func testFreshSelectionThenFormatThenExtrasAndExplicitReplacement() async throws {
        let (store, id, url) = try await fixture()
        defer { store.shutdownMonitoring() }
        let (window, view) = try await open(id, in: store)
        defer { window.contentView = nil }
        let command = SavedCommand(format: .quote, includeSource: true, includeDate: true, tag: "trip")
        view.setSelectedRange((text as NSString).range(of: "boots"))
        let first = try await QuickOpenMaterial.capture(for: command, in: store)
        XCTAssertEqual(first.input.text, "boots")
        XCTAssertFalse(first.outputs(for: .rewrite, command: command).contains(.replace))
        XCTAssertFalse(first.outputs(for: .rewrite, command: SavedCommand(tag: "trip")).contains(.replace))
        XCTAssertTrue(first.outputs(for: .rewrite, command: SavedCommand(format: .rewrite)).contains(.replace))
        view.setSelectedRange((text as NSString).range(of: "Check tide\n"))
        let second = try await QuickOpenMaterial.capture(for: command, in: store)
        XCTAssertFalse(first.input.matches(store))
        XCTAssertEqual(second.input.text, "Check tide\n")
        XCTAssertTrue(second.outputs(for: .rewrite, command: command).contains(.replace))
        XCTAssertEqual(second.defaultDestination(for: .rewrite, command: command, in: store), .undecided)
        XCTAssertFalse(second.outputs.contains(.undecided))
        XCTAssertNil(store.utilityConfiguration)
        let result = try await command.runLocally(text: second.input.text, checklistText: second.input.checklistText)
        XCTAssertEqual(result, "> Check tide")
        let date = Date(timeIntervalSince1970: 0)
        let link = try XCTUnwrap(second.input.sourceLink)
        let markdown = second.markdown(result, format: .rewrite, command: command, to: .replace, date: date)
        XCTAssertEqual(markdown, "> Check tide\n\n\(link) · \(date.formatted(.dateTime.year().month().day())) · #trip\n")
        XCTAssertEqual(view.string, text)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), text)
        try await second.validateSource(in: store)
        try await XCTUnwrap(second.source).replaceSelection(with: markdown, in: store, action: "Replace Selection")
        XCTAssertEqual(view.string, "Private heading\nPack boots\n" + markdown)
        view.undoManager?.undo()
        XCTAssertEqual(view.string, text)
        _ = await store.sourceEditor.flushPendingDraft()
    }

    func testChosenNoteNeverFallsBackAfterReplacementOrRevocation() async throws {
        let (store, id, url) = try await fixture()
        defer { store.shutdownMonitoring() }
        let rule = try XCTUnwrap(store.savedCommandDestination(for: id))
        let command = SavedCommand(input: .dictation, destination: rule)
        let preview = try await QuickOpenMaterial.capture(for: command, transcript: "New", in: store)
        XCTAssertTrue(preview.outputs.contains(.chosen))
        store.offlineLibraryIDs.insert(id.libraryID)
        do {
            try await preview.append("New", toChosen: command, in: store)
            XCTFail("Appended after losing access")
        } catch CommandDestination.Failure.changed {}
        store.offlineLibraryIDs.remove(id.libraryID)
        let handle = try FileHandle(forWritingTo: url)
        try handle.write(contentsOf: Data("Other".utf8))
        try handle.close()
        XCTAssertTrue(store.matchesSavedDestination(rule))
        do {
            try await preview.append("New", toChosen: command, in: store)
            XCTFail("Appended after an in-place revision")
        } catch CommandDestination.Failure.changed {}
        try Data(text.utf8).write(to: url, options: .atomic)
        do {
            try await preview.append("New", toChosen: command, in: store)
            XCTFail("Appended to a replacement with identical text")
        } catch CommandDestination.Failure.changed {}
        let retry = try await QuickOpenMaterial.capture(for: command, transcript: "More", in: store)
        XCTAssertNotNil(retry.chosen?.issue)
        XCTAssertFalse(retry.outputs.contains(.chosen))
        XCTAssertEqual(retry.defaultDestination(for: .original, command: command, in: store), .chosen)
        XCTAssertNil(store.currentDocumentID)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), text)
    }

    func testChosenNoteFollowsOnlyAnAutosaveOfThePinnedFile() async throws {
        for replaceExternally in [false, true] {
            let (store, id, url) = try await fixture()
            defer { store.shutdownMonitoring() }
            let rule = try XCTUnwrap(store.savedCommandDestination(for: id))
            let command = try store.savedCommands.save(SavedCommand(name: "Add", input: .dictation, destination: rule))
            let (window, view) = try await open(id, in: store)
            defer { window.contentView = nil }
            XCTAssertTrue(view.insertPlainLFText("My ", replacing: NSRange(location: 0, length: 0)))
            let preview = try await QuickOpenMaterial.capture(for: command, transcript: "New", in: store)
            let chosen = try XCTUnwrap(preview.chosen)
            XCTAssertTrue(chosen.writable)
            if replaceExternally { try Data(text.utf8).write(to: url, options: .atomic) }
            await store.sourceEditor.session.flushAutosave()
            XCTAssertEqual(chosen.matches(command, in: store), !replaceExternally)
            if !replaceExternally {
                try await preview.append("New", toChosen: command, in: store)
                XCTAssertEqual(view.string, "My " + text + "\nNew\n")
                view.undoManager?.undo()
                _ = await store.sourceEditor.flushPendingDraft()
            }
        }
    }

    func testCaptureAfterAutosaveUsesOnlyTheUpdatedPin() async throws {
        let (store, id, _) = try await fixture()
        defer { store.shutdownMonitoring() }
        let rule = try XCTUnwrap(store.savedCommandDestination(for: id))
        let command = try store.savedCommands.save(SavedCommand(name: "Add", input: .dictation, destination: rule))
        let (window, view) = try await open(id, in: store)
        defer { window.contentView = nil }
        XCTAssertTrue(view.insertPlainLFText("My ", replacing: NSRange(location: 0, length: 0)))
        await store.sourceEditor.session.flushAutosave()
        try await scan(store, XCTUnwrap(store.library(for: id.libraryID)))
        var edited = try XCTUnwrap(store.savedCommands.commands.first { $0.id == command.id })
        edited.name = "Edited"
        edited.format = .quote
        try store.savedCommands.save(edited)

        let refreshed = command.refreshingPin(in: store)
        XCTAssertNotEqual(refreshed.destination, rule)
        var expected = command
        expected.destination = edited.destination
        XCTAssertEqual(refreshed, expected)
        var unrelated = command
        unrelated.id = UUID()
        XCTAssertEqual(unrelated.refreshingPin(in: store), unrelated)
        guard case let .chosen(_, root, number) = rule else { return XCTFail("Missing destination") }
        unrelated = command
        unrelated.destination = .chosen(DocumentID(libraryID: id.libraryID, relativePath: "Other.md"), root: root, fileNumber: number)
        XCTAssertEqual(unrelated.refreshingPin(in: store), unrelated)
        unrelated.destination = .chosen(id, root: LibraryRootIdentity(systemNumber: root.systemNumber, fileNumber: root.fileNumber &+ 1),
                                        fileNumber: number)
        XCTAssertEqual(unrelated.refreshingPin(in: store), unrelated)
        let run = try await QuickOpenMaterial.capture(for: refreshed, transcript: "New", in: store)
        XCTAssertEqual(run.chosen?.note?.text, "My " + text)
        try await run.append("New", toChosen: refreshed, in: store)
        XCTAssertEqual(view.string, "My " + text + "\nNew\n")
        view.undoManager?.undo()
        _ = await store.sourceEditor.flushPendingDraft()
    }

    func testAgentSaveRequiresExplicitDestinationRecheck() async throws {
        let (store, id, url) = try await fixture()
        defer { store.shutdownMonitoring() }
        let library = try XCTUnwrap(store.library(for: id.libraryID))
        let rule = try XCTUnwrap(store.savedCommandDestination(for: id))
        let command = try store.savedCommands.save(SavedCommand(name: "Add", input: .dictation, destination: rule))
        var preview = try await QuickOpenMaterial.capture(for: command, transcript: "New", in: store)
        _ = try MCPWriteService.apply(
            library: library, path: id.relativePath, expectedRevision: sha256(text),
            content: "Agent\n", sectionID: "intro", preview: false, stateURL: store.persistence.fileURL,
            resolveSection: { data, _ in 0..<data.count }, reauthorize: { library }
        )
        try await scan(store, library)
        let refreshed = command.refreshingPin(in: store)
        XCTAssertNotEqual(refreshed.destination, rule)
        do {
            try await preview.append("New", toChosen: command, in: store)
            XCTFail("Appended without checking the agent’s revision")
        } catch CommandDestination.Failure.changed {}
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "Agent\n")
        XCTAssertFalse(try XCTUnwrap(preview.chosen).matches(refreshed, in: store))
        preview.chosen = try await QuickOpenChosenNote.pin(refreshed.destination, in: store)
        XCTAssertEqual(preview.chosen?.note?.text, "Agent\n")
        XCTAssertTrue(try XCTUnwrap(preview.chosen).matches(refreshed, in: store))
        let fresh = try await QuickOpenMaterial.capture(for: refreshed, transcript: "More", in: store)
        XCTAssertTrue(fresh.outputs.contains(.chosen))
    }

    func testFreshDictationIsRequiredAndOnlyRecipeSettingsSurvive() async throws {
        let (store, _, _) = try await fixture()
        defer { store.shutdownMonitoring() }
        var command = SavedCommand.recipe(from: .meeting, instruction: QuickOpenFormat.meeting.instruction, dictated: true, destination: .current)
        XCTAssertEqual(command.format, .meeting)
        XCTAssertEqual(command.input, .dictation)
        XCTAssertEqual(command.destination, .current)
        command.name = "Recap"
        try store.savedCommands.save(command)
        for words in ["First recording", "Second recording"] {
            let run = try await QuickOpenMaterial.capture(for: command, transcript: words, in: store)
            XCTAssertEqual(run.input.text, words)
            XCTAssertNil(run.source)
            XCTAssertFalse(run.outputs.contains(.current))
            XCTAssertEqual(run.defaultDestination(for: .original, command: command, in: store), .current)
            do {
                _ = try await QuickOpenMaterial.capture(for: command, in: store)
                XCTFail("Reused the previous recording")
            } catch SavedCommand.RunFailure.empty {}
        }
        store.savedCommands.reload()
        XCTAssertEqual(store.savedCommands.commands, [command])
        let custom = SavedCommand.recipe(from: .meeting, instruction: "Only agreed actions", dictated: true, destination: .clipboard)
        XCTAssertEqual(custom.modelInstruction, "Only agreed actions")
        XCTAssertEqual(custom.destination, .clipboard)
        let local = SavedCommand.recipe(from: .checklist, instruction: "Ignored", dictated: false, destination: .replace)
        XCTAssertTrue(local.instructions.isEmpty)
        XCTAssertEqual(local.destination, .ask)
        XCTAssertEqual(local.input, .selection)
    }
}

private struct UnusedKeys: SuggestionKeyStore {
    func load() async throws -> String? { XCTFail("Unexpected key request"); return nil }
    func replace(with key: String?) async throws { XCTFail("Unexpected key update") }
}

private actor RunUtility: SuggestionProvider, UtilityProvider {
    private(set) var requests: [[String: String]] = []

    func reply(to request: SuggestionRequest, allowed: @escaping @MainActor () -> Bool) async throws -> String {
        XCTFail("Unexpected autocomplete")
        return ""
    }

    func complete(_ prompt: String, system: String, within timeout: Duration, allowed: @escaping @MainActor () -> Bool) async throws -> String {
        guard await allowed() else { throw CancellationError() }
        requests.append(try JSONDecoder().decode([String: String].self, from: Data(prompt.utf8)))
        return "Answer"
    }
}

extension QuickOpenSavedRunTests {
    private func installUtility(in store: AppStore, for id: DocumentID) throws -> RunUtility {
        let provider = RunUtility()
        let library = try XCTUnwrap(store.library(for: id.libraryID))
        let service = SuggestionService(stateURL: store.persistence.fileURL, keys: UnusedKeys(), external: [.codex: provider],
                                        registeredRoot: { _ in library.rootIdentity },
                                        liveRoot: { _ in LibraryRootIdentity.capture(at: library.rootURL) }, isWord: { _ in true })
        store.suggestionService = service
        return provider
    }

    func testFeedbackUsesTheChosenCommentAndPassagesOnlyAndStaysInDrafts() async throws {
        let passage = "Keep the original index available"
        let earlier = "# Plan\n\n" + passage + " until launch.\n\nUnrelated text."
        let current = "# Plan\n\n" + passage + " for 24 hours.\n\nUnrelated text."
        let (store, id, url) = try await fixture(current)
        defer { store.shutdownMonitoring() }
        XCTAssertTrue(store.setMCPAccessLevel(.readOnly, for: id.libraryID))
        let authority = DocumentRevisionAuthority(revision: sha256(earlier), revisionGeneration: 1)
        let anchor = try captureAnchor(in: earlier, quote: passage, surface: .markdownSource, revision: authority.revision)
        await store.waitForNoteHistory()
        let history = try XCTUnwrap(store.revisionReviewStore)
        _ = try await history.captureBaselineIfNeeded(documentID: id, expected: authority, current: authority,
                                                      sourceText: earlier, trigger: .commentCreated)
        _ = try await store.privateNoteStore.createNote(documentID: id, anchor: anchor, body: "Private reminder")
        _ = try await store.sharedCommentStore.startThread(documentID: id, anchor: anchor, body: "How long?")
        store.openDocument(id, recordHistory: false, userInitiated: false)
        await flushDocumentWork(store)
        let inputs = try await QuickOpenFeedbackInput.choices(in: store).inputs
        let command = SavedCommand(input: .feedback, format: .followUp, destination: .privateDraft)
        let run = try await QuickOpenMaterial.capture(for: command, feedback: XCTUnwrap(inputs.first), in: store)
        XCTAssertEqual(run.outputs, [.privateDraft])
        XCTAssertNil(run.input.sourceLink)
        let provider = try installUtility(in: store, for: id)
        try store.suggestionService.configureUtility(WritingChoice(kind: .codex), libraries: [id.libraryID])
        let instruction = try XCTUnwrap(command.modelInstruction)
        let config = try XCTUnwrap(store.utilityConfiguration)
        let answer = try await run.transform(in: store, using: config, libraryID: id.libraryID, instruction: instruction) { true }
        let requests = await provider.requests
        let expected = "Shared comment\nHow long?\n\nEarlier passage\n\(passage) until launch.\n\nCurrent passage\n\(passage) for 24 hours."
        XCTAssertEqual(requests, [["instruction": instruction, "text": expected]])
        try QuickOpenCreation.keepDraft(answer, in: store)
        XCTAssertEqual(store.noteDrafts.active?.buffer.text, "Answer")
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), current)
        let threads = try await store.sharedCommentStore.threads(for: id)
        XCTAssertEqual(threads.map(\.isResolved), [false])
    }

    func testUtilitySharesOnlyTheRequestedInputAndRejectsChangedSourceOrGrant() async throws {
        let (store, id, url) = try await fixture()
        defer { store.shutdownMonitoring() }
        let (window, view) = try await open(id, in: store)
        defer { window.contentView = nil }
        let provider = try installUtility(in: store, for: id)
        let service = store.suggestionService
        let choice = WritingChoice(kind: .codex)
        try service.configureUtility(choice, libraries: [id.libraryID])
        let config = try XCTUnwrap(store.utilityConfiguration)
        view.setSelectedRange((text as NSString).range(of: "boots"))
        let selection = SavedCommand(format: .rewrite, instructions: "Shorten", includeSource: true, tag: "trip")
        var note = selection
        note.input = .note
        var speech = selection
        speech.input = .dictation
        let selected = try await QuickOpenMaterial.capture(for: selection, in: store)
        let whole = try await QuickOpenMaterial.capture(for: note, in: store)
        let dictated = try await QuickOpenMaterial.capture(for: speech, transcript: "Spoken words", in: store)
        XCTAssertTrue(selected.outputs.contains(.replace))
        XCTAssertFalse(whole.outputs.contains(.replace))
        XCTAssertFalse(dictated.outputs.contains(.replace))
        let instruction = try XCTUnwrap(selection.modelInstruction)
        func send(_ run: QuickOpenMaterial) async throws -> String {
            try await run.transform(in: store, using: config, libraryID: id.libraryID, instruction: instruction) { true }
        }
        for run in [selected, whole, dictated] {
            let result = try await send(run)
            XCTAssertEqual(result, "Answer")
        }
        let other = DocumentID(libraryID: id.libraryID, relativePath: "Other.md")
        let origin = try await selected.sourcePin(leavingFor: other, in: store)
        XCTAssertEqual(origin?.matches(store), true)
        try Data("Changed".utf8).write(to: url, options: .atomic)
        XCTAssertEqual(origin?.matches(store), false)
        do {
            try await selected.validateSource(in: store)
            XCTFail("Accepted the previous answer for a changed source")
        } catch CommandDestination.Failure.changed {}
        do {
            _ = try await send(selected)
            XCTFail("Sent text after a change on disk")
        } catch CommandDestination.Failure.changed {}
        try service.pauseUtility()
        try service.configureUtility(choice, libraries: [id.libraryID])
        do {
            _ = try await send(dictated)
            XCTFail("Reused consent after revoking and restoring access")
        } catch UtilityRequest.Failure.access {}
        let requests = await provider.requests
        XCTAssertEqual(requests, ["boots", text, "Spoken words"].map { ["instruction": "Shorten", "text": $0] })
    }
}
