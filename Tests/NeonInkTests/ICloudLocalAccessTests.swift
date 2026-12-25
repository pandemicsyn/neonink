import Darwin
import Foundation
@testable import NeonInkCore
@testable import NeonInkMCP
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
                let listed = try MCPReadService.listDocuments(in: library).documents
                XCTAssertEqual(listed.map(\.path), availability == .unavailable ? ["Local.md"] : ["Cloud.md", "Local.md"])
                XCTAssertNil(listed.first { $0.path == "Cloud.md" }?.revision)
                XCTAssertNotNil(listed.first { $0.path == "Local.md" }?.revision)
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

    func testLiveAgentListingAndCreateConflictsForCloudOnlyFilesAndLegacyPlaceholders() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let id = fixture.library.id
        try Data().write(to: fixture.root.appendingPathComponent(".Trip.md.icloud"))
        try Data().write(to: fixture.root.appendingPathComponent(".Unrelated.md.icloud"))
        try PersistenceStore(fileURL: fixture.state).save(AppStateSnapshot(libraries: [fixture.library]))
        try MCPAccessStore(stateURL: fixture.state).setAccessLevel(.readWrite, for: id)
        let handler = MCPLiveToolHandler(stateURL: fixture.state)
        try await ICloudDrive.$current.withValue(provider(["Cloud.md", ".Trip.md.icloud"])) {
            for (offset, name) in ["Cloud.md", "Local.md", "Trip.md"].enumerated() {
                let response = try await handler.listDocuments(.init(libraryID: id, limit: 1, offset: offset))
                XCTAssertEqual(response.totalCount, 3)
                XCTAssertEqual(response.truncated, offset < 2)
                XCTAssertEqual(response.documents.map(\.path), [name])
                XCTAssertEqual(response.documents.first?.revision != nil, name == "Local.md")
                XCTAssertEqual(response.documents.first?.availability, name == "Local.md" ? .local : .cloudOnly)
                guard name != "Local.md" else { continue }
                let metadata = try await handler.getMetadata(.init(libraryID: id, path: name))
                XCTAssertEqual(metadata.path, name)
                XCTAssertEqual(metadata.availability, .cloudOnly)
                XCTAssertNil(metadata.revision)
                XCTAssertNil(metadata.title)
                XCTAssertNil(metadata.sizeBytes)
                XCTAssertNil(metadata.modifiedAt)
                XCTAssertNil(metadata.tags)
                XCTAssertNil(metadata.aliases)
                XCTAssertNotNil(metadata.noteURL)
                do {
                    _ = try await handler.readDocument(.init(libraryID: id, path: name))
                    XCTFail("Reading a stub must not return document contents")
                } catch let error as MCPToolExecutionError {
                    XCTAssertEqual(error.code, .serviceUnavailable)
                    XCTAssertTrue(error.message.contains("iCloud"))
                    XCTAssertNil(error.currentRevision)
                }
                for preview in [true, false] {
                    do {
                        _ = try await handler.createDocument(.init(libraryID: id, path: name, content: "New", preview: preview))
                        XCTFail("Must not overwrite a cloud-only item")
                    } catch let error as MCPToolExecutionError {
                        XCTAssertEqual(error.code, .conflict)
                        XCTAssertNil(error.currentRevision)
                    }
                }
            }
        }
    }

    func testFeedbackReviewAndUpdatesExplainOffloadingOnlyWithCurrentPermission() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let id = fixture.library.id
        let state = fixture.state
        try PersistenceStore(fileURL: state).save(AppStateSnapshot(libraries: [fixture.library]))
        let store = MCPAccessStore(stateURL: state)
        try store.setAccessLevel(.readWrite, for: id)
        let handler = MCPLiveToolHandler(stateURL: state)
        let revision = String(repeating: "0", count: 64)
        try Data().write(to: fixture.root.appendingPathComponent(".Trip.md.icloud"))
        func unavailable(_ call: () async throws -> some Any, line: UInt = #line) async throws {
            do {
                _ = try await call()
                XCTFail("Offloaded note was accessible", line: line)
            } catch let error as MCPToolExecutionError {
                XCTAssertEqual(error.code, .serviceUnavailable, line: line)
                XCTAssertTrue(error.message.contains("iCloud"), line: line)
                XCTAssertNil(error.currentRevision, line: line)
            }
        }
        try await ICloudDrive.$current.withValue(provider(["Cloud.md", ".Trip.md.icloud"])) {
            for name in ["Cloud.md", "Trip.md"] {
                try await unavailable { try await handler.getComments(.init(libraryID: id, path: name)) }
                try await unavailable {
                    try await handler.replyToComment(.init(libraryID: id, path: name, expectedRevision: revision,
                                                           threadID: UUID(), body: "Reply"))
                }
                try await unavailable {
                    try await handler.requestReview(.init(libraryID: id, path: name, expectedRevision: revision))
                }
                for preview in [true, false] {
                    try await unavailable {
                        try await handler.updateSection(.init(libraryID: id, path: name, expectedRevision: revision,
                                                              sectionID: "trail", content: "Change", preview: preview))
                    }
                }
            }
            var revoking = handler
            revoking.beforeReadReauthorizationForTesting = {
                try MCPAccessStore(stateURL: state).setAccessLevel(.off, for: id)
            }
            do {
                _ = try await revoking.getComments(.init(libraryID: id, path: "Trip.md"))
                XCTFail("Availability escaped revocation")
            } catch let error as MCPToolExecutionError {
                XCTAssertEqual(error.code, .accessDenied)
                XCTAssertFalse(error.message.contains("iCloud"))
            }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("Trip.md").path))
        XCTAssertEqual(try Data(contentsOf: fixture.root.appendingPathComponent("Cloud.md")), fixture.bytes)
    }

    func testCloudRecoveryDoesNotSuggestDownloadingAKnownOversizedFile() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let id = fixture.library.id
        let path = "Cloud.md"
        try Data(repeating: 65, count: 4 * 1024 * 1024 + 1).write(to: fixture.root.appendingPathComponent(path))
        try PersistenceStore(fileURL: fixture.state).save(AppStateSnapshot(libraries: [fixture.library]))
        try MCPAccessStore(stateURL: fixture.state).setAccessLevel(.readWrite, for: id)
        let handler = MCPLiveToolHandler(stateURL: fixture.state)
        try await ICloudDrive.$current.withValue(provider([path])) {
            let metadata = try await handler.getMetadata(.init(libraryID: id, path: path))
            XCTAssertEqual(metadata.availability, .cloudOnly)
            XCTAssertNil(metadata.sizeBytes)
            for update in [false, true] {
                do {
                    if update {
                        _ = try await handler.updateSection(.init(libraryID: id, path: path,
                                                                  expectedRevision: String(repeating: "0", count: 64),
                                                                  sectionID: "trail", content: "Change"))
                    } else {
                        _ = try await handler.readDocument(.init(libraryID: id, path: path))
                    }
                    XCTFail("Accepted an oversized file")
                } catch let error as MCPToolExecutionError {
                    XCTAssertEqual(error.code, .payloadTooLarge)
                    XCTAssertFalse(error.message.contains("download"))
                }
            }
        }
    }

    func testMetadataDistinguishesDownloadFromMissingFileAndRechecksReadGrant() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let id = fixture.library.id
        let state = fixture.state
        try PersistenceStore(fileURL: state).save(AppStateSnapshot(libraries: [fixture.library]))
        try MCPAccessStore(stateURL: state).setAccessLevel(.readOnly, for: id)
        let handler = MCPLiveToolHandler(stateURL: state)
        let request = MCPGetMetadataRequest(libraryID: id, path: "Cloud.md")
        try await ICloudDrive.$current.withValue(provider(["Cloud.md", "Missing.md"], availability: .downloading)) {
            let list = try await handler.listDocuments(.init(libraryID: id))
            XCTAssertEqual(list.documents.map(\.availability), [.downloading, .local])
            let metadata = try await handler.getMetadata(request)
            XCTAssertEqual(metadata.availability, .downloading)
            XCTAssertNil(metadata.revision)
            do {
                _ = try await handler.getMetadata(.init(libraryID: id, path: "Missing.md"))
                XCTFail("The provider cannot manufacture a document")
            } catch let error as MCPToolExecutionError {
                XCTAssertEqual(error.code, .notFound)
            }
            var revokingHandler = handler
            revokingHandler.beforeReadReauthorizationForTesting = {
                try MCPAccessStore(stateURL: state).setAccessLevel(.off, for: id)
            }
            do {
                _ = try await revokingHandler.getMetadata(request)
                XCTFail("Revocation must withhold even a stub's availability")
            } catch let error as MCPToolExecutionError {
                XCTAssertEqual(error.code, .accessDenied)
                XCTAssertFalse(error.message.contains("Cloud.md"))
            }
        }
    }

    func testAgentReportsUnavailableListingsIndependentlyOfPaginationAndExclusions() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let id = fixture.library.id
        for name in ["Trips", "Local", "vendor"] {
            let folder = fixture.root.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            try fixture.bytes.write(to: folder.appendingPathComponent("A.md"))
        }
        try PersistenceStore(fileURL: fixture.state).save(AppStateSnapshot(libraries: [fixture.library]))
        try MCPAccessStore(stateURL: fixture.state).setAccessLevel(.readWrite, for: id)
        let handler = MCPLiveToolHandler(stateURL: fixture.state)
        try await ICloudDrive.$current.withValue(provider(["Trips", "vendor"])) {
            let first = try await handler.listDocuments(.init(libraryID: id, limit: 1))
            XCTAssertTrue(first.incomplete)
            XCTAssertTrue(first.truncated)
            XCTAssertEqual(first.totalCount, 3)
            let last = try await handler.listDocuments(.init(libraryID: id, offset: 1))
            XCTAssertTrue(last.incomplete)
            XCTAssertFalse(last.truncated)
            XCTAssertFalse(last.documents.contains { $0.path.hasPrefix("Trips/") })
            let wire = try JSONEncoder().encode(last)
            XCTAssertEqual(try JSONDecoder().decode(MCPListDocumentsResponse.self, from: wire), last)
            let scoped = try await handler.listDocuments(.init(libraryID: id, pathPrefix: "Local"))
            XCTAssertFalse(scoped.incomplete)
            XCTAssertFalse(String(decoding: try JSONEncoder().encode(scoped), as: UTF8.self).contains("incomplete"))
            let waiting = try await handler.listDocuments(.init(libraryID: id, pathPrefix: "Trips"))
            XCTAssertTrue(waiting.incomplete)
            XCTAssertEqual(waiting.totalCount, 0)
            XCTAssertEqual(try MCPReadService.search(query: "text", in: [fixture.library]).hits.map(\.path).sorted(), ["Cloud.md", "Local.md", "Local/A.md"])
        }
        try await ICloudDrive.$current.withValue(provider(["vendor"])) {
            let full = try await handler.listDocuments(.init(libraryID: id))
            XCTAssertFalse(full.incomplete)
            XCTAssertEqual(full.totalCount, 4)
        }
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
                guard case ItemOperationError.itemUnavailable("Z.png") = error else { return XCTFail("Unexpected error: \(error)") }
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
