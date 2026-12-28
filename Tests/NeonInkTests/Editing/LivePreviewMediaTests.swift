import AppKit
import CoreGraphics
import CoreServices
import Foundation
import ImageIO
@testable import NeonInkCore
@testable import NeonInkRendering
import Synchronization
import UniformTypeIdentifiers
import XCTest

private actor StubMermaidRenderer: MermaidSnapshotRendering {
    nonisolated let rendererVersion = "stub-v1"
    private var paused = false
    private var failNext = false
    private var gates: [CheckedContinuation<Void, Never>] = []
    private var startedSources: [String] = []
    private var startedThemes: [MermaidThemeStyle] = []

    func setPaused(_ value: Bool) { paused = value }
    func setFailNext(_ value: Bool) { failNext = value }
    func recordedSources() -> [String] { startedSources }
    func recordedThemes() -> [MermaidThemeStyle] { startedThemes }

    func releaseAll() {
        paused = false
        while !gates.isEmpty {
            gates.removeFirst().resume()
        }
    }

    func render(
        source: String,
        theme: MermaidThemeStyle,
        targetWidth: CGFloat,
        scale: CGFloat
    ) async -> Result<MermaidSnapshot, MermaidFailureReason> {
        startedSources.append(source)
        startedThemes.append(theme)

        if paused {
            await withCheckedContinuation { gates.append($0) }
        }
        if failNext {
            failNext = false
            return .failure(.renderFailed("Synthetic render failure"))
        }
        guard let cg = Self.makeImage(width: 240, height: 120),
              let snapshot = MermaidSnapshot(cgImage: cg, intrinsicSize: CGSize(width: 120, height: 60), scale: scale) else {
            return .failure(.renderFailed("Failed to build test snapshot"))
        }
        return .success(snapshot)
    }

    static func makeImage(width: Int, height: Int) -> CGImage? {
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.setFillColor(CGColor(red: 0.2, green: 0.6, blue: 0.9, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()
    }
}

@MainActor
final class LivePreviewMediaTests: XCTestCase {
    // MARK: - Indexing: Mermaid and Regular Code Fences

    func testIndexesMermaidAndRegularCodeFencesSeparately() {
        let source = """
        Intro prose.

        ```swift
        let x = **not bold**
        ```

        Middle prose.

        ```mermaid
        graph TD
          A --> B
        ```

        ~~~python
        print("hi")
        ~~~

        Outro prose.
        """
        let ns = source as NSString
        let media = makeMedia()
        media.index(ns)

        let introOffset = ns.range(of: "Intro").location
        let swiftFence = ns.range(of: "```swift\nlet x = **not bold**\n```\n")
        let middleOffset = ns.range(of: "Middle").location
        let mermaidFence = ns.range(of: "```mermaid\ngraph TD\n  A --> B\n```\n")
        let pythonFence = ns.range(of: "~~~python\nprint(\"hi\")\n~~~\n")
        let outroOffset = ns.range(of: "Outro").location

        XCTAssertNil(media.block(at: introOffset))
        XCTAssertFalse(media.isCode(at: introOffset))

        XCTAssertNil(media.block(at: swiftFence.location))
        XCTAssertTrue(media.isCode(at: swiftFence.location))
        XCTAssertTrue(media.isCode(at: NSMaxRange(swiftFence) - 1))

        XCTAssertNil(media.block(at: middleOffset))
        XCTAssertFalse(media.isCode(at: middleOffset))

        XCTAssertEqual(media.block(at: mermaidFence.location), mermaidFence)
        XCTAssertEqual(media.block(at: NSMaxRange(mermaidFence) - 1), mermaidFence)
        XCTAssertFalse(media.isCode(at: mermaidFence.location))

        XCTAssertNil(media.block(at: pythonFence.location))
        XCTAssertTrue(media.isCode(at: pythonFence.location))
        XCTAssertTrue(media.isCode(at: NSMaxRange(pythonFence) - 1))

        XCTAssertNil(media.block(at: outroOffset))
        XCTAssertFalse(media.isCode(at: outroOffset))
    }

    func testNestedBackticksUnclosedFencesAndInvalidBounds() {
        let source = """
        Inline ```code``` on one line.
            ```indented
        not a fence

        ````markdown
        ```mermaid
        A --> B
        ```
        ````

        ```mermaid
        unclosed diagram
        """
        let ns = source as NSString
        let media = makeMedia()
        media.index(ns)

        let inlineOffset = ns.range(of: "Inline").location
        let indentedOffset = ns.range(of: "not a fence").location
        let nestedMermaidOffset = ns.range(of: "A --> B").location
        let unclosedOffset = ns.range(of: "unclosed diagram").location

        XCTAssertFalse(media.isCode(at: inlineOffset))
        XCTAssertFalse(media.isCode(at: indentedOffset))
        XCTAssertNil(media.block(at: nestedMermaidOffset))
        XCTAssertTrue(media.isCode(at: nestedMermaidOffset))

        // Unclosed Mermaid fence is treated as code (not a renderable Mermaid block).
        XCTAssertNil(media.block(at: unclosedOffset))
        XCTAssertTrue(media.isCode(at: unclosedOffset))

        // Out-of-bounds and sentinel offsets remain safe.
        XCTAssertNil(media.block(at: -1))
        XCTAssertNil(media.block(at: NSNotFound))
        XCTAssertNil(media.block(at: ns.length))
        XCTAssertFalse(media.isCode(at: -1))
        XCTAssertFalse(media.isCode(at: NSNotFound))
        XCTAssertFalse(media.isCode(at: ns.length))
    }

    // MARK: - Incremental Editing & Fence Deletion

    func testProseAndBodyEditsUpdateRangesWithoutFullReparse() {
        let source = """
        Header line
        ```swift
        let a = 1
        ```
        ```mermaid
        graph LR
          A --> B
        ```
        Footer line
        """
        let storage = NSTextStorage(string: source)
        let media = makeMedia()
        media.index(storage.mutableString)
        storage.delegate = media

        let initialIndexCount = media.indexCount

        // Insert prose before fences -> shifts ranges without full reparse.
        storage.beginEditing()
        storage.replaceCharacters(in: NSRange(location: 0, length: 0), with: "Prefix ")
        storage.endEditing()

        XCTAssertEqual(media.indexCount, initialIndexCount)
        let swiftAfterProse = storage.mutableString.range(of: "```swift\nlet a = 1\n```\n")
        let mermaidAfterProse = storage.mutableString.range(of: "```mermaid\ngraph LR\n  A --> B\n```\n")
        XCTAssertTrue(media.isCode(at: swiftAfterProse.location))
        XCTAssertEqual(media.block(at: mermaidAfterProse.location), mermaidAfterProse)

        // Edit inside Mermaid body -> grows block length without full reparse.
        let bodyInsertLocation = NSMaxRange(storage.mutableString.range(of: "A --> B"))
        storage.beginEditing()
        storage.replaceCharacters(in: NSRange(location: bodyInsertLocation, length: 0), with: " --> C")
        storage.endEditing()

        XCTAssertEqual(media.indexCount, initialIndexCount)
        let updatedMermaid = storage.mutableString.range(of: "```mermaid\ngraph LR\n  A --> B --> C\n```\n")
        XCTAssertEqual(media.block(at: updatedMermaid.location), updatedMermaid)
        XCTAssertEqual(media.block(at: NSMaxRange(updatedMermaid) - 1), updatedMermaid)

        // Edit in footer prose -> leaves earlier fences untouched without full reparse.
        storage.beginEditing()
        storage.replaceCharacters(in: NSRange(location: storage.length, length: 0), with: "!")
        storage.endEditing()

        XCTAssertEqual(media.indexCount, initialIndexCount)
        XCTAssertEqual(media.block(at: updatedMermaid.location), updatedMermaid)
    }

    func testDeletingAndInsertingFencesReindexesAccurately() {
        let source = """
        Top
        ```mermaid
        graph TD
          A --> B
        ```
        Bottom
        """
        let storage = NSTextStorage(string: source)
        let media = makeMedia()
        media.index(storage.mutableString)
        storage.delegate = media

        let diagramOffset = storage.mutableString.range(of: "A --> B").location
        XCTAssertNotNil(media.block(at: diagramOffset))

        // Delete the closing fence -> no longer a closed Mermaid block.
        let closingFence = storage.mutableString.range(of: "```\n")
        storage.beginEditing()
        storage.replaceCharacters(in: closingFence, with: "")
        storage.endEditing()

        XCTAssertNil(media.block(at: storage.mutableString.range(of: "A --> B").location))
        XCTAssertTrue(media.isCode(at: storage.mutableString.range(of: "A --> B").location))

        // Delete the opening fence as well -> content becomes ordinary prose.
        let openingFence = storage.mutableString.range(of: "```mermaid\n")
        storage.beginEditing()
        storage.replaceCharacters(in: openingFence, with: "")
        storage.endEditing()

        let proseOffset = storage.mutableString.range(of: "A --> B").location
        XCTAssertNil(media.block(at: proseOffset))
        XCTAssertFalse(media.isCode(at: proseOffset))

        // Inserting a newline before inline ``` promotes it to column 0 and opens a fence.
        let inlineStorage = NSTextStorage(string: "foo ```swift\nlet y = 2\n```\n")
        let inlineMedia = makeMedia()
        inlineMedia.index(inlineStorage.mutableString)
        inlineStorage.delegate = inlineMedia
        XCTAssertFalse(inlineMedia.isCode(at: inlineStorage.mutableString.range(of: "let y = 2").location))

        inlineStorage.beginEditing()
        inlineStorage.replaceCharacters(in: NSRange(location: 4, length: 0), with: "\n")
        inlineStorage.endEditing()

        XCTAssertTrue(inlineMedia.isCode(at: inlineStorage.mutableString.range(of: "let y = 2").location))

        // Clearing the entire storage stays bounds-safe.
        storage.beginEditing()
        storage.replaceCharacters(in: NSRange(location: 0, length: storage.length), with: "")
        storage.endEditing()

        XCTAssertNil(media.block(at: 0))
        XCTAssertFalse(media.isCode(at: 0))
    }

    // MARK: - Helper Parsing & Size/Path Guards

    func testExtractImageSourceAndMermaidSourceHelpers() {
        XCTAssertEqual(LivePreviewMedia.extractImageSource(from: "![Aurora](sky.png)\n"), "sky.png")
        XCTAssertEqual(LivePreviewMedia.extractImageSource(from: "![](assets/a.png)"), "assets/a.png")
        XCTAssertEqual(LivePreviewMedia.extractImageSource(from: "![Alt](<dir/my sky.png> \"Title\")"), "dir/my sky.png")
        XCTAssertEqual(LivePreviewMedia.extractImageSource(from: "![Alt](photo.png 'Caption')"), "photo.png")
        XCTAssertEqual(LivePreviewMedia.extractImageSource(from: "![Alt](img(1).png)"), "img(1).png")
        XCTAssertEqual(LivePreviewMedia.extractImageSource(from: "   ![Indented](sky.png)"), "sky.png")

        XCTAssertNil(LivePreviewMedia.extractImageSource(from: "    ![CodeIndent](sky.png)"))
        XCTAssertNil(LivePreviewMedia.extractImageSource(from: "![One](a.png) and ![Two](b.png)"))
        XCTAssertNil(LivePreviewMedia.extractImageSource(from: "![One](a.png) trailing"))
        XCTAssertNil(LivePreviewMedia.extractImageSource(from: "![Empty]()"))
        XCTAssertNil(LivePreviewMedia.extractImageSource(from: "Plain paragraph"))

        XCTAssertEqual(
            LivePreviewMedia.extractMermaidSource(from: "```mermaid\ngraph TD\n  A --> B\n```\n"),
            "graph TD\n  A --> B"
        )
        XCTAssertEqual(
            LivePreviewMedia.extractMermaidSource(from: "~~~Mermaid\r\nA-->B\r\n~~~"),
            "A-->B"
        )
        XCTAssertNil(LivePreviewMedia.extractMermaidSource(from: "```mermaid\n   \n```\n"))

        let oversized = "```mermaid\n" + String(repeating: "A", count: LivePreviewMedia.maxMermaidSourceBytes + 16) + "\n```\n"
        XCTAssertNil(LivePreviewMedia.extractMermaidSource(from: oversized))
    }

    func testLoadThumbnailRespectsLibraryRootAndSizeGuards() async throws {
        let workspace = try makeAutoCleaningTempDirectory(prefix: "LivePreviewMediaTests")
        let libraryRoot = workspace.appendingPathComponent("library", isDirectory: true)
        let notesDir = libraryRoot.appendingPathComponent("notes", isDirectory: true)
        let assetsDir = libraryRoot.appendingPathComponent("assets", isDirectory: true)
        try FileManager.default.createDirectory(at: notesDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: assetsDir, withIntermediateDirectories: true)

        let document = notesDir.appendingPathComponent("plan.md")
        let insideImage = assetsDir.appendingPathComponent("diagram.png")
        let outsideImage = workspace.appendingPathComponent("secret.png")
        try writePNG(to: insideImage, width: 64, height: 48)
        try writePNG(to: outsideImage, width: 64, height: 48)

        // Sibling folder inside libraryRoot resolves cleanly.
        let resolved = await LivePreviewMedia.loadThumbnail(
            path: "../assets/diagram.png",
            document: document,
            libraryRoot: libraryRoot
        )
        XCTAssertEqual(resolved?.width, 64)
        XCTAssertEqual(resolved?.height, 48)

        // Root-relative path inside libraryRoot resolves cleanly.
        let rootRelative = await LivePreviewMedia.loadThumbnail(
            path: "/assets/diagram.png",
            document: document,
            libraryRoot: libraryRoot
        )
        XCTAssertNotNil(rootRelative)

        // Escaping libraryRoot and remote URLs are blocked.
        let escaped = await LivePreviewMedia.loadThumbnail(
            path: "../../secret.png",
            document: document,
            libraryRoot: libraryRoot
        )
        XCTAssertNil(escaped)

        // Put an image where the address would land if it were read as a relative path.
        let lookalike = notesDir.appendingPathComponent("https:/example.com/image.png")
        try FileManager.default.createDirectory(at: lookalike.deletingLastPathComponent(), withIntermediateDirectories: true)
        try writePNG(to: lookalike, width: 64, height: 48)
        let local = await LivePreviewMedia.loadThumbnail(
            path: "./https:/example.com/image.png",
            document: document,
            libraryRoot: libraryRoot
        )
        XCTAssertNotNil(local)
        let remote = await LivePreviewMedia.loadThumbnail(
            path: "https://example.com/image.png",
            document: document,
            libraryRoot: libraryRoot
        )
        XCTAssertNil(remote)

        // Original file-size guard rejects files above maxFileBytes.
        let fileTooLarge = await LivePreviewMedia.loadThumbnail(
            path: "../assets/diagram.png",
            document: document,
            libraryRoot: libraryRoot,
            maxFileBytes: 16
        )
        XCTAssertNil(fileTooLarge)

        // Original pixel-dimension and total-pixel guards reject images before decoding.
        let dimTooLarge = await LivePreviewMedia.loadThumbnail(
            path: "../assets/diagram.png",
            document: document,
            libraryRoot: libraryRoot,
            maxPixelDimension: 32
        )
        XCTAssertNil(dimTooLarge)

        let pixelsTooLarge = await LivePreviewMedia.loadThumbnail(
            path: "../assets/diagram.png",
            document: document,
            libraryRoot: libraryRoot,
            maxPixels: 1_000
        )
        XCTAssertNil(pixelsTooLarge)
    }

    // MARK: - Paragraph Rendering & Targeted onReady Refresh

    func testLongDiagramCommentCollapsesWithTheRenderedBlock() async throws {
        let root = try makeTempDirectory()
        let doc = LivePreviewDocument(fileURL: root.appendingPathComponent("Trip.md"), libraryRoot: root)
        let preview = MarkdownLivePreview(document: doc, theme: AppearancePreferences.default.snapshot(for: .light), renderer: StubMermaidRenderer())
        let view = NSTextView(usingTextLayoutManager: true)
        view.string = "```mermaid\ngraph TD\n%% " + String(repeating: "x", count: 33000) + "\nA-->B\n```\nEnd"
        preview.attach(to: view)
        defer { preview.detach() }
        let content = try XCTUnwrap(view.textContentStorage)
        let text = view.string as NSString
        let opener = text.paragraphRange(for: text.range(of: "mermaid"))
        let comment = text.paragraphRange(for: text.range(of: "%%"))
        try await waitForMedia {
            preview.textContentStorage(content, textParagraphWith: opener)?.attributedString.string.first == "\u{fffc}"
        }
        let collapsed = try XCTUnwrap(preview.textContentStorage(content, textParagraphWith: comment))
        XCTAssertEqual(collapsed.attributedString.length, comment.length)
        XCTAssertTrue(collapsed.attributedString.string.dropLast().allSatisfy { $0 == "\u{2060}" })
        view.setSelectedRange(NSRange(location: comment.location, length: 0))
        preview.selectionDidChange()
        XCTAssertNil(preview.textContentStorage(content, textParagraphWith: comment))
        XCTAssertNil(preview.textContentStorage(content, textParagraphWith: opener))
    }

    func testMermaidParagraphRendersWithTargetedOnReadyAndActiveHandling() async throws {
        let stub = StubMermaidRenderer()
        await stub.setPaused(true)

        let source = """
        Intro line.
        ```mermaid
        graph TD
          A --> B
        ```
        Outro line.
        """
        let storage = NSTextStorage(string: source)
        let media = makeMedia(theme: .darkDefault, renderer: stub)
        media.index(storage.mutableString)
        storage.delegate = media

        var readyRanges: [NSRange] = []
        let readyExpectation = expectation(description: "Mermaid ready")
        media.onReady = { range in
            readyRanges.append(range)
            readyExpectation.fulfill()
        }

        let block = try XCTUnwrap(media.block(at: storage.mutableString.range(of: "```mermaid").location))
        let firstLineRange = storage.mutableString.paragraphRange(for: NSRange(location: block.location, length: 0))
        let firstLine = storage.mutableString.substring(with: firstLineRange)

        // Caret inside block suppresses preview and does not start rendering.
        XCTAssertNil(media.paragraph(firstLine, range: firstLineRange, storage: storage, active: block.location + 2))
        XCTAssertFalse(media.isLoading)

        // NSNotFound active offset starts async rendering and returns nil synchronously.
        XCTAssertNil(media.paragraph(firstLine, range: firstLineRange, storage: storage, active: NSNotFound))
        XCTAssertTrue(media.isLoading)

        try await waitForMedia { await stub.recordedSources().count >= 1 }
        XCTAssertEqual(media.renderCount, 1)
        let themes = await stub.recordedThemes()
        XCTAssertEqual(themes, [.darkDefault])

        // Insert prose BEFORE the Mermaid block while rendering is in flight.
        let inserted = "Inserted heading\n"
        storage.beginEditing()
        storage.replaceCharacters(in: NSRange(location: 0, length: 0), with: inserted)
        storage.endEditing()

        let shiftedBlock = NSRange(location: block.location + (inserted as NSString).length, length: block.length)
        await stub.releaseAll()
        await fulfillment(of: [readyExpectation], timeout: 2.0)

        // Callback refreshes ONLY the shifted Mermaid block range, not the entire document.
        XCTAssertFalse(media.isLoading)
        XCTAssertEqual(readyRanges, [shiftedBlock])
        XCTAssertNotEqual(readyRanges.first, NSRange(location: 0, length: storage.length))

        // Cached paragraph preserves UTF-16 length on opening and continuation lines.
        let shiftedFirstRange = storage.mutableString.paragraphRange(for: NSRange(location: shiftedBlock.location, length: 0))
        let shiftedFirstLine = storage.mutableString.substring(with: shiftedFirstRange)
        let renderedFirst = media.paragraph(shiftedFirstLine, range: shiftedFirstRange, storage: storage, active: NSNotFound)
        XCTAssertEqual(renderedFirst?.attributedString.length, shiftedFirstRange.length)
        XCTAssertNotNil(renderedFirst?.attributedString.attribute(.attachment, at: 0, effectiveRange: nil))

        let secondLineRange = storage.mutableString.paragraphRange(for: NSRange(location: NSMaxRange(shiftedFirstRange), length: 0))
        let secondLine = storage.mutableString.substring(with: secondLineRange)
        let renderedSecond = media.paragraph(secondLine, range: secondLineRange, storage: storage, active: NSNotFound)
        XCTAssertEqual(renderedSecond?.attributedString.length, secondLineRange.length)
        XCTAssertNil(renderedSecond?.attributedString.attribute(.attachment, at: 0, effectiveRange: nil))
    }

    func testMermaidFailureOversizedGuardAndStorageSwitch() async throws {
        let stub = StubMermaidRenderer()
        await stub.setFailNext(true)

        // Failed render is remembered until source changes.
        let source = "```mermaid\ngraph TD\n  bad\n```"
        let storage = NSTextStorage(string: source)
        let media = makeMedia(renderer: stub)
        media.index(storage.mutableString)
        storage.delegate = media

        var readyRanges: [NSRange] = []
        media.onReady = { readyRanges.append($0) }

        let firstRange = storage.mutableString.paragraphRange(for: NSRange(location: 0, length: 0))
        let firstLine = storage.mutableString.substring(with: firstRange)

        // Caret at EOF without trailing newline suppresses preview and does not trigger render.
        XCTAssertNil(media.paragraph(firstLine, range: firstRange, storage: storage, active: storage.length))
        // renderCount rises only once the queued task runs.
        XCTAssertFalse(media.isLoading)
        XCTAssertEqual(media.renderCount, 0)

        // Trigger failing render with NSNotFound.
        XCTAssertNil(media.paragraph(firstLine, range: firstRange, storage: storage, active: NSNotFound))
        try await waitForMedia { await stub.recordedSources().count >= 1 }
        try await waitForMedia { !media.isLoading }
        XCTAssertFalse(media.isLoading)
        XCTAssertEqual(media.renderCount, 1)
        XCTAssertTrue(readyRanges.isEmpty)

        // Same failed block does not retry endlessly.
        XCTAssertNil(media.paragraph(firstLine, range: firstRange, storage: storage, active: NSNotFound))
        XCTAssertFalse(media.isLoading)

        // Oversized Mermaid block is ignored without invoking renderer.
        let oversized = "```mermaid\n" + String(repeating: "X", count: LivePreviewMedia.maxMermaidSourceBytes + 32) + "\n```\n"
        let bigStorage = NSTextStorage(string: oversized)
        media.index(bigStorage.mutableString)
        let bigLineRange = bigStorage.mutableString.paragraphRange(for: NSRange(location: 0, length: 0))
        XCTAssertNil(
            media.paragraph(
                bigStorage.mutableString.substring(with: bigLineRange),
                range: bigLineRange,
                storage: bigStorage,
                active: NSNotFound
            )
        )
        XCTAssertFalse(media.isLoading)
        XCTAssertEqual(media.renderCount, 1)

        // Switching to a different NSTextStorage while rendering suppresses stale callbacks.
        await stub.setPaused(true)
        let firstStorage = NSTextStorage(string: "```mermaid\ngraph LR\n  A --> B\n```\n")
        media.index(firstStorage.mutableString)
        let line1 = firstStorage.mutableString.paragraphRange(for: NSRange(location: 0, length: 0))
        XCTAssertNil(
            media.paragraph(
                firstStorage.mutableString.substring(with: line1),
                range: line1,
                storage: firstStorage,
                active: NSNotFound
            )
        )
        try await waitForMedia { await stub.recordedSources().count >= 2 }

        // The replacement holds the same diagram, so only the storage tells the late render apart.
        let replacementStorage = NSTextStorage(
            string: "Different document\n\n```mermaid\ngraph LR\n  A --> B\n```\n\n```mermaid\ngraph LR\n  C --> D\n```\n"
        )
        media.index(replacementStorage.mutableString)
        let repRange = replacementStorage.mutableString.paragraphRange(for: NSRange(location: 0, length: 0))
        _ = media.paragraph(
            replacementStorage.mutableString.substring(with: repRange),
            range: repRange,
            storage: replacementStorage,
            active: NSNotFound
        )

        await stub.releaseAll()
        try await waitForMedia { !media.isLoading }
        XCTAssertFalse(media.isLoading)
        XCTAssertTrue(readyRanges.isEmpty)

        // A render requested by the current storage still notifies.
        let text = replacementStorage.mutableString
        let block = text.range(of: "```mermaid\ngraph LR\n  C --> D\n```\n")
        let opening = text.paragraphRange(for: NSRange(location: block.location, length: 0))
        XCTAssertNil(media.paragraph(text.substring(with: opening), range: opening, storage: replacementStorage, active: NSNotFound))
        try await waitForMedia { !media.isLoading }
        XCTAssertEqual(readyRanges, [block])
    }

    func testDetachingCancelsRenderAndAllowsIdenticalRequestOnReturn() async throws {
        let stub = StubMermaidRenderer()
        await stub.setPaused(true)
        let storage = NSTextStorage(string: "```mermaid\ngraph TD\n  A --> B\n```\n")
        let media = makeMedia(renderer: stub)
        media.index(storage.mutableString)
        let range = storage.mutableString.paragraphRange(for: NSRange(location: 0, length: 0))
        let line = storage.mutableString.substring(with: range)
        var ready: [NSRange] = []
        media.onReady = { ready.append($0) }
        XCTAssertNil(media.paragraph(line, range: range, storage: storage, active: NSNotFound))
        try await waitForMedia { await stub.recordedSources().count == 1 }
        media.detach()
        XCTAssertFalse(media.isLoading)
        XCTAssertNil(media.paragraph(line, range: range, storage: storage, active: NSNotFound))
        try await waitForMedia { await stub.recordedSources().count == 2 }
        await stub.releaseAll()
        try await waitForMedia { !media.isLoading }
        XCTAssertEqual(ready, [NSRange(location: 0, length: storage.length)])
        XCTAssertNotNil(media.paragraph(line, range: range, storage: storage, active: NSNotFound))
    }

    func testStaleMermaidCallbackIsSuppressedAfterEdit() async throws {
        let stub = StubMermaidRenderer()
        await stub.setPaused(true)

        let source = "```mermaid\ngraph TD\n  A --> B\n```\n"
        let storage = NSTextStorage(string: source)
        let media = makeMedia(renderer: stub)
        media.index(storage.mutableString)
        storage.delegate = media

        var readyRanges: [NSRange] = []
        media.onReady = { readyRanges.append($0) }

        let firstRange = storage.mutableString.paragraphRange(for: NSRange(location: 0, length: 0))
        _ = media.paragraph(storage.mutableString.substring(with: firstRange), range: firstRange, storage: storage, active: NSNotFound)
        try await waitForMedia { await stub.recordedSources().count >= 1 }

        // Edit the Mermaid body before the in-flight render completes.
        let bRange = storage.mutableString.range(of: "B")
        storage.beginEditing()
        storage.replaceCharacters(in: bRange, with: "C")
        storage.endEditing()

        await stub.releaseAll()
        try await waitForMedia { !media.isLoading }

        XCTAssertFalse(media.isLoading)
        XCTAssertTrue(readyRanges.isEmpty)
    }

    func testImageParagraphRefreshesOnlyAffectedLineAndSkipsCodeFences() async throws {
        let workspace = try makeAutoCleaningTempDirectory(prefix: "LivePreviewMediaTests")
        let libraryRoot = workspace.appendingPathComponent("library", isDirectory: true)
        try FileManager.default.createDirectory(at: libraryRoot, withIntermediateDirectories: true)
        let document = libraryRoot.appendingPathComponent("note.md")
        try writePNG(to: libraryRoot.appendingPathComponent("pic.png"), width: 80, height: 60)

        let source = """
        Intro
        ![Pic](pic.png)
        ```markdown
        ![Pic](pic.png)
        ```
        """
        let storage = NSTextStorage(string: source)
        let media = LivePreviewMedia(document: document, libraryRoot: libraryRoot, theme: .lightDefault)
        media.index(storage.mutableString)
        storage.delegate = media

        // Image line inside regular code fence is skipped.
        let fencedRange = storage.mutableString.paragraphRange(
            for: storage.mutableString.range(of: "![Pic](pic.png)", options: .backwards)
        )
        XCTAssertTrue(media.isCode(at: fencedRange.location))
        XCTAssertNil(
            media.paragraph(
                storage.mutableString.substring(with: fencedRange),
                range: fencedRange,
                storage: storage,
                active: NSNotFound
            )
        )
        XCTAssertFalse(media.isLoading)

        // Standalone image line outside code fence loads asynchronously and refreshes only its range.
        var readyRanges: [NSRange] = []
        let readyExpectation = expectation(description: "Image ready")
        media.onReady = { range in
            readyRanges.append(range)
            readyExpectation.fulfill()
        }

        let imageRange = storage.mutableString.paragraphRange(for: storage.mutableString.range(of: "![Pic](pic.png)"))
        let imageLine = storage.mutableString.substring(with: imageRange)
        XCTAssertNil(media.paragraph(imageLine, range: imageRange, storage: storage, active: NSNotFound))

        await fulfillment(of: [readyExpectation], timeout: 2.0)

        XCTAssertFalse(media.isLoading)
        XCTAssertEqual(readyRanges, [imageRange])

        let paragraph = media.paragraph(imageLine, range: imageRange, storage: storage, active: NSNotFound)
        XCTAssertEqual(paragraph?.attributedString.length, imageRange.length)
        XCTAssertNotNil(paragraph?.attributedString.attribute(.attachment, at: 0, effectiveRange: nil))
    }

    func testReadTracksLocalMissingAndWikiImageChanges() async throws {
        let root = try makeTempDirectory()
        let url = root.appendingPathComponent("Map.png")
        try writePNG(to: url, width: 40, height: 20)
        let library = LibraryRecord(displayName: "Maps", rootPath: root.path)
        let context = WikiLibrary(library: library, source: DocumentID(libraryID: library.id, relativePath: "Trip.md"))
        var changes = 0
        // Deliver batches directly so filesystem scheduling cannot race the assertions.
        let reader = WikiImages(context) { _ in changes += 1 }
        let first = await reader.display("Map.png")
        XCTAssertEqual(first?.image?.width, 40)
        let event = RawFileSystemEvent(path: url.path, flags: UInt32(kFSEventStreamEventFlagItemIsFile))
        await reader.changed([RawFileSystemEvent(path: root.appendingPathComponent("Other.png").path, flags: event.flags)])
        XCTAssertEqual(changes, 0)
        let replacement = root.appendingPathComponent("New.png")
        try writePNG(to: replacement, width: 80, height: 20)
        _ = try FileManager.default.replaceItemAt(url, withItemAt: replacement)
        await reader.changed([event, event])
        XCTAssertEqual(changes, 1)
        let updated = await reader.display("Map.png")
        XCTAssertEqual(updated?.image?.width, 80)
        try FileManager.default.removeItem(at: url)
        await reader.changed([event])
        XCTAssertEqual(changes, 2)
        let missing = await reader.display("Map.png")
        XCTAssertEqual(missing?.status, "File not found")
        try writePNG(to: url, width: 100, height: 20)
        await reader.changed([event])
        XCTAssertEqual(changes, 3)
        let arrived = await reader.display("Map.png")
        XCTAssertEqual(arrived?.image?.width, 100)
        let pending = await reader.beginRender()
        let render = try XCTUnwrap(pending)
        let wiki = try XCTUnwrap(WikiLink.matches("![[Late.png]]").first)
        let late = await reader.display(wiki.href)
        XCTAssertEqual(late?.status, "File not found")
        await reader.finishRender(render)
        await reader.changed([event])
        XCTAssertEqual(changes, 3)
        await reader.changed([RawFileSystemEvent(path: root.appendingPathComponent("Late.png").path, flags: event.flags)])
        XCTAssertEqual(changes, 4)
    }

    func testReadKeepsDisplayedParentsThroughCancelledRenderAndRescan() async throws {
        let root = try makeTempDirectory().resolvingSymlinksInPath()
        let folder = root.appendingPathComponent("assets")
        let nested = folder.appendingPathComponent("day")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try writePNG(to: nested.appendingPathComponent("Map.png"), width: 40, height: 20)
        let library = LibraryRecord(displayName: "Maps", rootPath: root.path)
        let context = WikiLibrary(library: library, source: DocumentID(libraryID: library.id, relativePath: "Trip.md"))
        var changes = 0
        let reader = WikiImages(context) { _ in changes += 1 }
        let href = "assets/day/Map.png"
        let first = await reader.display(href)
        XCTAssertEqual(first?.image?.width, 40)
        let cancelled = Task {
            guard let id = await reader.beginRender() else { return XCTFail("Expected a pending render") }
            _ = await reader.display("draft/Other.png")
            withUnsafeCurrentTask { $0?.cancel() }
            await reader.finishRender(id)
        }
        await cancelled.value
        let rename = UInt32(kFSEventStreamEventFlagItemIsDir | kFSEventStreamEventFlagItemRenamed)
        await reader.changed([RawFileSystemEvent(path: root.appendingPathComponent("draft").path, flags: rename)])
        XCTAssertEqual(changes, 0)
        let moved = root.appendingPathComponent("archive")
        try FileManager.default.moveItem(at: folder, to: moved)
        // Use the path spelling supplied to FSEventStreamCreate, even when
        // Foundation returned the shorter /var or /tmp spelling above.
        let watchedRoot = FSEventsEventClassifier.realPath(of: root.path)
        await reader.changed([RawFileSystemEvent(path: watchedRoot + "/assets", flags: rename)])
        XCTAssertEqual(changes, 1)
        let missing = await reader.display(href)
        XCTAssertEqual(missing?.status, "File not found")
        try FileManager.default.moveItem(at: moved, to: folder)
        await reader.changed([RawFileSystemEvent(path: root.path, flags: UInt32(kFSEventStreamEventFlagMustScanSubDirs))])
        XCTAssertEqual(changes, 2)
        let restored = await reader.display(href)
        XCTAssertEqual(restored?.image?.width, 40)
    }

    func testReadMatchesPrivatePrefixesAndCoalescedFolderEvents() async {
        let library = LibraryRecord(displayName: "Maps", rootPath: "/var/tmp/\(UUID().uuidString)")
        let context = WikiLibrary(library: library, source: DocumentID(libraryID: library.id, relativePath: "Trip.md"))
        var changes = 0
        let reader = WikiImages(context) { _ in changes += 1 }
        _ = await reader.display("assets/Map.png")
        let root = "/private" + library.rootPath
        let file = UInt32(kFSEventStreamEventFlagItemIsFile)
        for flag in [kFSEventStreamEventFlagItemIsDir, kFSEventStreamEventFlagItemIsSymlink] {
            let mixed = file | UInt32(flag)
            let before = changes
            await reader.changed([RawFileSystemEvent(path: root + "/unrelated", flags: mixed)])
            XCTAssertEqual(changes, before)
            let event = RawFileSystemEvent(path: root + "/assets", flags: mixed)
            await reader.changed([event, event])
            XCTAssertEqual(changes, before + 1)
        }
        for flag in [kFSEventStreamEventFlagRootChanged, kFSEventStreamEventFlagMount, kFSEventStreamEventFlagUnmount,
                     kFSEventStreamEventFlagUserDropped, kFSEventStreamEventFlagKernelDropped, kFSEventStreamEventFlagEventIdsWrapped] {
            let before = changes
            await reader.changed([RawFileSystemEvent(path: "/private/var", flags: file | UInt32(flag))])
            XCTAssertEqual(changes, before + 1)
        }
    }

    func testExcludedFolderEventsSkipWikiInventoryButKeepVisibleParents() async throws {
        let root = try makeTempDirectory()
        let library = LibraryRecord(displayName: "Maps", rootPath: root.path,
                                    exclusions: LibraryRecord.defaultExclusions + ["Cache/Generated"],
                                    rootIdentity: LibraryRootIdentity.capture(at: root))
        let context = WikiLibrary(library: library, source: DocumentID(libraryID: library.id, relativePath: "Trip.md"))
        // An inventory checks this placeholder even when no wiki target changes.
        try Data().write(to: root.appendingPathComponent(".Probe.png.icloud"))
        let probes = Mutex(0)
        let drive = ICloudDrive(metadata: { url in
            if url.lastPathComponent == ".Probe.png.icloud" { probes.withLock { $0 += 1 } }
            return ICloudMetadata(isUbiquitous: false, availability: .local)
        }, startDownload: { _ in XCTFail("Inventory must not download") })
        var changes = 0
        let reader = WikiImages(context, drive: drive) { _ in changes += 1 }
        let href = try XCTUnwrap(WikiLink.matches("![[Map.png]]").first).href
        _ = await reader.display(href)
        let initial = probes.withLock { $0 }
        XCTAssertGreaterThan(initial, 0)
        let watched = FSEventsEventClassifier.realPath(of: root.path)
        func rename(_ folder: String) -> RawFileSystemEvent {
            RawFileSystemEvent(path: watched + "/" + folder, flags: UInt32(kFSEventStreamEventFlagItemIsDir | kFSEventStreamEventFlagItemRenamed))
        }
        await reader.changed(["build/debug", "node_modules/pkg", "DerivedData/Index", "Pods/Lib", "Cache/Generated/Output"].map(rename))
        XCTAssertEqual(probes.withLock { $0 }, initial)
        XCTAssertEqual(changes, 0)

        await reader.changed([rename("Cache/Visible")])
        XCTAssertGreaterThan(probes.withLock { $0 }, initial)
        XCTAssertEqual(changes, 0)
        let visible = root.appendingPathComponent("Photos/Generated")
        try FileManager.default.createDirectory(at: visible, withIntermediateDirectories: true)
        try writePNG(to: visible.appendingPathComponent("Trail.png"), width: 40, height: 20)
        let image = await reader.display("Photos/Generated/Trail.png")
        XCTAssertEqual(image?.image?.width, 40)
        let alternateRoot = (watched as NSString).deletingLastPathComponent + "/" + root.lastPathComponent.uppercased()
        let direct = RawFileSystemEvent(path: alternateRoot + "/Photos/Generated", flags: UInt32(kFSEventStreamEventFlagItemIsDir))
        await reader.changed([rename("DerivedData/Index"), direct])
        XCTAssertEqual(changes, 1)
    }

    func testReadRechecksShortWikiTargetsOncePerFolderMoveBatch() async throws {
        let base = try makeTempDirectory()
        let root = base.appendingPathComponent("Library")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let library = LibraryRecord(displayName: "Maps", rootPath: root.path, rootIdentity: LibraryRootIdentity.capture(at: root))
        let context = WikiLibrary(library: library, source: DocumentID(libraryID: library.id, relativePath: "Trip.md"))
        var changes = 0
        let reader = WikiImages(context) { _ in changes += 1 }
        let href = try XCTUnwrap(WikiLink.matches("![[Map.png]]").first).href
        let missing = await reader.display(href)
        XCTAssertEqual(missing?.status, "File not found")
        let rename = UInt32(kFSEventStreamEventFlagItemIsDir | kFSEventStreamEventFlagItemRenamed)
        for (name, expected) in [("Unrelated", 0), ("A", 1), ("B", 2)] {
            let staging = base.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
            try writePNG(to: staging.appendingPathComponent(expected == 0 ? "Other.png" : "Map.png"), width: 40, height: 20)
            let folder = root.appendingPathComponent(name)
            try FileManager.default.moveItem(at: staging, to: folder)
            let event = RawFileSystemEvent(path: folder.path, flags: rename)
            await reader.changed([event, event])
            XCTAssertEqual(changes, expected)
            let current = await reader.display(href)
            if expected == 1 { XCTAssertEqual(current?.image?.width, 40) }
            if expected == 2 { XCTAssertEqual(current?.status, "Choose a file") }
        }
        let removed = root.appendingPathComponent("B")
        try FileManager.default.moveItem(at: removed, to: base.appendingPathComponent("B"))
        await reader.changed([RawFileSystemEvent(path: removed.path, flags: rename)])
        XCTAssertEqual(changes, 3)
        let restored = await reader.display(href)
        XCTAssertEqual(restored?.image?.width, 40)
    }

    func testLiveRechecksPlaceholderOnParentMoveAndCoalescedEvent() async throws {
        let root = try makeTempDirectory()
        let folder = root.appendingPathComponent("assets")
        let moved = root.appendingPathComponent("archive")
        try FileManager.default.createDirectory(at: moved, withIntermediateDirectories: true)
        try Data().write(to: moved.appendingPathComponent(".Trail.png.icloud"))
        let library = LibraryRecord(displayName: "Maps", rootPath: root.path, rootIdentity: LibraryRootIdentity.capture(at: root))
        let context = WikiLibrary(library: library, source: DocumentID(libraryID: library.id, relativePath: "Trip.md"))
        let drive = ICloudDrive(metadata: { _ in ICloudMetadata(isUbiquitous: true, availability: .cloudOnly) },
                                startDownload: { _ in XCTFail("Preview must not download") })
        var invalidated: [String] = []
        let monitor = ICloudDrive.$current.withValue(drive) {
            LivePreviewImageMonitor(document: root.appendingPathComponent("Trip.md"), root: root, wiki: context, watch: false) { _, lines in
                invalidated.append(contentsOf: lines)
            }
        }
        let href = "assets/Trail.png"
        await monitor.observe(href, line: href)
        await monitor.observe("Other.png", line: "Other.png")
        try FileManager.default.moveItem(at: moved, to: folder)
        let rename = UInt32(kFSEventStreamEventFlagItemIsDir | kFSEventStreamEventFlagItemRenamed)
        await monitor.changed([RawFileSystemEvent(path: folder.path, flags: rename)])
        XCTAssertEqual(invalidated, [href])
        await monitor.observe(href, line: href)
        try FileManager.default.moveItem(at: folder, to: moved)
        await monitor.changed([RawFileSystemEvent(path: root.path, flags: UInt32(kFSEventStreamEventFlagMustScanSubDirs))])
        XCTAssertEqual(invalidated, [href, href])
        for flag in [kFSEventStreamEventFlagItemIsDir, kFSEventStreamEventFlagItemIsSymlink, kFSEventStreamEventFlagRootChanged] {
            let before = invalidated.count
            await monitor.observe(href, line: href)
            try FileManager.default.moveItem(at: moved, to: folder)
            let mixed = UInt32(kFSEventStreamEventFlagItemIsFile | flag)
            await monitor.changed([RawFileSystemEvent(path: folder.path, flags: mixed)])
            XCTAssertEqual(invalidated.count, before + 1)
            XCTAssertEqual(invalidated.last, href)
            try FileManager.default.moveItem(at: folder, to: moved)
        }
    }

    func testPlaceholderArrivalAndRemovalRefreshLiveWithoutDownloading() async throws {
        let root = try makeTempDirectory()
        let placeholder = root.appendingPathComponent(".Trail.png.icloud")
        let library = LibraryRecord(displayName: "Maps", rootPath: root.path, rootIdentity: LibraryRootIdentity.capture(at: root))
        let context = WikiLibrary(library: library, source: DocumentID(libraryID: library.id, relativePath: "Trip.md"))
        let drive = ICloudDrive(metadata: { _ in ICloudMetadata(isUbiquitous: true, availability: .cloudOnly) },
                                startDownload: { _ in XCTFail("Preview must not download") })
        try await ICloudDrive.$current.withValue(drive) {
            let media = LivePreviewMedia(document: root.appendingPathComponent("Trip.md"), libraryRoot: root, theme: .lightDefault)
            media.wikiImages = WikiImages(context)
            defer { media.detach() }
            let line = "![Trail](Trail.png)"
            let storage = NSTextStorage(string: line)
            let range = NSRange(location: 0, length: storage.length)
            @MainActor func label() -> String? {
                media.paragraph(line, range: range, storage: storage, active: NSNotFound)?.attributedString.attribute(.toolTip, at: 0, effectiveRange: nil) as? String
            }
            try await waitForMedia { label()?.contains("File not found") == true }
            let monitor = try XCTUnwrap(media.imageMonitor)
            try Data().write(to: placeholder)
            await monitor.changed([RawFileSystemEvent(path: placeholder.path, flags: UInt32(kFSEventStreamEventFlagItemIsFile | kFSEventStreamEventFlagItemCreated))])
            try await waitForMedia { label()?.contains("Download") == true }
            try FileManager.default.removeItem(at: placeholder)
            await monitor.changed([RawFileSystemEvent(path: placeholder.path, flags: UInt32(kFSEventStreamEventFlagItemIsFile | kFSEventStreamEventFlagItemRemoved))])
            try await waitForMedia { label()?.contains("File not found") == true }
        }
    }

    func testImageObservationLimitAfterBurstAndExplicitRefresh() async throws {
        let root = try makeTempDirectory()
        let media = LivePreviewMedia(document: root.appendingPathComponent("Trip.md"), libraryRoot: root, theme: .lightDefault)
        defer { media.detach() }
        let lines = (0..<120).map { "![Map](Map\($0).png)\n" }
        let storage = NSTextStorage(string: lines.joined())
        func request(_ line: String) {
            _ = media.paragraph(line, range: storage.mutableString.range(of: line), storage: storage, active: NSNotFound)
        }
        for line in lines { request(line) }
        XCTAssertTrue(media.isLoadingImages)
        try await waitForMedia { !media.isLoadingImages }
        let monitor = try XCTUnwrap(media.imageMonitor)
        let count = await monitor.observationCount
        XCTAssertEqual(count, 96)
        media.refreshAttachments()
        request(lines[0])
        try await waitForMedia { !media.isLoadingImages }
        let refreshed = try XCTUnwrap(media.imageMonitor)
        let remaining = await refreshed.observationCount
        XCTAssertEqual(remaining, 1)
    }

    func testTransferCompletingOutsideSheetRefreshesReadAndLiveWithoutChangingSource() async throws {
        let root = try makeAutoCleaningTempDirectory(prefix: "LivePreviewMediaTests")
        let url = root.appendingPathComponent("Map.png")
        try writePNG(to: url, width: 40, height: 20)
        let lib = LibraryRecord(displayName: "Maps", rootPath: root.path, rootIdentity: LibraryRootIdentity.capture(at: root))
        let context = WikiLibrary(library: lib, source: DocumentID(libraryID: lib.id, relativePath: "Trip.md"))
        let local = Mutex(false)
        let drive = ICloudDrive(metadata: { _ in
            ICloudMetadata(isUbiquitous: true, availability: local.withLock { $0 } ? .local : .downloading)
        }, startDownload: { _ in XCTFail("Already downloading") })
        try await ICloudDrive.$current.withValue(drive) {
            var readerUpdated = false
            let reader = WikiImages(context, watch: true) { _ in readerUpdated = true }
            let display = await reader.display("Map.png")
            XCTAssertEqual(display?.status, "Downloading…")
            let media = LivePreviewMedia(document: root.appendingPathComponent("Trip.md"), libraryRoot: root, theme: .lightDefault)
            media.wikiImages = WikiImages(context)
            defer { media.detach() }
            let line = "![Map](Map.png)\n"
            let storage = NSTextStorage(string: line)
            let range = NSRange(location: 0, length: storage.length)
            @MainActor func current() -> NSImage? {
                let paragraph = media.paragraph(line, range: range, storage: storage, active: NSNotFound)
                return (paragraph?.attributedString.attribute(.attachment, at: 0, effectiveRange: nil) as? NSTextAttachment)?.image
            }
            media.onReady = { _ in }
            try await waitForMedia { current()?.accessibilityDescription?.contains("Downloading") == true }
            local.withLock { $0 = true }
            // Trigger metadata-only FSEvents while keeping inode, size and mtime.
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            try await waitForMedia { readerUpdated && current()?.size.width == 40 }
            let ready = await reader.display("Map.png")
            XCTAssertEqual(ready?.image?.width, 40)
            XCTAssertEqual(storage.string, line)
        }
    }

    func testReplacedDeletedAndLateImagesRefreshOpenParagraphs() async throws {
        try await checkImageUpdates(fileName: "night sky.png", source: "night%20sky.png")
    }

    func testRootImageWithLeadingCombiningMarkRefreshesOpenParagraphs() async throws {
        try await checkImageUpdates(fileName: "\u{0301}Sky.png", source: "/%CC%81Sky.png")
    }

    private func checkImageUpdates(fileName: String, source: String) async throws {
        let root = try makeAutoCleaningTempDirectory(prefix: "LivePreviewMediaTests")
        let image = root.appendingPathComponent(fileName)
        let replacement = root.appendingPathComponent("new.png")
        let document = root.appendingPathComponent("notes.md")
        let media = LivePreviewMedia(document: document, libraryRoot: root, theme: .lightDefault)
        defer { media.detach() }
        let line = "![Sky](\(source))\n"
        let storage = NSTextStorage(string: "Intro\n" + line + "\n```md\n" + line + "```\n")
        storage.delegate = media
        media.index(storage.mutableString)
        var refreshed: [NSRange] = []
        media.onReady = { refreshed.append($0) }
        func range() -> NSRange { storage.mutableString.range(of: line) }
        func width() -> CGFloat? {
            let paragraph = media.paragraph(line, range: range(), storage: storage, active: NSNotFound)
            let attachment = paragraph?.attributedString.attribute(.attachment, at: 0, effectiveRange: nil) as? NSTextAttachment
            return attachment?.image?.size.width
        }
        XCTAssertNil(width())
        try await waitForMedia { !media.isLoading }
        XCTAssertTrue(refreshed.isEmpty)

        try writePNG(to: image, width: 40, height: 20)
        try await waitForMedia { !refreshed.isEmpty && width() == 40 }
        XCTAssertEqual(Set(refreshed), [range()])
        refreshed.removeAll()
        storage.replaceCharacters(in: NSRange(location: 0, length: 0), with: "🌌\n")
        try writePNG(to: replacement, width: 200, height: 30)
        _ = try FileManager.default.replaceItemAt(image, withItemAt: replacement)
        try await waitForMedia { !refreshed.isEmpty && width() == 200 }
        XCTAssertEqual(Set(refreshed), [range()])
        refreshed.removeAll()

        try FileManager.default.removeItem(at: image)
        try await waitForMedia { !refreshed.isEmpty }
        XCTAssertNil(width())
        try await waitForMedia { !media.isLoading }
        XCTAssertNil(width())
        XCTAssertEqual(Set(refreshed), [range()])
        try writePNG(to: image, width: 100, height: 30)
        try await waitForMedia { width() == 100 }
        media.detach()
        try writePNG(to: image, width: 150, height: 20)
        media.index(storage.mutableString)
        XCTAssertNil(width())
        try await waitForMedia { width() == 150 }
    }

    // MARK: - Test Helpers

    private func waitForMedia(_ ready: @MainActor () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while await !ready() {
            guard ContinuousClock.now < deadline else {
                XCTFail("Timed out waiting for the media renderer")
                return
            }
            try await Task.sleep(for: .milliseconds(2))
        }
    }

    private func makeMedia(
        theme: MermaidThemeStyle = .lightDefault,
        renderer: (any MermaidSnapshotRendering)? = nil
    ) -> LivePreviewMedia {
        let root = URL(fileURLWithPath: "/tmp/neonink-test-library", isDirectory: true)
        let doc = root.appendingPathComponent("doc.md")
        return LivePreviewMedia(document: doc, libraryRoot: root, theme: theme, renderer: renderer)
    }

    private func writePNG(to url: URL, width: Int, height: Int) throws {
        guard let image = StubMermaidRenderer.makeImage(width: width, height: height),
              let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            XCTFail("Failed to create PNG image")
            return
        }
        CGImageDestinationAddImage(dest, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
    }
}
