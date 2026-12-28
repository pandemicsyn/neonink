@testable import NeonInkCore
import XCTest

final class MCPHTMLTextExtractorTests: XCTestCase {
    func testAnchorContextUsesVisibleTextAndExactClosingTag() {
        let links = MCPHTMLTextExtractor.extractLinks(from: """
        <a href="x.md"><abbr>API</abbr> <a_foo href="bad">reference</a_foo></A > outside
        <area href="map.md"> unrelated <a href="empty.md"/> more
        <a href="text.md"><span title="> </a>">2 < 3 &amp; 4 > 1</span>
        <script>if (a < b) x = "</a>"</script><!-- </a> --><template>hidden</template> end</a>
        """)
        XCTAssertEqual(links.map(\.context), ["API reference", "map.md", "empty.md", "2 < 3 & 4 > 1 end"])
    }

    func testAreaPreservesOuterAnchorContextAndSourceOrder() {
        let links = MCPHTMLTextExtractor.extractLinks(from: """
        <a href="x.md"><map><area href="y.md"></map><h3>Guide</h3><p>One<br>Two <![CDATA[&amp;]]></p></a>
        """)
        XCTAssertEqual(links.map(\.rawHref), ["x.md", "y.md"])
        XCTAssertEqual(links.map(\.context), ["Guide One Two &amp;", "y.md"])
    }

    func testAnchorContextRetainsSourceAndDisplayLimits() {
        let links = MCPHTMLTextExtractor.extractLinks(from: """
        <a href="fallback">\(String(repeating: " ", count: 512))outside</a>
        <a href="long">\(String(repeating: "x", count: 200))</a>
        """)
        XCTAssertEqual(links.map(\.context), ["fallback", String(repeating: "x", count: 160)])
    }

    func testAnchorSourceLimitCountsScalarsUpToTheExactBoundary() {
        for space in [" ", "\u{3000}"] {
            let links = MCPHTMLTextExtractor.extractLinks(from: """
            <a href="inside">\(String(repeating: space, count: 511))x</a>
            <a href="outside">\(String(repeating: space, count: 512))x</a>
            """)
            XCTAssertEqual(links.map(\.context), ["x", "outside"], "U+\(space.unicodeScalars.map { String($0.value, radix: 16) })")
        }
    }

    func testTemplateDoesNotSplitHeadingOrLine() {
        let result = MCPHTMLTextExtractor.extract(from: """
        <h1>Title <template><h2>Hidden</h2></template> Suffix</h1>
        <p>Before <template><div>Hidden<br></div></template> after</p>
        """, fallbackTitle: "")
        XCTAssertEqual(result.title, "Title Suffix")
        XCTAssertEqual(result.headings, ["Title Suffix"])
        XCTAssertEqual(result.visibleLines.map(\.text), ["Title Suffix", "Before after"])
    }

    func testHeadingAndLinkLinesUseOpeningTagsAcrossLineEndings() {
        for newline in ["\n", "\r\n", "\r"] {
            let source = [
                "<h1>", "Latency", "</h1>", "<a", "href=Plan.md>Plan</a>",
                "<!--", "hidden -->", "<a href=Next.md>Next</a>", "<h2", "class=x>Unclosed", "heading"
            ].joined(separator: newline)
            let result = MCPHTMLTextExtractor.extract(from: source, fallbackTitle: "")
            XCTAssertEqual(result.links.map(\.line), [4, 8])
            XCTAssertEqual(result.headings, ["Latency", "Unclosed heading"])
            XCTAssertEqual(result.visibleLines.first?.lineNumber, 1)
            XCTAssertEqual(result.visibleLines.last?.lineNumber, 9)
        }
    }
}
