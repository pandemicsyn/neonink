import Foundation
@testable import NeonInk
@testable import NeonInkCore
import XCTest

@MainActor
final class LibraryIndexUpdatesTests: XCTestCase {
    func testOverlappingEnqueuesPublishTheUnionAfterBothWorkersFinish() async throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let index = try SearchIndex(databaseURL: root.appending(path: "index.sqlite"))
        let coordinator = SearchIndexCoordinator(databaseURL: index.databaseURL, initialIndex: index)
        let library = UUID()
        let a = DocumentID(libraryID: library, relativePath: "A.md")
        let b = DocumentID(libraryID: library, relativePath: "B.md")
        func record(_ id: DocumentID, _ text: String, links: [String] = []) -> SearchRecord {
            var row = SearchRecord(libraryID: library, relativePath: id.relativePath, revision: sha256(text),
                                   title: id.fileName, headings: [], body: text, outboundLinks: links)
            row.metadata = MarkdownMetadata.extract(from: text)
            return row
        }
        try await index.upsert([record(a, "old #keep", links: ["B.md"]), record(b, "initial")])
        let updates = LibraryIndexUpdates()
        var results: [LibraryIndexUpdates.Changes] = []
        func submit(_ id: DocumentID, _ text: String, previous: String) -> Task<Void, Never> {
            let row = record(id, text)
            return updates.schedule(coordinator, previousRevisions: [id: sha256(previous)], contentChanged: true, datesChanged: false, enqueue: { synced in
                Task {
                    do {
                        try await index.upsert(row)
                        synced()
                    } catch { XCTFail("Index write failed: \(error)") }
                }
            }, publish: { changes, failed in
                XCTAssertFalse(failed)
                results.append(changes)
            })
        }
        let first = submit(a, "changed #new", previous: "old #keep")
        let last = submit(b, "---\naliases: [Beacon]\n---\nother", previous: "initial")
        await last.value
        await first.value
        XCTAssertEqual(results.count, 1)
        let changes = try XCTUnwrap(results.first)
        XCTAssertTrue(changes.links, "Dropping the last outgoing link must refresh its former target")
        XCTAssertTrue(changes.tags)
        XCTAssertTrue(changes.aliases)
        XCTAssertTrue(changes.affects(.init(parsing: "tag:keep")))
        XCTAssertTrue(changes.affects(.init(parsing: "changed")))
        XCTAssertFalse(changes.affects(.init(parsing: "modified:today")))
    }

    func testDateChangeAndFailedSyncHaveDifferentInvalidationScopes() async throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let index = try SearchIndex(databaseURL: root.appending(path: "index.sqlite"))
        let coordinator = SearchIndexCoordinator(databaseURL: index.databaseURL, initialIndex: index)
        let id = DocumentID(libraryID: UUID(), relativePath: "A.md")
        try await index.upsert(SearchRecord(libraryID: id.libraryID, relativePath: id.relativePath, revision: "same",
                                            title: id.fileName, headings: [], body: "same", outboundLinks: []))
        for failure in [false, true] {
            let updates = LibraryIndexUpdates()
            var result: LibraryIndexUpdates.Changes?
            await updates.schedule(coordinator, previousRevisions: [id: "same"], contentChanged: false, datesChanged: true, enqueue: { synced in
                Task { if !failure { synced() } }
            }, publish: { changes, failed in
                XCTAssertEqual(failed, failure)
                result = changes
            }).value
            let changes = try XCTUnwrap(result)
            XCTAssertTrue(changes.affects(.init(parsing: "modified:today")))
            XCTAssertEqual(changes.tags, failure)
            XCTAssertEqual(changes.aliases, failure)
            XCTAssertEqual(changes.links, failure)
        }
    }

    func testIndexAlreadyReadAheadOfCatalogCannotSuppressInvalidation() async throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let index = try SearchIndex(databaseURL: root.appending(path: "index.sqlite"))
        let coordinator = SearchIndexCoordinator(databaseURL: index.databaseURL, initialIndex: index)
        let id = DocumentID(libraryID: UUID(), relativePath: "A.md")
        try await index.upsert(SearchRecord(libraryID: id.libraryID, relativePath: id.relativePath, revision: "latest",
                                            title: id.fileName, headings: [], body: "tags removed", outboundLinks: []))
        let updates = LibraryIndexUpdates()
        var result: LibraryIndexUpdates.Changes?
        await updates.schedule(coordinator, previousRevisions: [id: "earlier"], contentChanged: true, datesChanged: false,
                               enqueue: { synced in Task { synced() } },
                               publish: { changes, _ in result = changes }).value
        let changes = try XCTUnwrap(result)
        XCTAssertTrue(changes.tags)
        XCTAssertTrue(changes.aliases)
        XCTAssertTrue(changes.links)
    }
}
