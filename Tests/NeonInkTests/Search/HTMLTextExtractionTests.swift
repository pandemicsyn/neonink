@testable import NeonInkCore
import XCTest

final class HTMLTextExtractionTests: XCTestCase {
    private func checkExtraction(
        _ source: String, title: String = "Fallback", headings: [String] = [],
        body: String, links: [String] = [], images: [String] = [],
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
        XCTAssertEqual(targets, links + images, file: file, line: line)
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

    func testClosingTagsOnlyHonorQuotesAroundAttributeValues() {
        for suffix in [" '>", " title='>'>"] {
            let link = "<a href=Real.md>Real</a>"
            checkExtraction("<textarea>draft</textarea" + suffix + link, body: "draftReal", links: ["Real.md"])
            checkExtraction("<span>draft</span" + suffix + link, body: "draftReal", links: ["Real.md"])
        }
    }

    func testTemplateHeadTagsCannotChangeOuterVisibility() {
        checkExtraction(
            "<head><template></head></template><noscript><a href=Hidden.md>Hidden</a></noscript><p>Visible</p>",
            body: "Visible"
        )
        checkExtraction(
            "<body><template><head></template><noscript><a href=Real.md>Real</a></noscript>",
            body: "Real", links: ["Real.md"]
        )
    }

    func testLiteralLessThanStartsImplicitBody() {
        for text in ["< 5 items", "<"] {
            checkExtraction("<head><title>Bench</title>" + text, title: "Bench", body: text)
        }
    }

    func testTrailingSlashInUnquotedValueDoesNotEndScript() {
        for value in ["/assets/", "'/assets/'"] {
            checkExtraction(
                "<script data-base=\(value)>const marker = '<a href=Fake.md>fake</a>';</script><p><a href=Real.md>Visible</a></p>",
                body: "Visible", links: ["Real.md"]
            )
        }
        let source = "<script src=app.js /><a href=folder/>Visible</a>"
        checkExtraction(source, body: "Visible", links: ["folder/"])
        XCTAssertEqual(MCPHTMLTextExtractor.extractLinks(from: source).map(\.context), ["Visible"])
    }

    func testOnlyCompleteLinkAndImageTagNamesMatch() {
        checkExtraction(
            "<a_foo href=X.md>A</a_foo><area.extra href=Y.md><img_alt src=z.png><A href=Real.md>B</A><img src=real.png>",
            body: "AB", links: ["Real.md"], images: ["real.png"]
        )
    }

    func testLinksAndImagesUseTheirFirstMatchingAttribute() {
        checkExtraction(
            "<a src=Wrong.png title='>' href='First One.md' href=Second.md>A</a><img href=Wrong.md src=first.png src=\"second.png\"/>",
            body: "A", links: ["First One.md"], images: ["first.png"]
        )
    }

    func testTextareaDecodesLiteralTextAndResumesAfterExactClosingTag() {
        let example = "<a href=Fake.md>A</a><img src=fake.png></textarea_extra>"
        checkExtraction(
            "<textarea>\(example)&amp;</TEXTAREA><a href=Real.md>B</a><img src=real.png>",
            body: example + "&B", links: ["Real.md"], images: ["real.png"]
        )
    }

    func testHeadingBreakSeparatesWordsWhileEmphasisPreservesThem() {
        checkExtraction("<h1>O<em>ne</em><br>Two</h1>", title: "One Two", headings: ["One Two"], body: "")
    }

    func testCommonEntitiesDecodeOnceInMetadataTextAndTargets() {
        for word in ["Café", "Caf&#233;", "Caf&#xE9;", "Caf&eacute;"] {
            checkExtraction(
                "<title>\(word)</title><h1>\(word) 2&times;</h1><p>We&rsquo;re <a href='\(word).md'>&Eacute;</a> &amp;lt; &unknown;</p>",
                title: "Café", headings: ["Café 2×"], body: "We’re É &lt; &unknown;", links: ["Café.md"]
            )
        }
    }

    func testCandidateTargetsOnlyIncludeSelfOnRequest() {
        let library = LibraryRecord(displayName: "Notes", rootPath: "/synthetic/Notes")
        let source = DocumentID(libraryID: library.id, relativePath: "Plan.md")
        XCTAssertEqual(SearchLinkResolver.candidateTargets(forHref: "Plan.md", from: source, in: library), [])
        XCTAssertEqual(SearchLinkResolver.candidateTargets(forHref: "Plan.md", from: source, in: library, includeSelf: true), ["Plan.md"])
    }
}
