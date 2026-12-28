@testable import NeonInk
import XCTest

final class ResearchExcerptTests: XCTestCase {
    func testReadableExcerptsStayInOrder() {
        let excerpts = ["<img>", "<br>", "<main>First</main>", "<p></p>", "Second"]
        XCTAssertEqual(ResearchExcerpt.visibleText(excerpts), ["First", "Second"])
    }

    func testKeepsCaptionAndInlineText() {
        let excerpt = #"<sub>Image credit: <a title="a > b" href="https://example.org">A &amp; B</a></sub> H<sub>2</sub>O"#
        XCTAssertEqual(ResearchExcerpt.plainText(excerpt), "Image credit: A & B H2O")
    }

    func testPreservesComparisonsAngleURLsAndWhitespace() {
        let text = "  2 < 3 and 5 > 4\n\nx<y && z>0; if a<b and c>d\n<https://example.org/a?q=1&b=2>\n"
        XCTAssertEqual(ResearchExcerpt.plainText(text), text)
    }

    func testDecodesOnceAndLeavesInvalidEntitiesAlone() {
        let excerpt = "&lt;b&gt;&nbsp;&#39;&#x1F4DA;&amp;lt; &unknown; &#xD800; &#99999999999;"
        XCTAssertEqual(ResearchExcerpt.plainText(excerpt), "<b> '📚&lt; &unknown; &#xD800; &#99999999999;")
    }

    func testTruncatedAttributeAndAdjacentBlocks() {
        XCTAssertEqual(ResearchExcerpt.plainText("See <a href=\"https://sky.example"), "See ")
        XCTAssertEqual(ResearchExcerpt.plainText("Intro<p>Text</p><table><tr><td>A</td><td>B</td></tr></table>"), "Intro\nText\nA B")
    }

    func testKeepsLineBreaksBetweenBlocks() {
        XCTAssertEqual(ResearchExcerpt.plainText("<p>One</p> <p>Two</p>"), "One\nTwo")
        XCTAssertEqual(ResearchExcerpt.plainText("<p>One </p>\t<p> Two</p>"), "One\nTwo")
        let excerpt = "<p>One<BR />Two</p><p>Three</p>\nFour"
        XCTAssertEqual(ResearchExcerpt.plainText(excerpt), "One\nTwo\nThree\nFour")
    }
}
