import Foundation
@testable import NeonInk
@testable import NeonInkCore
import Observation
import os
import XCTest

@MainActor
final class MarkdownFoldsStorageTests: XCTestCase, AppStoreFactoryTestSupport {
    func testSavingSameOverflowDoesNotMutateLibraryAgain() throws {
        let support = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: support) }
        let library = LibraryRecord(displayName: "Notes", rootPath: "/example")
        let (store, _, _) = try makeStore(appSupportDir: support, libraries: [library])
        defer { store.shutdownMonitoring() }
        let id = DocumentID(libraryID: library.id, relativePath: "Note.md")
        let ids = Set((0..<300).map { MarkdownFoldID(Data(String(format: "%032d", $0).utf8)) })
        store.saveClosedFolds(ids, for: id)
        try store.persistCurrentState()
        let changed = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking {
            XCTAssertEqual(store.closedFolds(for: id).count, 256)
        } onChange: {
            changed.withLock { $0 = true }
        }
        store.saveClosedFolds(ids, for: id)
        XCTAssertFalse(changed.withLock { $0 })
    }

    func testMalformedFoldCachePreservesLibrariesAndCollections() async throws {
        let support = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: support) }
        let url = support.appendingPathComponent("state.json")
        var library = LibraryRecord(displayName: "Notes", rootPath: "/example")
        let ids = await Set(try MarkdownFolds.parse("# H\nbody").regions.map(\.id))
        var folds = DocumentFolds()
        folds["A.md"] = ids
        folds["B.md"] = ids
        library.documentFolds = folds
        var state = AppStateSnapshot()
        state.libraries = [library]
        state.savedSearches = [SavedSearch(name: "Test", query: "tag:test")]
        try PersistenceStore(fileURL: url).save(state)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        var records = try XCTUnwrap(json["libraries"] as? [[String: Any]])
        var entries = try XCTUnwrap(records[0]["documentFolds"] as? [[String: Any]])
        XCTAssertEqual((entries.first?["ids"] as? [String])?.first?.count, 44)
        entries.insert(["path": "broken", "ids": ["bad"]], at: 1)
        let variants: [Any] = [false, "new", ["version": 3], entries]
        for (index, value) in variants.enumerated() {
            records[0]["documentFolds"] = value
            json["libraries"] = records
            try JSONSerialization.data(withJSONObject: json).write(to: url, options: .atomic)
            let loaded = PersistenceStore(fileURL: url).load()
            XCTAssertEqual(loaded.savedSearches, state.savedSearches)
            let restored = try XCTUnwrap(loaded.libraries.first)
            XCTAssertEqual(restored.id, library.id)
            for path in ["A.md", "B.md"] {
                XCTAssertEqual(restored.documentFolds?[path] ?? [], index == variants.count - 1 ? ids : [])
            }
        }
    }

    func testRootReplacementRollsBackFoldsWhenSaveFails() async throws {
        let root = try makeTempDirectory()
        let replacement = try makeTempDirectory()
        let support = try makeTempDirectory()
        defer {
            for url in [root, replacement, support] { try? FileManager.default.removeItem(at: url) }
        }
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path, rootIdentity: LibraryRootIdentity.capture(at: root))
        let (store, persistence, _) = try makeStore(appSupportDir: support, libraries: [library])
        defer { store.shutdownMonitoring() }
        let id = DocumentID(libraryID: library.id, relativePath: "Note.md")
        let closed = await Set(try MarkdownFolds.parse("# H\nbody").regions.map(\.id))
        store.saveClosedFolds(closed, for: id)
        try store.persistCurrentState()
        try FileManager.default.removeItem(at: persistence.fileURL)
        try FileManager.default.createDirectory(at: persistence.fileURL, withIntermediateDirectories: false)
        store.reconnectLibrary(id: library.id, to: replacement)
        XCTAssertEqual(store.library(for: library.id)?.rootIdentity, library.rootIdentity)
        XCTAssertEqual(store.closedFolds(for: id), closed)
        try FileManager.default.removeItem(at: persistence.fileURL)
        store.reconnectLibrary(id: library.id, to: replacement)
        await store.lastMonitoringTask?.value
        XCTAssertEqual(store.library(for: library.id)?.rootIdentity, LibraryRootIdentity.capture(at: replacement))
        XCTAssertTrue(store.closedFolds(for: id).isEmpty)
        XCTAssertNil(persistence.load().libraries.first?.documentFolds)
    }

    func testOnlyRegisteredLibrariesPersistFoldsAndRemovalForgetsThem() async throws {
        let root = try makeTempDirectory()
        let support = try makeTempDirectory()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: support)
        }
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
        let (store, persistence, _) = try makeStore(appSupportDir: support, libraries: [library])
        let id = DocumentID(libraryID: library.id, relativePath: "Example.md")
        let standalone = DocumentID(libraryID: UUID(), relativePath: id.relativePath)
        let model = try await MarkdownFolds.parse("# Chapter\ntext")
        let closed = Set(model.regions.map(\.id))
        XCTAssertFalse(closed.isEmpty)
        store.saveClosedFolds(closed, for: standalone)
        XCTAssertTrue(store.closedFolds(for: standalone).isEmpty)
        store.saveClosedFolds(closed, for: id)
        try store.persistCurrentState()
        XCTAssertEqual(persistence.load().libraries.first?.documentFolds?[id.relativePath], closed)
        store.removeLibrary(id: library.id)
        XCTAssertTrue(persistence.load().libraries.isEmpty)
        XCTAssertTrue(store.closedFolds(for: id).isEmpty)
        await shutdownAppStore(store)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }
}
