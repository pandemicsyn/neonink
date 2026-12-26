import AppKit
import MarkdownKit
@testable import NeonInkCore
@testable import NeonInkRendering
import SQLite3
import XCTest

@MainActor
final class WikiTests: XCTestCase {
    let theme = AppearancePreferences.default.snapshot(for: .light)

    func testImageLayoutAndDescription() throws {
        let tall = WikiImageLayout.fit(CGSize(width: 680, height: 979200), width: 680)
        XCTAssertEqual(tall.height, 4096)
        XCTAssertEqual(tall.height / tall.width, 1440, accuracy: 0.001)
        for width in [240, 420] {
            let link = try XCTUnwrap(WikiLink.matches("![[Media/Blue hour.png|\(width)]]").first)
            XCTAssertEqual(link.imageDescription, "Blue hour.png, image attachment")
            XCTAssertNil(link.caption)
            let size = link.displaySize(CGSize(width: 100, height: 200))
            XCTAssertEqual(WikiImageLayout.fit(size, width: 600).size, CGSize(width: width, height: width * 2))
            XCTAssertEqual(WikiImageLayout.fit(size, width: 180).size, CGSize(width: 180, height: 360))
        }
        XCTAssertEqual(WikiLink.matches("See ![[pic.png|North ridge]]").first?.imageDescription, "North ridge")
    }

    func testAliasesUnicodeAndSmartPunctuation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = LibraryRecord(displayName: "Northlight", rootPath: root.path)
        let id = DocumentID(libraryID: library.id, relativePath: "Source.md")
        let note = "---\r\ntags: [travel]\r\naliases: [Reykjavík]\r\n---\r\n# Café\r\n## Plan\r\n"
        let source = """
        ---
        tags: [travel]
        ---
        # Field notes

        [[Bob's trip]] then [[Café]] and [[Reykjavík|Route]].

        First line
           continued [[Café]]
        line\u{2028}break [[Café]]

        | Destination |
        | --- |
        | [[Café\\|Arrival]] |
        """.replacingOccurrences(of: "\n", with: "\r\n")
        let cafe = "Café.md".decomposedStringWithCanonicalMapping
        for (path, body) in [id.relativePath: source, cafe: note, "Bob's trip.md": "# Trip"] {
            try body.write(to: root.appendingPathComponent(path), atomically: true, encoding: .utf8)
        }
        let loaded = try DocumentLoader.load(documentID: id, in: library)
        XCTAssertEqual(loaded.sourceText, source)
        let rendered = await MarkdownDocumentRenderer.render(document: try XCTUnwrap(loaded.parsedDocument), outline: loaded.outline, snapshot: theme, contentWidth: 600)
        let string = rendered.attributedString.string
        XCTAssertFalse(string.contains("[["), string)
        XCTAssertTrue(string.contains("Arrival"), string)
        let index = try SearchIndex(databaseURL: root.appendingPathComponent(".search.sqlite"))
        _ = try await index.syncLibrary(library)
        let references = try await index.backlinks(libraryID: library.id, relativePath: cafe, allowedLibraryIDs: [library.id])
        XCTAssertEqual(references.first?.references.count, 5)
        let smart = try await index.backlinks(libraryID: library.id, relativePath: "Bob's trip.md", allowedLibraryIDs: [library.id])
        XCTAssertEqual(smart.first?.references.count, 1)
        try note.write(to: root.appendingPathComponent("Duplicate.md"), atomically: true, encoding: .utf8)
        _ = try await index.syncLibrary(library)
        let ambiguous = try await index.backlinks(libraryID: library.id, relativePath: cafe, allowedLibraryIDs: [library.id])
        XCTAssertEqual(ambiguous.first?.references.count, 4)
    }

    func testReadingProgressDoesNotInvalidateLiveMedia() {
        var library = LibraryRecord(displayName: "Notes", rootPath: "/tmp/Notes")
        let source = DocumentID(libraryID: library.id, relativePath: "A.md")
        let initial = WikiLibrary(library: library, source: source)
        library.lastDocumentPath = "B.md"
        library.readingPositions["B.md"] = .init()
        XCTAssertEqual(initial, WikiLibrary(library: library, source: source))
        library.exclusions.append("private")
        XCTAssertNotEqual(initial, WikiLibrary(library: library, source: source))
    }

    func testAdjacentTableAndLiteralQuote() {
        func targets(_ source: String) -> [String] {
            var result: [String] = []
            _ = MarkdownRecordExtractor.extract(source: source, fallbackTitle: "test") { href in
                if let wiki = WikiLink.decode(href) { result.append(wiki.path) }
            }
            return result
        }
        XCTAssertEqual(targets("Related [[Map]]\n| [[Place]] |\n| --- |\n| [[Row]] |"), ["Map", "Place", "Row"])
        XCTAssertEqual(targets("Related \\[[Skip]] `[[Code]]` [[Map]]\n| [[Place\\|City]] | `[[Skip]]` |\n| --- | --- |"), ["Map", "Place"])
        XCTAssertEqual(targets("First\n    > [[Cafe]]"), ["Cafe"])
        XCTAssertEqual(targets("First\n    > **See** [[Cafe]]"), ["Cafe"])
        XCTAssertEqual(targets("First\n    > \\[[Literal]]"), [])
        XCTAssertEqual(targets("Intro\n\nRelated [[Map]]\n| [[Place]] |\n| --- |"), ["Map", "Place"])
    }

    func testContinuationAlignment() {
        let source = """
        First
           continued **bold** then [[Cafe]]

        - item
            cont **bold** then [[Cafe]]

        - [ ] Book a room
          [[Cafe]] tonight
        - [x] Walk
          **Go** [[Cafe]]

        1. [ ] Book
           [[Cafe]] tonight

        - item
        \t[[Tabbed]]

        - [ ] Book
        \t[[Tabbed task]]

        - [ ] Book a room
        [[Lazy task]] tonight

        1. Walk
        **Go** [[Numbered]]

        > - [ ] Book
        >   **Check** [[Quoted]]

        | One | Two |
        | --- | --- |
        | [[A\\|x]] and **b** [[B]] | [[Third\\|label]] |

        > line
        [[A]] [[B]]
        """
        var destinations: [String] = []
        _ = MarkdownRecordExtractor.extract(source: source, fallbackTitle: "test") { href in
            if let wiki = WikiLink.decode(href) { destinations.append(wiki.path) }
        }
        XCTAssertEqual(destinations, ["Cafe", "Cafe", "Cafe", "Cafe", "Cafe",
                                      "Tabbed", "Tabbed task", "Lazy task", "Numbered", "Quoted",
                                      "A", "B", "Third", "A", "B"])
    }

    func testEscapedLeavesNeverBorrowAnotherDestination() async {
        let source = #"""
        | Literal | Link |
        | --- | --- |
        | \[\[Note\]\] | [[Note]] |

        **\[\[Note\]\]** renders `[[Note]]`
        """#
        var destinations: [String] = []
        _ = MarkdownRecordExtractor.extract(source: source, fallbackTitle: "test") { href in
            if let wiki = WikiLink.decode(href) { destinations.append(wiki.path) }
        }
        XCTAssertEqual(destinations, ["Note"])
        var parser = MarkdownSource.parser()
        parser.plugins.append(WikiPlugin(source))
        guard case .parsed(let document, _) = parser.parseOutcome(source) else { return XCTFail("Expected Markdown") }
        let rendered = await MarkdownDocumentRenderer.render(document: document, outline: [], snapshot: theme, contentWidth: 600)
        XCTAssertEqual(rendered.attributedString.string.components(separatedBy: "[[Note]]").count - 1, 3)
    }

    func testAttachmentScanDoesNotSkipSiblings() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let library = LibraryRecord(displayName: "Test", rootPath: root.path, exclusions: ["*.tmp"])
        let context = WikiLibrary(library: library, source: DocumentID(libraryID: library.id, relativePath: "A.md"))
        let paths = (1...12).map { "Folder-\($0)/pic.png" }.sorted()
        for (index, path) in paths.enumerated() {
            let file = root.appendingPathComponent(path)
            try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: file)
            try Data().write(to: root.appendingPathComponent("ignore-\(index).tmp"))
            try fm.createSymbolicLink(at: root.appendingPathComponent("link-\(index).png"), withDestinationURL: file)
        }
        let link = try XCTUnwrap(WikiLink.matches("![[pic.png]]").first)
        XCTAssertEqual(context.attachmentIndex().targets(link, from: "A.md"), paths)
    }

    func testWikiPathSeparatorsBeforeCombiningMarks() throws {
        let route = "\u{301}Route"
        let source = "Trips/\(route).md"
        let index = WikiIndex(paths: [source, "\(route).md", "Other.md", "Trips/Other.md"])
        func targets(_ path: String) throws -> [String] {
            index.targets(try XCTUnwrap(WikiLink.matches("[[\(path)]]").first), from: source)
        }
        XCTAssertEqual(try targets("./Other"), ["Trips/Other.md"])
        XCTAssertEqual(try targets("Trips/\(route)"), [source])
        XCTAssertEqual(try targets("./\(route)"), [source])
        XCTAssertEqual(try targets("../\(route)"), ["\(route).md"])
        XCTAssertEqual(try targets("/\(route)"), ["\(route).md"])
        XCTAssertEqual(try targets(route), [source, "\(route).md"].sorted())
        XCTAssertEqual(try targets("../../\(route)"), [])
        XCTAssertEqual(try targets("//\(route)"), [])
    }

    func testLookup() throws {
        let index = WikiIndex(paths: ["Trips/Map.md", "Other/map.markdown", "Trips/Map.png", "A.B.md"], aliases: ["A.B.md": ["Atlas"]])
        func resolve(_ value: String) throws -> [String] {
            index.targets(try XCTUnwrap(WikiLink.matches("[[\(value)]]").first), from: "Trips/Start.md")
        }
        let nested = WikiIndex(paths: ["Trips/Map.md", "Archive/Trips/Map.md"])
        XCTAssertEqual(nested.targets(try XCTUnwrap(WikiLink.matches("[[Trips/Map]]").first), from: "Start.md"), ["Trips/Map.md"])
        XCTAssertEqual(try resolve("map"), ["Other/map.markdown", "Trips/Map.md"])
        XCTAssertEqual(try resolve("./map"), ["Trips/Map.md"])
        XCTAssertEqual(try resolve("Trips/Map#A heading|Label"), ["Trips/Map.md"])
        XCTAssertEqual(try resolve("../Other/map.markdown"), ["Other/map.markdown"])
        XCTAssertEqual(try resolve("A.B"), ["A.B.md"])
        XCTAssertEqual(try resolve("Atlas"), ["A.B.md"])
        XCTAssertEqual(try resolve("#Here"), ["Trips/Start.md"])
        XCTAssertEqual(try resolve("../../Trips/Map"), [])
        XCTAssertEqual(try resolve("https://example.org/Map"), [])
    }

    func testLiveOffsets() throws {
        let line = "☀️ [[Trips/Map#Base camp|路线]] and `[[literal]]` and \\[[escaped]] [link](A.md)"
        let markup = LivePreviewMarkup(theme: theme)
        func destination(_ word: String) -> String? { markup.link(in: line, at: (line as NSString).range(of: word).location) }
        XCTAssertEqual(WikiLink.decode(try XCTUnwrap(destination("路线")))?.heading, "Base camp")
        XCTAssertNil(destination("literal"))
        XCTAssertNil(destination("escaped"))
        XCTAssertEqual(destination("link"), "A.md")
        let storage = NSTextStorage(string: line, attributes: MarkdownLivePreview.bodyAttributes(for: theme))
        let paragraph = try XCTUnwrap(markup.paragraph(line, range: NSRange(location: 0, length: storage.length), storage: storage, reveal: false))
        XCTAssertEqual(paragraph.attributedString.length, storage.length)
        XCTAssertEqual(storage.string, line)
    }

    func testUpgradeRefreshesRejectedMetadataWithoutOutgoingLinks() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
        let url = root.appendingPathComponent(".search.sqlite")
        let original = try SearchIndex(databaseURL: url)
        let files = [
            "Lab.md": "---\ntitle: R&D * Lab\naliases: [Workshop]\ntags: [science]\n---\n# Lab",
            "Field.md": "---\ntitle: R&D * Field\ntags: [outside]\n...\n# Field",
            "Plain.md": "Read about aliases and tags.",
            "Other.md": "R&D * Lab"
        ]
        // The tags-only parser rejected the entire header. Cache its actual
        // Markdown projection (including Setext headings), not raw YAML.
        for (name, text) in files {
            try text.write(to: root.appendingPathComponent(name), atomically: true, encoding: .utf8)
            let old = MarkdownRecordExtractor.extract(source: text, fallbackTitle: name) { _ in }
            try await original.upsert(SearchRecord(libraryID: library.id, relativePath: name, revision: DocumentRevisionHasher.sha256Hex(data: Data(text.utf8)), title: old.title, headings: old.headings, body: old.body, outboundLinks: []))
        }
        let prior = try await original.syncLibrary(library)
        XCTAssertEqual(prior.unchangedCount, files.count)
        let priorAliases = try await original.aliases(in: library.id)
        let priorTags = try await original.tagCounts(in: [library])
        XCTAssertTrue(priorAliases.isEmpty)
        XCTAssertTrue(priorTags.isEmpty)
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_exec(db, "PRAGMA user_version = 1", nil, nil, nil), SQLITE_OK)

        let upgraded = try SearchIndex(databaseURL: url)
        let pending = try await upgraded.needsExtraction(in: library.id)
        XCTAssertEqual(pending, ["Lab.md", "Field.md"])
        let sync = try await upgraded.syncLibrary(library)
        XCTAssertEqual(sync.indexedCount, 2)
        XCTAssertEqual(sync.unchangedCount, 2)
        let aliases = try await upgraded.aliases(in: library.id)
        let tags = try await upgraded.tagCounts(in: [library])
        XCTAssertEqual(aliases, ["Lab.md": ["Workshop"]])
        XCTAssertEqual(tags, ["science": 1, "outside": 1])
        let reopened = try SearchIndex(databaseURL: url)
        let stable = try await reopened.syncLibrary(library)
        XCTAssertEqual(stable.indexedCount, 0)
        XCTAssertEqual(stable.unchangedCount, files.count)
        for (name, text) in files {
            XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(name)), Data(text.utf8))
        }
    }

    func testUpgradeBackfillsUnchangedNotes() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
        let url = root.appendingPathComponent(".search.sqlite")
        let original = try SearchIndex(databaseURL: url)
        for (name, text) in ["Map.md": "# Map", "Source.md": "---\r\ntags: [travel]\r\n---\r\nSee [[Map]]"] {
            try text.write(to: root.appendingPathComponent(name), atomically: true, encoding: .utf8)
            try await original.upsert(SearchRecord(libraryID: library.id, relativePath: name, revision: DocumentRevisionHasher.sha256Hex(data: Data(text.utf8)), title: name, headings: [], body: text, outboundLinks: []))
        }
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_exec(db, "PRAGMA user_version = 1", nil, nil, nil), SQLITE_OK)
        let upgraded = try SearchIndex(databaseURL: url)
        let sync = try await upgraded.syncLibrary(library)
        XCTAssertEqual(sync.indexedCount, 1)
        let matches = try await upgraded.backlinks(libraryID: library.id, relativePath: "Map.md", allowedLibraryIDs: [library.id])
        XCTAssertEqual(matches.map(\.relativePath), ["Source.md"])
        let stable = try await upgraded.syncLibrary(library)
        XCTAssertEqual(stable.unchangedCount, 2)
    }

    func testReaderAndBacklinks() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = LibraryRecord(displayName: "Field notes", rootPath: root.path, exclusions: ["private.png"])
        let id = DocumentID(libraryID: library.id, relativePath: "Start.md")
        let source = """
        ---
        tags: [travel]
        ---
        # Start

        🌌 [[Map#Route plan|Directions]] and ![[Map#Section]].

        `[[Code]]` and \\[[Map]] then [[Map]] and [ordinary](Other.md).

        ```
        [[Fence]]
        ```

        ![[Blue hour.png|120x80]]
        """
        try source.write(to: root.appendingPathComponent("Start.md"), atomically: true, encoding: .utf8)
        try "# Map".write(to: root.appendingPathComponent("Map.md"), atomically: true, encoding: .utf8)
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 12, pixelsHigh: 6, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        for name in ["Blue hour.png", "private.png"] { try data.write(to: root.appendingPathComponent(name)) }
        try FileManager.default.createSymbolicLink(atPath: root.appendingPathComponent("alias.png").path, withDestinationPath: "Blue hour.png")
        let context = WikiLibrary(library: library, source: id)
        XCTAssertNil(context.file("private.png"))
        XCTAssertNil(context.file("alias.png"))
        XCTAssertNil(context.file("../Start.md"))
        XCTAssertNil(context.file("Blue hour.png", readLimit: 1))
        let images = WikiImages(context)
        let link = try XCTUnwrap(WikiLink.matches("![[Blue hour.png]]").first)
        let cancelled = Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            return await images.display(link.href)?.image
        }
        _ = await cancelled.value
        let fresh = await images.display(link.href)?.image
        XCTAssertNotNil(fresh)
        let media = LivePreviewMedia(document: root.appendingPathComponent("Start.md"), libraryRoot: root, theme: .lightDefault)
        media.wikiImages = WikiImages(context)
        let line = "![[Blue hour.png|480]]\n"
        let storage = NSTextStorage(string: line)
        media.index(storage.mutableString)
        let range = NSRange(location: 0, length: storage.length)
        // A file event can cancel the decode and empty the cache. Follow
        // TextKit's redraw callback, including invalidations during a load.
        var renderedLine: NSTextParagraph?
        media.onReady = { [weak media] row in
            guard row == range, renderedLine == nil else { return }
            renderedLine = media?.paragraph(line, range: row, storage: storage, active: NSNotFound)
        }
        defer { media.onReady = nil; media.detach() }
        XCTAssertNil(media.paragraph(line, range: range, storage: storage, active: NSNotFound))
        for _ in 0..<300 where renderedLine == nil { try await Task.sleep(for: .milliseconds(10)) }
        let display = try XCTUnwrap(renderedLine, "Live Preview never delivered the wiki thumbnail")
        XCTAssertEqual(display.attributedString.length, storage.length)
        let liveStyle = try XCTUnwrap(display.attributedString.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle)
        XCTAssertEqual(liveStyle.alignment, .left)
        XCTAssertEqual((display.attributedString.attribute(.attachment, at: 0, effectiveRange: nil) as? NSTextAttachment)?.image?.accessibilityDescription, "Blue hour.png, image attachment")
        XCTAssertEqual((display.attributedString.attribute(.attachment, at: 0, effectiveRange: nil) as? NSTextAttachment)?.image?.size, CGSize(width: 480, height: 240))
        XCTAssertNil(media.paragraph(line, range: range, storage: storage, active: 3))
        XCTAssertEqual(storage.string, line)
        let loaded = try DocumentLoader.load(documentID: id, in: library)
        let doc = try XCTUnwrap(loaded.parsedDocument)
        let rendered = await MarkdownDocumentRenderer.render(document: doc, outline: loaded.outline, snapshot: theme, contentWidth: 600, images: WikiImages(context))
        let text = rendered.attributedString
        XCTAssertTrue(text.string.contains("Directions"), text.string)
        XCTAssertTrue(text.string.contains("[[Map]] then Map"), text.string)
        XCTAssertTrue(text.string.contains("[[Fence]]"))
        XCTAssertTrue(text.string.contains("[[Code]]"))
        let imageRange = (text.string as NSString).range(of: "\u{fffc}")
        XCTAssertNotEqual(imageRange.location, NSNotFound, text.string)
        if imageRange.location != NSNotFound {
            let readStyle = try XCTUnwrap(text.attribute(.paragraphStyle, at: imageRange.location, effectiveRange: nil) as? NSParagraphStyle)
            XCTAssertEqual(readStyle.alignment, liveStyle.alignment)
            XCTAssertEqual(readStyle.lineHeightMultiple, 1)
            XCTAssertEqual(readStyle.paragraphSpacing, liveStyle.paragraphSpacing)
            XCTAssertEqual((text.attribute(.attachment, at: imageRange.location, effectiveRange: nil) as? NSTextAttachment)?.bounds.size, CGSize(width: 120, height: 80))
        }
        let historical = await MarkdownDocumentRenderer.render(document: doc, outline: loaded.outline, snapshot: theme, contentWidth: 600)
        XCTAssertTrue(historical.attributedString.string.contains("Blue hour.png"))
        let index = try SearchIndex(databaseURL: root.appendingPathComponent(".test.sqlite"))
        func refs() async throws -> [SearchResult] {
            _ = try await index.syncLibrary(library)
            return try await index.backlinks(libraryID: library.id, relativePath: "Map.md", allowedLibraryIDs: [library.id])
        }
        let one = try await refs()
        XCTAssertEqual(one.first?.references.count, 3)
        let duplicate = root.appendingPathComponent("Map.markdown")
        try "# Duplicate".write(to: duplicate, atomically: true, encoding: .utf8)
        let two = try await refs()
        XCTAssertTrue(two.isEmpty)
        try FileManager.default.removeItem(at: duplicate)
        let again = try await refs()
        XCTAssertEqual(again, one)
    }
}
