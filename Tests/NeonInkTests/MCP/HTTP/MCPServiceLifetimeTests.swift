import Foundation
@testable import NeonInkCore
import XCTest

final class MCPServiceLifetimeTests: XCTestCase {
    func testRetiringAnEndpointPreventsQueuedReviewAndStagedWrite() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let notes = root.appendingPathComponent("Notes")
        try FileManager.default.createDirectory(at: notes, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let state = root.appendingPathComponent("App/state.json")
        let library = LibraryRecord(displayName: "Notes", rootPath: notes.path)
        let queue = MCPReviewQueue(stateURL: state)
        let tokenLifetime = MCPServiceLifetime()
        let subject = "plan.md"
        let content = "# A new plan"
        let revision = DocumentRevisionHasher.sha256Hex(data: Data(content.utf8))
        try tokenLifetime.check()

        // Simulate pause/rotation after staging has finished but before the rename.
        XCTAssertThrowsError(try MCPWriteService.applyInternal(
            library: library, path: subject, expectedRevision: nil, content: content,
            sectionID: nil, preview: false, stateURL: state, limits: .default,
            hooks: MCPWriteHooks(
                beforeCommitReauthorize: { tokenLifetime.invalidate() },
                beforeAtomicRename: { try tokenLifetime.check() }
            ),
            resolveSection: { _, _ in throw CancellationError() },
            reauthorize: { library }
        )) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: notes.path), [])

        XCTAssertThrowsError(try queue.submit(
            library: library, path: subject, revision: revision, requestedAt: Date(),
            reauthorize: { try tokenLifetime.check() }
        )) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertTrue(try queue.pendingRequests().isEmpty)
        XCTAssertNoThrow(try MCPServiceLifetime().check())
    }
}
