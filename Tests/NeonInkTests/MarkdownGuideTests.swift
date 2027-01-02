import AppKit
import MarkdownKit
@testable import NeonInkCore
import NeonInkDesktop
@testable import NeonInkRendering
import XCTest

@MainActor
final class MarkdownGuideTests: XCTestCase {
    func testPublishedExamplesRenderInTheReader() async throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = LibraryRecord(displayName: "Guide", rootPath: root.path)
        let id = DocumentID(libraryID: library.id, relativePath: "Guide.md")
        let file = root.appendingPathComponent(id.relativePath)
        let context = WikiLibrary(library: library, source: id)
        let fm = FileManager.default
        for path in ["clips/demo.mp4", "files/guide.pdf", "photos/ridge.jpg"] {
            let url = root.appendingPathComponent(path)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if path.hasSuffix(".jpg") {
                let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 4, pixelsHigh: 2, bitsPerSample: 8, samplesPerPixel: 3, hasAlpha: false, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
                try XCTUnwrap(rep.representation(using: .jpeg, properties: [:])).write(to: url)
            } else {
                try Data([0]).write(to: url)
            }
        }
        try MarkdownGuide.text.write(to: file, atomically: true, encoding: .utf8)
        let guide = try DocumentLoader.load(documentID: id, in: library)
        let examples = try XCTUnwrap(guide.parsedDocument).children.compactMap { $0 as? CodeBlockNode }.filter { $0.language == "markdown" }
        XCTAssertEqual(examples.count, 8)
        var kinds = [RenderedBlock.Kind]()
        var videos = [String]()
        var pictures = 0
        var links = [String]()
        var diagrams = 0
        var tags = [String]()
        var aliases = [String]()
        for example in examples {
            try example.code.write(to: file, atomically: true, encoding: .utf8)
            let note = try DocumentLoader.load(documentID: id, in: library)
            let metadata = MarkdownMetadata.extract(from: example.code)
            tags += metadata.tags
            aliases += metadata.aliases
            let rendered = await MarkdownDocumentRenderer.render(document: try XCTUnwrap(note.parsedDocument), outline: note.outline, snapshot: AppearancePreferences.default.snapshot(for: .light), contentWidth: 640, images: WikiImages(context))
            kinds += rendered.blocks.map(\.kind)
            diagrams += rendered.mermaidDiagrams.count
            let text = rendered.attributedString
            XCTAssertFalse(text.string.contains("File not found"), example.code)
            text.enumerateAttributes(in: NSRange(location: 0, length: text.length)) { attrs, _, _ in
                if let url = attrs[.link] as? URL { links.append(url.absoluteString) }
                guard let attachment = attrs[.attachment] as? ReaderWikiAttachment else { return }
                if let video = attachment.video { videos.append(video.path) }
                else if attachment.image != nil { pictures += 1 }
            }
        }
        XCTAssertEqual(videos, ["clips/demo.mp4", "clips/demo.mp4"])
        XCTAssertEqual(pictures, 2)
        XCTAssertTrue(links.contains("https://example.org"))
        XCTAssertTrue(links.contains { WikiLink.decode($0)?.heading == "North shore" })
        XCTAssertTrue(tags.contains("field-notes"))
        XCTAssertTrue(aliases.contains("Winter itinerary"))
        XCTAssertEqual(diagrams, 1)
        for kind in [RenderedBlock.Kind.blockquote, .list, .table, .thematicBreak, .codeBlock(language: "swift")] {
            XCTAssertTrue(kinds.contains(kind), String(describing: kind))
        }
    }
}
