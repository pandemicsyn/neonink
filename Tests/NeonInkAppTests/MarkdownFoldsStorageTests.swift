import Foundation
@testable import NeonInk
@testable import NeonInkCore
import XCTest

@MainActor
final class MarkdownFoldsStorageTests: XCTestCase, AppStoreFactoryTestSupport {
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
