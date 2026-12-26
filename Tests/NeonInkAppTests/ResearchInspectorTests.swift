import Foundation
@testable import NeonInk
import NeonInkCore
import NeonInkKit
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
}
