import AppKit
import CryptoKit
import Foundation
import MarkdownKit
@testable import NeonInkCore
@testable import NeonInkRendering
import WebKit
import XCTest

final class ReaderAndHTMLTests: XCTestCase {
    // MARK: - Helpers

    private func makeTempDirectory(prefix: String = "NeonInkReaderTests") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func writeData(_ data: Data, to relativePath: String, in root: URL) throws -> URL {
        let fileURL = root.appendingPathComponent(relativePath, isDirectory: false)
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try data.write(to: fileURL, options: .atomic)
        return fileURL
    }

    private func writeUTF8(_ text: String, to relativePath: String, in root: URL) throws -> URL {
        try writeData(Data(text.utf8), to: relativePath, in: root)
    }

    /// Generates a valid 1x1 RGBA PNG using AppKit so local image rendering tests need no external fixtures.
    private func makeTinyPNGData() throws -> Data {
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: 1,
            pixelsHigh: 1,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .calibratedRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else {
            throw XCTSkip("Could not allocate 1x1 NSBitmapImageRep.")
        }
        rep.setColor(NSColor(calibratedRed: 0.15, green: 0.45, blue: 0.85, alpha: 1.0), atX: 0, y: 0)
        guard let data = rep.representation(using: .png, properties: [:]) else {
            throw XCTSkip("Could not encode 1x1 PNG representation.")
        }
        XCTAssertNotNil(NSImage(data: data), "Generated 1x1 PNG must decode as a valid NSImage.")
        return data
    }

    private func sha256Hex(of url: URL) throws -> String {
        let data = try Data(contentsOf: url)
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func colorsApproximatelyEqual(_ lhs: NSColor, _ rhs: NSColor, tolerance: CGFloat = 0.02) -> Bool {
        guard let a = lhs.usingColorSpace(.sRGB), let b = rhs.usingColorSpace(.sRGB) else {
            return lhs == rhs
        }
        var ar: CGFloat = 0, ag: CGFloat = 0, ab: CGFloat = 0, aa: CGFloat = 0
        var br: CGFloat = 0, bg: CGFloat = 0, bb: CGFloat = 0, ba: CGFloat = 0
        a.getRed(&ar, green: &ag, blue: &ab, alpha: &aa)
        b.getRed(&br, green: &bg, blue: &bb, alpha: &ba)
        return abs(ar - br) <= tolerance
            && abs(ag - bg) <= tolerance
            && abs(ab - bb) <= tolerance
            && abs(aa - ba) <= tolerance
    }

    /// Generates a valid UTF-8 Markdown file with exact byte size `exactByteCount`, containing multi-byte `°`
    /// characters so `String.count < String.utf8.count`, ending with `# <finalHeading>\n`, and aligned so
    /// the 64 KiB boundary (`65536`) lands cleanly on an ASCII byte.
    private func makeSyntheticMarkdownFile(
        exactByteCount: Int,
        finalHeading: String,
        at fileURL: URL
    ) throws {
        let headerPrefix = "# Synthetic Boundary Document!\n\n" // 32 ASCII bytes
        let tail = "\n# \(finalHeading)\n"
        let headerBytes = Data(headerPrefix.utf8)
        let tailBytes = Data(tail.utf8)
        XCTAssertEqual(headerBytes.count, 32)
        XCTAssertGreaterThan(exactByteCount, headerBytes.count + tailBytes.count + 64)

        // Each 64-byte sentence contains a 2-byte UTF-8 degree sign '°' at bytes 23..24.
        // 32 sentences form one 2048-byte paragraph so 65536 is cleanly aligned on an ASCII byte
        // and 2 MiB produces ~1023 realistic paragraphs.
        let sentenceBody = "Sensor calibration 21.5°C: steady baseline readings verified.  " // 64 bytes? Check below.
        let sentenceEnd = "Sensor calibration 21.5°C: steady baseline readings verified.\n\n"
        var bodySentenceBytes = Data(sentenceBody.utf8)
        while bodySentenceBytes.count < 64 {
            bodySentenceBytes.append(0x20) // ASCII space
        }
        let endSentenceBytes = Data(sentenceEnd.utf8)
        XCTAssertEqual(bodySentenceBytes.count, 64)
        XCTAssertEqual(endSentenceBytes.count, 64)

        var paragraphChunk = Data(capacity: 2048)
        for _ in 0..<31 {
            paragraphChunk.append(bodySentenceBytes)
        }
        paragraphChunk.append(endSentenceBytes)
        XCTAssertEqual(paragraphChunk.count, 2048)

        var output = Data(capacity: exactByteCount)
        output.append(headerBytes)

        let budgetForBody = exactByteCount - headerBytes.count - tailBytes.count
        let fullChunks = budgetForBody / paragraphChunk.count
        for _ in 0..<fullChunks {
            output.append(paragraphChunk)
        }

        let remainder = budgetForBody - (fullChunks * paragraphChunk.count)
        if remainder > 0 {
            if remainder == 1 {
                output.append(0x0A) // '\n'
            } else {
                output.append(Data(repeating: 0x61, count: remainder - 1)) // 'a'
                output.append(0x0A)
            }
        }

        output.append(tailBytes)
        XCTAssertEqual(output.count, exactByteCount, "Synthetic file byte count must match target exactly.")

        let decoded = try XCTUnwrap(String(data: output, encoding: .utf8))
        XCTAssertLessThan(decoded.count, decoded.utf8.count, "Synthetic document must contain multi-byte UTF-8 characters.")

        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try output.write(to: fileURL, options: .atomic)
    }

    // MARK: - Rich Markdown Rendering (Standard & Extended Palettes)

    func testComfortableMeasureUsesTheFontAndPreservesLegacyPointWidths() throws {
        for typeface in ReadingTypeface.allCases {
            var prior: CGFloat = 0
            for size in [13.0, 16, 22] {
                let settings = ReadingTypographySettings(typeface: typeface, fontSize: size)
                let sample = "Walk along the northern shore to see the last blue light over the bay."
                let width = (sample as NSString).size(withAttributes: [.font: typeface.nsFont(size: size)]).width
                let capacity = Double(sample.count) * settings.proseWidth / width
                XCTAssertEqual(capacity, 70, accuracy: 5)
                XCTAssertGreaterThan(settings.layoutWidth, settings.proseWidth)
                XCTAssertGreaterThan(settings.proseWidth, prior)
                prior = settings.proseWidth
            }
        }
        var custom = ReadingTypographySettings(columnWidth: 816)
        var stored = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(custom)) as? [String: Any])
        stored.removeValue(forKey: "measure")
        let legacy = try JSONDecoder().decode(ReadingTypographySettings.self, from: JSONSerialization.data(withJSONObject: stored))
        XCTAssertEqual(legacy.measure, .custom)
        XCTAssertEqual(legacy.layoutWidth, 816)
        custom.measure = .comfortable
        var restored = try JSONDecoder().decode(ReadingTypographySettings.self, from: JSONEncoder().encode(custom))
        restored.measure = .custom
        XCTAssertEqual(restored, legacy)
    }

    func testProseAndCompactTablesKeepLinksAndNativeAlignment() async throws {
        let root = try makeTempDirectory(prefix: "Prose")
        defer { try? FileManager.default.removeItem(at: root) }
        let markdown = """
        # Aurora [notes](Notes.md)

        A short paragraph with a [link](Notes.md).

        | Lens | Aperture | Time |
        | :--- | :---: | ---: |
        | 20 mm | f/1.8 | 3 sec |
        | 35 mm | f/2.0 | 5 sec |
        """
        _ = try writeUTF8(markdown, to: "Camera.md", in: root)
        _ = try writeUTF8("# Notes", to: "Notes.md", in: root)
        let library = LibraryRecord(displayName: "Iceland", rootPath: root.path)
        let loaded = try DocumentLoader.load(documentID: .init(libraryID: library.id, relativePath: "Camera.md"), in: library)
        let document = try XCTUnwrap(loaded.parsedDocument)
        for appearance in [ThemeAppearance.light, .dark] {
            for extended in [false, true] {
                let prefs = AppearancePreferences(useExtendedLightPalette: extended, useExtendedDarkPalette: extended)
                let snapshot = prefs.snapshot(for: appearance)
                let rendered = await MarkdownDocumentRenderer.render(document: document, outline: loaded.outline, snapshot: snapshot,
                                                                     contentWidth: snapshot.typography.layoutWidth)
                let attr = rendered.attributedString
                func index(_ value: String) throws -> Int {
                    let position = (attr.string as NSString).range(of: value).location
                    return try XCTUnwrap(position == NSNotFound ? nil : position)
                }
                let headingColor = try attr.attribute(.foregroundColor, at: index("Aurora"), effectiveRange: nil) as? NSColor
                XCTAssertEqual(headingColor, extended ? snapshot.colors.heading1.nsColor : snapshot.colors.text.nsColor)
                for link in ["notes", "link"] {
                    let offset = try index(link)
                    XCTAssertNotNil(attr.attribute(.link, at: offset, effectiveRange: nil))
                    XCTAssertEqual(attr.attribute(.foregroundColor, at: offset, effectiveRange: nil) as? NSColor,
                                   extended ? snapshot.colors.link.nsColor : snapshot.colors.accent.nsColor)
                }
                let prose = try XCTUnwrap(attr.attribute(.paragraphStyle, at: index("A short"), effectiveRange: nil) as? NSParagraphStyle)
                XCTAssertGreaterThan(prose.headIndent, 0)
                XCTAssertEqual(prose.headIndent, -prose.tailIndent, accuracy: 0.01)
                for (cell, alignment) in [("20 mm", NSTextAlignment.left), ("f/1.8", .center), ("3 sec", .right)] {
                    let style = try XCTUnwrap(attr.attribute(.paragraphStyle, at: index(cell), effectiveRange: nil) as? NSParagraphStyle)
                    XCTAssertEqual(style.alignment, alignment)
                    let block = try XCTUnwrap(style.textBlocks.first as? NSTextTableBlock)
                    XCTAssertEqual(block.width(for: .border, edge: .minX), 0)
                    XCTAssertGreaterThan(block.width(for: .border, edge: .maxY), 0)
                }
            }
        }
    }

    @MainActor
    func testCompactTableUsesAvailableSpaceWithTheReviewInspectorOpen() async throws {
        let root = try makeTempDirectory(prefix: "ReadingTable")
        defer { try? FileManager.default.removeItem(at: root) }
        let markdown = """
        Packing list

        | Equipment | Quantity | Location | Notes |
        | --- | ---: | --- | --- |
        | Wide angle lens | 2 | Cabin | Check focus before boarding |
        | Tripod | 3 | Studio | Spare in the van |
        | Battery pack | 10 | Cabin | Keep warm |
        """
        _ = try writeUTF8(markdown, to: "List.md", in: root)
        let library = LibraryRecord(displayName: "Field Notes", rootPath: root.path)
        let loaded = try DocumentLoader.load(documentID: .init(libraryID: library.id, relativePath: "List.md"), in: library)
        let document = try XCTUnwrap(loaded.parsedDocument)
        let snapshot = AppearancePreferences.default.snapshot(for: .light)
        for width: CGFloat in [300, 338, snapshot.typography.layoutWidth] {
            let rendered = await MarkdownDocumentRenderer.render(document: document, outline: loaded.outline,
                                                                 snapshot: snapshot, contentWidth: width)
            let view = NSTextView(frame: NSRect(x: 0, y: 0, width: width, height: 1000))
            let container = try XCTUnwrap(view.textContainer)
            container.lineFragmentPadding = 0
            view.textStorage?.setAttributedString(rendered.attributedString)
            let manager = try XCTUnwrap(view.layoutManager)
            manager.ensureLayout(for: container)
            let string = view.string as NSString
            func bounds(_ word: String) throws -> NSRect {
                let match = string.range(of: word)
                let range = try XCTUnwrap(match.location == NSNotFound ? nil : match)
                let glyphs = manager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
                let box = manager.boundingRect(forGlyphRange: glyphs, in: container)
                var line = NSRange()
                _ = manager.lineFragmentRect(forGlyphAt: glyphs.location, effectiveRange: &line)
                XCTAssertGreaterThanOrEqual(NSMaxRange(line), NSMaxRange(glyphs), "\(word) broke mid-word at \(width) pt")
                XCTAssertLessThanOrEqual(box.maxX, width + 1)
                return box
            }
            let start = try bounds("Packing").minX
            XCTAssertEqual(try bounds("Equipment").minX, start, accuracy: 6)
            for word in ["Quantity", "Location", "Notes", "Battery", "boarding"] { _ = try bounds(word) }
        }
    }

    func testImagePreflightPreservesReferenceImagesAndBlocksOutsideSources() throws {
        let root = try makeTempDirectory(prefix: "ImagePreflight")
        defer { try? FileManager.default.removeItem(at: root) }
        let library = LibraryRecord(displayName: "Trips", rootPath: root.path)
        let local = try writeUTF8("png", to: "assets/sky.png", in: root)
        let id = DocumentID(libraryID: library.id, relativePath: "notes/plan.md")
        let body = """
        # 夜空

        > ![Local][sky]

        ![Remote][blocked]

        ![Outside][outside]

        [sky]: ../assets/sky.png
        [blocked]: https://example.com/sky.png
        [outside]: ../../outside.png
        """
        _ = try writeUTF8(body, to: id.relativePath, in: root)
        let loaded = try DocumentLoader.load(documentID: id, in: library)
        let document = try XCTUnwrap(loaded.parsedDocument)
        var images = [ImageNode]()
        func collect(_ node: MarkdownNode) {
            if let image = node as? ImageNode { images.append(image) }
            for child in node.children { collect(child) }
        }
        collect(document)
        XCTAssertEqual(images.map(\.altText), ["Local", "Remote", "Outside"])
        XCTAssertEqual(images.map(\.source), [local.resolvingSymlinksInPath().absoluteString, nil, nil])
        XCTAssertEqual(loaded.outline.map(\.title), ["夜空"])
    }

    func testMarkdownRenderingCoversAllElementsLocalImageAndLinkStyling() async throws {
        let root = try makeTempDirectory(prefix: "RichMarkdown")
        defer { try? FileManager.default.removeItem(at: root) }

        let pngData = try makeTinyPNGData()
        _ = try writeData(pngData, to: "assets/pixel.png", in: root)
        _ = try writeUTF8("# Linked Guide\n", to: "survey/Guide.md", in: root)

        let markdown = """
        # Heading One
        ## Heading Two
        ### Heading Three
        #### Heading Four
        ##### Heading Five
        ###### Heading Six

        Opening paragraph with **bold**, *italic*, `inlineCode()`, and a [Local Guide](survey/Guide.md) plus [External Docs](https://example.com/docs).

        - Bullet Alpha
        - [x] Completed task item
        - [ ] Pending task item

        1. Ordered first
        2. Ordered second

        > Blockquote wisdom from architecture notes.

        | Metric | Value |
        | --- | --- |
        | Latency | 12ms |
        | Throughput | 980/s |

        ```swift
        struct ReaderSample {
            let title = "Neon Ink"
        }
        ```

        ![Local Pixel](assets/pixel.png)

        ![Blocked Remote](https://example.com/remote.png)
        """

        _ = try writeUTF8(markdown, to: "Showcase.md", in: root)

        let library = LibraryRecord(displayName: "ShowcaseLib", rootPath: root.path)
        let docID = DocumentID(libraryID: library.id, relativePath: "Showcase.md")

        let loaded = try DocumentLoader.load(documentID: docID, in: library)
        XCTAssertTrue(loaded.canRenderRichMarkdown)
        XCTAssertNil(loaded.fallbackReason)
        XCTAssertEqual(loaded.outline.map(\.level), [1, 2, 3, 4, 5, 6])
        let parsedDocument = try XCTUnwrap(loaded.parsedDocument)

        // Use Neon palette where accent (#FF4DB8) and link (#FF66C4) are clearly distinct
        var prefs = AppearancePreferences(
            mode: .dark,
            selectedDarkThemeID: "neon",
            useExtendedDarkPalette: false
        )
        let standardSnapshot = prefs.snapshot(for: .dark)
        let standardRendered = await MarkdownDocumentRenderer.render(
            document: parsedDocument,
            outline: loaded.outline,
            snapshot: standardSnapshot,
            contentWidth: 720
        )

        prefs.useExtendedDarkPalette = true
        let extendedSnapshot = prefs.snapshot(for: .dark)
        let extendedRendered = await MarkdownDocumentRenderer.render(
            document: parsedDocument,
            outline: loaded.outline,
            snapshot: extendedSnapshot,
            contentWidth: 720
        )

        for (label, rendered, snapshot) in [
            ("standard", standardRendered, standardSnapshot),
            ("extended", extendedRendered, extendedSnapshot)
        ] {
            let attr = rendered.attributedString
            let text = attr.string
            let fullRange = NSRange(location: 0, length: attr.length)

            // Headings H1-H6 present and font sizes descend monotonically
            XCTAssertEqual(rendered.headings.map(\.outline.level), [1, 2, 3, 4, 5, 6], "[\(label)] Expected H1-H6.")
            let headingFontSizes: [CGFloat] = rendered.headings.compactMap { heading in
                (attr.attribute(.font, at: heading.range.location, effectiveRange: nil) as? NSFont)?.pointSize
            }
            XCTAssertEqual(headingFontSizes.count, 6, "[\(label)] Expected fonts on all 6 headings.")
            for i in 0..<(headingFontSizes.count - 1) {
                XCTAssertGreaterThan(
                    headingFontSizes[i],
                    headingFontSizes[i + 1],
                    "[\(label)] Heading H\(i + 1) font size should exceed H\(i + 2)."
                )
            }

            // Lists & task checkboxes
            XCTAssertTrue(rendered.blocks.contains { $0.kind == .list }, "[\(label)] Expected list block.")
            XCTAssertTrue(text.contains("Completed task item"), "[\(label)] Missing completed task text.")
            XCTAssertTrue(text.contains("Pending task item"), "[\(label)] Missing pending task text.")

            // Fenced code blocks & blockquotes
            XCTAssertFalse(rendered.codeBlockRanges.isEmpty, "[\(label)] Expected code block range.")
            XCTAssertFalse(rendered.blockquoteRanges.isEmpty, "[\(label)] Expected blockquote range.")
            XCTAssertTrue(text.contains("ReaderSample"), "[\(label)] Missing code block content.")
            XCTAssertTrue(text.contains("Blockquote wisdom"), "[\(label)] Missing blockquote content.")

            // Tables rendered with NSTextTableBlock
            XCTAssertTrue(rendered.blocks.contains { $0.kind == .table }, "[\(label)] Expected table block.")
            var foundTableBlock = false
            attr.enumerateAttribute(.paragraphStyle, in: fullRange, options: []) { value, _, stop in
                if let style = value as? NSParagraphStyle,
                   style.textBlocks.contains(where: { $0 is NSTextTableBlock }) {
                    foundTableBlock = true
                    stop.pointee = true
                }
            }
            XCTAssertTrue(foundTableBlock, "[\(label)] Expected NSTextTableBlock in rendered table.")

            // Local relative image attached via NSTextAttachment; remote image neutralized
            var attachments: [NSTextAttachment] = []
            attr.enumerateAttribute(.attachment, in: fullRange, options: []) { value, _, _ in
                if let attachment = value as? NSTextAttachment {
                    attachments.append(attachment)
                }
            }
            XCTAssertEqual(
                attachments.count,
                1,
                "[\(label)] Expected exactly 1 NSTextAttachment for the local 1x1 PNG (remote image must be blocked)."
            )

            // Links underlined and colored according to standard vs extended palette mode
            let expectedLinkColor = snapshot.useExtendedPalette
                ? snapshot.colors.link.nsColor
                : snapshot.colors.accent.nsColor
            var linkCount = 0
            attr.enumerateAttribute(.link, in: fullRange, options: []) { value, range, _ in
                guard value != nil else { return }
                linkCount += 1
                let underline = attr.attribute(.underlineStyle, at: range.location, effectiveRange: nil) as? Int
                XCTAssertEqual(
                    underline,
                    NSUnderlineStyle.single.rawValue,
                    "[\(label)] Links must be underlined."
                )
                if let fg = attr.attribute(.foregroundColor, at: range.location, effectiveRange: nil) as? NSColor {
                    XCTAssertTrue(
                        colorsApproximatelyEqual(fg, expectedLinkColor),
                        "[\(label)] Link color mismatch."
                    )
                } else {
                    XCTFail("[\(label)] Expected foreground color on link.")
                }
            }
            XCTAssertGreaterThanOrEqual(linkCount, 2, "[\(label)] Expected both links to be styled.")
        }
    }

    func testConcurrentRendersKeepFenceFontsLabelsAndSyntaxColorsSeparate() async throws {
        let root = try makeTempDirectory(prefix: "CodeFences")
        defer { try? FileManager.default.removeItem(at: root) }
        let markdown = """
        # Night watch

        ```mermaid
        flowchart TD
            A --> B
        ```

        ```swift
        let exposure = 17
        ```

        ```
        35 mm · ƒ/2
        ```
        """
        _ = try writeUTF8(markdown, to: "Plan.md", in: root)
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
        let id = DocumentID(libraryID: library.id, relativePath: "Plan.md")
        let loaded = try DocumentLoader.load(documentID: id, in: library)
        let document = try XCTUnwrap(loaded.parsedDocument)
        let outline = loaded.outline
        let light = AppearancePreferences(useExtendedLightPalette: true).snapshot(for: .light)
        let dark = AppearancePreferences(
            useExtendedDarkPalette: true,
            typography: ReadingTypographySettings(fontSize: 21)
        ).snapshot(for: .dark)

        // Restoring a document and updating its width or appearance can overlap.
        let renders = [light, dark].map { snapshot in
            Task.detached {
                await MarkdownDocumentRenderer.render(
                    document: document, outline: outline, snapshot: snapshot, contentWidth: 640
                )
            }
        }
        for (snapshot, task) in zip([light, dark], renders) {
            let rendered = await task.value
            let theme = MarkdownDocumentRenderer.makeMarkdownKitTheme(from: snapshot)
            let text = rendered.attributedString
            let string = text.string as NSString
            XCTAssertEqual(rendered.codeBlockRanges.count, 3)
            XCTAssertEqual(rendered.mermaidDiagrams.count, 1)
            let diagram = try XCTUnwrap(rendered.mermaidDiagrams.first)
            XCTAssertTrue(string.substring(with: diagram.sourceRange).contains("A --> B"))
            guard (1..<text.length).contains(diagram.attachmentRange.location) else {
                return XCTFail("Missing Mermaid attachment after the source")
            }
            let spacer = diagram.attachmentRange.location - 1
            XCTAssertEqual(string.substring(with: NSRange(location: spacer, length: 1)), "\n")
            XCTAssertEqual(text.attribute(.font, at: spacer, effectiveRange: nil) as? NSFont, theme.typography.codeBlock.font)

            for (sample, font) in [
                ("MERMAID\n", theme.codeBlock.labelFont),
                ("SWIFT\n", theme.codeBlock.labelFont),
                ("flowchart TD\n    A --> B", theme.typography.codeBlock.font),
                ("let exposure = 17", theme.typography.codeBlock.font),
                ("35 mm · ƒ/2", theme.typography.codeBlock.font)
            ] {
                let range = string.range(of: sample)
                guard range.location != NSNotFound else { return XCTFail("Missing fence text: \(sample)") }
                text.enumerateAttribute(.font, in: range) { value, _, _ in
                    XCTAssertEqual(value as? NSFont, font, sample)
                }
            }
            for (sample, expected) in [
                ("let exposure", snapshot.colors.syntaxKeyword),
                ("17", snapshot.colors.syntaxNumber),
                ("35 mm", snapshot.colors.codeText)
            ] {
                let start = string.range(of: sample).location
                guard start != NSNotFound else { return XCTFail("Missing token: \(sample)") }
                let actual = try XCTUnwrap(text.attribute(.foregroundColor, at: start, effectiveRange: nil) as? NSColor)
                XCTAssertEqual(HexColor(nsColor: actual).hex, expected.hex, sample)
            }
        }
    }

    // MARK: - Cross-Block Text Selection & Copying in NSTextView

    @MainActor
    func testCrossBlockTextSelectionAndCopyingInNSTextView() async throws {
        let root = try makeTempDirectory(prefix: "Selection")
        defer { try? FileManager.default.removeItem(at: root) }

        let markdown = """
        # Selection Heading

        Selection body paragraph spanning cleanly across blocks.

        - List item alpha
        - List item beta

        | ColOne | ColTwo |
        | --- | --- |
        | CellRed | CellBlue |

        ```swift
        let selectionSentinel = 42
        ```
        """
        _ = try writeUTF8(markdown, to: "Selection.md", in: root)
        let library = LibraryRecord(displayName: "SelectionLib", rootPath: root.path)
        let loaded = try DocumentLoader.load(
            documentID: DocumentID(libraryID: library.id, relativePath: "Selection.md"),
            in: library
        )
        let parsedDocument = try XCTUnwrap(loaded.parsedDocument)

        let snapshot = AppearancePreferences.default.snapshot(for: .light)
        let rendered = await MarkdownDocumentRenderer.render(
            document: parsedDocument,
            outline: loaded.outline,
            snapshot: snapshot,
            contentWidth: 720
        )

        let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 720, height: 1400))
        textView.isEditable = false
        textView.isSelectable = true
        textView.textStorage?.setAttributedString(rendered.attributedString)
        if let container = textView.textContainer {
            textView.layoutManager?.ensureLayout(for: container)
        }

        let nsText = textView.string as NSString
        let startRange = nsText.range(of: "Selection Heading")
        let endRange = nsText.range(of: "selectionSentinel = 42")
        XCTAssertNotEqual(startRange.location, NSNotFound)
        XCTAssertNotEqual(endRange.location, NSNotFound)

        let spanningRange = NSRange(
            location: startRange.location,
            length: NSMaxRange(endRange) - startRange.location
        )
        textView.setSelectedRange(spanningRange)

        XCTAssertEqual(textView.selectedRange(), spanningRange)
        let selectedPlain = nsText.substring(with: textView.selectedRange())
        let copiedAttributed = textView.attributedSubstring(forProposedRange: spanningRange, actualRange: nil)

        XCTAssertEqual(copiedAttributed?.string, selectedPlain)
        XCTAssertTrue(selectedPlain.contains("Selection Heading"))
        XCTAssertTrue(selectedPlain.contains("Selection body paragraph"))
        XCTAssertTrue(selectedPlain.contains("List item alpha"))
        XCTAssertTrue(selectedPlain.contains("CellRed"))
        XCTAssertTrue(selectedPlain.contains("CellBlue"))
        XCTAssertTrue(selectedPlain.contains("selectionSentinel = 42"))
    }

    // MARK: - Reading Anchor Capture & Reflow Recovery

    func testReadingAnchorRecoveryAcrossThemeAndTypographyChanges() async throws {
        let root = try makeTempDirectory(prefix: "AnchorRecovery")
        defer { try? FileManager.default.removeItem(at: root) }

        let targetSentence = "Unique telemetry calibration paragraph that must survive theme and typography reflow."
        let markdown = """
        # Field Manual

        Introductory narrative establishing baseline reading position.

        ## Hardware Overview

        Chassis thermal behavior remains consistent under continuous load.

        ### Calibration Procedure

        Prepare the optical gauge before inspecting the primary mirror assembly.

        \(targetSentence)

        Record the final offset and verify repeatability across three runs.

        ## Appendix

        Closing remarks and reference figures.
        """

        _ = try writeUTF8(markdown, to: "Manual.md", in: root)
        let library = LibraryRecord(displayName: "ManualLib", rootPath: root.path)
        let loaded = try DocumentLoader.load(
            documentID: DocumentID(libraryID: library.id, relativePath: "Manual.md"),
            in: library
        )
        let parsedDocument = try XCTUnwrap(loaded.parsedDocument)

        // Initial render: Paper light, 16 pt System Sans, 720 pt column width
        let initialPrefs = AppearancePreferences(
            mode: .light,
            selectedLightThemeID: "paper",
            useExtendedLightPalette: false,
            typography: ReadingTypographySettings(
                typeface: .systemSans,
                fontSize: 16,
                lineSpacingMultiple: 1.5,
                columnWidth: 720
            )
        )
        let renderedInitial = await MarkdownDocumentRenderer.render(
            document: parsedDocument,
            outline: loaded.outline,
            snapshot: initialPrefs.snapshot(for: .light),
            contentWidth: 720
        )

        let initialRange = (renderedInitial.attributedString.string as NSString).range(of: targetSentence)
        XCTAssertNotEqual(initialRange.location, NSNotFound)

        let anchor = renderedInitial.makeReadingAnchor(
            atCharacterOffset: initialRange.location,
            scrollFraction: 0.55
        )
        XCTAssertEqual(anchor.headingPath, ["Field Manual", "Hardware Overview", "Calibration Procedure"])
        XCTAssertTrue(anchor.snippet.contains("Unique telemetry calibration paragraph"))

        // Reflowed render: Midnight dark extended, 20 pt New York Serif, 580 pt column width
        let reflowedPrefs = AppearancePreferences(
            mode: .dark,
            selectedDarkThemeID: "midnight",
            useExtendedDarkPalette: true,
            typography: ReadingTypographySettings(
                typeface: .newYorkSerif,
                fontSize: 20,
                lineSpacingMultiple: 1.75,
                columnWidth: 580
            )
        )
        let renderedReflowed = await MarkdownDocumentRenderer.render(
            document: parsedDocument,
            outline: loaded.outline,
            snapshot: reflowedPrefs.snapshot(for: .dark),
            contentWidth: 580
        )

        let expectedReflowedRange = (renderedReflowed.attributedString.string as NSString).range(of: targetSentence)
        XCTAssertNotEqual(expectedReflowedRange.location, NSNotFound)

        let recoveredOffset = renderedReflowed.resolveCharacterOffset(for: anchor)
        XCTAssertEqual(
            recoveredOffset,
            expectedReflowedRange.location,
            "Reading anchor must recover the exact paragraph offset after theme + fontSize + columnWidth change."
        )
    }

    // MARK: - Parser Size Guard & 2 MiB Boundary

    func testFallbackCopyDistinguishesFullSourceFromExcerpts() {
        let large = DocumentFallbackReason.fileTooLarge(actualBytes: 3_145_728, limitBytes: 2_097_152)
        XCTAssertEqual(
            large.bannerMessage(for: .html),
            "This HTML file is too large to preview. Showing up to the first 64 KiB of source. (3.00 MiB file, 2 MiB limit)"
        )
        let invalid = DocumentFallbackReason.invalidUTF8
        XCTAssertTrue(invalid.bannerMessage(for: .markdown).contains("UTF-8"))
        XCTAssertFalse(invalid.bannerMessage(for: .markdown).contains("64 KiB"))
        XCTAssertTrue(invalid.bannerMessage(for: .html, isTruncatedExcerpt: true).contains("64 KiB"))
        let rejected = DocumentFallbackReason.parserRejected(actualBytes: 101, limitBytes: 100)
        XCTAssertTrue(rejected.bannerMessage(for: .markdown).contains("Showing the source instead."))
        XCTAssertTrue(rejected.bannerMessage(for: .markdown, isTruncatedExcerpt: true).contains("64 KiB"))
        XCTAssertEqual(DocumentFallbackReason.emptyDocument.title, "There’s nothing to format. Showing the source.")
    }

    func testParserSizeGuardAndTwoMiBBoundary() async throws {
        let root = try makeTempDirectory(prefix: "SizeGuard")
        defer { try? FileManager.default.removeItem(at: root) }

        let library = LibraryRecord(displayName: "BoundaryLib", rootPath: root.path)
        let snapshot = AppearancePreferences.default.snapshot(for: .light)

        // 1. Exactly 1 MiB (1_048_576 bytes) with multi-byte UTF-8 '°' characters
        let oneMiBHeading = "End of synthetic 1 MiB document"
        let oneMiBURL = root.appendingPathComponent("exact-1mib.md")
        try makeSyntheticMarkdownFile(exactByteCount: 1_048_576, finalHeading: oneMiBHeading, at: oneMiBURL)

        let loaded1MiB = try DocumentLoader.load(
            documentID: DocumentID(libraryID: library.id, relativePath: "exact-1mib.md"),
            in: library
        )
        XCTAssertTrue(loaded1MiB.canRenderRichMarkdown)
        XCTAssertFalse(loaded1MiB.isTruncatedExcerpt)
        XCTAssertEqual(loaded1MiB.fileSizeBytes, 1_048_576)
        XCTAssertEqual(loaded1MiB.outline.last?.title, oneMiBHeading)
        let rendered1MiB = await MarkdownDocumentRenderer.render(
            document: try XCTUnwrap(loaded1MiB.parsedDocument),
            outline: loaded1MiB.outline,
            snapshot: snapshot,
            contentWidth: 720
        )
        XCTAssertTrue(rendered1MiB.attributedString.string.contains(oneMiBHeading))

        // 2. Exactly 1 MiB + 1 byte (1_048_577 bytes)
        let oneMiBPlus1Heading = "End of synthetic 1 MiB plus 1 document"
        let oneMiBPlus1URL = root.appendingPathComponent("exact-1mib-plus-1.md")
        try makeSyntheticMarkdownFile(exactByteCount: 1_048_577, finalHeading: oneMiBPlus1Heading, at: oneMiBPlus1URL)

        let loaded1MiBPlus1 = try DocumentLoader.load(
            documentID: DocumentID(libraryID: library.id, relativePath: "exact-1mib-plus-1.md"),
            in: library
        )
        XCTAssertTrue(loaded1MiBPlus1.canRenderRichMarkdown)
        XCTAssertEqual(loaded1MiBPlus1.fileSizeBytes, 1_048_577)
        XCTAssertEqual(loaded1MiBPlus1.outline.last?.title, oneMiBPlus1Heading)
        let rendered1MiBPlus1 = await MarkdownDocumentRenderer.render(
            document: try XCTUnwrap(loaded1MiBPlus1.parsedDocument),
            outline: loaded1MiBPlus1.outline,
            snapshot: snapshot,
            contentWidth: 720
        )
        XCTAssertTrue(rendered1MiBPlus1.attributedString.string.contains(oneMiBPlus1Heading))

        // 3. Exactly 2 MiB (2_097_152 bytes) with timing measurement
        let twoMiBHeading = "End of synthetic 2 MiB document"
        let twoMiBURL = root.appendingPathComponent("exact-2mib.md")
        try makeSyntheticMarkdownFile(exactByteCount: 2_097_152, finalHeading: twoMiBHeading, at: twoMiBURL)

        let loadStart = CFAbsoluteTimeGetCurrent()
        let loaded2MiB = try DocumentLoader.load(
            documentID: DocumentID(libraryID: library.id, relativePath: "exact-2mib.md"),
            in: library
        )
        let loadElapsed = CFAbsoluteTimeGetCurrent() - loadStart

        XCTAssertTrue(loaded2MiB.canRenderRichMarkdown)
        XCTAssertNil(loaded2MiB.fallbackReason)
        XCTAssertFalse(loaded2MiB.isTruncatedExcerpt)
        XCTAssertEqual(loaded2MiB.fileSizeBytes, 2_097_152)
        XCTAssertEqual(loaded2MiB.outline.last?.title, twoMiBHeading)

        let renderStart = CFAbsoluteTimeGetCurrent()
        let rendered2MiB = await MarkdownDocumentRenderer.render(
            document: try XCTUnwrap(loaded2MiB.parsedDocument),
            outline: loaded2MiB.outline,
            snapshot: snapshot,
            contentWidth: 720
        )
        let renderElapsed = CFAbsoluteTimeGetCurrent() - renderStart
        print(
            String(
                format: "[NeonInkTests] 2 MiB Markdown load=%.3fs render=%.3fs chars=%d",
                loadElapsed,
                renderElapsed,
                rendered2MiB.attributedString.length
            )
        )
        XCTAssertTrue(rendered2MiB.attributedString.string.contains(twoMiBHeading))

        // 4. 2 MiB + 1 byte (2_097_153 bytes) rejected cleanly with bounded 64 KiB preview & zero writes
        let overLimitURL = root.appendingPathComponent("over-2mib.md")
        try makeSyntheticMarkdownFile(
            exactByteCount: 2_097_153,
            finalHeading: "Should not be richly parsed",
            at: overLimitURL
        )
        let hashBefore = try sha256Hex(of: overLimitURL)

        let loadedOverLimit = try DocumentLoader.load(
            documentID: DocumentID(libraryID: library.id, relativePath: "over-2mib.md"),
            in: library
        )
        XCTAssertFalse(loadedOverLimit.canRenderRichMarkdown)
        XCTAssertNil(loadedOverLimit.parsedDocument)
        XCTAssertTrue(loadedOverLimit.isTruncatedExcerpt)
        XCTAssertEqual(
            loadedOverLimit.fallbackReason,
            .fileTooLarge(actualBytes: 2_097_153, limitBytes: DocumentLoader.defaultMaxRenderBytes)
        )
        XCTAssertLessThanOrEqual(loadedOverLimit.sourceText.utf8.count, 65_536)
        XCTAssertEqual(try sha256Hex(of: overLimitURL), hashBefore, "Over-limit file must remain untouched on disk.")

        // 5. Invalid UTF-8 file produces .invalidUTF8 fallback
        let invalidBytes = Data([0x23, 0x20, 0xFF, 0xFE, 0x80, 0x81, 0x0A])
        _ = try writeData(invalidBytes, to: "broken-utf8.md", in: root)
        let loadedInvalidUTF8 = try DocumentLoader.load(
            documentID: DocumentID(libraryID: library.id, relativePath: "broken-utf8.md"),
            in: library
        )
        XCTAssertFalse(loadedInvalidUTF8.canRenderRichMarkdown)
        XCTAssertNil(loadedInvalidUTF8.parsedDocument)
        XCTAssertEqual(loadedInvalidUTF8.fallbackReason, .invalidUTF8)
    }

    // MARK: - HTMLIsolation Sanitization, Navigation Policy & Live WKWebView Verification

    func testPrepareIsolatedHTMLStripsScriptsAndMetaRefreshWhilePreservingStyles() {
        let rawHTML = """
        <!doctype html>
        <html>
        <head>
          <meta charset="utf-8">
          <meta http-equiv="refresh" content="0;url=https://evil.example/redirect">
          <style>body { color: #123456; background: #FAF5EA; }</style>
          <script>document.getElementById('status').textContent = 'Script ran';</script>
          <script src="https://evil.example/tracker.js"/>
        </head>
        <body>
          <p id="status">Script inactive</p>
        </body>
        </html>
        """

        let isolated = HTMLIsolation.prepareIsolatedHTML(rawHTML)

        XCTAssertTrue(isolated.contains(HTMLIsolation.strictCSPMetaTag))
        XCTAssertFalse(isolated.lowercased().contains("<script"))
        XCTAssertFalse(isolated.lowercased().contains("</script"))
        XCTAssertFalse(isolated.contains("Script ran"))
        XCTAssertFalse(isolated.lowercased().contains("http-equiv=\"refresh\""))
        XCTAssertTrue(isolated.contains("<style>body { color: #123456; background: #FAF5EA; }</style>"))
        XCTAssertTrue(isolated.contains("<p id=\"status\">Script inactive</p>"))

        // Document without <head> still gets strict CSP prepended and scripts stripped
        let headlessHTML = "<script>alert(1)</script><p>Plain fragment</p>"
        let isolatedHeadless = HTMLIsolation.prepareIsolatedHTML(headlessHTML)
        XCTAssertTrue(isolatedHeadless.hasPrefix(HTMLIsolation.strictCSPMetaTag))
        XCTAssertFalse(isolatedHeadless.lowercased().contains("<script"))
        XCTAssertTrue(isolatedHeadless.contains("<p>Plain fragment</p>"))
    }

    func testHTMLIsAllowedNavigationPolicy() throws {
        let workspace = try makeTempDirectory(prefix: "HTMLNavigation")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libraryRoot = workspace.appendingPathComponent("Library", isDirectory: true)
        let outsideDir = workspace.appendingPathComponent("Outside", isDirectory: true)
        try FileManager.default.createDirectory(at: libraryRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outsideDir, withIntermediateDirectories: true)

        let reportURL = try writeUTF8("<html><body>Report</body></html>", to: "reports/summary.html", in: libraryRoot)
        let siblingURL = try writeUTF8("<html><body>Sibling</body></html>", to: "reports/other.html", in: libraryRoot)
        let outsideURL = try writeUTF8("<html><body>Outside</body></html>", to: "secret.html", in: outsideDir)

        let symlinkEscape = libraryRoot.appendingPathComponent("reports/escape.html")
        try FileManager.default.createSymbolicLink(at: symlinkEscape, withDestinationURL: outsideURL)

        // Allowed: about:blank, exact canonical document URL, and same document with #fragment
        XCTAssertTrue(
            HTMLIsolation.isAllowedNavigation(
                url: URL(string: "about:blank")!,
                documentURL: reportURL,
                libraryRootURL: libraryRoot
            )
        )
        XCTAssertTrue(
            HTMLIsolation.isAllowedNavigation(
                url: reportURL,
                documentURL: reportURL,
                libraryRootURL: libraryRoot
            )
        )
        let fragmentURL = try XCTUnwrap(URL(string: reportURL.absoluteString + "#appendix"))
        XCTAssertTrue(
            HTMLIsolation.isAllowedNavigation(
                url: fragmentURL,
                documentURL: reportURL,
                libraryRootURL: libraryRoot
            )
        )

        // Blocked: remote URLs, javascript:, sibling HTML, query strings, traversal, symlink escape
        let queryURL = try XCTUnwrap(URL(string: reportURL.absoluteString + "?leak=1"))
        let traversalURL = libraryRoot
            .appendingPathComponent("reports/../../Outside/secret.html")

        let blockedURLs: [URL] = [
            URL(string: "https://example.com/report")!,
            URL(string: "http://example.com/report")!,
            URL(string: "javascript:alert(1)")!,
            siblingURL,
            queryURL,
            outsideURL,
            symlinkEscape,
            traversalURL
        ]

        for blocked in blockedURLs {
            XCTAssertFalse(
                HTMLIsolation.isAllowedNavigation(
                    url: blocked,
                    documentURL: reportURL,
                    libraryRootURL: libraryRoot
                ),
                "Expected navigation to \(blocked.absoluteString) to be blocked."
            )
        }
    }

    @MainActor
    func testIsolatedWebViewConfigurationAndLiveScriptBlocking() async throws {
        let workspace = try makeTempDirectory(prefix: "HTMLWebView")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libraryRoot = workspace.appendingPathComponent("Library", isDirectory: true)
        let ruleStoreDir = workspace.appendingPathComponent("RuleStore", isDirectory: true)
        try FileManager.default.createDirectory(at: libraryRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: ruleStoreDir, withIntermediateDirectories: true)

        let config = HTMLIsolation.makeIsolatedWebViewConfiguration()
        XCTAssertFalse(config.websiteDataStore.isPersistent)
        XCTAssertFalse(config.defaultWebpagePreferences.allowsContentJavaScript)
        XCTAssertFalse(config.preferences.javaScriptCanOpenWindowsAutomatically)

        // Verify root-scoped default-deny content rule list JSON is valid and compiles with WKContentRuleListStore
        let canonicalLibraryRoot = LibraryFileSystem.canonicalDirectoryURL(for: libraryRoot)
        let rootScopedRuleJSON = HTMLIsolation.makeContentRuleListJSON(
            allowingLocalRoot: canonicalLibraryRoot,
            standardizedRootURL: libraryRoot
        )
        let ruleJSONObject = try JSONSerialization.jsonObject(
            with: Data(rootScopedRuleJSON.utf8),
            options: []
        ) as? [[String: Any]]
        let rules = try XCTUnwrap(ruleJSONObject)
        XCTAssertGreaterThanOrEqual(rules.count, 5)
        let urlFilters = rules.compactMap { ($0["trigger"] as? [String: Any])?["url-filter"] as? String }
        XCTAssertEqual(urlFilters.first, ".*")
        XCTAssertFalse(urlFilters.contains("^file:///"), "Content rules must never allow unscoped file:/// URLs.")

        if let ruleStore = WKContentRuleListStore(url: ruleStoreDir) {
            let compiled = try await ruleStore.compileContentRuleList(
                forIdentifier: "neonink-test-block-remote",
                encodedContentRuleList: rootScopedRuleJSON
            )
            if let compiled {
                config.userContentController.add(compiled)
            }
        }

        let scriptedHTML = """
        <!doctype html>
        <html>
        <head>
          <meta charset="utf-8">
          <style>body { color: rgb(18, 52, 86); }</style>
        </head>
        <body>
          <p id="status">Script inactive</p>
          <script>
            document.getElementById('status').textContent = 'Script ran';
          </script>
        </body>
        </html>
        """
        let reportURL = try writeUTF8(scriptedHTML, to: "scripted.html", in: libraryRoot)

        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 640, height: 480), configuration: config)
        let waiter = NavigationWaiter()
        webView.navigationDelegate = waiter

        // 1. Load raw scripted HTML directly: allowsContentJavaScript == false alone must keep "Script inactive"
        try await waiter.load {
            webView.loadHTMLString(scriptedHTML, baseURL: reportURL)
        }
        let rawStatus = try await webView.evaluateJavaScript(
            "document.getElementById('status').textContent",
            in: nil,
            contentWorld: .defaultClient
        ) as? String
        XCTAssertEqual(rawStatus, "Script inactive", "Page <script> must not execute under isolated WKWebViewConfiguration.")

        // 2. Load sanitized HTML via prepareIsolatedHTML: styles stay intact and status stays "Script inactive"
        let isolatedHTML = HTMLIsolation.prepareIsolatedHTML(scriptedHTML)
        try await waiter.load {
            webView.loadHTMLString(isolatedHTML, baseURL: reportURL)
        }
        let isolatedStatus = try await webView.evaluateJavaScript(
            "document.getElementById('status').textContent",
            in: nil,
            contentWorld: .defaultClient
        ) as? String
        let computedColor = try await webView.evaluateJavaScript(
            "getComputedStyle(document.body).color",
            in: nil,
            contentWorld: .defaultClient
        ) as? String

        XCTAssertEqual(isolatedStatus, "Script inactive")
        XCTAssertEqual(computedColor, "rgb(18, 52, 86)", "Authored inline CSS must remain intact inside isolated HTML preview.")
    }

    // MARK: - IsolatedHTMLPreviewController Fail-Closed & Stale Async Gating (PR #1 Blocker 1)

    @MainActor
    func testIsolatedHTMLPreviewControllerFailsClosedWhenContentRuleStoreIsMissing() throws {
        let workspace = try makeTempDirectory(prefix: "HTMLMissingStore")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libraryRoot = workspace.appendingPathComponent("Library", isDirectory: true)
        let reportURL = try writeUTF8("<html><body><p>Sensitive Report</p></body></html>", to: "report.html", in: libraryRoot)

        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 640, height: 480), configuration: HTMLIsolation.makeIsolatedWebViewConfiguration())
        var loadedURLs: [URL] = []
        var observedStates: [IsolatedHTMLPreviewState] = []

        let controller = IsolatedHTMLPreviewController(
            ruleCompiler: HTMLIsolation.makeContentRuleCompiler(storeProvider: { nil }),
            loadHandler: { _, url, _ in
                loadedURLs.append(url)
            }
        )
        controller.onStateChange = { observedStates.append($0) }
        controller.attach(webView: webView)

        controller.load(documentURL: reportURL, libraryRootURL: libraryRoot)

        XCTAssertEqual(controller.state, .failed(.missingContentRuleStore))
        XCTAssertFalse(controller.hasInstalledContentRules)
        XCTAssertTrue(loadedURLs.isEmpty, "Controller must fail closed and never load HTML when WKContentRuleListStore is missing.")
        XCTAssertNil(webView.url)
        XCTAssertEqual(observedStates.last, .failed(.missingContentRuleStore))

        // Defense-in-depth: navigation delegate must cancel navigation while rules are not installed
        let navPolicy = evaluateDecisionPolicy(
            on: controller,
            webView: webView,
            url: reportURL
        )
        XCTAssertEqual(navPolicy.policy, .cancel)
        XCTAssertFalse(navPolicy.allowsJavaScript)
    }

    @MainActor
    func testIsolatedHTMLPreviewControllerFailsClosedOnRuleCompilationErrorAndEmptyRuleList() async throws {
        let workspace = try makeTempDirectory(prefix: "HTMLCompileFailure")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libraryRoot = workspace.appendingPathComponent("Library", isDirectory: true)
        let ruleStoreDir = workspace.appendingPathComponent("RuleStore", isDirectory: true)
        try FileManager.default.createDirectory(at: ruleStoreDir, withIntermediateDirectories: true)

        let reportURL = try writeUTF8("<html><body><p>Should not load</p></body></html>", to: "report.html", in: libraryRoot)

        // Part A: Real WKContentRuleListStore compilation failure via malformed JSON rules
        let ruleStore = try XCTUnwrap(WKContentRuleListStore(url: ruleStoreDir))
        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 640, height: 480), configuration: HTMLIsolation.makeIsolatedWebViewConfiguration())
        var loadedURLs: [URL] = []

        let failedExpectation = expectation(description: "Rule compilation failure state emitted")
        let baseCompiler = HTMLIsolation.makeContentRuleCompiler(storeProvider: { ruleStore })
        let controller = IsolatedHTMLPreviewController(
            ruleListIdentifier: "neonink-test-invalid-rules",
            ruleCompiler: { identifier, _, completion in
                baseCompiler(identifier, "{not valid json", completion)
            },
            loadHandler: { _, url, _ in
                loadedURLs.append(url)
            }
        )
        controller.onStateChange = { state in
            if case .failed(.ruleCompilationFailed) = state {
                failedExpectation.fulfill()
            }
        }
        controller.attach(webView: webView)
        controller.load(documentURL: reportURL, libraryRootURL: libraryRoot)

        await fulfillment(of: [failedExpectation], timeout: 5.0)

        guard case .failed(.ruleCompilationFailed(let detail)) = controller.state else {
            return XCTFail("Expected .failed(.ruleCompilationFailed), got \(controller.state)")
        }
        XCTAssertFalse(detail.isEmpty)
        XCTAssertFalse(controller.hasInstalledContentRules)
        XCTAssertTrue(loadedURLs.isEmpty, "Controller must fail closed and never load HTML when rule compilation fails.")
        XCTAssertNil(webView.url)

        let navPolicy = evaluateDecisionPolicy(on: controller, webView: webView, url: reportURL)
        XCTAssertEqual(navPolicy.policy, .cancel)
        XCTAssertFalse(navPolicy.allowsJavaScript)

        // Part B: Empty/nil rule list returned without explicit error must also fail closed
        let emptyWebView = WKWebView(frame: NSRect(x: 0, y: 0, width: 640, height: 480), configuration: HTMLIsolation.makeIsolatedWebViewConfiguration())
        var emptyLoadedURLs: [URL] = []
        let emptyController = IsolatedHTMLPreviewController(
            ruleCompiler: { _, _, completion in
                completion(.emptyRuleList)
            },
            loadHandler: { _, url, _ in
                emptyLoadedURLs.append(url)
            }
        )
        emptyController.attach(webView: emptyWebView)
        emptyController.load(documentURL: reportURL, libraryRootURL: libraryRoot)

        XCTAssertEqual(emptyController.state, .failed(.ruleListUnavailable))
        XCTAssertFalse(emptyController.hasInstalledContentRules)
        XCTAssertTrue(emptyLoadedURLs.isEmpty)
    }

    @MainActor
    func testIsolatedHTMLPreviewControllerPreventsStaleAsyncCompletionsAndResetsOnReattach() async throws {
        let workspace = try makeTempDirectory(prefix: "HTMLStaleAsync")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libraryRoot = workspace.appendingPathComponent("Library", isDirectory: true)
        let ruleStoreDir = workspace.appendingPathComponent("RuleStore", isDirectory: true)
        try FileManager.default.createDirectory(at: ruleStoreDir, withIntermediateDirectories: true)

        let oldURL = try writeUTF8("<html><body>Old</body></html>", to: "old.html", in: libraryRoot)
        let newURL = try writeUTF8("<html><body>New</body></html>", to: "new.html", in: libraryRoot)

        let ruleStore = try XCTUnwrap(WKContentRuleListStore(url: ruleStoreDir))
        let compiledRuleList = try await ruleStore.compileContentRuleList(
            forIdentifier: "neonink-test-stale-async",
            encodedContentRuleList: HTMLIsolation.makeContentRuleListJSON(allowingLocalRoot: libraryRoot)
        )
        let realRuleList = try XCTUnwrap(compiledRuleList)

        // Scenario A: Stale first completion resolves BEFORE second completion -> old file must NOT load
        do {
            var pendingCompletions: [@MainActor (ContentRuleCompilationResult) -> Void] = []
            var loadedURLs: [URL] = []
            let webView = WKWebView(frame: .zero, configuration: HTMLIsolation.makeIsolatedWebViewConfiguration())
            let controller = IsolatedHTMLPreviewController(
                ruleCompiler: { _, _, completion in
                    pendingCompletions.append(completion)
                },
                loadHandler: { _, url, _ in
                    loadedURLs.append(url)
                }
            )
            controller.attach(webView: webView)

            controller.load(documentURL: oldURL, libraryRootURL: libraryRoot)
            controller.load(documentURL: newURL, libraryRootURL: libraryRoot)
            XCTAssertEqual(pendingCompletions.count, 2)

            // Fire stale completion #1 (oldURL)
            pendingCompletions[0](.compiled(realRuleList))
            XCTAssertTrue(loadedURLs.isEmpty, "Stale completion for old.html must not load old.html.")
            XCTAssertEqual(controller.state, .preparing)
            XCTAssertFalse(controller.hasInstalledContentRules)

            // Fire current completion #2 (newURL)
            pendingCompletions[1](.compiled(realRuleList))
            XCTAssertEqual(loadedURLs, [newURL])
            XCTAssertEqual(controller.state, .loaded(newURL))
            XCTAssertTrue(controller.hasInstalledContentRules)
        }

        // Scenario B: Newer completion resolves first, then late stale completion arrives -> must NOT overwrite
        do {
            var pendingCompletions: [@MainActor (ContentRuleCompilationResult) -> Void] = []
            var loadedURLs: [URL] = []
            let webView = WKWebView(frame: .zero, configuration: HTMLIsolation.makeIsolatedWebViewConfiguration())
            let controller = IsolatedHTMLPreviewController(
                ruleCompiler: { _, _, completion in
                    pendingCompletions.append(completion)
                },
                loadHandler: { _, url, _ in
                    loadedURLs.append(url)
                }
            )
            controller.attach(webView: webView)

            controller.load(documentURL: oldURL, libraryRootURL: libraryRoot)
            controller.load(documentURL: newURL, libraryRootURL: libraryRoot)
            XCTAssertEqual(pendingCompletions.count, 2)

            pendingCompletions[1](.compiled(realRuleList))
            XCTAssertEqual(loadedURLs, [newURL])
            XCTAssertEqual(controller.state, .loaded(newURL))

            // Late stale completion #1 arrives after newURL is already loaded
            pendingCompletions[0](.compiled(realRuleList))
            XCTAssertEqual(loadedURLs, [newURL], "Late stale completion must never load old.html after new.html loaded.")
            XCTAssertEqual(controller.state, .loaded(newURL))
        }

        // Scenario C: Stale failure must NOT fail a newer active request
        do {
            var pendingCompletions: [@MainActor (ContentRuleCompilationResult) -> Void] = []
            var loadedURLs: [URL] = []
            let webView = WKWebView(frame: .zero, configuration: HTMLIsolation.makeIsolatedWebViewConfiguration())
            let controller = IsolatedHTMLPreviewController(
                ruleCompiler: { _, _, completion in
                    pendingCompletions.append(completion)
                },
                loadHandler: { _, url, _ in
                    loadedURLs.append(url)
                }
            )
            controller.attach(webView: webView)

            controller.load(documentURL: oldURL, libraryRootURL: libraryRoot)
            controller.load(documentURL: newURL, libraryRootURL: libraryRoot)

            pendingCompletions[0](.failed("stale transient error"))
            XCTAssertEqual(controller.state, .preparing, "Stale error must not put newer request into failed state.")
            XCTAssertTrue(loadedURLs.isEmpty)

            pendingCompletions[1](.compiled(realRuleList))
            XCTAssertEqual(loadedURLs, [newURL])
            XCTAssertEqual(controller.state, .loaded(newURL))
        }

        // Scenario D: Completion firing after invalidate() must NOT load anything
        do {
            var pendingCompletions: [@MainActor (ContentRuleCompilationResult) -> Void] = []
            var loadedURLs: [URL] = []
            let webView = WKWebView(frame: .zero, configuration: HTMLIsolation.makeIsolatedWebViewConfiguration())
            let controller = IsolatedHTMLPreviewController(
                ruleCompiler: { _, _, completion in
                    pendingCompletions.append(completion)
                },
                loadHandler: { _, url, _ in
                    loadedURLs.append(url)
                }
            )
            controller.attach(webView: webView)
            controller.load(documentURL: oldURL, libraryRootURL: libraryRoot)
            controller.invalidate()

            pendingCompletions[0](.compiled(realRuleList))
            XCTAssertTrue(loadedURLs.isEmpty, "Invalidated controller must ignore late async completion.")
            XCTAssertFalse(controller.hasInstalledContentRules)
            XCTAssertEqual(controller.state, .idle)
        }

        // Scenario E: Reattaching controller to a different WKWebView must reset installed rules
        // and invalidate prior in-flight requests so rules on webView1 never count for webView2.
        do {
            var pendingCompletions: [@MainActor (ContentRuleCompilationResult) -> Void] = []
            var loadedPairs: [(ObjectIdentifier, URL)] = []
            let webView1 = WKWebView(frame: .zero, configuration: HTMLIsolation.makeIsolatedWebViewConfiguration())
            let webView2 = WKWebView(frame: .zero, configuration: HTMLIsolation.makeIsolatedWebViewConfiguration())

            let controller = IsolatedHTMLPreviewController(
                ruleCompiler: { _, _, completion in
                    pendingCompletions.append(completion)
                },
                loadHandler: { webView, url, _ in
                    loadedPairs.append((ObjectIdentifier(webView), url))
                }
            )

            controller.attach(webView: webView1)
            controller.load(documentURL: oldURL, libraryRootURL: libraryRoot)
            XCTAssertEqual(pendingCompletions.count, 1)
            pendingCompletions[0](.compiled(realRuleList))
            XCTAssertTrue(controller.hasInstalledContentRules)
            XCTAssertEqual(loadedPairs.count, 1)
            XCTAssertEqual(loadedPairs[0].0, ObjectIdentifier(webView1))

            // Start a second load on webView1? Rules are installed, so let's also test replacing webView1 with webView2:
            controller.attach(webView: webView2)
            XCTAssertFalse(controller.hasInstalledContentRules, "Reattaching to a different WKWebView must reset hasInstalledContentRules.")
            XCTAssertEqual(controller.state, .idle)
            XCTAssertNil(webView1.navigationDelegate)
            XCTAssertTrue(webView2.navigationDelegate === controller)

            // Loading on webView2 MUST compile rules again instead of reusing webView1's installed flag
            controller.load(documentURL: newURL, libraryRootURL: libraryRoot)
            XCTAssertEqual(pendingCompletions.count, 2, "Reattached WKWebView must compile and install rules before loading.")
            XCTAssertEqual(loadedPairs.count, 1, "webView2 must not load before its own rules are installed.")

            // Fail compilation on webView2 -> must fail closed on webView2
            pendingCompletions[1](.missingStore)
            XCTAssertEqual(controller.state, .failed(.missingContentRuleStore))
            XCTAssertFalse(controller.hasInstalledContentRules)
            XCTAssertEqual(loadedPairs.count, 1)

            // Also verify in-flight compilation on webView2 is invalidated if reattached to webView3
            let webView3 = WKWebView(frame: .zero, configuration: HTMLIsolation.makeIsolatedWebViewConfiguration())
            controller.load(documentURL: newURL, libraryRootURL: libraryRoot, forceReload: true)
            XCTAssertEqual(pendingCompletions.count, 3)
            controller.attach(webView: webView3)
            pendingCompletions[2](.compiled(realRuleList))
            XCTAssertFalse(controller.hasInstalledContentRules)
            XCTAssertEqual(loadedPairs.count, 1, "In-flight compilation from previous WKWebView must not load after reattach.")
        }
    }

    @MainActor
    func testIsolatedHTMLPreviewControllerNormalPathCompilesRulesLoadsAndBlocksScripts() async throws {
        let workspace = try makeTempDirectory(prefix: "HTMLControllerNormal")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libraryRoot = workspace.appendingPathComponent("Library", isDirectory: true)
        let ruleStoreDir = workspace.appendingPathComponent("RuleStore", isDirectory: true)
        try FileManager.default.createDirectory(at: ruleStoreDir, withIntermediateDirectories: true)

        let report1HTML = """
        <!doctype html>
        <html>
        <head>
          <meta charset="utf-8">
          <style>body { color: rgb(20, 60, 100); }</style>
        </head>
        <body>
          <p id="status">Script inactive</p>
          <p id="doc">Report One</p>
          <script>document.getElementById('status').textContent = 'Script ran';</script>
        </body>
        </html>
        """
        let report2HTML = """
        <!doctype html>
        <html>
        <head><meta charset="utf-8"></head>
        <body><p id="doc">Report Two</p></body>
        </html>
        """

        let report1URL = try writeUTF8(report1HTML, to: "reports/one.html", in: libraryRoot)
        let report2URL = try writeUTF8(report2HTML, to: "reports/two.html", in: libraryRoot)

        let ruleStore = try XCTUnwrap(WKContentRuleListStore(url: ruleStoreDir))
        let baseCompiler = HTMLIsolation.makeContentRuleCompiler(storeProvider: { ruleStore })
        var compileInvocations = 0

        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 640, height: 480), configuration: HTMLIsolation.makeIsolatedWebViewConfiguration())
        let controller = IsolatedHTMLPreviewController(
            ruleListIdentifier: "neonink-test-normal-path",
            ruleCompiler: { identifier, rules, completion in
                compileInvocations += 1
                baseCompiler(identifier, rules, completion)
            }
        )
        controller.attach(webView: webView)

        let firstLoaded = expectation(description: "First HTML report finished loading")
        controller.onNavigationDidFinish = { _ in
            firstLoaded.fulfill()
        }
        controller.load(documentURL: report1URL, libraryRootURL: libraryRoot)
        await fulfillment(of: [firstLoaded], timeout: 10.0)

        XCTAssertEqual(controller.state, .loaded(report1URL))
        XCTAssertTrue(controller.hasInstalledContentRules)
        XCTAssertEqual(compileInvocations, 1)

        let statusText = try await webView.evaluateJavaScript(
            "document.getElementById('status').textContent",
            in: nil,
            contentWorld: .defaultClient
        ) as? String
        let doc1Text = try await webView.evaluateJavaScript(
            "document.getElementById('doc').textContent",
            in: nil,
            contentWorld: .defaultClient
        ) as? String
        let colorText = try await webView.evaluateJavaScript(
            "getComputedStyle(document.body).color",
            in: nil,
            contentWorld: .defaultClient
        ) as? String
        XCTAssertEqual(statusText, "Script inactive")
        XCTAssertEqual(doc1Text, "Report One")
        XCTAssertEqual(colorText, "rgb(20, 60, 100)")

        // Switching to a second HTML document on the same WKWebView reuses compiled rules and loads report2
        let secondLoaded = expectation(description: "Second HTML report finished loading")
        controller.onNavigationDidFinish = { _ in
            secondLoaded.fulfill()
        }
        controller.load(documentURL: report2URL, libraryRootURL: libraryRoot)
        await fulfillment(of: [secondLoaded], timeout: 10.0)

        XCTAssertEqual(controller.state, .loaded(report2URL))
        XCTAssertEqual(compileInvocations, 1, "Compiled rules on same WKWebView should be reused across document switches.")

        let doc2Text = try await webView.evaluateJavaScript(
            "document.getElementById('doc').textContent",
            in: nil,
            contentWorld: .defaultClient
        ) as? String
        XCTAssertEqual(doc2Text, "Report Two")

        // Verify navigation policy blocks remote URLs and reports callback while allowing current document
        var blockedMessage: String?
        let blockedExpectation = expectation(description: "Blocked remote navigation reported")
        controller.onBlockedNavigation = { message in
            blockedMessage = message
            blockedExpectation.fulfill()
        }

        let remotePolicy = evaluateDecisionPolicy(
            on: controller,
            webView: webView,
            url: URL(string: "https://example.com/exfil")!
        )
        XCTAssertEqual(remotePolicy.policy, .cancel)
        XCTAssertFalse(remotePolicy.allowsJavaScript)

        await fulfillment(of: [blockedExpectation], timeout: 2.0)
        XCTAssertTrue(blockedMessage?.contains("Blocked navigation") == true)
        XCTAssertFalse(
            blockedMessage?.contains("https://example.com/exfil") == true,
            "Blocked navigation banner must not expose raw URL text."
        )

        let page = try XCTUnwrap(webView.url)
        XCTAssertEqual(page.scheme, HTMLIsolation.resourceScheme)
        let allowedPolicy = evaluateDecisionPolicy(on: controller, webView: webView, url: page)
        XCTAssertEqual(allowedPolicy.policy, .allow)
        XCTAssertFalse(allowedPolicy.allowsJavaScript)
    }

    @MainActor
    func testIsolatedHTMLPreviewControllerActiveLoadFailureStaleGuardsAndRecovery() async throws {
        let workspace = try makeTempDirectory(prefix: "HTMLLoadFailureStale")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libraryRoot = workspace.appendingPathComponent("Library", isDirectory: true)
        let ruleStoreDir = workspace.appendingPathComponent("RuleStore", isDirectory: true)
        try FileManager.default.createDirectory(at: libraryRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: ruleStoreDir, withIntermediateDirectories: true)

        let report1URL = try writeUTF8("<html><body><p>One</p></body></html>", to: "one.html", in: libraryRoot)
        let report2URL = try writeUTF8("<html><body><p>Two</p></body></html>", to: "two.html", in: libraryRoot)
        let ruleStore = try XCTUnwrap(WKContentRuleListStore(url: ruleStoreDir))
        let rawCompiledRule = try await ruleStore.compileContentRuleList(
            forIdentifier: "neonink-test-load-failure-stale",
            encodedContentRuleList: HTMLIsolation.makeContentRuleListJSON(allowingLocalRoot: libraryRoot)
        )
        let compiledRule = try XCTUnwrap(rawCompiledRule)

        let webView = IsolatedHTMLWebView(
            frame: NSRect(x: 0, y: 0, width: 640, height: 480),
            configuration: HTMLIsolation.makeIsolatedWebViewConfiguration()
        )
        let otherWebView = WKWebView(
            frame: NSRect(x: 0, y: 0, width: 640, height: 480),
            configuration: HTMLIsolation.makeIsolatedWebViewConfiguration()
        )
        var capturedNavigations: [WKNavigation?] = []
        var failedCount = 0
        let controller = IsolatedHTMLPreviewController(
            ruleCompiler: { _, _, completion in completion(.compiled(compiledRule)) },
            navigationLoadHandler: { view, docURL, rootURL in
                let nav = view.loadFileURL(docURL, allowingReadAccessTo: rootURL)
                capturedNavigations.append(nav)
                return nav
            }
        )
        controller.onNavigationDidFail = { _ in failedCount += 1 }
        controller.attach(webView: webView)

        // Active failure transitions to generic .failed(.loadFailed) and stays recoverable via retry().
        XCTAssertTrue(controller.willStartLoad(documentURL: report1URL, libraryRootURL: libraryRoot))
        controller.load(documentURL: report1URL, libraryRootURL: libraryRoot)
        XCTAssertFalse(controller.willStartLoad(documentURL: report1URL, libraryRootURL: libraryRoot))
        XCTAssertTrue(controller.willStartLoad(documentURL: report1URL, libraryRootURL: libraryRoot, forceReload: true))
        let nav1 = try XCTUnwrap(capturedNavigations.last ?? nil)
        let simulatedError = NSError(domain: NSURLErrorDomain, code: NSURLErrorFileDoesNotExist)

        // Wrong WebView must be ignored.
        controller.webView(otherWebView, didFailProvisionalNavigation: nav1, withError: simulatedError)
        XCTAssertEqual(controller.state, .loaded(report1URL))
        XCTAssertEqual(failedCount, 0)

        // Active navigation failure transitions to .failed(.loadFailed) with generic user-facing copy.
        controller.webView(webView, didFailProvisionalNavigation: nav1, withError: simulatedError)
        XCTAssertEqual(controller.state, .failed(.loadFailed))
        XCTAssertEqual(failedCount, 1)
        XCTAssertFalse(IsolatedHTMLPreviewFailure.loadFailed.message.contains(libraryRoot.path))
        XCTAssertFalse(IsolatedHTMLPreviewFailure.loadFailed.message.contains("one.html"))

        // Duplicate late failure for the already-cleared navigation must be ignored.
        controller.webView(webView, didFail: nav1, withError: simulatedError)
        XCTAssertEqual(failedCount, 1)

        // Retrying after .failed(.loadFailed) recovers cleanly for the same document.
        let finishedReport1 = expectation(description: "Report one recovered on retry")
        controller.onDocumentNavigationDidFinish = { url, _ in
            if url == report1URL {
                finishedReport1.fulfill()
            }
        }
        controller.retry()
        await fulfillment(of: [finishedReport1], timeout: 10.0)
        XCTAssertEqual(controller.state, .loaded(report1URL))

        // Switching to report2 ignores stale failures from nav1 as well as post-finish failures.
        let finishedReport2 = expectation(description: "Report two finished loading")
        controller.onDocumentNavigationDidFinish = { url, _ in
            if url == report2URL {
                finishedReport2.fulfill()
            }
        }
        controller.load(documentURL: report2URL, libraryRootURL: libraryRoot)
        controller.webView(webView, didFailProvisionalNavigation: nav1, withError: simulatedError)
        XCTAssertEqual(controller.state, .loaded(report2URL))
        XCTAssertEqual(failedCount, 1)

        await fulfillment(of: [finishedReport2], timeout: 10.0)
        let nav2 = try XCTUnwrap(capturedNavigations.last ?? nil)
        controller.webView(webView, didFail: nav2, withError: simulatedError)
        XCTAssertEqual(controller.state, .loaded(report2URL), "Post-finish failure must not overwrite a loaded document.")
        XCTAssertEqual(failedCount, 1)

        controller.invalidate()
        controller.webView(webView, didFailProvisionalNavigation: nav2, withError: simulatedError)
        XCTAssertEqual(controller.state, .idle, "Post-invalidate failure must be ignored.")
        XCTAssertEqual(failedCount, 1)
    }

    // MARK: - HTML Fallback Gating & Size Boundaries (PR #1 Blocker 2)

    private func makeSyntheticHTMLFile(
        exactByteCount: Int,
        marker: String,
        at fileURL: URL
    ) throws {
        let headerPrefix = "<!doctype html><html><body><p>\n\n" // 32 ASCII bytes
        let tail = "\n</p><p>\(marker)</p></body></html>\n"
        let headerBytes = Data(headerPrefix.utf8)
        let tailBytes = Data(tail.utf8)
        XCTAssertEqual(headerBytes.count, 32)
        XCTAssertGreaterThan(exactByteCount, headerBytes.count + tailBytes.count + 64)

        let lineText = "Telemetry 21.5°C: isolated HTML boundary payload line ok.    \n"
        var lineBytes = Data(lineText.utf8)
        while lineBytes.count < 64 {
            lineBytes.insert(0x20, at: lineBytes.count - 1)
        }
        XCTAssertEqual(lineBytes.count, 64)

        var chunk = Data(capacity: 2048)
        for _ in 0..<32 {
            chunk.append(lineBytes)
        }
        XCTAssertEqual(chunk.count, 2048)

        var output = Data(capacity: exactByteCount)
        output.append(headerBytes)

        let budgetForBody = exactByteCount - headerBytes.count - tailBytes.count
        let fullChunks = budgetForBody / chunk.count
        for _ in 0..<fullChunks {
            output.append(chunk)
        }
        let remainder = budgetForBody - (fullChunks * chunk.count)
        if remainder > 0 {
            output.append(Data(repeating: 0x78, count: remainder)) // 'x'
        }
        output.append(tailBytes)
        XCTAssertEqual(output.count, exactByteCount)

        let decoded = try XCTUnwrap(String(data: output, encoding: .utf8))
        XCTAssertLessThan(decoded.count, decoded.utf8.count)

        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try output.write(to: fileURL, options: .atomic)
    }

    func testHTMLSizeBoundariesAndAllFallbackReasonsLockBoundedSourceAndBlockWebKit() throws {
        let root = try makeTempDirectory(prefix: "HTMLFallbackGating")
        defer { try? FileManager.default.removeItem(at: root) }

        let library = LibraryRecord(displayName: "HTMLLib", rootPath: root.path)

        // 1. Exact 2 MiB (2_097_152 bytes) valid UTF-8 HTML -> allowed in isolated HTML preview, toggleable
        let exact2MiBURL = root.appendingPathComponent("exact-2mib.html")
        try makeSyntheticHTMLFile(exactByteCount: 2_097_152, marker: "BOUNDARY_2MIB_OK", at: exact2MiBURL)

        let loaded2MiB = try DocumentLoader.load(
            documentID: DocumentID(libraryID: library.id, relativePath: "exact-2mib.html"),
            in: library
        )
        XCTAssertEqual(loaded2MiB.format, .html)
        XCTAssertNil(loaded2MiB.fallbackReason)
        XCTAssertFalse(loaded2MiB.isTruncatedExcerpt)
        XCTAssertEqual(loaded2MiB.fileSizeBytes, 2_097_152)
        XCTAssertTrue(loaded2MiB.canRenderIsolatedHTML)
        XCTAssertTrue(loaded2MiB.canRenderDocument)
        XCTAssertFalse(loaded2MiB.forcesSourceFallback)
        XCTAssertTrue(loaded2MiB.sourceText.contains("BOUNDARY_2MIB_OK"))

        var state = DocumentPresentationState()
        state.applyLoadedDocument(loaded2MiB)
        XCTAssertEqual(state.presentationMode(for: loaded2MiB), .isolatedHTML)
        XCTAssertTrue(state.canToggleSourceView(for: loaded2MiB))
        XCTAssertTrue(state.toggleSourceView(for: loaded2MiB))
        XCTAssertEqual(state.presentationMode(for: loaded2MiB), .source(isForcedFallback: false))
        XCTAssertTrue(state.toggleSourceView(for: loaded2MiB))
        XCTAssertEqual(state.presentationMode(for: loaded2MiB), .isolatedHTML)

        // 2. Exact 2 MiB + 1 byte (2_097_153 bytes) HTML -> .fileTooLarge bounded 64 KiB source,
        //    original file untouched & accessible via fileURL, NO toggling into WebKit!
        let overLimitURL = root.appendingPathComponent("over-2mib.html")
        try makeSyntheticHTMLFile(exactByteCount: 2_097_153, marker: "SHOULD_NOT_LOAD_IN_WEBKIT", at: overLimitURL)
        let hashBefore = try sha256Hex(of: overLimitURL)

        let loadedOverLimit = try DocumentLoader.load(
            documentID: DocumentID(libraryID: library.id, relativePath: "over-2mib.html"),
            in: library
        )
        XCTAssertEqual(loadedOverLimit.format, .html)
        XCTAssertEqual(
            loadedOverLimit.fallbackReason,
            .fileTooLarge(actualBytes: 2_097_153, limitBytes: DocumentLoader.defaultMaxRenderBytes)
        )
        XCTAssertTrue(loadedOverLimit.isTruncatedExcerpt)
        XCTAssertLessThanOrEqual(loadedOverLimit.sourceText.utf8.count, DocumentLoader.fallbackExcerptBytes)
        XCTAssertFalse(loadedOverLimit.sourceText.contains("SHOULD_NOT_LOAD_IN_WEBKIT"))
        XCTAssertEqual(loadedOverLimit.fileURL.resolvingSymlinksInPath(), overLimitURL.resolvingSymlinksInPath())
        XCTAssertEqual(try sha256Hex(of: overLimitURL), hashBefore, "Oversized HTML file must remain untouched on disk.")
        XCTAssertFalse(loadedOverLimit.canRenderIsolatedHTML)
        XCTAssertFalse(loadedOverLimit.canRenderDocument)
        XCTAssertTrue(loadedOverLimit.forcesSourceFallback)

        state.reset()
        state.applyLoadedDocument(loadedOverLimit)
        XCTAssertEqual(state.presentationMode(for: loadedOverLimit), .source(isForcedFallback: true))
        XCTAssertFalse(state.canToggleSourceView(for: loadedOverLimit))
        XCTAssertFalse(state.toggleSourceView(for: loadedOverLimit), "Oversized HTML must refuse toggling into WebKit.")
        XCTAssertEqual(state.presentationMode(for: loadedOverLimit), .source(isForcedFallback: true))
        XCTAssertFalse(state.setShowSourceView(false, for: loadedOverLimit), "Oversized HTML must refuse disabling source view.")
        XCTAssertEqual(state.presentationMode(for: loadedOverLimit), .source(isForcedFallback: true))

        // 3. Invalid UTF-8 HTML (both small and > 64 KiB) -> .invalidUTF8 bounded source, NO WebKit!
        let smallInvalidURL = try writeData(Data([0x3C, 0x70, 0x3E, 0xFF, 0xFE, 0x80]), to: "invalid-small.html", in: root)
        let loadedSmallInvalid = try DocumentLoader.load(
            documentID: DocumentID(libraryID: library.id, relativePath: "invalid-small.html"),
            in: library
        )
        XCTAssertEqual(loadedSmallInvalid.format, .html)
        XCTAssertEqual(loadedSmallInvalid.fallbackReason, .invalidUTF8)
        XCTAssertFalse(loadedSmallInvalid.isTruncatedExcerpt)
        XCTAssertEqual(loadedSmallInvalid.fileURL.resolvingSymlinksInPath(), smallInvalidURL.resolvingSymlinksInPath())
        XCTAssertFalse(loadedSmallInvalid.canRenderIsolatedHTML)
        XCTAssertTrue(loadedSmallInvalid.forcesSourceFallback)

        var largeInvalidData = Data("<!doctype html><html><body>".utf8)
        largeInvalidData.append(Data(repeating: 0x61, count: 100_000))
        largeInvalidData.append(Data([0xFF, 0xFE]))
        _ = try writeData(largeInvalidData, to: "invalid-large.html", in: root)
        let loadedLargeInvalid = try DocumentLoader.load(
            documentID: DocumentID(libraryID: library.id, relativePath: "invalid-large.html"),
            in: library
        )
        XCTAssertEqual(loadedLargeInvalid.format, .html)
        XCTAssertEqual(loadedLargeInvalid.fallbackReason, .invalidUTF8)
        XCTAssertTrue(loadedLargeInvalid.isTruncatedExcerpt)
        XCTAssertLessThanOrEqual(loadedLargeInvalid.sourceText.utf8.count, DocumentLoader.fallbackExcerptBytes)
        XCTAssertFalse(loadedLargeInvalid.canRenderIsolatedHTML)

        state.reset()
        state.applyLoadedDocument(loadedLargeInvalid)
        XCTAssertEqual(state.presentationMode(for: loadedLargeInvalid), .source(isForcedFallback: true))
        XCTAssertFalse(state.canToggleSourceView(for: loadedLargeInvalid))
        XCTAssertFalse(state.toggleSourceView(for: loadedLargeInvalid))
        XCTAssertEqual(state.presentationMode(for: loadedLargeInvalid), .source(isForcedFallback: true))

        // 4. Exhaustively verify ALL DocumentFallbackReason cases lock HTML out of WebKit
        let allFallbackReasons: [DocumentFallbackReason] = [
            .fileTooLarge(actualBytes: 3_000_000, limitBytes: DocumentLoader.defaultMaxRenderBytes),
            .invalidUTF8,
            .parserRejected(actualBytes: 2_500_000, limitBytes: DocumentLoader.defaultMaxRenderBytes),
            .emptyDocument,
            .readError("Simulated read failure")
        ]

        for reason in allFallbackReasons {
            let syntheticDoc = LoadedDocument(
                id: DocumentID(libraryID: library.id, relativePath: "fallback.html"),
                fileURL: overLimitURL,
                format: .html,
                fileSizeBytes: 1024,
                sourceText: "<p>Bounded source excerpt</p>",
                isTruncatedExcerpt: true,
                parsedDocument: nil,
                outline: [],
                fallbackReason: reason,
                parseDiagnostics: []
            )
            XCTAssertFalse(syntheticDoc.canRenderIsolatedHTML, "HTML fallback \(reason) must never allow isolated HTML.")
            XCTAssertFalse(syntheticDoc.canRenderDocument, "HTML fallback \(reason) must not allow rendered mode.")
            XCTAssertTrue(syntheticDoc.forcesSourceFallback)
            XCTAssertFalse(reason.bannerMessage(for: .html).isEmpty)

            var perReasonState = DocumentPresentationState(showSourceView: false)
            // Even BEFORE applyLoadedDocument, presentationMode must fail closed into forced source!
            XCTAssertEqual(perReasonState.presentationMode(for: syntheticDoc), .source(isForcedFallback: true))
            perReasonState.applyLoadedDocument(syntheticDoc)
            XCTAssertTrue(perReasonState.showSourceView)
            XCTAssertFalse(perReasonState.canToggleSourceView(for: syntheticDoc))
            XCTAssertFalse(perReasonState.toggleSourceView(for: syntheticDoc))
            XCTAssertFalse(perReasonState.setShowSourceView(false, for: syntheticDoc))
            XCTAssertEqual(perReasonState.presentationMode(for: syntheticDoc), .source(isForcedFallback: true))
        }

        // 5. Switching from a fallback HTML document back to a normal HTML document restores isolated preview
        state.reset()
        state.applyLoadedDocument(loaded2MiB)
        XCTAssertEqual(state.presentationMode(for: loaded2MiB), .isolatedHTML)
        XCTAssertTrue(state.canToggleSourceView(for: loaded2MiB))

        // 6. Markdown fallback documents also lock source view and refuse toggling into rich render
        let invalidMDBytes = Data([0x23, 0x20, 0xFF, 0xFE])
        _ = try writeData(invalidMDBytes, to: "broken.md", in: root)
        let loadedInvalidMD = try DocumentLoader.load(
            documentID: DocumentID(libraryID: library.id, relativePath: "broken.md"),
            in: library
        )
        XCTAssertEqual(loadedInvalidMD.fallbackReason, .invalidUTF8)
        XCTAssertTrue(loadedInvalidMD.forcesSourceFallback)
        state.reset()
        state.applyLoadedDocument(loadedInvalidMD)
        XCTAssertEqual(state.presentationMode(for: loadedInvalidMD), .source(isForcedFallback: true))
        XCTAssertFalse(state.canToggleSourceView(for: loadedInvalidMD))
        XCTAssertFalse(state.toggleSourceView(for: loadedInvalidMD))
    }

    @MainActor
    private func evaluateDecisionPolicy(
        on controller: IsolatedHTMLPreviewController,
        webView: WKWebView,
        url: URL
    ) -> (policy: WKNavigationActionPolicy, allowsJavaScript: Bool) {
        controller.navigationDecision(in: webView, url: url, isMainFrame: true, download: false, type: .other)
    }
}

// MARK: - WKNavigationDelegate Test Helper

@MainActor
private final class NavigationWaiter: NSObject, WKNavigationDelegate {
    private var continuation: CheckedContinuation<Void, Error>?

    func load(_ trigger: () -> Void) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            self.continuation = continuation
            trigger()
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        let cont = continuation
        continuation = nil
        cont?.resume()
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        let cont = continuation
        continuation = nil
        cont?.resume(throwing: error)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        let cont = continuation
        continuation = nil
        cont?.resume(throwing: error)
    }
}
