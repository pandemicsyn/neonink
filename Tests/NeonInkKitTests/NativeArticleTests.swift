import Foundation
import Markdown
import NeonInkCore
@testable import NeonInkKit
import XCTest

final class NativeArticleTests: XCTestCase {
    private let url = URL(string: "https://news.example.com/notes/one")!

    private func parse(_ html: String) throws -> ResearchSource {
        try NativeArticleExtractor.parse(Data(html.utf8), url: url)
    }

    func testExcerptUsesOriginalProseAndNestedItemsSurvive() throws {
        let page = try parse("<article><p>AT&amp;T $5 [1]</p><ul><li>A</li><ul><li>B</li></ul></ul><table><tr><td>Row</td><td>Value</td></tr></table></article>")
        let prose = try XCTUnwrap(page.excerpts.first)
        XCTAssertTrue(prose.hasPrefix("AT&T $5 [1]"))
        XCTAssertTrue(CollectedMarkdown.quotedExcerpt(prose).hasPrefix(#"> AT&amp;T \$5 \[1\]"#))
        let markdown = try XCTUnwrap(page.markdown)
        XCTAssertTrue(markdown.contains("  - B"))
        XCTAssertTrue(markdown.contains("Row Value"))
    }

    func testStaticArticleWithRelativeLinksMetadataAndCode() throws {
        let page = try parse("""
        <title>Site</title><meta name=author content="Zoë &amp; Sam">
        <meta property="article:published_time" content="2026-01-01">
        <meta property="og:site_name" content="Notes">
        <main><nav>Menu</nav><article><h1>Roll <em>back</em></h1>
        <h2>Steps</h2><p>See <a href="../guide(a)?a=1&amp;b=2">the guide</a>.
        <p>Run <code>a`b</code>.</p><pre><code>  1 &lt; 2
        ```
        </code></pre></article>Other stories</main>
        """)
        XCTAssertEqual(page.url, url)
        XCTAssertEqual(page.title, "Roll back")
        XCTAssertEqual(page.author, "Zoë & Sam")
        XCTAssertEqual(page.publisher, "Notes")
        XCTAssertEqual(page.publishedDate, "2026-01-01")
        XCTAssertEqual(page.markdown, """
        # Roll back

        ## Steps

        See [the guide](<https://news.example.com/guide(a)?a=1&b=2>).

        Run ``a`b``.

        ````
          1 < 2
        ```
        ````
        """)
    }

    func testSkipsActiveHiddenAndUnsafeContent() throws {
        let page = try parse("""
        <main><aside>omit</aside><form>omit</form><div hidden>omit</div><script>omit</script>
        <img src="https://example.com/pixel"><iframe>omit</iframe>
        <p><a href="jav&#x61;script:alert(0)">plain</a> <a href="http://127.1">private</a>
        ![trap](file:///secret) &lt;img src=x&gt; !<a href="/path">link</a></p></main>
        """)
        let body = try XCTUnwrap(page.markdown)
        XCTAssertFalse(body.contains("omit"))
        XCTAssertFalse(body.contains("pixel"))
        XCTAssertFalse(body.contains("!["))
        XCTAssertFalse(body.contains("<img"))
        XCTAssertTrue(body.hasPrefix("plain private"))
        XCTAssertTrue(body.hasSuffix("[link](<https://news.example.com/path>)"))
        XCTAssertNil(try parse("<title>Only</title><script>nothing</script>").markdown)
    }

    func testImageOnlyHeadingDoesNotClaimArticle() throws {
        let page = try parse("<main><article><h2><img src='photo.png'></h2></article><p>Story</p></main>")
        XCTAssertEqual(page.markdown, "Story")
        XCTAssertEqual(page.excerpts, ["Story"])
        let titled = try parse("<main><article><h2>Title</h2></article><p>Other</p></main>")
        XCTAssertEqual(titled.markdown, "## Title")
        XCTAssertEqual(titled.excerpts, ["Title"])
    }

    func testPreviewSeparatesBlocksButNotSourceWrapping() throws {
        let page = try parse("<article><section>One</section><section>Two</section><figure>Three</figure><p>one\n<em>two</em><br>three</p><pre>a\nb</pre></article>")
        XCTAssertEqual(page.excerpts, ["One\n\nTwo\n\nThree\n\none two\n\nthree\n\na\n\nb"])
    }

    func testAnchorWhitespaceStaysBetweenWords() throws {
        XCTAssertEqual(try parse("<p>Read<a href='/p'> more </a>now</p>").markdown, "Read [more](<https://news.example.com/p>) now")
        XCTAssertEqual(try parse("<p>Read<a href='file:///p'> more </a>now</p>").markdown, "Read more now")
        XCTAssertEqual(try parse("<p>Read<a> </a>now</p>").markdown, "Read now")
    }

    func testCodePaddingAndListMarkersRoundTrip() throws {
        for value in [" x ", "\nx\n", "   ", " x"] {
            let body = try XCTUnwrap(parse("<p><code>\(value)</code></p>").markdown)
            let code = try XCTUnwrap(Document(parsing: body).child(at: 0)?.child(at: 0) as? InlineCode)
            XCTAssertEqual(code.code, value.replacingOccurrences(of: "\n", with: " "))
        }
        let body = try XCTUnwrap(parse("<ol start='999999999'><li>A</li><li>B</li></ol>").markdown)
        let list = try XCTUnwrap(Document(parsing: body).child(at: 0) as? OrderedList)
        XCTAssertEqual(list.startIndex, 999999999)
        XCTAssertEqual(list.childCount, 2)
    }

    func testQuotedMarkersRemainProse() throws {
        for text in ["1986. A good year", "1) item", "- text", "+ text", "Cost\n---", "Cost\n==="] {
            let document = Document(parsing: CollectedMarkdown.quotedExcerpt(text), options: [.disableSmartOpts])
            let quote = try XCTUnwrap(document.child(at: 0) as? BlockQuote)
            XCTAssertEqual(quote.childCount, 1)
            let paragraph = try XCTUnwrap(quote.child(at: 0) as? Paragraph)
            XCTAssertEqual(paragraph.children.compactMap { ($0 as? Markdown.Text)?.string }.joined(separator: "\n"), text)
        }
    }

    func testCollectedPercentPairsRemainVisibleInVaults() throws {
        let dialect = MarkdownDialect(hidesComments: true)
        let text = "Keep %%important%% visible"
        let body = try XCTUnwrap(parse("<p>Keep %<em>%important%</em>% visible</p>").markdown)
        for source in [body, CollectedMarkdown.quotedExcerpt(text)] {
            let projected = dialect.projection(of: source).text
            let document = Document(parsing: projected)
            let block = try XCTUnwrap(document.child(at: 0))
            let paragraph = try XCTUnwrap((block as? Paragraph) ?? (block.child(at: 0) as? Paragraph))
            XCTAssertEqual((paragraph.child(at: 0) as? Markdown.Text)?.string, text)
        }
        XCTAssertEqual(try parse("<code>%%x%%</code> <a href='/a%20b'>50%</a>").markdown, "`%%x%%` [50%](<https://news.example.com/a%20b>)")
    }

    func testExpansionLimitIncludesLastNode() {
        let paragraph = "<p>" + String(repeating: ">", count: 1_600_000) + "</p>"
        for suffix in ["", "<p>x</p>"] {
            XCTAssertThrowsError(try parse(paragraph + suffix)) { error in
                XCTAssertEqual((error as? URLError)?.code, .dataLengthExceedsMaximum)
            }
        }
    }

    func testBounds() {
        let oversized = Data(repeating: 0x61, count: NativeArticleExtractor.byteLimit + 1)
        XCTAssertThrowsError(try NativeArticleExtractor.parse(oversized, url: url)) {
            XCTAssertEqual(($0 as? URLError)?.code, .dataLengthExceedsMaximum)
        }
        XCTAssertThrowsError(try parse(String(repeating: "<div>", count: 150) + "Too deep"))
    }

    func testGateAndRedirects() throws {
        for value in ["file:///etc/hosts", "https://u:p@example.com", "https://example.com:8080",
                      "http://localhost", "http://localtest.local", "http://a.internal", "http://a.home.arpa",
                      "http://127.0.0.1", "http://2130706433", "http://0x7f.1", "http://[::1]", "http://printer"] {
            XCTAssertFalse(NativeArticleExtractor.isEligiblePublicURL(try XCTUnwrap(URL(string: value))), value)
            XCTAssertThrowsError(try NativeArticleExtractor.redirect(from: url, location: value))
        }
        XCTAssertThrowsError(try NativeArticleExtractor.redirect(from: url, location: "http://example.com"))
        XCTAssertThrowsError(try NativeArticleExtractor.redirect(from: url, location: "//localhost/"))
        XCTAssertEqual(try NativeArticleExtractor.redirect(from: url, location: "../two").absoluteString, "https://news.example.com/two")
        for address in ["10.0.0.1", "100.64.1.2", "172.31.0.1", "192.168.1.1", "169.254.169.254", "127.0.0.1",
                        "::1", "fc00::1", "fe80::1", "::ffff:127.0.0.1", "2001:db8::1", "2002:7f00:1::"] {
            XCTAssertFalse(NativeArticleExtractor.isPublicAddress(address), address)
        }
        XCTAssertTrue(NativeArticleExtractor.isPublicAddress("8.8.8.8"))
        XCTAssertTrue(NativeArticleExtractor.isPublicAddress("2606:4700:4700::1111"))
    }

    func testBookmarkAndSelection() {
        let source = ResearchSource(url: url, title: "Site", publisher: "News", author: "A\n# B", publishedDate: "2025", markdown: "Entire story")
        let note = CollectedMarkdown.render(source: source, title: "My [title]", tags: ["a/b", "x\n---"], body: nil)
        XCTAssertEqual(note, #"""
        ---
        tags: ["a/b","x ---"]
        ---

        # My \[title\]

        Source: <https://news.example.com/notes/one>  \#nAuthor: A \#\# B  \#nPublisher: News  \#nPublished: 2025

        """#)
        let selection = CollectedMarkdown.render(source: source, title: "", tags: [], body: "Only this")
        XCTAssertTrue(selection.hasPrefix("# Site\n"))
        XCTAssertTrue(selection.hasSuffix("\n\nOnly this\n"))
        XCTAssertFalse(selection.contains("Entire story"))
        let full = CollectedMarkdown.render(source: source, title: "Site", tags: [], body: "# Site\n\nStory")
        XCTAssertEqual(full.components(separatedBy: "# Site").count, 2)
        XCTAssertTrue(full.hasSuffix("\n\nStory\n"))
    }

    func testInlineCodeCannotActivateMarkdown() throws {
        func check(_ node: any Markup) {
            XCTAssertFalse(node is Markdown.Image || node is InlineHTML || node is HTMLBlock || node is Markdown.Link)
            for child in node.children { check(child) }
        }
        for pattern in ["<code></code> x <code>a`PAYLOAD</code>", "<code>a</code><code>`PAYLOAD</code>",
                        "<code>x&#13;&#13;PAYLOAD</code>", "<code>`\u{301}PAYLOAD</code>"] {
            let html = pattern.replacingOccurrences(of: "PAYLOAD", with: "![p](https://example.com/p.png) &lt;img&gt; [x](file:///tmp)")
            let body = try XCTUnwrap(parse(html).markdown)
            check(Document(parsing: body))
        }
        XCTAssertEqual(try parse("<code>a</code><code>b</code>").markdown, "`a` `b`")
    }

    func testStructureAndLiteralParagraphs() throws {
        let body = try XCTUnwrap(parse("""
        <h2><div>Steps</div></h2>
        <ol start="3"><li><p>Foo</p><p>More</p><ul><li>Nested</li></ul></li><li>Bar</li></ol>
        <blockquote><p>Quote</p><p>Again</p></blockquote>
        <p>1986. A good year</p><p>- text</p><p>+ text</p><p>Foo<br>---</p><p>Foo<br>===</p>
        """).markdown)
        XCTAssertEqual(try parse("<h2>Run <code>go</code> <a href='/ref'>here</a></h2>").markdown,
                       "## Run `go` [here](<https://news.example.com/ref>)")
        let document = Document(parsing: body)
        XCTAssertTrue(body.contains("3. Foo"))
        XCTAssertTrue(body.contains("4. Bar"))
        XCTAssertTrue(body.contains("   - Nested"))
        XCTAssertEqual(document.children.filter { $0 is Heading }.count, 1)
        XCTAssertEqual(document.children.filter { $0 is OrderedList }.count, 1)
        XCTAssertEqual(document.children.filter { $0 is BlockQuote }.count, 1)
        XCTAssertEqual(document.children.filter { $0 is Paragraph }.count, 5)
    }

    func testHiddenTextScopedCreditsBaseAndCharset() throws {
        let page = try parse("""
        <head><meta name=author content=First><meta name=author content=Last><base href="/docs/"></head>
        <body><time datetime=wrong></time><main><article><h1>Title</h1>
        <p style="color: red; DISPLAY : none !important">omit</p>
        <span style="Visibility: HIDden">omit</span><div aria-hidden=TRUE>omit</div>
        <time datetime=right></time><a href="ref">Read</a></article>
        <meta itemprop=datePublished content=wrong></main>
        """)
        XCTAssertEqual(page.author, "First")
        XCTAssertEqual(page.publishedDate, "right")
        XCTAssertEqual(page.markdown, "# Title\n\n[Read](<https://news.example.com/docs/ref>)")
        XCTAssertEqual(try parse("<main><article></article><p>Story</p></main>").markdown, "Story")
        XCTAssertEqual(try parse("<title>" + String(repeating: "a", count: 600) + "</title>").title.count, 512)
        XCTAssertThrowsError(try NativeArticleExtractor.parse(Data([0xff, 0x80]), url: url))
    }

    func testGlobalIPv4AndTranslatedAddresses() throws {
        for ip in ["192.0.0.1", "192.0.2.10", "64:ff9b::a00:1", "64:ff9b::7f00:1", "64:ff9b::c0a8:1"] {
            XCTAssertFalse(NativeArticleExtractor.isPublicAddress(ip), ip)
        }
        XCTAssertTrue(NativeArticleExtractor.isPublicAddress("192.0.78.24"))
        XCTAssertTrue(NativeArticleExtractor.isPublicAddress("64:ff9b::c000:4e18"))
        XCTAssertTrue(NativeArticleExtractor.isEligiblePublicURL(try XCTUnwrap(URL(string: "https://пример.рф"))))
    }
}
