import Foundation
import MCP
@testable import NeonInkCore
@testable import NeonInkMCP
import Synchronization
import XCTest

final class MCPServiceLifetimeTests: XCTestCase {
    func testEndpointCanCancelReplacementAtAtomicRename() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let notes = root.appendingPathComponent("Notes")
        try FileManager.default.createDirectory(at: notes, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = LibraryRecord(displayName: "Notes", rootPath: notes.path)
        let report = notes.appendingPathComponent("report.html")
        let original = Data("<p>Original</p>".utf8)
        try original.write(to: report)
        let lifetime = MCPServiceLifetime()

        XCTAssertThrowsError(try MCPWriteService.apply(
            library: library, path: "report.html",
            expectedRevision: DocumentRevisionHasher.sha256Hex(data: original),
            content: "<p>Replacement</p>", sectionID: nil, preview: false,
            stateURL: root.appendingPathComponent("App/state.json"),
            beforeAtomicRename: {
                lifetime.invalidate()
                try lifetime.check()
            },
            resolveSection: { _, _ in throw MCPAccessError.accessDenied },
            reauthorize: { library }
        )) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertThrowsError(try lifetime.check())
        XCTAssertEqual(try Data(contentsOf: report), original)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: notes.path), ["report.html"])
    }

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

    func testFeedbackToolsUseLiveScopedLifetimeInjectedAfterHandlerCopy() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let notes = root.appendingPathComponent("Notes")
        try FileManager.default.createDirectory(at: notes, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let stateURL = root.appendingPathComponent("App/state.json")
        let subject = "plan.md"
        let content = "# Plan\n\nVerify rollback steps.\n"
        let data = Data(content.utf8)
        let revision = DocumentRevisionHasher.sha256Hex(data: data)
        try data.write(to: notes.appendingPathComponent(subject), options: .atomic)

        let library = LibraryRecord(
            displayName: "Notes",
            rootPath: LibraryFileSystem.canonicalDirectoryURL(for: notes).path
        )
        try PersistenceStore(fileURL: stateURL).save(AppStateSnapshot(libraries: [library]))

        let accessStore = MCPAccessStore(stateURL: stateURL)
        try accessStore.setAccessLevel(.readWrite, for: library.id)
        let reviewQueue = MCPReviewQueue(stateURL: stateURL)
        let commentStore = SharedCommentStore(stateURL: stateURL)
        let documentID = DocumentID(libraryID: library.id, relativePath: subject)
        let thread = try await commentStore.startThread(
            documentID: documentID,
            anchor: TextQuoteAnchor(
                quote: "Verify rollback steps.",
                prefix: "",
                suffix: "",
                anchoredRevision: revision,
                surface: .renderedMarkdown,
                utf16Range: NSRange(location: 8, length: 22)
            ),
            body: "Add exact commands."
        )

        let notifications = Mutex<[DocumentID]>([])
        let baseHandler = MCPLiveToolHandler(
            accessStore: accessStore,
            reviewQueue: reviewQueue,
            commentStore: commentStore,
            onFeedbackChange: { id in
                notifications.withLock { $0.append(id) }
            }
        )

        // Mirror MCPHTTPService.init: copy the handler first, then inject the scoped lifetime.
        let scopedLifetime = MCPServiceLifetime()
        var scopedHandler = baseHandler
        scopedHandler.lifetime = scopedLifetime

        // While active, both getComments and replyToComment succeed.
        let before = try await scopedHandler.getComments(
            MCPGetCommentsRequest(libraryID: library.id, path: subject)
        )
        XCTAssertEqual(before.threads.count, 1)

        let firstReply = try await scopedHandler.replyToComment(
            MCPReplyToCommentRequest(
                libraryID: library.id,
                path: subject,
                expectedRevision: revision,
                threadID: thread.id,
                body: "Added rollback CLI steps."
            )
        )
        XCTAssertEqual(firstReply.reply.author, .agent)
        XCTAssertEqual(notifications.withLock { $0 }, [documentID])
        XCTAssertTrue(try reviewQueue.pendingRequests().isEmpty)

        // After retiring the endpoint lifetime, calls on the scoped copy must fail with CancellationError.
        scopedLifetime.invalidate()

        do {
            _ = try await scopedHandler.getComments(
                MCPGetCommentsRequest(libraryID: library.id, path: subject)
            )
            XCTFail("Expected CancellationError after lifetime invalidation for getComments.")
        } catch is CancellationError {
            // Expected
        }

        do {
            _ = try await scopedHandler.replyToComment(
                MCPReplyToCommentRequest(
                    libraryID: library.id,
                    path: subject,
                    expectedRevision: revision,
                    threadID: thread.id,
                    body: "Must not commit after invalidation."
                )
            )
            XCTFail("Expected CancellationError after lifetime invalidation for replyToComment.")
        } catch is CancellationError {
            // Expected
        }

        // Verify no second reply was persisted and onFeedbackChange did not fire again.
        XCTAssertEqual(notifications.withLock { $0 }.count, 1)
        let persisted = try await commentStore.threads(for: documentID)
        XCTAssertEqual(persisted.first?.messages.count, 2)

        // Original un-scoped handler still operates independently.
        let stillReadable = try await baseHandler.getComments(
            MCPGetCommentsRequest(libraryID: library.id, path: subject)
        )
        XCTAssertEqual(stillReadable.threads.first?.messages.count, 2)
    }

    func testServiceRetiresTheHandlerItServes() async throws {
        let root = try makeTempDirectory(prefix: "MCPServiceLifetime")
        defer { try? FileManager.default.removeItem(at: root) }
        let notes = root.appendingPathComponent("Notes")
        let stateURL = root.appendingPathComponent("App/state.json")
        let content = "# Plan\n\nVerify rollback steps.\n"
        try writeUTF8(content, to: "plan.md", in: notes)
        let library = LibraryRecord(displayName: "Notes", rootPath: LibraryFileSystem.canonicalDirectoryURL(for: notes).path)
        try saveLibraries([library], to: stateURL)
        try MCPAccessStore(stateURL: stateURL).setAccessLevel(.readWrite, for: library.id)
        let comments = SharedCommentStore(stateURL: stateURL)
        let documentID = DocumentID(libraryID: library.id, relativePath: "plan.md")
        let thread = try await comments.startThread(
            documentID: documentID,
            anchor: TextQuoteAnchor(
                quote: "Verify rollback steps.", prefix: "", suffix: "", anchoredRevision: sha256(content),
                surface: .renderedMarkdown, utf16Range: NSRange(location: 8, length: 22)
            ),
            body: "Add exact commands."
        )

        // Retire the service just before the reply is saved. Calling stop() here would also cancel the
        // request's task, which could hide a handler that never received the service lifetime.
        let serviceLifetime = Mutex<MCPServiceLifetime?>(nil)
        let hookCalls = Mutex(0)
        var handler = MCPLiveToolHandler(stateURL: stateURL)
        handler.feedbackHooksForTesting = MCPFeedbackHooks(beforeCommitReauthorize: {
            hookCalls.withLock { $0 += 1 }
            serviceLifetime.withLock { $0 }?.invalidate()
        })
        let token = "nk_test_lifetime_token_0123456789abcdef"
        let service = MCPHTTPService(handler: handler, token: token)
        // The property is private. A rename fails here instead of skipping the check.
        let lifetime = try XCTUnwrap(Mirror(reflecting: service).descendant("lifetime") as? MCPServiceLifetime)
        serviceLifetime.withLock { $0 = lifetime }
        let port = try await service.start(port: 0)

        let call = try makeStatelessPOST(id: 1, method: "tools/call", params: [
            "name": .string("reply_to_comment"),
            "arguments": .object([
                "library_id": .string(library.id.uuidString),
                "path": .string("plan.md"),
                "expected_revision": .string(sha256(content)),
                "thread_id": .string(thread.id.uuidString),
                "body": .string("Must not be saved.")
            ])
        ])
        var request = try URLRequest(url: XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/mcp")), timeoutInterval: 5)
        request.httpMethod = "POST"
        request.httpBody = call.body
        for (name, value) in call.headers { request.setValue(value, forHTTPHeaderField: name) }
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        // The saved thread decides the result, however the retired call is answered.
        _ = try? await URLSession.shared.data(for: request)
        await service.stop()

        XCTAssertEqual(hookCalls.withLock { $0 }, 1, "The reply must reach the final check before saving.")
        let saved = try await comments.threads(for: documentID)
        XCTAssertEqual(saved.map(\.messages.count), [1])
    }

    func testStoppingServiceRetiresItsLifetime() async throws {
        let root = try makeTempDirectory(prefix: "MCPServiceStop")
        defer { try? FileManager.default.removeItem(at: root) }
        let service = MCPHTTPService(
            handler: MCPLiveToolHandler(stateURL: root.appendingPathComponent("state.json")),
            token: "nk_test_lifetime_token_0123456789abcdef"
        )
        let lifetime = try XCTUnwrap(Mirror(reflecting: service).descendant("lifetime") as? MCPServiceLifetime)
        XCTAssertNoThrow(try lifetime.check())
        await service.stop()
        XCTAssertThrowsError(try lifetime.check()) { XCTAssertTrue($0 is CancellationError) }
    }
}
