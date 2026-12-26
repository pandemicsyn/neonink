import Foundation
import NeonInkCore
@testable import NeonInkMCP
import XCTest

final class MCPReadScopeTests: XCTestCase {
    private struct Fixture: Sendable {
        let workspace: URL
        let primary: LibraryRecord
        let other: LibraryRecord
        let store: MCPAccessStore

        init() throws {
            workspace = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            primary = LibraryRecord(displayName: "Primary", rootPath: workspace.appendingPathComponent("A").path)
            other = LibraryRecord(displayName: "Other", rootPath: workspace.appendingPathComponent("B").path)
            store = MCPAccessStore(stateURL: workspace.appendingPathComponent("state.json"))
            for library in [primary, other] {
                let root = URL(fileURLWithPath: library.rootPath)
                try FileManager.default.createDirectory(at: root.appendingPathComponent("private"), withIntermediateDirectories: true)
                try Data("# Needle\n\n[Target](../target.md)".utf8).write(to: root.appendingPathComponent("private/source.md"))
                try Data("# Target".utf8).write(to: root.appendingPathComponent("target.md"))
            }
            try save(primary)
            try store.setAccessLevel(.readOnly, for: primary.id)
            try store.setAccessLevel(.readOnly, for: other.id)
        }

        func save(_ library: LibraryRecord) throws {
            try PersistenceStore(fileURL: store.stateURL).save(AppStateSnapshot(
                libraries: [library, other], selectedSidebar: .library(library.id),
                currentDocument: nil, appearance: .default, libraryBaselines: [:]
            ))
        }

        var handler: MCPLiveToolHandler { MCPLiveToolHandler(stateURL: store.stateURL) }

        var excludingSource: MCPLiveToolHandler {
            var handler = handler
            handler.beforeReadReauthorizationForTesting = {
                var updated = primary
                updated.exclusions.append("private")
                try save(updated)
            }
            return handler
        }
    }

    func testResearchChecksEndpointBeforeSearchAndScopeAndLifetimeBeforeDisclosure() async throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.workspace) }
        let id = fixture.primary.id
        let lifetime = MCPServiceLifetime()
        var handler = MCPLiveToolHandler(stateURL: fixture.store.stateURL, agentSearch: { _, _, _ in
            // The retired handler must never reach this closure a second time.
            XCTAssertNoThrow(try lifetime.check())
            lifetime.invalidate()
            return []
        })
        handler.lifetime = lifetime
        for _ in 0..<2 {
            do {
                _ = try await handler.researchWeb(libraryID: id, query: "Question", objective: "Goal")
                XCTFail("Retired endpoint disclosed a result")
            } catch is CancellationError {}
        }

        let cancelled = MCPLiveToolHandler(stateURL: fixture.store.stateURL, agentSearch: { _, _, _ in
            withUnsafeCurrentTask { $0?.cancel() }
            return []
        })
        do {
            _ = try await Task { try await cancelled.researchWeb(libraryID: id, query: "Question", objective: "Goal") }.value
            XCTFail("Cancelled search disclosed a result")
        } catch is CancellationError {}

        let changed = MCPLiveToolHandler(stateURL: fixture.store.stateURL, agentSearch: { _, _, _ in
            var updated = fixture.primary
            updated.exclusions.append("private")
            try fixture.save(updated)
            return []
        })
        do {
            _ = try await changed.researchWeb(libraryID: id, query: "Question", objective: "Goal")
            XCTFail("Changed scope disclosed a result")
        } catch let error as MCPToolExecutionError {
            XCTAssertEqual(error.code, .accessDenied)
        }
    }

    func testExclusionSuppressesContentMetadataAndConflictRevision() async throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.workspace) }
        let id = fixture.primary.id
        let path = "private/source.md"
        let outline = try await fixture.handler.getOutline(.init(libraryID: id, path: path))
        let section = try XCTUnwrap(outline.sections.first?.sectionID)
        let stale = MCPReadSectionRequest(
            libraryID: id, path: path, sectionID: section, expectedRevision: String(repeating: "0", count: 64)
        )
        do {
            _ = try await fixture.handler.readSection(stale)
            XCTFail("Expected a revision conflict")
        } catch let error as MCPToolExecutionError {
            XCTAssertEqual(error.code, .conflict)
            XCTAssertEqual(error.currentRevision, outline.revision)
        }
        let handler = fixture.excludingSource
        func denied(_ operation: () async throws -> some Any, line: UInt = #line) async throws {
            try fixture.save(fixture.primary)
            do {
                _ = try await operation()
                XCTFail("Returned a stale result", line: line)
            } catch let error as MCPToolExecutionError {
                XCTAssertEqual(error.code, .accessDenied, line: line)
                XCTAssertNil(error.currentRevision, line: line)
            }
        }

        try await denied { try await handler.readDocument(.init(libraryID: id, path: path)) }
        try await denied { try await handler.listTags(.init(libraryID: id)) }
        try await denied { try await handler.listDocuments(.init(libraryID: id)) }
        try await denied { try await handler.getOutline(.init(libraryID: id, path: path)) }
        try await denied { try await handler.readSection(.init(libraryID: id, path: path, sectionID: section)) }
        try await denied {
            try await handler.readSection(stale)
        }
        try await denied { try await handler.getBacklinks(.init(libraryID: id, path: "target.md")) }
        try await denied { try await handler.search(.init(query: "Needle", libraryID: id)) }
    }

    func testSearchKeepsUnchangedLibraryAndRecomputesTruncation() async throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.workspace) }
        for limit in [1, 20] {
            try fixture.save(fixture.primary)
            let request = MCPSearchRequest(query: "Needle", limit: limit)
            let baseline = try await fixture.handler.search(request)
            XCTAssertEqual(baseline.matches.count, min(limit, 2))
            XCTAssertEqual(baseline.truncated, limit == 1)
            let result = try await fixture.excludingSource.search(request)
            XCTAssertEqual(result.matches.map(\.libraryID), [fixture.other.id])
            XCTAssertFalse(result.truncated)
        }
    }

    func testRegrantAtSamePathDoesNotReleaseOldRootData() async throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.workspace) }
        let original = try fixture.store.authorizeRead(libraryID: fixture.primary.id)
        var handler = fixture.handler
        handler.beforeReadReauthorizationForTesting = {
            let root = URL(fileURLWithPath: fixture.primary.rootPath)
            try FileManager.default.moveItem(at: root, to: fixture.workspace.appendingPathComponent("old"))
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
            try fixture.store.setAccessLevel(.readOnly, for: fixture.primary.id)
        }
        do {
            _ = try await handler.readDocument(.init(libraryID: fixture.primary.id, path: "private/source.md"))
            XCTFail("Returned old root content")
        } catch let error as MCPToolExecutionError {
            XCTAssertEqual(error.code, .accessDenied)
        }
        _ = try fixture.store.authorize(libraryID: fixture.primary.id, write: false)
        let replacement = URL(fileURLWithPath: fixture.primary.rootPath).appendingPathComponent("target.md")
        try Data("# Replacement".utf8).write(to: replacement)
        XCTAssertThrowsError(try MCPReadService.readDocument(library: original, path: "target.md"))
    }

    func testTagPagesAndSearchDiscardChangedScopesIncludingIncompleteSignals() async throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.workspace) }
        let primary = URL(fileURLWithPath: fixture.primary.rootPath)
        let other = URL(fileURLWithPath: fixture.other.rootPath)
        try Data("#a #shared #z".utf8).write(to: primary.appendingPathComponent("private/source.md"))
        try Data([0xFF]).write(to: primary.appendingPathComponent("private/bad.md"))
        try Data("#shared #visible".utf8).write(to: other.appendingPathComponent("target.md"))
        let baseline = try await fixture.handler.listTags(.init())
        XCTAssertEqual(baseline.totalCount, 4)
        XCTAssertTrue(baseline.incomplete)
        XCTAssertEqual(baseline.tags[1].documentCount, 2)
        let page = try await fixture.excludingSource.listTags(.init(limit: 1, offset: 1))
        XCTAssertEqual(page.tags, [.init(path: "visible", documentCount: 1)])
        XCTAssertEqual(page.totalCount, 2)
        XCTAssertFalse(page.truncated)
        XCTAssertFalse(page.incomplete)
        try fixture.save(fixture.primary)
        var handler = fixture.handler
        handler.beforeReadReauthorizationForTesting = {
            try fixture.store.setAccessLevel(.off, for: fixture.primary.id)
        }
        let result = try await handler.search(.init(query: "tag:shared", limit: 1))
        XCTAssertEqual(result.matches.map(\.libraryID), [fixture.other.id])
        XCTAssertFalse(result.incomplete)
        XCTAssertFalse(result.truncated)
        try fixture.store.setAccessLevel(.readOnly, for: fixture.primary.id)
        let tags = try await handler.listTags(.init(prefix: "shared"))
        XCTAssertEqual(tags.tags, [.init(path: "shared", documentCount: 1)])
        XCTAssertFalse(tags.incomplete)
    }

    func testSearchDropsRevokedLibrary() async throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.workspace) }
        var handler = fixture.handler
        handler.beforeReadReauthorizationForTesting = {
            try fixture.store.setAccessLevel(.off, for: fixture.primary.id)
        }
        let result = try await handler.search(.init(query: "Needle"))
        XCTAssertEqual(result.matches.map(\.libraryID), [fixture.other.id])
    }

    func testExclusionChangeRecountsStillVisibleTagsAndSearchHitsInSharedLibrary() async throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.workspace) }
        let root = fixture.primary.rootURL
        try Data("#retained".utf8).write(to: root.appendingPathComponent("target.md"))
        try Data("#retained #secret".utf8).write(to: root.appendingPathComponent("private/source.md"))
        let tags = try await fixture.excludingSource.listTags(.init())
        XCTAssertEqual(tags.tags, [.init(path: "retained", documentCount: 1)])
        XCTAssertFalse(tags.incomplete)
        try fixture.save(fixture.primary)
        let result = try await fixture.excludingSource.search(.init(query: "tag:retained", limit: 1))
        XCTAssertEqual(result.matches.map(\.libraryID), [fixture.primary.id])
        XCTAssertEqual(result.matches.map(\.path), ["target.md"])
        XCTAssertFalse(result.truncated)
        XCTAssertFalse(result.incomplete)
    }
}
