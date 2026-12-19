import AppKit
import CryptoKit
import Foundation
import MarkdownKit
import NeonInkCore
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

        // Verify content rule list JSON is valid and compiles with WKContentRuleListStore
        let ruleJSONObject = try JSONSerialization.jsonObject(
            with: Data(HTMLIsolation.blockAllRemoteContentRuleListJSON.utf8),
            options: []
        ) as? [[String: Any]]
        XCTAssertEqual(ruleJSONObject?.count, 4)

        if let ruleStore = WKContentRuleListStore(url: ruleStoreDir) {
            let compiled = try await ruleStore.compileContentRuleList(
                forIdentifier: "neonink-test-block-remote",
                encodedContentRuleList: HTMLIsolation.blockAllRemoteContentRuleListJSON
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
