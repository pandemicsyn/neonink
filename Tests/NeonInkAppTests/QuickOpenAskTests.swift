import Foundation
@testable import NeonInk
import NeonInkCore
import NeonInkKit
import NeonInkLinks
import SwiftUI
import XCTest

final class QuickOpenAskTests: XCTestCase, AppStoreFactoryTestSupport {
    private let library = UUID()

    private func read(_ text: String, path: String = "A.md", revision: String = "r1",
                      inode: UInt64 = 10, root: UInt64 = 1) -> HumanMarkdownReadResult {
        .init(data: Data(text.utf8), revision: revision, canonicalRelativePath: path, onDiskFileName: path,
              filesystemIdentity: .init(systemNumber: 1, fileNumber: inode), modifiedAt: nil,
              rootIdentity: .init(systemNumber: 1, fileNumber: root))
    }

    private func source(_ path: String, _ text: String) throws -> AskExcerpt {
        try XCTUnwrap(AskExcerpt(id: DocumentID(libraryID: library, relativePath: path),
                                 libraryName: "Trips", read: read(text, path: path), terms: [], allowFallback: true))
    }

    @MainActor
    func testLocalSearchHonorsScopeExclusionsAndRevocation() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let allowed = LibraryRecord(displayName: "Trips", rootPath: base.path, exclusions: ["Private"],
                                    rootIdentity: LibraryRootIdentity.capture(at: base))
        let index = try SearchIndex(databaseURL: base.appendingPathComponent("index.sqlite"))
        for (id, path, text) in [(allowed.id, "A.md", "Frame"), (allowed.id, "B.md", "Frame shutter"),
                                 (allowed.id, "Private/C.md", "Frame shutter"), (UUID(), "D.md", "Frame shutter")] {
            try await index.upsert(SearchRecord(libraryID: id, relativePath: path, revision: "r", title: path,
                                                headings: [], body: text, outboundLinks: []))
        }
        let terms = ["frame", "shutter"]
        let hits = try await AskSession.candidates(index: index, libraries: [allowed], terms: terms) { true }
        XCTAssertEqual(hits.map(\.relativePath), ["B.md", "A.md"])
        try await index.upsert(SearchRecord(libraryID: allowed.id, relativePath: "Z.md", revision: "r",
                                            title: "Frame", headings: [], body: "Other", outboundLinks: []))
        let ranked = try await AskSession.candidates(index: index, libraries: [allowed], terms: ["frame"]) { true }
        XCTAssertEqual(ranked.first?.relativePath, "Z.md")
        var checks = 0
        do {
            _ = try await AskSession.candidates(index: index, libraries: [allowed], terms: terms) {
                checks += 1
                return checks == 1
            }
            XCTFail("Search continued after revocation")
        } catch is CancellationError {
            XCTAssertEqual(checks, 2)
        }
    }

    func testExtractsMatchingSavedPassageAndHighlightAfterUnicode() throws {
        let terms = AskExcerpt.terms("Which frame did we pick? Frame?")
        XCTAssertEqual(terms, ["frame", "pick"])
        let id = DocumentID(libraryID: library, relativePath: "A.md")
        let file = read(String(repeating: "💡", count: 700) + " Frame 17 " + String(repeating: "a", count: 900))
        let excerpt = try XCTUnwrap(AskExcerpt(id: id, libraryName: "Trips", read: file, terms: terms, allowFallback: false))
        XCTAssertEqual(excerpt.text.count, 520)
        XCTAssertEqual(excerpt.passage.snippetSegments().first(where: \.isHighlighted)?.text, "Frame")
        XCTAssertNil(AskExcerpt(id: id, libraryName: "Trips", read: read("unrelated"), terms: terms, allowFallback: false))
        XCTAssertNil(AskExcerpt(id: id, libraryName: "Trips", read: read("  "), terms: terms, allowFallback: true))
    }

    @MainActor
    func testStaleSearchHitNeverSubstitutesAnUnrelatedOpeningPassage() async throws {
        let space = try makeEditorScratchWorkspace(prefix: "Ask", libraryName: "Trips", bindRoot: true)
        let library = space.library
        let opening = "A different note now occupies this path."
        try writeUTF8(opening, to: "Plans.md", in: space.libraryURL)
        try writeUTF8("Meet at noon.", to: "Ferry.md", in: space.libraryURL)
        try writeUTF8("Ferry tickets for two.", to: "Tickets.md", in: space.libraryURL)
        let store = try makeStore(appSupportDir: space.stateURL.deletingLastPathComponent(), libraries: [library]).store
        defer { store.shutdownMonitoring() }
        try await scan(store, library)
        try store.suggestionService.configureUtility(WritingChoice(kind: .codex), libraries: [library.id])
        let index = try await store.searchCoordinator.openIndex().index
        // Model the interval between another app saving a file and the next index update.
        for (path, revision) in [("Plans.md", "old"), ("Ferry.md", sha256("Meet at noon.")), ("Tickets.md", "old")] {
            try await index.upsert(SearchRecord(libraryID: library.id, relativePath: path, revision: revision, title: path,
                                                headings: [], body: "Ferry", outboundLinks: []))
        }
        let session = AskSession(store: store, question: "Which ferry?")
        session.refresh()
        try await waitFor { !session.busy }
        XCTAssertEqual(Set(session.excerpts.map(\.id.relativePath)), ["Ferry.md", "Tickets.md"])
        XCTAssertFalse(try XCTUnwrap(session.submission).sources.contains { $0.text == opening })
    }

    func testAgentCitationChecksTheQuotedMarkdown() throws {
        let reply = try AskAgentReply.parse("""
        {"answer":"At noon [1]","sources":[{"library_id":"\(library)","path":"A.md","quote":"Meet at noon."}]}
        """)
        let source = try XCTUnwrap(reply.sources.first)
        let id = DocumentID(libraryID: source.library_id, relativePath: source.path)
        let excerpt = try XCTUnwrap(AskExcerpt(id: id, libraryName: "Trips", read: read("# Ferry\nMeet at noon."), quote: source.quote))
        XCTAssertEqual(AskAnswer(text: reply.answer, sources: [excerpt]).citations, [1])
        XCTAssertNil(AskExcerpt(id: id, libraryName: "Trips", read: read("Meet at sunset."), quote: source.quote))
        XCTAssertThrowsError(try AskAgentReply.parse("No source metadata"))
    }

    func testCitationRequiresUniqueRenderedLine() throws {
        let text = "# Shoot plan\n\nWe picked **frame 17** for the print.\nNext line."
        let excerpt = try XCTUnwrap(AskExcerpt(id: DocumentID(libraryID: library, relativePath: "A.md"),
                                               libraryName: "Iceland", read: read(text), terms: ["frame"], allowFallback: false))
        let line = "We picked frame 17 for the print."
        let rendered = "Other frame. 🧊\n" + line
        XCTAssertEqual(excerpt.renderedRange(in: rendered as NSString), (rendered as NSString).range(of: line))
        XCTAssertNil(excerpt.renderedRange(in: (rendered + line) as NSString))
        XCTAssertNil(excerpt.renderedRange(in: "Other frame."))
        for prefix in ["- ", "- [ ] ", "* ", "> ", "1. ", "| Time | "] {
            let value = try XCTUnwrap(AskExcerpt(id: excerpt.id, libraryName: "Iceland", read: read(prefix + line),
                                                 terms: ["frame"], allowFallback: false))
            XCTAssertEqual(value.renderedRange(in: rendered as NSString), (rendered as NSString).range(of: line))
        }
    }

    func testQuestionContractionsDoNotSelectUnrelatedPassages() {
        XCTAssertEqual(AskExcerpt.terms("What’s the plan for Friday's meeting?"), ["plan", "friday", "meeting"])
        XCTAssertEqual(AskExcerpt.terms("Which S train?"), ["s", "train"])
        XCTAssertEqual(AskExcerpt.terms("Which 'S' train?"), ["s", "train"])
        XCTAssertEqual(AskExcerpt.terms("Why don't we take the ferry?"), ["take", "ferry"])
        XCTAssertEqual(AskExcerpt.terms("Why won’t it start?"), ["start"])
        XCTAssertEqual(AskExcerpt.terms("Didn't Don book?"), ["don", "book"])
    }

    func testWordStartsAndMostDistinctTermsWin() throws {
        let id = DocumentID(libraryID: library, relativePath: "A.md")
        let gap = String(repeating: "x ", count: 400)
        let file = read("scar " + gap + "car " + gap + "scar car ferry")
        let excerpt = try XCTUnwrap(AskExcerpt(id: id, libraryName: "Trips", read: file, terms: ["car", "ferry"], allowFallback: false))
        XCTAssertTrue(excerpt.text.hasSuffix("scar car ferry"))
        XCTAssertTrue(excerpt.summary.contains("car ferry"))
        XCTAssertLessThan(excerpt.summary.count, 50)
        let priority = try XCTUnwrap(AskExcerpt(id: id, libraryName: "Trips",
                                                read: read("Lake plans\n" + String(repeating: "Pack ", count: 50) + "\n\n## Last ferry\nMeet at the pier."),
                                                terms: ["ferry", "lake"], allowFallback: false))
        XCTAssertEqual(priority.summary, "Last ferry · Meet at the pier.")
        XCTAssertTrue(priority.text.hasPrefix("Lake plans"))
        let plan = try XCTUnwrap(AskExcerpt(id: id, libraryName: "Trips",
                                            read: read(gap + "lake " + String(repeating: "x ", count: 200) + "planning"),
                                            terms: ["planning", "lake", "plan"], allowFallback: false))
        XCTAssertTrue(plan.text.hasSuffix("planning"))
        XCTAssertEqual(plan.passage.snippetSegments().first(where: \.isHighlighted)?.text, "planning")
        XCTAssertEqual(excerpt.highlight.location, excerpt.text.utf16.count - "car ferry".utf16.count)
        XCTAssertNil(AskExcerpt(id: id, libraryName: "Trips", read: read("scar"), terms: ["car"], allowFallback: false))
        let titleHit = try XCTUnwrap(AskExcerpt(id: id, libraryName: "Trips", read: read("# Trip plan\n\nOperators"),
                                                terms: ["ferry"], allowFallback: true))
        XCTAssertEqual(titleHit.passage.snippetSegments().first(where: \.isHighlighted)?.text, "Trip")
    }

    func testRefreshAndExplicitReuse() {
        let original = AskSearchInput(question: "When?", keywords: "", currentOnly: false, document: nil)
        let next = AskSearchInput(question: "Where?", keywords: "", currentOnly: false, document: nil)
        XCTAssertTrue(original.accepts(original, reusing: false, configurationCurrent: true))
        XCTAssertFalse(original.accepts(next, reusing: false, configurationCurrent: true))
        XCTAssertTrue(original.accepts(next, reusing: true, configurationCurrent: true))
        XCTAssertFalse(original.accepts(next, reusing: true, configurationCurrent: false))
        for input in [AskSearchInput(question: "When?", keywords: "ferry", currentOnly: false, document: nil),
                      AskSearchInput(question: "When?", keywords: "", currentOnly: true, document: nil),
                      AskSearchInput(question: "When?", keywords: "", currentOnly: false, document: DocumentID(libraryID: library, relativePath: "B.md"))] {
            XCTAssertFalse(original.accepts(input, reusing: true, configurationCurrent: true))
        }
    }

    @MainActor
    func testKeyErrorSurvivesConfigurationChange() {
        XCTAssertEqual(AskSession.failure(SuggestionError.key) { false }, SuggestionError.key.localizedDescription)
        XCTAssertEqual(AskSession.failure(CancellationError()) { false }, AskSession.stale)
        XCTAssertNil(AskSession.failure(CancellationError()) { true })
    }

    func testPinnedReadRechecksSavedTextAndRegistration() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let notes = base.appendingPathComponent("Notes")
        try FileManager.default.createDirectory(at: notes, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let file = notes.appendingPathComponent("Test.md")
        try Data("First".utf8).write(to: file)
        let record = LibraryRecord(displayName: "Notes", rootPath: notes.path, rootIdentity: LibraryRootIdentity.capture(at: notes))
        let state = PersistenceStore(fileURL: base.appendingPathComponent("Profile/state.json"))
        try state.save(AppStateSnapshot(libraries: [record]))
        let id = DocumentID(libraryID: record.id, relativePath: "Test.md")
        func load() throws -> HumanMarkdownReadResult {
            try AskExcerpt.read(id, library: record, state: state.fileURL)
        }
        let excerpt = try XCTUnwrap(AskExcerpt(id: id, libraryName: "Notes", read: load(), terms: [], allowFallback: true))
        XCTAssertEqual(excerpt.text, "First")
        try Data("Second".utf8).write(to: file)
        XCTAssertFalse(try excerpt.matches(load()))
        try state.save(AppStateSnapshot(libraries: []))
        XCTAssertThrowsError(try load())
    }

    func testRejectsReplacementsEvenWithIdenticalContent() throws {
        let excerpt = try source("A.md", "Original")
        XCTAssertTrue(excerpt.matches(read("Original")))
        XCTAssertFalse(excerpt.matches(read("Changed", revision: "r2")))
        XCTAssertFalse(excerpt.matches(read("Original", inode: 2)))
        XCTAssertFalse(excerpt.matches(read("Original", root: 2)))
        XCTAssertFalse(excerpt.matches(read("Original", path: "B.md")))
    }

    func testOnlySelectedTextAndExplicitContextLeaveThePanel() throws {
        let a = try source("A.md", "One")
        let b = try source("B.md", "Two")
        let answer = AskAnswer(text: "Earlier [1]", sources: [b, a])
        func submit(_ sources: [AskExcerpt], include: Bool = false, question: String = " Why? ") -> AskSubmission? {
            AskSubmission(question: question, sources: sources, previous: answer, includePrevious: include)
        }
        XCTAssertEqual(submit([b])?.request, .ask(question: "Why?", excerpts: ["Two"], followUp: nil))
        XCTAssertEqual(submit([b, a], include: true)?.request, .ask(question: "Why?", excerpts: ["Two", "One"], followUp: "Earlier [1]"))
        XCTAssertNil(submit([a], include: true))
        XCTAssertNil(submit([a, b], include: true))
        XCTAssertNil(submit([]))
        XCTAssertNil(submit([a], question: "  "))
        XCTAssertNil(submit([a], question: String(repeating: "💡", count: 1001)))
    }

    func testOnlyInRangeCitationsBecomeLocalLinks() throws {
        let a = try source("A.md", "One")
        let b = try source("B (draft).md", "Two")
        let answer = AskAnswer(text: "See [2] [3] [2] [0] [01] [1](https://example.com) ![1] <img src=x> [[1]]", sources: [a, b])
        XCTAssertEqual(answer.citations, [2])
        XCTAssertEqual(AskAnswer(text: "[1][2]", sources: [a, b]).citations, [1, 2])
        XCTAssertEqual(AskAnswer(text: "[1][2, 3]", sources: [a, b, a]).citations, [1, 2, 3])
        XCTAssertEqual(AskAnswer(text: "[2, 1, 3]", sources: [a, b]).citations, [2, 1])
        XCTAssertTrue(AskAnswer(text: "[1][ref] [2](url)", sources: [a, b]).citations.isEmpty)
        let markdown = answer.markdown
        XCTAssertFalse(markdown.contains("](https:"))
        XCTAssertFalse(markdown.contains("<img"))
        XCTAssertFalse(markdown.contains("A.md"))
        let link = try XCTUnwrap(NoteLink(library: library, path: b.id.relativePath, heading: nil).url)
        XCTAssertTrue(markdown.hasSuffix("[2](\(link.absoluteString))"))
        XCTAssertTrue(AskAnswer(text: "No evidence [9]", sources: [a]).citations.isEmpty)
    }

    @MainActor
    func testWindowKeepsDraftAndRequiresExplicitReplacement() throws {
        let space = try makeEditorScratchWorkspace(prefix: "Ask", libraryName: "Trips", bindRoot: true)
        let store = try makeStore(appSupportDir: space.stateURL.deletingLastPathComponent(), libraries: [space.library]).store
        defer { store.shutdownMonitoring() }
        store.beginAsk("Frame")
        let session = try XCTUnwrap(store.askSession)
        session.dictate("seventeen?")
        session.hide()
        XCTAssertEqual(session.surface, .hidden)
        store.beginAsk("Another question?")
        XCTAssertTrue(store.askSession === session)
        XCTAssertEqual(session.question, "Frame seventeen?")
        XCTAssertEqual(session.pendingQuestion, "Another question?")
        session.resolveDraft(replace: false)
        XCTAssertNil(session.pendingQuestion)
        XCTAssertEqual(session.question, "Frame seventeen?")
        store.beginAsk("New question")
        session.resolveDraft(replace: true)
        XCTAssertEqual(session.question, "New question")
        XCTAssertNil(session.submission)
        let command = SavedCommand(name: "New", input: .question, format: .rewrite, instructions: "Summarize.")
        session.startSeparate("", command: command)
        session.resume("Unrelated")
        XCTAssertNil(session.recipe)
        session.startSeparate("Recipe draft", command: command)
        session.startSeparate("Voice", command: nil)
        session.closeConversation()
        XCTAssertEqual(session.question, "Recipe draft")
        XCTAssertEqual(session.recipe, command)
        store.endAsk()
        XCTAssertNil(store.askSession)
        store.beginAsk("")
        XCTAssertEqual(store.askSession?.question, "")
        let fresh = try XCTUnwrap(store.askSession)
        XCTAssertFalse(fresh.expireIfIdle(at: fresh.lastInteraction.addingTimeInterval(1799)))
        XCTAssertTrue(fresh.expireIfIdle(at: fresh.lastInteraction.addingTimeInterval(1800)))
        XCTAssertNil(store.askSession)
    }

    @MainActor
    func testTwoSourcesFollowUpAndRevocation() async throws {
        let space = try makeEditorScratchWorkspace(prefix: "Ask", libraryName: "Iceland", bindRoot: true)
        let other = try makeEditorScratchWorkspace(prefix: "Excluded", libraryName: "Journal", bindRoot: true)
        let library = space.library
        try writeUTF8("Frame 17 for the print.", to: "Plan.md", in: space.libraryURL)
        try writeUTF8("Frame 29 at noon.", to: "Log.md", in: space.libraryURL)
        try writeUTF8("Frame secret-426", to: "Private.md", in: other.libraryURL)
        let store = try makeStore(appSupportDir: space.stateURL.deletingLastPathComponent(), libraries: [library, other.library]).store
        defer { store.shutdownMonitoring() }
        let provider = AskFixture()
        let tool = try XCTUnwrap(WritingChoice.options(.codex).last)
        store.suggestionService.alternateTools[tool] = provider
        try store.suggestionService.configureUtility(WritingChoice(kind: .codex, tool: tool), libraries: [library.id])
        let index = try await store.searchCoordinator.openIndex().index
        for folder in [library, other.library] {
            try await scan(store, folder)
            for note in store.documentsByLibrary[folder.id] ?? [] {
                try await index.upsert(SearchRecord(libraryID: folder.id, relativePath: note.id.relativePath, revision: "r",
                                                    title: "Frame", headings: [], body: "Frame", outboundLinks: []))
            }
        }
        store.beginAsk("Which frame?")
        let session = try XCTUnwrap(store.askSession)
        session.refresh()
        try await waitFor { !session.busy }
        XCTAssertEqual(session.selected.count, 2)
        session.send()
        try await waitFor { !session.busy }
        let answer = try XCTUnwrap(session.answer)
        XCTAssertEqual(answer.citations, [1, 2])
        let plan = try XCTUnwrap(answer.sources.first { $0.id.relativePath == "Plan.md" })
        let log = try XCTUnwrap(answer.sources.first { $0.id.relativePath == "Log.md" })
        store.readerContainerWidth = 900
        store.selectInspector(.outline, pin: true)
        session.open(plan)
        await store.loadTask?.value
        XCTAssertEqual(store.currentDocumentID, plan.id)
        XCTAssertTrue(store.showsAskInspector)
        XCTAssertNil(session.origin)
        store.selectInspector(.review)
        XCTAssertFalse(store.showsAskInspector)
        store.beginAsk("")
        session.open(plan)
        await store.loadTask?.value
        XCTAssertEqual(session.origin?.documentID, plan.id)
        session.open(log)
        await store.loadTask?.value
        XCTAssertEqual(session.origin?.documentID, plan.id)
        NeonInkCommands.performToggleInspectorCommand(on: store)
        XCTAssertEqual(session.surface, .hidden)
        XCTAssertEqual(store.pinnedInspector, .outline)
        store.beginAsk("")
        session.open(plan)
        await store.loadTask?.value
        XCTAssertEqual(session.origin?.documentID, log.id)
        session.followUp()
        session.dictate("Why not frame 29?")
        session.reuseSources = true
        XCTAssertNil(session.submission?.context)
        session.includePrevious = true
        session.open(log)
        await store.loadTask?.value
        XCTAssertFalse(session.needsRefresh)
        XCTAssertEqual(session.submission?.context, answer.text)
        session.send()
        try await waitFor { provider.prompts.count == 2 }
        store.openDocument(plan.id)
        await store.loadTask?.value
        XCTAssertEqual(session.submission?.context, answer.text)
        XCTAssertTrue(session.busy)
        XCTAssertFalse(session.expireIfIdle(at: session.lastInteraction.addingTimeInterval(1801)))
        session.hide()
        XCTAssertNil(session.origin)
        provider.finish()
        await Task.yield()
        XCTAssertNil(session.answer)
        XCTAssertFalse(provider.prompts.joined().contains("secret-426"))
        XCTAssertTrue(try XCTUnwrap(provider.prompts.last).contains(answer.text))
        XCTAssertEqual(session.history.count, 1)
        store.beginAsk("")
        XCTAssertEqual(session.question, "Why not frame 29?")
        session.currentOnly = true
        session.refresh()
        try await waitFor { !session.busy }
        XCTAssertEqual(session.selected.map(\.id), [plan.id])
        session.send()
        try await waitFor { provider.prompts.count == 3 }
        store.openDocument(log.id)
        await store.loadTask?.value
        provider.finish("Still frame 17 [1]")
        try await waitFor { !session.busy }
        XCTAssertEqual(session.answer?.text, "Still frame 17 [1]")
        try writeUTF8("Different content", to: "Log.md", in: space.libraryURL)
        session.open(try XCTUnwrap(answer.sources.first { $0.id.relativePath == "Log.md" }))
        XCTAssertNotNil(session.notice)
        XCTAssertEqual(session.surface, .sheet)
        try store.suggestionService.pauseUtility()
        store.beginAsk("")
        XCTAssertTrue(session.history.isEmpty)
        XCTAssertNil(session.previous)
        XCTAssertNil(session.submission)
        XCTAssertEqual(provider.prompts.count, 3)
    }
}

@MainActor
private final class AskFixture: SuggestionProvider, UtilityProvider {
    var prompts: [String] = []
    private var continuation: CheckedContinuation<String, Never>?

    func reply(to request: SuggestionRequest, allowed: @escaping @MainActor () -> Bool) async throws -> String {
        throw CancellationError()
    }

    func complete(_ prompt: String, system: String, within timeout: Duration, allowed: @escaping @MainActor () -> Bool) async throws -> String {
        guard allowed() else { throw CancellationError() }
        prompts.append(prompt)
        if prompts.count == 1 { return "Frame 17 [1] [2]" }
        return await withCheckedContinuation { continuation = $0 }
    }

    func finish(_ reply: String = "Too late") {
        continuation?.resume(returning: reply)
        continuation = nil
    }
}

extension QuickOpenAskTests {
    @MainActor
    func testReviewLocalPhotoAndUndo() async throws {
        let space = try makeEditorScratchWorkspace(prefix: "AskReview", libraryName: "Iceland", bindRoot: true)
        let library = space.library
        let id = DocumentID(libraryID: library.id, relativePath: "Lists/Print.md")
        let url = try writeUTF8("Prints\n", to: id.relativePath, in: space.libraryURL)
        try writeUTF8("Frame 17 for the print.\n\n![Wide](frame%2017.png)\n\n![Remote](https://example.org/frame.png)", to: "Plan.md", in: space.libraryURL)
        try writeUTF8("Frame 29 at noon.", to: "Log.md", in: space.libraryURL)
        let asset = space.libraryURL.appendingPathComponent("frame 17.png")
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 2, bitsPerSample: 8,
                                                    samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                                    bytesPerRow: 0, bitsPerPixel: 0))
        let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        try data.write(to: asset)
        let store = try makeStore(appSupportDir: space.stateURL.deletingLastPathComponent(), libraries: [library]).store
        defer { store.shutdownMonitoring() }
        let provider = AskFixture()
        let tool = try XCTUnwrap(WritingChoice.options(.codex).last)
        store.suggestionService.alternateTools[tool] = provider
        try store.suggestionService.configureUtility(WritingChoice(kind: .codex, tool: tool), libraries: [library.id])
        let index = try await store.searchCoordinator.openIndex().index
        try await scan(store, library)
        for path in ["Log.md", "Plan.md"] {
            try await index.upsert(SearchRecord(libraryID: library.id, relativePath: path, revision: "r",
                                                title: "Frame", headings: [], body: "Frame", outboundLinks: []))
        }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 650), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: ReaderContainerView(store: store, reviewDraftSession: ReviewInspectorDraftSession()))
        defer { window.contentView = nil }
        window.layoutIfNeeded()
        store.beginAsk("Earlier draft")
        let session = try XCTUnwrap(store.askSession)
        let command = try store.savedCommands.save(SavedCommand(name: "Print", input: .question, format: .rewrite,
                                                                instructions: "Write one line.", includeSource: true, choosePhoto: true))
        session.startSeparate("", command: command)
        XCTAssertNil(session.submission)
        session.dictate("Which frame?")
        session.refresh()
        try await waitFor { !session.busy }
        session.send()
        try await waitFor { !session.busy }
        XCTAssertTrue(provider.prompts.first?.contains("Write one line.") == true)
        XCTAssertFalse(provider.prompts.joined().contains("Earlier draft"))
        let answer = try XCTUnwrap(session.answer)
        XCTAssertTrue(AskAddition.candidates(for: answer, in: store).contains(id))
        let photos = await AskPhoto.discover(in: library, sources: answer.sources, state: store.persistence.fileURL)
        XCTAssertEqual(photos.map(\.path), ["frame 17.png"])
        let photo = try XCTUnwrap(photos.first)
        let configuration = try XCTUnwrap(session.configuration)
        let old = try await CommandDestination.preview(id, in: store)
        let stale = AskAddition(answer: answer, configuration: configuration, destination: old, photo: nil, links: false)
        try "External edit\n".write(to: url, atomically: true, encoding: .utf8)
        do { try await stale.apply(in: session); XCTFail("Stale destination") } catch {}
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "External edit\n")
        try "Prints\n".write(to: url, atomically: true, encoding: .utf8)
        try await scan(store, library)
        let destination = try await CommandDestination.preview(id, in: store)
        let proposal = AskAddition(answer: answer, configuration: configuration, destination: destination, photo: photo, links: true)
        let markdown = try XCTUnwrap(proposal.markdown)
        XCTAssertTrue(markdown.hasSuffix("![Photo](../frame%2017.png)"))
        XCTAssertTrue(markdown.contains("[Iceland / Plan.md](neonink://"))
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "Prints\n")
        try await proposal.apply(in: session)
        let view = try XCTUnwrap(store.sourceEditor.readingPosition.view)
        XCTAssertEqual(view.string, "Prints\n\n" + markdown + "\n")
        do { try await proposal.apply(in: session); XCTFail("Duplicate append") } catch {}
        view.undoManager?.undo()
        XCTAssertEqual(view.string, "Prints\n")
        try data.write(to: asset, options: .atomic)
        XCTAssertFalse(photo.matches(library))
        XCTAssertFalse(proposal.current(in: session))
        let plain = AskAddition(answer: answer, configuration: configuration, destination: destination, photo: nil, links: false)
        XCTAssertFalse(try XCTUnwrap(plain.markdown).contains("]("))
        try store.suggestionService.pauseUtility()
        XCTAssertFalse(plain.current(in: session))
        session.surface = .beside
        session.restoreDraft()
        XCTAssertEqual(session.surface, .beside)
        XCTAssertEqual(session.question, "Earlier draft")
        XCTAssertNil(session.recipe)
        XCTAssertNil(session.answer)
        XCTAssertNil(session.submission)
    }

    func testQuestionRecipeRequiresFreshInputAndAnExistingNote() throws {
        let legacy = SavedCommand(name: "Old")
        let encoded = try JSONEncoder().encode(legacy)
        XCTAssertFalse(String(decoding: encoded, as: UTF8.self).contains("choosePhoto"))
        XCTAssertEqual(try JSONDecoder().decode(SavedCommand.self, from: encoded), legacy)
        var command = SavedCommand(name: "New", input: .question, format: .rewrite, instructions: "Summarize.", choosePhoto: true)
        XCTAssertEqual(try command.validated(against: []), command)
        var options = SavedCommandOptionsMemory()
        var draft = command
        options.changeInput(.selection, in: &draft)
        XCTAssertNil(draft.choosePhoto)
        XCTAssertTrue(draft.instructions.isEmpty)
        options.changeInput(.question, in: &draft)
        XCTAssertEqual(command, draft)
        command.destination = .newNote
        XCTAssertThrowsError(try command.validated(against: []))
        command.destination = .ask
        command.instructions = " "
        XCTAssertThrowsError(try command.validated(against: []))
    }
}

@MainActor
extension QuickOpenAskTests {
    func testOnlyLocalReferencesAndUnambiguousNotes() throws {
        let chosen = try source("Print list.md", "The plan")
        let other = try source("Old/Print list.md", "The earlier plan")
        let request = "Add it to my print list with a photo."
        XCTAssertEqual(AskAddition.suggestedNote(in: [chosen.id], question: request), chosen.id)
        XCTAssertNil(AskAddition.suggestedNote(in: [chosen.id, other.id], question: request))
        XCTAssertTrue(AskAddition.accepts(AskAnswer(text: "Frame 17 [1]", sources: [chosen])))
        XCTAssertTrue(AskAddition.accepts(AskAnswer(text: "24 / 7, under < 5 s", sources: [chosen])))
        for text in ["Frame 17 [2]", "[1](https://example.org)", "![alt](a.png)", "`sh example`", "/tmp/example", "https://example.org"] {
            XCTAssertFalse(AskAddition.accepts(AskAnswer(text: text, sources: [chosen])), text)
        }
    }
}
