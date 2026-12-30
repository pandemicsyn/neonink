import Foundation
@testable import NeonInk
import NeonInkCore
import NeonInkKit
import XCTest

@MainActor
final class UtilitySettingsTests: XCTestCase, AppStoreFactoryTestSupport {
    func testUtilityRespectsExclusionsAndOfflineOrReplacedFolders() async throws {
        let workspace = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: workspace) }
        let root = workspace.appendingPathComponent("Notes")
        _ = try writeUTF8("Rain", to: "Sky.md", in: root)
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path, rootIdentity: LibraryRootIdentity.capture(at: root))
        let store = try makeStore(appSupportDir: workspace, libraries: [library]).store
        let id = DocumentID(libraryID: library.id, relativePath: "Sky.md")
        for query in ["utility model", "questions and rewrites", "writing service"] {
            XCTAssertEqual(NeonInkSettingsTab.allCases.filter { $0.matches(query) }, [.suggestions], query)
        }
        XCTAssertFalse(WritingFeature.utility.enabled(in: store))
        XCTAssertFalse(store.allowsUtility(for: id))
        try store.suggestionService.configureUtility(WritingChoice(kind: .codex, tool: "gpt-6-sol"), libraries: [library.id])
        let preview = try XCTUnwrap(store.utilityConfiguration)
        XCTAssertEqual(preview.serviceName, "Codex")
        XCTAssertEqual(preview.modelName, "GPT-6 Sol")
        XCTAssertTrue(preview.usageNotice.contains("ChatGPT"))
        XCTAssertTrue(WritingFeature.utility.enabled(in: store))
        XCTAssertFalse(WritingFeature.autocomplete.enabled(in: store))
        XCTAssertFalse(WritingFeature.voice.enabled(in: store))
        XCTAssertTrue(store.allowsUtility(for: id))
        XCTAssertFalse(store.allowsUtility(for: DocumentID(libraryID: library.id, relativePath: "vendor/Secret.md")))
        store.offlineLibraryIDs.insert(library.id)
        XCTAssertFalse(store.allowsUtility(for: id))
        store.offlineLibraryIDs.remove(library.id)
        try FileManager.default.moveItem(at: root, to: workspace.appendingPathComponent("Original"))
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        XCTAssertFalse(store.allowsUtility(for: id))
        XCTAssertThrowsError(try store.suggestionService.configureUtility(WritingChoice(kind: .claude), libraries: [library.id]))
        await shutdownAppStore(store)
    }
}
