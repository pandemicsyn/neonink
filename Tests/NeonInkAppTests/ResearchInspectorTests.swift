import Foundation
@testable import NeonInk
import NeonInkCore
import NeonInkKit
import SwiftUI
import XCTest

private actor SearchSpy: WorkspaceResearch {
    private(set) var queries: [String] = []
    private(set) var libraries: [UUID] = []
    private var released = false
    private var paused: CheckedContinuation<Void, Never>?

    func search(query: String, libraryID: UUID, requester: ResearchRequester) async throws -> [ResearchSource] {
        guard case .reader = requester else { throw CocoaError(.userCancelled) }
        queries.append(query)
        libraries.append(libraryID)
        if query == "first", queries.count == 1, !released { await withCheckedContinuation { paused = $0 } }
        return [ResearchSource(url: URL(string: "https://example.org")!, title: query),
                ResearchSource(url: URL(fileURLWithPath: "/tmp/local"), title: "Local file")]
    }

    func resume() { released = true; paused?.resume(); paused = nil }

    func preview(url _: URL, libraryID _: UUID) async throws -> ResearchSource {
        throw CocoaError(.userCancelled)
    }
}

@MainActor
final class ResearchInspectorTests: XCTestCase, BoolWaitUntilTestSupport {
    func testResultAnnouncements() {
        XCTAssertEqual(ResearchInspector.resultAnnouncement(0), "No sources found.")
        XCTAssertEqual(ResearchInspector.resultAnnouncement(1), "Found 1 source.")
        XCTAssertEqual(ResearchInspector.resultAnnouncement(2), "Found 2 sources.")
    }

    func testLocalizedResearchLimits() {
        for (identifier, unchanged, edited, invalid) in [("ar_EG@numbers=arab", "٥٫٠٠", "٥٫٢٣", "٥٫٢٣٤"), ("de-DE", "5,00", "5,23", "5,234")] {
            let locale = Locale(identifier: identifier)
            XCTAssertEqual(5.0.formatted(.number.locale(locale).precision(.fractionLength(2))), unchanged)
            XCTAssertEqual(ResearchSettingsView.limitCents(unchanged, locale: locale), 500)
            XCTAssertEqual(ResearchSettingsView.limitCents(edited, locale: locale), 523)
            XCTAssertNil(ResearchSettingsView.limitCents(invalid, locale: locale))
        }
        for invalid in ["²", "10000.01", "-1", "1,000"] {
            XCTAssertNil(ResearchSettingsView.limitCents(invalid, locale: Locale(identifier: "en-US")))
        }
    }

    func testCopyCitationFeedbackTracksWritesAndExpiresOnlyCurrentConfirmation() async throws {
        let text = "Private note. Project Aurora glows."
        let document = LoadedDocument(id: DocumentID(libraryID: UUID(), relativePath: "sky.md"),
                                      fileURL: URL(fileURLWithPath: "/tmp/sky.md"), format: .markdown,
                                      fileSizeBytes: Int64(text.utf8.count), sourceText: text, isTruncatedExcerpt: false,
                                      parsedDocument: nil, outline: [], fallbackReason: nil, parseDiagnostics: [])
        let research = PassageResearch(document: document, visible: text, selection: (text as NSString).range(of: "Project Aurora"),
                                       generation: 1, viewport: nil)
        let source = ResearchSource(url: URL(string: "https://sky.example")!, title: "Sky")
        research.results = [source, source]
        research.message = "Previous placement guidance"
        research.copyCitation(source, at: 0) { link in
            XCTAssertEqual(link, "[Sky](https://sky.example)")
            return true
        }
        XCTAssertEqual(research.citationResult, .copied)
        XCTAssertNil(research.message)
        let first = try XCTUnwrap(research.feedbackID)
        research.copyCitation(source, at: 1) { _ in true }
        XCTAssertEqual(research.resultIndex, 1)
        XCTAssertNotEqual(research.feedbackID, first)
        let second = try XCTUnwrap(research.feedbackID)
        let superseded = try XCTUnwrap(research.copyTimer)
        research.copyCitation(source, at: 1) { _ in true }
        XCTAssertNotEqual(research.feedbackID, second)
        await superseded.value
        XCTAssertTrue(superseded.isCancelled)
        XCTAssertEqual(research.citationResult, .copied)
        research.message = "Previous placement guidance"
        research.copyCitation(source, at: 0) { _ in false }
        XCTAssertNil(research.message)
        let failure = try XCTUnwrap(research.feedbackID)
        research.copyCitation(source, at: 0) { _ in false }
        XCTAssertNotEqual(research.feedbackID, failure)
        XCTAssertEqual(research.citationResult, .copyFailed)
        XCTAssertEqual(research.resultIndex, 0)
        let expiring = PassageResearch(document: document, visible: text, selection: research.selection,
                                       generation: 1, viewport: nil)
        expiring.copyCitation(source, at: 0, confirmationDuration: .zero) { _ in true }
        XCTAssertEqual(expiring.citationResult, .copied)
        let timer = try XCTUnwrap(expiring.copyTimer)
        await timer.value
        XCTAssertNil(expiring.citationResult)
        XCTAssertEqual(research.citationResult, .copyFailed)
        research.copyCitation(source, at: 0) { _ in true }
        research.query = "Another search"
        XCTAssertNil(research.feedbackID)
        XCTAssertNil(research.citationResult)
    }

    func testEscapedCitationTitlesAllowDuplicatesAndAdditionalSources() throws {
        let second = ResearchSource(url: URL(string: "https://second.example")!, title: "Second")
        for text in ["Green", "- Green"] {
            let range = NSRange(location: 0, length: text.utf16.count)
            for title in ["Aurora | NASA", "Aurora < 100 km", "Aurora [PDF]", #"Aurora \]"#] {
                let source = ResearchSource(url: URL(string: "https://sky.example")!, title: title)
                let cited = try XCTUnwrap(ResearchCitation.edit(in: text, range: range, source: source)).applying(to: text)
                XCTAssertTrue(CitationPlacement.allows(range, in: cited))
                XCTAssertNil(ResearchCitation.edit(in: cited, range: range, source: source))
                XCTAssertNotNil(ResearchCitation.edit(in: cited, range: range, source: second))
            }
            for suffix in [" | column", " <span>", #" [a\\|b](url)"#, #" [a\\<b](url)"#, " [[wiki]]", #" [a\\]](url)"#, #" [a\\[[](url)"#] {
                XCTAssertFalse(CitationPlacement.allows(range, in: text + suffix))
            }
        }
    }

    func testEditedQueryOnlyAndLateCancellation() async throws {
        let spy = SearchSpy()
        let text = "Private note. Project Aurora glows."
        let document = LoadedDocument(id: DocumentID(libraryID: UUID(), relativePath: "sky.md"),
                                      fileURL: URL(fileURLWithPath: "/tmp/sky.md"), format: .markdown,
                                      fileSizeBytes: Int64(text.utf8.count), sourceText: text, isTruncatedExcerpt: false,
                                      parsedDocument: nil, outline: [], fallbackReason: nil, parseDiagnostics: [])
        let research = PassageResearch(document: document, visible: text, selection: (text as NSString).range(of: "Project Aurora"),
                                       generation: 1, viewport: nil)
        XCTAssertEqual(research.query, "Project Aurora")
        research.query = "first"
        let initial = await spy.queries
        XCTAssertTrue(initial.isEmpty)
        let first = try XCTUnwrap(research.search(using: spy))
        addTeardownBlock {
            first.cancel()
            await spy.resume()
            await first.value
        }
        guard await waitUntil(condition: { await spy.queries == ["first"] }) else {
            return XCTFail("The first reader query never reached the research service")
        }
        research.query = "Why green?"
        let next = try XCTUnwrap(research.search(using: spy))
        await next.value
        await spy.resume()
        await first.value
        let queries = await spy.queries
        let libraries = await spy.libraries
        XCTAssertEqual(queries, ["first", "Why green?"])
        XCTAssertEqual(libraries, [document.id.libraryID, document.id.libraryID])
        XCTAssertEqual(research.results?.map(\.title), ["Why green?"])
        research.query = "  "
        XCTAssertNil(research.results)
        XCTAssertNil(research.search(using: spy))
    }

    func testCitationMatchesOnlyUnambiguousRenderedWordsAndEscapesTitles() throws {
        let text = "# 🪐\n\nGreen light."
        let visible = "Green light."
        let selection = NSRange(location: 0, length: visible.utf16.count)
        XCTAssertNil(ResearchCitation.target(in: text + text, visible: visible, selection: selection))
        XCTAssertNil(ResearchCitation.target(in: "Changed", visible: visible, selection: selection))
        let range = try XCTUnwrap(ResearchCitation.target(in: text, visible: visible, selection: selection))
        let source = ResearchSource(url: URL(string: "https://example.org/a(b)")!, title: "Sky]\n[Guide")
        let edit = try XCTUnwrap(ResearchCitation.edit(in: text, range: range, source: source))
        let cited = edit.applying(to: text)
        XCTAssertEqual(cited, text + " [Sky\\] \\[Guide](https://example.org/a%28b%29)")
        XCTAssertNil(ResearchCitation.edit(in: cited, range: range, source: source))
        XCTAssertFalse(ResearchCitation.isWebSource(ResearchSource(url: URL(string: "https://user:pass@example.org")!, title: "")))
    }

    func testResearchMenuRoutesCommandReturnToQueryWhileEditing() throws {
        _ = NSApplication.shared
        var searches = 0
        var returns = 0
        let menu = NSHostingMenu(rootView: ResearchReturnCommand(submit: { searches += 1 }, editing: true, canReturn: true) {
            returns += 1
        })
        menu.update()
        let key = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
                                                 timestamp: 0, windowNumber: 0, context: nil, characters: "\r",
                                                 charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
        XCTAssertTrue(menu.performKeyEquivalent(with: key))
        XCTAssertEqual(searches, 1)
        XCTAssertEqual(returns, 0)
    }

    func testBulletPlacementRequiresLiteralSingleLineText() throws {
        let source = ResearchSource(url: URL(string: "https://sky.example")!, title: "Sky")
        for marker in ["-", "*", "+"] {
            let bullet = marker + "  Green 🌌"
            for selection in [bullet, "Green 🌌"] {
                let range = (bullet as NSString).range(of: selection)
                let edit = try XCTUnwrap(ResearchCitation.edit(in: bullet, range: range, source: source))
                XCTAssertEqual(edit.applying(to: bullet), bullet + " [Sky](https://sky.example)")
            }
        }
        for text in ["- [ ] Green", "- [x] Green", "- **Green**", "- `Green`", "- [Green](url)",
                     "- [[Green]]", "- Green | Blue", "- Green\n  continued", "- Parent\n  - Green",
                     "> - Green", "1. Green", "    - Green", "~~~\n- Green\n~~~", "- Green\n- Blue"] {
            let range = (text as NSString).range(of: text)
            XCTAssertNil(ResearchCitation.edit(in: text, range: range, source: source), text)
            if !text.hasSuffix("- Blue") {
                XCTAssertNil(ResearchCitation.edit(in: text, range: (text as NSString).range(of: "Green"), source: source), text)
            }
        }
        XCTAssertNil(ResearchCitation.edit(in: "- Green", range: NSRange(location: 0, length: 2), source: source))
    }

    func testUnsafeTargetsAndAdjacentDuplicates() throws {
        let quote = "Green light"
        let visible = "Green light is oxygen. Green light is a signal."
        XCTAssertNil(ResearchCitation.target(in: "**Green** light is oxygen. Green light is a signal.", visible: visible,
                                             selection: (visible as NSString).range(of: quote)))
        let source = ResearchSource(url: URL(string: "https://sky.example")!, title: "Sky")
        for text in ["[guide](url)", "![guide](url)", "[[guide]]", "`guide`", "~~~\nguide\n~~~",
                     "---\ntitle: guide\n---\nBody", "<!-- guide -->", "    guide", "**guide**"] {
            XCTAssertNil(ResearchCitation.edit(in: text, range: (text as NSString).range(of: "guide"), source: source), text)
        }
        let paragraph = "First. Another claim. [Sky](https://sky.example)"
        let first = NSRange(location: 0, length: 6)
        let edit = try XCTUnwrap(ResearchCitation.edit(in: paragraph, range: first, source: source))
        XCTAssertNil(ResearchCitation.edit(in: edit.applying(to: paragraph), range: first, source: source))
    }

    func testFolderCreationTemporarilyRevealsSidebarDuringResearch() {
        var columns = WorkspaceColumns()
        columns.visibility = .all
        columns.reserveResearchSpace(true)
        columns.reserveInspectorSpace(false, creating: true)
        XCTAssertEqual(columns.visibility, .all)
        columns.reserveInspectorSpace(false)
        XCTAssertEqual(columns.visibility, .detailOnly)
        columns.reserveResearchSpace(false)
        XCTAssertEqual(columns.visibility, .all)
    }

    func testResearchRestoresColumnsAcrossResizeAndManualChanges() {
        var columns = WorkspaceColumns()
        columns.visibility = .all
        columns.reserveInspectorSpace(true)
        columns.reserveResearchSpace(true)
        columns.reserveInspectorSpace(false)
        columns.reserveResearchSpace(false)
        XCTAssertEqual(columns.visibility, .all)
        columns.reserveResearchSpace(true)
        columns.visibility = .doubleColumn
        columns.reserveResearchSpace(false)
        XCTAssertEqual(columns.visibility, .doubleColumn)
    }
}
