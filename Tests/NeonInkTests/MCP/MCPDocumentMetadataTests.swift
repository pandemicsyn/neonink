import Darwin
import Foundation
@testable import NeonInkCore
import NeonInkLinks
@testable import NeonInkMCP
import XCTest

final class MCPDocumentMetadataTests: XCTestCase {
    private struct Fixture {
        let base: URL
        let library: LibraryRecord
        let state: URL
        var root: URL { library.rootURL }
        var handler: MCPLiveToolHandler { MCPLiveToolHandler(stateURL: state) }

        init() throws {
            base = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
            let folder = base.appendingPathComponent("Research", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            library = LibraryRecord(displayName: "Research", rootPath: folder.path, rootIdentity: LibraryRootIdentity.capture(at: folder))
            state = base.appendingPathComponent("state.json")
            try PersistenceStore(fileURL: state).save(AppStateSnapshot(libraries: [library]))
            try MCPAccessStore(stateURL: state).setAccessLevel(.readOnly, for: library.id)
        }

        func cleanup() { try? FileManager.default.removeItem(at: base) }
    }

    func testSavedMarkdownFieldsComeFromOneRevisionAndRoundTripAsANoteLink() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let name = "Tea + 雨 (#2).md"
        let url = fixture.root.appendingPathComponent(name)
        let request = MCPGetMetadataRequest(libraryID: fixture.library.id, path: name)
        let bytes = Data("""
        ---
        tags: [garden/tea, Weather]
        aliases: [Afternoons, 茶]
        other: private-key-not-requested
        ---
        # Rainy **day**

        Only in the body. #weather #indoors `#ignore`
        """.utf8)
        try bytes.write(to: url)
        let response = try await fixture.handler.getMetadata(request)
        XCTAssertEqual(response.availability, .local)
        XCTAssertEqual(response.format, .markdown)
        XCTAssertEqual(response.title, "Rainy day")
        XCTAssertEqual(response.tags, ["garden/tea", "Weather", "indoors"])
        XCTAssertEqual(response.aliases, ["Afternoons", "茶"])
        XCTAssertEqual(response.revision, DocumentRevisionHasher.sha256Hex(data: bytes))
        XCTAssertNotNil(response.modifiedAt)
        XCTAssertEqual(response.sizeBytes, bytes.count)
        XCTAssertFalse(response.truncated)
        let link = try XCTUnwrap(response.noteURL.flatMap(NoteLink.init))
        XCTAssertEqual(link, NoteLink(library: fixture.library.id, path: name, heading: nil))
        let encoded = try JSONEncoder().encode(response)
        XCTAssertEqual(try JSONDecoder().decode(MCPGetMetadataResponse.self, from: encoded), response)
        let json = String(decoding: encoded, as: UTF8.self)
        for text in ["private-key-not-requested", "Only in the body", fixture.base.lastPathComponent, "favorite"] {
            XCTAssertFalse(json.contains(text))
        }
        let replacement = Data("# Today\n\n#sunny".utf8)
        try replacement.write(to: url, options: .atomic)
        let updated = try await fixture.handler.getMetadata(request)
        XCTAssertEqual(updated.revision, DocumentRevisionHasher.sha256Hex(data: replacement))
        XCTAssertEqual(updated.tags, ["sunny"])
        XCTAssertEqual(updated.aliases, [])
        XCTAssertEqual(updated.title, "Today")
    }

    func testHTMLHasNoMarkdownLinkOrTagsAndMetadataRespectsContentLimits() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let path = "Example.html"
        let url = fixture.root.appendingPathComponent(path)
        let request = MCPGetMetadataRequest(libraryID: fixture.library.id, path: path)
        try Data("<html><head><title>Simple</title></head><body>#unrelated</body></html>".utf8).write(to: url)
        let metadata = try await fixture.handler.getMetadata(request)
        XCTAssertEqual(metadata.format, .html)
        XCTAssertNil(metadata.noteURL)
        XCTAssertEqual(metadata.title, "Simple")
        XCTAssertEqual(metadata.tags, [])
        XCTAssertEqual(metadata.aliases, [])
        try Data(repeating: 65, count: 1025).write(to: url)
        let limited = MCPLiveToolHandler(stateURL: fixture.state, limits: .init(maxContentBytes: 1024))
        do {
            _ = try await limited.getMetadata(request)
            XCTFail("Metadata must honor the content limit")
        } catch let error as MCPToolExecutionError {
            XCTAssertEqual(error.code, .payloadTooLarge)
        }
        try Data([0xFF, 0xFF]).write(to: url)
        do {
            _ = try await fixture.handler.getMetadata(request)
            XCTFail("Invalid UTF-8 must not be replaced silently")
        } catch let error as MCPToolExecutionError {
            XCTAssertEqual(error.code, .invalidArguments)
        }
    }

    func testBoundedTitlesTagsAndAliasesSignalTruncation() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let names = (0..<65).map { "name-\($0)" }.joined(separator: ", ")
        let tags = (0..<257).map { "#tag-\($0)" }.joined(separator: " ")
        let heading = String(repeating: "雨", count: 350)
        let bytes = Data("---\naliases: [\(names)]\n---\n# \(heading)\n\n\(tags)".utf8)
        try bytes.write(to: fixture.root.appendingPathComponent("Tags.md"))
        let response = try await fixture.handler.getMetadata(.init(libraryID: fixture.library.id, path: "Tags.md"))
        XCTAssertTrue(response.truncated)
        XCTAssertEqual(response.aliases?.count, 64)
        XCTAssertEqual(response.tags?.count, 256)
        XCTAssertEqual(response.title, String(heading.prefix(341)))

        // Each limit must set the flag by itself, and none may set it at the exact boundary.
        func metadata(title: String = "Tea", tags: Int = 1, aliases: Int = 1) async throws -> MCPGetMetadataResponse {
            let names = (0..<aliases).map { "name-\($0)" }.joined(separator: ", ")
            let tagText = (0..<tags).map { "#tag-\($0)" }.joined(separator: " ")
            try Data("---\naliases: [\(names)]\n---\n# \(title)\n\n\(tagText)".utf8)
                .write(to: fixture.root.appendingPathComponent("Tags.md"))
            return try await fixture.handler.getMetadata(.init(libraryID: fixture.library.id, path: "Tags.md"))
        }
        let fullTitle = String(repeating: "雨", count: 341) + "a"
        XCTAssertEqual(fullTitle.utf8.count, 1024)
        let atLimits = try await metadata(title: fullTitle, tags: 256, aliases: 64)
        XCTAssertFalse(atLimits.truncated)
        XCTAssertEqual(atLimits.title, fullTitle)
        XCTAssertEqual(atLimits.tags?.count, 256)
        XCTAssertEqual(atLimits.aliases?.count, 64)
        let longTitle = try await metadata(title: fullTitle + "b")
        XCTAssertTrue(longTitle.truncated)
        let manyTags = try await metadata(tags: 257)
        XCTAssertTrue(manyTags.truncated)
        let manyAliases = try await metadata(aliases: 65)
        XCTAssertTrue(manyAliases.truncated)
    }

    func testMetadataRejectsExcludedSymlinkedAndUnsupportedPathsAndMidReadRevocation() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let id = fixture.library.id
        let state = fixture.state
        try FileManager.default.createDirectory(at: fixture.root.appendingPathComponent("vendor"), withIntermediateDirectories: true)
        let bytes = Data("# Never returned".utf8)
        try bytes.write(to: fixture.root.appendingPathComponent("vendor/Hidden.md"))
        try bytes.write(to: fixture.base.appendingPathComponent("Outside.md"))
        try bytes.write(to: fixture.root.appendingPathComponent("Real.md"))
        try bytes.write(to: fixture.root.appendingPathComponent("Movie.mov"))
        try FileManager.default.createSymbolicLink(at: fixture.root.appendingPathComponent("Link.md"), withDestinationURL: fixture.base.appendingPathComponent("Outside.md"))
        let invalid: [(String, MCPToolErrorCode)] = [
            ("vendor/Hidden.md", .invalidPath), ("../Outside.md", .invalidPath),
            ("Link.md", .invalidPath), ("Movie.mov", .unsupportedFormat)
        ]
        for (path, expected) in invalid {
            do {
                _ = try await fixture.handler.getMetadata(.init(libraryID: id, path: path))
                XCTFail("Accepted an invalid document path")
            } catch let error as MCPToolExecutionError {
                XCTAssertEqual(error.code, expected, path)
                XCTAssertNil(error.currentRevision)
            }
        }
        var handler = fixture.handler
        handler.beforeReadReauthorizationForTesting = {
            try MCPAccessStore(stateURL: state).setAccessLevel(.off, for: id)
        }
        do {
            _ = try await handler.getMetadata(.init(libraryID: id, path: "Real.md"))
            XCTFail("The read grant was revoked")
        } catch let error as MCPToolExecutionError {
            XCTAssertEqual(error.code, .accessDenied)
            XCTAssertNil(error.currentRevision)
            XCTAssertFalse(error.message.contains("Real.md"))
        }
    }

    func testFinderHiddenFilesAndAncestorsStayOutOfDiscoveryReadsAndWrites() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let id = fixture.library.id
        try MCPAccessStore(stateURL: fixture.state).setAccessLevel(.readWrite, for: id)
        let handler = fixture.handler
        let root = fixture.root
        let archive = root.appendingPathComponent("Archive")
        try FileManager.default.createDirectory(at: archive, withIntermediateDirectories: true)
        try Data("# Plan".utf8).write(to: root.appendingPathComponent("Plan.md"))
        try Data("[[Plan]]".utf8).write(to: root.appendingPathComponent("Today.md"))
        let secret = Data("# Private\n\n[[Plan]] #private".utf8)
        let paths = ["Hidden.md", "Archive/Plan.md"]
        for path in paths { try secret.write(to: root.appendingPathComponent(path)) }
        for url in [archive, root.appendingPathComponent("Hidden.md")] {
            XCTAssertEqual(chflags(url.path, UInt32(UF_HIDDEN)), 0)
        }

        let page = try await handler.listDocuments(.init(libraryID: id))
        XCTAssertEqual(page.documents.map(\.path), ["Plan.md", "Today.md"])
        let links = try await handler.getBacklinks(.init(libraryID: id, path: "Plan.md"))
        XCTAssertEqual(links.backlinks.map(\.sourcePath), ["Today.md"])
        XCTAssertFalse(links.incomplete)

        func denied(_ call: () async throws -> some Any, line: UInt = #line) async throws {
            do {
                _ = try await call()
                XCTFail("Finder-hidden content was accessible", line: line)
            } catch let error as MCPToolExecutionError {
                XCTAssertEqual(error.code, .invalidPath, line: line)
                XCTAssertNil(error.currentRevision, line: line)
            }
        }
        for path in paths {
            try await denied { try await handler.getMetadata(.init(libraryID: id, path: path)) }
            try await denied { try await handler.readDocument(.init(libraryID: id, path: path)) }
            try await denied { try await handler.getBacklinks(.init(libraryID: id, path: path)) }
            try await denied { try await handler.getComments(.init(libraryID: id, path: path)) }
            let revision = DocumentRevisionHasher.sha256Hex(data: secret)
            try await denied {
                try await handler.replyToComment(.init(libraryID: id, path: path, expectedRevision: revision,
                                                       threadID: UUID(), body: "Test"))
            }
            try await denied {
                try await handler.requestReview(.init(libraryID: id, path: path, expectedRevision: revision))
            }
            try await denied { try await handler.createDocument(.init(libraryID: id, path: path, content: "Test")) }
            try await denied {
                try await handler.updateSection(.init(libraryID: id, path: path,
                                                      sectionID: try sampleSectionID(), content: "Test", preview: false))
            }
            XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(path)), secret)
        }
        try await denied { try await handler.createDocument(.init(libraryID: id, path: "Archive/New.md", content: "Test", preview: false)) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: archive.appendingPathComponent("New.md").path))
    }
}
