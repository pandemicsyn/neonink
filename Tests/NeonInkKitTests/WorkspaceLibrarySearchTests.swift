import Foundation
import NeonInkCore
import NeonInkKit
import XCTest

@MainActor
final class WorkspaceLibrarySearchTests: XCTestCase {
    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: url) }
        return url
    }

    private func library(_ name: String) throws -> LibraryRecord {
        let root = try directory()
        for path in ["docs/sub", "docs-old"] {
            let folder = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data("sharedneedle".utf8).write(to: folder.appendingPathComponent("Plan.md"))
        }
        return LibraryRecord(displayName: name, rootPath: root.path)
    }

    func testCatalogValidationExclusionsAndListing() throws {
        let a = try library("Personal")
        let b = try library("Project")
        let root = URL(fileURLWithPath: a.rootPath)
        guard case .overlap(.insideExisting(let existing, _)) = WorkspaceLibraries.validate(
                  root.appendingPathComponent("docs"), among: [a, b]
              ), existing.id == a.id,
              case .available = WorkspaceLibraries.validate(root, among: [a, b], reconnecting: a.id)
        else { return XCTFail("Expected nested overlap and same-root reconnect") }

        let patterns = [" docs ", "docs", ""]
        XCTAssertThrowsError(try WorkspaceLibraries.changingExclusions(patterns, for: a.id, in: [a, b]) { _ in
            throw CocoaError(.fileWriteNoPermission)
        })
        var saved: [LibraryRecord] = []
        let catalog = try XCTUnwrap(WorkspaceLibraries.changingExclusions(patterns, for: a.id, in: [a, b]) { saved = $0 })
        XCTAssertEqual(catalog, saved)
        XCTAssertEqual(catalog[0].exclusions, ["docs"])
        XCTAssertEqual(catalog[1], b)
        XCTAssertNil(WorkspaceLibraries.changingExclusions(patterns, for: a.id, in: catalog) { _ in XCTFail() })
        XCTAssertEqual(try LibraryFileSystem.scanLibrary(catalog[0]).get().map(\.relativePath), ["docs-old/Plan.md"])

        let docs = try [a.id: LibraryFileSystem.scanLibrary(a).get(), b.id: LibraryFileSystem.scanLibrary(b).get()]
        func list(_ selection: SidebarSelection, _ filter: String) -> [DocumentItem] {
            WorkspaceDocumentList.documents(in: selection, filter: filter, libraries: [b, a], documentsByLibrary: docs)
        }
        XCTAssertEqual(list(.allLibraries, "").map(\.libraryID), [b.id, b.id, a.id, a.id])
        XCTAssertEqual(list(.allLibraries, " PROJECT ").map(\.libraryID), [b.id, b.id])
        let nested = list(.folder(libraryID: a.id, relativePath: "docs"), "SUB/plan")
        XCTAssertEqual(nested.map(\.relativePath), ["docs/sub/Plan.md"])
        XCTAssertEqual(list(.folder(libraryID: a.id, relativePath: "docs"), ""), nested)
        XCTAssertEqual(WorkspaceDocumentList.duplicateFileNames(in: list(.library(a.id), "")), ["plan.md"])
    }

    func testMonitoringRevalidatesAfterSubscription() async throws {
        let a = try library("Personal")
        let monitor = LibraryChangeMonitor()
        let task = WorkspaceLibraries.monitor(.added, libraryID: a.id, using: monitor, after: Task {}) { a }
        task.cancel()
        await task.value
        let started = await monitor.isMonitoring(libraryID: a.id)
        XCTAssertFalse(started)
        await WorkspaceLibraries.monitor(.added, libraryID: a.id, using: monitor, after: Task {}) { nil }.value
        let absent = await monitor.isMonitoring(libraryID: a.id)
        XCTAssertFalse(absent)
        var checks = 0
        await WorkspaceLibraries.monitor(.added, libraryID: a.id, using: monitor, after: Task {}) {
            checks += 1
            return checks == 1 ? a : nil
        }.value
        XCTAssertEqual(checks, 2)
        let removed = await monitor.isMonitoring(libraryID: a.id)
        XCTAssertFalse(removed)
        await WorkspaceLibraries.monitor(.added, libraryID: a.id, using: monitor, after: Task {}) { a }.value
        let active = await monitor.isMonitoring(libraryID: a.id)
        XCTAssertTrue(active)
        await monitor.stopMonitoring(libraryID: a.id)
    }

    func testIndexUpdatesAndLaunchPruningAreLibraryScoped() async throws {
        let a = try library("Personal")
        let b = try library("Project")
        let session = try SearchSessionController(coordinator: SearchIndexCoordinator(
            databaseURL: directory().appendingPathComponent("search.sqlite")
        ))
        func plans(_ library: LibraryRecord) -> [DocumentID] {
            ["docs/sub/Plan.md", "docs-old/Plan.md"].map { DocumentID(libraryID: library.id, relativePath: $0) }
        }
        // Every note has the same name and text, so give each its own date.
        var dates: [DocumentID: Date] = [:]
        for (library, first) in [(a, 0), (b, 2)] {
            for (offset, id) in plans(library).enumerated() {
                let date = Date(timeIntervalSince1970: Double(1_700_000_000 + (first + offset) * 86400))
                try FileManager.default.setAttributes([.modificationDate: date],
                                                      ofItemAtPath: library.rootURL.appendingPathComponent(id.relativePath).path)
                dates[id] = date
            }
        }
        let docs = try [a.id: LibraryFileSystem.scanLibrary(a).get(), b.id: LibraryFileSystem.scanLibrary(b).get()]
        var pending = Set([a.id, b.id])
        func sync(_ library: LibraryRecord, baseline: Bool) async {
            var completed = false
            await session.indexSnapshot(
                for: library, reconciliation: .empty(libraryID: library.id), initialBaseline: baseline,
                pendingFullSync: &pending, isLibraryPresent: { true }, onSynced: { completed = true }
            ).value
            XCTAssertTrue(completed)
        }
        func check(_ expected: [DocumentID], offline: Set<UUID> = []) async {
            await session.searchWorkspace(
                query: "sharedneedle", scope: .allLibraries, libraries: [a, b],
                offlineLibraryIDs: offline, documentsByLibrary: docs
            )?.value
            guard case .results(let rows) = session.searchState else { return XCTFail("Search did not settle") }
            XCTAssertEqual(rows.count, expected.count)
            XCTAssertEqual(Set(rows.map(\.documentID)), Set(expected))
            for row in rows { XCTAssertEqual(row.modifiedAt, dates[row.documentID], row.documentID.relativePath) }
        }
        await sync(a, baseline: true)
        await sync(b, baseline: true)
        XCTAssertEqual(pending, [a.id, b.id])
        await check(plans(a), offline: [b.id])
        var changed = a
        changed.exclusions = ["docs"]
        await sync(changed, baseline: false)
        XCTAssertEqual(pending, [b.id])
        let remaining = [DocumentID(libraryID: a.id, relativePath: "docs-old/Plan.md")] + plans(b)
        // Query with the old rules to verify that SQLite itself dropped the excluded row.
        await check(remaining)
        do {
            _ = try await session.openWorkspaceIndex(isCurrent: { false }, membership: {
                XCTFail("A stale launch must not read membership")
                return ([], [])
            })
            XCTFail("Expected cancellation")
        } catch is CancellationError {}
        await check(remaining)
        _ = try await session.openWorkspaceIndex(isCurrent: { true }, membership: { ([], nil) })
        _ = try await session.openWorkspaceIndex(isCurrent: { true }, membership: { ([a], [b]) })
        await check(remaining)
        _ = try await session.openWorkspaceIndex(isCurrent: { true }, membership: { ([b], []) })
        await check(plans(b))
        _ = try await session.openWorkspaceIndex(isCurrent: { true }, membership: { ([], []) })
        await check([])
    }
}
