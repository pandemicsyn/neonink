import AppKit
@testable import NeonInkCore
@testable import NeonInkRendering
import XCTest

@MainActor
final class CloudAttachmentTests: XCTestCase {
    func testDiscoveryChecksOnlyConfirmedPlaceholdersAndKeepsChoices() throws {
        let (root, context) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let drive = ICloudDrive(metadata: { url in
            XCTAssertTrue(url.lastPathComponent.hasSuffix(".icloud"))
            return ICloudMetadata(isUbiquitous: url.lastPathComponent != ".fake.png.icloud", availability: .cloudOnly)
        }, startDownload: { _ in XCTFail("A scan cannot start a transfer") })
        for name in ["A/.Map.png.icloud", "B/Map.png", ".fake.png.icloud", ".Private/Map.png", "Excluded/.Map.png.icloud", ".Trip.md.icloud"] {
            let url = root.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: url)
        }
        try ICloudDrive.$current.withValue(drive) {
            let map = try XCTUnwrap(WikiLink.matches("![[Map.png]]").first)
            for index in [context.attachmentIndex(), context.attachmentIndex(matching: map)] {
                XCTAssertEqual(index.targets(map, from: "Start.md"), ["A/Map.png", "B/Map.png"])
            }
            let fake = try XCTUnwrap(WikiLink.matches("![[fake.png]]").first)
            XCTAssertTrue(context.attachmentIndex().targets(fake, from: "Start.md").isEmpty)
            let note = try XCTUnwrap(WikiLink.matches("[[Trip]]").first)
            XCTAssertEqual(context.retryNoteIndex(matching: note).targets(note, from: "Start.md"), ["Trip.md"])
        }
    }

    func testReadAndLiveShowExplicitActionAndPreserveSource() async throws {
        let (root, context) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let drive = ICloudDrive(metadata: { url in
            let status: ICloudAvailability = switch url.lastPathComponent {
            case "Locked.png": .inaccessible
            case "Waiting.png": .downloading
            case "Other.png": .unavailable
            default: .cloudOnly
            }
            return ICloudMetadata(isUbiquitous: status == .cloudOnly || status == .downloading, availability: status)
        }, startDownload: { _ in XCTFail("Rendering should never request data") })
        let lines = ["![[Blue hour.png]]", "![View](Blue%20hour.png)", "![[Guide.pdf]]", "![Trail](Trail.png)"]
        let source = (lines + ["![[Missing.png]]", "![[Locked.png]]", "![[Waiting.png]]", "![[Other.png]]"]).joined(separator: "\n\n")
        try Data(source.utf8).write(to: root.appendingPathComponent("Start.md"))
        for name in ["Blue hour.png", "Guide.pdf", ".Trail.png.icloud", "Locked.png", "Waiting.png", "Other.png"] {
            try Data("not local".utf8).write(to: root.appendingPathComponent(name))
        }
        let loaded = try DocumentLoader.load(documentID: context.source, in: context.library)
        let document = try XCTUnwrap(loaded.parsedDocument)
        try await ICloudDrive.$current.withValue(drive) {
            XCTAssertNil(context.file("Blue hour.png", readLimit: 100))
            let images = WikiImages(context)
            let rendered = await MarkdownDocumentRenderer.render(document: document, outline: [], snapshot: AppearancePreferences.default.snapshot(for: .light), contentWidth: 640, images: images)
            let text = rendered.attributedString
            for status in ["File not found", "Access denied", "Downloading…", "File unavailable"] {
                XCTAssertTrue(text.string.contains(status), text.string)
            }
            var paths = [String]()
            text.enumerateAttribute(.link, in: NSRange(location: 0, length: text.length)) { value, _, _ in
                guard let url = value as? URL, let path = AttachmentAction.target(url.absoluteString, from: context.source) else { return }
                paths.append(path)
            }
            XCTAssertEqual(paths, ["Blue hour.png", "Blue hour.png", "Guide.pdf", "Trail.png"], text.string)
            for line in lines {
                let storage = NSTextStorage(string: line)
                let media = LivePreviewMedia(document: loaded.fileURL, libraryRoot: root, theme: .lightDefault)
                media.wikiImages = images
                defer { media.detach() }
                let range = NSRange(location: 0, length: storage.length)
                var paragraph: NSTextParagraph?
                for _ in 0..<100 {
                    paragraph = media.paragraph(line, range: range, storage: storage, active: NSNotFound)
                    if paragraph != nil { break }
                    try await Task.sleep(for: .milliseconds(10))
                }
                let preview = try XCTUnwrap(paragraph?.attributedString)
                let attachment = try XCTUnwrap(preview.attribute(.attachment, at: 0, effectiveRange: nil) as? MediaAttachment)
                XCTAssertTrue(attachment.image?.accessibilityDescription?.contains("Download") == true)
                XCTAssertNotNil(attachment.action.flatMap { AttachmentAction.target($0, from: context.source) })
                XCTAssertEqual(preview.length, storage.length)
                XCTAssertEqual(storage.string, line)
                XCTAssertNil(media.paragraph(line, range: range, storage: storage, active: 2))
            }
        }
    }

    func testExactPathsCannotEscapeOrBecomeWikiSearches() throws {
        let source = "Trips/Start.md"
        for path in ["../../x.png", "%2e%2e/../x.png", "//host/x.png", "file:///x.png", "https://example.org/x.jpg", ".hidden/a.png", "%00.png", "#a.png", "x.md"] {
            XCTAssertNil(MarkdownAttachment.path(path, from: source), path)
        }
        XCTAssertEqual(MarkdownAttachment.path("../Photos/Map%20A.png", from: source), "Photos/Map A.png")
        XCTAssertEqual(MarkdownAttachment.path("Map.png", from: source), "Trips/Map.png")
        let (root, context) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        try Data().write(to: root.appendingPathComponent("Map.png"))
        try FileManager.default.createSymbolicLink(atPath: root.appendingPathComponent("Other.png").path, withDestinationPath: "Map.png")
        XCTAssertEqual(context.availability("Other.png"), .inaccessible)
        XCTAssertNil(context.file("Other.png"))
        XCTAssertNil(context.file("Excluded/Map.png"))
        XCTAssertNil(AttachmentAction.target("?neonink-download=/Map.png", from: context.source))
    }

    func testLocalLinkedImagesKeepTheirDestinationAndAdjacentCopies() async throws {
        let (root, context) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let image = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 4, pixelsHigh: 2, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        try XCTUnwrap(image.representation(using: .png, properties: [:])).write(to: root.appendingPathComponent("Map.png"))
        let source = """
        [![Web](Map.png)](https://example.org)

        [![Note](Map.png)](Trip.md)

        ![Left](Map.png)![Right](Map.png)

        ![[Release 1.0]]
        """
        try Data(source.utf8).write(to: root.appendingPathComponent("Start.md"))
        try Data().write(to: root.appendingPathComponent("Release 1.0.md"))
        let loaded = try DocumentLoader.load(documentID: context.source, in: context.library)
        let document = try XCTUnwrap(loaded.parsedDocument)
        let rendered = await MarkdownDocumentRenderer.render(document: document, outline: [], snapshot: AppearancePreferences.default.snapshot(for: .light), contentWidth: 640, images: WikiImages(context))
        let text = rendered.attributedString
        XCTAssertFalse(text.string.contains("File not found"), text.string)
        let destinations = text.string.utf16.enumerated().compactMap { offset, unit -> String? in
            guard unit == 0xFFFC else { return nil }
            return (text.attribute(.link, at: offset, effectiveRange: nil) as? URL)?.absoluteString
        }
        XCTAssertEqual(destinations, ["https://example.org", "Trip.md", "/Map.png", "/Map.png"], text.string)
    }

    func testFailedScanIsNotAMissingFile() async throws {
        let (root, context) = try fixture()
        try FileManager.default.removeItem(at: root)
        XCTAssertFalse(context.attachmentIndex().isComplete)
        let link = try XCTUnwrap(WikiLink.matches("![[Map.png]]").first)
        let display = await WikiImages(context).display(link.href)
        XCTAssertEqual(display?.status, "File unavailable")
    }

    private func fixture() throws -> (URL, WikiLibrary) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let library = LibraryRecord(displayName: "Travel", rootPath: root.path, exclusions: ["Excluded"], rootIdentity: LibraryRootIdentity.capture(at: root))
        return (root, WikiLibrary(library: library, source: DocumentID(libraryID: library.id, relativePath: "Start.md")))
    }
}
