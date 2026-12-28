@testable import NeonInkCore
@testable import NeonInkRendering
import XCTest

final class MarkdownPrefilterTests: XCTestCase {
    func testByteScansAgreeWithFoundationSearches() {
        let samples = ["", "#", "# a", "a#b", "#é", "#1", "#_", "#-", "# é", "#中", "#🌊", "#\u{301}", "##tag", "x #", "#²", "#Ⅷ", "é#\n#",
                       "neonink://open?", "NEONINK://OPEN?x", "neonin\u{212A}://open?", "http://open", "://open", "neonink://Open?a", ":://open?",
                       "[[", "[ [", "é[[a]]", "]["]
        for text in samples {
            XCTAssertEqual(MarkdownPrefilter.hasTagCandidate(text), text.range(of: #"#([\p{L}\p{N}_-])"#, options: .regularExpression) != nil, text)
            XCTAssertEqual(MarkdownPrefilter.hasWikiMarker(text), text.contains("[["), text)
            // Other schemes may pass here. DocumentLoader checks the scheme itself.
            XCTAssertEqual(MarkdownPrefilter.mayHaveNoteLink(text), text.range(of: "://open?", options: .caseInsensitive) != nil, text)
        }
    }

    func testSnippetMatchesCollapsingTheWholeBlock() {
        let words = String(repeating: "word \n\t é🌊 e\u{301} 👩‍👩‍👧 ", count: 80)
        let samples = ["", "  \n", " a  b\u{A0}c ", words, String(repeating: "x", count: 140), String(repeating: "x", count: 141),
                       String(repeating: "x", count: 139) + "e\u{301}y", String(repeating: "e\u{301}\u{302}", count: 200),
                       String(repeating: "👩‍👩‍👧", count: 160), String(repeating: "a ", count: 300),
                       "e" + String(repeating: "\u{301}", count: 200_000) + "z", String(repeating: "x", count: 140) + "   "]
        for text in samples {
            let whole = text.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
            XCTAssertEqual(MarkdownDocumentRenderer.makePlainTextSnippet(from: text), String(whole.prefix(140)))
        }
    }
}
