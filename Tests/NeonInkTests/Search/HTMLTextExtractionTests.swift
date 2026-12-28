@testable import NeonInkCore
import XCTest

final class HTMLTextExtractionTests: XCTestCase {
    private func checkExtraction(
        _ source: String, title: String = "Fallback", headings: [String] = [],
        body: String, links: [String] = [],
        file: StaticString = #filePath, line: UInt = #line
    ) {
        var targets: [String] = []
        let record = HTMLRecordExtractor.extract(source: source, fallbackTitle: "Fallback", includeImages: true) {
            targets.append($0)
        }
        let mcp = MCPHTMLTextExtractor.extract(from: source, fallbackTitle: "Fallback")
        XCTAssertEqual(record.title, title, file: file, line: line)
        XCTAssertEqual(mcp.title, title, file: file, line: line)
        XCTAssertEqual(record.headings, headings, file: file, line: line)
        XCTAssertEqual(mcp.headings, headings, file: file, line: line)
        XCTAssertEqual(record.body, body, file: file, line: line)
        XCTAssertEqual(mcp.visibleLines.map(\.text), headings + body.split(separator: "\n").map(String.init), file: file, line: line)
        XCTAssertEqual(targets, links, file: file, line: line)
        XCTAssertEqual(mcp.links.map(\.rawHref), links, file: file, line: line)
    }

    func testBodyStartsAtFirstHeadingOrTextAfterMetadata() {
        let head = """
        <html><head><title>Bench</title><meta charset=utf-8>
        <template><h1>Hidden</h1></template><style>hidden</style><!-- comment -->
        <noscript><a href=Hidden.md>Hidden</a></noscript>
        """
        for boundary in ["</head><body>", ""] {
            checkExtraction(
                head + boundary + "<h1>Latency</h1><p>See <a href='Plan.md'>plan</a></p>",
                title: "Bench", headings: ["Latency"], body: "See plan", links: ["Plan.md"]
            )
        }
        checkExtraction(head + "Plain text", title: "Bench", body: "Plain text")
    }

    func testCommonEntitiesDecodeOnceInMetadataTextAndTargets() {
        for word in ["Café", "Caf&#233;", "Caf&#xE9;", "Caf&eacute;"] {
            checkExtraction(
                "<title>\(word)</title><h1>\(word) 2&times;</h1><p>We&rsquo;re <a href='\(word).md'>&Eacute;</a> &amp;lt; &unknown;</p>",
                title: "Café", headings: ["Café 2×"], body: "We’re É &lt; &unknown;", links: ["Café.md"]
            )
        }
    }
}
