import AppKit
import MarkdownKit
@testable import NeonInkCore
@testable import NeonInkRendering
import SQLite3
import XCTest

@MainActor
final class WikiTests: XCTestCase {
    let theme = AppearancePreferences.default.snapshot(for: .light)

    func testLookup() throws {
        let index = WikiIndex(paths: ["Trips/Map.md", "Other/map.markdown", "Trips/Map.png", "A.B.md"], aliases: ["A.B.md": ["Atlas"]])
        func resolve(_ value: String) throws -> [String] {
            index.targets(try XCTUnwrap(WikiLink.matches("[[\(value)]]").first), from: "Trips/Start.md")
        }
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

    func testUpgradeBackfillsUnchangedNotes() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
        let url = root.appendingPathComponent(".search.sqlite")
        let original = try SearchIndex(databaseURL: url)
        for (name, text) in ["Map.md": "# Map", "Source.md": "See [[Map]]"] {
            try text.write(to: root.appendingPathComponent(name), atomically: true, encoding: .utf8)
            try await original.upsert(SearchRecord(libraryID: library.id, relativePath: name, revision: SearchRecord.contentRevision(for: text), title: name, headings: [], body: text, outboundLinks: []))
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
        let media = LivePreviewMedia(document: root.appendingPathComponent("Start.md"), libraryRoot: root, theme: .lightDefault)
        media.wikiImages = WikiImages(context)
        let line = "![[Blue hour.png|480]]\n"
        let storage = NSTextStorage(string: line)
        media.index(storage.mutableString)
        let range = NSRange(location: 0, length: storage.length)
        let ready = expectation(description: "Live image")
        media.onReady = { _ in ready.fulfill() }
        XCTAssertNil(media.paragraph(line, range: range, storage: storage, active: NSNotFound))
        await fulfillment(of: [ready], timeout: 3)
        let display = try XCTUnwrap(media.paragraph(line, range: range, storage: storage, active: NSNotFound))
        XCTAssertEqual(display.attributedString.length, storage.length)
        XCTAssertEqual((display.attributedString.attribute(.attachment, at: 0, effectiveRange: nil) as? NSTextAttachment)?.image?.size, CGSize(width: 480, height: 240))
        XCTAssertNil(media.paragraph(line, range: range, storage: storage, active: 3))
        XCTAssertEqual(storage.string, line)
        let loaded = try DocumentLoader.load(documentID: id, in: library)
        let doc = try XCTUnwrap(loaded.parsedDocument)
        let rendered = await MarkdownDocumentRenderer.render(document: doc, outline: loaded.outline, snapshot: theme, contentWidth: 600, wiki: context)
        let text = rendered.attributedString
        XCTAssertTrue(text.string.contains("Directions"), text.string)
        XCTAssertTrue(text.string.contains("[[Map]] then Map"), text.string)
        XCTAssertTrue(text.string.contains("[[Fence]]"))
        XCTAssertTrue(text.string.contains("[[Code]]"))
        let imageRange = (text.string as NSString).range(of: "\u{fffc}")
        XCTAssertNotEqual(imageRange.location, NSNotFound, text.string)
        if imageRange.location != NSNotFound {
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
