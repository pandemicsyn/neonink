import Darwin
import Foundation
@testable import NeonInkCore
import XCTest

final class ICloudLocalAccessTests: XCTestCase {
    private struct Fixture {
        let base: URL
        let library: LibraryRecord
        let state: URL
        let bytes = Data("Cloud text [Local](Local.md)".utf8)
        var root: URL { library.rootURL }

        init() throws {
            base = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString, isDirectory: true)
            let directory = base.appendingPathComponent("Library", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            library = LibraryRecord(displayName: "Notes", rootPath: directory.path, rootIdentity: LibraryRootIdentity.capture(at: directory))
            state = base.appendingPathComponent("state.json")
            try bytes.write(to: directory.appendingPathComponent("Cloud.md"))
            try Data("Local text".utf8).write(to: directory.appendingPathComponent("Local.md"))
        }

        func remove() { try? FileManager.default.removeItem(at: base) }
    }

    private func provider(_ names: Set<String>, availability: ICloudAvailability = .cloudOnly) -> ICloudDrive {
        ICloudDrive(metadata: { url in
            if names.contains(url.lastPathComponent) {
                return ICloudMetadata(isUbiquitous: true, availability: availability)
            }
            return ICloudMetadata(isUbiquitous: false, availability: .local)
        }, startDownload: { _ in XCTFail("Passive access requested a download") })
    }

    func testAgentCanListNamesButCannotReadHashSearchOrLinkThroughCloudOnlyContent() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let library = fixture.library
        let id = DocumentID(libraryID: library.id, relativePath: "Cloud.md")
        for availability in [ICloudAvailability.cloudOnly, .downloading, .unavailable] {
            try ICloudDrive.$current.withValue(provider(["Cloud.md"], availability: availability)) {
                XCTAssertEqual(try MCPReadService.listDocuments(in: library, includeRevisions: false).documents.map(\.path), ["Cloud.md", "Local.md"])
                XCTAssertEqual(try MCPReadService.listDocuments(in: library).documents.map(\.path), ["Local.md"])
                XCTAssertThrowsError(try MCPReadService.read(library: library, path: id.relativePath)) {
                    XCTAssertEqual($0 as? MCPReadError, .unreadableDocument(path: id.relativePath))
                }
                XCTAssertEqual(try MCPReadService.search(query: "text", in: [library]).hits.map(\.path), ["Local.md"])
                XCTAssertTrue(try MCPReadService.backlinks(library: library, path: "Local.md").backlinks.isEmpty)
                XCTAssertThrowsError(try DocumentLoader.load(documentID: id, in: library))
            }
        }
        XCTAssertEqual(try MCPReadService.read(library: library, path: id.relativePath), fixture.bytes)
        XCTAssertEqual(try MCPReadService.backlinks(library: library, path: "Local.md").backlinks.map(\.path), ["Cloud.md"])
    }

    func testFeedbackRechecksLocalAvailabilityDespiteAgentGrant() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try PersistenceStore(fileURL: fixture.state).save(AppStateSnapshot(libraries: [fixture.library]))
        let store = MCPAccessStore(stateURL: fixture.state)
        try store.setAccessLevel(.readWrite, for: fixture.library.id)
        let service = MCPFeedbackService(accessStore: store, commentStore: SharedCommentStore(stateURL: fixture.state))
        let request = MCPGetCommentsRequest(libraryID: fixture.library.id, path: "Cloud.md")
        _ = try await service.getComments(request)
        do {
            _ = try await ICloudDrive.$current.withValue(provider(["Cloud.md"])) { try await service.getComments(request) }
            XCTFail("A grant should not cause an evicted file to be read")
        } catch let error as MCPFeedbackError {
            XCTAssertEqual(error, .documentUnreadable)
        }
        _ = try await service.getComments(request)
    }

    func testEvictionAfterListingBlocksAgentPreviewWriteAndCopyWithoutSideEffects() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let library = fixture.library
        let revision = try MCPReadService.readRaw(library: library, path: "Cloud.md").revision
        let copy = try LibraryItemPlan(library: library, source: "Cloud.md", action: .copy, destination: "Copy.md")
        try ICloudDrive.$current.withValue(provider(["Cloud.md"])) {
            for preview in [true, false] {
                XCTAssertThrowsError(try MCPWriteService.apply(
                    library: library, path: "Cloud.md", expectedRevision: revision, content: "Changed",
                    sectionID: nil, preview: preview, stateURL: fixture.state,
                    resolveSection: { _, _ in 0..<0 }, reauthorize: { library }
                ))
            }
            XCTAssertThrowsError(try copy.execute(stateURL: fixture.state)) { error in
                guard case ItemOperationError.notDownloaded("Cloud.md") = error else { return XCTFail("Unexpected error: \(error)") }
            }
        }
        XCTAssertEqual(try Data(contentsOf: fixture.root.appendingPathComponent("Cloud.md")), fixture.bytes)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.root.path).sorted(), ["Cloud.md", "Local.md"])
    }

    func testFolderCopyChecksEveryAttachmentBeforeStaging() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let folder = fixture.root.appendingPathComponent("Trip", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        for name in ["A.md", "Z.png"] { try Data("sample".utf8).write(to: folder.appendingPathComponent(name)) }
        let copy = try LibraryItemPlan(library: fixture.library, source: "Trip", action: .copy, destination: "Duplicate")
        try ICloudDrive.$current.withValue(provider(["Z.png"])) {
            XCTAssertThrowsError(try copy.execute(stateURL: fixture.state)) { error in
                guard case ItemOperationError.notDownloaded("Z.png") = error else { return XCTFail("Unexpected error: \(error)") }
            }
        }
        try ICloudDrive.$current.withValue(provider(["Z.png"], availability: .inaccessible)) {
            XCTAssertThrowsError(try copy.execute(stateURL: fixture.state)) { error in
                guard case ItemOperationError.copyUnavailable("Z.png") = error else { return XCTFail("Unexpected error: \(error)") }
            }
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.root.path).sorted(), ["Cloud.md", "Local.md", "Trip"])
    }

    func testLegacyPlaceholderReservesNameForNotesFoldersCopiesAndMoves() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let library = fixture.library
        let placeholder = fixture.root.appendingPathComponent(".Trip.md.icloud")
        try Data().write(to: placeholder)
        try ICloudDrive.$current.withValue(provider([".Trip.md.icloud"])) {
            XCTAssertTrue(try LibraryCreation.existingNames(in: "", library: library).names.contains("trip.md"))
            for kind in [LibraryCreation.note, .folder] {
                XCTAssertThrowsError(try kind.create(name: "Trip.md", in: "", library: library, stateURL: fixture.state, reauthorize: { library }))
            }
            for action in [LibraryItemPlan.Action.copy, .move] {
                XCTAssertThrowsError(try LibraryItemPlan(library: library, source: "Local.md", action: action, destination: "Trip.md"))
            }
            XCTAssertThrowsError(try MCPWriteService.apply(
                library: library, path: "Trip.md/Entry.md", expectedRevision: nil, content: "New note",
                sectionID: nil, preview: false, stateURL: fixture.state,
                resolveSection: { _, _ in 0..<0 }, reauthorize: { library }
            ))
            XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("Trip.md").path))
        }
        // The syntax alone never reserves a name on a local volume.
        XCTAssertFalse(try LibraryCreation.existingNames(in: "", library: library).names.contains("trip.md"))
        XCTAssertEqual(try LibraryCreation.note.create(name: "Trip", in: "", library: library, stateURL: fixture.state, reauthorize: { library }), "Trip.md")
        XCTAssertEqual(try Data(contentsOf: placeholder), Data())
    }
}
