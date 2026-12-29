import Foundation
@testable import NeonInkCore
@testable import NeonInkMCP
import XCTest

final class MCPDocumentMoveTests: XCTestCase {
    private struct Fixture {
        let base: URL
        let library: LibraryRecord
        let sharingID = UUID()
        let bytes: Data
        let links = Data("[One](one.md#heading)\n".utf8)
        var root: URL { library.rootURL }
        var state: URL { base.appendingPathComponent("State/state.json") }
        var source: URL { root.appendingPathComponent("one.md") }
        var target: URL { root.appendingPathComponent("Folder/two.md") }
        var referrer: URL { root.appendingPathComponent("index.md") }

        init(bytes: Data = Data("# One\n".utf8)) throws {
            self.bytes = bytes
            let base = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
            self.base = base
            let root = base.appendingPathComponent("Library")
            try FileManager.default.createDirectory(at: root.appendingPathComponent("Folder"), withIntermediateDirectories: true)
            self.library = LibraryRecord(displayName: "Notes", rootPath: root.path, rootIdentity: LibraryRootIdentity.capture(at: root))
            try bytes.write(to: source)
            try links.write(to: referrer)
        }

        func proposal(
            committing previewID: String? = nil, limits: MCPInputLimits = .default, gate: @escaping @Sendable () throws -> Void = {}
        ) throws -> MCPDocumentMovePlan {
            let request = MCPMoveDocumentRequest(
                libraryID: library.id, path: "one.md", destinationPath: "Folder/two.md",
                expectedRevision: DocumentRevisionHasher.sha256Hex(data: bytes), preview: previewID == nil, previewID: previewID
            )
            return try MCPDocumentMovePlan(
                request: request, library: library, sharingID: sharingID, limits: limits,
                stateURL: state, queue: MCPReviewQueue(stateURL: state)
            ) {
                try gate()
                return library
            }
        }

        func snapshot() async throws -> DocumentSnapshot {
            let scanned = try await LibrarySnapshotScanner().scanSnapshot(for: library).get()
            return try XCTUnwrap(scanned.documents[DocumentID(libraryID: library.id, relativePath: "one.md")])
        }

        func assertUnchanged() throws {
            XCTAssertEqual(try Data(contentsOf: source), bytes)
            XCTAssertEqual(try Data(contentsOf: referrer), links)
            XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
        }
    }

    func testPreviewIsStatelessAndRefusesToTruncateRepairs() throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.base) }
        let preview = try fixture.proposal()
        XCTAssertEqual(try fixture.proposal().previewID, preview.previewID)
        XCTAssertEqual(preview.changes.map(\.replacement), ["Folder/two.md#heading"])
        try fixture.assertUnchanged()
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.base.path), ["Library"])
        try fixture.links.write(to: fixture.root.appendingPathComponent("other.md"))
        XCTAssertThrowsError(try fixture.proposal(limits: .init(maxBacklinksLimit: 1))) {
            XCTAssertEqual(($0 as? MCPToolExecutionError)?.code, .payloadTooLarge)
        }
        XCTAssertThrowsError(try fixture.proposal(committing: preview.previewID))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.state.deletingLastPathComponent().path))
    }

    func testIdenticalReplacementAndDestinationFolderSwapInvalidatePreview() throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.base) }
        let preview = try fixture.proposal()
        try fixture.bytes.write(to: fixture.source, options: .atomic)
        XCTAssertThrowsError(try fixture.proposal(committing: preview.previewID))
        let refreshed = try fixture.proposal()
        let directory = fixture.target.deletingLastPathComponent()
        try FileManager.default.moveItem(at: directory, to: fixture.base.appendingPathComponent("Original folder"))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        XCTAssertThrowsError(try fixture.proposal(committing: refreshed.previewID))
        try fixture.assertUnchanged()
        try FileManager.default.linkItem(at: fixture.source, to: fixture.base.appendingPathComponent("alias.md"))
        XCTAssertThrowsError(try fixture.proposal())
    }

    func testRetiredEndpointAndLostWorkspacePermitStopAnAlreadyPreparedMove() async throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.base) }
        let lifetime = MCPServiceLifetime()
        let source = try await fixture.snapshot()
        let preview = try fixture.proposal()
        let retired = try fixture.proposal(committing: preview.previewID) { try lifetime.check() }
        lifetime.invalidate()
        XCTAssertThrowsError(try retired.commit(source: source, checkWorkspace: {})) { XCTAssertTrue($0 is CancellationError) }
        let editing = try fixture.proposal(committing: preview.previewID)
        XCTAssertThrowsError(try editing.commit(source: source) { throw ItemOperationError.changed })
        try fixture.assertUnchanged()
    }

    func testMoveEmptyMarkdownNoteAndRepairIncomingLink() async throws {
        let fixture = try Fixture(bytes: Data())
        defer { try? FileManager.default.removeItem(at: fixture.base) }
        let source = try await fixture.snapshot()
        let preview = try fixture.proposal()
        try fixture.assertUnchanged()
        let move = try fixture.proposal(committing: preview.previewID)
        let result = try move.commit(source: source, checkWorkspace: {})
        XCTAssertEqual(result.savedRepairs.map(\.path), ["index.md"])
        XCTAssertTrue(result.remaining.isEmpty)
        XCTAssertEqual(try Data(contentsOf: fixture.target), Data())
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.source.path))
        XCTAssertEqual(try String(contentsOf: fixture.referrer, encoding: .utf8), "[One](Folder/two.md#heading)\n")
    }

    func testEditToSameInodeDuringFinalChecksStopsTheRename() async throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.base) }
        let source = try await fixture.snapshot()
        let preview = try fixture.proposal()
        let edit = Data("# Two\n".utf8)
        let move = try fixture.proposal(committing: preview.previewID) {
            // Simulate a non-cooperating writer after the inventory was checked.
            let handle = try FileHandle(forWritingTo: fixture.source)
            defer { try? handle.close() }
            try handle.write(contentsOf: edit)
        }
        XCTAssertThrowsError(try move.commit(source: source, checkWorkspace: {}))
        XCTAssertEqual(try Data(contentsOf: fixture.source), edit)
        XCTAssertEqual(try Data(contentsOf: fixture.referrer), fixture.links)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.target.path))
        XCTAssertTrue(try AgentEditStore(stateURL: fixture.state).records().isEmpty)
    }

    func testChangedReferrerAfterRenameLeavesTheMoveAppliedAndReturnsRemainingRepairs() async throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.base) }
        let source = try await fixture.snapshot()
        let preview = try fixture.proposal()
        let concurrentSave = Data("External edits are newer".utf8)
        let move = try fixture.proposal(committing: preview.previewID) {
            if FileManager.default.fileExists(atPath: fixture.target.path) {
                try concurrentSave.write(to: fixture.referrer, options: .atomic)
            }
        }
        let result = try move.commit(source: source, checkWorkspace: {})
        XCTAssertEqual(result.remaining, ["index.md"])
        XCTAssertTrue(result.savedRepairs.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.source.path))
        XCTAssertEqual(try Data(contentsOf: fixture.target), fixture.bytes)
        XCTAssertEqual(try Data(contentsOf: fixture.referrer), concurrentSave)
    }
}
