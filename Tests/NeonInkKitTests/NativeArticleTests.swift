import Foundation
@testable import NeonInkKit
import XCTest

final class NativeArticleTests: XCTestCase {
    private let url = URL(string: "https://news.example.com/notes/one")!

    private func parse(_ html: String) throws -> ResearchSource {
        try NativeArticleExtractor.parse(Data(html.utf8), url: url)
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

    func testBounds() {
        XCTAssertThrowsError(try NativeArticleExtractor.parse(Data(count: NativeArticleExtractor.byteLimit + 1), url: url))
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
}
