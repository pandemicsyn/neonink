import AppKit
@testable import NeonInk
@testable import NeonInkCore
@testable import NeonInkRendering
import XCTest

@MainActor final class ReaderProjectionTests: XCTestCase {
    func testEmptyHeadingPreservesLaterFoldIdentity() async throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = "#\nfirst\n\n# Visible\nsecond"
        let (loaded, doc) = try await renderMarkdown(source, in: root)
        let model = try await MarkdownFolds.parse(source)
        XCTAssertEqual(doc.headings.map(\.outline), loaded.outline)
        let visible = try XCTUnwrap(model.regions.last).id
        let closed = ReaderProjection(doc, model: model, closed: [visible])
        XCTAssertEqual(closed.controls.map(\.id), model.regions.map(\.id))
        XCTAssertEqual(closed.display(doc).attributedString.string, "Untitled Heading\nfirst\nVisible")
        XCTAssertTrue(ReaderProjection(doc, model: model, closed: []).display(doc).attributedString.string.hasSuffix("Visible\nsecond"))
    }

    func testImageFallbackDoesNotClaimAnotherHeading() async throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        for prefix in ["", "> "] {
            let (loaded, _) = try await renderMarkdown(prefix + "# ![](Map.png)\n\nA\n\n# Map.png\n\nB", in: root)
            let library = LibraryRecord(id: loaded.id.libraryID, displayName: "Test", rootPath: root.path)
            let images = WikiImages(WikiLibrary(library: library, source: loaded.id))
            let doc = await MarkdownDocumentRenderer.render(document: try XCTUnwrap(loaded.parsedDocument), outline: loaded.outline,
                                                            snapshot: AppearancePreferences.default.snapshot(for: .light), contentWidth: 680, images: images)
            XCTAssertEqual(doc.headings.map(\.outline), loaded.outline)
            let slug = try XCTUnwrap(loaded.outline.last).slug
            XCTAssertEqual(doc.heading(forSlug: slug)?.range, doc.headings.last?.range)
        }
    }

    func testSnapshotOwnsTextAndCapturesWholeCharacters() {
        func snapshot(_ text: NSAttributedString) -> RenderedMarkdownDocument {
            RenderedMarkdownDocument(attributedString: text, blocks: [], headings: [], codeBlockRanges: [], blockquoteRanges: [])
        }
        let text = NSMutableAttributedString(string: "A😀")
        let doc = snapshot(text)
        text.mutableString.setString("")
        XCTAssertEqual(doc.attributedString.string, "A😀")
        XCTAssertEqual(doc.makeReadingAnchor(atCharacterOffset: 3, scrollFraction: 1).characterOffset, 1)
        let line = String(repeating: "😀", count: 79) + "a😀"
        let long = snapshot(NSAttributedString(string: line))
        XCTAssertEqual(long.makeReadingAnchor(atCharacterOffset: 0, scrollFraction: 0).snippet, line)
    }

    func testStructure() async throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let expected = ["Start\nEnd", "Same\nSame\nNext", "• parent\n• after", "1. first\n2. last", "• Title\n• end", "Nothing\nNext", "Start\nEnd"]
        for (index, source) in [
            "# Start\n\nintro\n\n## Child\n\ninside\n\n# End\n\nlast",
            "> # Same\n> one\n> # Same\n> two\n\nNext",
            "- parent\n  - child\n    - grandchild\n- after",
            "1. first\n\n   extra\n\n   - child\n\n   after child\n\n2. last",
            "- # Title\n  - child\n- end",
            "# Nothing\n# Next\n\nbody",
            "# Start\n\n> # Title\n> body\n\n# End\n\nlast"
        ].enumerated() {
            let (loaded, doc) = try await renderMarkdown(source, in: root)
            let baseline = await MarkdownDocumentRenderer.render(document: try XCTUnwrap(loaded.parsedDocument), outline: loaded.outline, snapshot: AppearancePreferences.default.snapshot(for: .light), contentWidth: 680, recordFolds: false)
            XCTAssertTrue(doc.attributedString.isEqual(to: baseline.attributedString))
            let model = try await MarkdownFolds.parse(source)
            let map = ReaderProjection(doc, model: model, closed: Set(model.regions.map(\.id)))
            let result = map.display(doc)
            XCTAssertEqual(result.attributedString.string, expected[index])
            if index == 1 {
                XCTAssertEqual(doc.headings.map { $0.range.location }, [0, 11])
            }
            let mismatch = try await MarkdownFolds.parse("- item\n  - nested\n\n# Heading\nbody")
            XCTAssertTrue(ReaderProjection(doc, model: mismatch, closed: Set(mismatch.regions.map(\.id))).controls.isEmpty)
            XCTAssertEqual(map.controls.count, model.regions.count)
            XCTAssertFalse(map.controls.isEmpty)
            let unfolded = ReaderProjection(doc, model: model, closed: []).display(doc)
            XCTAssertTrue(unfolded.attributedString === doc.attributedString)
        }
    }

    func testRichJoins() async throws {
        _ = NSApplication.shared
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 2, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .calibratedRGB, bytesPerRow: 0, bitsPerPixel: 0))
        try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: root.appendingPathComponent("Map.png"))
        let rich = "| A | B |\n| --- | --- |\n| x | y |\n\n```swift\nlet a = 1\n```\n\n![[Map.png]]\n\n$z$\n\n```mermaid\ngraph TD\n A-->B\n```"
        let source = "# Start\n\n[secret](https://example.org)\n\n" + rich + "\n\n# Finish\n\n" + rich + "\n\n[after](https://example.com)"
        let (loaded, _) = try await renderMarkdown(source, in: root)
        let library = LibraryRecord(id: loaded.id.libraryID, displayName: "Test", rootPath: root.path)
        let images = WikiImages(WikiLibrary(library: library, source: loaded.id))
        let ast = try XCTUnwrap(loaded.parsedDocument)
        let theme = AppearancePreferences.default.snapshot(for: .light)
        let doc = await MarkdownDocumentRenderer.render(document: ast, outline: loaded.outline, snapshot: theme, contentWidth: 680, images: images)
        let baseline = await MarkdownDocumentRenderer.render(document: ast, outline: loaded.outline, snapshot: theme, contentWidth: 680, images: images, recordFolds: false)
        XCTAssertEqual(doc.attributedString.string, baseline.attributedString.string)
        XCTAssertEqual(doc.blocks, baseline.blocks)
        XCTAssertEqual(doc.mermaidDiagrams, baseline.mermaidDiagrams)
        XCTAssertEqual(doc.codeBlockRanges, baseline.codeBlockRanges)
        let model = try await MarkdownFolds.parse(source)
        let map = ReaderProjection(doc, model: model, closed: [model.regions[0].id])
        let shown = map.display(doc)
        XCTAssertEqual(shown.mermaidDiagrams.count, 1)
        XCTAssertEqual(shown.mermaidDiagrams.first?.index, 1)
        XCTAssertTrue(shown.attributedString.string.hasPrefix("Start\nFinish\n"))
        let join = try XCTUnwrap(shown.headings.last).range.location
        XCTAssertNil(map.selection(NSRange(location: 0, length: join + 1)))
        XCTAssertEqual(map.selection(NSRange(location: 0, length: join)), NSRange(location: 0, length: join))
        XCTAssertEqual(map.selection(shown.headings[1].range), doc.headings[1].range)
        let suffix = doc.headings[1].range.location
        XCTAssertTrue(shown.attributedString.attributedSubstring(from: NSRange(location: join, length: shown.attributedString.length - join)).isEqual(to: doc.attributedString.attributedSubstring(from: NSRange(location: suffix, length: doc.attributedString.length - suffix))))
        let parent = SelectableReaderView(renderedDocument: shown, sourceText: source, sourceRevision: nil, documentFormat: .markdown, isSourceMode: false, themeSnapshot: theme, findMatches: [], activeFindMatchIndex: 0, findRevision: 0, scrollTarget: nil, scrollRequestRevision: 0, onContentWidthChange: { _ in }, onReadingPositionChange: { _, _ in }, onLinkTap: { _ in })
        let c = parent.makeCoordinator()
        let s = c.makeScrollView()
        s.frame = NSRect(x: 0, y: 0, width: 760, height: 240)
        let w = NSWindow(contentRect: s.frame, styleMask: .borderless, backing: .buffered, defer: false)
        w.contentView = s
        defer { w.contentView = nil }
        s.layoutSubtreeIfNeeded()
        c.applyViewUpdate(parent)
        let v = try XCTUnwrap(c.textView), lm = try XCTUnwrap(c.layoutManager)
        lm.ensureLayout(for: try XCTUnwrap(v.textContainer))
        let titles = (v.accessibilityChildren() ?? []).compactMap { ($0 as? NSAccessibilityProtocol)?.accessibilityTitle() }
        XCTAssertTrue(doc.hasEmbeddedFiles)
        XCTAssertTrue(titles.contains("after"))
        XCTAssertTrue(titles.contains { $0.contains("Map.png") })
        let table = try XCTUnwrap(shown.blocks.first { $0.kind == .table })
        let style = try XCTUnwrap(v.textStorage?.attribute(.paragraphStyle, at: table.range.location, effectiveRange: nil) as? NSParagraphStyle)
        XCTAssertTrue(style.textBlocks.first is NSTextTableBlock)
        XCTAssertFalse(titles.contains("secret"))
        XCTAssertFalse(v.string.contains("secret"))
        XCTAssertEqual(v.accessibilityString(for: NSRange(location: 0, length: join + 6)), "Start\nFinish")
        v.setSelectedRange(NSRange(location: 0, length: join + 6))
        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }
        XCTAssertTrue(v.writeSelection(to: pb, types: v.writablePasteboardTypes))
        XCTAssertEqual(pb.string(forType: .string), "Start\nFinish")
    }

    func testCompactLists() async throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let lists = [
            ("- - first\n  - second", ["second"]), ("- - - first\n    - second\n  - third", ["second", "third"]),
            ("1. - first\n   - second", ["second"]), ("- 1. first\n  2. second", ["second"]), ("- [x] task\n  - second", ["second"])
        ]
        for (list, hidden) in lists {
            let source = "# Intro\n\nbody\n\n# List\n\n" + list
            let (_, doc) = try await renderMarkdown(source, in: root)
            let model = try await MarkdownFolds.parse(source)
            let map = ReaderProjection(doc, model: model, closed: Set(model.regions.filter { $0.kind == .listItem }.map(\.id)))
            let result = map.display(doc).attributedString.string
            XCTAssertTrue(map.controls.allSatisfy { $0.fold.label.length > 0 })
            XCTAssertEqual(map.controls.count, model.regions.count)
            for item in hidden {
                XCTAssertTrue(doc.attributedString.string.contains(item), list)
                XCTAssertFalse(result.contains(item), "\(list): \(item)")
            }
            XCTAssertTrue(result.contains("first") || result.contains("task"))
        }
    }

    func testInlineWikiImageLabels() async throws {
        _ = NSApplication.shared
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 2, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .calibratedRGB, bytesPerRow: 0, bitsPerPixel: 0))
        try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: root.appendingPathComponent("Map.png"))
        let inline = "# ![[Map.png]]\n\n- ![[Map.png]] parent\n  - child"
        let (note, _) = try await renderMarkdown(inline, in: root, name: "inline.md")
        let library = LibraryRecord(id: note.id.libraryID, displayName: "Fixture", rootPath: root.path)
        let images = WikiImages(WikiLibrary(library: library, source: note.id))
        let theme = AppearancePreferences.default.snapshot(for: .light)
        let marked = await MarkdownDocumentRenderer.render(document: try XCTUnwrap(note.parsedDocument), outline: note.outline, snapshot: theme, contentWidth: 680, images: images)
        let parsed = try await MarkdownFolds.parse(inline)
        let controls = ReaderProjection(marked, model: parsed, closed: []).controls
        XCTAssertEqual(controls.count, 2)
        for control in controls {
            XCTAssertTrue(marked.attributedString.attributedSubstring(from: control.fold.label).containsAttachments)
        }

        let state = MarkdownFoldState()
        state.refresh(note)
        await state.pending?.value
        let parent = SelectableReaderView(documentID: note.id, renderedDocument: marked, sourceText: inline, sourceRevision: note.contentRevision, documentFormat: .markdown, isSourceMode: false, themeSnapshot: theme, foldState: state, findMatches: [], activeFindMatchIndex: 0, findRevision: 0, scrollTarget: nil, scrollRequestRevision: 0, onContentWidthChange: { _ in }, onReadingPositionChange: { _, _ in }, onLinkTap: { _ in })
        let coordinator = parent.makeCoordinator()
        let scroll = coordinator.makeScrollView()
        scroll.frame = NSRect(x: 0, y: 0, width: 760, height: 400)
        scroll.layoutSubtreeIfNeeded()
        coordinator.applyViewUpdate(parent)
        let text = try XCTUnwrap(coordinator.textView)
        XCTAssertEqual(Set(text.foldButtons.values.compactMap { $0.accessibilityLabel() }), ["Fold section", "Fold parent"])
    }

    func testVaultDistinguishesLiteralEmptyHeadingsFromHiddenTitles() async throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".obsidian"), withIntermediateDirectories: true)
        let source = "#\nfirst\n# %%hidden%%\nmore\n# Visible\nlast"
        let (loaded, doc) = try await renderMarkdown(source, in: root)
        XCTAssertEqual(doc.headings.map(\.outline.title), ["Untitled Heading", "Visible"])
        let model = try await MarkdownFolds.parse(source, dialect: loaded.dialect)
        let map = ReaderProjection(doc, model: model, closed: Set(model.regions.map(\.id)))
        XCTAssertEqual(map.controls.count, 2)
        XCTAssertEqual(map.display(doc).attributedString.string, "Untitled Heading\nVisible")
    }

    func testVaultCommentOnlyClosedAndListHeadingsKeepFoldsAligned() async throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".obsidian"), withIntermediateDirectories: true)
        for middle in ["## %%hidden%% ##\nmore", "- # %%hidden%%\n  more", "1. ### %%hidden%% ###\n   more", "> ## %%hidden%%\n> more"] {
            let source = "# Visible\nbody\n" + middle + "\n# End\nlast"
            let (loaded, doc) = try await renderMarkdown(source, in: root)
            XCTAssertEqual(doc.headings.map(\.outline.title), ["Visible", "End"], middle)
            XCTAssertTrue(doc.attributedString.string.contains("body"), middle)
            XCTAssertTrue(doc.attributedString.string.contains("more"), middle)
            XCTAssertFalse(doc.attributedString.string.contains("1."), middle)
            XCTAssertFalse(doc.attributedString.string.contains("hidden"), middle)
            let model = try await MarkdownFolds.parse(source, dialect: loaded.dialect)
            let closed = ReaderProjection(doc, model: model, closed: Set(model.regions.map(\.id)))
            XCTAssertEqual(closed.controls.count, 2, middle)
            XCTAssertEqual(closed.display(doc).attributedString.string, "Visible\nEnd", middle)
        }
    }

    func testVaultHiddenHeadingBoundaries() async throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".obsidian"), withIntermediateDirectories: true)
        let cases: [(String, [String])] = [
            ("> > %%lead%% # %%hidden%%\n> > more", []),
            ("> > %%lead%% ## ## %%hidden%%\n> > more", ["##"]),
            ("- %%hidden%%\n  ===\n  Keep **bold** prose", []),
            ("[ref]: https://example.com\n%%hidden%%\n===", []),
            ("> 10. # %%hidden%%\n>     # Real\n>     Keep **bold** prose", ["Real"]),
            ("10. # %%hidden\n    end%% # Real\n    Keep **bold** prose", ["Real"]),
            ("-\t# %%hidden%%\n      # Real\n      Keep **bold** prose", ["Real"]),
            ("10. # %%hidden%%\n    %%lead%% # %%also hidden%%\n    Keep **bold** prose", []),
            ("%%lead%% # %%hidden%%", []),
            ("%%lead\nend%% # %%hidden%%", []),
            ("# %%hidden~\nend%%", []),
            ("## ## %%hidden%%", ["##"]),
            ("## Real ## %%hidden%%", ["Real ##"]),
            ("## Real %%hidden%% ##", ["Real"]),
            ("## C# %%hidden%%", ["C#"]),
            ("# %%hidden%%##", ["##"]),
            ("## %%a%% ## %%b%%", ["##"]),
            ("%%hidden%%\n===", []),
            ("%%hidden%%\n---", []),
            ("> %%hidden%%\n> ===", []),
            ("%%one%%\n%%two%%\n===", []),
            ("%%one%%\nReal\n===", ["Real"]),
            ("Real %%hidden%%\n===", ["Real"]),
            ("10. # %%hidden%%\n    # Real\n    Keep **bold** prose", ["Real"]),
            ("- - # %%hidden%%\n    # Real\n    Keep **bold** prose", ["Real"]),
            ("-   # %%hidden%%\n    Keep **bold** prose", []),
            ("  - # %%hidden%%\n    Keep **bold** prose", [])
        ]
        for (middle, titles) in cases {
            let source = "# Visible\nbody\n\n" + middle + "\nmore\n# End\nlast"
            let (loaded, doc) = try await renderMarkdown(source, in: root)
            let expected = ["Visible"] + titles + ["End"]
            XCTAssertEqual(doc.headings.map(\.outline.title), expected, middle)
            let visible = doc.attributedString.string
            XCTAssertTrue(visible.contains("more"), middle)
            XCTAssertFalse(visible.contains("==="), middle)
            if middle.contains("bold") { XCTAssertTrue(visible.contains("Keep bold prose"), middle) }
            if middle.hasPrefix("%%hidden%%") {
                XCTAssertEqual(loaded.dialect.projection(of: source).text, "# Visible\nbody\n\n\nmore\n# End\nlast", middle)
            }
            let model = try await MarkdownFolds.parse(source, dialect: loaded.dialect)
            let map = ReaderProjection(doc, model: model, closed: [])
            XCTAssertEqual(map.controls.count, expected.count, middle)
        }
    }

    func testNestedHiddenHeadingRetainsListAndCode() async throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".obsidian"), withIntermediateDirectories: true)
        for source in ["10. Parent\n\n    - # %%hidden%%\n      Keep **bold** prose\n\n    - Second child",
                       "- Parent\n  - # %%hidden%%\n    Keep **bold** prose\n  - Second child"] {
            let (loaded, doc) = try await renderMarkdown(source, in: root)
            let text = doc.attributedString.string
            XCTAssertTrue(text.contains("• Keep bold prose"), text)
            XCTAssertTrue(text.contains("• Second child"), text)
            let model = try await MarkdownFolds.parse(source, dialect: loaded.dialect)
            XCTAssertEqual(ReaderProjection(doc, model: model, closed: []).controls.count, 1)
        }
        let (_, code) = try await renderMarkdown("1. # %%hidden%%\n   prose\n\n\t   **code**", in: root)
        XCTAssertTrue(code.attributedString.string.contains("**code**"))
        let (_, nested) = try await renderMarkdown("10. # %%hidden%%\n    10. # %%nested%%\n        inner\n    outer **bold**", in: root)
        XCTAssertTrue(nested.attributedString.string.contains("outer bold"))
    }

    func testHiddenHeadingContainerBoundaries() async throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".obsidian"), withIntermediateDirectories: true)
        let cases: [(String, String, [String])] = [
            ("10. # %%hidden%%\n    > # Real\n    > Quote **bold**", "Quote bold", ["Real"]),
            ("> 10. # %%hidden%%\n>     > Nested **bold**", "Nested bold", []),
            ("- Parent\n  - # %%hidden%%\n    # Real heading\n  - Second child", "Second child", ["Real heading"]),
            ("- Parent\n  - # %%hidden%%\n    - Grandchild\n  - Second child", "Grandchild", []),
            ("- Parent\n  - # %%hidden\n    end%%\n    Child **bold**\n  - Second child", "Child bold", []),
            ("10. Parent\n\n    - %%hidden%%\n      ===\n      Keep **bold** prose\n\n    - Second child", "• Keep bold prose", []),
            ("10. # %%hidden%%\n    first prose\n\n    10. # %%nested%%\n\n    outer **bold**", "outer bold", []),
            ("# %%hidden%%## ", "##", ["##"]),
            ("## Real %%hidden%%## ", "Real ##", ["Real ##"])
        ]
        for (source, prose, titles) in cases {
            let (loaded, doc) = try await renderMarkdown(source, in: root)
            let text = doc.attributedString.string
            XCTAssertTrue(text.contains(prose), text)
            XCTAssertEqual(doc.headings.map(\.outline.title), titles, source)
            let projected = loaded.dialect.projection(of: source).text
            XCTAssertFalse(projected.contains("  - \n"), projected)
            if source.contains("Second child") { XCTAssertTrue(text.contains("• Second child"), text) }
            if source.contains("Grandchild") { XCTAssertTrue(projected.contains("  - - Grandchild"), projected) }
            let headings = SourceHeadingExtractor.readerHeadings(in: source, dialect: loaded.dialect)
            XCTAssertFalse(headings.contains { $0.title == "Parent" }, source)
            if source.hasPrefix("#") {
                XCTAssertEqual(headings.map(\.title), titles, source)
                XCTAssertEqual(headings.first?.utf16Range.location, 0)
            }
        }
    }

    func testHiddenListTitlesRetainChildContainers() async throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".obsidian"), withIntermediateDirectories: true)
        let cases: [(String, String, [String])] = [
            ("- Parent\n  - # %%hidden%%\n\n        # Not a heading\n  - Second child", "  -     # Not a heading", []),
            ("- Parent\n  - # %%hidden%%\n\n        **code**\n  - Second child", "  -     **code**", []),
            ("> - Parent\n>   - # %%hidden%%\n>     %%comment%%\n>     # Real\n>   - Second child", ">   - # Real", ["Real"]),
            ("> - Parent\n>   - # %%mid%%\n>     - # %%inner%%\n>     - Sibling\n>   - Parent sibling", ">   - - Sibling", []),
            ("- Parent\n  - %%hidden%%\n    Visible title\n    ===\n  - Second child", "  - Visible title\n    ===", ["Visible title"]),
            ("10. First\n11. %%hidden%%\n    Visible title\n    ===\n    Body prose\n12. Third", "11. Visible title\n    ===\n    Body prose", ["Visible title"])
        ]
        for (source, expected, titles) in cases {
            let (loaded, doc) = try await renderMarkdown(source, in: root)
            let projected = loaded.dialect.projection(of: source).text
            XCTAssertTrue(projected.contains(expected), projected)
            XCTAssertEqual(doc.headings.map(\.outline.title), titles, projected)
            if source.contains("**code**") { XCTAssertTrue(doc.attributedString.string.contains("**code**")) }
            if source.contains("Visible title") {
                XCTAssertFalse(SourceHeadingExtractor.readerHeadings(in: source, dialect: loaded.dialect).contains { $0.title == "Visible title" })
            }
        }
    }

    func testVanishedNestedItemRemovesItsWholePrefix() {
        let dialect = MarkdownDialect(hidesComments: true)
        for ending in ["\n", "\r\n"] {
            for tail in ["%%comment%%", "# %%second%%", "%%sub%%\n>     ==="] {
                let source = "> - Parent\n>   - # %%hidden%%\n>     \(tail)\n>   - Second child"
                let projected = dialect.projection(of: source.replacingOccurrences(of: "\n", with: ending)).text
                XCTAssertEqual(projected, "> - Parent" + ending + ">   - Second child", source)
            }
        }
        let numbered = "10. Parent\n    - # %%hidden%%\n      %%comment%%\n    - Second child"
        XCTAssertEqual(dialect.projection(of: numbered).text, "10. Parent\n    - Second child")
        let loose = "> - Parent\n>   - # %%hidden%%\n>     %%comment%%\n>\n>   - Second child"
        XCTAssertEqual(dialect.projection(of: loose).text, "> - Parent\n>\n>   - Second child")
    }

    func testVanishedNestedItemKeepsTrailingBlockSeparators() {
        let dialect = MarkdownDialect(hidesComments: true)
        for quote in ["", "> "] {
            let parent = quote + "- Parent\n"
            let item = quote + "  - # %%hidden%%\n" + quote + "    %%comment%%\n"
            let blank = quote.isEmpty ? "\n" : ">\n"
            for tail in ["Outside paragraph", "  Second paragraph", "  Second paragraph\n" + blank + quote + "      Code", "  ---"] {
                let suffix = blank + quote + tail
                XCTAssertEqual(dialect.projection(of: parent + item + suffix).text, parent + suffix)
            }
        }
        let quoted = "> - Parent\r\n>   - # %%hidden%%\r\n>     %%comment%%  \r\n>\r\n>  \r\n> After list"
        XCTAssertEqual(dialect.projection(of: quoted).text, "> - Parent\r\n>\r\n>  \r\n> After list")
    }

    func testIndentedSetextContinuationStaysInItsList() async throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".obsidian"), withIntermediateDirectories: true)
        for (source, expected, title) in [
            ("10. First\n11. %%hidden%%\n        Visible title\n    ===\n12. Third", "11. Visible title", "Visible title"),
            ("- Parent\n  - %%hidden%%\n        Visible title\n    ===\n  - Second child", "  - Visible title", "Visible title"),
            ("10. First\n11. %%hidden%%\n    = =\n    ===\n12. Third", "11. = =", "= =")
        ] {
            let (loaded, doc) = try await renderMarkdown(source, in: root)
            let projected = loaded.dialect.projection(of: source).text
            XCTAssertTrue(projected.contains("\n" + expected + "\n    ===\n"), projected)
            XCTAssertEqual(doc.headings.map(\.outline.title), [title], projected)
        }
    }

    func testLiteralHashNavigationUsesOriginalUTF16Offsets() {
        let source = "# 🌊\r\nbody\r\n## ## %%hidden%%\r\nmore\r\n## Real ## %%hidden%%\r\n# End"
        let headings = SourceHeadingExtractor.readerHeadings(in: source, dialect: .init(hidesComments: true))
        XCTAssertEqual(headings.map(\.title), ["🌊", "##", "Real ##", "End"])
        XCTAssertEqual(headings.map(\.utf16Range.location), ["# 🌊", "## ##", "## Real", "# End"].map { (source as NSString).range(of: $0).location })
        let paragraph = "Intro line\n\t%%lead%% # %%hidden%%\nNext line"
        XCTAssertEqual(MarkdownDialect(hidesComments: true).projection(of: paragraph).text, "Intro line\n\t#\nNext line")
    }

    func testHiddenListHeadingKeepsCodeIndentationAndStopsAtItemEnd() {
        let source = "10. # %%hidden%%\n    prose\n\n        **code**\n\n# Outside\n\n    **other code**"
        XCTAssertEqual(MarkdownDialect(hidesComments: true).projection(of: source).text,
                       "\nprose\n\n    **code**\n\n# Outside\n\n    **other code**")
        XCTAssertEqual(MarkdownDialect().projection(of: source).text, source)
    }

    func testVaultCommentAfterIndentedHashPreservesParagraph() async throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".obsidian"), withIntermediateDirectories: true)
        let source = "Intro line\n    # %%note%%\nNext line\n\n## Real %%hidden%% title ##\nbody"
        let (loaded, doc) = try await renderMarkdown(source, in: root)
        XCTAssertEqual(loaded.dialect.projection(of: source).text, "Intro line\n    #\nNext line\n\n## Real  title ##\nbody")
        XCTAssertEqual(doc.blocks.count, 3)
        XCTAssertEqual(doc.headings.map(\.outline.title), ["Real  title"])
        XCTAssertTrue(doc.attributedString.string.contains("#"))
        XCTAssertFalse(doc.attributedString.string.contains("%%"))
    }

    func testVaultBoundaries() async throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".obsidian"), withIntermediateDirectories: true)
        let hiddenHeading = "# Visible\nbody\n# %%hidden%%\nmore\n# End\nlast"
        for source in ["- - line1\n  line2\n  - second", "<br>\n# Visible\nbody", hiddenHeading] {
            let (loaded, doc) = try await renderMarkdown(source, in: root)
            let model = try await MarkdownFolds.parse(source, dialect: loaded.dialect)
            let map = ReaderProjection(doc, model: model, closed: Set(model.regions.map(\.id)))
            let result = map.display(doc).attributedString.string
            XCTAssertEqual(map.controls.count, model.regions.count, source)
            XCTAssertFalse(map.controls.isEmpty, source)
            if source.hasPrefix("-") { XCTAssertTrue(result.hasSuffix("line1"), result.debugDescription) }
            else if source == hiddenHeading {
                for text in ["body", "more", "last"] { XCTAssertTrue(doc.attributedString.string.contains(text), text) }
                XCTAssertEqual(result.split(whereSeparator: \.isWhitespace), ["Visible", "End"], result.debugDescription)
            } else { XCTAssertTrue(result.contains("Visible") && !result.contains("body"), result.debugDescription) }
        }
    }
}
