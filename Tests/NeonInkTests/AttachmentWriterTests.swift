import AppKit
import ImageIO
@testable import NeonInkCore
@testable import NeonInkRendering
import UniformTypeIdentifiers
import XCTest

/// Thrown only by a hook that has already seen the first attachment published.
private struct SecondCopyFailure: Error {}

@MainActor
final class AttachmentWriterTests: XCTestCase {
    private struct Fixture {
        let base = URL(fileURLWithPath: "/private/tmp", isDirectory: true).appendingPathComponent(UUID().uuidString)
        let context: WikiLibrary
        let writer: AttachmentWriter
        var root: URL { base.appendingPathComponent("Library") }
        var note: URL { root.appendingPathComponent(context.source.relativePath) }
        var folder: URL { root.appendingPathComponent("Notes/attachments") }

        init(exclusions: [String] = ["Private"]) throws {
            let root = base.appendingPathComponent("Library")
            try FileManager.default.createDirectory(at: root.appendingPathComponent("Notes"), withIntermediateDirectories: true)
            try Data().write(to: root.appendingPathComponent("Notes/Test.md"))
            let library = LibraryRecord(displayName: "Library", rootPath: root.path, exclusions: exclusions, rootIdentity: LibraryRootIdentity.capture(at: root))
            context = WikiLibrary(library: library, source: DocumentID(libraryID: library.id, relativePath: "Notes/Test.md"))
            writer = AttachmentWriter(context: context, stateURL: base.appendingPathComponent("state.json"))
        }

        func write(_ inputs: [AttachmentInput], hooks: DocumentWriteHooks = .none, limits: AttachmentLimits = .standard) throws -> AttachmentResult {
            try writer.write(inputs, hooks: hooks, limits: limits) { [library = context.library] in library }
        }

        func remove() { try? FileManager.default.removeItem(at: base) }
    }

    private func bitmap(_ format: NSBitmapImageRep.FileType) throws -> Data {
        let image = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 4, pixelsHigh: 2, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        return try XCTUnwrap(image.representation(using: format, properties: [:]))
    }

    func testContendedLibraryLockLeavesNoAttachmentFolderAndAllowsRetry() throws {
        let f = try Fixture()
        defer { f.remove() }
        let image = f.base.appendingPathComponent("Photo.png")
        let bytes = try bitmap(.png)
        try bytes.write(to: image)
        let identity = try XCTUnwrap(f.context.library.rootIdentity?.filesystemIdentity)
        let state = f.base.appendingPathComponent("state.json")
        var limits = AttachmentLimits.standard
        limits.lockTimeout = 0
        do {
            let lock = try LibraryMutationLock.acquire(root: identity, stateURL: state, exclusive: false, timeout: 0)
            defer { close(lock) }
            XCTAssertThrowsError(try f.write([.file(image)], limits: limits)) {
                XCTAssertEqual($0 as? DocumentWriteError, .lockTimeout(path: "library"))
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: f.folder.path))
            XCTAssertEqual(try Data(contentsOf: f.note), Data())
            XCTAssertEqual(try Data(contentsOf: image), bytes)
        }
        let retry = try f.write([.file(image)], limits: limits)
        XCTAssertEqual(retry.copies, ["Notes/attachments/Photo.png"])
        XCTAssertEqual(try Data(contentsOf: f.folder.appendingPathComponent("Photo.png")), bytes)
    }

    func testSpecialCharactersThroughReaderLiveAndSTL() async throws {
        let f = try Fixture()
        defer { f.remove() }
        let stem = "Résumé [1] (v2) #?%20 星"
        let image = f.base.appendingPathComponent(stem + ".png")
        let model = f.root.appendingPathComponent(stem + ".stl")
        let bytes = try bitmap(.png)
        try bytes.write(to: image)
        try Data("solid part".utf8).write(to: model)
        let result = try f.write([.file(image), .file(model)])
        XCTAssertEqual(result.copies, ["Notes/attachments/" + image.lastPathComponent])
        XCTAssertEqual(try Data(contentsOf: image), bytes)
        XCTAssertEqual(try Data(contentsOf: f.folder.appendingPathComponent(image.lastPathComponent)), bytes)
        let lines = result.markdown.components(separatedBy: "\n")
        XCTAssertEqual(lines.count, 2)
        let path = try XCTUnwrap(LivePreviewMedia.extractImageSource(from: lines[0]))
        XCTAssertTrue(path.contains("%23%3F%2520"))
        let thumbnail = await LivePreviewMedia.loadThumbnail(path: path, document: f.note, libraryRoot: f.root)
        XCTAssertNotNil(thumbnail)
        let reference = try XCTUnwrap(lines.last?.components(separatedBy: "](").last?.dropLast()).description
        XCTAssertTrue(lines.last?.hasPrefix("[") == true)
        XCTAssertTrue(STLMeshLoader.isLocalSTLReference(reference))
        XCTAssertEqual(try STLMeshLoader.resolveRelativePath(reference: reference, relativeToDocumentPath: f.context.source.relativePath), model.lastPathComponent)
        try Data(result.markdown.utf8).write(to: f.note)
        let loaded = try DocumentLoader.load(documentID: f.context.source, in: f.context.library)
        let document = try XCTUnwrap(loaded.parsedDocument)
        let rendered = await MarkdownDocumentRenderer.render(document: document, outline: [], snapshot: AppearancePreferences.default.snapshot(for: .light), contentWidth: 640, images: WikiImages(f.context))
        XCTAssertTrue(rendered.attributedString.string.contains("\u{fffc}"), rendered.attributedString.string)
        XCTAssertFalse(rendered.attributedString.string.contains("File not found"))
    }

    func testReuseAndRacingCreationWithoutClobbering() throws {
        let f = try Fixture()
        defer { f.remove() }
        let source = f.base.appendingPathComponent("Item.png")
        let destination = f.folder.appendingPathComponent("Item.png")
        let original = Data([0, 1, 255])
        try original.write(to: source)
        let other = Data([1, 2, 3])
        let raced = try f.write([.file(source)], hooks: DocumentWriteHooks(beforeAtomicRename: {
            do { try other.write(to: destination, options: .withoutOverwriting) } catch CocoaError.fileWriteFileExists {}
        }))
        XCTAssertEqual(raced.copies, ["Notes/attachments/Item 2.png"])
        XCTAssertEqual(try Data(contentsOf: destination), other)
        XCTAssertEqual(try Data(contentsOf: source), original)
        let again = try f.write([.file(source)])
        XCTAssertTrue(again.copies.isEmpty)
        XCTAssertEqual(again.markdown, raced.markdown)
        if try f.root.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]).volumeSupportsCaseSensitiveNames == false {
            let lower = f.base.appendingPathComponent("item.png")
            try Data([2]).write(to: lower)
            XCTAssertEqual(try f.write([.file(lower)]).copies, ["Notes/attachments/item 3.png"])
            let inPlace = try f.write([.file(f.folder.appendingPathComponent("ITEM.PNG"))])
            XCTAssertEqual(inPlace.markdown, "![Item](attachments/Item.png)")
        }
    }

    func testSafetyAndPartialBatchRollback() throws {
        let f = try Fixture()
        defer { f.remove() }
        let manager = FileManager.default
        let first = f.base.appendingPathComponent("A.png")
        let second = f.base.appendingPathComponent("B.stl")
        for url in [first, second] { try Data([9]).write(to: url) }
        let copied = f.folder.appendingPathComponent("A.png")
        XCTAssertThrowsError(try f.write([.file(first), .file(second)], hooks: DocumentWriteHooks(afterTempFileWriteBeforeSync: {
            if FileManager.default.fileExists(atPath: copied.path) { throw SecondCopyFailure() }
        }))) { XCTAssertTrue($0 is SecondCopyFailure, "\($0)") }
        XCTAssertFalse(manager.fileExists(atPath: f.folder.path))
        XCTAssertEqual(try Data(contentsOf: first), Data([9]))
        let pdf = f.base.appendingPathComponent("x.pdf")
        try Data("%PDF".utf8).write(to: pdf)
        XCTAssertThrowsError(try f.write([.file(first), .file(pdf)])) {
            XCTAssertEqual($0 as? AttachmentFailure, .unsupported)
        }
        XCTAssertFalse(manager.fileExists(atPath: f.folder.path))
        let link = f.root.appendingPathComponent("linked.png")
        try manager.createSymbolicLink(at: link, withDestinationURL: first)
        XCTAssertThrowsError(try f.write([.file(link)]))
        try manager.createSymbolicLink(at: f.folder, withDestinationURL: f.base)
        XCTAssertThrowsError(try f.write([.file(first)]))
        try manager.removeItem(at: f.folder)
        try manager.createDirectory(at: f.folder, withIntermediateDirectories: true)
        try manager.setAttributes([.posixPermissions: 0o555], ofItemAtPath: f.folder.path)
        XCTAssertThrowsError(try f.write([.file(first)]))
        try manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: f.folder.path)
        try manager.moveItem(at: f.root, to: f.base.appendingPathComponent("Old"))
        try manager.createDirectory(at: f.folder, withIntermediateDirectories: true)
        try Data().write(to: f.note)
        XCTAssertThrowsError(try f.write([.file(first)]))
    }

    func testExcludedSourceAndDestination() throws {
        let f = try Fixture(exclusions: ["Private", "attachments"])
        defer { f.remove() }
        let hidden = f.root.appendingPathComponent("Private/A.png")
        try FileManager.default.createDirectory(at: hidden.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([1]).write(to: hidden)
        XCTAssertThrowsError(try f.write([.file(hidden)]))
        XCTAssertThrowsError(try f.write([.image(bitmap(.png))]))
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.folder.path))
    }

    func testPasteTIFFAsPNGAndRejectCorruptImage() throws {
        let f = try Fixture()
        defer { f.remove() }
        let result = try f.write([.image(bitmap(.tiff))])
        let path = try XCTUnwrap(result.copies.first)
        XCTAssertTrue(path.hasPrefix("Notes/attachments/Pasted image "))
        XCTAssertTrue(path.hasSuffix(".png"))
        XCTAssertTrue(try Data(contentsOf: f.root.appendingPathComponent(path)).starts(with: [137, 80, 78, 71]))
        XCTAssertThrowsError(try f.write([.image(Data([1]))]))
    }

    func testDraftUsesRegisteredParentAndRechecksPermission() throws {
        let f = try Fixture()
        defer { f.remove() }
        let state = f.base.appendingPathComponent("state.json")
        let persistence = PersistenceStore(fileURL: state)
        try persistence.save(AppStateSnapshot(libraries: [f.context.library]))
        let parent = try LibraryCreation.existingNames(in: "Notes", library: f.context.library, probeOnly: true).identity
        let draft = AttachmentWriter(context: f.context, stateURL: state, draftParent: parent)
        try FileManager.default.removeItem(at: f.note)
        XCTAssertThrowsError(try f.writer.insert([.image(bitmap(.png))]))
        XCTAssertEqual(try draft.insert([.image(bitmap(.png))]).copies.count, 1)
        try persistence.save(AppStateSnapshot(libraries: []))
        XCTAssertThrowsError(try draft.insert([.image(bitmap(.png))]))
    }

    func testLateRenameDoesNotPublishAndReplacementSurvivesRollback() throws {
        let f = try Fixture()
        defer { f.remove() }
        let first = f.base.appendingPathComponent("A.stl")
        let second = f.base.appendingPathComponent("B.stl")
        for url in [first, second] { try Data([3]).write(to: url) }
        let note = f.note
        let copied = f.folder.appendingPathComponent("A.stl")
        XCTAssertThrowsError(try f.write([.file(first), .file(second)], hooks: DocumentWriteHooks(beforeAtomicRename: {
            if FileManager.default.fileExists(atPath: copied.path) {
                try Data([4]).write(to: copied, options: .atomic)
                try FileManager.default.moveItem(at: note, to: note.appendingPathExtension("moved"))
            }
        })))
        XCTAssertEqual(try Data(contentsOf: copied), Data([4]))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: f.folder.path), ["A.stl"])
    }

    func testUnicodeEquivalentReferenceAndLegacyPlaceholder() throws {
        let f = try Fixture()
        defer { f.remove() }
        let image = f.root.appendingPathComponent("Café.png")
        try bitmap(.png).write(to: image)
        let decomposed = f.root.appendingPathComponent(image.lastPathComponent.decomposedStringWithCanonicalMapping)
        let result = try f.write([.file(decomposed)])
        XCTAssertTrue(result.copies.isEmpty)
        let href = try XCTUnwrap(LivePreviewMedia.extractImageSource(from: result.markdown))
        XCTAssertEqual(MarkdownAttachment.path(href, from: f.context.source.relativePath, image: true), image.lastPathComponent)
        try Data().write(to: f.root.appendingPathComponent(".Map.png.icloud"))
        let drive = ICloudDrive(metadata: { url in
            let cloud = url.pathExtension == "icloud"
            return ICloudMetadata(isUbiquitous: cloud, availability: cloud ? .cloudOnly : .local)
        }, startDownload: { _ in XCTFail("Unexpected download") })
        try ICloudDrive.$current.withValue(drive) {
            XCTAssertEqual(try f.write([.file(f.root.appendingPathComponent("Map.png"))]).markdown, "![Map](../Map.png)")
        }
    }

    func testCloudOnlyReferencesNeverStartDownloads() throws {
        let f = try Fixture()
        defer { f.remove() }
        let drive = ICloudDrive(metadata: { url in
            let cloud = url.pathExtension == "png"
            return ICloudMetadata(isUbiquitous: cloud, availability: cloud ? .cloudOnly : .local)
        }, startDownload: { _ in XCTFail("Unexpected download") })
        let inside = f.root.appendingPathComponent("Sky.png")
        let outside = f.base.appendingPathComponent("Sky.png")
        for url in [inside, outside] { try Data([1]).write(to: url) }
        try ICloudDrive.$current.withValue(drive) {
            XCTAssertEqual(try f.write([.file(inside)]).markdown, "![Sky](../Sky.png)")
            XCTAssertThrowsError(try f.write([.file(outside)]))
        }
    }

    func testExclusiveLinkFallbackCollisionAndRollback() throws {
        let f = try Fixture()
        defer { f.remove() }
        let source = f.base.appendingPathComponent("A.png")
        try Data([1]).write(to: source)
        let fallback = DocumentWriteHooks(exclusiveRenameError: ENOTSUP)
        XCTAssertEqual(try f.write([.file(source)], hooks: fallback).copies.count, 1)
        XCTAssertTrue(try f.write([.file(source)], hooks: fallback).copies.isEmpty)
        try Data([2]).write(to: source)
        let second = f.folder.appendingPathComponent("A 2.png")
        let failure = DocumentWriteHooks(afterTempFileWriteBeforeSync: {
            if FileManager.default.fileExists(atPath: second.path) { throw SecondCopyFailure() }
        }, exclusiveRenameError: ENOTSUP)
        XCTAssertThrowsError(try f.write([.file(source), .file(source)], hooks: failure)) {
            XCTAssertTrue($0 is SecondCopyFailure, "\($0)")
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: f.folder.path), ["A.png"])
        XCTAssertEqual(try Data(contentsOf: f.folder.appendingPathComponent("A.png")), Data([1]))
        XCTAssertEqual(try f.write([.file(source)], hooks: fallback).copies, ["Notes/attachments/A 2.png"])
        XCTAssertEqual(try Data(contentsOf: second), Data([2]))
    }

    func testLimitsAndEmptyFiles() throws {
        let f = try Fixture()
        defer { f.remove() }
        let image = f.base.appendingPathComponent("A.png")
        let model = f.base.appendingPathComponent("B.stl")
        let local = f.root.appendingPathComponent("C.png")
        for url in [image, model, local] {
            try Data().write(to: url)
            XCTAssertThrowsError(try f.write([.file(url)])) { XCTAssertEqual($0 as? AttachmentFailure, .empty) }
        }
        try Data([1, 2]).write(to: image)
        try Data([1, 2, 3]).write(to: model)
        let inputs: [AttachmentInput] = [.file(image), .file(model)]
        let exact = AttachmentLimits(items: 2, batchBytes: 5, imageBytes: 2, modelBytes: 3)
        XCTAssertEqual(try f.write(inputs, limits: exact).copies.count, 2)
        for key in [\AttachmentLimits.items, \.batchBytes, \.imageBytes, \.modelBytes] {
            var low = exact
            low[keyPath: key] -= 1
            XCTAssertThrowsError(try f.write(inputs, limits: low))
        }
        let png = try bitmap(.png)
        let pasted: [AttachmentInput] = [.image(png)]
        let result = try f.write(pasted, limits: .init(dimension: 4, pixels: 8))
        let size = try Data(contentsOf: f.root.appendingPathComponent(XCTUnwrap(result.copies.first))).count
        XCTAssertNoThrow(try f.write(pasted, limits: .init(imageBytes: size)))
        XCTAssertThrowsError(try f.write(pasted, limits: .init(imageBytes: size - 1)))
        XCTAssertThrowsError(try f.write(pasted, limits: .init(dimension: 3)))
        XCTAssertThrowsError(try f.write(pasted, limits: .init(pixels: 7)))
    }

    func testTIFFOrientationBakedIntoPNG() throws {
        let f = try Fixture()
        defer { f.remove() }
        // Two opaque pixels, red then blue, in a known color space.
        let pixels = Data([255, 0, 0, 255, 0, 0, 255, 255])
        let bitmap = try XCTUnwrap(CGImage(width: 2, height: 1, bitsPerComponent: 8, bitsPerPixel: 32,
                                           bytesPerRow: 8, space: CGColorSpaceCreateDeviceRGB(),
                                           bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                                           provider: XCTUnwrap(CGDataProvider(data: pixels as CFData)), decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        for orientation in [6, 2] {
            let data = NSMutableData()
            let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data, UTType.tiff.identifier as CFString, 1, nil))
            CGImageDestinationAddImage(destination, bitmap, [kCGImagePropertyOrientation: orientation] as CFDictionary)
            XCTAssertTrue(CGImageDestinationFinalize(destination))
            let result = try f.write([.image(data as Data)])
            let output = try NSBitmapImageRep(data: Data(contentsOf: f.root.appendingPathComponent(XCTUnwrap(result.copies.first))))
            let image = try XCTUnwrap(output)
            XCTAssertEqual(image.pixelsWide, orientation == 6 ? 1 : 2)
            XCTAssertEqual(image.pixelsHigh, orientation == 6 ? 2 : 1)
            let first = try XCTUnwrap(image.colorAt(x: 0, y: 0)?.usingColorSpace(.deviceRGB))
            XCTAssertGreaterThan(orientation == 6 ? first.redComponent : first.blueComponent, 0.8)
        }
    }
}
