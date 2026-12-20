import Foundation
@testable import NeonInkCore
import XCTest

@MainActor
final class AnnotationRecoveryTests: XCTestCase {
    func testFinderRecoveryRechecksEachStoreWithoutChangingBytes() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let state = root.appendingPathComponent("state.json")
        let notes = PrivateNoteStore(stateURL: state)
        let comments = SharedCommentStore(stateURL: state)
        try await notes.resetStorage()
        try await comments.resetStorage()
        let original = try Data(contentsOf: notes.storageFileURL)
        let invalid = Data("invalid".utf8)
        try invalid.write(to: notes.storageFileURL)
        let noteFile = await notes.corruptedFileForFinder()
        let validComments = await comments.corruptedFileForFinder()
        XCTAssertEqual(noteFile, notes.storageFileURL)
        XCTAssertNil(validComments)
        XCTAssertEqual(try Data(contentsOf: notes.storageFileURL), invalid)

        try original.write(to: notes.storageFileURL)
        try invalid.write(to: comments.storageFileURL)
        let repaired = await notes.corruptedFileForFinder()
        let commentFile = await comments.corruptedFileForFinder()
        XCTAssertNil(repaired)
        XCTAssertEqual(commentFile, comments.storageFileURL)

        try FileManager.default.removeItem(at: notes.storageFileURL)
        try FileManager.default.createSymbolicLink(at: notes.storageFileURL, withDestinationURL: comments.storageFileURL)
        let link = await notes.corruptedFileForFinder()
        XCTAssertNil(link)
        XCTAssertEqual(try Data(contentsOf: comments.storageFileURL), invalid)
    }
}
