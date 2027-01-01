import AppKit
@testable import NeonInkCore
@testable import NeonInkRendering
import XCTest

@MainActor
final class CloudAttachmentTests: XCTestCase {
    func testNoteEmbedsKeepTheirLinksWithoutTrackingMedia() async throws {
        let (root, context) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        for source in ["![[Plan.md]]", "![[Map.png]]", "![](Missing.png)"] {
            try Data(source.utf8).write(to: root.appendingPathComponent(context.source.relativePath))
            let loaded = try DocumentLoader.load(documentID: context.source, in: context.library)
            let rendered = await MarkdownDocumentRenderer.render(document: try XCTUnwrap(loaded.parsedDocument), outline: [],
                                                                 snapshot: AppearancePreferences.default.snapshot(for: .light), contentWidth: 640, images: WikiImages(context))
            XCTAssertEqual(rendered.hasEmbeddedFiles, source != "![[Plan.md]]")
            if source == "![[Plan.md]]" {
                let url = try XCTUnwrap(rendered.attributedString.attribute(.link, at: 0, effectiveRange: nil) as? URL)
                XCTAssertEqual(WikiLink.decode(url.absoluteString)?.path, "Plan.md")
            }
        }
    }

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
            case "Locked.png", "Locked.pdf": .inaccessible
            case "Waiting.png": .downloading
            case "Other.png": .unavailable
            default: .cloudOnly
            }
            return ICloudMetadata(isUbiquitous: status == .cloudOnly || status == .downloading, availability: status)
        }, startDownload: { _ in XCTFail("Rendering should never request data") })
        let lines = ["![[Blue hour.png]]", "![View](Blue%20hour.png)", "![[Guide.pdf]]", "![Trail](Trail.png)"]
        let source = (lines + ["![[Missing.png]]", "![[Locked.png]]", "![[Locked.pdf]]", "![[Waiting.png]]", "![[Other.png]]"]).joined(separator: "\n\n")
        try Data(source.utf8).write(to: root.appendingPathComponent("Start.md"))
        for name in ["Blue hour.png", "Guide.pdf", ".Trail.png.icloud", "Locked.png", "Locked.pdf", "Waiting.png", "Other.png"] {
            try Data("not local".utf8).write(to: root.appendingPathComponent(name))
        }
        let loaded = try DocumentLoader.load(documentID: context.source, in: context.library)
        let document = try XCTUnwrap(loaded.parsedDocument)
        try await ICloudDrive.$current.withValue(drive) {
            XCTAssertNil(context.file("Blue hour.png", readLimit: 100))
            let images = WikiImages(context)
            let rendered = await MarkdownDocumentRenderer.render(document: document, outline: [], snapshot: AppearancePreferences.default.snapshot(for: .light), contentWidth: 640, images: images)
            let text = rendered.attributedString
            for status in ["File not found", "Can’t open image", "Can’t open file", "Downloading…", "File unavailable"] {
                XCTAssertTrue(text.string.contains(status), text.string)
            }
            XCTAssertFalse(text.string.contains("Access denied"), text.string)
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

    func testPartialScanPreservesAvailableAttachmentsAndChoices() async throws {
        let (root, context) = try fixture()
        let denied = root.appendingPathComponent("Unavailable")
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: denied.path)
            try? FileManager.default.removeItem(at: root)
        }
        for folder in ["A", "Unavailable", "Z", "Excluded"] {
            let directory = root.appendingPathComponent(folder)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data().write(to: directory.appendingPathComponent("Guide.pdf"))
        }
        try Data().write(to: root.appendingPathComponent("Z/Map.png"))
        try Data().write(to: denied.appendingPathComponent("Secret.png"))
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: denied.path)
        guard !FileManager.default.isReadableFile(atPath: denied.path) else { throw XCTSkip("Fixture is readable despite mode 000") }
        let map = try XCTUnwrap(WikiLink.matches("![[Map.png]]").first)
        let guide = try XCTUnwrap(WikiLink.matches("![[Guide.pdf]]").first)
        let secret = try XCTUnwrap(WikiLink.matches("![[Secret.png]]").first)
        let note = root.appendingPathComponent("Start.md")
        try Data("![](Unavailable/Secret.png)".utf8).write(to: note)
        let loaded = try DocumentLoader.load(documentID: context.source, in: context.library)
        let rendered = await MarkdownDocumentRenderer.render(document: try XCTUnwrap(loaded.parsedDocument), outline: [], snapshot: AppearancePreferences.default.snapshot(for: .light), contentWidth: 640, images: WikiImages(context))
        XCTAssertTrue(rendered.attributedString.string.contains("Can’t open image"), rendered.attributedString.string)
        let index = context.attachmentIndex()
        XCTAssertFalse(index.isComplete)
        XCTAssertEqual(index.targets(map, from: "Start.md"), ["Z/Map.png"])
        XCTAssertEqual(index.targets(guide, from: "Start.md"), ["A/Guide.pdf", "Z/Guide.pdf"])
        XCTAssertEqual(context.attachmentIndex(matching: map).targets(map, from: "Start.md"), ["Z/Map.png"])
        XCTAssertTrue(index.targets(secret, from: "Start.md").isEmpty)
        let drive = ICloudDrive(metadata: { _ in ICloudMetadata(isUbiquitous: true, availability: .cloudOnly) },
                                startDownload: { _ in XCTFail("Passive resolution must not download") })
        let images = WikiImages(context, drive: drive)
        let available = await images.display(map.href)
        let ambiguous = await images.display(guide.href)
        let unavailable = await images.display(secret.href)
        XCTAssertEqual(available?.status, "Download")
        XCTAssertEqual(ambiguous?.status, "Choose a file")
        XCTAssertEqual(unavailable?.status, "File unavailable")
    }

    func testVideoRequiresAnUnambiguousLocalMP4() async throws {
        let (root, context) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        for folder in ["A", "B"] {
            let dir = root.appendingPathComponent(folder)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data().write(to: dir.appendingPathComponent("Clip.mp4"))
        }
        let images = WikiImages(context)
        let wiki = try XCTUnwrap(WikiLink.matches("![[Clip.mp4]]").first)
        let ambiguous = await images.display(wiki.href)
        XCTAssertEqual(ambiguous?.status, "Choose a file")
        XCTAssertNil(ambiguous?.videoPath)
        let drive = ICloudDrive(metadata: { _ in ICloudMetadata(isUbiquitous: true, availability: .cloudOnly) },
                                startDownload: { _ in XCTFail("Rendering a video must not download it") })
        let cloud = await WikiImages(context, drive: drive).display(MarkdownAttachment.href(for: "A/Clip.mp4"))
        XCTAssertEqual(cloud?.status, "Download")
        XCTAssertNil(cloud?.videoPath)
        for name in ["Clip.mov", "Clip.m4v"] {
            try Data().write(to: root.appendingPathComponent(name))
            let display = await images.display(MarkdownAttachment.href(for: name))
            XCTAssertNil(display?.videoPath)
            let link = try XCTUnwrap(WikiLink.matches("![[\(name)]]").first)
            let embedded = await WikiImages(context).display(link.href)
            XCTAssertNil(embedded?.videoPath)
        }
    }

    func testMarkdownImageSyntaxDecodesOnlyFilesThatMayBeImages() async throws {
        let (root, context) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let image = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 4, pixelsHigh: 2, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let bytes = try XCTUnwrap(image.representation(using: .png, properties: [:]))
        // Valid image bytes would decode if the renderer treated these files as images. This can't show whether it read them.
        for name in ["Hook.stl", "Clip.mp4", "Archive.zip", "Guide.pdf", "Sky", "Sky.PNG", "Sky.unknownformat"] {
            try bytes.write(to: root.appendingPathComponent(name))
        }
        let images = WikiImages(context)
        for name in ["Hook.stl", "Clip.mp4", "Archive.zip", "Guide.pdf"] {
            let display = await images.display(MarkdownAttachment.href(for: name))
            XCTAssertEqual(display?.label, name)
            XCTAssertNil(display?.image, name)
        }
        for name in ["Sky", "Sky.PNG", "Sky.unknownformat"] {
            let display = await images.display(MarkdownAttachment.href(for: name))
            XCTAssertNotNil(display?.image, name)
        }
        for name in ["Photo.heic", "Scan.tiff", "Raw.cr2", "Drawing.svg"] {
            XCTAssertTrue(WikiImages.mayBeImage(name), name)
        }

        try Data("![Hook](Hook.stl)".utf8).write(to: root.appendingPathComponent("Start.md"))
        let loaded = try DocumentLoader.load(documentID: context.source, in: context.library)
        let rendered = await MarkdownDocumentRenderer.render(document: try XCTUnwrap(loaded.parsedDocument), outline: [], snapshot: AppearancePreferences.default.snapshot(for: .light), contentWidth: 640, images: images)
        let text = rendered.attributedString
        XCTAssertEqual(text.string.trimmingCharacters(in: .whitespacesAndNewlines), "Hook")
        XCTAssertEqual((text.attribute(.link, at: 0, effectiveRange: nil) as? URL)?.absoluteString, "/Hook.stl")
    }

    func testMarkdownImagesRespectVolumeSpellingAndExtensionlessTargets() async throws {
        let (root, context) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let image = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 4, pixelsHigh: 2, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let bytes = try XCTUnwrap(image.representation(using: .png, properties: [:]))
        for folder in ["Images", "Excluded", ".hidden"] {
            let directory = root.appendingPathComponent(folder)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try bytes.write(to: directory.appendingPathComponent("foo.png"))
        }
        try bytes.write(to: root.appendingPathComponent("Sky"))
        try Data().write(to: root.appendingPathComponent("Sky.md"))
        try FileManager.default.createSymbolicLink(atPath: root.appendingPathComponent("Alias").path, withDestinationPath: "Images")
        let variant = "images/Foo.PNG"
        let insensitive = FileManager.default.fileExists(atPath: root.appendingPathComponent(variant).path)
        let paths = [variant, "Sky", "Alias/foo.png", ".hidden/foo.png", "EXCLUDED/foo.png"]
        let source = paths.map { "![](\($0))" }.joined(separator: "\n\n")
        try Data(source.utf8).write(to: root.appendingPathComponent("Start.md"))
        let loaded = try DocumentLoader.load(documentID: context.source, in: context.library)
        let document = try XCTUnwrap(loaded.parsedDocument)
        let images = WikiImages(context)
        let rendered = await MarkdownDocumentRenderer.render(document: document, outline: [], snapshot: AppearancePreferences.default.snapshot(for: .light), contentWidth: 640, images: images)
        let text = rendered.attributedString
        XCTAssertEqual(text.string.filter { $0 == "\u{fffc}" }.count, insensitive ? 2 : 1, text.string)
        XCTAssertEqual(context.file(variant)?.url.lastPathComponent, insensitive ? "foo.png" : nil)
        XCTAssertNil(MarkdownAttachment.path("Sky", from: "Start.md"))
        let directory = await images.display("Images")
        XCTAssertEqual(directory?.status, "File unavailable")
        let cloud = WikiImages(context, drive: ICloudDrive(metadata: { _ in
            ICloudMetadata(isUbiquitous: true, availability: .cloudOnly)
        }, startDownload: { _ in XCTFail("Rendering must not download") }))
        for raw in insensitive ? [variant, "Sky"] : ["Sky"] {
            let remote = await cloud.display(raw)
            let action = try XCTUnwrap(remote?.href)
            XCTAssertEqual(AttachmentAction.target(action, from: context.source), raw == "Sky" ? raw : "Images/foo.png")
        }
        for path in paths {
            let display = await images.display(path)
            let expected = path == "Sky" || (path == variant && insensitive)
            XCTAssertEqual(display?.image != nil, expected, path)
            if expected {
                let href = try XCTUnwrap(display?.href)
                XCTAssertEqual(MarkdownAttachment.path(href, from: "Start.md"), path == "Sky" ? path : "Images/foo.png")
            }
        }
    }

    private func fixture() throws -> (URL, WikiLibrary) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let library = LibraryRecord(displayName: "Travel", rootPath: root.path, exclusions: ["Excluded"], rootIdentity: LibraryRootIdentity.capture(at: root))
        return (root, WikiLibrary(library: library, source: DocumentID(libraryID: library.id, relativePath: "Start.md")))
    }
}
