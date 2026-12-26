import Foundation
@testable import NeonInk
import NeonInkCore
import NeonInkKit
import SwiftUI
import XCTest

private actor SearchSpy: WorkspaceResearch {
    private(set) var queries: [String] = []
    private(set) var libraries: [UUID] = []
    private var paused: CheckedContinuation<Void, Never>?

    func search(query: String, libraryID: UUID, requester: ResearchRequester) async throws -> [ResearchSource] {
        guard case .reader = requester else { throw CocoaError(.userCancelled) }
        queries.append(query)
        libraries.append(libraryID)
        if query == "first" { await withCheckedContinuation { paused = $0 } }
        return [ResearchSource(url: URL(string: "https://example.org")!, title: query),
                ResearchSource(url: URL(fileURLWithPath: "/tmp/local"), title: "Local file")]
    }

    func resume() { paused?.resume(); paused = nil }

    func preview(url _: URL, libraryID _: UUID) async throws -> ResearchSource {
        throw CocoaError(.userCancelled)
    }
}

@MainActor
final class ResearchInspectorTests: XCTestCase {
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
        while await spy.queries.isEmpty { await Task.yield() }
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
